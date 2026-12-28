// SPDX-License-Identifier: CDDL-1.0

import AppKit
import CoreServices
import Darwin
import Foundation
import Security

enum InstallEngine {
    static let menuRelativePath = "Contents/Helpers/OpenZFSMenu.app"
    static let extensionRelativePath = "Contents/Extensions/ZFSFSKit.appex"
    static let extensionExecutable = extensionRelativePath + "/Contents/MacOS/ZFSFSKit"
    static let serviceRelativePath = "Contents/Helpers/zfs-fskit-pool.app"
    static let serviceExecutable = serviceRelativePath + "/Contents/MacOS/zfs-fskit-pool"

    static var destination: URL {
        home.appendingPathComponent("Applications/ZFSFSKit.app", isDirectory: true)
    }

    static var cliDirectory: URL {
        home.appendingPathComponent(".local/bin", isDirectory: true)
    }

    static func preflight(includeCLI: Bool, updatePath: Bool,
                          language: InstallLanguage = .preferred) throws -> [String] {
        do {
            return try transaction(language: language).preflight(includeCLI: includeCLI, updatePath: updatePath)
        } catch {
            throw InstallerError.localized(error, for: language, fallback: .preflightFailed)
        }
    }

    static func install(includeCLI: Bool, updatePath: Bool, language: InstallLanguage = .preferred,
                        progress: @escaping @Sendable (Double, String) -> Void) throws -> [String] {
        do {
            return try transaction(language: language).install(
                includeCLI: includeCLI, updatePath: updatePath, progress: progress)
        } catch {
            throw InstallerError.localized(error, for: language, fallback: .installationFailed)
        }
    }

    static func verifyRunningExtension(language: InstallLanguage = .preferred) throws -> Bool {
        do {
            let (id, team, channel) = try installerIdentity(language: language)
            let payload = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ZFSFSKit.app")
            _ = try verifyBundle(payload, id: id, team: team, expectedChannel: channel, language: language)
            _ = try verifyBundle(destination, id: id, team: team, expectedChannel: channel, language: language)
            return try verifyRunningExtension(id: id, app: destination, expected: payload)
        } catch {
            throw InstallerError.localized(error, for: language, fallback: .verifyExtension)
        }
    }

    private static var home: URL {
        FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
    }

    static func verifiedMenuExecutable(language: InstallLanguage) throws -> URL {
        guard getuid() > 0, getuid() == geteuid() else { throw InstallerError(.configuration) }
        let (id, team, channel) = try installerIdentity(language: language)
        let menu = destination.appendingPathComponent(menuRelativePath, isDirectory: true)
        let executable = menu.appendingPathComponent("Contents/MacOS/OpenZFSMenu")
        guard executable.resolvingSymlinksInPath().path == executable.path,
              Bundle(url: menu)?.executableURL?.path == executable.path else {
            throw InstallerError(.configuration)
        }

        let label = "OpenZFS Menu"
        let payload = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ZFSFSKit.app")
            .appendingPathComponent(menuRelativePath)
        let installed = try SignedCode(menu, label: label)
        try installed.verify(team: team, channel: channel, identifier: "\(id).menu")
        guard try installed.codeDirectoryHash() == SignedCode(payload, label: label).codeDirectoryHash() else {
            throw InstallerError(.signatureMismatch, label)
        }
        return executable
    }

    private static func installerIdentity(language: InstallLanguage) throws -> (String, String, SigningChannel) {
        let bundle = Bundle.main
        guard let id = bundle.object(forInfoDictionaryKey: "TargetBundleID") as? String,
              id.range(of: #"^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+\z"#,
                       options: .regularExpression) != nil else {
            throw InstallerError(.configuration)
        }
        let installer = try SignedCode(bundle.bundleURL, label: EngineMessage.installer.text(language))
        let team = try installer.team()
        let channel = try installer.channel(team: team)
        return (id, team, channel)
    }

    private static func transaction(language: InstallLanguage) throws -> InstallTransaction {
        let (id, team, channel) = try installerIdentity(language: language)
        let payload = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ZFSFSKit.app")
        let searchPath = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").filter { $0.hasPrefix("/") }.map(String.init)
        let usualPath = ["/usr/local/bin", "/usr/local/sbin", "/opt/homebrew/bin",
                         "/opt/homebrew/sbin", "/opt/local/bin", "/opt/local/sbin",
                         "/opt/zfs/bin", "/opt/zfs/sbin", "/usr/bin", "/usr/sbin", "/bin", "/sbin"]

        return InstallTransaction(
            home: home, payload: payload, language: language,
            alternateCLI: Array(Set(searchPath + usualPath)).map { URL(fileURLWithPath: $0) },
            verifyPayload: { url in
                try verifyBundle(url, id: id, team: team, expectedChannel: channel, language: language).messages
            },
            verifyExisting: { url in
                try verifyBundle(url, id: id, team: team, expectedChannel: nil, language: language).hash
            },
            prepareExtension: { previous, incoming, phase, lease in
                try prepareReplacement(id: id, app: destination, previous: previous, incoming: incoming,
                                       phase: phase, lease: lease)
            },
            checkOtherApps: { destination in
                let registered = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id)
                let standard = URL(fileURLWithPath: "/Applications/ZFSFSKit.app")
                let allowed = [destination.path, payload.path]
                for app in registered + [standard] where !allowed.contains(app.standardizedFileURL.path) {
                    if try FileEntry.at(app) != nil {
                        // Launch Services also lists the copy inside a downloaded
                        // installer. It cannot be used as an installed host.
                        let parent = app.deletingLastPathComponent()
                        let outer = parent.deletingLastPathComponent().deletingLastPathComponent()
                        if parent.lastPathComponent == "Helpers",
                           parent.deletingLastPathComponent().lastPathComponent == "Contents",
                           outer.pathExtension == "app",
                           Bundle(url: outer)?.bundleIdentifier == id + ".installer",
                           let code = try? SignedCode(outer, label: "OpenZFS Installer"),
                           (try? code.channel(team: team)) != nil {
                            continue
                        }
                        throw InstallerError(.otherApp)
                    }
                }
            },
            copy: { source, target in
                _ = try run("/usr/bin/ditto", [source.path, target.path],
                            message: .copyFailed)
            },
            updateRegistration: { app, add in
                if add, LSRegisterURL(app as CFURL, true) != noErr {
                    throw InstallerError(.registerExtension)
                }
                let extensionURL = app.appendingPathComponent(extensionRelativePath)
                _ = try run("/usr/bin/pluginkit", [add ? "-a" : "-r", extensionURL.path],
                            message: .registerExtension)
            },
            verifyPublished: { app in
                let verified = try verifyRunningExtension(id: id, app: app, expected: payload)
                return (verified ? EngineMessage.extensionVerified : .extensionPending).text(language)
            },
            openEndpoint: {
                let executable = payload.appendingPathComponent(serviceExecutable)
                guard executable.resolvingSymlinksInPath().path == executable.path else {
                    throw InstallerError(.verifyPoolService)
                }
                let service = try SignedCode(payload.appendingPathComponent(serviceRelativePath), label: "FSKit")
                try service.verify(team: team, channel: channel, identifier: id + ".pool")
                let expected = try service.codeDirectoryHash()
                let lease = try EndpointLease(executable: executable)
                guard try lease.identity.codeDirectoryHash() == expected else {
                    throw InstallerError(.verifyPoolService)
                }
                return lease
            }
        )
    }

    private static func verifyBundle(_ app: URL, id: String, team: String,
                                     expectedChannel: SigningChannel?, language: InstallLanguage) throws -> (messages: [String], hash: Data) {
        let contents = app.appendingPathComponent("Contents")
        let extensionURL = app.appendingPathComponent(extensionRelativePath)
        let service = app.appendingPathComponent(serviceRelativePath)
        let frameworks = contents.appendingPathComponent("Frameworks")
        let appLabel = EngineMessage.app.text(language)
        let roles = [(app, id, appLabel),
                     (extensionURL, "\(id).fsext", EngineMessage.fileSystemExtension.text(language)),
                     (service, "\(id).pool", EngineMessage.poolService.text(language))]
        let host = try SignedCode(app, label: appLabel)
        let channel = try host.channel(team: team)
        let group = try host.appGroup()
        if let expectedChannel, channel != expectedChannel {
            throw InstallerError(.differingChannels)
        }

        let device = expectedChannel == .development ? try provisioningDevice() : nil
        for (url, identifier, label) in roles {
            let code = try url == app ? host : SignedCode(url, label: label)
            try code.verify(team: team, channel: channel, identifier: identifier)
            guard try code.appGroup() == group else { throw InstallerError(.extensionGroup) }
            if let expectedChannel {
                let profile = url.appendingPathComponent("Contents/embedded.provisionprofile")
                let data = try run("/usr/bin/security", ["cms", "-D", "-i", profile.path],
                                   message: .readProfile, argument: label)
                let cert = try code.leafCertificate()
                try validateProfile(data, label: label, id: identifier, team: team,
                                    channel: expectedChannel, device: device, certificate: cert)
            }
        }
        let broker = service.appendingPathComponent("Contents/MacOS/zfs-fskit-disks")
        try SignedCode(broker, label: EngineMessage.deviceHelper.text(language)).verify(
            team: team, channel: channel, identifier: "\(id).pool.disks")
        if expectedChannel != nil {
            let menu = app.appendingPathComponent(menuRelativePath)
            try SignedCode(menu, label: "OpenZFS Menu").verify(
                team: team, channel: channel, identifier: "\(id).menu")
            for tool in InstallTransaction.cliTools.prefix(2) {
                try SignedCode(app.appendingPathComponent(tool.path), label: tool.name)
                    .verify(team: team, channel: channel)
            }
            if try FileEntry.at(frameworks) != nil {
                let libraries = try FileManager.default.contentsOfDirectory(
                    at: frameworks, includingPropertiesForKeys: nil)
                for library in libraries where library.pathExtension == "dylib" {
                    try SignedCode(library, label: EngineMessage.library.text(language))
                        .verify(team: team, channel: channel)
                }
            }
        }

        let messages = expectedChannel == .development ? [EngineMessage.developmentBuild.text(language)] : []
        return (messages, try host.codeDirectoryHash())
    }

    private static func provisioningDevice() throws -> String {
        let message = EngineMessage.identifyMac
        let data = try run("/usr/sbin/system_profiler", ["-json", "SPHardwareDataType"], message: message)
        guard let report = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let hardware = report["SPHardwareDataType"] as? [[String: Any]],
              let device = hardware.first?["provisioning_UDID"] as? String, !device.isEmpty else {
            throw InstallerError(message)
        }
        return device
    }

    static func checkedModuleBundle(in app: URL) throws -> URL {
        let path = app.appendingPathComponent(extensionExecutable).path
        guard let resolved = realpath(path, nil) else { throw InstallerError(.extensionIdentity) }
        defer { free(resolved) }
        let physical = String(cString: resolved)
        // Foundation abbreviates /private/tmp and /private/var. Accept the
        // physical path and those two system aliases, with no redirects below them.
        let systemAlias = path.hasPrefix("/tmp/") || path.hasPrefix("/var/")
        guard physical == path || (systemAlias && physical == "/private" + path) else {
            throw InstallerError(.extensionIdentity)
        }
        let binary = URL(fileURLWithPath: physical)
        return binary.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private static func moduleHash(_ app: URL) throws -> Data {
        try SignedCode(checkedModuleBundle(in: app), label: "FSKit").codeDirectoryHash()
    }

    private static func prepareReplacement(id: String, app: URL, previous: URL?, incoming: URL?,
                                           phase: ExtensionReplacement, lease: ExtensionProcess?) throws {
        if let previous, let incoming {
            let from = try SignedCode(previous, label: "FSKit").appGroup()
            let to = try SignedCode(incoming, label: "FSKit").appGroup()
            guard from == to else { throw InstallerError(.extensionGroup) }
        }
        let previousHash = try previous.map(moduleHash)
        let incomingHash = try incoming.map(moduleHash)
        let path = app.appendingPathComponent(extensionExecutable).path
        let restoredPath = phase == .rollback ? incoming?.appendingPathComponent(extensionExecutable).path : nil
        func idlePrevious() throws -> [ExtensionProcess] {
            try checkMounts()
            try checkForIncompleteExports()
            let observed = try extensionProcesses(id: id, path: path, checkWorkers: true, lease: lease,
                                                  rollbackPath: restoredPath)
            let stop = try stoppableProcesses(observed, path: path, previousHash: previousHash,
                                              incomingHash: incomingHash, phase: phase)
            try checkMounts()
            return stop.filter { !ModuleRuntime.hasExited(pid: $0.pid) }
        }
        let processes = try idlePrevious()
        guard phase != .preview else { return }
        guard processes.count <= 8 else { throw InstallerError(.extensionIdentity) }
        for process in processes {
            try ExtensionShutdown.stop(process) {
                let current = try idlePrevious()
                guard current.allSatisfy(processes.contains) else {
                    throw InstallerError(.extensionIdentity)
                }
                return current
            }
        }
        guard try idlePrevious().isEmpty else { throw InstallerError(.extensionStop) }
    }

    static func stoppableProcesses(_ observed: [ExtensionProcess], path: String, previousHash: Data?,
                                   incomingHash: Data?, phase: ExtensionReplacement) throws -> [ExtensionProcess] {
        try observed.filter { process in
            try ModuleRuntime.readIfRunning(pid: process.pid) {
                let running = try process.codeDirectoryHash()
                try process.checkResources()
                // An idle previous module that restarted during the swap
                // already matches the bundle we are about to restore.
                if phase == .rollback, running == incomingHash { return false }
                guard let previousHash, running == previousHash, process.path == path else {
                    throw InstallerError(.extensionIdentity)
                }
                guard previousHash != incomingHash else { throw InstallerError(.runningApp) }
                return true
            } == true
        }
    }

    private static func verifyRunningExtension(id: String, app: URL, expected: URL) throws -> Bool {
        let hash = try moduleHash(expected)
        guard try moduleHash(app) == hash else { throw InstallerError(.verifyExtension) }
        let path = app.appendingPathComponent(extensionExecutable).path
        let processes = try extensionProcesses(id: id, path: path, checkWorkers: false)
        return try verifyRunningProcesses(processes, hash: hash)
    }

    static func verifyRunningProcesses(_ processes: [ExtensionProcess], hash: Data) throws -> Bool {
        var verified = false
        for process in processes {
            let liveCheck: Void? = try ModuleRuntime.readIfRunning(pid: process.pid) {
                guard try process.codeDirectoryHash() == hash else { throw InstallerError(.verifyExtension) }
            }
            if liveCheck != nil { verified = true }
        }
        return verified
    }

    private static func extensionProcesses(id: String, path: String, checkWorkers: Bool,
                                           lease: ExtensionProcess? = nil,
                                           rollbackPath: String? = nil) throws -> [ExtensionProcess] {
        var listedExtensionPIDs = Set<pid_t>()
        var listedPoolPIDs = Set<pid_t>()
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated && app.processIdentifier != lease?.pid {
            if app.bundleIdentifier == "\(id).fsext" {
                listedExtensionPIDs.insert(app.processIdentifier)
            } else if checkWorkers, app.bundleIdentifier == "\(id).pool" {
                listedPoolPIDs.insert(app.processIdentifier)
            } else if checkWorkers, let runningID = app.bundleIdentifier, [id, "\(id).menu"].contains(runningID),
                      !ModuleRuntime.hasExited(pid: app.processIdentifier) {
                throw InstallerError(.runningApp)
            }
        }
        let data = try run("/bin/ps", ["-A", "-ww", "-o", "pid=,uid=,comm="], message: .checkProcesses)
        guard let tasks = String(data: data, encoding: .utf8), !tasks.isEmpty else {
            throw InstallerError(.checkProcesses)
        }
        return try scanExtensionProcesses(tasks, id: id, path: path, checkWorkers: checkWorkers, lease: lease,
                                          rollbackPath: rollbackPath, listedExtensionPIDs: listedExtensionPIDs,
                                          listedPoolPIDs: listedPoolPIDs)
    }

    static func scanExtensionProcesses(_ tasks: String, id: String, path: String, checkWorkers: Bool,
                                       lease: ExtensionProcess? = nil, rollbackPath: String? = nil,
                                       listedExtensionPIDs: Set<pid_t> = [],
                                       listedPoolPIDs: Set<pid_t> = []) throws -> [ExtensionProcess] {
        let workers = Set(["ZFSFSKitActivator", "OpenZFSMenu", "zfs-fskit-pool",
                           "zfs-fskit-disks", "zfs-fskit", "zfs-fskit-files", "mount_zfs"])
        var result: [ExtensionProcess] = []
        var pendingPoolPIDs = listedPoolPIDs
        var hasLease = lease == nil
        for task in tasks.split(separator: "\n") {
            let fields = task.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard fields.count == 3, let pid = pid_t(fields[0]), let uid = uid_t(fields[1]) else {
                throw InstallerError(.checkProcesses)
            }
            let executable = String(fields[2].drop(while: \.isWhitespace))
            let name = URL(fileURLWithPath: executable).lastPathComponent
            if let lease, lease.pid == pid {
                guard executable == lease.path,
                      try ExtensionProcess(pid: pid, path: executable, requireLaunchd: false) == lease else {
                    throw InstallerError(.extensionResources)
                }
                hasLease = true
            } else if name == "ZFSFSKit" || listedExtensionPIDs.contains(pid) {
                let expectedPath = executable == path || executable == rollbackPath
                if !expectedPath, !listedExtensionPIDs.contains(pid) {
                    let different = try ModuleRuntime.readIfRunning(pid: pid) {
                        try ModuleRuntime.isDifferentModule(pid: pid, executable: executable, expectedID: id + ".fsext")
                    }
                    guard different == false else { continue }
                }
                if let process = try ModuleRuntime.readIfRunning(pid: pid, {
                    guard uid == getuid(), expectedPath else { throw InstallerError(.extensionIdentity) }
                    return try ExtensionProcess(pid: pid, path: executable)
                }) {
                    result.append(process)
                }
            } else if checkWorkers, workers.contains(name) || listedPoolPIDs.contains(pid) {
                // Both listener jobs can run from a separate protected install.
                // Any child using the same executable is still a worker.
                if uid == 0, pid > 1, let job = listenerJob(for: executable),
                   let listing = try? run("/bin/launchctl", ["print", "system/" + job.label], message: .checkProcesses),
                   isProtectedListener(listing, pid: pid, path: executable, label: job.label, mode: job.mode) {
                    pendingPoolPIDs.remove(pid)
                    continue
                }
                guard ModuleRuntime.hasExited(pid: pid) else { throw InstallerError(.runningApp) }
            }
        }
        guard hasLease else { throw InstallerError(.extensionResources) }
        guard pendingPoolPIDs.allSatisfy(ModuleRuntime.hasExited) else { throw InstallerError(.runningApp) }
        let pendingExtensionPIDs = listedExtensionPIDs.subtracting(result.map(\.pid))
        guard pendingExtensionPIDs.allSatisfy(ModuleRuntime.hasExited) else {
            throw InstallerError(.extensionIdentity)
        }
        return result
    }

    private static func checkForIncompleteExports() throws {
        let activity = home.appendingPathComponent("Library/Application Support/OpenZFS-FSKit/.menu")
        guard let entry = try FileEntry.at(activity) else { return }
        guard entry.type == S_IFDIR, entry.owner == getuid(), entry.mode & 0o077 == 0,
              activity.resolvingSymlinksInPath().path == activity.path,
              let names = try? FileManager.default.contentsOfDirectory(atPath: activity.path) else {
            throw InstallerError(.extensionResources)
        }
        if names.contains(where: { $0.hasPrefix("export-") && $0.hasSuffix(".pending") }) {
            throw InstallerError(.extensionResources)
        }
    }

    private static func checkMounts() throws {
        var entries: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&entries, MNT_NOWAIT)
        guard count > 0, let entries else { throw InstallerError(.checkMounts) }
        defer { free(entries) }
        for mount in UnsafeBufferPointer(start: entries, count: Int(count)) {
            try checkMount(type: nulTerminatedString(mount.f_fstypename),
                           source: nulTerminatedString(mount.f_mntfromname))
        }
    }

    static func checkMount(type: String?, source: String?) throws {
        guard let type, !type.isEmpty, let source, !source.isEmpty else {
            throw InstallerError(.checkMounts)
        }
        if ["zfs", "zfslab"].contains(type.lowercased()) ||
            ["zfs:", "zfslab:"].contains(where: source.lowercased().hasPrefix) {
            throw InstallerError(.unmountVolumes)
        }
    }

    static func listenerJob(for path: String) -> (label: String, mode: String)? {
        for kind in ["boot", "access"] {
            let label = "org.openzfsonosx.fskit." + kind
            if path == "/Library/PrivilegedHelperTools/" + label +
                "/Helpers/zfs-fskit-pool.app/Contents/MacOS/zfs-fskit-disks" {
                return (label, "--" + kind + "-listener")
            }
        }
        return nil
    }

    static func isProtectedListener(_ listing: Data, pid: Int32, path: String, label: String, mode: String) -> Bool {
        let lines = String(decoding: listing, as: UTF8.self).components(separatedBy: "\n")
        guard lines.first == "system/\(label) = {",
              lines.contains("\tpath = /Library/LaunchDaemons/\(label).plist"),
              lines.contains("\ttype = LaunchDaemon"), lines.contains("\tstate = running"),
              lines.contains("\tpid = \(pid)"), lines.contains("\tprogram = \(path)"),
              let start = lines.firstIndex(of: "\targuments = {"),
              start + 2 < lines.count else { return false }
        return lines[start + 1] == "\t\t" + path && lines[start + 2] == "\t\t" + mode
    }
}

enum SigningChannel: String {
    case development = "1.2.840.113635.100.6.1.12"
    case developerID = "1.2.840.113635.100.6.1.13"
}

private struct SignedCode {
    let handle: SecStaticCode
    let label: String

    init(_ url: URL, label: String) throws {
        self.label = label
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code else {
            throw InstallerError(.readSignature, label)
        }
        handle = code
    }

    private func information() throws -> NSDictionary {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(handle, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &information) == errSecSuccess,
              let information else {
            throw InstallerError(.readSignature, label)
        }
        return information as NSDictionary
    }

    func team() throws -> String {
        guard let team = try information()[kSecCodeInfoTeamIdentifier] as? String,
              team.range(of: #"^[A-Z0-9]{10}\z"#, options: .regularExpression) != nil else {
            throw InstallerError(.noTeam, label)
        }
        return team
    }

    func appGroup() throws -> String {
        let info = try information()
        guard let entitlements = info[kSecCodeInfoEntitlementsDict] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String],
              groups.count == 1, let group = groups.first, !group.isEmpty else {
            throw InstallerError(.extensionGroup)
        }
        return group
    }

    func codeDirectoryHash() throws -> Data {
        guard let hash = try information()[kSecCodeInfoUnique] as? Data, !hash.isEmpty else {
            throw InstallerError(.readSignature, label)
        }
        return hash
    }

    func leafCertificate() throws -> Data {
        guard let cert = (try information()[kSecCodeInfoCertificates] as? [SecCertificate])?.first else {
            throw InstallerError(.noCertificate, label)
        }
        return SecCertificateCopyData(cert) as Data
    }

    func channel(team: String) throws -> SigningChannel {
        if try matches(team: team, channel: .developerID) { return .developerID }
        if try matches(team: team, channel: .development) { return .development }
        throw InstallerError(.invalidSignature, label)
    }

    func verify(team: String, channel: SigningChannel, identifier: String? = nil) throws {
        guard try matches(team: team, channel: channel, identifier: identifier) else {
            throw InstallerError(.signatureMismatch, label)
        }
    }

    private func matches(team: String, channel: SigningChannel,
                         identifier: String? = nil) throws -> Bool {
        var expression = """
            anchor apple generic and certificate leaf[subject.OU] = "\(team)" and             certificate leaf[field.\(channel.rawValue)] exists
            """
        if let identifier { expression += " and identifier \"\(identifier)\"" }
        var requirement: SecRequirement?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate |
                              kSecCSCheckNestedCode | kSecCSRestrictSymlinks)
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              let requirement else {
            throw InstallerError(.prepareSignatureCheck)
        }
        return SecStaticCodeCheckValidity(handle, flags, requirement) == errSecSuccess
    }
}

func validateProfile(_ data: Data, label: String, id: String, team: String,
                     channel: SigningChannel, device: String?, certificate: Data,
                     now: Date = Date()) throws {
    guard let profile = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
          let entitlements = profile["Entitlements"] as? [String: Any],
          profile["TeamIdentifier"] as? [String] == [team],
          entitlements["com.apple.developer.team-identifier"] as? String == team,
          entitlements["com.apple.application-identifier"] as? String == "\(team).\(id)",
          (profile["Platform"] as? [String])?.contains("OSX") == true,
          (profile["DeveloperCertificates"] as? [Data])?.contains(certificate) == true else {
        throw InstallerError(.profileMismatch, label)
    }
    guard let expiration = profile["ExpirationDate"] as? Date, expiration > now else {
        throw InstallerError(.profileExpired, label)
    }
    switch channel {
    case .developerID:
        guard profile["ProvisionsAllDevices"] as? Bool == true else {
            throw InstallerError(.profileWrongChannel, label)
        }
    case .development:
        guard let device, let devices = profile["ProvisionedDevices"] as? [String],
              devices.contains(where: { $0.caseInsensitiveCompare(device) == .orderedSame }) else {
            throw InstallerError(.profileNoDevice, label)
        }
    }
}

private func run(_ executable: String, _ arguments: [String], message: EngineMessage,
                 argument: String? = nil) throws -> Data {
    let task = Process()
    let output = Pipe()
    task.executableURL = URL(fileURLWithPath: executable)
    task.arguments = arguments
    task.standardInput = FileHandle.nullDevice
    task.standardOutput = output
    task.standardError = FileHandle.nullDevice
    do { try task.run() } catch { throw InstallerError(message, argument) }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    guard task.terminationStatus == 0 else { throw InstallerError(message, argument) }
    return data
}

enum ExtensionReplacement {
    case preview, publish, rollback
}

struct InstallTransaction {
    let home: URL
    let payload: URL
    var language: InstallLanguage = .preferred
    let alternateCLI: [URL]
    let verifyPayload: (URL) throws -> [String]
    let verifyExisting: (URL) throws -> Data
    let prepareExtension: (_ previous: URL?, _ incoming: URL?, _ phase: ExtensionReplacement, _ lease: ExtensionProcess?) throws -> Void
    let checkOtherApps: (URL) throws -> Void
    let copy: (URL, URL) throws -> Void
    var updateRegistration: (URL, Bool) throws -> Void = { _, _ in }
    var verifyPublished: (URL) throws -> String? = { _ in nil }
    var openEndpoint: () throws -> EndpointLease? = { nil }

    private var applications: URL { home.appendingPathComponent("Applications", isDirectory: true) }
    private var destination: URL { applications.appendingPathComponent("ZFSFSKit.app", isDirectory: true) }
    private var local: URL { home.appendingPathComponent(".local", isDirectory: true) }
    private var bin: URL { local.appendingPathComponent("bin", isDirectory: true) }
    private var profile: URL { home.appendingPathComponent(".zprofile") }

    static let cliTools = [
        (name: "zfs-fskit", path: "Contents/Helpers/FSKitCLI/zfs-fskit"),
        (name: "zfs-fskit-files", path: "Contents/Helpers/FSKitCLI/zfs-fskit-files"),
        (name: "zfs-fskit-host", path: "Contents/MacOS/ZFSFSKitActivator"),
        (name: "zfs-fskit-pool", path: InstallEngine.serviceExecutable),
        (name: "zfs-fskit-disks", path: "Contents/Helpers/zfs-fskit-pool.app/Contents/MacOS/zfs-fskit-disks"),
    ]

    private static let pathMarker = "# OpenZFS FSKit PATH"
    private static let pathBlock = """

        # OpenZFS FSKit PATH
        case ":${PATH-}:" in
          *":$HOME/.local/bin:"*) ;;
          *) export PATH="${PATH-}${PATH:+:}$HOME/.local/bin" ;;
        esac

        """

    private struct Link {
        let url: URL
        let target: URL
    }

    private struct PreviousApp {
        let entry: FileEntry
        let metadata: AppDirectoryMetadata
        let hash: Data
    }

    private struct Plan {
        let app: PreviousApp?
        let profile: FileEntry?
        let appendPath: Bool
        let links: [Link]
        let messages: [String]
    }

    func preflight(includeCLI: Bool, updatePath: Bool) throws -> [String] {
        do {
            return try plan(includeCLI: includeCLI, updatePath: updatePath).messages
        } catch { throw InstallerError.localized(error, for: language, fallback: .preflightFailed) }
    }

    private func plan(includeCLI: Bool, updatePath: Bool) throws -> Plan {
        var messages = try verifyPayload(payload)
        try checkOtherApps(destination)
        try validateDirectory(applications)
        var previous: PreviousApp?
        if let entry = try FileEntry.at(destination) {
            guard entry.type == S_IFDIR, entry.owner == geteuid() else {
                throw InstallerError(.destinationOccupied)
            }
            let metadata = try AppDirectoryMetadata(at: destination, expected: entry)
            do { previous = try PreviousApp(entry: entry, metadata: metadata, hash: verifyExisting(destination)) }
            catch {
                throw InstallerError(.existingUntrusted)
            }
        }

        try prepareExtension(previous == nil ? nil : destination, payload, .preview, nil)
        for tool in Self.cliTools {
            let executable = payload.appendingPathComponent(tool.path)
            guard let entry = try FileEntry.at(executable), entry.type == S_IFREG,
                  access(executable.path, X_OK) == 0 else {
                throw InstallerError(.toolMissing, tool.name)
            }
        }
        guard includeCLI else {
            return Plan(app: previous, profile: nil, appendPath: false, links: [], messages: messages)
        }
        try validateDirectory(local)
        try validateDirectory(bin)

        var links: [Link] = []
        func consider(_ name: String, _ path: String) throws {
            let link = Link(url: bin.appendingPathComponent(name),
                            target: destination.appendingPathComponent(path))
            if try FileEntry.at(link.url) == nil {
                links.append(link)
            } else if !isOurLink(link) {
                messages.append(EngineMessage.keepExistingCommand.text(language, name))
            }
        }
        for tool in Self.cliTools { try consider(tool.name, tool.path) }

        let aliasNames = ["zfs", "zpool"]
        let aliasTarget = Self.cliTools[0].path
        if aliasNames.contains(where: { hasAliasConflict($0, target: aliasTarget) }) {
            messages.append(EngineMessage.aliasConflict.text(language))
        } else {
            for name in aliasNames { try consider(name, aliasTarget) }
        }

        var previousProfile: FileEntry?
        var appendPath = false
        if updatePath {
            previousProfile = try FileEntry.at(profile)
            if let previousProfile {
                let file = try openProfile(expected: previousProfile)
                defer { try? file.close() }
                let data = try file.readToEnd() ?? Data()
                appendPath = data.range(of: Data(Self.pathBlock.utf8)) == nil
                if appendPath, data.range(of: Data(Self.pathMarker.utf8)) != nil {
                    throw InstallerError(.incompletePathBlock)
                }
            } else {
                appendPath = true
            }
        }
        return Plan(app: previous, profile: previousProfile, appendPath: appendPath,
                    links: links, messages: messages)
    }

    private func hasAliasConflict(_ name: String, target: String) -> Bool {
        let link = Link(url: bin.appendingPathComponent(name),
                        target: destination.appendingPathComponent(target))
        do {
            if try FileEntry.at(link.url) != nil, !isOurLink(link) { return true }
            for directory in alternateCLI where directory.resolvingSymlinksInPath().path != bin.path {
                if try FileEntry.at(directory.appendingPathComponent(name)) != nil { return true }
            }
            return false
        } catch { return true }
    }

    private func isOurLink(_ link: Link) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: link.url.path)) == link.target.path
    }

    func install(includeCLI: Bool, updatePath: Bool, progress: (Double, String) -> Void) throws -> [String] {
        var createdDirectories: [(URL, FileEntry)] = []
        var cleanups: [URL] = []
        var changes: [Change] = []
        var createdLinks: [(Link, FileEntry)] = []
        var cliDirectoryFD: Int32?
        var committed = false
        var preserveBackups = false
        var registrationAttempted = false
        var lease: EndpointLease?
        // A directory lock coordinates installer instances without leaving a lock file.
        let lock = open(home.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard lock >= 0 else {
            throw InstallerError(.openHome, language: language)
        }
        defer {
            lease = nil
            if let cliDirectoryFD { close(cliDirectoryFD) }
            close(lock)
        }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw InstallerError(.installerBusy, language: language)
        }
        defer {
            if !preserveBackups {
                for url in cleanups { try? FileManager.default.removeItem(at: url) }
            }
            if !committed {
                for (directory, entry) in createdDirectories.reversed() {
                    if entry.sameFile(as: try? FileEntry.at(directory)) { _ = rmdir(directory.path) }
                }
            }
        }
        do {
            progress(0.08, EngineMessage.progressCheck.text(language))
            let plan = try plan(includeCLI: includeCLI, updatePath: updatePath)
            var messages = plan.messages

            try createDirectory(applications, created: &createdDirectories)
            let staging = try temporaryDirectory(in: applications)
            cleanups.append(staging)
            // An extensionless staging name keeps the copy out of Launch Services.
            let incoming = staging.appendingPathComponent("Anwendung")
            progress(0.28, EngineMessage.progressCopy.text(language))
            try copy(payload, incoming)
            _ = try verifyPayload(incoming)

            var incomingProfile: URL?
            if plan.appendPath {
                let directory = try temporaryDirectory(in: home)
                cleanups.append(directory)
                let file = directory.appendingPathComponent("zprofile")
                try stageProfile(file, previous: plan.profile)
                incomingProfile = file
            }

            progress(0.56, EngineMessage.progressApp.text(language))
            try validateDirectory(applications)
            try checkOtherApps(destination)
            // macOS may refresh com.apple.macl on the bundle directory while the
            // installer is open. Recheck its identity, permissions and other
            // metadata before accepting an otherwise incidental ctime change.
            func verifyPreviousApp(at url: URL, observed: FileEntry?) throws -> Bool {
                guard let original = plan.app else { return observed == nil }
                guard let observed else { return false }
                func matches(_ entry: FileEntry) throws -> Bool {
                    if entry == original.entry { return true }
                    guard original.entry.sameMetadata(as: entry) else { return false }
                    return try AppDirectoryMetadata(at: url, expected: entry) == original.metadata
                }
                guard try matches(observed), try verifyExisting(url) == original.hash,
                      let refreshed = try FileEntry.at(url) else { return false }
                return try refreshed == observed || matches(refreshed)
            }
            guard try verifyPreviousApp(at: destination, observed: FileEntry.at(destination)) else {
                throw InstallerError(.previousAppChanged)
            }
            // The signed payload helper leases the real App Group until
            // verification and any rollback have finished.
            lease = try openEndpoint()
            try prepareExtension(plan.app == nil ? nil : destination, incoming, .publish, lease?.identity)
            try publish(incoming, to: destination, replacing: plan.app?.entry, changes: &changes,
                        verifyDestination: verifyPreviousApp)

            if includeCLI {
                progress(0.72, EngineMessage.progressTools.text(language))
                try createDirectory(local, created: &createdDirectories)
                let localFD = try openDirectory(local)
                defer { close(localFD) }
                try createDirectory(bin, parentFD: localFD, created: &createdDirectories)
                let binFD = try openDirectory(bin)
                cliDirectoryFD = binFD
                let openedBin = try FileEntry.at(binFD)
                let aliases = ["zfs", "zpool"]
                let aliasConflict = aliases.contains { hasAliasConflict($0, target: Self.cliTools[0].path) }
                for link in plan.links {
                    let name = link.url.lastPathComponent
                    if aliasConflict, aliases.contains(name) {
                        messages.append(EngineMessage.skipAlias.text(language, name))
                        continue
                    }
                    if symlinkat(link.target.path, binFD, name) == 0 {
                        if let entry = try FileEntry.at(binFD, name: name) { createdLinks.append((link, entry)) }
                    } else if errno == EEXIST {
                        if !isOurLink(link) {
                            messages.append(EngineMessage.keepNewCommand.text(language, name))
                        }
                    } else {
                        throw InstallerError(.createCommand, name)
                    }
                }
                guard openedBin.sameFile(as: try FileEntry.at(bin)) else {
                    throw InstallerError(.binChanged)
                }
            }

            if let incomingProfile {
                progress(0.90, EngineMessage.progressPath.text(language))
                try publish(incomingProfile, to: profile, replacing: plan.profile, changes: &changes)
                messages.append(EngineMessage.restartTerminal.text(language))
            }
            progress(0.96, EngineMessage.progressExtension.text(language))
            registrationAttempted = true
            try updateRegistration(destination, true)
            if let verification = try verifyPublished(destination) { messages.append(verification) }
            committed = true
            progress(1, EngineMessage.progressDone.text(language))
            return messages
        } catch {
            var incompleteLinks = false
            if let cliDirectoryFD {
                for (link, entry) in createdLinks.reversed() {
                    let name = link.url.lastPathComponent
                    if (try? FileEntry.at(cliDirectoryFD, name: name)) == entry,
                       unlinkat(cliDirectoryFD, name, 0) != 0 {
                        incompleteLinks = true
                    }
                }
            }
            var registrationRestored = true
            for change in changes.reversed() {
                if change.destination == destination {
                    let backup = change.backup == nil ? nil : change.stage
                    do {
                        guard change.installed.sameFile(as: try FileEntry.at(destination)) else {
                            throw InstallerError(.destinationChanged)
                        }
                        try prepareExtension(destination, backup, .rollback, lease?.identity)
                        if registrationAttempted, backup == nil { try updateRegistration(destination, false) }
                    } catch {
                        preserveBackups = true
                        continue
                    }
                    guard change.rollback() else {
                        preserveBackups = true
                        continue
                    }
                    if registrationAttempted, backup != nil {
                        do { try updateRegistration(destination, true) }
                        catch { registrationRestored = false }
                    }
                } else if !change.rollback() {
                    preserveBackups = true
                }
            }
            if preserveBackups {
                throw InstallerError(.incompleteRollback, language: language)
            }
            if !registrationRestored { throw InstallerError(.registrationRollback, language: language) }
            if incompleteLinks {
                throw InstallerError(.rollbackLink, language: language)
            }
            throw InstallerError.localized(error, for: language, fallback: .installationFailed)
        }
    }

    private func validateDirectory(_ directory: URL) throws {
        if let entry = try FileEntry.at(directory) { try validateDirectoryEntry(entry) }
    }

    private func validateDirectoryEntry(_ entry: FileEntry) throws {
        guard entry.type == S_IFDIR, entry.owner == geteuid(), entry.mode & 0o022 == 0 else {
            throw InstallerError(.unsafeDirectory)
        }
    }

    private func openDirectory(_ directory: URL) throws -> Int32 {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else {
            throw InstallerError(.openDirectory)
        }
        do { try validateDirectoryEntry(FileEntry.at(fd)) }
        catch {
            close(fd)
            throw error
        }
        return fd
    }

    private func createDirectory(_ directory: URL, parentFD: Int32 = AT_FDCWD,
                                 created: inout [(URL, FileEntry)]) throws {
        let path = parentFD == AT_FDCWD ? directory.path : directory.lastPathComponent
        if mkdirat(parentFD, path, 0o755) == 0 {
            if let entry = try FileEntry.at(parentFD, name: path) { created.append((directory, entry)) }
        } else if errno != EEXIST {
            throw InstallerError(.createDirectory)
        }
        try validateDirectory(directory)
    }

    private func temporaryDirectory(in directory: URL) throws -> URL {
        var template = Array(directory.appendingPathComponent(".openzfs-fskit.XXXXXX").path.utf8CString)
        return try template.withUnsafeMutableBufferPointer { buffer in
            guard let path = mkdtemp(buffer.baseAddress!) else {
                throw InstallerError(.stagingDirectory)
            }
            return URL(fileURLWithPath: String(cString: path), isDirectory: true)
        }
    }

    private func openProfile(expected: FileEntry) throws -> FileHandle {
        guard expected.type == S_IFREG, expected.owner == geteuid(), expected.links == 1 else {
            throw InstallerError(.profileFileType)
        }
        let descriptor = open(profile.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw InstallerError(.readShellProfile)
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard try FileEntry.at(descriptor) == expected else {
            throw InstallerError(.shellProfileChanged)
        }
        return file
    }

    private func stageProfile(_ url: URL, previous: FileEntry?) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw InstallerError(.createShellProfile)
        }
        let target = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? target.close() }
        if let previous {
            let source = try openProfile(expected: previous)
            defer { try? source.close() }
            guard fcopyfile(source.fileDescriptor, descriptor, nil, copyfile_flags_t(COPYFILE_ALL)) == 0 else {
                throw InstallerError(.backupShellProfile)
            }
            _ = try target.seekToEnd()
        }
        try target.write(contentsOf: Data(("\n" + Self.pathBlock).utf8))
        try target.synchronize()
    }
}

private struct FileEntry: Equatable {
    let device: dev_t
    let inode: ino_t
    let mode: mode_t
    let owner: uid_t
    let group: gid_t
    let flags: UInt32
    let links: nlink_t
    let size: off_t
    let modification: timespec
    let change: timespec

    var type: mode_t { mode & S_IFMT }

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        mode = info.st_mode
        owner = info.st_uid
        group = info.st_gid
        flags = info.st_flags
        links = info.st_nlink
        size = info.st_size
        modification = info.st_mtimespec
        change = info.st_ctimespec
    }

    static func at(_ url: URL) throws -> Self? {
        var info = stat()
        if lstat(url.path, &info) == 0 { return Self(info) }
        if errno == ENOENT { return nil }
        throw InstallerError(.inspectPath)
    }

    static func at(_ parentFD: Int32, name: String) throws -> Self? {
        var info = stat()
        if fstatat(parentFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return Self(info) }
        if errno == ENOENT { return nil }
        throw InstallerError(.inspectLink)
    }

    static func at(_ fd: Int32) throws -> Self {
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw InstallerError(.inspectFile)
        }
        return Self(info)
    }

    func sameFile(as other: Self?) -> Bool {
        device == other?.device && inode == other?.inode
    }

    func sameMetadata(as other: Self) -> Bool {
        sameFile(as: other) && mode == other.mode && owner == other.owner && group == other.group &&
            flags == other.flags && links == other.links && size == other.size &&
            modification.tv_sec == other.modification.tv_sec && modification.tv_nsec == other.modification.tv_nsec
    }

    static func == (left: Self, right: Self) -> Bool {
        left.sameMetadata(as: right) && left.change.tv_sec == right.change.tv_sec &&
            left.change.tv_nsec == right.change.tv_nsec
    }
}

// Snapshot only the root directory. The code signature seals the bundle contents.
private struct AppDirectoryMetadata: Equatable {
    let acl: Data?
    var attributes: [Data: Data] = [:]

    init(at url: URL, expected: FileEntry) throws {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw InstallerError(.inspectPath) }
        defer { close(fd) }
        guard try expected.sameMetadata(as: FileEntry.at(fd)) else { throw InstallerError(.previousAppChanged) }
        if let list = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) {
            defer { acl_free(UnsafeMutableRawPointer(list)) }
            let count = acl_size(list)
            guard count > 0 else { throw InstallerError(.inspectPath) }
            var data = Data(count: count)
            let copied = data.withUnsafeMutableBytes { acl_copy_ext($0.baseAddress!, list, count) }
            guard copied == count else { throw InstallerError(.inspectPath) }
            acl = data
        } else {
            guard errno == ENOENT else { throw InstallerError(.inspectPath) }
            acl = nil
        }

        let count = flistxattr(fd, nil, 0, 0)
        guard count >= 0 else { throw InstallerError(.inspectPath) }
        // Allow macOS to add its access marker between the size query and the read.
        var names = [CChar](repeating: 0, count: count + Int(XATTR_MAXNAMELEN) + 1)
        let used = flistxattr(fd, &names, names.count, 0)
        guard used >= 0 else { throw InstallerError(.inspectPath) }
        for raw in names.prefix(used).split(separator: 0) {
            let name = Array(raw) + [0]
            let key = Data(raw.map { UInt8(bitPattern: $0) })
            if key == Data("com.apple.macl".utf8) { continue }
            let size = fgetxattr(fd, name, nil, 0, 0, 0)
            guard size >= 0 else { throw InstallerError(.inspectPath) }
            var data = Data(count: size)
            let read = data.withUnsafeMutableBytes { fgetxattr(fd, name, $0.baseAddress, $0.count, 0, 0) }
            guard read == size else { throw InstallerError(.previousAppChanged) }
            attributes[key] = data
        }
    }
}

private struct Change {
    let stage: URL
    let destination: URL
    let installed: FileEntry
    let backup: FileEntry?

    func rollback() -> Bool {
        guard installed.sameFile(as: try? FileEntry.at(destination)) else { return false }
        let flags: UInt32
        if let backup {
            guard backup.sameFile(as: try? FileEntry.at(stage)) else { return false }
            flags = UInt32(RENAME_SWAP | RENAME_NOFOLLOW_ANY)
        } else {
            flags = UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)
        }
        return renamex_np(destination.path, stage.path, flags) == 0
    }
}

private func publish(_ stage: URL, to destination: URL, replacing previous: FileEntry?,
                     changes: inout [Change], verifyDestination: ((URL, FileEntry?) throws -> Bool)? = nil) throws {
    let current = try FileEntry.at(destination)
    guard try verifyDestination?(destination, current) ?? (current == previous) else { throw InstallerError(.destinationChanged) }
    guard let staged = try FileEntry.at(stage) else { throw InstallerError(.publishFailed) }
    let flags = UInt32((previous == nil ? RENAME_EXCL : RENAME_SWAP) | RENAME_NOFOLLOW_ANY)
    guard renamex_np(stage.path, destination.path, flags) == 0 else {
        throw InstallerError(.publishFailed)
    }
    // Record the actual displaced file so a concurrent edit can be returned
    // intact if the destination changed between the check and the swap.
    let displaced = previous == nil ? nil : try? FileEntry.at(stage)
    changes.append(Change(stage: stage, destination: destination, installed: staged, backup: displaced))
    if let previous {
        guard previous.sameFile(as: displaced),
              try verifyDestination?(stage, displaced) ?? true else {
            throw InstallerError(.concurrentDestinationChange)
        }
    }
}
