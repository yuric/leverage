import Foundation
import LeverageKit
import LeverageTestSupport
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@testable import LeverageHelper

/// Installing a provider's tool with no terminal (L603, L715, PV-5). No test
/// runs a real installer or downloads anything: the download is a parameter,
/// and the tests hand over the stand-in installer and the stand-in archive.
@Suite("Tool installer", .timeLimit(.minutes(Patience.minutes(1))))
struct ToolInstallerTests {
    private let claude = ProviderCatalog.entry(for: "claude")!

    /// A download that records the address it was asked for and hands over
    /// a local file instead.
    final class Downloads: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [URL] = []
        let file: URL
        init(file: URL) { self.file = file }
        var addresses: [URL] { lock.withLock { asked } }
        var fetch: ToolInstaller.Fetch {
            { [self] address, _ in
                lock.withLock { asked.append(address) }
                return file
            }
        }
    }

    @Test("a script installer is fetched from its catalog address and run with its shell")
    func installsFromScript() async throws {
        let rig = try HelperRig()
        let downloads = Downloads(file: rig.tools.installer)
        let installer = ToolInstaller(settings: rig.settings, timings: fastTimings, fetch: downloads.fetch)

        try await installer.install(claude, from: claude.installer.value!)

        #expect(downloads.addresses == [URL(string: "https://claude.ai/install.sh")!])
        let installed = rig.home.appendingPathComponent(".local/bin/claude")
        #expect(FileManager.default.isExecutableFile(atPath: installed.path))
        let log = try String(contentsOf: rig.tools.state.appendingPathComponent("installer.log"), encoding: .utf8)
        #expect(log.contains("installed claude"))
    }

    @Test("an archive is unpacked into the support folder, where the tool is then found")
    func installsFromArchive() async throws {
        let rig = try HelperRig()
        let downloads = Downloads(file: rig.tools.archive)
        let archive = Installer(
            kind: .archive(program: "standin-tool"),
            url: URL(string: "https://downloads.example.test/standin-tool.tar.gz")!,
            allowedHosts: ["downloads.example.test"])
        let installer = ToolInstaller(settings: rig.settings, timings: fastTimings, fetch: downloads.fetch)

        try await installer.install(claude, from: archive)

        let tool = rig.support.appendingPathComponent("tools/claude/claude")
        #expect(FileManager.default.isExecutableFile(atPath: tool.path))
        var settings = rig.settings
        settings.toolDir = nil
        settings.environment["PATH"] = "/usr/bin:/bin"
        settings.environment["HOME"] = rig.home.path
        let locator = ToolLocator(settings: settings, timings: fastTimings)
        #expect(locator.searchFolders(for: claude).first == rig.support.appendingPathComponent("tools/claude").path)
        let found = await locator.locate(claude)
        #expect(found?.path == tool.path)
        #expect(found?.version == "standin-tool 0.0.1 (from an archive)")
    }

    @Test(
        "an address that is not HTTPS on a host the catalog lists is refused, and nothing is fetched",
        arguments: [
            "http://claude.ai/install.sh", "https://claude.ai.example.test/install.sh",
            "https://user@claude.ai/install.sh", "https://claude.ai:8443/install.sh", "file:///tmp/install.sh",
        ])
    func refusesAddress(address: String) async throws {
        let rig = try HelperRig()
        let downloads = Downloads(file: rig.tools.installer)
        let installer = ToolInstaller(settings: rig.settings, timings: fastTimings, fetch: downloads.fetch)
        let wrong = Installer(
            kind: .script(shell: "/bin/bash"), url: URL(string: address)!, allowedHosts: ["claude.ai"])

        await #expect(throws: ToolInstaller.Failure.refusedAddress) {
            try await installer.install(claude, from: wrong)
        }
        #expect(downloads.addresses.isEmpty)
    }

    @Test("the installer script gets an allow-listed environment: no Leverage token")
    func scriptEnvironment() throws {
        let rig = try HelperRig()
        let installer = ToolInstaller(settings: rig.settings, timings: fastTimings)

        let request = installer.scriptRequest(shell: "/bin/bash", script: rig.tools.installer)

        #expect(request.executable == "/bin/bash")
        #expect(request.arguments == [rig.tools.installer.path])
        #expect(Set(request.environment.keys).isSubset(of: ["PATH", "HOME", "TMPDIR", "LANG", "USER"]))
        #expect(request.environment["HOME"] == rig.home.path)
        #expect(!request.environment.values.contains { $0.contains("lv") && $0.contains("_madeUp") })
        #expect(request.timeLimit == fastTimings.installLimit)
    }

    @Test("a failing installer script is a failed install")
    func failingScript() async throws {
        let rig = try HelperRig()
        let script = rig.folder.path("failing-installer.sh")
        try Data("#!/bin/bash\nexit 7\n".utf8).write(to: script)
        let installer = ToolInstaller(
            settings: rig.settings, timings: fastTimings, fetch: Downloads(file: script).fetch)

        await #expect(throws: ToolInstaller.Failure.failed) {
            try await installer.install(claude, from: claude.installer.value!)
        }
    }

    @Test("the download refuses an answer that is not 200 and one that ends on another host")
    func downloadChecksTheAnswer() async throws {
        let rig = try HelperRig()
        let into = try rig.folder.folder("downloads")
        let allowed = Installer(
            kind: .script(shell: "/bin/bash"), url: URL(string: "https://dl.example.test/install.sh")!,
            allowedHosts: ["dl.example.test"])

        let ok = HTTPSDownload(installer: allowed, session: StubURLProtocol.session(
            host: "dl.example.test", answer: .init(status: 200, body: Data("echo hi\n".utf8))))
        let file = try await ok.fetch(allowed.url, into: into)
        #expect(try String(contentsOf: file, encoding: .utf8) == "echo hi\n")

        let missing = HTTPSDownload(installer: allowed, session: StubURLProtocol.session(
            host: "dl.example.test", answer: .init(status: 404, body: Data())))
        await #expect(throws: ToolInstaller.Failure.unreachable) {
            _ = try await missing.fetch(allowed.url, into: into)
        }

        let unavailable = HTTPSDownload(installer: allowed, session: StubURLProtocol.session(
            host: "dl.example.test", answer: .init(status: 503, body: Data())))
        await #expect(throws: ToolInstaller.Failure.unreachable) {
            _ = try await unavailable.fetch(allowed.url, into: into)
        }

        #expect(!HTTPSDownload.accepts(
            finalURL: URL(string: "https://elsewhere.example.test/install.sh")!, for: allowed))
        #expect(HTTPSDownload.accepts(finalURL: allowed.url, for: allowed))
    }

    @Test("the URLSession install delegate declines a 302 to an unlisted host before fetching it")
    func refusesRedirectDuringFetch() throws {
        let source = URL(string: "https://first-download.example.test/install.sh")!
        let destination = URL(string: "https://blocked-download.example.test/install.sh")!
        let installer = Installer(kind: .script(shell: "/bin/sh"), url: source, allowedHosts: ["first-download.example.test"])
        let response = try #require(HTTPURLResponse(url: source, statusCode: 302,
            httpVersion: "HTTP/1.1", headerFields: ["Location": destination.absoluteString]))
        let delegate = InstallerRedirects(installer: installer)
        let session = HTTPTransport.uncachedSession
        let task = session.dataTask(with: source)
        defer { task.cancel() } // Never started.
        let decisions = Locked([URLRequest?]())
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: response,
            newRequest: URLRequest(url: destination)) { proposed in decisions.update { $0.append(proposed) } }
        #expect(decisions.value.count == 1)
        #expect(decisions.value.first! == nil)
        #expect(delegate.refused)
    }

    #if canImport(Darwin)
    @Test("fetch writes an approved redirect and refuses another before sending it", arguments: [true, false])
    func fetchRedirect(allowed: Bool) async throws {
        let label = allowed ? "approved" : "refused"
        let source = URL(string: "https://\(label)-source.example.test/install.sh")!
        let cdn = URL(string: "https://\(label)-cdn.example.test/script")!
        let installer = Installer(kind: .script(shell: "/bin/sh"), url: source,
            allowedHosts: allowed ? [source.host!, cdn.host!] : [source.host!])
        let bytes = Data("echo redirected\n".utf8)
        _ = StubURLProtocol.session(host: cdn.host!, answer: .init(status: 200, body: bytes))
        let session = StubURLProtocol.session(host: source.host!, answer: .init(
            status: 302, body: Data(), headers: ["Location": cdn.absoluteString]))
        let download = HTTPSDownload(installer: installer, session: session)
        let rig = try HelperRig()
        let into = try rig.folder.folder("downloads")
        defer { withExtendedLifetime(rig) {} }
        if allowed {
            let file = try await download.fetch(source, into: into)
            #expect(try Data(contentsOf: file) == bytes)
            #expect(StubURLProtocol.requests(host: cdn.host!).map(\.url) == [cdn])
        } else {
            await #expect(throws: ToolInstaller.Failure.refusedAddress) { _ = try await download.fetch(source, into: into) }
            #expect(StubURLProtocol.requests(host: cdn.host!).isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: into.path).isEmpty)
        }
    }
    #endif

    @Test("installer request results distinguish download address refusal and a network failure", arguments: [
        (ToolInstaller.Failure.refusedAddress, HelperCheckFailure.rejected), (.unreachable, .unreachable),
    ])
    func installDownloadFailures(failure: ToolInstaller.Failure, expected: HelperCheckFailure) async throws {
        let rig = try HelperRig(emptyToolDir: true)
        let installer = ToolInstaller(settings: rig.settings, timings: fastTimings, fetch: { _, _ in throw failure })
        let result = await installer.handle(helperRequest(.installTool, params: .init(provider: .claude)))
        #expect(result.outcome == .failed)
        #expect(result.checks == [.init(check: .toolInstalled, passed: false, failure: expected)])
    }

    @Test("a transport failure from URLSession is an unreachable installer")
    func downloadNetworkError() async throws {
        let rig = try HelperRig()
        let installer = Installer(kind: .script(shell: "/bin/sh"),
            url: URL(string: "https://offline-download.example.test/install.sh")!, allowedHosts: ["offline-download.example.test"])
        let session = StubURLProtocol.session(host: "offline-download.example.test", answer: .failure(.notConnectedToInternet))
        let download = HTTPSDownload(installer: installer, session: session)
        await #expect(throws: ToolInstaller.Failure.unreachable) {
            _ = try await download.fetch(installer.url, into: rig.folder.folder("downloads"))
        }
    }

    @Test("an installer exceeding its execution limit reports timed out")
    func installExecutionLimit() async throws {
        let rig = try HelperRig(emptyToolDir: true)
        let script = rig.folder.path("slow-installer.sh")
        try Data("exec /bin/sleep 120\n".utf8).write(to: script)
        var timings = fastTimings
        timings.installLimit = .milliseconds(25)
        let installer = ToolInstaller(settings: rig.settings, timings: timings, fetch: Downloads(file: script).fetch)
        let result = await installer.handle(helperRequest(.installTool, params: .init(provider: .claude)))
        #expect(result.checks == [.init(check: .toolInstalled, passed: false, failure: .timedOut)])
    }

    @Test("an unapproved final URL is rejected even if its server answers 200")
    func rejectsFinalAddress() throws {
        let installer = try #require(claude.installer.value)
        let download = HTTPSDownload(installer: installer)
        let response = try #require(HTTPURLResponse(
            url: URL(string: "https://unlisted.example.test/install.sh")!,
            statusCode: 200, httpVersion: nil, headerFields: nil))
        #expect(throws: ToolInstaller.Failure.refusedAddress) { try download.validate(response) }
    }

    @Test("a vendor installer may redirect only to its own approved download hosts", arguments: [
        ("claude", "https://downloads.claude.ai/claude-code-releases/bootstrap.sh", true),
        ("codex", "https://releases.openai.com/codex/install.sh", true),
        ("claude", "https://releases.openai.com/codex/install.sh", false),
        ("codex", "https://downloads.claude.ai/claude-code-releases/bootstrap.sh", false),
        ("codex", "https://elsewhere.example.test/install.sh", false),
        ("codex", "http://releases.openai.com/codex/install.sh", false),
        ("codex", "https://releases.openai.com.example.test/codex/install.sh", false),
        ("claude", "http://downloads.claude.ai/install.sh", false),
        ("claude", "https://cdn.downloads.claude.ai/install.sh", false),
    ])
    func catalogRedirect(provider: String, destination: String, permitted: Bool) throws {
        let installer = try #require(ProviderCatalog.entry(for: provider)?.installer.value)
        let finalURL = try #require(URL(string: destination))
        #expect(HTTPSDownload.accepts(finalURL: finalURL, for: installer) == permitted)
    }

    @Test("a queued installer finds a manual installation completed before pickup")
    func manualInstallBeforePickup() async throws {
        let rig = try HelperRig()
        let downloads = Downloads(file: rig.tools.installer)
        let installer = ToolInstaller(settings: rig.settings, timings: fastTimings, fetch: downloads.fetch)
        let result = await installer.handle(helperRequest(.installTool, params: .init(provider: .claude)))
        #expect(result.outcome == .finished)
        #expect(result.toolVersion == "0.0.1 (Claude Code stand-in)")
        #expect(downloads.addresses.isEmpty)
    }

    @Test("an install_tool request installs the tool and reports it installed with its version")
    func installRequest() async throws {
        let rig = try HelperRig(emptyToolDir: true)
        // The stand-in installer installs into $HOME/.local/bin; look only there.
        let bin = rig.home.appendingPathComponent(".local/bin")
        rig.settings.toolDir = bin.path
        let installer = ToolInstaller(
            settings: rig.settings, timings: fastTimings, fetch: Downloads(file: rig.tools.installer).fetch)

        let result = await installer.handle(helperRequest(.installTool, params: .init(provider: .claude)))

        #expect(result.outcome == .finished)
        #expect(result.checks == [HelperCheckResult(check: .toolInstalled, passed: true)])
        #expect(result.toolVersion == "0.0.1 (Claude Code stand-in)")
    }

    @Test("install results distinguish script failure, missing executable and version failure")
    func installationStages() async throws {
        let rig = try HelperRig(emptyToolDir: true)
        let script = rig.folder.path("stage-installer.sh")
        let installer = ToolInstaller(
            settings: rig.settings, timings: fastTimings, fetch: Downloads(file: script).fetch)
        let request = helperRequest(.installTool, params: .init(provider: .claude))

        try Data("exit 11\n".utf8).write(to: script)
        let scriptFailure = await installer.handle(request)
        #expect(scriptFailure.checks == [.init(check: .toolInstalled, passed: false)])

        try Data("exit 0\n".utf8).write(to: script)
        let missingTool = await installer.handle(request)
        #expect(missingTool.checks == [.init(check: .toolInstalled, passed: false, failure: .notInstalled)])

        let executable = try #require(rig.settings.toolDir).appending("/claude")
        try Data("#!/bin/sh\nexit 12\n".utf8).write(to: URL(fileURLWithPath: executable))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable)
        let versionFailure = await installer.handle(request)
        #expect(versionFailure.checks == [.init(check: .toolInstalled, passed: false, failure: .noAnswer)])
    }

    @Test("an install_tool request for a provider with no installer fails as not installed")
    func installRequestWithoutInstaller() async throws {
        let rig = try HelperRig(emptyToolDir: true)
        let downloads = Downloads(file: rig.tools.installer)
        let installer = ToolInstaller(settings: rig.settings, timings: fastTimings, fetch: downloads.fetch)

        let result = await installer.handle(helperRequest(.installTool, params: .init(provider: .grok)))

        #expect(result.outcome == .failed)
        #expect(result.checks == [HelperCheckResult(check: .toolInstalled, passed: false, failure: .notInstalled)])
        #expect(downloads.addresses.isEmpty)
    }
}
