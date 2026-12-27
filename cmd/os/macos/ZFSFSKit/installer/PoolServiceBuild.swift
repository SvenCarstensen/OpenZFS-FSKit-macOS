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
            try probeExtension(host: host, helper: executable, run: run)
        }
#endif
    }

    private static func probeExtension(host: URL, helper: URL, run: (URL, [String]) throws -> Data) throws {
        let appex = host.appendingPathComponent("Contents/Extensions/ZFSFSKit.appex")
        let path = appex.appendingPathComponent("Contents/MacOS/ZFSFSKit").path
        let expected = try hash(appex).map { String(format: "%02x", $0) }.joined()
        let nonce = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let challenge = "openzfs_runtime_" + nonce

        let listener = Process(), cancel = Pipe(), ready = Pipe()
        listener.executableURL = helper
        listener.arguments = ["probe-extension", challenge, path, expected]
        listener.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        listener.standardInput = cancel
        listener.standardOutput = ready
        listener.standardError = FileHandle.nullDevice
        do {
            try listener.run()
        } catch {
            throw InstallerError(.verifyExtension)
        }
        let input = cancel.fileHandleForWriting
        let output = ready.fileHandleForReading
        defer {
            try? input.close()
            try? output.close()
            if listener.isRunning { listener.terminate() }
            listener.waitUntilExit()
        }
        var started = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&started, 1, 5000) == 1, started.revents & Int16(POLLIN) != 0,
              try output.read(upToCount: 6) == Data("ready\n".utf8) else {
            throw InstallerError(.verifyExtension)
        }
        let activator = host.appendingPathComponent("Contents/MacOS/ZFSFSKitActivator")
        do {
            _ = try run(activator, ["probe-runtime", challenge])
        } catch {
            throw InstallerError(.verifyExtension)
        }
        // The helper checked the audit token while the FSKit task was alive.
        // FSKit can dispose of the transient process immediately after reply.
        try input.close()
        var completed = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&completed, 1, 2000) == 1, completed.revents & Int16(POLLHUP) != 0 else {
            throw InstallerError(.verifyExtension)
        }
        listener.waitUntilExit()
        guard listener.terminationReason == .exit, listener.terminationStatus == 0 else {
            throw InstallerError(.verifyExtension)
        }
    }

    private static func hash(_ path: URL) throws -> Data {
        guard let hash = try ModuleRuntime.signingInfo(path)[kSecCodeInfoUnique as String] as? Data,
              hash.count == 20 else { throw InstallerError(.verifyPoolService) }
        return hash
    }
}
