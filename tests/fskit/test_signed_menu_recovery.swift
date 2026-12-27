// SPDX-License-Identifier: CDDL-1.0
import Darwin
import Foundation

// Test-only adapter for the separately signed Lab extension. The four owned
// files replace the registered raw descriptors used by the production worker.
private struct LabRecovery {
    let registration: URL
    let helper: URL
    let activator: URL
    let files: [URL]
    let record: PoolRecord
    let scheme = "zfslab"

    init(_ arguments: [String]) throws {
        guard arguments.count == 3 else { throw PoolFailure("Lab recovery arguments") }
        registration = URL(fileURLWithPath: arguments[0])
        helper = URL(fileURLWithPath: arguments[1])
        activator = URL(fileURLWithPath: arguments[2])
        let fixture = URL(fileURLWithPath: arguments[0]).deletingLastPathComponent()
        files = (1...4).map { fixture.appendingPathComponent("\($0).img") }
        record = try Catalog.read(registration, as: PoolRecord.self)
        _ = try record.checked(record.pool)
        guard record.pool.range(of: #"\Afskit_smoke_[0-9a-f]{24}\z"#, options: .regularExpression) != nil,
              record.kind == .raidz1, record.members.count == files.count,
              Catalog.base.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path ==
                fixture.appendingPathComponent("home").path,
              helper.lastPathComponent == "zfs-fskit-pool", activator.lastPathComponent == "ZFSFSKitActivator" else {
            throw PoolFailure("Lab recovery fixture")
        }
    }

    func checkedRecord() throws -> PoolRecord {
        guard try Catalog.read(registration, as: PoolRecord.self) == record else { throw PoolFailure("Lab registration changed") }
        var identities = Set<UInt64>()
        for (file, size) in zip(files, record.sizes) {
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_uid == getuid(), info.st_size == size,
                  info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0, info.st_nlink == 1,
                  identities.insert(info.st_ino).inserted else { throw PoolFailure(file.lastPathComponent) }
        }
        return record
    }

    func mounts() throws -> [Mounted] { try Mounted.all(scheme: scheme) }

    func catalog() throws -> Catalog {
        let current = try checkedRecord()
        let volumes = try mounts()
        let own = volumes.filter { $0.pool == current.pool }
        let devices = Dictionary(uniqueKeysWithValues: zip(current.members, files.map(\.path)))
        let row = Row(pool: current.pool, record: current, mount: own.first, missing: [], mismatch: own.count > 1,
                      activity: nil, unregistered: false, devices: devices,
                      interruptedMount: Catalog.interruptedMount(current, mounts: volumes))
        return Catalog(rows: [row], pending: [:], options: [])
    }

    func prepare(_ action: String) throws {
        _ = try checkedRecord()
        try Catalog.prepare()
        let volumes = try mounts()
        if action == "prepare" {
            guard volumes.isEmpty else { throw PoolFailure("Lab namespace is occupied") }
            try Catalog.markExportPending(record)
        } else {
            guard volumes.count == 1, let volume = volumes.first, volume.pool == record.pool,
                  volume.path == "/Volumes/\(record.pool)", try Catalog.exportPending(record) else {
                throw PoolFailure("Lab mount changed")
            }
            try Catalog.rememberMount(record, volume: volume)
        }
    }

    func recover() throws {
        try Request.withManualMount(record, endpointHelper: helper, scheme: scheme,
                                    currentRecord: checkedRecord, catalog: catalog, connect: connect)
    }

    func publish() throws {
        _ = try checkedRecord()
        let lock = try BootPlan(record).openPoolLock()
        defer { close(lock) }
        guard try BootPlan.lockIfAvailable(lock), try mounts().isEmpty, try Catalog.exportPending(record) else {
            throw PoolFailure("Lab mount preparation")
        }
        let source = try Catalog.beginMount(record, scheme: scheme)
        let volume = try mount(source)
        try FileHandle.standardOutput.write(contentsOf: Data((volume.path + "\n").utf8))
        // Stop here until the test kills this worker, or allow it to cover a
        // second crash after the exact mount identity has been recorded.
        if readLine() == "remember" {
            try Catalog.rememberMount(record, volume: volume, source: source)
            try FileHandle.standardOutput.write(contentsOf: Data("remembered\n".utf8))
            _ = readLine()
        }
    }

    func delayedSource() throws {
        _ = try checkedRecord()
        let lock = try BootPlan(record).openPoolLock()
        defer { close(lock) }
        guard try BootPlan.lockIfAvailable(lock), try mounts().isEmpty else { throw PoolFailure("Lab mount preparation") }
        let source = try Catalog.beginMount(record, scheme: scheme)
        // Inject the earlier clean-export observation while the fixture's
        // private backend stays available to publish a real FSKit mount later.
        try Session(tools: .installed, record: record).completeExport(attached: nil, listMounts: mounts)
        try FileHandle.standardOutput.write(contentsOf: Data((source + "\n").utf8))
    }

    private func mount(_ source: String) throws -> Mounted {
        let path = try command(activator, ["mount", source]).trimmingCharacters(in: .newlines)
        let volumes = try mounts()
        guard path == "/Volumes/\(record.pool)", volumes.count == 1, let volume = volumes.first,
              volume.path == path, volume.pool == record.pool, !volume.readOnly,
              volume.identity.source == source else { throw PoolFailure("The Lab mount did not retain its tagged resource URL") }
        return volume
    }

    private func command(_ executable: URL, _ args: [String]) throws -> String {
        let task = Session.poolService(), output = Pipe()
        task.executableURL = executable
        task.arguments = args
        task.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = output
        try task.run()
        let report = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationReason == .exit, task.terminationStatus == 0 else {
            throw PoolFailure("\(executable.lastPathComponent) (\(task.terminationStatus))")
        }
        return String(decoding: report, as: UTF8.self)
    }

    private func connect() throws {
        let arguments = [record.pool] + files.map(\.path)
        let report = try command(helper, ["status"] + arguments)
        let lines = report.split(separator: "\n")
        guard report.hasPrefix("\(record.pool) guid=\(record.guid) RAIDZ1\nroot  ONLINE read=0 write=0 checksum=0\n"),
              files.allSatisfy({ lines.contains("    file \($0.path) ONLINE read=0 write=0 checksum=0") }),
              try checkedRecord() == record else { throw PoolFailure("Lab checked import failed\n" + report) }
        let log = registration.deletingLastPathComponent().appendingPathComponent("menu-reconnect.log")
        let fd = open(log.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, 0o600)
        guard fd >= 0 else { throw PoolFailure(log.lastPathComponent) }
        let logFile = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? logFile.close() }
        let service = Session.poolService()
        service.executableURL = helper
        service.arguments = ["serve"] + arguments
        service.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
        service.standardInput = FileHandle.nullDevice
        service.standardOutput = logFile
        service.standardError = logFile
        try Catalog.markExportPending(record)
        try service.run()
        defer {
            if service.isRunning, (try? mounts().isEmpty) == true {
                service.terminate()
                service.waitUntilExit()
            }
        }
        let url = "\(scheme)://localhost/\(record.pool)"
        let deadline = ProcessInfo.processInfo.systemUptime + 45
        while !(try String(contentsOf: log, encoding: .utf8)).split(separator: "\n").contains("Serving \(url)") {
            guard service.isRunning, ProcessInfo.processInfo.systemUptime < deadline else { throw PoolFailure(log.path) }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let source = try Catalog.beginMount(record, scheme: scheme)
        let volume = try mount(source)
        try Catalog.rememberMount(record, volume: volume, source: source)
        try FileHandle.standardOutput.write(contentsOf: Data((volume.path + "\n").utf8))
        _ = FileHandle.standardInput.readDataToEndOfFile()
        try volume.eject()
        guard try mounts().isEmpty else { throw PoolFailure("The recovered Lab mount is still present") }
        service.terminate()
        service.waitUntilExit()
        guard service.terminationReason == .exit, service.terminationStatus == 0 else { throw PoolFailure(log.path) }
        try Session(tools: .installed, record: record).completeExport(attached: volume, listMounts: mounts)
    }
}

@main
struct SignedMenuRecovery {
    static func main() {
        umask(0o077)
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            guard let action = args.first else { throw PoolFailure("Lab recovery action") }
            let fixture = try LabRecovery(Array(args.dropFirst()))
            switch action {
            case "prepare", "remember": try fixture.prepare(action)
            case "publish": try fixture.publish()
            case "delayed-source": try fixture.delayedSource()
            case "recover": try fixture.recover()
            default: throw PoolFailure("Lab recovery action")
            }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(EXIT_FAILURE)
        }
    }
}
