// SPDX-License-Identifier: CDDL-1.0
import AppleArchive
import Darwin
import Foundation
import MacArchiveACL
import System

private struct ArchiveError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

// Apple Archive records native macOS ACLs, hard links and symlink metadata.
// Keep the manifest derived from the exact archive used for the restore.
enum MacArchive {
    private static let fields = "uid,gid,mod,flg,mtm,ctm,acl,xat,sh2"
    private static let protectionFlags = UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND)
    private static let aclBlobLimit = 1024 * 1024

    private static func execute(_ arguments: [String]) throws {
        // Foundation Process normalizes argv as paths. Manifest selectors need
        // the exact Unicode bytes recorded in the archive.
        let task = try runForeground("/usr/bin/aa", arguments, capture: false)
        guard task.status == 0 else {
            throw ArchiveError("Apple Archive \(arguments.first ?? "") failed (\(task.status)).")
        }
    }

    private static func makePrivateDirectory(_ url: URL, in parent: URL) throws {
        var mode: mode_t = 0o700
        if pathconf(parent.path, _PC_EXTENDED_SECURITY_NP) == 0 {
            guard mkdir(url.path, mode) == 0 else {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            return
        }
        // Suppress inherited grants at creation, before opening the directory.
        guard let security = filesec_init() else { throw POSIXError(.ENOMEM) }
        defer { filesec_free(security) }
        guard let acl = acl_init(0) else { throw POSIXError(.ENOMEM) }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var flags: acl_flagset_t?
        var emptyACL = acl
        guard acl_get_flagset_np(UnsafeMutableRawPointer(acl), &flags) == 0,
              acl_add_flag_np(flags, ACL_FLAG_NO_INHERIT) == 0,
              filesec_set_property(security, FILESEC_ACL, &emptyACL) == 0,
              filesec_set_property(security, FILESEC_MODE, &mode) == 0,
              mkdirx_np(url.path, security) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
    }

    private static func workDirectory(in parent: URL, parentFD: Int32) throws -> (URL, Int32) {
        let url = parent.appendingPathComponent(".zfs-fskit-archive-" + UUID().uuidString)
        try makePrivateDirectory(url, in: parent)
        let fd = openat(parentFD, url.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        do {
            if let unexpected = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) {
                acl_free(UnsafeMutableRawPointer(unexpected))
                throw ArchiveError("The staging directory inherited an access control list.")
            } else if errno != ENOENT && errno != ENOTSUP {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            var st = stat()
            guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_mode & 0o777 == 0o700 else {
                throw ArchiveError("A private staging directory is required.")
            }
            return (url, fd)
        } catch {
            close(fd)
            _ = unlinkat(parentFD, url.lastPathComponent, AT_REMOVEDIR)
            throw error
        }
    }

    private static func ioError(_ action: String, _ url: URL, _ code: Int32) -> ArchiveError {
        ArchiveError("\(action) at \(url.path): \(String(cString: strerror(code))).")
    }

    private static func physicalURL(_ url: URL, isDirectory: Bool) throws -> URL {
        let resolved = try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw ioError("Invalid path", url, EINVAL) }
            guard let resolved = realpath(path, nil) else {
                throw ioError("Could not resolve path", url, errno)
            }
            return resolved
        }
        defer { free(resolved) }
        // Foundation's standardization can turn /private/tmp back into /tmp.
        // Keep the physical path for O_NOFOLLOW_ANY opens by the link manifest.
        return URL(fileURLWithFileSystemRepresentation: resolved, isDirectory: isDirectory,
                   relativeTo: nil)
    }

    private static func sync(_ fd: Int32, _ url: URL) throws {
        var status: Int32
        repeat { status = fsync(fd) } while status == -1 && errno == EINTR
        guard status == 0 else { throw ioError("Could not synchronize", url, errno) }
    }

    private static func flushDevice(_ fd: Int32, _ url: URL) throws -> Bool {
        var status: Int32
        repeat { status = fcntl(fd, F_FULLFSYNC) } while status == -1 && errno == EINTR
        if status == 0 { return true }
        let code = errno
        // A filesystem can implement fsync without the device flush command.
        if code == ENOTSUP || code == ENOTTY || code == EINVAL { return false }
        throw ioError("Could not flush the device", url, code)
    }

    private static func flushPublication(_ fd: Int32, _ url: URL, poolFD: Int32?) throws -> Bool {
        guard let poolFD else { return try flushDevice(fd, url) }
        // The freshly created private stage and unpredictable nonce prevent a
        // cached or AppleDouble value from satisfying this exact receipt check.
        let nonce = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let key = "org.openzfsonosx.fskit.archive-sync-v1." + nonce
        let expected = Array(key.utf8)
        var receipt = [UInt8](repeating: 0, count: expected.count)
        var count: Int
        repeat {
            count = receipt.withUnsafeMutableBytes {
                fgetxattr(poolFD, key, $0.baseAddress, $0.count, 0, 0)
            }
        } while count < 0 && errno == EINTR
        guard count >= 0 else { throw ioError("Could not synchronize the mounted pool", url, errno) }
        guard count == expected.count, receipt == expected else {
            throw ArchiveError("Invalid synchronization receipt for the mounted pool at \(url.path).")
        }
        return true
    }

    private static func syncRestoreTree(_ url: URL) throws {
        var expected = stat()
        guard lstat(url.path, &expected) == 0 else { throw ioError("Could not inspect", url, errno) }
        let type = expected.st_mode & S_IFMT
        let flags: Int32
        switch type {
        case S_IFDIR: flags = O_RDONLY | O_NOFOLLOW | O_DIRECTORY
        case S_IFREG: flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK
        case S_IFLNK: flags = O_RDONLY | O_SYMLINK
        default: throw ArchiveError("Cannot synchronize an unsupported item at \(url.path).")
        }
        let fd = open(url.path, flags | O_CLOEXEC)
        guard fd >= 0 else { throw ioError("Could not open for synchronization", url, errno) }
        defer { close(fd) }
        var current = stat()
        guard fstat(fd, &current) == 0 else { throw ioError("Could not inspect", url, errno) }
        guard current.st_dev == expected.st_dev, current.st_ino == expected.st_ino,
              current.st_mode & S_IFMT == type else {
            throw ArchiveError("Staged item changed before synchronization at \(url.path).")
        }
        if type == S_IFDIR {
            for entry in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                try syncRestoreTree(entry)
            }
        }
        // Flush each inode after metadata restoration, then its parent entry.
        try sync(fd, url)
    }

    private static func checkDestinationOutside(_ parent: URL, source: stat) throws {
        // APFS can resolve different spellings to the same directory.
        var ancestor = parent
        while true {
            var current = stat()
            guard stat(ancestor.path, &current) == 0 else {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            if current.st_dev == source.st_dev && current.st_ino == source.st_ino {
                throw ArchiveError("Select a destination outside the source tree.")
            }
            if ancestor.path == "/" { return }
            ancestor.deleteLastPathComponent()
        }
    }

    private static func linkManifestName(for root: URL) -> String {
        let name = ".openzfs-fskit-links-v1"
        return root.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame ? name + "-alt" : name
    }

    private static func decode<T>(_ url: URL, _ body: (ArchiveStream) throws -> T) throws -> T {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ioError("Could not open Apple Archive stream", url, errno) }
        defer { close(fd) }
        return try ArchiveByteStream.withFileStream(fd: FileDescriptor(rawValue: fd), automaticClose: false) { input in
            try ArchiveByteStream.withDecompressionStream(readingFrom: input) { bytes in
                try ArchiveStream.withDecodeStream(readingFrom: bytes, body)
            }
        }
    }

    private static func archiveRootName(in manifest: URL) throws -> String {
        // The archive path can retain a different Unicode spelling from the URL.
        try decode(manifest) { stream in
            while let header = try stream.readHeader() {
                if header.entryType == .directory, let path = header.entryPath,
                   path.isRelative, path.components.count == 1, let name = path.lastComponent,
                   name.kind == .regular, let spelling = name.withPlatformString({ String(validatingCString: $0) }) {
                    return spelling
                }
            }
            throw ArchiveError("Apple Archive manifest has no top-level directory.")
        }
    }

    private static func deferredACL(in header: ArchiveHeader) -> Int? {
        guard header.entryType == .regularFile,
              header.field(forKey: ArchiveHeader.FieldKey("HLC")) != nil else { return nil }
        return header.fieldKey.firstIndex(of: ArchiveHeader.FieldKey("ACL"))
    }

    private static func relativePath(of header: ArchiveHeader) throws -> FilePath {
        guard let path = header.entryPath, path.isRelative, !path.components.isEmpty,
              path.components.allSatisfy({ $0.kind == .regular }) else {
            throw ArchiveError("Invalid metadata path in the Apple Archive manifest.")
        }
        return path
    }

    private static func extract(_ archive: URL, to result: URL) throws {
        let filter: ArchiveHeader.EntryFilter = { @Sendable message, _, data in
            if message == .extractAttributes, case .entryAttributes(let attrs) = data,
               let flags = attrs.flg {
                // Preserve compression and all unrelated flags in the native extractor.
                // Only flags that can obstruct later hard links and descendants are delayed.
                attrs.flg = flags & ~protectionFlags
            }
            return message == .extractFail ? .cancel : .ok
        }
        do {
            try decode(archive) { decoder in
                try ArchiveStream.withExtractStream(extractingTo: FilePath(result.path), selectUsing: filter,
                                                    flags: [.extractNoAutoDeduplicate, .extractNoAutoSparse]) { extractor in
                    _ = try ArchiveStream.process(readingFrom: decoder, writingTo: extractor,
                                                  selectUsing: { @Sendable message, _, data in
                        // Transfer the data and other metadata first. Replaying a shared
                        // ACL early can forbid attribute updates through another name.
                        if message == .processExclude, case .header(let header) = data,
                           let index = deferredACL(in: header) {
                            _ = header.remove(at: index)
                        }
                        return .ok
                    })
                }
            }
        } catch {
            throw ArchiveError("Apple Archive extraction failed at \(result.path). \(error.localizedDescription)")
        }
    }

    private static func applyDeferredACLs(from manifest: URL, in result: URL) throws {
        let directory = open(result.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard directory >= 0 else { throw ioError("Could not open staged restore", result, errno) }
        defer { close(directory) }
        let key = ArchiveHeader.FieldKey("ACL")
        try decode(manifest) { stream in
            while let header = try stream.readHeader() {
                guard let index = deferredACL(in: header) else { continue }
                guard case .blob(_, let size, _) = header[index], size <= aclBlobLimit else {
                    throw ArchiveError("Invalid hard-link ACL in the Apple Archive manifest.")
                }
                if size == 0 { continue }
                let path = try relativePath(of: header)
                let url = result.appendingPathComponent(path.string)
                var bytes = [UInt8](repeating: 0, count: Int(size))
                try bytes.withUnsafeMutableBytes { try stream.readBlob(key: key, into: $0) }
                try path.withPlatformString { component in
                    let fd = openat(directory, component, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
                    guard fd >= 0 else { throw ioError("Could not open archive hard link", url, errno) }
                    defer { close(fd) }
                    var opened = stat()
                    guard fstat(fd, &opened) == 0 else { throw ioError("Could not inspect archive hard link", url, errno) }
                    guard opened.st_mode & S_IFMT == S_IFREG else {
                        throw ArchiveError("Expected an archive hard link at \(url.path).")
                    }
                    // This path is inside the private, caller-owned staging tree.
                    let error = bytes.withUnsafeBufferPointer {
                        fskit_archive_apply_acl(result.path, component, $0.baseAddress, $0.count)
                    }
                    guard error == 0 else { throw ioError("Could not restore and verify hard-link ACL", url, error) }
                    var current = stat()
                    guard fstatat(directory, component, &current, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                          current.st_dev == opened.st_dev, current.st_ino == opened.st_ino,
                          current.st_gen == opened.st_gen, current.st_mode & S_IFMT == S_IFREG else {
                        throw ArchiveError("Archive hard link changed at \(url.path).")
                    }
                }
            }
        }
    }

    private static func applyProtectionFlags(from manifest: URL, in result: URL) throws {
        let directory = open(result.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard directory >= 0 else { throw ioError("Could not open staged restore", result, errno) }
        defer { close(directory) }
        let key = ArchiveHeader.FieldKey("FLG")
        try decode(manifest) { stream in
            while let header = try stream.readHeader() {
                guard let field = header.field(forKey: key) else { continue }
                guard case .uint(_, let value) = field, let saved = UInt32(exactly: value) else {
                    throw ArchiveError("Invalid BSD flags in the Apple Archive manifest.")
                }
                let deferred = saved & protectionFlags
                if deferred == 0 { continue }
                let path = try relativePath(of: header)
                let options: Int32
                let kind: mode_t
                switch header.entryType {
                case .regularFile: (options, kind) = (O_RDONLY | O_NONBLOCK, S_IFREG)
                case .directory: (options, kind) = (O_RDONLY | O_DIRECTORY, S_IFDIR)
                case .link: (options, kind) = (O_EVTONLY | O_SYMLINK, S_IFLNK)
                default: throw ArchiveError("Unsupported protected archive entry at \(path).")
                }
                let url = result.appendingPathComponent(path.string)
                let fd = path.withPlatformString { openat(directory, $0, options | O_NOFOLLOW_ANY | O_CLOEXEC) }
                guard fd >= 0 else { throw ioError("Could not open protected archive entry", url, errno) }
                defer { close(fd) }
                var current = stat()
                guard fstat(fd, &current) == 0 else { throw ioError("Could not inspect archive entry", url, errno) }
                let active = current.st_flags & protectionFlags
                guard current.st_mode & S_IFMT == kind, active == 0 || active == deferred else {
                    throw ArchiveError("Conflicting protected archive entry at \(url.path).")
                }
                if active == deferred { continue }
                let restoredFlags = current.st_flags | deferred
                guard fchflags(fd, restoredFlags) == 0 else {
                    throw ioError("Could not restore BSD protection flags", url, errno)
                }
                guard fstat(fd, &current) == 0 else { throw ioError("Could not verify BSD flags", url, errno) }
                guard current.st_flags == restoredFlags else {
                    throw ArchiveError("Restored BSD flags do not match at \(url.path).")
                }
            }
        }
    }

    private static func create(from root: URL, archive: URL, manifest: URL, stage: URL) throws {
        let metadata = stage.appendingPathComponent("metadata")
        try makePrivateDirectory(metadata, in: stage)
        let name = linkManifestName(for: root)
        let links = metadata.appendingPathComponent(name)
        try MacLinkPermissions.capture(root: root, to: links)
        try execute(["archive", "-x", "-D", root.path, "-o", archive.path,
                     "-include-field", fields, "-no-ignore-eperm"])
        try execute(["append", "-d", metadata.path, "-include-path", name, "-o", archive.path,
                     "-include-field", fields, "-no-ignore-eperm"])
        try execute(["convert", "-manifest", "-i", archive.path, "-o", manifest.path])
        // Verify from the source itself. Scanning its parent skips a source
        // that is a mount point, such as a whole external volume.
        let relative = stage.appendingPathComponent("source-manifest")
        let archivedName = try archiveRootName(in: manifest)
        try execute(["convert", "-i", manifest.path, "-o", relative.path,
                     "-rename", archivedName, ""])
        try execute(["verify", "-i", relative.path, "-d", root.path, "-x", "-no-ignore-eperm"])
        try execute(["verify", "-i", manifest.path, "-d", metadata.path, "-include-path", name,
                     "-no-ignore-eperm"])
        try MacLinkPermissions.verify(root: root, from: links)
        try FileManager.default.removeItem(at: relative)
        try FileManager.default.removeItem(at: links)
        guard rmdir(metadata.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    private static func restore(from archive: URL, into result: URL, manifest: URL, stage: URL) throws {
        try makePrivateDirectory(result, in: stage)
        try execute(["convert", "-manifest", "-i", archive.path, "-o", manifest.path])
        try extract(archive, to: result)
        let contents = try FileManager.default.contentsOfDirectory(at: result, includingPropertiesForKeys: nil)
        let roots = try contents.filter { url in
            var st = stat()
            guard lstat(url.path, &st) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            return (st.st_mode & S_IFMT) == S_IFDIR
        }
        guard contents.count == 2, roots.count == 1, let root = roots.first,
              let links = contents.first(where: { $0.lastPathComponent == linkManifestName(for: root) }) else {
            throw ArchiveError("Expected a ZFS FSKit archive containing a directory and its link permission record.")
        }
        var st = stat()
        guard lstat(links.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_nlink == 1 else {
            throw ArchiveError("Invalid link permission record.")
        }
        let archivedName = try archiveRootName(in: manifest)
        guard archivedName == root.lastPathComponent else {
            throw ArchiveError("Extracted directory does not match the archive manifest.")
        }
        try applyDeferredACLs(from: manifest, in: result)
        try applyProtectionFlags(from: manifest, in: result)
        try execute(["verify", "-i", manifest.path, "-d", result.path, "-include-path", archivedName,
                     "-include-path", links.lastPathComponent, "-x", "-no-ignore-eperm"])
        try MacLinkPermissions.restore(root: root, from: links)
        try MacLinkPermissions.verify(root: root, from: links)
        try FileManager.default.removeItem(at: links)
    }

    private static func requireOwnership(_ filesystem: statfs, at url: URL, purpose: String) throws {
        guard filesystem.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) == 0 else {
            throw ArchiveError("The \(purpose) volume ignores ownership at \(url.path). Enable ownership to preserve owners and groups.")
        }
    }

    private static func checkCaptureSource(_ source: URL, expected: stat, isMountedOpenZFS: (statfs) -> Bool) throws {
        let fd = open(source.path, O_SEARCH | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw ioError("Could not open source directory", source, errno) }
        defer { close(fd) }
        var current = stat()
        guard fstat(fd, &current) == 0 else { throw ioError("Could not inspect source directory", source, errno) }
        guard current.st_dev == expected.st_dev, current.st_ino == expected.st_ino else {
            throw ioError("Source directory changed", source, ESTALE)
        }
        var fs = statfs()
        guard fstatfs(fd, &fs) == 0 else { throw ioError("Could not identify source filesystem", source, errno) }
        try requireOwnership(fs, at: source, purpose: "source")
        guard !isMountedOpenZFS(fs) else {
            throw ArchiveError("The OpenZFS FSKit source at \(source.path) cannot expose native macOS ACLs. Choose the original on an ACL-capable volume.")
        }
        guard fpathconf(fd, _PC_EXTENDED_SECURITY_NP) == 1 else {
            throw ArchiveError("Native macOS ACLs are unavailable on the source volume at \(source.path). Choose the original on an ACL-capable volume.")
        }
    }

    static func run(_ args: [String], isMountedOpenZFS: (statfs) -> Bool) throws -> Bool {
        guard args.count == 3, ["create", "restore"].contains(args[0]),
              !args[1].isEmpty, !args[2].isEmpty else {
            throw ArchiveError("Usage: zfs-fskit archive create SOURCE_DIR NEW_ARCHIVE | restore TRUSTED_ARCHIVE NEW_DIR")
        }
        let isCreation = args[0] == "create"
        let source = URL(fileURLWithPath: args[1]).standardizedFileURL
        let target = URL(fileURLWithPath: args[2]).standardizedFileURL
        guard !target.lastPathComponent.isEmpty, target.path != "/" else { throw POSIXError(.EINVAL) }
        let parent = try physicalURL(target.deletingLastPathComponent(), isDirectory: true)
        let final = parent.appendingPathComponent(target.lastPathComponent)
        var st = stat()
        guard lstat(source.path, &st) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard st.st_mode & S_IFMT == (isCreation ? S_IFDIR : S_IFREG) else {
            throw ArchiveError("Select a source directory for create or a regular archive file for restore.")
        }
        let canonical = try physicalURL(source, isDirectory: isCreation)
        if isCreation {
            try checkCaptureSource(canonical, expected: st, isMountedOpenZFS: isMountedOpenZFS)
            try checkDestinationOutside(parent, source: st)
        }
        let previousMask = umask(0o077)
        defer { umask(previousMask) }
        let parentFD = open(parent.path, O_SEARCH | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parentFD >= 0 else { throw ioError("Could not open destination parent", parent, errno) }
        defer { close(parentFD) }
        var fs = statfs()
        guard fstatfs(parentFD, &fs) == 0 else {
            throw ioError("Could not identify destination filesystem", parent, errno)
        }
        let poolDestination = isMountedOpenZFS(fs)
        if !isCreation {
            try requireOwnership(fs, at: parent, purpose: "restore destination")
            guard !poolDestination, fpathconf(parentFD, _PC_EXTENDED_SECURITY_NP) == 1 else {
                throw ArchiveError("The restore destination at \(parent.path) does not support native macOS ACLs. Choose an ACL-capable volume.")
            }
        }
        guard fstatat(parentFD, final.lastPathComponent, &st, AT_SYMLINK_NOFOLLOW) != 0 else {
            throw ioError("Destination already exists", final, EEXIST)
        }
        guard errno == ENOENT else { throw ioError("Could not inspect destination", final, errno) }
        let (stage, stageFD) = try workDirectory(in: parent, parentFD: parentFD)
        defer { close(stageFD) }
        let poolFD = poolDestination ? stageFD : nil
        let manifest = stage.appendingPathComponent("manifest")
        // Publish the enclosing restore directory. The tree root itself can have
        // a delete-denying ACL or an immutable flag that forbids a rename.
        let result = stage.appendingPathComponent(isCreation ? "archive" : "restore")
        var archiveFD: Int32?
        defer { if let archiveFD { close(archiveFD) } }
        var published = false
        let fullFlushBeforePublish: Bool
        let fullFlushAfterPublish: Bool
        var stagingLinkError: ArchiveError?
        do {
            if isCreation {
                try create(from: canonical, archive: result, manifest: manifest, stage: stage)
                let fd = openat(stageFD, result.lastPathComponent, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
                guard fd >= 0 else { throw ioError("Could not open staged archive", result, errno) }
                archiveFD = fd
                guard fchmod(fd, 0o600) == 0, fstat(fd, &st) == 0,
                      st.st_mode & 0o7777 == 0o600, st.st_uid == geteuid() else {
                    throw ArchiveError("The archive must have owner-only read/write access.")
                }
                try sync(fd, result)
            } else {
                try restore(from: canonical, into: result, manifest: manifest, stage: stage)
                try syncRestoreTree(result)
            }
            try sync(stageFD, stage)
            fullFlushBeforePublish = try flushPublication(stageFD, stage, poolFD: poolFD)
            let resultName = result.lastPathComponent
            let finalName = final.lastPathComponent
            if renameatx_np(stageFD, resultName, parentFD, finalName, UInt32(RENAME_EXCL)) != 0 {
                let code = errno
                // Use a hard link to publish a regular file exclusively on
                // filesystems without exclusive rename.
                guard let archiveFD, code == ENOTSUP else {
                    throw ioError("Could not publish", final, code)
                }
                guard linkat(stageFD, resultName, parentFD, finalName, 0) == 0 else {
                    throw ioError("Could not publish", final, errno)
                }
                published = true
                if unlinkat(stageFD, resultName, 0) != 0 {
                    stagingLinkError = ioError("Could not remove staging link", result, errno)
                }
                try sync(archiveFD, final)
            }
            published = true
            // A cross-directory rename modifies both directories.
            try sync(stageFD, stage)
            try sync(parentFD, parent)
            fullFlushAfterPublish = try flushPublication(parentFD, parent, poolFD: poolFD)
        } catch {
            // Preserve a partial tree and any restored protection flags for inspection.
            if published {
                throw ArchiveError("\(error.localizedDescription) Published at \(final.path). Durability could not be confirmed. Staging directory: \(stage.path)")
            }
            throw ArchiveError("\(error.localizedDescription) Staging directory: \(stage.path)")
        }
        if !fullFlushBeforePublish || !fullFlushAfterPublish {
            let message = "Published and synchronized at \(final.path). The destination does not support a full device flush.\n"
            FileHandle.standardError.write(Data(message.utf8))
        }
        do {
            if let stagingLinkError { throw stagingLinkError }
            guard unlinkat(stageFD, manifest.lastPathComponent, 0) == 0 else {
                throw ioError("Could not remove staging manifest", manifest, errno)
            }
            guard unlinkat(parentFD, stage.lastPathComponent, AT_REMOVEDIR) == 0 else {
                throw ioError("Could not remove staging directory", stage, errno)
            }
        } catch {
            throw ArchiveError("\(error.localizedDescription) Published and synchronized at \(final.path). Staging directory: \(stage.path)")
        }
        return fullFlushBeforePublish && fullFlushAfterPublish
    }
}
