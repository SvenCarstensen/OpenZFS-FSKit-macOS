// SPDX-License-Identifier: CDDL-1.0
import Darwin
import Foundation
import Synchronization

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
private let zeroMember = "00000000-0000-0000-0000-000000000000"
private let members = (1...4).map { "A0000000-0000-4000-8000-00000000000\($0)" }
private let layouts: [(layout: PoolLayout, argument: String, minimum: Int, usableUnits: [Int64])] = [
    (.mirror, "mirror", 2, [1, 1, 1]),
    (.raidz1, "raidz1", 2, [1, 2, 3]),
    (.raidz2, "raidz2", 3, [1, 2]),
    (.raidz3, "raidz3", 4, [1]),
]
private let creationDrives = (1...5).map { index in
    Partition(uuid: "C0000000-0000-4000-8000-00000000000\(index)",
              device: "disk\(index + 9)s1", parent: "disk\(index + 9)", size: size * Int64(index))
}

private func testRecord() throws -> PoolRecord {
    let record = PoolRecord(pool: pool, members: members, sizes: Array(repeating: size, count: 4), guid: guid)
    let decoded = try JSONDecoder().decode(PoolRecord.self, from: JSONEncoder().encode(record))
    try require(try decoded.checked(pool) == record, "valid pool record should round-trip")
    try require(decoded.layout == nil && decoded.kind == .raidz1 && decoded.slots == members,
                "legacy registrations keep their implicit four-member RAIDZ1 identity")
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
        PoolRecord(pool: pool, members: [zeroMember] + members.dropFirst(), sizes: sizes, guid: guid),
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
    var invalidLayout = try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as! [String: Any]
    invalidLayout["layout"] = NSNull()
    let malformed = try JSONSerialization.data(withJSONObject: invalidLayout)
    try require((try? JSONDecoder().decode(PoolRecord.self, from: malformed)) == nil,
                "only a missing layout key can identify a legacy registration")
    return record
}

private func testLayouts() throws {
    for (layout, argument, minimum, usableUnits) in layouts {
        try require(layout.minimum == minimum, "wrong minimum drive count for \(argument)")
        for count in 0...creationDrives.count {
            let options = Array(creationDrives.prefix(count).reversed())
            let catalog = Catalog(rows: [], pending: [:], options: options)
            let proposal = PoolProposal(name: pool, layout: layout, drives: options)
            let record = PoolRecord(pool: pool, members: options.map(\.uuid), sizes: options.map(\.size),
                                    guid: guid, layout: layout)
            let request = ["create", pool, argument] + record.members
            let supported = (minimum...4).contains(count)
            try require(layout.permits(count) == supported && proposal.matches(catalog) == supported,
                        "wrong \(argument) eligibility for \(count) drives")
            guard supported else {
                try require(layout.capacity(options) == nil && (try? record.checked(pool)) == nil &&
                            (try? Request.validate(request)) == nil && (try? Request.command(request)) == nil,
                            "reject \(count) drives for \(argument)")
                continue
            }
            let units = usableUnits[count - minimum]
            try require(layout.capacity(options) == size * units && layout.parity(count) == count - Int(units),
                        "estimate \(argument) capacity and protection for \(count) unequal drives")
            let data = try JSONEncoder().encode(record)
            let decoded = try JSONDecoder().decode(PoolRecord.self, from: data).checked(pool)
            try require(decoded == record && decoded.kind == layout, "preserve \(argument) in the registration")
            let arguments = ["zpool", "create", pool, argument] + record.members + ["--confirm-create"]
            try require(try Request.command(request) == arguments && Request.guiCommand(request) == ["--gui"] + arguments,
                        "pass explicit \(argument) and the ordered UUIDs to the verified CLI")
            let slots = record.members + Array(repeating: ".", count: 4 - count)
            let plan = BootPlan(record, managed: false)
            try require(plan.listenerArguments == [BootPlan.broker.path, "--boot-listener", String(getuid()), pool, guid] + slots,
                        "pad the startup listener's \(argument) member slots")
            for action in ["status", "serve"] {
                try require(plan.command(action) == ["--boot", action, pool, guid] + slots,
                            "pad the startup client's \(argument) member slots")
            }
            let devices = Dictionary(uniqueKeysWithValues: options.map { ($0.uuid, $0.device) })
            let ready = Row(pool: pool, record: record, mount: nil, missing: [], mismatch: false,
                            activity: nil, unregistered: false, devices: devices)
            let disconnected = Row(pool: pool, record: record, mount: nil, missing: record.members, mismatch: false,
                                   activity: nil, unregistered: false)
            let degraded = Row(pool: pool, record: record, mount: nil, missing: [record.members[0]], mismatch: false,
                               activity: nil, unregistered: false)
            try require(BootPlan.eligible(ready, record: record, pending: nil),
                        "start \(argument) with \(count) verified assignments")
            try require(!BootPlan.eligible(degraded, record: record, pending: nil) && degraded.warning &&
                        degraded.status == word("1 von \(count) fehlen", "1 of \(count) missing",
                                                "1 sur \(count) absents", "Faltan 1 de \(count)"),
                        "report failed members against the actual \(argument) member count")
            try require(!disconnected.warning && disconnected.status == word("Getrennt", "Disconnected", "Déconnecté", "Desconectado"),
                        "all members of an offline \(argument) pool are disconnected")
        }
    }

    let minimum: Int64 = 64 * 1024 * 1024
    let mirrorMembers = Array(members.prefix(2))
    let minimumMirror = PoolRecord(pool: pool, members: mirrorMembers, sizes: [minimum, minimum], guid: guid, layout: .mirror)
    try require(try minimumMirror.checked(pool) == minimumMirror, "accept the minimum size of both mirror members")
    for sizes in [[minimum - 4096, minimum], [minimum, minimum + 1], [minimum]] {
        let record = PoolRecord(pool: pool, members: mirrorMembers, sizes: sizes, guid: guid, layout: .mirror)
        try require((try? record.checked(pool)) == nil, "reject an invalid mirror registration size")
    }
    let enormous = creationDrives.prefix(3).map {
        Partition(uuid: $0.uuid, device: $0.device, parent: $0.parent, size: Int64.max)
    }
    try require(PoolLayout.raidz1.capacity(enormous) == nil, "reject an overflowing capacity estimate")
    try require(PoolLayout.mirror.capacity(enormous) == Int64.max, "a mirror uses only one drive's capacity")
}

private func testProposal() throws {
    let first = creationDrives[0], second = creationDrives[1]
    let selection = [first, second]
    let catalog = Catalog(rows: [], pending: [:], options: creationDrives)
    let proposal = PoolProposal(name: pool, layout: .mirror, drives: selection)
    try require(proposal.matches(catalog), "a mirror can use two independent prepared SSDs")
    for invalid in ["", "9pool", "bad/name", "raidz", "mirror", "pool\n", String(repeating: "a", count: 64)] {
        try require(!PoolProposal(name: invalid, layout: .mirror, drives: selection).matches(catalog),
                    "reject invalid creation name \(invalid.debugDescription)")
    }

    let sameParent = Partition(uuid: second.uuid, device: "disk10s2", parent: first.parent, size: second.size)
    let sameUUID = Partition(uuid: first.uuid, device: second.device, parent: second.parent, size: second.size)
    for duplicate in [first, sameParent, sameUUID] {
        let drives = [first, duplicate]
        let ambiguous = Catalog(rows: [], pending: [:], options: drives)
        try require(!PoolProposal(name: pool, layout: .mirror, drives: drives).matches(ambiguous),
                    "a partition UUID or physical SSD may be selected only once")
    }
    let changed = [
        Partition(uuid: first.uuid, device: "disk10s2", parent: first.parent, size: first.size),
        Partition(uuid: first.uuid, device: "disk40s1", parent: "disk40", size: first.size),
        Partition(uuid: first.uuid, device: first.device, parent: first.parent, size: first.size + 4096),
        Partition(uuid: creationDrives[2].uuid, device: first.device, parent: first.parent, size: first.size),
    ]
    for current in changed {
        try require(!proposal.matches(Catalog(rows: [], pending: [:], options: [current, second])),
                    "do not reuse a selection after its device, size or partition identity changes")
    }

    func row(_ name: String, record: PoolRecord? = nil, mismatch: Bool = false,
             unregistered: Bool = false) -> Row {
        Row(pool: name, record: record, mount: nil, missing: [], mismatch: mismatch,
            activity: nil, unregistered: unregistered)
    }
    let taken = PoolRecord(pool: "Existing", members: [first.uuid, members[1]], sizes: [size, size],
                           guid: guid, layout: .mirror)
    let free = PoolRecord(pool: taken.pool, members: Array(members.prefix(2)), sizes: taken.sizes,
                          guid: guid, layout: .mirror)
    let pending = Pending(original: free, target: taken, slot: 0)
    let ineligible: [(String, Catalog)] = [
        ("a detached drive", Catalog(rows: [], pending: [:], options: [second])),
        ("a registered member", Catalog(rows: [row(taken.pool, record: taken)], pending: [:], options: selection)),
        ("a reserved replacement", Catalog(rows: [row(free.pool, record: free)], pending: [free.pool: pending], options: selection)),
        ("a conflicting pool name", Catalog(rows: [row(pool.uppercased(), unregistered: true)], pending: [:], options: selection)),
        ("a mismatched registration", Catalog(rows: [row(free.pool, record: free, mismatch: true)], pending: [:], options: selection)),
        ("an unreadable registration", Catalog(rows: [row(free.pool)], pending: [:], options: selection)),
    ]
    for (reason, current) in ineligible {
        try require(!proposal.matches(current), "creation must be blocked by \(reason)")
    }
    let unrelated = [row(free.pool, record: free), row("Other", unregistered: true)]
    try require(proposal.matches(Catalog(rows: unrelated, pending: [:], options: selection)),
                "unrelated registrations without conflicting assignments permit creation")
}

@MainActor
private func testCreationSelection() throws {
    let first = creationDrives[0], second = creationDrives[1]
    let sameParent = Partition(uuid: members[0], device: "disk10s2", parent: first.parent, size: size)
    let sameUUID = Partition(uuid: first.uuid, device: "disk20s1", parent: "disk20", size: size)
    let options = Array((creationDrives + [sameParent, sameUUID]).reversed())
    let model = CreationModel(initial: Catalog(rows: [], pending: [:], options: options))
    model.name = pool
    try require(model.available == 6 && model.choices.first == first && !model.ready,
                "count physical SSDs and sort available disk paths")
    for drive in [first, sameParent, sameUUID] { model.toggle(drive) }
    try require(model.selected == [first] && !model.ready, "one SSD cannot create a pool or be selected twice")
    model.toggle(second)
    for (layout, _, minimum, _) in layouts {
        model.level = layout
        try require(model.ready == (minimum == 2), "layout changes recalculate eligibility for two SSDs")
    }
    for drive in Array(creationDrives.dropFirst(2)) { model.toggle(drive) }
    try require(model.selected == Array(creationDrives.prefix(4)) && model.ready,
                "exactly four selected SSDs support RAIDZ3")
    model.toggle(second)
    model.toggle(creationDrives[4])
    try require(model.selected == [first] + Array(creationDrives.dropFirst(2)) && model.ready,
                "deselect a drive and choose a different one while keeping selection order")
    model.name = "invalid/name"
    try require(!model.ready, "editing the pool name recomputes validation")

    for options in [[], [first]] {
        let limited = CreationModel(initial: Catalog(rows: [], pending: [:], options: options))
        limited.name = pool
        for drive in [first, second] { limited.toggle(drive) }
        try require(limited.available == options.count && limited.selected == options && !limited.ready,
                    "fewer than two available drives or choices outside the catalog cannot create a pool")
    }
}

@MainActor
private func awaitScan(_ model: CreationModel) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while model.working && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    try require(!model.working, "synthetic creation scan did not finish")
}

@MainActor
private func testCreationScan() async throws {
    let options = Array(creationDrives.prefix(2))
    let initial = Catalog(rows: [], pending: [:], options: options)
    func selectedModel(_ load: @escaping @Sendable () throws -> Catalog) -> CreationModel {
        let model = CreationModel(initial: initial, load: load)
        model.name = pool
        model.level = .mirror
        for drive in options { model.toggle(drive) }
        return model
    }

    var reviews = [PoolProposal]()
    let current = selectedModel { initial }
    current.proceed = { reviews.append($0) }
    current.scan(confirm: true)
    try require(current.working && !current.ready, "confirmation suspends another review while the catalog is being checked")
    current.toggle(options[0])
    try require(current.selected == options, "drive selection stays disabled while review is scanning")
    current.scan(confirm: true)
    try await awaitScan(current)
    try require(reviews == [current.proposal] && current.issue == nil,
                "one successful scan forwards exactly the original proposal")

    let edited = selectedModel { initial }
    edited.proceed = { reviews.append($0) }
    edited.scan(confirm: true)
    edited.name = "renamed-pool"
    try await awaitScan(edited)
    try require(reviews.count == 1 && edited.issue != nil && edited.ready && edited.selected == options,
                "a changed name requires review even when the new proposal remains eligible")
    edited.scan(confirm: true)
    try await awaitScan(edited)
    try require(reviews.count == 2 && reviews.last == edited.proposal && edited.issue == nil,
                "a second review accepts the newly confirmed name")

    let first = options[0]
    let moved = Partition(uuid: first.uuid, device: "disk30s1", parent: "disk30", size: first.size)
    let latest = Catalog(rows: [], pending: [:], options: [moved, options[1]])
    let changed = selectedModel { latest }
    changed.proceed = { reviews.append($0) }
    changed.scan(confirm: true)
    try await awaitScan(changed)
    try require(reviews.count == 2 && changed.issue != nil && !changed.ready &&
                changed.selected == [options[1]] && changed.choices.contains(moved),
                "a changed SSD path is offered as a fresh choice and never forwarded from an old review")
    changed.toggle(moved)
    changed.scan()
    try await awaitScan(changed)
    try require(reviews.count == 2 && changed.issue == nil && changed.ready,
                "refresh clears the prior issue without confirming the new selection")

    let scanCount = Mutex(0)
    let interrupted = selectedModel {
        scanCount.withLock { count in
            count += 1
            return count == 1 ? initial : latest
        }
    }
    interrupted.proceed = { reviews.append($0) }
    interrupted.scan(confirm: true)
    interrupted.volumesChanged()
    interrupted.volumesChanged()
    try require(interrupted.choices.isEmpty && interrupted.selected.isEmpty && !interrupted.ready,
                "volume changes immediately clear the visible drives and selection")
    try await awaitScan(interrupted)
    try require(scanCount.withLock { $0 } == 2 && reviews.count == 2 && interrupted.choices.contains(moved) &&
                interrupted.selected.isEmpty && !interrupted.ready,
                "discard the interrupted confirmation and use one refreshed scan for pending volume changes")

    interrupted.volumesChanged()
    try require(interrupted.working && interrupted.choices.isEmpty, "volume changes also invalidate an idle catalog")
    try await awaitScan(interrupted)
    try require(scanCount.withLock { $0 } == 3 && interrupted.choices.contains(moved),
                "an idle catalog refreshes when a volume changes")

    let failing = selectedModel { throw TestFailure(message: "synthetic inventory error") }
    failing.proceed = { reviews.append($0) }
    failing.scan(confirm: true)
    try await awaitScan(failing)
    try require(reviews.count == 2 && failing.issue != nil && failing.catalog == nil &&
                failing.choices.isEmpty && failing.selected.isEmpty && !failing.ready,
                "a failed refresh clears the stale catalog and disables confirmation")
}

private func plist(_ object: [String: Any]) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
}

private func testInventory() throws {
    let ids = (1...13).map { String(format: "B0000000-0000-4000-8000-%012d", $0) }
    let efiID = "B0000000-0000-4000-8000-000000000014"
    func partition(_ device: String, _ id: String, content: String = "ZFS",
                   bytes: Int64 = size, mount: String = "") -> [String: Any] {
        var result: [String: Any] = ["DeviceIdentifier": device, "DiskUUID": id, "Content": content, "Size": bytes]
        if !mount.isEmpty { result["MountPoint"] = mount }
        return result
    }
    func disk(_ device: String, _ parts: [[String: Any]], scheme: String = "GUID_partition_scheme") -> [String: Any] {
        ["DeviceIdentifier": device, "Content": scheme, "Partitions": parts]
    }
    let candidate = disk("disk10", [
        partition("disk10s1", efiID, content: "EFI"),
        partition("disk10s2", ids[0].lowercased(), content: "apple_zfs"),
    ])
    let listing = try plist(["AllDisksAndPartitions": [
        candidate,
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
        disk("disk23", [partition("disk23s1", zeroMember)]),
    ]])
    let available: [String: Any] = [
        "Internal": false, "OSInternalMedia": false, "SystemImage": false, "WritableMedia": true, "MountPoint": "",
    ]
    func whole(_ device: String) -> [String: Any] {
        available.merging([
            "DeviceIdentifier": device, "Content": "GUID_partition_scheme", "WholeDisk": true,
            "BusProtocol": "USB", "VirtualOrPhysical": "Physical", "MediaName": "  Example drive  ",
        ]) { _, rhs in rhs }
    }
    func slice(_ device: String, parent: String, id: String, content: String = "ZFS") -> [String: Any] {
        available.merging([
            "DeviceIdentifier": device, "ParentWholeDisk": parent, "DiskUUID": id,
            "Content": content, "WholeDisk": false,
        ]) { _, rhs in rhs }
    }
    let candidateInfo = [
        "disk10": whole("disk10"),
        "disk10s1": slice("disk10s1", parent: "disk10", id: efiID, content: "EFI"),
        "disk10s2": slice("disk10s2", parent: "disk10", id: ids[0]),
    ]
    let info = candidateInfo.merging([
        "disk11": whole("disk11").merging(["SMARTStatus": "FAILING"]) { _, rhs in rhs },
        "disk12": whole("disk12"),
        "disk12s1": slice("disk12s1", parent: "disk12", id: ids[2]),
        "disk13": whole("disk13"),
        "disk13s1": slice("disk13s1", parent: "disk13", id: ids[2]),
        "disk19": whole("disk19").merging(["VirtualOrPhysical": "Virtual"]) { _, rhs in rhs },
    ]) { _, rhs in rhs }
    func closedMedia(_ device: String) -> Inventory.Media? {
        guard let id = info[device]?["DiskUUID"] as? String else { return nil }
        return Inventory.Media(device: device, uuid: id, isOpen: false)
    }

    var lookups: [String] = []
    let inventory = try Inventory.read(listing, choose: true, media: closedMedia) { device in
        lookups.append(device)
        guard let data = info[device] else { throw PoolFailure(device) }
        return try plist(data)
    }
    try require(inventory.choices == [Partition(uuid: ids[0], device: "disk10s2", parent: "disk10", size: size)],
                "replacement candidates must be compatible, unique, unmounted physical disks")
    try require(inventory.choices.first?.mediaName == "Example drive", "trim the optional media name for display")
    try require(inventory.available(excluding: [ids[0]]).isEmpty, "exclude a registered member")
    try require(inventory.duplicates == [ids[2]], "duplicated UUIDs should be normalized and flagged")
    try require(inventory.failing == [ids[1]], "failing SMART should be recognized")
    try require(inventory.sizes[ids[3]] == size, "mounted partitions still count as present")
    try require(inventory.sizes[ids[4]] == 0, "an incompatible partition is present with invalid size")
    try require(inventory.sizes[ids[5]] == nil, "non-GPT partitions are ignored")
    try require(inventory.sizes[zeroMember] == nil, "ignore partitions with a zero member UUID")
    try require(Set(lookups) == ["disk10", "disk10s1", "disk10s2", "disk11", "disk12", "disk12s1", "disk13", "disk13s1", "disk19"],
                "look up the parent and each slice of a candidate before offering it")

    lookups.removeAll()
    let presence = try Inventory.read(listing, choose: false, media: { _ in nil }) { device in
        lookups.append(device)
        throw PoolFailure(device)
    }
    try require(lookups.isEmpty && presence.choices.isEmpty && presence.sizes == inventory.sizes,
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
    try require((try? Inventory.read(Data(), choose: false, media: { _ in nil }, details: { _ in Data() })) == nil,
                "malformed inventory should fail to decode")

    let single = try plist(["AllDisksAndPartitions": [candidate]])
    func choices(_ device: String, _ changes: [String: Any?]) throws -> [Partition] {
        try Inventory.read(single, choose: true, media: closedMedia) { path in
            guard var details = candidateInfo[path] else { throw PoolFailure(path) }
            if path == device {
                for (key, value) in changes { details[key] = value }
            }
            return try plist(details)
        }.choices
    }
    for bus in ["USB", "Thunderbolt", "PCI-Express", "SATA", "Serial ATA", "FireWire", "SAS",
                "USB 4", "Thunderbolt 3", "Thunderbolt 4"] {
        let accepted = try choices("disk10", ["BusProtocol": bus, "SolidState": false, "SMARTStatus": "Not Supported"])
        try require(accepted.count == 1, "accept an external HDD on \(bus) without SMART support")
    }
    let alias = try choices("disk10", ["WritableMedia": nil, "Writable": true, "SMARTStatus": ""])
    try require(alias.count == 1, "accept the writable alias and an empty SMART status")
    let invalidParentFields: [[String: Any?]] = [
        ["BusProtocol": "Disk Image"], ["BusProtocol": nil], ["Internal": true], ["Internal": nil], ["Internal": 0],
        ["VirtualOrPhysical": nil], ["WritableMedia": false], ["WritableMedia": nil], ["Writable": false],
        ["SystemImage": true], ["OSInternalMedia": true], ["SMARTStatus": "Failed"],
        ["DeviceIdentifier": "disk99"], ["WholeDisk": false], ["Content": "FDisk_partition_scheme"],
    ]
    for fields in invalidParentFields {
        let rejected = try choices("disk10", fields)
        try require(rejected.isEmpty, "reject an unverifiable or unavailable parent: \(fields)")
    }
    for device in ["disk10", "disk10s1", "disk10s2"] {
        for fields: [String: Any?] in [["Mounted": true], ["MountPoint": "/Volumes/mounted"], ["MountPoint": nil]] {
            let rejected = try choices(device, fields)
            try require(rejected.isEmpty, "an unmounted state must be verified for \(device): \(fields)")
        }
        let failedLookup = try Inventory.read(single, choose: true, media: closedMedia) { path in
            guard path != device, let details = candidateInfo[path] else { throw PoolFailure(path) }
            return try plist(details)
        }
        try require(failedLookup.choices.isEmpty, "cannot offer a drive when the lookup for \(device) fails")
    }
    for device in ["disk10s1", "disk10s2"] {
        for fields: [String: Any?] in [["WholeDisk": true], ["DeviceIdentifier": "disk99s1"],
                                       ["ParentWholeDisk": "disk99"], ["DiskUUID": ids[2]],
                                       ["Content": "Apple_APFS"], ["WritableMedia": false]] {
            let rejected = try choices(device, fields)
            try require(rejected.isEmpty, "reject a slice with mismatched or unavailable metadata: \(device) \(fields)")
        }
        let valid = closedMedia(device)
        let invalidMedia: [Inventory.Media?] = [
            nil,
            Inventory.Media(device: device, uuid: valid?.uuid, isOpen: true),
            Inventory.Media(device: device, uuid: valid?.uuid, isOpen: nil),
            Inventory.Media(device: device, uuid: ids[2], isOpen: false),
            Inventory.Media(device: "disk99s1", uuid: valid?.uuid, isOpen: false),
        ]
        for state in invalidMedia {
            let rejected = try Inventory.read(single, choose: true, media: { path in
                path == device ? state : closedMedia(path)
            }, details: { path in
                guard let details = candidateInfo[path] else { throw PoolFailure(path) }
                return try plist(details)
            })
            try require(rejected.choices.isEmpty, "reject \(device) when IORegistry cannot confirm it is closed")
        }
    }
    let untrustedName = try choices("disk10", ["MediaName": "Example\u{202E} drive"])
    try require(untrustedName.count == 1 && untrustedName.first?.mediaName == nil, "drop a media name with control characters")
    let invalidName = try choices("disk10", ["MediaName": 123])
    try require(invalidName.count == 1 && invalidName.first?.mediaName == nil, "ignore malformed display metadata")
    let longName = try choices("disk10", ["MediaName": String(repeating: "a", count: 100)])
    try require(longName.first?.mediaName?.count == 80, "limit the displayed media name")
}

private func testStartupInventory(_ record: PoolRecord) throws {
    let zfs = "6A898CC3-1DD2-11B2-99A6-080020736631"
    func slice(_ index: Int, on parent: String, number: Int = 2, bytes: Int64? = nil) -> Inventory.StartupMedia {
        Inventory.StartupMedia(device: "\(parent)s\(number)", uuid: record.members[index].lowercased(),
                               size: bytes ?? record.sizes[index], whole: false, isOpen: false,
                               content: zfs, contentHint: zfs, parent: parent)
    }
    let present = record.members.indices.map { slice($0, on: "disk\(10 + $0)") }
    let expected = Dictionary(uniqueKeysWithValues: record.members.enumerated().map { ($0.element, "disk\(10 + $0.offset)s2") })
    let ready = Inventory.readStartup(record, media: present).members(of: record)
    try require(ready.devices == expected && ready.missing.isEmpty && ready.suspect.isEmpty,
                "startup matches registered UUIDs independent of case and preserves their exact device assignments")

    let changing = [present[0], slice(1, on: "disk11", bytes: record.sizes[1] + 4096),
                    present[2], slice(2, on: "disk14")]
    let waiting = Inventory.readStartup(record, media: changing).members(of: record)
    try require(waiting.devices == [record.members[0]: "disk10s2"] && waiting.missing == [record.members[3]] &&
                waiting.suspect == [record.members[1], record.members[2]],
                "startup distinguishes an absent device from a changed size and a duplicate UUID")

    let other = Inventory.StartupMedia(device: "disk10s2", uuid: "A0000000-0000-4000-8000-000000000005")
    let nameConflict = Inventory.readStartup(record, media: present + [other]).members(of: record)
    try require(nameConflict.devices.count == 3 && nameConflict.devices[record.members[0]] == nil &&
                nameConflict.missing.isEmpty && nameConflict.suspect == [record.members[0]],
                "an unrelated UUID using the same BSD device name blocks the verified assignment")

    let twoSlices = [present[0], slice(1, on: "disk10", number: 3), present[2], present[3]]
    let parentConflict = Inventory.readStartup(record, media: twoSlices).members(of: record)
    try require(parentConflict.devices.count == 2 && parentConflict.missing.isEmpty &&
                parentConflict.suspect == [record.members[0], record.members[1]],
                "two registered members sharing a whole disk cannot supply independent assignments")

    var incompatible = present
    incompatible[0].invalidParent = true
    incompatible[1].content = "Apple_APFS"
    incompatible[2].contentHint = "Apple_APFS"
    incompatible[3].whole = true
    let rejected = Inventory.readStartup(record, media: incompatible).members(of: record)
    try require(rejected.devices.isEmpty && rejected.missing.isEmpty && rejected.suspect == Set(record.members),
                "reject whole media, a known non-GPT parent and incompatible partition content or hint")

    let enumerating = Inventory.StartupMedia(device: nil, uuid: record.members[3])
    let incomplete = Inventory.readStartup(record, media: Array(present.dropLast()) + [enumerating]).members(of: record)
    try require(incomplete.devices.count == 3 && incomplete.missing == [record.members[3]] && incomplete.suspect.isEmpty,
                "continue waiting for a recognized member whose device name has not appeared yet")

    var temporarilyUnavailable = present
    temporarilyUnavailable[0].isOpen = true
    temporarilyUnavailable[1].isOpen = nil
    temporarilyUnavailable[2].isOpen = true
    temporarilyUnavailable[2].size = record.sizes[2] + 4096
    let unsettled = Inventory.readStartup(record, media: temporarilyUnavailable).members(of: record)
    try require(unsettled.devices == [record.members[3]: "disk13s2"] &&
                unsettled.missing == Array(record.members.prefix(2)) && unsettled.suspect == [record.members[2]],
                "wait for open or unconfirmed media and still reject a known identity mismatch")

    let statusFailure = "synthetic read-only broker failure"
    let retries: [(String, [Inventory.StartupMedia]?, Bool)] = [
        ("a detached member", Array(present.dropLast()), true),
        ("a member still open", [temporarilyUnavailable[0]] + present.dropFirst(), true),
        ("a member with a changed identity", temporarilyUnavailable, false),
        ("unchanged inventory", present, false),
        ("an inventory scan failure", nil, false),
    ]
    for (description, media, shouldRetry) in retries {
        do {
            try Session.checkStartupStatus(record, status: { throw PoolFailure(statusFailure) }, inventory: {
                guard let media else { throw TestFailure(message: "synthetic inventory failure") }
                return Inventory.readStartup(record, media: media)
            })
            throw TestFailure(message: "a failed broker status was accepted with \(description)")
        } catch is Session.StartupMediaUnavailable {
            try require(shouldRetry, "startup must stop after detecting \(description)")
        } catch let error as PoolFailure {
            try require(!shouldRetry && error.reason == statusFailure,
                        "startup must retry only fresh media unavailability and preserve other broker failures")
        }
    }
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
    let activeRebuild = Activity(guid: guid, operation: "replace", pid: getpid(), timestamp: Date(), state: "running")
    let rebuilding = row(missing: [members[0]], record: record, activity: activeRebuild)
    try require(rebuilding.status == word("Laufwerk wird wiederaufgebaut", "Rebuilding drive",
                                          "Reconstruction du disque", "Reconstruyendo unidad"),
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

private func testInterruptedMount(_ record: PoolRecord) throws {
    let boot = try MountReceipt.bootID()
    guard let worker = ProcessIdentity.current else { throw TestFailure(message: "current process identity") }
    let previous = ProcessIdentity(pid: worker.pid, uid: worker.uid, seconds: worker.seconds - 1,
                                   microseconds: worker.microseconds)
    let now = Date()
    for (started, current) in [(worker, true), (previous, false)] {
        let activity = Activity(guid: guid, operation: "mount", pid: worker.pid, timestamp: now,
                                state: "running", process: started)
        let decoded = try JSONDecoder().decode(Activity.self, from: JSONEncoder().encode(activity))
        try require(decoded.active == current, "a running note needs the same PID and process start time")
    }
    let legacy = Activity(guid: guid, operation: "mount", pid: worker.pid, timestamp: previous.started, state: "running")
    try require(!legacy.active, "a legacy note predating its claimed owner cannot retain the busy state")

    let volume = Mounted(pool: record.pool, path: "/Volumes/menu-test", id: [42, 64], readOnly: false)
    let receipt = MountReceipt(record: record, boot: boot, worker: previous, mount: volume.identity)
    try require(receipt.interrupted(record, mounts: [volume], boot: boot), "detect a mount left by a reused PID")
    try require(receipt.interrupted(record, mounts: [volume], boot: boot, observe: { _ in .gone }),
                "detect a mount left by an exited worker")
    try require(!receipt.interrupted(record, mounts: [volume], boot: boot, observe: { _ in .running(previous) }) &&
                !receipt.interrupted(record, mounts: [volume], boot: boot, observe: { _ in .unavailable }),
                "a live or unverifiable worker prevents recovery")
    let other = Mounted(pool: "other", path: "/Volumes/other", id: [30, 50], readOnly: false)
    let renamed = Mounted(pool: volume.pool, path: volume.path + "-renamed", id: volume.id, readOnly: false)
    let changed = [
        Mounted(pool: volume.pool, path: volume.path, id: [42, 65], readOnly: false),
        Mounted(pool: volume.pool, path: volume.path, id: volume.id, readOnly: true),
        Mounted(pool: volume.pool, path: volume.path, id: volume.id, readOnly: false, filesystem: "zfslab"),
        Mounted(pool: volume.pool, path: volume.path, id: volume.id, readOnly: false, source: volume.pool),
        Mounted(pool: volume.pool, path: volume.path, id: volume.id, readOnly: false, owner: worker.uid),
    ]
    try require(receipt.interrupted(record, mounts: [renamed], boot: boot),
                "the mount path can change while its filesystem, source and owner remain the same")
    try require(changed.allSatisfy { !receipt.interrupted(record, mounts: [$0], boot: boot) },
                "a different filesystem ID, mode, scheme, source or owner prevents recovery")

    var statusCalls = 0
    var pauses = 0
    let validated = try BootPlan.verifyMountedService(volume, mounts: { [renamed] }, status: {
        statusCalls += 1
        if statusCalls == 1 {
            throw GUIProcessError(status: 1, output: Data(), reason: "Unable to read pool\nlive-status: Resource busy (\(EBUSY))")
        }
    }, pause: { _ in pauses += 1 })
    try require(validated == renamed && statusCalls == 2 && pauses == 1, "retry EBUSY and return the same live mount")
    var originalStillMounted = true
    do {
        _ = try BootPlan.verifyMountedService(volume, mounts: { originalStillMounted ? [volume] : [other] }, status: {
            throw POSIXError(.EBUSY)
        }, pause: { _ in originalStillMounted = false })
        throw TestFailure(message: "live-status retry must reject a replacement mount")
    } catch let error as PoolFailure {
        try require(error.reason == "Mount changed", "verify identity again after a busy response")
    }
    let differentPool = PoolRecord(pool: record.pool, members: record.members, sizes: record.sizes, guid: "91")
    try require(!receipt.interrupted(differentPool, mounts: [volume], boot: boot) &&
                !receipt.interrupted(record, mounts: [volume], boot: UUID()) &&
                !receipt.interrupted(record, mounts: [volume, other], boot: boot),
                "a different registration, boot or additional mount prevents recovery")

    let token = UUID()
    let source = "\(volume.identity.source)?mount=\(token.uuidString)"
    let published = Mounted(pool: record.pool, path: volume.path, id: volume.id, readOnly: false, source: source)
    let intent = MountReceipt(record: record, boot: boot, worker: previous, mount: nil, source: source)
    let decodedIntent = try JSONDecoder().decode(MountReceipt.self, from: JSONEncoder().encode(intent))
    try require(Mounted.resource(source, scheme: "zfs")?.pool == record.pool &&
                Mounted.resource(source, scheme: "zfs")?.token == token &&
                Mounted.resource(volume.identity.source, scheme: "zfs")?.token == nil,
                "the optional mount token must not change the pool name")
    for query in ["mount=", "other=\(token.uuidString)", "mount=\(token.uuidString)&other=1",
                  "mount=\(token.uuidString)#fragment"] {
        try require(Mounted.resource("\(volume.identity.source)?\(query)", scheme: "zfs") == nil,
                    "reject malformed mount token queries")
    }
    let differentToken = Mounted(pool: record.pool, path: volume.path, id: volume.id, readOnly: false,
                                 source: "\(volume.identity.source)?mount=\(UUID().uuidString)")
    let readOnlyToken = Mounted(pool: record.pool, path: volume.path, id: volume.id, readOnly: true, source: source)
    try require(decodedIntent.interrupted(record, mounts: [published], boot: boot) &&
                !decodedIntent.interrupted(record, mounts: [published], boot: boot, observe: { _ in .running(previous) }) &&
                !decodedIntent.interrupted(record, mounts: [published], boot: boot, observe: { _ in .unavailable }) &&
                !decodedIntent.interrupted(record, mounts: [published], boot: UUID()) &&
                !decodedIntent.interrupted(differentPool, mounts: [published], boot: boot) &&
                !decodedIntent.interrupted(record, mounts: [published, other], boot: boot),
                "a pre-publication intent requires the same registration and boot, an exited worker and one matching mount")
    for other in [volume, differentToken, readOnlyToken] {
        try require(!decodedIntent.interrupted(record, mounts: [other], boot: boot),
                    "a legacy, read-only or differently tagged mount cannot fall back to an intent")
    }

    let devices = Dictionary(uniqueKeysWithValues: record.members.enumerated().map { ($0.element, "disk\($0.offset)s1") })
    let row = Row(pool: record.pool, record: record, mount: volume, missing: [], mismatch: false,
                  activity: nil, unregistered: false, devices: devices, interruptedMount: true)
    try require(row.warning && row.availableMount == nil &&
                row.status == word("Verbindung unterbrochen", "Connection interrupted", "Connexion interrompue", "Conexión interrumpida") &&
                BootPlan.eligible(row, record: record, pending: nil, reconnecting: true) &&
                BootPlan.mountCheck(row, record: record, pending: nil) == .blocked,
                "show the interrupted mount and allow only an explicit reconnect")
}

private func testCompression(_ record: PoolRecord) throws {
    let pair = CompressionStats(uncompressedBytes: 1200, compressedBytes: 300)
    try require(pair?.ratio == 4 && pair?.savedBytes == 900 && pair?.savedPercent == 75,
                "measure compression from referenced blocks")
    let zero = CompressionStats(uncompressedBytes: 0, compressedBytes: 0)
    try require(zero?.ratio == 1 && zero?.savedBytes == 0 && zero?.savedPercent == 0, "empty dataset")
    let big = CompressionStats(uncompressedBytes: .max, compressedBytes: .max - 1)
    try require(big?.savedBytes == 1 && big?.savedPercent ?? 0 > 0, "exact unsigned subtraction")
    let prefix = "FSKIT_COMPRESSION \(pool) \(guid) "
    let health = "FSKIT_HEALTH \(pool) \(guid) "
    let good = prefix + "1200 300\n" + health + "ONLINE\n"
    func sample(_ lines: String) -> CompressionStats? {
        Activity.report(in: lines, record: record)?.compression
    }
    try require(sample(good + "unrelated log\n") == pair, "associated counters")
    for counters in ["1200", "1200 300 extra", "-1 1", "+1 1", "18446744073709551616 10",
                     "100 101", "1 0", "1200 300\nother", "1200 300\n"] {
        let log = good + prefix + counters + "\n" + health + "ONLINE\n"
        try require(sample(log) == nil && Activity.parseHealth(log, record: record) == "ONLINE",
                    "ignore invalid counters without losing health")
    }
    for line in ["", "FSKIT_COMPRESSION other \(guid) 1200 300\n",
                 "FSKIT_COMPRESSION \(pool) 123 1200 300\n"] {
        try require(sample(good + line + health + "ONLINE\n") == nil, "never reuse a previous sample")
    }
    let warning = good.replacingOccurrences(of: "ONLINE", with: "ALERT")
    try require(sample(warning) == nil && Activity.parseHealth(warning, record: record) == "ALERT",
                "preserve alert priority")
    let now = Date()
    func activity(_ state: String = "ONLINE", pid: Int32 = getpid()) -> Activity {
        Activity(guid: guid, operation: "mount", pid: pid, timestamp: now, state: state, compression: pair)
    }
    let data = try JSONEncoder().encode(activity())
    try require(CompressionStats.live(in: data, guid: guid, now: now.addingTimeInterval(1)) == pair,
                "live counters round trip")
    for delta in [-1.0, 46.0] {
        try require(activity().liveCompression(guid: guid, now: now.addingTimeInterval(delta)) == nil,
                    "future or expired counters")
    }
    try require(activity(pid: .max).liveCompression(guid: guid) == nil &&
                activity().liveCompression(guid: "123") == nil, "dead session or wrong pool")
    var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(activity("ALERT"))) as! [String: Any]
    for extra in [nil, ["uncompressedBytes": 1, "compressedBytes": 3]] {
        fields["compression"] = extra
        let decoded = try JSONDecoder().decode(Activity.self, from: JSONSerialization.data(withJSONObject: fields))
        try require(decoded.state == "ALERT" && decoded.compression == nil, "legacy or malformed telemetry")
    }
    func row(_ mount: Mounted?) -> Row {
        Row(pool: pool, record: record, mount: mount, missing: [], mismatch: false,
            activity: activity(), unregistered: false)
    }
    let live = Mounted(pool: pool, path: "/Volumes/menu-test", id: [42, 64], readOnly: false)
    let ro = Mounted(pool: pool, path: live.path, id: live.id, readOnly: true)
    try require(row(live).compression == pair && row(nil).compression == nil && row(ro).compression == nil,
                "show counters only for the mounted writable pool")
}

private func testRenameOffer(_ record: PoolRecord) throws {
    let time = Date(timeIntervalSince1970: 1_000_000)
    let exported = time.addingTimeInterval(1)
    let label = FinderLabel(name: "new-menu-test", pool: pool, change: UUID())
    let offer = RenameOffer(record: record, label: label, timestamp: time)
    let decoded = try JSONDecoder().decode(RenameOffer.self, from: JSONEncoder().encode(offer))
    try require(decoded.record == record && decoded.label.pool == pool && decoded.label.name == label.name &&
                decoded.label.change == label.change && decoded.timestamp == time,
                "persist the Finder suggestion and the full registered pool identity")

    func activity(_ operation: String = "export", _ state: String = "done",
                  guid: String = guid, at timestamp: Date = exported) -> Activity {
        Activity(guid: guid, operation: operation, pid: getpid(), timestamp: timestamp, state: state)
    }
    func row(_ activity: Activity?, mounted: Mounted? = nil, missing: [String] = [],
             mismatch: Bool = false, registration: PoolRecord? = record) -> Row {
        Row(pool: pool, record: registration, mount: mounted, missing: missing, mismatch: mismatch,
            activity: activity, unregistered: false)
    }

    let ready = row(activity())
    try require(decoded.matches(ready, now: exported), "offer the Finder rename after a clean export")
    let command = try Request.renameCommand(old: decoded.record.pool, new: decoded.label.name,
                                            guid: decoded.record.guid, finalize: false)
    try require(command == ["zpool", "rename", pool, label.name, "--gui-confirm-rename", guid],
                "confirm the Finder suggestion for the exported pool's original GUID")
    try require(decoded.matches(ready, now: time.addingTimeInterval(600)), "accept an offer at its lifetime limit")
    try require(!decoded.matches(ready, now: time.addingTimeInterval(601)), "reject an expired offer")
    try require(!decoded.matches(ready, now: time.addingTimeInterval(-1)), "reject a future-dated offer")

    let mounted = Mounted(pool: pool, path: "/Volumes/menu-test", id: [42, 64], readOnly: false)
    let differentPool = PoolRecord(pool: pool, members: record.members, sizes: record.sizes,
                                   guid: "91", layout: record.layout)
    let changedMembers = PoolRecord(pool: pool, members: [creationDrives[0].uuid] + record.members.dropFirst(),
                                    sizes: record.sizes, guid: guid, layout: record.layout)
    let rejected = [
        ("a mounted pool", row(activity(), mounted: mounted)),
        ("a missing member", row(activity(), missing: [members[0]])),
        ("an entirely disconnected pool", row(activity(), missing: members)),
        ("a member mismatch", row(activity(), mismatch: true)),
        ("a missing registration", row(activity(), registration: nil)),
        ("a reused pool name", row(activity(guid: differentPool.guid), registration: differentPool)),
        ("changed members under the same GUID", row(activity(), registration: changedMembers)),
        ("a missing completion", row(nil)),
        ("a running export", row(activity("export", "running"))),
        ("a mount completion without a confirmed export", row(activity("mount", "done"))),
        ("a failed mount session", row(activity("mount", "failed"))),
        ("completion from a different operation", row(activity("scrub"))),
        ("completion for a different GUID", row(activity(guid: differentPool.guid))),
        ("completion from an older session", row(activity(at: time.addingTimeInterval(-1)))),
    ]
    for (reason, current) in rejected {
        try require(!decoded.matches(current, now: exported), "reject a Finder rename offer with \(reason)")
    }
    for otherLabel in [FinderLabel(name: pool, pool: pool, change: label.change),
                       FinderLabel(name: label.name, pool: "other-pool", change: label.change)] {
        try require(!RenameOffer(record: record, label: otherLabel, timestamp: time).matches(ready, now: exported),
                    "reject an unchanged Finder name or a label for another pool")
    }
}

private func testVolumeLabels() throws {
    let maximum = String(repeating: "é", count: 127) + "a"
    for label in ["New display name", "Équipe – 東京", maximum] {
        try require(Mounted.validLabel(label), "rejecting a valid Finder display name")
    }
    for label in ["", ".hidden", " lead", "trail ", "pool/name", "pool:name",
                  "line\nbreak", "a\u{2028}b", "zero\u{0000}byte", maximum + "a"] {
        try require(!Mounted.validLabel(label), "accepted an invalid Finder display name")
    }
    let unmounted = Mounted(pool: pool, path: "/Volumes/\(UUID().uuidString)", id: [0, 0],
                            readOnly: false)
    try require((try? unmounted.displayName()) == nil && (try? unmounted.renameLabel("New display name")) == nil,
                "volume rename must verify the live mount before writing")
}

private func testPoolRenameJournal(_ record: PoolRecord) throws {
    let newName = "new-menu-test"
    let journal = PoolRenameJournal(original: record, newName: newName)
    let target = PoolRecord(pool: newName, members: record.members, sizes: record.sizes,
                            guid: record.guid, layout: record.layout)
    let wrong = PoolRecord(pool: newName, members: record.members, sizes: record.sizes,
                           guid: "91", layout: record.layout)
    try require(journal.matches(directory: record.pool, registration: record),
                "recognize a pending rename at the original registration")
    try require(journal.matches(directory: newName, registration: record),
                "recognize a pending rename if only the directory name was updated")
    try require(journal.matches(directory: newName, registration: target),
                "recognize a pending rename if the registration was already updated")
    try require(!journal.matches(directory: record.pool, registration: target) &&
                !journal.matches(directory: "different-pool", registration: record) &&
                !journal.matches(directory: newName, registration: wrong),
                "reject inconsistent rename journals")

    let devices = Dictionary(uniqueKeysWithValues: zip(record.members, record.members.indices.map { "disk\($0)" }))
    let mounted = Mounted(pool: newName, path: "/Volumes/new-menu-test", id: [42, 64], readOnly: true)
    let busy = Activity(guid: record.guid, operation: "rename", pid: getpid(), timestamp: Date(), state: "running")
    let available = Row(pool: newName, record: target, mount: nil, missing: [], mismatch: false,
                        activity: nil, unregistered: false, devices: devices, pendingRename: journal)
    try require(available.renameRecoveryReady && available.warning, "offer recovery for the exported full pool")
    let rejected = [
        Row(pool: newName, record: target, mount: mounted, missing: [], mismatch: false,
            activity: nil, unregistered: false, devices: devices, pendingRename: journal),
        Row(pool: newName, record: target, mount: nil, missing: [], mismatch: false,
            activity: busy, unregistered: false, devices: devices, pendingRename: journal),
        Row(pool: newName, record: target, mount: nil, missing: [], mismatch: false,
            activity: nil, unregistered: false, devices: devices, suspect: Set(record.members), pendingRename: journal),
        Row(pool: newName, record: target, mount: nil, missing: record.members, mismatch: false,
            activity: nil, unregistered: false, pendingRename: journal),
    ]
    try require(rejected.allSatisfy { !$0.renameRecoveryReady }, "reject unsafe rename recovery")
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
    let plan = BootPlan(approved, managed: false)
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
        expected["ExitTimeOut"] = 60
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

private func testBootBackgroundJob(_ record: PoolRecord) throws {
    let home = "/Users/Synthetic O'Reilly"
    let executable = "/Applications/ZFSFSKit.app/Contents/Helpers/OpenZFSMenu.app/Contents/MacOS/OpenZFSMenu"
    let menu = URL(fileURLWithPath: home + executable)
    let directory = URL(fileURLWithPath: "/synthetic boot state", isDirectory: true)
    let plan = BootPlan(record)
    guard getuid() > 0, geteuid() == getuid() else {
        try require((try? plan.backgroundJob(menu: menu, home: home, directory: directory)) == nil,
                    "reject Background job generation as root or with an effective UID change")
        return
    }
    let job = try plan.backgroundJob(menu: menu, home: home, directory: directory)
    let arguments = [menu.path, "--boot-mount", "background", pool]
    let domain = "user/\(getuid())"
    try require(job.domain == domain && job.target == domain + "/" + job.label,
                "target the approved user's background domain")
    try require(job.label.range(of: #"\Aorg\.openzfsonosx\.fskit\.boot\.background\.[0-9a-f]{64}\z"#,
                                options: .regularExpression) != nil,
                "use a distinct Background job label derived from the approved identity")
    try require(job.plist.deletingLastPathComponent().path == directory.path &&
                job.plist.lastPathComponent == job.label + ".plist" && job.arguments == arguments,
                "use the supplied private directory and literal worker arguments")
    let object = try PropertyListSerialization.propertyList(from: job.data, format: nil)
    let expected: [String: Any] = [
        "Label": job.label,
        "ProgramArguments": arguments,
        "LimitLoadToSessionType": "Background",
        "RunAtLoad": true,
        "Umask": 0o077,
        "ExitTimeOut": 60,
    ]
    try require((object as? NSDictionary)?.isEqual(to: expected) == true,
                "run the one-shot Background worker at load with the expected permissions and timeout")
    try require(job.bootstrapArguments == ["bootstrap", domain, job.plist.path] &&
                job.kickstartArguments == ["kickstart", job.target] &&
                job.bootoutArguments == ["bootout", job.target],
                "bootstrap, kickstart and cleanup must stay in the same user domain")
    let repeatedJob = try plan.backgroundJob(menu: menu, home: home, directory: directory)
    try require(repeatedJob.label == job.label && repeatedJob.plist == job.plist,
                "the same approved registration identifies the same one-shot job")
    let differentRecords = [
        PoolRecord(pool: pool, members: members, sizes: record.sizes, guid: "91"),
        PoolRecord(pool: pool, members: Array(members.reversed()), sizes: record.sizes, guid: guid),
    ]
    for different in differentRecords {
        let changed = try BootPlan(different).backgroundJob(menu: menu, home: home, directory: directory)
        try require(changed.label != job.label && changed.plist != job.plist,
                    "a changed pool identity must use a different job and plist")
    }
    try require((try? plan.backgroundJob(menu: menu, home: "/Users/other", directory: directory)) == nil,
                "reject a Background executable outside the pinned installation")
    let multilineHome = home + "\nOther"
    let multilineMenu = URL(fileURLWithPath: multilineHome + executable)
    try require((try? plan.backgroundJob(menu: multilineMenu, home: multilineHome, directory: directory)) == nil,
                "reject newlines in the Background worker path")
    let invalid = PoolRecord(pool: pool, members: members, sizes: record.sizes, guid: "0")
    try require((try? BootPlan(invalid).backgroundJob(menu: menu, home: home, directory: directory)) == nil,
                "reject a malformed registration when generating the Background job")

    let printedJob = """
        \(job.target) = {
        \tpath = \(job.plist.path)
        \ttype = LaunchAgent
        \tstate = not running
        \tprogram = \(menu.path)
        \targuments = {
        \(arguments.map { "\t\t" + $0 }.joined(separator: "\n"))
        \t}
        }
        """
    try require(job.matchesLoadedJob(Data(printedJob.utf8)),
                "recognize an already loaded worker with the expected domain, source and exact arguments")
    let mismatched: [(String, String)] = [
        ("Aqua domain", printedJob.replacingOccurrences(of: job.target, with: "gui/\(getuid())/\(job.label)")),
        ("other job source", printedJob.replacingOccurrences(of: job.plist.path, with: "/elsewhere.plist")),
        ("daemon type", printedJob.replacingOccurrences(of: "type = LaunchAgent", with: "type = LaunchDaemon")),
        ("other executable", printedJob.replacingOccurrences(of: "program = \(menu.path)", with: "program = /usr/bin/true")),
        ("login arguments", printedJob.replacingOccurrences(of: "\t\tbackground", with: "\t\tlogin")),
        ("extra arguments", printedJob.replacingOccurrences(of: "\t\t\(pool)", with: "\t\t\(pool)\n\t\textra")),
    ]
    for (description, output) in mismatched {
        try require(!job.matchesLoadedJob(Data(output.utf8)),
                    "reject a loaded job with \(description)")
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
        Activity(guid: guid, operation: "mount", pid: pid, timestamp: Date(), state: state)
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
    try require(BootPlan.mountCheck(row(), record: record, pending: nil) == .ready,
                "start as soon as the approved pool has all four distinct devices")
    try require(BootPlan.mountCheck(nil, record: record, pending: nil) == .retry,
                "give an unavailable catalog row another chance before the startup deadline")
    try require(BootPlan.eligible(row(activity: activity("running", pid: 1)), record: record, pending: nil),
                "a stale running note does not hold the startup gate")
    try require(BootPlan.eligible(row(activity: activity("failed", pid: getpid())), record: record, pending: nil),
                "a prior failure note permits a new boot to evaluate the pool")
    for state in ["running", "waiting", "failed", "done"] {
        let export = Activity(guid: guid, operation: "export", pid: 0, timestamp: .distantPast, state: state)
        let candidate = row(activity: export)
        let expected: BootPlan.MountCheck = state == "done" ? .ready : .blocked
        try require(BootPlan.mountCheck(candidate, record: record, pending: nil) == expected &&
                    candidate.warning == (state != "done"),
                    "an unconfirmed export blocks automatic startup and requires attention")
    }
    try require(!BootPlan.eligible(row(), record: record, pending: pending),
                "an unfinished replacement blocks startup")
    try require(BootPlan.mountCheck(row(), record: record, pending: pending) == .blocked,
                "an unfinished replacement should stop startup immediately")
    try require(BootPlan.mountCheck(nil, record: record, pending: pending) == .blocked,
                "an unfinished replacement blocks startup even without a catalog row")
    try require(BootPlan.mountCheck(row(mount: mounted, mismatch: true), record: record, pending: pending) == .mounted,
                "leave an existing mount alone even when replacement or inventory checks would block a new one")

    var duplicatedDevice = devices
    duplicatedDevice[members[1]] = devices[members[0]]
    var wrongMember = devices
    let replacedDevice = wrongMember.removeValue(forKey: members[3])
    wrongMember[replacement.members[3]] = replacedDevice
    let ineligible: [(description: String, row: Row, outcome: BootPlan.MountCheck)] = [
        ("mounted pool", row(mount: mounted), .mounted),
        ("replacement mounted at the same path",
         row(mount: Mounted(pool: pool, path: mounted.path, id: [42, 65], readOnly: false)), .mounted),
        ("different GUID", row(registered: different), .blocked),
        ("changed member with the same GUID", row(registered: replacement), .blocked),
        ("unregistered pool", Row(pool: pool, record: nil, mount: nil, missing: [], mismatch: false,
                                  activity: nil, unregistered: true, devices: devices), .blocked),
        ("inventory mismatch", row(mismatch: true), .blocked),
        ("missing member", row(missing: [members[0]]), .retry),
        ("suspect member", row(suspect: [members[0]]), .retry),
        ("active operation", row(activity: activity("running", pid: getpid())), .retry),
        ("missing assignment", row(assignments: devices.filter { $0.key != members[0] }), .retry),
        ("same device assigned twice", row(assignments: duplicatedDevice), .retry),
        ("four distinct devices with a different member UUID", row(assignments: wrongMember), .retry),
    ]
    for (description, candidate, outcome) in ineligible {
        try require(!BootPlan.eligible(candidate, record: record, pending: nil),
                    "boot must reject \(description)")
        try require(BootPlan.mountCheck(candidate, record: record, pending: nil) == outcome,
                    "boot should choose \(outcome) for \(description)")
    }

    for arguments in [[], ["early"], ["early", pool, "extra"], ["other", pool], ["login", "bad/pool"],
                      ["background"], ["background", pool, "extra"], ["background", "bad/pool"]] {
        do {
            try BootPlan.run(arguments)
            throw TestFailure(message: "accepted invalid startup arguments")
        } catch let error as PoolFailure {
            try require(error.localizedDescription == "OpenZFS – startup arguments",
                        "invalid arguments must be rejected before attempting startup")
        }
    }
}

private func testBootRetry() throws {
    var retry = BootPlan.Retry()
    for expected in [0.1, 0.2, 0.4, 0.8, 1, 1] {
        let delay = retry.delay(remaining: 10)
        try require(abs(delay - expected) < 0.000001,
                    "startup retry should back off from a quick first retry to at most one second")
    }
    let remaining: TimeInterval = 0.04
    try require(retry.delay(remaining: remaining) == remaining,
                "the last retry delay should fit inside the remaining startup time")
    try require(retry.delay(remaining: 0) == 0 && retry.delay(remaining: -0.5) == 0,
                "an expired startup deadline should have no retry delay")
}

private func testBootServicePolling() throws {
    for (attempt, expected) in [0.02, 0.04, 0.08, 0.16, 0.25, 0.25].enumerated() {
        let delay = Session.startupPollDelay(attempt: attempt)
        try require(abs(delay - expected) < 0.000001,
                    "pool service polling should react quickly and back off to at most 250 ms")
    }
    try require(Session.startupPollDelay(attempt: Int.max) == 0.25,
                "pool service polling should stay capped for any later attempt")
    try require(Session.startupPollDelay(attempt: Int.min) == Session.startupPollDelay(attempt: 0),
                "pool service polling should handle negative indices as a first attempt")
}

private func testBootModuleReadiness() throws {
    let identifier = "test.id.fsext"
    let extensionURL = URL(fileURLWithPath: "/test app/Contents/Extensions/ZFSFSKit.appex", isDirectory: true)
    let local = "file:///test%20app/Contents/Extensions/ZFSFSKit.appex/"
    let elsewhere = "file:///other/Contents/Extensions/ZFSFSKit.appex/"

    func entry(_ id: String, _ url: String, state: String = "ENABLED ") -> String {
        "  [\(state)] \(id)\n        \(url)\n"
    }

    func listing(_ entries: String...) -> Data {
        Data(("Installed FSKit modules (\(entries.count)):\n" + entries.joined()).utf8)
    }

    func ready(_ listing: Data) -> Bool {
        BootPlan.moduleReady(listing, identifier: identifier, extensionURL: extensionURL)
    }

    try require(ready(listing(entry(identifier, local))),
                "accept the enabled extension at its local bundle URL with spaces")
    try require(ready(listing(entry("other.id.fsext", elsewhere, state: "DISABLED"), entry(identifier, local))),
                "find the enabled extension among other registered modules")
    let unavailable: [(String, Data)] = [
        ("empty response", Data()),
        ("invalid UTF-8", Data([0xff])),
        ("no installed modules", Data("No FSKit modules found.\n".utf8)),
        ("disabled extension", listing(entry(identifier, local, state: "DISABLED"))),
        ("different identifier", listing(entry("other.id.fsext", local))),
        ("identifier prefix", listing(entry(identifier + ".copy", local))),
        ("different installed copy", listing(entry(identifier, elsewhere))),
        ("remote file URL", listing(entry(identifier, "file://example.invalid/test%20app/Contents/Extensions/ZFSFSKit.appex/"))),
        ("HTTPS URL", listing(entry(identifier, "https://example.invalid/test%20app/Contents/Extensions/ZFSFSKit.appex/"))),
        ("identifier and bundle URL in separate entries", listing(entry(identifier, elsewhere), entry("other.id.fsext", local))),
        ("enabled and disabled copies", listing(entry(identifier, elsewhere), entry(identifier, local, state: "DISABLED"))),
    ]
    for (description, data) in unavailable {
        try require(!ready(data), "startup should reject \(description) when checking FSKit readiness")
    }
}

private func testBootReadOnlyPreflight() throws {
    let wait = 5.0
    func deadline() -> TimeInterval { ProcessInfo.processInfo.systemUptime + wait }
    let moduleStarted = DispatchSemaphore(value: 0)
    let statusFinished = DispatchSemaphore(value: 0)
    let delayed = BootPlan.ModuleProbe(check: {
        moduleStarted.signal()
        return statusFinished.wait(timeout: .now() + wait) == .success
    })
    defer { statusFinished.signal() }
    try require(moduleStarted.wait(timeout: .now() + wait) == .success,
                "the FSKit probe should start independently of the read-only status check")
    let proof = delayed.ready(after: {
        statusFinished.signal()
        delayed.wait(upTo: wait)
        return "approved status"
    }, deadline: deadline())
    try require(proof == "approved status",
                "read-only status should complete while FSKit is still probing")

    let enabled = BootPlan.ModuleProbe(check: { true })
    enabled.wait(upTo: wait)
    var statusRuns = 0
    func status() -> Int {
        statusRuns += 1
        return statusRuns
    }
    try require(enabled.ready(after: status, deadline: deadline()) == 1,
                "a ready FSKit extension must still require read-only status")
    do {
        _ = try enabled.ready(after: { () -> Int in throw PoolFailure("synthetic status failure") },
                              deadline: deadline())
        throw TestFailure(message: "a failed read-only status allowed startup")
    } catch let error as PoolFailure {
        try require(error.reason == "synthetic status failure", "preserve the status failure")
    }
    try require(enabled.ready(after: status, deadline: 0) == nil && statusRuns == 1,
                "an expired startup must skip preflight even if FSKit is ready")

    let disabled = BootPlan.ModuleProbe(check: { false })
    disabled.wait(upTo: wait)
    statusRuns = 0
    try require(disabled.ready(after: status, deadline: deadline()) == nil && statusRuns == 0,
                "a known unavailable extension must leave the pool untouched")

    let allowModule = DispatchSemaphore(value: 0)
    let pending = BootPlan.ModuleProbe(check: { allowModule.wait(timeout: .now() + wait) == .success })
    defer { allowModule.signal() }
    try require(pending.ready(after: status, deadline: deadline()) == nil && statusRuns == 1,
                "read-only status must not authorize startup while the extension is still unavailable")
    allowModule.signal()
    pending.wait(upTo: wait)
    try require(pending.ready(after: status, deadline: deadline()) == 2,
                "retry after a bounded wait must recheck status before starting")
}

private func testBootReadOnlyStatus(_ record: PoolRecord) throws {
    let root = "root  ONLINE read=0 write=0 checksum=0"
    let leaves = members.indices.map { "    disk /dev/rdisk\($0 + 10)s1 ONLINE read=0 write=0 checksum=0" }
    func report(name: String = pool, guid: String = guid, layout: String = "RAIDZ1",
                tree: String? = nil, disks: [String]? = nil) -> Data {
        Data((["\(name) guid=\(guid) \(layout)", tree ?? root] + (disks ?? leaves) + [""]).joined(separator: "\n").utf8)
    }
    var inventoryScans = 0
    func inventory() -> Inventory {
        inventoryScans += 1
        return Inventory()
    }
    try Session.checkStartupStatus(record, status: { report() }, inventory: inventory)
    let unavailable = leaves.dropLast() + ["    disk - UNAVAIL read=0 write=0 checksum=0"]
    let errors = [leaves[0].replacingOccurrences(of: "checksum=0", with: "checksum=1")] + leaves.dropFirst()
    let rejected: [(String, Data)] = [
        ("a different pool", report(name: "other-test")),
        ("a different GUID", report(guid: "123")),
        ("a different layout", report(layout: "RAIDZ2")),
        ("a degraded root", report(tree: root.replacingOccurrences(of: "ONLINE", with: "DEGRADED"))),
        ("an unavailable member", report(disks: Array(unavailable))),
        ("a checksum failure", report(disks: Array(errors))),
        ("an incomplete report", report(disks: Array(leaves.dropLast()))),
    ]
    for (description, data) in rejected {
        try require((try? Session.checkStartupStatus(record, status: { data }, inventory: inventory)) == nil,
                    "reject \(description) before the writable import")
    }
    try require(inventoryScans == 0, "an invalid report is a terminal error even if inventory later changes")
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
    let boot = "1A000000-0000-4000-8000-000000000001"
    let session = guid + "/" + boot
    func reserved(_ path: URL) throws -> Bool {
        try BootPlan.importReserved(at: path, session: session)
    }

    try require(try !reserved(marker), "a missing boot marker leaves startup available")
    for previous in ["\(guid)/1A000000-0000-4000-8000-000000000002", "42/\(boot)"] {
        try JSONEncoder().encode(previous).write(to: marker)
        try require(chmod(marker.path, 0o600) == 0, "could not set private fixture permissions")
        try require(try !reserved(marker), "a reservation for another boot or pool leaves startup available")
    }
    try JSONEncoder().encode(session).write(to: marker)
    try require(try Catalog.read(marker, as: String.self) == session, "read the session from a private boot marker")
    try require(try reserved(marker), "a reservation in this boot blocks another import even after manual eject")

    try require(chmod(marker.path, 0o644) == 0, "could not set public fixture permissions")
    try require((try? reserved(marker)) == nil, "a public boot marker must fail closed")
    try require(chmod(marker.path, 0o600) == 0, "could not restore private fixture permissions")
    let alias = folder.appendingPathComponent("alias")
    try fm.createSymbolicLink(at: alias, withDestinationURL: marker)
    try require((try? reserved(alias)) == nil, "reject a symlink as the boot marker")
    try fm.removeItem(at: alias)
    try fm.createSymbolicLink(at: alias, withDestinationURL: folder.appendingPathComponent("absent"))
    try require((try? reserved(alias)) == nil, "reject a dangling symlink as the boot marker")
    try fm.removeItem(at: alias)
    try fm.createSymbolicLink(at: alias, withDestinationURL: folder)
    let linkedMarker = alias.appendingPathComponent(marker.lastPathComponent)
    try require((try? reserved(linkedMarker)) == nil, "reject a symlink in the boot marker path")
    try fm.removeItem(at: alias)
    try fm.linkItem(at: marker, to: alias)
    try require((try? reserved(marker)) == nil, "reject a boot marker with a second hard link")
    try fm.removeItem(at: alias)

    for content in [Data(), Data("{".utf8), Data(repeating: 32, count: 16385)] {
        try content.write(to: marker)
        try require(chmod(marker.path, 0o600) == 0, "could not set private fixture permissions")
        try require((try? reserved(marker)) == nil, "reject an empty, malformed or oversized boot marker")
    }
    for malformed in ["01/\(boot)", "0/\(boot)", "\(guid)0/\(boot)", "\(guid)/\(boot.lowercased())", "\(guid)/\(boot)/extra"] {
        try JSONEncoder().encode(malformed).write(to: marker)
        try require((try? reserved(marker)) == nil, "reject a malformed or noncanonical reservation")
    }
}

private func testRequests(_ record: PoolRecord) throws {
    let ordered = [members[2], members[0], members[3], members[1]]
    let old = members[2]
    let replacement = "A0000000-0000-4000-8000-000000000005"
    let renamed = "New_pool.1"
    let path = #"/tmp/OpenZFS menu/O'Reilly & $HOME [archive] \notes.json"#
    let commands = [
        (["status", pool], ["zpool", "status", pool]),
        (["scrub", pool], ["zpool", "scrub", pool]),
        (["snapshot", pool, "daily-1"], ["zfs", "snapshot", "\(pool)@daily-1"]),
        (["create", pool] + ordered, ["zpool", "create", pool] + ordered + ["--confirm-create"]),
        (["destroy", pool, guid], ["zpool", "destroy", pool, "--confirm-destroy-pool", guid]),
        (["rename", pool, renamed, guid], ["zpool", "rename", pool, renamed, "--confirm-rename", guid]),
        (["finish-rename", pool, renamed, guid], ["zpool", "rename", pool, renamed, "--finalize", guid]),
        (["replace", pool, old, replacement], ["zpool", "replace", pool, old, replacement, "--confirm-replace"]),
        (["plan", pool, old, replacement], ["zpool", "replace", pool, old, replacement]),
        (["finalize", pool, old, replacement], ["zpool", "replace", pool, old, replacement, "--finalize"]),
        (["register-config", pool, path], ["register-config", path]),
    ]
    for (request, expected) in commands {
        try require(try Request.command(request) == expected, "wrong command for \(request)")
        let gui: [String]
        switch request[0] {
        case "rename": gui = ["zpool", "rename", pool, renamed, "--gui-confirm-rename", guid]
        case "finish-rename": gui = ["zpool", "rename", pool, renamed, "--gui-finalize", guid]
        default: gui = ["--gui"] + expected
        }
        try require(try Request.guiCommand(request) == gui,
                    "the graphical operation must pass the validated arguments directly: \(request)")
    }
    for (finalize, flag) in [(false, "--gui-confirm-rename"), (true, "--gui-finalize")] {
        let command = try Request.renameCommand(old: pool, new: renamed, guid: guid, finalize: finalize)
        try require(command == ["zpool", "rename", pool, renamed, flag, guid], "wrong GUI rename command")
    }
    try Request.validate(["mount", pool])
    try require((try? Request.command(["mount", pool])) == nil &&
                (try? Request.guiCommand(["mount", pool])) == nil, "mount uses its own request handler")
    let bound = [
        (try Request.guiMountCommand(record: record), ["serve-registered", pool, guid]),
        (try Request.guiCommand(["scrub", pool], expecting: record), ["zpool", "scrub", pool]),
        (try Request.guiCommand(["status", pool], expecting: record), ["zpool", "status", pool]),
        (try Request.guiCommand(["replace", pool, old, replacement], expecting: record),
         ["zpool", "replace", pool, old, replacement, "--confirm-replace"]),
        (try Request.guiCommand(["register-created", pool], expecting: record), ["register-created"]),
    ]
    for (command, operation) in bound {
        try require(command.count == operation.count + 3 && Array(command.prefix(2)) == ["--gui", "--expect-record"] &&
                    Array(command.dropFirst(3)) == operation, "bind the graphical command to the selected registration")
        try require(try JSONDecoder().decode(PoolRecord.self, from: Data(command[2].utf8)) == record,
                    "the graphical command must bind the full registration, including the UUIDs and sizes")
    }
    let invalidRecord = PoolRecord(pool: pool, members: members, sizes: record.sizes, guid: "0")
    try require((try? Request.guiMountCommand(record: invalidRecord)) == nil,
                "reject an invalid registration before launching a GUI mount")

    let metacharacters = "; echo menu-test"
    var invalid = [
        [], ["status"], ["status", pool, "--verbose"], ["scrub", pool, "--stop"],
        ["mount", pool, "extra"], ["status" + metacharacters, pool], ["status", pool + metacharacters],
        ["snapshot", pool], ["snapshot", pool, "first", "second"], ["snapshot", pool, "one" + metacharacters],
        ["create", pool] + ordered.dropLast(), ["create", pool] + ordered + [replacement],
        ["create", pool, old, old, members[0], members[1]],
        ["create", pool] + ordered.dropLast() + [zeroMember],
        ["create", pool, old + metacharacters, members[0], members[1], members[3]],
        ["create", pool] + ordered + ["--confirm-create"],
        ["create", pool, "stripe"] + ordered,
        ["create", pool, "MIRROR", old, replacement],
        ["create", pool, "mirror\n", old, replacement],
        ["create", pool, "mirror", old, old],
        ["create", pool, "mirror", old.lowercased(), replacement],
        ["create", pool, "mirror", old, zeroMember],
        ["create", pool, "mirror", old, "."],
        ["create", pool, "mirror", old, "-"],
        ["create", pool, "mirror", old, replacement, "--confirm-create"],
        ["create", pool, "mirror", "/dev/rdisk12s1", "/dev/rdisk13s1"],
        ["create", pool + metacharacters, "mirror", old, replacement],
        ["destroy", pool], ["destroy", pool, "--confirm-destroy-pool", guid],
        ["register-config", pool], ["register-config", pool, "relative.json"],
        ["register-config", pool, "/tmp/first\nsecond"], ["register-config", pool, path, "extra"],
    ]
    let invalidGUIDs = ["", "bad-guid", "0", "-1", "+1", "01", " 1", "1.5",
                        "18446744073709551616", "1" + metacharacters]
    invalid += invalidGUIDs.map { ["destroy", pool, $0] }
    for operation in ["rename", "finish-rename"] {
        invalid += [[operation, pool], [operation, pool, renamed], [operation, pool, renamed, guid, "--finalize"],
                    [operation, "bad/name", renamed, guid]]
        invalid += ["", "9pool", "bad/name", "raidz", "Finder name", "pool\n", pool, pool.uppercased(),
                    String(repeating: "a", count: 64), renamed + metacharacters].map { [operation, pool, $0, guid] }
        invalid += invalidGUIDs.map { [operation, pool, renamed, $0] }
    }
    for finalize in [false, true] {
        for request in invalid where request.count == 4 && request[0] == "rename" {
            try require((try? Request.renameCommand(old: request[1], new: request[2],
                                                    guid: request[3], finalize: finalize)) == nil,
                        "accepted invalid GUI rename input: \(request)")
        }
    }
    for operation in ["replace", "plan", "finalize"] {
        invalid += [
            [operation, pool, old], [operation, pool, old, replacement, "--confirm-replace"],
            [operation, pool, old, old], [operation, pool, old + metacharacters, replacement],
            [operation, pool, old, replacement + metacharacters],
            [operation, pool, zeroMember, replacement], [operation, pool, old, zeroMember],
        ]
    }
    for request in invalid {
        try require((try? Request.validate(request)) == nil && (try? Request.command(request)) == nil &&
                    (try? Request.guiCommand(request)) == nil,
                    "invalid menu request accepted: \(request)")
    }
}

private let guiArguments = [#"literal $HOME ' & \notes.json"#, "", "line\nbreak"]

private func guiProcessChild(_ arguments: [String]) throws {
    try require(Array(arguments.dropFirst()) == guiArguments, "GUI process altered a literal argument")
    try require(isatty(STDIN_FILENO) == 0 && isatty(STDOUT_FILENO) == 0 && isatty(STDERR_FILENO) == 0,
                "GUI helper inherited a terminal descriptor")
    var input = UInt8(0)
    try require(read(STDIN_FILENO, &input, 1) == 0, "GUI stdin must be closed to interactive input")
    FileHandle.standardError.write(Data(repeating: 68, count: 256 * 1024))
    FileHandle.standardError.write(Data("\nsynthetic diagnostic\n".utf8))
    switch arguments[0] {
    case "ready":
        FileHandle.standardOutput.write(Data(repeating: 65, count: 64 * 1024))
        FileHandle.standardOutput.write(Data(repeating: 66, count: 256 * 1024))
        exit(0)
    case "denied": exit(125)
    case "failed": exit(7)
    default: throw TestFailure(message: "unknown GUI process test mode")
    }
}

private func testGUIProcess() throws {
    let executable = URL(fileURLWithPath: CommandLine.arguments[0])
    func run(_ mode: String) throws -> Data {
        try Tools.runGUIProcess(executable, ["--gui-process-child", mode] + guiArguments)
    }
    try require(try run("ready") == Data(repeating: 65, count: 64 * 1024),
                "retain the start of the report while both GUI output streams fully drain")
    let denied = AccessPlan.unavailable
    for (mode, authorization) in [("denied", true), ("failed", false)] {
        do {
            _ = try run(mode)
            throw TestFailure(message: "GUI helper unexpectedly succeeded")
        } catch let error as GUIProcessError {
            try require(error.status == (authorization ? 125 : 7) && error.reason.hasPrefix(denied) == authorization &&
                        error.reason.hasSuffix("synthetic diagnostic"),
                        "preserve the correct graphical error and its diagnostic")
        }
    }
}

private func testArchiveAction() throws {
    let original = URL(fileURLWithPath: "/tmp/OpenZFS lab/Original $' folder", isDirectory: true)
    let stored = URL(fileURLWithPath: "/tmp/OpenZFS lab/Pool copy.aar")
    let restored = URL(fileURLWithPath: "/tmp/OpenZFS lab/Restored folder", isDirectory: true)
    try require(ArchiveAction.create.arguments(source: original, destination: stored) ==
                ["--gui", "archive", "create", original.path, stored.path],
                "the menu forwards the original and new archive as literal path arguments")
    try require(ArchiveAction.restore.arguments(source: stored, destination: restored) ==
                ["--gui", "archive", "restore", stored.path, restored.path],
                "the menu passes the selected archive and new restore directory to the real CLI")
    try require(try ArchiveAction.receipt(Data("OpenZFS-Archive-DeviceFlush\n".utf8)).notice == nil,
                "a confirmed device flush needs no further notice")
    try require(try ArchiveAction.receipt(Data("archive output\nOpenZFS-Archive-FileSync\n".utf8)).notice != nil,
                "a filesystem-only sync has a localized completion notice")
    do {
        _ = try ArchiveAction.receipt(Data())
        throw TestFailure(message: "accepted archive completion without a receipt")
    } catch is PoolFailure {}
    let findings = Data(#"""
        {"entries":3,"nativeACLs":0,"largeResourceForks":0,"differentOwners":0,"unchecked":0,
         "specialModes":0,"limitedFlags":0,"largeExtendedAttributes":0,"specialFiles":1,
         "nonNativeExtendedAttributes":1,"systemManagedExtendedAttributes":2,
         "incompatibleExtendedAttributes":0,"oversizedNativeAttributeSets":0,
         "ownershipEnabled":true,"aclReadable":true,"examples":["\"only-data\"","\"named pipe\""]}
        """#.utf8)
    let report = try JSONDecoder().decode(CopyAssessmentView.self, from: findings).description
    try require(report.contains("\"only-data\"") && report.contains("\"named pipe\"") &&
                report.contains("zfs-fskit archive check-source") && report.contains("APFS"),
                "the localized source report shows affected paths and follow-up checks")
}

private func testCreateRecoveryReceipt() throws {
    let drives = Array(creationDrives.prefix(2))
    let proposal = PoolProposal(name: "recover-create", layout: .mirror, drives: drives)
    let record = PoolRecord(pool: proposal.name, members: drives.map(\.uuid), sizes: drives.map(\.size),
                            guid: guid, layout: .mirror)
    func receipt(_ record: PoolRecord) throws -> String {
        "OpenZFS-Create-Recovery " + String(decoding: try JSONEncoder().encode(record), as: UTF8.self) + "\n"
    }
    func status(_ status: Int32, _ message: String) -> GUIProcessError {
        GUIProcessError(status: status, output: Data(message.utf8), reason: "Synthetic refusal")
    }
    let valid = try receipt(record)
    try require(Request.creationRecoveryRecord(status(126, valid), proposal: proposal) == record,
                "preserve the exact checked receipt for an already created pool")
    try require(Request.creationRecoveryRecord(status(125, valid), proposal: proposal) == nil &&
                Request.creationRecoveryRecord(status(126, valid + valid), proposal: proposal) == nil,
                "reject cancellation without create evidence or multiple recovery receipts")
    let invalid = [
        PoolRecord(pool: "other-pool", members: record.members, sizes: record.sizes, guid: guid, layout: .mirror),
        PoolRecord(pool: record.pool, members: Array(record.members.reversed()), sizes: record.sizes, guid: guid, layout: .mirror),
        PoolRecord(pool: record.pool, members: record.members, sizes: [size, size], guid: guid, layout: .mirror),
        PoolRecord(pool: record.pool, members: record.members, sizes: record.sizes, guid: guid, layout: .raidz1),
        PoolRecord(pool: record.pool, members: record.members, sizes: record.sizes, guid: "0", layout: .mirror),
    ]
    for candidate in invalid {
        try require(try Request.creationRecoveryRecord(status(126, receipt(candidate)), proposal: proposal) == nil,
                    "reject a receipt whose pool identity or selected devices differ")
    }
}

private func testGUIProgress() throws {
    let resilver = PoolScanProgress(resilvering: true, examined: 10, estimated: 25, processed: 3)
    let scrub = PoolScanProgress(resilvering: false, examined: 10, estimated: 25, processed: 3)
    try require(PoolScanProgress.parse("\(pool): resilver: 10 of 25 bytes examined, 3 bytes resilvered",
                                       pool: pool) == resilver, "retain a checked resilver progress update")
    try require(PoolScanProgress.parse("\(pool): scrub: 10 of 25 bytes examined, 3 bytes repaired",
                                       pool: pool) == scrub, "retain a checked scrub progress update")
    let locale = Locale(identifier: "en_US")
    let rebuilt = ["3 B rekonstruiert", "3 B reconstructed", "3 o reconstruits", "3 B reconstruidos"]
    let repaired = ["3 B repariert", "3 B repaired", "3 o réparés", "3 B reparados"]
    let examinedAndEstimate = ["10 B untersucht · 25 B von ZFS geschätzt", "10 B examined · 25 B estimated by ZFS",
                               "10 o examinés · 25 o estimés par ZFS", "10 B examinados · 25 B estimados por ZFS"]
    let unknown = ["Keine ZFS-Schätzung verfügbar", "No ZFS estimate available",
                   "Pas d’estimation ZFS", "Estimación de ZFS no disponible"]
    let initial = PoolScanProgress.parse("\(pool): scrub: 0 of 0 bytes examined, 0 bytes repaired", pool: pool)
    for (index, language) in InstallLanguage.allCases.enumerated() {
        let rebuildText = resilver.text(language: language, locale: locale)
        let scrubText = scrub.text(language: language, locale: locale)
        try require(rebuildText.contains(examinedAndEstimate[index]) && rebuildText.hasSuffix(rebuilt[index]) &&
                    scrubText.contains(examinedAndEstimate[index]) && scrubText.hasSuffix(repaired[index]) &&
                    !rebuildText.contains("%") && !scrubText.contains("%"),
                    "label the exact counters and ZFS estimate separately in \(language)")
        try require(initial?.text(language: language, locale: locale).contains(unknown[index]) == true,
                    "display counters when the ZFS estimate is unavailable in \(language)")
    }
    let phase = "\(pool): resilver: 8800000000000 of 7800000000000 bytes examined,"
    let earlier = PoolScanProgress.parse(phase + " 999999999999 bytes resilvered", pool: pool)
    let later = PoolScanProgress.parse(phase + " 1000000000000 bytes resilvered", pool: pool)
    try require(earlier?.examined == 8_800_000_000_000 && earlier?.estimated == 7_800_000_000_000 &&
                later?.examined == earlier?.examined && later?.estimated == earlier?.estimated &&
                earlier?.text(language: .en, locale: locale).hasSuffix("999,999,999,999 B reconstructed") == true &&
                later?.text(language: .en, locale: locale).hasSuffix("1,000,000,000,000 B reconstructed") == true,
                "show increments in reconstructed bytes after the examined count exceeds the estimate and stops changing")
    let maximum = PoolScanProgress.parse("\(pool): scrub: \(UInt64.max) of 1 bytes examined, \(UInt64.max) bytes repaired", pool: pool)
    try require(maximum?.text(language: .en, locale: locale).hasSuffix("18,446,744,073,709,551,615 B repaired") == true,
                "format the full unsigned byte count exactly")
    for line in ["wrong-pool: scrub: 10 of 25 bytes examined, 3 bytes repaired",
                 "\(pool): scrub: 10 of 25 bytes examined, 3 bytes resilvered",
                 "\(pool): scrub: -1 of 25 bytes examined, 3 bytes repaired",
                 "\(pool): scrub: +1 of 25 bytes examined, 3 bytes repaired",
                 "\(pool): scrub: 10 of 25 bytes examined, -1 bytes repaired",
                 "\(pool): scrub: 10 of 25 bytes examined, 18446744073709551616 bytes repaired"] {
        try require(PoolScanProgress.parse(line, pool: pool) == nil,
                    "reject malformed or unrelated pool progress: \(line)")
    }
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

private func testBootImportReservation(_ mode: String) throws {
    let home = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    let library = home.appendingPathComponent("Library", isDirectory: true)
    let support = library.appendingPathComponent("Application Support", isDirectory: true)
    let environment = ProcessInfo.processInfo.environment
    try require(getuid() > 0 && geteuid() == getuid() &&
                home.deletingLastPathComponent().lastPathComponent == ".local-build" &&
                home.lastPathComponent.hasPrefix("openzfs-menu-reservation.") &&
                environment["HOME"] == home.path &&
                environment["CFFIXED_USER_HOME"] == home.path &&
                Catalog.base.path == support.appendingPathComponent("OpenZFS-FSKit").path,
                "import reservation test requires its synthetic home")
    for folder in [home, library, support] {
        var metadata = stat()
        try require(lstat(folder.path, &metadata) == 0 && metadata.st_uid == getuid() &&
                    metadata.st_mode & S_IFMT == S_IFDIR && metadata.st_mode & 0o077 == 0,
                    "import reservation fixture directories must be private and owned by the test user")
    }

    try Catalog.prepare()
    let plan = BootPlan(PoolRecord(pool: pool, members: members, sizes: Array(repeating: size, count: 4), guid: guid))
    let fd = try plan.openPoolLock()
    defer { close(fd) }
    let acquired = try BootPlan.lockIfAvailable(fd)
    if mode == "contend" {
        try require(!acquired, "the winner should exclude a concurrent worker")
        return
    }
    try require(acquired, "acquire the synthetic pool lock")
    switch mode {
    case "export-mark":
        try require(try !Catalog.exportPending(plan.record), "a new pool has no pending export")
        try Catalog.markExportPending(plan.record)
    case "export-verify":
        try require(try Catalog.exportPending(plan.record), "an unconfirmed export survives worker exit")
        let sameName = PoolRecord(pool: pool, members: members, sizes: plan.record.sizes, guid: "91")
        try require(try !Catalog.exportPending(sameName), "an export marker belongs to its pool GUID")
        let session = Session(tools: .installed, record: plan.record)
        let attached = Mounted(pool: pool, path: "/Volumes/menu-test", id: [42, 64], readOnly: false)
        let mountedPool = Mounted(pool: pool, path: attached.path + "-1", id: [43, 64], readOnly: false)
        let sameID = Mounted(pool: "other-pool", path: "/Volumes/other-pool", id: attached.id, readOnly: false)
        let samePath = Mounted(pool: "other-pool", path: attached.path, id: [43, 64], readOnly: false)
        let unrelated = Mounted(pool: "other-pool", path: sameID.path, id: [44, 64], readOnly: false)
        let receipt = Catalog.activityDir.appendingPathComponent(pool + ".mount.json")
        try Catalog.rememberMount(plan.record, volume: attached)
        let unverified: [() throws -> [Mounted]] = [
            { [mountedPool] }, { [sameID] }, { [samePath] }, { throw PoolFailure("getmntinfo") },
        ]
        for listMounts in unverified {
            do {
                try session.completeExport(attached: attached, listMounts: listMounts)
                throw TestFailure(message: "an unverified unmount must prevent export confirmation")
            } catch is Session.UnconfirmedExport {}
            try require(try Catalog.exportPending(plan.record) && FileManager.default.fileExists(atPath: receipt.path),
                        "both recovery records must survive an unverified unmount")
        }
        try session.completeExport(attached: attached) { [unrelated] }
        session.noteFailure(Session.MountFailureAfterExport(cause: PoolFailure("mount command failed after export")))
        let done = try Catalog.read(Catalog.statusFile(pool), as: Activity.self)
        try require(try !Catalog.exportPending(plan.record) && !FileManager.default.fileExists(atPath: receipt.path) &&
                    done.operation == "export" && done.state == "done",
                    "a confirmed export of the unmounted pool clears both recovery records")
        session.noteFailure(PoolFailure("next attempt failed its read-only preflight"))
        let failed = try Catalog.read(Catalog.statusFile(pool), as: Activity.self)
        try require(failed.operation == "mount" && failed.state == "failed",
                    "a prior clean export cannot hide a new preflight failure")
    case "late-intents":
        let session = Session(tools: .installed, record: plan.record)
        var sources = Set<String>()
        for _ in 0..<2 {
            try require(try !Catalog.exportPending(plan.record), "a confirmed export enables a new mount attempt")
            try Catalog.markExportPending(plan.record)
            sources.insert(try Catalog.beginMount(plan.record))
            try session.completeExport(attached: nil, listMounts: { [] })
        }
        try require(sources.count == 2 && !Catalog.exportPending(plan.record),
                    "a later attempt can proceed before an earlier FSKit request publishes")
    case "late-publish":
        let files = try FileManager.default.contentsOfDirectory(at: Catalog.activityDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("mount-attempt-") }
        try require(files.count == 2 && !Catalog.exportPending(plan.record),
                    "confirmed absence and subsequent retries keep each unresolved mount intent")
        for path in files {
            let intent = try Catalog.read(path, as: MountReceipt.self)
            guard let source = intent.source else { throw TestFailure(message: "missing tagged source") }
            let late = Mounted(pool: pool, path: "/Volumes/menu-test-late-renamed", id: [42, 64], readOnly: false, source: source)
            let untagged = Mounted(pool: pool, path: late.path, id: late.id, readOnly: false)
            try require(Catalog.interruptedMount(plan.record, mounts: [late]) &&
                        !Catalog.interruptedMount(plan.record, mounts: [untagged]),
                        "a late mount after worker exit must match its own tagged intent")
            Catalog.clearMountReceipt(plan.record, volume: late)
            Catalog.clearMountReceipt(plan.record, volume: late)
            try require(!Catalog.interruptedMount(plan.record, mounts: [late]), "retire only the detached attempt")
        }
    case "preflight":
        let finished = DispatchSemaphore(value: 0)
        let module = BootPlan.ModuleProbe(check: {
            _ = finished.wait(timeout: .now() + 10)
            return false
        })
        let proof = module.ready(after: {
            FileHandle.standardOutput.write(Data("read-only preflight running\n".utf8))
            _ = readLine()
            finished.signal()
            module.wait(upTo: 5)
            return true
        }, deadline: ProcessInfo.processInfo.systemUptime + 10)
        let marker = Catalog.activityDir.appendingPathComponent(pool + ".connected")
        try require(proof == nil && !FileManager.default.fileExists(atPath: marker.path),
                    "an unavailable extension must leave startup unreserved for the next worker")
    case "hold":
        try plan.reserveImport()
        FileHandle.standardOutput.write(Data("import reserved\n".utf8))
        _ = readLine()
    case "retry":
        let marker = Catalog.activityDir.appendingPathComponent(pool + ".connected")
        let stored = try Catalog.read(marker, as: String.self)
        try require(try BootPlan.importReserved(at: marker, session: stored),
                    "the killed worker should leave a valid reservation")
        do {
            try plan.reserveImport()
            throw TestFailure(message: "a second worker reserved the same import after the winner was killed")
        } catch let error as PoolFailure {
            try require(error.reason == "OpenZFS – session", "the existing reservation must block a second import")
        }
    default:
        throw TestFailure(message: "unknown import reservation test mode")
    }
}

private func testGUIActivity() throws {
    let fm = FileManager.default
    let home = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
    let support = home.appendingPathComponent("Library/Application Support/OpenZFS-FSKit")
    let environment = ProcessInfo.processInfo.environment
    try require(home.lastPathComponent.hasPrefix("openzfs-menu-reservation.") &&
                environment["CFFIXED_USER_HOME"] == home.path && Catalog.base.path == support.path,
                "GUI activity test requires its synthetic home")
    let record = try testRecord()
    let tools = Tools(host: home.appendingPathComponent("Synthetic.app", isDirectory: true))
    let directory = tools.cli.deletingLastPathComponent()
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    try JSONEncoder().encode(record).write(to: directory.appendingPathComponent("record.json"))
    let activityURL = Catalog.statusFile(pool)
    try fm.createSymbolicLink(at: directory.appendingPathComponent("activity.json"),
                              withDestinationURL: activityURL)
    let script = #"""
        #!/bin/sh
        set -eu
        directory=$(/usr/bin/dirname "$0")
        if [ "$1" = inspect ]; then
            exec /bin/cat "$directory/record.json"
        fi
        [ "$1" = --gui ] && [ "$2" = --expect-record ] || exit 78
        printf '%s' "$3" > "$directory/received.json"
        shift 2
        if [ "$2" = register-created ]; then exit 0; fi
        [ "$2" = zpool ]
        /usr/bin/grep -Fq '"state":"running"' "$directory/activity.json"
        case "$3" in
            status) printf '%s guid=%s RAIDZ1\nroot  ONLINE read=0 write=0 checksum=0\n' "$4" "\#(guid)" ;;
            scrub) exit 125 ;;
            *) exit 77 ;;
        esac
        """#
    try Data(script.utf8).write(to: tools.cli)
    try require(chmod(tools.cli.path, 0o700) == 0, "could not prepare the test CLI")

    let report = try Request.runGUI(["status", pool], expecting: record, tools: tools, verify: { _ in })
    try require(report.hasPrefix("\(pool) guid=\(guid) RAIDZ1\n"), "capture the registered pool's GUI report")
    let received = try Data(contentsOf: directory.appendingPathComponent("received.json"))
    try require(try JSONDecoder().decode(PoolRecord.self, from: received) == record,
                "deliver the selected registration to the CLI process")
    let completed = try Catalog.read(activityURL, as: Activity.self)
    try require(completed.guid == guid && completed.operation == "status" && completed.state == "done",
                "successful registered activity must transition from running to done")
    do {
        _ = try Request.runGUI(["scrub", pool], expecting: record, tools: tools, verify: { _ in })
        throw TestFailure(message: "a canceled GUI operation succeeded")
    } catch let error as GUIProcessError where error.status == 125 {
        let failed = try Catalog.read(activityURL, as: Activity.self)
        try require(failed.guid == guid && failed.operation == "scrub" && failed.state == "failed" && !failed.active,
                    "authorization cancellation must clear the registered operation's busy status")
    }

    let stale = PoolRecord(pool: pool, members: members, sizes: record.sizes, guid: "91")
    try require((try? Request.runGUI(["status", pool], expecting: stale, tools: tools, verify: { _ in })) == nil,
                "reject the operation when another registration has reused the pool name")
    let unchanged = try Catalog.read(activityURL, as: Activity.self)
    try require(unchanged.operation == "scrub" && unchanged.state == "failed",
                "a rejected stale request must not overwrite the current operation")

    let drives = Array(creationDrives.prefix(2))
    let recovery = PoolRecord(pool: "recover-create", members: drives.map(\.uuid), sizes: drives.map(\.size),
                              guid: guid, layout: .mirror)
    try Request.rememberCreateRecovery(recovery)
    try Request.rememberCreateRecovery(recovery)
    try require(Catalog.creationRecoveries() == [recovery], "remember one private persistent recovery receipt")
    let other = PoolRecord(pool: recovery.pool, members: recovery.members, sizes: recovery.sizes, guid: "91", layout: .mirror)
    try require((try? Request.rememberCreateRecovery(other)) == nil && Catalog.creationRecoveries() == [recovery],
                "a conflicting receipt must never overwrite the existing recovery")
    _ = try Request.runGUI(["register-created", recovery.pool], expecting: recovery, tools: tools, verify: { _ in })
    try require(Catalog.creationRecoveries().isEmpty, "successful recovery should remove the matching receipt")
}

private func testSetupLanguage() throws {
    let setupCommands = [["--access-ready"], ["--enable-access"], ["--list-registered-pools"], ["--enable-boot", pool]]
    for command in setupCommands {
        let legacy = MenuSetupLanguage.parse(command)
        try require(legacy?.command == command && legacy?.language == nil, "direct setup keeps the system language")
        for language in InstallLanguage.allCases {
            let arguments = MenuSetupLanguage.arguments(command, language: language)
            let invocation = MenuSetupLanguage.parse(arguments)
            try require(invocation?.command == command && invocation?.language == language, "preserve setup command and language")
        }
        try require(MenuSetupLanguage.parse(command + ["--language"]) == nil &&
                    MenuSetupLanguage.parse(command + ["--language", "it"]) == nil &&
                    MenuSetupLanguage.parse(command + ["--language", "de", "--language", "es"]) == nil,
                    "reject malformed language arguments")
    }
    let otherCommands = [[], ["--login-menu"], ["--boot-mount", "early", "--selected"],
                         ["--boot-mount", "background", pool], ["--action", "mount", pool]]
    for command in otherCommands {
        let invocation = MenuSetupLanguage.parse(command)
        try require(invocation?.command == command && invocation?.language == nil, "independent starts keep the system language")
        let extra = command + ["--language", "de"]
        let withFlag = MenuSetupLanguage.parse(extra)
        try require(withFlag?.command == extra && withFlag?.language == nil, "scope the language option to setup commands")
    }

    let translations: [(InstallLanguage, String, String)] = [
        (.de, "Installiere OpenZFS zuerst.", "Poolverwaltung für dieses Benutzerkonto einrichten."),
        (.en, "Install OpenZFS first.", "Set up pool management for this user account."),
        (.fr, "Installez d’abord OpenZFS.", "Configurer la gestion des pools pour ce compte."),
        (.es, "Instala OpenZFS primero.", "Configurar la gestión de pools para esta cuenta."),
    ]
    for (language, diagnostic, prompt) in translations {
        let arguments = MenuSetupLanguage.arguments(["--enable-access"], language: language)
        let invocation = MenuSetupLanguage.parse(arguments)
        try MenuSetupLanguage.$selected.withValue(invocation?.language) {
            do {
                try Tools(host: URL(fileURLWithPath: "/")).verify()
                throw TestFailure(message: "synthetic host must fail before signing checks")
            } catch let failure as PoolFailure {
                try require(failure.reason == diagnostic, "verify uses the setup language on its worker thread")
            }
            let script = "synthetic script"
            let authorization = BootPlan.authorizationArguments(script, prompt: .access)
            try require(authorization.suffix(2) == [script, "OpenZFS FSKit – " + prompt],
                        "the admin dialog receives the localized OpenZFS prompt as a separate argument")
        }
        try require(MenuSetupLanguage.current == .preferred, "the setup override ends with the command")
    }
    try require(InstallLanguage.preferred(from: ["ja-JP"]) == .en, "unsupported system languages fall back to English")
}

private func testAccessProvisioning() throws {
    let uid: uid_t = 501
    let user = "pool-owner"
    let group = "staff"
    let home = "/Users/Pool Owner"
    let menu = URL(fileURLWithPath: home + BootPlan.menuExecutable)
    let jobs = try AccessPlan.jobs(uid: uid, user: user, group: group, home: home)
    let decoder = PropertyListDecoder()
    let listener = try decoder.decode(AccessPlan.Job.self, from: jobs.listener.encode())
    try require(listener.Label == "org.openzfsonosx.fskit.access" &&
                listener.ProgramArguments == [AccessPlan.broker.path, "--access-listener", "501"] &&
                listener.UserName == nil && listener.MachServices == [AccessPlan.label: true],
                "enroll exactly one ordinary UID in the root storage listener")
    let startup = try decoder.decode(AccessPlan.Job.self, from: jobs.startup.encode())
    try require(startup.Label == AccessPlan.startupLabel && startup.UserName == user && startup.GroupName == group &&
                startup.ProgramArguments == [menu.path, "--boot-mount", "early", "--selected"] &&
                startup.EnvironmentVariables == ["HOME": home, "USER": user, "LOGNAME": user] &&
                startup.RunAtLoad == true && startup.MachServices == nil,
                "startup runs only as the enrolled user and resolves a private selection")
    let login = try decoder.decode(AccessPlan.Job.self, from: AccessPlan.loginJob(menu: menu))
    try require(login.ProgramArguments == [menu.path, "--boot-mount", "login", "--selected"] &&
                login.LimitLoadToSessionType == "Aqua" && login.RunAtLoad == true,
                "the login fallback reads the same selection")
    let domain = "gui/501"
    let plist = URL(fileURLWithPath: home + "/Library/LaunchAgents/" + BootPlan.label + ".login.plist")
    func listing(_ arguments: [String], path: URL = plist) -> Data {
        let fields = arguments.map { "\t\t" + $0 }.joined(separator: "\n")
        return Data("""
            \(domain)/\(BootPlan.label).login = {
            \tpath = \(path.path)
            \ttype = LaunchAgent
            \tprogram = \(menu.path)
            \targuments = {
            \(fields)
            \t}
            }
            """.utf8)
    }
    let prefix = [menu.path, "--boot-mount", "login"]
    try require(AccessPlan.loginJobState(listing(prefix + ["--selected"]), menu: menu, domain: domain, plist: plist) == .current &&
                AccessPlan.loginJobState(listing(prefix + ["old-pool"]), menu: menu, domain: domain, plist: plist) == .legacy &&
                AccessPlan.loginJobState(listing(prefix + ["--unverified"]), menu: menu, domain: domain, plist: plist) == .conflict &&
                AccessPlan.loginJobState(listing(prefix + ["--selected"], path: menu), menu: menu, domain: domain, plist: plist) == .conflict,
                "recovery only restarts the known legacy or current login agent")
    try require((try? AccessPlan.jobs(uid: 0, user: user, group: group, home: home)) == nil &&
                (try? AccessPlan.jobs(uid: uid, user: "root", group: group, home: home)) == nil &&
                (try? AccessPlan.jobs(uid: uid, user: user, group: "wheel", home: home)) == nil &&
                (try? AccessPlan.jobs(uid: uid, user: user, group: group, home: "/tmp/user\nname")) == nil,
                "root identities and unsafe paths are rejected")

    let fm = FileManager.default
    let fixture = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("access-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: fixture) }
    let contents = fixture.appendingPathComponent("Owner's payload")
    for path in BootPlan.files {
        let source = contents.appendingPathComponent(path)
        try fm.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(path.utf8).write(to: source)
    }
    let oldJobs = (listener: Data("old listener".utf8), startup: Data("old startup".utf8))
    let install = try AccessPlan.installScript(contents: contents, jobs: jobs, team: "ABCDEFGHIJ",
                                               identifier: "org.example.fskit", migration: nil)
    let migrate = try AccessPlan.installScript(contents: contents, jobs: jobs, team: "ABCDEFGHIJ",
                                               identifier: "org.example.fskit", migration: oldJobs)
    let update = try AccessPlan.updateScript(contents: contents, team: "ABCDEFGHIJ",
                                             identifier: "org.example.fskit", previous: oldJobs)
    let repair = AccessPlan.repairScript(previous: oldJobs)
    try require(!install.contains("/bin/launchctl bootout system/\(BootPlan.label)\n") &&
                migrate.contains("/bin/launchctl bootout system/\(BootPlan.label)\n") &&
                migrate.contains("restore_listener=yes") && migrate.contains("restore_startup=yes"),
                "legacy startup is retired only when migration can restore it")
    try require(update.contains("/bin/mv \"$root\" previous") && update.contains("/bin/mv \"$stage/previous\" \"$root\""),
                "the previous protected payload is preserved until the update succeeds")
    try require(repair.contains("if ! /bin/launchctl print system/\(AccessPlan.label)") &&
                repair.contains("if ! /bin/launchctl print system/\(AccessPlan.startupLabel)") &&
                repair.contains("test \"$committed\" = no && test \"$listener_loaded\" = yes"),
                "repair only loads missing jobs and never stops a previously running listener")
    for script in [install, migrate, update] {
        try require(script.contains(BootPlan.shellQuote(contents.appendingPathComponent(BootPlan.files[0]).path)) &&
                    script.contains("codesign --verify --strict") && script.contains("payload/Frameworks/*.dylib"),
                    "the fixed privileged payload preserves literal paths and verifies its binaries and libraries")
        let url = fixture.appendingPathComponent("setup.sh")
        try Data(script.utf8).write(to: url)
        _ = try Tools.runGUIProcess(URL(fileURLWithPath: "/bin/sh"), ["-n", url.path])
    }
    let repairFile = fixture.appendingPathComponent("repair.sh")
    try Data(repair.utf8).write(to: repairFile)
    _ = try Tools.runGUIProcess(URL(fileURLWithPath: "/bin/sh"), ["-n", repairFile.path])
}

private func testStartupSelection(_ record: PoolRecord) throws {
    let managed = BootPlan(record, managed: true)
    try require(managed.clientBroker == AccessPlan.broker, "use the enrolled protected broker")
    try require(managed.command("status") == ["--access", "status", record.pool] + record.slots + [record.guid],
                "readonly startup status pins the selected pool GUID")
    try require(managed.command("serve") == ["--access", "serve-checked", record.pool] + record.slots + [record.guid],
                "writable startup uses the same member order and GUID")
    guard let resolved = realpath(FileManager.default.temporaryDirectory.path, nil) else {
        throw TestFailure(message: "resolve the startup fixture directory")
    }
    defer { free(resolved) }
    let dir = URL(fileURLWithPath: String(cString: resolved)).appendingPathComponent(UUID().uuidString)
    guard mkdir(dir.path, 0o700) == 0 else { throw TestFailure(message: "private startup fixture") }
    defer { try? FileManager.default.removeItem(at: dir) }
    try require(try BootPlan.readSelection(in: dir) == nil, "no startup selection")
    func failAgent() throws { throw PoolFailure("synthetic login agent failure") }
    try require((try? BootPlan.enableSelection(record, in: dir, configureAgents: failAgent)) == nil &&
                (try BootPlan.readSelection(in: dir)) == nil,
                "a failed login setup rolls back a new startup selection")
    try BootPlan.enableSelection(record, in: dir) {}
    try require((try? BootPlan.enableSelection(record, in: dir, configureAgents: failAgent)) == nil &&
                (try BootPlan.readSelection(in: dir)) == record,
                "a failed retry keeps an existing startup selection")
    try BootPlan.writeSelection(record, in: dir)
    try require(try BootPlan.readSelection(in: dir) == record, "the full registered identity is pinned")
    // A pool named "auto-start" has an activity file in this directory too.
    try Data("activity".utf8).write(to: dir.appendingPathComponent("auto-start.json"))
    try require(try BootPlan.readSelection(in: dir) == record, "pool activity must never overwrite the selection")
    let file = dir.appendingPathComponent(".startup-selection.json")
    guard chmod(file.path, 0o644) == 0 else { throw TestFailure(message: "fixture chmod") }
    do {
        _ = try BootPlan.readSelection(in: dir)
        throw TestFailure(message: "owner-private selection required")
    } catch is PoolFailure {}
    try BootPlan.writeSelection(record, in: dir)
    let link = dir.appendingPathComponent("alias")
    guard Darwin.link(file.path, link.path) == 0 else { throw TestFailure(message: "fixture link") }
    do {
        _ = try BootPlan.readSelection(in: dir)
        throw TestFailure(message: "a multiply linked selection must be rejected")
    } catch is PoolFailure {}
    try BootPlan.removeSelection(in: dir)
    try BootPlan.removeSelection(in: dir)
    guard symlink(link.path, file.path) == 0 else { throw TestFailure(message: "fixture symlink") }
    do {
        _ = try BootPlan.readSelection(in: dir)
        throw TestFailure(message: "a symlink cannot select a startup pool")
    } catch is PoolFailure {}
    try BootPlan.removeSelection(in: dir)
    try require(try BootPlan.readSelection(in: dir) == nil, "selection removal is idempotent")
}

@main
struct MenuTests {
    @MainActor
    static func main() async throws {
        switch Array(CommandLine.arguments.dropFirst()) {
        case ["--test-foreground"]: return try testForeground()
        case let arguments where arguments.count == 2 && arguments[0] == "--test-import-reservation":
            return try testBootImportReservation(arguments[1])
        case ["--test-gui-activity"]: return try testGUIActivity()
        case ["--test-service-qos"]:
            try require(qos_class_self().rawValue >= QOS_CLASS_USER_INITIATED.rawValue,
                        "the launched child must not fall back to utility QoS")
            return
        case ["--foreground-child"]: return try foregroundChild()
        case let arguments where arguments.count == guiArguments.count + 2 && arguments[0] == "--gui-process-child":
            return try guiProcessChild(Array(arguments.dropFirst()))
        default: break
        }
        let service = Session.poolService()
        try require(!service.isRunning && service.qualityOfService == .userInitiated,
                    "the pool service must have its QoS set before launch")
        service.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        service.arguments = ["--test-service-qos"]
        try service.run()
        service.waitUntilExit()
        try require(service.terminationReason == .exit && service.terminationStatus == 0,
                    "verify effective QoS in a synthetic pool service")
        let record = try testRecord()
        try testLayouts()
        try testProposal()
        try testCreationSelection()
        try await testCreationScan()
        try testInventory()
        try testStartupInventory(record)
        try testVolumeUsage()
        try testRows(record)
        try testInterruptedMount(record)
        try testCompression(record)
        try testRenameOffer(record)
        try testVolumeLabels()
        try testPoolRenameJournal(record)
        try testHostAction()
        try testSetupLanguage()
        try MenuSetupLanguage.$selected.withValue(.es) {
            try testBootJobs(record)
            try testBootBackgroundJob(record)
            try testAccessProvisioning()
        }
        try testBootEligibility(record)
        try testBootRetry()
        try testBootServicePolling()
        try testBootModuleReadiness()
        try testBootReadOnlyPreflight()
        try testBootReadOnlyStatus(record)
        try testBootMarkerFile()
        try testStartupSelection(record)
        try testRequests(record)
        try testGUIProcess()
        try testArchiveAction()
        try testGUIProgress()
        try testCreateRecoveryReceipt()
        print("FSKit menu state and request tests passed.")
    }
}
