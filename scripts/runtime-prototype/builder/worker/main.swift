import Darwin
import Foundation
import Virtualization
import zlib

enum Failure: String, Error { case arguments, busy, storage, cancelled, timeout, guest }
private var interrupted: sig_atomic_t = 0
private let parent = getppid()
private let deadline = ProcessInfo.processInfo.systemUptime + 1800
private let fs = FileManager.default

func checkRunning() throws {
    guard interrupted == 0, getppid() == parent else { throw Failure.cancelled }
    guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.timeout }
}

private func newFile(_ path: URL) throws -> FileHandle {
    let fd = open(path.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure.storage }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
}

private func expand(_ media: URL, to file: FileHandle) throws {
    guard let source = gzopen(media.path, "rb") else { throw Failure.storage }
    defer { gzclose(source) }
    let size = 1 << 20
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
    defer { buffer.deallocate() }
    let zero = calloc(1, size)!
    defer { free(zero) }
    var bytes: UInt64 = 0
    while true {
        try checkRunning()
        let n = Int(gzread(source, buffer, UInt32(size)))
        guard n >= 0 else { throw Failure.storage }
        if n == 0 { break }
        bytes += UInt64(n)
        guard bytes <= 3_758_096_384 else { throw Failure.storage }
        if memcmp(buffer, zero, n) == 0 {
            try file.seek(toOffset: bytes)
        } else {
            try file.write(contentsOf: Data(bytesNoCopy: buffer, count: n, deallocator: .none))
        }
    }
    guard bytes == 3_758_096_384 else { throw Failure.storage }
    try file.truncate(atOffset: 8 << 30)
}

private final class Guest: NSObject, VZVirtualMachineDelegate {
    var stopped = false
    var failed = false
    func guestDidStop(_ virtualMachine: VZVirtualMachine) { stopped = true }
    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) { failed = true }
}

private func build(media: URL, state: URL, snapshot: URL, definitions: URL, result: URL) throws {
    let base = state.appendingPathComponent("base.raw")
    let scratch = try newFile(base)
    try expand(media.appendingPathComponent("base.raw.gz"), to: scratch)
    try scratch.close()
    let output = state.appendingPathComponent("output.raw")
    let outputFile = try newFile(output)
    try outputFile.truncate(atOffset: WorkerExport.diskBytes)

    let config = VZVirtualMachineConfiguration()
    config.cpuCount = 2
    config.memorySize = 2 << 30
    let loader = VZEFIBootLoader()
    loader.variableStore = try VZEFIVariableStore(creatingVariableStoreAt: state.appendingPathComponent("efi"))
    config.bootLoader = loader
    config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
    config.storageDevices = try [(base, false), (media.appendingPathComponent("builder.iso"), true), (output, false)].map {
        VZVirtioBlockDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(url: $0.0, readOnly: $0.1))
    }
    config.directorySharingDevices = [("snapshot", snapshot), ("definitions", definitions)].map { tag, path in
        let device = VZVirtioFileSystemDeviceConfiguration(tag: tag)
        device.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: path, readOnly: true))
        return device
    }
    try config.validate()
    let guest = Guest()
    let vm = VZVirtualMachine(configuration: config)
    vm.delegate = guest
    vm.start { if case .failure = $0 { guest.failed = true } }
    while !guest.stopped && !guest.failed {
        try checkRunning()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    }
    guard guest.stopped && !guest.failed else { throw Failure.guest }
    try checkRunning()
    let partial = result.deletingLastPathComponent().appendingPathComponent(".image-export-" + UUID().uuidString)
    guard mkdir(partial.path, 0o700) == 0 else { throw Failure.storage }
    defer { try? fs.removeItem(at: partial) }
    try outputFile.seek(toOffset: 0)
    try WorkerExport.unpack(outputFile, to: partial, checkRunning: checkRunning)
    try checkRunning()
    guard renamex_np(partial.path, result.path, UInt32(RENAME_EXCL)) == 0 else { throw Failure.storage }
}

private func run() throws {
    guard CommandLine.arguments.count == 4, let media = Bundle.main.resourceURL else { throw Failure.arguments }
    let paths = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0).standardizedFileURL }
    let snapshot = paths[0], definitions = paths[1], result = paths[2]
    var info = stat()
    guard lstat(result.path, &info) == -1, errno == ENOENT,
          lstat(definitions.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw Failure.arguments }
    // The helper owns its filtered snapshot and makes a private definitions directory.
    let input = open(snapshot.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard input >= 0 else { throw Failure.arguments }
    defer { close(input) }
    guard flock(input, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
    let cache = fs.temporaryDirectory.appendingPathComponent("local.leverage.image-builder")
    guard mkdir(cache.path, 0o700) == 0 || errno == EEXIST else { throw Failure.storage }
    let lock = open(cache.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard lock >= 0 else { throw Failure.storage }
    defer { close(lock) }
    guard fstat(lock, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else { throw Failure.storage }
    // Boot one VM at a time. Reclaim an interrupted guest's disk under the same lock.
    while flock(lock, LOCK_EX | LOCK_NB) != 0 {
        guard errno == EWOULDBLOCK else { throw Failure.storage }
        try checkRunning()
        Thread.sleep(forTimeInterval: 0.1)
    }
    let state = cache.appendingPathComponent("guest")
    if fs.fileExists(atPath: state.path) { try fs.removeItem(at: state) }
    guard mkdir(state.path, 0o700) == 0 else { throw Failure.storage }
    defer { try? fs.removeItem(at: state) }
    try build(media: media, state: state, snapshot: snapshot, definitions: definitions, result: result)
}

umask(0o077)
signal(SIGTERM) { _ in interrupted = 1 }
signal(SIGINT) { _ in interrupted = 1 }
signal(SIGHUP) { _ in interrupted = 1 }
do { try run() } catch {
    FileHandle.standardError.write(Data("Image build failed (\(error)).\n".utf8))
    exit(EXIT_FAILURE)
}
