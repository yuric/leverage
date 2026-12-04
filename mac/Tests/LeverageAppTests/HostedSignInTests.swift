import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageApp
@testable import LeverageKit

private final class CancelOnSave: SessionStoring {
    func load() throws -> String? { nil }
    func clear() throws {}
    func save(_ token: String) throws {
        withUnsafeCurrentTask { $0?.cancel() }
        throw CancellationError()
    }
}

@MainActor
@Suite("Hosted sign-in on the Mac", .serialized)
final class HostedSignInTests {
    private var scope = UUID()
    private let host = "hosted-account-flow.test"
    private var accountRequests: [StubURLProtocol.Recorded] { StubURLProtocol.requests(host: host, scope: scope) }
    private var workspaceRequests: [StubURLProtocol.Recorded] { StubURLProtocol.requests(host: "127.0.0.1", scope: scope) }
    private let user = #"{"id":"5b9144b7-3c5f-4425-90e9-11bf3c65521a","email_address":"owner@example.invalid","email_verified":true}"#
    nonisolated private static let grant = "lwg_" + String(repeating: "w", count: 43)
    private var grantReply: StubURLProtocol.Answer {
        .init(status: 201, json: #"{"grant":"\#(Self.grant)"}"#)
    }
    private let localStore = FakeSessionStore()
    private let accountStore = FakeSessionStore()
    private let owner = FakeOwnerAPI()
    private let rejection = #"{"error":"Sign in to Leverage again."}"#
    private let boot = UUID()

    private func model(
        _ replies: [StubURLProtocol.Answer], localStatus: Int = 200, interval: Duration = .seconds(900),
        networkChanges: @escaping @Sendable () -> AsyncStream<Bool> = { AsyncStream { $0.finish() } },
        credentialStore: (any SessionStoring)? = nil, leaseStore: (any SessionStoring)? = nil,
        clock: (wall: Locked<Date>, elapsed: Locked<TimeInterval>)? = nil, releaseGate: ReleaseGate? = nil,
        accountRespond: (@Sendable (URLRequest, Data?) -> StubURLProtocol.Answer)? = nil
    ) -> (AppModel, FakeAppRuntime) {
        scope = UUID()
        let session = accountRespond.map { StubURLProtocol.session(host: host, scope: scope, respond: $0) }
            ?? StubURLProtocol.session(host: host, scope: scope, answers: replies)
        _ = StubURLProtocol.session(host: "127.0.0.1", scope: scope) { request, body in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/v1/owner/hosted_session")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.grant)")
            #expect(body == nil || body?.isEmpty == true)
            guard localStatus == 200, let key = request.value(forHTTPHeaderField: "Idempotency-Key") else {
                return .init(status: localStatus, json: "{}")
            }
            let outcome = ShellFixtures.sessionAnswer(key: key, command: .signIn, expiresAt: Date().addingTimeInterval(604_800))
            return .init(status: 200, body: try! LeverageJSON.encoder().encode(outcome))
        }
        let client = HostedSessionClient(session: session, accountEndpoint: URL(string: "https://\(host)/session")!)
        let account: HostedAccountAccess
        if let clock {
            account = HostedAccountAccess(client: client, sessions: credentialStore ?? accountStore,
                leases: leaseStore ?? localStore, now: { clock.wall.value }, elapsed: { clock.elapsed.value }, boot: boot)
        } else {
            account = HostedAccountAccess(client: client, sessions: credentialStore ?? accountStore, leases: leaseStore ?? localStore)
        }
        let runtime = FakeAppRuntime(hostedAccount: account, releaseGate: releaseGate)
        runtime.fakeSessions.token.value = "old-development-session"
        owner.script {
            $0.systemHealth = { ShellFixtures.health() }
            $0.signOut = { key in .completed(.object([:]), key: key.value, command: .signOut) }
        }
        let app = AppModel(runtime: runtime, makeOwnerAPI: { [owner] _, token in
            #expect(token == ShellFixtures.madeUpSessionToken)
            return owner
        }, hostedCheckInterval: interval, networkChanges: networkChanges)
        return (app, runtime)
    }

    @Test("new install sends only the one-time grant to loopback and locks both sessions on sign-out")
    func nativeSignIn() async throws {
        let (app, runtime) = model([
            .init(status: 201, json: #"{"token":"synthetic-account","user":\#(user)}"#),
            grantReply, .init(status: 204, json: ""),
        ])
        await app.launch()
        let form = try #require(app.signIn)
        #expect(form.mode == .hosted)
        #expect(owner.calls.isEmpty)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        await form.submit()
        #expect(app.phase == .ready)
        #expect(accountStore.token.value == "synthetic-account")
        #expect(runtime.fakeSessions.token.value == "old-development-session")
        await app.signOut()
        #expect(app.phase == .signIn)
        #expect(accountStore.token.value == nil)
        #expect(localStore.token.value == nil)
        #expect(owner.calls.map(\.operation) == [.signOutOwner])
        let sent = accountRequests
        #expect(sent.map(\.method) == ["POST", "POST", "DELETE"])
        #expect(sent.map { $0.url?.path } == ["/session", "/workspace_grants", "/session"])
        #expect(sent.map { $0.header("Authorization") } == [nil, "Bearer synthetic-account", "Bearer synthetic-account"])

    }

    @Test("hosted registration and resend grant no access until verified sign-in binds the workspace")
    func nativeRegistration() async throws {
        let acknowledgement = #"{"message":"Check your email to verify your account."}"#
        let (app, _) = model([
            .init(status: 202, json: acknowledgement),
            .init(status: 429, json: #"{"error":"Too many requests."}"#),
            .init(status: 202, json: #"{"message":"If your account is awaiting verification, you will receive an email."}"#),
            .init(status: 401, json: #"{"error":"Check your email and password, and verify your email before signing in."}"#),
            .init(status: 201, json: #"{"token":"synthetic-account","user":\#(user)}"#),
            grantReply,
        ])
        await app.launch()
        let form = try #require(app.signIn)
        let password = "made-up long passphrase"
        form.email = "  owner@example.invalid  "
        form.password = password
        form.beginRegistration()
        #expect(form.mode == .hostedRegistration)
        #expect(form.email == "  owner@example.invalid  ")
        await form.submit()
        #expect(form.mode == .checkEmail)
        #expect(form.email == "owner@example.invalid")
        #expect(form.password.isEmpty)
        #expect(app.phase == .signIn)
        #expect(accountStore.token.value == nil)
        #expect(localStore.token.value == nil)
        #expect(workspaceRequests.isEmpty)

        await form.resendVerification()
        #expect(form.mode == .checkEmail)
        #expect(form.failure == .rateLimited)
        #expect(!form.verificationResent)
        await form.resendVerification()
        #expect(form.failure == nil)
        #expect(form.verificationResent)
        #expect(SignInCopy.verificationResent.text.contains("15 minutes"))
        form.returnToSignIn()
        #expect(form.mode == .hosted)
        #expect(form.email == "owner@example.invalid")
        #expect(form.password.isEmpty)
        form.password = password
        await form.submit()
        #expect(form.failure == .hostedCredentialsRejected)
        #expect(form.failureText == "Check your email and password. If you lost your verification email, use “Forgot password?” to verify your address and set a new password.")
        #expect(accountStore.token.value == nil)
        #expect(workspaceRequests.isEmpty)
        await form.submit()
        #expect(app.phase == .ready)
        #expect(accountStore.token.value == "synthetic-account")
        #expect(workspaceRequests.count == 1)
        let requests = accountRequests
        #expect(requests.compactMap { $0.url?.path } == [
            "/registration", "/verification/resend", "/verification/resend", "/session", "/session", "/workspace_grants",
        ])
        #expect(requests.prefix(3).allSatisfy {
            $0.method == "POST" && $0.header("Content-Type") == "application/json"
                && $0.header("Cookie") == nil && $0.header("Authorization") == nil && $0.url?.query == nil
        })
        let registration = try JSONDecoder().decode([String: [String: String]].self,
            from: #require(requests.first?.body))
        #expect(registration == ["registration": ["email_address": "owner@example.invalid", "password": password]])
        for request in requests.dropFirst().prefix(2) {
            let resend = try JSONDecoder().decode([String: [String: String]].self, from: #require(request.body))
            #expect(resend == ["verification": ["email_address": "owner@example.invalid"]])
        }
    }

    @Test("registration errors preserve the form and show bounded copy", arguments: [
        (400, SignInCopy.invalidRegistration), (422, .invalidRegistration), (429, .rateLimited),
        (503, .accountsUnavailable),
    ])
    func nativeRegistrationRefusal(status: Int, failure: SignInCopy) async throws {
        let (app, _) = model([.init(status: status, json: #"{"error":"Do not show server text."}"#)])
        await app.launch()
        let form = try #require(app.signIn)
        form.beginRegistration()
        form.email = "owner@example.invalid"
        form.password = "made-up long passphrase"
        await form.submit()
        #expect(form.mode == .hostedRegistration)
        #expect(form.email == "owner@example.invalid")
        #expect(form.failure == failure)
        #expect(accountStore.token.value == nil)
        #expect(workspaceRequests.isEmpty)
    }

    @Test("offline registration and resend preserve the form without opening the workspace")
    func offlineRegistration() async throws {
        let (app, _) = model([
            .failure(.notConnectedToInternet),
            .init(status: 202, json: #"{"message":"Check your email."}"#),
            .failure(.notConnectedToInternet),
        ])
        await app.launch()
        let form = try #require(app.signIn)
        form.beginRegistration()
        form.email = "owner@example.invalid"
        form.password = "a disposable passphrase"
        await form.submit()
        #expect(form.mode == .hostedRegistration)
        #expect(form.failure == .accountsUnavailable)
        #expect(form.password == "a disposable passphrase")
        await form.submit()
        await form.resendVerification()
        #expect(form.mode == .checkEmail)
        #expect(form.failure == .accountsUnavailable)
        #expect(form.email == "owner@example.invalid")
        #expect(form.password.isEmpty)
        #expect(!form.isBusy && !form.verificationResent)
        #expect(accountStore.token.value == nil && localStore.token.value == nil)
        #expect(workspaceRequests.isEmpty)
    }

    @Test("a newly verified account cannot take over another account’s bound workspace")
    func registrationForWrongOwner() async throws {
        let (app, runtime) = model([
            .init(status: 202, json: #"{"message":"Check your email."}"#),
            .init(status: 201, json: #"{"token":"different-account","user":\#(user)}"#),
            grantReply, .init(status: 204, json: ""),
        ], localStatus: 403)
        await app.launch()
        let form = try #require(app.signIn)
        form.beginRegistration()
        form.email = "owner@example.invalid"
        form.password = "a disposable passphrase"
        await form.submit()
        form.returnToSignIn()
        form.password = "a disposable passphrase"
        await form.submit()
        #expect(form.failure == .wrongOwner)
        #expect(app.phase == .signIn)
        #expect(workspaceRequests.count == 1)
        #expect(accountRequests.last?.method == "DELETE")
        #expect(accountRequests.last?.header("Authorization") == "Bearer different-account")
        #expect(accountStore.token.value == nil && localStore.token.value == nil)
        #expect(runtime.fakeHelper.starts.value.isEmpty)
        #expect(owner.calls.isEmpty)
    }

    @Test("stored account recovery waits through registration and resumes on returning to sign-in")
    func registrationPausesRecovery() async throws {
        accountStore.token.value = "stored-account"
        let moment = Date()
        let expired = HostedWorkspaceLease(accountID: try #require(UUID(uuidString: "5b9144b7-3c5f-4425-90e9-11bf3c65521a")),
            localToken: ShellFixtures.madeUpSessionToken, validatedAt: moment.addingTimeInterval(-604_810),
            expiresAt: moment.addingTimeInterval(-10), lastSeen: moment.addingTimeInterval(-60))
        try localStore.save(String(decoding: JSONEncoder().encode(expired), as: UTF8.self))
        let online = Locked(false)
        let verified = StubURLProtocol.Answer(status: 200, json: #"{"user":\#(user)}"#)
        let grant = grantReply
        let tick = Duration.milliseconds(45)
        let (app, _) = model([], interval: tick, accountRespond: { request, _ in
            switch request.url?.path {
            case "/session": online.value ? verified : .failure(.notConnectedToInternet)
            case "/registration": .init(status: 202, json: #"{"message":"Check your email."}"#)
            case "/workspace_grants": grant
            default: .init(status: 500, json: "{}")
            }
        })
        await app.launch()
        let form = try #require(app.signIn)
        #expect(form.failure == .onlineRequired)
        form.beginRegistration()
        form.email = "owner@example.invalid"
        form.password = "a disposable passphrase"
        online.value = true
        try await Task.sleep(for: tick * 3)
        #expect(app.phase == .signIn)
        #expect(accountRequests.compactMap { $0.url?.path } == ["/session"])
        await form.submit()
        #expect(form.mode == .checkEmail)
        #expect(accountStore.token.value == "stored-account")
        #expect(workspaceRequests.isEmpty)
        try await Task.sleep(for: tick * 3)
        #expect(app.phase == .signIn)
        form.returnToSignIn()
        #expect(await ShellFixtures.eventually { app.phase == .ready })
        #expect(accountStore.token.value == "stored-account")
        #expect(workspaceRequests.count == 1)
        await app.prepareToQuit()
    }

    // Finding 5 of the sixth review of #301: the Keychain cannot be read
    // for a moment, so the workspace stays locked; it is asked again.
    @Test("a Keychain that cannot be read at launch keeps the workspace locked and is asked again: the workspace opens once it answers")
    func unreadableKeychainIsAskedAgain() async throws {
        accountStore.token.value = "stored-account"
        accountStore.failure.value = CocoaError(.fileReadUnknown)
        let verified = StubURLProtocol.Answer(status: 200, json: #"{"user":\#(user)}"#)
        let grant = grantReply
        let tick = Duration.milliseconds(45)
        let (app, _) = model([], interval: tick, accountRespond: { request, _ in
            switch request.url?.path {
            case "/session": verified
            case "/workspace_grants": grant
            default: .init(status: 500, json: "{}")
            }
        })
        await app.launch()
        #expect(app.phase == .signIn)
        try await Task.sleep(for: tick * 3)
        #expect(app.phase == .signIn, "locked while it cannot be read")
        #expect(accountRequests.isEmpty)
        accountStore.failure.value = nil
        #expect(await ShellFixtures.eventually { app.phase == .ready })
        #expect(accountStore.token.value == "stored-account")
        await app.prepareToQuit()
    }

    @Test("an in-flight recovery failure cannot replace a busy registration")
    func lateRecoveryLeavesRegistrationAlone() async throws {
        accountStore.token.value = "stored-account"
        let reads = Locked(0)
        let recoveryResponse = DispatchSemaphore(value: 0)
        let registrationResponse = DispatchSemaphore(value: 0)
        let (app, _) = model([], interval: .milliseconds(30), accountRespond: { request, _ in
            if request.url?.path == "/registration" {
                _ = registrationResponse.wait(timeout: .now() + 5)
                return .init(status: 202, json: #"{"message":"Check your email."}"#)
            }
            if request.httpMethod == "GET", reads.update({ $0 += 1; return $0 }) == 2 {
                _ = recoveryResponse.wait(timeout: .now() + 5)
            }
            return .failure(.notConnectedToInternet)
        })
        defer {
            recoveryResponse.signal()
            registrationResponse.signal()
        }
        await app.launch()
        let form = try #require(app.signIn)
        #expect(await ShellFixtures.eventually { reads.value >= 2 })
        form.beginRegistration()
        form.email = "owner@example.invalid"
        form.password = "a disposable passphrase"
        let submitting = Task { await form.submit() }
        #expect(await ShellFixtures.eventually { form.isBusy })
        recoveryResponse.signal()
        try await Task.sleep(for: .milliseconds(150))
        #expect(form.mode == .hostedRegistration)
        #expect(form.state == .busy)
        #expect(form.password == "a disposable passphrase")
        #expect(reads.value == 2)
        await form.submit()
        registrationResponse.signal()
        await submitting.value
        #expect(form.mode == .checkEmail)
        #expect(accountRequests.filter { $0.url?.path == "/registration" }.count == 1)
        await app.prepareToQuit()
    }

    @Test("a withdrawn build sends neither a registration password nor a resend", arguments: [false, true])
    func withdrawalBlocksAccountRequests(resend: Bool) async throws {
        let drill = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/fixtures/release-withdrawal")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manifest = Locked(try Data(contentsOf: drill.appendingPathComponent("02-first-approved.json")))
        let gate = ReleaseGate(buildID: "00000000-0000-4000-8000-000000000001", folder: folder,
                               fetch: { manifest.value })
        let (app, _) = model([.init(status: 202, json: #"{"message":"Check your email."}"#)], releaseGate: gate)
        await app.launch()
        let form = try #require(app.signIn)
        form.beginRegistration()
        form.email = "owner@example.invalid"
        form.password = "a disposable passphrase"
        if resend { await form.submit() }
        manifest.value = try Data(contentsOf: drill.appendingPathComponent("05-replacement-approved.json"))
        if resend { await form.resendVerification() } else { await form.submit() }
        #expect(app.phase == .releaseBlocked(.updateRequired(replacement: ReleaseGate.downloadURL)))
        #expect(accountRequests.compactMap { $0.url?.path } == (resend ? ["/registration"] : []))
        #expect(accountStore.token.value == nil && localStore.token.value == nil)
        #expect(!form.isBusy)
    }

    @Test("registration applies the account service’s character and UTF-8 limits before sending")
    func registrationPasswordLimits() async throws {
        let (app, _) = model([.init(status: 202, json: #"{"message":"Check your email."}"#)])
        await app.launch()
        let form = try #require(app.signIn)
        form.beginRegistration()
        form.email = "owner@example.invalid"
        for password in [String(repeating: "x", count: 11), String(repeating: "🟢", count: 19)] {
            form.password = password
            #expect(!form.canSubmit)
        }
        for password in [String(repeating: "x", count: 12), String(repeating: "🟢", count: 18)] {
            form.password = password
            #expect(form.canSubmit)
        }
        #expect(accountRequests.isEmpty)
    }

    @Test("withdrawing the running build closes the board, stops the helper and pauses the server")
    func withdrawalStopsRunningWorkspace() async throws {
        // The release withdrawal drill's catalogs, published by scripts/test_mac_release_channel.py.
        let drill = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/fixtures/release-withdrawal")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manifest = Locked(try Data(contentsOf: drill.appendingPathComponent("02-first-approved.json")))
        let gate = ReleaseGate(buildID: "00000000-0000-4000-8000-000000000001", folder: folder,
                               fetch: { manifest.value })
        let network = AsyncStream<Bool>.makeStream()
        let (app, runtime) = model([
            .init(status: 201, json: #"{"token":"synthetic-account","user":\#(user)}"#), grantReply,
        ], networkChanges: { network.stream }, releaseGate: gate)
        await app.launch()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        await form.submit()
        #expect(app.phase == .ready)
        #expect(await ShellFixtures.eventually { runtime.fakeHelper.starts.value.count == 1 })
        #expect(runtime.fakeServer.releasePauses.value == 0)
        let sent = accountRequests.count

        // The next online check after the withdrawal, here on reconnection.
        manifest.value = try Data(contentsOf: drill.appendingPathComponent("05-replacement-approved.json"))
        network.continuation.yield(false)
        network.continuation.yield(true)
        let replacement = ReleaseDecision.updateRequired(replacement: ReleaseGate.downloadURL)
        #expect(await ShellFixtures.eventually { app.phase == .releaseBlocked(replacement) })
        #expect(await ShellFixtures.eventually { runtime.fakeServer.releasePauses.value == 1 })
        #expect(runtime.fakeHelper.stopCount.value >= 1)
        #expect(app.screens == nil)
        #expect(app.signIn == nil)
        #expect(accountRequests.count == sent)

        // Try again, even against the catalog from before the withdrawal, keeps the board closed.
        manifest.value = try Data(contentsOf: drill.appendingPathComponent("02-first-approved.json"))
        await app.checkAgain()
        #expect(app.phase == .releaseBlocked(replacement))
        #expect(runtime.fakeServer.startCount.value == 1)
        network.continuation.finish()
        await app.prepareToQuit()
    }

    @Test("a release check that times out keeps Update App until a check that succeeds says otherwise")
    func timedOutReleaseCheckKeepsTheOffer() async throws {
        let installed = "00000000-0000-4000-8000-000000000001"
        let update = ReleaseUpdate(buildID: "00000000-0000-4000-8000-000000000002", version: "0.2.0",
                                   tag: "v0.2.0-beta.1", sequence: 2)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let reply = Locked<Result<String?, URLError>>(.success(update.buildID))
        let gate = ReleaseGate(buildID: installed, folder: folder, fetch: {
            let latest = try reply.value.get()
            return Data("""
            {"format":1,"revision":\(latest == nil ? 2 : 1),"minimum_safe_sequence":1,
             "latest_approved":\(latest.map { #""\#($0)""# } ?? "null"),"builds":[
              {"id":"\(installed)","sequence":1,"version":"0.1.0","status":"approved","tag":"v0.1.0"},
              {"id":"\(update.buildID)","sequence":2,"version":"\(update.version)","status":"approved","tag":"\(update.tag)"}
            ]}
            """.utf8)
        })
        let (app, _) = model([
            .init(status: 201, json: #"{"token":"synthetic-account","user":\#(user)}"#), grantReply,
        ], releaseGate: gate)
        await app.launch()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        await form.submit()
        #expect(app.phase == .ready)
        #expect(app.availableUpdate == update)

        // The manifest times out; the release permit still holds offline.
        reply.value = .failure(URLError(.timedOut))
        #expect(await app.refreshUpdate() == nil)
        #expect(app.phase == .ready)
        #expect(app.availableUpdate == update)
        #expect(await app.currentOffer() == .unknown)
        #expect(app.availableUpdate == update)

        // A check that succeeds and finds no newer approved build hides it.
        reply.value = .success(nil)
        #expect(await app.refreshUpdate() == nil)
        #expect(app.phase == .ready)
        #expect(app.availableUpdate == nil)
        await app.prepareToQuit()
    }

    @Test("a manifest that withdraws the offered build clears it, even when the next build's updater fields are unreadable")
    func withdrawnOfferIsNotKeptBehindAnUnreadableReplacement() async throws {
        let installed = "00000000-0000-4000-8000-000000000001"
        let offered = "00000000-0000-4000-8000-000000000002"
        let next = "00000000-0000-4000-8000-000000000003"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let withdrawn = Locked(false)
        let gate = ReleaseGate(buildID: installed, folder: folder, fetch: {
            let replaced = withdrawn.value
            return Data("""
            {"format":1,"revision":\(replaced ? 2 : 1),"minimum_safe_sequence":1,
             "latest_approved":"\(replaced ? next : offered)","builds":[
              {"id":"\(installed)","sequence":1,"version":"0.1.0","status":"approved","tag":"v0.1.0"},
              {"id":"\(offered)","sequence":2,"version":"0.2.0","status":"\(replaced ? "withdrawn" : "approved")","tag":"v0.2.0"}\(
                replaced ? #",{"id":"\#(next)","sequence":3,"version":"0.3.0","status":"approved","tag":"v0.3.0","source_revision":"unreadable"}"# : "")
            ]}
            """.utf8)
        })
        let (app, _) = model([
            .init(status: 201, json: #"{"token":"synthetic-account","user":\#(user)}"#), grantReply,
        ], releaseGate: gate)
        await app.launch()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        await form.submit()
        #expect(app.phase == .ready)
        #expect(app.availableUpdate?.buildID == offered)

        withdrawn.value = true
        #expect(await app.currentOffer() == .unknown)
        #expect(app.phase == .ready)
        #expect(app.availableUpdate?.buildID != offered)
        await app.prepareToQuit()
    }

    @Test("a saved development session alone cannot open a hosted workspace on launch")
    func ignoresDevelopmentSession() async {
        let (app, runtime) = model([.failure(.notConnectedToInternet)])
        #expect(runtime.fakeSessions.token.value != nil)
        await app.launch()
        #expect(app.phase == .signIn)
        #expect(app.signIn?.mode == .hosted)
        #expect(owner.calls.isEmpty)
        #expect(accountRequests.isEmpty)
        #expect(workspaceRequests.isEmpty)
        #expect(runtime.fakeHelper.starts.value.isEmpty)
    }

    @Test("a Keychain failure after exchange revokes the delivered bearer and keeps failed cleanup pending")
    func failedCredentialSave() async throws {
        let (app, runtime) = model([
            .init(status: 201, json: #"{"token":"synthetic-account","user":\#(user)}"#),
            grantReply, .init(status: 204, json: ""),
        ])
        await app.launch()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        enum StoreFailure: Error { case unavailable }
        accountStore.failure.value = StoreFailure.unavailable
        owner.script { $0.signOut = { _ in throw URLError(.cannotConnectToHost) } }
        await form.submit()

        #expect(app.phase == .signIn)
        #expect(runtime.fakeHelper.starts.value.isEmpty)
        #expect(owner.calls.map(\.operation) == [.signOutOwner])
        #expect(localStore.token.value != nil)
        #expect(accountRequests.map(\.method) == ["POST", "POST", "DELETE"])

        accountStore.failure.value = nil
        let (next, _) = model([.failure(.notConnectedToInternet)])
        await next.launch()
        #expect(next.phase == .signIn)
        #expect(localStore.token.value == nil)
        #expect(owner.calls.map(\.operation) == [.signOutOwner, .signOutOwner])
    }

    @Test("cancelling either Keychain write after exchange still revokes both credentials", arguments: [false, true])
    func cancelledAfterExchange(failLeaseWrite: Bool) async throws {
        let (app, runtime) = model([
            .init(status: 201, json: #"{"token":"synthetic-account","user":\#(user)}"#),
            grantReply, .init(status: 204, json: ""),
        ], credentialStore: failLeaseWrite ? nil : CancelOnSave(), leaseStore: failLeaseWrite ? CancelOnSave() : nil)
        await app.launch()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        owner.script { $0.signOut = { key in
            try Task.checkCancellation()
            return .completed(.object([:]), key: key.value, command: .signOut)
        } }
        let submission = Task { await form.submit() }
        await submission.value
        #expect(submission.isCancelled)
        #expect(accountStore.token.value == nil)
        #expect(app.phase == .signIn)
        #expect(runtime.fakeHelper.starts.value.isEmpty)
        #expect(owner.calls.map(\.operation) == [.signOutOwner])
        #expect(localStore.token.value == nil)
        #expect(accountRequests.map(\.method) == ["POST", "POST", "DELETE"])
    }

    @Test("relaunch validates the hosted session, restores the workspace, and locks when the account is disabled")
    func relaunchAndRevocation() async {
        accountStore.token.value = "synthetic-account"
        let (app, _) = model([
            .init(status: 200, json: #"{"user":\#(user)}"#),
            grantReply, .init(status: 401, json: rejection),
        ], interval: .milliseconds(10))
        await app.launch()
        #expect(app.phase == .ready)
        #expect(await ShellFixtures.eventually { app.phase == .signIn })
        #expect(app.signIn?.failure == .hostedRejected)
        #expect(accountStore.token.value == nil)
        #expect(accountRequests.map(\.method) == ["GET", "POST", "GET"])
        #expect(await ShellFixtures.eventually { owner.calls.map(\.operation) == [.signOutOwner] })
    }

    @Test("offline launch uses the cached local session and reconnect renews it without replacing the open board")
    func offlineRelaunchAndReconnect() async throws {
        accountStore.token.value = "synthetic-account"
        let (first, _) = model([.init(status: 200, json: #"{"user":\#(user)}"#), grantReply])
        await first.launch()
        #expect(first.phase == .ready)
        await first.prepareToQuit()

        let network = AsyncStream<Bool>.makeStream()
        let (second, _) = model([.failure(.notConnectedToInternet),
            .init(status: 200, json: #"{"user":\#(user)}"#), grantReply], networkChanges: { network.stream })
        await second.launch()
        #expect(second.phase == .ready)
        #expect(second.offlineDeadline != nil)
        #expect(owner.calls.contains { $0.operation == .getSystemHealth })
        let board = try #require(second.screens)
        network.continuation.yield(false)
        network.continuation.yield(true)
        #expect(await ShellFixtures.eventually { second.offlineDeadline == nil })
        #expect(second.screens === board)
        let exchange = try #require(workspaceRequests.last)
        #expect(exchange.header("X-Leverage-Owner-Session") == ShellFixtures.madeUpSessionToken)
        #expect(accountRequests.allSatisfy { $0.header("X-Leverage-Owner-Session") == nil })
        network.continuation.finish()
        await second.prepareToQuit()
    }

    @Test("an offline workspace locks when reconnecting after the hosted account was disabled")
    func disabledWhileOffline() async throws {
        accountStore.token.value = "synthetic-account"
        let (online, _) = model([.init(status: 200, json: #"{"user":\#(user)}"#), grantReply])
        await online.launch()
        try #require(online.phase == .ready)
        await online.prepareToQuit()

        let network = AsyncStream<Bool>.makeStream()
        let (offline, runtime) = model([.failure(.notConnectedToInternet),
            .init(status: 401, json: rejection)], networkChanges: { network.stream })
        await offline.launch()
        try #require(offline.phase == .ready && offline.offlineDeadline != nil)
        network.continuation.yield(false)
        network.continuation.yield(true)

        #expect(await ShellFixtures.eventually { offline.phase == .signIn })
        #expect(offline.screens == nil)
        #expect(offline.signIn?.failure == .hostedRejected)
        #expect(accountStore.token.value == nil)
        #expect(accountRequests.map(\.method) == ["GET", "GET"])
        #expect(await ShellFixtures.eventually { runtime.fakeHelper.stopCount.value >= 1 })
        #expect(await ShellFixtures.eventually { owner.calls.contains { $0.operation == .signOutOwner } })
        network.continuation.finish()
        await offline.prepareToQuit()
    }

    @Test("cold-launch rejection revokes the cached workspace bearer and retries a failed local sign-out on restart")
    func coldRevocation() async {
        accountStore.token.value = "synthetic-account"
        let (first, _) = model([.init(status: 200, json: #"{"user":\#(user)}"#), grantReply])
        await first.launch()
        await first.prepareToQuit()

        let (locked, runtime) = model([.init(status: 401, json: rejection)])
        owner.script { $0.signOut = { _ in throw URLError(.cannotConnectToHost) } }
        await locked.launch()
        #expect(locked.phase == .signIn)
        #expect(accountStore.token.value == nil)
        #expect(localStore.token.value != nil)
        #expect(owner.calls.contains { $0.operation == .signOutOwner })
        #expect(runtime.fakeHelper.stopCount.value >= 1)

        let (again, _) = model([.failure(.notConnectedToInternet)])
        await again.launch()
        #expect(again.phase == .signIn)
        #expect(accountRequests.isEmpty)
        #expect(localStore.token.value == nil)
    }

    @Test("offline launch remains locked when the local server rejects the cached bearer")
    func localRejectionOffline() async {
        accountStore.token.value = "synthetic-account"
        let (first, _) = model([.init(status: 200, json: #"{"user":\#(user)}"#), grantReply])
        await first.launch()
        await first.prepareToQuit()
        let (second, runtime) = model([.failure(.notConnectedToInternet)])
        owner.script { $0.systemHealth = { throw ShellFixtures.unauthenticated() } }
        await second.launch()
        #expect(second.phase == .signIn)
        #expect(localStore.token.value == nil)
        #expect(runtime.fakeHelper.starts.value.isEmpty)
    }

    @Test("losing the workspace reply obtains a fresh grant and a fresh idempotency key")
    func lostExchangeReply() async throws {
        let secondGrant = "lwg_" + String(repeating: "z", count: 43)
        let session = StubURLProtocol.session(host: host, scope: scope, answers: [
            grantReply, .init(status: 201, json: #"{"grant":"\#(secondGrant)"}"#),
        ])
        let count = Locked(0)
        _ = StubURLProtocol.session(host: "127.0.0.1", scope: scope) { request, _ in
            if count.update({ $0 += 1; return $0 }) == 1 { return .failure(.networkConnectionLost) }
            let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
            return .init(status: 200, body: try! LeverageJSON.encoder().encode(
                ShellFixtures.sessionAnswer(key: key, command: .signIn, expiresAt: Date().addingTimeInterval(604_800))))
        }
        let client = HostedSessionClient(session: session, accountEndpoint: URL(string: "https://\(host)/session")!)
        #expect(try await client.exchange("synthetic-account", at: ShellFixtures.apiURL).sessionToken == ShellFixtures.madeUpSessionToken)
        let remote = accountRequests
        #expect(remote.map { $0.url?.path } == ["/workspace_grants", "/workspace_grants"])
        let local = workspaceRequests
        #expect(local.map { $0.header("Authorization") } == ["Bearer \(Self.grant)", "Bearer \(secondGrant)"])
        #expect(Set(local.compactMap { $0.header("Idempotency-Key") }).count == 2)
    }

    @Test("a different verified account cannot open the workspace or trigger development setup")
    func wrongOwner() async {
        accountStore.token.value = "synthetic-account"
        let (app, runtime) = model([.init(status: 200, json: #"{"user":\#(user)}"#), grantReply], localStatus: 403)
        await app.launch()
        #expect(app.signIn?.mode == .hosted)
        #expect(app.signIn?.failure == .wrongOwner)
        #expect(runtime.fakeHelper.starts.value.isEmpty)
        #expect(owner.calls.isEmpty)
    }

    @Test("a local proof refusal asks for the workspace's earlier password")
    func adoptionPrompt() async throws {
        let (app, runtime) = model([
            .init(status: 201, json: #"{"token":"synthetic-account","user":\#(user)}"#), grantReply,
            .init(status: 200, json: #"{"user":\#(user)}"#), grantReply,
            .init(status: 200, json: #"{"user":\#(user)}"#), grantReply,
        ])
        let attempts = Locked(0)
        _ = StubURLProtocol.session(host: "127.0.0.1", scope: scope) { request, _ in
            if attempts.update({ $0 += 1; return $0 }) <= 2 {
                return .init(status: 422,
                    json: #"{"error":{"code":"local_password_required","message":"Enter this Mac's earlier password."}}"#)
            }
            let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
            return .init(status: 200, body: try! LeverageJSON.encoder().encode(
                ShellFixtures.sessionAnswer(key: key, command: .signIn, expiresAt: Date().addingTimeInterval(604_800))))
        }
        await app.launch()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        await form.submit()
        #expect(form.mode == .localPassword)
        #expect(SignInCopy.localPasswordBody.text.contains("earlier password"))
        #expect(form.password.isEmpty)
        #expect(accountStore.token.value == "synthetic-account")
        #expect(runtime.fakeHelper.starts.value.isEmpty)
        #expect(accountRequests.map(\.method) == ["POST", "POST"])
        #expect(workspaceRequests.first?.body == nil)

        form.localPassword = "wrong-synthetic-proof"
        await form.submit()
        #expect(form.mode == .localPassword)
        #expect(form.failure == .localPasswordTryAgain)
        #expect(form.localPassword.isEmpty)
        form.localPassword = "correct-synthetic-proof"
        await form.submit()
        #expect(app.phase == .ready)
        #expect(accountRequests.map(\.method) == ["POST", "POST", "GET", "POST", "GET", "POST"])
        let proofs = try workspaceRequests.dropFirst().map {
            try JSONDecoder().decode([String: String].self, from: #require($0.body))
        }
        #expect(proofs == [["local_password": "wrong-synthetic-proof"], ["local_password": "correct-synthetic-proof"]])
        #expect(accountRequests.allSatisfy { request in
            request.body.map { !String(decoding: $0, as: UTF8.self).contains("synthetic-proof") } ?? true
        })
        await app.prepareToQuit()
    }

    @Test("a throttled local proof tells the owner how long to wait on the earlier password screen")
    func adoptionWait() async throws {
        let (app, _) = model([
            .init(status: 201, json: #"{"token":"synthetic-account","user":\#(user)}"#), grantReply,
            .init(status: 200, json: #"{"user":\#(user)}"#), grantReply,
        ])
        _ = StubURLProtocol.session(host: "127.0.0.1", scope: scope, answers: [
            .init(status: 422, json: #"{"error":{"code":"local_password_required","message":"Enter this Mac's earlier password."}}"#),
            .init(status: 429, json: #"{"error":{"code":"local_password_rate_limited","message":"Wait and try again."}}"#,
                headers: ["Retry-After": "120"]),
        ])
        await app.launch()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        await form.submit()
        #expect(form.mode == .localPassword)
        form.localPassword = "synthetic-proof"
        await form.submit()
        #expect(form.mode == .localPassword)
        #expect(form.localPassword.isEmpty)
        #expect(form.failureText?.contains("Wait 2 minutes") == true)
        #expect(accountStore.token.value == "synthetic-account")
        await app.prepareToQuit()
    }

    @Test("a lapsed lease uses a fresh grant without the old workspace bearer", arguments: [false, true])
    func lapsedLeaseRelaunch(alreadyGone: Bool) async throws {
        accountStore.token.value = "synthetic-account"
        let moment = Date()
        let old = HostedWorkspaceLease(accountID: try #require(UUID(uuidString: "5b9144b7-3c5f-4425-90e9-11bf3c65521a")),
            localToken: ShellFixtures.madeUpSessionToken, validatedAt: moment.addingTimeInterval(-604_810),
            expiresAt: moment.addingTimeInterval(-10), lastSeen: moment.addingTimeInterval(-60))
        try localStore.save(String(decoding: JSONEncoder().encode(old), as: UTF8.self))
        let (app, _) = model([.init(status: 200, json: #"{"user":\#(user)}"#), grantReply])
        if alreadyGone { owner.script { $0.signOut = { _ in throw ShellFixtures.unauthenticated() } } }
        await app.launch()
        #expect(app.phase == .ready)
        #expect(accountStore.token.value == "synthetic-account")
        let exchange = try #require(workspaceRequests.first)
        #expect(exchange.header("X-Leverage-Owner-Session") == nil)
        await app.prepareToQuit()
    }

    @Test("a mismatched sign-out receipt leaves workspace cleanup pending")
    func mismatchedRevocationReceipt() async {
        accountStore.token.value = "synthetic-account"
        let (app, _) = model([.init(status: 200, json: #"{"user":\#(user)}"#), grantReply, .init(status: 204, json: "")])
        await app.launch()
        owner.script { $0.signOut = { _ in .completed(nil, key: "wrong-key", command: .signIn) } }
        await app.signOut()
        #expect(localStore.token.value != nil)

        let (next, _) = model([.failure(.notConnectedToInternet)])
        owner.script { $0.signOut = { _ in throw LeverageClientError.unexpectedStatus(401) } }
        await next.launch()
        #expect(localStore.token.value != nil)

        let (confirmedGone, _) = model([.failure(.notConnectedToInternet)])
        owner.script { $0.signOut = { _ in throw ShellFixtures.unauthenticated() } }
        await confirmedGone.launch()
        #expect(localStore.token.value == nil)
    }

    @Test("rollback keeps the offline board open and the idle app accounts for its deadline")
    func rollbackKeepsBoardOpen() async throws {
        accountStore.token.value = "synthetic-account"
        let start = Date()
        let clock = (wall: Locked(start), elapsed: Locked(0.0))
        let (app, runtime) = model([.init(status: 200, json: #"{"user":\#(user)}"#), grantReply,
            .failure(.notConnectedToInternet)], interval: .milliseconds(20), clock: clock)
        await app.launch()
        let board = try #require(app.screens)
        clock.wall.value = start.addingTimeInterval(-3600)
        clock.elapsed.value = 60
        #expect(await ShellFixtures.eventually { app.offlineDeadline != nil })
        #expect(app.screens === board)
        #expect(runtime.fakeHelper.stopCount.value == 0)
        #expect(accountStore.token.value == "synthetic-account")
        #expect(workspaceRequests.map { $0.url?.path } == ["/v1/owner/hosted_session"])

        clock.elapsed.value = 604_801
        #expect(await ShellFixtures.eventually { app.phase == .signIn })
        #expect(await ShellFixtures.eventually { runtime.fakeHelper.stopCount.value == 1 })
        #expect(accountStore.token.value == "synthetic-account")
        await app.prepareToQuit()
    }

    @Test("a late request from the previous launch uses that launch's account and workspace responses")
    func requestsStayWithTheirLaunch() async throws {
        accountStore.token.value = "synthetic-account"
        let login = StubURLProtocol.Answer(status: 200, json: #"{"user":\#(user)}"#)
        let (previous, _) = model([login, grantReply], localStatus: 403)
        let (current, _) = model([login, grantReply])

        await previous.launch()
        #expect(previous.signIn?.failure == .wrongOwner)
        #expect(accountRequests.isEmpty)
        #expect(workspaceRequests.isEmpty)
        await previous.prepareToQuit()

        await current.launch()
        #expect(current.isSignedIn)
        #expect(accountRequests.map(\.method) == ["GET", "POST"])
        #expect(workspaceRequests.count == 1)
        await current.prepareToQuit()
    }

    @Test("an offline relaunch after a rollback can sign out the hosted and workspace sessions")
    func signOutAfterRollback() async throws {
        accountStore.token.value = "synthetic-account"
        let start = Date()
        let clock = (wall: Locked(start), elapsed: Locked(0.0))
        let (first, _) = model([.init(status: 200, json: #"{"user":\#(user)}"#), grantReply], clock: clock)
        await first.launch()
        try #require(first.isSignedIn)
        await first.prepareToQuit()
        clock.wall.value = start.addingTimeInterval(-3600)
        let (next, _) = model([.failure(.notConnectedToInternet), .init(status: 204, json: "")], clock: clock)
        await next.launch()
        #expect(next.isSignedIn && next.canSignOut)
        #expect(accountStore.token.value == "synthetic-account")
        #expect(accountRequests.map(\.method) == ["GET"])
        await next.signOut()
        #expect(!next.isSignedIn && !next.canSignOut)
        #expect(localStore.token.value == nil)
        #expect(accountStore.token.value == nil)
        #expect(owner.calls.filter { $0.operation == .signOutOwner }.count == 1)
        #expect(accountRequests.map(\.method) == ["GET", "DELETE"])
    }

    @Test("sign-out clears the hosted session after a forward clock step expires offline access")
    func signOutAfterForwardExpiry() async throws {
        accountStore.token.value = "synthetic-account"
        let start = Date()
        let clock = (wall: Locked(start), elapsed: Locked(0.0))
        let (first, _) = model([.init(status: 200, json: #"{"user":\#(user)}"#), grantReply], clock: clock)
        await first.launch()
        #expect(first.isSignedIn)
        await first.prepareToQuit()

        clock.wall.value = start.addingTimeInterval(604_801)
        clock.elapsed.value = 60
        let (next, _) = model([.failure(.notConnectedToInternet)], clock: clock)
        await next.launch()
        #expect(next.phase == .signIn)
        #expect(accountStore.token.value == "synthetic-account")
        #expect(next.canSignOut)
        await next.signOut()
        #expect(!next.canSignOut)
        #expect(accountStore.token.value == nil)
        #expect(localStore.token.value == nil)
        #expect(next.phase == .signIn)
        #expect(accountRequests.map(\.method) == ["GET", "DELETE"])
        await next.prepareToQuit()
    }

    @Test("online relaunch renews after a clock step without sign-out", arguments: [-3600.0, 3600.0])
    func onlineRelaunchAfterClockStep(step: TimeInterval) async throws {
        accountStore.token.value = "synthetic-account"
        let start = Date()
        let clock = (wall: Locked(start), elapsed: Locked(0.0))
        let replies: [StubURLProtocol.Answer] = [.init(status: 200, json: #"{"user":\#(user)}"#), grantReply]
        let (first, _) = model(replies, clock: clock)
        await first.launch()
        #expect(first.isSignedIn)
        await first.prepareToQuit()

        clock.wall.value = start.addingTimeInterval(60 + step)
        clock.elapsed.value = 60
        let (next, runtime) = model(replies, clock: clock)
        await next.launch()
        #expect(next.isSignedIn)
        #expect(next.offlineDeadline == nil)
        #expect(owner.calls.allSatisfy { $0.operation != .signOutOwner })
        #expect(accountRequests.map(\.method) == ["GET", "POST"])
        let exchange = try #require(workspaceRequests.first)
        #expect(exchange.header("X-Leverage-Owner-Session") == ShellFixtures.madeUpSessionToken)
        let renewed = try JSONDecoder().decode(HostedWorkspaceLease.self, from: Data(#require(localStore.token.value).utf8))
        let account = try #require(runtime.hostedAccount)
        #expect(renewed.validatedAt == clock.wall.value)
        #expect(try account.checkpoint(renewed).1 > 0)
        await next.prepareToQuit()
    }

    @Test("online relaunch replaces an elapsed lease when the Mac wall clock still shows time left")
    func elapsedLeaseAfterClockStep() async throws {
        accountStore.token.value = "synthetic-account"
        let start = Date()
        let clock = (wall: Locked(start), elapsed: Locked(0.0))
        let replies: [StubURLProtocol.Answer] = [.init(status: 200, json: #"{"user":\#(user)}"#), grantReply]
        let (first, _) = model(replies, clock: clock)
        await first.launch()
        #expect(first.isSignedIn)
        await first.prepareToQuit()

        clock.wall.value = start.addingTimeInterval(60)
        clock.elapsed.value = 604_801
        let (next, _) = model(replies, clock: clock)
        _ = StubURLProtocol.session(host: "127.0.0.1", scope: scope) { request, _ in
            guard request.value(forHTTPHeaderField: "X-Leverage-Owner-Session") == nil else {
                return .init(status: 401, json: "{}")
            }
            let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
            let expiry = clock.wall.value.addingTimeInterval(604_800)
            let outcome = ShellFixtures.sessionAnswer(key: key, command: .signIn, expiresAt: expiry)
            return .init(status: 200, body: try! LeverageJSON.encoder().encode(outcome))
        }
        await next.launch()
        #expect(next.isSignedIn)
        #expect(next.offlineDeadline == nil)
        #expect(accountStore.token.value == "synthetic-account")
        #expect(owner.calls.map(\.operation) == [.signOutOwner])
        #expect(accountRequests.map(\.method) == ["GET", "POST"])
        let exchange = try #require(workspaceRequests.first)
        #expect(exchange.header("X-Leverage-Owner-Session") == nil)
        await next.prepareToQuit()
    }

    @Test("a device clock a lease behind the Mac's still opens the workspace on a fresh grant")
    func deviceClockBehindTheMac() async throws {
        accountStore.token.value = "synthetic-account"
        let clock = (wall: Locked(Date()), elapsed: Locked(0.0))
        let replies: [StubURLProtocol.Answer] = [.init(status: 200, json: #"{"user":\#(user)}"#), grantReply]
        let (app, _) = model(replies, clock: clock)
        _ = StubURLProtocol.session(host: "127.0.0.1", scope: scope) { request, _ in
            let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
            // The device API's wall clock is eight days behind the Mac's.
            let expiry = clock.wall.value.addingTimeInterval(-86_400)
            let outcome = ShellFixtures.sessionAnswer(key: key, command: .signIn, expiresAt: expiry)
            return .init(status: 200, body: try! LeverageJSON.encoder().encode(outcome))
        }
        await app.launch()
        #expect(app.isSignedIn)
        await app.prepareToQuit()
    }

    @Test("only confirmed device expiry reopens with a fresh exchange while the Mac lease appears valid",
          arguments: [true, false])
    func deviceExpiryWhileMacLeaseValid(knownExpired: Bool) async throws {
        accountStore.token.value = "synthetic-account"
        let clock = (wall: Locked(Date()), elapsed: Locked(0.0))
        let replies: [StubURLProtocol.Answer] = [.init(status: 200, json: #"{"user":\#(user)}"#), grantReply]
        let (first, _) = model(replies, clock: clock)
        await first.launch()
        #expect(first.isSignedIn)
        await first.prepareToQuit()

        let secondGrant = "lwg_" + String(repeating: "x", count: 43)
        let (next, _) = model(replies + [.init(status: 201, json: #"{"grant":"\#(secondGrant)"}"#)], clock: clock)
        _ = StubURLProtocol.session(host: "127.0.0.1", scope: scope) { request, _ in
            if request.value(forHTTPHeaderField: "X-Leverage-Owner-Session") != nil {
                let code = knownExpired ? "device_session_expired" : "unauthenticated"
                return .init(status: 401, json: #"{"error":{"code":"\#(code)","message":"Sign in again."}}"#)
            }
            let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
            let expiry = clock.wall.value.addingTimeInterval(604_800)
            let outcome = ShellFixtures.sessionAnswer(key: key, command: .signIn, expiresAt: expiry)
            return .init(status: 200, body: try! LeverageJSON.encoder().encode(outcome))
        }
        owner.script { $0.systemHealth = { throw TransportError(code: .workspaceLocked, message: "Lease expired.") } }
        await next.launch()

        #expect(next.isSignedIn == knownExpired)
        #expect(accountStore.token.value == "synthetic-account")
        #expect(accountRequests.map(\.method) == ["GET", "POST", "POST"])
        let exchanges = workspaceRequests
        #expect(exchanges.map { $0.header("Authorization") } == ["Bearer \(Self.grant)", "Bearer \(secondGrant)"])
        let oldBearer = ShellFixtures.madeUpSessionToken
        #expect(exchanges.map { $0.header("X-Leverage-Owner-Session") } == [oldBearer, knownExpired ? nil : oldBearer])
        #expect(owner.calls.filter { $0.operation == .signOutOwner }.count == (knownExpired ? 1 : 0))
        await next.prepareToQuit()
    }

}
