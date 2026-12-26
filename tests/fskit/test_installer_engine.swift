// SPDX-License-Identifier: CDDL-1.0

#if TESTING
import Darwin
import Foundation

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
                     inactive: @escaping () throws -> Void = {},
                     otherApps: @escaping (URL) throws -> Void = { _ in },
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
                guard let version = try? self.version(at: url), ["new", "old"].contains(version) else {
                    throw InstallerError("Test-Signatur ungültig.")
                }
                return []
            },
            checkInactive: inactive, checkOtherApps: otherApps, copy: copy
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
        try checkProfiles()
        try checkLanguages(root)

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

        let tampered = try Fixture(root, name: "tampered")
        try tampered.previous()
        let modifiesCopy = tampered.transaction { } copy: { source, target in
            try fm.copyItem(at: source, to: target)
            try Data("tampered".utf8).write(to: target.appendingPathComponent("fixture-signer"))
        }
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
