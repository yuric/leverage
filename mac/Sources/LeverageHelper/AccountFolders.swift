import Foundation
import LeverageKit

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The settings folder of each login of a provider that keeps its accounts
/// in folders (L584, CL-9, CL-18): `<support folder>/accounts/<credential id>`.
/// The helper creates it and never adopts one: whatever is already at that
/// place (an earlier try's folder, or a link to another program's) is
/// removed first, never used, and a link's target is never touched.
struct AccountFolders: Sendable {
    let root: URL

    init(supportFolder: URL) {
        root = supportFolder.appendingPathComponent("accounts", isDirectory: true)
    }

    func folder(for credential: UUID) -> URL {
        root.appendingPathComponent(credential.contractString, isDirectory: true)
    }

    /// A new, empty folder, readable by this user only.
    func createFresh(for credential: UUID) throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let place = folder(for: credential)
        if (try? files.attributesOfItem(atPath: place.path)) != nil {
            // removeItem removes a link itself, never what it points to.
            try files.removeItem(at: place)
        }
        try files.createDirectory(at: place, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: place.path)
        return place
    }

    /// The folder an add made, when it is there and is a real folder.
    func existing(for credential: UUID) -> URL? {
        let place = folder(for: credential)
        guard let kind = try? FileManager.default.attributesOfItem(atPath: place.path)[.type] as? FileAttributeType,
              kind == .typeDirectory
        else { return nil }
        return place
    }

    /// Deletes the folder and everything the sign-in wrote into it.
    func remove(for credential: UUID) {
        try? FileManager.default.removeItem(at: folder(for: credential))
    }

    // The workspace a folder was made for, which the start-up sweep needs
    // before it deletes one (`StartupCredentialSweep`): a file in the
    // folder holding the workspace's ID. Neither call follows a link.

    static let workspaceMarkName = ".leverage-workspace"
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    /// The credential IDs that name an entry of the accounts folder.
    func credentialIDs() -> [UUID] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.compactMap { name in UUID(uuidString: name).flatMap { $0.contractString == name ? $0 : nil } }
    }

    /// Marks the credential's folder, a real folder of this user, with the
    /// workspace.
    func markWorkspace(_ workspaceID: UUID, for credential: UUID) throws {
        let dir = open(folder(for: credential).path, Self.directoryFlags)
        guard dir >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid() else { throw CocoaError(.fileWriteNoPermission) }
        let file = openat(dir, Self.workspaceMarkName, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(file) }
        let bytes = Array("\(workspaceID.contractString)\n".utf8)
        guard write(file, bytes, bytes.count) == bytes.count else { throw CocoaError(.fileWriteUnknown) }
    }

    /// The workspace the credential's folder is marked with; nil when it
    /// is not a real folder or has no readable mark.
    func workspaceMark(for credential: UUID) -> UUID? {
        let dir = open(folder(for: credential).path, Self.directoryFlags)
        guard dir >= 0 else { return nil }
        defer { close(dir) }
        let file = openat(dir, Self.workspaceMarkName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == 37 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 37)
        guard read(file, &bytes, 37) == 37, bytes[36] == 0x0A else { return nil }
        let text = String(decoding: bytes[0..<36], as: UTF8.self)
        return UUID(uuidString: text).flatMap { $0.contractString == text ? $0 : nil }
    }
}
