// SPDX-License-Identifier: CDDL-1.0
import Darwin
import Foundation
import Security

// The user app and protected service have separate update transactions. Avoid
// mounting with a mixed pair if setup stopped between those two updates.
enum PoolServiceBuild {
    private static let servicePath = "Contents/Helpers/zfs-fskit-pool.app"

    private struct Version: Decodable, Equatable {
        let CFBundleIdentifier: String
        let CFBundleVersion: String
    }

    static func matches(host: URL, broker: URL) -> Bool {
        let embedded = host.appendingPathComponent(servicePath + "/Contents/Info.plist")
        let protected = broker.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
        func version(_ url: URL) -> Version? {
            guard let data = try? Data(contentsOf: url), data.count <= 65536 else { return nil }
            return try? PropertyListDecoder().decode(Version.self, from: data)
        }
        guard let expected = version(embedded), !expected.CFBundleVersion.isEmpty,
              !expected.CFBundleIdentifier.isEmpty else { return false }
        return version(protected) == expected
    }

    static func verifyForMount(host: URL, broker: URL, run: (URL, [String]) throws -> Data) throws {
#if !TESTING
        let embedded = host.appendingPathComponent(servicePath)
        let executable = broker.deletingLastPathComponent().appendingPathComponent("zfs-fskit-pool")
        let protected = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let brokerExpected = embedded.appendingPathComponent("Contents/MacOS/zfs-fskit-disks")
        guard matches(host: host, broker: broker),
              broker.resolvingSymlinksInPath().path == broker.path,
              executable.resolvingSymlinksInPath().path == executable.path,
              let expected = try? hash(embedded),
              (try? hash(protected)) == expected,
              let clientHash = try? hash(brokerExpected), (try? hash(broker)) == clientHash,
              (try? run(executable, ["runtime-cdhash"])) == expected else {
            throw InstallerError(.verifyPoolService)
        }
        if try !ModuleRuntime.runningMatches(host: host) {
            let activator = host.appendingPathComponent("Contents/MacOS/ZFSFSKitActivator")
            _ = try run(activator, ["probe-runtime"])
            guard try ModuleRuntime.runningMatches(host: host) else { throw InstallerError(.verifyExtension) }
        }
#endif
    }

    private static func hash(_ path: URL) throws -> Data {
        guard let hash = try ModuleRuntime.signingInfo(path)[kSecCodeInfoUnique as String] as? Data,
              hash.count == 20 else { throw InstallerError(.verifyPoolService) }
        return hash
    }
}
