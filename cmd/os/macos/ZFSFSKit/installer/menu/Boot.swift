// SPDX-License-Identifier: CDDL-1.0
import Darwin
import Foundation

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
    let record: PoolRecord
    let early: Bool

    init(_ record: PoolRecord, early: Bool = false) {
        self.record = record
        self.early = early
    }

    var listenerArguments: [String] {
        [Self.broker.path, "--boot-listener", String(getuid()), record.pool, record.guid] + record.slots
    }

    func command(_ action: String) -> [String] {
        ["--boot", action, record.pool, record.guid] + record.slots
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

    var installed: Bool { Self.approvedArguments() == listenerArguments }

    private var marker: URL {
        Catalog.activityDir.appendingPathComponent(record.pool + ".connected")
    }

    private func sessionID() throws -> String {
        var bytes = [CChar](repeating: 0, count: 64)
        var size = bytes.count
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0,
              size == 37, let uuid = UUID(uuidString: String(decoding: bytes.prefix(36).map(UInt8.init(bitPattern:)), as: UTF8.self))
        else { throw PoolFailure("kern.bootsessionuuid") }
        return record.guid + "/" + uuid.uuidString
    }

    func rememberMount() throws {
        try JSONEncoder().encode(sessionID()).write(to: marker, options: .atomic)
    }

    // Only an explicit user action can re-arm the login worker in the same boot.
    func reconnect() throws {
        guard installed, try Mounted.all().isEmpty else { throw PoolFailure("OpenZFS – configuration") }
        if unlink(marker.path) != 0 && errno != ENOENT { throw PoolFailure("OpenZFS – session") }
        let job = Self.domain + "/" + Self.label + ".login"
        if (try? capture(Self.launchctl, ["print", job])) == nil {
            _ = try capture(Self.launchctl, ["bootstrap", Self.domain, Self.loginAgent.path])
        } else {
            _ = try capture(Self.launchctl, ["kickstart", job])
        }
    }

    static func eligible(_ row: Row, record: PoolRecord, pending: Pending?) -> Bool {
        row.record == record && row.mount == nil && pending == nil && !row.mismatch &&
            row.missing.isEmpty && row.suspect.isEmpty && row.activity?.active != true &&
            row.devices.count == record.members.count && Set(row.devices.values).count == record.members.count &&
            record.members.allSatisfy { row.devices[$0] != nil }
    }

    static func run(_ parameters: [String]) throws {
        guard getuid() > 0, geteuid() == getuid(), parameters.count == 2,
              ["early", "login"].contains(parameters[0]), nameOK(parameters[1]) else {
            throw PoolFailure("OpenZFS – startup arguments")
        }
        let early = parameters[0] == "early"
        let name = parameters[1]
        let tools = Tools.installed
        try tools.verify()
        try Catalog.prepare()
        let record = try tools.record(name)
        let plan = BootPlan(record, early: early)
        guard plan.installed else { throw PoolFailure("OpenZFS – approval changed") }
        let boot = try plan.sessionID()
        let lock = Catalog.activityDir.appendingPathComponent(name + ".lock")
        let fd = open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw PoolFailure("OpenZFS – lock") }
        defer { close(fd) }
        let session = Session(tools: tools, record: record)
        let deadline = ProcessInfo.processInfo.systemUptime + (early ? 90 : 210)
        // Wait for USB enumeration and for the other worker to release the lock.
        // Never retry an import or a write after a health or identity error.
        repeat {
            if let mounts = try? Mounted.all(), !mounts.isEmpty {
                if let volume = mounts.first(where: { $0.pool == name }), !early {
                    tools.refreshFinder(volume)
                }
                return
            }
            if (try? Catalog.read(plan.marker, as: String.self)) == boot { return }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                defer { _ = flock(fd, LOCK_UN) }
                if (try? Catalog.read(plan.marker, as: String.self)) == boot { return }
                if let scan = try? Catalog.scan(), let row = scan.rows.first(where: { $0.pool == name }) {
                    if row.mount != nil { return }
                    if row.record != record || row.mismatch || scan.pending[name] != nil { break }
                    if eligible(row, record: record, pending: scan.pending[name]) {
                        guard plan.installed, try Mounted.all().isEmpty else { return }
                        try session.note("mount", "running")
                        do {
                            try session.connect(background: plan)
                            try session.note("mount", "done")
                            return
                        } catch {
                            try? session.note("mount", "failed")
                            throw error
                        }
                    }
                }
            } else if errno != EWOULDBLOCK {
                throw PoolFailure("OpenZFS – lock")
            }
            Thread.sleep(forTimeInterval: 2)
        } while ProcessInfo.processInfo.systemUptime < deadline
        if flock(fd, LOCK_EX | LOCK_NB) == 0, (try? Mounted.all().isEmpty) == true {
            try? session.note("mount", "failed")
        }
        throw PoolFailure("OpenZFS – startup unavailable")
    }
}
