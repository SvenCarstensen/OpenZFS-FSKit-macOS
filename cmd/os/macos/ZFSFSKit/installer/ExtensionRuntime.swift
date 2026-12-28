// SPDX-License-Identifier: CDDL-1.0

import Darwin
import Foundation
import Security

// The SDK exposes process control and audit tokens through libproc. XNU's
// code-signing query reads the executable vnode held by the running process.
@_silgen_name("csops_audittoken")
private func csopsAuditToken(_ pid: pid_t, _ operation: UInt32, _ buffer: UnsafeMutableRawPointer,
                             _ size: Int, _ token: UnsafeMutablePointer<audit_token_t>) -> Int32

struct ExtensionProcess: Equatable {
    let pid: pid_t
    private let token: audit_token_t
    let path: String

    init(pid: pid_t, path: String, requireLaunchd: Bool = true) throws {
        guard pid > 1, var token = Self.auditToken(pid),
              token.val.5 == UInt32(pid), token.val.1 == getuid(), token.val.3 == getuid(),
              try Self.executablePath(&token) == path else {
            throw InstallerError(.extensionIdentity)
        }
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        var details = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &details, size) == size,
              details.pbi_uid == getuid(), details.pbi_ruid == getuid(),
              !requireLaunchd || details.pbi_ppid == 1,
              try Self.executablePath(&token) == path else {
            throw InstallerError(.extensionIdentity)
        }
        self.pid = pid
        self.token = token
        self.path = path
    }

    static func == (left: Self, right: Self) -> Bool {
        left.pid == right.pid && left.path == right.path && left.token.val.7 == right.token.val.7
    }

    private static func auditToken(_ pid: pid_t) -> audit_token_t? {
        var task: mach_port_name_t = 0
        guard task_name_for_pid(mach_task_self_, pid, &task) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, task) }
        var token = audit_token_t()
        let capacity = MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(task, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        return result == KERN_SUCCESS && count == capacity ? token : nil
    }

    private static func executablePath(_ token: inout audit_token_t) throws -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let count = proc_pidpath_audittoken(&token, &buffer, UInt32(buffer.count))
        if count <= 0, errno == ESRCH { return nil }
        guard count > 0, count < buffer.count,
              let path = nulTerminatedString(buffer), path.hasPrefix("/") else {
            throw InstallerError(.extensionIdentity)
        }
        return path
    }

    func codeDirectoryHash() throws -> Data {
        var token = token
        let hashSize = 20
        var hash = Data(count: hashSize)
        // CS_OPS_CDHASH from XNU bsd/sys/codesign.h.
        let result = hash.withUnsafeMutableBytes { buffer in
            csopsAuditToken(pid, 5, buffer.baseAddress!, hashSize, &token)
        }
        guard result == 0 else { throw InstallerError(.extensionIdentity) }
        return hash
    }

    func checkResources() throws {
        let size = Int32(MemoryLayout<proc_fdinfo>.stride)
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0, needed % size == 0, needed <= 1024 * 1024 else {
            throw InstallerError(.extensionResources)
        }
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed / size) + 32)
        let capacity = Int32(descriptors.count) * size
        let count = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, capacity)
        guard count > 0, count < capacity, count % size == 0 else {
            throw InstallerError(.extensionResources)
        }
        for fd in descriptors.prefix(Int(count / size)) {
            switch fd.proc_fdtype {
            case UInt32(PROX_FDTYPE_VNODE):
                var info = vnode_fdinfowithpath()
                let bytes = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, bytes) == bytes,
                      let path = nulTerminatedString(info.pvip.vip_path), path.hasPrefix("/") else {
                    throw InstallerError(.extensionResources)
                }
                // A raw block load can hold a device before any VFS mount appears.
                if path.hasPrefix("/dev/"),
                   !["/dev/null", "/dev/random", "/dev/urandom"].contains(path) {
                    throw InstallerError(.extensionResources)
                }
            case UInt32(PROX_FDTYPE_SOCKET):
                var info = socket_fdinfo()
                let bytes = Int32(MemoryLayout<socket_fdinfo>.size)
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, bytes) == bytes,
                      info.psi.soi_kind == SOCKINFO_UN,
                      let local = nulTerminatedString(info.psi.soi_proto.pri_un.unsi_addr.ua_sun.sun_path),
                      let peer = nulTerminatedString(info.psi.soi_proto.pri_un.unsi_caddr.ua_sun.sun_path),
                      local.isEmpty, peer.isEmpty else {
                    // Remote volume operations use a named Unix endpoint.
                    throw InstallerError(.extensionResources)
                }
            default:
                break
            }
        }
        var token = token
        guard try Self.executablePath(&token) == path else {
            throw InstallerError(.extensionIdentity)
        }
    }

    func signal(_ signal: Int32) throws {
        var token = token
        let result = proc_signal_with_audittoken(&token, signal)
        guard result == 0 || result == ESRCH else { throw InstallerError(.extensionStop) }
    }

    func waitForExit(timeout: TimeInterval) throws -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var token = token
        repeat {
            guard let current = try Self.executablePath(&token) else { return true }
            guard current == path else { throw InstallerError(.extensionIdentity) }
            Thread.sleep(forTimeInterval: 0.05)
        } while ProcessInfo.processInfo.systemUptime < deadline
        return try Self.executablePath(&token) == nil
    }
}

func nulTerminatedString<T>(_ value: T) -> String? {
    withUnsafeBytes(of: value) { bytes in
        guard let end = bytes.firstIndex(of: 0) else { return nil }
        return String(bytes: bytes[..<end], encoding: .utf8)
    }
}

func nulTerminatedString(_ value: [CChar]) -> String? {
    value.withUnsafeBytes { bytes in
        guard let end = bytes.firstIndex(of: 0) else { return nil }
        return String(bytes: bytes[..<end], encoding: .utf8)
    }
}

final class EndpointLease {
    let identity: ExtensionProcess
    private let process: Process
    private let release: FileHandle

    init(executable: URL) throws {
        let process = Process(), lease = Pipe(), reply = Pipe()
        process.executableURL = executable
        process.arguments = ["endpoint-idle", "--hold"]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardInput = lease
        process.standardOutput = reply
        process.standardError = FileHandle.nullDevice
        try process.run()
        let read = reply.fileHandleForReading
        defer { try? read.close() }
        do {
            var event = pollfd(fd: read.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&event, 1, 5000) == 1, event.revents & Int16(POLLIN) != 0,
                  try read.read(upToCount: 5) == Data("idle\n".utf8), process.isRunning else {
                throw InstallerError(.extensionResources)
            }
            identity = try ExtensionProcess(pid: process.processIdentifier, path: executable.path,
                                            requireLaunchd: false)
        } catch {
            try? lease.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            throw error
        }
        self.process = process
        release = lease.fileHandleForWriting
    }

    deinit {
        try? release.close()
        process.waitUntilExit()
    }
}

enum ExtensionShutdown {
    static func stop(_ process: ExtensionProcess, recheck: () throws -> [ExtensionProcess],
                     grace: TimeInterval = 5, forcedWait: TimeInterval = 3) throws {
        guard try recheck().contains(process) else { return }
        try process.signal(SIGTERM)
        if try process.waitForExit(timeout: grace) { return }

        // ExtensionKit can keep an idle process alive after SIGTERM. Repeat
        // the mount, worker and descriptor checks before signalling the
        // same execution. The caller still holds the writable service lease.
        guard try recheck().contains(process) else { return }
        try process.signal(SIGKILL)
        guard try process.waitForExit(timeout: forcedWait) else {
            throw InstallerError(.extensionStop)
        }
    }
}

enum InstallSessionLock {
    static func acquire(home: URL) throws -> Int32 {
        let path = home.resolvingSymlinksInPath().path
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw InstallerError(.openHome) }
        guard flock(fd, LOCK_SH | LOCK_NB) == 0 else {
            close(fd)
            throw InstallerError(.installerBusy)
        }
        return fd
    }
}

enum ModuleRuntime {
    static func signingInfo(_ path: URL) throws -> [String: Any] {
        var code: SecStaticCode?
        var information: CFDictionary?
        guard SecStaticCodeCreateWithPath(path as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &information) == errSecSuccess,
              let info = information as? [String: Any] else {
            throw InstallerError(.extensionIdentity)
        }
        return info
    }

    static func isDifferentModule(pid: pid_t, executable: String, expectedID: String) throws -> Bool {
        guard executable.hasSuffix("/Contents/Extensions/ZFSFSKit.appex/Contents/MacOS/ZFSFSKit") else {
            return false
        }
        let process = try ExtensionProcess(pid: pid, path: executable)
        let info = try signingInfo(URL(fileURLWithPath: executable))
        guard let id = info[kSecCodeInfoIdentifier as String] as? String, id != expectedID,
              let hash = info[kSecCodeInfoUnique as String] as? Data else { return false }
        return try process.codeDirectoryHash() == hash
    }

    static func hasExited(pid: pid_t) -> Bool {
        pid > 1 && kill(pid, 0) == -1 && errno == ESRCH
    }

    static func readIfRunning<T>(pid: pid_t, _ read: () throws -> T) throws -> T? {
        do {
            return try read()
        } catch {
            // A PID from ps can disappear before libproc or the code
            // signature lookup. Discard the row only if the kernel reports
            // that the PID no longer exists.
            guard hasExited(pid: pid) else { throw error }
            return nil
        }
    }

    static func runningMatches(host: URL) throws -> Bool {
        let appex = host.appendingPathComponent("Contents/Extensions/ZFSFSKit.appex")
        let path = appex.appendingPathComponent("Contents/MacOS/ZFSFSKit").path
        let info = try signingInfo(appex)
        guard let id = info[kSecCodeInfoIdentifier as String] as? String,
              let hash = info[kSecCodeInfoUnique as String] as? Data, hash.count == 20 else {
            throw InstallerError(.extensionIdentity)
        }
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-A", "-ww", "-o", "pid=,comm="]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        try task.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0, let rows = String(data: data, encoding: .utf8), !rows.isEmpty else {
            throw InstallerError(.checkProcesses)
        }
        var matched = false
        for row in rows.split(separator: "\n") {
            let fields = row.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard fields.count == 2, let pid = pid_t(fields[0]) else { throw InstallerError(.checkProcesses) }
            let executable = String(fields[1].drop(while: \.isWhitespace))
            guard URL(fileURLWithPath: executable).lastPathComponent == "ZFSFSKit" else { continue }
            if executable != path {
                guard let different = try readIfRunning(pid: pid, {
                    try isDifferentModule(pid: pid, executable: executable, expectedID: id)
                }) else { continue }
                guard different else { throw InstallerError(.extensionIdentity) }
                continue
            }
            guard let runningHash = try readIfRunning(pid: pid, {
                try ExtensionProcess(pid: pid, path: path).codeDirectoryHash()
            }) else { continue }
            guard runningHash == hash else { throw InstallerError(.verifyExtension) }
            matched = true
        }
        return matched
    }
}
