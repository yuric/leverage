import Foundation
import LeverageKit

/// The helper's `docker` commands for Hosted apps (FR-175, FR-177): the
/// engine check, the ARM64 build, the tag, the registry login and the push.
/// The grant's registry password goes on `docker login`'s standard input
/// only, never in an argument, a log or a file of the helper's.
struct DockerTool: HostedImageTool {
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

    private func run(
        _ arguments: [String], limit: Duration, input: Data? = nil, adding extra: [String: String] = [:]
    ) async throws(Failure) -> SubprocessResult {
        guard let program else { throw .notInstalled }
        let request = SubprocessRequest(
            executable: program.path, arguments: arguments,
            environment: environment(program).merging(extra) { _, added in added }, timeLimit: limit)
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

    /// The snapshotter of Docker's containerd image store, as `docker info`
    /// names it in `DriverStatus`.
    static let containerdSnapshotter = "io.containerd.snapshotter.v1"

    /// Nil when the engine answers and keeps images in the containerd image
    /// store; else why the build cannot start. Only that store keeps the
    /// manifest buildx made through `--load` and the push, so only there is
    /// the pushed digest the approved one (FR-177). An engine without it is
    /// reported `docker_unsupported`.
    func unavailable() async -> BuildUnavailableCause? {
        guard program != nil else { return .dockerNotInstalled }
        guard let result = try? await run(["info", "--format", "{{json .DriverStatus}}"], limit: timings.dockerCheck),
              result.succeeded else { return .dockerNotRunning }
        guard Self.usesContainerdStore(String(decoding: result.standardOutput, as: UTF8.self)) else {
            return .dockerUnsupported
        }
        return nil
    }

    /// Whether `docker info`'s `DriverStatus`, as JSON, names the containerd
    /// snapshotter as its driver type.
    static func usesContainerdStore(_ driverStatus: String) -> Bool {
        guard let rows = try? JSONDecoder().decode([[String]].self, from: Data(driverStatus.utf8)) else { return false }
        return rows.contains { $0.count == 2 && $0[0] == "driver-type" && $0[1] == containerdSnapshotter }
    }

    /// The tag every build of the task loads its image under before it is
    /// tagged with its digest.
    static func buildingTag(taskID: UUID) -> String { "leverage-app-\(taskID.contractString):building" }

    /// The local tag of a task's image with this digest, which the deploy
    /// pushes.
    static func localTag(taskID: UUID, digest: String) -> String {
        "leverage-app-\(taskID.contractString):\(digest)"
    }

    /// Builds the single-platform `linux/arm64` image from the snapshot with
    /// the generated Dockerfile, and answers its manifest digest as buildx
    /// reports it (`containerimage.digest`), never the local image ID. The
    /// image is then tagged with that digest for the push.
    ///
    /// `dockerignore` goes beside the Dockerfile as `Dockerfile.dockerignore`,
    /// which BuildKit reads in place of any ignore file of the context.
    func build(
        snapshot: URL, dockerfile: String, dockerignore: String, taskID: UUID, scratch: URL
    ) async throws(Failure) -> String {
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
            try Data(dockerignore.utf8).write(to: scratch.appendingPathComponent("Dockerfile.dockerignore"))
        } catch {
            throw .buildFailed
        }
        let building = Self.buildingTag(taskID: taskID)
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
    ///
    /// Each push has a Docker configuration folder of its own, made under
    /// `configParent` with mode 0700 and removed when the push ends: its
    /// `config.json` names no credential store or helper and already holds
    /// the grant's registry login (`makePrivateConfig`), so the grant's
    /// password is written nowhere but that folder, never in the owner's
    /// Docker configuration, the login keychain or a store another push
    /// shares. The engine is the one the owner's current Docker context
    /// names.
    func push(taskID: UUID, digest: String, grant: PushGrant, configParent: URL) async throws(Failure) -> String {
        let engine = await currentEngine()
        let config = configParent.appendingPathComponent(
            "docker-config-\(UUID().uuidString.lowercased())", isDirectory: true)
        do {
            try Self.makePrivateConfig(config, registry: grant.registry, credentials: grant.credentials)
        } catch {
            throw .pushFailed
        }
        defer { try? FileManager.default.removeItem(at: config) }
        var setting = ["DOCKER_CONFIG": config.path]
        if let engine { setting["DOCKER_HOST"] = engine }

        let login = try? await run(
            ["login", "--username", grant.credentials.username, "--password-stdin", grant.registry],
            limit: timings.dockerCheck, input: Data(grant.credentials.password.utf8), adding: setting)
        guard let login, login.succeeded else { throw .pushFailed }
        let remote = "\(grant.repository):\(Self.pushTag(grant: grant, digest: digest))"
        var reported: String?
        if let tagged = try? await run(
            ["tag", Self.localTag(taskID: taskID, digest: digest), remote], limit: timings.dockerCheck,
            adding: setting),
           tagged.succeeded,
           let pushed = try? await run(["push", remote], limit: timings.pushLimit, adding: setting),
           pushed.succeeded {
            reported = Self.pushedDigest(String(decoding: pushed.standardOutput, as: UTF8.self))
        }
        // The registry's tag only names the local image again: untagged,
        // the image stays under its local tag for a Try again.
        _ = try? await run(["image", "rm", remote], limit: timings.dockerCheck, adding: setting)
        _ = try? await run(["logout", grant.registry], limit: timings.dockerCheck, adding: setting)
        guard let reported else { throw .pushFailed }
        return reported
    }

    /// The tag a push gives the image in the grant's repository, whose tags
    /// are immutable: the grant's own characters, never issued twice, and
    /// the digest's first 12 hex characters, so no push reuses a tag.
    static func pushTag(grant: PushGrant, digest: String) -> String {
        let grantPart = String(grant.grantID.suffix(26).filter { $0.isLetter || $0.isNumber })
        return "\(grantPart)-\(digest.prefix(12))"
    }

    /// The engine address of the owner's current Docker context, which a
    /// push with a configuration folder of its own would otherwise not find
    /// (Docker Desktop keeps it in the owner's configuration); nil leaves
    /// Docker's default.
    func currentEngine() async -> String? {
        guard let result = try? await run(
            ["context", "inspect", "--format", "{{.Endpoints.docker.Host}}"], limit: timings.dockerCheck),
            result.succeeded else { return nil }
        let host = String(decoding: result.standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard host.hasPrefix("unix://") || host.hasPrefix("tcp://") || host.hasPrefix("ssh://"),
              !host.contains("\n") else { return nil }
        return host
    }

    /// A configuration folder with mode 0700 whose `config.json` names no
    /// credential store and no credential helpers, and holds the grant's
    /// login for its registry under `auths`.
    ///
    /// The login must already be there. When a configuration has no
    /// `credsStore`, no `credHelpers` and no entry under `auths`, the
    /// Docker CLI picks the platform's default credential helper, on macOS
    /// `docker-credential-osxkeychain` whenever it is on the PATH (as
    /// Docker Desktop puts it), so `docker login` with `{"auths":{}}`
    /// would put the grant's password in the owner's login keychain. With
    /// an entry it uses the file, and the login below only writes the
    /// same entry again.
    static func makePrivateConfig(_ folder: URL, registry: String, credentials: RegistryCredentials) throws {
        let manager = FileManager.default
        try manager.createDirectory(
            at: folder.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent("config.json")
        guard manager.createFile(atPath: file.path, contents: try privateConfig(registry: registry, credentials: credentials),
                                 attributes: [.posixPermissions: 0o600]) else { throw Failure.pushFailed }
    }

    /// The `config.json` of a push's folder: only `auths`, with the grant's
    /// registry and its `username:password` in base64, as `docker login`
    /// writes it to a file.
    static func privateConfig(registry: String, credentials: RegistryCredentials) throws -> Data {
        let auth = Data("\(credentials.username):\(credentials.password)".utf8).base64EncodedString()
        return try JSONEncoder().encode(["auths": [registry: ["auth": auth]]])
    }

    /// Every local tag of the task's images (`leverage-app-<task id>:<tag>`);
    /// nil when Docker is missing, stopped, or refused.
    func listImages(taskID: UUID) async -> [String]? {
        let repository = "leverage-app-\(taskID.contractString)"
        guard let listed = try? await run(
            ["image", "ls", "--filter", "reference=\(repository)", "--format", "{{.Repository}}:{{.Tag}}"],
            limit: timings.dockerCheck), listed.succeeded else { return nil }
        return String(decoding: listed.standardOutput, as: UTF8.self).split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix(repository + ":") }
    }

    /// Removes these local tags, which frees the images no other tag names.
    /// True when there were none or they are removed; false when Docker is
    /// missing, stopped, or refused.
    func removeImages(tags: [String], taskID _: UUID) async -> Bool {
        guard !tags.isEmpty else { return true }
        guard let removed = try? await run(["image", "rm"] + tags, limit: timings.dockerCheck) else { return false }
        return removed.succeeded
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
