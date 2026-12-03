import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// "Refreshing usage spends no reset and changes no sign-in" (PRD, Credentials
/// acceptance). A refresh is one `UsageRead`. These tests run it for every
/// registered reader and check, from what the stand-ins recorded, that it
/// asked only for readings: the login reader's tool commands and app-server
/// requests, and each token reader's one HTTP request. Each is compared with
/// an allow-list taken from the provider's descriptor, not with a list of
/// forbidden words, so a new kind of request fails until it is listed here.
@Suite("Usage refresh reads only", .timeLimit(.minutes(Patience.minutes(2))))
struct UsageRefreshReadsOnlyTests {
    /// Words of a request that would use up a reset, nudge a limit, or sign in or out.
    private static let spending = [
        "consume", "logout", "login", "signin", "sign-in", "signout", "sign-out", "nudge", "chat", "completion",
        "message", "response", "generate", "token", "auth", "revoke",
    ]

    private static let version = "codex-cli 0.169.0"

    // MARK: which readers there are

    @Test("the registered login readers are Codex's alone, and every other login has none")
    func registry() {
        var registered: [Provider] = []
        for provider in Provider.allCases where provider.kind == .login {
            let harness = ProviderTables.generated.harness(for: provider)?.harness
            let reader = UsageReaders.reader(for: provider)
            #expect((reader != nil) == (harness == .codex), "\(provider.rawValue)")
            if reader != nil { registered.append(provider) }
        }
        #expect(registered == [.codex])
        // Token usage has no login reader: it is read over HTTP, one provider at a time.
        for provider in Provider.allCases where provider.kind == .apiToken {
            #expect(UsageReaders.reader(for: provider) == nil, "\(provider.rawValue)")
            #expect(provider.descriptor.api?.reader != nil, "\(provider.rawValue)")
        }
    }

    // MARK: the Codex login reader

    @Test("a Codex refresh runs only the version, status and app-server reads, and leaves the sign-in as it was")
    func codexRefresh() async throws {
        let rig = try HelperRig()
        let credential = UUID()
        let folder = try rig.folders.createFresh(for: credential)
        try rig.tools.signIn("codex", accountFolder: folder)
        try rig.tools.write(scenario: .init(usage: [
            .init(tool: "codex", version: Self.version),
            .init(tool: "codex", account: folder, reply: "codex/usage-both-windows.json"),
        ]))
        let readings = UsageReadTests.recordReadings(rig)
        let before = try Self.snapshot(of: folder)
        try #require(!before.isEmpty, "the sign-in is a file in the account's folder")

        var timings = fastTimings
        timings.readLimit = Patience.scaled(.seconds(45))
        let read = UsageRead(
            api: rig.api, settings: rig.settings, timings: timings, http: ProviderHTTP(), vault: MemoryTokenVault(),
            log: quietLog, testedVersions: { $0 == .codex ? ["0.169.0"] : [] })
        let result = await read.run(loginRequest(credential, provider: .codex))

        #expect(result.outcome == .finished)
        #expect(readings.value.first?.state == .ok, "the read reached the reply")

        // The tool: the descriptor's version and status commands, then the one read channel.
        let entry = try #require(ProviderCatalog.entry(for: "codex"))
        let allowed: [[String]] = [entry.version.value, try #require(entry.status.value.arguments), ["app-server"]]
        let argv = try rig.tools.calls().map(\.argv)
        #expect(argv == allowed, "tool commands: \(argv)")
        #expect(try rig.tools.calls().allSatisfy { $0.tool == "codex" })

        // The channel: the handshake and the two reads, nothing that acts.
        let methods = try Self.appServerMethods(rig)
        let readMethods = Set(CodexAppServer.Method.allCases.map(\.rawValue)).union(["initialized"])
        #expect(methods == ["initialize", "initialized", "account/rateLimits/read", "account/usage/read"], "\(methods)")
        #expect(Set(methods).isSubset(of: readMethods))
        for method in methods {
            #expect(!Self.spending.contains { method.lowercased().contains($0) }, "\(method)")
        }

        // The sign-in: every file of the account's folder is as it was, and the tool still says signed in.
        #expect(try Self.snapshot(of: folder) == before)
        #expect(rig.tools.isSignedIn("codex", accountFolder: folder))
    }

    // MARK: the token readers

    @Test("a token refresh sends one read of the provider's catalogue URL and no body, and keeps the token",
          arguments: Provider.allCases.filter { $0.kind == .apiToken })
    func tokenRefresh(provider: Provider) async throws {
        let api = try #require(provider.descriptor.api, "\(provider.rawValue)")
        let rig = try HelperRig()
        let readings = UsageReadTests.recordReadings(rig)
        let marker = "LVRG-TOKEN-" + String(format: "%012x", UInt64.random(in: 0..<(1 << 48)))
        let vault = MemoryTokenVault()
        let credential = UUID()
        try vault.store(ProviderToken(provider: provider, value: marker), credentialID: credential)
        RecordingProtocol.reset(marker)
        let transport = try ProviderHTTP(
            executableURL: URL(fileURLWithPath: "/test/LeverageHelper"), environment: [:],
            protocolClasses: [RecordingProtocol.self])
        let read = UsageRead(
            api: rig.api, settings: rig.settings, timings: fastTimings, http: transport, vault: vault, log: quietLog)

        let result = await read.run(helperRequest(
            .readUsage, credential: credential, params: .init(provider: provider, credentialKind: .apiToken)))

        #expect(result.outcome == .finished || result.outcome == .failed)
        #expect(readings.value.count == 1, "\(provider.rawValue)")
        // The allow-list: the descriptor's own read, at its own URL.
        let sent = RecordingProtocol.requests(marker)
        try #require(sent.count == 1, "\(provider.rawValue) sent \(sent.count) requests")
        let request = sent[0]
        #expect(api.validityMethod.value == "GET", "\(provider.rawValue): the descriptor's read is not a GET")
        #expect(request.method == api.validityMethod.value, "\(provider.rawValue)")
        #expect(request.url == api.validityURL.absoluteString, "\(provider.rawValue)")
        #expect(request.url.hasPrefix("https://"), "\(provider.rawValue)")
        #expect(request.hasBody == false, "\(provider.rawValue): the read carries a body")
        #expect(URLComponents(string: request.url)?.query == nil, "\(provider.rawValue)")
        #expect(request.headers["content-type"] == nil, "\(provider.rawValue)")
        // Never a path that completes, answers or signs in.
        let path = URLComponents(string: request.url)?.path.lowercased() ?? ""
        let chat = (api.chatBaseURL?.value.path ?? "") + "/chat/completions"
        #expect(path != chat.lowercased(), "\(provider.rawValue): the refresh is a chat request")
        #expect(!Self.spending.contains { path.contains($0) }, "\(provider.rawValue): \(path)")
        // The sign-in: the token is still stored, unchanged.
        #expect(try vault.read(credentialID: credential)?.value == marker)
    }

    // MARK: helpers

    /// Every file under `folder` with its bytes, by path relative to it.
    private static func snapshot(of folder: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey])
        let root = folder.resolvingSymlinksInPath().path
        while let url = enumerator?.nextObject() as? URL {
            guard (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else { continue }
            files[String(url.resolvingSymlinksInPath().path.dropFirst(root.count))] = try Data(contentsOf: url)
        }
        return files
    }

    private static func appServerMethods(_ rig: HelperRig) throws -> [String] {
        let file = rig.tools.state.appendingPathComponent("app-server.jsonl")
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").compactMap {
            try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))["method"]?.stringValue
        }
    }

    /// Records every request, under the made-up token it carries, and answers an empty reading.
    /// Each test uses a token of its own, so tests that run at once never see each other's requests.
    private final class RecordingProtocol: URLProtocol, @unchecked Sendable {
        struct Seen: Sendable {
            let method: String
            let url: String
            let hasBody: Bool
            let headers: [String: String]
        }

        private static let lock = NSLock()
        nonisolated(unsafe) private static var seen: [String: [Seen]] = [:]

        static func reset(_ marker: String) { lock.withLock { seen[marker] = [] } }
        static func requests(_ marker: String) -> [Seen] { lock.withLock { seen[marker] ?? [] } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let headers = Dictionary(
                uniqueKeysWithValues: (request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) })
            let marker = headers.values.lazy.compactMap { value in
                value.range(of: #"LVRG-TOKEN-[0-9a-f]{12}"#, options: .regularExpression).map { String(value[$0]) }
            }.first
            if let marker {
                Self.lock.withLock {
                    Self.seen[marker, default: []].append(Seen(
                        method: request.httpMethod ?? "", url: request.url?.absoluteString ?? "",
                        hasBody: request.httpBody != nil || request.httpBodyStream != nil, headers: headers))
                }
            }
            guard let url = request.url, let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])
            else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }
}
