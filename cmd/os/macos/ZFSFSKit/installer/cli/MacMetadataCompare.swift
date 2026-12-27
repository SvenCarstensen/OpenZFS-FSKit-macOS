// SPDX-License-Identifier: CDDL-1.0

import Darwin
import Foundation
import MacArchiveACL

private enum CompareReadError: Error {
    case system(String, Int32)
    case changed(String)
    case unsupported(String)

    init(_ operation: String) {
        self = .system(operation, errno)
    }

    var report: (category: String, detail: String) {
        switch self {
        case let .system(operation, code):
            let category = [ENOTSUP, EOPNOTSUPP, ENOSYS, EFBIG].contains(code) ? "unsupported" : "error"
            return (category, "\(operation): \(String(cString: strerror(code))) (\(code))")
        case let .changed(operation): return ("error", "\(operation): entry changed or returned inconsistent data")
        case let .unsupported(reason): return ("unsupported", reason)
        }
    }
}

private struct CompareIdentity: Equatable, Hashable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
    }
}

private final class CompareFile {
    let fd: Int32

    init(_ fd: Int32, operation: String) throws {
        guard fd >= 0 else { throw CompareReadError(operation) }
        self.fd = fd
    }

    deinit { close(fd) }

    func attributes() throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw CompareReadError("stat") }
        return info
    }

    func attributes(of name: Data) throws -> stat {
        var info = stat()
        let status = withName(name) { fstatat(fd, $0, &info, AT_SYMLINK_NOFOLLOW) }
        guard status == 0 else { throw CompareReadError("stat") }
        return info
    }

    func child(_ name: Data, flags: Int32, matching info: stat) throws -> CompareFile {
        let file = try CompareFile(withName(name) { openat(fd, $0, flags | O_CLOEXEC) }, operation: "open")
        guard sameEntry(info, try file.attributes()) else { throw CompareReadError.changed("open") }
        return file
    }

    func names() throws -> Set<Data> {
        let scanFD = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard scanFD >= 0 else { throw CompareReadError("duplicate directory descriptor") }
        guard let directory = fdopendir(scanFD) else {
            let error = CompareReadError("open directory stream")
            close(scanFD)
            throw error
        }
        defer { closedir(directory) }

        var names: Set<Data> = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw CompareReadError("list directory") }
                return names
            }
            let count = Int(entry.pointee.d_namlen)
            guard (1...Int(NAME_MAX)).contains(count) else {
                throw CompareReadError.changed("list directory")
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { Data(bytes: $0, count: count) }
            if name == Data([46]) || name == Data([46, 46]) { continue }
            guard !name.contains(0), !name.contains(47), names.insert(name).inserted else {
                throw CompareReadError.changed("list directory")
            }
        }
    }

    func linkText() throws -> Data {
        var text = Data(count: Int(PATH_MAX) + 1)
        let count = text.withUnsafeMutableBytes { freadlink(fd, $0.baseAddress!, $0.count) }
        guard count >= 0 else { throw CompareReadError("readlink") }
        guard count > 0, count < text.count else { throw CompareReadError.changed("readlink") }
        return text.prefix(count)
    }

    func acl() throws -> Data? {
        errno = 0
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
            if errno == ENOENT { return nil }
            throw CompareReadError("read ACL")
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        let count = acl_size(acl)
        guard count > 0 else { throw CompareReadError("size ACL") }
        var bytes = Data(count: count)
        let copied = bytes.withUnsafeMutableBytes { acl_copy_ext($0.baseAddress!, acl, count) }
        guard copied == count else { throw CompareReadError("serialize ACL") }
        return bytes
    }

    func xattrNames() throws -> Set<Data> {
        let count = flistxattr(fd, nil, 0, 0)
        guard count >= 0 else { throw CompareReadError("list extended attributes") }
        if count == 0 { return [] }
        var bytes = try xattrBuffer(size: count)
        let actual = bytes.withUnsafeMutableBytes { flistxattr(fd, $0.baseAddress!, $0.count, 0) }
        guard actual >= 0 else { throw CompareReadError("list extended attributes") }
        guard actual == count, bytes.last == 0 else {
            throw CompareReadError.changed("list extended attributes")
        }
        return Set(bytes.split(separator: 0).map { Data($0) })
    }

    func xattrSize(_ name: Data) throws -> Int? {
        let count = withName(name) { fgetxattr(fd, $0, nil, 0, 0, 0) }
        if count >= 0 { return count }
        if errno == ENOATTR { return nil }
        throw CompareReadError("size extended attribute")
    }

    func xattr(_ name: Data) throws -> Data? {
        guard let count = try xattrSize(name) else { return nil }
        if count == 0 { return Data() }
        var bytes = try xattrBuffer(size: count)
        try bytes.withUnsafeMutableBytes { try readXattr(name, offset: 0, into: $0) }
        return bytes
    }

    func readXattr(_ name: Data, offset: UInt32, into bytes: UnsafeMutableRawBufferPointer) throws {
        let count = withName(name) { fgetxattr(fd, $0, bytes.baseAddress!, bytes.count, offset, 0) }
        guard count >= 0 else { throw CompareReadError("read extended attribute") }
        guard count == bytes.count else { throw CompareReadError.changed("read extended attribute") }
    }

    func read(offset: off_t, into bytes: UnsafeMutableRawBufferPointer) throws {
        var done = 0
        while done < bytes.count {
            let count = pread(fd, bytes.baseAddress!.advanced(by: done), bytes.count - done, offset + off_t(done))
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw CompareReadError("read file stream") }
            guard count > 0 else { throw CompareReadError.changed("read file stream") }
            done += count
        }
    }

    private func xattrBuffer(size: Int) throws -> Data {
        guard size <= 16 * 1024 * 1024 else { throw CompareReadError.unsupported("extended attribute or name list exceeds 16 MiB") }
        return Data(count: size)
    }
}

private func withName<T>(_ name: Data, _ body: (UnsafePointer<CChar>) -> T) -> T {
    var bytes = name
    bytes.append(0)
    return bytes.withUnsafeBytes { body($0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
}

private func displayName(_ name: Data) -> String {
    if let text = String(data: name, encoding: .utf8) { return String(reflecting: text) }
    return "hex:" + name.map { String(format: "%02x", $0) }.joined()
}

private func timeParts(_ value: timespec) -> (Int, Int) {
    (value.tv_sec, value.tv_nsec)
}

private func sameEntry(_ left: stat, _ right: stat) -> Bool {
    CompareIdentity(left) == CompareIdentity(right) && left.st_gen == right.st_gen &&
        left.st_mode & S_IFMT == right.st_mode & S_IFMT
}

private func unchanged(_ before: stat, _ after: stat) -> Bool {
    sameEntry(before, after) && before.st_size == after.st_size &&
        before.st_uid == after.st_uid && before.st_gid == after.st_gid && before.st_mode == after.st_mode &&
        before.st_flags == after.st_flags && before.st_nlink == after.st_nlink &&
        timeParts(before.st_ctimespec) == timeParts(after.st_ctimespec) &&
        timeParts(before.st_mtimespec) == timeParts(after.st_mtimespec) &&
        timeParts(before.st_birthtimespec) == timeParts(after.st_birthtimespec)
}

private struct CompareStream {
    let length: off_t
    let read: (off_t, UnsafeMutableRawBufferPointer) throws -> Void
}

private struct CompareRoot {
    let file: CompareFile
    let info: stat
    let aclUnavailable: String?
    let ownershipEnabled: Bool

    init(_ path: String, isOpenZFS: (statfs) -> Bool) throws {
        // Open the selected directory without traversing symlinks.
        var root = path
        while root.count > 1, root.last == "/" { root.removeLast() }
        file = try CompareFile(open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC),
                               operation: "open root \(String(reflecting: path))")
        info = try file.attributes()
        var fs = statfs()
        guard fstatfs(file.fd, &fs) == 0 else { throw CompareReadError("stat root filesystem") }
        ownershipEnabled = fs.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) == 0
        if isOpenZFS(fs) {
            aclUnavailable = "the OpenZFS FSKit mount cannot store or expose native ACLs"
        } else if fpathconf(file.fd, _PC_EXTENDED_SECURITY_NP) == 0 {
            aclUnavailable = "the filesystem does not support native ACLs"
        } else {
            aclUnavailable = nil
        }
    }

    func isInside(_ other: CompareRoot) throws -> Bool {
        let otherID = CompareIdentity(other.info)
        var current = file
        var identity = CompareIdentity(info)
        var visited: Set<CompareIdentity> = []
        while visited.insert(identity).inserted {
            if identity == otherID { return true }
            let parent = try CompareFile(openat(current.fd, "..", O_SEARCH | O_NOFOLLOW | O_CLOEXEC),
                                         operation: "open root ancestor")
            let parentID = CompareIdentity(try parent.attributes())
            if parentID == identity { return false }
            current = parent
            identity = parentID
        }
        throw CompareReadError.changed("walk root ancestors")
    }
}

final class MacMetadataCompare {
    private static let finderInfo = Data("com.apple.FinderInfo".utf8)
    private static let resourceFork = Data("com.apple.ResourceFork".utf8)
    private static let provenance = Data("com.apple.provenance".utf8)
    private static let nativeAttributeLimit = Int(UInt16.max)
    private static let nativeXattrs: Set<Data> = {
        var names: Set<Data> = []
        var index = 0
        while let name = fskit_native_xattr_name(index) {
            names.insert(Data(bytes: name, count: strlen(name)))
            index += 1
        }
        return names
    }()
    private static let blockSize = 1024 * 1024

    private struct Entry {
        let file: CompareFile
        let info: stat
        let parent: CompareFile?
        let name: Data

        var kind: mode_t { info.st_mode & S_IFMT }

        func dataFork() throws -> CompareStream {
            guard let parent else { throw CompareReadError.changed("open data fork") }
            let stream = try parent.child(name, flags: O_RDONLY | O_NOFOLLOW | O_NONBLOCK, matching: info)
            return CompareStream(length: info.st_size, read: stream.read)
        }

        func resourceFork() throws -> CompareStream? {
            let key = MacMetadataCompare.resourceFork
            let length: Int
            do {
                guard let count = try file.xattrSize(key) else { return nil }
                length = count
            } catch let CompareReadError.system(operation, code)
                        where [ENOTSUP, EOPNOTSUPP, ENOSYS, EFBIG, ERANGE].contains(code) {
                return try namedFork(fallback: .system(operation, code))
            }

            // The positioned xattr API has a 32-bit offset. A named stream also
            // avoids whole-value xattr limits when the filesystem exposes it.
            if UInt64(length) > UInt64(UInt32.max) {
                return try namedFork(fallback: .unsupported("resource fork exceeds the positioned xattr limit"))
            }
            if length > MacMetadataCompare.blockSize,
               let stream = try? namedFork(fallback: nil), stream.length == length {
                return stream
            }
            return CompareStream(length: off_t(length)) { offset, bytes in
                try self.file.readXattr(key, offset: UInt32(offset), into: bytes)
            }
        }

        private func namedFork(fallback: CompareReadError?) throws -> CompareStream? {
            guard kind == S_IFREG, let parent else {
                if let fallback { throw fallback }
                return nil
            }
            var forkPath = name
            forkPath.append(contentsOf: "/..namedfork/rsrc".utf8)
            let fd = withName(forkPath) {
                openat(parent.fd, $0, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            }
            guard fd >= 0 else {
                if let fallback { throw fallback }
                return nil
            }
            let stream = try CompareFile(fd, operation: "open named resource fork")
            let info = try stream.attributes()
            guard info.st_mode & S_IFMT == S_IFREG,
                  CompareIdentity(info) == CompareIdentity(self.info) else {
                throw CompareReadError.changed("open named resource fork")
            }
            return CompareStream(length: info.st_size, read: stream.read)
        }
    }

    private struct LinkTarget {
        let identity: CompareIdentity
        let path: Data
    }

    private let source: CompareRoot
    private let destination: CompareRoot
    private var sourceLinks: [CompareIdentity: LinkTarget] = [:]
    private var destinationLinks: [CompareIdentity: LinkTarget] = [:]
    private var sourceDirectories: Set<CompareIdentity> = []
    private var destinationDirectories: Set<CompareIdentity> = []
    private var compared = 0
    private var diagnostics = 0

    private init(source: CompareRoot, destination: CompareRoot) {
        self.source = source
        self.destination = destination
    }

    static let usage = "Usage: zfs-fskit compare SOURCE_DIR DESTINATION_DIR"

    static func run(_ paths: [String], isOpenZFS: (statfs) -> Bool) -> Int32 {
        if paths == ["--help"] || paths == ["-h"] {
            print(usage)
            return 0
        }
        guard paths.count == 2, !paths.contains("") else {
            print(usage)
            return 2
        }
        let source = openRoot(paths[0], side: "source", isOpenZFS: isOpenZFS)
        let destination = openRoot(paths[1], side: "destination", isOpenZFS: isOpenZFS)
        guard let source, let destination else { return 1 }

        do {
            if try source.isInside(destination) || destination.isInside(source) {
                print("error\t\".\"\tentry\tselect two distinct, non-overlapping directory trees")
                return 1
            }
        } catch {
            print("error\t\".\"\tentry\t\(readFailure(error).detail)")
            return 1
        }

        for (side, root) in [("source", source), ("destination", destination)] {
            if let reason = root.aclUnavailable { print("ACL capability (\(side)): \(reason).") }
        }
        let comparison = MacMetadataCompare(source: source, destination: destination)
        for (side, root) in [("source", source), ("destination", destination)] where !root.ownershipEnabled {
            comparison.issue("unsupported", at: Data(), field: "ownership of all entries",
                             "\(side): macOS is ignoring ownership on this volume")
        }
        comparison.compare(
            Entry(file: source.file, info: source.info, parent: nil, name: Data()),
            Entry(file: destination.file, info: destination.info, parent: nil, name: Data()), at: Data()
        )
        print("Compared \(comparison.compared) path(s), \(comparison.diagnostics) issue(s).")
        if source.aclUnavailable != nil || destination.aclUnavailable != nil {
            print("For native permissions, use zfs-fskit archive create on the original and archive restore on an ACL-capable volume.")
        }
        return comparison.diagnostics == 0 ? 0 : 1
    }

    private static func openRoot(_ path: String, side: String, isOpenZFS: (statfs) -> Bool) -> CompareRoot? {
        do { return try CompareRoot(path, isOpenZFS: isOpenZFS) }
        catch {
            let failure = readFailure(error)
            let category: String
            if case CompareReadError.system(_, ENOENT) = error {
                category = "missing"
            } else {
                category = failure.category
            }
            print("\(category)\t\".\"\tentry\t\(side): \(failure.detail)")
            return nil
        }
    }

    private static func readFailure(_ error: Error) -> (category: String, detail: String) {
        (error as? CompareReadError)?.report ?? ("error", String(describing: error))
    }

    private func issue(_ category: String, at path: Data, field: String, _ detail: String) {
        diagnostics += 1
        print("\(category)\t\(path.isEmpty ? "\".\"" : displayName(path))\t\(field)\t\(detail)")
    }

    private func observe<T>(_ side: String, at path: Data, field: String, _ read: () throws -> T) -> T? {
        do { return try read() }
        catch {
            let failure = Self.readFailure(error)
            issue(failure.category, at: path, field: field, "\(side): \(failure.detail)")
            return nil
        }
    }

    private func value<T: Equatable>(_ a: T, _ b: T, field: String, at path: Data) {
        if a != b { issue("different", at: path, field: field, "source \(a), destination \(b)") }
    }

    private func bytes(_ a: Data?, _ b: Data?, field: String, at path: Data) {
        if a == b { return }
        if a == nil || b == nil {
            issue("missing", at: path, field: field, a == nil ? "source" : "destination")
        } else {
            issue("different", at: path, field: field, "values differ")
        }
    }

    private func stream(_ a: CompareStream?, _ b: CompareStream?, field: String, at path: Data) {
        guard let a, let b else {
            if (a == nil) != (b == nil) {
                issue("missing", at: path, field: field, a == nil ? "source" : "destination")
            }
            return
        }
        guard a.length == b.length else {
            value(a.length, b.length, field: field + " length", at: path)
            return
        }
        guard a.length >= 0 else {
            issue("error", at: path, field: field, "negative stream length")
            return
        }
        let capacity = Int(min(a.length, off_t(Self.blockSize)))
        var left = Data(count: capacity)
        var right = Data(count: capacity)
        var offset: off_t = 0
        while offset < a.length {
            let count = Int(min(a.length - offset, off_t(capacity)))
            let readA: Void? = observe("source", at: path, field: field) {
                try left.withUnsafeMutableBytes { try a.read(offset, UnsafeMutableRawBufferPointer(rebasing: $0[..<count])) }
            }
            let readB: Void? = observe("destination", at: path, field: field) {
                try right.withUnsafeMutableBytes { try b.read(offset, UnsafeMutableRawBufferPointer(rebasing: $0[..<count])) }
            }
            guard readA != nil, readB != nil else { return }
            let comparison = left.withUnsafeBytes { a in
                right.withUnsafeBytes { b in memcmp(a.baseAddress!, b.baseAddress!, count) }
            }
            if comparison != 0 {
                issue("different", at: path, field: field, "bytes differ in block starting at \(offset)")
                return
            }
            offset += off_t(count)
        }
    }

    private func acl(_ a: Entry, _ b: Entry, at path: Data) {
        let left: Data?? = source.aclUnavailable == nil
            ? observe("source", at: path, field: "ACL", a.file.acl) : .some(nil)
        let right: Data?? = destination.aclUnavailable == nil
            ? observe("destination", at: path, field: "ACL", b.file.acl) : .some(nil)
        guard let left, let right else { return }
        if let reason = destination.aclUnavailable, left != nil {
            issue("unsupported", at: path, field: "ACL", "destination: \(reason)")
        } else if let reason = source.aclUnavailable, right != nil {
            issue("unsupported", at: path, field: "ACL", "source: \(reason)")
        } else {
            bytes(left, right, field: "ACL", at: path)
        }
    }

    private func xattrs(_ a: Entry, _ b: Entry, at path: Data) {
        let base: Set<Data> = [Self.finderInfo]
        let left = observe("source", at: path, field: "extended attribute names", a.file.xattrNames)
        let right = observe("destination", at: path, field: "extended attribute names", b.file.xattrNames)
        let names = base.union(left ?? []).union(right ?? []).subtracting([Self.resourceFork])
        for name in names.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            let field = displayName(name)
            let first = observe("source", at: path, field: field) {
                try listedXattr(left, name: name) { try a.file.xattr(name) }
            }
            let second = observe("destination", at: path, field: field) {
                try listedXattr(right, name: name) { try b.file.xattr(name) }
            }
            if let first, let second { bytes(first, second, field: field, at: path) }
        }
        // OpenZFS's native resource fork handler applies to regular files.
        // Enumerated forks on other entry types still get compared.
        let fork = Self.resourceFork
        if a.kind == S_IFREG || left?.contains(fork) == true || right?.contains(fork) == true {
            let field = "com.apple.ResourceFork"
            let first = observe("source", at: path, field: field) {
                try listedXattr(left, name: fork, a.resourceFork)
            }
            let second = observe("destination", at: path, field: field) {
                try listedXattr(right, name: fork, b.resourceFork)
            }
            if let first, let second { stream(first, second, field: field, at: path) }
        }
    }

    private func listedXattr<T>(_ names: Set<Data>?, name: Data, _ read: () throws -> T?) throws -> T? {
        let value = try read()
        if value == nil && names?.contains(name) == true {
            throw CompareReadError.changed("extended attribute disappeared after listing")
        }
        return value
    }

    private func hardlinks(_ a: stat, _ b: stat, at path: Data) {
        value(a.st_nlink, b.st_nlink, field: "hard-link count", at: path)
        guard a.st_nlink > 1 || b.st_nlink > 1 else { return }
        let left = CompareIdentity(a)
        let right = CompareIdentity(b)
        let previousA = sourceLinks[left]
        let previousB = destinationLinks[right]
        if let previousA, previousA.identity != right {
            issue("different", at: path, field: "hard-link topology",
                  "source shares an inode with \(displayName(previousA.path)) and destination uses separate inodes")
        }
        if let previousB, previousB.identity != left {
            issue("different", at: path, field: "hard-link topology",
                  "destination shares an inode with \(displayName(previousB.path)) and source uses separate inodes")
        }
        if previousA == nil { sourceLinks[left] = LinkTarget(identity: right, path: path) }
        if previousB == nil { destinationLinks[right] = LinkTarget(identity: left, path: path) }
    }

    private func verify(_ entry: Entry, side: String, at path: Data) {
        let _: Void? = observe(side, at: path, field: "entry") {
            guard unchanged(entry.info, try entry.file.attributes()) else {
                throw CompareReadError.changed("compare")
            }
            if let parent = entry.parent, !unchanged(entry.info, try parent.attributes(of: entry.name)) {
                throw CompareReadError.changed("compare")
            }
        }
    }

    private func compare(_ a: Entry, _ b: Entry, at path: Data) {
        compared += 1
        if source.ownershipEnabled && destination.ownershipEnabled {
            value(a.info.st_uid, b.info.st_uid, field: "UID", at: path)
            value(a.info.st_gid, b.info.st_gid, field: "GID", at: path)
        }
        value(String(a.info.st_mode & 0o7777, radix: 8), String(b.info.st_mode & 0o7777, radix: 8),
              field: "POSIX mode (octal)", at: path)
        value(String(a.info.st_flags, radix: 16), String(b.info.st_flags, radix: 16),
              field: "BSD flags (hex)", at: path)
        value(timestamp(a.info.st_mtimespec), timestamp(b.info.st_mtimespec), field: "modification time", at: path)
        value(timestamp(a.info.st_birthtimespec), timestamp(b.info.st_birthtimespec), field: "creation time", at: path)
        acl(a, b, at: path)
        xattrs(a, b, at: path)
        switch a.kind {
        case S_IFDIR:
            compareDirectory(a, b, at: path)
        case S_IFREG:
            hardlinks(a.info, b.info, at: path)
            let left = observe("source", at: path, field: "data fork", a.dataFork)
            let right = observe("destination", at: path, field: "data fork", b.dataFork)
            if let left, let right { stream(left, right, field: "data fork", at: path) }
        case S_IFLNK:
            hardlinks(a.info, b.info, at: path)
            let left = observe("source", at: path, field: "symlink target", a.file.linkText)
            let right = observe("destination", at: path, field: "symlink target", b.file.linkText)
            if let left, let right { bytes(left, right, field: "symlink target", at: path) }
        default: break
        }
        verify(a, side: "source", at: path)
        verify(b, side: "destination", at: path)
    }

    private func timestamp(_ time: timespec) -> String {
        "\(time.tv_sec).\(String(format: "%09d", Int32(time.tv_nsec)))"
    }

    private func compareDirectory(_ a: Entry, _ b: Entry, at path: Data) {
        let leftID = CompareIdentity(a.info)
        let rightID = CompareIdentity(b.info)
        guard !sourceDirectories.contains(leftID), !destinationDirectories.contains(rightID) else {
            issue("unsupported", at: path, field: "directory", "directory cycle prevents descendant comparison")
            return
        }
        sourceDirectories.insert(leftID)
        destinationDirectories.insert(rightID)
        defer {
            sourceDirectories.remove(leftID)
            destinationDirectories.remove(rightID)
        }
        let left = observe("source", at: path, field: "directory entries (including descendants)", a.file.names)
        let right = observe("destination", at: path, field: "directory entries (including descendants)", b.file.names)
        guard let left, let right else { return }

        for name in left.union(right).sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            var childPath = path
            if !childPath.isEmpty { childPath.append(47) }
            childPath.append(name)
            guard left.contains(name), right.contains(name) else {
                issue("missing", at: childPath, field: "entry (including any descendants)",
                      left.contains(name) ? "destination" : "source")
                continue
            }
            compareChild(name, sourceParent: a.file, destinationParent: b.file, at: childPath)
        }
    }

    private func compareChild(_ name: Data, sourceParent: CompareFile, destinationParent: CompareFile, at path: Data) {
        let left = observe("source", at: path, field: "entry") { try sourceParent.attributes(of: name) }
        let right = observe("destination", at: path, field: "entry") { try destinationParent.attributes(of: name) }
        guard let left, let right else { return }
        if left.st_dev != source.info.st_dev || right.st_dev != destination.info.st_dev {
            issue("unsupported", at: path, field: "entry", "nested mount prevents descendant comparison")
            return
        }
        let kind = left.st_mode & S_IFMT
        guard kind == right.st_mode & S_IFMT else {
            issue("different", at: path, field: "entry type", "different types prevent comparison of fields and descendants")
            return
        }
        let flags: Int32
        switch kind {
        case S_IFDIR: flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW
        case S_IFREG: flags = O_EVTONLY | O_NOFOLLOW | O_NONBLOCK
        case S_IFLNK: flags = O_EVTONLY | O_SYMLINK
        default:
            issue("unsupported", at: path, field: "entry type", "special file skipped")
            return
        }
        let field = kind == S_IFDIR ? "directory and its descendants" : "entry and its metadata"
        let first = observe("source", at: path, field: field) {
            try sourceParent.child(name, flags: flags, matching: left)
        }
        let second = observe("destination", at: path, field: field) {
            try destinationParent.child(name, flags: flags, matching: right)
        }
        guard let first, let second else { return }
        compare(Entry(file: first, info: left, parent: sourceParent, name: name),
                Entry(file: second, info: right, parent: destinationParent, name: name), at: path)
    }
}

// Inspect the original before copying it to an FSKit volume. Each hard-link
// name is inspected independently.
extension MacMetadataCompare {
    struct CopyAssessment: Encodable {
        var entries = 0
        var specialModes = 0
        var limitedFlags = 0
        var largeExtendedAttributes = 0
        var nonNativeExtendedAttributes = 0
        var systemManagedExtendedAttributes = 0
        var incompatibleExtendedAttributes = 0
        var oversizedNativeAttributeSets = 0
        var nativeACLs = 0
        var largeResourceForks = 0
        var differentOwners = 0
        var specialFiles = 0
        var unchecked = 0
        var examples: [String] = []
        let ownershipEnabled: Bool
        let aclReadable: Bool

        var hasLimitations: Bool {
            !ownershipEnabled || !aclReadable ||
                [specialModes, limitedFlags, largeExtendedAttributes, nonNativeExtendedAttributes,
                 incompatibleExtendedAttributes, oversizedNativeAttributeSets,
                 nativeACLs, largeResourceForks, differentOwners, specialFiles, unchecked].contains { $0 > 0 }
        }
    }

    static func assessCopy(_ path: String, gui: Bool, isOpenZFS: (statfs) -> Bool) throws -> Int32 {
        let root = try CompareRoot(path, isOpenZFS: isOpenZFS)
        errno = 0
        let aclSupport = fpathconf(root.file.fd, _PC_EXTENDED_SECURITY_NP)
        let aclReadable = aclSupport == 1 && root.aclUnavailable == nil
        var report = CopyAssessment(ownershipEnabled: root.ownershipEnabled, aclReadable: aclReadable)
        var ancestors = Set<CompareIdentity>()
        func issue(_ name: Data, _ detail: String) {
            let path = name.isEmpty ? "\".\"" : displayName(name)
            if gui {
                if report.examples.count < 8 && !report.examples.contains(path) { report.examples.append(path) }
            } else {
                print("\(path)\t\(detail)")
            }
        }
        func scan(_ entry: Entry, path: Data) throws {
            report.entries += 1
            if root.ownershipEnabled && (entry.info.st_uid != geteuid() || entry.info.st_gid != getegid()) {
                report.differentOwners += 1
                issue(path, "owner or group differs from the mounting user (source \(entry.info.st_uid):\(entry.info.st_gid), current user \(geteuid()):\(getegid()))")
            }
            let specialMode = entry.info.st_mode & (entry.kind == S_IFDIR ? 0o6000 : 0o7000)
            if specialMode != 0 {
                report.specialModes += 1
                issue(path, "special permission bits " + String(specialMode, radix: 8))
            }
            // Immutable and append-only flags need a separate final operation.
            let ordinaryFlags = UInt32(UF_HIDDEN | UF_NODUMP)
            if entry.info.st_flags & ~ordinaryFlags != 0 {
                report.limitedFlags += 1
                issue(path, "BSD flags require deferred restoration or are unsupported on the mount")
            }
            let names = try entry.file.xattrNames()
            // XDR list header and terminator, followed by byte-array pairs.
            // This excludes provenance and other inode attributes, which can require more space.
            var packedNativeBytes = 20
            func xdrAligned(_ size: Int) -> Int { (size + 3) & ~3 }
            for key in names where key != resourceFork {
                guard let count = try entry.file.xattrSize(key) else { throw CompareReadError.changed("extended attribute") }
                if !nativeXattrs.contains(key) {
                    report.nonNativeExtendedAttributes += 1
                    issue(path, "extended attribute \(displayName(key)) has no native storage on the mount")
                } else if key == provenance {
                    report.systemManagedExtendedAttributes += 1
                } else {
                    let name = xdrAligned("macos:".utf8.count + key.count)
                    packedNativeBytes += 20 + name + xdrAligned(min(count, 65536))
                }
                if count > 65536 {
                    report.largeExtendedAttributes += 1
                    issue(path, "extended attribute \(displayName(key)) exceeds 64 KiB")
                }
                if key == finderInfo && count != 32 {
                    report.incompatibleExtendedAttributes += 1
                    issue(path, "extended attribute \(displayName(key)) requires a 32-byte value")
                }
            }
            if packedNativeBytes > nativeAttributeLimit {
                report.oversizedNativeAttributeSets += 1
                issue(path, "native extended attributes cannot fit in the item's ZFS system attribute storage")
            }
            if aclReadable, try entry.file.acl() != nil {
                report.nativeACLs += 1
                issue(path, "native ACL")
            }
            if entry.kind != S_IFREG && names.contains(resourceFork) {
                report.incompatibleExtendedAttributes += 1
                issue(path, "the mount stores native resource forks only on regular files")
            } else if entry.kind == S_IFREG, let fork = try entry.resourceFork(), fork.length >= 262144 {
                report.largeResourceForks += 1
                issue(path, "resource fork of \(fork.length) bytes exceeds the tested limit of 262143 bytes")
            }
            if entry.kind == S_IFDIR {
                let identity = CompareIdentity(entry.info)
                guard ancestors.insert(identity).inserted else { throw CompareReadError.changed("directory cycle") }
                defer { ancestors.remove(identity) }
                for name in try entry.file.names() {
                    let childPath = path.isEmpty ? name : path + Data([47]) + name
                    do {
                        let info = try entry.file.attributes(of: name)
                        guard info.st_dev == root.info.st_dev else { throw CompareReadError.unsupported("nested mount") }
                        let flags: Int32
                        switch info.st_mode & S_IFMT {
                        case S_IFDIR: flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW
                        case S_IFREG: flags = O_EVTONLY | O_NOFOLLOW | O_NONBLOCK
                        case S_IFLNK: flags = O_EVTONLY | O_SYMLINK
                        default:
                            report.entries += 1
                            report.specialFiles += 1
                            issue(childPath, "special file cannot be copied as a filesystem entry or included in a verified .aar archive")
                            continue
                        }
                        let file = try entry.file.child(name, flags: flags, matching: info)
                        try scan(Entry(file: file, info: info, parent: entry.file, name: name), path: childPath)
                    } catch {
                        report.unchecked += 1
                        issue(childPath, "unchecked entry or subtree: \(readFailure(error).detail)")
                    }
                }
            }
            guard unchanged(entry.info, try entry.file.attributes()) else { throw CompareReadError.changed("scan") }
            if let parent = entry.parent, !sameEntry(entry.info, try parent.attributes(of: entry.name)) {
                throw CompareReadError.changed("directory entry")
            }
        }
        do {
            try scan(Entry(file: root.file, info: root.info, parent: nil, name: Data()), path: Data())
            guard sameEntry(root.info, try CompareRoot(path, isOpenZFS: isOpenZFS).info) else {
                throw CompareReadError.changed("selected root")
            }
        } catch {
            report.unchecked += 1
            issue(Data(), "unchecked entry or subtree: \(readFailure(error).detail)")
        }
        if gui {
            FileHandle.standardOutput.write(try JSONEncoder().encode(report))
            return 0
        }
        print("Scanned \(report.entries) entries; native ACLs \(report.nativeACLs), large resource forks \(report.largeResourceForks), different owners/groups \(report.differentOwners), special modes \(report.specialModes), entries with restricted BSD flags \(report.limitedFlags), large extended attributes \(report.largeExtendedAttributes), non-native extended attributes \(report.nonNativeExtendedAttributes), system-managed extended attributes \(report.systemManagedExtendedAttributes), incompatible extended attributes \(report.incompatibleExtendedAttributes), oversized native attribute sets \(report.oversizedNativeAttributeSets), special files \(report.specialFiles), unchecked entries or subtrees \(report.unchecked).")
        if !aclReadable { print("Native ACLs could not be assessed on this source volume.") }
        if !root.ownershipEnabled { print("macOS is ignoring ownership on this source volume.") }
        if report.systemManagedExtendedAttributes > 0 {
            print("macOS can supply its own com.apple.provenance value when copying a file. The scan counts these values separately.")
        }
        if report.specialFiles > 0 || report.unchecked > 0 {
            print("Inspect special files and inaccessible entries or subtrees before relying on a copy or archive.")
        }
        if report.hasLimitations {
            print("For supported files and metadata, archive the ownership-enabled original and compare a test restore on APFS.")
        } else {
            print("No known mount limits found in the inspected metadata. Use zfs-fskit compare after copying to verify what was transferred.")
        }
        return report.hasLimitations ? 1 : 0
    }
}
