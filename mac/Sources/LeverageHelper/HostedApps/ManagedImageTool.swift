#if LEVERAGE_MANAGED_IMAGE_REHEARSAL
import Foundation
import LeverageKit

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Image storage and transport for the private managed-runtime diagnostic.
struct ManagedImageTool: HostedImageTool {
    private typealias Folder = WorkSnapshot.OpenFolder
    private enum Failure: Error { case unavailable, invalidGrant, invalidImage }

    let tools: URL
    let supportFolder: URL
    let timings: HostedTimings

    private var buildctl: URL { tools.appendingPathComponent("buildctl") }
    private var crane: URL { tools.appendingPathComponent("crane") }
    private var hosted: URL { supportFolder.appendingPathComponent("hosted", isDirectory: true) }
    private var workerArguments: [String] {
        ["--addr", "unix://" + hosted.appendingPathComponent("buildkit.sock").path]
    }

    func unavailable() async -> BuildUnavailableCause? {
        guard Self.isTool(buildctl), Self.isTool(crane) else { return .dockerNotInstalled }
        guard let folder = try? existingHosted(), socketPresent(in: folder) else { return .dockerNotRunning }
        let name = "workers-" + UUID().contractString
        guard folder.makeFolder(name) != nil else { return .dockerNotRunning }
        defer { folder.removeEntry(name) }
        let workspace = hosted.appendingPathComponent(name, isDirectory: true)
        let result = try? await run(buildctl, workerArguments + ["debug", "workers"],
                                    in: workspace, limit: timings.dockerCheck)
        return result?.succeeded == true ? nil : .dockerNotRunning
    }

    func build(snapshot: URL, dockerfile: String, dockerignore: String, taskID: UUID, scratch: URL) async throws -> String {
        let name = scratch.lastPathComponent + "-" + UUID().contractString
        guard Self.isTool(buildctl), let folder = try existingHosted(),
              socketPresent(in: folder), let work = folder.makeFolder(name) else { throw Failure.unavailable }
        defer { folder.removeEntry(name) }

        let workspace = hosted.appendingPathComponent(name, isDirectory: true)
        let definitions = workspace.appendingPathComponent("definitions", isDirectory: true)
        let layout = workspace.appendingPathComponent("export", isDirectory: true)
        let home = workspace.appendingPathComponent("home", isDirectory: true)
        guard work.makeFolder("definitions") != nil, work.makeFolder("export") != nil,
              work.makeFolder("home") != nil else { throw Failure.unavailable }
        try Data(dockerfile.utf8).write(to: definitions.appendingPathComponent("Dockerfile"))
        try Data(dockerignore.utf8).write(to: definitions.appendingPathComponent("Dockerfile.dockerignore"))

        // BuildKit parses this one argument as CSV. Quote the destination
        // even if the support path contains a comma or a double quote.
        let destination = ("dest=" + layout.path).replacingOccurrences(of: "\"", with: "\"\"")
        let result = try await run(buildctl, workerArguments + [
            "build", "--frontend", "dockerfile.v0",
            "--local", "context=" + snapshot.path,
            "--local", "dockerfile=" + definitions.path,
            "--opt", "platform=linux/arm64",
            "--output", "type=oci,tar=false,\"\(destination)\"",
            "--metadata-file", workspace.appendingPathComponent("metadata.json").path,
        ], in: home, limit: timings.buildLimit)
        guard result.succeeded, let exported = work.child("export"),
              let verified = work.makeFolder("verified") else { throw Failure.invalidImage }
        let digest = try HostedOCILayout.buildDigest(in: work)
        try HostedOCILayout.verify(exported, digest: digest, copyingTo: verified)
        try Task.checkCancellation()

        guard let task = folder.folder("images")?.folder(taskID.contractString) else { throw Failure.unavailable }
        if renameat(work.descriptor, "verified", task.descriptor, digest) != 0 {
            // An identical build can find a complete layout already there.
            guard (errno == EEXIST || errno == ENOTEMPTY), let existing = task.child(digest) else {
                throw Failure.invalidImage
            }
            try HostedOCILayout.verify(existing, digest: digest)
        }
        return digest
    }

    func push(taskID: UUID, digest: String, grant: PushGrant, configParent: URL) async throws -> String {
        let repository = grant.repository.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard DockerTool.bareDigest(digest) == digest, grant.imageDigest == digest,
              Self.validRegistry(grant.registry), repository.count == 2,
              repository[0] == grant.registry, !repository[1].isEmpty,
              repository[1].utf8.allSatisfy(Self.isRepositoryByte)
        else { throw Failure.invalidGrant }
        guard Self.isTool(crane), configParent == hosted,
              let folder = try existingHosted(), let source = try existingTask(taskID, in: folder)?.child(digest)
        else { throw Failure.invalidImage }

        let name = "crane-config-" + UUID().contractString
        guard let scratch = folder.makeFolder(name) else { throw Failure.unavailable }
        defer { folder.removeEntry(name) }
        let workspace = hosted.appendingPathComponent(name, isDirectory: true)
        guard let verified = scratch.makeFolder("verified") else { throw Failure.unavailable }
        // Hand crane a fresh private copy. Every blob it reads was copied
        // from a non-link file and checked against the approved manifest.
        try HostedOCILayout.verify(source, digest: digest, copyingTo: verified)
        try Task.checkCancellation()

        let auth = Data((grant.credentials.username + ":" + grant.credentials.password).utf8).base64EncodedString()
        let config = try JSONEncoder().encode(["auths": [grant.registry: ["auth": auth]]])
        let path = workspace.appendingPathComponent("config.json").path
        guard FileManager.default.createFile(atPath: path, contents: config, attributes: [.posixPermissions: 0o600])
        else { throw Failure.unavailable }

        let remote = "\(grant.repository):\(DockerTool.pushTag(grant: grant, digest: digest))"
        let pushed = try await run(crane, ["push", workspace.appendingPathComponent("verified").path, remote],
                                   in: workspace, limit: timings.pushLimit)
        guard pushed.succeeded else { throw Failure.invalidImage }
        let reported = try await run(crane, ["digest", remote], in: workspace, limit: timings.dockerCheck)
        let remoteDigest = String(decoding: reported.standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard reported.succeeded, remoteDigest == "sha256:" + digest else { throw Failure.invalidImage }
        return digest
    }

    func listImages(taskID: UUID) async -> [String]? {
        do {
            guard let hosted = try existingHosted(), let task = try existingTask(taskID, in: hosted) else { return [] }
            return task.names()?.filter { DockerTool.bareDigest($0) == $0 }
                .sorted().map { DockerTool.localTag(taskID: taskID, digest: $0) }
        } catch {
            return nil
        }
    }

    func removeImages(tags: [String], taskID: UUID) async -> Bool {
        guard !tags.isEmpty else { return true }
        let prefix = DockerTool.localTag(taskID: taskID, digest: "")
        let digests = tags.map { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : "" }
        guard digests.allSatisfy({ DockerTool.bareDigest($0) == $0 }) else { return false }
        do {
            guard let hosted = try existingHosted(), let task = try existingTask(taskID, in: hosted) else { return true }
            for digest in digests { task.removeEntry(digest) }
            return digests.allSatisfy { Self.isMissing($0, in: task) }
        } catch {
            return false
        }
    }

    private func existingHosted() throws -> Folder? {
        guard let support = Folder.openNotLink(supportFolder) else {
            var info = stat()
            if lstat(supportFolder.path, &info) != 0, errno == ENOENT { return nil }
            throw Failure.unavailable
        }
        return try Self.existingFolder("hosted", in: support)
    }

    private func existingTask(_ taskID: UUID, in folder: Folder) throws -> Folder? {
        guard let images = try Self.existingFolder("images", in: folder) else { return nil }
        return try Self.existingFolder(taskID.contractString, in: images)
    }

    private static func existingFolder(_ name: String, in parent: Folder) throws -> Folder? {
        if let child = parent.child(name) { return child }
        if isMissing(name, in: parent) { return nil }
        throw Failure.invalidImage
    }

    private static func isMissing(_ name: String, in parent: Folder) -> Bool {
        var info = stat()
        return fstatat(parent.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
    }

    private func socketPresent(in folder: Folder) -> Bool {
        var info = stat()
        return fstatat(folder.descriptor, "buildkit.sock", &info, AT_SYMLINK_NOFOLLOW) == 0
            && info.st_mode & S_IFMT == S_IFSOCK && info.st_uid == geteuid()
    }

    private static func isTool(_ path: URL) -> Bool {
        var info = stat()
        return lstat(path.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
            && FileManager.default.isExecutableFile(atPath: path.path)
    }

    private static func validRegistry(_ host: String) -> Bool {
        let parts = host.split(separator: ":", omittingEmptySubsequences: false)
        guard let name = parts.first, !name.isEmpty,
              name.utf8.allSatisfy({ isRepositoryByte($0) && $0 != 47 && $0 != 95 }) else { return false }
        return parts.count == 1 || (parts.count == 2 && UInt16(parts[1]).map { $0 > 0 } == true)
    }

    private static func isRepositoryByte(_ byte: UInt8) -> Bool {
        (97...122).contains(byte) || (48...57).contains(byte) || [45, 46, 47, 95].contains(byte)
    }

    private func run(_ executable: URL, _ arguments: [String], in workspace: URL, limit: Duration) async throws
        -> SubprocessResult {
        try Task.checkCancellation()
        return try await Subprocess.run(SubprocessRequest(
            executable: executable.path,
            arguments: arguments,
            environment: ["PATH": "/usr/bin:/bin", "HOME": workspace.path, "DOCKER_CONFIG": workspace.path],
            workingDirectory: workspace.path,
            timeLimit: limit,
            maximumOutputBytes: 1 << 20))
    }
}
#endif
