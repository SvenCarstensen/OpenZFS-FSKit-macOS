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

    private func systemInstall(contents: URL, jobs: Jobs, team: String, identifier: String) throws -> String {
        guard team.range(of: #"\A[A-Z0-9]{10}\z"#, options: .regularExpression) != nil,
              identifier.range(of: #"\A[A-Za-z0-9.-]+\z"#, options: .regularExpression) != nil
        else { throw PoolFailure("OpenZFS – signature") }
        var lines = ["""
            set -eu
            umask 077
            export PATH=/usr/bin:/bin:/usr/sbin:/sbin
            root=\(Self.root)
            listener=\(Self.listener)
            startup=\(Self.startup)
            for path in /Library/PrivilegedHelperTools /Library/LaunchDaemons; do
                test ! -L "$path" && test -d "$path" && test "$(/usr/bin/stat -f %u "$path")" = 0 || exit 1
            done
            for path in "$root" "$listener" "$startup"; do
                test ! -e "$path" && test ! -L "$path" || exit 1
            done
            stage=$(/usr/bin/mktemp -d "$root.stage.XXXXXXXX")
            published=no
            loaded=no
            rollback() {
                if test "$published" = yes; then
                    if test "$loaded" = yes; then /bin/launchctl bootout system/\(Self.label) 2>/dev/null || true; fi
                    /bin/rm -f "$listener" "$startup"
                    /bin/rm -rf "$root"
                fi
                /bin/rm -rf "$stage"
            }
            trap rollback EXIT
            cd "$stage"
            /bin/mkdir -p payload/Frameworks payload/\(Self.servicePath)/Contents/MacOS payload/\(Self.servicePath)/Contents/_CodeSignature
            """]
        for path in Self.files {
            let from = contents.appendingPathComponent(path)
            guard from.resolvingSymlinksInPath().path == from.path else { throw PoolFailure("OpenZFS – file") }
            let digest = SHA256.hash(data: try Data(contentsOf: from)).map { String(format:"%02x", $0) }.joined()
            let source = Self.shellQuote(from.path)
            lines += [
                "test -f \(source) && test ! -L \(source) || exit 1",
                "/bin/cat < \(source) > payload/\(path)",
                "test \"$(/usr/bin/shasum -a 256 payload/\(path) | /usr/bin/cut -d ' ' -f 1)\" = \(digest)"
            ]
        }
        let requirement = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier "
        let service = Self.shellQuote(requirement + "\"\(identifier).pool\"")
        let disks = Self.shellQuote(requirement + "\"\(identifier).pool.disks\"")
        lines.append("""
            /usr/sbin/chown -R root:wheel payload
            /bin/chmod -RN payload
            /bin/chmod -R u=rwX,go=rX payload
            /bin/chmod 755 payload/\(Self.servicePath)/Contents/MacOS/zfs-fskit-*
            /usr/bin/codesign --verify --strict --deep --all-architectures -R=\(service) payload/\(Self.servicePath)
            /usr/bin/codesign --verify --strict --all-architectures -R=\(disks) payload/\(Self.servicePath)/Contents/MacOS/zfs-fskit-disks
            /bin/echo \(jobs.listener.base64EncodedString()) | /usr/bin/base64 -D > listener
            /bin/echo \(jobs.startup.base64EncodedString()) | /usr/bin/base64 -D > startup
            /usr/bin/plutil -lint listener startup >/dev/null
            /usr/sbin/chown root:wheel listener startup
            /bin/chmod 644 listener startup
            /bin/mkdir "$root"
            published=yes
            /bin/mv payload/Helpers payload/Frameworks "$root/"
            /bin/chmod 755 "$root"
            /bin/mv listener "$listener"
            /bin/mv startup "$startup"
            /bin/launchctl bootstrap system "$listener"
            loaded=yes
            /bin/launchctl bootstrap system "$startup"
            published=no
            """)
        return lines.joined(separator: "\n")
    }

    private static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func authorize(_ script: String) throws {
        let source = """
            on run args
                do shell script (item 1 of args) with administrator privileges
            end run
            """
        do {
            _ = try capture(URL(fileURLWithPath:"/usr/bin/osascript"), ["-e", source, script])
        } catch {
            throw PoolFailure(word("Systemdienst nicht eingerichtet. Prüfe die lokale Adminfreigabe.",
                                   "Service setup failed. Check administrator authorization.",
                                   "Échec de la configuration du service. Vérifiez l’autorisation administrateur.",
                                   "Error al configurar el servicio. Revisa la autorización de administrador."))
        }
    }

    func lockSetup() throws -> Int32 {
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

    func enable() throws {
        let setup = try lockSetup()
        defer { close(setup) }
        let tools = Tools.installed
        let team = try tools.verify()
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
        let user = NSUserName()
        guard let executable = Bundle.main.executableURL, let identifier = Bundle.main.bundleIdentifier,
              identifier.hasSuffix(".menu"), let account = getpwnam(user), account.pointee.pw_uid == getuid(),
              getuid() != 0, try tools.record(record.pool) == record else { throw PoolFailure("OpenZFS – account") }
        let scan = try Catalog.scan()
        guard let row = scan.rows.first(where: { $0.record == record }), !row.mismatch,
              scan.pending[record.pool] == nil, !row.warning || row.activity?.state == "failed",
              row.missing.isEmpty, row.devices.count == record.members.count, row.activity?.active != true else {
            throw PoolFailure(word("Laufwerke prüfen", "Check drives", "Vérifier les disques", "Revisar discos"))
        }
        let jobs = try jobs(menu: executable, user: user, home: home)
        let fm = FileManager.default
        try fm.createDirectory(at: Self.agentDirectory, withIntermediateDirectories: true)
        var st = stat()
        guard Self.agentDirectory.resolvingSymlinksInPath().path == Self.agentDirectory.path,
              lstat(Self.agentDirectory.path, &st) == 0, st.st_uid == getuid(),
              (st.st_mode & S_IFMT) == S_IFDIR, st.st_mode & 0o022 == 0 else {
            throw PoolFailure("LaunchAgents")
        }
        if !installed {
            guard !fm.fileExists(atPath: Self.listener), !fm.fileExists(atPath: Self.startup),
                  !fm.fileExists(atPath: Self.root) else {
                throw PoolFailure(word("Deaktiviere zuerst den vorhandenen Autostart.",
                                       "Disable the existing startup configuration first.",
                                       "Désactivez d’abord le démarrage existant.",
                                       "Desactiva primero el inicio automático existente."))
            }
            try Self.authorize(systemInstall(contents: tools.host.appendingPathComponent("Contents"), jobs: jobs,
                                             team: team, identifier: String(identifier.dropLast(5))))
        }
        guard installed else { throw PoolFailure("OpenZFS – approval changed") }
        // A running menu must not be booted out. The menu agent starts next login.
        try jobs.menu.write(to: Self.menuAgent, options: .atomic)
        try jobs.login.write(to: Self.loginAgent, options: .atomic)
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
        try Self.authorize("""
            set -eu
            /bin/launchctl bootout system/\(Self.label).start 2>/dev/null || true
            /bin/launchctl bootout system/\(Self.label) 2>/dev/null || true
            /bin/rm -f \(Self.startup) \(Self.listener)
            /bin/rm -rf \(Self.root)
            """)
        let backgroundCleanup = Result { try stopBackground() }
        _ = try? capture(Self.launchctl, ["bootout", Self.domain + "/" + Self.label + ".login"])
        for url in [Self.loginAgent, Self.menuAgent] where unlink(url.path) != 0 && errno != ENOENT {
            throw PoolFailure("LaunchAgents")
        }
        try backgroundCleanup.get()
    }
}
