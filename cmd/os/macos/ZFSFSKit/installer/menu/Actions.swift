// SPDX-License-Identifier: CDDL-1.0
import AppKit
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
        case "mount", "status", "scrub": if extra.isEmpty { return }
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

    static func renameCommand(old: String, new: String, guid: String, finalize: Bool) throws -> [String] {
        try validate([finalize ? "finish-rename" : "rename", old, new, guid])
        return ["zpool", "rename", old, new, finalize ? "--gui-finalize" : "--gui-confirm-rename", guid]
    }

    static func rename(_ record: PoolRecord, to new: String, recovery: PoolRenameJournal?, finalize: Bool) throws {
        let arguments = try renameCommand(old: record.pool, new: new, guid: record.guid, finalize: finalize)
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
        for pool in [record.pool, new].sorted() {
            let lock = Catalog.activityDir.appendingPathComponent("\(pool).lock")
            let fd = open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            locks.append(fd)
            guard try BootPlan.lockIfAvailable(fd) else {
                throw PoolFailure(word("Vorgang läuft bereits.", "Operation already in progress.",
                                       "Opération déjà en cours.", "Operación en curso."))
            }
        }
        try Catalog.checkRename(record, to: new, recovery: recovery, finalize: finalize)
        let session = Session(tools: tools, record: record)
        let operation = finalize ? "finish-rename" : "rename"
        try session.note(operation, "running")
        do {
            try tools.runRenameCLI(arguments)
        } catch {
            try? session.note(operation, "failed")
            throw error
        }
        try? session.note(operation, "done")
    }

    static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // Only the interactive Terminal session can request sudo. No passwords,
    // shell startup files or CLI tools from PATH are used by the menu.
    @MainActor
    static func launch(_ args: [String], recheck: () throws -> Void = {}) async throws {
        try validate(args)
        try await Task.detached(priority: .userInitiated) {
            try Catalog.prepare()
            try Tools.installed.verify()
        }.value
        try recheck()
        guard let executable = Bundle.main.executableURL,
              let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal"),
              terminal.path == "/System/Applications/Utilities/Terminal.app" else {
            throw PoolFailure("Terminal.app")
        }
        let path = Catalog.activityDir.appendingPathComponent("OpenZFS-\(UUID().uuidString).command")
        let command = ([executable.path, "--action"] + args).map(quote).joined(separator:" ")
        let script = """
        #!/bin/zsh -f
        umask 077
        export PATH=/usr/bin:/bin:/usr/sbin:/sbin
        /bin/unlink "$0" || exit 1
        exec \(command)

        """
        let fd = open(path.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, 0o700)
        guard fd >= 0 else { throw PoolFailure("OpenZFS – Terminal") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: Data(script.utf8))
            try file.close()
        } catch {
            try? FileManager.default.removeItem(at: path)
            throw error
        }
        NSWorkspace.shared.open([path], withApplicationAt: terminal, configuration: .init()) { _, error in
            if let error {
                try? FileManager.default.removeItem(at: path)
                Task { @MainActor in NSAlert(error: error).runModal() }
            }
        }
    }

    static func run(_ args: [String]) throws {
        try validate(args)
        guard isatty(STDIN_FILENO) == 1, tcgetpgrp(STDIN_FILENO) == getpgrp(),
              getuid() > 0, getuid() == geteuid() else {
            throw PoolFailure("Terminal")
        }
        let pool = args[1]
        let op = args[0]
        let tools = Tools.installed
        try tools.verify()
        try Catalog.prepare()
        let lock = Catalog.activityDir.appendingPathComponent("\(pool).lock")
        let fd = open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw PoolFailure("OpenZFS – lock") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw PoolFailure(word("Vorgang läuft bereits.", "Operation already in progress.",
                                   "Opération déjà en cours.", "Operación en curso."))
        }
        let session: Session?
        if op == "create" || op == "register-config" || op == "finish-rename" {
            session = nil
        } else {
            session = Session(tools: tools, record: try tools.record(pool))
        }
        try session?.note(op,"running")
        do {
            if op == "mount", let session {
                try session.connect()
            } else {
                let cliArgs = try command(args)
                if op == "status", let session {
                    let result = String(decoding: try tools.runCLI(cliArgs, capture: true), as: UTF8.self)
                    print(result)
                    guard result.hasPrefix("\(pool) guid=\(session.record.guid) \(session.record.kind.rawValue)\nroot  ONLINE "),
                          !result.contains("DEGRADED"), !result.contains("UNAVAIL"),
                          !result.contains("UNHEALTHY"),
                          result.range(of: #"(read|write|checksum|errors)=[1-9]"#, options: .regularExpression) == nil else {
                        throw PoolFailure(word("Pool prüfen", "Check pool", "Vérifier le pool", "Revisar el pool"))
                    }
                } else {
                    _ = try tools.runCLI(cliArgs, capture: false)
                }
            }
            try session?.note(op,"done")
            print("✓ " + word("Vorgang abgeschlossen.", "Completed.", "Opération terminée.", "Operación completada."))
        } catch {
            try? session?.note(op,"failed")
            throw error
        }
    }
}
