// SPDX-License-Identifier: CDDL-1.0
import Darwin
import Foundation

private struct ArchiveError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

// Apple Archive records native macOS ACLs, hard links and symlink metadata.
// Keep the manifest derived from the exact archive used for the restore.
enum MacArchive {
    private static let fields = "uid,gid,mod,flg,acl,xat,sh2"
    private static let tool = URL(fileURLWithPath: "/usr/bin/aa")

    private static func execute(_ arguments: [String]) throws {
        let task = Process()
        task.executableURL = tool
        task.arguments = arguments
        try task.run()
        task.waitUntilExit()
        guard task.terminationReason == .exit, task.terminationStatus == 0 else {
            throw ArchiveError("Apple Archive \(arguments.first ?? "") failed (\(task.terminationStatus)).")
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
        try execute(["convert", "-i", manifest.path, "-o", relative.path,
                     "-rename", root.lastPathComponent, ""])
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
        try execute(["extract", "-i", archive.path, "-d", result.path, "-no-ignore-eperm"])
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
        try execute(["verify", "-i", manifest.path, "-d", result.path, "-include-path", root.lastPathComponent,
                     "-include-path", links.lastPathComponent, "-x", "-no-ignore-eperm"])
        try MacLinkPermissions.restore(root: root, from: links)
        try MacLinkPermissions.verify(root: root, from: links)
        try FileManager.default.removeItem(at: links)
    }

    static func run(_ args: [String], isMountedOpenZFS: (statfs) -> Bool) throws {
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
        if isCreation { try checkDestinationOutside(parent, source: st) }
        let previousMask = umask(0o077)
        defer { umask(previousMask) }
        let parentFD = open(parent.path, O_SEARCH | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parentFD >= 0 else { throw ioError("Could not open destination parent", parent, errno) }
        defer { close(parentFD) }
        var fs = statfs()
        guard fstatfs(parentFD, &fs) == 0 else {
            throw ioError("Could not identify destination filesystem", parent, errno)
        }
        guard fstatat(parentFD, final.lastPathComponent, &st, AT_SYMLINK_NOFOLLOW) != 0 else {
            throw ioError("Destination already exists", final, EEXIST)
        }
        guard errno == ENOENT else { throw ioError("Could not inspect destination", final, errno) }
        let (stage, stageFD) = try workDirectory(in: parent, parentFD: parentFD)
        defer { close(stageFD) }
        let poolFD = isMountedOpenZFS(fs) ? stageFD : nil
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
    }
}
