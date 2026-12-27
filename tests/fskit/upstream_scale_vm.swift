// SPDX-License-Identifier: CDDL-1.0

import Foundation
import Virtualization

final class Runner: NSObject, VZVirtualMachineDelegate {
    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        exit(EXIT_SUCCESS)
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: any Error) {
        fputs("VM stopped: \(error)\n", stderr)
        exit(EXIT_FAILURE)
    }
}

do {
    let args = Array(CommandLine.arguments.dropFirst())
    guard args.count == 3 else {
        fputs("Usage: upstream_scale_vm KERNEL INITRAMFS READ_ONLY_MEMBER_DIRECTORY\n", stderr)
        exit(EXIT_FAILURE)
    }
    let boot = VZLinuxBootLoader(kernelURL: URL(fileURLWithPath: args[0]))
    boot.initialRamdiskURL = URL(fileURLWithPath: args[1])
    boot.commandLine = "console=hvc0 quiet panic=1 rdinit=/init"
    let configuration = VZVirtualMachineConfiguration()
    configuration.bootLoader = boot
    configuration.platform = VZGenericPlatformConfiguration()
    configuration.cpuCount = 2
    configuration.memorySize = 2 << 30

    let members = VZSharedDirectory(url: URL(fileURLWithPath: args[2]), readOnly: true)
    let filesystem = VZVirtioFileSystemDeviceConfiguration(tag: "fskit-members")
    filesystem.share = VZSingleDirectoryShare(directory: members)
    configuration.directorySharingDevices = [filesystem]

    let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
    serial.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: .standardOutput)
    configuration.serialPorts = [serial]
    try configuration.validate()
    let runner = Runner()
    let vm = VZVirtualMachine(configuration: configuration)
    vm.delegate = runner
    vm.start { result in
        if case .failure(let error) = result {
            fputs("VM start failed: \(error)\n", stderr)
            exit(EXIT_FAILURE)
        }
    }
    withExtendedLifetime((vm, runner)) { RunLoop.main.run() }
} catch {
    fputs("\(error)\n", stderr)
    exit(EXIT_FAILURE)
}
