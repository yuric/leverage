import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@Suite("Token checks", .serialized, .timeLimit(.minutes(Patience.minutes(1))))
struct TokenChecksTests {
    private let token = "LVRG-TOKEN-000000000702"
    private let provider = Provider.grokApi
    private let host = "api.x.ai"

    @Test("token_works classifies provider responses and saves only a passing add", arguments: [
        (200, "{}", nil as HelperCheckFailure?, nil as String?),
        (200, "{\"api_key_blocked\":true}", .rejected, "api_key_blocked"),
        (200, "{\"api_key_disabled\":true}", .rejected, "api_key_disabled"),
        (200, "{\"team_blocked\":true}", .rejected, "team_blocked"),
        (401, "{}", .rejected, "HTTP 401"), (403, "{}", .rejected, "HTTP 403"), (503, "{}", .noAnswer, "HTTP 503"),
        (200, "invalid", .noAnswer, "invalid"), (302, "{}", .noAnswer, nil),
    ])
    func response(status: Int, body: String, failure: HelperCheckFailure?, detail: String?) async throws {
        try await exercise(answer: .init(status: status, json: body), failure: failure, detail: detail)
    }

    @Test("a failed connection and a timeout are distinct")
    func transportFailures() async throws {
        try await exercise(answer: .failure(.cannotConnectToHost), failure: .unreachable, detail: nil)
        try await exercise(answer: .failure(.timedOut), failure: .timedOut, detail: nil)
        try await exercise(answer: .failure(.badServerResponse), failure: .noAnswer, detail: nil)
    }

    private func exercise(answer: StubURLProtocol.Answer, failure: HelperCheckFailure?, detail: String?) async throws {
        let rig = try HelperRig()
        let credential = UUID()
        let pending = PendingTokens()
        let vault = MemoryTokenVault()
        let alreadyStored = Locked(false)
        let stub = StubURLProtocol.session(host: host) { _, _ in
            alreadyStored.value = (try? vault.read(credentialID: credential)) != nil
            return answer
        }
        defer { stub.invalidateAndCancel() }
        let transport = try ProviderHTTP(
            executableURL: URL(fileURLWithPath: "/test/LeverageHelper"), environment: [:],
            standIn: StubURLProtocol.providerStandIn)
        let request = helperRequest(.runAddChecks, credential: credential, params: .init(provider: provider, credentialKind: .apiToken))
        await pending.insert(ProviderToken(provider: provider, value: token), credentialID: credential)
        var check = CheckRun(request: request, api: rig.api, log: quietLog)
        let result = await TokenChecks(pending: pending, vault: vault, http: transport, timeout: Patience.scaled(.seconds(30)))
            .run(provider, credentialID: credential, adding: true, check: &check)

        #expect(result.outcome == (failure == nil ? .finished : .failed))
        #expect(result.checks == [HelperCheckResult(check: .tokenWorks, passed: failure == nil, failure: failure, detail: detail)])
        #expect(rig.progress(of: request.id).map(\.state) == [.waiting, .running, failure == nil ? .passed : .failed])
        #expect(rig.progress(of: request.id).last?.detail == detail)
        #expect(!alreadyStored.value)
        let saved = try vault.read(credentialID: credential)
        #expect(saved == nil ? failure != nil : failure == nil)
        #expect(StubURLProtocol.requests(host: host).count == 1)
        #expect(!rig.everythingSent().contains("LVRG-TOKEN-"))
    }

    @Test("cancelling a token check reports no provider failure")
    func cancelledCheck() async throws {
        let rig = try HelperRig()
        let id = UUID()
        let checks = TokenChecks(pending: PendingTokens(), vault: MemoryTokenVault(), http: try stubTransport(),
                                 timeout: fastTimings.readLimit)
        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let request = helperRequest(.verify, credential: id, params: .init(provider: provider, credentialKind: .apiToken))
            var check = CheckRun(request: request, api: rig.api, log: quietLog)
            return await checks.run(provider, credentialID: id, adding: false, check: &check)
        }.value
        #expect(result.outcome == .failed)
        #expect(result.checks.isEmpty)
    }

    @Test("a local store failure during Add, Verify or a reading has its own result")
    func vaultFailure() async throws {
        let rig = try HelperRig()
        let observations = UsageReadTests.recordReadings(rig)
        let stub = StubURLProtocol.session(host: host, answer: .init(status: 200, json: "{}"))
        defer { stub.invalidateAndCancel() }
        let runtime = HelperRuntime(api: rig.api, settings: rig.settings, timings: fastTimings, log: quietLog,
                                    vault: LockedTestVault(), http: try stubTransport())
        for kind in [HelperRequestKind.runAddChecks, .verify, .readUsage] {
            let id = UUID()
            if kind == .runAddChecks { try await paste(into: runtime, id: id, provider: provider) }
            let request = helperRequest(kind, credential: id, params: .init(provider: provider, credentialKind: .apiToken))
            let result = await runtime.handle(request)
            #expect(result?.checks.last?.failure?.rawValue == "token_store_unavailable")
            #expect(rig.progress(of: request.id).last?.failure?.rawValue == "token_store_unavailable")
        }
        #expect(StubURLProtocol.requests(host: host).count == 1)
        #expect(observations.value.map(\.state) == [.unavailable])
    }

    @Test("Add, Verify and usage require the provider chosen on this Mac")
    func selectedProvider() async throws {
        let rig = try HelperRig()
        let observations = UsageReadTests.recordReadings(rig)
        let chosen = Provider.claudeApi
        let chosenHost = "api.anthropic.com"
        let chosenStub = StubURLProtocol.session(host: chosenHost, answer: .init(status: 200, json: "{}"))
        let otherStub = StubURLProtocol.session(host: host, answer: .init(status: 200, json: "{}"))
        defer { chosenStub.invalidateAndCancel(); otherStub.invalidateAndCancel() }
        let runtime = HelperRuntime(api: rig.api, settings: rig.settings, timings: fastTimings, log: quietLog,
                                    http: try stubTransport())
        let id = UUID()
        func run(_ kind: HelperRequestKind, for provider: Provider) async -> HelperRequestResult? {
            await runtime.handle(helperRequest(kind, credential: id,
                                               params: .init(provider: provider, credentialKind: .apiToken)))
        }

        try await paste(into: runtime, id: id, provider: chosen)
        let add = await run(.runAddChecks, for: provider)
        #expect(add?.checks.last?.failure?.rawValue == "provider_mismatch")
        try await paste(into: runtime, id: id, provider: chosen)
        #expect(await run(.runAddChecks, for: chosen)?.outcome == .finished)
        for kind in [HelperRequestKind.verify, .readUsage] {
            #expect(await run(kind, for: provider)?.checks.last?.failure?.rawValue == "provider_mismatch")
        }
        let otherRequests = StubURLProtocol.requests(host: host).count
        #expect(otherRequests == 0)
        #expect(StubURLProtocol.requests(host: chosenHost).count == 1)
        #expect(observations.value.map(\.state) == [.unavailable])
    }

    // An Add saves the token before the server takes its result. When the
    // server never takes it, the row is deleted at the next helper start and
    // the id is never listed again, so the saved token must go too.

    private func tokenAdd(_ id: UUID) -> HelperRequest {
        helperRequest(.runAddChecks, credential: id, params: .init(provider: provider, credentialKind: .apiToken))
    }

    @Test("a token add whose result the server refuses leaves no saved token, and the id can be added again")
    func refusedAddIsRolledBack() async throws {
        let rig = try HelperRig()
        let stub = StubURLProtocol.session(host: host, answer: .init(status: 200, json: "{}"))
        defer { stub.invalidateAndCancel() }
        let vault = MemoryTokenVault()
        let runtime = HelperRuntime(api: rig.api, settings: rig.settings, timings: fastTimings, log: quietLog,
                                    vault: vault, http: try stubTransport())
        let id = UUID()
        let first = tokenAdd(id), second = tokenAdd(id)
        let queue = RequestLoopTests.Queue([.success(first)])
        let savedAtReport = Locked<[Bool]>([])
        let refuse = Locked(true)
        rig.api.script {
            $0.next = { _ in try await queue.next() }
            $0.reportRequestResult = { _, result, key in
                savedAtReport.update { $0.append(result.outcome == .finished && (try? vault.read(credentialID: id)) != nil) }
                if refuse.value { throw TransportError(code: .notFound, message: "made up") }
                return .completed(.object([:]), key: key.value, command: .reportRequestResult)
            }
        }
        try await paste(into: runtime, id: id, provider: provider)
        let loop = Task { await runtime.run() }

        #expect(await eventually { savedAtReport.value == [true] && ((try? vault.read(credentialID: id)) ?? nil) == nil })
        #expect(!runtime.cleanup.requests.isForgotten(id), "Retry adds the same id again")

        // Retry: the same id, a result the server takes.
        refuse.value = false
        try await paste(into: runtime, id: id, provider: provider)
        let retry = RequestLoopTests.Queue([.success(second)])
        rig.api.script { $0.next = { _ in try await retry.next() } }
        #expect(await eventually { savedAtReport.value == [true, true] })
        await runtime.shutdown()
        _ = await loop.value
        #expect(try vault.read(credentialID: id) == ProviderToken(provider: provider, value: token))
    }

    @Test("a first token Add survives losing the committed result on shutdown and starting the helper again")
    func lostAddReplySurvivesRestart() async throws {
        let rig = try HelperRig()
        let stub = StubURLProtocol.session(host: host, answer: .init(status: 200, json: "{}"))
        defer { stub.invalidateAndCancel() }
        let vault = MemoryTokenVault()
        let runtime = HelperRuntime(api: rig.api, settings: rig.settings, timings: fastTimings, log: quietLog,
                                    vault: vault, http: try stubTransport())
        let id = UUID(), workspace = UUID()
        let queue = RequestLoopTests.Queue([.success(tokenAdd(id))])
        let sends = Locked(0)
        rig.api.script {
            $0.listCredentials = { HelperCredentialList(workspaceID: workspace, credentialIDs: []) }
            $0.next = { _ in try await queue.next() }
            $0.reportRequestResult = { _, _, _ in
                sends.update { $0 += 1 }
                // Rails committed the Add. Its response never reaches the helper.
                rig.api.script { $0.listCredentials = { HelperCredentialList(workspaceID: workspace, credentialIDs: [id]) } }
                try await Task.sleep(for: Patience.scaled(.seconds(60)))
                throw URLError(.timedOut)
            }
        }
        try await paste(into: runtime, id: id, provider: provider)
        let loop = Task { await runtime.run() }

        #expect(await eventually { sends.value == 1 })
        #expect(try vault.read(credentialID: id) != nil, "saved while its result is on the way")
        await runtime.shutdown()
        _ = await loop.value
        let restarted = HelperRuntime(api: rig.api, settings: rig.settings, timings: fastTimings, log: quietLog,
                                      vault: vault, http: try stubTransport())
        let verify = helperRequest(.verify, credential: id, params: .init(provider: provider, credentialKind: .apiToken))
        let verification = RequestLoopTests.Queue([.success(verify)])
        let verified = Locked<HelperRequestOutcome?>(nil)
        rig.api.script {
            $0.next = { _ in try await verification.next() }
            $0.reportRequestResult = { _, result, key in
                verified.value = result.outcome
                return .completed(.object([:]), key: key.value, command: .reportRequestResult)
            }
        }
        let nextLoop = Task { await restarted.run() }
        #expect(await eventually { verified.value != nil })
        await restarted.shutdown()
        _ = await nextLoop.value
        #expect(verified.value == .finished)
        #expect(try vault.read(credentialID: id) == ProviderToken(provider: provider, value: token))
    }

    /// A vault whose `store` succeeds just as the helper begins to stop.
    final class StoppingVault: TokenVault, @unchecked Sendable {
        let inner = MemoryTokenVault()
        func store(_ token: ProviderToken, credentialID: UUID) throws {
            try inner.store(token, credentialID: credentialID)
            withUnsafeCurrentTask { $0?.cancel() }
        }
        func read(credentialID: UUID) throws -> ProviderToken? { try inner.read(credentialID: credentialID) }
        func delete(credentialID: UUID) throws { try inner.delete(credentialID: credentialID) }
        func savedItems() throws -> [TokenVaultItem] { try inner.savedItems() }
        func mark(credentialID: UUID, workspaceID: UUID) throws {
            try inner.mark(credentialID: credentialID, workspaceID: workspaceID)
        }
        func delete(credentialID: UUID, markedWith workspaceID: UUID) throws {
            try inner.delete(credentialID: credentialID, markedWith: workspaceID)
        }
    }

    @Test("a token add that finished just as the helper stopped reports nothing and leaves no saved token")
    func addFinishedWhileStopping() async throws {
        let rig = try HelperRig()
        let stub = StubURLProtocol.session(host: host, answer: .init(status: 200, json: "{}"))
        defer { stub.invalidateAndCancel() }
        let vault = StoppingVault()
        let runtime = HelperRuntime(api: rig.api, settings: rig.settings, timings: fastTimings, log: quietLog,
                                    vault: vault, http: try stubTransport())
        let id = UUID()
        try await paste(into: runtime, id: id, provider: provider)

        let result = await Task { await runtime.handle(tokenAdd(id)) }.value

        #expect(result == nil)
        #expect(try vault.read(credentialID: id) == nil)
    }

    private func stubTransport() throws -> ProviderHTTP {
        try ProviderHTTP(executableURL: URL(fileURLWithPath: "/test/LeverageHelper"), environment: [:],
                         standIn: StubURLProtocol.providerStandIn)
    }

    private func paste(into runtime: HelperRuntime, id: UUID, provider: Provider) async throws {
        var line = try LocalHelperMessage.token(credentialID: id, provider: provider, token: token).encodeLine()
        line.append(0x0A)
        let input = Pipe()
        try input.fileHandleForWriting.write(contentsOf: line)
        try input.fileHandleForWriting.close()
        await LocalChannel(cleanup: runtime.cleanup, log: quietLog).run(input: input.fileHandleForReading)
    }

    @Test("a missing pasted token times out, and Verify with no saved token is not signed in")
    func missingToken() async throws {
        let rig = try HelperRig()
        let vault = MemoryTokenVault()
        let now = ContinuousClock.now
        let clock = Locked(now)
        let pending = PendingTokens(now: { clock.value }, sleep: { clock.value = $0 })
        let stub = StubURLProtocol.session(host: host, answer: .init(status: 200, json: "{}"))
        defer { stub.invalidateAndCancel() }
        let transport = try ProviderHTTP(
            executableURL: URL(fileURLWithPath: "/test/LeverageHelper"), environment: [:],
            standIn: StubURLProtocol.providerStandIn)
        let tokens = TokenChecks(pending: pending, vault: vault, http: transport, timeout: .seconds(2))
        let credential = UUID()
        for (adding, failure) in [(true, HelperCheckFailure.timedOut), (false, .notSignedIn)] {
            let request = helperRequest(adding ? .runAddChecks : .verify, credential: credential,
                                        params: .init(provider: provider, credentialKind: .apiToken))
            var check = CheckRun(request: request, api: rig.api, log: quietLog)
            let result = await tokens.run(provider, credentialID: credential, adding: adding, check: &check)
            #expect(result.checks == [HelperCheckResult(check: .tokenWorks, passed: false, failure: failure)])
        }
        #expect(StubURLProtocol.requests(host: host).isEmpty)
    }

    @Test("token_works extracts JSON error fields, strips token values and paths, and bounds detail")
    func errorDetailExtractionAndRedaction() async throws {
        let longMessage = String(repeating: "x", count: 1200)
        let bodies: [(Int, String, HelperCheckFailure, String)] = [
            (401, #"{"error":{"message":"Bad key LVRG-TOKEN-000000000702 at /Users/someone-made-up/key"}}"#,
             .rejected, "HTTP 401: Bad key [removed] at /Users/[removed]/key"),
            (403, #"{"error":"Forbidden Cookie: sid=secret"}"#,
             .rejected, "HTTP 403: Forbidden Cookie: [removed]"),
            (429, #"{"message":"Rate limited for owner@example.invalid"}"#,
             .noAnswer, "HTTP 429: Rate limited for [email removed]"),
            (500, #"{"detail":"Upstream x-api-key: rawSecret123 failed"}"#,
             .noAnswer, "HTTP 500: Upstream x-api-key: [removed] failed"),
            (400, #"{"error":{"message":"\#(longMessage)"}}"#,
             .noAnswer, "HTTP 400: " + String(repeating: "x", count: 989) + "…"),
        ]
        for (status, json, failure, expected) in bodies {
            try await exercise(answer: .init(status: status, json: json), failure: failure, detail: expected)
        }

        // Unextracted sibling body fields (like request_id) are ignored, and current home folder is redacted.
        try await exercise(
            answer: .init(status: 401, json: #"{"request_id":"LVRG-REPLY-60002c000003","error":{"message":"Unauthorized token"}}"#),
            failure: .rejected,
            detail: "HTTP 401: Unauthorized token")
        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        let trimmedHome = homePath.hasSuffix("/") ? String(homePath.dropLast()) : homePath
        if !trimmedHome.isEmpty {
            let escapedHome = trimmedHome.replacingOccurrences(of: "/", with: "\\/")
            try await exercise(
                answer: .init(status: 403, json: #"{"error":{"message":"Reading \#(trimmedHome)/.key and \#(escapedHome)/.tok"}}"#),
                failure: .rejected,
                detail: "HTTP 403: Reading [removed]/.key and [removed]/.tok")
        }
    }
}
