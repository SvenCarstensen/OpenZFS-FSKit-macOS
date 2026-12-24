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

/// Also read by the CLI for mounted pools, without a second pool import.
struct Activity: Codable, Sendable {
    let guid: String
    let operation: String
    let pid: Int32
    let timestamp: Date
    let state: String
    let compression: CompressionStats?

    init(guid: String, operation: String, pid: Int32, timestamp: Date, state: String,
         compression: CompressionStats? = nil) {
        self.guid = guid
        self.operation = operation
        self.pid = pid
        self.timestamp = timestamp
        self.state = state
        self.compression = compression
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Optional telemetry must never hide a warning or a running operation.
        try self.init(guid: c.decode(String.self, forKey: .guid),
                      operation: c.decode(String.self, forKey: .operation),
                      pid: c.decode(Int32.self, forKey: .pid),
                      timestamp: c.decode(Date.self, forKey: .timestamp),
                      state: c.decode(String.self, forKey: .state),
                      compression: try? c.decode(CompressionStats.self, forKey: .compression))
    }

    func liveCompression(guid expected: String, now: Date = Date()) -> CompressionStats? {
        guard guid == expected, operation == "mount", state == "ONLINE",
              (0...45).contains(now.timeIntervalSince(timestamp)),
              pid > 1, kill(pid, 0) == 0 else { return nil }
        return compression
    }
}
