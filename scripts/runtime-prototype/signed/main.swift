import Darwin
import Foundation
import Virtualization

// A developer rehearsal bundle boots a pristine guest and shuts down after the
// guest finishes checking the hosted workspace. There is no host share or NIC.
final class Boot: NSObject, VZVirtualMachineDelegate {
    var success = false
    var hostReadHealth = false
    #if LEVERAGE_GUEST_REHEARSAL
    var bridge: RehearsalBridge?
    #endif

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        exit(success && hostReadHealth ? EXIT_SUCCESS : EXIT_FAILURE)
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        FileHandle.standardError.write(Data("Guest stopped with an error: \(error)\n".utf8))
        exit(EXIT_FAILURE)
    }
}

func readHealth(_ vm: VZVirtualMachine, boot: Boot) {
    guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else { exit(EXIT_FAILURE) }
    device.connect(toPort: 52401) { result in
        guard case .success(let connection) = result else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { readHealth(vm, boot: boot) }
            return
        }
        DispatchQueue.global().async {
            let fd = connection.fileDescriptor
            guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK) != -1 else { exit(EXIT_FAILURE) }
            var timeout = timeval(tv_sec: 8, tv_usec: 0)
            guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                             socklen_t(MemoryLayout.size(ofValue: timeout))) == 0 else { exit(EXIT_FAILURE) }
            do {
                let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                let request = "GET /v1/health HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n"
                try stream.write(contentsOf: Data(request.utf8))
                var reply = Data()
                while let chunk = try stream.read(upToCount: 4096), !chunk.isEmpty {
                    reply.append(chunk)
                    guard reply.count <= 16384 else { throw CocoaError(.fileReadCorruptFile) }
                }
                guard let split = reply.range(of: Data("\r\n\r\n".utf8)),
                      String(decoding: reply[..<split.lowerBound], as: UTF8.self)
                        .components(separatedBy: "\r\n").first?.split(separator: " ").dropFirst().first == "200",
                      let health = try JSONSerialization.jsonObject(with: Data(reply[split.upperBound...]))
                        as? [String: String], health["status"] == "ok" else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                withExtendedLifetime(connection) {}
                DispatchQueue.main.async { boot.hostReadHealth = true; print("LEVERAGE_PROBE_HOST_READ health=200") }
            } catch {
                FileHandle.standardError.write(Data("Guest health probe failed: \(error.localizedDescription)\n".utf8))
                exit(EXIT_FAILURE)
            }
        }
    }
}

func diskKiB(_ disk: URL) throws -> Int64 {
    var metadata = stat()
    guard stat(disk.path, &metadata) == 0 else { throw POSIXError(.EIO) }
    return metadata.st_blocks / 2
}

func run() throws {
    let started = ProcessInfo.processInfo.systemUptime
    #if LEVERAGE_GUEST_REHEARSAL
    let parent = getppid()
    guard parent > 1 else { throw POSIXError(.ESRCH) }
    let parentExit = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .main)
    parentExit.setEventHandler { exit(EXIT_FAILURE) }
    parentExit.resume()
    defer { withExtendedLifetime(parentExit) {} }
    #endif
    #if LEVERAGE_GUEST_REHEARSAL
    guard CommandLine.arguments.count == 7,
          let first = UInt16(CommandLine.arguments[3]), let last = UInt16(CommandLine.arguments[4]),
          first > 1024, last >= first, last - first < 10,
          ["fresh", "seed", "reopen"].contains(CommandLine.arguments[6]) else { throw CocoaError(.fileReadInvalidFileName) }
    let control = URL(fileURLWithPath: CommandLine.arguments[5], isDirectory: true)
    let reopen = CommandLine.arguments[6] == "reopen"
    let timeout = 1000
    #else
    guard CommandLine.arguments.count == 3 else { throw CocoaError(.fileReadInvalidFileName) }
    let timeout = 420
    let reopen = false
    #endif
    guard let media = Bundle.main.resourceURL else {
        throw CocoaError(.fileReadInvalidFileName)
    }
    let destination = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    #if LEVERAGE_MANAGED_CANDIDATE
    // Publish the disk and EFI together. A cancelled first decompression can
    // be retried without ever mistaking its sparse output for a workspace.
    let state = reopen ? destination : control.appendingPathComponent("preparing", isDirectory: true)
    #else
    let state = destination
    #endif
    if !reopen, mkdir(state.path, 0o700) != 0 {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    #if LEVERAGE_GUEST_REHEARSAL
    guard control.deletingLastPathComponent() == destination.deletingLastPathComponent(),
          control.lastPathComponent.hasPrefix("boot-"),
          UUID(uuidString: String(control.lastPathComponent.dropFirst(5))) != nil else {
        throw CocoaError(.fileReadCorruptFile)
    }
    for directory in [state, control] {
        var properties = stat()
        guard lstat(directory.path, &properties) == 0, properties.st_uid == getuid(),
              properties.st_mode & S_IFMT == S_IFDIR, properties.st_mode & 0o077 == 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }
    let lock = open(state.appendingPathComponent("disk.lock").path,
                    O_RDWR | O_CLOEXEC | O_NOFOLLOW | (reopen ? 0 : O_CREAT | O_EXCL), 0o600)
    guard lock >= 0 else { throw POSIXError(.EIO) }
    defer { close(lock) }
    guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw POSIXError(.EBUSY) }
    #endif
    var disk = state.appendingPathComponent("workspace.raw")
    var efi = state.appendingPathComponent("efi")
    if reopen {
        for file in [disk, efi] {
            var properties = stat()
            guard lstat(file.path, &properties) == 0, properties.st_uid == getuid(),
                  properties.st_mode & S_IFMT == S_IFREG, properties.st_nlink == 1, properties.st_size > 0 else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
    } else {
        guard FileManager.default.createFile(atPath: disk.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let writable = try FileHandle(forWritingTo: disk)
        defer { try? writable.close() }
        let unpack = Process()
        unpack.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        unpack.arguments = ["-dc", media.appendingPathComponent("base.raw.gz").path]
        #if LEVERAGE_GUEST_REHEARSAL
        // Zeros in the Ubuntu base need no allocated blocks. The same sparse
        // disk is attached again on reopen.
        let output = Pipe()
        unpack.standardOutput = output
        try unpack.run()
        try? output.fileHandleForWriting.close()
        var offset: UInt64 = 0
        while true {
            // Foundation releases the temporary read buffer at pool drain.
            // A whole-disk pool retained gigabytes until the first VM start.
            let count = try autoreleasepool {
                guard let data = try output.fileHandleForReading.read(upToCount: 1 << 20) else { return 0 }
                if data.contains(where: { $0 != 0 }) {
                    try writable.seek(toOffset: offset)
                    try writable.write(contentsOf: data)
                }
                return data.count
            }
            if count == 0 { break }
            offset += UInt64(count)
        }
        #else
        unpack.standardOutput = writable
        try unpack.run()
        #endif
        unpack.waitUntilExit()
        guard unpack.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
        try writable.truncate(atOffset: 8 << 30)
    }
    let allocation = try diskKiB(disk)
    print("LEVERAGE_PROBE_DISK \(reopen ? "reopened" : "unpacked")_kib=\(allocation)")

    let configuration = VZVirtualMachineConfiguration()
    configuration.cpuCount = 2
    configuration.memorySize = 2 << 30
    let loader = VZEFIBootLoader()
    #if LEVERAGE_MANAGED_CANDIDATE
    if !reopen {
        _ = try VZEFIVariableStore(creatingVariableStoreAt: efi)
        try FileManager.default.moveItem(at: state, to: destination)
        disk = destination.appendingPathComponent("workspace.raw")
        efi = destination.appendingPathComponent("efi")
    }
    loader.variableStore = VZEFIVariableStore(url: efi)
    #else
    loader.variableStore = reopen ? VZEFIVariableStore(url: efi) : try VZEFIVariableStore(creatingVariableStoreAt: efi)
    #endif
    configuration.bootLoader = loader
    configuration.socketDevices = [VZVirtioSocketDeviceConfiguration()]
    configuration.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
    let permit = URL(fileURLWithPath: CommandLine.arguments[2])
    var disks = [(disk, false), (media.appendingPathComponent("runtime.iso"), true)]
    #if LEVERAGE_MANAGED_CANDIDATE
    let permitShare = VZVirtioFileSystemDeviceConfiguration(tag: "release-status")
    permitShare.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: permit, readOnly: true))
    let backup = destination.deletingLastPathComponent().appendingPathComponent("backups", isDirectory: true)
    if mkdir(backup.path, 0o700) != 0 && errno != EEXIST { throw POSIXError(.EIO) }
    var metadata = stat()
    guard lstat(backup.path, &metadata) == 0, metadata.st_uid == getuid(),
          metadata.st_mode & S_IFMT == S_IFDIR else { throw POSIXError(.EINVAL) }
    // virtiofs preserves the UID boundary: guest root cannot chmod the Mac
    // user's mount root. Make it writable to the guest's Rails UID here.
    // Only the owning Mac account can traverse its 0700 parent.
    guard chmod(backup.path, 0o1777) == 0 else { throw POSIXError(.EACCES) }
    let backupShare = VZVirtioFileSystemDeviceConfiguration(tag: "backups")
    backupShare.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: backup, readOnly: false))
    configuration.directorySharingDevices = [permitShare, backupShare]
    #else
    disks.append((permit, true))
    #endif
    configuration.storageDevices = try disks.map { url, readOnly in
        VZVirtioBlockDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(url: url, readOnly: readOnly))
    }
    // The guest only writes a bounded, secret-free result to its serial port.
    let console = VZVirtioConsoleDeviceSerialPortConfiguration()
    let pipe = Pipe()
    console.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil,
                                                           fileHandleForWriting: pipe.fileHandleForWriting)
    configuration.serialPorts = [console]
    try configuration.validate()
    let boot = Boot()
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
            if line.hasPrefix("LEVERAGE_PROBE_STAGE ") {
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                print("LEVERAGE_PROBE_TIMING \(line.dropFirst("LEVERAGE_PROBE_STAGE ".count)) elapsed_seconds=\(Int(elapsed))")
            }
            #if LEVERAGE_GUEST_REHEARSAL
            #if LEVERAGE_MANAGED_CANDIDATE
            if line == "LEVERAGE_PROBE_CLOCK_READY" { boot.bridge?.synchronizeClock() }
            #endif
            if line == "LEVERAGE_REHEARSAL_BRIDGE_READY" {
                do { try boot.bridge?.ready(); boot.hostReadHealth = true }
                catch { exit(EXIT_FAILURE) }
            }
            #endif
            if line == "LEVERAGE_PROBE_OK" {
                if let allocated = try? diskKiB(disk) { print("LEVERAGE_PROBE_DISK before_shutdown_kib=\(allocated)") }
                boot.success = true
            }
            if line.hasPrefix("LEVERAGE_PROBE_") { FileHandle.standardError.write(Data((line + "\n").utf8)) }
        }
        if buffer.count > 8192 { buffer.removeAll() }
    }
    source.resume()
    vm.start { result in
        if case .failure(let error) = result {
            FileHandle.standardError.write(Data("Guest start failed: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
        #if LEVERAGE_GUEST_REHEARSAL
        guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else { exit(EXIT_FAILURE) }
        do { boot.bridge = try RehearsalBridge(state: control, device: device, ports: first...last) }
        catch { exit(EXIT_FAILURE) }
        #else
        readHealth(vm, boot: boot)
        #endif
    }
    #if !LEVERAGE_MANAGED_CANDIDATE
    DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(timeout)) {
        FileHandle.standardError.write(Data("Guest timed out\n".utf8))
        exit(EXIT_FAILURE)
    }
    #endif
    withExtendedLifetime((vm, boot, pipe, source)) { dispatchMain() }
}

do { try run() }
catch {
    FileHandle.standardError.write(Data("Workspace rehearsal failed: \(error.localizedDescription)\n".utf8))
    exit(EXIT_FAILURE)
}
