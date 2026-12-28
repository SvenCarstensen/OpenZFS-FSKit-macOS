// SPDX-License-Identifier: CDDL-1.0
import Foundation
import Darwin
import IOKit

struct PoolFailure: LocalizedError {
    let reason: String
    init(_ reason: String) { self.reason = reason }
    var errorDescription: String? { reason }
}

func word(_ de: String, _ en: String, _ fr: String, _ es: String) -> String {
    switch MenuSetupLanguage.current {
    case .de: de
    case .en: en
    case .fr: fr
    case .es: es
    }
}

func nameOK(_ name: String) -> Bool {
    name.range(of: #"\A[A-Za-z][A-Za-z0-9._-]{0,62}\z"#, options: .regularExpression) != nil &&
        !["mirror", "raidz", "draid", "spare", "log"].contains(name)
}

func capture(_ url: URL, _ args: [String], qualityOfService: QualityOfService? = nil) throws -> Data {
    let process = Process(), pipe = Pipe()
    process.executableURL = url
    process.arguments = args
    if let qualityOfService { process.qualityOfService = qualityOfService }
    process.standardOutput = pipe
    process.standardError = FileHandle.standardError
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
        throw PoolFailure("\(url.lastPathComponent) (\(process.terminationStatus))")
    }
    return data
}

enum PoolLayout: String, Codable, CaseIterable, Sendable {
    case mirror = "MIRROR"
    case raidz1 = "RAIDZ1"
    case raidz2 = "RAIDZ2"
    case raidz3 = "RAIDZ3"

    var minimum: Int {
        switch self {
        case .mirror, .raidz1: 2
        case .raidz2: 3
        case .raidz3: 4
        }
    }

    var title: String { self == .mirror ? "Mirror" : rawValue }
    func permits(_ count: Int) -> Bool { (minimum...4).contains(count) }

    func parity(_ count: Int) -> Int { self == .mirror ? count - 1 : minimum - 1 }

    func protection(_ count: Int) -> String {
        let n = parity(count)
        if n == 1 {
            return word("Schutz beim Ausfall eines Laufwerks", "Tolerates one drive failure",
                        "Tolère la panne d’un disque", "Tolera el fallo de una unidad")
        }
        return word("Schutz beim Ausfall von \(n) Laufwerken", "Tolerates \(n) drive failures",
                    "Tolère la panne de \(n) disques", "Tolera el fallo de \(n) unidades")
    }

    func capacity(_ selection: [Partition]) -> Int64? {
        guard permits(selection.count), let size = selection.map(\.size).min(), size > 0 else { return nil }
        let (bytes, overflow) = size.multipliedReportingOverflow(by: Int64(selection.count - parity(selection.count)))
        return overflow ? nil : bytes
    }
}

func validMemberID(_ id: String) -> Bool {
    id != "00000000-0000-0000-0000-000000000000" && UUID(uuidString: id)?.uuidString == id
}

struct PoolRecord: Codable, Equatable, Sendable {
    let pool: String
    let members: [String]
    let sizes: [Int64]
    let guid: String
    var layout: PoolLayout? = nil
    var kind: PoolLayout { layout ?? .raidz1 }

    // Only the private broker protocol has four fixed slots. A trailing
    // period is unused, unlike "-" which denotes a missing pool member.
    var slots: [String] { members + Array(repeating: ".", count: max(0, 4 - members.count)) }

    func checked(_ name: String) throws -> Self {
        guard nameOK(name), name == pool, let g = UInt64(guid), g > 0, String(g) == guid,
              (layout != nil || members.count == 4), kind.permits(members.count),
              sizes.count == members.count, Set(members).count == members.count,
              members.allSatisfy(validMemberID),
              sizes.allSatisfy({ $0 >= 67108864 && $0.isMultiple(of: 4096) }) else {
            throw PoolFailure("pool.json")
        }
        return self
    }
}

extension PoolRecord {
    // Older four-drive registrations omit the key entirely. Reject explicit
    // null and invalid layouts in the same way as the command-line tools.
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        pool = try fields.decode(String.self, forKey: .pool)
        guid = try fields.decode(String.self, forKey: .guid)
        members = try fields.decode([String].self, forKey: .members)
        sizes = try fields.decode([Int64].self, forKey: .sizes)
        layout = fields.contains(.layout) ? try fields.decode(PoolLayout.self, forKey: .layout) : nil
    }
}

struct Partition: Sendable, Equatable {
    let uuid: String
    let device: String
    let parent: String
    let size: Int64
    let mediaName: String?

    init(uuid: String, device: String, parent: String, size: Int64, mediaName: String? = nil) {
        self.uuid = uuid
        self.device = device
        self.parent = parent
        self.size = size
        self.mediaName = mediaName
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.uuid == rhs.uuid && lhs.device == rhs.device && lhs.parent == rhs.parent && lhs.size == rhs.size
    }

    var description: String {
        "\(device)  ·  \(ByteCountFormatter.string(fromByteCount: size, countStyle: .decimal))  ·  \(uuid)"
    }
}

struct Inventory {
    struct Media {
        let device: String?
        let uuid: String?
        let isOpen: Bool?
    }

    struct StartupMedia {
        let device: String?
        let uuid: String?
        var size: Int64?
        var whole: Bool?
        var isOpen: Bool?
        var content: String?
        var contentHint: String?
        var parent: String?
        var invalidParent = false
    }

    private struct List: Decodable {
        struct Disk: Decodable {
            struct Part: Decodable {
                let DeviceIdentifier: String
                let DiskUUID: String?
                let Size: Int64?
                let Content: String?
                let MountPoint: String?
                let Mounted: Bool?
            }
            let DeviceIdentifier: String
            let Partitions: [Part]?
            let Content: String?
        }
        let AllDisksAndPartitions: [Disk]
    }

    private struct Details: Decodable {
        struct Name: Decodable {
            let value: String?

            init(from decoder: Decoder) {
                value = try? decoder.singleValueContainer().decode(String.self)
            }
        }

        let BusProtocol: String?
        let Content: String
        let DeviceIdentifier: String
        let DiskUUID: String?
        let ParentWholeDisk: String?
        let WholeDisk: Bool
        let Internal: Bool
        let OSInternalMedia: Bool?
        let SystemImage: Bool?
        let VirtualOrPhysical: String?
        let MountPoint: String
        let Mounted: Bool?
        let WritableMedia: Bool?
        let Writable: Bool?
        let SMARTStatus: String?
        let MediaName: Name?

        var available: Bool {
            MountPoint.isEmpty && Mounted != true && !Internal && OSInternalMedia != true && SystemImage != true &&
                (WritableMedia ?? Writable) == true && Writable != false
        }

        func partition(of parent: String) -> String? {
            guard !WholeDisk, ParentWholeDisk == parent,
                  let id = DiskUUID.flatMap(UUID.init(uuidString:))?.uuidString, validMemberID(id) else { return nil }
            return id
        }

        var displayName: String? {
            guard let name = MediaName?.value, name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
                return nil
            }
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(80))
        }
    }

    private static let supportedBuses: Set<String> = [
        "USB", "Thunderbolt", "PCI-Express", "SATA", "Serial ATA", "FireWire", "SAS",
        "USB 4", "Thunderbolt 3", "Thunderbolt 4",
    ]
    private static let zfsTypes: Set<String> = ["ZFS", "APPLE_ZFS", "6A898CC3-1DD2-11B2-99A6-080020736631"]

    var sizes: [String: Int64] = [:]
    private var devices: [String: String] = [:]
    var duplicates = Set<String>()
    var failing = Set<String>()
    var choices: [Partition] = []
    static func scan(choose: Bool = false) throws -> Inventory {
        let tool = URL(fileURLWithPath: "/usr/sbin/diskutil")
        let data = try capture(tool, ["list", "-plist"])
        return try read(data, choose: choose, media: registryMedia) { device in
            try capture(tool, ["info", "-plist", device])
        }
    }

    static func startup(_ record: PoolRecord) throws -> Inventory {
        guard let matching = IOServiceMatching("IOMedia") else { return try scan() }
        var iterator: io_iterator_t = 0
        let status = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        defer { if iterator != 0 { IOObjectRelease(iterator) } }
        guard status == KERN_SUCCESS, iterator != 0 else { return try scan() }

        let registered = Set(record.members)
        var media: [StartupMedia] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            guard let properties = registryProperties(entry) else { throw PoolFailure("IOKit inventory changed") }
            let uuid = (properties["UUID"] as? String).flatMap(UUID.init(uuidString:))?.uuidString
            var item = StartupMedia(device: properties["BSD Name"] as? String, uuid: uuid)
            if let uuid, registered.contains(uuid) {
                item.size = properties["Size"] as? Int64
                item.whole = registryBoolean(properties["Whole"])
                item.isOpen = registryBoolean(properties["Open"])
                item.content = properties["Content"] as? String
                item.contentHint = properties["Content Hint"] as? String
                (item.parent, item.invalidParent) = startupParent(entry)
            }
            media.append(item)
        }
        // A live registry change can leave an incomplete list. Retry it with a
        // fresh snapshot so a partial result cannot authorize startup.
        guard IOIteratorIsValid(iterator) != 0 else { throw PoolFailure("IOKit inventory changed") }
        return readStartup(record, media: media)
    }

    private static func registryProperties(_ entry: io_registry_entry_t) -> [String: Any]? {
        var properties: Unmanaged<CFMutableDictionary>?
        let status = IORegistryEntryCreateCFProperties(entry, &properties, nil, 0)
        let dictionary = properties?.takeRetainedValue()
        guard status == KERN_SUCCESS else { return nil }
        return dictionary as? [String: Any]
    }

    private static func registryBoolean(_ property: Any?) -> Bool? {
        guard let property = property as AnyObject?, CFGetTypeID(property) == CFBooleanGetTypeID() else { return nil }
        return CFEqual(property, kCFBooleanTrue)
    }

    private static func startupParent(_ entry: io_registry_entry_t) -> (name: String?, invalid: Bool) {
        var scheme: io_registry_entry_t = 0, whole: io_registry_entry_t = 0
        defer {
            if whole != 0 { IOObjectRelease(whole) }
            if scheme != 0 { IOObjectRelease(scheme) }
        }
        guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &scheme) == KERN_SUCCESS, scheme != 0 else {
            return (nil, false)
        }
        guard IOObjectConformsTo(scheme, "IOGUIDPartitionScheme") != 0 else { return (nil, true) }
        guard IORegistryEntryGetParentEntry(scheme, kIOServicePlane, &whole) == KERN_SUCCESS, whole != 0 else {
            return (nil, false)
        }
        guard IOObjectConformsTo(whole, "IOMedia") != 0 else { return (nil, true) }
        guard let properties = registryProperties(whole), let isWhole = registryBoolean(properties["Whole"]),
              let type = properties["Content"] as? String else { return (nil, false) }
        guard isWhole, type == "GUID_partition_scheme" else { return (nil, true) }
        return (properties["BSD Name"] as? String, false)
    }

    static func readStartup(_ record: PoolRecord, media: [StartupMedia]) -> Inventory {
        let registered = Set(record.members)
        let matches = media.compactMap { item -> (id: String, media: StartupMedia)? in
            guard let id = item.uuid.flatMap(UUID.init(uuidString:))?.uuidString, registered.contains(id) else { return nil }
            return (id, item)
        }
        let byUUID = Dictionary(grouping: matches, by: \.id)
        let deviceCounts = Dictionary(media.compactMap(\.device).map { ($0, 1) }, uniquingKeysWith: +)
        let parentCounts = Dictionary(matches.compactMap { $0.media.parent }.map { ($0, 1) }, uniquingKeysWith: +)
        func wrongContent(_ content: String?) -> Bool {
            content.map { !zfsTypes.contains($0.uppercased()) } == true
        }
        var inventory = Inventory()
        for (id, expectedSize) in zip(record.members, record.sizes) {
            guard let entries = byUUID[id], let item = entries.first?.media else { continue }
            if entries.count > 1 { inventory.duplicates.insert(id) }
            let invalidDevice = item.device.map {
                deviceCounts[$0] != 1 || $0.range(of: #"\Adisk(?:0|[1-9][0-9]*)s[1-9][0-9]*\z"#,
                                                  options: .regularExpression) == nil
            } == true
            let invalidParent = item.parent.map { parent in
                parentCounts[parent] != 1 || deviceCounts[parent, default: 0] > 1 ||
                    parent.range(of: #"\Adisk(?:0|[1-9][0-9]*)\z"#, options: .regularExpression) == nil ||
                    item.device.map { !$0.hasPrefix(parent + "s") } == true
            } == true
            if entries.count > 1 || invalidDevice || invalidParent || item.invalidParent || item.whole == true ||
                wrongContent(item.content) || wrongContent(item.contentHint) ||
                item.size.map({ $0 != expectedSize }) == true {
                inventory.sizes[id] = item.size ?? 0
                continue
            }
            // Media can gain its BSD name or GPT parent after the UUID is visible.
            // Disk Arbitration or another process may still hold the partition.
            guard let device = item.device, item.parent != nil, let size = item.size, item.whole == false,
                  item.isOpen == false, item.content != nil, item.contentHint != nil else { continue }
            inventory.sizes[id] = size
            inventory.devices[id] = device
        }
        return inventory
    }

    private static func registryMedia(_ device: String) -> Media? {
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, device) else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOObjectConformsTo(service, "IOMedia") != 0,
              let name = IORegistryEntryCreateCFProperty(service, "BSD Name" as CFString, nil, 0)?.takeRetainedValue() as? String,
              let uuid = IORegistryEntryCreateCFProperty(service, "UUID" as CFString, nil, 0)?.takeRetainedValue() as? String,
              let open = IORegistryEntryCreateCFProperty(service, "Open" as CFString, nil, 0)?.takeRetainedValue(),
              CFGetTypeID(open) == CFBooleanGetTypeID() else { return nil }
        return Media(device: name, uuid: uuid, isOpen: !CFEqual(open, kCFBooleanFalse))
    }

    static func read(_ data: Data, choose: Bool, media: (String) -> Media?,
                     details: (String) throws -> Data) throws -> Inventory {
        let decoder = PropertyListDecoder()
        let listing = try decoder.decode(List.self, from: data)
        func checkedDetails(_ device: String) -> Details? {
            guard let raw = try? details(device), let result = try? decoder.decode(Details.self, from: raw),
                  result.DeviceIdentifier == device, result.available else { return nil }
            return result
        }
        func inactive(_ device: String, uuid: String) -> Bool {
            guard let state = media(device), state.device == device, state.isOpen == false else { return false }
            return state.uuid.flatMap(UUID.init(uuidString:))?.uuidString == uuid
        }
        var inventory = Inventory()
        var seenDevices = Set<String>(), duplicateDevices = Set<String>()
        for disk in listing.AllDisksAndPartitions where disk.Content == "GUID_partition_scheme" {
            let parent = disk.DeviceIdentifier
            guard parent.range(of: #"\Adisk[0-9]+\z"#, options: .regularExpression) != nil else { continue }
            let parts = disk.Partitions ?? []
            for part in parts {
                let device = part.DeviceIdentifier
                let validDevice = device.range(of: #"\A\#(parent)s[0-9]+\z"#, options: .regularExpression) != nil
                if validDevice && !seenDevices.insert(device).inserted { duplicateDevices.insert(device) }
                guard let id = part.DiskUUID.flatMap(UUID.init(uuidString:))?.uuidString, validMemberID(id) else { continue }
                if inventory.sizes[id] != nil { inventory.duplicates.insert(id) }
                let zfs = zfsTypes.contains(part.Content?.uppercased() ?? "")
                inventory.sizes[id] = zfs ? (part.Size ?? 0) : 0
                guard zfs, validDevice, let size = part.Size, size >= 67108864, size.isMultiple(of: 4096) else { continue }
                inventory.devices[id] = device
                guard choose, parts.count <= 2,
                      parts.allSatisfy({ ($0.MountPoint ?? "").isEmpty && $0.Mounted != true }),
                      parts.filter({ $0.Content != "EFI" }).count == 1,
                      let whole = checkedDetails(parent), whole.WholeDisk, whole.Content == "GUID_partition_scheme",
                      whole.ParentWholeDisk == nil || whole.ParentWholeDisk == parent,
                      let bus = whole.BusProtocol, supportedBuses.contains(bus), whole.VirtualOrPhysical == "Physical" else {
                    continue
                }
                let health = whole.SMARTStatus?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                if !["", "verified", "not supported"].contains(health) {
                    inventory.failing.insert(id)
                    continue
                }
                guard let slice = checkedDetails(device), slice.partition(of: parent) == id,
                      zfsTypes.contains(slice.Content.uppercased()) else { continue }
                if let efi = parts.first(where: { $0.Content == "EFI" }) {
                    guard efi.DeviceIdentifier.range(of: #"\A\#(parent)s[0-9]+\z"#, options: .regularExpression) != nil,
                          let sibling = checkedDetails(efi.DeviceIdentifier), sibling.Content == "EFI",
                          let siblingID = sibling.partition(of: parent), siblingID != id,
                          efi.DiskUUID == nil || efi.DiskUUID.flatMap(UUID.init(uuidString:))?.uuidString == siblingID,
                          inactive(efi.DeviceIdentifier, uuid: siblingID) else {
                        continue
                    }
                }
                guard inactive(device, uuid: id) else { continue }
                inventory.choices.append(Partition(uuid: id, device: device, parent: parent, size: size,
                                                   mediaName: whole.displayName))
            }
        }
        let duplicates = inventory.duplicates
        inventory.devices = inventory.devices.filter { !duplicates.contains($0.key) && !duplicateDevices.contains($0.value) }
        let devices = inventory.devices
        inventory.choices.removeAll { devices[$0.uuid] != $0.device }
        return inventory
    }

    func members(of record: PoolRecord) -> (devices: [String: String], missing: [String], suspect: Set<String>) {
        var devices: [String: String] = [:]
        var missing: [String] = []
        var suspect = Set<String>()
        for (id, expectedSize) in zip(record.members, record.sizes) {
            guard let size = sizes[id] else {
                missing.append(id)
                continue
            }
            guard size == expectedSize, let device = self.devices[id], !failing.contains(id) else {
                suspect.insert(id)
                continue
            }
            devices[id] = device
        }
        return (devices, missing, suspect)
    }

    func available(excluding used: Set<String>) -> [Partition] {
        choices.filter { !used.contains($0.uuid) }
    }
}

// Reopening the host by URL can replace its Launch Services registration.
// PlugInKit then terminates the extension even if it is serving a volume.
enum HostAction: Equatable {
    case activate, overview, launch

    static func choose(running: Bool, mounted: Bool?, busy: Bool) -> HostAction {
        if running { return .activate }
        return mounted == false && !busy ? .launch : .overview
    }
}

struct VolumeUsage: Equatable, Sendable {
    let used: Int64
    let available: Int64

    static func from(_ volume: statfs) -> Self? {
        let blockSize = Int64(volume.f_bsize)
        guard blockSize > 0, volume.f_blocks > 0,
              volume.f_bavail <= volume.f_bfree, volume.f_bfree <= volume.f_blocks,
              let usedBlocks = Int64(exactly: volume.f_blocks - volume.f_bfree),
              let availableBlocks = Int64(exactly: volume.f_bavail) else { return nil }
        let (used, usedOverflow) = usedBlocks.multipliedReportingOverflow(by: blockSize)
        let (available, availableOverflow) = availableBlocks.multipliedReportingOverflow(by: blockSize)
        guard !usedOverflow, !availableOverflow else { return nil }
        return Self(used: used, available: available)
    }
}

struct Mounted: Equatable, Sendable {
    struct Identity: Codable, Equatable, Sendable {
        let pool: String
        let path: String
        let id: [Int32]
        let readOnly: Bool
        let filesystem: String
        let source: String
        let owner: uid_t

        func sameVolume(as other: Identity) -> Bool {
            pool == other.pool && id == other.id && readOnly == other.readOnly &&
                filesystem == other.filesystem && source == other.source && owner == other.owner
        }
    }

    let identity: Identity
    let usage: VolumeUsage?
    var pool: String { identity.pool }
    var path: String { identity.path }
    var id: [Int32] { identity.id }
    var readOnly: Bool { identity.readOnly }
    private var scheme: String { identity.source.components(separatedBy: "://")[0] }
    var mountToken: UUID? { Self.resource(identity.source, scheme: scheme)?.token }

    init(pool: String, path: String, id: [Int32], readOnly: Bool, usage: VolumeUsage? = nil,
         filesystem: String = "zfs", source: String? = nil, owner: uid_t = 0) {
        self.identity = Identity(pool: pool, path: path, id: id, readOnly: readOnly,
                                 filesystem: filesystem, source: source ?? "\(filesystem)://localhost/\(pool)", owner: owner)
        self.usage = usage
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity
    }

    private static func mountTable<T>(_ read: (UnsafeBufferPointer<statfs>) -> T) throws -> T {
        var entries: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&entries, MNT_NOWAIT)
        guard count > 0, let entries else { throw PoolFailure("getmntinfo") }
        defer { free(entries) }
        return read(UnsafeBufferPointer(start: entries, count: Int(count)))
    }

    static func all(scheme: String = "zfs") throws -> [Mounted] {
        try mountTable { $0.compactMap { observed($0, scheme: scheme) } }
    }

    static func blocksExport(_ pool: String, attached: Mounted?, scheme: String = "zfs") throws -> Bool {
        try mountTable { entries in
            entries.contains { entry in
                let path = field(entry.f_mntonname)
                let source = field(entry.f_mntfromname)
                if path == attached?.path || [entry.f_fsid.val.0, entry.f_fsid.val.1] == attached?.id ||
                    (source == pool && field(entry.f_fstypename) == "zfs") { return true }
                guard let url = URLComponents(string: source) else { return false }
                return url.scheme?.lowercased() == scheme && url.host?.lowercased() == "localhost" && url.path == "/\(pool)"
            }
        }
    }

    private static func field<T>(_ value: T) -> String {
        withUnsafeBytes(of: value) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    static func resource(_ source: String, scheme: String) -> (pool: String, token: UUID?)? {
        let prefix = "\(scheme)://localhost/"
        guard source.hasPrefix(prefix) else { return nil }
        let fields = source.dropFirst(prefix.count).split(separator: "?", omittingEmptySubsequences: false)
        guard let name = fields.first else { return nil }
        let pool = String(name)
        guard nameOK(pool) else { return nil }
        if fields.count == 1 { return (pool, nil) }
        guard fields.count == 2, fields[1].hasPrefix("mount=") else { return nil }
        let raw = fields[1].dropFirst("mount=".count)
        guard let token = UUID(uuidString: String(raw)), token.uuidString == raw else { return nil }
        return (pool, token)
    }

    private static func observed(_ v: statfs, scheme: String = "zfs") -> Mounted? {
        let source = field(v.f_mntfromname)
        let filesystem = field(v.f_fstypename)
        guard v.f_flags_ext & UInt32(MNT_EXT_FSKIT) != 0, v.f_flags & UInt32(MNT_ROOTFS) == 0,
              filesystem == "zfs", let resource = resource(source, scheme: scheme) else { return nil }
        let path = field(v.f_mntonname)
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 3, components[0].isEmpty, components[1] == "Volumes",
              !components[2].isEmpty, components[2] != ".", components[2] != ".." else { return nil }
        return Mounted(pool: resource.pool, path: path, id: [v.f_fsid.val.0, v.f_fsid.val.1],
                       readOnly: v.f_flags & UInt32(MNT_RDONLY) != 0, usage: VolumeUsage.from(v),
                       filesystem: filesystem, source: source, owner: v.f_owner)
    }

    static func validLabel(_ label: String) -> Bool {
        !label.isEmpty && label.utf8.count <= 255 && !label.hasPrefix(".") &&
            label == label.trimmingCharacters(in: .whitespacesAndNewlines) &&
            label.rangeOfCharacter(from: CharacterSet(charactersIn: "/:")
                .union(.controlCharacters).union(.newlines)) == nil
    }

    private var renameUnavailable: PoolFailure {
        PoolFailure(word("Das beschreibbare Volume ist nicht mehr verfügbar.",
                         "The writable volume is no longer available.",
                         "Le volume accessible en écriture n’est plus disponible.",
                         "El volumen con acceso de escritura ya no está disponible."))
    }

    private func openMount() throws -> Int32 {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var metadata = statfs()
        guard fstatfs(fd, &metadata) == 0, Self.observed(metadata) == self else {
            close(fd)
            throw renameUnavailable
        }
        return fd
    }

    private static var labelAttribute: attrlist {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_NAME)
        return attributes
    }

    func displayName() throws -> String {
        let fd = try openMount()
        defer { close(fd) }
        var attributes = Self.labelAttribute
        var data = Data(count: 1024)
        let result = data.withUnsafeMutableBytes {
            fgetattrlist(fd, &attributes, $0.baseAddress, $0.count, 0)
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return try data.withUnsafeBytes { bytes in
            // getattrlist prefixes the attributes with the buffered byte count.
            let headerSize = MemoryLayout<UInt32>.size
            let size = Int(bytes.loadUnaligned(as: UInt32.self))
            let reference = bytes.loadUnaligned(fromByteOffset: headerSize, as: attrreference_t.self)
            let offset = headerSize + Int(reference.attr_dataoffset)
            let length = Int(reference.attr_length)
            guard size <= bytes.count, offset >= headerSize + MemoryLayout<attrreference_t>.size,
                  length > 1, offset + length <= size, bytes[offset + length - 1] == 0,
                  let label = String(bytes: bytes[offset..<(offset + length - 1)], encoding: .utf8),
                  Self.validLabel(label) else {
                throw POSIXError(.EIO)
            }
            return label
        }
    }

    func renameLabel(_ label: String) throws {
        guard Self.validLabel(label) else { throw POSIXError(.EINVAL) }
        guard !readOnly else { throw renameUnavailable }
        let fd = try openMount()
        defer { close(fd) }

        // Set the native volume attribute relative to the checked mount.
        // Its payload is an attrreference followed by the padded UTF-8 name.
        var attributes = Self.labelAttribute
        let name = label.utf8CString
        var reference = attrreference_t(attr_dataoffset: Int32(MemoryLayout<attrreference_t>.size),
                                        attr_length: UInt32(name.count))
        var data = withUnsafeBytes(of: &reference) { Data($0) }
        name.withUnsafeBytes { data.append(contentsOf: $0) }
        data.append(contentsOf: repeatElement(UInt8(0), count: (4 - name.count % 4) % 4))
        let result = data.withUnsafeMutableBytes {
            setattrlistat(fd, ".", &attributes, $0.baseAddress, $0.count, UInt32(FSOPT_NOFOLLOW))
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    func eject() throws {
        guard try Self.all(scheme: scheme).contains(self) else { throw PoolFailure("Mount changed") }
        if Darwin.unmount(path, 0) == 0 { return }
        guard errno == EPERM || errno == EACCES else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard try Self.all(scheme: scheme).contains(self) else { throw PoolFailure("Mount changed") }
        _ = try capture(URL(fileURLWithPath: "/usr/sbin/diskutil"), ["unmount", path])
    }

    func ejectInterrupted() throws {
        func checkPoint() throws {
            let matches = try Self.mountTable { entries in
                entries.filter { Self.field($0.f_mntonname) == path ||
                    [$0.f_fsid.val.0, $0.f_fsid.val.1] == id || Self.field($0.f_mntfromname) == identity.source }
            }
            guard matches.count == 1, Self.observed(matches[0], scheme: scheme) == self else {
                throw PoolFailure("Mount changed")
            }
        }
        try checkPoint()
        if Darwin.unmount(path, MNT_NOFOLLOW | MNT_NOBLOCK) == 0 { return }
        guard errno == EPERM || errno == EACCES else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try checkPoint()
        _ = try capture(URL(fileURLWithPath: "/usr/sbin/diskutil"), ["unmount", path])
    }
}

extension Activity {
    var active: Bool {
        (state == "running" || (operation == "export" && state == "waiting")) &&
            processIsCurrent
    }

    var exportUnconfirmed: Bool {
        operation == "export" && ["failed", "running", "waiting"].contains(state)
    }

    static func parseHealth(_ log: String, record: PoolRecord) -> String? {
        report(in: log, record: record)?.state
    }

    /// The service emits the optional counters immediately before their health
    /// line in a single write. Never borrow counters from an older report.
    static func report(in log: String, record: PoolRecord) -> (state: String, compression: CompressionStats?)? {
        let lines = log.split(separator: "\n", omittingEmptySubsequences: false)
        let identity = "\(record.pool) \(record.guid) "
        let health = "FSKIT_HEALTH " + identity
        guard let i = lines.lastIndex(where: { $0.hasPrefix(health) }) else { return nil }
        let state = String(lines[i].dropFirst(health.count))
        let prefix = "FSKIT_COMPRESSION " + identity
        guard state == "ONLINE", i > 0, lines[i - 1].hasPrefix(prefix) else { return (state, nil) }
        let fields = lines[i - 1].dropFirst(prefix.count).split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 2, fields.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let raw = UInt64(fields[0]), let stored = UInt64(fields[1]) else { return (state, nil) }
        return (state, CompressionStats(uncompressedBytes: raw, compressedBytes: stored))
    }
}

struct Row: Sendable {
    let pool: String
    let record: PoolRecord?
    let mount: Mounted?
    let missing: [String]
    let mismatch: Bool
    let activity: Activity?
    let unregistered: Bool
    let devices: [String: String]
    let suspect: Set<String>
    let pendingRename: PoolRenameJournal?
    let interruptedMount: Bool

    init(pool: String, record: PoolRecord?, mount: Mounted?, missing: [String], mismatch: Bool,
         activity: Activity?, unregistered: Bool, devices: [String: String] = [:], suspect: Set<String> = [],
         pendingRename: PoolRenameJournal? = nil, interruptedMount: Bool = false) {
        self.pool = pool
        self.record = record
        self.mount = mount
        self.missing = missing
        self.mismatch = mismatch
        self.activity = activity
        self.unregistered = unregistered
        self.devices = devices
        self.suspect = suspect
        self.pendingRename = pendingRename
        self.interruptedMount = interruptedMount
    }

    var availableMount: Mounted? { interruptedMount ? nil : mount }

    var renameRecoveryReady: Bool {
        guard let original = pendingRename?.original else { return false }
        return mount == nil && !mismatch && missing.isEmpty && suspect.isEmpty && activity?.active != true &&
            devices.count == original.members.count && Set(devices.values).count == original.members.count &&
            original.members.allSatisfy { devices[$0] != nil }
    }

    var compression: CompressionStats? {
        guard let record, record.pool == pool, availableMount?.pool == pool, availableMount?.readOnly == false,
              !unregistered, !mismatch, missing.isEmpty, suspect.isEmpty else { return nil }
        return activity?.liveCompression(guid: record.guid)
    }

    private var memberCount: Int { record?.members.count ?? 4 }

    var warning: Bool {
        if pendingRename != nil || interruptedMount { return true }
        if mismatch || (record == nil && !unregistered) { return true }
        if !missing.isEmpty && (missing.count < memberCount || mount != nil) { return true }
        guard let activity else { return false }
        if activity.state == "running" || activity.exportUnconfirmed { return !activity.active }
        if activity.state == "ALERT" || activity.state == "failed" { return true }
        return mount != nil && (activity.state == "UNKNOWN" ||
                (activity.operation == "mount" && activity.state == "ONLINE" &&
                 (!activity.processIsCurrent ||
                    Date().timeIntervalSince(activity.timestamp) > 45)))
    }

    var status: String {
        if mismatch { return word("Laufwerke prüfen", "Check devices", "Vérifier les disques", "Revisar discos") }
        if activity?.active != true, pendingRename != nil {
            return word("Umbenennung offen", "Rename pending", "Renommage en attente", "Cambio de nombre pendiente")
        }
        if record == nil && !unregistered { return word("Konfiguration prüfen", "Check configuration", "Vérifier la configuration", "Revisar configuración") }
        if interruptedMount {
            return word("Verbindung unterbrochen", "Connection interrupted", "Connexion interrompue", "Conexión interrumpida")
        }
        if activity?.active == true {
            switch activity?.operation {
            case "replace": return word("Laufwerk wird wiederaufgebaut", "Rebuilding drive", "Reconstruction du disque", "Reconstruyendo unidad")
            case "scrub": return word("Datenprüfung läuft", "Scrub in progress", "Vérification en cours", "Verificando datos")
            case "export":
                if activity?.state == "waiting" {
                    return word("Export noch offen", "Waiting for export", "Exportation en attente", "Exportación pendiente")
                }
                return word("Export läuft", "Exporting", "Exportation en cours", "Exportando")
            case "rename", "finish-rename":
                return word("Umbenennung läuft", "Renaming", "Renommage en cours", "Cambiando el nombre")
            default: return word("Vorgang läuft", "In progress", "En cours", "En curso")
            }
        }
        if !missing.isEmpty && (missing.count < memberCount || mount != nil) {
            return word("\(missing.count) von \(memberCount) fehlen", "\(missing.count) of \(memberCount) missing", "\(missing.count) sur \(memberCount) absents", "Faltan \(missing.count) de \(memberCount)")
        }
        if activity?.exportUnconfirmed == true {
            return word("Export nicht bestätigt", "Export unconfirmed", "Exportation non confirmée", "Exportación sin confirmar")
        }
        if warning { return word("Prüfung erforderlich", "Check required", "Vérification nécessaire", "Se necesita revisión") }
        if let mount {
            if mount.readOnly { return word("Nur Lesen", "Read only", "Lecture seule", "Solo lectura") }
            if activity?.state == "ONLINE" { return "ONLINE" }
            return word("Eingehängt", "Mounted", "Monté", "Montado")
        }
        if missing.count == memberCount { return word("Getrennt", "Disconnected", "Déconnecté", "Desconectado") }
        return word("Ausgeworfen", "Unmounted", "Démonté", "Desmontado")
    }
}
