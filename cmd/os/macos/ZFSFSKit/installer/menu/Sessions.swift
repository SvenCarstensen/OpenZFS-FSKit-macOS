// SPDX-License-Identifier: CDDL-1.0
import AppKit
import Darwin
import Foundation
import LightweightCodeRequirements
import OSLog
import Security
import Synchronization

struct GUIProcessError: LocalizedError, Sendable {
    let status: Int32?
    let output: Data
    let reason: String
    var errorDescription: String? { reason }
}

struct Tools: Sendable {
    let host: URL
    var cli: URL { host.appendingPathComponent("Contents/Helpers/FSKitCLI/zfs-fskit") }
    var broker: URL { host.appendingPathComponent("Contents/Helpers/zfs-fskit-pool.app/Contents/MacOS/zfs-fskit-disks") }
    var poolHelper: URL { broker.deletingLastPathComponent().appendingPathComponent("zfs-fskit-pool") }
    var activator: URL { host.appendingPathComponent("Contents/MacOS/ZFSFSKitActivator") }
    func liveStatus(_ record: PoolRecord) throws -> LivePoolStatus {
        let data = try Self.runGUIProcess(poolHelper, ["live-status", record.pool, record.guid])
        return try LivePoolStatus.checked(data, guid: record.guid, count: record.members.count)
    }

    func startLiveScrub(_ record: PoolRecord, volume: Mounted) throws {
        _ = try verify()
        guard try self.record(record.pool) == record, volume.pool == record.pool, !volume.readOnly,
              try Mounted.all().filter({ $0.pool == record.pool }) == [volume] else {
            throw PoolFailure(word("Volume hat sich geändert.", "Volume changed.",
                                   "Le volume a changé.", "El volumen ha cambiado."))
        }
        _ = try Self.runGUIProcess(poolHelper, ["live-scrub", record.pool, record.guid])
    }
    static var installed: Tools {
        let parent = Bundle.main.bundleURL.deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return Tools(host: parent)
    }

    @discardableResult
    func verify() throws -> String {
        guard Thread.isMainThread else { return try checkSignature() }

        // Headless commands keep their calling thread for terminal and signal
        // handling. The code-signing checks run on an explicitly queued worker.
        let result = Mutex<Result<String, Error>>(.failure(PoolFailure("OpenZFS Menu – signature")))
        let language = MenuSetupLanguage.selected
        let work = DispatchWorkItem {
            let checked = Result {
                try MenuSetupLanguage.$selected.withValue(language) { try checkSignature() }
            }
            result.withLock { $0 = checked }
        }
        DispatchQueue.global(qos: .userInitiated).async(execute: work)
        work.wait()
        return try result.withLock { try $0.get() }
    }

    private func checkSignature() throws -> String {
        let expected = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/ZFSFSKit.app").resolvingSymlinksInPath()
        guard host.path == expected.path, host.path == host.resolvingSymlinksInPath().path,
              let id = Bundle.main.bundleIdentifier, id.hasSuffix(".menu"),
              id.range(of: #"\A[A-Za-z0-9.-]+\z"#, options: .regularExpression) != nil else {
            throw PoolFailure(word("Installiere OpenZFS zuerst.", "Install OpenZFS first.",
                                   "Installez d’abord OpenZFS.", "Instala OpenZFS primero."))
        }
        let base = String(id.dropLast(5))
        let checks = SecCSFlags(rawValue: kSecCSCheckNestedCode | kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        let team = try verifiedMenuTeam(id: id, checks: checks)
        for (url, suffix) in [(host,""), (cli,".cli"), (broker,".pool.disks")] {
            let rule = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(base + suffix)\""
            var req: SecRequirement?
            var code: SecStaticCode?
            guard url.resolvingSymlinksInPath().path == url.path,
                  SecRequirementCreateWithString(rule as CFString, [], &req) == errSecSuccess,
                  let req, SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
                  let code, SecStaticCodeCheckValidity(code, checks, req) == errSecSuccess else {
                throw PoolFailure("\(url.lastPathComponent) – signature")
            }
        }
        return team
    }

    // Bind the running task to the exact, verified menu on disk. A matching
    // path, identifier or signing team alone would also match another build.
    private func verifiedMenuTeam(id: String, checks: SecCSFlags) throws -> String {
        let menu = Bundle.main.bundleURL
        let rule = "anchor apple generic and identifier \"\(id)\""
        var code: SecStaticCode?
        var requirement: SecRequirement?
        var data: CFDictionary?
        guard menu.path == host.appendingPathComponent("Contents/Helpers/OpenZFSMenu.app").path,
              menu.resolvingSymlinksInPath().path == menu.path,
              SecStaticCodeCreateWithPath(menu as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, checks, requirement) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &data) == errSecSuccess,
              let info = data as? [String: Any],
              let hash = info[kSecCodeInfoUnique as String] as? Data, hash.count == 20,
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
              team.range(of: #"\A[A-Z0-9]{10}\z"#, options: .regularExpression) != nil,
              let task = SecTaskCreateFromSelf(nil) else {
            throw PoolFailure("OpenZFS Menu – signature")
        }
        let current = try ProcessCodeRequirement.allOf {
            SigningIdentifier(id)
            TeamIdentifier(team)
            CodeDirectoryHash(hash)
            ProcessCodeSigningFlags.isSuperset(of: [.isSigned, .isDynamicallyValid, .isHardenedRuntimeEnforced])
        }
        guard try SecTaskValidateForRequirement(task: task, requirement: current) else {
            throw PoolFailure("OpenZFS Menu – signature")
        }
        return team
    }

    func label(_ record: PoolRecord) -> FinderLabel? {
        guard let data = try? capture(activator, ["volume-label",record.pool,record.guid]),
              let label = try? JSONDecoder().decode(FinderLabel.self, from: data),
              label.pool == record.pool, !label.name.isEmpty, label.name.utf8.count <= 255 else { return nil }
        return label
    }

    func record(_ pool: String) throws -> PoolRecord {
        try JSONDecoder().decode(PoolRecord.self, from: capture(cli, ["inspect",pool])).checked(pool)
    }

    func runCLI(_ arguments: [String], capture: Bool) throws -> Data {
        let result = try runForeground(cli.path, arguments, capture: capture)
        guard result.status == 0 else { throw PoolFailure("zfs-fskit (\(result.status))") }
        return result.output
    }

    func runGUICLI(_ arguments: [String], onDiagnostic: (@Sendable (String) -> Void)? = nil) throws -> Data {
        try Self.runGUIProcess(cli, arguments, onDiagnostic: onDiagnostic)
    }

    static func runGUIProcess(_ executable: URL, _ arguments: [String],
                              onDiagnostic: (@Sendable (String) -> Void)? = nil) throws -> Data {
        let process = Process(), report = Pipe(), diagnostics = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = report
        process.standardError = diagnostics
        try process.run()
        let detail = Mutex(Data())
        let readDiagnostics = DispatchWorkItem {
            let data = (try? drainGUIOutput(diagnostics.fileHandleForReading, limit: 4096,
                                           keepTail: true, onLine: onDiagnostic)) ?? Data()
            detail.withLock { $0 = data }
        }
        DispatchQueue.global(qos: .userInitiated).async(execute: readDiagnostics)
        let output = Result { try drainGUIOutput(report.fileHandleForReading, limit: 65536, keepTail: false) }
        process.waitUntilExit()
        readDiagnostics.wait()
        if process.terminationReason == .exit, process.terminationStatus == 0 { return try output.get() }
        let status = process.terminationReason == .exit ? process.terminationStatus : nil
        let text = detail.withLock { String(decoding: $0, as: UTF8.self) }
        throw GUIProcessError(status: status, output: (try? output.get()) ?? Data(),
                              reason: guiError(status: status, detail: text).reason)
    }

    static func withIdleEndpoint(_ executable: URL, _ action: () throws -> Void) throws {
        let process = Process(), lease = Pipe(), reply = Pipe()
        process.executableURL = executable
        process.arguments = ["endpoint-idle", "--hold"]
        // The helper must inspect the same default App Group as the extension.
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardInput = lease
        process.standardOutput = reply
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            try? lease.fileHandleForWriting.close()
            process.waitUntilExit()
        }
        let descriptor = reply.fileHandleForReading
        defer { try? descriptor.close() }
        var event = pollfd(fd: descriptor.fileDescriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&event, 1, 5000) == 1, event.revents & Int16(POLLIN) != 0,
              try descriptor.read(upToCount: 5) == Data("idle\n".utf8), process.isRunning else {
            if process.isRunning { process.terminate() }
            throw PoolFailure(word("Der Pool-Dienst ist noch aktiv oder sein Zustand ist unklar.",
                                   "The pool service is still active, or its state could not be verified.",
                                   "Le service du pool est encore actif ou son état est incertain.",
                                   "El servicio del pool sigue activo o no se pudo verificar su estado."))
        }
        try action()
    }

    static func drainGUIOutput(_ file: FileHandle, limit: Int, keepTail: Bool,
                               onLine: (@Sendable (String) -> Void)? = nil) throws -> Data {
        defer { try? file.close() }
        var stored = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(file.fileDescriptor, $0.baseAddress, $0.count) }
            if count == 0 { return stored }
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let chunk = Data(buffer.prefix(count))
            if let onLine {
                let offset = stored.lastIndex(of: 10).map { $0 + 1 } ?? stored.startIndex
                let lines = (stored[offset...] + chunk).split(separator: 10, omittingEmptySubsequences: false)
                for line in lines.dropLast() where line.count < 512 {
                    if let text = String(bytes: line, encoding: .utf8) { onLine(text) }
                }
            }
            if keepTail {
                stored = Data((stored + chunk).suffix(limit))
            } else {
                stored.append(contentsOf: chunk.prefix(limit - stored.count))
            }
        }
    }

    static func guiError(status: Int32?, detail: String) -> PoolFailure {
        let summary: String
        if status == 125 {
            summary = AccessPlan.unavailable
        } else {
            summary = word("Der Vorgang konnte nicht abgeschlossen werden.",
                           "The operation could not be completed.",
                           "L’opération n’a pas abouti.",
                           "No se pudo completar la operación.")
        }
        let report = status == 2 ? "" : guiDiagnosticDetail(detail)
        return PoolFailure(report.isEmpty ? summary : summary + "\n\n" + report)
    }

    static func guiDiagnosticDetail(_ detail: String) -> String {
        let invocations = #"\b(?:zpool|zfs)\s+(?:rename|replace|create|destroy|status|scrub|list|snapshot)\b|\bzfs-fskit(?:-disks)?\s+(?:\[?--|register|mount-instructions|serve-registered|status)|\bsudo\s+(?:--|/)|--[a-z][a-z-]+\b"#
        return detail.split(whereSeparator: \.isNewline).compactMap { line in
            let text = line.trimmingCharacters(in: .whitespaces)
            let body = text.hasPrefix("zfs-fskit: ") ? String(text.dropFirst("zfs-fskit: ".count)) : text
            let lower = body.lowercased()
            guard !body.isEmpty, !lower.hasPrefix("usage:"), !lower.hasPrefix("verwendung:"),
                  !lower.hasPrefix("verwende zfs-fskit"),
                  lower.range(of: invocations, options: .regularExpression) == nil else { return nil }
            return body
        }.joined(separator: "\n")
    }

    // Finder may still be reconciling its sidebar when FSKit reports
    // completion. A failed refresh must never tear down a working mount.
    func refreshFinder(_ volume: Mounted) {
        guard (try? Mounted.all().contains(volume)) == true else { return }
        _ = try? capture(activator, ["refresh-finder", volume.pool, volume.path])
    }
}

struct PoolScanProgress: Equatable, Sendable {
    let resilvering: Bool
    let examined: UInt64
    let estimated: UInt64
    let processed: UInt64

    static func parse(_ line: String, pool: String) -> PoolScanProgress? {
        let prefix = pool + ": "
        guard line.hasPrefix(prefix) else { return nil }
        let fields = line.dropFirst(prefix.count).split(separator: " ")
        guard fields.count == 9, fields[2] == "of", fields[4] == "bytes", fields[5] == "examined,",
              fields[7] == "bytes", [1, 3, 6].allSatisfy({ fields[$0].utf8.allSatisfy { (48...57).contains($0) } }),
              let examined = UInt64(fields[1]), let estimated = UInt64(fields[3]),
              let processed = UInt64(fields[6]) else { return nil }
        switch (fields[0], fields[8]) {
        case ("resilver:", "resilvered"):
            return PoolScanProgress(resilvering: true, examined: examined, estimated: estimated, processed: processed)
        case ("scrub:", "repaired"):
            return PoolScanProgress(resilvering: false, examined: examined, estimated: estimated, processed: processed)
        default: return nil
        }
    }

    func text(language: InstallLanguage = .preferred, locale: Locale = .current) -> String {
        // Keep the byte counters exact so that completed writes remain visible
        // when the examined count is unchanged at a multi-terabyte value.
        let unit = language == .fr ? "o" : "B"
        func amount(_ bytes: UInt64) -> String { "\(bytes.formatted(.number.locale(locale))) \(unit)" }
        let examinedBytes = amount(examined)
        let estimatedBytes = amount(estimated)
        let processedBytes = amount(processed)
        switch language {
        case .de:
            let phase = resilvering ? "Wiederaufbau" : "Datenprüfung"
            let estimate = estimated == 0 ? "Keine ZFS-Schätzung verfügbar" : "\(estimatedBytes) von ZFS geschätzt"
            return "\(phase)\n\(examinedBytes) untersucht · \(estimate)\n\(processedBytes) \(resilvering ? "rekonstruiert" : "repariert")"
        case .en:
            let phase = resilvering ? "Rebuild" : "Scrub"
            let estimate = estimated == 0 ? "No ZFS estimate available" : "\(estimatedBytes) estimated by ZFS"
            return "\(phase)\n\(examinedBytes) examined · \(estimate)\n\(processedBytes) \(resilvering ? "reconstructed" : "repaired")"
        case .fr:
            let phase = resilvering ? "Reconstruction" : "Vérification des données"
            let estimate = estimated == 0 ? "Pas d’estimation ZFS" : "\(estimatedBytes) estimés par ZFS"
            return "\(phase)\n\(examinedBytes) examinés · \(estimate)\n\(processedBytes) \(resilvering ? "reconstruits" : "réparés")"
        case .es:
            let phase = resilvering ? "Reconstrucción" : "Verificación de datos"
            let estimate = estimated == 0 ? "Estimación de ZFS no disponible" : "\(estimatedBytes) estimados por ZFS"
            return "\(phase)\n\(examinedBytes) examinados · \(estimate)\n\(processedBytes) \(resilvering ? "reconstruidos" : "reparados")"
        }
    }
}

struct FinderLabel: Codable, Sendable {
    let name: String
    let pool: String
    let change: UUID
}

struct RenameOffer: Codable, Sendable {
    let record: PoolRecord
    let label: FinderLabel
    let timestamp: Date

    static func path(_ pool: String) -> URL {
        Catalog.activityDir.appendingPathComponent(pool + ".finder-rename.json")
    }

    func matches(_ row: Row, now: Date = Date()) -> Bool {
        label.pool == record.pool && label.name != record.pool && row.record == record &&
            row.mount == nil && !row.warning && row.missing.isEmpty &&
            row.activity?.operation == "export" && row.activity?.state == "done" &&
            row.activity?.guid == record.guid && (row.activity?.timestamp ?? .distantPast) >= timestamp &&
            (0...600).contains(now.timeIntervalSince(timestamp))
    }
}

struct Pending: Decodable, Sendable, Equatable {
    let original: PoolRecord
    let target: PoolRecord
    let slot: Int
}

struct PoolRenameJournal: Decodable, Sendable, Equatable {
    let original: PoolRecord
    let newName: String

    func matches(directory: String, registration: PoolRecord) -> Bool {
        guard (try? original.checked(original.pool)) != nil, nameOK(newName),
              original.pool.caseInsensitiveCompare(newName) != .orderedSame else { return false }
        if directory == original.pool { return registration == original }
        return directory == newName && (registration == original ||
            registration == PoolRecord(pool: newName, members: original.members, sizes: original.sizes,
                                       guid: original.guid, layout: original.layout))
    }
}

struct MountReceipt: Codable, Sendable {
    let record: PoolRecord
    let boot: UUID
    let worker: ProcessIdentity
    let mount: Mounted.Identity?
    let source: String?

    init(record: PoolRecord, boot: UUID, worker: ProcessIdentity, mount: Mounted.Identity?, source: String? = nil) {
        self.record = record
        self.boot = boot
        self.worker = worker
        self.mount = mount
        self.source = source
    }

    static func bootID() throws -> UUID {
        var bytes = [CChar](repeating: 0, count: 37)
        var size = bytes.count
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0, size == bytes.count,
              let id = UUID(uuidString: String(decoding: bytes.prefix(36).map(UInt8.init(bitPattern:)), as: UTF8.self)) else {
            throw PoolFailure("kern.bootsessionuuid")
        }
        return id
    }

    func interrupted(_ record: PoolRecord, mounts: [Mounted], boot: UUID,
                     observe: (Int32) -> ProcessIdentity.Observation = ProcessIdentity.observe) -> Bool {
        guard self.record == record, self.boot == boot, worker.uid == getuid(), worker.pid > 1,
              mounts.count == 1, let volume = mounts.first, volume.pool == record.pool, !volume.readOnly else { return false }
        if let mount {
            guard source == nil, volume.identity.sameVolume(as: mount) else { return false }
        } else {
            guard source == volume.identity.source, volume.mountToken != nil else { return false }
        }
        switch observe(worker.pid) {
        case .running(let current): return current != worker
        case .gone: return true
        case .unavailable: return false
        }
    }
}

struct Catalog: Sendable {
    let rows: [Row]
    let pending: [String:Pending]
    let options: [Partition]
    let createRecoveries: [PoolRecord]
    static let base = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        .appendingPathComponent("Library/Application Support/OpenZFS-FSKit")
    static let activityDir = base.appendingPathComponent(".menu")

    init(rows: [Row], pending: [String: Pending], options: [Partition], createRecoveries: [PoolRecord] = []) {
        self.rows = rows
        self.pending = pending
        self.options = options
        self.createRecoveries = createRecoveries
    }

    static func prepare() throws {
        for dir in [base,activityDir] {
            if mkdir(dir.path, 0o700) != 0 && errno != EEXIST { throw PoolFailure("mkdir \(dir.lastPathComponent)") }
            var st = stat()
            guard dir.resolvingSymlinksInPath().path == dir.path, lstat(dir.path, &st) == 0,
                  st.st_uid == getuid(), (st.st_mode & S_IFMT) == S_IFDIR, st.st_mode & 0o077 == 0 else {
                throw PoolFailure(dir.lastPathComponent)
            }
        }
    }

    static func read<T: Decodable>(_ path: URL, as type: T.Type) throws -> T {
        let fd = open(path.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { throw PoolFailure(path.lastPathComponent) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == getuid(), st.st_nlink == 1, (st.st_mode & S_IFMT) == S_IFREG,
              st.st_mode & 0o077 == 0, st.st_size > 0, st.st_size <= 16384,
              let data = try file.read(upToCount: 16385), data.count == st.st_size else {
            throw PoolFailure(path.lastPathComponent)
        }
        return try JSONDecoder().decode(type, from: data)
    }

    static func statusFile(_ pool: String) -> URL { activityDir.appendingPathComponent(pool + ".json") }

    private static func mountFile(_ pool: String) -> URL { activityDir.appendingPathComponent(pool + ".mount.json") }

    private static let mountAttemptPrefix = "mount-attempt-"

    private static func mountAttemptFile(_ boot: UUID, _ token: UUID) -> URL {
        activityDir.appendingPathComponent(mountAttemptPrefix + boot.uuidString + "." + token.uuidString + ".json")
    }

    private static func pruneOlderMountAttempts(boot: UUID) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: activityDir.path) else { return }
        for name in names where name.hasPrefix(mountAttemptPrefix) {
            let parts = name.dropFirst(mountAttemptPrefix.count).split(separator: ".")
            guard parts.count == 3, parts[2] == "json", let oldBoot = UUID(uuidString: String(parts[0])), oldBoot != boot,
                  let token = UUID(uuidString: String(parts[1])), oldBoot.uuidString == parts[0],
                  token.uuidString == parts[1] else { continue }
            _ = unlink(mountAttemptFile(oldBoot, token).path)
        }
    }

    static func beginMount(_ record: PoolRecord, scheme: String = "zfs") throws -> String {
        guard try exportPending(record), let worker = ProcessIdentity.current else { throw PoolFailure("OpenZFS – mount receipt") }
        let boot = try MountReceipt.bootID()
        let token = UUID()
        let source = "\(scheme)://localhost/\(record.pool)?mount=\(token.uuidString)"
        let receipt = MountReceipt(record: record, boot: boot, worker: worker, mount: nil, source: source)
        // The activator can time out independently of FSKit. Keep an attempt
        // until its mount is observed and then removed, or this boot ends.
        pruneOlderMountAttempts(boot: boot)
        try writeDurably(receipt, to: mountAttemptFile(boot, token))
        return source
    }

    static func rememberMount(_ record: PoolRecord, volume: Mounted, source: String? = nil) throws {
        guard volume.pool == record.pool, !volume.readOnly, try exportPending(record),
              (source != nil) == (volume.mountToken != nil), let worker = ProcessIdentity.current else {
            throw PoolFailure("OpenZFS – mount receipt")
        }
        let boot = try MountReceipt.bootID()
        let path: URL
        if let source, let token = volume.mountToken {
            path = mountAttemptFile(boot, token)
            let intent = try read(path, as: MountReceipt.self)
            guard intent.record == record, intent.boot == boot, intent.worker == worker, intent.mount == nil,
                  intent.source == source, volume.identity.source == source else {
                throw PoolFailure("OpenZFS – mount receipt")
            }
        } else {
            path = mountFile(record.pool)
        }
        let receipt = MountReceipt(record: record, boot: boot, worker: worker, mount: volume.identity)
        try writeDurably(receipt, to: path)
    }

    static func interruptedMount(_ record: PoolRecord, mounts: [Mounted]) -> Bool {
        guard mounts.count == 1, let volume = mounts.first, volume.pool == record.pool,
              let pending = try? exportPending(record), let boot = try? MountReceipt.bootID() else { return false }
        let path: URL
        if let token = volume.mountToken {
            // A confirmed export can precede publication of a submitted mount.
            path = mountAttemptFile(boot, token)
        } else {
            guard pending else { return false }
            path = mountFile(record.pool)
        }
        guard let receipt = try? read(path, as: MountReceipt.self) else { return false }
        return receipt.interrupted(record, mounts: mounts, boot: boot)
    }

    static func clearMountReceipt(_ record: PoolRecord, volume: Mounted?) {
        if let token = volume?.mountToken {
            guard let boot = try? MountReceipt.bootID() else { return }
            _ = unlink(mountAttemptFile(boot, token).path)
        } else {
            _ = unlink(mountFile(record.pool).path)
        }
    }

    private static func exportFile(_ record: PoolRecord) -> URL {
        activityDir.appendingPathComponent("export-" + record.guid + ".pending")
    }

    static func exportPending(_ record: PoolRecord) throws -> Bool {
        let path = exportFile(record)
        var metadata = stat()
        if lstat(path.path, &metadata) != 0 {
            if errno == ENOENT { return false }
            throw PoolFailure(path.lastPathComponent)
        }
        guard try read(path, as: String.self) == record.guid else { throw PoolFailure(path.lastPathComponent) }
        return true
    }

    static func markExportPending(_ record: PoolRecord) throws {
        try writeDurably(record.guid, to: exportFile(record))
    }

    private static func writeDurably<T: Encodable>(_ value: T, to path: URL) throws {
        try JSONEncoder().encode(value).write(to: path, options: .atomic)
        let directory = open(activityDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard directory >= 0 else { throw PoolFailure(path.lastPathComponent) }
        defer { close(directory) }
        let fd = openat(directory, path.lastPathComponent, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw PoolFailure(path.lastPathComponent) }
        defer { close(fd) }
        guard fsync(directory) == 0, fcntl(fd, F_FULLFSYNC) == 0 else {
            throw PoolFailure(path.lastPathComponent)
        }
    }

    static func clearExportPending(_ record: PoolRecord) throws {
        let path = exportFile(record)
        let directory = open(activityDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard directory >= 0 else { throw PoolFailure(path.lastPathComponent) }
        defer { close(directory) }
        if unlinkat(directory, path.lastPathComponent, 0) != 0 {
            if errno == ENOENT { return }
            throw PoolFailure(path.lastPathComponent)
        }
        guard fsync(directory) == 0 else { throw PoolFailure(path.lastPathComponent) }
    }

    static func createRecoveryFile(_ pool: String) -> URL {
        activityDir.appendingPathComponent(pool + ".create-recovery.json")
    }

    static func creationRecoveries() -> [PoolRecord] {
        let suffix = ".create-recovery.json"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: activityDir.path)) ?? []
        return names.sorted().compactMap { name in
            guard name.hasSuffix(suffix) else { return nil }
            let pool = String(name.dropLast(suffix.count))
            guard nameOK(pool) else { return nil }
            return try? read(createRecoveryFile(pool), as: PoolRecord.self).checked(pool)
        }
    }

    static func scan(choose: Bool = false, retryFor: String? = nil, startupFor: PoolRecord? = nil) throws -> Self {
        let drives: Inventory
        if let startupFor {
            guard !choose, retryFor == nil else { throw PoolFailure("OpenZFS – startup inventory") }
            drives = try Inventory.startup(startupFor)
        } else {
            drives = try Inventory.scan(choose: choose)
        }
        let mounts = try Mounted.all()
        let fm = FileManager.default
        var pools = Set(mounts.map(\.pool))
        if fm.fileExists(atPath: base.path) {
            for name in try fm.contentsOfDirectory(atPath: base.path) where nameOK(name) {
                let folder = base.appendingPathComponent(name)
                var st = stat()
                if lstat(folder.appendingPathComponent("pool.json").path, &st) == 0 { pools.insert(name) }
                else if errno != ENOENT { throw PoolFailure("pool.json") }
            }
        }
        let createRecoveries = creationRecoveries()
        var used = Set(createRecoveries.flatMap(\.members)), pending = [String:Pending]()
        let rows: [Row] = pools.sorted().map { pool in
            let folder = base.appendingPathComponent(pool)
            let path = folder.appendingPathComponent("pool.json")
            let registration = try? read(path, as: PoolRecord.self)
            let record = try? registration?.checked(pool)
            let matches = mounts.filter { $0.pool == pool }
            var rename: PoolRenameJournal?
            var invalidRename = false
            let renamePath = folder.appendingPathComponent("rename-pending.json")
            var journalInfo = stat()
            if lstat(renamePath.path, &journalInfo) == 0 {
                if let registration, let journal = try? read(renamePath, as: PoolRenameJournal.self),
                   journalInfo.st_size <= 4096, journal.matches(directory: pool, registration: registration) {
                    rename = journal
                } else { invalidRename = true }
            } else if errno != ENOENT { invalidRename = true }
            // Read the original membership even if the transaction already
            // moved the directory and has yet to replace its pool.json.
            let memberRecord = rename?.original ?? record ??
                (invalidRename ? registration.flatMap { try? $0.checked($0.pool) } : nil)
            let members = memberRecord.map { drives.members(of: $0) }
            let recorded = try? read(statusFile(rename?.original.pool ?? pool), as: Activity.self)
            var state = recorded?.guid == memberRecord?.guid ? recorded : nil
            if let memberRecord, matches.isEmpty, state?.active != true,
               (try? exportPending(memberRecord)) != false {
                state = Activity(guid: memberRecord.guid, operation: "export", pid: 0,
                                 timestamp: .distantPast, state: "failed")
            }
            var mismatch = invalidRename || matches.count > 1 || members?.suspect.isEmpty == false
            if let memberRecord { used.formUnion(memberRecord.members) }
            if let record = memberRecord {
                let journal = folder.appendingPathComponent("replace-pending.json")
                if fm.fileExists(atPath: journal.path) {
                    if let p = try? read(journal, as: Pending.self), p.original.members.indices.contains(p.slot),
                       p.original.members.count == p.target.members.count, p.original.kind == p.target.kind,
                       p.original == record || p.target == record,
                       (try? p.original.checked(pool)) != nil, (try? p.target.checked(pool)) != nil,
                       p.original.guid == record.guid, p.target.guid == record.guid,
                       p.target.sizes[p.slot] >= p.original.sizes[p.slot],
                       p.original.members[p.slot] != p.target.members[p.slot],
                       p.original.members.indices.allSatisfy({ $0 == p.slot ||
                           (p.original.members[$0] == p.target.members[$0] &&
                            p.original.sizes[$0] == p.target.sizes[$0]) }) {
                        // Only the owning pool can retry its exact replacement.
                        if retryFor != pool { used.formUnion(p.target.members) }
                        pending[pool] = p
                    } else { mismatch = true }
                }
            }
            return Row(pool: pool, record: rename == nil ? record : nil, mount: matches.first, missing: members?.missing ?? [],
                       mismatch: mismatch, activity: state,
                       unregistered: !matches.isEmpty && !fm.fileExists(atPath: path.path),
                       devices: members?.devices ?? [:], suspect: members?.suspect ?? [], pendingRename: rename,
                       interruptedMount: record.map { interruptedMount($0, mounts: mounts) } ?? false)
        }
        return Catalog(rows: rows, pending: pending, options: drives.available(excluding: used),
                       createRecoveries: createRecoveries)
    }

    static func checkRename(_ record: PoolRecord, to new: String, recovery: PoolRenameJournal?, finalize: Bool) throws {
        let catalog = try scan()
        guard try Mounted.all().isEmpty else {
            throw PoolFailure(word("Wirf zuerst das aktive ZFS-Volume aus.", "Eject the active ZFS volume first.",
                                   "Éjectez d’abord le volume ZFS actif.", "Expulsa primero el volumen ZFS activo."))
        }
        let ready: Bool
        if let recovery {
            ready = catalog.rows.contains {
                (finalize || $0.pool == record.pool) && $0.pendingRename == recovery &&
                    $0.renameRecoveryReady && catalog.pending[$0.pool] == nil
            }
        } else {
            ready = catalog.rows.contains {
                BootPlan.eligible($0, record: record, pending: catalog.pending[record.pool])
            } && !catalog.rows.contains { $0.pool.caseInsensitiveCompare(new) == .orderedSame }
        }
        guard ready else {
            throw PoolFailure(word("Prüfe den Pool, seine Laufwerke und den gewünschten Namen.",
                                   "Check the pool, its drives, and the proposed name.",
                                   "Vérifiez le pool, ses disques et le nom proposé.",
                                   "Comprueba el pool, sus unidades y el nombre propuesto."))
        }
    }
}

struct Session {
    let tools: Tools
    let record: PoolRecord
    var pool: String { record.pool }

    func note(_ operation: String, _ state: String, compression: CompressionStats? = nil,
              timestamp: Date = Date()) throws {
        let activity = Activity(guid: record.guid, operation: operation, pid: getpid(),
                                timestamp: timestamp, state: state, compression: compression, process: ProcessIdentity.current)
        try JSONEncoder().encode(activity).write(to: Catalog.statusFile(pool), options: .atomic)
    }

    struct UnconfirmedExport: LocalizedError {
        let detail: String

        var errorDescription: String? {
            word("Sauberer Export nicht bestätigt.", "Clean export could not be confirmed.",
                 "L’exportation propre n’a pas pu être confirmée.", "No se pudo confirmar la exportación correcta.")
                + "\n" + detail
        }
    }

    struct MountFailureAfterExport: LocalizedError {
        let cause: Error
        var errorDescription: String? { cause.localizedDescription }
    }

    func noteFailure(_ error: Error) {
        if error is MountFailureAfterExport { return }
        if error is UnconfirmedExport || (try? Catalog.exportPending(record)) != false {
            try? note("export", "failed")
        } else {
            try? note("mount", "failed")
        }
    }

    @discardableResult
    func completeExport(attached: Mounted?, listMounts: (() throws -> [Mounted])? = nil) throws -> Date {
        let mounted: Bool
        do {
            if let listMounts {
                mounted = try listMounts().contains { $0.pool == pool || $0.id == attached?.id || $0.path == attached?.path }
            } else {
                mounted = try Mounted.blocksExport(pool, attached: attached)
            }
        }
        catch { throw UnconfirmedExport(detail: error.localizedDescription) }
        guard !mounted else {
            throw UnconfirmedExport(detail: word("Der Pool steht noch in der Mount-Tabelle.",
                                                "The pool is still listed in the mount table.",
                                                "Le pool figure encore dans la table des montages.",
                                                "El pool sigue en la tabla de montajes."))
        }
        do { try Catalog.clearExportPending(record) }
        catch { throw UnconfirmedExport(detail: error.localizedDescription) }
        Catalog.clearMountReceipt(record, volume: attached)
        let confirmed = Date()
        try? note("export", "done", timestamp: confirmed)
        return confirmed
    }

    private func checkAbsent() throws {
        guard try Mounted.all().isEmpty else {
            throw PoolFailure(word("Wirf zuerst das aktive ZFS-Volume aus.", "Eject the active ZFS volume first.",
                                   "Éjectez d’abord le volume ZFS actif.", "Expulsa primero el volumen ZFS activo."))
        }
    }

    private static func serviceErrno(in output: String) -> Int32? {
        guard let line = output.split(separator: "\n").last(where: { $0.hasPrefix("disk pool: ") }),
              line.hasSuffix(")"), let start = line.lastIndex(of: "(") else { return nil }
        let digits = line[line.index(after: start)..<line.index(before: line.endIndex)]
        guard let code = Int32(digits), code > 0, code <= ELAST, String(code) == digits else { return nil }
        return code
    }

    private static func guiDomainAvailable() -> Bool? {
        let query = Process()
        query.executableURL = BootPlan.launchctl
        query.arguments = ["print", BootPlan.domain]
        query.standardInput = FileHandle.nullDevice
        query.standardOutput = FileHandle.nullDevice
        query.standardError = FileHandle.nullDevice
        do {
            try query.run()
            query.waitUntilExit()
            guard query.terminationReason == .exit else { return nil }
            return query.terminationStatus == 0
        } catch { return nil }
    }

    // The local service can become ready in a few milliseconds. Back off
    // quickly on a slow import without repeatedly reading the log in a loop.
    static func startupPollDelay(attempt: Int) -> TimeInterval {
        attempt >= 4 ? 0.25 : Double(20 << max(0, attempt)) / 1000
    }

    static func poolService() -> Process {
        let service = Process()
        // The extension waits synchronously for this child, even on a
        // login-independent mount. Do not inherit the launcher's utility QoS.
        service.qualityOfService = .userInitiated
        return service
    }

    struct StartupStatus {
        fileprivate let plan: BootPlan
    }

    struct StartupMediaUnavailable: Error {}

    private static func checkReadOnlyStatus(_ report: Data, record: PoolRecord) throws {
        let status = String(decoding: report, as: UTF8.self)
        guard status.hasPrefix("\(record.pool) guid=\(record.guid) \(record.kind.rawValue)\nroot  ONLINE read=0 write=0 checksum=0\n"),
              status.split(separator:"\n").filter({ $0.contains("disk /dev/rdisk") && $0.hasSuffix(" ONLINE read=0 write=0 checksum=0") }).count == record.members.count else {
            throw PoolFailure(status)
        }
    }

    static func checkStartupStatus(_ record: PoolRecord, status: () throws -> Data,
                                   inventory: () throws -> Inventory) throws {
        let report: Data
        do {
            report = try status()
        } catch {
            guard let members = try? inventory().members(of: record),
                  !members.missing.isEmpty, members.suspect.isEmpty else { throw error }
            throw StartupMediaUnavailable()
        }
        try checkReadOnlyStatus(report, record: record)
    }

    func startupStatus(_ plan: BootPlan) throws -> StartupStatus {
        try checkAbsent()
        guard plan.record == record, plan.installed else { throw PoolFailure("OpenZFS – configuration") }
        let log = Logger(subsystem: BootPlan.label, category: "session")
        log.notice("Starting read-only pool status early=\(plan.early, privacy: .public)")
        try Self.checkStartupStatus(record, status: {
            try capture(plan.clientBroker, plan.command("status"), qualityOfService: .userInitiated)
        }, inventory: { try Inventory.startup(record) })
        log.notice("Read-only pool status verified")
        return StartupStatus(plan: plan)
    }

    func connect(startup: StartupStatus? = nil, manualStartup: ((MountStartup) -> Void)? = nil) throws {
        let installation = try InstallSessionLock.acquire(home: FileManager.default.homeDirectoryForCurrentUser)
        defer { close(installation) }
        let manual = manualStartup != nil
        let background = startup?.plan
        let bootLog = background.map { _ in Logger(subsystem: BootPlan.label, category: "session") }
        try checkAbsent()
        if let background {
            guard !manual, background.record == record, try tools.record(pool) == record else {
                throw PoolFailure("OpenZFS – configuration")
            }
        }
        try PoolServiceBuild.verifyForMount(host: tools.host, broker: background?.clientBroker ?? AccessPlan.broker) {
            try Tools.runGUIProcess($0, $1)
        }
        try checkAbsent()
        let logURL = Catalog.activityDir.appendingPathComponent(UUID().uuidString + ".log")
        let fd = open(logURL.path, O_RDWR | O_EXCL | O_CREAT | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PoolFailure("OpenZFS log") }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close(); try? FileManager.default.removeItem(at: logURL) }
        // The worker retains the descriptor for diagnostics even if the menu
        // exits. An interrupted one-time session leaves no named log behind.
        if manual, unlink(logURL.path) != 0 { throw PoolFailure("OpenZFS log") }
        func recent(after offset: off_t = 0) -> String {
            var st = stat()
            guard fstat(fd,&st) == 0 else { return "" }
            var buffer = [UInt8](repeating: 0, count: 8192)
            let n = pread(fd, &buffer, buffer.count, max(offset, st.st_size - 8192))
            return String(decoding: buffer.prefix(max(0,n)), as: UTF8.self)
        }
        // An offer belongs to one mount session. A later successful export
        // must never make an unanswered suggestion from an earlier one valid.
        if unlink(RenameOffer.path(pool).path) != 0 && errno != ENOENT {
            throw PoolFailure("OpenZFS – Finder")
        }
        let priorLabel = tools.label(record)
        let service = Self.poolService()
        if let background {
            service.executableURL = background.clientBroker
            service.arguments = background.command("serve")
        } else {
            service.executableURL = tools.cli
            service.arguments = try Request.guiMountCommand(record: record)
        }
        service.standardInput = FileHandle.nullDevice
        service.standardOutput = output
        service.standardError = output
        if let background {
            // Still under the shared pool lock. Never let a racing login
            // worker attempt a second writable import after an uncertain exit.
            guard background.installed else { throw PoolFailure("OpenZFS – approval changed") }
            try checkAbsent()
            try background.reserveImport()
        }
        // The helper may import and modify the pool as soon as it starts.
        // Keep this across crashes, even during mount negotiation.
        try Catalog.markExportPending(record)
        bootLog?.notice("Launching pool service")
        do {
            try service.run()
        } catch {
            bootLog?.error("Could not launch pool service")
            throw error
        }
        signal(SIGHUP, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        bootLog?.notice("Pool service started")
        let stopping = Mutex(false)
        let attached = Mutex<Mounted?>(nil)
        let stop: DispatchSourceSignal?
        if background != nil || manual {
            let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInitiated))
            source.setEventHandler {
                stopping.withLock { $0 = true }
                if let volume = attached.withLock({ $0 }),
                   let current = (try? Mounted.all())?.first(where: { $0.pool == pool && $0.id == volume.id }) {
                    try? current.eject()
                }
            }
            source.resume()
            stop = source
        } else {
            stop = nil
        }
        defer { stop?.cancel() }
        func checkStopping() throws {
            guard !stopping.withLock({ $0 }) else {
                throw PoolFailure(word("Das Verbinden wurde abgebrochen.", "Connecting was canceled.",
                                       "La connexion a été annulée.", "Se canceló la conexión."))
            }
        }
        var serving = false
        var problem: Error?
        do {
            let deadline = ProcessInfo.processInfo.systemUptime + 120
            var attempt = 0
            while !recent().split(separator:"\n").contains("Serving zfs://localhost/\(pool)") {
                try checkStopping()
                let running = service.isRunning
                guard running, ProcessInfo.processInfo.systemUptime < deadline else {
                    if running { bootLog?.error("Timed out waiting for pool service to report Serving") }
                    if background == nil {
                        let status = !running && service.terminationReason == .exit ? service.terminationStatus : nil
                        throw Tools.guiError(status: status, detail: recent())
                    }
                    throw PoolFailure("OpenZFS: " + recent())
                }
                Thread.sleep(forTimeInterval: Self.startupPollDelay(attempt: attempt))
                attempt += 1
            }
            serving = true
            bootLog?.notice("Pool service reported Serving")
            var context = recent()
            let healthDeadline = ProcessInfo.processInfo.systemUptime + 10
            attempt = 0
            while Activity.parseHealth(context, record: record) != "ONLINE", service.isRunning {
                try checkStopping()
                let remaining = healthDeadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { break }
                Thread.sleep(forTimeInterval: min(Self.startupPollDelay(attempt: attempt), remaining))
                attempt += 1
                context = recent()
            }
            guard service.isRunning, Activity.parseHealth(context, record: record) == "ONLINE" else {
                bootLog?.error("Pool service did not report ONLINE")
                throw PoolFailure(context)
            }
            bootLog?.notice("Pool service reported ONLINE")
            try checkStopping()
            try checkAbsent()
            if try tools.record(pool) != record { throw PoolFailure("OpenZFS – configuration") }
            let source = try Catalog.beginMount(record)
            let path: String
            do {
                let mode = background == nil ? "mount" : "mount-startup"
                let args = [mode, source]
                bootLog?.notice("Requesting FSKit mount")
                let data = manual ? try Tools.runGUIProcess(tools.activator, args) :
                    try capture(tools.activator, args, qualityOfService: background == nil ? nil : .userInitiated)
                path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
            } catch {
                bootLog?.error("FSKit mount command failed")
                // A late FSKit completion may already have published the volume.
                let current = try Mounted.all()
                guard background != nil || manual, current.count == 1, current[0].identity.source == source else { throw error }
                path = current[0].path
            }
            let mounts = try Mounted.all()
            guard mounts.count == 1, let volume = mounts.first, volume.pool == pool, !volume.readOnly,
                  volume.identity.source == source, volume.path == path else {
                bootLog?.error("FSKit mount verification failed")
                throw PoolFailure("FSKit mount verification")
            }
            attached.withLock { $0 = volume }
            if stopping.withLock({ $0 }) { try? volume.eject(); try checkStopping() }
            try Catalog.rememberMount(record, volume: volume, source: source)
            if background != nil {
                // Timestamp the successful mount before the separate launchd
                // query, which may race with login or take time to return.
                bootLog?.notice("FSKit volume present in mount table")
                if let available = Self.guiDomainAvailable() {
                    bootLog?.notice("FSKit mount verified gui_domain_available=\(available, privacy: .public)")
                } else {
                    bootLog?.notice("FSKit mount verified gui_domain_available=unknown")
                }
            } else if !manual {
                print(word("Terminal geöffnet lassen. Vor dem Trennen auswerfen und den Export abwarten.",
                           "Keep Terminal open. Eject and wait for export before disconnecting.",
                           "Gardez le Terminal ouvert. Éjectez le volume et attendez la fin de l’export.",
                           "Mantén Terminal abierto. Expulsa y espera a que termine la exportación."), path)
                _ = try? capture(URL(fileURLWithPath:"/usr/bin/open"), [volume.path])
            }
            manualStartup?(.mounted)
            let refreshAfter = ProcessInfo.processInfo.systemUptime + 3
            var refreshed = background?.early == true
            var lastSize: off_t = 0, lastUpdate = Date.distantPast
            var lastReport = Date.distantPast
            var latest: (state: String, compression: CompressionStats?)?
            while service.isRunning {
                guard let mounts = try? Mounted.all() else { Thread.sleep(forTimeInterval: 1); continue }
                if !mounts.contains(where: { $0.id == volume.id || $0.pool == pool }) { break }
                if !refreshed && ProcessInfo.processInfo.systemUptime >= refreshAfter {
                    refreshed = true
                    if let current = mounts.first(where: { $0.pool == pool && $0.id == volume.id }) {
                        tools.refreshFinder(current)
                    }
                }
                let now = Date()
                if now.timeIntervalSince(lastReport) > 5 {
                    // Only a new health record renews the sample. Unrelated
                    // diagnostics can also extend the same service log.
                    var statbuf = stat()
                    if fstat(fd, &statbuf) == 0, statbuf.st_size > lastSize {
                        let lines = recent(after: lastSize)
                        if let report = Activity.report(in: lines, record: record) {
                            latest = report
                            lastUpdate = now
                        }
                        lastSize = statbuf.st_size
                    }
                    if let latest, (0..<40).contains(now.timeIntervalSince(lastUpdate)) {
                        try? note("mount", latest.state, compression: latest.compression, timestamp: lastUpdate)
                    } else {
                        try? note("mount", "UNKNOWN")
                    }
                    lastReport = now
                }
                Thread.sleep(forTimeInterval: 0.5)
            }
        } catch {
            problem = error
            manualStartup?(.failed(error.localizedDescription))
        }
        // Never stop the service with a possibly live mount on an error path.
        if let problem {
            if !manual { print(problem.localizedDescription) }
            while service.isRunning {
                if let mounts = try? Mounted.all(), !mounts.contains(where: { $0.pool == pool }) { break }
                Thread.sleep(forTimeInterval: 1)
            }
        }
        func finishExport() throws {
            let confirmed = try completeExport(attached: attached.withLock { $0 })
            bootLog?.notice("Pool export completed")
            if let problem { throw MountFailureAfterExport(cause: problem) }
            if let label = tools.label(record), label.change != priorLabel?.change, label.name != pool {
                let offer = RenameOffer(record: record, label: label, timestamp: confirmed)
                try? JSONEncoder().encode(offer).write(to: RenameOffer.path(pool), options: .atomic)
            }
        }
        guard service.isRunning else {
            if serving && service.terminationReason == .exit && service.terminationStatus == 0 {
                try finishExport()
                return
            }
            let context = recent()
            if let bootLog {
                let status = service.terminationStatus
                let signaled = service.terminationReason == .uncaughtSignal
                bootLog.error("""
                    Pool service exited status=\(status, privacy: .public) \
                    signaled=\(signaled, privacy: .public) reported_serving=\(serving, privacy: .public)
                    """)
                if let code = Self.serviceErrno(in: context) {
                    bootLog.error("Pool service reported errno=\(code, privacy: .public)")
                }
            }
            if serving || context.contains("Clean export unconfirmed.") {
                throw UnconfirmedExport(detail: context)
            }
            throw PoolFailure("OpenZFS: " + context)
        }
        try? note("export", "running")
        if problem != nil { bootLog?.notice("Exporting pool after mount workflow failure") }
        let exited = DispatchSemaphore(value: 0)
        service.terminationHandler = { _ in exited.signal() }
        service.terminate()
        // A slow healthy export must keep its claims and finish. Continue
        // observing its result after publishing that confirmation is pending.
        if service.isRunning && exited.wait(timeout: .now() + .seconds(45)) == .timedOut && service.isRunning {
            try? note("export", "waiting")
            bootLog?.notice("Still waiting for the pool service to finish export")
        }
        service.waitUntilExit()
        guard service.terminationReason == .exit, service.terminationStatus == 0 else {
            let context = recent()
            if let bootLog {
                let signaled = service.terminationReason == .uncaughtSignal
                bootLog.error("Pool export failed status=\(service.terminationStatus, privacy: .public) signaled=\(signaled, privacy: .public)")
                if let code = Self.serviceErrno(in: context) {
                    bootLog.error("Pool service reported errno=\(code, privacy: .public)")
                }
            }
            throw UnconfirmedExport(detail: context)
        }
        try finishExport()
        if !manual {
            print("✓ \(pool) " + word("wurde exportiert.", "exported.", "exporté.", "exportado."))
        }
    }
}
