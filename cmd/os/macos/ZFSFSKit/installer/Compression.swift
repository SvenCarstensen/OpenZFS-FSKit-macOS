// SPDX-License-Identifier: CDDL-1.0
import Darwin
import Foundation

/// A pair of block counters from the same head dataset, before RAID allocation.
/// Mount capacity and file lengths cannot be used to reconstruct these values.
struct CompressionStats: Codable, Equatable, Sendable {
    let uncompressedBytes: UInt64
    let compressedBytes: UInt64

    init?(uncompressedBytes: UInt64, compressedBytes: UInt64) {
        guard compressedBytes <= uncompressedBytes,
              compressedBytes > 0 || uncompressedBytes == 0 else { return nil }
        self.uncompressedBytes = uncompressedBytes
        self.compressedBytes = compressedBytes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let pair = try Self(uncompressedBytes: c.decode(UInt64.self, forKey: .uncompressedBytes),
                                  compressedBytes: c.decode(UInt64.self, forKey: .compressedBytes)) else {
            throw DecodingError.dataCorruptedError(forKey: .compressedBytes, in: c,
                                                    debugDescription: "Inconsistent ZFS block counters")
        }
        self = pair
    }

    // OpenZFS reports a ratio of 1 for an empty dataset. Keep byte counts exact
    // and only convert to floating point for the two display values.
    var ratio: Double { compressedBytes == 0 ? 1 : Double(uncompressedBytes) / Double(compressedBytes) }
    var savedBytes: UInt64 { uncompressedBytes - compressedBytes }
    var savedPercent: Double {
        uncompressedBytes == 0 ? 0 : Double(savedBytes) * 100 / Double(uncompressedBytes)
    }

    static func live(in data: Data, guid: String, now: Date = Date()) -> Self? {
        let activity = try? JSONDecoder().decode(Activity.self, from: data)
        return activity?.liveCompression(guid: guid, now: now)
    }
}

struct ProcessIdentity: Codable, Equatable, Sendable {
    let pid: Int32
    let uid: uid_t
    let seconds: UInt64
    let microseconds: UInt64

    enum Observation {
        case running(ProcessIdentity)
        case gone
        case unavailable
    }

    static func observe(_ pid: Int32) -> Observation {
        guard pid > 1 else { return .unavailable }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size {
            if info.pbi_status == SZOMB { return .gone }
            guard info.pbi_start_tvsec > 0 else { return .unavailable }
            return .running(Self(pid: pid, uid: info.pbi_uid, seconds: info.pbi_start_tvsec,
                                 microseconds: info.pbi_start_tvusec))
        }
        return kill(pid, 0) != 0 && errno == ESRCH ? .gone : .unavailable
    }

    static var current: Self? {
        guard case .running(let identity) = observe(getpid()) else { return nil }
        return identity
    }

    var started: Date { Date(timeIntervalSince1970: Double(seconds) + Double(microseconds) / 1_000_000) }
}

/// Also read by the CLI for mounted pools, without a second pool import.
struct Activity: Codable, Sendable {
    let guid: String
    let operation: String
    let pid: Int32
    let timestamp: Date
    let state: String
    let compression: CompressionStats?
    let process: ProcessIdentity?

    init(guid: String, operation: String, pid: Int32, timestamp: Date, state: String,
         compression: CompressionStats? = nil, process: ProcessIdentity? = nil) {
        self.guid = guid
        self.operation = operation
        self.pid = pid
        self.timestamp = timestamp
        self.state = state
        self.compression = compression
        self.process = process
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Optional telemetry must never hide a warning or a running operation.
        try self.init(guid: c.decode(String.self, forKey: .guid),
                      operation: c.decode(String.self, forKey: .operation),
                      pid: c.decode(Int32.self, forKey: .pid),
                      timestamp: c.decode(Date.self, forKey: .timestamp),
                      state: c.decode(String.self, forKey: .state),
                      compression: try? c.decode(CompressionStats.self, forKey: .compression),
                      process: c.decodeIfPresent(ProcessIdentity.self, forKey: .process))
    }

    var processIsCurrent: Bool {
        guard case .running(let current) = ProcessIdentity.observe(pid), current.uid == getuid() else { return false }
        // Legacy reports contain the PID and the time it reported activity.
        return process.map { $0 == current } ?? (current.started <= timestamp)
    }

    func liveCompression(guid expected: String, now: Date = Date()) -> CompressionStats? {
        guard guid == expected, operation == "mount", state == "ONLINE",
              (0...45).contains(now.timeIntervalSince(timestamp)),
              processIsCurrent else { return nil }
        return compression
    }
}

/// Live counters from the process holding the pool, bound to the registration.
struct LivePoolStatus: Decodable, Sendable {
    struct Member: Decodable, Sendable {
        let slot: Int   // 1-based position in the registered device list, or zero when unknown
        let guid: String
        let state: String
        let read, write, checksum: UInt64
    }

    let guid: String
    let healthy: Bool
    let scan, state: String
    let examined, total, errors: UInt64
    let members: [Member]

    static func checked(_ data: Data, guid: String, count: Int) throws -> Self {
        let report = try JSONDecoder().decode(Self.self, from: data)
        let slots = report.members.map(\.slot).filter { $0 != 0 }
        guard report.guid == guid, (2...4).contains(count), report.members.count == count,
              Set(slots).count == slots.count, Set(report.members.map(\.guid)).count == count,
              ["scrub", "resilver", "none"].contains(report.scan),
              ["finished", "running", "paused", "canceled", "unknown", "none"].contains(report.state),
              report.members.allSatisfy({ (0...count).contains($0.slot) && (UInt64($0.guid) ?? 0) > 0 &&
                  ["ONLINE", "DEGRADED", "UNAVAIL"].contains($0.state) }) else {
            throw POSIXError(.EPROTO)
        }
        return report
    }

    func text(pool: String, partitions: [String]) -> String {
        var lines = ["\(pool) guid=\(guid) \(healthy ? "ONLINE" : "ALERT")"]
        for member in members {
            let device = partitions.indices.contains(member.slot - 1) ? partitions[member.slot - 1] : member.guid
            lines.append("\(device)  \(member.state)  read=\(member.read) write=\(member.write) checksum=\(member.checksum)")
        }
        lines.append("scan \(scan) \(state) examined=\(examined) total=\(total) errors=\(errors)")
        return lines.joined(separator: "\n")
    }
}
