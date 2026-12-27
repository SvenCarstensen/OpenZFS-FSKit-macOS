// SPDX-License-Identifier: CDDL-1.0
import Darwin
import Foundation

enum Request {
    static func validate(_ args: [String]) throws {
        guard args.count >= 2 else { throw PoolFailure("OpenZFS") }
        let name = args[1]
        func uuid(_ value: String) -> Bool { validMemberID(value) }
        guard nameOK(name) else { throw PoolFailure("OpenZFS – pool") }
        let extra = Array(args.dropFirst(2))
        switch args[0] {
        case "mount", "unmount", "status", "scrub", "register-created": if extra.isEmpty { return }
        case "snapshot": if extra.count == 1, nameOK(extra[0]) { return }
        case "destroy": if extra.count == 1, let guid = UInt64(extra[0]), guid > 0, String(guid) == extra[0] { return }
        case "rename", "finish-rename":
            if extra.count == 2, nameOK(extra[0]), name.caseInsensitiveCompare(extra[0]) != .orderedSame,
               let guid = UInt64(extra[1]), guid > 0, String(guid) == extra[1] { return }
        case "create":
            if extra.count == 4, extra.allSatisfy(uuid), Set(extra).count == 4 { return }
            if let level = extra.first, let kind = PoolLayout(rawValue: level.uppercased()),
               level == kind.rawValue.lowercased(), kind.permits(extra.count - 1),
               extra.dropFirst().allSatisfy(uuid), Set(extra.dropFirst()).count == extra.count - 1 { return }
        case "replace", "plan", "finalize": if extra.count == 2, extra.allSatisfy(uuid), extra[0] != extra[1] { return }
        case "register-config": if extra.count == 1, extra[0].hasPrefix("/"), !extra[0].contains("\n") { return }
        default: break
        }
        throw PoolFailure("OpenZFS – arguments")
    }

    static func command(_ args: [String]) throws -> [String] {
        try validate(args)
        let pool = args[1]
        let extra = Array(args.dropFirst(2))
        switch args[0] {
        case "status", "scrub": return ["zpool",args[0],pool]
        case "create": return ["zpool","create",pool] + extra + ["--confirm-create"]
        case "destroy": return ["zpool","destroy",pool,"--confirm-destroy-pool"] + extra
        case "rename", "finish-rename":
            return ["zpool", "rename", pool, extra[0], args[0] == "rename" ? "--confirm-rename" : "--finalize", extra[1]]
        case "replace", "plan", "finalize":
            let option = args[0] == "plan" ? [] : [args[0] == "replace" ? "--confirm-replace" : "--finalize"]
            return ["zpool","replace",pool] + extra + option
        case "snapshot": return ["zfs","snapshot",pool + "@" + extra[0]]
        case "register-config": return ["register-config"] + extra
        default: throw PoolFailure("OpenZFS – action")
        }
    }

    static func guiCommand(_ args: [String], expecting record: PoolRecord? = nil) throws -> [String] {
        try validate(args)
        if let record, record.pool != args[1] { throw PoolFailure("OpenZFS – pool") }
        if args[0] == "register-created" {
            guard let record else { throw PoolFailure("OpenZFS – creation recovery") }
            return try boundGUICommand(["register-created"], record: record)
        }
        if args[0] == "rename" || args[0] == "finish-rename" {
            let command = try renameCommand(old: args[1], new: args[2], guid: args[3], finalize: args[0] == "finish-rename")
            if let record { return try boundGUICommand(command, record: record) }
            return command
        }
        let command = try command(args)
        if let record { return try boundGUICommand(command, record: record) }
        return ["--gui"] + command
    }

    static func guiMountCommand(record: PoolRecord) throws -> [String] {
        try boundGUICommand(["serve-registered", record.pool, record.guid], record: record)
    }

    private static func boundGUICommand(_ command: [String], record: PoolRecord) throws -> [String] {
        let data = try JSONEncoder().encode(record.checked(record.pool))
        guard data.count <= 4096 else { throw PoolFailure("OpenZFS – pool") }
        return ["--gui", "--expect-record", String(decoding: data, as: UTF8.self)] + command
    }

    private static func lockPool(_ pool: String) throws -> Int32 {
        let lock = Catalog.activityDir.appendingPathComponent("\(pool).lock")
        let fd = open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            guard try BootPlan.lockIfAvailable(fd) else {
                throw PoolFailure(word("Vorgang läuft bereits.", "Operation already in progress.",
                                       "Opération déjà en cours.", "Operación en curso."))
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func healthyReport(_ report: String, record: PoolRecord) throws {
        guard report.hasPrefix("\(record.pool) guid=\(record.guid) \(record.kind.rawValue)\nroot  ONLINE "),
              !report.contains("DEGRADED"), !report.contains("UNAVAIL"), !report.contains("UNHEALTHY"),
              report.range(of: #"(read|write|checksum|errors)=[1-9]"#, options: .regularExpression) == nil else {
            throw PoolFailure(word("Pool prüfen", "Check pool", "Vérifier le pool", "Revisar el pool"))
        }
    }

    static func renameCommand(old: String, new: String, guid: String, finalize: Bool) throws -> [String] {
        try validate([finalize ? "finish-rename" : "rename", old, new, guid])
        return ["zpool", "rename", old, new, finalize ? "--gui-finalize" : "--gui-confirm-rename", guid]
    }

    static func rename(_ record: PoolRecord, to new: String, recovery: PoolRenameJournal?, finalize: Bool) throws {
        let arguments = try guiCommand([finalize ? "finish-rename" : "rename", record.pool, new, record.guid],
                                       expecting: record)
        guard getuid() > 0, getuid() == geteuid(), (!finalize || recovery != nil),
              recovery.map({ $0.original == record && $0.newName == new }) != false else {
            throw PoolFailure("OpenZFS – rename")
        }
        let tools = Tools.installed
        try tools.verify()
        try Catalog.prepare()
        var locks: [Int32] = []
        defer { locks.forEach { close($0) } }
        // Interlock with both mount targets until the verified CLI transaction exits.
        for pool in [record.pool, new].sorted() { locks.append(try lockPool(pool)) }
        try Catalog.checkRename(record, to: new, recovery: recovery, finalize: finalize)
        let session = Session(tools: tools, record: record)
        let operation = finalize ? "finish-rename" : "rename"
        try session.note(operation, "running")
        do {
            _ = try tools.runGUICLI(arguments)
        } catch {
            try? session.note(operation, "failed")
            throw error
        }
        try? session.note(operation, "done")
    }

    static func runGUI(_ args: [String], expecting expected: PoolRecord? = nil,
                       recheck: (@Sendable () throws -> Void)? = nil,
                       progress: (@Sendable (PoolScanProgress) -> Void)? = nil,
                       tools: Tools = .installed,
                       verify: (Tools) throws -> Void = { _ = try $0.verify() }) throws -> String {
        let arguments = try guiCommand(args, expecting: expected)
        let op = args[0], pool = args[1]
        guard getuid() > 0, getuid() == geteuid(), op != "rename", op != "finish-rename" else {
            throw PoolFailure("OpenZFS – action")
        }
        try verify(tools)
        try Catalog.prepare()
        let lock = try lockPool(pool)
        defer { close(lock) }
        try recheck?()
        let session: Session?
        if op == "create" || op == "register-config" || op == "register-created" {
            session = nil
        } else {
            let record = try tools.record(pool)
            guard expected == nil || expected == record else {
                throw PoolFailure(word("Die Pool-Registrierung hat sich geändert.", "The pool registration has changed.",
                                       "L’enregistrement du pool a changé.", "El registro del pool ha cambiado."))
            }
            session = Session(tools: tools, record: record)
        }
        try session?.note(op, "running")
        do {
            let diagnostics: (@Sendable (String) -> Void)?
            if let progress {
                diagnostics = { line in
                    if let update = PoolScanProgress.parse(line, pool: pool) { progress(update) }
                }
            } else {
                diagnostics = nil
            }
            let report = String(decoding: try tools.runGUICLI(arguments, onDiagnostic: diagnostics), as: UTF8.self)
            if op == "status", let session {
                do { try healthyReport(report, record: session.record) }
                catch {
                    let detail = Tools.guiDiagnosticDetail(report)
                    throw PoolFailure(detail.isEmpty ? error.localizedDescription : error.localizedDescription + "\n\n" + detail)
                }
            }
            if op == "register-created", let expected {
                let receiptPath = Catalog.createRecoveryFile(pool)
                if (try? Catalog.read(receiptPath, as: PoolRecord.self)) == expected { _ = unlink(receiptPath.path) }
            }
            try? session?.note(op, "done")
            return report
        } catch {
            try? session?.note(op, "failed")
            throw error
        }
    }

    static func creationRecoveryRecord(_ failure: GUIProcessError, proposal: PoolProposal) -> PoolRecord? {
        guard failure.status == 126 else { return nil }
        let prefix = "OpenZFS-Create-Recovery "
        let lines = String(decoding: failure.output, as: UTF8.self)
            .split(whereSeparator: \.isNewline).filter { $0.hasPrefix(prefix) }
        guard lines.count == 1, let json = lines.first?.dropFirst(prefix.count), json.utf8.count <= 4096,
              let record = try? JSONDecoder().decode(PoolRecord.self, from: Data(json.utf8)).checked(proposal.name),
              record.layout == proposal.layout, record.members == proposal.drives.map(\.uuid),
              record.sizes == proposal.drives.map(\.size) else { return nil }
        return record
    }

    static func rememberCreateRecovery(_ record: PoolRecord) throws {
        let data = try JSONEncoder().encode(record.checked(record.pool))
        try Catalog.prepare()
        let lock = try lockPool(record.pool)
        defer { close(lock) }
        let temp = try stageConfig(data)
        defer { _ = unlink(temp.path) }
        let receiptPath = Catalog.createRecoveryFile(record.pool)
        if renamex_np(temp.path, receiptPath.path, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            guard code == EEXIST, (try? Catalog.read(receiptPath, as: PoolRecord.self)) == record else {
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
        }
    }

    static func stageConfig(_ data: Data) throws -> URL {
        try Catalog.prepare()
        let url = Catalog.activityDir.appendingPathComponent("registration-\(UUID().uuidString).json")
        let fd = open(url.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            try file.close()
            return url
        } catch {
            try? file.close()
            _ = unlink(url.path)
            throw error
        }
    }

    static func runManualMount(_ params: [String]) throws {
        signal(SIGPIPE, SIG_IGN)
        signal(SIGHUP, SIG_IGN)
        var sentStartup = false
        func send(_ outcome: MountStartup) {
            guard !sentStartup else { return }
            sentStartup = true
            let event: MountStartup
            switch outcome {
            case .mounted: event = .mounted
            case .failed(let reason):
                let detail = Tools.guiDiagnosticDetail(reason)
                event = .failed(detail.isEmpty ? Tools.guiError(status: nil, detail: "").reason : detail)
            }
            if let data = try? JSONEncoder().encode(event) {
                try? FileHandle.standardOutput.write(contentsOf: data + Data([10]))
            }
        }
        do {
            guard params.count == 2, nameOK(params[0]), getuid() > 0, getuid() == geteuid() else {
                throw PoolFailure("OpenZFS – mount")
            }
            let pool = params[0]
            guard isatty(STDIN_FILENO) == 0,
                  let payload = try FileHandle.standardInput.read(upToCount: 4097), payload.count <= 4096 else {
                throw PoolFailure("OpenZFS – mount request")
            }
            let expected = try JSONDecoder().decode(PoolRecord.self, from: payload).checked(pool)
            let tools = Tools.installed
            try tools.verify()
            // The caller can be the menu or a CLI that exits once mounted.
            if getpgrp() != getpid(), setsid() < 0 { throw PoolFailure("OpenZFS – mount session") }
            guard expected.guid == params[1] else { throw PoolFailure("OpenZFS – mount request") }
            try withManualMount(expected, endpointHelper: tools.poolHelper, currentRecord: { try tools.record(pool) }) {
                let session = Session(tools: tools, record: expected)
                try session.note("mount", "running")
                do {
                    try session.connect(manualStartup: send)
                } catch {
                    session.noteFailure(error)
                    throw error
                }
            }
        } catch {
            send(.failed(error.localizedDescription))
            throw error
        }
    }

    static func withManualMount(_ record: PoolRecord, endpointHelper: URL, scheme: String = "zfs",
                                currentRecord: () throws -> PoolRecord, catalog: () throws -> Catalog = { try Catalog.scan() },
                                connect: () throws -> Void) throws {
        try Catalog.prepare()
        let lock = try lockPool(record.pool)
        defer { close(lock) }
        let failure = PoolFailure(word("Prüfe den Pool und seine Laufwerke.", "Check the pool and its drives.",
                                       "Vérifiez le pool et ses disques.", "Comprueba el pool y sus unidades."))
        let current = try catalog()
        guard try currentRecord() == record, let row = current.rows.first(where: { $0.pool == record.pool }),
              BootPlan.eligible(row, record: record, pending: current.pending[record.pool], reconnecting: true) else {
            throw failure
        }
        if let volume = try Mounted.all(scheme: scheme).first {
            try Tools.withIdleEndpoint(endpointHelper) {
                let mounts = try Mounted.all(scheme: scheme)
                guard try currentRecord() == record, mounts.count == 1, let latest = mounts.first,
                      latest.identity.sameVolume(as: volume.identity),
                      Catalog.interruptedMount(record, mounts: mounts) else { throw failure }
                try latest.ejectInterrupted()
                guard try Mounted.all(scheme: scheme).isEmpty else { throw failure }
                Catalog.clearMountReceipt(record, volume: latest)
            }
        }
        guard try Mounted.all(scheme: scheme).isEmpty else { throw failure }
        try connect()
    }

    static func run(_ args: [String]) throws {
        try validate(args)
        let pool = args[1]
        let op = args[0]
        guard getuid() > 0, getuid() == geteuid() else { throw PoolFailure("OpenZFS – account") }
        if op != "mount" && op != "unmount" {
            guard isatty(STDIN_FILENO) == 1, tcgetpgrp(STDIN_FILENO) == getpgrp() else {
                throw PoolFailure("Terminal")
            }
        }
        let tools = Tools.installed
        try tools.verify()
        if op == "unmount" {
            let volumes = try Mounted.all().filter { $0.pool == pool }
            guard volumes.count == 1, let volume = volumes.first else {
                throw PoolFailure(word("Der Pool ist nicht verbunden.", "The pool is not mounted.",
                                       "Le pool n’est pas monté.", "El pool no está montado."))
            }
            try volume.eject()
            return
        }
        if op == "mount" {
            let record = try tools.record(pool)
            let plan = BootPlan(record)
            if plan.installed {
                print(try plan.reconnectAndWait().path)
            } else {
                let worker = try ManualMount.start(record)
                switch worker.waitForStartup() {
                case .mounted:
                    guard let volume = try Mounted.all().first(where: { $0.pool == pool }) else {
                        throw PoolFailure("FSKit mount verification")
                    }
                    print(volume.path)
                case .failed(let reason):
                    throw PoolFailure(reason)
                }
            }
            return
        }
        try Catalog.prepare()
        let lock = try lockPool(pool)
        defer { close(lock) }
        let session: Session?
        if op == "create" || op == "register-config" || op == "finish-rename" {
            session = nil
        } else {
            session = Session(tools: tools, record: try tools.record(pool))
        }
        try session?.note(op,"running")
        do {
            let cliArgs = try command(args)
            if op == "status", let session {
                let result = String(decoding: try tools.runCLI(cliArgs, capture: true), as: UTF8.self)
                print(result)
                try healthyReport(result, record: session.record)
            } else {
                _ = try tools.runCLI(cliArgs, capture: false)
            }
            try session?.note(op,"done")
            print("✓ " + word("Vorgang abgeschlossen.", "Completed.", "Opération terminée.", "Operación completada."))
        } catch {
            try? session?.note(op,"failed")
            throw error
        }
    }
}

enum MountStartup: Codable, Sendable {
    case mounted
    case failed(String)
}

struct ManualMount: Sendable {
    private let process: Process
    private let control: FileHandle
    private let diagnostics: FileHandle

    static func start(_ record: PoolRecord) throws -> ManualMount {
        try Tools.installed.verify()
        guard let executable = Bundle.main.executableURL else { throw PoolFailure("OpenZFS Menu") }
        let process = Session.poolService(), control = Pipe(), diagnostics = Pipe()
        let request = Pipe()
        let payload = try JSONEncoder().encode(record.checked(record.pool))
        try request.fileHandleForWriting.write(contentsOf: payload)
        try request.fileHandleForWriting.close()
        process.executableURL = executable
        process.arguments = ["--mount-session", record.pool, record.guid]
        process.standardInput = request.fileHandleForReading
        process.standardOutput = control
        process.standardError = diagnostics
        try process.run()
        return ManualMount(process: process, control: control.fileHandleForReading,
                           diagnostics: diagnostics.fileHandleForReading)
    }

    func waitForStartup() -> MountStartup {
        defer { try? control.close() }
        do {
            var message = Data()
            while message.count < 65536, let byte = try control.read(upToCount: 1), !byte.isEmpty {
                if byte.first == 10 { return try JSONDecoder().decode(MountStartup.self, from: message) }
                message.append(byte)
            }
        } catch {
            return .failed(error.localizedDescription)
        }
        return .failed(word("Die Verbindung des Pools konnte nicht bestätigt werden.",
                            "The pool connection could not be confirmed.",
                            "La connexion du pool n’a pas pu être confirmée.",
                            "No se pudo confirmar la conexión del pool."))
    }

    func waitForExport() -> PoolFailure? {
        let data = (try? Tools.drainGUIOutput(diagnostics, limit: 4096, keepTail: true)) ?? Data()
        process.waitUntilExit()
        if process.terminationReason == .exit, process.terminationStatus == 0 { return nil }
        let status = process.terminationReason == .exit ? process.terminationStatus : nil
        return Tools.guiError(status: status, detail: String(decoding: data, as: UTF8.self))
    }
}
