import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

private typealias Fixtures = AgentFixtures

/// "See, correct, retry or abandon" (beta setup PRD, section 5): the unfinished login in Credentials and
/// the Add credential pop-up are drawn in a window and driven with real clicks. The models are tested
/// elsewhere; these tests prove the owner sees what failed and that each control reaches the model.
@MainActor
@Suite("Beta setup rows")
struct BetaSetupRowsTests {
    private let credentialID = UUID(uuidString: "a1a1a1a1-a1a1-41a1-81a1-a1a1a1a1a1a1")!
    private let requestID = UUID(uuidString: "b2b2b2b2-b2b2-42b2-82b2-b2b2b2b2b2b2")!
    private let installRequestID = UUID(uuidString: "c3c3c3c3-c3c3-43c3-83c3-c3c3c3c3c3c3")!
    private let offer = InstallOffer(
        installable: true, what: "Claude Code", sourceURL: URL(string: "https://example.invalid/install.sh"))

    // MARK: the unfinished login in Credentials

    private func credentials(
        _ login: PendingLogin, owner: FakeOwnerAPI = FakeOwnerAPI()
    ) async -> (model: CredentialsModel, owner: FakeOwnerAPI, runtime: FakeAppRuntime) {
        let runtime = FakeAppRuntime()
        owner.script {
            $0.credentials = { CredentialsList(credentials: [], pendingLogins: [login], asOfSeq: 1) }
            $0.renameCredential = { _, _, key in Fixtures.plain(.renameCredential, key: key) }
            $0.removeCredential = { _, key in Fixtures.plain(.removeCredential, key: key) }
        }
        let model = CredentialsModel(api: owner, noteRead: { _ in }, helper: runtime.helper)
        await model.load()
        return (model, owner, runtime)
    }

    @Test("an unfinished login shows its name, provider and setup state, and Retry and Resume reach the sheet",
          arguments: [
              (PendingLogin.State.failed, "Setup failed", false),
              (.interrupted, "Setup interrupted", false),
              (.checking, "Checking", true),
              (.waitingForInstall, "Waiting for installation", true),
              (.waitingForSignIn, "Waiting for sign-in", true),
          ])
    func unfinishedRow(state: PendingLogin.State, line: String, ongoing: Bool) async throws {
        let login = PendingLogin(
            id: credentialID, provider: .codex, name: "Quartz", helperRequestID: requestID, state: state)
        let rig = await credentials(login)
        let recovered = Locked<[String]>([])
        let host = BetaSetupHost(
            CredentialsContent(model: rig.model, add: {}, recover: { login, retry in
                recovered.update { $0.append("\(login.id) \(retry)") }
            }), width: 900, height: 360)
        defer { host.close() }

        #expect(await host.waitToShow("Unfinished logins"))
        #expect(try host.shows("Quartz"))
        #expect(try host.shows("Codex"))
        #expect(try host.shows(line), "the state \(state) reads \(line)")
        #expect(try host.shows("Retry"))
        #expect(try host.shows("Edit name"))
        #expect(try host.shows("Remove"))
        #expect(try host.shows("Resume") == ongoing, "Resume is offered only while the check can still be followed")

        try host.click("Retry")
        #expect(recovered.value == ["\(credentialID) true"])
        if ongoing {
            try host.click("Resume")
            #expect(recovered.value == ["\(credentialID) true", "\(credentialID) false"])
        }
        // Nothing here adds or removes a credential: only the owner's own controls do.
        #expect(Fixtures.calls(rig.owner, .removeCredential).isEmpty)
        #expect(Fixtures.calls(rig.owner, .renameCredential).isEmpty)
    }

    @Test("Edit name opens the name for correction; Return saves the new name for the unfinished login")
    func editName() async throws {
        let login = PendingLogin(
            id: credentialID, provider: .claude, name: "Quartz", helperRequestID: nil, state: .interrupted)
        let rig = await credentials(login)
        let host = BetaSetupHost(CredentialsContent(model: rig.model, add: {}), width: 900, height: 360)
        defer { host.close() }
        #expect(await host.waitToShow("Edit name", timeout: .seconds(5)))

        try host.click("Edit name")
        #expect(await ShellFixtures.eventually(timeout: .seconds(5)) { host.window.attachedSheet != nil })
        let sheet = try #require(host.window.attachedSheet)
        let field = try #require(Self.textField(in: sheet.contentView))
        #expect(field.stringValue == "Quartz", "the field starts with the name to correct")

        try #require(sheet.makeFirstResponder(field))
        field.currentEditor()?.selectAll(nil)
        field.currentEditor()?.insertText("Corrected")
        #expect(field.stringValue == "Corrected")
        // A sheet nobody sees draws no SwiftUI text, so its default button is pressed by its key.
        #expect(try host.key("\r", code: 36, modifiers: [], in: sheet))
        #expect(await ShellFixtures.eventually(timeout: .seconds(5)) { !Fixtures.calls(rig.owner, .renameCredential).isEmpty })
        let call = try #require(Fixtures.calls(rig.owner, .renameCredential).first)
        #expect(call.body?["pending_login"] == .bool(true))
        #expect(call.body?["name"] == .string("Corrected"))
        #expect(Fixtures.calls(rig.owner, .removeCredential).isEmpty)
    }

    @Test("Escape in the name sheet abandons the correction without a call")
    func editNameCancelled() async throws {
        let login = PendingLogin(
            id: credentialID, provider: .claude, name: "Quartz", helperRequestID: nil, state: .interrupted)
        let rig = await credentials(login)
        let host = BetaSetupHost(CredentialsContent(model: rig.model, add: {}), width: 900, height: 360)
        defer { host.close() }
        #expect(await host.waitToShow("Edit name", timeout: .seconds(5)))
        try host.click("Edit name")
        #expect(await ShellFixtures.eventually(timeout: .seconds(5)) { host.window.attachedSheet != nil })
        let sheet = try #require(host.window.attachedSheet)
        #expect(try host.key("\u{1b}", code: 53, modifiers: [], in: sheet))
        #expect(await ShellFixtures.eventually(timeout: .seconds(5)) { host.window.attachedSheet == nil })
        #expect(Fixtures.calls(rig.owner, .renameCredential).isEmpty)
        #expect(rig.model.pendingLogins.map(\.name) == ["Quartz"])
    }

    @Test("the Remove control alone removes nothing: the owner is asked first")
    func removeAloneRemovesNothing() async throws {
        let login = PendingLogin(
            id: credentialID, provider: .claude, name: "Quartz", helperRequestID: nil, state: .failed)
        let rig = await credentials(login)
        let host = BetaSetupHost(CredentialsContent(model: rig.model, add: {}), width: 900, height: 360)
        defer { host.close() }
        #expect(await host.waitToShow("Remove", timeout: .seconds(5)))
        try host.click("Remove")
        // The confirmation is a SwiftUI dialog that an unseen window never presents, so what the
        // dialog's own buttons do is covered by CredentialsModelTests, not here.
        try? await Task.sleep(for: .seconds(1))
        #expect(Fixtures.calls(rig.owner, .removeCredential).isEmpty)
        #expect(rig.model.pendingLogins.map(\.id) == [credentialID])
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
        let host = BetaSetupHost(AddCredentialForm(model: model, cancel: {}), width: 460, height: 680)
        defer { host.close() }

        #expect(await host.waitToShow("is not installed"), "before Install, the tool and its source are named")
        #expect(try host.shows("claude.ai"))
        #expect(try host.shows(#"^Install\b"#))
        #expect(try host.shows("Copy command"))
        #expect(Fixtures.calls(owner, .installTool).isEmpty)

        try host.click(#"^Install\b"#)
        #expect(await host.waitToShow("couldn.t download the installer"), "the failed stage is named")
        #expect(try host.shows("Retry install"))
        #expect(try host.shows("Copy command"), "the manual command stays after the install failed")
        #expect(Fixtures.calls(owner, .installTool).count == 1)

        try host.click("Retry install")
        #expect(await ShellFixtures.eventually { Fixtures.calls(owner, .installTool).count == 2 })
        let keys = Fixtures.calls(owner, .installTool).map(\.key)
        #expect(keys[0] != keys[1], "a new Install is a new command")
        model.cancel()
        await add.value
    }

    @Test("reopening an interrupted login shows its stopped state, and Retry sends the same name again")
    func reopenedInterruptedLogin() async throws {
        let owner = owner(answers: [passing()])
        let added = Locked(0)
        let model = model(owner, added: added)
        await model.load()
        let login = PendingLogin(
            id: credentialID, provider: .claude, name: "Quartz", helperRequestID: nil, state: .interrupted)
        await model.resume(login)
        let host = BetaSetupHost(AddCredentialForm(model: model, cancel: {}), width: 460, height: 680)
        defer { host.close() }

        #expect(await host.waitToShow("Login setup stopped"))
        #expect(try host.shows(#"\bRetry\b(?! to)"#))
        #expect(Fixtures.calls(owner, .addCredential).isEmpty)
        try host.click(#"\bRetry\b(?! to)"#)
        #expect(await ShellFixtures.eventually { !Fixtures.calls(owner, .addCredential).isEmpty })
        let call = try #require(Fixtures.calls(owner, .addCredential).first)
        #expect(call.body?["name"] == .string("Quartz"))
        #expect(await ShellFixtures.eventually { model.step == .done })
        #expect(added.value == 1)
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
