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
@Suite("Usage refresh reads only", .serialized, .timeLimit(.minutes(Patience.minutes(2))))
struct UsageRefreshReadsOnlyTests {
    /// Words of a request that would use up a reset, nudge a limit, or sign in or out.
    private static let spending = [
        "consume", "logout", "login", "signin", "sign-in", "signout", "sign-out", "nudge", "chat", "completion",
        "message", "response", "generate", "token", "auth", "revoke",
    ]

    private static let version = "codex-cli 0.169.0"

    // MARK: which readers there are

    @Test("every login provider has a registered reader, and every token provider has an API reader")
    func registry() {
        var registered: [Provider] = []
        for provider in Provider.allCases where provider.kind == .login {
            let reader = UsageReaders.reader(for: provider)
            #expect(reader != nil, "\(provider.rawValue)")
            if reader != nil { registered.append(provider) }
        }
        #expect(registered == [.claude, .codex, .gemini, .grok])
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
            .init(tool: "codex", account: folder, reply: "codex/usage-resets-with-expiry.json"),
        ]))
        let readings = UsageReadTests.recordReadings(rig)
        let before = try Self.snapshot(of: folder)
        try #require(!before.isEmpty, "the sign-in is a file in the account's folder")

        var timings = fastTimings
        timings.readLimit = Patience.scaled(.seconds(45))
        var read = UsageRead(
            api: rig.api, settings: rig.settings, timings: timings,
            // A login read sends no provider request; a stand-in answers one anyway (FR-074).
            http: try ProviderHTTP(executableURL: URL(fileURLWithPath: "/test/LeverageHelper"), environment: [:],
                                   standIn: RecordingProtocol.standIn),
            vault: MemoryTokenVault(), log: quietLog, testedVersions: { $0 == .codex ? ["0.169.0"] : [] })
        // The read happens on 15 January 2026: after both credits were granted and before either expires.
        let frozen = Date(timeIntervalSince1970: 1_768_435_200)
        read.now = { frozen }
        let result = await read.run(loginRequest(credential, provider: .codex))

        #expect(result.outcome == .finished)
        #expect(readings.value.first?.state == .ok, "the read reached the reply")
        // The account has two resets to spend, both unexpired at the read's clock; the refresh reports
        // them and spends neither: the counts of the unexpired entries still add up to two.
        let reading = try #require(readings.value.first)
        #expect(reading.observedAt == frozen)
        let unexpired = (reading.resets ?? []).filter { $0.expiresAt.map { $0 > frozen } ?? true }
        #expect(unexpired.reduce(0) { $0 + $1.count } == 2, "\(String(describing: reading.resets))")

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

    @Test("a Claude refresh runs only version, status and stream-json get_usage, and keeps sign-in intact")
    func claudeRefresh() async throws {
        let rig = try HelperRig()
        let credential = UUID()
        let folder = try rig.folders.createFresh(for: credential)
        try rig.tools.signIn("claude", accountFolder: folder)
        try rig.tools.write(scenario: .init(usage: [
            .init(tool: "claude", version: "2.1.340 (Claude Code)"),
            .init(tool: "claude", account: folder, reply: "claude/usage-extra-and-resets.json"),
        ]))
        let readings = UsageReadTests.recordReadings(rig)
        let before = try Self.snapshot(of: folder)

        var timings = fastTimings
        timings.readLimit = Patience.scaled(.seconds(45))
        var read = UsageRead(
            api: rig.api, settings: rig.settings, timings: timings,
            http: try ProviderHTTP(executableURL: URL(fileURLWithPath: "/test/LeverageHelper"), environment: [:],
                                   standIn: RecordingProtocol.standIn),
            vault: MemoryTokenVault(), log: quietLog, testedVersions: { $0 == .claude ? ["2.1.340"] : [] })
        let frozen = Date(timeIntervalSince1970: 1_768_435_200)
        read.now = { frozen }
        let result = await read.run(loginRequest(credential, provider: .claude))

        #expect(result.outcome == .finished)
        let reading = try #require(readings.value.first)
        #expect(reading.state == .ok)
        #expect(!reading.figures.isEmpty)
        #expect((reading.resets ?? []).reduce(0) { $0 + $1.count } == 2)

        let entry = try #require(ProviderCatalog.entry(for: "claude"))
        let usageArgs = try #require(ProviderCatalog.loginUsage(for: .claudeCode).arguments.value)
        let allowed: [[String]] = [entry.version.value, try #require(entry.status.value.arguments), usageArgs]
        let calls = try rig.tools.calls()
        #expect(calls.map(\.argv) == allowed)
        #expect(calls.allSatisfy { $0.tool == "claude" })

        let requests = try Self.jsonlMessages(rig, name: "claude-usage.jsonl")
        #expect(requests.count == 1)
        #expect(requests.first?["type"]?.stringValue == "control_request")
        #expect(requests.first?["request"]?["subtype"]?.stringValue == "get_usage")
        let subtype = requests.first?["request"]?["subtype"]?.stringValue ?? ""
        #expect(!Self.spending.contains { subtype.lowercased().contains($0) })

        #expect(try Self.snapshot(of: folder) == before)
        #expect(rig.tools.isSignedIn("claude", accountFolder: folder))
    }

    @Test("a Gemini refresh runs only version and agy usage --json, and keeps sign-in intact")
    func geminiRefresh() async throws {
        let rig = try HelperRig()
        let credential = UUID()
        let folder = try rig.folders.createFresh(for: credential)
        try rig.tools.signIn("agy", accountFolder: folder)
        try rig.tools.write(scenario: .init(usage: [
            .init(tool: "agy", version: "1.5.27"),
            .init(tool: "agy", account: folder, reply: "gemini/usage-ok.json"),
        ]))
        let readings = UsageReadTests.recordReadings(rig)
        let before = try Self.snapshot(of: folder)

        var timings = fastTimings
        timings.readLimit = Patience.scaled(.seconds(45))
        let read = UsageRead(
            api: rig.api, settings: rig.settings, timings: timings,
            http: try ProviderHTTP(executableURL: URL(fileURLWithPath: "/test/LeverageHelper"), environment: [:],
                                   standIn: RecordingProtocol.standIn),
            vault: MemoryTokenVault(), log: quietLog, testedVersions: { $0 == .gemini ? ["1.5.27"] : [] })
        let result = await read.run(loginRequest(credential, provider: .gemini))

        #expect(result.outcome == .finished)
        let reading = try #require(readings.value.first)
        #expect(reading.state == .ok)
        #expect(!reading.figures.isEmpty)

        let entry = try #require(ProviderCatalog.entry(for: "gemini"))
        let usageArgs = try #require(ProviderCatalog.loginUsage(for: .agy).arguments.value)
        let calls = try rig.tools.calls()
        #expect(calls.map(\.argv) == [entry.version.value, usageArgs])
        #expect(calls.allSatisfy { $0.tool == "agy" })
        for arg in usageArgs {
            #expect(!Self.spending.contains { arg.lowercased().contains($0) })
        }

        #expect(try Self.snapshot(of: folder) == before)
        #expect(rig.tools.isSignedIn("agy", accountFolder: folder))
    }

    @Test("a Grok refresh runs only version, status and read-only agent stdio billing, and keeps sign-in intact")
    func grokRefresh() async throws {
        let rig = try HelperRig()
        let credential = UUID()
        let folder = try rig.folders.createFresh(for: credential)
        try rig.tools.signIn("grok", accountFolder: folder)
        try rig.tools.write(scenario: .init(usage: [
            .init(tool: "grok", version: "grok 1.0.106"),
            .init(tool: "grok", account: folder, reply: "grok/usage-credit-and-spend.json"),
        ]))
        let readings = UsageReadTests.recordReadings(rig)
        let before = try Self.snapshot(of: folder)

        var timings = fastTimings
        timings.readLimit = Patience.scaled(.seconds(45))
        let read = UsageRead(
            api: rig.api, settings: rig.settings, timings: timings,
            http: try ProviderHTTP(executableURL: URL(fileURLWithPath: "/test/LeverageHelper"), environment: [:],
                                   standIn: RecordingProtocol.standIn),
            vault: MemoryTokenVault(), log: quietLog, testedVersions: { $0 == .grok ? ["1.0.106"] : [] })
        let result = await read.run(loginRequest(credential, provider: .grok))

        #expect(result.outcome == .finished)
        let reading = try #require(readings.value.first)
        #expect(reading.state == .ok)
        #expect(!reading.figures.isEmpty)

        let entry = try #require(ProviderCatalog.entry(for: "grok"))
        let usageArgs = try #require(ProviderCatalog.loginUsage(for: .grok).arguments.value)
        let calls = try rig.tools.calls()
        #expect(calls.map(\.argv) == [entry.version.value, try #require(entry.status.value.arguments), usageArgs])
        #expect(calls.allSatisfy { $0.tool == "grok" })

        let methods = try Self.jsonlMessages(rig, name: "grok-agent-stdio.jsonl").compactMap { $0["method"]?.stringValue }
        #expect(methods == [GrokAgentStdio.Method.initialize.rawValue, GrokAgentStdio.Method.billing.rawValue])
        for method in methods {
            #expect(!Self.spending.contains { method.lowercased().contains($0) })
        }

        #expect(try Self.snapshot(of: folder) == before)
        #expect(rig.tools.isSignedIn("grok", accountFolder: folder))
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
        let reply = try Self.reply(of: provider)
        RecordingProtocol.reset(marker, answering: reply)
        let transport = try ProviderHTTP(
            executableURL: URL(fileURLWithPath: "/test/LeverageHelper"), environment: [:],
            standIn: RecordingProtocol.standIn)
        let read = UsageRead(
            api: rig.api, settings: rig.settings, timings: fastTimings, http: transport, vault: vault, log: quietLog)

        let result = await read.run(helperRequest(
            .readUsage, credential: credential, params: .init(provider: provider, credentialKind: .apiToken)))

        // The refresh worked: a failed read would hide a request made only after a good one.
        #expect(result.outcome == .finished, "\(provider.rawValue)")
        #expect(readings.value.count == 1, "\(provider.rawValue)")
        #expect(readings.value.first?.state == .ok, "\(provider.rawValue)")
        #expect(RecordingProtocol.unrecognized().isEmpty, "unexpected requests: \(RecordingProtocol.unrecognized())")
        // The allow-list: the descriptor's own read, at its own URL.
        #expect(RecordingProtocol.total() == 1, "\(provider.rawValue) made \(RecordingProtocol.total()) requests")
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
        let auth = api.authentication.value
        #expect(
            request.headers[auth.header.lowercased()] == (auth.scheme.map { "\($0) \(marker)" } ?? marker),
            "\(provider.rawValue)")
        for (name, value) in api.requestHeaders.value {
            #expect(request.headers[name.lowercased()] == value, "\(provider.rawValue)")
        }
        // Never a path that completes, answers or signs in.
        let path = URLComponents(string: request.url)?.path.lowercased() ?? ""
        let chat = (api.chatBaseURL?.value.path ?? "") + "/chat/completions"
        #expect(path != chat.lowercased(), "\(provider.rawValue): the refresh is a chat request")
        #expect(!Self.spending.contains { path.contains($0) }, "\(provider.rawValue): \(path)")
        // The sign-in: the token is still stored, unchanged.
        #expect(try vault.read(credentialID: credential)?.value == marker)
    }

    // MARK: helpers

    /// The provider's recorded `usage-ok` reply: status, the headers it names, and the body.
    private static func reply(of provider: Provider) throws -> RecordingProtocol.Answer {
        let file = StandIns.replies.appendingPathComponent("\(provider.rawValue)/usage-ok.json")
        let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        return RecordingProtocol.Answer(
            status: try #require(object["status"] as? Int),
            headers: (object["headers"] as? [String: String]) ?? [:],
            body: try JSONSerialization.data(withJSONObject: try #require(object["body"])))
    }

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
        try jsonlMessages(rig, name: "app-server.jsonl").compactMap { $0["method"]?.stringValue }
    }

    private static func jsonlMessages(_ rig: HelperRig, name: String) throws -> [JSONValue] {
        let file = rig.tools.state.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map {
            try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))
        }
    }

    /// Records every request under the made-up token it carries and answers the reply the test set.
    /// A request that carries no known token is kept apart, so the test can fail on it.
    private enum RecordingProtocol {
        struct Answer: Sendable {
            let status: Int
            let headers: [String: String]
            let body: Data
        }

        struct Seen: Sendable, CustomStringConvertible {
            let method: String
            let url: String
            let hasBody: Bool
            let headers: [String: String]
            var description: String { "\(method) \(url)" }
        }

        private static let lock = NSLock()
        nonisolated(unsafe) private static var seen: [String: [Seen]] = [:]
        nonisolated(unsafe) private static var answers: [String: Answer] = [:]
        nonisolated(unsafe) private static var stray: [Seen] = []

        /// Makes `marker` the only token that is answered. A request that carries an earlier case's token
        /// is as unrecognized as one that carries none.
        static func reset(_ marker: String, answering answer: Answer) {
            lock.withLock {
                seen = [marker: []]
                answers = [marker: answer]
                stray = []
            }
        }

        static func requests(_ marker: String) -> [Seen] { lock.withLock { seen[marker] ?? [] } }
        static func unrecognized() -> [Seen] { lock.withLock { stray } }
        /// Every request intercepted since the last reset, whatever it carried.
        static func total() -> Int { lock.withLock { seen.values.reduce(stray.count) { $0 + $1.count } } }

        static let standIn = ProviderHTTP.StandIn { request in
            let headers = Dictionary(
                uniqueKeysWithValues: (request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) })
            let marker = headers.values.lazy.compactMap { value in
                value.range(of: #"LVRG-TOKEN-[0-9a-f]{12}"#, options: .regularExpression).map { String(value[$0]) }
            }.first
            let entry = Seen(
                method: request.httpMethod ?? "", url: request.url?.absoluteString ?? "",
                hasBody: request.httpBody != nil || request.httpBodyStream != nil, headers: headers)
            let answer: Answer? = lock.withLock {
                guard let marker, let answer = answers[marker] else {
                    stray.append(entry)
                    return nil
                }
                seen[marker, default: []].append(entry)
                return answer
            }
            guard let answer else { return .failure(URLError(.cannotConnectToHost)) }
            return .response(
                status: answer.status,
                headers: ["Content-Type": "application/json"].merging(answer.headers) { _, new in new },
                chunks: [answer.body], finishes: true)
        }
    }
}
