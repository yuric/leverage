import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

private typealias Fixtures = AgentFixtures

@MainActor
@Suite("AddCredentialModel")
struct AddCredentialModelTests {
    private let credentialID = UUID(uuidString: "12121212-1212-4212-8212-121212121212")!
    private let requestID = UUID(uuidString: "34343434-3434-4434-8434-343434343434")!
    private let installRequestID = UUID(uuidString: "56565656-5656-4656-8656-565656565656")!

    /// An owner that answers Add with `requestID` and then each answer of `script` in turn, the last one for
    /// every ask after it.
    private func owner(
        existing: [CredentialWithReading] = [], answers: [HelperRequestStatus]
    ) -> FakeOwnerAPI {
        let owner = Fixtures.owner(credentials: CredentialsList(credentials: existing, asOfSeq: 4))
        let remaining = Locked(answers)
        let id = credentialID
        let request = requestID
        owner.script {
            $0.addCredential = { _, key in
                .completed(AddCredentialResult(credentialID: id, helperRequestID: request), key: key.value, command: .addCredential)
            }
            $0.helperRequest = { _, _, _ in
                remaining.update { $0.count > 1 ? $0.removeFirst() : $0[0] }
            }
        }
        return owner
    }

    private func makeModel(
        _ owner: FakeOwnerAPI, added: Locked<Int> = Locked(0), runtime: FakeAppRuntime = FakeAppRuntime(),
        tables: ProviderTables = .generated
    ) -> AddCredentialModel {
        AddCredentialModel(
            api: owner, credentialID: credentialID, onAdded: { added.update { $0 += 1 } }, timing: .quick,
            helper: runtime.helper, tables: tables, locale: Locale(identifier: "en_US"))
    }

    private static let terminalCodeTables = ProviderTables.madeUp(harnessFor: .gemini, readsFromTerminal: .yes)

    private func passing(_ updated: Int = 5) -> HelperRequestStatus {
        Fixtures.request(
            requestID, state: .finished,
            progress: [
                Fixtures.progress(.toolInstalled, .passed), Fixtures.progress(.signedIn, .passed),
                Fixtures.progress(.testPrompt, .passed),
            ], result: Fixtures.finished(), updated: updated)
    }

    private func failing(
        _ check: HelperCheck, _ failure: HelperCheckFailure, install: InstallOffer? = nil
    ) -> HelperRequestStatus {
        Fixtures.request(
            requestID, state: .failed, progress: [Fixtures.progress(check, .failed, failure: failure, install: install)],
            result: Fixtures.finished(.failed, failing: [HelperCheckResult(check: check, passed: false, failure: failure)]),
            updated: 9)
    }

    private func start(_ model: AddCredentialModel, _ provider: Provider = .claude, name: String = "Personal") async {
        await model.load()
        model.pick(provider)
        model.name = name
    }

    // MARK: step 1

    @Test("step 1 offers all four logins and keeps every shipped provider selectable when already added")
    func stepOne() async {
        let grokLogin = UUID(uuidString: "ffffffff-7777-4777-8777-ffffffffffff")!
        let existing = [
            Fixtures.credential(Fixtures.loginID, name: "Personal", provider: .claude),
            Fixtures.credential(Fixtures.secondLoginID, name: "Team", provider: .codex),
            Fixtures.credential(Fixtures.geminiLoginID, name: "Antigravity", provider: .gemini),
            Fixtures.credential(grokLogin, name: "Grok", provider: .grok),
        ]
        let model = makeModel(owner(existing: existing, answers: [passing()]))
        await model.load()
        #expect(model.step == .pickProvider)
        #expect(model.providers.prefix(4).map(\.name) == ["Claude", "Codex", "Gemini", "Grok"])
        #expect(model.providers.prefix(4).map(\.isAdded) == [false, false, false, false])
        #expect(model.providers.allSatisfy { $0.addedNote == nil })

        for provider in [Provider.claude, .codex, .gemini, .grok] {
            model.pick(provider)
            #expect(model.step == .nameIt)
            #expect(model.provider == provider)
            model.back()
        }
    }

    @Test("FR-064: a provider whose descriptor declares single_login is shown as Added and cannot be picked again")
    func singleLoginDescriptorBlocksSecondLogin() async {
        let grokLogin = UUID(uuidString: "ffffffff-7777-4777-8777-ffffffffffff")!
        let model = makeModel(
            owner(existing: [
                Fixtures.credential(grokLogin, name: "Grok", provider: .grok),
                Fixtures.credential(Fixtures.loginID, name: "Personal", provider: .claude),
            ], answers: [passing()]),
            tables: .madeUp(provider: .grok, runsWork: true, singleLogin: true))
        await model.load()
        let grok = model.providers.first { $0.provider == .grok }
        #expect(grok?.isAdded == true)
        #expect(grok?.addedNote == "Grok takes one login per Mac, and this Mac has it.")
        #expect(model.providers.filter { $0.provider != .grok }.allSatisfy { $0.addedNote == nil })
        model.pick(.grok)
        #expect(model.step == .pickProvider)
    }

    @Test("step 2 reminds the owner to switch browser accounts only when adding a second login of the same provider")
    func additionalLoginBrowserSwitchHint() async {
        let grokLogin = UUID(uuidString: "ffffffff-7777-4777-8777-ffffffffffff")!
        let tokenLogin = UUID(uuidString: "ffffffff-7777-4777-8777-fffffffffff3")!
        let existing = [
            Fixtures.credential(Fixtures.loginID, name: "Claude 1", provider: .claude),
            Fixtures.credential(Fixtures.geminiLoginID, name: "Gemini 1", provider: .gemini),
            Fixtures.credential(grokLogin, name: "Grok 1", provider: .grok),
            Fixtures.token(tokenLogin, name: "Router 1", provider: .openrouter, position: 4),
        ]
        let model = makeModel(owner(existing: existing, answers: [passing()]))
        await model.load()

        // First login of Codex -> no browser-switch hint.
        model.pick(.codex)
        #expect(model.additionalLoginHint == nil)
        model.back()

        // Second login of Claude, Gemini, or Grok -> shows browser-switch hint.
        for (provider, displayName) in [(Provider.claude, "Claude"), (.gemini, "Gemini"), (.grok, "Grok")] {
            model.pick(provider)
            #expect(model.additionalLoginHint
                == "You already have a \(displayName) login. Make sure your browser is signed in to the account you want to add.")
            #expect(Fixtures.draws(AddCredentialForm(model: model, cancel: {}), width: 440, height: 520))
            model.back()
        }

        // Second API token -> no browser-switch hint.
        model.pick(.openrouter)
        #expect(model.additionalLoginHint == nil)
    }

    @Test("Step 2 browser-switch reminder also shows when a provider has an unfinished pending login (L5)")
    func additionalLoginHintIncludesPendingLogins() async {
        let pending = PendingLogin(
            id: UUID(), provider: .codex, name: "Pending Codex", helperRequestID: nil, state: .waitingForSignIn)
        let api = owner(existing: [], answers: [passing()])
        api.script { $0.credentials = { CredentialsList(credentials: [], pendingLogins: [pending], asOfSeq: 1) } }
        let model = makeModel(api)
        await model.load()

        model.pick(.codex)
        #expect(model.additionalLoginHint
            == "You already have a Codex login. Make sure your browser is signed in to the account you want to add.")

        // Resuming the only pending login of a provider does not falsely warn that another login exists (R3).
        let resumed = makeModel(api)
        await resumed.load()
        await resumed.resume(pending)
        #expect(resumed.additionalLoginHint == nil)
    }

    @Test("a Claude, Codex, Gemini, or Grok login can be added again")
    func manyLoginsOfAnyProvider() async {
        let model = makeModel(owner(existing: Fixtures.credentials().credentials, answers: [passing()]))
        await model.load()
        #expect(model.providers.prefix(4).map(\.isAdded) == [false, false, false, false])
    }

    @Test("Back returns to step 1, keeping the name typed")
    func back() async {
        let model = makeModel(owner(answers: [passing()]))
        await start(model, name: "Work")
        model.back()
        #expect(model.step == .pickProvider)
        model.pick(.codex)
        #expect(model.provider == .codex)
        #expect(model.name == "Work")
    }

    // MARK: step 2

    @Test("the name is required: with none, nothing is sent and the field says so")
    func nameRequired() async {
        let owner = owner(answers: [passing()])
        let model = makeModel(owner)
        await start(model, name: "   ")
        #expect(!model.canSignIn)
        await model.signIn()
        #expect(Fixtures.calls(owner, .addCredential).isEmpty)
        #expect(model.nameLine == "Give it a name.")
        model.name = "Personal"
        #expect(model.nameLine == nil)
        #expect(model.canSignIn)
    }

    @Test("Sign in sends the same credential id every time, the login kind, the provider and the name, with no label and no effort")
    func addBody() async {
        let owner = owner(answers: [passing()])
        let model = makeModel(owner)
        await start(model, .codex, name: " Team ")
        await model.signIn()
        guard case .object(let fields)? = Fixtures.calls(owner, .addCredential).first?.body else {
            Issue.record("Add credential was not sent")
            return
        }
        #expect(fields["credential_id"] == .string(credentialID.contractString))
        #expect(fields["kind"] == .string("login"))
        #expect(fields["provider"] == .string("codex"))
        #expect(fields["name"] == .string("Team"))
        #expect(fields["masked_label"] == .null)
        #expect(fields["effort"] == .null)
        #expect(fields.count == 8)
    }

    @Test("Add credential sends the catalog's default model for Claude and Grok, and null for Codex and Gemini (HE-5)")
    func addSendsDefaultModel() async {
        var sent: [Provider: JSONValue] = [:]
        for provider in [Provider.claude, .codex, .gemini, .grok] {
            let owner = owner(answers: [passing()])
            let model = makeModel(owner)
            await start(model, provider, name: "Personal")
            await model.signIn()
            guard case .object(let fields)? = Fixtures.calls(owner, .addCredential).first?.body else {
                Issue.record("Add credential was not sent for \(provider)")
                continue
            }
            sent[provider] = fields["model"]
        }
        let claude = ProviderCatalog.entry(for: "claude")?.defaultModel?.value
        let grok = ProviderCatalog.entry(for: "grok")?.defaultModel?.value
        #expect(claude?.isEmpty == false && grok?.isEmpty == false)
        #expect(sent[.claude] == claude.map { JSONValue.string($0) })
        #expect(sent[.grok] == grok.map { JSONValue.string($0) })
        #expect(sent[.codex] == .null)
        #expect(sent[.gemini] == .null)
    }

    @Test("Add credential sends strength rank 1, the agents' default, and no effort, for every provider (HE-5)")
    func addSendsRankOne() async {
        for provider in [Provider.claude, .codex, .gemini, .grok] {
            let owner = owner(answers: [passing()])
            let model = makeModel(owner)
            await start(model, provider, name: "Personal")
            await model.signIn()
            guard case .object(let fields)? = Fixtures.calls(owner, .addCredential).first?.body else {
                Issue.record("Add credential was not sent for \(provider)")
                continue
            }
            #expect(fields["strength_rank"] == .number(1), "\(provider)")
            #expect(fields["effort"] == .null, "\(provider)")
        }
    }

    @Test("a Retry sends the same model and rank again")
    func retryKeepsModel() async throws {
        let owner = owner(answers: [failing(.testPrompt, .noAnswer), passing()])
        let model = makeModel(owner)
        await start(model, .claude)
        await model.signIn()
        await model.retry()
        let bodies = Fixtures.calls(owner, .addCredential).compactMap(\.body)
        try #require(bodies.count == 2)
        guard case .object(let first) = bodies[0], case .object(let second) = bodies[1] else { return }
        #expect(first["model"] == second["model"] && first["model"] != .null)
        #expect(first["strength_rank"] == second["strength_rank"])
    }

    // MARK: the checks

    @Test("the three checks start waiting, then tick off as the helper reports them, and the sheet closes when all passed")
    func checksTick() async {
        let added = Locked(0)
        let owner = owner(answers: [
            Fixtures.request(requestID, progress: [Fixtures.progress(.toolInstalled, .running)], updated: 1),
            Fixtures.request(
                requestID, progress: [Fixtures.progress(.toolInstalled, .passed), Fixtures.progress(.signedIn, .running)], updated: 2),
            passing(3),
        ])
        let model = makeModel(owner, added: added)
        await start(model)
        #expect(model.checks.map(\.state) == [.waiting, .waiting, .waiting])
        let seen = Locked<[[HelperCheckState]]>([])
        let watching = Task { @MainActor in
            while !Task.isCancelled {
                let now = model.checks.map(\.state)
                if seen.value.last != now { seen.update { $0.append(now) } }
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        await model.signIn()
        watching.cancel()
        #expect(model.checks.map(\.state) == [.passed, .passed, .passed])
        #expect(model.step == .done)
        #expect(added.value == 1)
        #expect(model.failure == nil)
        #expect(Fixtures.calls(owner, .getHelperRequest).count == 3)
        #expect(Fixtures.calls(owner, .getHelperRequest).allSatisfy { $0.path["id"] == requestID.contractString })
    }

    @Test("two steps and no other click: pick, a name and one Sign in end at done with the tool present, with no install ask")
    func twoStepsReachDone() async {
        let owner = owner(answers: [passing()])
        let added = Locked(0)
        let model = makeModel(owner, added: added)
        await model.load()
        model.pick(.claude)
        #expect(model.step == .nameIt)
        model.name = "Personal"
        await model.signIn()
        #expect(model.step == .done)
        #expect(added.value == 1)
        #expect(model.failure == nil)
        #expect(model.installAsk == nil)
        let operations = owner.calls.map(\.operation)
        #expect(operations.filter { $0 == .addCredential }.count == 1)
        #expect(operations.filter { $0 == .installTool }.isEmpty)
        #expect(Set(operations).isSubset(of: [.listCredentials, .addCredential, .getHelperRequest]))
    }

    @Test("the check lines name the tool, in plain words")
    func checkWords() async {
        let model = makeModel(owner(answers: [passing()]))
        await start(model)
        #expect(model.checks.map(\.text) == [
            "Claude Code is installed", "You are signed in to Claude Code", "Claude Code answers a short test",
        ])
        let grok = makeModel(owner(answers: [passing()]))
        await start(grok, .grok)
        #expect(grok.checks.first?.text == "Grok Build is installed")
    }

    @Test("it asks again with the time of the last change it saw, so the answer waits for the next one")
    func asksAfterLastChange() async throws {
        let owner = owner(answers: [
            Fixtures.request(requestID, progress: [Fixtures.progress(.toolInstalled, .running)], updated: 4), passing(8),
        ])
        let asked = Locked<[Date?]>([])
        owner.script { answers in
            let before = answers.helperRequest
            answers.helperRequest = { id, wait, after in
                asked.update { $0.append(after) }
                return try await before(id, wait, after)
            }
        }
        let model = makeModel(owner)
        await start(model)
        await model.signIn()
        // A count other than 2 fails the test here rather than crashing the
        // whole run on the index below.
        try #require(asked.value.count == 2)
        #expect(asked.value[0] == nil)
        #expect(asked.value[1] == Date(timeIntervalSince1970: 1_780_000_004))
    }

    @Test("waiting for the owner's sign-in says so, and goes away by itself once the sign-in is seen")
    func waitingForSignIn() async {
        let owner = owner(answers: [
            Fixtures.request(
                requestID, progress: [Fixtures.progress(.toolInstalled, .passed), Fixtures.progress(.signedIn, .waitingForSignIn)], updated: 1),
            passing(2),
        ])
        let model = makeModel(owner)
        await start(model)
        // The note is read each time the model asks again, which is after it
        // took in the answer before: no watcher has to catch it in time.
        let notes = Locked<[String?]>([])
        owner.script { answers in
            let before = answers.helperRequest
            answers.helperRequest = { id, wait, after in
                let note = await MainActor.run { model.signInNote }
                notes.update { $0.append(note) }
                return try await before(id, wait, after)
            }
        }
        await model.signIn()
        #expect(notes.value == [nil, "Waiting for you to sign in in the window that opened"])
        #expect(model.signInNote == nil)
    }

    @Test("Gemini shows an optional code field only while waiting for browser sign-in")
    func geminiGeneratedBrowserWaiting() async throws {
        let owner = owner(answers: [
            Fixtures.request(requestID, progress: [Fixtures.progress(.signedIn, .waitingForSignIn)], updated: 1),
            passing(2),
        ])
        let model = makeModel(owner)
        await start(model, .gemini)
        let notes = Locked<[String?]>([])
        let codeInputShown = Locked<[Bool]>([])
        owner.script { answers in
            let before = answers.helperRequest
            answers.helperRequest = { id, wait, after in
                let (note, shown) = await MainActor.run { (model.signInNote, model.showsSignInCodeInput) }
                notes.update { $0.append(note) }
                codeInputShown.update { $0.append(shown) }
                return try await before(id, wait, after)
            }
        }
        await model.signIn()
        #expect(notes.value == [nil, "Finish signing in to Antigravity in your browser. If you get an authorization code, paste it here."])
        #expect(codeInputShown.value == [false, true])
        #expect(!model.showsSignInCodeInput)
        #expect(model.signInNote == nil)
    }

    @Test("tools with readsFromTerminal prompt to finish in browser then paste the authorization code, submit locally, and clear the field")
    func terminalCodeNote() async throws {
        let runtime = FakeAppRuntime()
        let owner = owner(answers: [
            Fixtures.request(requestID, progress: [Fixtures.progress(.signedIn, .waitingForSignIn)], updated: 1),
            Fixtures.request(requestID, progress: [Fixtures.progress(.signedIn, .waitingForSignIn)], updated: 1),
        ])
        let model = makeModel(owner, runtime: runtime, tables: Self.terminalCodeTables)
        await start(model, .gemini)
        let task = Task { await model.signIn() }
        #expect(await ShellFixtures.eventually { model.signInNote != nil })
        #expect(model.signInNote == "Finish signing in to Antigravity in your browser. If you get an authorization code, paste it here.")
        #expect(model.showsSignInCodeInput)
        #expect(!model.canSubmitSignInCode)

        model.signInCodeInput = "  \n  "
        #expect(!model.canSubmitSignInCode)
        model.signInCodeInput = "  4/0AeanS0madeUpCode  "
        #expect(model.canSubmitSignInCode)

        await model.submitSignInCode()
        #expect(model.signInCodeInput.isEmpty)
        #expect(!model.canSubmitSignInCode)
        #expect(model.signInCodeFailure == nil)
        let messages = runtime.fakeHelper.messages.value
        #expect(messages.count == 1)
        if case .signInCode(let id, let code)? = messages.first {
            #expect(id == model.currentLoginID && code == "4/0AeanS0madeUpCode")
        } else {
            Issue.record("expected .signInCode local message")
        }
        model.cancel()
        await task.value
        #expect(!model.showsSignInCodeInput)
    }

    @Test("submitting a sign-in code clears the field even when the helper is not running and shows a failure line")
    func geminiCodeHelperDown() async {
        let runtime = FakeAppRuntime()
        runtime.fakeHelper.sendFailure.value = HelperSendError.notRunning
        let owner = owner(answers: [
            Fixtures.request(requestID, progress: [Fixtures.progress(.signedIn, .waitingForSignIn)], updated: 1),
        ])
        let model = makeModel(owner, runtime: runtime, tables: Self.terminalCodeTables)
        await start(model, .gemini)
        let task = Task { await model.signIn() }
        #expect(await ShellFixtures.eventually { model.showsSignInCodeInput })
        model.signInCodeInput = "4/0AeanS0madeUpCode"
        await model.submitSignInCode()
        #expect(model.signInCodeInput.isEmpty)
        #expect(model.signInCodeFailure == CredentialsCopy.signInCodeHelperDown.text)
        model.signInCodeInput = "4/0AeanS0edited"
        #expect(model.signInCodeFailure == nil)
        model.cancel()
        await task.value
    }

    @Test("AddCredentialModel rejects CRLF grapheme clusters, control bytes, Unicode line separators, and >4096 bytes for sign-in code")
    func geminiCodeInputValidation() async {
        let owner = owner(answers: [
            Fixtures.request(requestID, progress: [Fixtures.progress(.signedIn, .waitingForSignIn)], updated: 1),
        ])
        let model = makeModel(owner, tables: Self.terminalCodeTables)
        await start(model, .gemini)
        let task = Task { await model.signIn() }
        #expect(await ShellFixtures.eventually { model.showsSignInCodeInput })

        let overLimit = String(repeating: "a", count: LocalHelperMessage.maxSignInCodeBytes + 1)
        for bad in ["", "abc\r\ndef", "\0", "\u{001B}", "\u{007F}", "\u{0085}", "\u{2028}", "\u{2029}", overLimit] {
            model.signInCodeInput = bad
            #expect(!model.canSubmitSignInCode, "\(bad.debugDescription)")
        }
        model.signInCodeInput = String(repeating: "a", count: LocalHelperMessage.maxSignInCodeBytes)
        #expect(model.canSubmitSignInCode)

        model.cancel()
        await task.value
    }

    @Test("AddCredentialModel clears paste-code UI and buffer when poll times out, transport errors, or signed_in passes")
    func geminiCodeClearsOnTimeoutErrorAndSignedInPass() async {
        let origin = ContinuousClock.now
        let elapsed = Locked(Duration.zero)
        let giveUp = Duration.seconds(1)
        let polls = Locked(0)
        let waitMore = Locked(false)
        let timeoutOwner = owner(answers: [])
        timeoutOwner.script { answers in
            answers.helperRequest = { id, _, _ in
                if polls.update({ $0 += 1; return $0 }) == 1 {
                    return Fixtures.request(
                        id, state: .pickedUp,
                        progress: [Fixtures.progress(.signedIn, .waitingForSignIn)], updated: 1)
                }
                while !waitMore.value { try? await Task.sleep(for: .milliseconds(10)) }
                elapsed.update { $0 += giveUp }
                return Fixtures.request(
                    id, state: .pickedUp,
                    progress: [Fixtures.progress(.signedIn, .waitingForSignIn)], updated: 1)
            }
        }
        let timedOutModel = AddCredentialModel(
            api: timeoutOwner, credentialID: credentialID, onAdded: {},
            timing: .init(
                waitSeconds: 1, idleDelay: .milliseconds(2), retryDelay: .milliseconds(1),
                giveUpAfter: giveUp, now: { origin + elapsed.value }),
            helper: FakeAppRuntime().helper, tables: Self.terminalCodeTables)
        await start(timedOutModel, .gemini)
        let timeoutTask = Task { await timedOutModel.signIn() }
        #expect(await ShellFixtures.eventually { timedOutModel.showsSignInCodeInput })
        timedOutModel.signInCodeInput = "unsent-code-before-timeout"
        waitMore.value = true
        await timeoutTask.value
        #expect(!timedOutModel.showsSignInCodeInput)
        #expect(timedOutModel.signInNote == nil)
        #expect(timedOutModel.signInCodeInput.isEmpty)
        #expect(timedOutModel.failure != nil)

        // Transport error during poll also clears showsSignInCodeInput, signInNote, and unsent code.
        let errPolls = Locked(0)
        let errGate = Locked(false)
        let errorOwner = owner(answers: [])
        errorOwner.script { answers in
            answers.helperRequest = { id, _, _ in
                if errPolls.update({ $0 += 1; return $0 }) == 1 {
                    return Fixtures.request(
                        id, state: .pickedUp,
                        progress: [Fixtures.progress(.signedIn, .waitingForSignIn)], updated: 1)
                }
                while !errGate.value { try? await Task.sleep(for: .milliseconds(10)) }
                throw TransportError(code: .serviceUnavailable, message: "temporarily unavailable")
            }
        }
        let errorModel = makeModel(errorOwner, tables: Self.terminalCodeTables)
        await start(errorModel, .gemini)
        let errTask = Task { await errorModel.signIn() }
        #expect(await ShellFixtures.eventually { errorModel.showsSignInCodeInput })
        errorModel.signInCodeInput = "unsent-code-before-error"
        errGate.value = true
        await errTask.value
        #expect(!errorModel.showsSignInCodeInput)
        #expect(errorModel.signInNote == nil)
        #expect(errorModel.signInCodeInput.isEmpty)
        #expect(errorModel.failure != nil)

        // Historical waitingForSignIn entry followed by passed .signedIn hides paste box immediately.
        let passPolls = Locked(0)
        let passGate = Locked(false)
        let showsBeforeDone = Locked<[Bool]>([])
        let finishedResponse = passing(3)
        let passedOwner = owner(answers: [
            Fixtures.request(
                requestID, state: .pickedUp,
                progress: [Fixtures.progress(.signedIn, .waitingForSignIn)], updated: 1),
        ])
        let passBox = Locked<AddCredentialModel?>(nil)
        passedOwner.script { answers in
            answers.helperRequest = { id, _, _ in
                let poll = passPolls.update { $0 += 1; return $0 }
                let shows = await MainActor.run { passBox.value?.showsSignInCodeInput ?? false }
                showsBeforeDone.update { $0.append(shows) }
                switch poll {
                case 1:
                    return Fixtures.request(
                        id, state: .pickedUp,
                        progress: [Fixtures.progress(.signedIn, .waitingForSignIn)], updated: 1)
                case 2:
                    while !passGate.value { try? await Task.sleep(for: .milliseconds(10)) }
                    return Fixtures.request(
                        id, state: .pickedUp,
                        progress: [
                            Fixtures.progress(.signedIn, .waitingForSignIn),
                            Fixtures.progress(.signedIn, .passed),
                            Fixtures.progress(.testPrompt, .running),
                        ], updated: 2)
                default:
                    return finishedResponse
                }
            }
        }
        let passModel = makeModel(passedOwner, tables: Self.terminalCodeTables)
        passBox.update { $0 = passModel }
        await start(passModel, .gemini)
        let passTask = Task { await passModel.signIn() }
        #expect(await ShellFixtures.eventually { passModel.showsSignInCodeInput })
        passGate.value = true
        await passTask.value
        #expect(passModel.step == .done)
        #expect(showsBeforeDone.value.last == false)
        #expect(!passModel.showsSignInCodeInput)
        #expect(passModel.signInNote == nil)
    }

    // MARK: install

    private let offer = InstallOffer(installable: true, what: "Claude Code", sourceURL: URL(string: "https://example.invalid/install.sh"))

    @Test("a missing tool shows what will be installed and from where, with Install and Cancel")
    func installAsk() async {
        let owner = owner(answers: [
            Fixtures.request(requestID, progress: [Fixtures.progress(.toolInstalled, .waitingForInstall, install: offer)], updated: 1)
        ])
        let model = makeModel(owner)
        await start(model)
        let task = Task { await model.signIn() }
        #expect(await ShellFixtures.eventually { model.installAsk != nil })
        #expect(model.installAsk?.text == "Claude Code is not installed. Leverage can install it from claude.ai.")
        #expect(model.installAsk?.canInstall == true)
        model.cancel()
        await task.value
    }

    @Test("a token with opencode missing shows what will be installed and from where, like a login's tool")
    func tokenInstallAsk() async {
        let opencode = InstallOffer(installable: true, what: "OpenCode", sourceURL: URL(string: "https://opencode.ai/v2/install"))
        let owner = owner(answers: [
            Fixtures.request(
                requestID, progress: [Fixtures.progress(.toolInstalled, .waitingForInstall, install: opencode)], updated: 1)
        ])
        let model = makeModel(owner)
        await start(model, .openrouter, name: "Team")
        model.token = Self.madeUpToken
        let task = Task { await model.addToken() }
        #expect(await ShellFixtures.eventually { model.installAsk != nil })
        #expect(model.installAsk?.text == "OpenCode is not installed. Leverage can install it from opencode.ai.")
        #expect(model.installAsk?.canInstall == true)
        model.cancel()
        await task.value
    }

    @Test("a token whose opencode never appears says OpenCode is not installed, with Retry")
    func tokenNotInstalledLine() async {
        let model = makeModel(owner(answers: [failing(.toolInstalled, .notInstalled)]))
        await start(model, .openrouter, name: "Team")
        model.token = Self.madeUpToken
        await model.addToken()
        #expect(model.checks.first?.state == .failed)
        #expect(model.failure == "OpenCode is not installed.")
        #expect(model.canRetry)
    }

    @Test("Install sends install_tool for that provider under a new key and says it is installing")
    func installSends() async {
        let owner = owner(answers: [
            Fixtures.request(requestID, progress: [Fixtures.progress(.toolInstalled, .waitingForInstall, install: offer)], updated: 1)
        ])
        let install = installRequestID
        let finished = Locked(false)
        owner.script { answers in
            let before = answers.helperRequest
            answers.helperRequest = { id, wait, after in
                if id == install {
                    return finished.value
                        ? Fixtures.request(install, kind: .installTool, state: .finished, result: Fixtures.finished())
                        : Fixtures.request(install, kind: .installTool, state: .pickedUp)
                }
                return try await before(id, wait, after)
            }
            answers.installTool = { _, key in Fixtures.plain(.installTool, key: key, helperRequest: install) }
        }
        let model = makeModel(owner)
        await start(model)
        let task = Task { await model.signIn() }
        #expect(await ShellFixtures.eventually { model.installAsk != nil })
        let installTask = Task { await model.install() }
        #expect(await ShellFixtures.eventually { model.isInstalling })
        #expect(model.installNote == "Installing Claude Code…")
        finished.value = true
        await installTask.value
        let sent = Fixtures.calls(owner, .installTool)
        #expect(sent.count == 1)
        #expect(sent.first?.path["provider"] == "claude")
        #expect(sent.first?.key != nil)
        #expect(!model.isInstalling)
        #expect(model.installNote == "Checking for Claude Code…")
        model.cancel()
        await task.value
    }

    @Test("when the install request fails, the sheet says so and Install can be tried again")
    func installFails() async {
        let owner = owner(answers: [
            Fixtures.request(requestID, progress: [Fixtures.progress(.toolInstalled, .waitingForInstall, install: offer)], updated: 1)
        ])
        let install = installRequestID
        owner.script { answers in
            let before = answers.helperRequest
            answers.helperRequest = { id, wait, after in
                if id == install {
                    return Fixtures.request(install, kind: .installTool, state: .failed, result: Fixtures.finished(.failed))
                }
                return try await before(id, wait, after)
            }
            answers.installTool = { _, key in Fixtures.plain(.installTool, key: key, helperRequest: install) }
        }
        let model = makeModel(owner)
        await start(model)
        let task = Task { await model.signIn() }
        #expect(await ShellFixtures.eventually { model.installAsk != nil })
        await model.install()
        #expect(model.installFailure == "The install did not finish. Try again.")
        #expect(!model.isInstalling)
        await model.install()
        let keys = Fixtures.calls(owner, .installTool).map(\.key)
        #expect(keys.count == 2 && keys[0] != keys[1])
        model.cancel()
        await task.value
    }

    @Test("a timed-out install keeps its request and retry does not submit a duplicate")
    func installFollowerExpires() async {
        let add = requestID
        let install = installRequestID
        let waiting = Fixtures.request(
            add, progress: [Fixtures.progress(.toolInstalled, .waitingForInstall, install: offer)], updated: 1)
        let passed = passing()
        let reached = Locked(false)
        let installWaits = Locked([Int?]())
        let api = owner(answers: [waiting])
        api.script {
            $0.helperRequest = { id, wait, _ in
                if id == install {
                    installWaits.update { $0.append(wait) }
                    return reached.value
                        ? Fixtures.request(install, kind: .installTool, state: .finished, result: Fixtures.finished())
                        : Fixtures.request(install, kind: .installTool, state: .pickedUp)
                }
                return reached.value ? passed : waiting
            }
            $0.installTool = { _, key in Fixtures.plain(.installTool, key: key, helperRequest: install) }
        }
        let model = AddCredentialModel(
            api: api, credentialID: credentialID, onAdded: {}, timing: .init(
                waitSeconds: 1, idleDelay: .milliseconds(1), retryDelay: .milliseconds(1),
                giveUpAfter: .milliseconds(120)), helper: FakeAppRuntime().helper)
        await start(model)
        let addTask = Task { await model.signIn() }
        #expect(await ShellFixtures.eventually { model.installAsk != nil })
        await model.install()
        #expect(!model.isInstalling)
        #expect(model.installFailure == "Leverage stopped waiting for the installer. You can check its status.")
        #expect(model.installButton == .installCheckStatus)
        await addTask.value
        #expect(model.canRetry)
        reached.value = true
        await model.install()
        #expect(model.installFailure == nil)
        #expect(model.step == .done)
        #expect(Fixtures.calls(api, .addCredential).count == 2)
        #expect(Fixtures.calls(api, .installTool).count == 1)
        #expect(installWaits.value.last == 0)
        model.cancel()
        await addTask.value
    }

    /// An Add which already stopped on a missing executable. The first Install is
    /// slow. Tests can advance its status between clicks, as the helper would.
    /// `giveUpAfter` is how long a status wait runs before it gives up; a test
    /// whose later steps must each finish inside it asks for a longer one,
    /// scaled by the run's patience. A longer window reduces the chance that
    /// a busy main actor, as with the tests in parallel, ends a wait early;
    /// it does not remove it.
    private func slowInstall(
        api: FakeOwnerAPI, status: Locked<HelperRequestStatus>, replacement: UUID,
        giveUpAfter: Duration = .milliseconds(100)
    ) async -> AddCredentialModel {
        let original = installRequestID
        let submissions = Locked(0)
        let replacementReads = Locked(0)
        // A follow gives up on this clock, which moves only when the original
        // install is read: each read of it ends the follow that made it, and
        // no follow of the replacement ends. On
        // the wall clock a parallel run that keeps the main actor busy for
        // `giveUpAfter` ended the replacement's follow before its answer.
        let origin = ContinuousClock.now
        let elapsed = Locked(Duration.zero)
        api.script { answers in
            let addStatus = answers.helperRequest
            answers.helperRequest = { id, wait, after in
                if id == original {
                    elapsed.update { $0 += giveUpAfter }
                    return status.value
                }
                if id == replacement {
                    let first = replacementReads.update { $0 += 1; return $0 == 1 }
                    return first ? Fixtures.request(id, kind: .installTool, state: .queued)
                        : Fixtures.request(id, kind: .installTool, state: .finished, result: Fixtures.finished())
                }
                return try await addStatus(id, wait, after)
            }
            answers.installTool = { _, key in
                let first = submissions.update { $0 += 1; return $0 == 1 }
                return Fixtures.plain(.installTool, key: key, helperRequest: first ? original : replacement)
            }
        }
        let model = AddCredentialModel(
            api: api, credentialID: credentialID, onAdded: {}, timing: .init(
                waitSeconds: 1, idleDelay: .milliseconds(2), retryDelay: .milliseconds(1),
                giveUpAfter: giveUpAfter, now: { origin + elapsed.value }), helper: FakeAppRuntime().helper)
        await start(model)
        await model.signIn()
        await model.install()
        #expect(model.installButton == .installCheckStatus)
        return model
    }

    @Test("Retry reads a slow install's terminal result before submitting another", arguments: [true, false])
    func retryReadsLateInstall(passed: Bool) async {
        let api = owner(answers: [failing(.toolInstalled, .notInstalled, install: offer), passing()])
        let id = installRequestID
        let status = Locked(Fixtures.request(id, kind: .installTool, state: .pickedUp))
        let model = await slowInstall(api: api, status: status, replacement: UUID())
        await model.install() // Check status while the original installer is running.
        #expect(model.installFailure == CredentialsCopy.installPendingRetry.text)
        #expect(model.installButton == .installRetry)
        status.value = passed ? Fixtures.request(id, kind: .installTool, state: .finished, result: Fixtures.finished())
            : Fixtures.request(id, kind: .installTool, state: .failed, result: Fixtures.finished(.failed,
                failing: [.init(check: .toolInstalled, passed: false, failure: .noAnswer)]))
        await model.install() // Retry after the helper reported its outcome.
        #expect(Fixtures.calls(api, .installTool).count == 1)
        #expect(model.step == (passed ? .done : .checking))
        #expect(model.installFailure == (passed ? nil : CredentialsCopy.installVersionFailed.text))
        #expect(Fixtures.calls(api, .addCredential).count == (passed ? 2 : 1))
    }

    @Test("Retry follows a replacement install to completion")
    func retryFollowsReplacement() async {
        let api = owner(answers: [failing(.toolInstalled, .notInstalled, install: offer), passing()])
        let id = installRequestID
        let status = Locked(Fixtures.request(id, kind: .installTool, state: .queued))
        let replacement = UUID()
        let model = await slowInstall(api: api, status: status, replacement: replacement, giveUpAfter: Patience.scaled(.seconds(1)))
        #expect(model.installFailure == CredentialsCopy.installQueuedCheckStatus.text)
        await model.install()
        #expect(model.installFailure == CredentialsCopy.installQueuedRetry.text)
        status.value = Fixtures.request(id, kind: .installTool, state: .pickedUp)
        let replacementWaits = Locked([Int?]())
        api.script {
            let before = $0.helperRequest
            $0.helperRequest = { request, wait, after in
                if request == replacement { replacementWaits.update { $0.append(wait) } }
                return try await before(request, wait, after)
            }
        }
        await model.install()
        #expect(replacementWaits.value == [1, 1])
        #expect(Fixtures.calls(api, .installTool).count == 2)
        #expect(model.step == .done)
        #expect(model.installFailure == nil)
    }

    @Test("failed status reads preserve the install; a missing request permits a fresh Install")
    func installStatusErrors() async {
        let id = installRequestID
        let api = owner(answers: [failing(.toolInstalled, .notInstalled, install: offer)])
        let errorCode = Locked(TransportErrorCode.serviceUnavailable)
        api.script {
            let add = $0.helperRequest
            $0.helperRequest = { request, wait, after in
                if request == id { throw TransportError(code: errorCode.value, message: "unavailable") }
                return try await add(request, wait, after)
            }
            $0.installTool = { _, key in Fixtures.plain(.installTool, key: key, helperRequest: id) }
        }
        let model = makeModel(api)
        await start(model)
        await model.signIn()
        await model.install()
        #expect(model.installFailure == CredentialsCopy.installStatusUnavailable.text)
        #expect(model.installButton == .installCheckStatus)
        await model.install()
        #expect(model.installFailure == CredentialsCopy.installStatusRetry.text)
        #expect(model.installButton == .installRetry)
        await model.install() // Even an explicit Retry needs a readable prior status.
        #expect(Fixtures.calls(api, .installTool).count == 1)
        errorCode.value = .notFound
        await model.install()
        #expect(model.installFailure == CredentialsCopy.installRequestMissing.text)
        #expect(Fixtures.calls(api, .installTool).count == 1)
        await model.install()
        #expect(Fixtures.calls(api, .installTool).count == 2)
    }

    @Test("an unanswered replacement is recovered with the original key and body")
    func retryLostReplacementAnswer() async {
        let id = installRequestID
        let replacement = UUID()
        let api = owner(answers: [failing(.toolInstalled, .notInstalled, install: offer), passing()])
        let status = Locked(Fixtures.request(id, kind: .installTool, state: .pickedUp))
        let model = await slowInstall(api: api, status: status, replacement: replacement, giveUpAfter: Patience.scaled(.seconds(1)))
        await model.install()
        let loseAnswer = Locked(true)
        api.script {
            $0.installTool = { _, key in
                if loseAnswer.value { throw URLError(.networkConnectionLost) }
                return Fixtures.plain(.installTool, key: key, helperRequest: replacement)
            }
        }
        await model.install()
        status.value = Fixtures.request(id, kind: .installTool, state: .failed, result: Fixtures.finished(.failed))
        loseAnswer.value = false
        await model.install()
        let calls = Fixtures.calls(api, .installTool)
        #expect(calls.count == 3)
        #expect(calls.first?.body == .object(["confirmed": .bool(true)]))
        #expect(calls.last?.body == .object(["confirmed": .bool(true), "previous_request_id": .string(id.contractString)]))
        #expect(calls.dropFirst().first?.key == calls.last?.key && calls.dropFirst().first?.body == calls.last?.body)
        #expect(model.step == .done)
    }

    @Test("a successful install restarts an Add that reports missing just after the install")
    func installBeforeAddEnds() async {
        let id = installRequestID
        let waiting = Fixtures.request(requestID, progress: [Fixtures.progress(.toolInstalled, .waitingForInstall, install: offer)])
        let missing = failing(.toolInstalled, .notInstalled, install: offer)
        let passed = passing()
        let endOriginalAdd = Locked(false)
        let missingReported = Locked(false)
        let api = owner(answers: [waiting])
        api.script {
            $0.helperRequest = { request, _, _ in
                if request == id { return Fixtures.request(id, kind: .installTool, state: .finished, result: Fixtures.finished()) }
                if !endOriginalAdd.value { return waiting }
                return missingReported.update { reported in
                    defer { reported = true }
                    return reported ? passed : missing
                }
            }
            $0.installTool = { _, key in Fixtures.plain(.installTool, key: key, helperRequest: id) }
        }
        let model = makeModel(api)
        await start(model)
        let add = Task { await model.signIn() }
        #expect(await ShellFixtures.eventually { model.installAsk != nil })
        await model.install()
        #expect(model.installNote == "Checking for Claude Code…")
        endOriginalAdd.value = true
        await add.value
        #expect(model.step == .done)
        #expect(Fixtures.calls(api, .addCredential).count == 2)
        #expect(Fixtures.calls(api, .installTool).count == 1)
    }

    @Test("switching providers after a refused Add does not recover the prior provider's installer",
          arguments: [false, true])
    func newProviderInstall(unanswered: Bool) async throws {
        let api = owner(answers: [failing(.toolInstalled, .notInstalled, install: offer)])
        let first = installRequestID, second = UUID(), check = requestID
        let status = Locked(Fixtures.request(first, kind: .installTool, state: .pickedUp))
        let model: AddCredentialModel
        if unanswered {
            api.script { $0.installTool = { _, _ in throw URLError(.networkConnectionLost) } }
            model = makeModel(api)
            await start(model)
            await model.signIn()
            await model.install()
        } else {
            model = await slowInstall(api: api, status: status, replacement: second)
            await model.install() // The old request has been picked up and offers Retry.
        }
        let oldReads = Locked(0)
        api.script { answers in
            answers.addCredential = { request, key in
                if request.provider == .claude {
                    return .refused(.init(code: .duplicateName, ruleID: nil, reason: nil), key: key.value, command: .addCredential)
                }
                return .completed(.init(credentialID: request.credentialID, helperRequestID: check), key: key.value, command: .addCredential)
            }
            let prior = answers.helperRequest
            answers.helperRequest = { id, wait, after in
                if id == first { oldReads.update { $0 += 1 }; return status.value }
                if id == second { return Fixtures.request(second, kind: .installTool, state: .finished, result: Fixtures.finished()) }
                return try await prior(id, wait, after)
            }
            answers.installTool = { _, key in Fixtures.plain(.installTool, key: key, helperRequest: second) }
        }
        await model.retry()
        try #require(model.step == .nameIt)
        model.back()
        model.pick(.codex)
        await model.signIn()
        #expect(model.installButton == .installButton)
        await model.install()
        let commands = Fixtures.calls(api, .installTool)
        try #require(commands.count == 2)
        #expect(oldReads.value == 0)
        #expect(commands[0].key != commands[1].key)
        #expect(commands[1].path["provider"] == "codex")
        #expect(commands[1].body == .object(["confirmed": .bool(true)]))
    }

    @Test("Copy uses the trusted catalog's exact command for each installable tool", arguments: [
        (Provider.claude, "curl -fsSL https://claude.ai/install.sh | bash"),
        (.codex, "curl -fsSL https://chatgpt.com/codex/install.sh | sh"),
        (.gemini, "curl -fsSL https://antigravity.google/cli/install.sh | bash"),
        (.grok, "curl -fsSL https://x.ai/cli/install.sh | bash"),
        (.openaiApi, "curl -fsSL https://opencode.ai/v2/install | bash"),
    ])
    func copiesManualCommand(provider: Provider, expected: String) async throws {
        let waiting = Fixtures.request(
            requestID, progress: [Fixtures.progress(.toolInstalled, .waitingForInstall, install: offer)], updated: 1)
        let model = makeModel(owner(answers: [waiting]))
        await start(model, provider)
        model.token = "synthetic-token-that-must-not-be-copied"
        let task = Task { if model.isToken { await model.addToken() } else { await model.signIn() } }
        #expect(await ShellFixtures.eventually { model.installAsk != nil })
        let manual = try #require(model.installAsk?.manual)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(manual.copy(to: board))
        #expect(manual.text == expected)
        #expect(board.string(forType: .string) == expected)
        model.cancel()
        await task.value
    }

    @Test("every catalog installer has a pinned documented manual command")
    func manualInstallerCatalogCoverage() {
        let expected: Set = [
            "curl -fsSL https://claude.ai/install.sh | bash",
            "curl -fsSL https://chatgpt.com/codex/install.sh | sh",
            "curl -fsSL https://antigravity.google/cli/install.sh | bash",
            "curl -fsSL https://x.ai/cli/install.sh | bash",
            "curl -fsSL https://opencode.ai/v2/install | bash",
        ]
        let manuals = (ProviderCatalog.entries + ProviderCatalog.tokenEntries).compactMap { entry in
            entry.installer.value.flatMap { AddCredentialModel.ManualInstall(installer: $0, executable: entry.toolName) }
        }
        #expect(Set(manuals.map(\.text)) == expected)
        #expect(manuals.allSatisfy { $0.copyLabel == .copyCommand })
    }

    @Test("a binary installer refuses to build a manual command when its manualScript is not permitted")
    func manualBinaryInstallRefusesUnpermittedScript() {
        let wrongHost = Installer(
            kind: .binary(
                binaryURL: "https://x.ai/cli/grok-{version}-macos-aarch64", installFolder: ".grok/bin",
                signingTeam: "5Y6N3AJ54S", manualScript: URL(string: "https://evil.example.invalid/install.sh")!),
            url: URL(string: "https://x.ai/cli/stable")!, allowedHosts: ["x.ai"])
        #expect(AddCredentialModel.ManualInstall(installer: wrongHost, executable: "grok") == nil)

        let plainHTTP = Installer(
            kind: .binary(
                binaryURL: "https://x.ai/cli/grok-{version}-macos-aarch64", installFolder: ".grok/bin",
                signingTeam: "5Y6N3AJ54S", manualScript: URL(string: "http://x.ai/cli/install.sh")!),
            url: URL(string: "https://x.ai/cli/stable")!, allowedHosts: ["x.ai"])
        #expect(AddCredentialModel.ManualInstall(installer: plainHTTP, executable: "grok") == nil)
    }

    @Test("the clipboard command quotes URL metacharacters for zsh and sh without running the installer")
    func manualCommandShellSyntax() async throws {
        let url = try #require(URL(string: "https://download.example.invalid/install?channel=it's-safe&cpu=arm64"))
        let installer = Installer(kind: .script(shell: "/bin/sh"), url: url, allowedHosts: ["download.example.invalid"])
        let manual = try #require(AddCredentialModel.ManualInstall(installer: installer, executable: "tool"))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(manual.copy(to: board))
        let copied = try #require(board.string(forType: .string))
        #expect(copied == "curl -fsSL 'https://download.example.invalid/install?channel=it'\\''s-safe&cpu=arm64' | sh")
        // Replace both programs before evaluating the pasted text. curl prints its
        // single URL argument, and sh copies the pipe through without executing it.
        let rehearsal = """
            curl() { [ "$#" = 2 ] && [ "$1" = '-fsSL' ] && printf '%s' "$2"; }
            sh() { /bin/cat; }
            \(copied)
            """
        for shell in ["/bin/zsh", "/bin/sh"] {
            let arguments = (shell == "/bin/zsh" ? ["-f"] : []) + ["-c", rehearsal]
            let status = try await Subprocess.run(.init(executable: shell, arguments: arguments,
                environment: [:], timeLimit: .seconds(5)))
            #expect(status.succeeded)
            #expect(String(decoding: status.standardOutput, as: UTF8.self) == url.absoluteString)
        }
    }

    @Test("a final missing-tool result keeps manual install available and Retry checks again")
    func manualInstallAfterAddDeadline() async throws {
        let model = makeModel(owner(answers: [failing(.toolInstalled, .notInstalled, install: offer), passing()]))
        await start(model)
        await model.signIn()
        #expect(model.canRetry)
        #expect(model.installAsk?.manual?.copyLabel == .copyCommand)
        await model.retry()
        #expect(model.step == .done)
        #expect(model.installAsk == nil)
    }

    @Test("the install outcome uses bounded copy for each failed stage", arguments: [
        (HelperCheckFailure?.some(.rejected), CredentialsCopy.installAddressRejected),
        (.unreachable, .installDownloadFailed), (.notInstalled, .installExecutableMissing),
        (.noAnswer, .installVersionFailed), (.timedOut, .installExecutionTimedOut), (nil, .installExecutionFailed),
    ])
    func installResultCopy(failure: HelperCheckFailure?, expected: CredentialsCopy) async {
        let install = installRequestID
        let waiting = Fixtures.request(
            requestID, progress: [Fixtures.progress(.toolInstalled, .waitingForInstall, install: offer)], updated: 1)
        let api = owner(answers: [waiting])
        api.script {
            $0.helperRequest = { id, _, _ in
                if id == install {
                    return Fixtures.request(install, kind: .installTool, state: .failed, result: Fixtures.finished(
                        .failed, failing: [.init(check: .toolInstalled, passed: false, failure: failure)]))
                }
                return waiting
            }
            $0.installTool = { _, key in Fixtures.plain(.installTool, key: key, helperRequest: install) }
        }
        let model = makeModel(api)
        await start(model)
        let task = Task { await model.signIn() }
        #expect(await ShellFixtures.eventually { model.installAsk != nil })
        await model.install()
        #expect(model.installFailure == expected.text)
        #expect(model.installAsk?.manual != nil)
        model.cancel()
        await task.value
    }

    @Test("after an automatic install fails, manual installation continues the same Add")
    func manualInstallContinues() async throws {
        let add = requestID
        let install = installRequestID
        let waitingProgress = Fixtures.progress(.toolInstalled, .waitingForInstall, install: offer)
        let waiting = Fixtures.request(add, progress: [waitingProgress], updated: 1)
        let passed = Fixtures.request(
            add, state: .finished, progress: [
                waitingProgress, Fixtures.progress(.toolInstalled, .passed),
                Fixtures.progress(.signedIn, .passed), Fixtures.progress(.testPrompt, .passed),
            ], result: Fixtures.finished(), updated: 2)
        let manualInstalled = Locked(false)
        let api = owner(answers: [waiting])
        api.script {
            $0.helperRequest = { id, _, _ in
                if id == install {
                    return Fixtures.request(install, kind: .installTool, state: .failed, result: Fixtures.finished(
                        .failed, failing: [.init(check: .toolInstalled, passed: false, failure: .rejected)]))
                }
                return manualInstalled.value ? passed : waiting
            }
            $0.installTool = { _, key in Fixtures.plain(.installTool, key: key, helperRequest: install) }
        }
        let model = makeModel(api)
        await start(model)
        let task = Task { await model.signIn() }
        #expect(await ShellFixtures.eventually { model.installAsk != nil })
        await model.install()
        #expect(model.installFailure == "Leverage refused the download: its address or its signature is not the vendor’s.")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let manual = try #require(model.installAsk?.manual)
        #expect(manual.copy(to: board))
        #expect(board.string(forType: .string) == "curl -fsSL https://claude.ai/install.sh | bash")
        manualInstalled.value = true
        await task.value
        #expect(model.step == .done)
        #expect(model.installAsk == nil)
        #expect(Fixtures.calls(api, .addCredential).count == 1)
    }

    @Test("manual archive instructions copy a download URL")
    func copiesArchiveLink() throws {
        let url = URL(string: "https://archive.example.invalid/tool.tar.gz")!
        let archive = Installer(kind: .archive(program: "tool"), url: url, allowedHosts: ["archive.example.invalid"])
        let manual = try #require(AddCredentialModel.ManualInstall(installer: archive, executable: "tool"))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(manual.copy(to: board))
        #expect(manual == .archive(url, program: "tool", executable: "tool"))
        #expect(manual.copyLabel.text == "Copy link")
        #expect(manual.instructions.contains("Download and unpack the archive"))
        #expect(board.string(forType: .string) == url.absoluteString)
    }

    @Test("when the helper says it cannot install a tool, even one the catalog can install, the sheet gives the plain sentence and no Install button")
    func cannotInstall() async {
        let none = InstallOffer(installable: false, what: "Grok Build", sourceURL: nil)
        let owner = owner(answers: [
            Fixtures.request(requestID, progress: [Fixtures.progress(.toolInstalled, .waitingForInstall, install: none)], updated: 1)
        ])
        let model = makeModel(owner)
        await start(model, .grok)
        let task = Task { await model.signIn() }
        #expect(await ShellFixtures.eventually { model.installAsk != nil })
        #expect(model.installAsk?.text == "Leverage can't install Grok Build yet. Install it, and Leverage continues on its own.")
        #expect(model.installAsk?.canInstall == false)
        await model.install()
        #expect(Fixtures.calls(owner, .installTool).isEmpty)
        model.cancel()
        await task.value
    }

    @Test("a missing Grok Build is offered from x.ai, with Install and its vendor command")
    func grokInstallOffer() async throws {
        let source = try #require(URL(string: "https://x.ai/cli/stable"))
        let grok = InstallOffer(installable: true, what: "Grok Build", sourceURL: source)
        let owner = owner(answers: [
            Fixtures.request(requestID, progress: [Fixtures.progress(.toolInstalled, .waitingForInstall, install: grok)], updated: 1)
        ])
        let model = makeModel(owner)
        await start(model, .grok)
        let task = Task { await model.signIn() }
        #expect(await ShellFixtures.eventually { model.installAsk != nil })
        #expect(model.installAsk?.canInstall == true)
        #expect(model.installAsk?.text.contains("Grok Build") == true)
        #expect(model.installAsk?.text.contains("x.ai") == true)
        #expect(model.installAsk?.manual == .vendorScript("curl -fsSL https://x.ai/cli/install.sh | bash"))
        // Install does not run xAI's script; the copied command does, and the sheet says what more it may do.
        #expect(model.installAsk?.manual?.instructions
            == "Or paste the vendor’s own command into Terminal. Unlike Install, the vendor’s script may also change your shell’s startup file and add other command names.")
        #expect(model.installAsk?.manual?.copyLabel == .copyCommand)
        model.cancel()
        await task.value
    }

    // MARK: a failed check, and Retry

    @Test("each way a check can fail has one plain line naming the tool")
    func failureWords() async {
        let cases: [(HelperCheck, HelperCheckFailure, String)] = [
            (.toolInstalled, .notInstalled, "Claude Code is not installed."),
            (.signedIn, .notSignedIn, "Claude Code is not signed in."),
            (.testPrompt, .noAnswer, "Claude Code did not answer the short test."),
            (.testPrompt, .rejected, "Claude Code turned the short test down."),
            (.testPrompt, .unreachable, "Claude Code could not be reached. Check this Mac's internet connection."),
            (.signedIn, .timedOut, "Claude Code took too long."),
        ]
        for (check, failure, line) in cases {
            let model = makeModel(owner(answers: [failing(check, failure)]))
            await start(model)
            await model.signIn()
            #expect(model.failure == line, "\(failure)")
            #expect(model.step == .checking)
            #expect(model.checks.first { $0.check == check }?.state == .failed)
            #expect(BannedTerms.found(in: line).isEmpty)
        }
    }

    @Test("a failed check stays in the sheet with one line; nothing is added and the sheet does not close")
    func failureStays() async {
        let added = Locked(0)
        let model = makeModel(owner(answers: [failing(.signedIn, .notSignedIn)]), added: added)
        await start(model)
        await model.signIn()
        #expect(model.failure != nil)
        #expect(model.canRetry)
        #expect(added.value == 0)
    }

    @Test("Retry supersedes the old login using a fresh credential id and command key")
    func retry() async {
        let owner = owner(answers: [failing(.signedIn, .notSignedIn), passing()])
        let model = makeModel(owner)
        await start(model)
        await model.signIn()
        await model.retry()
        let adds = Fixtures.calls(owner, .addCredential)
        #expect(adds.count == 2)
        #expect(adds[0].key != adds[1].key)
        guard case .object(let first)? = adds[0].body, case .object(let second)? = adds[1].body else {
            Issue.record("Both Add commands need a request body")
            return
        }
        #expect(first["credential_id"] != second["credential_id"])
        #expect(second["retry_login_id"] == first["credential_id"])
        #expect(model.step == .done)
        #expect(model.failure == nil)
    }

    @Test("closing during the install wait and reopening restores the same check and install offer")
    func resumeUnfinished() async {
        let waiting = Fixtures.request(requestID, progress: [Fixtures.progress(.toolInstalled, .waitingForInstall, install: offer)])
        let owner = owner(answers: [waiting])
        let first = makeModel(owner)
        await start(first, .claude, name: "Example")
        let initialCheck = Task { await first.signIn() }
        #expect(await ShellFixtures.eventually { first.installAsk != nil })
        #expect(!first.canRetry)
        first.cancel()
        await initialCheck.value

        let login = PendingLogin(id: credentialID, provider: .claude, name: "Example",
                                 helperRequestID: requestID, state: .waitingForInstall)
        owner.script { $0.credentials = { CredentialsList(credentials: [], pendingLogins: [login], asOfSeq: 4) } }
        let reopened = makeModel(owner)
        await reopened.load()
        let resumedCheck = Task { await reopened.resume(login) }
        #expect(await ShellFixtures.eventually { reopened.installAsk == first.installAsk })
        #expect(reopened.canRetry)
        let finished = passing()
        owner.script { $0.helperRequest = { _, _, _ in finished } }
        await resumedCheck.value
        #expect(reopened.step == .done)
        #expect(Fixtures.calls(owner, .addCredential).count == 1)
        #expect(Fixtures.calls(owner, .getHelperRequest).allSatisfy { $0.path["id"] == requestID.contractString })
    }

    @Test("installing while resuming an unfinished login keeps its original check")
    func installDuringResume() async throws {
        let waiting = Fixtures.request(requestID, progress: [Fixtures.progress(.toolInstalled, .waitingForInstall, install: offer)])
        let login = PendingLogin(id: credentialID, provider: .claude, name: "Example",
                                 helperRequestID: requestID, state: .waitingForInstall)
        let owner = owner(answers: [waiting])
        let installed = installRequestID
        let passed = passing()
        let canSignIn = Locked(false)
        owner.script {
            $0.credentials = { CredentialsList(credentials: [], pendingLogins: [login], asOfSeq: 4) }
            $0.installTool = { _, key in Fixtures.plain(.installTool, key: key, helperRequest: installed) }
            $0.helperRequest = { id, _, _ in
                if id == installed {
                    return Fixtures.request(id, kind: .installTool, state: .finished, result: Fixtures.finished())
                }
                return canSignIn.value ? passed : waiting
            }
        }
        let model = makeModel(owner)
        await model.load()
        let resumed = Task { await model.resume(login) }
        defer { model.cancel() }
        try #require(await ShellFixtures.eventually { model.installAsk != nil && model.canRetry })
        let installation = Task { await model.install() }
        #expect(await ShellFixtures.eventually { model.installNote == "Checking for Claude Code…" })
        canSignIn.value = true
        await installation.value
        await resumed.value
        #expect(model.step == .done)
        #expect(Fixtures.calls(owner, .addCredential).isEmpty)
    }

    @Test("Resume after a local wait expires follows the same check")
    func resumeAfterTimeout() async {
        let owner = owner(answers: [Fixtures.request(requestID, state: .pickedUp)])
        let model = AddCredentialModel(
            api: owner, credentialID: credentialID, onAdded: {},
            timing: FollowTiming(waitSeconds: 0, idleDelay: .milliseconds(2), retryDelay: .milliseconds(2),
                                 giveUpAfter: .milliseconds(50)), helper: FakeAppRuntime().helper)
        await start(model)
        await model.signIn()
        #expect(model.canResumeLogin)
        let finished = passing()
        owner.script { $0.helperRequest = { _, _, _ in finished } }
        await model.signIn()
        #expect(model.step == .done)
        #expect(Fixtures.calls(owner, .addCredential).count == 1)
    }

    @Test("a retry racing confirmation recognizes the verified login without another Add")
    func retryAfterConfirmation() async {
        let owner = owner(answers: [passing()])
        let id = credentialID
        owner.script {
            $0.addCredential = { _, _ in throw TransportError(code: .notFound, message: "No such unfinished login") }
            $0.credentials = { CredentialsList(credentials: [Fixtures.credential(id, name: "Example")], asOfSeq: 7) }
        }
        let model = makeModel(owner)
        await model.resume(PendingLogin(id: id, provider: .claude, name: "Example", helperRequestID: nil, state: .failed),
                           retryImmediately: true)
        #expect(model.step == .done)
        #expect(model.currentLoginID == id)
        #expect(Fixtures.calls(owner, .addCredential).count == 1)
    }

    @Test("a stale Retry adopts only the verified replacement for this login",
          arguments: [true, false])
    func retryAfterReplacement(hasReplacement: Bool) async {
        let owner = owner(answers: [passing()])
        let retired = UUID(), replacement = UUID()
        let otherProvider = Fixtures.credential(UUID(), name: "Example", provider: .codex, lastVerifiedAt: Date())
        let otherName = Fixtures.credential(UUID(), name: "example", lastVerifiedAt: Date())
        let token = CredentialWithReading(credential: Credential(
            id: UUID(), kind: .apiToken, provider: .claude, name: "Example", position: 1,
            lastVerifiedAt: Date()))
        let matching = Fixtures.credential(replacement, name: "  Example  ", lastVerifiedAt: Date())
        let credentials = [otherProvider, otherName, token] + (hasReplacement ? [matching] : [])
        owner.script {
            $0.addCredential = { _, _ in throw TransportError(code: .notFound, message: "No such unfinished login") }
            $0.credentials = { CredentialsList(credentials: credentials, asOfSeq: 7) }
        }
        let model = makeModel(owner)
        await model.resume(PendingLogin(id: retired, provider: .claude, name: "Example", helperRequestID: nil, state: .failed),
                           retryImmediately: true)
        #expect(model.step == (hasReplacement ? .done : .nameIt))
        #expect(model.currentLoginID == (hasReplacement ? replacement : nil))
        #expect(Fixtures.calls(owner, .addCredential).count == 1)
    }

    @Test("a stale Retry preserves another sheet's Remove and a new Sign in can use the same name")
    func retryAfterRemoval() async throws {
        let owner = owner(answers: [passing()])
        let oldID = UUID(), checkID = UUID()
        owner.script {
            $0.addCredential = { request, key in
                if request.retryLoginID != nil { throw TransportError(code: .notFound, message: "No such unfinished login") }
                return .completed(AddCredentialResult(credentialID: request.credentialID, helperRequestID: checkID),
                                  key: key.value, command: .addCredential)
            }
        }
        let model = makeModel(owner)
        await model.resume(PendingLogin(id: oldID, provider: .claude, name: "Example", helperRequestID: nil, state: .failed),
                           retryImmediately: true)
        #expect(model.step == .nameIt)
        #expect(Fixtures.calls(owner, .addCredential).count == 1)
        await model.signIn()
        #expect(model.step == .done)
        let calls = Fixtures.calls(owner, .addCredential)
        try #require(calls.count == 2)
        #expect(calls[1].body?["retry_login_id"] == nil)
        #expect(calls[1].body?["credential_id"] != calls[0].body?["credential_id"])
        #expect(calls[1].key != calls[0].key)
    }

    @Test("a cancelled sheet cannot resume or supersede after its first read returns")
    func cancelBeforeRecovery() async {
        let owner = owner(answers: [passing()])
        let model = makeModel(owner)
        model.cancel()
        await model.resume(PendingLogin(id: credentialID, provider: .claude, name: "Example",
                                        helperRequestID: requestID, state: .checking), retryImmediately: true)
        #expect(Fixtures.calls(owner, .addCredential).isEmpty)
        #expect(Fixtures.calls(owner, .getHelperRequest).isEmpty)
    }

    @Test("same-name Add follows the server id and an unanswered Retry reuses its key before forgetting exactly once")
    func typedNameAndLostRetry() async throws {
        for provider in [Provider.claude, .gemini] {
            let existing = UUID(), oldCheck = UUID(), nextCheck = UUID()
            let owner = owner(answers: [passing()])
            let runtime = FakeAppRuntime()
            let tries = Locked(0)
            let failed = failing(.signedIn, .notSignedIn)
            let done = passing()
            owner.script {
                $0.addCredential = { request, key in
                    if request.retryLoginID == nil {
                        return .completed(AddCredentialResult(credentialID: existing, helperRequestID: oldCheck),
                                          key: key.value, command: .addCredential)
                    }
                    if tries.update({ $0 += 1; return $0 }) == 1 { throw URLError(.networkConnectionLost) }
                    return .completed(AddCredentialResult(credentialID: request.credentialID, helperRequestID: nextCheck),
                                      key: key.value, command: .addCredential)
                }
                $0.helperRequest = { id, _, _ in id == oldCheck ? failed : done }
            }
            let model = makeModel(owner, runtime: runtime)
            await start(model, provider, name: "Existing")
            await model.signIn()
            await model.retry()
            #expect(runtime.fakeHelper.messages.value.isEmpty)
            await model.retry()
            let adds = Fixtures.calls(owner, .addCredential)
            try #require(adds.count == 3)
            #expect(adds[0].body?["credential_id"] != .string(existing.contractString))
            #expect(adds[1].body?["retry_login_id"] == .string(existing.contractString))
            #expect(adds[1].body == adds[2].body && adds[1].key == adds[2].key)
            #expect(Fixtures.calls(owner, .getHelperRequest).map { $0.path["id"] } == [oldCheck.contractString, nextCheck.contractString])
            let messages = runtime.fakeHelper.messages.value
            try #require(messages.count == 1)
            if case .forget(let id) = messages[0] { #expect(id == existing) }
            else { Issue.record("Confirmed replacement must retire its previous id") }
            #expect(model.step == .done)
        }
    }

    @Test("another name occupying a single-login slot points to its unfinished row")
    func pointsToSingleLogin() async {
        let owner = owner(answers: [passing()])
        let pending = PendingLogin(id: UUID(), provider: .gemini, name: "Earlier", helperRequestID: nil, state: .interrupted)
        owner.script {
            $0.credentials = { CredentialsList(credentials: [], pendingLogins: [pending], asOfSeq: 2) }
            $0.addCredential = { _, _ in throw TransportError(code: .invalid, message: "One login") }
        }
        let model = makeModel(owner, tables: .madeUp(provider: .gemini, runsWork: true, singleLogin: true))
        await start(model, .gemini, name: "Later")
        await model.signIn()
        #expect(model.step == .nameIt)
        #expect(model.nameLine == CredentialsCopy.unfinishedSlot.filled(["name": "Earlier", "provider": "Gemini"]))
    }

    @Test("pressing Sign in again after the network failed sends the same command under the same key")
    func sameKeyAfterNetworkFailure() async {
        let owner = owner(answers: [passing()])
        let id = credentialID
        let request = requestID
        let attempts = Locked(0)
        owner.script {
            $0.addCredential = { _, key in
                if attempts.update({ $0 += 1; return $0 }) == 1 { throw URLError(.networkConnectionLost) }
                return .completed(AddCredentialResult(credentialID: id, helperRequestID: request), key: key.value, command: .addCredential)
            }
        }
        let model = makeModel(owner)
        await start(model)
        await model.signIn()
        #expect(model.failure == ShellCopy.cannotReach.text)
        await model.signIn()
        let keys = Fixtures.calls(owner, .addCredential).map(\.key)
        #expect(keys.count == 2 && keys[0] == keys[1])
        #expect(model.step == .done)
    }

    @Test("a name already used goes back to step 2 with a plain line under the name field")
    func duplicateName() async {
        let owner = owner(answers: [passing()])
        let refusal = Refusal(code: .duplicateName, ruleID: nil, reason: nil)
        owner.script { $0.addCredential = { _, key in .refused(refusal, key: key.value, command: .addCredential) } }
        let model = makeModel(owner)
        await start(model)
        await model.signIn()
        #expect(model.step == .nameIt)
        #expect(model.nameLine == ShellCopy.refusalDuplicateName.text)
        #expect(model.failure == nil)
        model.name = "Another"
        #expect(model.nameLine == nil)
    }

    @Test("after Retry is refused for a duplicate name, editing or going Back starts a fresh Add",
          arguments: [false, true])
    func duplicateOnRetry(goBack: Bool) async throws {
        let api = owner(answers: [passing()])
        let original = credentialID
        let check = requestID
        let duplicate = Refusal(code: .duplicateName, ruleID: nil, reason: nil)
        api.script {
            $0.addCredential = { request, key in
                if request.retryLoginID != nil {
                    return .refused(duplicate, key: key.value, command: .addCredential)
                }
                return .completed(.init(credentialID: request.credentialID, helperRequestID: check),
                                  key: key.value, command: .addCredential)
            }
        }
        let model = makeModel(api)
        await model.resume(.init(id: original, provider: .claude, name: "Existing", helperRequestID: nil, state: .failed),
                           retryImmediately: true)
        #expect(model.step == .nameIt)
        #expect(model.currentLoginID == nil)
        if goBack {
            model.back()
            model.pick(.codex)
        }
        model.name = "New"
        await model.signIn()
        let calls = Fixtures.calls(api, .addCredential)
        try #require(calls.count == 2)
        #expect(calls[1].body?["retry_login_id"] == nil)
        #expect(calls[1].body?["credential_id"] != .string(original.contractString))
        #expect(calls[1].body?["credential_id"] != calls[0].body?["credential_id"])
        #expect(model.step == .done)
    }

    @Test("another refusal of Add shows the sentence for its code with Retry")
    func otherRefusal() async {
        let owner = owner(answers: [passing()])
        owner.script { $0.addCredential = { _, _ in throw TransportError(code: .invalid, message: "never shown") } }
        let model = makeModel(owner)
        await start(model, .gemini)
        await model.signIn()
        #expect(model.failure == ShellCopy.transportInvalid.text)
        #expect(model.canRetry)
    }

    @Test("a 401 while following ends the checks with the signed-out sentence")
    func signedOutWhileFollowing() async {
        let owner = owner(answers: [passing()])
        owner.script { $0.helperRequest = { _, _, _ in throw ShellFixtures.unauthenticated() } }
        let model = makeModel(owner)
        await start(model)
        await model.signIn()
        #expect(model.failure == ShellCopy.transportUnauthenticated.text)
    }

    @Test("a network error while following is waited out: the checks go on and finish")
    func networkWhileFollowing() async {
        let owner = owner(answers: [passing()])
        let attempts = Locked(0)
        owner.script { answers in
            let before = answers.helperRequest
            answers.helperRequest = { id, wait, after in
                if attempts.update({ $0 += 1; return $0 }) <= 2 { throw URLError(.networkConnectionLost) }
                return try await before(id, wait, after)
            }
        }
        let model = makeModel(owner)
        await start(model)
        await model.signIn()
        #expect(model.step == .done)
    }

    @Test("Cancel stops following, does not add, and sends cancel_request once without forgetting the credential")
    func cancel() async throws {
        let added = Locked(0)
        let runtime = FakeAppRuntime()
        let owner = owner(answers: [Fixtures.request(requestID, progress: [Fixtures.progress(.toolInstalled, .running)], updated: 1)])
        let model = makeModel(owner, added: added, runtime: runtime)
        await start(model)
        let task = Task { await model.signIn() }
        #expect(await ShellFixtures.eventually { !Fixtures.calls(owner, .getHelperRequest).isEmpty })
        model.cancel()
        model.cancel()
        await task.value
        let asked = Fixtures.calls(owner, .getHelperRequest).count
        try? await Task.sleep(for: .milliseconds(40))
        #expect(Fixtures.calls(owner, .getHelperRequest).count == asked)
        #expect(added.value == 0)
        #expect(await ShellFixtures.eventually { !runtime.fakeHelper.messages.value.isEmpty })
        let messages = runtime.fakeHelper.messages.value
        #expect(messages.count == 1)
        if case .cancelRequest(let id)? = messages.first {
            #expect(id == requestID)
        } else {
            Issue.record("expected .cancelRequest")
        }
    }

    // MARK: API tokens

    private nonisolated static let madeUpToken = "LVRG-TOKEN-000000000010"

    private func tokenPassed() -> HelperRequestStatus {
        Fixtures.request(
            requestID, state: .finished,
            progress: [Fixtures.progress(.toolInstalled, .passed), Fixtures.progress(.tokenWorks, .passed)],
            result: Fixtures.finished())
    }

    private nonisolated static func isExpectedSend(_ message: LocalHelperMessage?, credentialID: UUID, provider: Provider) -> Bool {
        guard case .token(let id, let selected, let token)? = message else { return false }
        return id == credentialID && selected == provider && token == madeUpToken
    }

    private static func holdsToken(_ model: AddCredentialModel) -> Bool {
        // Inspect values the model owns, without walking into the injected fakes.
        func containsToken(_ value: Any) -> Bool {
            if let string = value as? String { return string.contains(madeUpToken) }
            let mirror = Mirror(reflecting: value)
            return mirror.displayStyle != .class && mirror.children.contains { containsToken($0.value) }
        }
        return Mirror(reflecting: model).children.contains { containsToken($0.value) }
    }

    @Test("the picker lists all four logins and five API token providers, with names from the catalog")
    func tokenChoices() async {
        let logins: [Provider] = [.claude, .codex, .gemini, .grok]
        let tokens: [Provider] = [.claudeApi, .openaiApi, .geminiApi, .grokApi, .openrouter]
        let model = makeModel(owner(existing: [
            Fixtures.credential(Fixtures.geminiLoginID, name: "Personal", provider: .gemini)
        ], answers: [tokenPassed()]))
        await model.load()
        #expect(tokens.count == 5)
        #expect(model.providers.map(\.provider) == logins + tokens)
        #expect(model.providers.map(\.name) == (logins + tokens).map(\.descriptor.displayName))
        #expect(model.providers.map(\.name).suffix(5) == ["Claude API", "OpenAI API", "Gemini API", "Grok API", "OpenRouter"])
        #expect(model.providers.filter(\.isAdded).isEmpty)
    }

    @Test("step 2 asks for a name and a hidden token and offers Add")
    func tokenForm() async throws {
        let owner = owner(answers: [tokenPassed()])
        let model = makeModel(owner)
        await start(model, .openrouter)
        #expect(model.step == .nameIt)
        #expect(!model.canAddToken)
        await model.addToken()
        #expect(Fixtures.calls(owner, .addCredential).count == 0)
        model.name = ""
        model.token = Self.madeUpToken
        #expect(!model.canAddToken)
        model.name = "Personal"
        #expect(model.canAddToken)
        #expect(!model.canSignIn)
        await model.signIn()
        #expect(Fixtures.calls(owner, .addCredential).count == 0)
        #expect(Fixtures.draws(AddCredentialForm(model: model, cancel: {}), width: 440, height: 520))
        model.cancel()

        // The renderer checks layout but cannot tell a secure field from a plain one.
        let sheet = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/LeverageApp/Credentials/AddCredentialSheet.swift")
        let code = LiteralScanner.code(of: try String(contentsOf: sheet, encoding: .utf8))
        let hasName = code.contains("TextField(CredentialsCopy.namePlaceholder.text, text: $model.name)")
        let hasSecureToken = code.contains("SecureField(AddTokenCopy.tokenLabel.text, text: $model.token)")
        let hasPlainToken = code.contains("TextField(AddTokenCopy.tokenLabel.text, text: $model.token)")
        let hasAdd = code.contains("Button(AddTokenCopy.add.text)")
        #expect(hasName)
        #expect(hasSecureToken)
        #expect(!hasPlainToken)
        #expect(hasAdd)
    }

    @Test("Add sends the token to the helper first and only the fixed mask to the API, then clears the token on a pass")
    func tokenAdd() async throws {
        let runtime = FakeAppRuntime()
        let owner = owner(answers: [
            Fixtures.request(
                requestID, progress: [Fixtures.progress(.toolInstalled, .passed), Fixtures.progress(.tokenWorks, .running)],
                updated: 1),
            tokenPassed(),
        ])
        let id = credentialID
        let helperSentFirst = Locked(false)
        owner.script { answers in
            let add = answers.addCredential
            answers.addCredential = { request, key in
                let messages = runtime.fakeHelper.messages.value
                helperSentFirst.value = messages.count == 1 && Self.isExpectedSend(messages.first, credentialID: id, provider: .openaiApi)
                return try await add(request, key)
            }
        }
        let added = Locked(0)
        let model = makeModel(owner, added: added, runtime: runtime)
        await start(model, .openaiApi, name: "  Team  ")
        model.token = "  " + Self.madeUpToken + "\n"
        #expect(Self.holdsToken(model))
        #expect(model.checks.map(\.state) == [.waiting, .waiting])
        // A token whose provider carries out work checks opencode first, as a login checks its tool.
        #expect(model.checks.map(\.check) == [.toolInstalled, .tokenWorks])
        #expect(model.checks.first?.text == "OpenCode is installed")
        let sawRunning = Locked(false)
        owner.script { answers in
            let read = answers.helperRequest
            answers.helperRequest = { id, wait, after in
                if after != nil {
                    sawRunning.value = await MainActor.run { model.checks.map(\.state) == [.passed, .running] }
                }
                return try await read(id, wait, after)
            }
        }
        await model.addToken()
        #expect(helperSentFirst.value)
        #expect(sawRunning.value)
        #expect(model.step == .done)
        #expect(model.checks.map(\.state) == [.passed, .passed])
        #expect(added.value == 1)
        #expect(!Self.holdsToken(model))
        let adds = Fixtures.calls(owner, .addCredential)
        try #require(adds.count == 1)
        let body = try #require(adds.first?.body)
        let encoded = try JSONEncoder().encode(body)
        let containsTokenMarker = String(decoding: encoded, as: UTF8.self).contains("LVRG-TOKEN-")
        #expect(!containsTokenMarker)
        // Compare fields without printing the actual body on a failure.
        let firstModel = try #require(ModelCatalog.tokenEntry(for: .openaiApi)?.models.first { $0.supportsTools }?.id)
        let expected: JSONValue = .object([
            "credential_id": .string(id.contractString), "kind": .string("api_token"), "provider": .string("openai_api"),
            "name": .string("Team"), "masked_label": .string("••••••••"), "model": .string(firstModel), "effort": .null,
            "strength_rank": .null, "run_spend_ceiling": .string("2.00"),
        ])
        let onlyExpectedFields = body == expected
        #expect(onlyExpectedFields)
    }

    @Test("a token's model is one of its provider's priced models that support tools, each shown with its price per million tokens, and $2.00 is offered as the ceiling (FR-077, FR-082)")
    func tokenModelChoices() async throws {
        for provider in ProviderNames.tokens {
            let model = makeModel(owner(answers: [tokenPassed()]))
            await start(model, provider)
            let catalog = try #require(ModelCatalog.tokenEntry(for: provider))
            let usable = catalog.models.filter(\.supportsTools)
            #expect(model.offersTokenModel, "\(provider)")
            #expect(model.tokenModels.map(\.id) == usable.map(\.id), "\(provider)")
            #expect(model.tokenModel == usable.first?.id, "\(provider)")
            #expect(model.ceiling == "2.00", "\(provider)")
        }

        let model = makeModel(owner(answers: [tokenPassed()]))
        await start(model, .claudeApi)
        let sonnet = try #require(model.tokenModels.first { $0.id == "claude-sonnet-5-5" })
        #expect(sonnet.label == "claude-sonnet-5-5 · $2.00 in, $10.00 out per million tokens")
        #expect(AddTokenCopy.modelLabel.text == "Model it runs")
        #expect(AddTokenCopy.ceilingLabel.text == "Spend ceiling per run, in US dollars")
        #expect(AddTokenCopy.ceilingHint.text == "A run stops when it has spent this much.")
    }

    @Test("Add sends the model the owner picked and the ceiling typed, as a decimal string, and a Retry sends them again")
    func tokenAddSendsModelAndCeiling() async throws {
        let owner = owner(answers: [failing(.tokenWorks, .unreachable), tokenPassed()])
        let model = makeModel(owner)
        await start(model, .claudeApi)
        model.token = Self.madeUpToken
        model.tokenModel = "claude-opus-5-5"
        model.ceiling = " 5.5 "
        #expect(model.canAddToken)
        await model.addToken()
        await model.retry()
        let bodies = Fixtures.calls(owner, .addCredential).compactMap(\.body)
        try #require(bodies.count == 2)
        for body in bodies {
            guard case .object(let fields) = body else { Issue.record("not an object"); continue }
            #expect(fields["model"] == .string("claude-opus-5-5"))
            #expect(fields["run_spend_ceiling"] == .string("5.50"))
        }
    }

    @Test("a ceiling that is not an amount more than 0 keeps Add off and says why; a model not in the catalog keeps it off")
    func tokenCeilingChecked() async {
        let owner = owner(answers: [tokenPassed()])
        let model = makeModel(owner)
        await start(model, .openrouter)
        model.token = Self.madeUpToken
        for typed in ["", "0", "0.00", "-1", "two", "2.005", "1,000.00"] {
            model.ceiling = typed
            #expect(!model.canAddToken, "\(typed)")
            #expect(model.ceilingLine == "Enter an amount in dollars, more than 0.", "\(typed)")
        }
        await model.addToken()
        #expect(Fixtures.calls(owner, .addCredential).isEmpty)
        model.ceiling = "0.50"
        #expect(model.ceilingLine == nil)
        #expect(model.canAddToken)
        model.tokenModel = "not-in-the-catalog"
        #expect(!model.canAddToken)
    }

    @Test("a token provider with no models in the catalog keeps today's flow: no model to pick, and neither a model nor a ceiling is sent")
    func tokenWithoutCatalog() async throws {
        let owner = owner(answers: [tokenPassed()])
        let model = AddCredentialModel(
            api: owner, credentialID: credentialID, onAdded: {}, timing: .quick, helper: FakeAppRuntime().helper,
            locale: Locale(identifier: "en_US"), tokenModels: { _ in [] })
        await start(model, .grokApi)
        #expect(!model.offersTokenModel)
        #expect(model.tokenModels.isEmpty)
        model.token = Self.madeUpToken
        #expect(model.canAddToken)
        await model.addToken()
        guard case .object(let fields)? = Fixtures.calls(owner, .addCredential).first?.body else {
            Issue.record("Add credential was not sent")
            return
        }
        #expect(fields["model"] == .null)
        #expect(fields["run_spend_ceiling"] == nil)
        #expect(model.step == .done)
    }

    @Test("step 2 of a token draws with its model and ceiling, light and dark")
    func tokenFormDraws() async {
        let model = makeModel(owner(answers: [tokenPassed()]))
        await start(model, .openaiApi)
        model.ceiling = "0"
        for dark in [false, true] {
            #expect(Fixtures.draws(
                AddCredentialForm(model: model, cancel: {}).environment(\.colorScheme, dark ? .dark : .light),
                width: 440, height: 520))
        }
    }

    @Test("a failed token check has its own line and Retry sends the same ID and a new key")
    func tokenRetry() async throws {
        let cases: [(HelperCheckFailure, String)] = [
            (.noAnswer, "OpenRouter could not complete the token check."),
            (.tokenStoreUnavailable, "Leverage could not access this Mac’s Keychain. Check Keychain access and try again."),
            (.providerMismatch, "Check the token’s provider and add it again. Remove the old token first if it is listed."),
            (.rejected, "OpenRouter rejected this token."),
            (.unreachable, "OpenRouter could not be reached. Check this Mac's internet connection."),
            (.timedOut, "OpenRouter took too long to check the token."),
            (.notSignedIn, "This token is missing on this Mac."),
        ]
        for (failure, line) in cases {
            let runtime = FakeAppRuntime()
            let owner = owner(answers: [failing(.tokenWorks, failure), tokenPassed()])
            let id = credentialID
            let sendsAtAdd = Locked<[Int]>([])
            owner.script { answers in
                let add = answers.addCredential
                answers.addCredential = { request, key in
                    sendsAtAdd.update { $0.append(runtime.fakeHelper.messages.value.count) }
                    return try await add(request, key)
                }
            }
            let model = makeModel(owner, runtime: runtime)
            await start(model, .openrouter)
            model.token = Self.madeUpToken
            await model.addToken()
            #expect(model.step == .checking)
            #expect(model.checks.map(\.check) == [.toolInstalled, .tokenWorks])
            #expect(model.checks.last?.state == .failed)
            #expect(model.failure == line, "\(failure)")
            #expect(model.canRetry)
            #expect(model.signInNote == nil)
            #expect(model.installAsk == nil)
            await model.retry()
            #expect(sendsAtAdd.value == [1, 2])
            let resendsSameToken = runtime.fakeHelper.messages.value.allSatisfy {
                Self.isExpectedSend($0, credentialID: id, provider: .openrouter)
            }
            #expect(resendsSameToken)
            let adds = Fixtures.calls(owner, .addCredential)
            try #require(adds.count == 2)
            #expect(adds[0].key != adds[1].key)
            let sameBody = adds[0].body == adds[1].body
            #expect(sameBody)
            #expect(model.step == .done)
            #expect(model.failure == nil)
            #expect(!Self.holdsToken(model))
        }
    }

    @Test("a helper that cannot take the token leaves the sheet open with Retry and sends no Add")
    func tokenHelperDown() async {
        let runtime = FakeAppRuntime()
        runtime.fakeHelper.sendFailure.value = HelperSendError.notRunning
        let owner = owner(answers: [tokenPassed()])
        let model = makeModel(owner, runtime: runtime)
        await start(model, .geminiApi)
        model.token = Self.madeUpToken
        await model.addToken()
        #expect(runtime.fakeHelper.messages.value.count == 1)
        #expect(Fixtures.calls(owner, .addCredential).count == 0)
        #expect(model.failure == "Agents are not running on this Mac, so Leverage cannot check the token.")
        #expect(model.canRetry)
        runtime.fakeHelper.sendFailure.value = nil
        await model.retry()
        #expect(runtime.fakeHelper.messages.value.count == 2)
        #expect(Fixtures.calls(owner, .addCredential).count == 1)
        #expect(model.step == .done)
    }

    @Test("Retry after a lost Add response resends the local token and keeps the request key")
    func tokenNetworkRetry() async throws {
        let runtime = FakeAppRuntime()
        let owner = owner(answers: [tokenPassed()])
        let attempts = Locked(0)
        owner.script { answers in
            let add = answers.addCredential
            answers.addCredential = { request, key in
                if attempts.update({ $0 += 1; return $0 }) == 1 { throw URLError(.networkConnectionLost) }
                return try await add(request, key)
            }
        }
        let model = makeModel(owner, runtime: runtime)
        await start(model, .claudeApi)
        model.token = Self.madeUpToken
        await model.addToken()
        #expect(model.canRetry)
        await model.retry()
        let keys = Fixtures.calls(owner, .addCredential).map(\.key)
        try #require(keys.count == 2)
        #expect(keys[0] == keys[1])
        #expect(runtime.fakeHelper.messages.value.count == 2)
        #expect(!Self.holdsToken(model))
        #expect(model.step == .done)
    }

    @Test("Retry resumes an accepted Add if the helper check could not be read")
    func tokenRetryFollowing() async {
        let runtime = FakeAppRuntime()
        let owner = owner(answers: [tokenPassed()])
        let attempts = Locked(0)
        owner.script { answers in
            let read = answers.helperRequest
            answers.helperRequest = { id, wait, after in
                if attempts.update({ $0 += 1; return $0 }) == 1 { throw LeverageClientError.invalidBody }
                return try await read(id, wait, after)
            }
        }
        let model = makeModel(owner, runtime: runtime)
        await start(model, .claudeApi)
        model.token = Self.madeUpToken
        await model.addToken()
        #expect(model.canRetry)
        await model.retry()
        #expect(runtime.fakeHelper.messages.value.count == 1)
        #expect(Fixtures.calls(owner, .addCredential).count == 1)
        #expect(Fixtures.calls(owner, .getHelperRequest).map { $0.path["id"] } ==
            [requestID.contractString, requestID.contractString])
        #expect(model.step == .done)
        #expect(!Self.holdsToken(model))
    }

    @Test("a successful poll that returns after Cancel cannot finish the sheet")
    func tokenCancelDuringCheck() async {
        let passed = tokenPassed()
        let owner = owner(answers: [passed])
        let runtime = FakeAppRuntime()
        let (holdPoll, release) = AsyncStream<Void>.makeStream()
        owner.script { answers in
            answers.helperRequest = { _, _, _ in
                for await _ in holdPoll { break }
                return passed
            }
        }
        let added = Locked(0)
        let model = makeModel(owner, added: added, runtime: runtime)
        await start(model, .claudeApi)
        model.token = Self.madeUpToken
        var returned = false
        let run = Task {
            await model.addToken()
            returned = true
        }
        #expect(await ShellFixtures.eventually { returned || !Fixtures.calls(owner, .getHelperRequest).isEmpty })
        #expect(Fixtures.calls(owner, .getHelperRequest).count == 1)
        model.cancel()
        release.finish()
        await run.value
        #expect(added.value == 0)
        #expect(model.checks.map(\.state) == [.waiting, .waiting])
        #expect(!Self.holdsToken(model))
    }

    @Test("Cancel during the local send discards the token and prevents Add")
    func tokenCancelDuringSend() async {
        let runtime = FakeAppRuntime()
        let (duringSend, release) = AsyncStream<Void>.makeStream()
        let helper = PausedTokenSend(base: runtime.fakeHelper, duringSend: duringSend)
        let owner = owner(answers: [tokenPassed()])
        let model = AddCredentialModel(
            api: owner, credentialID: credentialID, onAdded: {}, timing: .quick, helper: helper)
        await start(model, .claudeApi)
        model.token = Self.madeUpToken
        var returned = false
        let run = Task {
            await model.addToken()
            returned = true
        }
        #expect(await ShellFixtures.eventually { returned || !runtime.fakeHelper.messages.value.isEmpty })
        #expect(runtime.fakeHelper.messages.value.count == 1)
        model.cancel()
        #expect(!Self.holdsToken(model))
        release.finish()
        await run.value
        #expect(Fixtures.calls(owner, .addCredential).count == 0)
    }

    @Test("Cancel discards the pasted token before or after a failed check")
    func tokenCancel() async {
        for afterFailure in [false, true] {
            let runtime = FakeAppRuntime()
            let owner = owner(answers: [failing(.tokenWorks, .rejected)])
            let model = makeModel(owner, runtime: runtime)
            await start(model, .openrouter)
            model.token = Self.madeUpToken
            if afterFailure { await model.addToken() }
            #expect(Self.holdsToken(model))
            model.cancel()
            #expect(!Self.holdsToken(model))
            await model.retry()
            #expect(runtime.fakeHelper.messages.value.count == (afterFailure ? 1 : 0))
            #expect(Fixtures.calls(owner, .addCredential).count == (afterFailure ? 1 : 0))
        }
    }

    @Test("a token copied into the name stays on the Mac")
    func tokenInName() async {
        let runtime = FakeAppRuntime()
        let owner = owner(answers: [tokenPassed()])
        let model = makeModel(owner, runtime: runtime)
        await start(model, .grokApi, name: "Team \(Self.madeUpToken)")
        model.token = Self.madeUpToken
        await model.addToken()
        #expect(model.step == .nameIt)
        #expect(model.nameLine == "Give it a name that does not include the token.")
        #expect(Fixtures.calls(owner, .addCredential).count == 0)
        #expect(runtime.fakeHelper.messages.value.count == 0)
        model.back()
        #expect(!Self.holdsToken(model))
    }

    // MARK: the screen

    @Test("the pop-up draws at each step, with an install question and with a failure, light and dark")
    func renders() async {
        let draw = { (model: AddCredentialModel, dark: Bool) in
            Fixtures.draws(
                AddCredentialForm(model: model, cancel: {}).environment(\.colorScheme, dark ? .dark : .light),
                width: 440, height: 520)
        }
        let one = makeModel(owner(existing: [Fixtures.credential(Fixtures.geminiLoginID, name: "A", provider: .gemini)], answers: [passing()]))
        await one.load()
        #expect(draw(one, false))
        #expect(draw(one, true))
        one.pick(.claude)
        #expect(draw(one, false))
        let failed = makeModel(owner(answers: [failing(.signedIn, .notSignedIn)]))
        await start(failed)
        await failed.signIn()
        #expect(draw(failed, false))
        let asking = makeModel(owner(answers: [
            Fixtures.request(requestID, progress: [Fixtures.progress(.toolInstalled, .waitingForInstall, install: offer)], updated: 1)
        ]))
        await start(asking)
        let task = Task { await asking.signIn() }
        #expect(await ShellFixtures.eventually { asking.installAsk != nil })
        #expect(draw(asking, false))
        asking.cancel()
        await task.value

        let gemini = makeModel(owner(answers: [
            Fixtures.request(requestID, progress: [Fixtures.progress(.signedIn, .waitingForSignIn)], updated: 1)
        ]))
        await start(gemini, .gemini)
        let browserTask = Task { await gemini.signIn() }
        #expect(await ShellFixtures.eventually { gemini.signInNote == CredentialsCopy.waitingSignInCode.filled(["tool": "Antigravity"]) })
        #expect(gemini.showsSignInCodeInput)
        #expect(draw(gemini, false))
        gemini.cancel()
        await browserTask.value

        let terminalCode = makeModel(owner(answers: [
            Fixtures.request(requestID, progress: [Fixtures.progress(.signedIn, .waitingForSignIn)], updated: 1)
        ]), tables: Self.terminalCodeTables)
        await start(terminalCode, .gemini)
        let pasteTask = Task { await terminalCode.signIn() }
        #expect(await ShellFixtures.eventually { terminalCode.showsSignInCodeInput })
        #expect(draw(terminalCode, false))
        terminalCode.cancel()
        await pasteTask.value
    }

    @Test("HelperRequest postSignInFailureDetail keeps test_prompt and token_works details, prefers result over progress, and drops pre-sign-in or blank details")
    func helperRequestPostSignInDetail() {
        let promptRequest = Fixtures.request(
            requestID, state: .failed,
            progress: [Fixtures.progress(.testPrompt, .failed, failure: .noAnswer)],
            result: HelperRequestResult(
                outcome: .failed,
                checks: [HelperCheckResult(check: .testPrompt, passed: false, failure: .noAnswer, detail: "Result detail")],
                toolVersion: nil)).request
        // Fallback precedence: result check detail wins over progress detail.
        let bothRequest = HelperRequest(
            id: requestID, kind: .runAddChecks, state: .failed, requestedAt: Date(),
            result: HelperRequestResult(
                outcome: .failed,
                checks: [HelperCheckResult(check: .testPrompt, passed: false, failure: .noAnswer, detail: "From result")],
                toolVersion: nil),
            progress: [HelperCheckProgress(check: .testPrompt, state: .failed, failure: .noAnswer, detail: "From progress")])
        #expect(bothRequest.failedCheck?.detail == "From result")
        #expect(bothRequest.postSignInFailureDetail == "From result")
        #expect(promptRequest.postSignInFailureDetail == "Result detail")

        let progressOnly = HelperRequest(
            id: requestID, kind: .runAddChecks, state: .failed, requestedAt: Date(),
            result: nil,
            progress: [HelperCheckProgress(check: .tokenWorks, state: .failed, failure: .rejected, detail: "HTTP 401")])
        #expect(progressOnly.postSignInFailureDetail == "HTTP 401")

        for check in [HelperCheck.toolInstalled, .signedIn, .readingTaken] {
            let disallowed = HelperRequest(
                id: requestID, kind: .verify, state: .failed, requestedAt: Date(),
                result: HelperRequestResult(
                    outcome: .failed,
                    checks: [HelperCheckResult(check: check, passed: false, failure: .notSignedIn, detail: "hidden")],
                    toolVersion: nil))
            #expect(disallowed.postSignInFailureDetail == nil)
        }

        let blank = HelperRequest(
            id: requestID, kind: .runAddChecks, state: .failed, requestedAt: Date(),
            result: HelperRequestResult(
                outcome: .failed,
                checks: [HelperCheckResult(check: .testPrompt, passed: false, failure: .noAnswer, detail: "  \n  ")],
                toolVersion: nil))
        #expect(blank.postSignInFailureDetail == nil)

        // Mismatched check between progress and result never pairs one check's detail with another's check type.
        let mismatchedSignedInProgress = HelperRequest(
            id: requestID, kind: .runAddChecks, state: .failed, requestedAt: Date(),
            result: HelperRequestResult(
                outcome: .failed,
                checks: [HelperCheckResult(check: .testPrompt, passed: false, failure: .noAnswer, detail: "Prompt detail")],
                toolVersion: nil),
            progress: [HelperCheckProgress(check: .signedIn, state: .failed, failure: .notSignedIn)])
        #expect(mismatchedSignedInProgress.failedCheck?.check == .signedIn)
        #expect(mismatchedSignedInProgress.failedCheck?.detail == nil)
        #expect(mismatchedSignedInProgress.postSignInFailureDetail == nil)

        let mismatchedPromptProgress = HelperRequest(
            id: requestID, kind: .runAddChecks, state: .failed, requestedAt: Date(),
            result: HelperRequestResult(
                outcome: .failed,
                checks: [HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn, detail: "Leaked")],
                toolVersion: nil),
            progress: [HelperCheckProgress(check: .testPrompt, state: .failed, failure: .noAnswer)])
        #expect(mismatchedPromptProgress.failedCheck?.check == .testPrompt)
        #expect(mismatchedPromptProgress.failedCheck?.detail == nil)
        #expect(mismatchedPromptProgress.postSignInFailureDetail == nil)
    }

    @Test("AddCredentialModel surfaces post-sign-in failureDetail, clears it on Retry, and ignores pre-sign-in detail")
    func addFailureDetailLifecycle() async {
        let testPromptFail = Fixtures.request(
            requestID, state: .failed,
            progress: [HelperCheckProgress(check: .testPrompt, state: .failed, failure: .noAnswer, detail: "Model quota exhausted")],
            result: Fixtures.finished(.failed, failing: [
                HelperCheckResult(check: .testPrompt, passed: false, failure: .noAnswer, detail: "Model quota exhausted"),
            ]))
        let model = makeModel(owner(answers: [testPromptFail, passing()]))
        await start(model, .claude)
        await model.signIn()
        #expect(model.failureDetail == "Model quota exhausted")

        await model.retry()
        #expect(model.step == .done)
        #expect(model.failureDetail == nil)

        // Failed token_works populates failureDetail; retrying and succeeding clears it.
        let tokenFail = Fixtures.request(
            requestID, state: .failed,
            result: Fixtures.finished(.failed, failing: [
                HelperCheckResult(check: .tokenWorks, passed: false, failure: .rejected, detail: "HTTP 401: Unauthorized"),
            ]))
        let tokenModel = makeModel(owner(answers: [tokenFail, passing()]))
        await start(tokenModel, .openrouter)
        tokenModel.token = Self.madeUpToken
        await tokenModel.addToken()
        #expect(tokenModel.failureDetail == "HTTP 401: Unauthorized")

        await tokenModel.retry()
        #expect(tokenModel.step == .done)
        #expect(tokenModel.failureDetail == nil)

        // Signed-in failure keeps failureDetail nil even if a detail string was present.
        let signInFail = Fixtures.request(
            requestID, state: .failed,
            result: Fixtures.finished(.failed, failing: [
                HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn, detail: "ignored"),
            ]))
        let loginModel = makeModel(owner(answers: [signInFail]))
        await start(loginModel, .codex)
        await loginModel.signIn()
        #expect(loginModel.failure != nil)
        #expect(loginModel.failureDetail == nil)
    }

    @Test("AddCredentialForm renders collapsed Details by default, expands within 440x520, and keeps Cancel and Retry visible")
    func failureDetailsDisclosureLayoutAndToggle() async throws {
        let longDetail = (1...20).map { "line \($0): provider returned HTTP 429 rate_limit_exceeded" }.joined(separator: "\n")
        let failedPrompt = Fixtures.request(
            requestID, state: .failed,
            result: Fixtures.finished(.failed, failing: [
                HelperCheckResult(check: .testPrompt, passed: false, failure: .noAnswer, detail: longDetail),
            ]))
        let model = makeModel(owner(answers: [failedPrompt]))
        await start(model, .codex)
        await model.signIn()

        // Collapsed by default: "Details", "Cancel", "Retry" visible, detail body hidden.
        for scheme in [ColorScheme.light, .dark] {
            let probe = HostedViewProbe(AddCredentialForm(model: model, cancel: {}), width: 440, height: 520, scheme: scheme)
            let screenText = try probe.text()
            #expect(screenText.contains("details"))
            #expect(screenText.contains("cancel"))
            #expect(screenText.contains("retry"))
            #expect(!screenText.contains("rate_limit_exceeded"))
        }

        // Expanding "Details" shows bounded detail text while keeping Cancel and Retry visible inside 440x520.
        let interactive = HostedViewProbe(AddCredentialForm(model: model, cancel: {}), width: 440, height: 520)
        try interactive.click(containing: "Details")
        let expandedText = try interactive.text()
        #expect(expandedText.contains("rate_limit_exceeded"))
        #expect(expandedText.contains("cancel"))
        #expect(expandedText.contains("retry"))

        // Also check pre-expanded dark mode draw via FailureDetailsDisclosure directly.
        #expect(Fixtures.draws(
            FailureDetailsDisclosure(detail: longDetail, expanded: true)
                .frame(width: 400)
                .environment(\.colorScheme, .dark)))
    }
}

/// Let the fake deliver a successful local send after the model cancels.
private final class PausedTokenSend: HelperSupervising {
    let base: FakeHelper
    let duringSend: AsyncStream<Void>

    init(base: FakeHelper, duringSend: AsyncStream<Void>) {
        self.base = base
        self.duringSend = duringSend
    }

    func state() async -> HelperState { await base.state() }
    func start(apiBaseURL: URL, issuer: any HelperTokenIssuing) async -> HelperState {
        await base.start(apiBaseURL: apiBaseURL, issuer: issuer)
    }
    func tryAgain() async -> HelperState { await base.tryAgain() }
    func stop() async { await base.stop() }

    func send(_ message: LocalHelperMessage) async throws {
        try await base.send(message)
        for await _ in duringSend { break }
    }
}
