// SPDX-License-Identifier: CDDL-1.0
import Foundation

// The user app and protected service have separate update transactions. Avoid
// mounting with a mixed pair if setup stopped between those two updates.
enum PoolServiceBuild {
    private struct Version: Decodable, Equatable {
        let CFBundleIdentifier: String
        let CFBundleVersion: String
    }

    static func matches(host: URL, broker: URL) -> Bool {
        let embedded = host.appendingPathComponent("Contents/Helpers/zfs-fskit-pool.app/Contents/Info.plist")
        let protected = broker.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
        func version(_ url: URL) -> Version? {
            guard let data = try? Data(contentsOf: url), data.count <= 65536 else { return nil }
            return try? PropertyListDecoder().decode(Version.self, from: data)
        }
        guard let expected = version(embedded), !expected.CFBundleVersion.isEmpty,
              !expected.CFBundleIdentifier.isEmpty else { return false }
        return version(protected) == expected
    }
}
