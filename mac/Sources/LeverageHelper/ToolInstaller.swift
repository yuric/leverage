import Foundation
import LeverageKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Installs a provider's tool from its catalog source, after the owner
/// confirmed what and from where (L603, L715, PV-5), with no terminal and no
/// administrator: a vendor's script run with its shell, a vendor's release
/// archive unpacked into `<support folder>/tools/<provider>/`, where
/// `ToolLocator` looks first, or a vendor's signed program, checked before
/// it ever runs and moved into its folder in one step. An address that is
/// not HTTPS on a host the catalog entry lists is refused before anything
/// is fetched.
///
/// The download and the signature check are parameters, so no test fetches
/// or runs a real installer.
struct ToolInstaller: Sendable {
    enum Failure: Error, Equatable {
        /// The address is not HTTPS on a listed host.
        case refusedAddress
        /// The download did not answer with the file.
        case unreachable
        /// The script or the unpacking failed.
        case failed
        /// The script did not finish within the install limit.
        case timedOut
        /// The program's code signature does not name the catalog's team,
        /// or Apple did not notarize it.
        case unsigned
    }

    /// Fetches `address` into the folder given and returns the local file.
    typealias Fetch = @Sendable (_ address: URL, _ folder: URL) async throws -> URL
    /// Whether the program's code signature names `team` and Apple
    /// notarized it. It must not run the program.
    typealias VerifySignature = @Sendable (_ program: URL, _ team: String) async -> Bool

    private let log: Log
    let settings: HelperSettings
    let timings: HelperTimings
    /// Nil: the real download over HTTPS.
    let fetch: Fetch?
    let verifySignature: VerifySignature

    init(
        settings: HelperSettings, timings: HelperTimings, fetch: Fetch? = nil,
        verifySignature: @escaping VerifySignature = { await CodeSignature.verify($0, team: $1) },
        log: Log = Log(component: "helper")
    ) {
        self.settings = settings
        self.timings = timings
        self.fetch = fetch
        self.verifySignature = verifySignature
        self.log = log
    }

    /// The largest download: a script, an archive or a program.
    static let downloadLimit = 512 << 20
    /// The largest answer of a `binary` installer's version address.
    static let versionLimit = 64

    /// A `binary` install: the version the vendor named and the program's
    /// path, which the installed tool must then answer at.
    struct Installed: Equatable, Sendable {
        let version: String
        let path: String
    }

    /// Installs the tool. For a `binary` installer it returns what it
    /// installed, which is then checked where it was put.
    @discardableResult
    func install(_ entry: ProviderEntry, from installer: Installer) async throws -> Installed? {
        guard installer.permits(installer.url) else { throw Failure.refusedAddress }
        let files = FileManager.default
        let downloads = settings.supportFolder.appendingPathComponent(
            "downloads/\(UUID().uuidString.lowercased())", isDirectory: true)
        try files.createDirectory(at: downloads, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: downloads) }

        var limit = Self.downloadLimit
        if case .binary = installer.kind { limit = Self.versionLimit }
        log.info("Downloading installer for \(entry.id) from \(installer.url.absoluteString)")
        let file = try await download(installer.url, from: installer, into: downloads, limit: limit)

        log.info("Running installer for \(entry.id)")
        switch installer.kind {
        case .script(let shell):
            let guarded = downloads.appendingPathComponent("guard", isDirectory: true)
            try Self.writeSudoGuard(in: guarded)
            try await run(scriptRequest(shell: shell, script: file, guardFolder: guarded))
            return nil
        case .archive(let program):
            try await unpack(file, program: program, entry: entry)
            return nil
        case .binary(_, let folder, let team, _):
            return try await installBinary(
                entry, from: installer, versionFile: file, folder: folder, team: team, downloads: downloads)
        }
    }

    /// Fetches `address`, refusing an answer over `limit` bytes.
    private func download(_ address: URL, from installer: Installer, into folder: URL, limit: Int) async throws
        -> URL {
        let file: URL
        do {
            if let fetch {
                file = try await fetch(address, folder)
            } else {
                file = try await HTTPSDownload(installer: installer, log: log)
                    .fetch(address, into: folder, maximumBytes: limit)
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            log.warning("Installer download failed from \(address.absoluteString)")
            throw Failure.unreachable
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? nil
        guard let size, size <= limit else {
            try? FileManager.default.removeItem(at: file)
            log.warning("Installer download from \(address.absoluteString) is over \(limit) bytes")
            throw Failure.failed
        }
        return file
    }

    /// The installer script's run: its shell, an allow-listed environment
    /// (no Leverage token), standard input closed, and the install limit.
    /// `guardFolder`, first on PATH, holds a `sudo` that refuses, so that a
    /// script that asks for administrator rights stops there.
    func scriptRequest(shell: String, script: URL, guardFolder: URL? = nil) -> SubprocessRequest {
        let path = (guardFolder.map { [$0.path] } ?? []) + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        return SubprocessRequest(
            executable: shell, arguments: [script.path],
            environment: Subprocess.environment(
                allowing: [EnvironmentKeys.home, EnvironmentKeys.tmpdir, EnvironmentKeys.lang, EnvironmentKeys.user],
                from: settings.environment,
                setting: [EnvironmentKeys.path: path.joined(separator: ":")]),
            timeLimit: timings.installLimit, gracePeriod: .seconds(5), maximumOutputBytes: 1 << 20)
    }

    static func writeSudoGuard(in folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sudo = folder.appendingPathComponent("sudo")
        try Data("#!/bin/sh\necho 'Leverage installs tools without administrator rights.' >&2\nexit 1\n".utf8)
            .write(to: sudo)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sudo.path)
    }

    /// A signed program: the version file names the version, the program is
    /// fetched from the catalog's address for it, its signature is checked
    /// before anything runs it, and it replaces `<home>/<folder>/<tool>` in
    /// one rename. Nothing else is written: no shell file, no completions,
    /// no other names.
    private func installBinary(
        _ entry: ProviderEntry, from installer: Installer, versionFile: URL, folder: String, team: String,
        downloads: URL
    ) async throws -> Installed {
        let text = (try? String(contentsOf: versionFile, encoding: .utf8)) ?? ""
        let version = text.split(whereSeparator: \.isNewline).first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9._]+)?/) != nil else {
            log.warning("\(installer.url.absoluteString) did not answer a version for \(entry.id)")
            throw Failure.unreachable
        }
        guard let address = installer.binaryAddress(version: version), installer.permits(address) else {
            throw Failure.refusedAddress
        }
        log.info("Downloading \(entry.id) \(version) from \(address.absoluteString)")
        let program = try await download(address, from: installer, into: downloads, limit: Self.downloadLimit)
        // A link, or anything but a plain file, is never checked or put in
        // place: what codesign reads must be what is renamed.
        guard Self.isRegularFile(program) else {
            log.warning("Refused \(entry.id) \(version): the download is not a regular file")
            throw Failure.failed
        }
        let (size, digest) = try Self.measure(program)
        log.info("Downloaded \(address.absoluteString): \(size) bytes, sha256 \(digest)")

        guard await verifySignature(program, team) else {
            log.warning("Refused \(entry.id) \(version): its code signature does not name team \(team), or it is not notarized")
            throw Failure.unsigned
        }
        log.info("\(entry.id) \(version) is signed by team \(team) and notarized")

        guard let home = settings.environment[EnvironmentKeys.home], !home.isEmpty else { throw Failure.failed }
        let files = FileManager.default
        let target = URL(fileURLWithPath: home).appendingPathComponent(folder, isDirectory: true)
        let tool = target.appendingPathComponent(entry.toolName)
        let staged = target.appendingPathComponent(".\(entry.toolName).\(UUID().uuidString.lowercased())")
        do {
            try files.createDirectory(at: target, withIntermediateDirectories: true)
            Self.sweepStaged(in: target, tool: entry.toolName)
            try files.moveItem(at: program, to: staged)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staged.path)
        } catch {
            try? files.removeItem(at: staged)
            log.warning("Could not place \(entry.id) in \(folder); filesystem error \((error as NSError).code)")
            throw Failure.failed
        }
        // rename(2) replaces the tool, or a link of that name, in one step.
        guard Self.isRegularFile(staged), rename(staged.path, tool.path) == 0 else {
            log.warning("Could not install \(entry.id) as \(folder)/\(entry.toolName); errno \(errno)")
            try? files.removeItem(at: staged)
            throw Failure.failed
        }
        log.info("Installed \(entry.id) \(version) as ~/\(folder)/\(entry.toolName)")
        return Installed(version: version, path: tool.path)
    }

    /// True when `file` itself, not what a link names, is a regular file.
    static func isRegularFile(_ file: URL) -> Bool {
        var status = stat()
        return lstat(file.path, &status) == 0 && (status.st_mode & S_IFMT) == S_IFREG
    }

    /// Removes programs an earlier install staged in `folder` and never
    /// renamed into place (`.<tool>.<uuid>`), when it was stopped.
    static func sweepStaged(in folder: URL, tool: String) {
        let files = FileManager.default
        for name in (try? files.contentsOfDirectory(atPath: folder.path)) ?? []
        where name.hasPrefix(".\(tool).") && UUID(uuidString: String(name.dropFirst(tool.count + 2))) != nil {
            try? files.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    /// Whether a tool's version output names `version` as a word of its
    /// own, so that 1.0.10 is not taken for 1.0.106.
    static func reports(_ output: String, version: String) -> Bool {
        output.split(whereSeparator: { $0.isWhitespace || "(),;".contains($0) })
            .contains { $0 == version || $0 == "v" + version }
    }

    /// The file's size and SHA-256, read in pieces.
    static func measure(_ file: URL) throws -> (Int, String) {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256Hasher()
        var size = 0
        while let piece = try handle.read(upToCount: 1 << 20), !piece.isEmpty {
            hasher.update(piece)
            size += piece.count
        }
        return (size, hasher.finalizeHex())
    }

    private func run(_ request: SubprocessRequest) async throws {
        let result: SubprocessResult
        do {
            result = try await Subprocess.run(request)
        } catch SubprocessError.startFailed(let call, let errno) {
            log.warning("Installer subprocess could not start: \(call), errno \(errno)")
            throw Failure.failed
        } catch {
            log.warning("Installer subprocess could not start")
            throw Failure.failed
        }
        if result.endedBy == .timeLimit { throw Failure.timedOut }
        guard result.succeeded else {
            // Vendor output may contain configuration, paths or credentials. Log only process metadata.
            log.warning("Installer subprocess \(result.termination), stderr bytes \(result.standardError.count)")
            throw Failure.failed
        }
    }

    /// Unpacks the archive into the provider's tools folder and names its
    /// program after the tool.
    private func unpack(_ archive: URL, program: String, entry: ProviderEntry) async throws {
        let files = FileManager.default
        let folder = settings.supportFolder.appendingPathComponent("tools/\(entry.id)", isDirectory: true)
        let staging = folder.deletingLastPathComponent()
            .appendingPathComponent(".unpack-\(UUID().uuidString.lowercased())", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: staging) }

        // tar refuses members that leave the folder (absolute paths, "..").
        try await run(SubprocessRequest(
            executable: "/usr/bin/tar", arguments: ["-xzf", archive.path, "-C", staging.path],
            environment: ["PATH": "/usr/bin:/bin"], timeLimit: timings.installLimit, maximumOutputBytes: 1 << 20))

        let unpacked = staging.appendingPathComponent(program)
        var isFolder: ObjCBool = false
        guard !program.contains(".."), files.fileExists(atPath: unpacked.path, isDirectory: &isFolder),
              !isFolder.boolValue
        else { throw Failure.failed }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let tool = folder.appendingPathComponent(entry.toolName)
        try? files.removeItem(at: tool)
        do {
            try files.moveItem(at: unpacked, to: tool)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        } catch {
            throw Failure.failed
        }
    }

    /// An `install_tool` request (IN-23): installs the provider's tool and
    /// reports it installed with its version, or the reason it is not.
    func handle(_ request: HelperRequest) async -> HelperRequestResult {
        func failed(_ failure: HelperCheckFailure?) -> HelperRequestResult {
            HelperRequestResult(
                outcome: .failed, checks: [HelperCheckResult(check: .toolInstalled, passed: false, failure: failure)],
                toolVersion: nil)
        }
        guard let provider = request.params.provider, let entry = ProviderCatalog.entry(for: provider.rawValue),
              let installer = entry.installer.value
        else { return failed(.notInstalled) }
        func installed(_ tool: LocatedTool) -> HelperRequestResult {
            HelperRequestResult(outcome: .finished, checks: [HelperCheckResult(check: .toolInstalled, passed: true)],
                                toolVersion: tool.version)
        }
        // The owner may have installed manually after this request was queued.
        let locator = ToolLocator(settings: settings, timings: timings)
        if let existing = await locator.locate(entry) {
            log.info("Existing executable for \(entry.id) passed its version check")
            return installed(existing)
        }
        let binary: Installed?
        do {
            binary = try await install(entry, from: installer)
        } catch let failure as Failure {
            log.warning("Installer for \(entry.id) failed: \(failure)")
            switch failure {
            case .refusedAddress, .unsigned: return failed(.rejected)
            case .unreachable: return failed(.unreachable)
            case .failed: return failed(nil)
            case .timedOut: return failed(.timedOut)
            }
        } catch {
            log.warning("Could not prepare or unpack installer files for \(entry.id)")
            return failed(nil)
        }
        log.info("Finding the executable for \(entry.id)")
        // A program the helper put in place is checked there, never a tool
        // of that name found earlier in the search.
        guard let path = binary?.path ?? locator.find(entry) else {
            log.warning("Installer finished but \(entry.id)'s executable was not found")
            return failed(.notInstalled)
        }
        log.info("Checking the installed version for \(entry.id)")
        guard let tool = await locator.locate(entry, at: path) else {
            log.warning("Installed tool for \(entry.id) failed its version check")
            if binary != nil { try? FileManager.default.removeItem(atPath: path) }
            return failed(.noAnswer)
        }
        if let binary, !Self.reports(tool.version, version: binary.version) {
            // Removed, so that a Retry cannot find it as an install already there.
            log.warning("Installed \(entry.id) does not report version \(binary.version); removed it")
            try? FileManager.default.removeItem(atPath: path)
            return failed(.noAnswer)
        }
        // The executable path and its version output can contain account data.
        log.info("Installed executable for \(entry.id) passed its version check")
        return installed(tool)
    }
}

/// The real download: HTTPS only, and the answer must be a 200 from an
/// address the installer permits, also after a redirect. It uses the
/// session that keeps nothing, as the API's clients do, so that no program
/// of Leverage's has a URL cache on disk.
struct HTTPSDownload: Sendable {
    /// The longest wait for the next bytes.
    static let downloadTimeout: TimeInterval = 120
    /// The longest whole download: a vendor's program can be 200 MB.
    static let resourceTimeout: TimeInterval = 600
    static let boundedSession: URLSession = {
        let configuration = HTTPTransport.uncachedConfiguration()
        configuration.timeoutIntervalForResource = resourceTimeout
        return URLSession(configuration: configuration)
    }()

    let installer: Installer
    let session: URLSession
    private let log: Log

    init(installer: Installer, session: URLSession = Self.boundedSession, log: Log = Log(component: "helper")) {
        self.installer = installer
        self.session = session
        self.log = log
    }

    static func accepts(finalURL: URL, for installer: Installer) -> Bool {
        installer.permits(finalURL)
    }

    /// Fetches `address` into `folder`, refusing an answer over
    /// `maximumBytes` by its stated length or by what arrived. Both are
    /// judged after the whole body is in memory, so the limit keeps an
    /// oversized answer off the disk but does not bound the memory it uses
    /// while it downloads; the session's resource timeout bounds that.
    func fetch(_ address: URL, into folder: URL, maximumBytes: Int = ToolInstaller.downloadLimit) async throws
        -> URL {
        guard installer.permits(address) else { throw ToolInstaller.Failure.refusedAddress }
        var request = URLRequest(url: address)
        request.timeoutInterval = Self.downloadTimeout
        let redirects = InstallerRedirects(installer: installer)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: redirects)
        } catch let error as URLError {
            if redirects.refused { throw ToolInstaller.Failure.refusedAddress }
            log.warning("Installer download from \(address.absoluteString) failed: network error \(error.code.rawValue)")
            throw ToolInstaller.Failure.unreachable
        }
        if redirects.refused { throw ToolInstaller.Failure.refusedAddress }
        try validate(response)
        guard response.expectedContentLength <= Int64(maximumBytes), data.count <= maximumBytes else {
            log.warning("Installer download from \(address.absoluteString) is over \(maximumBytes) bytes")
            throw ToolInstaller.Failure.failed
        }
        let file = folder.appendingPathComponent(address.lastPathComponent.isEmpty ? "download" : address.lastPathComponent)
        do {
            try data.write(to: file)
        } catch {
            log.warning("Could not write installer download; filesystem error \((error as NSError).code)")
            throw ToolInstaller.Failure.failed
        }
        return file
    }

    func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, let url = http.url else {
            throw ToolInstaller.Failure.unreachable
        }
        guard Self.accepts(finalURL: url, for: installer) else {
            log.warning("Installer download refused: it ended at \(url.absoluteString)")
            throw ToolInstaller.Failure.refusedAddress
        }
        guard http.statusCode == 200 else {
            // A CDN's challenge page answers 403 or 503: unreachable
            // without a browser, so the address is logged with the status.
            log.warning("Installer download from \(url.absoluteString) answered HTTP \(http.statusCode)")
            throw ToolInstaller.Failure.unreachable
        }
    }
}

/// Refuse a redirect before sending a request to an unapproved endpoint.
final class InstallerRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let installer: Installer
    private let lock = NSLock()
    private var rejected = false
    var refused: Bool { lock.withLock { rejected } }

    init(installer: Installer) { self.installer = installer }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let url = request.url, HTTPSDownload.accepts(finalURL: url, for: installer) else {
            Log(component: "helper").warning("Installer redirect address refused")
            lock.withLock { rejected = true }
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
