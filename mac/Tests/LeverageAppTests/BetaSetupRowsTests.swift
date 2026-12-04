import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

private typealias Fixtures = AgentFixtures

/// "See, correct, retry or abandon" (beta setup PRD, section 5): the Credentials screen and the Add
/// credential pop-up are drawn in a window and driven with real clicks and keys. The Credentials tests
/// host `CredentialsView` itself, so a row's button reaches the real sheet, which talks to a fake owner.
@MainActor
@Suite("Beta setup rows")
struct BetaSetupRowsTests {
    private let credentialID = UUID(uuidString: "a1a1a1a1-a1a1-41a1-81a1-a1a1a1a1a1a1")!
    private let requestID = UUID(uuidString: "b2b2b2b2-b2b2-42b2-82b2-b2b2b2b2b2b2")!
    private let installRequestID = UUID(uuidString: "c3c3c3c3-c3c3-43c3-83c3-c3c3c3c3c3c3")!
    private let offer = InstallOffer(
        installable: true, what: "Claude Code", sourceURL: URL(string: "https://example.invalid/install.sh"))

    // MARK: the unfinished login in Credentials

    private struct Screen {
        let rig: ShellRig
        let context: ScreenContext
        let host: BetaSetupHost
    }

    /// The real Credentials screen over a fake owner that lists `login` as unfinished.
    private func screen(_ login: PendingLogin) async throws -> Screen {
        let rig = ShellRig()
        let added = UUID(uuidString: "f6f6f6f6-f6f6-46f6-86f6-f6f6f6f6f6f6")!
        let followed = login.helperRequestID ?? requestID
        rig.owner.script {
            $0.credentials = { CredentialsList(credentials: [], pendingLogins: [login], asOfSeq: 1) }
            $0.renameCredential = { _, _, key in Fixtures.plain(.renameCredential, key: key) }
            $0.removeCredential = { _, key in Fixtures.plain(.removeCredential, key: key) }
            $0.addCredential = { request, key in
                .completed(AddCredentialResult(credentialID: request.credentialID, helperRequestID: added), key: key.value, command: .addCredential)
            }
            $0.helperRequest = { id, _, _ in
                Fixtures.request(
                    id, state: .finished,
                    progress: [
                        Fixtures.progress(.toolInstalled, .passed), Fixtures.progress(.signedIn, .passed),
                        Fixtures.progress(.testPrompt, .passed),
                    ], result: Fixtures.finished(), updated: id == followed ? 3 : 4)
            }
        }
        let context = ScreenContext(
            owner: rig.owner, feed: EventFeed(owner: rig.owner),
            health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
        let host = BetaSetupHost(CredentialsView().environment(context), width: 900, height: 360)
        try #require(await host.waitToShow("Unfinished logins", timeout: .seconds(15)))
        return Screen(rig: rig, context: context, host: host)
    }

    private func pending(_ state: PendingLogin.State, request: UUID? = nil) -> PendingLogin {
        PendingLogin(id: credentialID, provider: .claude, name: "Quartz", helperRequestID: request, state: state)
    }

    nonisolated private static let states: [(PendingLogin.State, String, Bool)] = [
        (.failed, "Setup failed", false), (.interrupted, "Setup interrupted", false),
        (.checking, "Checking", true), (.waitingForInstall, "Waiting for installation", true),
        (.waitingForSignIn, "Waiting for sign-in", true),
    ]

    @Test("an unfinished login shows its name, provider and setup state, with Resume only while it can be followed",
          arguments: states)
    func unfinishedRow(state: PendingLogin.State, line: String, ongoing: Bool) async throws {
        let screen = try await screen(pending(state, request: requestID))
        defer { screen.host.close() }
        let host = screen.host
        #expect(try host.shows("Quartz"))
        #expect(try host.shows("Claude"))
        #expect(try host.shows(line), "the state \(state) reads \(line)")
        #expect(try host.shows("Retry"))
        #expect(try host.shows("Edit name"))
        #expect(try host.shows("Remove"))
        #expect(try host.shows("Resume") == ongoing, "Resume is offered only while the check can still be followed")
    }

    @Test("Retry on a row opens the real sheet, which sends one replacement Add for that login under the same name",
          arguments: states)
    func retryStartsOneReplacement(state: PendingLogin.State, line: String, ongoing: Bool) async throws {
        let screen = try await screen(pending(state, request: requestID))
        defer { screen.host.close() }
        try screen.host.click("Retry")
        try #require(await ShellFixtures.eventually(timeout: .seconds(10)) { screen.host.window.attachedSheet != nil })
        try #require(await ShellFixtures.eventually(timeout: .seconds(10)) {
            !Fixtures.calls(screen.rig.owner, .addCredential).isEmpty
        })
        let adds = Fixtures.calls(screen.rig.owner, .addCredential)
        try #require(adds.count == 1, "one fresh attempt, not several")
        #expect(adds[0].body?["name"] == .string("Quartz"))
        #expect(adds[0].body?["retry_login_id"] == .string(credentialID.uuidString.lowercased()),
                "the new attempt supersedes this login")
        #expect(Fixtures.calls(screen.rig.owner, .removeCredential).isEmpty)
    }

    @Test("Resume on a row opens the real sheet, which follows the existing helper request and starts no new Add",
          arguments: states.filter(\.2))
    func resumeFollowsTheRequest(state: PendingLogin.State, line: String, ongoing: Bool) async throws {
        let screen = try await screen(pending(state, request: requestID))
        defer { screen.host.close() }
        try screen.host.click("Resume")
        try #require(await ShellFixtures.eventually(timeout: .seconds(10)) { screen.host.window.attachedSheet != nil })
        let followed = requestID.uuidString.lowercased()
        try #require(await ShellFixtures.eventually(timeout: .seconds(10)) {
            Fixtures.calls(screen.rig.owner, .getHelperRequest).contains { $0.path["id"]?.lowercased() == followed }
        }, "the request already running is the one followed")
        #expect(Fixtures.calls(screen.rig.owner, .addCredential).isEmpty, "Resume starts no new check")
    }

    @Test("Edit name opens the name for correction; Return saves the new name for the unfinished login")
    func editName() async throws {
        let screen = try await screen(pending(.interrupted))
        defer { screen.host.close() }
        let host = screen.host
        try host.click("Edit name")
        try #require(await ShellFixtures.eventually(timeout: .seconds(5)) { host.window.attachedSheet != nil })
        let sheet = try #require(host.window.attachedSheet)
        let field = try #require(Self.textField(in: sheet.contentView))
        #expect(field.stringValue == "Quartz", "the field starts with the name to correct")

        try #require(sheet.makeFirstResponder(field))
        field.currentEditor()?.selectAll(nil)
        field.currentEditor()?.insertText("Corrected")
        #expect(field.stringValue == "Corrected")
        // A sheet nobody sees draws no SwiftUI text, so its default button is pressed by its key.
        #expect(try host.key("\r", code: 36, modifiers: [], in: sheet))
        try #require(await ShellFixtures.eventually(timeout: .seconds(5)) {
            !Fixtures.calls(screen.rig.owner, .renameCredential).isEmpty
        })
        let call = Fixtures.calls(screen.rig.owner, .renameCredential)[0]
        #expect(call.body?["pending_login"] == .bool(true))
        #expect(call.body?["name"] == .string("Corrected"))
        #expect(Fixtures.calls(screen.rig.owner, .removeCredential).isEmpty)
    }

    @Test("Escape in the name sheet abandons the correction without a call")
    func editNameCancelled() async throws {
        let screen = try await screen(pending(.interrupted))
        defer { screen.host.close() }
        let host = screen.host
        try host.click("Edit name")
        try #require(await ShellFixtures.eventually(timeout: .seconds(5)) { host.window.attachedSheet != nil })
        let sheet = try #require(host.window.attachedSheet)
        #expect(try host.key("\u{1b}", code: 53, modifiers: [], in: sheet))
        #expect(await ShellFixtures.eventually(timeout: .seconds(5)) { host.window.attachedSheet == nil })
        #expect(Fixtures.calls(screen.rig.owner, .renameCredential).isEmpty)
        #expect(try host.shows("Quartz"))
    }

    // MARK: the Add credential pop-up

    /// An owner that answers Add with `requestID`, and then each answer of `answers`, the last for every ask after it.
    private func owner(answers: [HelperRequestStatus]) -> FakeOwnerAPI {
        let owner = Fixtures.owner(credentials: CredentialsList(credentials: [], asOfSeq: 4))
        let remaining = Locked(answers)
        let id = credentialID
        let request = requestID
        owner.script {
            $0.addCredential = { _, key in
                .completed(AddCredentialResult(credentialID: id, helperRequestID: request), key: key.value, command: .addCredential)
            }
            $0.helperRequest = { _, _, _ in remaining.update { $0.count > 1 ? $0.removeFirst() : $0[0] } }
        }
        return owner
    }

    private func passing() -> HelperRequestStatus {
        Fixtures.request(
            requestID, state: .finished,
            progress: [
                Fixtures.progress(.toolInstalled, .passed), Fixtures.progress(.signedIn, .passed),
                Fixtures.progress(.testPrompt, .passed),
            ], result: Fixtures.finished(), updated: 5)
    }

    private func failing(_ check: HelperCheck, _ failure: HelperCheckFailure) -> HelperRequestStatus {
        Fixtures.request(
            requestID, state: .failed, progress: [Fixtures.progress(check, .failed, failure: failure)],
            result: Fixtures.finished(.failed, failing: [HelperCheckResult(check: check, passed: false, failure: failure)]),
            updated: 9)
    }

    private func model(_ owner: FakeOwnerAPI, added: Locked<Int> = Locked(0)) -> AddCredentialModel {
        AddCredentialModel(
            api: owner, credentialID: credentialID, onAdded: { added.update { $0 += 1 } }, timing: .quick,
            helper: FakeAppRuntime().helper, locale: Locale(identifier: "en_US"))
    }

    @Test("a failed sign-in shows which check failed and why; Retry runs the checks again and a pass ends the Add")
    func failedSignIn() async throws {
        let owner = owner(answers: [failing(.signedIn, .notSignedIn), passing()])
        let added = Locked(0)
        let model = model(owner, added: added)
        await model.load()
        model.pick(.claude)
        model.name = "Quartz"
        await model.signIn()
        let host = BetaSetupHost(AddCredentialForm(model: model, cancel: {}), width: 460, height: 680)
        defer { host.close() }

        #expect(await host.waitToShow("Claude Code is not signed in"), "the one line says what stopped")
        #expect(try host.shows("You are signed in to Claude Code"), "the check that failed is listed")
        #expect(try host.shows("Retry"))
        #expect(try host.shows("Cancel"))
        #expect(model.step == .checking && model.canRetry)
        #expect(Fixtures.calls(owner, .addCredential).count == 1)

        try host.click("Retry")
        #expect(await ShellFixtures.eventually { model.step == .done })
        #expect(Fixtures.calls(owner, .addCredential).count == 2)
        #expect(added.value == 1)
        #expect(await host.waitToHide("Claude Code is not signed in"))
    }

    @Test("Cancel on a failed Add closes the pop-up without adding anything")
    func abandonFailedAdd() async throws {
        let owner = owner(answers: [failing(.testPrompt, .noAnswer)])
        let closed = Locked(0)
        let added = Locked(0)
        let model = model(owner, added: added)
        await model.load()
        model.pick(.claude)
        model.name = "Quartz"
        await model.signIn()
        let host = BetaSetupHost(
            AddCredentialForm(model: model, cancel: { model.cancel(); closed.update { $0 += 1 } }),
            width: 460, height: 680)
        defer { host.close() }
        #expect(await host.waitToShow("did not answer the short test"))
        try host.click("Cancel")
        #expect(closed.value == 1)
        #expect(added.value == 0)
        #expect(Fixtures.calls(owner, .addCredential).count == 1)
    }

    @Test("a failed install says where it stopped and offers Retry install and the manual command; Retry install sends a new install")
    func failedInstall() async throws {
        let waitingProgress = Fixtures.progress(.toolInstalled, .waitingForInstall, install: offer)
        let waiting = Fixtures.request(requestID, progress: [waitingProgress], updated: 1)
        let install = installRequestID
        let owner = owner(answers: [waiting])
        owner.script {
            $0.helperRequest = { id, _, _ in
                id == install
                    ? Fixtures.request(install, kind: .installTool, state: .failed, result: Fixtures.finished(
                        .failed, failing: [.init(check: .toolInstalled, passed: false, failure: .unreachable)]))
                    : waiting
            }
            $0.installTool = { _, key in Fixtures.plain(.installTool, key: key, helperRequest: install) }
        }
        let model = model(owner)
        await model.load()
        model.pick(.claude)
        model.name = "Quartz"
        let add = Task { await model.signIn() }
        defer { model.cancel() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let host = BetaSetupHost(AddCredentialForm(model: model, cancel: {}, pasteboard: board), width: 540, height: 680)
        defer { host.close() }

        #expect(await host.waitToShow("is not installed"), "before Install, the tool and its source are named")
        #expect(try host.shows("claude.ai"))
        #expect(try host.shows(#"^Install\b"#))
        #expect(try host.shows("Copy command"))
        #expect(Fixtures.calls(owner, .installTool).isEmpty)

        try host.click(#"^Install\b"#)
        #expect(await host.waitToShow("couldn.t download the installer"), "the failed stage is named")
        // The button is drawn from the same failure, but not always in the
        // same pass as the line above it.
        #expect(await host.waitToShow("Retry install"))
        #expect(try host.shows("Copy command"), "the manual command stays after the install failed")
        #expect(BetaSetupHost.skeleton(try host.recognizedText()).contains(
            BetaSetupHost.skeleton("curl -fsSL https://claude.ai/install.sh | bash")), "and it is still drawn")
        #expect(Fixtures.calls(owner, .installTool).count == 1)
        try host.click("Copy command")
        #expect(board.string(forType: .string) == "curl -fsSL https://claude.ai/install.sh | bash",
                "Copy still works after the install failed")

        try host.click("Retry install")
        try #require(await ShellFixtures.eventually(timeout: .seconds(10)) { Fixtures.calls(owner, .installTool).count == 2 })
        let keys = Fixtures.calls(owner, .installTool).map(\.key)
        try #require(keys.count == 2)
        #expect(keys[0] != keys[1], "a new Install is a new command")
        model.cancel()
        await add.value
    }

    // MARK: finding native controls

    private static func textField(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { textField(in: $0) }.first
    }

    private static func buttons(in view: NSView?) -> [NSButton] {
        guard let view else { return [] }
        return ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap { buttons(in: $0) }
    }
}
