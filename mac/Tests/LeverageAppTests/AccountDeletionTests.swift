import Foundation
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp
@testable import LeverageKit

@MainActor
@Suite("Delete account in Settings", .serialized)
final class AccountDeletionTests {
    private var scope = UUID()
    private let host = "account-deletion-flow.test"
    private var accountRequests: [StubURLProtocol.Recorded] { StubURLProtocol.requests(host: host, scope: scope) }
    private let user = #"{"id":"5b9144b7-3c5f-4425-90e9-11bf3c65521a","email_address":"owner@example.invalid","email_verified":true}"#
    nonisolated private static let grant = "lwg_" + String(repeating: "d", count: 43)
    private let localStore = FakeSessionStore()
    private let accountStore = FakeSessionStore()
    private let owner = FakeOwnerAPI()

    /// A signed-in app whose account service answers the launch check, then `deletion`.
    private func signedIn(deletion: StubURLProtocol.Answer, then later: [StubURLProtocol.Answer] = []) async -> AppModel {
        scope = UUID()
        accountStore.token.value = "synthetic-account"
        let session = StubURLProtocol.session(host: host, scope: scope, answers: [
            .init(status: 200, json: #"{"user":\#(user)}"#),
            .init(status: 201, json: #"{"grant":"\#(Self.grant)"}"#),
            deletion,
        ] + later)
        _ = StubURLProtocol.session(host: "127.0.0.1", scope: scope) { request, _ in
            let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
            let outcome = ShellFixtures.sessionAnswer(key: key, command: .signIn, expiresAt: Date().addingTimeInterval(604_800))
            return .init(status: 200, body: try! LeverageJSON.encoder().encode(outcome))
        }
        let client = HostedSessionClient(session: session, accountEndpoint: URL(string: "https://\(host)/session")!)
        let account = HostedAccountAccess(client: client, sessions: accountStore, leases: localStore)
        owner.script {
            $0.systemHealth = { ShellFixtures.health() }
            $0.signOut = { key in .completed(.object([:]), key: key.value, command: .signOut) }
        }
        let app = AppModel(runtime: FakeAppRuntime(hostedAccount: account), makeOwnerAPI: { [owner] _, _ in owner },
                           networkChanges: { AsyncStream { $0.finish() } })
        await app.launch()
        return app
    }

    @Test("deleting the account signs this Mac out, forgets both sessions and says the account is deleted")
    func deletes() async throws {
        let app = await signedIn(deletion: .init(status: 204, json: ""))
        #expect(app.phase == .ready)
        #expect(app.canDeleteHostedAccount)
        #expect(localStore.token.value != nil)

        try await app.deleteHostedAccount(password: ShellFixtures.madeUpPassword)

        #expect(app.phase == .signIn)
        #expect(!app.canDeleteHostedAccount)
        #expect(!app.canSignOut)
        #expect(app.signIn?.failure == .accountDeleted)
        #expect(app.signIn?.mode == .hosted)
        #expect(accountStore.token.value == nil)
        #expect(localStore.token.value == nil)
        #expect(owner.calls.map(\.operation).last == .signOutOwner)
        let sent = accountRequests
        #expect(sent.map(\.method) == ["GET", "POST", "POST"])
        #expect(sent.map { $0.url?.path } == ["/session", "/workspace_grants", "/account_deletion"])
        #expect(sent.last?.header("Authorization") == "Bearer synthetic-account")
        #expect(StubURLProtocol.requests(host: "127.0.0.1", scope: scope).allSatisfy { $0.body.map {
            !String(decoding: $0, as: UTF8.self).contains(ShellFixtures.madeUpPassword)
        } ?? true })
    }

    @Test("a wrong password changes nothing on this Mac")
    func wrongPassword() async throws {
        let app = await signedIn(deletion: .init(status: 403, json: #"{"error":"Check your password."}"#))
        let lease = localStore.token.value
        await #expect(throws: HostedSessionError.passwordRejected) {
            try await app.deleteHostedAccount(password: "not-the-password")
        }
        #expect(app.phase == .ready)
        #expect(accountStore.token.value == "synthetic-account")
        #expect(localStore.token.value == lease)
        #expect(!owner.calls.contains { $0.operation == .signOutOwner })
    }

    @Test("the last admin keeps this Mac signed in and the sheet says to make another admin first")
    func lastAdmin() async throws {
        let app = await signedIn(deletion: .init(status: 403,
            json: #"{"error":"You are the only admin. Make another account an admin before deleting yours.","code":"last_admin"}"#))
        let model = AccountDeletionModel(delete: { try await app.deleteHostedAccount(password: $0) })
        model.password = ShellFixtures.madeUpPassword
        model.understood = true
        await model.submit()
        #expect(model.failure == .lastAdmin)
        #expect(AccountSettingsCopy.lastAdmin.text == "You are the only admin. Make another account an admin before deleting yours.")
        #expect(app.phase == .ready)
        #expect(accountStore.token.value == "synthetic-account")
    }

    @Test("a running subscription keeps this Mac signed in and the sheet says to cancel it first")
    func subscriptionRunning() async throws {
        let app = await signedIn(deletion: .init(status: 409,
            json: #"{"error":"Your Leverage subscription is still running.","code":"subscription_running"}"#))
        let lease = localStore.token.value
        let model = AccountDeletionModel(delete: { try await app.deleteHostedAccount(password: $0) })
        model.password = ShellFixtures.madeUpPassword
        model.understood = true
        await model.submit()
        #expect(model.failure == .subscriptionRunning)
        #expect(model.failureText == "Your Leverage subscription is still running.")
        #expect(AccountSettingsCopy.subscriptionRunning.text.contains("Cancel subscription"))
        #expect(app.phase == .ready)
        #expect(app.canDeleteHostedAccount)
        #expect(accountStore.token.value == "synthetic-account")
        #expect(localStore.token.value == lease)
        #expect(!owner.calls.contains { $0.operation == .signOutOwner })
    }

    // Finding 1 of the seventh review of #301, in the app: the owner signs
    // out while the deletion is on its way and signs in to the same
    // account again; the confirmation ends that second session too.
    @Test("a deletion confirmed after the owner signed in to the same account again ends that session too")
    func confirmedAfterSigningInAgain() async throws {
        let hold = DispatchSemaphore(value: 0)
        let app = await signedIn(deletion: StubURLProtocol.Answer(status: 204, json: "").held(until: hold), then: [
            .init(status: 204, json: ""),
            .init(status: 201, json: #"{"token":"synthetic-account-again","user":\#(user)}"#),
            .init(status: 201, json: #"{"grant":"\#(Self.grant)"}"#),
        ])
        let deletion = Task { try await app.deleteHostedAccount(password: ShellFixtures.madeUpPassword) }
        #expect(await ShellFixtures.eventually { self.accountRequests.contains { $0.url?.path == "/account_deletion" } })

        await app.signOut()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        await form.submit()
        #expect(app.phase == .ready)
        #expect(accountStore.token.value == "synthetic-account-again")

        hold.signal()
        try await deletion.value
        #expect(app.phase == .signIn, "the second session is the deleted account's")
        #expect(app.signIn?.failure == .accountDeleted)
        #expect(accountStore.token.value == nil)
        #expect(await ShellFixtures.eventually { self.localStore.token.value == nil })
    }

    // Finding 5 of the eighth review of #301: the session ends before the
    // confirmation comes, and the owner is still at Sign in when it does.
    @Test("a deletion confirmed after the session ended, with the owner still at Sign in, says there that the account is deleted")
    func confirmedAtSignIn() async throws {
        let hold = DispatchSemaphore(value: 0)
        let app = await signedIn(deletion: StubURLProtocol.Answer(status: 204, json: "").held(until: hold), then: [
            .init(status: 204, json: ""),
        ])
        let deletion = Task { try await app.deleteHostedAccount(password: ShellFixtures.madeUpPassword) }
        #expect(await ShellFixtures.eventually { self.accountRequests.contains { $0.url?.path == "/account_deletion" } })
        await app.signOut()
        #expect(app.phase == .signIn)
        #expect(app.signIn?.failure != .accountDeleted)

        hold.signal()
        try await deletion.value
        #expect(app.phase == .signIn)
        #expect(app.signIn?.failure == .accountDeleted)
    }

    // Finding 8 of ADR 0041: a late confirmation tells the owner at Sign in
    // that the account is deleted without erasing what they typed.
    @Test("a deletion confirmed while the owner types at Sign in keeps the fields and the mode, and says the account is deleted")
    func confirmedWhileTyping() async throws {
        let hold = DispatchSemaphore(value: 0)
        let app = await signedIn(deletion: StubURLProtocol.Answer(status: 204, json: "").held(until: hold), then: [
            .init(status: 204, json: ""),
        ])
        let deletion = Task { try await app.deleteHostedAccount(password: ShellFixtures.madeUpPassword) }
        #expect(await ShellFixtures.eventually { self.accountRequests.contains { $0.url?.path == "/account_deletion" } })
        await app.signOut()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        form.beginRegistration()
        #expect(form.mode == .hostedRegistration)

        hold.signal()
        try await deletion.value
        #expect(app.signIn === form)
        #expect(form.mode == .hostedRegistration)
        #expect(form.email == ShellFixtures.madeUpEmail)
        #expect(form.password == ShellFixtures.madeUpPassword)
        #expect(form.state == .idle)
        #expect(form.canSubmit)
        #expect(form.notice == .accountDeleted)
        #expect(form.failure == .accountDeleted)
    }

    @Test("the next submission clears the deletion notice: a registration that reaches Check email no longer says the account is deleted")
    func noticeClearedBySubmission() async throws {
        let hold = DispatchSemaphore(value: 0)
        let app = await signedIn(deletion: StubURLProtocol.Answer(status: 204, json: "").held(until: hold), then: [
            .init(status: 204, json: ""),
            .init(status: 202, json: #"{"message":"Check your email to verify your account."}"#),
        ])
        let deletion = Task { try await app.deleteHostedAccount(password: ShellFixtures.madeUpPassword) }
        #expect(await ShellFixtures.eventually { self.accountRequests.contains { $0.url?.path == "/account_deletion" } })
        await app.signOut()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = "made-up long passphrase"
        form.beginRegistration()

        hold.signal()
        try await deletion.value
        #expect(form.failure == .accountDeleted)

        await form.submit()
        #expect(accountRequests.last?.url?.path == "/registration")
        #expect(form.mode == .checkEmail)
        #expect(form.notice == nil)
        #expect(form.failure == nil)
        #expect(form.failureText == nil)
    }

    @Test("a deletion confirmed while a sign-in is in progress leaves it busy, says the account is deleted, and the sign-in's own answer follows")
    func confirmedWhileSigningIn() async throws {
        let hold = DispatchSemaphore(value: 0)
        let signingIn = DispatchSemaphore(value: 0)
        let app = await signedIn(deletion: StubURLProtocol.Answer(status: 204, json: "").held(until: hold), then: [
            .init(status: 204, json: ""),
            StubURLProtocol.Answer(status: 401, json: #"{"error":"Check your email and password, and verify your email before signing in."}"#).held(until: signingIn),
        ])
        let deletion = Task { try await app.deleteHostedAccount(password: ShellFixtures.madeUpPassword) }
        #expect(await ShellFixtures.eventually { self.accountRequests.contains { $0.url?.path == "/account_deletion" } })
        await app.signOut()
        let form = try #require(app.signIn)
        form.email = ShellFixtures.madeUpEmail
        form.password = ShellFixtures.madeUpPassword
        let submission = Task { await form.submit() }
        #expect(await ShellFixtures.eventually { self.accountRequests.contains { $0.method == "POST" && $0.url?.path == "/session" } })
        #expect(form.isBusy)

        hold.signal()
        try await deletion.value
        #expect(app.signIn === form)
        #expect(form.mode == .hosted)
        #expect(form.email == ShellFixtures.madeUpEmail)
        #expect(form.password == ShellFixtures.madeUpPassword)
        #expect(form.isBusy)
        #expect(form.notice == .accountDeleted)
        #expect(form.failure == .accountDeleted)

        signingIn.signal()
        await submission.value
        #expect(form.notice == nil)
        #expect(form.failure == .hostedCredentialsRejected)
    }

    @Test("an ended sign-in locks the workspace as a refused check does, without saying the account is deleted")
    func sessionEnded() async throws {
        let app = await signedIn(deletion: .init(status: 401, json: #"{"error":"Sign in to Leverage again."}"#))
        await #expect(throws: HostedSessionError.rejected) {
            try await app.deleteHostedAccount(password: ShellFixtures.madeUpPassword)
        }
        #expect(app.phase == .signIn)
        #expect(app.signIn?.failure == .hostedRejected)
        #expect(accountStore.token.value == nil)
        #expect(await ShellFixtures.eventually { self.localStore.token.value == nil })
    }

    @Test("the sheet deletes only with a password and a confirmation, and offers export first when it can")
    func sheetModel() async {
        let passwords = Locked<[String]>([])
        let exports = Locked(0)
        let model = AccountDeletionModel(delete: { passwords.value.append($0) }, export: { exports.value += 1 })
        #expect(model.canExport)
        #expect(!model.canDelete)
        model.password = "made-up"
        #expect(!model.canDelete)
        model.understood = true
        #expect(model.canDelete)
        await model.exportWorkspace()
        #expect(exports.value == 1)
        await model.submit()
        #expect(passwords.value == ["made-up"])
        #expect(model.password.isEmpty)
        #expect(model.state == .deleted)
        #expect(!model.canDelete)
        #expect(!AccountDeletionModel(delete: { _ in }).canExport)
    }

    @Test("each refusal has its own line", arguments: [
        (HostedSessionError.passwordRejected, AccountSettingsCopy.wrongPassword),
        (HostedSessionError.rejected, AccountSettingsCopy.signedOut),
        (HostedSessionError.rateLimited, AccountSettingsCopy.rateLimited),
        (HostedSessionError.subscriptionRunning(message: nil), AccountSettingsCopy.subscriptionRunning),
        (HostedSessionError.billingUnavailable, AccountSettingsCopy.billingUnavailable),
        (HostedSessionError.unavailable, AccountSettingsCopy.unconfirmed),
        (HostedSessionError.invalidResponse, AccountSettingsCopy.unconfirmed),
    ])
    func refusals(error: HostedSessionError, line: AccountSettingsCopy) async {
        let model = AccountDeletionModel(delete: { _ in throw error })
        model.password = "made-up"
        model.understood = true
        await model.submit()
        #expect(model.failure == line)
        #expect(model.failureText == line.text)
        #expect(model.password.isEmpty)
        #expect(!model.canDelete)
        model.password = "again"
        #expect(model.canDelete)
    }

    // FR-086: the service's refusal names the billing portal route, which
    // the app's own line does not, so the sheet shows the service's words.
    @Test("a running-subscription refusal with the service's message shows that message, keeping its line")
    func serviceMessage() async {
        let shown = "Made-up: open Stripe's billing portal from the web."
        let model = AccountDeletionModel(delete: { _ in throw HostedSessionError.subscriptionRunning(message: shown) })
        model.password = "made-up"
        model.understood = true
        await model.submit()
        #expect(model.failure == .subscriptionRunning)
        #expect(model.failureText == shown)
    }

    @Test("the account section and the sheet draw", arguments: [false, true])
    func render(withExport: Bool) {
        let export: (@MainActor () async -> Void)? = withExport ? { @MainActor in } : nil
        let model = AccountDeletionModel(delete: { _ in }, export: export)
        #expect(AgentFixtures.draws(AccountDeletionSheet(model: model, close: {}), width: 440, height: 420))
        #expect(AgentFixtures.draws(AccountSettingsView(makeDeletion: { model }), width: 460, height: 120))
    }
}
