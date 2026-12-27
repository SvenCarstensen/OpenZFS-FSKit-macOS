// SPDX-License-Identifier: CDDL-1.0
import Darwin
import Foundation

private struct LinkPermissionsError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

enum MacLinkPermissions {
    // Magic and version, then records with seven big-endian UInt32 fields
    // followed by the relative path, link text, and portable extended ACL.
    // A zero path length ends the manifest. A zero ACL length means absent.
    private static let magic = Data([0x5a, 0x46, 0x53, 0x4c, 0x49, 0x4e, 0x4b, 1])
    private static let manifestLimit = 256 * 1024 * 1024
    private static let pathLimit = Int(PATH_MAX)
    private static let modeMask: UInt32 = 0o7777
    private static let linkFlagLocks = UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND)
    private static let filesecACL = MemoryLayout<kauth_filesec>.offset(of: \.fsec_acl)!
    private static let aclEntries = filesecACL + MemoryLayout<kauth_acl>.offset(of: \.acl_ace)!
    private static let aclCount = filesecACL + MemoryLayout<kauth_acl>.offset(of: \.acl_entrycount)!
    private static let aclFlags = filesecACL + MemoryLayout<kauth_acl>.offset(of: \.acl_flags)!
    private static let aceFlags = MemoryLayout<kauth_ace>.offset(of: \.ace_flags)!
    private static let aceRights = MemoryLayout<kauth_ace>.offset(of: \.ace_rights)!
    private static let aceSize = MemoryLayout<kauth_ace>.stride
    private static let aclLimit = aclEntries + Int(ACL_MAX_ENTRIES) * aceSize

    private struct Record: Equatable {
        let text: Data
        let uid: uid_t
        let gid: gid_t
        let mode: mode_t
        let flags: UInt32
        let acl: Data
    }

    private enum Check {
        case identity, permissions, restore
    }

    static func capture(root: URL, to manifest: URL) throws {
        let fd = open(manifest.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw systemError("create link manifest") }
        let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try stream.write(contentsOf: magic)
        var size = magic.count
        try walk(root: root) { path, link, before, text in
            let record = try readRecord(link, before, text)
            let after = try attributes(link)
            guard unchanged(before, after) else { throw changed(path) }
            var bytes = Data()
            for value in [UInt32(path.count), UInt32(text.count), UInt32(record.acl.count),
                          record.uid, record.gid, UInt32(record.mode), record.flags] {
                appendWord(value, to: &bytes)
            }
            bytes.append(path)
            bytes.append(text)
            bytes.append(record.acl)
            size += bytes.count
            guard size + MemoryLayout<UInt32>.size <= manifestLimit else {
                throw LinkPermissionsError("The symbolic link manifest is too large.")
            }
            try stream.write(contentsOf: bytes)
        }
        try stream.write(contentsOf: Data(repeating: 0, count: MemoryLayout<UInt32>.size))
        try stream.synchronize()
        try stream.close()
    }

    static func verify(root: URL, from manifest: URL) throws {
        try check(root: root, records: readManifest(manifest), operation: .permissions)
    }

    static func restore(root: URL, from manifest: URL) throws {
        let records = try readManifest(manifest)
        // Check the whole inventory and targets before changing any link.
        try check(root: root, records: records, operation: .identity)
        try check(root: root, records: records, operation: .restore)
    }

    private static func check(root: URL, records: [Data: Record], operation: Check) throws {
        var seen = 0
        try walk(root: root) { path, link, before, text in
            guard let saved = records[path], saved.text == text,
                  saved.uid == before.st_uid, saved.gid == before.st_gid else {
                throw changed(path)
            }
            if operation == .restore {
                try apply(saved, to: link, before: before)
            }
            let after = try attributes(link)
            if operation != .identity {
                let actual = try readRecord(link, after, text)
                guard actual == saved,
                      unchanged(after, try attributes(link)) else { throw changed(path) }
            }
            if operation != .restore && !unchanged(before, after) {
                throw changed(path)
            }
            seen += 1
        }
        guard seen == records.count else {
            throw LinkPermissionsError("The tree is missing a symbolic link from the manifest.")
        }
    }

    private static func walk(root: URL,
                             visit: (Data, Int32, stat, Data) throws -> Void) throws {
        let rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard rootFD >= 0 else { throw systemError("open the link manifest root") }
        defer { close(rootFD) }
        let rootInfo = try attributes(rootFD)
        try walkDirectory(rootFD, prefix: Data(), before: rootInfo,
                          device: rootInfo.st_dev, visit: visit)
    }

    private static func walkDirectory(_ fd: Int32, prefix: Data, before: stat, device: dev_t,
                                      visit: (Data, Int32, stat, Data) throws -> Void) throws {
        // fdopendir takes ownership. Keep the original descriptor pinned
        // for the directory's identity checks and single-component opens.
        let scanFD = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard scanFD >= 0 else { throw systemError("duplicate the directory descriptor") }
        guard let directory = fdopendir(scanFD) else {
            let error = systemError("open the directory stream")
            close(scanFD)
            throw error
        }
        defer { closedir(directory) }

        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw systemError("read the directory stream") }
                break
            }
            let nameLength = Int(entry.pointee.d_namlen)
            guard nameLength > 0 && nameLength <= Int(NAME_MAX) else {
                throw LinkPermissionsError("Invalid directory entry name.")
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                Data(bytes: $0, count: nameLength)
            }
            if name == Data([0x2e]) || name == Data([0x2e, 0x2e]) { continue }
            guard validComponent(name) else { throw LinkPermissionsError("Invalid directory entry name.") }
            try withName(name) { component in
                let info = try attributes(fd, component)
                let kind = info.st_mode & S_IFMT
                var path = prefix
                if !path.isEmpty { path.append(0x2f) }
                path.append(name)
                // Refuse to publish a tree that silently excludes a mount or a
                // special file. A symbolic link itself stays on this device.
                guard info.st_dev == device else {
                    throw LinkPermissionsError("Archive a nested mount separately at \(display(path)).")
                }
                guard kind == S_IFDIR || kind == S_IFLNK || kind == S_IFREG else {
                    throw LinkPermissionsError("The archive cannot preserve the special file at \(display(path)).")
                }
                if kind == S_IFREG { return }
                guard path.count <= pathLimit else {
                    throw LinkPermissionsError("A symbolic link manifest path is too long.")
                }

                if kind == S_IFDIR {
                    let child = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard child >= 0 else { throw systemError("open the child directory") }
                    defer { close(child) }
                    guard unchanged(info, try attributes(child)) else { throw changed(path) }
                    try walkDirectory(child, prefix: path, before: info, device: device, visit: visit)
                    guard unchanged(info, try attributes(fd, component)) else { throw changed(path) }
                } else {
                    // This is one component relative to a pinned directory.
                    // O_SYMLINK opens the link inode, including dangling links.
                    let link = openat(fd, component, O_EVTONLY | O_SYMLINK | O_CLOEXEC)
                    guard link >= 0 else { throw systemError("open the symbolic link inode") }
                    defer { close(link) }
                    guard unchanged(info, try attributes(link)) else { throw changed(path) }
                    try visit(path, link, info, readText(link))
                    let current = try attributes(fd, component)
                    guard sameInode(info, current),
                          unchanged(current, try attributes(link)) else { throw changed(path) }
                }
            }
        }
        guard unchanged(before, try attributes(fd)) else { throw changed(prefix) }
    }

    private static func attributes(_ fd: Int32,
                                   _ component: UnsafePointer<CChar>? = nil) throws -> stat {
        var result = stat()
        let status: Int32
        if let component {
            status = fstatat(fd, component, &result, AT_SYMLINK_NOFOLLOW)
        } else {
            status = fstat(fd, &result)
        }
        guard status == 0 else { throw systemError("stat the symbolic link manifest entry") }
        return result
    }

    private static func sameInode(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_gen == b.st_gen
            && (a.st_mode & S_IFMT) == (b.st_mode & S_IFMT)
    }

    private static func unchanged(_ a: stat, _ b: stat) -> Bool {
        sameInode(a, b) && a.st_size == b.st_size && a.st_uid == b.st_uid
            && a.st_gid == b.st_gid && a.st_mode == b.st_mode && a.st_flags == b.st_flags
            && a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec
            && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
            && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec
            && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
    }

    private static func readText(_ fd: Int32) throws -> Data {
        var text = [CChar](repeating: 0, count: pathLimit + 1)
        let size = text.withUnsafeMutableBufferPointer {
            freadlink(fd, $0.baseAddress!, $0.count)
        }
        guard size >= 0 else { throw systemError("read the symbolic link text") }
        guard size > 0 && size <= pathLimit else {
            throw LinkPermissionsError("Invalid symbolic link text length.")
        }
        return text.withUnsafeBytes { Data($0.prefix(size)) }
    }

    private static func readRecord(_ fd: Int32, _ info: stat, _ text: Data) throws -> Record {
        let binary: Data
        if let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) {
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            binary = try aclBytes(acl)
            try withACL(binary) { _ in }
        } else {
            guard errno == ENOENT else { throw systemError("read the symbolic link ACL") }
            binary = Data()
        }
        return Record(text: text, uid: info.st_uid, gid: info.st_gid,
                      mode: info.st_mode & mode_t(modeMask), flags: info.st_flags, acl: binary)
    }

    private static func apply(_ record: Record, to fd: Int32, before: stat) throws {
        let initial = try readRecord(fd, before, record.text)
        if initial == record { return }
        // An extracted link can already be append-only or immutable.
        // The entire restore is still inside the caller's private staging tree.
        var flags = before.st_flags
        if flags & linkFlagLocks != 0 {
            flags &= ~linkFlagLocks
            guard fchflags(fd, flags) == 0 else {
                throw systemError("temporarily clear symbolic link protection flags")
            }
        }
        do {
            if initial.mode != record.mode {
                guard fchmod(fd, record.mode) == 0 else {
                    throw systemError("restore the symbolic link mode")
                }
            }
            if initial.acl != record.acl {
                if record.acl.isEmpty {
                    try removeACL(fd)
                } else {
                    try withACL(record.acl) { acl in
                        guard acl_set_fd_np(fd, acl, ACL_TYPE_EXTENDED) == 0 else {
                            throw systemError("restore the symbolic link ACL")
                        }
                    }
                }
            }
            if flags != record.flags {
                guard fchflags(fd, record.flags) == 0 else {
                    throw systemError("restore the symbolic link BSD flags")
                }
            }
        } catch {
            if flags != before.st_flags && fchflags(fd, before.st_flags) != 0 {
                let rollback = systemError("reinstate the extracted symbolic link protection flags")
                throw LinkPermissionsError("\(error.localizedDescription) \(rollback.localizedDescription)")
            }
            throw error
        }
    }

    private static func removeACL(_ fd: Int32) throws {
        // fsetattrlist uses a native kauth_filesec with the no-ACL sentinel.
        let referenceSize = MemoryLayout<attrreference_t>.size
        let size = referenceSize + aclEntries
        var buffer = [UInt32](repeating: 0, count: size / MemoryLayout<UInt32>.size)
        buffer[0] = UInt32(referenceSize)
        buffer[1] = UInt32(aclEntries)
        buffer[referenceSize / MemoryLayout<UInt32>.size] = UInt32(KAUTH_FILESEC_MAGIC)
        buffer[(referenceSize + aclCount) / MemoryLayout<UInt32>.size] = UInt32.max
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = UInt32(ATTR_CMN_EXTENDED_SECURITY)
        let status = buffer.withUnsafeMutableBytes {
            fsetattrlist(fd, &request, $0.baseAddress!, size, 0)
        }
        guard status == 0 else { throw systemError("remove the symbolic link ACL") }
    }

    private static func aclBytes(_ acl: acl_t) throws -> Data {
        let size = acl_size(acl)
        guard size >= aclEntries && size <= aclLimit else { throw invalidACL() }
        var bytes = Data(count: size)
        let copied = bytes.withUnsafeMutableBytes { acl_copy_ext($0.baseAddress!, acl, size) }
        guard copied == size else { throw systemError("serialize the symbolic link ACL") }
        return bytes
    }

    private static func withACL(_ bytes: Data, _ body: (acl_t) throws -> Void) throws {
        // acl_copy_int has no length argument. Check the header, count and
        // each entry before calling it, then require canonical re-encoding.
        guard bytes.count >= aclEntries, bytes.count <= aclLimit,
              word(bytes, 0) == UInt32(KAUTH_FILESEC_MAGIC),
              bytes[4..<filesecACL].allSatisfy({ $0 == 0 }) else { throw invalidACL() }
        let count = Int(word(bytes, aclCount))
        let flags = UInt32(KAUTH_ACL_FLAGS_PRIVATE | KAUTH_ACL_NO_INHERIT | KAUTH_ACL_DEFER_INHERIT)
        guard count <= Int(ACL_MAX_ENTRIES), bytes.count == aclEntries + count * aceSize,
              word(bytes, aclFlags) & ~flags == 0 else { throw invalidACL() }
        let entryFlags = UInt32(KAUTH_ACE_KINDMASK | KAUTH_ACE_INHERITED | KAUTH_ACE_FILE_INHERIT
            | KAUTH_ACE_DIRECTORY_INHERIT | KAUTH_ACE_LIMIT_INHERIT | KAUTH_ACE_ONLY_INHERIT)
        let generic = UInt32(KAUTH_ACE_GENERIC_ALL | KAUTH_ACE_GENERIC_EXECUTE
            | KAUTH_ACE_GENERIC_WRITE | KAUTH_ACE_GENERIC_READ)
        let rights = [ACL_READ_DATA, ACL_WRITE_DATA, ACL_EXECUTE, ACL_DELETE, ACL_APPEND_DATA,
                      ACL_DELETE_CHILD, ACL_READ_ATTRIBUTES, ACL_WRITE_ATTRIBUTES,
                      ACL_READ_EXTATTRIBUTES, ACL_WRITE_EXTATTRIBUTES, ACL_READ_SECURITY,
                      ACL_WRITE_SECURITY, ACL_CHANGE_OWNER, ACL_SYNCHRONIZE].reduce(generic) {
            $0 | $1.rawValue
        }
        for index in 0..<count {
            let offset = aclEntries + index * aceSize
            let flag = word(bytes, offset + aceFlags)
            let kind = flag & UInt32(KAUTH_ACE_KINDMASK)
            guard kind == UInt32(KAUTH_ACE_PERMIT) || kind == UInt32(KAUTH_ACE_DENY),
                  flag & ~entryFlags == 0, word(bytes, offset + aceRights) & ~rights == 0,
                  bytes[offset..<(offset + aceFlags)].contains(where: { $0 != 0 }) else {
                throw invalidACL()
            }
        }
        // Use aligned storage for libc even when the manifest's ACL started
        // at an arbitrary offset in the archive.
        var aligned = [UInt32](repeating: 0, count: bytes.count / MemoryLayout<UInt32>.size)
        _ = aligned.withUnsafeMutableBytes { bytes.copyBytes(to: $0) }
        guard let acl = aligned.withUnsafeBytes({ acl_copy_int($0.baseAddress!) }) else { throw invalidACL() }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard acl_valid(acl) == 0, try aclBytes(acl) == bytes else { throw invalidACL() }
        try body(acl)
    }

    private static func readManifest(_ manifest: URL) throws -> [Data: Record] {
        let fd = open(manifest.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw systemError("open the link manifest") }
        let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let before = try attributes(fd)
        guard before.st_mode & S_IFMT == S_IFREG,
              before.st_size >= magic.count + 4, before.st_size <= manifestLimit else {
            throw invalidManifest()
        }
        var remaining = Int(before.st_size)
        func next(_ count: Int) throws -> Data {
            guard count <= remaining else { throw invalidManifest() }
            let bytes = try readExactly(stream, count)
            remaining -= count
            return bytes
        }
        guard try next(magic.count) == magic else { throw invalidManifest() }
        var records: [Data: Record] = [:]
        while true {
            let nameSize = Int(word(try next(4), 0))
            if nameSize == 0 { break }
            let header = try next(24)
            let textSize = Int(word(header, 0))
            let aclSize = Int(word(header, 4))
            let uid = word(header, 8)
            let gid = word(header, 12)
            let mode = word(header, 16)
            let flags = word(header, 20)
            guard nameSize <= pathLimit, textSize > 0 && textSize <= pathLimit, aclSize <= aclLimit,
                  mode & ~modeMask == 0, uid != UInt32.max, gid != UInt32.max else {
                throw invalidManifest()
            }
            let path = try next(nameSize)
            let text = try next(textSize)
            let acl = try next(aclSize)
            guard path.split(separator: 0x2f, omittingEmptySubsequences: false)
                .allSatisfy({ validComponent($0) }), !text.contains(0), records[path] == nil else {
                throw invalidManifest()
            }
            if !acl.isEmpty { try withACL(acl) { _ in } }
            records[path] = Record(text: text, uid: uid, gid: gid, mode: mode_t(mode),
                                   flags: flags, acl: acl)
        }
        guard remaining == 0, try stream.read(upToCount: 1)?.isEmpty ?? true,
              unchanged(before, try attributes(fd)) else { throw invalidManifest() }
        try stream.close()
        return records
    }

    private static func readExactly(_ stream: FileHandle, _ count: Int) throws -> Data {
        var bytes = Data()
        while bytes.count < count {
            guard let part = try stream.read(upToCount: count - bytes.count), !part.isEmpty else {
                throw invalidManifest()
            }
            bytes.append(part)
        }
        return bytes
    }

    private static func validComponent(_ name: Data) -> Bool {
        !name.isEmpty && name.count <= Int(NAME_MAX) && name != Data([0x2e])
            && name != Data([0x2e, 0x2e]) && !name.contains(0) && !name.contains(0x2f)
    }

    private static func withName<T>(_ name: Data, _ body: (UnsafePointer<CChar>) throws -> T) rethrows -> T {
        var terminated = name
        terminated.append(0)
        return try terminated.withUnsafeBytes {
            try body($0.baseAddress!.assumingMemoryBound(to: CChar.self))
        }
    }

    private static func appendWord(_ value: UInt32, to bytes: inout Data) {
        var encoded = value.bigEndian
        withUnsafeBytes(of: &encoded) { bytes.append(contentsOf: $0) }
    }

    private static func word(_ bytes: Data, _ offset: Int) -> UInt32 {
        bytes.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    private static func changed(_ path: Data) -> LinkPermissionsError {
        LinkPermissionsError("Symbolic link manifest mismatch at \(display(path)).")
    }

    private static func display(_ path: Data) -> String {
        let name = path.isEmpty ? "." : String(decoding: path, as: UTF8.self)
        return String(reflecting: name)
    }

    private static func invalidManifest() -> LinkPermissionsError {
        LinkPermissionsError("Invalid symbolic link permission manifest.")
    }

    private static func invalidACL() -> LinkPermissionsError {
        LinkPermissionsError("Invalid symbolic link access control list in the manifest.")
    }

    private static func systemError(_ operation: String) -> LinkPermissionsError {
        let code = errno
        return LinkPermissionsError("Could not \(operation) (\(String(cString: strerror(code)))).")
    }
}
