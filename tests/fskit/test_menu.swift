// SPDX-License-Identifier: CDDL-1.0
import Darwin
import Foundation

private struct TestFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func require(_ condition: @autoclosure () throws -> Bool,
                     _ message: String) throws {
    guard try condition() else { throw TestFailure(message: message) }
}

private let pool = "menu-test"
private let guid = "18446744073709551615"
private let size: Int64 = 128 * 1024 * 1024
private let members = (1...4).map { "A0000000-0000-4000-8000-00000000000\($0)" }

private func testRecord() throws -> PoolRecord {
    let record = PoolRecord(pool: pool, members: members, sizes: Array(repeating: size, count: 4), guid: guid)
    let decoded = try JSONDecoder().decode(PoolRecord.self, from: JSONEncoder().encode(record))
    try require(try decoded.checked(pool) == record, "valid pool record should round-trip")
    try require((try? record.checked("other")) == nil, "record belongs to a different pool")

    let sizes = record.sizes
    let invalid = [
        PoolRecord(pool: "raidz", members: members, sizes: sizes, guid: guid),
        PoolRecord(pool: "pool/child", members: members, sizes: sizes, guid: guid),
        PoolRecord(pool: "pool\n", members: members, sizes: sizes, guid: guid),
        PoolRecord(pool: String(repeating: "a", count: 64), members: members, sizes: sizes, guid: guid),
        PoolRecord(pool: pool, members: Array(members.dropLast()), sizes: sizes, guid: guid),
        PoolRecord(pool: pool, members: members + [members[0]], sizes: sizes, guid: guid),
        PoolRecord(pool: pool, members: [members[0], members[0], members[2], members[3]], sizes: sizes, guid: guid),
        PoolRecord(pool: pool, members: ["bad UUID"] + members.dropFirst(), sizes: sizes, guid: guid),
        PoolRecord(pool: pool, members: [members[0].lowercased()] + members.dropFirst(), sizes: sizes, guid: guid),
        PoolRecord(pool: pool, members: members, sizes: Array(sizes.dropFirst()), guid: guid),
        PoolRecord(pool: pool, members: members, sizes: [67108864 - 4096] + sizes.dropFirst(), guid: guid),
        PoolRecord(pool: pool, members: members, sizes: [size - 1] + sizes.dropFirst(), guid: guid),
    ] + ["0", "-1", "+1", "01", " 1", "18446744073709551616"].map {
        PoolRecord(pool: pool, members: members, sizes: sizes, guid: $0)
    }
    for candidate in invalid {
        try require((try? candidate.checked(candidate.pool)) == nil,
                    "invalid registration accepted: \(candidate)")
    }
    return record
}

private func plist(_ object: [String: Any]) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
}

private func testInventory() throws {
    let ids = (1...13).map { String(format: "B0000000-0000-4000-8000-%012d", $0) }
    func partition(_ device: String, _ id: String, content: String = "ZFS",
                   bytes: Int64 = size, mount: String = "") -> [String: Any] {
        ["DeviceIdentifier": device, "DiskUUID": id, "Content": content, "Size": bytes, "MountPoint": mount]
    }
    func disk(_ device: String, _ parts: [[String: Any]], scheme: String = "GUID_partition_scheme") -> [String: Any] {
        ["DeviceIdentifier": device, "Content": scheme, "Partitions": parts]
    }
    let listing = try plist(["AllDisksAndPartitions": [
        disk("disk10", [
            ["DeviceIdentifier": "disk10s1", "Content": "EFI"],
            partition("disk10s2", ids[0].lowercased(), content: "apple_zfs"),
        ]),
        disk("disk11", [partition("disk11s1", ids[1])]),
        disk("disk12", [partition("disk12s1", ids[2])]),
        disk("disk13", [partition("disk13s1", ids[2].lowercased())]),
        disk("disk14", [partition("disk14s1", ids[3], mount: "/Volumes/test")]),
        disk("disk15", [partition("disk15s1", ids[4], content: "Apple_APFS")]),
        disk("disk16", [partition("disk16s1", ids[5])], scheme: "FDisk_partition_scheme"),
        disk("disk17", [partition("disk17s1", ids[6], bytes: size - 1)]),
        disk("disk18", [partition("disk28s1", ids[7])]),
        disk("disk19", [partition("disk19s1", ids[8])]),
        disk("disk20", [partition("disk20s1", ids[9]), partition("disk20s2", "bad UUID")]),
        disk("disk21", [partition("disk21s1", ids[10]), partition("disk21s1", ids[11])]),
        disk("disk22", [partition("disk22s1\n", ids[12])]),
    ]])
    let physical: [String: Any] = [
        "IORegistryEntryName": "TerraMas TDAS Media", "BusProtocol": "USB", "SolidState": true,
        "Internal": false, "VirtualOrPhysical": "Physical", "Writable": true,
    ]
    let verified = try plist(physical)
    let failing = try plist(physical.merging(["SMARTStatus": "FAILING"]) { _, rhs in rhs })
    let virtual = try plist(physical.merging(["VirtualOrPhysical": "Virtual"]) { _, rhs in rhs })

    var parents: [String] = []
    let inventory = try Inventory.read(listing, choose: true) { device in
        parents.append(device)
        if device == "disk11" { return failing }
        if device == "disk19" { return virtual }
        return verified
    }
    try require(inventory.choices == [Partition(uuid: ids[0], device: "disk10s2", parent: "disk10", size: size)],
                "replacement candidates must be compatible, unique, unmounted physical disks")
    try require(inventory.available(excluding: [ids[0]]).isEmpty, "exclude a registered member")
    try require(inventory.duplicates == [ids[2]], "duplicated UUIDs should be normalized and flagged")
    try require(inventory.failing == [ids[1]], "failing SMART should be recognized")
    try require(inventory.sizes[ids[3]] == size, "mounted partitions still count as present")
    try require(inventory.sizes[ids[4]] == 0, "an incompatible partition is present with invalid size")
    try require(inventory.sizes[ids[5]] == nil, "non-GPT partitions are ignored")
    try require(Set(parents) == ["disk10", "disk11", "disk12", "disk13", "disk19"],
                "device details should be requested only for eligible parents")

    parents.removeAll()
    let presence = try Inventory.read(listing, choose: false) { device in
        parents.append(device)
        return verified
    }
    try require(parents.isEmpty && presence.choices.isEmpty && presence.sizes == inventory.sizes,
                "presence scan should preserve member sizes without offering candidates")
    try require(presence.duplicates == [ids[2]], "presence scan should still flag duplicate UUIDs")

    let record = PoolRecord(pool: pool, members: [ids[0], ids[1], ids[2], ids[5]],
                            sizes: Array(repeating: size, count: 4), guid: guid)
    let checked = inventory.members(of: record)
    try require(checked.devices == [ids[0]: "disk10s2"] && checked.suspect == [ids[1], ids[2]] && checked.missing == [ids[5]],
                "show only unique, matching members and distinguish suspect and missing members")
    let recognized = presence.members(of: record)
    try require(recognized.devices == [ids[0]: "disk10s2", ids[1]: "disk11s1"] && recognized.suspect == [ids[2]],
                "presence-only scans can identify a partition without measuring SMART health")

    let invalid = PoolRecord(pool: pool, members: [ids[3], ids[4], ids[6], ids[7]],
                             sizes: [size, size, size, size], guid: guid)
    let assignments = presence.members(of: invalid)
    try require(assignments.devices == [ids[3]: "disk14s1"] && assignments.suspect == Set(invalid.members.dropFirst()) && assignments.missing.isEmpty,
                "mounted members remain recognized and malformed or incompatible partitions are suspect")

    let ambiguous = PoolRecord(pool: pool, members: [ids[0], ids[10], ids[11], ids[12]],
                               sizes: [size + 4096, size, size, size], guid: guid)
    let unmatched = presence.members(of: ambiguous)
    try require(unmatched.devices.isEmpty && unmatched.suspect == Set(ambiguous.members) && unmatched.missing.isEmpty,
                "duplicate or malformed BSD identifiers and changed member sizes cannot supply assignments")
    try require((try? Inventory.read(Data(), choose: false, details: { _ in verified })) == nil,
                "malformed inventory should fail to decode")
}

private func testVolumeUsage() throws {
    func usage(blockSize: UInt32 = 4096, blocks: UInt64, free: UInt64, available: UInt64) -> VolumeUsage? {
        var stats = statfs()
        stats.f_bsize = blockSize
        stats.f_blocks = blocks
        stats.f_bfree = free
        stats.f_bavail = available
        return VolumeUsage.from(stats)
    }

    let initial = usage(blocks: 100, free: 30, available: 20)
    try require(initial == VolumeUsage(used: 70 * 4096, available: 20 * 4096),
                "used space excludes all free blocks and available space excludes reserved blocks")
    try require(usage(blocks: 20, free: 20, available: 20) == VolumeUsage(used: 0, available: 20 * 4096),
                "an empty volume has usable capacity")
    try require(usage(blocks: 20, free: 0, available: 0) == VolumeUsage(used: 20 * 4096, available: 0),
                "a full volume still reports usage")
    try require(usage(blocks: 0, free: 0, available: 0) == nil &&
                usage(blockSize: 0, blocks: 1, free: 1, available: 1) == nil,
                "missing capacity fields are unavailable")
    try require(usage(blocks: 100, free: 101, available: 20) == nil &&
                usage(blocks: 100, free: 30, available: 31) == nil,
                "inconsistent block counts are unavailable")
    let beyondInt64 = UInt64(Int64.max) + 1
    try require(usage(blockSize: 1, blocks: beyondInt64, free: 0, available: 0) == nil &&
                usage(blockSize: 1, blocks: beyondInt64, free: beyondInt64, available: beyondInt64) == nil &&
                usage(blockSize: 2, blocks: beyondInt64 / 2, free: 0, available: 0) == nil &&
                usage(blockSize: 2, blocks: beyondInt64 / 2, free: beyondInt64 / 2, available: beyondInt64 / 2) == nil,
                "block counts and byte products must fit in Int64")

    let mount = Mounted(pool: pool, path: "/Volumes/menu-test", id: [42, 64], readOnly: false, usage: initial)
    let updated = Mounted(pool: pool, path: mount.path, id: mount.id, readOnly: false,
                          usage: usage(blocks: 100, free: 29, available: 19))
    let noCapacity = Mounted(pool: pool, path: mount.path, id: mount.id, readOnly: false)
    try require(mount.usage != updated.usage && mount == updated && mount == noCapacity,
                "changing or missing capacity does not change mount identity")
    let changed = [
        Mounted(pool: "other", path: mount.path, id: mount.id, readOnly: false, usage: initial),
        Mounted(pool: pool, path: "/Volumes/other", id: mount.id, readOnly: false, usage: initial),
        Mounted(pool: pool, path: mount.path, id: [42, 65], readOnly: false, usage: initial),
        Mounted(pool: pool, path: mount.path, id: mount.id, readOnly: true, usage: initial),
    ]
    try require(!changed.contains(mount), "pool, path, filesystem ID and read-only state still identify the mount")
}

private func testRows(_ record: PoolRecord) throws {
    let mount = Mounted(pool: pool, path: "/Volumes/menu-test", id: [42, 64], readOnly: false)
    let readonly = Mounted(pool: pool, path: mount.path, id: mount.id, readOnly: true)
    let time = Date(timeIntervalSince1970: 0)
    func activity(_ state: String, operation: String = "mount") -> Activity {
        Activity(guid: guid, operation: operation, pid: 1, timestamp: time, state: state)
    }
    func row(_ mount: Mounted? = nil, missing: [String] = [], mismatch: Bool = false,
             record: PoolRecord?, activity: Activity? = nil, unregistered: Bool = false) -> Row {
        Row(pool: pool, record: record, mount: mount, missing: missing, mismatch: mismatch,
            activity: activity, unregistered: unregistered)
    }

    let offline = row(missing: members, record: record)
    try require(offline.devices.isEmpty && offline.suspect.isEmpty, "rows without member assignments use empty defaults")
    try require(!offline.warning && offline.status == word("Getrennt", "Disconnected", "Déconnecté", "Desconectado"),
                "disconnected pool should not be reported as degraded")
    let degraded = row(missing: [members[0]], record: record)
    try require(degraded.warning && degraded.status == word("1 von 4 fehlen", "1 of 4 missing", "1 sur 4 absents", "Faltan 1 de 4"),
                "one missing member is a degraded pool")
    let activeRebuild = Activity(guid: guid, operation: "replace", pid: getpid(), timestamp: time, state: "running")
    let rebuilding = row(missing: [members[0]], record: record, activity: activeRebuild)
    try require(rebuilding.status == word("SSD wird wiederaufgebaut", "Rebuilding SSD",
                                          "Reconstruction du SSD", "Reconstruyendo SSD"),
                "an active rebuild takes precedence over the missing-member label")
    try require(rebuilding.warning, "a missing member still warns during a rebuild")
    try require(row(mount, missing: members, record: record).warning,
                "a mounted pool cannot be classified as disconnected")
    try require(row(record: nil).warning, "an invalid registration requires attention")
    try require(!row(mount, record: nil, unregistered: true).warning,
                "an unregistered mount is not a malformed registration")
    try require(row(mismatch: true, record: record).warning,
                "a disk identity or size mismatch requires attention")
    try require(!row(record: record).warning, "an unmounted pool with its four members is ready")
    try require(row(readonly, record: record).status == word("Nur Lesen", "Read only", "Lecture seule", "Solo lectura"),
                "a read-only mount should be identified")
    try require(row(mount, record: record, activity: activity("ONLINE", operation: "scrub")).status == "ONLINE",
                "verified online status should be shown for the mounted pool")
    try require(row(mount, record: record, activity: activity("ONLINE")).warning,
                "mount health from an invalid service PID is stale")
    for state in ["ALERT", "failed", "running"] {
        try require(row(record: record, activity: activity(state)).warning,
                    "\(state) requires attention when no operation owns the status")
    }
    try require(row(mount, record: record, activity: activity("UNKNOWN")).warning,
                "unknown health for a mounted pool requires attention")
    try require(!row(record: record, activity: activity("UNKNOWN")).warning,
                "unknown health for an unmounted pool should not warn")

    let note = try JSONDecoder().decode(Activity.self, from: JSONEncoder().encode(activity("running")))
    try require(note.guid == guid && note.operation == "mount" && note.timestamp == time && !note.active,
                "an invalid process identifier cannot mark an activity as running")
    let foreign = """
        FSKIT_HEALTH other \(guid) ALERT
        FSKIT_HEALTH \(pool) 91 ALERT
        FSKIT_HEALTH \(pool)-different \(guid) ALERT
        debug FSKIT_HEALTH \(pool) \(guid) ALERT
        """
    try require(Activity.parseHealth(foreign, record: record) == nil,
                "another GUID or pool name must never supply health")
    let matching = "FSKIT_HEALTH \(pool) \(guid) UNKNOWN\nFSKIT_HEALTH \(pool) \(guid) ONLINE\n"
    try require(Activity.parseHealth(matching + foreign, record: record) == "ONLINE",
                "read the latest health correctly attributed to the pool")
}

private func testHostAction() throws {
    let cases: [(mounted: Bool?, busy: Bool, stopped: HostAction)] = [
        (false, false, .launch),
        (false, true, .overview),
        (true, false, .overview),
        (true, true, .overview),
        (nil, false, .overview),
        (nil, true, .overview),
    ]
    for (mounted, busy, stopped) in cases {
        let state = "mounted=\(String(describing: mounted)), busy=\(busy)"
        try require(HostAction.choose(running: true, mounted: mounted, busy: busy) == .activate,
                    "activate an already running host (\(state))")
        try require(HostAction.choose(running: false, mounted: mounted, busy: busy) == stopped,
                    "choose \(stopped) when the host is stopped (\(state))")
    }
}

private func testBootJobs(_ record: PoolRecord) throws {
    let label = "org.openzfsonosx.fskit.boot"
    let broker = "/Library/PrivilegedHelperTools/\(label)/Helpers/zfs-fskit-pool.app/Contents/MacOS/zfs-fskit-disks"
    let suffix = "/Applications/ZFSFSKit.app/Contents/Helpers/OpenZFSMenu.app/Contents/MacOS/OpenZFSMenu"
    let home = "/Users/Synthetic O'Reilly"
    let menu = URL(fileURLWithPath: home + suffix)
    let user = "menu_test-01"
    let ordered = [members[2], members[0], members[3], members[1]]
    let approved = PoolRecord(pool: record.pool, members: ordered, sizes: record.sizes, guid: record.guid)
    let plan = BootPlan(approved)
    let listenerArguments = [broker, "--boot-listener", String(getuid()), pool, guid] + ordered
    try require(plan.listenerArguments == listenerArguments,
                "pin listener to the installed broker, real user, pool, GUID and ordered member UUIDs")
    for action in ["status", "serve"] {
        try require(plan.command(action) == ["--boot", action, pool, guid] + ordered,
                    "pin the \(action) client to the same pool identity as the listener")
    }

    guard getuid() > 0, geteuid() == getuid() else {
        try require((try? plan.jobs(menu: menu, user: user, home: home)) == nil,
                    "reject launchd job generation as root or with an effective UID change")
        return
    }
    let jobs = try plan.jobs(menu: menu, user: user, home: home)
    let aqua: [String: Any] = ["LimitLoadToSessionType": "Aqua", "RunAtLoad": true]
    let environment = ["HOME": home, "USER": user, "LOGNAME": user]
    let expectedJobs: [(String, Data, [String], [String: Any])] = [
        ("", jobs.listener, listenerArguments, ["MachServices": [label: true]]),
        (".start", jobs.startup, [menu.path, "--boot-mount", "early", pool],
         ["UserName": user, "RunAtLoad": true, "EnvironmentVariables": environment]),
        (".login", jobs.login, [menu.path, "--boot-mount", "login", pool], aqua),
        (".menu", jobs.menu, [menu.path, "--login-menu"], aqua),
    ]
    for (suffix, data, arguments, properties) in expectedJobs {
        let object = try PropertyListSerialization.propertyList(from: data, format: nil)
        var expected = properties
        expected["Label"] = label + suffix
        expected["ProgramArguments"] = arguments
        expected["Umask"] = 0o077
        expected["ExitTimeOut"] = 90
        try require((object as? NSDictionary)?.isEqual(to: expected) == true,
                    "job \(label + suffix) must have only its assigned privileges, arguments and launch conditions")
    }

    for invalidUser in ["root", "", "-test", "two words", "user\n", "user/admin"] {
        try require((try? plan.jobs(menu: menu, user: invalidUser, home: home)) == nil,
                    "reject an invalid or privileged worker account")
    }
    for invalidPath in ["/Applications/ZFSFSKit.app", home + suffix + ".other", "/tmp" + suffix] {
        try require((try? plan.jobs(menu: URL(fileURLWithPath: invalidPath), user: user, home: home)) == nil,
                    "reject an executable outside the pinned user installation")
    }
    let invalidRecords = [
        PoolRecord(pool: pool, members: [ordered[0]] + Array(ordered.dropLast()), sizes: record.sizes, guid: guid),
        PoolRecord(pool: pool, members: ordered, sizes: record.sizes, guid: "0"),
        PoolRecord(pool: "other/child", members: ordered, sizes: record.sizes, guid: guid),
    ]
    for invalid in invalidRecords {
        try require((try? BootPlan(invalid).jobs(menu: menu, user: user, home: home)) == nil,
                    "reject a malformed registration when generating startup jobs")
    }
}

private func testBootEligibility(_ record: PoolRecord) throws {
    let devices = Dictionary(uniqueKeysWithValues: members.enumerated().map { ($0.element, "disk\($0.offset + 10)s1") })
    let different = PoolRecord(pool: pool, members: members, sizes: record.sizes, guid: "91")
    let replacement = PoolRecord(pool: pool, members: Array(members.dropLast()) + ["B0000000-0000-4000-8000-000000000001"],
                                 sizes: record.sizes, guid: guid)
    let mounted = Mounted(pool: pool, path: "/Volumes/menu-test", id: [42, 64], readOnly: false)
    let pending = Pending(original: record, target: replacement, slot: 3)
    func activity(_ state: String, pid: pid_t) -> Activity {
        Activity(guid: guid, operation: "mount", pid: pid, timestamp: Date(timeIntervalSince1970: 0), state: state)
    }
    func row(registered: PoolRecord? = nil, mount: Mounted? = nil, missing: [String] = [],
             suspect: Set<String> = [], mismatch: Bool = false, activity: Activity? = nil,
             assignments: [String: String]? = nil) -> Row {
        Row(pool: pool, record: registered ?? record, mount: mount, missing: missing,
            mismatch: mismatch, activity: activity, unregistered: false,
            devices: assignments ?? devices, suspect: suspect)
    }

    try require(BootPlan.eligible(row(), record: record, pending: nil),
                "a registered unmounted pool with four distinct assignments can start")
    try require(BootPlan.eligible(row(activity: activity("running", pid: 1)), record: record, pending: nil),
                "a stale running note does not hold the startup gate")
    try require(BootPlan.eligible(row(activity: activity("failed", pid: getpid())), record: record, pending: nil),
                "a prior failure note permits a new boot to evaluate the pool")
    try require(!BootPlan.eligible(row(), record: record, pending: pending),
                "an unfinished replacement blocks startup")

    var duplicatedDevice = devices
    duplicatedDevice[members[1]] = devices[members[0]]
    var wrongMember = devices
    let replacedDevice = wrongMember.removeValue(forKey: members[3])
    wrongMember[replacement.members[3]] = replacedDevice
    let ineligible: [(String, Row)] = [
        ("mounted pool", row(mount: mounted)),
        ("replacement mounted at the same path", row(mount: Mounted(pool: pool, path: mounted.path, id: [42, 65], readOnly: false))),
        ("different GUID", row(registered: different)),
        ("changed member with the same GUID", row(registered: replacement)),
        ("unregistered pool", Row(pool: pool, record: nil, mount: nil, missing: [], mismatch: false,
                                  activity: nil, unregistered: true, devices: devices)),
        ("missing member", row(missing: [members[0]])),
        ("suspect member", row(suspect: [members[0]])),
        ("inventory mismatch", row(mismatch: true)),
        ("active operation", row(activity: activity("running", pid: getpid()))),
        ("missing assignment", row(assignments: devices.filter { $0.key != members[0] })),
        ("same device assigned twice", row(assignments: duplicatedDevice)),
        ("four distinct devices with a different member UUID", row(assignments: wrongMember)),
    ]
    for (description, candidate) in ineligible {
        try require(!BootPlan.eligible(candidate, record: record, pending: nil),
                    "boot must reject \(description)")
    }

    for arguments in [[], ["early"], ["early", pool, "extra"], ["other", pool], ["login", "bad/pool"]] {
        do {
            try BootPlan.run(arguments)
            throw TestFailure(message: "accepted invalid startup arguments")
        } catch let error as PoolFailure {
            try require(error.localizedDescription == "OpenZFS – startup arguments",
                        "invalid arguments must be rejected before attempting startup")
        }
    }
}

private func testBootMarkerFile() throws {
    let fm = FileManager.default
    guard let resolved = realpath(fm.temporaryDirectory.path, nil) else {
        throw TestFailure(message: "could not resolve the temporary directory")
    }
    defer { free(resolved) }
    let folder = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        .appendingPathComponent("fskit-menu-\(UUID().uuidString)")
    try fm.createDirectory(at: folder, withIntermediateDirectories: false,
                           attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: folder) }

    let marker = folder.appendingPathComponent(pool + ".connected")
    let session = guid + "/10000000-0000-4000-8000-000000000001"
    try require((try? Catalog.read(marker, as: String.self)) == nil, "missing boot marker is unavailable")
    try JSONEncoder().encode(session).write(to: marker)
    try require(chmod(marker.path, 0o600) == 0, "could not set private fixture permissions")
    try require(try Catalog.read(marker, as: String.self) == session, "read the session from a private boot marker")

    try require(chmod(marker.path, 0o644) == 0, "could not set public fixture permissions")
    try require((try? Catalog.read(marker, as: String.self)) == nil, "reject a public boot marker")
    try require(chmod(marker.path, 0o600) == 0, "could not restore private fixture permissions")
    let alias = folder.appendingPathComponent("alias")
    try fm.createSymbolicLink(at: alias, withDestinationURL: marker)
    try require((try? Catalog.read(alias, as: String.self)) == nil, "reject a symlink as the boot marker")
    try fm.removeItem(at: alias)
    try fm.createSymbolicLink(at: alias, withDestinationURL: folder)
    let linkedMarker = alias.appendingPathComponent(marker.lastPathComponent)
    try require((try? Catalog.read(linkedMarker, as: String.self)) == nil, "reject a symlink in the boot marker path")
    try fm.removeItem(at: alias)
    try fm.linkItem(at: marker, to: alias)
    try require((try? Catalog.read(marker, as: String.self)) == nil, "reject a boot marker with a second hard link")
    try fm.removeItem(at: alias)

    for content in [Data(), Data("{".utf8), Data(repeating: 32, count: 16385)] {
        try content.write(to: marker)
        try require(chmod(marker.path, 0o600) == 0, "could not set private fixture permissions")
        try require((try? Catalog.read(marker, as: String.self)) == nil,
                    "reject an empty, malformed or oversized boot marker")
    }
}

private func testRequests() throws {
    let ordered = [members[2], members[0], members[3], members[1]]
    let old = members[2]
    let replacement = "A0000000-0000-4000-8000-000000000005"
    let path = "/tmp/OpenZFS menu/O'Reilly & notes.json"
    let commands = [
        (["status", pool], ["zpool", "status", pool]),
        (["scrub", pool], ["zpool", "scrub", pool]),
        (["snapshot", pool, "daily-1"], ["zfs", "snapshot", "\(pool)@daily-1"]),
        (["create", pool] + ordered, ["zpool", "create", pool] + ordered + ["--confirm-create"]),
        (["destroy", pool, guid], ["zpool", "destroy", pool, "--confirm-destroy-pool", guid]),
        (["replace", pool, old, replacement], ["zpool", "replace", pool, old, replacement, "--confirm-replace"]),
        (["plan", pool, old, replacement], ["zpool", "replace", pool, old, replacement]),
        (["finalize", pool, old, replacement], ["zpool", "replace", pool, old, replacement, "--finalize"]),
        (["register-config", pool, path], ["register-config", path]),
    ]
    for (request, expected) in commands {
        try require(try Request.command(request) == expected, "wrong command for \(request)")
    }
    try Request.validate(["mount", pool])
    try require((try? Request.command(["mount", pool])) == nil, "mount uses its own request handler")

    let metacharacters = "; echo menu-test"
    var invalid = [
        [], ["status"], ["status", pool, "--verbose"], ["scrub", pool, "--stop"],
        ["mount", pool, "extra"], ["status" + metacharacters, pool], ["status", pool + metacharacters],
        ["snapshot", pool], ["snapshot", pool, "first", "second"], ["snapshot", pool, "one" + metacharacters],
        ["create", pool] + ordered.dropLast(), ["create", pool] + ordered + [replacement],
        ["create", pool, old, old, members[0], members[1]],
        ["create", pool, old + metacharacters, members[0], members[1], members[3]],
        ["create", pool] + ordered + ["--confirm-create"],
        ["destroy", pool], ["destroy", pool, "--confirm-destroy-pool", guid],
        ["register-config", pool], ["register-config", pool, "relative.json"],
        ["register-config", pool, "/tmp/first\nsecond"], ["register-config", pool, path, "extra"],
    ]
    invalid += ["bad-guid", "0", "-1", "+1", "01", "1.5", "18446744073709551616", "1" + metacharacters]
        .map { ["destroy", pool, $0] }
    for operation in ["replace", "plan", "finalize"] {
        invalid += [
            [operation, pool, old], [operation, pool, old, replacement, "--confirm-replace"],
            [operation, pool, old, old], [operation, pool, old + metacharacters, replacement],
            [operation, pool, old, replacement + metacharacters],
        ]
    }
    for request in invalid {
        try require((try? Request.validate(request)) == nil && (try? Request.command(request)) == nil,
                    "invalid menu request accepted: \(request)")
    }

    try require(Request.quote("") == "''", "an empty value remains a single shell argument")
    try require(Request.quote("a file.json") == "'a file.json'", "a space remains part of the argument")
    try require(Request.quote(path) == #"'/tmp/OpenZFS menu/O'\''Reilly & notes.json'"#,
                "an apostrophe and ampersand in a filename remain literal")
    try require(Request.quote("$HOME [archive] \\notes") == #"'$HOME [archive] \notes'"#,
                "a dollar sign, brackets and backslash remain literal")
}

private func testForeground() throws {
    let group = getpgrp()
    try require(tcgetpgrp(STDIN_FILENO) == group, "test requires a private foreground terminal")
    let result = try runForeground(CommandLine.arguments[0], ["--foreground-child"], capture: true)
    try require(tcgetpgrp(STDIN_FILENO) == group, "the caller should regain the terminal")
    try require(result.status == 0 && result.output == Data("foreground input verified\n".utf8),
                "the foreground child should read from the terminal and return captured output")
}

private func foregroundChild() throws {
    try require(tcgetpgrp(STDIN_FILENO) == getpgrp(), "child should own the terminal foreground group")
    FileHandle.standardError.write(Data("foreground child ready\n".utf8))
    try require(readLine() == "synthetic foreground input", "child should receive the test input")
    FileHandle.standardOutput.write(Data("foreground input verified\n".utf8))
}

@main
struct MenuTests {
    static func main() throws {
        switch Array(CommandLine.arguments.dropFirst()) {
        case ["--test-foreground"]: return try testForeground()
        case ["--foreground-child"]: return try foregroundChild()
        default: break
        }
        let record = try testRecord()
        try testInventory()
        try testVolumeUsage()
        try testRows(record)
        try testHostAction()
        try testBootJobs(record)
        try testBootEligibility(record)
        try testBootMarkerFile()
        try testRequests()
        print("FSKit menu state and request tests passed.")
    }
}
