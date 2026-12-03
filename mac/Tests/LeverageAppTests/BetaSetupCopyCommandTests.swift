import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

private typealias Fixtures = AgentFixtures

/// "Copy the manual command" (beta setup PRD, section 6): the real Add credential pop-up is drawn in a
/// window, Copy is pressed with a real click and with its key, and the pasteboard and the "Copied" note
/// are read back.
///
/// The control writes to the general pasteboard and takes no other board, so each test saves the
/// owner's pasteboard first and puts it back after. These tests run one at a time (`--no-parallel`).
///
/// VoiceOver itself is not tested. SwiftUI builds no accessibility tree for a window nobody inspects, so
/// the accessibility label is shown only through what the button says: its visible title is the name
/// SwiftUI gives the control, and the announcement `AccessibilityNotification.Announcement` posts has no
/// observer here.
@MainActor
@Suite("Beta setup copy command", .serialized)
struct BetaSetupCopyCommandTests {
    private let credentialID = UUID(uuidString: "d4d4d4d4-d4d4-44d4-84d4-d4d4d4d4d4d4")!
    private let requestID = UUID(uuidString: "e5e5e5e5-e5e5-45e5-85e5-e5e5e5e5e5e5")!
    private let offer = InstallOffer(
        installable: true, what: "Tool", sourceURL: URL(string: "https://example.invalid/install.sh"))
    private static let sentinel = "beta-setup-sentinel-not-a-command"

    /// An Add that waits on a missing tool, with the pop-up drawn over its model.
    private func waitingForInstall(
        _ provider: Provider, name: String, token: String? = nil
    ) async throws -> (model: AddCredentialModel, host: BetaSetupHost, add: Task<Void, Never>) {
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
        let host = BetaSetupHost(AddCredentialForm(model: model, cancel: {}), width: 460, height: 700)
        return (model, host, add)
    }

    @Test("Copy command puts exactly the manual command on the pasteboard, shows Copied, and the note clears", arguments: [
        (Provider.claude, "curl -fsSL https://claude.ai/install.sh | bash", false),
        (.codex, "curl -fsSL https://chatgpt.com/codex/install.sh | sh", false),
        (.openaiApi, "curl -fsSL https://opencode.ai/v2/install | bash", true),
    ])
    func copiesExactlyTheCommand(provider: Provider, command: String, token: Bool) async throws {
        let saved = BetaSetupGeneralPasteboard()
        defer { saved.restore() }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.sentinel, forType: .string)
        let secret = "made-up-secret-that-must-not-be-copied"
        let rig = try await waitingForInstall(provider, name: "Quartz-Name", token: token ? secret : nil)
        defer { rig.host.close() }
        defer { rig.model.cancel() }

        #expect(await rig.host.waitToShow("Copy command", timeout: .seconds(10)), "the button names what it copies")
        #expect(try !rig.host.shows(#"\bCopied\b"#), "nothing is confirmed before Copy is pressed")
        #expect(NSPasteboard.general.string(forType: .string) == Self.sentinel, "showing the pop-up copies nothing")

        try rig.host.click("Copy command")
        #expect(NSPasteboard.general.string(forType: .string) == command)
        #expect(await rig.host.waitToShow(#"\bCopied\b"#, timeout: .seconds(5)), "the owner is told it was copied")
        let copied = try #require(NSPasteboard.general.string(forType: .string))
        #expect(copied == command, "exactly the displayed command: no sentence, full stop or quote around it")
        #expect(copied == rig.model.installAsk?.manual?.text)
        #expect(!copied.contains("Quartz-Name") && !copied.contains(secret), "no account detail or secret")
        #expect(!copied.hasSuffix(".") && !copied.hasPrefix(" ") && !copied.hasSuffix(" ") && !copied.contains("\n"))

        // The note is brief: it goes by itself, and the pasteboard keeps the command.
        #expect(await rig.host.waitToHide(#"\bCopied\b"#, timeout: .seconds(8)), "the copied note clears")
        #expect(try rig.host.shows("Copy command"))
        #expect(NSPasteboard.general.string(forType: .string) == command)
        rig.model.cancel()
        await rig.add.value
    }

    @Test("Shift-Command-C copies the same command, the keyboard route to the button")
    func keyboardCopy() async throws {
        let saved = BetaSetupGeneralPasteboard()
        defer { saved.restore() }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.sentinel, forType: .string)
        let rig = try await waitingForInstall(.claude, name: "Quartz-Name")
        defer { rig.host.close() }
        defer { rig.model.cancel() }
        #expect(await rig.host.waitToShow("Copy command", timeout: .seconds(10)))

        try rig.host.key("C", code: 8, modifiers: [.command, .shift])
        #expect(NSPasteboard.general.string(forType: .string) == "curl -fsSL https://claude.ai/install.sh | bash")
        #expect(await rig.host.waitToShow(#"\bCopied\b"#, timeout: .seconds(5)))
        rig.model.cancel()
        await rig.add.value
    }

    @Test("the control's name and help come from the catalog's copy, and the instruction line is drawn with it")
    func labelAndHelp() async throws {
        let rig = try await waitingForInstall(.claude, name: "Quartz-Name")
        defer { rig.host.close() }
        defer { rig.model.cancel() }
        let manual = try #require(rig.model.installAsk?.manual)
        #expect(manual.copyLabel.text == "Copy command")
        #expect(CredentialsCopy.copyShortcut.text == "Copy to the clipboard (Shift-Command-C)")
        #expect(CredentialsCopy.installCopied.text == "Copied")
        #expect(await rig.host.waitToShow(manual.copyLabel.text, timeout: .seconds(10)))
        #expect(try rig.host.shows("Or paste this command into Terminal"))
        rig.model.cancel()
        await rig.add.value
    }
}
