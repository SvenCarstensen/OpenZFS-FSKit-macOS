// SPDX-License-Identifier: CDDL-1.0
import CryptoKit
import Darwin
import Foundation
import OSLog
import Synchronization

// The app group has one service socket per user. Only one pool can own it.
// The listener is started on demand. The boot job and Aqua fallback both
// run without privileges and share the same lock as interactive operations.
struct BootPlan: Sendable {
    static let label = "org.openzfsonosx.fskit.boot"
    static let root = "/Library/PrivilegedHelperTools/" + label
    static let broker = URL(fileURLWithPath: root + "/Helpers/zfs-fskit-pool.app/Contents/MacOS/zfs-fskit-disks")
    static let listener = "/Library/LaunchDaemons/" + label + ".plist"
    static let startup = "/Library/LaunchDaemons/" + label + ".start.plist"
    static let agentDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents")
    static let loginAgent = agentDirectory.appendingPathComponent(label + ".login.plist")
    static let menuAgent = agentDirectory.appendingPathComponent(label + ".menu.plist")
    static let launchctl = URL(fileURLWithPath: "/bin/launchctl")
    static var domain: String { "gui/\(getuid())" }
    static let menuExecutable = "/Applications/ZFSFSKit.app/Contents/Helpers/OpenZFSMenu.app/Contents/MacOS/OpenZFSMenu"
    private static let backgroundLog = Logger(subsystem: label, category: "background-launcher")
    let record: PoolRecord
    let early: Bool
    private let managed: Bool

    init(_ record: PoolRecord, early: Bool = false, managed: Bool = AccessPlan.enrolled) {
        self.record = record
        self.early = early
        self.managed = managed
    }

    var listenerArguments: [String] {
        [Self.broker.path, "--boot-listener", String(getuid()), record.pool, record.guid] + record.slots
    }

    var clientBroker: URL { managed ? AccessPlan.broker : Self.broker }

    func command(_ action: String) -> [String] {
        if managed {
            switch action {
            case "status": return ["--access", "status", record.pool] + record.slots + [record.guid]
            case "serve": return ["--access", "serve-checked", record.pool] + record.slots + [record.guid]
            default: return []
            }
        }
        return ["--boot", action, record.pool, record.guid] + record.slots
    }

    static func approvedArguments() -> [String]? {
        struct Job: Decodable { let Label: String; let ProgramArguments: [String] }
        let fd = open(listener, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == 0, st.st_mode & 0o022 == 0,
              st.st_mode & S_IFMT == S_IFREG, st.st_size > 0, st.st_size <= 16384,
              let data = try? file.read(upToCount: 16385), data.count == st.st_size,
              let job = try? PropertyListDecoder().decode(Job.self, from: data),
              job.Label == label, job.ProgramArguments.count == 9,
              job.ProgramArguments[0] == broker.path,
              job.ProgramArguments[1] == "--boot-listener" else { return nil }
        return job.ProgramArguments
    }

    var installed: Bool {
        if managed { return AccessPlan.enrolled && (try? Self.readSelection()) == record }
        return Self.approvedArguments() == listenerArguments
    }

    private static let selectionName = ".startup-selection.json"

    private static func selectionDirectory(_ directory: URL) throws -> Int32 {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw PoolFailure("OpenZFS – startup directory") }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == getuid(), st.st_mode & 0o077 == 0 else {
            close(fd)
            throw PoolFailure("OpenZFS – startup directory")
        }
        return fd
    }

    static func readSelection(in directory: URL = Catalog.activityDir) throws -> PoolRecord? {
        let dir = try selectionDirectory(directory)
        defer { close(dir) }
        let fd = openat(dir, selectionName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw PoolFailure(selectionName) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == getuid(), st.st_nlink == 1,
              st.st_mode & S_IFMT == S_IFREG, st.st_mode & 0o077 == 0,
              st.st_size > 0, st.st_size <= 16384,
              let data = try file.read(upToCount: 16385), data.count == st.st_size else {
            throw PoolFailure(selectionName)
        }
        let record = try JSONDecoder().decode(PoolRecord.self, from: data)
        return try record.checked(record.pool)
    }

    // The setup lock serializes changes. Publish an entire selection or none.
    static func writeSelection(_ record: PoolRecord, in directory: URL = Catalog.activityDir) throws {
        let data = try JSONEncoder().encode(record.checked(record.pool))
        let dir = try selectionDirectory(directory)
        defer { close(dir) }
        let temp = ".auto-start-" + UUID().uuidString
        let fd = openat(dir, temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw PoolFailure(selectionName) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { _ = unlinkat(dir, temp, 0) }
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        guard renameat(dir, temp, dir, selectionName) == 0, fsync(dir) == 0 else {
            throw PoolFailure(selectionName)
        }
    }

    static func removeSelection(in directory: URL = Catalog.activityDir) throws {
        let dir = try selectionDirectory(directory)
        defer { close(dir) }
        let result = unlinkat(dir, selectionName, 0)
        if result != 0 && errno == ENOENT { return }
        guard result == 0, fsync(dir) == 0 else { throw PoolFailure(selectionName) }
    }

    struct Retry {
        private var next: TimeInterval = 0.1

        mutating func delay(remaining: TimeInterval) -> TimeInterval {
            let delay = max(0, min(next, remaining))
            next = min(next * 2, 1)
            return delay
        }
    }

    struct BackgroundJob {
        let label: String
        let domain: String
        let plist: URL
        let arguments: [String]
        let data: Data

        var target: String { domain + "/" + label }
        var bootstrapArguments: [String] { ["bootstrap", domain, plist.path] }
        var kickstartArguments: [String] { ["kickstart", target] }
        var bootoutArguments: [String] { ["bootout", target] }

        func matchesLoadedJob(_ output: Data) -> Bool {
            // launchctl print has a display format. Refuse an unfamiliar
            // result before sending a command to an existing service.
            guard let program = arguments.first,
                  let report = String(data: output, encoding: .utf8) else { return false }
            let lines = report.split(separator: "\n")
            guard lines.first == "\(target) = {",
                  lines.contains("\tpath = \(plist.path)"),
                  lines.contains("\ttype = LaunchAgent"),
                  lines.contains("\tprogram = \(program)"),
                  let start = lines.firstIndex(of: "\targuments = {"),
                  let end = lines[(start + 1)...].firstIndex(of: "\t}") else { return false }
            return lines[(start + 1)..<end].map(String.init) == arguments.map { "\t\t" + $0 }
        }
    }

    func backgroundJob(menu: URL, home: String, directory: URL = Catalog.activityDir) throws -> BackgroundJob {
        guard getuid() > 0, geteuid() == getuid(), (try? record.checked(record.pool)) != nil,
              menu.isFileURL, menu.path == home + Self.menuExecutable,
              !menu.path.contains(where: \.isNewline) else { throw PoolFailure("OpenZFS – background job") }
        let digest = SHA256.hash(data: Data(listenerArguments.joined(separator: "\0").utf8))
            .map { String(format: "%02x", $0) }.joined()
        let label = Self.label + ".background." + digest
        let arguments = [menu.path, "--boot-mount", "background", record.pool]
        let properties: [String: Any] = [
            "Label": label, "ProgramArguments": arguments, "LimitLoadToSessionType": "Background",
            "RunAtLoad": true, "Umask": 0o077, "ExitTimeOut": 60
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: properties, format: .xml, options: 0)
        return BackgroundJob(label: label, domain: "user/\(getuid())",
                             plist: directory.appendingPathComponent(label + ".plist"), arguments: arguments, data: data)
    }

    private func localBackgroundJob() throws -> BackgroundJob {
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
        guard let menu = Bundle.main.executableURL, menu.path == menu.resolvingSymlinksInPath().path,
              FileManager.default.isExecutableFile(atPath: menu.path) else {
            throw PoolFailure("OpenZFS – background executable")
        }
        return try backgroundJob(menu: menu, home: home)
    }

    private static func backgroundControl(_ arguments: [String], readOutput: Bool = false) -> Data? {
        guard getuid() > 0, geteuid() == getuid() else { return nil }
        let process = Process()
        let pipe = readOutput ? Pipe() : nil
        process.executableURL = launchctl
        process.arguments = arguments
        process.standardOutput = pipe.map { $0 as Any } ?? FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let output = pipe?.fileHandleForReading.readDataToEndOfFile() ?? Data()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { return nil }
        return output
    }

    private func startBackground() throws {
        let job = try localBackgroundJob()
        let log = Self.backgroundLog
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        var retry = Retry()
        var triedDomainBootstrap = false
        log.notice("Starting the FSKit worker in the background user domain")
        repeat {
            guard installed else { throw PoolFailure("OpenZFS – approval changed") }
            if let setup = try? lockSetup() {
                defer { close(setup) }
                guard installed else { throw PoolFailure("OpenZFS – approval changed") }
                defer { _ = unlink(job.plist.path) }
                if let loaded = Self.backgroundControl(["print", job.target], readOutput: true) {
                    guard job.matchesLoadedJob(loaded) else {
                        log.error("The loaded background job differs from the expected job")
                        throw PoolFailure("OpenZFS – background job conflict")
                    }
                    if Self.backgroundControl(job.kickstartArguments) != nil {
                        log.notice("Requested the existing background worker")
                        return
                    }
                } else {
                    do { try job.data.write(to: job.plist, options: .atomic) }
                    catch { throw PoolFailure("OpenZFS – background job file") }
                    if Self.backgroundControl(job.bootstrapArguments) != nil {
                        log.notice("Registered the background worker")
                        return
                    }
                }
            }
            if !triedDomainBootstrap, Self.backgroundControl(["print", job.domain]) == nil {
                // Ask launchd for just our own user domain without elevating.
                triedDomainBootstrap = true
                _ = Self.backgroundControl(["bootstrap", job.domain])
                continue
            }
            let delay = retry.delay(remaining: deadline - ProcessInfo.processInfo.systemUptime)
            guard delay > 0 else { break }
            Thread.sleep(forTimeInterval: delay)
        } while ProcessInfo.processInfo.systemUptime < deadline
        log.error("The background user domain or worker did not become available")
        throw PoolFailure("OpenZFS – background startup unavailable")
    }

    func stopBackground() throws {
        let job = try localBackgroundJob()
        if unlink(job.plist.path) != 0 && errno != ENOENT {
            throw PoolFailure("OpenZFS – background job file")
        }
        guard let loaded = Self.backgroundControl(["print", job.target], readOutput: true),
              job.matchesLoadedJob(loaded) else { return }
        guard Self.backgroundControl(job.bootoutArguments) != nil ||
              Self.backgroundControl(["print", job.target], readOutput: true) == nil else {
            throw PoolFailure("OpenZFS – background job removal")
        }
    }

    private var marker: URL {
        Catalog.activityDir.appendingPathComponent(record.pool + ".connected")
    }

    func openPoolLock() throws -> Int32 {
        let lock = Catalog.activityDir.appendingPathComponent(record.pool + ".lock")
        let fd = open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw PoolFailure("OpenZFS – lock") }
        return fd
    }

    static func lockIfAvailable(_ fd: Int32) throws -> Bool {
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return true }
        guard errno == EWOULDBLOCK else { throw PoolFailure("OpenZFS – lock") }
        return false
    }

    private func sessionID() throws -> String {
        try record.guid + "/" + MountReceipt.bootID().uuidString
    }

    static func importReserved(at marker: URL, session: String) throws -> Bool {
        var metadata = stat()
        if lstat(marker.path, &metadata) != 0 {
            if errno == ENOENT { return false }
            throw PoolFailure("OpenZFS – session")
        }
        guard let stored = try? Catalog.read(marker, as: String.self) else {
            throw PoolFailure("OpenZFS – session")
        }
        let fields = stored.split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count == 2, let guid = UInt64(fields[0]), guid > 0, String(guid) == fields[0],
              let uuid = UUID(uuidString: String(fields[1])), uuid.uuidString == fields[1] else {
            throw PoolFailure("OpenZFS – session")
        }
        return stored == session
    }

    // Called with the pool locked, immediately before starting the importer.
    func reserveImport() throws {
        let session = try sessionID()
        guard try !Self.importReserved(at: marker, session: session) else {
            throw PoolFailure("OpenZFS – session")
        }
        try JSONEncoder().encode(session).write(to: marker, options: .atomic)
    }

    // Only an explicit user action can re-arm the login worker in the same boot.
    func reconnect() throws {
        let recover = try {
            let fd = try openPoolLock()
            defer { close(fd) }
            guard try Self.lockIfAvailable(fd), installed else {
                throw PoolFailure("OpenZFS – configuration")
            }
            let mounts = try Mounted.all()
            if Catalog.interruptedMount(record, mounts: mounts) { return true }
            guard mounts.isEmpty else { throw PoolFailure("OpenZFS – configuration") }
            let activity = try? Catalog.read(Catalog.statusFile(record.pool), as: Activity.self)
            let requiresCheck = try Catalog.exportPending(record) ||
                (activity?.guid == record.guid && activity?.exportUnconfirmed == true)
            if !requiresCheck && unlink(marker.path) != 0 && errno != ENOENT {
                throw PoolFailure("OpenZFS – session")
            }
            return requiresCheck
        }()
        if recover {
            // The one-time worker uses a checked read-only import before
            // enabling writes. It retains the marker until clean export.
            if case .failed(let reason) = try ManualMount.start(record).waitForStartup() {
                throw PoolFailure(reason)
            }
            return
        }
        if managed {
            try AccessPlan.refreshStartupAgents(starting: true, expecting: record)
            return
        }
        let job = Self.domain + "/" + Self.label + ".login"
        if (try? capture(Self.launchctl, ["print", job])) == nil {
            _ = try capture(Self.launchctl, ["bootstrap", Self.domain, Self.loginAgent.path])
        } else {
            _ = try capture(Self.launchctl, ["kickstart", job])
        }
    }

    static func verifyMountedService(_ volume: Mounted, mounts: () throws -> [Mounted] = { try Mounted.all() },
                                     status: () throws -> Void, pause: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)) throws -> Mounted {
        func currentMount() throws -> Mounted {
            let current = try mounts()
            guard current.count == 1, let latest = current.first,
                  latest.identity.sameVolume(as: volume.identity) else { throw PoolFailure("Mount changed") }
            return latest
        }

        let delays: [TimeInterval] = [0.05, 0.1, 0.2, 0.4]
        for attempt in 0...delays.count {
            _ = try currentMount()
            do {
                try status()
            } catch {
                let retryable = [EBUSY, EAGAIN, EINTR].contains { code in
                    if let posix = error as? POSIXError { return posix.code.rawValue == code }
                    guard let process = error as? GUIProcessError, process.status == 1 else { return false }
                    return process.reason.split(whereSeparator: \.isNewline).contains {
                        $0.hasPrefix("live-status: ") && $0.hasSuffix(" (\(code))")
                    }
                }
                guard retryable, attempt < delays.count else { throw error }
                pause(delays[attempt])
                continue
            }
            return try currentMount()
        }
        throw PoolFailure("OpenZFS – live status")
    }

    func reconnectAndWait() throws -> Mounted {
        guard installed else { throw PoolFailure("OpenZFS – startup selection changed") }
        let requested = Date()
        let mounts = try Mounted.all()
        if let volume = mounts.first(where: { $0.pool == record.pool }),
           !Catalog.interruptedMount(record, mounts: mounts) {
            return try Self.verifyMountedService(volume) { _ = try Tools.installed.liveStatus(record) }
        }
        try reconnect()
        // The login worker can wait for external drives for up to 210 seconds.
        let deadline = ProcessInfo.processInfo.systemUptime + 220
        var retry = Retry()
        repeat {
            let current = try Mounted.all()
            if current.count == 1, let volume = current.first, volume.pool == record.pool,
               !Catalog.interruptedMount(record, mounts: current),
               (try? Tools.installed.liveStatus(record)) != nil, try Mounted.all() == current {
                return volume
            }
            if let event = try? Catalog.read(Catalog.statusFile(record.pool), as: Activity.self),
               event.guid == record.guid, event.timestamp >= requested,
               (event.operation == "mount" && event.state == "failed") ||
               (event.operation == "export" && ["done", "failed"].contains(event.state)) { break }
            let delay = retry.delay(remaining: deadline - ProcessInfo.processInfo.systemUptime)
            guard delay > 0 else { break }
            Thread.sleep(forTimeInterval: delay)
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw PoolFailure(word("Der Pool wurde nicht eingehängt. Prüfe FSKit und die registrierten Laufwerke.",
                               "Mount failed. Check FSKit and the registered drives.",
                               "Le montage a échoué. Vérifiez FSKit et les disques enregistrés.",
                               "No se pudo montar el pool. Comprueba FSKit y las unidades registradas."))
    }

    static func eligible(_ row: Row, record: PoolRecord, pending: Pending?, reconnecting: Bool = false) -> Bool {
        row.record == record && (row.mount == nil || (reconnecting && row.interruptedMount)) && pending == nil && !row.mismatch &&
            row.missing.isEmpty && row.suspect.isEmpty && row.activity?.active != true &&
            row.devices.count == record.members.count && Set(row.devices.values).count == record.members.count &&
            record.members.allSatisfy { row.devices[$0] != nil }
    }

    enum MountCheck: Equatable {
        case mounted, blocked, retry, ready
    }

    static func mountCheck(_ row: Row?, record: PoolRecord, pending: Pending?) -> MountCheck {
        if row?.interruptedMount == true { return .blocked }
        if row?.mount != nil { return .mounted }
        if pending != nil { return .blocked }
        guard let row else { return .retry }
        guard row.record == record, !row.mismatch, row.activity?.exportUnconfirmed != true else { return .blocked }
        return eligible(row, record: record, pending: pending) ? .ready : .retry
    }

    final class ModuleProbe: Sendable {
        private let result = Mutex<Bool?>(nil)
        private let finished = DispatchGroup()

        init(check: @escaping @Sendable () -> Bool) {
            finished.enter()
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let ready = check()
                result.withLock { $0 = ready }
                finished.leave()
            }
        }

        var ready: Bool? { result.withLock { $0 } }

        func wait(upTo delay: TimeInterval) {
            _ = finished.wait(timeout: .now() + delay)
        }

        // The caller holds the pool lock through status and any writable import.
        // If FSKit is still pending after the status check, give a nearly
        // complete query time to finish before yielding the lock to login.
        func ready<T>(after readOnlyStatus: () throws -> T, deadline: TimeInterval) rethrows -> T? {
            guard ready != false, ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            let status = try readOnlyStatus()
            if ready == nil {
                wait(upTo: max(0, min(0.08, deadline - ProcessInfo.processInfo.systemUptime)))
            }
            guard ready == true, ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            return status
        }
    }

    static func run(_ parameters: [String]) throws {
        guard getuid() > 0, geteuid() == getuid(), parameters.count == 2,
              ["early", "background", "login"].contains(parameters[0]),
              parameters[1] == "--selected" || nameOK(parameters[1]) else {
            throw PoolFailure("OpenZFS – startup arguments")
        }
        let started = ProcessInfo.processInfo.systemUptime
        let mode = parameters[0]
        let early = mode == "background"
        let tools = Tools.installed
        try tools.verify()
        try Catalog.prepare()
        let record: PoolRecord
        if parameters[1] == "--selected" {
            guard AccessPlan.enrolled else { throw PoolFailure("OpenZFS – management setup") }
            guard let selection = try readSelection() else { return }
            record = try tools.record(selection.pool)
            guard record == selection else { throw PoolFailure("OpenZFS – startup selection changed") }
        } else {
            record = try tools.record(parameters[1])
        }
        let name = record.pool
        let plan = BootPlan(record, early: early)
        guard plan.installed else { throw PoolFailure("OpenZFS – approval changed") }
        if plan.managed && !PoolServiceBuild.matches(host: tools.host, broker: plan.clientBroker) {
            throw PoolFailure(AccessPlan.unavailable)
        }
        if mode == "early" {
            // When rechecking startup on a live volume, compare visibility
            // without importing anything or delaying a cold start.
            if let mounts = try? Mounted.all(), mounts.contains(where: { $0.pool == name }) {
                let ready = moduleReady(tools)
                backgroundLog.notice("Live check in system domain: FSKit ready=\(ready, privacy: .public)")
            } else if try importReserved(at: plan.marker, session: plan.sessionID()) {
                return
            }
            try plan.startBackground()
            return
        }
        let boot = try plan.sessionID()
        let fd = try plan.openPoolLock()
        defer { close(fd) }
        let session = Session(tools: tools, record: record)
        let deadline = ProcessInfo.processInfo.systemUptime + (early ? 90 : 210)
        let log = Logger(subsystem: label, category: early ? "background" : "login")
        var retry = Retry()
        var probe: ModuleProbe?
        var scannedWhileWaiting = false
        var waitingForModule = false
        attempts: repeat {
            if let mounts = try? Mounted.all(), !mounts.isEmpty {
                if let volume = mounts.first(where: { $0.pool == name }), !Catalog.interruptedMount(record, mounts: mounts) {
                    if early {
                        let ready = moduleReady(tools)
                        log.notice("Live check in background domain: FSKit ready=\(ready, privacy: .public)")
                    } else {
                        tools.refreshFinder(volume)
                    }
                }
                return
            }
            if try importReserved(at: plan.marker, session: boot) {
                if early { return }
                // Aqua may have started while the background import is still
                // mounting. Watch for that volume so Finder can be refreshed.
                probe = nil
                scannedWhileWaiting = false
                if try lockIfAvailable(fd) {
                    let stillReserved: Bool
                    do {
                        defer { _ = flock(fd, LOCK_UN) }
                        stillReserved = try importReserved(at: plan.marker, session: boot)
                    }
                    if stillReserved {
                        if let volume = try Mounted.all().first(where: { $0.pool == name }) {
                            tools.refreshFinder(volume)
                        }
                        return
                    }
                    continue
                }
                let delay = retry.delay(remaining: deadline - ProcessInfo.processInfo.systemUptime)
                guard delay > 0 else { return }
                Thread.sleep(forTimeInterval: delay)
                continue
            }
            // Overlap the session query with inventory. The inventory is
            // always read after locking and discarded when the lock is released.
            let current = probe ?? ModuleProbe { moduleReady(tools) }
            probe = current
            var ready = current.ready
            if ready != false && (ready == true || !scannedWhileWaiting) {
                if try lockIfAvailable(fd) {
                    defer { _ = flock(fd, LOCK_UN) }
                    if try importReserved(at: plan.marker, session: boot) { continue }
                    if try Catalog.exportPending(record) {
                        log.error("Automatic mount blocked by an unconfirmed export")
                        return
                    }
                    let scan = try? Catalog.scan(startupFor: record)
                    scannedWhileWaiting = true
                    let row = scan?.rows.first(where: { $0.pool == name })
                    let pending = scan?.pending[name]
                    switch mountCheck(row, record: record, pending: pending) {
                    case .mounted:
                        return
                    case .blocked:
                        if row?.activity?.exportUnconfirmed == true {
                            log.error("Automatic mount blocked by an unconfirmed export")
                            return
                        }
                        waitingForModule = false
                        probe = nil
                        break attempts
                    case .retry:
                        ready = current.ready
                    case .ready:
                        guard plan.installed, try Mounted.all().isEmpty else { return }
                        do {
                            guard let startup = try current.ready(after: { try session.startupStatus(plan) }, deadline: deadline) else {
                                ready = current.ready
                                break
                            }
                            waitingForModule = false
                            let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                            log.notice("FSKit extension and read-only pool checks ready elapsed_ms=\(elapsed, privacy: .public)")
                            try session.note("mount", "running")
                            try session.connect(startup: startup)
                            return
                        } catch is Session.StartupMediaUnavailable {
                            log.notice("An approved drive became unavailable during the read-only status check")
                            ready = current.ready
                        } catch {
                            session.noteFailure(error)
                            throw error
                        }
                    }
                }
            }
            if let ready {
                if !ready && !waitingForModule { log.notice("Waiting for the installed FSKit extension") }
                waitingForModule = !ready
            }
            let delay = retry.delay(remaining: deadline - ProcessInfo.processInfo.systemUptime)
            guard delay > 0 else { break }
            if ready == nil {
                current.wait(upTo: delay)
            } else {
                probe = nil
                scannedWhileWaiting = false
                Thread.sleep(forTimeInterval: delay)
            }
        } while ProcessInfo.processInfo.systemUptime < deadline
        if try importReserved(at: plan.marker, session: boot) { return }
        if flock(fd, LOCK_EX | LOCK_NB) == 0, (try? Mounted.all().isEmpty) == true {
            if try importReserved(at: plan.marker, session: boot) { return }
            if plan.installed { try? session.note("mount", "failed") }
        }
        if waitingForModule || probe.map({ $0.ready != true }) == true {
            log.error("Startup timed out waiting for FSKit")
        } else {
            log.error("Startup stopped because the pool, drives or lock were unavailable")
        }
        throw PoolFailure("OpenZFS – startup unavailable")
    }
}

extension BootPlan {
    // "list" queries FSClient in the calling session and has a ten-second
    // timeout. Match both lines so another registered copy cannot satisfy
    // the preflight for the signed host that Tools.verify() just checked.
    static func moduleReady(_ listing: Data, identifier: String, extensionURL: URL) -> Bool {
        guard let text = String(data: listing, encoding: .utf8), extensionURL.isFileURL else { return false }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (entry, location) in zip(lines, lines.dropFirst())
            where entry.trimmingCharacters(in: .whitespaces) == "[ENABLED ] \(identifier)" {
            guard let url = URL(string: location.trimmingCharacters(in: .whitespaces)),
                  url.isFileURL, (url.host ?? "").isEmpty,
                  url.query == nil, url.fragment == nil else { continue }
            if url.path == extensionURL.path { return true }
        }
        return false
    }

    private static func moduleReady(_ tools: Tools) -> Bool {
        guard let id = Bundle.main.bundleIdentifier, id.hasSuffix(".menu"),
              let listing = try? capture(tools.activator, ["list"], qualityOfService: .userInitiated) else { return false }
        return moduleReady(listing, identifier: String(id.dropLast(5)) + ".fsext",
                           extensionURL: tools.host.appendingPathComponent("Contents/Extensions/ZFSFSKit.appex"))
    }
}
