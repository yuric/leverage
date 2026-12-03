import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

private typealias Fixtures = AgentFixtures

/// "Copy the manual command" (beta setup PRD, section 6): the real Add credential pop-up is drawn in a
/// window, the command it displays is read back, Copy is pressed with a real click and with its key,
/// and the pasteboard and the "Copied" note are read back.
///
/// Every test gives the pop-up a pasteboard of its own (`AddCredentialForm.pasteboard`), so the owner's
/// clipboard is never read, written or cleared.
///
/// VoiceOver itself is not tested, and nor is the control's help text: SwiftUI builds no accessibility
/// tree and no tooltip for a window nobody inspects. What is observed is the button's visible title,
/// which is the name SwiftUI gives the control, and the instruction line above the command.
@MainActor
@Suite("Beta setup copy command", .serialized)
struct BetaSetupCopyCommandTests {
    private let credentialID = UUID(uuidString: "d4d4d4d4-d4d4-44d4-84d4-d4d4d4d4d4d4")!
    private let requestID = UUID(uuidString: "e5e5e5e5-e5e5-45e5-85e5-e5e5e5e5e5e5")!
    private let offer = InstallOffer(
        installable: true, what: "Tool", sourceURL: URL(string: "https://example.invalid/install.sh"))

    /// An Add that waits on a missing tool, with the pop-up drawn over its model and a board of its own.
    private func waitingForInstall(
        _ provider: Provider, name: String, token: String? = nil
    ) async throws -> (model: AddCredentialModel, host: BetaSetupHost, board: NSPasteboard, add: Task<Void, Never>) {
        let waiting = Fixtures.request(
            requestID, progress: [Fixtures.progress(.toolInstalled, .waitingForInstall, install: offer)], updated: 1)
        let owner = Fixtures.owner(credentials: CredentialsList(credentials: [], asOfSeq: 4))
        let id = credentialID
        let request = requestID
        owner.script {
            $0.addCredential = { _, key in
                .completed(AddCredentialResult(credentialID: id, helperRequestID: request), key: key.value, command: .addCredential)
            }
            $0.helperRequest = { _, _, _ in waiting }
        }
        let model = AddCredentialModel(
            api: owner, credentialID: credentialID, onAdded: {}, timing: .quick,
            helper: FakeAppRuntime().helper, locale: Locale(identifier: "en_US"))
        await model.load()
        model.pick(provider)
        model.name = name
        let add: Task<Void, Never>
        if let token {
            model.token = token
            add = Task { await model.addToken() }
        } else {
            add = Task { await model.signIn() }
        }
        try #require(await ShellFixtures.eventually(timeout: .seconds(10)) { model.installAsk != nil })
        let board = NSPasteboard.withUniqueName()
        let host = BetaSetupHost(
            AddCredentialForm(model: model, cancel: {}, pasteboard: board), width: 540, height: 700)
        return (model, host, board, add)
    }

    @Test("the displayed command is the command Copy puts on the pasteboard, and the Copied note clears", arguments: [
        (Provider.claude, "curl -fsSL https://claude.ai/install.sh | bash", false),
        (.codex, "curl -fsSL https://chatgpt.com/codex/install.sh | sh", false),
        (.openaiApi, "curl -fsSL https://opencode.ai/v2/install | bash", true),
    ])
    func copiesTheDisplayedCommand(provider: Provider, command: String, token: Bool) async throws {
        let secret = "made-up-secret-that-must-not-be-copied"
        let rig = try await waitingForInstall(provider, name: "Quartz-Name", token: token ? secret : nil)
        defer { rig.board.releaseGlobally() }
        defer { rig.host.close() }
        defer { rig.model.cancel() }
        rig.board.clearContents()
        rig.board.setString("beta-setup-sentinel", forType: .string)

        #expect(await rig.host.waitToShow("Copy command", timeout: .seconds(10)), "the button names what it copies")
        // What the owner reads is what Copy writes: the drawn command, not the model's idea of it.
        let displayed = try rig.host.recognizedText()
        #expect(BetaSetupHost.skeleton(displayed).contains(BetaSetupHost.skeleton(command)),
                "the command is drawn, selectable, beside Copy; drawn text was \(displayed)")
        #expect(try !rig.host.shows(#"\bCopied\b"#), "nothing is confirmed before Copy is pressed")
        #expect(rig.board.string(forType: .string) == "beta-setup-sentinel", "showing the pop-up copies nothing")

        try rig.host.click("Copy command")
        let copied = try #require(rig.board.string(forType: .string))
        #expect(copied == command, "exactly the command: no sentence, full stop or quote around it")
        #expect(BetaSetupHost.skeleton(displayed).contains(BetaSetupHost.skeleton(copied)))
        #expect(!copied.contains("Quartz-Name") && !copied.contains(secret), "no account detail or secret")
        #expect(await rig.host.waitToShow(#"\bCopied\b"#, timeout: .seconds(5)), "the owner is told it was copied")

        // The note is brief: it goes by itself, and the pasteboard keeps the command.
        #expect(await rig.host.waitToHide(#"\bCopied\b"#, timeout: .seconds(8)), "the copied note clears")
        #expect(try rig.host.shows("Copy command"))
        #expect(rig.board.string(forType: .string) == command)
        rig.model.cancel()
        await rig.add.value
    }

    @Test("Shift-Command-C copies the same command, the keyboard route to the button")
    func keyboardCopy() async throws {
        let rig = try await waitingForInstall(.claude, name: "Quartz-Name")
        defer { rig.board.releaseGlobally() }
        defer { rig.host.close() }
        defer { rig.model.cancel() }
        rig.board.clearContents()
        rig.board.setString("beta-setup-sentinel", forType: .string)
        #expect(await rig.host.waitToShow("Copy command", timeout: .seconds(10)))

        try rig.host.key("C", code: 8, modifiers: [.command, .shift])
        #expect(rig.board.string(forType: .string) == "curl -fsSL https://claude.ai/install.sh | bash")
        #expect(await rig.host.waitToShow(#"\bCopied\b"#, timeout: .seconds(5)))
        rig.model.cancel()
        await rig.add.value
    }

    @Test("the button is titled for what it copies, and the instruction line is drawn with the command")
    func titleAndInstruction() async throws {
        let rig = try await waitingForInstall(.claude, name: "Quartz-Name")
        defer { rig.board.releaseGlobally() }
        defer { rig.host.close() }
        defer { rig.model.cancel() }
        let manual = try #require(rig.model.installAsk?.manual)
        #expect(manual.copyLabel.text == "Copy command")
        #expect(await rig.host.waitToShow(manual.copyLabel.text, timeout: .seconds(10)))
        #expect(try rig.host.shows("Or paste this command into Terminal"))
        rig.model.cancel()
        await rig.add.value
    }
}
