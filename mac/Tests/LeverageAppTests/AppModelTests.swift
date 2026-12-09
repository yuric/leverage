import AppKit
import Foundation
@testable import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

/// A server supervisor whose `start()` is still working until the test
/// lets it finish, so the screens in between can be seen.
private final class SlowServer: ServerSupervising, @unchecked Sendable {
    let midway = Locked(ServerState.dockerStarting)
    let finish = Locked<ServerState?>(nil)
    let starts = Locked(0)

    func state() async -> ServerState { finish.value ?? midway.value }

    func start() async -> ServerState {
        starts.update { $0 += 1 }
        while true {
            if let done = finish.value { return done }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
}

/// A helper supervisor that keeps the issuer it was started with.
private final class RecordingHelper: HelperSupervising, @unchecked Sendable {
    let issuer = Locked<(any HelperTokenIssuing)?>(nil)

    func state() async -> HelperState { .running }

    func start(apiBaseURL: URL, issuer: any HelperTokenIssuing) async -> HelperState {
        self.issuer.value = issuer
        return .running
    }

    func tryAgain() async -> HelperState { .running }
    func stop() async {}
    func send(_ message: LocalHelperMessage) async throws {}
}

private struct RecordingRuntime: AppRuntime {
    let server: any ServerSupervising = FakeAppRuntime().fakeServer
    let helper: any HelperSupervising
    let sessions: any SessionStoring
}

private struct SlowRuntime: AppRuntime {
    let server: any ServerSupervising
    let helper: any HelperSupervising = FakeAppRuntime().fakeHelper
    let sessions: any SessionStoring = FakeAppRuntime().fakeSessions
}

@MainActor
@Suite("AppModel: launch")
struct AppModelLaunchTests {
    @Test("a new installation, with the server running, shows Create your sign-in")
    func newInstallation() async {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: false)
        let model = rig.makeModel()

        await model.start()

        #expect(model.phase == .createSignIn)
        #expect(model.signIn?.mode == .create)
        #expect(model.screens == nil)
        #expect(!model.isSignedIn)
        #expect(rig.runtime.fakeServer.startCount.value == 1)
        #expect(rig.factoryCalls.value == [FactoryCall(url: ShellFixtures.apiURL, token: nil)])
        #expect(rig.runtime.fakeHelper.starts.value.isEmpty)
    }

    @Test("launch starts the app once, however often the window appears")
    func launchOnce() async {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        let model = rig.makeModel()

        await model.launch()
        await model.launch()

        #expect(rig.runtime.fakeServer.startCount.value == 1)
        #expect(model.phase == .signIn)
    }

    @Test("an installation that has an owner shows Sign in")
    func existingOwner() async {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        let model = rig.makeModel()

        await model.start()

        #expect(model.phase == .signIn)
        #expect(model.signIn?.mode == .signIn)
    }

    @Test("a kept session that the server still accepts goes straight to the app, and the helper starts")
    func keptSession() async {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        rig.runtime.fakeSessions.token.value = "stored-made-up-token"
        let model = rig.makeModel()

        await model.start()

        #expect(model.phase == .ready)
        #expect(model.isSignedIn)
        #expect(model.signIn == nil)
        #expect(model.screens != nil)
        #expect(rig.factoryCalls.value.contains(FactoryCall(url: ShellFixtures.apiURL, token: "stored-made-up-token")))
        #expect(await ShellFixtures.eventually { rig.runtime.fakeHelper.starts.value == [ShellFixtures.apiURL] })
        // The setup read is not needed when the session works.
        #expect(!rig.owner.calls.map(\.operation).contains(.getSetupState))
    }

    @Test("a kept session the server refuses is forgotten, and Sign in shows (MA-6)")
    func keptSessionRefused() async {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        rig.owner.script { $0.systemHealth = { throw ShellFixtures.unauthenticated() } }
        rig.runtime.fakeSessions.token.value = "stored-made-up-token"
        let model = rig.makeModel()

        await model.start()

        #expect(model.phase == .signIn)
        #expect(rig.runtime.fakeSessions.token.value == nil)
        #expect(rig.runtime.fakeHelper.starts.value.isEmpty)
    }

    @Test("a kept session is not forgotten just because the server cannot be reached")
    func keptSessionUnreachable() async {
        let rig = ShellRig()
        rig.owner.script { $0.systemHealth = { throw URLError(.cannotConnectToHost) } }
        rig.runtime.fakeSessions.token.value = "stored-made-up-token"
        let model = rig.makeModel()

        await model.start()

        #expect(model.phase == .cannotReachServer)
        #expect(rig.runtime.fakeSessions.token.value == "stored-made-up-token")
    }

    @Test("when the setup read cannot reach the server, the app says so instead of showing a form")
    func setupUnreachable() async {
        let rig = ShellRig()
        rig.owner.script { $0.setupState = { throw URLError(.timedOut) } }
        let model = rig.makeModel()

        await model.start()

        #expect(model.phase == .cannotReachServer)
    }

    @Test("Check again after the server could not be reached asks the server to start again, and goes on when it answers")
    func checkAgainRestartsServer() async {
        let rig = ShellRig()
        let answering = Locked(false)
        rig.owner.script {
            $0.setupState = {
                if answering.value { return SetupState(ownerExists: true) }
                throw URLError(.cannotConnectToHost)
            }
        }
        let model = rig.makeModel()
        await model.start()
        #expect(model.phase == .cannotReachServer)

        answering.value = true
        await model.checkAgain()

        #expect(rig.runtime.fakeServer.startCount.value == 2)
        #expect(model.phase == .signIn)
    }


    @Test("a session store that cannot be read means Sign in, not a stop (MA-7)")
    func storeUnreadable() async {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        rig.runtime.fakeSessions.failure.value = URLError(.cannotOpenFile)
        let model = rig.makeModel()

        await model.start()

        #expect(model.phase == .signIn)
    }

    @Test("each state the server can end in has its own screen")
    func serverStates() async {
        let table: [(ServerState, AppModel.Phase)] = [
            (.dockerMissing, .dockerMissing),
            (.dockerStarting, .dockerStarting),
            (.dockerNotStarting, .dockerNotStarting),
            (.imageMissing, .imageMissing),
            (.failed(reason: "made-up reason for the log"), .serverFailed),
            (.notStarted, .servicesUnavailable),
            (.databasePasswordsMissing, .databasePasswordsMissing),
            (.starting, .serverFailed),
        ]
        for (state, phase) in table {
            let rig = ShellRig()
            rig.runtime.fakeServer.afterStart.value = state
            let model = rig.makeModel()
            await model.start()
            #expect(model.phase == phase, "server \(state)")
            #expect(model.signIn == nil)
            #expect(rig.owner.calls.isEmpty, "server \(state)")
        }
    }

    @Test("the start-up screens say where the reason is, and only Docker's own screens send the owner to Docker")
    func startupSentences() {
        #expect(!ShellCopy.servicesUnavailableBody.text.contains("Docker"))
        #expect(!ShellCopy.servicesUnavailableTitle.text.isEmpty)
        #expect(ShellCopy.servicesUnavailableBody.text.contains("logs/app.log"))
        #if LEVERAGE_PUBLIC_RELEASE
        // The public build runs no Docker: its screens never send the owner there.
        #expect(ShellCopy.serverFailedBody.text.contains("logs/native-workspace.log"))
        #expect(!ShellCopy.serverFailedBody.text.contains("Docker"))
        #expect(!ShellCopy.cannotReachBody.text.contains("Docker"))
        #else
        #expect(ShellCopy.serverFailedBody.text.contains("logs/app.log"))
        #endif
        // The database is safe in Docker; the screen sends the owner to the recovery, not to Docker Desktop.
        #expect(ShellCopy.databasePasswordsMissingBody.text.contains("DEPLOY.md"))
        #expect(!ShellCopy.databasePasswordsMissingBody.text.contains("Docker Desktop"))
    }

    @Test("while Docker Desktop is starting the window says so, then moves on when it has")
    func showsDockerStarting() async {
        let server = SlowServer()
        let model = AppModel(
            runtime: SlowRuntime(server: server), makeOwnerAPI: { _, _ in FakeOwnerAPI() },
            pollInterval: .milliseconds(2))

        let launch = Task { await model.start() }
        #expect(await ShellFixtures.eventually { model.phase == .dockerStarting })

        server.finish.value = .dockerNotStarting
        await launch.value
        #expect(model.phase == .dockerNotStarting)
    }

    @Test("Check again starts the server again and carries on when it now runs")
    func checkAgain() async {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        rig.runtime.fakeServer.afterStart.value = .dockerMissing
        let model = rig.makeModel()
        await model.start()
        #expect(model.phase == .dockerMissing)

        rig.runtime.fakeServer.afterStart.value = .running(apiBaseURL: ShellFixtures.apiURL)
        await model.checkAgain()

        #expect(model.phase == .signIn)
        #expect(rig.runtime.fakeServer.startCount.value == 2)
    }
}

@MainActor
@Suite("AppModel: the session")
struct AppModelSessionTests {
    private func signedInRig() async -> (ShellRig, AppModel) {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        let model = rig.makeModel()
        await model.start()
        model.signIn?.email = ShellFixtures.madeUpEmail
        model.signIn?.password = ShellFixtures.madeUpPassword
        await model.signIn?.submit()
        return (rig, model)
    }

    @Test("signing in keeps the token, shows the app and starts the helper with the owner's session")
    func signInSucceeds() async {
        let (rig, model) = await signedInRig()

        #expect(model.phase == .ready)
        #expect(model.signIn == nil)
        #expect(rig.runtime.fakeSessions.token.value == ShellFixtures.madeUpSessionToken)
        #expect(rig.factoryCalls.value.last == FactoryCall(url: ShellFixtures.apiURL, token: ShellFixtures.madeUpSessionToken))
        #expect(await ShellFixtures.eventually { rig.runtime.fakeHelper.starts.value == [ShellFixtures.apiURL] })
    }

    @Test("the health line is built with the server, so a server that does not answer offers Try again, which starts it")
    func healthLineHasTheServer() async throws {
        let (rig, model) = await signedInRig()
        let answering = Locked(false)
        rig.owner.script {
            $0.systemHealth = {
                if answering.value { return ShellFixtures.health() }
                throw URLError(.cannotConnectToHost)
            }
        }
        let health = try #require(model.screens?.health)
        await health.refresh()
        #expect(health.status == .unreachable)
        #expect(health.offersTryAgain)

        let before = rig.runtime.fakeServer.startCount.value
        answering.value = true
        await health.tryAgain()

        #expect(rig.runtime.fakeServer.startCount.value == before + 1)
        #expect(health.status == .running)
    }

    @Test("a session that cannot be kept still works until the app is closed")
    func saveFails() async {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        let model = rig.makeModel()
        await model.start()
        rig.runtime.fakeSessions.failure.value = URLError(.cannotWriteToFile)
        model.signIn?.email = ShellFixtures.madeUpEmail
        model.signIn?.password = ShellFixtures.madeUpPassword

        await model.signIn?.submit()

        #expect(model.phase == .ready)
    }

    @Test("the helper is started with an issuer that reaches issue_helper_token, and nothing else holds the token")
    func helperIssuer() async {
        let owner = FakeOwnerAPI()
        owner.script {
            $0.setupState = { SetupState(ownerExists: true) }
            $0.systemHealth = { ShellFixtures.health() }
            $0.issueHelperToken = { name, key in
                .completed(
                    .shown(HelperTokenIssued(helperID: UUID(), helperToken: "made-up-helper-token")),
                    key: key.value, command: .issueHelperToken)
            }
        }
        let helper = RecordingHelper()
        let sessions = FakeAppRuntime().fakeSessions
        sessions.token.value = "stored-made-up-token"
        let model = AppModel(
            runtime: RecordingRuntime(helper: helper, sessions: sessions), makeOwnerAPI: { _, _ in owner },
            pollInterval: .milliseconds(5))

        await model.start()
        #expect(await ShellFixtures.eventually { helper.issuer.value != nil })

        let token = try? await helper.issuer.value?.issueHelperToken(name: "This Mac", idempotencyKey: "made-up-key")
        #expect(token == "made-up-helper-token")
        #expect(owner.calls.last?.operation == .issueHelperToken)
        #expect(owner.calls.last?.body?["name"] == .string("This Mac"))
        #expect(owner.calls.last?.key?.value == "made-up-key")
    }

    @Test("Sign out ends the session on the server, forgets it here, stops the helper and shows Sign in")
    func signOut() async {
        let (rig, model) = await signedInRig()
        let feed = model.screens?.feed

        await model.signOut()

        #expect(rig.owner.calls.contains { $0.operation == .signOutOwner && $0.key != nil })
        #expect(rig.runtime.fakeSessions.token.value == nil)
        #expect(await ShellFixtures.eventually { rig.runtime.fakeHelper.stopCount.value == 1 })
        #expect(model.phase == .signIn)
        #expect(model.signIn?.mode == .signIn)
        #expect(model.screens == nil)
        #expect(feed?.connection == .idle)
    }

    @Test("a replacement session starts its helper after the signed-out session finishes stopping")
    func replacementHelperWaitsForSignOut() async throws {
        let (rig, model) = await signedInRig()
        let helper = rig.runtime.fakeHelper
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        helper.nextStopGate.value = gate

        await model.signOut()
        try #require(await ShellFixtures.eventually { helper.stopCount.value == 1 })
        let signIn = try #require(model.signIn)
        signIn.email = ShellFixtures.madeUpEmail
        signIn.password = ShellFixtures.madeUpPassword
        await signIn.submit()
        #expect(model.isSignedIn)
        #expect(await !ShellFixtures.eventually(timeout: .milliseconds(100)) { helper.starts.value.count > 1 })

        release.finish()
        try #require(await ShellFixtures.eventually { helper.starts.value.count == 2 && helper.current.value == .running })
        await model.prepareToQuit()
        #expect(helper.stopCount.value == 2)
        #expect(helper.current.value == .stopped)
    }

    @Test("quitting while sign-out is stopping the helper waits for that stop")
    func quitDuringSignOut() async throws {
        let (rig, model) = await signedInRig()
        let helper = rig.runtime.fakeHelper
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        helper.nextStopGate.value = gate

        await model.signOut()
        try #require(await ShellFixtures.eventually { helper.stopCount.value == 1 })
        let quitFinished = Locked(false)
        let quit = Task {
            await model.prepareToQuit()
            quitFinished.value = true
        }
        #expect(await !ShellFixtures.eventually(timeout: .milliseconds(100)) {
            quitFinished.value || helper.stopCount.value > 1
        })
        release.finish()
        await quit.value
        #expect(helper.stopCount.value == 1)
        #expect(helper.current.value == .stopped)
    }

    @Test("Sign out signs out here even when the server cannot be asked")
    func signOutOffline() async {
        let (rig, model) = await signedInRig()
        rig.owner.script { $0.signOut = { _ in throw URLError(.notConnectedToInternet) } }

        await model.signOut()

        #expect(rig.runtime.fakeSessions.token.value == nil)
        #expect(model.phase == .signIn)
    }

    @Test("a 401 from any call on any screen returns the app to Sign in, once (MA-6)")
    func unauthenticatedAnywhere() async {
        let (rig, model) = await signedInRig()
        rig.owner.script { $0.board = { throw ShellFixtures.unauthenticated() } }
        let owner = try! #require(model.screens?.owner)

        await #expect(throws: TransportError.self) { _ = try await owner.board() }

        #expect(model.phase == .signIn)
        #expect(model.signIn?.mode == .signIn)
        #expect(rig.runtime.fakeSessions.token.value == nil)
        #expect(await ShellFixtures.eventually { rig.runtime.fakeHelper.stopCount.value == 1 })

        // A stale call finishing later changes nothing.
        await #expect(throws: TransportError.self) { _ = try await owner.board() }
        #expect(model.phase == .signIn)
        try? await Task.sleep(for: .milliseconds(20))
        #expect(rig.runtime.fakeHelper.stopCount.value == 1)
    }

    @Test("any other failure of a call is passed on and leaves the session alone")
    func otherFailuresPassThrough() async {
        let (rig, model) = await signedInRig()
        rig.owner.script { $0.board = { throw URLError(.timedOut) } }
        let owner = try! #require(model.screens?.owner)

        await #expect(throws: URLError.self) { _ = try await owner.board() }

        #expect(model.phase == .ready)
        #expect(rig.runtime.fakeSessions.token.value == ShellFixtures.madeUpSessionToken)
    }

    @Test("quitting stops the helper and the events tail, once however often it is asked")
    func quit() async {
        let (rig, model) = await signedInRig()

        await model.prepareToQuit()
        await model.prepareToQuit()

        #expect(rig.runtime.fakeHelper.stopCount.value == 1)
        #expect(model.screens?.feed.connection ?? .idle == .idle)
        // The owner stays signed in for the next launch.
        #expect(rig.runtime.fakeSessions.token.value == ShellFixtures.madeUpSessionToken)
    }

    @Test("bundledSourceUpdate returns nil when updateCheck environment key is off")
    func bundledSourceUpdateDisabledByEnvironmentKey() async throws {
        #expect(EnvironmentKeys.updateCheck == "LEVERAGE_UPDATE_CHECK")
        let update = try await AppModel.bundledSourceUpdate(
            environment: [EnvironmentKeys.updateCheck: "off"]
        )
        #expect(update == nil)
    }
}

@MainActor
@Suite("AppDelegate")
struct AppDelegateTests {
    @Test("closing the window does not quit the app (PK-8)")
    func staysRunning() {
        #expect(AppDelegate().applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared) == false)
    }

    @Test("clicking the Dock icon with no window open opens the window; with one open it does nothing")
    func reopens() {
        let delegate = AppDelegate()
        let opened = Locked(0)
        delegate.openMainWindow = { opened.update { $0 += 1 } }

        let handledA = delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: false)
        #expect(opened.value == 1)
        #expect(handledA == false)

        _ = delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: true)
        #expect(opened.value == 1)
    }

    @Test("quitting with nothing to wait for quits at once")
    func quitsAtOnce() {
        let delegate = AppDelegate()
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateNow)
    }

    @Test("quitting waits for the helper to stop, then replies that the app may quit")
    func quitsLater() async {
        let delegate = AppDelegate()
        let finished = Locked(false)
        let replies = Locked<[Bool]>([])
        delegate.terminationWork = { try? await Task.sleep(for: .milliseconds(20)); finished.value = true }
        delegate.replyToTermination = { allow in replies.update { $0.append(allow) } }

        let answer = delegate.applicationShouldTerminate(NSApplication.shared)

        #expect(answer == .terminateLater)
        #expect(replies.value.isEmpty)
        #expect(await ShellFixtures.eventually { replies.value == [true] })
        #expect(finished.value)
    }
}

private struct ReleaseTestRuntime: AppRuntime {
    let releaseGate: ReleaseGate?
    var startupServer: (any ServerSupervising)? = nil
    let services = FakeAppRuntime()
    var server: any ServerSupervising { startupServer ?? services.fakeServer }
    var helper: any HelperSupervising { services.fakeHelper }
    var sessions: any SessionStoring { services.sessions }
}

@MainActor
struct ReleaseStartupTests {
    @Test func overlappingRetryDoesNotRestartAndLaterRetryEnforcesWithdrawal() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let build = "00000000-0000-4000-8000-000000000001"
        let fetches = Locked(0)
        let gate = ReleaseGate(buildID: build, folder: folder, fetch: {
            let revision = fetches.update { count in count += 1; return count }
            let status = revision == 1 ? "candidate" : "withdrawn"
            return Data("""
            {"format":1,"revision":\(revision),"minimum_safe_sequence":1,"latest_approved":null,"builds":[
              {"id":"\(build)","sequence":1,"version":"0.1.0","status":"\(status)"}
            ]}
            """.utf8)
        })
        let server = SlowServer()
        server.midway.value = .dockerMissing
        let runtime = ReleaseTestRuntime(releaseGate: gate, startupServer: server)
        let model = AppModel(runtime: runtime, makeOwnerAPI: { _, _ in FakeOwnerAPI() }, pollInterval: .milliseconds(5))
        let first = Task { await model.start() }
        defer { server.finish.value = .dockerMissing }
        try #require(await ShellFixtures.eventually { model.phase == .dockerMissing && server.starts.value == 1 })

        await model.checkAgain()
        #expect(fetches.value == 1)
        #expect(server.starts.value == 1)
        #expect(model.phase == .dockerMissing)

        server.finish.value = .dockerMissing
        await first.value
        await model.checkAgain()
        #expect(fetches.value == 2)
        #expect(server.starts.value == 1)
        #expect(model.phase == .releaseBlocked(.updateRequired(replacement: nil)))
    }

    @Test func missingReleaseStopsBeforeDockerOrWorkspaceSignIn() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate = ReleaseGate(buildID: "", folder: folder, fetch: { Data("{}".utf8) })
        let runtime = ReleaseTestRuntime(releaseGate: gate)
        let model = AppModel(runtime: runtime, makeOwnerAPI: { _, _ in FakeOwnerAPI() })
        await model.launch()
        #expect(model.phase == .releaseBlocked(.unavailable))
        #expect(runtime.services.fakeServer.startCount.value == 0)
        #expect(model.screens == nil)
    }
}
