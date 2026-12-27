// SPDX-License-Identifier: CDDL-1.0

import Darwin
import Foundation

private struct CLIError: Error {
    let message: String
    let status: Int32

    init(_ message: String, status: Int32 = 1) {
        self.message = message
        self.status = status
    }
}

private struct FileError: Error {
    let path: String
    let code: Int32

    init(_ path: String, code: Int32 = errno) {
        self.path = path
        self.code = code
    }
}

private func validPool(_ pool: String) -> Bool {
    pool.range(of: #"\A[A-Za-z][A-Za-z0-9_.-]{0,62}\z"#, options: .regularExpression) != nil &&
        !["mirror", "raidz", "draid", "spare", "log"].contains(pool)
}

private func memberUUID(_ value: String) -> String? {
    guard let uuid = UUID(uuidString: value), uuid.uuidString == value.uppercased(),
          uuid.uuidString != "00000000-0000-0000-0000-000000000000" else { return nil }
    return uuid.uuidString
}

private enum PoolLayout: String, Codable {
    case mirror = "MIRROR"
    case raidz1 = "RAIDZ1"
    case raidz2 = "RAIDZ2"
    case raidz3 = "RAIDZ3"

    var commandArgument: String { rawValue.lowercased() }
    var vdevType: String { self == .mirror ? "mirror" : "raidz" }

    var memberCounts: ClosedRange<Int> {
        switch self {
        case .mirror, .raidz1: 2...4
        case .raidz2: 3...4
        case .raidz3: 4...4
        }
    }
}

private func validatedMembers(_ values: [String], layout: PoolLayout?) throws -> [String] {
    let members = values.compactMap(memberUUID)
    guard (layout?.memberCounts ?? 4...4).contains(values.count), members.count == values.count,
          Set(members).count == values.count else {
        guard let layout else { throw CLIError("Vier verschiedene GPT-Partitions-UUIDs sind erforderlich.") }
        throw CLIError("Anzahl oder Eindeutigkeit der GPT-Partitions-UUIDs für \(layout.rawValue) ist ungültig.")
    }
    return members
}

private func poolMembers(_ args: ArraySlice<String>, usage: CLIError) throws -> (PoolLayout?, [String]) {
    if let argument = args.first, let layout = PoolLayout(rawValue: argument.uppercased()),
       argument == layout.commandArgument {
        guard layout.memberCounts.contains(args.count - 1) else { throw usage }
        return (layout, try validatedMembers(Array(args.dropFirst()), layout: layout))
    }
    guard args.count == 4 else { throw usage }
    return (nil, try validatedMembers(Array(args), layout: nil))
}

private func brokerSlots(_ members: [String]) -> [String] {
    members + Array(repeating: ".", count: 4 - members.count)
}

private func decimal(_ value: Substring) -> UInt64? {
    guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
    return UInt64(value)
}

private func validSize(_ size: Int64) -> Bool {
    size >= 64 * 1024 * 1024 && size.isMultiple(of: 4096)
}

private struct PoolRecord: Codable, Equatable {
    let pool: String
    let members: [String]
    let sizes: [Int64]
    let guid: String
    let layout: PoolLayout?

    private enum CodingKeys: String, CodingKey {
        case pool, members, sizes, guid, layout
    }

    init(pool: String, members: [String], sizes: [Int64], guid: String, layout: PoolLayout?) {
        self.pool = pool
        self.members = members
        self.sizes = sizes
        self.guid = guid
        self.layout = layout
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        pool = try fields.decode(String.self, forKey: .pool)
        members = try fields.decode([String].self, forKey: .members)
        sizes = try fields.decode([Int64].self, forKey: .sizes)
        guid = try fields.decode(String.self, forKey: .guid)
        layout = fields.contains(.layout) ? try fields.decode(PoolLayout.self, forKey: .layout) : nil
    }

    func checked(for name: String) throws -> PoolRecord {
        let members = try validatedMembers(members, layout: layout)
        guard validPool(name), pool == name, sizes.count == members.count, sizes.allSatisfy(validSize),
              let guid = decimal(guid[...]), guid != 0 else {
            throw CLIError("Ungültiger Poolname, ungültige GUID oder ungültige Partitionsgrößen in pool.json.")
        }
        return PoolRecord(pool: name, members: members, sizes: sizes, guid: String(guid), layout: layout)
    }
}

private struct PendingReplacement: Codable, Equatable {
    let original: PoolRecord
    let target: PoolRecord
    let slot: Int

    var oldUUID: String { original.members[slot] }
    var newUUID: String { target.members[slot] }
    var brokerArguments: [String] {
        [String(slot + 1), oldUUID, original.guid, String(original.sizes[slot])]
    }

    func checked(for name: String) throws -> PendingReplacement {
        let original = try original.checked(for: name)
        let target = try target.checked(for: name)
        guard original.members.indices.contains(slot), original.guid == target.guid,
              original.layout == target.layout, original.members.count == target.members.count,
              !original.members.contains(target.members[slot]), target.sizes[slot] >= original.sizes[slot],
              original.members.indices.filter({ original.members[$0] != target.members[$0] }) == [slot],
              original.sizes.indices.allSatisfy({ $0 == slot || original.sizes[$0] == target.sizes[$0] }) else {
            throw CLIError("Die Wiederanlaufdatei für \(name) enthält keinen gültigen Laufwerkstausch.")
        }
        return PendingReplacement(original: original, target: target, slot: slot)
    }
}

private struct PendingRename: Codable, Equatable {
    let original: PoolRecord
    let newName: String

    var target: PoolRecord {
        PoolRecord(pool: newName, members: original.members, sizes: original.sizes,
                   guid: original.guid, layout: original.layout)
    }

    func checked(in directory: String) throws -> PendingRename {
        guard validPool(newName), original.pool.lowercased() != newName.lowercased(),
              directory == original.pool || directory == newName else {
            throw CLIError("Ungültige Wiederanlaufdatei für die Umbenennung von \(directory).")
        }
        return PendingRename(original: try original.checked(for: original.pool), newName: newName)
    }
}

private final class Descriptor {
    let fd: Int32

    init(_ fd: Int32, path: String) throws {
        guard fd >= 0 else { throw FileError(path) }
        self.fd = fd
    }

    deinit { close(fd) }

    func info(_ path: String) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw FileError(path) }
        return info
    }
}

private struct PoolStore {
    let home: String
    private let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private let base = "OpenZFS-FSKit"
    private let config = "pool.json"
    private let pending = "replace-pending.json"
    private let renameJournal = "rename-pending.json"

    @discardableResult
    private func check(_ descriptor: Descriptor, name: String, file: Bool = false,
                       privateMode: mode_t? = nil) throws -> stat {
        let info = try descriptor.info(name)
        let type = file ? S_IFREG : S_IFDIR
        let mode = info.st_mode & 0o7777
        guard info.st_uid == getuid(), (info.st_mode & S_IFMT) == type,
              file ? info.st_nlink == 1 : true,
              privateMode.map({ $0 == mode }) ?? ((mode & 0o022) == 0) else {
            throw CLIError("Unsichere Eigentumsrechte, Zugriffsrechte oder Dateityp bei \(name).")
        }
        if file || privateMode != nil {
            errno = 0
            if let acl = acl_get_fd_np(descriptor.fd, ACL_TYPE_EXTENDED) {
                acl_free(UnsafeMutableRawPointer(acl))
                throw CLIError("\(name) darf keine erweiterte ACL haben.")
            }
            guard errno == ENOENT else { throw FileError(name) }
        }
        return info
    }

    private func directory(_ name: String, under parent: Descriptor, create: Bool,
                           privateMode: Bool) throws -> Descriptor {
        if create, mkdirat(parent.fd, name, 0o700) != 0, errno != EEXIST {
            throw FileError(name)
        }
        let dir = try Descriptor(openat(parent.fd, name, directoryFlags), path: name)
        try check(dir, name: name, privateMode: privateMode ? 0o700 : nil)
        return dir
    }

    private func baseDirectory(create: Bool = false) throws -> Descriptor {
        let homeFD = try Descriptor(open(home, (directoryFlags & ~O_NOFOLLOW) | O_NOFOLLOW_ANY), path: home)
        try check(homeFD, name: home)
        let library = try directory("Library", under: homeFD, create: create, privateMode: false)
        let support = try directory("Application Support", under: library, create: create, privateMode: false)
        return try directory(base, under: support, create: create, privateMode: true)
    }

    func names() throws -> [String] {
        let baseFD: Descriptor
        do { baseFD = try baseDirectory() }
        catch let error as FileError where error.code == ENOENT { return [] }
        return try entries(in: baseFD).filter { name in
            guard validPool(name) else { return false }
            let poolFD: Descriptor
            do {
                poolFD = try Descriptor(openat(baseFD.fd, name, directoryFlags), path: name)
            } catch let error as FileError where [ENOENT, ENOTDIR, ELOOP].contains(error.code) {
                return false
            }
            var info = stat()
            if fstatat(poolFD.fd, config, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                try check(poolFD, name: name, privateMode: 0o700)
                return true
            }
            guard errno == ENOENT else { throw FileError("\(name)/\(config)") }
            return false
        }.sorted()
    }

    private func entries(in baseFD: Descriptor) throws -> [String] {
        let fd = openat(baseFD.fd, ".", directoryFlags)
        guard fd >= 0 else { throw FileError(base) }
        guard let stream = fdopendir(fd) else {
            let error = FileError(base)
            close(fd)
            throw error
        }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw FileError(base) }
                return names
            }
            let name = stringFromCField(entry.pointee.d_name)
            names.append(name)
        }
    }

    func read(_ name: String) throws -> PoolRecord {
        try read(name, in: poolDirectory(name))
    }

    func liveCompression(_ name: String) throws -> CompressionStats? {
        let baseFD = try baseDirectory()
        let poolFD = try directory(name, under: baseFD, create: false, privateMode: true)
        let record = try read(name, in: poolFD)
        let menuFD = try directory(".menu", under: baseFD, create: false, privateMode: true)
        let filename = "\(name).json"
        let path = ".menu/\(filename)"
        let file = try Descriptor(openat(menuFD.fd, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC), path: path)
        let data = try readData(file, path: path, maxSize: 16 * 1024, privateMode: 0o600)
        return CompressionStats.live(in: data, guid: record.guid)
    }

    private func poolDirectory(_ name: String, create: Bool = false) throws -> Descriptor {
        let baseFD = try baseDirectory(create: create)
        return try directory(name, under: baseFD, create: create, privateMode: true)
    }

    func read(_ name: String, in poolFD: Descriptor, duringRename: Bool = false) throws -> PoolRecord {
        if !duringRename, try pendingRename(name, in: poolFD) != nil {
            throw CLIError("Für \(name) liegt eine offene Pool-Umbenennung vor.")
        }
        let path = "\(name)/\(config)"
        let file = try Descriptor(openat(poolFD.fd, config, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC), path: path)
        let record: PoolRecord = try decode(file, path: path, maxSize: 4096, privateMode: 0o600)
        return try record.checked(for: name)
    }

    func importRecord(from path: String) throws -> PoolRecord {
        var source = stat()
        guard lstat(path, &source) == 0 else { throw FileError(path) }
        guard (source.st_mode & S_IFMT) == S_IFREG else {
            throw CLIError("Für register-config ist eine reguläre Datei erforderlich: \(path)")
        }
        let flags = O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC
        let file = try Descriptor(open(path, flags), path: path)
        let record: PoolRecord = try decode(file, path: path, maxSize: 16 * 1024)
        return try record.checked(for: record.pool)
    }

    private func decode<Value: Decodable>(_ file: Descriptor, path: String, maxSize: Int,
                                           privateMode: mode_t? = nil) throws -> Value {
        let data = try readData(file, path: path, maxSize: maxSize, privateMode: privateMode)
        guard let value = try? JSONDecoder().decode(Value.self, from: data) else {
            throw CLIError("Ungültiges JSON in \(path).")
        }
        return value
    }

    private func readData(_ file: Descriptor, path: String, maxSize: Int, privateMode: mode_t?) throws -> Data {
        let info = try check(file, name: path, file: true, privateMode: privateMode)
        guard info.st_size <= maxSize else { throw CLIError("Die Datei ist größer als \(maxSize) Byte: \(path)") }
        let handle = FileHandle(fileDescriptor: file.fd, closeOnDealloc: false)
        defer { withExtendedLifetime(file) {} }
        guard let data = try handle.read(upToCount: maxSize + 1), data.count <= maxSize else {
            throw CLIError("Ungültiges JSON in \(path).")
        }
        return data
    }

    func write(_ record: PoolRecord) throws {
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        let poolFD = try poolDirectory(record.pool, create: true)
        try write(record, to: config, in: poolFD, exclusively: true)
    }

    func lockReplacement(_ name: String, shared: Bool) throws -> Descriptor {
        let poolFD: Descriptor
        do { poolFD = try poolDirectory(name) }
        catch let error as FileError where error.code == ENOENT {
            throw CLIError("\(name) ist auf diesem Mac nicht registriert.")
        }
        let mode = shared ? LOCK_SH : LOCK_EX
        guard flock(poolFD.fd, mode | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { throw CLIError("Für \(name) läuft bereits eine Pool-Operation.") }
            throw FileError(name)
        }
        return poolFD
    }

    func lockRegistrations(create: Bool = false) throws -> Descriptor {
        let baseFD = try baseDirectory(create: create)
        guard flock(baseFD.fd, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { throw CLIError("Die Pool-Registrierungen werden gerade geändert.") }
            throw FileError(base)
        }
        return baseFD
    }

    private func activityDirectory(create: Bool = false) throws -> Descriptor {
        try directory(".menu", under: baseDirectory(), create: create, privateMode: true)
    }

    func lockManualService(_ name: String) throws -> (directory: Descriptor, lock: Descriptor) {
        let directory = try activityDirectory(create: true)
        let path = name + ".lock"
        let flags = O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let lock = try Descriptor(openat(directory.fd, path, flags, 0o600), path: path)
        try check(lock, name: path, file: true, privateMode: 0o600)
        guard flock(lock.fd, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { throw CLIError("Für \(name) läuft bereits eine Pool-Operation.") }
            throw FileError(path)
        }
        return (directory, lock)
    }

    func markExportPending(_ record: PoolRecord, in directory: Descriptor) throws {
        try write(record.guid, to: "export-\(record.guid).pending", in: directory, exclusively: false, durable: true)
    }

    func clearExportPending(_ record: PoolRecord, in directory: Descriptor) throws {
        let path = "export-\(record.guid).pending"
        guard unlinkat(directory.fd, path, 0) == 0, fsync(directory.fd) == 0 else { throw FileError(path) }
    }

    func lockStartup() throws -> Descriptor {
        let directory = try activityDirectory(create: true)
        let name = ".startup.lock"
        let flags = O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let file = try Descriptor(openat(directory.fd, name, flags, 0o600), path: name)
        try check(file, name: name, file: true, privateMode: 0o600)
        guard flock(file.fd, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { throw CLIError("Die FSKit-Autostart-Konfiguration wird gerade geändert.") }
            throw FileError(name)
        }
        return file
    }

    func startupSelection() throws -> PoolRecord? {
        let name = ".startup-selection.json"
        let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let file: Descriptor
        do {
            let directory = try activityDirectory()
            file = try Descriptor(openat(directory.fd, name, flags), path: name)
        } catch let error as FileError where error.code == ENOENT { return nil }
        let selected: PoolRecord = try decode(file, path: name, maxSize: 16_384, privateMode: 0o600)
        return try selected.checked(for: selected.pool)
    }

    func pendingReplacement(_ name: String, in poolFD: Descriptor) throws -> PendingReplacement? {
        let path = "\(name)/\(pending)"
        let file: Descriptor
        do {
            file = try Descriptor(openat(poolFD.fd, pending, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC), path: path)
        } catch let error as FileError where error.code == ENOENT { return nil }
        let value: PendingReplacement = try decode(file, path: path, maxSize: 8192, privateMode: 0o600)
        return try value.checked(for: name)
    }

    func savePending(_ value: PendingReplacement, in poolFD: Descriptor) throws {
        try write(value, to: pending, in: poolFD, exclusively: true, durable: true)
    }

    func syncPending(in poolFD: Descriptor) throws {
        try syncFile(pending, in: poolFD)
    }

    private func syncFile(_ name: String, in poolFD: Descriptor) throws {
        let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let file = try Descriptor(openat(poolFD.fd, name, flags), path: name)
        try check(file, name: name, file: true, privateMode: 0o600)
        guard fsync(poolFD.fd) == 0, fcntl(file.fd, F_FULLFSYNC) == 0 else { throw FileError(name) }
    }

    func describedMembers(_ name: String) throws -> [String] {
        let poolFD = try poolDirectory(name)
        if let plan = try pendingRename(name, in: poolFD) { return plan.original.members }
        let record = try read(name, in: poolFD)
        return record.members + (try pendingReplacement(name, in: poolFD)?.target.members ?? [])
    }

    func pendingRename(_ name: String, in poolFD: Descriptor) throws -> PendingRename? {
        let path = "\(name)/\(renameJournal)"
        let file: Descriptor
        do {
            file = try Descriptor(openat(poolFD.fd, renameJournal, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC), path: path)
        } catch let error as FileError where error.code == ENOENT { return nil }
        let value: PendingRename = try decode(file, path: path, maxSize: 4096, privateMode: 0o600)
        return try value.checked(in: name)
    }

    func requireNoRenameConflict(_ name: String, members: [String], except: String? = nil) throws {
        let requested = Set(members)
        for directory in try names() where directory != except {
            let poolFD = try poolDirectory(directory)
            guard let plan = try pendingRename(directory, in: poolFD) else { continue }
            let reserved = [plan.original.pool.lowercased(), plan.newName.lowercased()]
            if reserved.contains(name.lowercased()) || !requested.isDisjoint(with: plan.original.members) {
                throw CLIError("Für \(plan.original.pool) liegt eine offene Umbenennung nach \(plan.newName) vor.")
            }
        }
    }

    func renameLocation(_ old: String, _ new: String, finalize: Bool, registry: Descriptor) throws -> String {
        let names = try entries(in: registry)
        guard !names.contains(where: { ($0.lowercased() == old.lowercased() && $0 != old) ||
                                      ($0.lowercased() == new.lowercased() && $0 != new) }) else {
            throw CLIError("Der alte oder neue Poolname kollidiert unabhängig von Groß- und Kleinschreibung.")
        }
        if finalize, !names.contains(old), names.contains(new) { return new }
        guard names.contains(old) else { throw CLIError("\(old) ist auf diesem Mac nicht registriert.") }
        try requireRenameDestination(new, in: registry)
        return old
    }

    private func requireRenameDestination(_ name: String, in registry: Descriptor) throws {
        guard try !entries(in: registry).contains(where: { $0.lowercased() == name.lowercased() }) else {
            throw CLIError("Der Name \(name) ist bereits im Registrierungsverzeichnis vorhanden.")
        }
    }

    func renameRecord(_ plan: PendingRename, at location: String, in poolFD: Descriptor) throws -> PoolRecord {
        try requireCurrentDirectory(location, poolFD)
        if location == plan.newName,
           let moved = try? read(plan.newName, in: poolFD, duringRename: true), moved == plan.target {
            return moved
        }
        let current = try read(plan.original.pool, in: poolFD, duringRename: true)
        guard current == plan.original else {
            throw CLIError("Die Registrierung von \(location) wurde während der Umbenennung geändert.")
        }
        return current
    }

    func prepareRename(_ plan: PendingRename, in poolFD: Descriptor, registry: Descriptor) throws {
        _ = try renameRecord(plan, at: plan.original.pool, in: poolFD)
        try requireRenameDestination(plan.newName, in: registry)
        if let pending = try pendingRename(plan.original.pool, in: poolFD) {
            guard pending == plan else {
                throw CLIError("Die Wiederanlaufdatei von \(plan.original.pool) wurde geändert.")
            }
            try syncFile(renameJournal, in: poolFD)
        } else {
            try write(plan, to: renameJournal, in: poolFD, exclusively: true, durable: true)
        }
    }

    func finishRename(_ plan: PendingRename, at location: String, in poolFD: Descriptor, registry: Descriptor) throws {
        let current = try renameRecord(plan, at: location, in: poolFD)
        guard try pendingRename(location, in: poolFD) == plan else {
            throw CLIError("Die Wiederanlaufdatei von \(location) wurde geändert.")
        }
        if location == plan.original.pool {
            // Move the journal with the only registration directory. A crash before
            // the record rewrite leaves both the original record and journal under the new name.
            try requireRenameDestination(plan.newName, in: registry)
            guard renameatx_np(registry.fd, location, registry.fd, plan.newName, UInt32(RENAME_EXCL)) == 0,
                  fsync(registry.fd) == 0 else { throw FileError(plan.newName) }
        }
        if current == plan.original {
            try write(plan.target, to: config, in: poolFD, exclusively: false, durable: true) {
                _ = try renameRecord(plan, at: plan.newName, in: poolFD)
            }
        }
        guard unlinkat(poolFD.fd, renameJournal, 0) == 0, fsync(poolFD.fd) == 0 else {
            throw FileError("\(plan.newName)/\(renameJournal)")
        }
    }

    func finishReplacement(_ value: PendingReplacement, in poolFD: Descriptor) throws {
        let name = value.original.pool
        try requireCurrentDirectory(name, poolFD)
        let current = try read(name, in: poolFD)
        guard try pendingReplacement(name, in: poolFD) == value, current == value.original || current == value.target else {
            throw CLIError("Die Registrierung von \(name) wurde während des Austauschs geändert.")
        }
        if current == value.original {
            try write(value.target, to: config, in: poolFD, exclusively: false, durable: true) {
                try requireCurrentRecord(value.original, in: poolFD)
            }
        }
        guard unlinkat(poolFD.fd, pending, 0) == 0, fsync(poolFD.fd) == 0 else {
            throw FileError("\(name)/\(pending)")
        }
    }

    func disable(_ record: PoolRecord, in poolFD: Descriptor) throws {
        try requireCurrentRecord(record, in: poolFD)
        let archived = "pool.destroyed-\(UUID().uuidString).json"
        guard renameatx_np(poolFD.fd, config, poolFD.fd, archived, UInt32(RENAME_EXCL)) == 0,
              fsync(poolFD.fd) == 0 else { throw FileError("\(record.pool)/\(config)") }
    }

    func requireCurrentRecord(_ record: PoolRecord, in poolFD: Descriptor) throws {
        try requireCurrentDirectory(record.pool, poolFD)
        guard try read(record.pool, in: poolFD) == record else {
            throw CLIError("Die Registrierung von \(record.pool) wurde während der Pool-Operation geändert.")
        }
    }

    private func requireCurrentDirectory(_ name: String, _ poolFD: Descriptor) throws {
        let original = try poolFD.info(name)
        let current = try poolDirectory(name).info(name)
        guard original.st_dev == current.st_dev, original.st_ino == current.st_ino else {
            throw CLIError("Das Registrierungsverzeichnis von \(name) wurde geändert.")
        }
    }

    private func write<Value: Encodable>(_ value: Value, to name: String, in poolFD: Descriptor,
                                         exclusively: Bool, durable: Bool = false, beforeRename: () throws -> Void = {}) throws {
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        let staging = ".pool-\(UUID().uuidString)"
        let createFlags = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW
        let fd = try Descriptor(openat(poolFD.fd, staging, createFlags, 0o600), path: staging)
        defer { unlinkat(poolFD.fd, staging, 0) }
        try check(fd, name: staging, file: true, privateMode: 0o600)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let handle = FileHandle(fileDescriptor: fd.fd, closeOnDealloc: false)
        defer { withExtendedLifetime(fd) {} }
        try handle.write(contentsOf: encoder.encode(value) + Data([10]))
        try handle.synchronize()
        try beforeRename()
        let result = exclusively
            ? renameatx_np(poolFD.fd, staging, poolFD.fd, name, UInt32(RENAME_EXCL))
            : renameat(poolFD.fd, staging, poolFD.fd, name)
        guard result == 0 else {
            if errno == EEXIST { throw CLIError("Der Pool ist bereits registriert oder hat einen offenen Austausch.") }
            throw FileError(name)
        }
        if durable {
            guard fsync(poolFD.fd) == 0, fcntl(fd.fd, F_FULLFSYNC) == 0 else { throw FileError(name) }
        }
    }
}

private func stringFromCField<T>(_ value: T) -> String {
    withUnsafeBytes(of: value) { bytes in
        String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
}

private struct Mount: Decodable {
    let source: String
    let type: String
    let path: String
    let flags: UInt32
    let extendedFlags: UInt32
    let blockSize: UInt32?
    let blocks: UInt64?
    let freeBlocks: UInt64?
    let availableBlocks: UInt64?

    var readOnly: Bool { flags & UInt32(MNT_RDONLY) != 0 }

    var usage: (used: UInt64, available: UInt64)? {
        guard let blockSize, blockSize > 0, let blocks, let freeBlocks, let availableBlocks,
              availableBlocks <= freeBlocks, freeBlocks <= blocks else { return nil }
        let used = (blocks - freeBlocks).multipliedReportingOverflow(by: UInt64(blockSize))
        let available = availableBlocks.multipliedReportingOverflow(by: UInt64(blockSize))
        guard !used.overflow, !available.overflow else { return nil }
        return (used.partialValue, available.partialValue)
    }

    private var isFSKit: Bool {
        extendedFlags & UInt32(MNT_EXT_FSKIT) != 0 && flags & UInt32(MNT_ROOTFS) == 0
    }

    // Archive and comparison identify the filesystem independently of the
    // pool names accepted by the registry and management commands.
    var isOpenZFS: Bool {
        isFSKit && (type == "zfs" || source.lowercased().hasPrefix("zfs://localhost/"))
    }

    var pool: String? {
        guard isFSKit else { return nil }
        if type == "zfs", validPool(source) { return source }
        guard source.lowercased().hasPrefix("zfs://localhost/"),
              let parts = URLComponents(string: source),
              parts.fragment == nil, parts.path.hasPrefix("/") else { return nil }
        if let query = parts.percentEncodedQuery {
            let prefix = "mount="
            guard query.hasPrefix(prefix) else { return nil }
            let raw = query.dropFirst(prefix.count)
            guard let token = UUID(uuidString: String(raw)), token.uuidString == raw else { return nil }
        }
        let name = String(parts.path.dropFirst())
        return validPool(name) ? name : nil
    }
}

private func mountFromStatFS(_ info: statfs) -> Mount {
    Mount(source: stringFromCField(info.f_mntfromname), type: stringFromCField(info.f_fstypename),
          path: stringFromCField(info.f_mntonname), flags: info.f_flags, extendedFlags: info.f_flags_ext,
          blockSize: info.f_bsize, blocks: info.f_blocks, freeBlocks: info.f_bfree,
          availableBlocks: info.f_bavail)
}

private struct BrokerStatus {
    let guid: UInt64
    let layout: PoolLayout
    let health: String
    let available: UInt64
    let used: UInt64
    let compression: CompressionStats?
    let output: String
    let healthy: Bool
    let healthySurvivors: Bool
    let completedScrub: Bool

    init(_ data: Data, pool: String, memberCount: Int) throws {
        guard let output = String(data: data, encoding: .utf8) else {
            throw CLIError("Die Statusausgabe für \(pool) ist ungültig.")
        }
        let outputLines = output.split(separator: "\n", omittingEmptySubsequences: false)
        let lines = outputLines.filter { !$0.isEmpty }
        let header = lines.first?.split(separator: " ") ?? []
        let root = lines.dropFirst().first?.split(separator: " ") ?? []
        let dataset = lines.last?.split(separator: " ") ?? []
        guard header.count == 3, header[0] == pool, header[1].hasPrefix("guid="),
              let guid = decimal(header[1].dropFirst(5)), guid != 0,
              let layout = PoolLayout(rawValue: String(header[2])),
              root.count >= 2, root[0] == "root", ["ONLINE", "DEGRADED", "UNHEALTHY"].contains(root[1]),
              dataset.count == 3, dataset[0] == "dataset", dataset[1].hasPrefix("available_bytes="),
              dataset[2].hasPrefix("used_bytes="), let available = decimal(dataset[1].dropFirst(16)),
              let used = decimal(dataset[2].dropFirst(11)) else {
            throw CLIError("Die Statusausgabe für \(pool) enthält keine gültige Pool-Identität oder Statistik.")
        }
        self.guid = guid
        self.layout = layout
        health = String(root[1])
        self.available = available
        self.used = used
        let rows = lines.dropFirst().dropLast().map { $0.split(separator: " ") }
        let compressionRows = rows.filter { $0.first == "compression" }
        if compressionRows.count == 1, let datasetIndex = outputLines.lastIndex(where: { !$0.isEmpty }), datasetIndex > 0 {
            compression = Self.parseCompression(outputLines[datasetIndex - 1].split(separator: " "))
        } else {
            compression = nil
        }
        self.output = compressionRows.isEmpty ? output :
            outputLines.filter { $0.split(separator: " ").first != "compression" }.joined(separator: "\n")
        let groups = rows.filter { $0.first == "raidz" || $0.first == "mirror" }
        let leaves = rows.filter { $0.first == "disk" }
        let healthyLeaves = leaves.filter { Self.clean($0, state: "ONLINE") && $0.count == 6 && $0[1] != "-" }
        let topologyMatches = groups.count == 1 && groups[0][0] == layout.vdevType && leaves.count == memberCount
        let uniqueHealthyLeaves = Set(healthyLeaves.map { $0[1] }).count
        healthy = topologyMatches && healthyLeaves.count == memberCount && uniqueHealthyLeaves == memberCount &&
            Self.clean(root, state: "ONLINE") && Self.clean(groups[0], state: "ONLINE")
        let missing = leaves.filter { $0.count == 6 && $0[1] == "-" && $0[2] == "UNAVAIL" }
        healthySurvivors = topologyMatches && missing.count == 1 && healthyLeaves.count == memberCount - 1 &&
            uniqueHealthyLeaves == memberCount - 1 &&
            Self.clean(root, state: "DEGRADED") && Self.clean(groups[0], state: "DEGRADED")
        let scans = rows.filter { $0.first == "scan" }
        completedScrub = scans.count == 1 && scans[0].count == 5 && scans[0][1] == "scrub" &&
            scans[0][2] == "finished" && scans[0][3] == "errors=0"
    }

    private static func parseCompression(_ row: [Substring]) -> CompressionStats? {
        let uncompressedKey = "uncompressed_bytes="
        let compressedKey = "compressed_bytes="
        guard row.count == 3, row[0] == "compression", row[1].hasPrefix(uncompressedKey), row[2].hasPrefix(compressedKey),
              let uncompressed = decimal(row[1].dropFirst(uncompressedKey.count)),
              let compressed = decimal(row[2].dropFirst(compressedKey.count)) else { return nil }
        return CompressionStats(uncompressedBytes: uncompressed, compressedBytes: compressed)
    }

    private static func clean(_ row: [Substring], state: Substring) -> Bool {
        row.count >= 5 && row[row.count - 4] == state && Array(row.suffix(3)) == ["read=0", "write=0", "checksum=0"]
    }
}

private struct CompressionReport {
    private static let locale = Locale(identifier: "en_US_POSIX")
    let stats: CompressionStats?

    private var ratio: String {
        stats.map { String(format: "%.2fx", locale: Self.locale, $0.ratio) } ?? "-"
    }

    private var savedBytes: String { stats.map { String($0.savedBytes) } ?? "-" }

    private var savedPercent: String {
        stats.map { String(format: "%.2f%%", locale: Self.locale, $0.savedPercent) } ?? "-"
    }

    var columns: String { "\(ratio)\t\(savedBytes)\t\(savedPercent)" }

    var datasetColumns: String {
        let uncompressed = stats.map { String($0.uncompressedBytes) } ?? "-"
        let compressed = stats.map { String($0.compressedBytes) } ?? "-"
        return "\(columns)\t\(uncompressed)\t\(compressed)"
    }

    var statusLine: String { "compression ratio=\(ratio) saved_bytes=\(savedBytes) saved_percent=\(savedPercent)" }
}

private struct InstalledTools {
    let app: URL
    let cliDirectory: URL
    private var serviceDirectory: URL {
        app.appendingPathComponent("Contents/Helpers/zfs-fskit-pool.app/Contents/MacOS")
    }

    init(home: String) {
        if let executable = Self.executableURL() {
            let parent = executable.deletingLastPathComponent()
            let helpers = parent.lastPathComponent == "FSKitCLI" ? parent.deletingLastPathComponent() : parent
            let contents = helpers.deletingLastPathComponent()
            let app = contents.deletingLastPathComponent()
            if helpers.lastPathComponent == "Helpers", contents.lastPathComponent == "Contents",
               app.pathExtension == "app" {
                self.app = app
                cliDirectory = parent
                return
            }
        }
        app = URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("Applications/ZFSFSKit.app").resolvingSymlinksInPath()
        let helpers = app.appendingPathComponent("Contents/Helpers")
        let dedicated = helpers.appendingPathComponent("FSKitCLI")
        cliDirectory = access(dedicated.appendingPathComponent("zfs-fskit-files").path, X_OK) == 0 ? dedicated : helpers
    }

    private static func executableURL() -> URL? {
        var size: UInt32 = UInt32(PATH_MAX)
        var path = [CChar](repeating: 0, count: Int(size))
        if _NSGetExecutablePath(&path, &size) != 0 {
            path = [CChar](repeating: 0, count: Int(size))
            guard _NSGetExecutablePath(&path, &size) == 0 else { return nil }
        }
        guard let executable = path.withUnsafeBufferPointer({ $0.baseAddress.flatMap(String.init(validatingCString:)) }) else { return nil }
        return URL(fileURLWithPath: executable).resolvingSymlinksInPath()
    }

    func url(for tool: String) throws -> URL {
        let url: URL
        switch tool {
        case "disks", "pool": url = serviceDirectory.appendingPathComponent("zfs-fskit-\(tool)")
        case "files": url = cliDirectory.appendingPathComponent("zfs-fskit-files")
        case "host": url = app.appendingPathComponent("Contents/MacOS/ZFSFSKitActivator")
        case "menu": url = app.appendingPathComponent("Contents/Helpers/OpenZFSMenu.app/Contents/MacOS/OpenZFSMenu")
        default: throw CLIError("Unbekanntes Werkzeug \(tool).", status: 2)
        }
        guard access(url.path, X_OK) == 0 else {
            throw CLIError("Das installierte Werkzeug fehlt oder ist nicht ausführbar. Erwartet wird \(url.path).")
        }
        return url
    }

    func exec(_ tool: String, arguments: [String]) throws -> Never {
        let path = try url(for: tool).path
        let args = ([path] + arguments).map { strdup($0) }
        defer { args.forEach { free($0) } }
        guard args.allSatisfy({ $0 != nil }) else { throw FileError(path, code: ENOMEM) }
        execv(path, args + [nil])
        throw FileError(path)
    }

}

private final class ServiceTermination: @unchecked Sendable {
    private let lock = NSLock()
    private var requested: Int32?
    private var child: Process?
    private let sources: [DispatchSourceSignal]
    private let previousHandlers: [(Int32, sig_t?)]

    init() {
        let signals = [SIGINT, SIGTERM]
        previousHandlers = signals.map { ($0, signal($0, SIG_IGN)) }
        sources = signals.map { DispatchSource.makeSignalSource(signal: $0) }
        for (number, source) in zip(signals, sources) {
            source.setEventHandler { [weak self] in self?.stop(number) }
            source.resume()
        }
    }

    deinit {
        sources.forEach { $0.cancel() }
        for (number, handler) in previousHandlers { signal(number, handler) }
    }

    func start(_ process: Process) throws {
        try lock.withLock {
            if let requested {
                throw CLIError("Der Pool-Dienst wurde abgebrochen.", status: 128 + requested)
            }
            try process.run()
            child = process
        }
    }

    func finished() {
        lock.withLock { child = nil }
    }

    private func stop(_ number: Int32) {
        lock.withLock {
            requested = number
            guard let child, child.isRunning else { return }
            let pid = child.processIdentifier
            // The service handles SIGTERM as a graceful export request.
            if pid > 1, getpgid(pid) == pid {
                _ = kill(-pid, SIGTERM)
            } else {
                child.terminate()
            }
        }
    }
}

private struct Runtime {
    let home: String
    let diskutil: String
    private let accessBroker: String

    init() throws {
#if TESTING
        let env = ProcessInfo.processInfo.environment
        guard let home = env["TERRACLI_TEST_HOME"], home.hasPrefix("/"),
              let accessBroker = env["TERRACLI_TEST_ACCESS_BROKER"], accessBroker.hasPrefix(home + "/"),
              let diskutil = env["TERRACLI_TEST_DISKUTIL"], diskutil.hasPrefix("/"), diskutil != "/usr/sbin/diskutil" else {
            throw CLIError("Die CLI-Testumgebung fehlt.")
        }
        self.home = home
        self.accessBroker = accessBroker
        self.diskutil = diskutil
#else
        guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else {
            throw CLIError("Das Benutzerverzeichnis konnte nicht ermittelt werden.")
        }
        home = String(cString: directory)
        accessBroker = "/Library/PrivilegedHelperTools/org.openzfsonosx.fskit.access/Helpers/zfs-fskit-pool.app/Contents/MacOS/zfs-fskit-disks"
        diskutil = "/usr/sbin/diskutil"
#endif
    }

    func mountedPools() throws -> [String: [Mount]] {
        let mounts: [Mount]
#if TESTING
        guard let json = ProcessInfo.processInfo.environment["TERRACLI_TEST_MOUNTS"] else {
            throw CLIError("Die synthetische Liste der Einhängungen fehlt.")
        }
        mounts = try JSONDecoder().decode([Mount].self, from: Data(json.utf8))
#else
        var entries: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&entries, MNT_NOWAIT)
        defer { free(entries) }
        guard count > 0, let entries else {
            throw CLIError("Die aktiven Einhängungen konnten nicht abgefragt werden.")
        }
        mounts = UnsafeBufferPointer(start: entries, count: Int(count)).map(mountFromStatFS)
#endif
        var pools: [String: [Mount]] = [:]
        for entry in mounts {
            if let name = entry.pool { pools[name, default: []].append(entry) }
        }
        return pools
    }

    private struct StartupJob: Decodable {
        let Label: String?
        let ProgramArguments: [String]
        let UserName: String?
        let GroupName: String?
    }

    private func startupJob(_ name: String) throws -> StartupJob? {
#if TESTING
        let path = "\(home)/\(name).plist"
        let owner = getuid()
#else
        let path = "/Library/LaunchDaemons/org.openzfsonosx.fskit.\(name).plist"
        let owner: uid_t = 0
#endif
        let file: Descriptor
        do {
            file = try Descriptor(open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC), path: path)
        } catch let error as FileError where error.code == ENOENT { return nil }
        let info = try file.info(path)
        let handle = FileHandle(fileDescriptor: file.fd, closeOnDealloc: false)
        defer { withExtendedLifetime(file) {} }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == owner, info.st_nlink == 1, info.st_mode & 0o022 == 0,
              info.st_size > 0, info.st_size <= 16_384,
              let data = try handle.read(upToCount: 16_385), data.count == info.st_size,
              let job = try? PropertyListDecoder().decode(StartupJob.self, from: data) else {
            throw CLIError("Die FSKit-Autostart-Registrierung konnte nicht sicher gelesen werden.")
        }
        return job
    }

    private func managedStartupConfigured() throws -> Bool {
        let label = "org.openzfsonosx.fskit.access"
        guard let listener = try startupJob("access"), listener.Label == label,
              listener.ProgramArguments == [accessBroker, "--access-listener", String(getuid())],
              let startup = try startupJob("access.start"), startup.Label == label + ".start",
              let entry = getpwuid(getuid()) else { return false }
        let user = String(cString: entry.pointee.pw_name)
        guard let group = getgrgid(entry.pointee.pw_gid) else { return false }
        let menu = URL(fileURLWithPath: home).resolvingSymlinksInPath()
            .appendingPathComponent("Applications/ZFSFSKit.app/Contents/Helpers/OpenZFSMenu.app/Contents/MacOS/OpenZFSMenu")
        return startup.ProgramArguments == [menu.path, "--boot-mount", "early", "--selected"] &&
            startup.UserName == user && startup.GroupName == String(cString: group.pointee.gr_name)
    }

    func requireNoStartupConflict(_ pool: String, guid: String? = nil, members: [String],
                                  renamingTo newName: String? = nil) throws {
        func check(_ bootPool: String, _ bootGUID: String, _ bootMembers: [String]) throws {
            let name = bootPool.lowercased()
            guard name != pool.lowercased(), name != newName?.lowercased(), bootGUID != guid,
                  Set(bootMembers).isDisjoint(with: members) else {
                throw CLIError("Deaktiviere den FSKit-Autostart für \(bootPool) vor diesem Vorgang.")
            }
        }
        if let legacy = try startupJob("boot") {
            let args = legacy.ProgramArguments
            guard args.count >= 5, validPool(args[3]), let guid = decimal(args[4][...]), guid != 0 else {
                throw CLIError("Die FSKit-Autostart-Registrierung konnte nicht sicher gelesen werden.")
            }
            try check(args[3], String(guid), args.dropFirst(5).compactMap(memberUUID))
        }
        if try managedStartupConfigured(), let selected = try PoolStore(home: home).startupSelection() {
            try check(selected.pool, selected.guid, selected.members)
        }
    }

    func run(_ path: String, arguments: [String], capture: Bool = true,
             termination: ServiceTermination? = nil) throws -> Data {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        task.standardInput = FileHandle.nullDevice
        task.standardError = FileHandle.standardError
        let pipe = Pipe()
        task.standardOutput = capture ? pipe : FileHandle.standardOutput
        if let termination { try termination.start(task) }
        else { try task.run() }
        defer { termination?.finished() }
        let data = capture ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
        task.waitUntilExit()
        if task.terminationReason == .uncaughtSignal {
            throw CLIError("\(task.executableURL?.lastPathComponent ?? path) wurde durch ein Signal beendet.",
                           status: 128 + task.terminationStatus)
        }
        guard task.terminationStatus == 0 else {
            throw CLIError("\(task.executableURL?.lastPathComponent ?? path) ist fehlgeschlagen (Status \(task.terminationStatus)).",
                           status: task.terminationStatus)
        }
        return data
    }

    func verifyForMount(host: URL) throws {
        try PoolServiceBuild.verifyForMount(host: host, broker: URL(fileURLWithPath: accessBroker)) {
            try run($0.path, arguments: $1)
        }
    }

    func runAccess(_ arguments: [String], host: URL, capture: Bool = true,
                   termination: ServiceTermination? = nil) throws -> Data {
        let unavailable = CLIError("Der ZFSFSKit-Datenträgerzugriff ist nicht verfügbar oder wurde abgelehnt. " +
                                   "Prüfe zfs-fskit access check und die einmalige Einrichtung im ZFSFSKit-Menü.",
                                   status: 125)
        var info = stat()
#if TESTING
        let owner = getuid()
#else
        let owner: uid_t = 0
#endif
        guard lstat(accessBroker, &info) == 0, info.st_uid == owner,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o022 == 0,
              access(accessBroker, X_OK) == 0 else { throw unavailable }
        guard PoolServiceBuild.matches(host: host, broker: URL(fileURLWithPath: accessBroker)) else {
            throw CLIError("Der geschützte Pool-Dienst passt nicht zur installierten ZFSFSKit-Version. " +
                           "Wähle im ZFSFSKit-Menü „Poolzugriff aktualisieren…“.",
                           status: 125)
        }
        do {
            return try run(accessBroker, arguments: ["--access"] + arguments, capture: capture,
                           termination: termination)
        } catch let error as CLIError {
            throw error.status == 125 ? unavailable : error
        } catch {
            throw unavailable
        }
    }

    func memberSizes(_ members: [String], absent: String? = nil) throws -> [Int64] {
        let data = try run(diskutil, arguments: ["list", "-plist"])
        let inventory = try PropertyListDecoder().decode(Inventory.self, from: data)
        var sizes: [String: Int64] = [:]
        var parents: Set<String> = []
        for disk in inventory.AllDisksAndPartitions {
            for part in disk.Partitions ?? [] {
                guard let raw = part.DiskUUID, let uuid = memberUUID(raw) else { continue }
                if uuid == absent { throw CLIError("Die ausgefallene GPT-Partition \(uuid) ist noch verbunden.") }
                guard members.contains(uuid) else { continue }
                guard disk.Content == "GUID_partition_scheme", sizes[uuid] == nil, parents.insert(disk.DeviceIdentifier).inserted,
                      let size = part.Size, validSize(size),
                      ["6A898CC3-1DD2-11B2-99A6-080020736631", "ZFS", "APPLE_ZFS"].contains(part.Content?.uppercased()) else {
                    throw CLIError("Widersprüchliche GPT-Partitionsdaten für \(uuid).")
                }
                sizes[uuid] = size
            }
        }
        return try members.map { uuid in
            guard let size = sizes[uuid] else { throw CLIError("Die GPT-Partition \(uuid) ist nicht vorhanden.") }
            return size
        }
    }
}

private struct Inventory: Decodable {
    struct Disk: Decodable {
        struct Partition: Decodable {
            let DiskUUID: String?
            let Size: Int64?
            let Content: String?
        }
        let DeviceIdentifier: String
        let Content: String?
        let Partitions: [Partition]?
    }
    let AllDisksAndPartitions: [Disk]
}

private struct Commands {
    let runtime: Runtime
    let tools: InstalledTools
    let store: PoolStore
    private let gui: Bool
    private let expectedRecord: PoolRecord?

    init(runtime: Runtime, gui: Bool, expectedRecord: PoolRecord?) {
        self.runtime = runtime
        tools = InstalledTools(home: runtime.home)
        store = PoolStore(home: runtime.home)
        self.gui = gui
        self.expectedRecord = expectedRecord
    }

    private func broker(_ operation: String, pool: String, members: [String],
                        options: [String] = [], extra: [String] = [], capture: Bool = true,
                        termination: ServiceTermination? = nil) throws -> Data {
        try runtime.runAccess(options + [operation, pool] + brokerSlots(members) + extra, host: tools.app,
                              capture: capture, termination: termination)
    }

    private func checkedStatus(_ data: Data, pool: String, memberCount: Int, layout: PoolLayout?,
                               expectedGUID: String? = nil) throws -> BrokerStatus {
        let status = try BrokerStatus(data, pool: pool, memberCount: memberCount)
        guard status.layout == (layout ?? .raidz1) else {
            throw CLIError("Das gelesene Layout stimmt nicht mit dem erwarteten Layout von \(pool) überein.")
        }
        if let expectedGUID, String(status.guid) != expectedGUID {
            throw CLIError("Die gelesene GUID stimmt nicht mit der gespeicherten GUID von \(pool) überein.")
        }
        return status
    }

    private func inspect(_ pool: String, members: [String], layout: PoolLayout?,
                         expectedGUID: String? = nil,
                         termination: ServiceTermination? = nil) throws -> BrokerStatus {
        try checkedStatus(broker("status", pool: pool, members: members,
                                 extra: expectedGUID.map { [$0] } ?? [], termination: termination), pool: pool,
                          memberCount: members.count, layout: layout, expectedGUID: expectedGUID)
    }

    private func inspect(_ record: PoolRecord) throws -> BrokerStatus {
        try inspect(record, members: record.members)
    }

    private func inspect(_ record: PoolRecord, members: [String]) throws -> BrokerStatus {
        try inspect(record.pool, members: members, layout: record.layout, expectedGUID: record.guid)
    }

    private func requireUnmounted(_ name: String, ignoringCase: Bool = false) throws {
        let mounted = try runtime.mountedPools()
        let pool = ignoringCase ? mounted.keys.first(where: { $0.lowercased() == name.lowercased() }) : name
        if let pool, let mounts = mounted[pool] {
            let paths = mounts.map(\.path).joined(separator: ", ")
            throw CLIError("\(name) ist über FSKit eingehängt (\(paths)). " +
                           "Hänge das Volume aus und beende den Pool-Dienst in ZFSFSKit, bevor du den Befehl wiederholst.")
        }
    }

    private func requireExpectedRecord(_ record: PoolRecord) throws {
        if let expectedRecord, expectedRecord != record {
            throw CLIError("Die Pool-Registrierung stimmt nicht mehr mit der Auswahl überein.")
        }
    }

    func register(_ args: [String]) throws {
        let usage = CLIError("Verwende zfs-fskit register POOL \(layoutArguments).", status: 2)
        guard let name = args.first, validPool(name) else { throw usage }
        let (layout, members) = try poolMembers(args.dropFirst(), usage: usage)
        try register(name: name, members: members, layout: layout)
    }

    func registerConfig(_ args: [String]) throws {
        guard args.count == 1 else {
            throw CLIError("Verwende zfs-fskit register-config DATEI.", status: 2)
        }
        let record = try store.importRecord(from: args[0])
        try register(name: record.pool, members: record.members, layout: record.layout, expected: record)
    }

    func registerCreated(_ args: [String]) throws {
        guard gui, let expectedRecord, args.isEmpty else {
            throw CLIError("Zur Wiederaufnahme fehlt die bestätigte Pool-Registrierung.", status: 2)
        }
        let name = expectedRecord.pool
        try requireUnmounted(name)
        let registry = try store.lockRegistrations(create: true)
        defer { withExtendedLifetime(registry) {} }
        let existing: PoolRecord?
        do {
            existing = try store.read(name)
        } catch let error as FileError where error.code == ENOENT {
            existing = nil
        }
        let poolFD: Descriptor?
        if let existing {
            try requireExpectedRecord(existing)
            let locked = try store.lockReplacement(name, shared: true)
            try store.requireCurrentRecord(existing, in: locked)
            guard try store.pendingReplacement(name, in: locked) == nil else {
                throw CLIError("Für \(name) liegt noch ein offener Laufwerkstausch vor.")
            }
            poolFD = locked
        } else {
            poolFD = nil
        }
        defer { withExtendedLifetime(poolFD) {} }
        try store.requireNoRenameConflict(name, members: expectedRecord.members)
        try requireUnclaimed(expectedRecord.members, except: name)
        guard try hasHealthyMembers(expectedRecord) else {
            throw CLIError("Zur Registrierung müssen alle ausgewählten Mitglieder mit erwarteter Größe und ONLINE ohne Gerätefehler vorliegen.")
        }
        try requireUnmounted(name)
        if let poolFD { try store.requireCurrentRecord(expectedRecord, in: poolFD) }
        else { try store.write(expectedRecord) }
        print("\(name) wurde lokal registriert (GUID \(expectedRecord.guid)).")
    }

    func inspectLocal(_ args: [String]) throws {
        guard args.count == 1, validPool(args[0]) else {
            throw CLIError("Verwende zfs-fskit inspect POOL.", status: 2)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try FileHandle.standardOutput.write(contentsOf: encoder.encode(record(args[0])) + Data([10]))
    }

    private func register(name: String, members: [String], layout: PoolLayout?, expected: PoolRecord? = nil) throws {
        try requireUnregistered(name)
        try requireUnmounted(name)
        let sizes = try runtime.memberSizes(members)
        let status: BrokerStatus
        if let expected {
            guard sizes == expected.sizes else {
                throw CLIError("Die GPT-Partitionsgrößen stimmen nicht mit der übertragenen Datei überein.")
            }
            status = try inspect(expected)
        } else {
            status = try inspect(name, members: members, layout: layout)
        }
        guard try runtime.memberSizes(members) == sizes else {
            throw CLIError("Die GPT-Partitionsgrößen haben sich während der Prüfung geändert.")
        }
        let lock = try store.lockRegistrations(create: true)
        defer { withExtendedLifetime(lock) {} }
        try store.requireNoRenameConflict(name, members: members)
        try store.write(PoolRecord(pool: name, members: members, sizes: sizes, guid: String(status.guid), layout: layout))
        print("\(name) wurde lokal registriert (GUID \(status.guid)).")
    }

    private func requireUnregistered(_ name: String) throws {
        do {
            _ = try store.read(name)
            throw CLIError("\(name) ist bereits registriert.")
        } catch let error as FileError where error.code == ENOENT {
            // The final write also refuses to overwrite an existing registration.
        }
    }

    private func requireUnclaimed(_ members: [String], except: String? = nil) throws {
        let requested = Set(members)
        for name in try store.names() where name != except {
            if !requested.isDisjoint(with: try store.describedMembers(name)) {
                throw CLIError("Mindestens eine der angegebenen Partitionen gehört bereits zu \(name).")
            }
        }
    }

    func create(_ args: [String]) throws {
        let usage = CLIError("Verwende zfs-fskit zpool create POOL \(layoutArguments) --confirm-create.", status: 2)
        guard args.count >= 2, validPool(args[0]), args.last == "--confirm-create" else { throw usage }
        let name = args[0]
        let (layout, members) = try poolMembers(args.dropFirst().dropLast(), usage: usage)
        try requireUnmounted(name)
        let lock = try store.lockRegistrations(create: true)
        defer { withExtendedLifetime(lock) {} }
        try requireUnregistered(name)
        try store.requireNoRenameConflict(name, members: members)
        try requireUnclaimed(members)
        let startup = try store.lockStartup()
        defer { withExtendedLifetime(startup) {} }
        try runtime.requireNoStartupConflict(name, members: members)
        let sizes = try runtime.memberSizes(members)
        let operation = layout.map { "create-\($0.commandArgument)" } ?? "create"
        let output = try broker(operation, pool: name, members: members, options: ["--confirm-destroy"])
        let prefix = "OpenZFS-Created-GUID "
        let lines = String(decoding: output, as: UTF8.self).split(separator: "\n").filter { $0.hasPrefix(prefix) }
        guard lines.count == 1, let guid = decimal(lines[0].dropFirst(prefix.count)), guid != 0 else {
            throw CLIError("Die GUID des angelegten Pools konnte nicht eindeutig bestätigt werden.")
        }
        let receipt = PoolRecord(pool: name, members: members, sizes: sizes, guid: String(guid), layout: layout)
        do {
            let status = try inspect(receipt)
            guard status.healthy, try runtime.memberSizes(members) == sizes else {
                throw CLIError("Der angelegte Pool konnte nicht mit \(members.count) gesunden Mitgliedern bestätigt werden.")
            }
            try store.write(receipt)
        } catch {
            let encoded = try JSONEncoder().encode(receipt)
            try FileHandle.standardOutput.write(contentsOf: Data("OpenZFS-Create-Recovery ".utf8) + encoded + Data([10]))
            if !gui {
                writeNotice("Prüfe den angelegten Pool und nutze register zur Übernahme.")
            }
            reportError(error)
            throw CLIError("Der Pool wurde angelegt. Die lokale Registrierung steht aus.", status: 126)
        }
        print("\(name) wurde angelegt und lokal registriert.")
    }

    func rename(_ args: [String]) throws {
        let usage = CLIError("Verwende zfs-fskit zpool rename ALT NEU [--confirm-rename | --finalize | --gui-confirm-rename | --gui-finalize] mit der erwarteten GUID.", status: 2)
        guard args.count == 2 || args.count == 4, validPool(args[0]), validPool(args[1]),
              args[0].lowercased() != args[1].lowercased() else { throw usage }
        let old = args[0]
        let new = args[1]
        let mode = args.count == 4 ? args[2] : ""
        let finalize = mode == "--finalize" || mode == "--gui-finalize"
        let guiOption = mode == "--gui-confirm-rename" || mode == "--gui-finalize"
        var expectedGUID: String?
        if args.count == 4 {
            guard mode == "--confirm-rename" || finalize || guiOption, let guid = decimal(args[3][...]), guid != 0 else {
                throw usage
            }
            expectedGUID = String(guid)
        }

        try requireRenameUnmounted(old, new)
        let registry = try store.lockRegistrations()
        let location = try store.renameLocation(old, new, finalize: finalize, registry: registry)
        let poolFD = try store.lockReplacement(location, shared: mode.isEmpty)
        defer { withExtendedLifetime((registry, poolFD)) {} }
        guard try store.pendingReplacement(location, in: poolFD) == nil else {
            throw CLIError("Für \(location) liegt noch ein offener Laufwerkstausch vor.")
        }
        let plan: PendingRename
        if let pending = try store.pendingRename(location, in: poolFD) {
            guard pending.original.pool == old, pending.newName == new, expectedGUID == pending.original.guid else {
                throw CLIError("Für \(location) liegt eine offene Pool-Umbenennung mit abweichenden Angaben vor.")
            }
            plan = pending
        } else {
            guard !finalize else { throw CLIError("Es gibt keine passende Wiederanlaufdatei für die Umbenennung.") }
            plan = PendingRename(original: try store.read(old, in: poolFD), newName: new)
        }
        if let expectedGUID, expectedGUID != plan.original.guid {
            throw CLIError("Die bestätigte Pool-GUID stimmt nicht mit der Registrierung überein.")
        }
        try requireExpectedRecord(plan.original)
        _ = try store.renameRecord(plan, at: location, in: poolFD)
        let startup = try store.lockStartup()
        defer { withExtendedLifetime(startup) {} }
        try runtime.requireNoStartupConflict(old, guid: plan.original.guid, members: plan.original.members, renamingTo: new)
        try store.requireNoRenameConflict(new, members: plan.original.members, except: location)
        try requireUnclaimed(plan.original.members, except: location)
        if !finalize {
            try verifyRenamePool(plan.original)
            if mode.isEmpty {
                print("Umbenennung von \(old) nach \(new) geprüft (GUID \(plan.original.guid)).")
                print("Bestätige die Umbenennung mit --confirm-rename \(plan.original.guid).")
                return
            }
            try requireRenameUnmounted(old, new)
            try runtime.requireNoStartupConflict(old, guid: plan.original.guid, members: plan.original.members, renamingTo: new)
            try store.prepareRename(plan, in: poolFD, registry: registry)
        }

        do {
            if !finalize {
                _ = try broker("rename", pool: old, members: plan.original.members, options: ["--confirm-rename"],
                               extra: [plan.original.guid, new], capture: false)
            }
            try verifyRenamePool(plan.target)
            try requireRenameUnmounted(old, new)
            try runtime.requireNoStartupConflict(old, guid: plan.original.guid, members: plan.original.members, renamingTo: new)
            try store.finishRename(plan, at: location, in: poolFD, registry: registry)
        } catch {
            if !gui && !guiOption {
                writeNotice("Prüfe eine unterbrochene Umbenennung mit zpool rename \(old) \(new) --finalize \(plan.original.guid).")
            }
            throw error
        }
        print("\(old) wurde in \(new) umbenannt und die lokale Registrierung aktualisiert.")
    }

    private func requireRenameUnmounted(_ old: String, _ new: String) throws {
        try requireUnmounted(old, ignoringCase: true)
        try requireUnmounted(new, ignoringCase: true)
    }

    private func verifyRenamePool(_ record: PoolRecord) throws {
        guard try hasHealthyMembers(record) else {
            throw CLIError("Für die Umbenennung müssen alle registrierten Mitglieder mit erwarteter Größe und ONLINE ohne Gerätefehler vorliegen.")
        }
    }

    private func hasHealthyMembers(_ record: PoolRecord) throws -> Bool {
        try runtime.memberSizes(record.members) == record.sizes &&
            inspect(record).healthy &&
            runtime.memberSizes(record.members) == record.sizes
    }

    func destroy(_ args: [String]) throws {
        guard args.count == 3, validPool(args[0]), args[1] == "--confirm-destroy-pool",
              let guid = decimal(args[2][...]), guid != 0 else {
            throw CLIError("Verwende zfs-fskit zpool destroy POOL --confirm-destroy-pool EXPECTED_GUID.", status: 2)
        }
        let name = args[0]
        try requireUnmounted(name)
        let poolFD = try store.lockReplacement(name, shared: false)
        let lock = try store.lockRegistrations()
        defer { withExtendedLifetime((poolFD, lock)) {} }
        let record = try store.read(name, in: poolFD)
        try requireExpectedRecord(record)
        guard try store.pendingReplacement(name, in: poolFD) == nil else {
            throw CLIError("Für \(name) liegt noch ein offener Laufwerkstausch vor.")
        }
        guard String(guid) == record.guid else { throw CLIError("Die bestätigte Pool-GUID stimmt nicht mit der Registrierung überein.") }
        let startup = try store.lockStartup()
        defer { withExtendedLifetime(startup) {} }
        try runtime.requireNoStartupConflict(name, guid: record.guid, members: record.members)
        guard try runtime.memberSizes(record.members) == record.sizes, try inspect(record).healthy else {
            throw CLIError("Zum Löschen müssen alle registrierten Mitglieder mit erwarteter Größe und ONLINE ohne Gerätefehler vorliegen.")
        }
        try requireUnmounted(name)
        try store.requireCurrentRecord(record, in: poolFD)
        try runtime.requireNoStartupConflict(name, guid: record.guid, members: record.members)
        _ = try broker("destroy", pool: name, members: record.members, options: ["--confirm-destroy-pool"],
                       extra: [record.guid], capture: false)
        do { try store.disable(record, in: poolFD) }
        catch {
            writeNotice("Der Pool wurde gelöscht. Die lokale Registrierung konnte nicht deaktiviert werden.")
            throw error
        }
        print("\(name) wurde gelöscht und die lokale Registrierung archiviert.")
    }

    func replace(_ args: [String]) throws {
        guard (3...4).contains(args.count), validPool(args[0]), let old = memberUUID(args[1]),
              let new = memberUUID(args[2]), old != new else { throw replacementUsage }
        let mode = args.count == 4 ? args[3] : ""
        guard ["", "--confirm-replace", "--finalize"].contains(mode) else { throw replacementUsage }
        let name = args[0]
        try requireUnmounted(name)
        let poolFD = try store.lockReplacement(name, shared: mode.isEmpty)
        defer { withExtendedLifetime(poolFD) {} }
        let current = try store.read(name, in: poolFD)
        try requireExpectedRecord(current)
        let startup = try store.lockStartup()
        defer { withExtendedLifetime(startup) {} }
        try runtime.requireNoStartupConflict(name, guid: current.guid, members: current.members + [old, new])
        let pending = try store.pendingReplacement(name, in: poolFD)
        if let pending, pending.oldUUID != old || pending.newUUID != new {
            throw CLIError("Für \(name) liegt ein anderer offener Laufwerkstausch vor. Prüfe die Wiederanlaufdatei.")
        }
        if mode == "--finalize" {
            guard let pending, current == pending.original || current == pending.target else {
                throw CLIError("Es gibt keine passende Wiederanlaufdatei für die aktuelle Registrierung.")
            }
            try finalize(pending, in: poolFD)
            return
        }
        guard let slot = current.members.firstIndex(of: old), !current.members.contains(new) else {
            let nextStep = gui ? "" : " Nutze bei offenem Austausch --finalize."
            throw CLIError("Die alte GPT-UUID muss zur aktuellen Registrierung gehören. Die neue muss frei sein." + nextStep)
        }
        var targetMembers = current.members
        targetMembers[slot] = new
        let sizes = try runtime.memberSizes(targetMembers, absent: old)
        guard sizes[slot] >= current.sizes[slot] else {
            throw CLIError("Die Ersatzpartition ist zu klein. Erforderlich sind mindestens \(current.sizes[slot]) Byte.")
        }
        guard sizes.indices.allSatisfy({ $0 == slot || sizes[$0] == current.sizes[$0] }) else {
            throw CLIError("Die Partitionsgrößen der verbliebenen Mitglieder stimmen nicht mit der Registrierung überein.")
        }
        let target = PoolRecord(pool: name, members: targetMembers, sizes: sizes, guid: current.guid, layout: current.layout)
        let plan = try PendingReplacement(original: current, target: target, slot: slot).checked(for: name)
        guard pending == nil || pending == plan else {
            throw CLIError("Die aktuelle Gerätebelegung stimmt nicht mit dem offenen Laufwerkstausch überein.")
        }
        try requireUnclaimed([new], except: name)
        var scrubOnly = false
        if pending == nil {
            var surviving = current.members
            surviving[slot] = "-"
            guard try inspect(current, members: surviving).healthySurvivors else {
                throw CLIError("Der Pool muss genau ein fehlendes Mitglied haben. Alle verbliebenen Mitglieder müssen ONLINE und fehlerfrei sein.")
            }
        } else if let data = try pendingReplacementStatus(target) {
            // A successful status import verifies the complete native disk tree
            // against the supplied partition UUIDs. Reject conflicting status data.
            let status = try checkedStatus(data, pool: name, memberCount: targetMembers.count,
                                           layout: target.layout, expectedGUID: target.guid)
            guard status.healthy else {
                throw CLIError("Der Zielsatz muss vollständig ONLINE und ohne Gerätefehler sein.")
            }
            if status.completedScrub {
                let completion = "Der Wiederaufbau für \(name) ist geprüft."
                let nextStep = gui ? "" : " Nutze --finalize, um die lokale Registrierung zu aktualisieren."
                print(completion + nextStep)
                return
            }
            scrubOnly = true
        }
        if !scrubOnly {
            // A replacing tree can fail ordinary status import. Its complete
            // plan is verified by the broker before any rebuild is attempted.
            _ = try broker("plan-rebuild", pool: name, members: targetMembers, extra: plan.brokerArguments)
        }
        if mode.isEmpty {
            if scrubOnly {
                print("Der Laufwerkstausch für \(name) ist abgeschlossen. Der abschließende Scrub steht aus.")
                if !gui {
                    print("Führe denselben Aufruf mit --confirm-replace aus, um den Scrub zu starten.")
                }
            } else {
                print("Austauschplan für \(name) geprüft (Slot \(slot + 1), mindestens \(current.sizes[slot]) Byte).")
                if !gui {
                    let action = pending == nil ? "zu starten" : "fortzusetzen"
                    print("Führe denselben Aufruf mit --confirm-replace aus, um den Wiederaufbau \(action).")
                }
            }
            return
        }
        try requireUnmounted(name)
        do {
            let registry = try store.lockRegistrations()
            defer { withExtendedLifetime(registry) {} }
            try requireUnclaimed([new], except: name)
            try store.requireCurrentRecord(current, in: poolFD)
            guard try store.pendingReplacement(name, in: poolFD) == pending else {
                throw CLIError("Die Wiederanlaufdatei von \(name) wurde geändert.")
            }
            if pending == nil { try store.savePending(plan, in: poolFD) }
            else { try store.syncPending(in: poolFD) }
        }
        do {
            try runtime.requireNoStartupConflict(name, guid: current.guid, members: current.members + [old, new])
            if scrubOnly {
                try requireReplacementSizes(plan)
                _ = try broker("scrub-checked", pool: name, members: targetMembers,
                               extra: [target.guid], capture: false)
            } else {
                _ = try broker("rebuild", pool: name, members: targetMembers, options: ["--confirm-replace"],
                               extra: plan.brokerArguments, capture: false)
            }
            try finalize(plan, in: poolFD)
        } catch {
            if !gui {
                writeNotice("Die Wiederanlaufdatei bleibt erhalten. Prüfe den Austausch mit demselben Aufruf und --finalize.")
                writeNotice("Ein unterbrochener Wiederaufbau kann mit denselben UUIDs erneut geplant und bestätigt werden.")
            }
            throw error
        }
    }

    private func pendingReplacementStatus(_ record: PoolRecord) throws -> Data? {
        do {
            return try broker("status", pool: record.pool, members: record.members, extra: [record.guid])
        } catch let error as CLIError where error.status == 1 {
            // A replacing tree may require the dedicated plan probe.
            return nil
        }
    }

    private func requireReplacementSizes(_ plan: PendingReplacement) throws {
        guard try runtime.memberSizes(plan.target.members, absent: plan.oldUUID) == plan.target.sizes else {
            throw CLIError("Die ermittelten GPT-Partitionsgrößen stimmen nicht mit dem geprüften Austauschplan überein.")
        }
    }

    private func finalize(_ plan: PendingReplacement, in poolFD: Descriptor) throws {
        let name = plan.original.pool
        try requireReplacementSizes(plan)
        let status = try inspect(plan.target)
        guard status.healthy, status.completedScrub else {
            throw CLIError("Der Wiederaufbau ist noch nicht bestätigt. Erforderlich sind alle Mitglieder ONLINE ohne Gerätefehler und ein abgeschlossener fehlerfreier Scrub.")
        }
        try requireUnmounted(name)
        let registry = try store.lockRegistrations()
        defer { withExtendedLifetime(registry) {} }
        try requireUnclaimed([plan.newUUID], except: name)
        try store.finishReplacement(plan, in: poolFD)
        print("Der Wiederaufbau von \(name) wurde geprüft und die lokale Registrierung aktualisiert.")
    }

    func mountInstructions(_ args: [String]) throws {
        guard args.count == 1, validPool(args[0]) else {
            throw CLIError("Verwende zfs-fskit mount-instructions POOL.", status: 2)
        }
        let name = args[0]
        let record = try record(name)
        print("""
        Prüfe die einmalige Einrichtung und verbinde den Pool.
          zfs-fskit access check
          zfs-fskit mount \(name)

        Der Befehl zeigt nach dem Einhängen den Einhängepfad an.
        Wirf das Volume im Finder aus oder verwende diesen Befehl.
          zfs-fskit unmount \(name)

        Warte nach dem Auswerfen auf den Export, bevor du die Datenträger trennst.
        Für Lesezugriff starte den Dienst mit dem folgenden Befehl im Vordergrund.
          zfs-fskit serve-registered \(name) \(record.guid) --read-only

        Warte auf „Serving zfs://localhost/\(name)“ und hänge das Volume in einem zweiten
        Terminal ein. Wirf es danach aus, beende den Dienst mit Ctrl-C und warte auf den Export.
          zfs-fskit host mount zfs://localhost/\(name) ro
        """)
    }

    func connection(_ command: String, _ args: [String]) throws -> Never {
        guard args.count == 1, validPool(args[0]) else {
            throw CLIError("Verwende zfs-fskit \(command) POOL.", status: 2)
        }
        if command == "mount" { try checkAccess() }
        try tools.exec("menu", arguments: ["--action", command, args[0]])
    }

    func checkAccess() throws {
        _ = try runtime.runAccess(["check"], host: tools.app)
    }

    func serveRegistered(_ args: [String]) throws {
        let usage = CLIError("Verwende zfs-fskit serve-registered POOL [EXPECTED_GUID] [--read-only [--missing UUID]].",
                             status: 2)
        guard let name = args.first, validPool(name) else { throw usage }
        var options = args.dropFirst()
        var guid: UInt64?
        if let argument = options.first, !argument.hasPrefix("--") {
            guard let supplied = decimal(argument[...]), supplied != 0 else { throw usage }
            guid = supplied
            options.removeFirst()
        }
        if gui, guid == nil { throw usage }
        let readOnly = options.first == "--read-only"
        if readOnly { options.removeFirst() }
        let missing: String?
        if readOnly, options.count == 2, options.first == "--missing", let uuid = options.last.flatMap(memberUUID) {
            missing = uuid
        } else {
            guard options.isEmpty else { throw usage }
            missing = nil
        }

        let installation = try InstallSessionLock.acquire(home: URL(fileURLWithPath: runtime.home))
        defer { close(installation) }
        let termination = ServiceTermination()
        // The menu worker already holds this lock and owns its export marker.
        let session = gui ? nil : try store.lockManualService(name)
        defer { withExtendedLifetime(session) {} }
        let poolFD = try store.lockReplacement(name, shared: true)
        defer { withExtendedLifetime(poolFD) {} }
        let record = try store.read(name, in: poolFD)
        try requireExpectedRecord(record)
        if let guid, String(guid) != record.guid {
            throw CLIError("Die bestätigte Pool-GUID stimmt nicht mit der Registrierung überein.")
        }
        if let missing, !record.members.contains(missing) {
            throw CLIError("Die fehlende GPT-Partition gehört nicht zur Registrierung von \(name).")
        }
        let members = record.members.map { $0 == missing ? "-" : $0 }
        let present = record.members.indices.filter { record.members[$0] != missing }
        let sizes = present.map { record.sizes[$0] }
        let presentMembers = present.map { record.members[$0] }
        try checkManualStartup(record, in: poolFD)
        guard try runtime.memberSizes(presentMembers, absent: missing) == sizes else {
            throw CLIError("Die GPT-Partitionsgrößen stimmen nicht mit der Registrierung von \(name) überein.")
        }
        let status = try inspect(name, members: members, layout: record.layout, expectedGUID: record.guid,
                                 termination: termination)
        guard missing == nil ? status.healthy : status.healthySurvivors,
              try runtime.memberSizes(presentMembers, absent: missing) == sizes else {
            throw CLIError("Zum Verbinden müssen die angegebenen Mitglieder mit erwarteter Größe und ONLINE ohne Gerätefehler vorliegen.")
        }
        try checkManualStartup(record, in: poolFD)
        if !readOnly, !gui { try runtime.verifyForMount(host: tools.app) }
        if !readOnly, let session { try store.markExportPending(record, in: session.directory) }
        _ = try broker(readOnly ? "serve-ro-checked" : "serve-checked", pool: name, members: members, extra: [record.guid],
                       capture: false, termination: termination)
        if !readOnly, let session {
            guard try runtime.mountedPools()[record.pool] == nil else {
                throw CLIError("Sauberer Export nicht bestätigt. Das Volume ist noch in der Mount-Tabelle eingetragen.")
            }
            try store.clearExportPending(record, in: session.directory)
        }
    }

    private func checkManualStartup(_ record: PoolRecord, in poolFD: Descriptor) throws {
        guard try runtime.mountedPools().isEmpty else {
            throw CLIError("Wirf zuerst das aktive ZFS-Volume aus.")
        }
        let registry = try store.lockRegistrations()
        defer { withExtendedLifetime(registry) {} }
        try store.requireCurrentRecord(record, in: poolFD)
        guard try store.pendingReplacement(record.pool, in: poolFD) == nil else {
            throw CLIError("Für \(record.pool) liegt noch ein offener Laufwerkstausch vor.")
        }
        try runtime.requireNoStartupConflict(record.pool, guid: record.guid, members: record.members)
        try store.requireNoRenameConflict(record.pool, members: record.members, except: record.pool)
        try requireUnclaimed(record.members, except: record.pool)
    }

    private func liveStatus(_ record: PoolRecord) throws -> LivePoolStatus {
        let data = try runtime.run(tools.url(for: "pool").path,
                                   arguments: ["live-status", record.pool, record.guid])
        return try LivePoolStatus.checked(data, guid: record.guid, count: record.members.count)
    }

    func report(_ operation: String, pool: String?) throws -> Int32 {
        let selection: (fd: Descriptor, record: PoolRecord)?
        if let expectedRecord {
            guard pool == expectedRecord.pool else {
                throw CLIError("Der angeforderte Pool stimmt nicht mit der Auswahl überein.", status: 2)
            }
            let fd = try store.lockReplacement(expectedRecord.pool, shared: true)
            let record = try store.read(expectedRecord.pool, in: fd)
            try requireExpectedRecord(record)
            selection = (fd, record)
        } else {
            selection = nil
        }
        defer { withExtendedLifetime(selection) {} }
        let mounted = try runtime.mountedPools()
        let names: [String]
        if let pool { names = [pool] }
        else { names = try Set(store.names()).union(mounted.keys).sorted() }
        if names.isEmpty {
            print("Keine eingehängten oder registrierten FSKit-Pools gefunden.")
            return 0
        }
        let compressionHeaders = "COMPRESSRATIO\tSAVED_BYTES\tSAVED_PERCENT"
        if operation == "zpool list" { print("NAME\tGUID\tHEALTH\t\(compressionHeaders)") }
        if operation == "zfs list" {
            print("NAME\tUSED_BYTES\tAVAIL_BYTES\tMOUNTPOINT\t\(compressionHeaders)\tUNCOMPRESSED_BYTES\tCOMPRESSED_BYTES")
        }
        var result: Int32 = 0
        for name in names {
            do {
                if let mounts = mounted[name] {
                    let locations = mounts.map(\.path).joined(separator: ", ")
                    let stats: CompressionStats? = if mounts.count == 1 && !mounts[0].readOnly {
                        try? store.liveCompression(name)
                    } else {
                        nil
                    }
                    let compression = CompressionReport(stats: stats)
                    let registration = selection?.record ?? (try? store.read(name))
                    let live: LivePoolStatus?
                    if operation != "zfs list", mounts.count == 1, let registration {
                        live = try? liveStatus(registration)
                    } else { live = nil }
                    switch operation {
                    case "zpool status":
                        if let live, let registration {
                            print(live.text(pool: name, partitions: registration.members))
                            print(locations)
                        } else {
                            print("\(name) ist über FSKit eingehängt unter \(locations). Pool-Gesundheit wurde nicht geprüft.")
                        }
                        print(compression.statusLine)
                    case "zpool list":
                        let health = live.map { $0.healthy ? "ONLINE" : "ALERT" } ?? "NICHT GEPRÜFT (FSKit)"
                        print("\(name)\t\(live?.guid ?? "-")\t\(health)\t\(compression.columns)")
                    default:
                        for mount in mounts {
                            let used = mount.usage.map { String($0.used) } ?? "-"
                            let available = mount.usage.map { String($0.available) } ?? "-"
                            print("\(name)\t\(used)\t\(available)\t\(mount.path)\t\(compression.datasetColumns)")
                        }
                    }
                } else {
                    let status = try inspect(selection?.record ?? record(name))
                    let compression = CompressionReport(stats: status.compression)
                    switch operation {
                    case "zpool status":
                        print(status.output, terminator: status.output.hasSuffix("\n") ? "" : "\n")
                        print(compression.statusLine)
                    case "zpool list": print("\(name)\t\(status.guid)\t\(status.health)\t\(compression.columns)")
                    default: print("\(name)\t\(status.used)\t\(status.available)\t-\t\(compression.datasetColumns)")
                    }
                }
            } catch {
                result = reportError(error)
            }
        }
        return result
    }

    func mutate(_ operation: String, name: String, extra: [String] = []) throws {
        if operation == "scrub", let mounts = try runtime.mountedPools()[name] {
            guard mounts.count == 1, !mounts[0].readOnly else {
                throw CLIError("\(name) ist mehrdeutig oder schreibgeschützt eingehängt.")
            }
            let record = try store.read(name)
            try requireExpectedRecord(record)
            // The serving process rechecks the GUID and requires an active
            // writable session. A disconnected mount never falls back to import.
            _ = try runtime.run(tools.url(for: "pool").path,
                                arguments: ["live-scrub", name, record.guid])
            print("Online-Scrub für \(name) angefordert. Fortschritt mit zpool status \(name).")
            return
        }
        try requireUnmounted(name)
        let poolFD = try store.lockReplacement(name, shared: false)
        defer { withExtendedLifetime(poolFD) {} }
        let record = try store.read(name, in: poolFD)
        try requireExpectedRecord(record)
        guard try runtime.memberSizes(record.members) == record.sizes else {
            throw CLIError("Die GPT-Partitionsgrößen stimmen nicht mit der Registrierung von \(name) überein.")
        }
        _ = try inspect(record)
        try requireUnmounted(name)
        try store.requireCurrentRecord(record, in: poolFD)
        _ = try broker("\(operation)-checked", pool: name, members: record.members,
                       extra: extra + [record.guid], capture: false)
        print(operation == "scrub" ? "Scrub für \(name) abgeschlossen." : "Snapshot \(name)@\(extra[0]) erstellt.")
    }

    private func record(_ name: String) throws -> PoolRecord {
        do { return try store.read(name) }
        catch let error as FileError where error.code == ENOENT {
            let nextStep = gui ? "" : " Verwende zfs-fskit register oder register-config. Siehe zfs-fskit --help."
            throw CLIError("\(name) ist auf diesem Mac nicht registriert." + nextStep)
        }
    }
}

private var replacementUsage: CLIError {
    CLIError("Verwende zfs-fskit zpool replace POOL OLD_UUID NEW_UUID [--confirm-replace | --finalize].", status: 2)
}

private func writeNotice(_ message: String) {
    FileHandle.standardError.write(Data("zfs-fskit: \(message)\n".utf8))
}

private let layoutArguments = "[mirror|raidz1|raidz2|raidz3] UUID1 UUID2 [UUID3 [UUID4]]"

private let help = """
ZFSFSKit-Kommandozeile für ZFS-Pools auf GPT-Partitionen

  zfs-fskit access check     Eingerichteten Datenträgerzugriff prüfen
  zfs-fskit register POOL \(layoutArguments)
  zfs-fskit register-config DATEI
  zfs-fskit mount POOL       Registrierten FSKit-Pool verbinden
  zfs-fskit unmount POOL     Verbundenes FSKit-Volume auswerfen
  zfs-fskit mount-instructions POOL
  zfs-fskit archive check-source QUELLORDNER
  zfs-fskit archive create QUELLORDNER NEUES_ARCHIV
  zfs-fskit archive restore VERTRAUENSWÜRDIGES_ARCHIV NEUER_ORDNER
  zfs-fskit compare QUELLORDNER ZIELORDNER   Baum und macOS-Metadaten vergleichen
  zfs-fskit inspect POOL     Lokale Registrierung als JSON ausgeben
  zfs-fskit serve-registered POOL [EXPECTED_GUID] [--read-only [--missing UUID]]
  zpool status [POOL]        Pool prüfen oder aktive FSKit-Einhängung anzeigen
  zpool list [POOL]          Pool-GUID und geprüfte Gesundheit anzeigen
  zpool scrub POOL           Online-Scrub starten oder einen ausgeworfenen Pool vollständig prüfen
  zpool create POOL \(layoutArguments) --confirm-create
  zpool rename ALT NEU [--confirm-rename EXPECTED_GUID | --finalize EXPECTED_GUID]
  zpool rename ALT NEU [--gui-confirm-rename EXPECTED_GUID | --gui-finalize EXPECTED_GUID]
  zpool destroy POOL --confirm-destroy-pool EXPECTED_GUID
  zpool replace POOL OLD_UUID NEW_UUID [--confirm-replace | --finalize]
  zfs list [POOL]            Wurzel-Dataset anzeigen
  zfs snapshot POOL@NAME     Snapshot des Offline-Wurzel-Datasets erstellen

Die Kurzaufrufe gibt es auch als zfs-fskit zpool … und zfs-fskit zfs … .
Ohne POOL zeigen status und list alle registrierten oder eingehängten FSKit-Pools.
status und list zeigen Kompressionsrate und Ersparnis des referenzierten Wurzel-Datasets.
zfs list zeigt außerdem die unkomprimierten und komprimierten Bytes. Ein Bindestrich
steht für fehlende Messwerte.
mirror und raidz1 erlauben zwei bis vier Mitglieder, raidz2 drei bis vier,
raidz3 genau vier. Ohne Layout gilt RAIDZ1 mit genau vier UUIDs.
Richte den Datenträgerzugriff einmal im ZFSFSKit-Menü ein. Anschließend greifen
Terminalbefehle und Menü auf geeignete ZFS-Partitionen ohne Passwortabfrage zu.
Die Registrierung liest den Pool und speichert seine GUID, sein Layout und die
Partitionsgrößen im Benutzerkonto. register-config prüft die Angaben der
übertragenen pool.json. mount-instructions zeigt die Befehle zum Verbinden und Auswerfen.
Scrub und Snapshot prüfen die gespeicherte GUID beim Öffnen für Schreibzugriffe.
Lasse die Datenträger bis zum Abschluss angeschlossen.
replace prüft ohne Zusatz die verbliebenen Mitglieder und die Ersatzpartition.
--confirm-replace startet den Wiederaufbau oder setzt ihn nach erneuter Prüfung
mit denselben UUIDs fort. Nach abgeschlossenem Laufwerkstausch kann es den
ausstehenden Scrub durchführen. --finalize kann einen gesunden Pool mit
abgeschlossenem Scrub nachträglich lokal registrieren.
rename prüft beide Namen und den Offline-Pool. --confirm-rename ändert den Poolnamen.
Nach einer Unterbrechung prüft --finalize den neuen Namen und aktualisiert die Registrierung.

  zfs-fskit disks …         Datenträgerbroker als aktueller Benutzer aufrufen
  zfs-fskit pool …          Nativen Pool-Dienst aufrufen
  zfs-fskit files …         Dateien im aktiven Pool mit ls, put oder get verwalten
  zfs-fskit host …          ZFSFSKit öffnen oder list bzw. mount aufrufen

Die Kurzaufrufe unterstützen ausschließlich die oben aufgeführten Unterbefehle.
"""

private func compatible(_ tool: String, args: [String], commands: Commands) throws -> Int32 {
    if args.isEmpty || args == ["--help"] || args == ["-h"] || args == ["help"] {
        print(help)
        return 0
    }
    let operation = "\(tool) \(args[0])"
    switch operation {
    case "zpool status", "zpool list", "zfs list":
        guard args.count == 1 || (args.count == 2 && validPool(args[1])) else { break }
        return try commands.report(operation, pool: args.count == 2 ? args[1] : nil)
    case "zpool scrub":
        guard args.count == 2, validPool(args[1]) else { break }
        try commands.mutate("scrub", name: args[1])
        return 0
    case "zpool create":
        try commands.create(Array(args.dropFirst()))
        return 0
    case "zpool rename":
        try commands.rename(Array(args.dropFirst()))
        return 0
    case "zpool destroy":
        try commands.destroy(Array(args.dropFirst()))
        return 0
    case "zpool replace":
        try commands.replace(Array(args.dropFirst()))
        return 0
    case "zfs snapshot":
        guard args.count == 2 else { break }
        let parts = args[1].split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, validPool(String(parts[0])), args[1].utf8.count < 256,
              parts[1].range(of: #"\A[A-Za-z0-9_.: -]+\z"#, options: .regularExpression) != nil else { break }
        try commands.mutate("snapshot", name: String(parts[0]), extra: [String(parts[1])])
        return 0
    default: break
    }
    throw CLIError("Aufruf von \(tool) ungültig oder nicht unterstützt. Siehe \(tool) --help.", status: 2)
}

private func runCLI() throws -> Int32 {
    guard getuid() != 0, getuid() == geteuid(), getgid() == getegid() else {
        throw CLIError("Starte die CLI als normaler Benutzer.")
    }
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent
    let rawArgs = CommandLine.arguments.dropFirst()
    let gui = executable == "zfs-fskit" && rawArgs.first == "--gui"
    var args = Array(gui ? rawArgs.dropFirst() : rawArgs)
    var expectedRecord: PoolRecord?
    if gui, args.first == "--expect-record" {
        guard args.count >= 3, args[1].utf8.count <= 4096,
              let record = try? JSONDecoder().decode(PoolRecord.self, from: Data(args[1].utf8)),
              let checked = try? record.checked(for: record.pool) else {
            throw CLIError("Die erwartete Pool-Registrierung ist ungültig.", status: 2)
        }
        let command = args[2]
        let subcommand = args.dropFirst(3).first
        guard ["register-created", "serve-registered"].contains(command) ||
              (command == "zpool" && ["status", "scrub", "destroy", "replace", "rename"].contains(subcommand ?? "")) ||
              (command == "zfs" && subcommand == "snapshot") else {
            throw CLIError("Dieser Unterbefehl verwendet keine ausgewählte Pool-Registrierung.", status: 2)
        }
        expectedRecord = checked
        args.removeFirst(2)
    }
    if executable == "zfs-fskit", args.first == "archive" {
        if args.dropFirst().first == "check-source" {
            guard args.count == 3 else { throw CLIError("Usage: zfs-fskit archive check-source SOURCE_DIR", status: 2) }
            return try MacMetadataCompare.assessCopy(args[2], gui: gui) { mountFromStatFS($0).isOpenZFS }
        }
        let fullFlush = try MacArchive.run(Array(args.dropFirst())) { mountFromStatFS($0).isOpenZFS }
        if gui { print(fullFlush ? "OpenZFS-Archive-DeviceFlush" : "OpenZFS-Archive-FileSync") }
        return 0
    }
    if !gui, executable == "zfs-fskit", args.first == "compare" {
        return MacMetadataCompare.run(Array(args.dropFirst())) { mountFromStatFS($0).isOpenZFS }
    }
    let commands = Commands(runtime: try Runtime(), gui: gui, expectedRecord: expectedRecord)
    switch executable {
    case "zpool", "zfs": return try compatible(executable, args: args, commands: commands)
    case "zfs-fskit-disks", "zfs-fskit-pool", "zfs-fskit-files", "zfs-fskit-host":
        try commands.tools.exec(String(executable.dropFirst("zfs-fskit-".count)), arguments: args)
    default: break
    }
    guard let command = args.first, !["help", "-h", "--help"].contains(command) else {
        print(help)
        return 0
    }
    if gui, !["register", "register-config", "register-created", "inspect", "zpool", "zfs", "serve-registered"].contains(command) {
        throw CLIError("Dieser Unterbefehl unterstützt --gui nicht.", status: 2)
    }
    let tail = Array(args.dropFirst())
    switch command {
    case "access":
        guard tail == ["check"] else { throw CLIError("Verwende zfs-fskit access check.", status: 2) }
        try commands.checkAccess()
    case "register": try commands.register(tail)
    case "register-config": try commands.registerConfig(tail)
    case "register-created": try commands.registerCreated(tail)
    case "inspect": try commands.inspectLocal(tail)
    case "mount", "unmount": try commands.connection(command, tail)
    case "mount-instructions": try commands.mountInstructions(tail)
    case "serve-registered": try commands.serveRegistered(tail)
    case "zpool", "zfs": return try compatible(command, args: tail, commands: commands)
    case "disks", "pool", "files", "host": try commands.tools.exec(command, arguments: tail)
    default: throw CLIError("Unbekannter Unterbefehl. Siehe zfs-fskit --help.", status: 2)
    }
    return 0
}

@discardableResult
private func reportError(_ error: Error) -> Int32 {
    let message: String
    let status: Int32
    switch error {
    case let error as CLIError:
        message = error.message
        status = error.status
    case let error as FileError:
        message = "\(error.path): \(String(cString: strerror(error.code)))"
        status = 1
    default:
        message = error.localizedDescription
        status = 1
    }
    writeNotice(message)
    return status
}

@main
private enum TerraCLI {
    static func main() {
        do { exit(try runCLI()) }
        catch { exit(reportError(error)) }
    }
}
