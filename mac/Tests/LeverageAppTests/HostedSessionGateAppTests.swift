import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageApp
@testable import LeverageKit

/// The app's side of the hosted session's invariants, through the real
/// owner client over a stand-in local API: the open session's requests are
/// bound to its gate and the requests that end it are not, a sign-out this
/// Mac could not record is said on the Sign in screen, and a hosted session
/// of another account opens nothing with the account service out of reach.
@MainActor
@Suite("Hosted session in the app", .serialized)
final class HostedSessionGateAppTests {
    private var scope = UUID()
    private let host = "hosted-session-gate.test"
    nonisolated private static let grant = "lwg_" + String(repeating: "h", count: 43)
    nonisolated private static let account = UUID(uuidString: "5B9144B7-3C5F-4425-90E9-11BF3C65521A")!
    nonisolated private static let other = UUID(uuidString: "0D6E2C1A-7F45-4B8E-9C21-3A5D8E0F1B72")!
    private let bearer = "made-up-hosted-session"
    private let localStore = FakeSessionStore()
    private let accountStore = FakeSessionStore()

    /// The stand-in local API: what it was sent, and how it answers.
    private final class LocalAPI: @unchecked Sendable {
        let requests = Locked<[(method: String, path: String, bearer: String?)]>([])
        let lockAdds = Locked(false)
        let refuseSignOut = Locked(false)

        func answer(_ request: URLRequest) -> StubURLProtocol.Answer {
            let method = request.httpMethod ?? "GET"
            let path = request.url?.path ?? ""
            let bearer = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "")
            requests.update { $0.append((method, path, bearer)) }
            let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
            switch (method, path) {
            case ("POST", "/v1/owner/hosted_session"):
                let outcome = ShellFixtures.sessionAnswer(
                    key: key, command: .signIn, expiresAt: Date().addingTimeInterval(604_800))
                return .init(status: 200, body: try! LeverageJSON.encoder().encode(outcome))
            case ("GET", "/v1/system/health"):
                return .init(status: 200, body: try! LeverageJSON.encoder().encode(ShellFixtures.health()))
            case ("POST", "/v1/owner/credentials") where lockAdds.value:
                return .init(status: 423, json: #"{"error":{"code":"workspace_locked","message":"Workspace locked"}}"#)
            case ("POST", "/v1/owner/session/sign-out"):
                if refuseSignOut.value { return .failure(.cannotConnectToHost) }
                return .init(status: 200, json: #"{"key":"\#(key)","command":"sign_out","outcome":"completed","result":{},"refusal":null}"#)
            default:
                return .init(status: 404, json: #"{"error":{"code":"not_found","message":"Not found"}}"#)
            }
        }

        func signOuts() -> [String?] {
            requests.value.filter { $0.path == "/v1/owner/session/sign-out" }.map(\.bearer)
        }
    }

    private let local = LocalAPI()
    private let billing = "billing.hosted-session-gate.test"

    private func billingPosts() -> Int {
        StubURLProtocol.requests(host: billing).filter { $0.method == "POST" }.count
    }
    private let users = Locked<[String: UUID]>([:])
    private let accountUnreachable = Locked(false)

    private func app(markers: URL? = nil) -> (AppModel, FakeAppRuntime) {
        scope = UUID()
        let users = users, unreachable = accountUnreachable
        let session = StubURLProtocol.session(host: host, scope: scope) { request, _ in
            if unreachable.value { return .failure(.timedOut) }
            let bearer = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "")
            switch (request.httpMethod ?? "GET", request.url?.path ?? "") {
            case ("GET", "/session"):
                guard let bearer, let id = users.value[bearer] else { return .init(status: 401, json: #"{"error":"Sign in."}"#) }
                let user = #"{"id":"\#(id.uuidString.lowercased())","email_address":"owner@example.invalid","email_verified":true}"#
                return .init(status: 200, json: #"{"user":\#(user)}"#)
            case ("POST", "/workspace_grants"):
                return .init(status: 201, json: #"{"grant":"\#(HostedSessionGateAppTests.grant)"}"#)
            case ("DELETE", "/session"):
                return .init(status: 204, json: "")
            default:
                return .init(status: 404, json: "{}")
            }
        }
        let local = local
        let localSession = StubURLProtocol.session(host: "127.0.0.1", scope: scope) { request, _ in local.answer(request) }
        let account = HostedAccountAccess(
            client: HostedSessionClient(session: session, accountEndpoint: URL(string: "https://\(host)/session")!),
            sessions: accountStore, leases: localStore, revocationMarkers: markers)
        let runtime = FakeAppRuntime(hostedAccount: account)
        // The real subscription service client, over a stand-in account host.
        let billing = billing
        runtime.realSubscriptionService = HostedSubscriptionClient(
            sessions: accountStore,
            session: StubURLProtocol.session(host: billing, scope: scope) { request, _ in
                let json = request.httpMethod == "POST"
                    ? #"{"subscription":{"status":"cancelled","plan":"plus","ends_on":"2027-02-15T00:00:00Z"}}"#
                    : #"{"subscription":{"status":"active","plan":"plus","renews_on":"2027-02-15T00:00:00Z"}}"#
                return .init(status: 200, json: json, headers: ["Content-Type": "application/json"])
            },
            origin: URL(string: "https://\(billing)")!)
        let model = AppModel(runtime: runtime, makeOwnerAPI: { url, token in
            OwnerClient(baseURL: url, sessionToken: token, session: localSession)
        })
        return (model, runtime)
    }

    private func signedIn(markers: URL? = nil) async throws -> (AppModel, FakeAppRuntime) {
        try accountStore.save(bearer)
        users.value = [bearer: Self.account]
        let (model, runtime) = app(markers: markers)
        await model.launch()
        try #require(model.phase == .ready)
        return (model, runtime)
    }

    private func eventually(_ condition: @escaping () -> Bool) async -> Bool {
        for _ in 0..<400 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    // Finding 4 on #296: Add token's 423 reaches the production SessionGuard
    // while its request is in flight. The device sign-out and recovery the
    // lock starts are requests of their own, not of the locked session.
    @Test("a workspace lock answered to Add token ends the session, and its device sign-out is still sent")
    func lockedAddStillRevokes() async throws {
        let (model, runtime) = try await signedIn()
        let screens = try #require(model.screens)
        let add = AddCredentialModel(
            api: screens.owner, onAdded: {}, timing: .quick, helper: runtime.helper,
            locale: Locale(identifier: "en_US"), sessionIsCurrent: { screens.subscription.isCurrent })
        add.pick(.openrouter)
        add.name = "Team"
        add.token = "made-up-token-for-gate-tests"
        local.lockAdds.value = true
        await add.addToken()
        #expect(model.phase == .signIn)
        #expect(await eventually { self.local.signOuts().contains(ShellFixtures.madeUpSessionToken) },
                "the locked session's device sign-out reached the local API")
        #expect(await eventually { self.localStore.token.value == nil }, "and the lease is gone")
    }

    @Test("once the session is signed out, none of its requests starts, and its device sign-out does")
    func signedOutSessionSendsNothing() async throws {
        let (model, _) = try await signedIn()
        let owner = try #require(model.screens?.owner)
        await model.signOut()
        let before = local.requests.value.count
        await #expect(throws: HTTPTransport.SendNotAllowed.self) { _ = try await owner.systemHealth() }
        await #expect(throws: HTTPTransport.SendNotAllowed.self) { _ = try await owner.refreshUsage(key: IdempotencyKey()) }
        #expect(local.requests.value.count == before)
        #expect(local.signOuts() == [ShellFixtures.madeUpSessionToken])
    }

    // Finding 7 on #296: neither the record nor the device API took the
    // sign-out. Both menus call this same action.
    @Test("a Sign out this Mac could not record and the device API did not acknowledge is said on the Sign in screen")
    func unrecordedSignOutIsShown() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        let (model, _) = try await signedIn(markers: markers.url)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: markers.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.url.path) }
        local.refuseSignOut.value = true
        await model.signOut()
        #expect(model.phase == .signIn)
        #expect(model.signIn?.failure == .signOutNotRecorded)
        #expect(SignInCopy.signOutNotRecorded.text.contains("sign-out"))

        // Recorded, or acknowledged, it is the ordinary Sign in screen.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.url.path)
        local.refuseSignOut.value = false
        let (again, _) = try await signedIn(markers: markers.url)
        await again.signOut()
        #expect(again.phase == .signIn)
        #expect(again.signIn?.failure == nil)
    }

    // Finding 2 on #301: the device API acknowledged the lease, but the
    // hosted session survives: the Keychain kept it, its file cannot be
    // written, and the account service could not revoke it.
    @Test("a hosted session that survives Sign out is said on the Sign in screen, though the device API acknowledged the lease")
    func survivingHostedSessionIsShown() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        let (model, _) = try await signedIn(markers: markers.url)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: markers.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: markers.url.path) }
        accountStore.clearFailure.value = CocoaError(.fileWriteUnknown)
        defer { accountStore.clearFailure.value = nil }
        accountUnreachable.value = true
        await model.signOut()
        #expect(local.signOuts() == [ShellFixtures.madeUpSessionToken], "the device API acknowledged the lease")
        #expect(accountStore.token.value == bearer, "the Keychain kept the hosted session")
        #expect(model.phase == .signIn)
        #expect(model.signIn?.failure == .signOutNotRecorded)
    }

    // Finding 2 of the second review of #301: the hosted session's file is
    // written, the device API acknowledged the lease, but the Keychain kept
    // the hosted session and the account service could not revoke it. A
    // build before the record reads the Keychain alone, so the Sign in
    // screen keeps saying so, at the next launch too, until one of the two
    // holds.
    @Test("a hosted session the Keychain kept is said on the Sign in screen though its file is recorded, and again at the next launch, until the account service revokes it")
    func survivingHostedSessionIsShownWhateverTheRecordHolds() async throws {
        let markers = try TemporaryFolder(prefix: "leverage-revoked-leases")
        let (model, _) = try await signedIn(markers: markers.url)
        accountStore.clearFailure.value = CocoaError(.fileWriteUnknown)
        defer { accountStore.clearFailure.value = nil }
        accountUnreachable.value = true
        await model.signOut()
        #expect(local.signOuts() == [ShellFixtures.madeUpSessionToken], "the device API acknowledged the lease")
        #expect(try FileManager.default.contentsOfDirectory(atPath: markers.url.path)
                == [RevocationRecord.sessionName(bearer)], "the hosted session's file is recorded")
        #expect(accountStore.token.value == bearer, "the Keychain kept the hosted session")
        #expect(model.signIn?.failure == .signOutNotRecorded)

        let (again, _) = app(markers: markers.url)
        await again.launch()
        #expect(again.phase == .signIn, "this build never opens the workspace with it")
        #expect(again.signIn?.failure == .signOutNotRecorded)

        accountUnreachable.value = false
        let (settled, _) = app(markers: markers.url)
        await settled.launch()
        #expect(settled.phase == .signIn)
        #expect(settled.signIn?.failure == nil, "the account service revoked it")
        #expect(StubURLProtocol.requests(host: host, scope: scope).last?.method == "DELETE")
    }

    // Finding 4 on #301: Confirm takes the session's billing client, with
    // its bearer, when it starts; its request starts later, off the main
    // actor, and Sign out can land in between.
    @Test("a billing call bound before Sign out and started after it sends nothing")
    func billingBoundBeforeSignOutSendsNothing() async throws {
        let (model, _) = try await signedIn()
        let screens = try #require(model.screens)
        let confirm = screens.subscriptionService.bound()
        await model.signOut()
        await #expect(throws: CancellationError.self) { _ = try await confirm.cancelSubscription() }
        #expect(billingPosts() == 0)
    }

    @Test("Sign out landing right before Confirm's request starts stops it: the cancel is never sent")
    func signOutRightBeforeConfirm() async throws {
        let (model, _) = try await signedIn()
        let screens = try #require(model.screens)
        let gate = try #require(screens.gate)
        let page = screens.subscriptionPage
        page.askToCancel()
        let once = Locked(false)
        let billing = billing
        gate.beforeStart = { [weak model] request in
            guard request?.url?.host == billing, request?.httpMethod == "POST",
                  !once.update({ (seen: inout Bool) -> Bool in defer { seen = true }; return seen }) else { return }
            // On the request's own thread, before the gate's lock: the
            // owner signs out and the request waits until Sign out closed it.
            let closed = DispatchSemaphore(value: 0)
            Task { @MainActor in
                await model?.signOut()
                closed.signal()
            }
            closed.wait()
        }
        await page.confirmCancel()
        #expect(once.value, "the request reached its start")
        #expect(model.phase == .signIn)
        #expect(billingPosts() == 0)
    }

    // Finding 3 of the third review of #301: Confirm has its client and
    // bearer, and Sign out is waiting on the Keychain. The gate is closed
    // before the Keychain is asked anything, so the request does not start.
    @Test("a billing call started while Sign out waits on the Keychain sends nothing")
    func billingStartedWhileSignOutWaitsOnTheKeychain() async throws {
        let (model, _) = try await signedIn()
        let screens = try #require(model.screens)
        let confirm = screens.subscriptionService.bound()
        let once = Locked(false)
        let outcome = Locked<String?>(nil)
        accountStore.onAccess.value = { _ in
            guard !once.update({ (seen: inout Bool) -> Bool in defer { seen = true }; return seen }) else { return }
            // The Keychain call stalls here, on Sign out's thread, while
            // the request is started and finishes on another.
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                do {
                    _ = try await confirm.cancelSubscription()
                    outcome.value = "sent"
                } catch {
                    outcome.value = String(describing: type(of: error))
                }
                done.signal()
            }
            _ = done.wait(timeout: .now() + 10)
        }
        await model.signOut()
        accountStore.onAccess.value = nil
        #expect(once.value, "Sign out reached the Keychain")
        #expect(outcome.value == "CancellationError")
        #expect(billingPosts() == 0)
    }

    // Finding 1 on #296, in the app: the local API is healthy and would
    // take the lease.
    @Test("a hosted session of another account than the lease's opens nothing while the account service is out of reach")
    func otherAccountsSessionOffline() async throws {
        let now = Date()
        let lease = HostedWorkspaceLease(accountID: Self.other, localToken: "made-up-other-local", validatedAt: now,
            expiresAt: now.addingTimeInterval(604_800), lastSeen: now, hostedSession: "made-up-other-hosted-session")
        localStore.token.value = String(decoding: try JSONEncoder().encode(lease), as: UTF8.self)
        try accountStore.save(bearer)
        accountUnreachable.value = true
        let (model, runtime) = app()
        await model.launch()
        #expect(model.phase == .signIn)
        #expect(model.screens == nil, "no workspace and no subscription screen")
        #expect(runtime.fakeSubscriptionService.reads.value == 0)
        #expect(!local.requests.value.contains { $0.bearer == "made-up-other-local" }, "the lease was never used")
    }
}
