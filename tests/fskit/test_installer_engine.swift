// SPDX-License-Identifier: CDDL-1.0

#if TESTING
import Darwin
import Foundation
import Security

private let fm = FileManager.default

private func expect(_ condition: @autoclosure () throws -> Bool, _ why: String) throws {
    guard try condition() else { throw InstallerError("Test failed: \(why)") }
}

private func mustFail(containing fragment: String, _ operation: () throws -> Void) throws {
    do {
        try operation()
    } catch {
        try expect(error.localizedDescription.contains(fragment), error.localizedDescription)
        return
    }
    throw InstallerError("Test failed: expected an error containing \(fragment)")
}

private struct Fixture {
    let home: URL
    let payload: URL
    let external: URL
    var applications: URL { home.appendingPathComponent("Applications") }
    var app: URL { applications.appendingPathComponent("ZFSFSKit.app") }
    var bin: URL { home.appendingPathComponent(".local/bin") }
    var profile: URL { home.appendingPathComponent(".zprofile") }

    init(_ root: URL, name: String) throws {
        let directory = root.appendingPathComponent(name)
        home = directory.appendingPathComponent("Test Home")
        payload = directory.appendingPathComponent("Installer.app/Contents/Helpers/ZFSFSKit.app")
        external = directory.appendingPathComponent("other-cli")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try fm.createDirectory(at: external, withIntermediateDirectories: true)
        for tool in InstallTransaction.cliTools {
            let file = payload.appendingPathComponent(tool.path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        try Data("new".utf8).write(to: payload.appendingPathComponent("fixture-signer"))
    }

    func transaction(language: InstallLanguage = .de,
                     checkExisting: @escaping (URL) throws -> Void = { _ in },
                     inactive: @escaping () throws -> Void = {},
                     otherApps: @escaping (URL) throws -> Void = { _ in },
                     prepare: @escaping (ExtensionReplacement) throws -> Void = { _ in },
                     register: @escaping (URL, Bool) throws -> Void = { _, _ in },
                     published: @escaping (URL) throws -> String? = { _ in nil },
                     copy: @escaping (URL, URL) throws -> Void = {
                         try fm.copyItem(at: $0, to: $1)
                     }) -> InstallTransaction {
        InstallTransaction(
            home: home, payload: payload, language: language, alternateCLI: [external],
            verifyPayload: { url in
                guard (try? self.version(at: url)) == "new" else {
                    throw InstallerError("Test-Signatur ungültig.")
                }
                return ["Signierter Testbuild"]
            },
            verifyExisting: { url in
                try checkExisting(url)
                guard let version = try? self.version(at: url), ["new", "old"].contains(version) else {
                    throw InstallerError("Test-Signatur ungültig.")
                }
                return Data(version.utf8)
            },
            prepareExtension: { _, _, phase, _ in try inactive(); try prepare(phase) },
            checkOtherApps: otherApps, copy: copy, updateRegistration: register, verifyPublished: published
        )
    }

    func previous(_ version: String = "old") throws {
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        try Data(version.utf8).write(to: app.appendingPathComponent("fixture-signer"))
    }

    func version(at url: URL? = nil) throws -> String {
        try String(contentsOf: (url ?? app).appendingPathComponent("fixture-signer"), encoding: .utf8)
    }

    func assertNoStage() throws {
        for directory in [home, applications] where fm.fileExists(atPath: directory.path) {
            let files = try fm.contentsOfDirectory(atPath: directory.path)
            try expect(!files.contains { $0.hasPrefix(".openzfs-fskit.") }, "staging should be removed")
        }
    }
}

private func checkAppMetadataChanges(_ root: URL) throws {
    let attribute = "org.openzfsonosx.installer-test"
    func setMarker(_ app: URL) throws {
        var value: UInt8 = 1
        try expect(setxattr(app.path, attribute, &value, 1, 0, XATTR_NOFOLLOW) == 0, "set fixture marker")
    }
    func touchStatusTime(_ app: URL) throws {
        var before = stat(), after = stat()
        try expect(lstat(app.path, &before) == 0, "stat original fixture")
        try setMarker(app)
        try expect(removexattr(app.path, attribute, XATTR_NOFOLLOW) == 0, "remove fixture marker")
        try expect(lstat(app.path, &after) == 0 && before.st_ino == after.st_ino &&
                   before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec &&
                   before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec &&
                   (before.st_ctimespec.tv_sec != after.st_ctimespec.tv_sec ||
                    before.st_ctimespec.tv_nsec != after.st_ctimespec.tv_nsec), "isolated directory ctime drift")
    }
    func addACL(_ app: URL) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/chmod")
        task.arguments = ["+a", "everyone allow readattr", app.path]
        try task.run()
        task.waitUntilExit()
        try expect(task.terminationStatus == 0, "add ACL to disposable fixture")
    }

    let refreshed = try Fixture(root, name: "app-status-refresh")
    try refreshed.previous()
    try addACL(refreshed.app)
    let update = refreshed.transaction(prepare: { phase in
        if phase == .preview || phase == .publish { try touchStatusTime(refreshed.app) }
    })
    _ = try update.install(includeCLI: false, updatePath: false) { _, _ in }
    try expect(try refreshed.version() == "new", "update tolerates incidental status time changes")
    try refreshed.assertNoStage()

    let mutations: [(String, (URL) throws -> Void)] = [
        ("access-mode", { try fm.setAttributes([.posixPermissions: 0o711], ofItemAtPath: $0.path) }),
        ("acl", addACL),
        ("user-attribute", setMarker),
        ("other-valid-build", { app in
            // Editing a child in place does not update the directory timestamps.
            try Data("new".utf8).write(to: app.appendingPathComponent("fixture-signer"))
        }),
        ("replaced-directory", { app in
            try fm.moveItem(at: app, to: app.appendingPathExtension("original"))
            try fm.createDirectory(at: app, withIntermediateDirectories: false)
            try Data("old".utf8).write(to: app.appendingPathComponent("fixture-signer"))
        })
    ]
    for (name, mutate) in mutations {
        let fixture = try Fixture(root, name: "app-change-" + name)
        try fixture.previous()
        let guarded = fixture.transaction(prepare: { phase in
            if phase == .publish { try mutate(fixture.app) }
        })
        try mustFail(containing: EngineMessage.destinationChanged.text(.de)) {
            _ = try guarded.install(includeCLI: false, updatePath: false) { _, _ in }
        }
        try expect(try fixture.version() == (name == "other-valid-build" ? "new" : "old"), "preserve changed app: " + name)
        try fixture.assertNoStage()
    }

    let swapped = try Fixture(root, name: "changed-displaced-app")
    try swapped.previous()
    var checkedBackup = false
    let lateChange = swapped.transaction(checkExisting: { url in
        if url != swapped.app {
            // The swap moved the original here. Model an edit through an open descriptor.
            try Data("new".utf8).write(to: url.appendingPathComponent("fixture-signer"))
            checkedBackup = true
        }
    })
    try mustFail(containing: EngineMessage.concurrentDestinationChange.text(.de)) {
        _ = try lateChange.install(includeCLI: false, updatePath: false) { _, _ in }
    }
    try expect(checkedBackup && (try swapped.version()) == "new", "restore the concurrently changed original")
    try expect(!fm.fileExists(atPath: swapped.app.appendingPathComponent("Contents").path), "restore its exact directory")
    try swapped.assertNoStage()

    let damaged = try Fixture(root, name: "status-refresh-invalid-signature")
    try damaged.previous()
    let recheck = damaged.transaction(prepare: { phase in
        if phase == .publish {
            try touchStatusTime(damaged.app)
            try Data("invalid".utf8).write(to: damaged.app.appendingPathComponent("fixture-signer"))
        }
    })
    try mustFail(containing: "Signatur ungültig") {
        _ = try recheck.install(includeCLI: false, updatePath: false) { _, _ in }
    }
    try expect(try damaged.version() == "invalid", "preserve concurrent edit after signature check")
    try damaged.assertNoStage()
}

private func checkModulePaths() throws {
    let userTemporaryDirectory = fm.temporaryDirectory
    for parent in [URL(fileURLWithPath: "/private/tmp"), userTemporaryDirectory] {
        let root = parent.appendingPathComponent("fskit-path-test-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let app = root.appendingPathComponent("Fixture.app")
        let binary = app.appendingPathComponent(InstallEngine.extensionExecutable)
        try fm.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: binary)
        guard let ptr = realpath(app.path, nil) else { throw InstallerError("Fixture path unavailable") }
        let physical = String(cString: ptr)
        free(ptr)
        let physicalURL = URL(fileURLWithPath: physical)
        let expected = physicalURL.appendingPathComponent(InstallEngine.extensionRelativePath)
        let paths = physical.hasPrefix("/private/tmp/") || physical.hasPrefix("/private/var/")
            ? [physical, String(physical.dropFirst("/private".count))] : [physical]
        for path in paths {
            try expect(try InstallEngine.checkedModuleBundle(in: URL(fileURLWithPath: path)).path == expected.path,
                       "accept physical module and standard system aliases")
        }
        let alias = root.appendingPathComponent("Redirect.app")
        try fm.createSymbolicLink(at: alias, withDestinationURL: app)
        try mustFail(containing: EngineMessage.extensionIdentity.text(.preferred)) {
            _ = try InstallEngine.checkedModuleBundle(in: alias)
        }
        try fm.removeItem(at: binary)
        let other = root.appendingPathComponent("other-binary")
        try Data().write(to: other)
        try fm.createSymbolicLink(at: binary, withDestinationURL: other)
        try mustFail(containing: EngineMessage.extensionIdentity.text(.preferred)) {
            _ = try InstallEngine.checkedModuleBundle(in: app)
        }
    }
}

private func checkProfiles() throws {
    let now = Date(timeIntervalSince1970: 100)
    let certificate = Data([1, 2, 3])
    let device = "12345678-0000000000000000"
    let id = "test.openzfs.fskit"
    let team = "TESTTEAM01"
    var profile: [String: Any] = [
        "Entitlements": ["com.apple.application-identifier": "\(team).\(id)",
                         "com.apple.developer.team-identifier": team],
        "TeamIdentifier": [team],
        "Platform": ["OSX"],
        "ExpirationDate": Date(timeIntervalSince1970: 200),
        "DeveloperCertificates": [certificate],
        "ProvisionedDevices": [device],
    ]
    func validate(channel: SigningChannel = .development, mac: String? = "12345678-0000000000000000",
                  signer: Data = Data([1, 2, 3]), language: InstallLanguage = .de) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: profile, format: .xml, options: 0)
        do {
            try validateProfile(data, label: "Test", id: id, team: team, channel: channel,
                                device: mac, certificate: signer, now: now)
        } catch {
            throw InstallerError.localized(error, for: language, fallback: .preflightFailed)
        }
    }

    try validate(mac: device.lowercased())
    try mustFail(containing: "nicht registriert") { try validate(mac: device + "0") }
    try mustFail(containing: "profil de développement Apple (Test)") { try validate(mac: nil, language: .fr) }
    try mustFail(containing: "passt nicht") { try validate(signer: Data([4])) }
    try mustFail(containing: "ungeeignet") { try validate(channel: .developerID, mac: nil) }
    profile["ProvisionsAllDevices"] = true
    try validate(channel: .developerID, mac: nil)
    profile["ExpirationDate"] = now
    try mustFail(containing: "abgelaufen") { try validate() }
}

private func checkLanguages(_ root: URL) throws {
    try expect(InstallLanguage.preferred(from: ["ja-JP", "fr-CA", "de"]) == .fr, "first supported language")
    try expect(InstallLanguage.preferred(from: ["es_419", "en-US"]) == .es, "language region")
    try expect(InstallLanguage.preferred(from: ["ja-JP"]) == .en, "English fallback")

    for key in EngineMessage.allCases {
        for language in InstallLanguage.allCases {
            let placeholder = "TOOL-IN-TEST"
            let template = key.text(language)
            try expect(!template.isEmpty, "translation missing for \(key) in \(language)")
            try expect(template.contains("%@") == key.text(.en).contains("%@"), "placeholder coverage")
            let formatted = key.text(language, placeholder)
            try expect(!formatted.contains("%@"), "placeholder replaced")
            try expect(formatted.contains(placeholder) == template.contains("%@"), "argument retained")
        }
    }

    let expectations: [(InstallLanguage, String, String, String)] = [
        (.de, "Installer-Konfiguration", "Installation abgeschlossen.", "Der vorhandene Befehl zfs-fskit"),
        (.en, "installer configuration", "Installation complete.", "The existing zfs-fskit command"),
        (.fr, "configuration du programme d’installation", "Installation terminée.", "La commande zfs-fskit"),
        (.es, "configuración del instalador", "Instalación completada.", "Se conservará el comando zfs-fskit"),
    ]
    for (language, missingConfig, finished, commandKept) in expectations {
        try mustFail(containing: missingConfig) {
            _ = try InstallEngine.preflight(includeCLI: false, updatePath: false, language: language)
        }
        try mustFail(containing: missingConfig) {
            _ = try InstallEngine.install(includeCLI: false, updatePath: false, language: language) { _, _ in }
        }
        let fixture = try Fixture(root, name: "language-\(language.rawValue)")
        try fm.createDirectory(at: fixture.bin, withIntermediateDirectories: true)
        try Data("foreign".utf8).write(to: fixture.bin.appendingPathComponent("zfs-fskit"))
        let transaction = fixture.transaction(language: language)
        let preflight = try transaction.preflight(includeCLI: true, updatePath: false)
        try expect(preflight.contains { $0.contains(commandKept) }, "preflight in requested language")
        var status = ""
        let results = try transaction.install(includeCLI: true, updatePath: false) { _, message in
            status = message
        }
        try expect(status == finished, "progress in requested language")
        try expect(results.contains { $0.contains(commandKept) }, "result in requested language")
    }
}

private struct RunningProbe {
    let child: Process
    let identity: ExtensionProcess

    init(_ url: URL, mode: String) throws {
        let child = Process(), ready = Pipe()
        child.executableURL = url
        child.arguments = [mode]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = ready
        child.standardError = FileHandle.nullDevice
        try child.run()
        let pipe = ready.fileHandleForReading
        defer { try? pipe.close() }
        var pollEvent = pollfd(fd: pipe.fileDescriptor, events: Int16(POLLIN), revents: 0)
        do {
            try expect(poll(&pollEvent, 1, 2000) == 1, "disposable process readiness")
            try expect(try pipe.read(upToCount: 7)?.starts(with: Data("ready".utf8)) == true, "disposable process started")
            identity = try ExtensionProcess(pid: child.processIdentifier, path: url.path, requireLaunchd: false)
        } catch {
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            child.waitUntilExit()
            throw error
        }
        self.child = child
    }

    func close() {
        if child.isRunning { try? identity.signal(SIGKILL) }
        child.waitUntilExit()
    }
}

private func checkProcessShutdown(_ root: URL) throws {
    let old = root.appendingPathComponent("fixture-old")
    let new = root.appendingPathComponent("fixture-new")
    let module = root.appendingPathComponent("ZFSFSKit")
    try fm.copyItem(at: old, to: module)
    let stopped = try RunningProbe(module, mode: "term")
    defer { stopped.close() }
    let ps = Process(), psOutput = Pipe()
    ps.executableURL = URL(fileURLWithPath: "/bin/ps")
    ps.arguments = ["-p", String(stopped.identity.pid), "-ww", "-o", "pid=,uid=,comm="]
    ps.standardOutput = psOutput
    try ps.run()
    let staleRow = String(decoding: psOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    ps.waitUntilExit()
    try expect(ps.terminationStatus == 0 && staleRow.hasSuffix("\(module.path)\n"), "capture actual module row")
    let stoppedHash = try stopped.identity.codeDirectoryHash()
    try ExtensionShutdown.stop(stopped.identity, recheck: { [stopped.identity] }, grace: 0.3)
    stopped.child.waitUntilExit()
    try expect(stopped.child.terminationReason == .uncaughtSignal &&
               stopped.child.terminationStatus == SIGTERM, "ordinary termination comes first")
    let exitedPID = stopped.identity.pid
    let beforeAudit = try ModuleRuntime.readIfRunning(pid: exitedPID) {
        try ExtensionProcess(pid: exitedPID, path: module.path, requireLaunchd: false)
    }
    try expect(beforeAudit == nil, "a process that exits after enumeration allows a cold probe")
    let beforeHash = try ModuleRuntime.readIfRunning(pid: exitedPID) {
        try stopped.identity.codeDirectoryHash()
    }
    try expect(beforeHash == nil, "a process that exits after audit-token lookup allows a cold probe")

    let otherRow = "\(getpid()) \(getuid()) /tmp/installer-engine-test\n"
    let id = "org.example.openzfs"
    for checkWorkers in [true, false] {
        let scanned = try InstallEngine.scanExtensionProcesses(otherRow + staleRow, id: id, path: module.path,
                                                                checkWorkers: checkWorkers)
        try expect(scanned.isEmpty, "discard the actual row of a reaped extension")
    }
    let workspaceOnly = try InstallEngine.scanExtensionProcesses(otherRow, id: id, path: module.path,
                                                                  checkWorkers: true, listedExtensionPIDs: [exitedPID])
    try expect(workspaceOnly.isEmpty, "discard a vanished Workspace extension missing from ps")
    let staleWorker = "\(exitedPID) \(getuid()) /tmp/zfs-fskit-pool\n"
    let workspaceWorker = try InstallEngine.scanExtensionProcesses(otherRow + staleWorker, id: id, path: module.path,
                                                                    checkWorkers: true, listedPoolPIDs: [exitedPID])
    try expect(workspaceWorker.isEmpty, "discard a vanished worker from both snapshots")
    try mustFail(containing: EngineMessage.extensionResources.text(.preferred)) {
        _ = try InstallEngine.scanExtensionProcesses(otherRow, id: id, path: module.path,
                                                     checkWorkers: true, lease: stopped.identity)
    }
    try expect(try !InstallEngine.verifyRunningProcesses([stopped.identity], hash: stoppedHash),
               "a reaped module after enumeration leaves verification pending")
    try expect(try InstallEngine.stoppableProcesses([stopped.identity], path: module.path, previousHash: stoppedHash,
                                                    incomingHash: nil, phase: .publish).isEmpty,
               "replacement skips a module that exits before hash and resource inspection")

    let stubborn = try RunningProbe(old, mode: "ignore")
    defer { stubborn.close() }
    let foreign = try RunningProbe(new, mode: "ignore")
    defer { foreign.close() }
    let foreignRow = "\(foreign.identity.pid) \(getuid()) \(module.path)\n"
    try mustFail(containing: EngineMessage.extensionIdentity.text(.preferred)) {
        _ = try InstallEngine.scanExtensionProcesses(otherRow + foreignRow, id: id, path: module.path,
                                                     checkWorkers: true)
    }
    try mustFail(containing: EngineMessage.extensionIdentity.text(.preferred)) {
        _ = try InstallEngine.scanExtensionProcesses(otherRow, id: id, path: module.path, checkWorkers: true,
                                                     listedExtensionPIDs: [foreign.identity.pid])
    }
    try mustFail(containing: EngineMessage.runningApp.text(.preferred)) {
        _ = try InstallEngine.scanExtensionProcesses(otherRow, id: id, path: module.path, checkWorkers: true,
                                                     listedPoolPIDs: [foreign.identity.pid])
    }
    try expect(try InstallEngine.verifyRunningProcesses([stopped.identity, stubborn.identity], hash: stoppedHash),
               "verification still accepts a matching live module")
    try mustFail(containing: EngineMessage.verifyExtension.text(.preferred)) {
        _ = try InstallEngine.verifyRunningProcesses([stubborn.identity, foreign.identity], hash: stoppedHash)
    }
    try mustFail(containing: EngineMessage.extensionIdentity.text(.preferred)) {
        _ = try ModuleRuntime.readIfRunning(pid: stubborn.identity.pid) {
            try ExtensionProcess(pid: stubborn.identity.pid, path: new.path, requireLaunchd: false)
        }
    }
    let liveHash = try ModuleRuntime.readIfRunning(pid: stubborn.identity.pid) {
        try stubborn.identity.codeDirectoryHash()
    }
    let expectedHash = try ModuleRuntime.signingInfo(old)[kSecCodeInfoUnique as String] as? Data
    try expect(liveHash != nil && liveHash == expectedHash, "preserve a verified live process's hash")
    try ExtensionShutdown.stop(stubborn.identity, recheck: { [foreign.identity] })
    try expect(stubborn.child.isRunning && foreign.child.isRunning, "foreign PID is untouched")
    var scans = 0
    try mustFail(containing: "A pool became active") {
        try ExtensionShutdown.stop(stubborn.identity, recheck: {
            scans += 1
            if scans == 2 { throw InstallerError("A pool became active") }
            return [stubborn.identity]
        }, grace: 0.15)
    }
    try expect(stubborn.child.isRunning, "a newly active pool blocks escalation")
    try ExtensionShutdown.stop(stubborn.identity, recheck: {
        try stubborn.identity.checkResources()
        return [stubborn.identity, foreign.identity]
    }, grace: 0.15)
    stubborn.child.waitUntilExit()
    try expect(stubborn.child.terminationStatus == SIGKILL && foreign.child.isRunning,
               "escalation stops only the exact, still idle SIGTERM-resistant process")

    let active = try RunningProbe(old, mode: "active")
    defer { active.close() }
    try mustFail(containing: EngineMessage.extensionResources.text(.preferred)) {
        _ = try InstallEngine.stoppableProcesses([active.identity], path: old.path, previousHash: stoppedHash,
                                                 incomingHash: nil, phase: .publish)
    }
    try mustFail(containing: EngineMessage.extensionResources.text(.preferred)) {
        try ExtensionShutdown.stop(active.identity, recheck: {
            try active.identity.checkResources()
            return [active.identity]
        }, grace: 0.1)
    }
    try expect(active.child.isRunning, "an open device blocks process retirement")

    let slot = root.appendingPathComponent("runtime-slot")
    let backup = root.appendingPathComponent("runtime-backup")
    try fm.copyItem(at: old, to: slot)
    try fm.copyItem(at: new, to: backup)
    let replaced = try RunningProbe(slot, mode: "ignore")
    defer { replaced.close() }
    let original = try replaced.identity.codeDirectoryHash()
    try expect(renamex_np(slot.path, backup.path, UInt32(RENAME_SWAP)) == 0, "disposable executable swap")
    let newInfo = try ModuleRuntime.signingInfo(slot)
    try expect(original != newInfo[kSecCodeInfoUnique as String] as? Data &&
               (try replaced.identity.codeDirectoryHash()) == original,
               "the kernel identifies stale code even when its original path contains a new build")

    do {
        let lease = try EndpointLease(executable: old)
        let hash = try lease.identity.codeDirectoryHash()
        let info = try ModuleRuntime.signingInfo(old)
        try expect(hash == info[kSecCodeInfoUnique as String] as? Data, "inherited-pipe lease has expected running code")
        withExtendedLifetime(lease) {}
    }
}

@main
private struct InstallerEngineTests {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).standardizedFileURL
        try expect(root.deletingLastPathComponent().lastPathComponent == "engine-dev", "private fixture root")
        let listener = "/Library/PrivilegedHelperTools/org.openzfsonosx.fskit.access/Helpers/zfs-fskit-pool.app/Contents/MacOS/zfs-fskit-disks"
        guard let job = InstallEngine.listenerJob(for: listener) else { throw InstallerError("known listener") }
        let lines = ["system/\(job.label) = {", "\tpath = /Library/LaunchDaemons/\(job.label).plist",
                     "\ttype = LaunchDaemon", "\tstate = running", "\tprogram = \(listener)",
                     "\targuments = {", "\t\t\(listener)", "\t\t\(job.mode)", "\t}",
                     "\tpid = 123", "}"]
        func accepts(_ listing: [String], pid: Int32 = 123) -> Bool {
            InstallEngine.isProtectedListener(Data(listing.joined(separator: "\n").utf8),
                                              pid: pid, path: listener, label: job.label, mode: job.mode)
        }
        try expect(accepts(lines), "matching root launchd listener may stay loaded")
        try expect(!accepts(lines, pid: 321), "a client of the same executable must exit")
        try expect(!accepts(lines.filter { !$0.contains("--access-listener") }), "verify the listener role")
        try expect(InstallEngine.listenerJob(for: "/tmp/zfs-fskit-disks") == nil, "only fixed system paths")
        try checkModulePaths()
        try checkAppMetadataChanges(root)
        try checkProfiles()
        try checkLanguages(root)
        try checkProcessShutdown(root)
        try InstallEngine.checkMount(type: "apfs", source: "/dev/disk1")
        try mustFail(containing: EngineMessage.unmountVolumes.text(.preferred)) {
            try InstallEngine.checkMount(type: "lifs", source: "ZFS://localhost/test")
        }
        try mustFail(containing: EngineMessage.unmountVolumes.text(.preferred)) {
            try InstallEngine.checkMount(type: "zfslab", source: "/dev/disk2")
        }
        try mustFail(containing: EngineMessage.checkMounts.text(.preferred)) {
            try InstallEngine.checkMount(type: nil, source: "/dev/disk2")
        }

        let fresh = try Fixture(root, name: "fresh")
        let transaction = fresh.transaction()
        let notes = try transaction.preflight(includeCLI: true, updatePath: true)
        try expect(notes == ["Signierter Testbuild"], "preflight messages")
        try expect(try fm.contentsOfDirectory(atPath: fresh.home.path).isEmpty, "preflight is read-only")

        let appOnly = try Fixture(root, name: "app-only")
        _ = try appOnly.transaction().install(includeCLI: false, updatePath: true) { _, _ in }
        try expect(try appOnly.version() == "new", "app-only installation")
        try expect(!fm.fileExists(atPath: appOnly.bin.path), "app-only skips CLI")
        try expect(!fm.fileExists(atPath: appOnly.profile.path), "app-only skips PATH")

        try Data("export PREVIOUS=yes".utf8).write(to: fresh.profile)
        var progress: [Double] = []
        _ = try transaction.install(includeCLI: true, updatePath: true) { fraction, _ in
            progress.append(fraction)
        }
        try expect(progress == progress.sorted() && progress.last == 1, "progress completes in order")
        try expect(try fresh.version() == "new", "fresh app installed")
        let profile = try Data(contentsOf: fresh.profile)
        try expect(profile.starts(with: Data("export PREVIOUS=yes\n".utf8)), "existing PATH file preserved")
        try expect(String(decoding: profile, as: UTF8.self).contains("OpenZFS FSKit PATH"), "PATH appended")

        let tool = InstallTransaction.cliTools[0]
        for (command, path) in InstallTransaction.cliTools + [(name: "zfs", path: tool.path),
                                                              (name: "zpool", path: tool.path)] {
            let link = fresh.bin.appendingPathComponent(command)
            let target = try fm.destinationOfSymbolicLink(atPath: link.path)
            try expect(target == fresh.app.appendingPathComponent(path).path, "direct link for \(command)")
        }
        _ = try transaction.install(includeCLI: true, updatePath: true) { _, _ in }
        try expect(try Data(contentsOf: fresh.profile) == profile, "PATH is idempotent on update")
        try fresh.assertNoStage()

        let conflict = try Fixture(root, name: "conflict")
        try fm.createDirectory(at: conflict.bin, withIntermediateDirectories: true)
        let foreign = conflict.bin.appendingPathComponent("zfs-fskit")
        try Data("foreign".utf8).write(to: foreign)
        let dangling = conflict.external.appendingPathComponent("zpool")
        try fm.createSymbolicLink(atPath: dangling.path, withDestinationPath: "/testing/absent-zpool")
        let conflicts = try conflict.transaction().install(includeCLI: true, updatePath: false) { _, _ in }
        try expect(conflicts.contains { $0.contains("andere Installation") }, "alias collision reported")
        try expect(try Data(contentsOf: foreign) == Data("foreign".utf8), "foreign CLI preserved")
        try expect(!fm.fileExists(atPath: conflict.bin.appendingPathComponent("zfs").path), "alias family skipped")
        try expect(!fm.fileExists(atPath: conflict.profile.path), "PATH is opt-in")

        let rollback = try Fixture(root, name: "rollback")
        try rollback.previous()
        try Data("before".utf8).write(to: rollback.profile)
        try mustFail(containing: "während der Installation geändert") {
            _ = try rollback.transaction().install(includeCLI: true, updatePath: true) { fraction, _ in
                if fraction == 0.90 { try! Data("edited".utf8).write(to: rollback.profile) }
            }
        }
        try expect(try rollback.version() == "old", "restores prior app after a late failure")
        try expect(try Data(contentsOf: rollback.profile) == Data("edited".utf8), "keeps concurrent profile edit")
        try expect(!fm.fileExists(atPath: rollback.bin.path), "removes newly created CLI links and directories")
        try rollback.assertNoStage()

        var phases: [ExtensionReplacement] = []
        var registrations: [String] = []
        let rejected = try Fixture(root, name: "rejected-activation")
        try rejected.previous()
        let activation = rejected.transaction(prepare: { phases.append($0) }, register: { app, install in
            try expect(install, "upgrades register the app at the same path")
            registrations.append(try rejected.version(at: app))
        }, published: { _ in throw InstallerError("Runtime identity mismatch") })
        _ = try activation.preflight(includeCLI: false, updatePath: false)
        try expect(phases == [.preview] && registrations.isEmpty, "preflight does not terminate or register")
        try mustFail(containing: "Runtime identity mismatch") {
            _ = try activation.install(includeCLI: true, updatePath: false) { _, _ in }
        }
        try expect(phases == [.preview, .preview, .publish, .rollback] && registrations == ["new", "old"],
                   "failed running-code verification restores the previous app and registration")
        try expect(try rejected.version() == "old" && !fm.fileExists(atPath: rejected.bin.path),
                   "failed activation rolls back app and newly linked tools")
        try rejected.assertNoStage()

        let session = try InstallSessionLock.acquire(home: rejected.home)
        try mustFail(containing: EngineMessage.installerBusy.text(.de)) {
            _ = try activation.install(includeCLI: false, updatePath: false) { _, _ in }
        }
        close(session)

        let tampered = try Fixture(root, name: "tampered")
        try tampered.previous()
        let modifiesCopy = tampered.transaction(copy: { source, target in
            try fm.copyItem(at: source, to: target)
            try Data("tampered".utf8).write(to: target.appendingPathComponent("fixture-signer"))
        })
        try mustFail(containing: "Signatur ungültig") {
            _ = try modifiesCopy.install(includeCLI: true, updatePath: true) { _, _ in }
        }
        try expect(try tampered.version() == "old", "verification precedes publication")
        try tampered.assertNoStage()

        let foreignApp = try Fixture(root, name: "foreign-app")
        try foreignApp.previous("foreign")
        try mustFail(containing: "Signatur nicht bestätigt") {
            _ = try foreignApp.transaction().install(includeCLI: false, updatePath: false) { _, _ in }
        }
        try expect(try foreignApp.version() == "foreign", "foreign app preserved")

        let busy = try Fixture(root, name: "busy")
        let inactive = busy.transaction(inactive: { throw InstallerError("Pool läuft") })
        try mustFail(containing: "Pool läuft") {
            _ = try inactive.install(includeCLI: true, updatePath: false) { _, _ in }
        }
        let otherApp = busy.transaction(otherApps: { _ in throw InstallerError("Andere App") })
        try mustFail(containing: "Andere App") {
            _ = try otherApp.install(includeCLI: true, updatePath: false) { _, _ in }
        }
        try expect(try fm.contentsOfDirectory(atPath: busy.home.path).isEmpty, "blocked installs are read-only")

        let linked = try Fixture(root, name: "linked")
        try fm.createSymbolicLink(at: linked.applications, withDestinationURL: linked.external)
        try mustFail(containing: "umgeleitet") {
            _ = try linked.transaction().install(includeCLI: true, updatePath: true) { _, _ in }
        }
        try fm.removeItem(at: linked.applications)
        let original = linked.external.appendingPathComponent("profile")
        try Data("original".utf8).write(to: original)
        try fm.createSymbolicLink(at: linked.profile, withDestinationURL: original)
        try mustFail(containing: "reguläre") {
            _ = try linked.transaction().install(includeCLI: true, updatePath: true) { _, _ in }
        }
        try expect(try Data(contentsOf: original) == Data("original".utf8), "symlink destination unchanged")

        print("installer engine tests passed")
    }
}
#endif
