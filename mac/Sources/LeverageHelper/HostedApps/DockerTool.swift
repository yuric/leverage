import Foundation
import LeverageKit

/// The helper's `docker` commands for Hosted apps (FR-175, FR-177): the
/// engine check, the ARM64 build, the tag, the registry login and the push.
/// The grant's registry password goes on `docker login`'s standard input
/// only, never in an argument, a log or a file of the helper's.
struct DockerTool: Sendable {
    enum Failure: Error, Equatable, Sendable {
        case notInstalled
        case notRunning
        case buildFailed
        case pushFailed
    }

    let program: URL?
    let home: String
    let timings: HostedTimings

    /// The usual folders of `docker` (as the app's DockerLocator), searched
    /// only when no program is named and no stand-in folder is set.
    static func locate(settings: HelperSettings) -> URL? {
        let files = FileManager.default
        if let named = settings.environment[EnvironmentKeys.dockerPath], !named.isEmpty {
            return files.isExecutableFile(atPath: named) ? URL(fileURLWithPath: named) : nil
        }
        let folders: [String]
        if let toolDir = settings.toolDir {
            folders = [toolDir]
        } else {
            folders = [
                "/usr/local/bin", "/opt/homebrew/bin", dockerDesktopBin, settings.home + "/.docker/bin",
            ]
        }
        for folder in folders {
            let candidate = folder + "/docker"
            if files.isExecutableFile(atPath: candidate) { return URL(fileURLWithPath: candidate) }
        }
        return nil
    }

    static let dockerDesktopBin = "/Applications/Docker.app/Contents/Resources/bin"

    private func environment(_ docker: URL) -> [String: String] {
        [
            EnvironmentKeys.home: home,
            EnvironmentKeys.path: [docker.deletingLastPathComponent().path, Self.dockerDesktopBin, "/usr/bin", "/bin"]
                .joined(separator: ":"),
        ]
    }

    private func run(_ arguments: [String], limit: Duration, input: Data? = nil) async throws(Failure)
        -> SubprocessResult {
        guard let program else { throw .notInstalled }
        let request = SubprocessRequest(
            executable: program.path, arguments: arguments, environment: environment(program), timeLimit: limit)
        do {
            if let input {
                let child = try await Subprocess.start(request, input: input)
                return await withTaskCancellationHandler { await child.wait() } onCancel: { child.stop() }
            }
            return try await Subprocess.run(request)
        } catch {
            throw .notInstalled
        }
    }

    /// Nil when the engine answers; else why the build cannot start.
    func unavailable() async -> BuildUnavailableCause? {
        guard program != nil else { return .dockerNotInstalled }
        guard let result = try? await run(["info", "--format", "{{.ServerVersion}}"], limit: timings.dockerCheck),
              result.succeeded else { return .dockerNotRunning }
        return nil
    }

    /// The local tag of a task's image with this digest, which the deploy
    /// pushes.
    static func localTag(taskID: UUID, digest: String) -> String {
        "leverage-app-\(taskID.contractString):\(digest)"
    }

    /// Builds the single-platform `linux/arm64` image from the snapshot with
    /// the generated Dockerfile, and answers its manifest digest as buildx
    /// reports it (`containerimage.digest`), never the local image ID. The
    /// image is then tagged with that digest for the push.
    func build(snapshot: URL, dockerfile: String, taskID: UUID, scratch: URL) async throws(Failure) -> String {
        let manager = FileManager.default
        do {
            try manager.createDirectory(
                at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw .buildFailed
        }
        defer { try? manager.removeItem(at: scratch) }
        let dockerfileURL = scratch.appendingPathComponent("Dockerfile")
        let metadata = scratch.appendingPathComponent("metadata.json")
        do {
            try Data(dockerfile.utf8).write(to: dockerfileURL)
        } catch {
            throw .buildFailed
        }
        let building = "leverage-app-\(taskID.contractString):building"
        let result = try await run([
            "buildx", "build", "--platform", "linux/arm64", "--provenance=false", "--sbom=false",
            "--load", "--file", dockerfileURL.path, "--tag", building, "--metadata-file", metadata.path,
            snapshot.path,
        ], limit: timings.buildLimit)
        guard result.succeeded, let digest = Self.digest(metadata: metadata) else { throw .buildFailed }
        let tagged = try await run(["tag", building, Self.localTag(taskID: taskID, digest: digest)], limit: timings.dockerCheck)
        guard tagged.succeeded else { throw .buildFailed }
        return digest
    }

    /// `containerimage.digest` of buildx's metadata file, without `sha256:`.
    static func digest(metadata: URL) -> String? {
        guard let data = FileManager.default.contents(atPath: metadata.path),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = object["containerimage.digest"] as? String else { return nil }
        return bareDigest(value)
    }

    /// 64 lower-case hex characters, from a digest with or without `sha256:`.
    static func bareDigest(_ value: String) -> String? {
        let hex = value.hasPrefix("sha256:") ? String(value.dropFirst(7)) : value
        guard hex.count == 64, hex.allSatisfy({ "0123456789abcdef".contains($0) }) else { return nil }
        return hex
    }

    /// Logs in to the grant's registry, pushes the image with the approved
    /// digest to the grant's repository, logs out, and answers the digest
    /// the registry reported for the push.
    func push(taskID: UUID, digest: String, grant: PushGrant) async throws(Failure) -> String {
        let login = try? await run(
            ["login", "--username", grant.credentials.username, "--password-stdin", grant.registry],
            limit: timings.dockerCheck, input: Data(grant.credentials.password.utf8))
        guard let login, login.succeeded else { throw .pushFailed }
        let remote = "\(grant.repository):\(String(grant.grantID.suffix(26)))"
        var reported: String?
        if let tagged = try? await run(
            ["tag", Self.localTag(taskID: taskID, digest: digest), remote], limit: timings.dockerCheck),
           tagged.succeeded,
           let pushed = try? await run(["push", remote], limit: timings.pushLimit), pushed.succeeded {
            reported = Self.pushedDigest(String(decoding: pushed.standardOutput, as: UTF8.self))
        }
        // The grant's credentials leave Docker's store as soon as the push ends.
        _ = try? await run(["logout", grant.registry], limit: timings.dockerCheck)
        guard let reported else { throw .pushFailed }
        return reported
    }

    /// The digest of `docker push`'s last line naming one:
    /// `<tag>: digest: sha256:<hex> size: <n>`.
    static func pushedDigest(_ output: String) -> String? {
        var found: String?
        for line in output.split(separator: "\n") {
            guard let range = line.range(of: "digest: ") else { continue }
            let rest = line[range.upperBound...].split(separator: " ").first.map(String.init) ?? ""
            if let digest = bareDigest(rest) { found = digest }
        }
        return found
    }
}
