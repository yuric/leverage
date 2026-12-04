#if LEVERAGE_GUEST_REHEARSAL
import Darwin
import Foundation
import LeverageKit

enum RehearsalMode: String {
    case fresh, seed, reopen

    static func configured(in environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Self {
        guard let mode = Self(rawValue: environment["LEVERAGE_PRIVATE_REHEARSAL_MODE"] ?? "fresh") else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return mode
    }
}

struct RehearsalTask: Codable, Equatable, Sendable {
    let id: UUID
    let title: String
    let events: [EventRecord]

    var isComplete: Bool {
        !title.isEmpty && events.contains { $0.taskID == id && $0.type == .taskCreated }
    }
}

struct RehearsalCheckpoint: Codable {
    private struct FileIdentity: Codable, Equatable {
        let device: Int32
        let inode: UInt64

        init(_ url: URL) throws {
            var properties = stat()
            guard lstat(url.path, &properties) == 0 else { throw CocoaError(.fileReadCorruptFile) }
            try self.init(properties)
        }

        init(_ properties: stat) throws {
            guard properties.st_uid == getuid(), properties.st_mode & S_IFMT == S_IFREG,
                  properties.st_nlink == 1, properties.st_size > 0 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            device = properties.st_dev
            inode = properties.st_ino
        }
    }

    let task: RehearsalTask
    private let source: String
    private let disk: FileIdentity
    private let efi: FileIdentity

    private init(task: RehearsalTask, root: URL, source: String) throws {
        let guest = root.appendingPathComponent("guest")
        self.task = task
        self.source = source
        disk = try FileIdentity(guest.appendingPathComponent("workspace.raw"))
        efi = try FileIdentity(guest.appendingPathComponent("efi"))
    }

    static func signedSource() throws -> String {
        guard let source = Bundle.main.object(forInfoDictionaryKey: "LVRehearsalSource") as? String, !source.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return source
    }

    static func load(from root: URL, source: String) throws -> RehearsalCheckpoint {
        let file = root.appendingPathComponent("fixture.json")
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw CocoaError(.fileReadCorruptFile) }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? input.close() }
        var properties = stat()
        guard fstat(descriptor, &properties) == 0 else { throw CocoaError(.fileReadCorruptFile) }
        _ = try FileIdentity(properties)
        let limit = 64 * 1024
        guard let data = try input.read(upToCount: limit + 1), data.count <= limit else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let value = try JSONDecoder().decode(Self.self, from: data)
        let current = try Self(task: value.task, root: root, source: source)
        guard value.task.isComplete, value.source == source, value.disk == current.disk, value.efi == current.efi else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }

    // The app owns the private support lock. Until a clean second shutdown
    // saves this checkpoint again, another reopen must fail closed.
    static func claim(in root: URL, source: String) throws -> RehearsalTask {
        let checkpoint = try load(from: root, source: source)
        try FileManager.default.removeItem(at: root.appendingPathComponent("fixture.json"))
        return checkpoint.task
    }

    static func save(_ task: RehearsalTask, to root: URL, source: String) throws {
        let file = root.appendingPathComponent("fixture.json")
        guard task.isComplete, !FileManager.default.fileExists(atPath: file.path) else {
            throw CocoaError(.fileWriteFileExists)
        }
        let value = try Self(task: task, root: root, source: source)
        try JSONEncoder().encode(value).write(to: file, options: .atomic)
    }
}
#endif
