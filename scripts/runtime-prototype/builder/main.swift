import Darwin
import Foundation
import Virtualization

func report(_ value: String) {
    FileHandle.standardError.write(Data((value + "\n").utf8))
}

func diskKiB(_ disk: URL) throws -> Int64 {
    var metadata = stat()
    guard stat(disk.path, &metadata) == 0 else { throw POSIXError(.EIO) }
    return metadata.st_blocks / 2
}

func run() throws {
    let started = ProcessInfo.processInfo.systemUptime
    guard CommandLine.arguments.count == 2, let media = Bundle.main.resourceURL else {
        throw CocoaError(.fileReadInvalidFileName)
    }
    // Only create new state. A repeated invocation cannot overwrite another disk.
    let state = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    guard mkdir(state.path, 0o700) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    let disk = state.appendingPathComponent("builder.raw")
    guard FileManager.default.createFile(atPath: disk.path, contents: nil,
                                         attributes: [.posixPermissions: 0o600]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    let writable = try FileHandle(forWritingTo: disk)
    let unpack = Process()
    unpack.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
    unpack.arguments = ["-dc", media.appendingPathComponent("base.raw.gz").path]
    unpack.standardOutput = writable
    try unpack.run()
    unpack.waitUntilExit()
    guard unpack.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
    try writable.truncate(atOffset: 8 << 30)
    try writable.close()
    report("BUILDER_DISK unpacked_kib=\(try diskKiB(disk)) elapsed_seconds=\(Int(ProcessInfo.processInfo.systemUptime - started))")

    let configuration = VZVirtualMachineConfiguration()
    configuration.cpuCount = 2
    configuration.memorySize = 2 << 30
    let loader = VZEFIBootLoader()
    loader.variableStore = try VZEFIVariableStore(creatingVariableStoreAt: state.appendingPathComponent("efi"))
    configuration.bootLoader = loader
    configuration.socketDevices = [VZVirtioSocketDeviceConfiguration()]
    configuration.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
    configuration.storageDevices = try [(disk, false), (media.appendingPathComponent("builder.iso"), true)].map { url, readOnly in
        VZVirtioBlockDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(url: url, readOnly: readOnly))
    }
    // The guest only writes a bounded, secret-free result to its serial port.
    let console = VZVirtioConsoleDeviceSerialPortConfiguration()
    let pipe = Pipe()
    console.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil,
                                                           fileHandleForWriting: pipe.fileHandleForWriting)
    configuration.serialPorts = [console]
    try configuration.validate()
    let boot = Receipt(archive: state.appendingPathComponent("artifact.tar"))
    let listener = VZVirtioSocketListener()
    listener.delegate = boot
    let vm = VZVirtualMachine(configuration: configuration)
    vm.delegate = boot
    var buffer = Data()
    let source = DispatchSource.makeReadSource(fileDescriptor: pipe.fileHandleForReading.fileDescriptor,
                                                queue: .main)
    source.setEventHandler {
        let data = pipe.fileHandleForReading.availableData
        if data.isEmpty { source.cancel(); return }
        buffer.append(data)
        while let end = buffer.firstIndex(of: 10) {
            let line = String(decoding: buffer[..<end], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            buffer.removeSubrange(...end)
            let stages = ["BUILDER_OFFLINE", "BUILDER_SNAPSHOT_VERIFIED", "BUILDER_READY", "BUILDER_EXPORTED", "BUILDER_STOPPING"]
            if stages.contains(line) {
                report("\(line) elapsed_seconds=\(Int(ProcessInfo.processInfo.systemUptime - started))")
            }
            if line == "BUILDER_STOPPING" { boot.guestCompleted = true }
            if line == "BUILDER_FAILED" { exit(EXIT_FAILURE) }
        }
        if buffer.count > 8192 { buffer.removeAll() }
    }
    source.resume()
    vm.start { result in
        if case .failure(let error) = result {
            FileHandle.standardError.write(Data("Guest start failed: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
        guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else { exit(EXIT_FAILURE) }
        device.setSocketListener(listener, forPort: 52403)
        report("BUILDER_VM_STARTED elapsed_seconds=\(Int(ProcessInfo.processInfo.systemUptime - started))")
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 420) {
        FileHandle.standardError.write(Data("Guest timed out\n".utf8))
        exit(EXIT_FAILURE)
    }
    withExtendedLifetime((vm, boot, listener, pipe, source)) { dispatchMain() }
}

do { try run() }
catch {
    FileHandle.standardError.write(Data("Builder rehearsal failed: \(error.localizedDescription)\n".utf8))
    exit(EXIT_FAILURE)
}
