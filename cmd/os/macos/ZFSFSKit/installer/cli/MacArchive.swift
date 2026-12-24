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

    private static func workDirectory(in parent: URL) throws -> URL {
        let url = parent.appendingPathComponent(".zfs-fskit-archive-" + UUID().uuidString)
        try makePrivateDirectory(url, in: parent)
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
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
            return url
        } catch {
            _ = rmdir(url.path)
            throw error
        }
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

    static func run(_ args: [String]) throws {
        guard args.count == 3, ["create", "restore"].contains(args[0]),
              !args[1].isEmpty, !args[2].isEmpty else {
            throw ArchiveError("Usage: zfs-fskit archive create SOURCE_DIR NEW_ARCHIVE | restore TRUSTED_ARCHIVE NEW_DIR")
        }
        let isCreation = args[0] == "create"
        let source = URL(fileURLWithPath: args[1]).standardizedFileURL
        let target = URL(fileURLWithPath: args[2]).standardizedFileURL
        guard !target.lastPathComponent.isEmpty, target.path != "/" else { throw POSIXError(.EINVAL) }
        let parent = target.deletingLastPathComponent().resolvingSymlinksInPath()
        let final = parent.appendingPathComponent(target.lastPathComponent)
        var st = stat()
        guard lstat(source.path, &st) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard st.st_mode & S_IFMT == (isCreation ? S_IFDIR : S_IFREG) else {
            throw ArchiveError("Select a source directory for create or a regular archive file for restore.")
        }
        let canonical = source.resolvingSymlinksInPath()
        if isCreation { try checkDestinationOutside(parent, source: st) }
        let previousMask = umask(0o077)
        defer { umask(previousMask) }
        guard lstat(final.path, &st) != 0, errno == ENOENT else { throw POSIXError(.EEXIST) }
        let stage = try workDirectory(in: parent)
        let manifest = stage.appendingPathComponent("manifest")
        // Publish the enclosing restore directory. The tree root itself can have
        // a delete-denying ACL or an immutable flag that forbids a rename.
        let result = stage.appendingPathComponent(isCreation ? "archive" : "restore")
        do {
            if isCreation {
                try create(from: canonical, archive: result, manifest: manifest, stage: stage)
                let fd = open(result.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
                guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                defer { close(fd) }
                guard fchmod(fd, 0o600) == 0, fstat(fd, &st) == 0,
                      st.st_mode & 0o7777 == 0o600, st.st_uid == geteuid() else {
                    throw ArchiveError("The archive must have owner-only read/write access.")
                }
                guard fsync(fd) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            } else {
                try restore(from: canonical, into: result, manifest: manifest, stage: stage)
            }
            if renameatx_np(AT_FDCWD, result.path, AT_FDCWD, final.path, UInt32(RENAME_EXCL)) != 0 {
                let code = errno
                // Use a hard link to publish a regular file exclusively on
                // filesystems without exclusive rename.
                guard isCreation && code == ENOTSUP else { throw POSIXError(.init(rawValue: code) ?? .EIO) }
                guard link(result.path, final.path) == 0, unlink(result.path) == 0 else {
                    throw POSIXError(.init(rawValue: errno) ?? .EIO)
                }
            }
        } catch {
            // Preserve a partial tree and any restored protection flags for inspection.
            throw ArchiveError("\(error.localizedDescription) Staging directory: \(stage.path)")
        }
        try FileManager.default.removeItem(at: manifest)
        guard rmdir(stage.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }
}
