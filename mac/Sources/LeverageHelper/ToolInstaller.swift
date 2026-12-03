import Foundation
import LeverageKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Installs a provider's tool from its catalog source, after the owner
/// confirmed what and from where (L603, L715, PV-5), with no terminal and no
/// administrator: a vendor's script run with its shell, or a vendor's
/// release archive unpacked into `<support folder>/tools/<provider>/`, where
/// `ToolLocator` looks first. An address that is not HTTPS on a host the
/// catalog entry lists is refused before anything is fetched.
///
/// The download is a parameter, so no test fetches or runs a real
/// installer.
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
    }

    /// Fetches `address` into the folder given and returns the local file.
    typealias Fetch = @Sendable (_ address: URL, _ folder: URL) async throws -> URL

    private let log = Log(component: "helper")
    let settings: HelperSettings
    let timings: HelperTimings
    /// Nil: the real download over HTTPS.
    let fetch: Fetch?

    init(settings: HelperSettings, timings: HelperTimings, fetch: Fetch? = nil) {
        self.settings = settings
        self.timings = timings
        self.fetch = fetch
    }

    func install(_ entry: ProviderEntry, from installer: Installer) async throws {
        guard installer.permits(installer.url) else { throw Failure.refusedAddress }
        let files = FileManager.default
        let downloads = settings.supportFolder.appendingPathComponent(
            "downloads/\(UUID().uuidString.lowercased())", isDirectory: true)
        try files.createDirectory(at: downloads, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: downloads) }

        log.info("Downloading installer for \(entry.id)")
        let file: URL
        do {
            if let fetch {
                file = try await fetch(installer.url, downloads)
            } else {
                file = try await HTTPSDownload(installer: installer).fetch(installer.url, into: downloads)
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.unreachable
        }

        log.info("Running installer for \(entry.id)")
        switch installer.kind {
        case .script(let shell):
            try await run(scriptRequest(shell: shell, script: file))
        case .archive(let program):
            try await unpack(file, program: program, entry: entry)
        }
    }

    /// The installer script's run: its shell, an allow-listed environment
    /// (no Leverage token), standard input closed, and the install limit.
    func scriptRequest(shell: String, script: URL) -> SubprocessRequest {
        SubprocessRequest(
            executable: shell, arguments: [script.path],
            environment: Subprocess.environment(
                allowing: [EnvironmentKeys.home, EnvironmentKeys.tmpdir, EnvironmentKeys.lang, EnvironmentKeys.user],
                from: settings.environment,
                setting: [EnvironmentKeys.path: "/usr/bin:/bin:/usr/sbin:/sbin"]),
            timeLimit: timings.installLimit, gracePeriod: .seconds(5), maximumOutputBytes: 1 << 20)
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
        do {
            try await install(entry, from: installer)
        } catch let failure as Failure {
            log.warning("Installer for \(entry.id) failed: \(failure)")
            switch failure {
            case .refusedAddress: return failed(.rejected)
            case .unreachable: return failed(.unreachable)
            case .failed: return failed(nil)
            case .timedOut: return failed(.timedOut)
            }
        } catch {
            log.warning("Could not prepare or unpack installer files for \(entry.id)")
            return failed(nil)
        }
        log.info("Finding the executable for \(entry.id)")
        guard let path = locator.find(entry) else {
            log.warning("Installer finished but \(entry.id)'s executable was not found")
            return failed(.notInstalled)
        }
        log.info("Checking the installed version for \(entry.id)")
        guard let tool = await locator.locate(entry, at: path) else {
            log.warning("Installed tool for \(entry.id) failed its version check")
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
    static let downloadTimeout: TimeInterval = 120
    static let boundedSession: URLSession = {
        let configuration = HTTPTransport.uncachedConfiguration()
        configuration.timeoutIntervalForResource = downloadTimeout
        return URLSession(configuration: configuration)
    }()

    let installer: Installer
    let session: URLSession
    private let log = Log(component: "helper")

    init(installer: Installer, session: URLSession = Self.boundedSession) {
        self.installer = installer
        self.session = session
    }

    static func accepts(finalURL: URL, for installer: Installer) -> Bool {
        installer.permits(finalURL)
    }

    func fetch(_ address: URL, into folder: URL) async throws -> URL {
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
            log.warning("Installer download network error \(error.code.rawValue)")
            throw ToolInstaller.Failure.unreachable
        }
        if redirects.refused { throw ToolInstaller.Failure.refusedAddress }
        try validate(response)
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
        guard Self.accepts(finalURL: url, for: installer) else { throw ToolInstaller.Failure.refusedAddress }
        guard http.statusCode == 200 else {
            log.warning("Installer download answered HTTP \(http.statusCode)")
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
