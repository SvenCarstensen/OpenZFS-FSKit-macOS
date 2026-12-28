// SPDX-License-Identifier: CDDL-1.0
import CryptoKit
import Darwin
import Foundation

extension BootPlan {
    // No interpreter runs a file from a user-writable folder with privileges.
    // Install only fixed files from verified nested code. Re-check the copies
    // inside a private staging directory before publishing any launchd job.
    static let servicePath = "Helpers/zfs-fskit-pool.app"
    static let files = [
        "Frameworks/libcrypto.3.dylib", "Frameworks/libssl.3.dylib", "Frameworks/libintl.8.dylib",
        servicePath + "/Contents/Info.plist", servicePath + "/Contents/_CodeSignature/CodeResources",
        servicePath + "/Contents/embedded.provisionprofile",
        servicePath + "/Contents/MacOS/zfs-fskit-pool", servicePath + "/Contents/MacOS/zfs-fskit-disks"
    ]

    struct Jobs {
        let listener: Data
        let startup: Data
        let login: Data
        let menu: Data
    }

    func jobs(menu: URL, user: String, home: String) throws -> Jobs {
        guard getuid() > 0, geteuid() == getuid(), (try? record.checked(record.pool)) != nil,
              user.range(of: #"\A[a-zA-Z_][a-zA-Z0-9._-]*\z"#, options: .regularExpression) != nil,
              user != "root", menu.path == home + Self.menuExecutable
        else { throw PoolFailure("OpenZFS – user") }

        func plist(_ suffix: String, _ args: [String], _ properties: [String:Any]) throws -> Data {
            var job = properties
            job["Label"] = Self.label + suffix
            job["ProgramArguments"] = args
            job["Umask"] = 0o077
            job["ExitTimeOut"] = 60
            return try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
        }

        let gui: [String:Any] = ["LimitLoadToSessionType":"Aqua", "RunAtLoad":true]
        return try Jobs(
            listener: plist("", listenerArguments, ["MachServices":[Self.label:true]]),
            startup: plist(".start", [menu.path, "--boot-mount", "early", record.pool], [
                "UserName":user, "RunAtLoad":true, "EnvironmentVariables":["HOME":home, "USER":user, "LOGNAME":user]]),
            login: plist(".login", [menu.path, "--boot-mount", "login", record.pool], gui),
            menu: plist(".menu", [menu.path, "--login-menu"], gui))
    }

    static func stagePayload(contents: URL, team: String, identifier: String) throws -> [String] {
        guard team.range(of: #"\A[A-Z0-9]{10}\z"#, options: .regularExpression) != nil,
              identifier.range(of: #"\A[A-Za-z0-9.-]+\z"#, options: .regularExpression) != nil
        else { throw PoolFailure("OpenZFS – signature") }
        var lines = ["/bin/mkdir -p payload/Frameworks payload/\(servicePath)/Contents/MacOS payload/\(servicePath)/Contents/_CodeSignature"]
        for path in files {
            let from = contents.appendingPathComponent(path)
            guard from.resolvingSymlinksInPath().path == from.path else { throw PoolFailure("OpenZFS – file") }
            let digest = SHA256.hash(data: try Data(contentsOf: from)).map { String(format:"%02x", $0) }.joined()
            let source = shellQuote(from.path)
            lines += [
                "test -f \(source) && test ! -L \(source) || exit 1",
                "/bin/cat < \(source) > payload/\(path)",
                "test \"$(/usr/bin/shasum -a 256 payload/\(path) | /usr/bin/cut -d ' ' -f 1)\" = \(digest)"
            ]
        }
        let signer = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        let service = shellQuote(signer + " and identifier \"\(identifier).pool\"")
        let disks = shellQuote(signer + " and identifier \"\(identifier).pool.disks\"")
        lines.append("""
            /usr/sbin/chown -R root:wheel payload
            /bin/chmod -RN payload
            /bin/chmod -R u=rwX,go=rX payload
            /bin/chmod 755 payload/\(servicePath)/Contents/MacOS/zfs-fskit-*
            /usr/bin/codesign --verify --strict --deep --all-architectures -R=\(service) payload/\(servicePath)
            /usr/bin/codesign --verify --strict --all-architectures -R=\(disks) payload/\(servicePath)/Contents/MacOS/zfs-fskit-disks
            for library in payload/Frameworks/*.dylib; do
                /usr/bin/codesign --verify --strict --all-architectures -R=\(shellQuote(signer)) "$library"
            done
            """)
        return lines
    }

    static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    enum AuthorizationPrompt {
        case startup, access, maintenance

        var text: String {
            switch self {
            case .startup:
                word("OpenZFS FSKit – Autostart für dieses Benutzerkonto ändern.",
                     "OpenZFS FSKit – Change automatic startup for this user account.",
                     "OpenZFS FSKit – Modifier le démarrage automatique pour ce compte.",
                     "OpenZFS FSKit – Cambiar el inicio automático de esta cuenta.")
            case .access:
                word("OpenZFS FSKit – Poolverwaltung für dieses Benutzerkonto einrichten.",
                     "OpenZFS FSKit – Set up pool management for this user account.",
                     "OpenZFS FSKit – Configurer la gestion des pools pour ce compte.",
                     "OpenZFS FSKit – Configurar la gestión de pools para esta cuenta.")
            case .maintenance:
                word("OpenZFS FSKit – Systemdienst für die Poolverwaltung warten.",
                     "OpenZFS FSKit – Service the system component for pool management.",
                     "OpenZFS FSKit – Effectuer la maintenance du service système des pools.",
                     "OpenZFS FSKit – Realizar el mantenimiento del servicio del sistema de pools.")
            }
        }
    }

    static func authorizationArguments(_ script: String, prompt: AuthorizationPrompt) -> [String] {
        let source = """
            on run args
                do shell script (item 1 of args) with prompt (item 2 of args) with administrator privileges
            end run
            """
        return ["-e", source, script, prompt.text]
    }

    static func authorize(_ script: String, prompt: AuthorizationPrompt = .startup) throws {
        do {
            _ = try Tools.runGUIProcess(URL(fileURLWithPath: "/usr/bin/osascript"),
                                        authorizationArguments(script, prompt: prompt))
        } catch {
            let summary = word("Der Systemdienst konnte nicht eingerichtet werden.",
                               "The system service could not be set up.",
                               "Le service système n’a pas pu être configuré.",
                               "No se pudo configurar el servicio del sistema.")
            throw PoolFailure(summary + "\n\n" + error.localizedDescription)
        }
    }

    static func lockSetup() throws -> Int32 {
        try Catalog.prepare()
        let url = Catalog.activityDir.appendingPathComponent(".startup.lock")
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw PoolFailure("OpenZFS – setup") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw PoolFailure(word("Einrichtung läuft bereits.", "Setup already in progress.",
                                   "Configuration déjà en cours.", "Configuración en curso."))
        }
        return fd
    }

    func lockSetup() throws -> Int32 { try Self.lockSetup() }

    static func prepareAgentDirectory() throws {
        try FileManager.default.createDirectory(at: agentDirectory, withIntermediateDirectories: true)
        var st = stat()
        guard agentDirectory.resolvingSymlinksInPath().path == agentDirectory.path,
              lstat(agentDirectory.path, &st) == 0, st.st_uid == getuid(),
              (st.st_mode & S_IFMT) == S_IFDIR, st.st_mode & 0o022 == 0 else {
            throw PoolFailure("LaunchAgents")
        }
    }

    static func writeAgents(menu: Data, login: Data) throws {
        try prepareAgentDirectory()
        // A running menu must not be booted out. The menu agent starts next login.
        for (url, data) in [(menuAgent, menu), (loginAgent, login)] {
            if url.path != url.resolvingSymlinksInPath().path || (try? Data(contentsOf: url)) != data {
                try data.write(to: url, options: .atomic)
            }
        }
    }

    static func enableSelection(_ record: PoolRecord, in directory: URL = Catalog.activityDir,
                                configureAgents: () throws -> Void) throws {
        let previous = try readSelection(in: directory)
        guard previous == nil || previous == record else {
            throw PoolFailure(word("Deaktiviere zuerst den vorhandenen Autostart.",
                                   "Disable the existing startup configuration first.",
                                   "Désactivez d’abord le démarrage existant.",
                                   "Desactiva primero el inicio automático existente."))
        }
        do {
            if previous == nil { try writeSelection(record, in: directory) }
            try configureAgents()
        } catch {
            if previous == nil && (try? readSelection(in: directory)) == record {
                do { try removeSelection(in: directory) }
                catch let rollback {
                    throw PoolFailure(error.localizedDescription + "\n\n" + rollback.localizedDescription)
                }
            }
            throw error
        }
    }

    func enable() throws {
        let setup = try lockSetup()
        defer { close(setup) }
        let tools = Tools.installed
        try tools.verify()
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
        let user = NSUserName()
        guard let executable = Bundle.main.executableURL, let account = getpwnam(user), account.pointee.pw_uid == getuid(),
              getuid() != 0, try tools.record(record.pool) == record else { throw PoolFailure("OpenZFS – account") }
        let scan = try Catalog.scan()
        guard let row = scan.rows.first(where: { $0.record == record }), !row.mismatch,
              scan.pending[record.pool] == nil, !row.warning || row.activity?.state == "failed",
              row.missing.isEmpty, row.devices.count == record.members.count, row.activity?.active != true else {
            throw PoolFailure(word("Laufwerke prüfen", "Check drives", "Vérifier les disques", "Revisar discos"))
        }
        let jobs = try jobs(menu: executable, user: user, home: home)
        if AccessPlan.enrolled {
            let lock = try openPoolLock()
            defer { close(lock) }
            guard try Self.lockIfAvailable(lock), try tools.record(record.pool) == record else {
                throw PoolFailure("OpenZFS – startup selection")
            }
            try Self.enableSelection(record) {
                // The lock is used by the login worker too. launchctl only queues it.
                try AccessPlan.updateStartupAgents(menu: executable, menuData: jobs.menu, starting: true)
            }
            return
        }
        guard installed else { throw PoolFailure(AccessPlan.unavailable) }
        try Self.writeAgents(menu: jobs.menu, login: jobs.login)
        if (try? capture(Self.launchctl, ["print", Self.domain + "/" + Self.label + ".login"])) == nil {
            _ = try capture(Self.launchctl, ["bootstrap", Self.domain, Self.loginAgent.path])
        }
    }

    func disable() throws {
        let setup = try lockSetup()
        defer { close(setup) }
        guard installed, try Mounted.all().isEmpty, getuid() > 0, getuid() == geteuid() else {
            throw PoolFailure(word("Zuerst auswerfen.", "Eject first.", "Éjectez d’abord.", "Expulsa primero."))
        }
        let lock = Catalog.activityDir.appendingPathComponent(record.pool + ".lock")
        let fd = open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw PoolFailure("OpenZFS – lock") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0, try Mounted.all().isEmpty else { throw PoolFailure("OpenZFS – busy") }
        guard installed else { throw PoolFailure("OpenZFS – approval changed") }
        if AccessPlan.enrolled {
            try Self.removeSelection()
        } else {
            try Self.authorize("""
                set -eu
                /bin/launchctl bootout system/\(Self.label).start 2>/dev/null || true
                /bin/launchctl bootout system/\(Self.label) 2>/dev/null || true
                /bin/rm -f \(Self.startup) \(Self.listener)
                /bin/rm -rf \(Self.root)
                """)
        }
        let backgroundCleanup = Result { try stopBackground() }
        _ = try? capture(Self.launchctl, ["bootout", Self.domain + "/" + Self.label + ".login"])
        for url in [Self.loginAgent, Self.menuAgent] where unlink(url.path) != 0 && errno != ENOENT {
            throw PoolFailure("LaunchAgents")
        }
        try backgroundCleanup.get()
    }
}

enum AccessPlan {
    static let label = "org.openzfsonosx.fskit.access"
    static let startupLabel = label + ".start"
    static let root = "/Library/PrivilegedHelperTools/" + label
    static let broker = URL(fileURLWithPath: root + "/" + BootPlan.servicePath + "/Contents/MacOS/zfs-fskit-disks")
    static let listener = "/Library/LaunchDaemons/" + label + ".plist"
    static let startup = "/Library/LaunchDaemons/" + startupLabel + ".plist"

    struct Job: Codable, Equatable {
        let Label: String
        let ProgramArguments: [String]
        var UserName: String? = nil
        var GroupName: String? = nil
        var MachServices: [String: Bool]? = nil
        var EnvironmentVariables: [String: String]? = nil
        var LimitLoadToSessionType: String? = nil
        var RunAtLoad: Bool? = nil
        var Umask = 0o077
        var ExitTimeOut = 60

        func encode() throws -> Data {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .xml
            return try encoder.encode(self)
        }
    }

    private struct Account {
        let user: String
        let group: String
        let home: String

        var menu: URL { URL(fileURLWithPath: home + BootPlan.menuExecutable) }
    }

    private static func account() throws -> Account {
        guard getuid() > 0, geteuid() == getuid(), let user = getpwuid(getuid()),
              let group = getgrgid(user.pointee.pw_gid) else { throw PoolFailure("OpenZFS – account") }
        let name = String(cString: user.pointee.pw_name)
        let groupName = String(cString: group.pointee.gr_name)
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
        let validName = #"\A[a-zA-Z_][a-zA-Z0-9._-]*\z"#
        guard name.range(of: validName, options: .regularExpression) != nil,
              groupName.range(of: validName, options: .regularExpression) != nil,
              name != "root", user.pointee.pw_gid != 0,
              home.hasPrefix("/"), !home.contains(where: \.isNewline),
              URL(fileURLWithPath: String(cString: user.pointee.pw_dir)).resolvingSymlinksInPath().path == home else {
            throw PoolFailure("OpenZFS – account")
        }
        return Account(user: name, group: groupName, home: home)
    }

    static func jobs(uid: uid_t, user: String, group: String, home: String) throws -> (listener: Job, startup: Job) {
        let validName = #"\A[a-zA-Z_][a-zA-Z0-9._-]*\z"#
        guard uid > 0, user != "root", group != "wheel",
              user.range(of: validName, options: .regularExpression) != nil,
              group.range(of: validName, options: .regularExpression) != nil,
              home.hasPrefix("/"), !home.contains(where: \.isNewline) else { throw PoolFailure("OpenZFS – account") }
        return (
            Job(Label: label, ProgramArguments: [broker.path, "--access-listener", String(uid)],
                MachServices: [label: true]),
            Job(Label: startupLabel, ProgramArguments: [home + BootPlan.menuExecutable, "--boot-mount", "early", "--selected"],
                UserName: user, GroupName: group, EnvironmentVariables: ["HOME": home, "USER": user, "LOGNAME": user],
                RunAtLoad: true)
        )
    }

    static func loginJob(menu: URL) throws -> Data {
        try Job(Label: BootPlan.label + ".login", ProgramArguments: [menu.path, "--boot-mount", "login", "--selected"],
                LimitLoadToSessionType: "Aqua", RunAtLoad: true).encode()
    }

    enum LoginJobState {
        case current, legacy, conflict
    }

    static func loginJobState(_ report: Data, menu: URL, domain: String, plist: URL) -> LoginJobState {
        let label = BootPlan.label + ".login"
        let prefix = [menu.path, "--boot-mount", "login"]
        let lines = String(decoding: report, as: UTF8.self).split(separator: "\n")
        guard let start = lines.firstIndex(of: "\targuments = {"),
              let end = lines[(start + 1)...].firstIndex(of: "\t}"), end == start + 5,
              lines[end - 1].hasPrefix("\t\t") else { return .conflict }
        let selection = String(lines[end - 1].dropFirst(2))
        let job = BootPlan.BackgroundJob(label: label, domain: domain, plist: plist,
                                        arguments: prefix + [selection], data: Data())
        guard job.matchesLoadedJob(report) else { return .conflict }
        if selection == "--selected" { return .current }
        return nameOK(selection) ? .legacy : .conflict
    }

    static func updateStartupAgents(menu: URL, menuData: Data, starting: Bool) throws {
        let target = BootPlan.domain + "/" + BootPlan.label + ".login"
        let login = try loginJob(menu: menu)
        if let report = try? capture(BootPlan.launchctl, ["print", target]) {
            switch loginJobState(report, menu: menu, domain: BootPlan.domain, plist: BootPlan.loginAgent) {
            case .conflict: throw PoolFailure("OpenZFS – login job conflict")
            case .current:
                try BootPlan.writeAgents(menu: menuData, login: login)
                if starting { _ = try capture(BootPlan.launchctl, ["kickstart", target]) }
                return
            case .legacy:
                _ = try capture(BootPlan.launchctl, ["bootout", target])
            }
        }
        try BootPlan.writeAgents(menu: menuData, login: login)
        _ = try capture(BootPlan.launchctl, ["bootstrap", BootPlan.domain, BootPlan.loginAgent.path])
    }

    static func refreshStartupAgents(starting: Bool = false, expecting record: PoolRecord? = nil) throws {
        guard enrolled else {
            if record != nil { throw PoolFailure(unavailable) }
            return
        }
        let tools = Tools.installed
        try tools.verify()
        let setup = try BootPlan.lockSetup()
        defer { close(setup) }
        try refreshStartupAgentsLocked(tools: tools, account: account(), starting: starting, expecting: record)
    }

    private static func refreshStartupAgentsLocked(tools: Tools, account: Account, starting: Bool,
                                                   expecting record: PoolRecord? = nil) throws {
        guard let selection = try BootPlan.readSelection() else {
            if record != nil { throw PoolFailure("OpenZFS – approval changed") }
            return
        }
        guard record == nil || record == selection, try tools.record(selection.pool) == selection else {
            throw PoolFailure("OpenZFS – approval changed")
        }
        let plan = BootPlan(selection)
        let agents = try plan.jobs(menu: account.menu, user: account.user, home: account.home)
        try updateStartupAgents(menu: account.menu, menuData: agents.menu, starting: starting)
    }

    private static func installedJob(_ path: String, matches: Job) -> Bool {
        guard let data = try? protectedPlist(path),
              let job = try? PropertyListDecoder().decode(Job.self, from: data) else { return false }
        return job == matches
    }

    static var enrolled: Bool {
        guard let account = try? account(),
              let jobs = try? jobs(uid: getuid(), user: account.user, group: account.group, home: account.home) else {
            return false
        }
        return installedJob(listener, matches: jobs.listener) && installedJob(startup, matches: jobs.startup)
    }

    static var ready: Bool {
        enrolled && currentPayload && serviceReady && jobLoaded(startupLabel)
    }

    private static var serviceReady: Bool {
        (try? Tools.runGUIProcess(broker, ["--access", "check"])) != nil
    }

    private static func jobLoaded(_ label: String) -> Bool {
        (try? Tools.runGUIProcess(BootPlan.launchctl, ["print", "system/" + label])) != nil
    }

    private static var currentPayload: Bool {
        let contents = Tools.installed.host.appendingPathComponent("Contents")
        let installed = URL(fileURLWithPath: root, isDirectory: true)
        return BootPlan.files.allSatisfy { path in
            let source = contents.appendingPathComponent(path)
            let target = installed.appendingPathComponent(path)
            guard target.resolvingSymlinksInPath().path == target.path,
                  let from = try? Data(contentsOf: source, options: .mappedIfSafe),
                  let to = try? Data(contentsOf: target, options: .mappedIfSafe) else { return false }
            return from == to
        }
    }

    private static func protectedPlist(_ path: String) throws -> Data? {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw PoolFailure("OpenZFS – configuration") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == 0, st.st_nlink == 1, st.st_mode & 0o022 == 0,
              st.st_mode & S_IFMT == S_IFREG, st.st_size > 0, st.st_size <= 16384,
              let data = try file.read(upToCount: 16385), data.count == st.st_size else {
            throw PoolFailure("OpenZFS – configuration")
        }
        return data
    }

    static func enable() throws {
        let tools = Tools.installed
        let team = try tools.verify()
        let setup = try BootPlan.lockSetup()
        defer { close(setup) }
        let account = try account()
        guard let identifier = Bundle.main.bundleIdentifier, identifier.hasSuffix(".menu"),
              Bundle.main.executableURL?.path == account.menu.path,
              account.menu.path == account.menu.resolvingSymlinksInPath().path else {
            throw PoolFailure("OpenZFS – account")
        }
        let jobs = try jobs(uid: getuid(), user: account.user, group: account.group, home: account.home)
        let contents = tools.host.appendingPathComponent("Contents")
        let hostID = String(identifier.dropLast(5))
        if enrolled {
            if !currentPayload {
                var lock: Int32?
                defer { if let lock { close(lock) } }
                if let record = try BootPlan.readSelection() {
                    let fd = try BootPlan(record).openPoolLock()
                    lock = fd
                    guard try BootPlan.lockIfAvailable(fd) else { throw PoolFailure(ejectBeforeSetup) }
                }
                guard try Mounted.all().isEmpty,
                      let previousListener = try protectedPlist(listener),
                      let previousStartup = try protectedPlist(startup) else { throw PoolFailure(ejectBeforeSetup) }
                try BootPlan.authorize(updateScript(contents: contents, team: team, identifier: hostID,
                                                     previous: (previousListener, previousStartup)), prompt: .maintenance)
            } else if !jobLoaded(label) || !jobLoaded(startupLabel) {
                guard let previousListener = try protectedPlist(listener),
                      let previousStartup = try protectedPlist(startup) else { throw PoolFailure(unavailable) }
                try BootPlan.authorize(repairScript(previous: (previousListener, previousStartup)), prompt: .maintenance)
            }
            guard ready else { throw PoolFailure(unavailable) }
            try refreshStartupAgentsLocked(tools: tools, account: account, starting: false)
            return
        }
        guard try protectedPlist(listener) == nil, try protectedPlist(startup) == nil else {
            throw PoolFailure(unavailable)
        }
        let previousListener = try protectedPlist(BootPlan.listener)
        let previousStartup = try protectedPlist(BootPlan.startup)
        var legacy: (plan: BootPlan, listener: Data, startup: Data)?
        var migrationLock: Int32?
        defer { if let migrationLock { close(migrationLock) } }
        if let previousListener, let previousStartup {
            let args = BootPlan.approvedArguments()
            guard let args, args[2] == String(getuid()),
                  let record = try? tools.record(args[3]), BootPlan(record).listenerArguments == args,
                  try BootPlan.readSelection().map({ $0 == record }) != false else {
                throw PoolFailure("OpenZFS – startup registration")
            }
            let plan = BootPlan(record)
            let fd = try plan.openPoolLock()
            migrationLock = fd
            guard try BootPlan.lockIfAvailable(fd), try Mounted.all().isEmpty,
                  try tools.record(record.pool) == record else {
                throw PoolFailure(ejectBeforeSetup)
            }
            try BootPlan.prepareAgentDirectory()
            legacy = (plan, previousListener, previousStartup)
        } else if previousListener != nil || previousStartup != nil {
            throw PoolFailure("OpenZFS – startup registration")
        }

        let script = try installScript(contents: contents, jobs: jobs, team: team, identifier: hostID,
                                       migration: legacy.map { ($0.listener, $0.startup) })
        if let legacy { try BootPlan.writeSelection(legacy.plan.record) }
        do {
            try BootPlan.authorize(script, prompt: .access)
        } catch {
            if let legacy, !enrolled, (try? BootPlan.readSelection()) == legacy.plan.record {
                try? BootPlan.removeSelection()
            }
            throw error
        }
        guard ready else { throw PoolFailure(unavailable) }
        try refreshStartupAgentsLocked(tools: tools, account: account, starting: false)
    }

    static var unavailable: String {
        word("Der Poolzugriff ist nicht verfügbar. Richte ihn über das OpenZFS-Menü ein.",
             "Pool access is unavailable. Set it up from the OpenZFS menu.",
             "L’accès aux pools est indisponible. Configurez-le dans le menu OpenZFS.",
             "El acceso a los pools no está disponible. Configúralo en el menú de OpenZFS.")
    }

    private static var ejectBeforeSetup: String {
        word("Wirf den Pool vor der Einrichtung aus.", "Eject the pool before setup.",
             "Éjectez le pool avant la configuration.", "Expulsa el pool antes de configurar.")
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func requireIdleClients() -> String {
        let busy = BootPlan.shellQuote(word(
            "Wirf verbundene FSKit-Volumes aus und warte, bis laufende Pool-Vorgänge abgeschlossen sind.",
            "Eject mounted FSKit volumes and wait for pool operations to finish.",
            "Éjectez les volumes FSKit montés et attendez la fin des opérations en cours.",
            "Expulsa los volúmenes FSKit montados y espera a que terminen las operaciones de los pools."))
        return """
        tasks=$(/bin/ps -Aww -o uid=,comm=) || exit 1
        if ! printf '%s\\n' "$tasks" | /usr/bin/awk '
            $1 == 0 && ($2 == "\(broker.path)" || $2 == "\(BootPlan.broker.path)") { next }
            /(^|[[:space:]]|\\/)(zfs-fskit|zfs-fskit-disks|zfs-fskit-pool|ZFSFSKitActivator)$/ { exit 1 }
        '; then
            printf '%s\\n' \(busy) >&2
            exit 1
        fi
        """
    }

    private static func validateSystemDirectories(creating: Bool = false) -> String {
        let creation = creating ? """
            test ! -L /Library && test -d /Library && test "$(/usr/bin/stat -f %u /Library)" = 0 || exit 1
            for path in /Library/PrivilegedHelperTools /Library/LaunchDaemons; do
                if test ! -e "$path" && test ! -L "$path"; then /bin/mkdir -m 755 "$path"; fi
            done
            """ : ""
        return """
            \(creation)
            for path in /Library /Library/PrivilegedHelperTools /Library/LaunchDaemons; do
                test ! -L "$path" && test -d "$path" && test "$(/usr/bin/stat -f %u "$path")" = 0 || exit 1
                mode=$(/usr/bin/stat -f %Lp "$path")
                test "$((0$mode & 022))" = 0
            done
            """
    }

    private static func validateInstalledJobs(_ previous: (listener: Data, startup: Data)) -> String {
        """
        for path in "$listener" "$startup"; do
            test ! -L "$path" && test -f "$path" && test "$(/usr/bin/stat -f %u "$path")" = 0 || exit 1
            mode=$(/usr/bin/stat -f %Lp "$path")
            test "$((0$mode & 022))" = 0
        done
        test "$(/usr/bin/shasum -a 256 "$listener" | /usr/bin/cut -d ' ' -f 1)" = \(digest(previous.listener))
        test "$(/usr/bin/shasum -a 256 "$startup" | /usr/bin/cut -d ' ' -f 1)" = \(digest(previous.startup))
        """
    }

    static func repairScript(previous: (listener: Data, startup: Data)) -> String {
        """
        set -eu
        export PATH=/usr/bin:/bin:/usr/sbin:/sbin
        listener=\(listener)
        startup=\(startup)
        \(validateSystemDirectories())
        \(validateInstalledJobs(previous))
        listener_loaded=no
        committed=no
        rollback() {
            trap '' HUP INT TERM
            if test "$committed" = no && test "$listener_loaded" = yes; then
                /bin/launchctl bootout system/\(label) 2>/dev/null || true
            fi
        }
        trap rollback EXIT
        trap 'exit 1' HUP INT TERM
        if ! /bin/launchctl print system/\(label) >/dev/null 2>&1; then
            listener_loaded=yes
            /bin/launchctl bootstrap system "$listener"
        fi
        if ! /bin/launchctl print system/\(startupLabel) >/dev/null 2>&1; then
            /bin/launchctl bootstrap system "$startup"
        fi
        committed=yes
        """
    }

    static func updateScript(contents: URL, team: String, identifier: String,
                             previous: (listener: Data, startup: Data)) throws -> String {
        var lines = ["""
            set -eu
            umask 077
            export PATH=/usr/bin:/bin:/usr/sbin:/sbin
            root=\(root)
            listener=\(listener)
            startup=\(startup)
            \(validateSystemDirectories())
            test ! -L "$root" && test -d "$root" && test "$(/usr/bin/stat -f %u "$root")" = 0
            stage=$(/usr/bin/mktemp -d "$root.stage.XXXXXXXX")
            restore=no
            committed=no
            rollback() {
                trap '' HUP INT TERM
                if test "$committed" = no && test -d "$stage/previous"; then
                    if /bin/launchctl print system/\(label) >/dev/null 2>&1; then
                        /bin/launchctl bootout system/\(label) || return
                    fi
                    /bin/rm -rf "$root" || return
                    /bin/mv "$stage/previous" "$root" || return
                fi
                if test "$committed" = no && test "$restore" = yes &&
                   ! /bin/launchctl print system/\(label) >/dev/null 2>&1; then
                    /bin/launchctl bootstrap system "$listener" || return
                fi
                /bin/rm -rf "$stage"
            }
            trap rollback EXIT
            trap 'exit 1' HUP INT TERM
            cd "$stage"
            """]
        lines += try BootPlan.stagePayload(contents: contents, team: team, identifier: identifier)
        lines.append("""
            \(validateInstalledJobs(previous))
            \(requireIdleClients())
            if /bin/launchctl print system/\(label) >/dev/null 2>&1; then
                restore=yes
                /bin/launchctl bootout system/\(label)
            fi
            /bin/mv "$root" previous
            /bin/mv payload "$root"
            /bin/launchctl bootstrap system "$listener"
            if ! /bin/launchctl print system/\(startupLabel) >/dev/null 2>&1; then
                /bin/launchctl bootstrap system "$startup"
            fi
            committed=yes
            """)
        return lines.joined(separator: "\n")
    }

    static func installScript(contents: URL, jobs: (listener: Job, startup: Job), team: String, identifier: String,
                              migration: (listener: Data, startup: Data)?) throws -> String {
        var lines = ["""
            set -eu
            umask 077
            export PATH=/usr/bin:/bin:/usr/sbin:/sbin
            root=\(root)
            listener=\(listener)
            startup=\(startup)
            old_listener=\(BootPlan.listener)
            old_startup=\(BootPlan.startup)
            \(validateSystemDirectories(creating: true))
            for path in "$root" "$listener" "$startup"; do
                test ! -e "$path" && test ! -L "$path" || exit 1
            done
            stage=$(/usr/bin/mktemp -d "$root.stage.XXXXXXXX")
            published=no
            restore_listener=no
            restore_startup=no
            committed=no
            rollback() {
                trap '' HUP INT TERM
                if test "$committed" = yes; then /bin/rm -rf "$stage"; return; fi
                if test "$published" = yes; then
                    for job in \(startupLabel) \(label); do
                        if /bin/launchctl print "system/$job" >/dev/null 2>&1; then
                            /bin/launchctl bootout "system/$job" || return
                        fi
                    done
                    /bin/rm -f "$listener" "$startup" || return
                    /bin/rm -rf "$root" || return
                fi
                for item in listener startup; do
                    if test -f "$stage/old_$item"; then
                        if test "$item" = listener; then target=$old_listener; else target=$old_startup; fi
                        /bin/mv "$stage/old_$item" "$target" || return
                    fi
                done
                if test "$restore_listener" = yes && ! /bin/launchctl print system/\(BootPlan.label) >/dev/null 2>&1; then
                    /bin/launchctl bootstrap system "$old_listener" || return
                fi
                if test "$restore_startup" = yes && ! /bin/launchctl print system/\(BootPlan.label).start >/dev/null 2>&1; then
                    /bin/launchctl bootstrap system "$old_startup" || return
                fi
                /bin/rm -rf "$stage"
            }
            trap rollback EXIT
            trap 'exit 1' HUP INT TERM
            cd "$stage"
            """]
        lines += try BootPlan.stagePayload(contents: contents, team: team, identifier: identifier)
        lines.append("""
            /bin/echo \(try jobs.listener.encode().base64EncodedString()) | /usr/bin/base64 -D > listener
            /bin/echo \(try jobs.startup.encode().base64EncodedString()) | /usr/bin/base64 -D > startup
            /usr/bin/plutil -lint listener startup >/dev/null
            /usr/sbin/chown root:wheel listener startup
            /bin/chmod 644 listener startup
            trap '' HUP INT TERM
            /bin/mkdir "$root"
            published=yes
            trap 'exit 1' HUP INT TERM
            """)
        if let migration {
            lines.append("""
                for path in "$old_listener" "$old_startup"; do
                    test ! -L "$path" && test -f "$path" && test "$(/usr/bin/stat -f %u "$path")" = 0 || exit 1
                done
                test "$(/usr/bin/shasum -a 256 "$old_listener" | /usr/bin/cut -d ' ' -f 1)" = \(digest(migration.listener))
                test "$(/usr/bin/shasum -a 256 "$old_startup" | /usr/bin/cut -d ' ' -f 1)" = \(digest(migration.startup))
                \(requireIdleClients())
                if /bin/launchctl print system/\(BootPlan.label).start >/dev/null 2>&1; then
                    restore_startup=yes
                    /bin/launchctl bootout system/\(BootPlan.label).start
                fi
                if /bin/launchctl print system/\(BootPlan.label) >/dev/null 2>&1; then
                    restore_listener=yes
                    /bin/launchctl bootout system/\(BootPlan.label)
                fi
                /bin/mv "$old_startup" old_startup
                /bin/mv "$old_listener" old_listener
                """)
        }
        lines.append("""
            /bin/mv payload/Helpers payload/Frameworks "$root/"
            /bin/chmod 755 "$root"
            /bin/mv listener "$listener"
            /bin/mv startup "$startup"
            /bin/launchctl bootstrap system "$listener"
            /bin/launchctl bootstrap system "$startup"
            committed=yes
            """)
        return lines.joined(separator: "\n")
    }
}
