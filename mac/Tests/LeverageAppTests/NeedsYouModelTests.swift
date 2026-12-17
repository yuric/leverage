import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

private typealias Fixtures = NeedsYouFixtures

@MainActor
@Suite("NeedsYouModel")
struct NeedsYouModelTests {
    private func makeModel(
        _ owner: FakeOwnerAPI, reads: Locked<[Int]> = Locked([]), opened: Locked<[UUID]> = Locked([]),
        agents: Locked<Int> = Locked(0), locale: Locale = Locale(identifier: "en_US"),
        tables: ProviderTables = .generated
    ) -> NeedsYouModel {
        NeedsYouModel(
            api: owner, noteRead: { seq in reads.update { $0.append(seq) } },
            openTask: { id, _ in opened.update { $0.append(id) } }, openAgents: { agents.update { $0 += 1 } },
            timing: .quick, locale: locale, tables: tables)
    }

    private func owner(_ items: [InboxItem]) -> FakeOwnerAPI {
        Fixtures.owner(open: Locked(items))
    }

    // MARK: the three items, with their words (HM-24)

    @Test("a new screen is loading and shows nothing")
    func startsLoading() {
        let model = makeModel(FakeOwnerAPI())
        #expect(model.state == .loading)
        #expect(model.rows.isEmpty)
    }

    @Test("with nothing open the screen is loaded and empty, and the empty sentence is the PRD's")
    func empty() async {
        let model = makeModel(owner([]))
        await model.load()
        #expect(model.state == .loaded)
        #expect(model.rows.isEmpty)
        #expect(NeedsYouCopy.empty.text == "Nothing needs you right now.")
    }

    @Test("Account signed out: the account named, the task, and one button, Sign in again")
    func signedOut() async {
        let model = makeModel(owner([Fixtures.signedOut(seq: 5)]))
        await model.load()
        let row = try? #require(model.rows.first)
        #expect(row?.heading == "Claude, Personal is signed out")
        #expect(
            row?.body == "Fix the totals on the invoice page stopped because Claude, Personal is signed out and no other account can take over. Sign in again to continue.")
        #expect(row?.buttons.map(\.label) == ["Sign in again"])
        #expect(row?.buttons.map(\.action) == [.signInAgain])
    }

    // MARK: Token stopped working (FR-065)

    private nonisolated static let tokenID = UUID(uuidString: "c2c2c2c2-2222-4222-8222-c2c2c2c2c2c2")!

    private func tokenOwner(_ items: [InboxItem]) -> FakeOwnerAPI {
        var list = Fixtures.credentials()
        list = CredentialsList(
            credentials: list.credentials + [AgentFixtures.token(Self.tokenID, name: "Work", state: .signedOut, position: 2)],
            asOfSeq: list.asOfSeq)
        return Fixtures.owner(open: Locked(items), credentials: list)
    }

    private func tokenStopped(seq: Int, choices: [InboxChoice] = [.verify, .remove]) -> InboxItem {
        Fixtures.item(.tokenStopped, seq: seq, credential: Self.tokenID, choices: choices)
    }

    private func tokenModel(_ owner: FakeOwnerAPI, runtime: FakeAppRuntime = FakeAppRuntime()) -> NeedsYouModel {
        NeedsYouModel(
            api: owner, noteRead: { _ in }, openTask: { _, _ in }, timing: .quick, locale: Locale(identifier: "en_US"),
            helper: runtime.helper)
    }

    @Test("Token stopped working: the token named, the task, what to do, and two buttons, Verify and Remove, each labelled for VoiceOver (FR-065)")
    func tokenStoppedWords() async throws {
        #expect(NeedsYouWords.isShown(.tokenStopped))
        let model = tokenModel(tokenOwner([tokenStopped(seq: 5)]))
        await model.load()
        let row = try #require(model.rows.first)
        #expect(row.kind == .tokenStopped)
        #expect(row.credentialID == Self.tokenID)
        #expect(row.heading == "Claude API, Work stopped working")
        #expect(row.body == "Fix the totals on the invoice page stopped because Claude API, Work no longer works. If you fixed it at Claude API, choose Verify and the task continues. If not, remove it.")
        #expect(row.buttons.map(\.action) == [.verify, .remove])
        #expect(row.buttons.map(\.label) == ["Verify", "Remove"])
        #expect(row.buttons.map(\.accessibilityLabel) == ["Verify Claude API, Work", "Remove Claude API, Work"])
        let text = ([row.heading, row.body] + row.buttons.map(\.label)).joined(separator: " ")
        #expect(BannedTerms.found(in: text).isEmpty, "\(text)")
        #expect(NeedsYouWords.settledHeading(kind: .tokenStopped) == "A token stopped working")
    }

    @Test("Token stopped working never offers Sign in again, even when the item lists it")
    func tokenStoppedNeverSignsIn() async {
        let model = tokenModel(tokenOwner([tokenStopped(seq: 5, choices: [.signInAgain, .verify])]))
        await model.load()
        #expect(model.rows.first?.buttons.map(\.action) == [.verify])
        let signedOut = tokenModel(tokenOwner([Fixtures.item(.accountSignedOut, seq: 6, credential: Self.tokenID, choices: [.verify, .remove])]))
        await signedOut.load()
        #expect(signedOut.rows.first?.buttons.isEmpty == true)
    }

    @Test("Verify sends verify_credential for the token, follows the request and reads again; a failed check says so on the row")
    func tokenVerify() async throws {
        let owner = tokenOwner([tokenStopped(seq: 5)])
        let request = Fixtures.requestID
        let passes = Locked(false)
        owner.script {
            $0.verifyCredential = { _, key in AgentFixtures.plain(.verifyCredential, key: key, helperRequest: request) }
            $0.helperRequest = { _, _, _ in
                if passes.value {
                    return AgentFixtures.request(
                        request, kind: .verify, state: .finished, result: AgentFixtures.finished(), updated: 2,
                        credential: Self.tokenID)
                }
                return AgentFixtures.request(
                    request, kind: .verify, state: .failed,
                    result: AgentFixtures.finished(.failed, failing: [HelperCheckResult(check: .tokenWorks, passed: false, failure: .rejected)]),
                    updated: 2, credential: Self.tokenID)
            }
        }
        let model = tokenModel(owner)
        await model.load()
        let id = try #require(model.rows.first?.id)
        owner.forgetCalls()
        await model.perform(.verify, on: id)
        let sent = Fixtures.calls(owner, .verifyCredential)
        #expect(sent.count == 1)
        #expect(sent.first?.path["id"] == Self.tokenID.contractString)
        #expect(model.failure(for: id) == "This token no longer works. Remove it and add it again.")
        #expect(Fixtures.calls(owner, .listInbox).count == 1)
        passes.value = true
        await model.perform(.verify, on: id)
        #expect(model.failure(for: id) == nil)
        #expect(Fixtures.calls(owner, .signInAgain).isEmpty)
    }

    @Test("Remove asks first and sends nothing; after the owner confirms it removes the token and forgets it on this Mac")
    func tokenRemove() async throws {
        let open = Locked([tokenStopped(seq: 5)])
        var list = Fixtures.credentials()
        list = CredentialsList(
            credentials: list.credentials + [AgentFixtures.token(Self.tokenID, name: "Work", state: .signedOut, position: 2)],
            asOfSeq: list.asOfSeq)
        let owner = Fixtures.owner(open: open, credentials: list)
        owner.script {
            $0.removeCredential = { _, key in
                open.value = []
                return AgentFixtures.plain(.removeCredential, key: key)
            }
        }
        let runtime = FakeAppRuntime()
        let model = tokenModel(owner, runtime: runtime)
        await model.load()
        let id = try #require(model.rows.first?.id)
        await model.perform(.remove, on: id)
        #expect(model.confirmingRemove == id)
        #expect(Fixtures.calls(owner, .removeCredential).isEmpty)
        #expect(model.removeQuestion(for: id) == "Remove Claude API, Work?")
        model.dismissRemove()
        #expect(model.confirmingRemove == nil)
        await model.perform(.remove, on: id)
        await model.confirmRemove()
        let sent = Fixtures.calls(owner, .removeCredential)
        #expect(sent.count == 1)
        #expect(sent.first?.path["id"] == Self.tokenID.contractString)
        let messages = runtime.fakeHelper.messages.value
        let forgotTheToken = if messages.count == 1, case .forget(let forgotten) = messages[0] {
            forgotten == Self.tokenID
        } else {
            false
        }
        #expect(forgotTheToken)
        #expect(model.rows.isEmpty)
    }

    @Test("a refused Remove forgets nothing on this Mac and says why on the row")
    func tokenRemoveRefused() async throws {
        let owner = tokenOwner([tokenStopped(seq: 5)])
        owner.script {
            $0.removeCredential = { _, key in
                .refused(Refusal(code: .credentialInUse, ruleID: nil, reason: nil), key: key.value, command: .removeCredential)
            }
        }
        let runtime = FakeAppRuntime()
        let model = tokenModel(owner, runtime: runtime)
        await model.load()
        let id = try #require(model.rows.first?.id)
        await model.perform(.remove, on: id)
        await model.confirmRemove()
        #expect(runtime.fakeHelper.messages.value.isEmpty)
        #expect(model.failure(for: id) == ShellCopy.refusalCredentialInUse.text)
    }

    @Test("the Token stopped working row draws, light and dark, and with Remove's question open")
    func tokenStoppedDraws() async throws {
        let model = tokenModel(tokenOwner([tokenStopped(seq: 5)]))
        await model.load()
        let row = try #require(model.rows.first)
        for scheme in [ColorScheme.light, .dark] {
            #expect(AgentFixtures.draws(NeedsYouRowView(row: row, model: model).environment(\.colorScheme, scheme), width: 520, height: 240))
        }
        await model.perform(.remove, on: row.id)
        #expect(AgentFixtures.draws(NeedsYouRowView(row: row, model: model), width: 520, height: 240))
    }

    @Test("Limit with no reset time: says what to do, and has no button")
    func limitWithNoResetTime() async {
        let model = makeModel(owner([Fixtures.limit(seq: 6)]))
        await model.load()
        let row = try? #require(model.rows.first)
        #expect(row?.heading == "Claude, Personal is at its limit")
        #expect(
            row?.body == "Fix the totals on the invoice page is waiting. Claude did not say when Claude, Personal is available again. When it is, choose Verify on Claude, Personal in Credentials and the task continues.")
        #expect(row?.buttons.isEmpty == true)
    }

    @Test("the limit item describes automatic recovery only for a tested login version",
          arguments: [true, false, nil] as [Bool?])
    func limitWithCodexReader(tested: Bool?) async throws {
        let version = try #require(Provider.codex.testedToolVersions.first)
        let credential = Credential(id: Fixtures.credentialID, provider: .codex, name: "Personal",
                                    state: .active, position: 1)
        let reading = tested.map {
            CredentialReading(credentialID: credential.id, observedAt: Date(), state: .unavailable,
                              toolVersion: $0 ? version : "0.0.0-untested", figures: [], resets: nil)
        }
        let credentials = CredentialsList(
            credentials: [CredentialWithReading(credential: credential, reading: reading)], asOfSeq: 31)
        let model = makeModel(Fixtures.owner(open: Locked([Fixtures.limit(seq: 6)]), credentials: credentials))
        await model.load()
        let row = try #require(model.rows.first)
        #expect(row.heading == "Codex, Personal is at its limit")
        #expect(row.body.contains("looks every 10 minutes") == (tested == true))
        #expect(row.body.contains("choose Verify on Codex, Personal in Credentials"))
        #expect(row.buttons.isEmpty)
    }

    @Test("the limit item uses same-major semver comparison for automatic recovery",
          arguments: [("codex-cli 0.999.0", true), ("codex-cli 0.168.0", false), ("codex-cli 1.0.0", false), ("unknown", false)])
    func limitWithCodexSemverReader(toolVersion: String, expectsAutomatic: Bool) async throws {
        let credential = Credential(id: Fixtures.credentialID, provider: .codex, name: "Personal",
                                    state: .active, position: 1)
        let reading = CredentialReading(credentialID: credential.id, observedAt: Date(), state: .unavailable,
                                        toolVersion: toolVersion, figures: [], resets: nil)
        let credentials = CredentialsList(
            credentials: [CredentialWithReading(credential: credential, reading: reading)], asOfSeq: 31)
        let model = makeModel(Fixtures.owner(open: Locked([Fixtures.limit(seq: 6)]), credentials: credentials))
        await model.load()
        let row = try #require(model.rows.first)
        #expect(row.body.contains("looks every 10 minutes") == expectsAutomatic)
    }

    @Test("Past the round limit: how many times it was sent back, and three buttons")
    func pastRoundLimit() async {
        let model = makeModel(owner([Fixtures.pastRound(seq: 7)]))
        await model.load()
        let row = try? #require(model.rows.first)
        #expect(row?.heading == "Fix the totals on the invoice page was sent back 3 times")
        #expect(row?.buttons.map(\.label) == ["Let it try once more", "Change the task", "Cancel task"])
        #expect(row?.buttons.map(\.action) == [.allowAnotherTry, .changeTask, .cancelTask])
    }

    @Test("a button is offered only when the item's own choices include it")
    func buttonsFollowChoices() async {
        let model = makeModel(owner([Fixtures.item(.pastRoundLimit, seq: 7, choices: [.cancel])]))
        await model.load()
        #expect(model.rows.first?.buttons.map(\.action) == [.cancelTask])
    }

    @Test("an agent that stopped after three restarts is named, and can be started or shown in Agents")
    func agentRestartFailed() async throws {
        let item = try Fixtures.restartFailed(seq: 7)
        let open = Locked([item])
        let agents = Locked(0)
        let owner = Fixtures.owner(open: open)
        owner.script {
            $0.seats = { SeatsList(seats: [Fixtures.restartingAgent], asOfSeq: 31) }
            $0.startSeat = { _, key in
                open.value = []
                return AgentFixtures.plain(.startSeat, key: key)
            }
        }
        let model = makeModel(owner, agents: agents)
        await model.load()
        let row = try #require(model.rows.first)
        #expect(row.heading == "Claude, Team stopped and needs you")
        #expect(row.body == "Leverage tried three times to get it running again. Choose Start to try again.")
        #expect(row.taskID == nil)
        #expect(row.buttons.map(\.label) == ["Start", "Open Agents"])
        #expect(BannedTerms.found(in: row.heading + " " + row.body).isEmpty)

        let openAgents = try #require(row.buttons.first { $0.label == "Open Agents" })
        await model.perform(openAgents.action, on: row.id)
        #expect(agents.value == 1)
        #expect(Fixtures.calls(owner, .startSeat).isEmpty)

        let start = try #require(row.buttons.first { $0.label == "Start" })
        await model.perform(start.action, on: row.id)
        #expect(Fixtures.calls(owner, .startSeat).map { $0.path["id"] } == [Fixtures.restartingAgent.id.contractString])
        #expect(model.rows.isEmpty)
    }

    @Test("a reclaimed task names its former agent and wait, with navigation to the task and Agents")
    func reclaimedTaskNavigation() async throws {
        let item = Fixtures.reclaimedTaskWaiting(seq: 7)
        let owner = owner([item])
        owner.script { $0.task = { id in Fixtures.reclaimedTaskPage(id: id) } }
        let navigator = Navigator()
        let model = NeedsYouModel(api: owner, noteRead: { _ in },
                                  openTask: { task, editing in navigator.open(task: task, editing: editing) },
                                  openAgents: { navigator.show(.agents) })
        await model.load()
        let row = try #require(model.rows.first)
        #expect(row.heading == "No agent has picked up this task")
        let report = "“Fix the totals on the invoice page” returned to Ready. Claude, Team stopped reporting."
        #expect(row.body == report + " It has waited 31 minutes.")
        #expect(row.buttons.map(\.label) == ["Open task", "Open Agents"])
        #expect(BannedTerms.found(in: row.heading + " " + row.body).isEmpty)
        await model.perform(.openTask, on: row.id)
        #expect(navigator.openTaskID == Fixtures.taskID)
        #expect(!navigator.takeEditRequest(for: Fixtures.taskID))
        await model.perform(.openAgents, on: row.id)
        #expect(navigator.place == .agents)
    }

    @Test("an approval missing its action is one plain line with no button")
    func unknownKind() async {
        let model = makeModel(owner([Fixtures.item(.approval, seq: 8)]))
        await model.load()
        let row = try? #require(model.rows.first)
        #expect(row?.buttons.isEmpty == true)
        #expect(row?.kind == .approval)
        #expect(row?.heading == "An action needs your approval")
        #expect(row?.body == "The details could not be read.")
    }

    @Test("rows are in the order the items opened, and no sentence carries an email or a banned word")
    func orderAndWords() async {
        let model = makeModel(owner([
            Fixtures.pastRound(seq: 9), Fixtures.signedOut(seq: 4), Fixtures.limit(seq: 6),
            Fixtures.item(.approval, seq: 8),
        ]))
        await model.load()
        #expect(model.rows.map(\.kind) == [.accountSignedOut, .limitWithNoResetTime, .approval, .pastRoundLimit])
        for row in model.rows {
            let text = ([row.heading, row.body] + row.buttons.map(\.label)).joined(separator: " ")
            #expect(!text.contains(Fixtures.madeUpEmail), "\(text)")
            #expect(!text.contains("@"), "\(text)")
            #expect(BannedTerms.found(in: text).isEmpty, "\(text)")
        }
    }

    @Test("a task the board does not know is named plainly, not by an id")
    func unknownTask() async {
        let missing = UUID()
        let model = makeModel(owner([Fixtures.pastRound(seq: 3, task: missing)]))
        await model.load()
        #expect(model.rows.first?.heading == "A task was sent back 3 times")
        #expect(!(model.rows.first?.heading.contains(missing.uuidString) ?? true))
    }

    // MARK: reading

    @Test("the board and the credentials are read before the inbox, and the lower position is noted")
    func readOrder() async {
        let reads = Locked<[Int]>([])
        let owner = owner([Fixtures.signedOut(seq: 5)])
        let model = makeModel(owner, reads: reads)
        await model.load()
        #expect(owner.calls.map(\.operation) == [.getBoard, .listCredentials, .listInbox])
        #expect(reads.value == [30])
    }

    @Test("it asks for every open item, with no position and no wait")
    func asksForAll() async {
        let seen = Locked<[(Int?, Int?)]>([])
        let owner = owner([])
        owner.script {
            $0.listInbox = { after, wait in
                seen.update { $0.append((after, wait)) }
                return Fixtures.page([])
            }
        }
        await makeModel(owner).load()
        #expect(seen.value.count == 1)
        #expect(seen.value.first?.0 == nil && seen.value.first?.1 == nil)
    }

    @Test("a read that cannot reach the server keeps the rows shown before and says so in one line")
    func cannotReach() async {
        let owner = owner([Fixtures.signedOut(seq: 5)])
        let model = makeModel(owner)
        await model.load()
        owner.script { $0.listInbox = { _, _ in throw URLError(.notConnectedToInternet) } }
        await model.load()
        #expect(model.state == .failed(.cannotReach))
        #expect(model.rows.count == 1)
    }

    @Test("a 401 shows the signed-out state")
    func unauthenticated() async {
        let owner = owner([])
        owner.script { $0.listInbox = { _, _ in throw ShellFixtures.unauthenticated() } }
        let model = makeModel(owner)
        await model.load()
        #expect(model.state == .signedOut)
    }

    @Test("names that cannot be read leave the item shown with plain fallbacks")
    func namesFail() async {
        let owner = owner([Fixtures.signedOut(seq: 5)])
        owner.script { $0.board = { throw URLError(.timedOut) } }
        let model = makeModel(owner)
        await model.load()
        #expect(model.rows.first?.heading == "An account is signed out")
    }

    @Test("an event from the tail reads again, and a settled item leaves the list")
    func readsAgainOnEvents() async {
        let open = Locked([Fixtures.signedOut(seq: 5)])
        let owner = Fixtures.owner(open: open)
        let batches = Locked<[EventsPage]>([])
        owner.script {
            $0.events = { _, _, _ in
                while true {
                    if let page = batches.update({ $0.isEmpty ? nil : $0.removeFirst() }) { return page }
                    try await Task.sleep(for: .milliseconds(2))
                }
            }
        }
        let feed = EventFeed(owner: owner, waitSeconds: 25, retryDelay: .milliseconds(5))
        let model = NeedsYouModel(
            api: owner, noteRead: { feed.noteRead(asOfSeq: $0) }, openTask: { _, _ in }, timing: .quick)
        model.attach(to: feed)
        await model.load()
        #expect(model.rows.count == 1)
        open.value = []
        batches.update { $0.append(EventsPage(events: [ShellFixtures.event(seq: 40)], nextAfterSeq: 40)) }
        #expect(await ShellFixtures.eventually { model.rows.isEmpty })
        model.detach()
        feed.stop()
    }

    // MARK: the five items of the rule checks (RM-1, contract: needs_you.json)

    private func ruleModel(
        _ items: [InboxItem], checks: [RuleCheckRow] = [Fixtures.check()], opened: Locked<[UUID]> = Locked([]),
        agents: Locked<Int> = Locked(0)
    ) -> (NeedsYouModel, FakeOwnerAPI) {
        let owner = Fixtures.ruleOwner(open: Locked(items), checks: checks)
        return (makeModel(owner, opened: opened, agents: agents), owner)
    }

    @Test("the five kinds are the ones that get a row, and each has exactly the choices the contract lists")
    func fiveKindsWithTheirChoices() async {
        let expected: [(NeedsYouItem, [InboxChoice], [NeedsYouButton.Action], [String])] = [
            (.refusedForEveryAgent, [.editContract, .overrideOnce, .turnRuleOff, .cancel],
             [.changeTask, .letThroughOnce, .turnRuleOff, .cancelTask],
             ["Change the task", "Let it through once", "Turn the rule off", "Cancel task"]),
            (.checkPastRerunLimit, [.overrideOnce, .editContract, .cancel],
             [.letThroughOnce, .changeTask, .cancelTask], ["Let it through once", "Change the task", "Cancel task"]),
            (.checkCouldNotRun, [.runAgain, .overrideOnce, .turnRuleOff],
             [.runAgain, .letThroughOnce, .turnRuleOff], ["Run it again", "Let it through once", "Turn the rule off"]),
            (.noReviewerEligible, [.connectSeat, .turnRuleOff],
             [.connectAgent, .turnRuleOff], ["Connect an agent", "Turn the rule off"]),
        ]
        for (kind, choices, actions, labels) in expected {
            #expect(NeedsYouWords.isShown(kind), "\(kind)")
            #expect(Fixtures.defaultChoices(kind) == choices, "the fixture keeps the contract's order: \(kind)")
            let (model, _) = ruleModel([Fixtures.ruleItem(kind, seq: 5)])
            await model.load()
            #expect(model.rows.first?.buttons.map(\.action) == actions, "\(kind)")
            #expect(model.rows.first?.buttons.map(\.label) == labels, "\(kind)")
        }
        #expect(NeedsYouWords.isShown(.orchestratorOffline))
    }

    @Test("a button is offered only when the item's own choices include it")
    func ruleButtonsFollowChoices() async {
        let (model, _) = ruleModel([Fixtures.ruleItem(.checkCouldNotRun, seq: 5, choices: [.runAgain])])
        await model.load()
        #expect(model.rows.first?.buttons.map(\.action) == [.runAgain])
    }

    @Test("Every agent was turned away: the heading, the task, the rule's name and the reason, all as data")
    func refusedRow() async {
        let (model, owner) = ruleModel([Fixtures.ruleItem(.refusedForEveryAgent, seq: 5)])
        await model.load()
        let row = try? #require(model.rows.first)
        #expect(row?.heading == "Every agent was turned away")
        #expect(row?.body.contains(Fixtures.taskTitle) == true)
        #expect(row?.ruleName == Fixtures.ruleName)
        #expect(row?.reason == Fixtures.reason)
        #expect(Fixtures.calls(owner, .getTask).count == 1)
    }

    @Test("Checked too many times and A check could not run have their own words, the rule and the reason")
    func rerunAndCouldNotRunRows() async {
        let (model, _) = ruleModel([
            Fixtures.ruleItem(.checkPastRerunLimit, seq: 5), Fixtures.ruleItem(.checkCouldNotRun, seq: 6),
        ])
        await model.load()
        #expect(model.rows.map(\.heading) == ["Checked too many times", "A check could not run"])
        for row in model.rows {
            #expect(row.body.contains(Fixtures.taskTitle))
            #expect(row.ruleName == Fixtures.ruleName)
            #expect(row.reason == Fixtures.reason)
        }
        // Review finding 24: the checks ran and did not pass; they did not go unanswered.
        #expect(model.rows.first?.body == "\(Fixtures.taskTitle) was checked as many times as the rule allows, and it "
            + "did not pass. It waits until you choose what happens next.")
    }

    @Test("No agent may review this: the rule is read from the rules list, and there is no reason")
    func noReviewerRow() async {
        let (model, owner) = ruleModel([
            Fixtures.ruleItem(.noReviewerEligible, seq: 5, rule: Fixtures.providerRuleID, check: nil)
        ])
        await model.load()
        let row = try? #require(model.rows.first)
        #expect(row?.heading == "No agent may review this")
        #expect(row?.body.contains(Fixtures.taskTitle) == true)
        #expect(row?.ruleName == Fixtures.providerRuleName)
        #expect(row?.reason == nil)
        #expect(Fixtures.calls(owner, .getTask).isEmpty, "there is no check to read")
    }

    @Test("the rule and the reason are read once for each task, and not at all when no such item is open")
    func readsOnlyWhatItNeeds() async {
        let (none, plain) = ruleModel([Fixtures.signedOut(seq: 5)])
        await none.load()
        #expect(plain.calls.map(\.operation) == [.getBoard, .listCredentials, .listInbox])

        let (two, owner) = ruleModel([
            Fixtures.ruleItem(.checkCouldNotRun, seq: 5), Fixtures.ruleItem(.checkPastRerunLimit, seq: 6),
        ])
        await two.load()
        #expect(Fixtures.calls(owner, .getTask).count == 1)
    }

    @Test("a rule or a reason that cannot be read leaves the row without them, and with its buttons")
    func ruleReadsFail() async {
        let (model, owner) = ruleModel([Fixtures.ruleItem(.checkCouldNotRun, seq: 5)])
        owner.script {
            $0.task = { _ in throw URLError(.timedOut) }
            $0.listRules = { throw URLError(.timedOut) }
        }
        await model.load()
        #expect(model.state == .loaded)
        let row = try? #require(model.rows.first)
        #expect(row?.heading == "A check could not run")
        #expect(row?.ruleName == nil)
        #expect(row?.reason == nil)
        #expect(row?.buttons.count == 3)
    }

    @Test("a check with no reason, or an empty one, shows none")
    func noReason() async {
        let (model, _) = ruleModel(
            [Fixtures.ruleItem(.checkCouldNotRun, seq: 5)], checks: [Fixtures.check(result: .error, reason: "  ")])
        await model.load()
        #expect(model.rows.first?.ruleName == Fixtures.ruleName)
        #expect(model.rows.first?.reason == nil)
    }

    @Test("the offline item is one plain line with no button, and says how many checks are waiting now")
    func offlineRow() async {
        let open = Locked([Fixtures.offline(seq: 5, waiting: 3)])
        let owner = Fixtures.ruleOwner(open: open)
        let model = makeModel(owner)
        await model.load()
        let row = try? #require(model.rows.first)
        #expect(row?.kind == .orchestratorOffline)
        #expect(row?.heading == "The agent that checks tasks is offline")
        #expect(row?.body.hasPrefix("3 checks are waiting.") == true)
        #expect(row?.buttons.isEmpty == true)
        #expect(row?.taskID == nil)
        #expect(Fixtures.calls(owner, .getTask).isEmpty)

        // The count is the one the server reads each time, not the one the item opened with.
        open.value = [Fixtures.offline(seq: 5, id: open.value[0].id, waiting: 1)]
        await model.load()
        #expect(model.rows.first?.body.hasPrefix("1 check is waiting.") == true)
        open.value = [Fixtures.offline(seq: 5, id: open.value[0].id, waiting: 12)]
        await model.load()
        #expect(model.rows.first?.body.hasPrefix("12 checks are waiting.") == true)
    }

    @Test("the offline item with no count says so without a number, and names the account that is the cause")
    func offlineWithoutCountAndWithAccount() async {
        let (model, _) = ruleModel([Fixtures.offline(seq: 5, waiting: nil, credential: Fixtures.credentialID)])
        await model.load()
        let body = model.rows.first?.body ?? ""
        #expect(!body.contains("0"))
        #expect(body.hasPrefix("Checks wait until the agent is back"))
        // Review finding 22: the account's state, not only its name (L401).
        #expect(body.contains("Claude, Personal is signed out. Look at it in Credentials."))
        #expect(!body.contains(Fixtures.madeUpEmail))
    }

    @Test("the offline item names the account's reset time when it is at its limit until a time (L401)")
    func offlineLimitedUntil() async {
        let until = Date().addingTimeInterval(3 * 3600)
        let credentials = CredentialsList(
            credentials: [
                CredentialWithReading(
                    credential: Credential(
                        id: Fixtures.credentialID, provider: .claude, name: "Personal", state: .active,
                        limitedUntil: until, limitedSince: Date().addingTimeInterval(-60), position: 1))
            ], asOfSeq: 31)
        let owner = Fixtures.owner(
            open: Locked([Fixtures.offline(seq: 5, credential: Fixtures.credentialID)]), credentials: credentials)
        owner.script { $0.systemHealth = { Self.health(.offline) } }
        let model = makeModel(owner)
        await model.load()
        let time = ResetTime.text(for: until, clock: .system)
        #expect(model.rows.first?.body.contains("Claude, Personal is at its limit until \(time). Look at it in Credentials.") == true)
    }

    @Test("the offline item with no agent set up to check says to connect one, not that it will be back")
    func offlineNotSetUp() async {
        let owner = Fixtures.ruleOwner(open: Locked([Fixtures.offline(seq: 5, waiting: 2)]))
        owner.script { $0.systemHealth = { Self.health(.notSetUp) } }
        let model = makeModel(owner)
        await model.load()
        #expect(model.rows.first?.body == "No agent is set up to check tasks. Connect one in Agents.")

        owner.script { $0.systemHealth = { Self.health(.offline) } }
        await model.load()
        #expect(model.rows.first?.body.hasPrefix("2 checks are waiting. They start on their own when the agent is back.") == true)
    }

    nonisolated private static func health(_ orchestrator: OrchestratorState) -> SystemHealth {
        SystemHealth(
            sweepLastRanAt: nil, sweepLate: false, helperLastReportedAt: nil, queuedHelperRequests: 0, readyTasks: 0,
            waitingReviews: 0, orchestrator: orchestrator)
    }

    @Test("every sentence of the five items is free of an email and of a banned word, filled in")
    func fiveItemsTidy() async {
        let (model, _) = ruleModel([
            Fixtures.ruleItem(.refusedForEveryAgent, seq: 1), Fixtures.ruleItem(.checkPastRerunLimit, seq: 2),
            Fixtures.ruleItem(.checkCouldNotRun, seq: 3), Fixtures.ruleItem(.noReviewerEligible, seq: 4),
            Fixtures.offline(seq: 5, credential: Fixtures.credentialID),
        ])
        await model.load()
        #expect(model.rows.count == 5)
        for row in model.rows {
            let text = ([row.heading, row.body] + row.buttons.map(\.label)).joined(separator: " ")
            #expect(!text.contains("@"), "\(text)")
            #expect(!text.contains("{"), "\(text)")
            #expect(BannedTerms.found(in: text).isEmpty, "\(text)")
        }
    }

    // MARK: the buttons of the five items

    @Test("Run it again sends rerun_check for the check the item names, then reads again")
    func runAgain() async throws {
        let (model, owner) = ruleModel([Fixtures.ruleItem(.checkCouldNotRun, seq: 5)])
        owner.script { $0.rerunCheck = { _, key in AgentFixtures.plain(.rerunCheck, key: key) } }
        await model.load()
        let id = try #require(model.rows.first?.id)
        owner.forgetCalls()
        await model.perform(.runAgain, on: id)
        let sent = Fixtures.calls(owner, .rerunCheck)
        #expect(sent.count == 1)
        #expect(sent.first?.path["id"] == Fixtures.checkID.contractString)
        #expect(Fixtures.calls(owner, .listInbox).count == 1)
    }

    @Test("Let it through once asks why first, sends nothing until there is a reason, and sends it as the owner wrote it")
    func letThroughOnce() async throws {
        let (model, owner) = ruleModel([Fixtures.ruleItem(.refusedForEveryAgent, seq: 5)])
        owner.script { $0.overrideCheck = { _, _, key in AgentFixtures.plain(.overrideCheck, key: key) } }
        await model.load()
        let id = try #require(model.rows.first?.id)
        owner.forgetCalls()
        await model.perform(.letThroughOnce, on: id)
        #expect(model.letThroughRow == id)
        #expect(Fixtures.calls(owner, .overrideCheck).isEmpty)
        #expect(!model.canLetThrough)
        model.letThroughReason = "   "
        #expect(!model.canLetThrough)
        await model.confirmLetThrough()
        #expect(Fixtures.calls(owner, .overrideCheck).isEmpty, "a blank reason sends nothing")
        model.letThroughReason = "  It is fine; the page is named in the details.  "
        #expect(model.canLetThrough)
        await model.confirmLetThrough()
        let sent = Fixtures.calls(owner, .overrideCheck)
        #expect(sent.count == 1)
        #expect(sent.first?.path["id"] == Fixtures.checkID.contractString)
        guard case .object(let fields)? = sent.first?.body else { Issue.record("no body"); return }
        #expect(fields["reason"] == .string("It is fine; the page is named in the details."))
        #expect(model.letThroughRow == nil)
        #expect(model.letThroughReason.isEmpty)
        #expect(Fixtures.calls(owner, .listInbox).count == 1)
    }

    @Test("Go back on the reason drops it and sends nothing")
    func letThroughDismissed() async throws {
        let (model, owner) = ruleModel([Fixtures.ruleItem(.checkPastRerunLimit, seq: 5)])
        await model.load()
        let id = try #require(model.rows.first?.id)
        await model.perform(.letThroughOnce, on: id)
        model.letThroughReason = "because"
        model.dismissLetThrough()
        #expect(model.letThroughRow == nil)
        #expect(model.letThroughReason.isEmpty)
        #expect(Fixtures.calls(owner, .overrideCheck).isEmpty)
    }

    @Test("a refused Let it through once leaves the reason in place, with one plain line on the row")
    func letThroughRefused() async throws {
        let (model, owner) = ruleModel([Fixtures.ruleItem(.checkCouldNotRun, seq: 5)])
        owner.script { $0.overrideCheck = { _, _, _ in throw URLError(.timedOut) } }
        await model.load()
        let id = try #require(model.rows.first?.id)
        await model.perform(.letThroughOnce, on: id)
        model.letThroughReason = "because"
        await model.confirmLetThrough()
        #expect(model.failure(for: id) == ShellCopy.cannotReach.text)
        #expect(model.letThroughReason == "because")
        #expect(model.letThroughRow == id)
    }

    @Test("Let it through once with no check named by the item sends nothing")
    func letThroughNeedsACheck() async throws {
        let (model, owner) = ruleModel([Fixtures.ruleItem(.refusedForEveryAgent, seq: 5, check: nil)])
        await model.load()
        let id = try #require(model.rows.first?.id)
        await model.perform(.letThroughOnce, on: id)
        #expect(model.letThroughRow == nil)
        #expect(Fixtures.calls(owner, .overrideCheck).isEmpty)
    }

    @Test("Turn the rule off asks first, and then sends disable_rule for the rule the item names")
    func turnRuleOff() async throws {
        let (model, owner) = ruleModel([Fixtures.ruleItem(.noReviewerEligible, seq: 5, rule: Fixtures.providerRuleID, check: nil)])
        owner.script { $0.disableRule = { _, key in AgentFixtures.plain(.disableRule, key: key) } }
        await model.load()
        let id = try #require(model.rows.first?.id)
        owner.forgetCalls()
        await model.perform(.turnRuleOff, on: id)
        #expect(model.confirmingTurnOff == id)
        #expect(Fixtures.calls(owner, .disableRule).isEmpty)
        model.dismissTurnOff()
        #expect(model.confirmingTurnOff == nil)
        await model.perform(.turnRuleOff, on: id)
        await model.confirmTurnOff()
        let sent = Fixtures.calls(owner, .disableRule)
        #expect(sent.count == 1)
        #expect(sent.first?.path["id"] == Fixtures.providerRuleID.contractString)
        #expect(model.confirmingTurnOff == nil)
        #expect(Fixtures.calls(owner, .listInbox).count == 1)
    }

    @Test("Change the task opens the task's page to edit; Connect an agent shows the Agents screen")
    func changeAndConnect() async throws {
        let opened = Locked<[UUID]>([])
        let agents = Locked(0)
        let (model, _) = ruleModel(
            [Fixtures.ruleItem(.refusedForEveryAgent, seq: 5), Fixtures.ruleItem(.noReviewerEligible, seq: 6)],
            opened: opened, agents: agents)
        await model.load()
        let refused = try #require(model.rows.first { $0.kind == .refusedForEveryAgent }?.id)
        let noReviewer = try #require(model.rows.first { $0.kind == .noReviewerEligible }?.id)
        await model.perform(.changeTask, on: refused)
        #expect(opened.value == [Fixtures.taskID])
        await model.perform(.connectAgent, on: noReviewer)
        #expect(agents.value == 1)
    }

    @Test("Cancel task on a check item asks first and then cancels the task")
    func cancelOnACheckItem() async throws {
        let (model, owner) = ruleModel([Fixtures.ruleItem(.checkPastRerunLimit, seq: 5)])
        owner.script { $0.cancelTask = { _, key in AgentFixtures.plain(.cancel, key: key) } }
        await model.load()
        let id = try #require(model.rows.first?.id)
        await model.perform(.cancelTask, on: id)
        #expect(model.confirmingCancel == id)
        await model.confirmCancel()
        #expect(Fixtures.calls(owner, .cancelTask).first?.path["id"] == Fixtures.taskID.contractString)
    }

    @Test("a button the row does not have sends nothing")
    func foreignButton() async throws {
        let (model, owner) = ruleModel([Fixtures.ruleItem(.noReviewerEligible, seq: 5, check: nil)])
        await model.load()
        let id = try #require(model.rows.first?.id)
        owner.forgetCalls()
        await model.perform(.runAgain, on: id)
        await model.perform(.letThroughOnce, on: id)
        #expect(model.letThroughRow == nil)
        #expect(owner.calls.isEmpty)
    }

    @Test("the five rows draw, light and dark, and with the reason and the confirmations open")
    func fiveRowsDraw() async throws {
        let (model, _) = ruleModel([
            Fixtures.ruleItem(.refusedForEveryAgent, seq: 1), Fixtures.ruleItem(.checkCouldNotRun, seq: 2),
            Fixtures.ruleItem(.noReviewerEligible, seq: 3, check: nil), Fixtures.offline(seq: 4),
        ])
        await model.load()
        let draw = { (dark: Bool) in
            AgentFixtures.draws(
                NeedsYouContent(model: model, notificationsAreOff: true).environment(\.colorScheme, dark ? .dark : .light))
        }
        #expect(draw(false))
        #expect(draw(true))
        let refused = try #require(model.rows.first { $0.kind == .refusedForEveryAgent }?.id)
        await model.perform(.letThroughOnce, on: refused)
        #expect(draw(false))
        let row = try #require(model.rows.first { $0.id == refused })
        #expect(AgentFixtures.draws(NeedsYouRowView(row: row, model: model), width: 520, height: 320))
        #expect(AgentFixtures.draws(NeedsYouRowView(row: row, model: model).environment(\.colorScheme, .dark), width: 520, height: 320))
        model.dismissLetThrough()
        let couldNot = try #require(model.rows.first { $0.kind == .checkCouldNotRun }?.id)
        await model.perform(.turnRuleOff, on: couldNot)
        #expect(draw(false))
    }

    // MARK: Sign in again follows the helper request to its end

    @Test("Sign in again sends sign_in_again for the account, shows the waiting line, follows the request, reads again")
    func signInAgain() async throws {
        let owner = owner([Fixtures.signedOut(seq: 5)])
        let request = Fixtures.requestID
        let asked = Locked(0)
        let sawWaiting = Locked(false)
        let box = Locked<NeedsYouModel?>(nil)
        owner.script {
            $0.signInAgain = { _, key in AgentFixtures.plain(.signInAgain, key: key, helperRequest: request) }
            $0.helperRequest = { _, _, _ in
                let n = asked.update { $0 += 1; return $0 }
                if n == 1 {
                    return AgentFixtures.request(request, kind: .openSignIn, state: .pickedUp, updated: 1, credential: Fixtures.credentialID)
                }
                await MainActor.run {
                    if let model = box.value, let id = model.rows.first?.id, model.isWaitingForSignIn(id) { sawWaiting.value = true }
                }
                return AgentFixtures.request(
                    request, kind: .openSignIn, state: .finished, result: AgentFixtures.finished(), updated: 2,
                    credential: Fixtures.credentialID)
            }
        }
        let model = makeModel(owner)
        box.value = model
        await model.load()
        let id = try #require(model.rows.first?.id)
        owner.forgetCalls()
        await model.perform(.signInAgain, on: id)
        let sent = Fixtures.calls(owner, .signInAgain)
        #expect(sent.count == 1)
        #expect(sent.first?.path["id"] == Fixtures.credentialID.contractString)
        #expect(sent.first?.key != nil)
        #expect(asked.value == 2)
        #expect(sawWaiting.value)
        #expect(!model.isWaitingForSignIn(id))
        #expect(model.failure(for: id) == nil)
        #expect(Fixtures.calls(owner, .listInbox).count == 1)
        #expect(NeedsYouCopy.signInWaiting.text == "Waiting for you to sign in in the window that opened")
    }

    @Test("Sign in again on a Gemini inbox item offers an optional authorization code field")
    func signInAgainGeminiBrowser() async throws {
        let gemini = CredentialsList(credentials: [
            CredentialWithReading(credential: Credential(
                id: Fixtures.credentialID, provider: .gemini, name: "Work", state: .signedOut, position: 1))
        ], asOfSeq: 31)
        let owner = Fixtures.owner(open: Locked([Fixtures.signedOut(seq: 5)]), credentials: gemini)
        let request = Fixtures.requestID
        let polls = Locked(0)
        let seen = Locked<[(String?, Bool)]>([])
        let box = Locked<NeedsYouModel?>(nil)
        owner.script {
            $0.signInAgain = { _, key in AgentFixtures.plain(.signInAgain, key: key, helperRequest: request) }
            $0.helperRequest = { _, _, _ in
                if polls.update({ $0 += 1; return $0 }) == 1 {
                    return AgentFixtures.request(
                        request, kind: .openSignIn, state: .pickedUp,
                        progress: [AgentFixtures.progress(.signedIn, .waitingForSignIn)], updated: 1,
                        credential: Fixtures.credentialID)
                }
                if let model = box.value, let rowID = await MainActor.run(body: { model.rows.first?.id }) {
                    await MainActor.run {
                        seen.update {
                            $0.append((model.signInWaitingLine(rowID), model.isWaitingForSignInCode(rowID)))
                        }
                    }
                }
                return AgentFixtures.request(
                    request, kind: .openSignIn, state: .finished, result: AgentFixtures.finished(), updated: 2,
                    credential: Fixtures.credentialID)
            }
        }
        let model = makeModel(owner)
        box.update { $0 = model }
        await model.load()
        let id = try #require(model.rows.first?.id)
        await model.perform(.signInAgain, on: id)
        #expect(seen.value.count == 1)
        #expect(seen.value[0].0 == "Finish signing in to Antigravity in your browser. If you get an authorization code, paste it here.")
        #expect(seen.value[0].1 == true)
    }

    @Test("Sign in again on a readsFromTerminal inbox item prompts for the pasted authorization code and sends it locally")
    func signInAgainGemini() async throws {
        let gemini = CredentialsList(credentials: [
            CredentialWithReading(credential: Credential(
                id: Fixtures.credentialID, provider: .gemini, name: "Work", state: .signedOut, position: 1))
        ], asOfSeq: 31)
        let owner = Fixtures.owner(open: Locked([Fixtures.signedOut(seq: 5)]), credentials: gemini)
        let runtime = FakeAppRuntime()
        let request = Fixtures.requestID
        let polls = Locked(0)
        let finishGate = Locked(false)
        let waitingFlags = Locked<[Bool]>([])
        let box = Locked<NeedsYouModel?>(nil)
        owner.script {
            $0.signInAgain = { _, key in AgentFixtures.plain(.signInAgain, key: key, helperRequest: request) }
            $0.helperRequest = { _, _, _ in
                let poll = polls.update { $0 += 1; return $0 }
                if let rowID = await MainActor.run(body: { box.value?.rows.first?.id }) {
                    let flag = await MainActor.run { box.value?.isWaitingForSignInCode(rowID) ?? false }
                    waitingFlags.update { $0.append(flag) }
                }
                switch poll {
                case 1:
                    return AgentFixtures.request(
                        request, kind: .openSignIn, state: .pickedUp,
                        progress: [AgentFixtures.progress(.signedIn, .waitingForSignIn)], updated: 1,
                        credential: Fixtures.credentialID)
                case 2:
                    while !finishGate.value { try? await Task.sleep(for: .milliseconds(10)) }
                    return AgentFixtures.request(
                        request, kind: .openSignIn, state: .pickedUp,
                        progress: [
                            AgentFixtures.progress(.signedIn, .waitingForSignIn),
                            AgentFixtures.progress(.signedIn, .passed),
                            AgentFixtures.progress(.testPrompt, .running),
                        ], updated: 2,
                        credential: Fixtures.credentialID)
                default:
                    return AgentFixtures.request(
                        request, kind: .openSignIn, state: .finished, result: AgentFixtures.finished(), updated: 3,
                        credential: Fixtures.credentialID)
                }
            }
        }
        let model = NeedsYouModel(
            api: owner, noteRead: { _ in }, openTask: { _, _ in }, timing: .quick, helper: runtime.helper,
            tables: ProviderTables.madeUp(harnessFor: .gemini, readsFromTerminal: .yes))
        box.update { $0 = model }
        await model.load()
        let id = try #require(model.rows.first?.id)
        let task = Task { await model.perform(.signInAgain, on: id) }
        #expect(await ShellFixtures.eventually { model.isWaitingForSignInCode(id) })
        #expect(model.signInWaitingLine(id)
            == "Finish signing in to Antigravity in your browser. If you get an authorization code, paste it here.")
        #expect(!model.canSubmitSignInCode(id))

        model.setSignInCodeInput("4/0AeanS0needsYouCode", for: id)
        #expect(model.canSubmitSignInCode(id))
        let overLimit = String(repeating: "a", count: LocalHelperMessage.maxSignInCodeBytes + 1)
        for bad in ["abc\r\ndef", "\0", "\u{001B}", "\u{2028}", overLimit] {
            model.setSignInCodeInput(bad, for: id)
            #expect(!model.canSubmitSignInCode(id))
        }
        model.setSignInCodeInput("4/0AeanS0needsYouCode", for: id)
        await model.submitSignInCode(for: id)
        #expect(model.signInCodeInput(for: id).isEmpty)

        finishGate.value = true
        await task.value
        #expect(waitingFlags.value.last == false)
        #expect(model.signInWaitingLine(id) == nil)
        #expect(!model.isWaitingForSignInCode(id))
        let messages = runtime.fakeHelper.messages.value
        #expect(messages.count == 1)
        if case .signInCode(let cred, let code)? = messages.first {
            #expect(cred == Fixtures.credentialID && code == "4/0AeanS0needsYouCode")
        } else {
            Issue.record("expected .signInCode local message")
        }
    }

    @Test("numbered Sign in again on a readsFromTerminal inbox item prompts for and submits the pasted code locally")
    func numberedSignInAgainGemini() async throws {
        let gemini = CredentialsList(credentials: [
            CredentialWithReading(credential: Credential(
                id: Fixtures.credentialID, provider: .gemini, name: "Work", state: .signedOut, position: 1))
        ], asOfSeq: 31)
        var numbered = Fixtures.signedOut(seq: 6)
        numbered.solutions = [InboxSolution(choice: .signInAgain, text: "Sign in again.")]
        numbered.revision = 1
        let owner = Fixtures.owner(open: Locked([numbered]), credentials: gemini)
        let runtime = FakeAppRuntime()
        let request = Fixtures.requestID
        let polls = Locked(0)
        let finishGate = Locked(false)
        let sentOperation = Locked<ContractOperation?>(nil)
        owner.script {
            $0.submitSolution = { command, key in
                sentOperation.value = command.operation
                return AgentFixtures.plain(.signInAgain, key: key, helperRequest: request)
            }
            $0.helperRequest = { _, _, _ in
                let poll = polls.update { $0 += 1; return $0 }
                if poll == 1 {
                    return AgentFixtures.request(
                        request, kind: .openSignIn, state: .pickedUp,
                        progress: [AgentFixtures.progress(.signedIn, .waitingForSignIn)], updated: 1,
                        credential: Fixtures.credentialID)
                }
                while !finishGate.value { try? await Task.sleep(for: .milliseconds(10)) }
                return AgentFixtures.request(
                    request, kind: .openSignIn, state: .finished, result: AgentFixtures.finished(), updated: 2,
                    credential: Fixtures.credentialID)
            }
        }
        let model = NeedsYouModel(
            api: owner, noteRead: { _ in }, openTask: { _, _ in }, timing: .quick, helper: runtime.helper,
            tables: ProviderTables.madeUp(harnessFor: .gemini, readsFromTerminal: .yes))
        await model.load()
        let row = model.rows[0]
        let task = Task { await model.pick(number: 1, on: row) }
        #expect(await ShellFixtures.eventually { model.isWaitingForSignInCode(row.id) })
        #expect(sentOperation.value == .signInAgain)
        #expect(model.signInWaitingLine(row.id)
            == "Finish signing in to Antigravity in your browser. If you get an authorization code, paste it here.")
        model.setSignInCodeInput("4/0AeanS0numberedCode", for: row.id)
        await model.submitSignInCode(for: row.id)
        #expect(model.signInCodeInput(for: row.id).isEmpty)

        finishGate.value = true
        await task.value
        #expect(!model.isWaitingForSignInCode(row.id))
        let messages = runtime.fakeHelper.messages.value
        #expect(messages.count == 1)
        if case .signInCode(let cred, let code)? = messages.first {
            #expect(cred == Fixtures.credentialID && code == "4/0AeanS0numberedCode")
        } else {
            Issue.record("expected .signInCode local message")
        }
    }

    @Test("a sign-in that fails says which tool and what it did not do, in one line on that row")
    func signInFails() async throws {
        let owner = owner([Fixtures.signedOut(seq: 5)])
        let request = Fixtures.requestID
        owner.script {
            $0.signInAgain = { _, key in AgentFixtures.plain(.signInAgain, key: key, helperRequest: request) }
            $0.helperRequest = { _, _, _ in
                AgentFixtures.request(
                    request, kind: .openSignIn, state: .failed,
                    progress: [AgentFixtures.progress(.signedIn, .failed, failure: .notSignedIn)],
                    result: AgentFixtures.finished(.failed, failing: [HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn)]),
                    credential: Fixtures.credentialID)
            }
        }
        let model = makeModel(owner)
        await model.load()
        let id = try #require(model.rows.first?.id)
        await model.perform(.signInAgain, on: id)
        #expect(model.failure(for: id) == "Claude Code is not signed in.")
        #expect(!model.isWaitingForSignIn(id))
    }

    @Test("Sign in again after the network failed uses the same key; after an answer a new one")
    func signInKeys() async throws {
        let owner = owner([Fixtures.signedOut(seq: 5)])
        let request = Fixtures.requestID
        let attempts = Locked(0)
        owner.script {
            $0.signInAgain = { _, key in
                if attempts.update({ $0 += 1; return $0 }) == 1 { throw URLError(.timedOut) }
                return AgentFixtures.plain(.signInAgain, key: key, helperRequest: request)
            }
            $0.helperRequest = { _, _, _ in
                AgentFixtures.request(request, kind: .openSignIn, state: .finished, result: AgentFixtures.finished())
            }
        }
        let model = makeModel(owner)
        await model.load()
        let id = try #require(model.rows.first?.id)
        await model.perform(.signInAgain, on: id)
        #expect(model.failure(for: id) == ShellCopy.cannotReach.text)
        await model.perform(.signInAgain, on: id)
        await model.perform(.signInAgain, on: id)
        let keys = Fixtures.calls(owner, .signInAgain).map(\.key)
        #expect(keys.count == 3 && keys[0] == keys[1] && keys[1] != keys[2])
    }

    @Test("a refused Sign in again shows the sentence for its code")
    func signInRefused() async throws {
        let owner = owner([Fixtures.signedOut(seq: 5)])
        let refusal = Refusal(code: .forbidden, ruleID: nil, reason: nil)
        owner.script { $0.signInAgain = { _, key in .refused(refusal, key: key.value, command: .signInAgain) } }
        let model = makeModel(owner)
        await model.load()
        let id = try #require(model.rows.first?.id)
        await model.perform(.signInAgain, on: id)
        #expect(model.failure(for: id) == ShellCopy.refusalForbidden.text)
    }

    // MARK: the round limit's three choices

    @Test("Let it try once more sends allow_another_round for the task, with a key kept until the server answers")
    func allowAnotherRound() async throws {
        let owner = owner([Fixtures.pastRound(seq: 7)])
        let attempts = Locked(0)
        owner.script {
            $0.allowAnotherRound = { _, key in
                if attempts.update({ $0 += 1; return $0 }) == 1 { throw URLError(.timedOut) }
                return AgentFixtures.plain(.allowAnotherRound, key: key)
            }
        }
        let model = makeModel(owner)
        await model.load()
        let id = try #require(model.rows.first?.id)
        await model.perform(.allowAnotherTry, on: id)
        #expect(model.failure(for: id) == ShellCopy.cannotReach.text)
        await model.perform(.allowAnotherTry, on: id)
        await model.perform(.allowAnotherTry, on: id)
        let sent = Fixtures.calls(owner, .allowAnotherRound)
        #expect(sent.count == 3)
        #expect(sent.allSatisfy { $0.path["id"] == Fixtures.taskID.contractString })
        #expect(sent[0].key == sent[1].key && sent[1].key != sent[2].key)
        #expect(model.failure(for: id) == nil)
    }

    @Test("Cancel task asks first and sends nothing; after the owner confirms it sends cancel_task")
    func cancelTask() async throws {
        let owner = owner([Fixtures.pastRound(seq: 7)])
        owner.script { $0.cancelTask = { _, key in AgentFixtures.plain(.cancel, key: key) } }
        let model = makeModel(owner)
        await model.load()
        let id = try #require(model.rows.first?.id)
        await model.perform(.cancelTask, on: id)
        #expect(model.confirmingCancel == id)
        #expect(Fixtures.calls(owner, .cancelTask).isEmpty)
        model.dismissCancel()
        #expect(model.confirmingCancel == nil)
        #expect(Fixtures.calls(owner, .cancelTask).isEmpty)
        await model.perform(.cancelTask, on: id)
        await model.confirmCancel()
        let sent = Fixtures.calls(owner, .cancelTask)
        #expect(sent.count == 1)
        #expect(sent.first?.path["id"] == Fixtures.taskID.contractString)
        #expect(sent.first?.key != nil)
        #expect(model.confirmingCancel == nil)
    }

    @Test("Change the task opens the task's page and sends nothing")
    func changeTask() async throws {
        let opened = Locked<[UUID]>([])
        let owner = owner([Fixtures.pastRound(seq: 7)])
        let model = makeModel(owner, opened: opened)
        await model.load()
        let id = try #require(model.rows.first?.id)
        owner.forgetCalls()
        await model.perform(.changeTask, on: id)
        #expect(opened.value == [Fixtures.taskID])
        #expect(owner.calls.isEmpty)
    }

    @Test("a button the row does not have sends nothing")
    func buttonNotOnRow() async throws {
        let owner = owner([Fixtures.signedOut(seq: 5)])
        let model = makeModel(owner)
        await model.load()
        let id = try #require(model.rows.first?.id)
        owner.forgetCalls()
        await model.perform(.cancelTask, on: id)
        await model.perform(.allowAnotherTry, on: UUID())
        #expect(owner.calls.isEmpty)
        #expect(model.confirmingCancel == nil)
    }
}

@MainActor
extension NeedsYouModelTests {
    nonisolated private static let questionID = UUID()
    nonisolated private static let actionID = UUID()
    nonisolated private static let secondActionID = UUID()
    nonisolated private static let projectID = UUID()
    nonisolated private static let criterionID = UUID()
    nonisolated private static let anotherCriterionID = UUID()
    nonisolated private static let reviewID = UUID()
    nonisolated private static let builderID = TaskScreenFixtures.builderID
    nonisolated private static let approverID = UUID()

    private func milestoneFive(
        _ kind: NeedsYouItem, blocking: Bool = false, started: Bool = false,
        checked: Bool = false, enabled: Bool = true, ownerApproved: Bool = false,
        approvalState: ActionState = .requested, description: String = "the release notes",
        locale: Locale = Locale(identifier: "en_US")
    ) -> (NeedsYouModel, FakeOwnerAPI, InboxItem) {
        let action = ["action_id": JSONValue.string(Self.actionID.contractString)]
        let choices: [InboxChoice]
        var facts: [String: JSONValue] = [:]
        switch kind {
        case .questionPassedOn:
            choices = [.answer]
            facts = ["question_id": .string(Self.questionID.contractString)]
        case .approval:
            choices = [.approve, .stop]
            facts = action
        case .stoppedAction:
            choices = [.waive, .returnForRework, .cancel, .overrideOnce]
            facts = action
            facts["any_action_started"] = .bool(started)
            facts["rule_check_id"] = checked ? .string(Fixtures.checkID.contractString) : .null
        case .unconfirmedAction:
            choices = [.offerAgain, .markDone, .waive, .cancel]
            facts = [
                "action_ids": .array([.string(Self.actionID.contractString), .string(Self.secondActionID.contractString)]),
                "approved_by_kind": .string(ownerApproved ? "owner" : "seat"),
                "approved_by_id": .string(Self.approverID.contractString),
                "builder_announced_start": .bool(started),
            ]
        case .accessRequest: choices = [.markAccessGranted, .cancel]
        case .taskBudgetReached: choices = [.raiseCap, .cancel]
        case .projectBudgetReached: choices = [.changeBudget, .resumeProject]
        default: preconditionFailure("Expected a milestone 5 item")
        }
        let project = kind == .projectBudgetReached
        let item = Fixtures.item(
            kind, seq: 50, task: project ? Self.projectID : Fixtures.taskID, choices: choices,
            facts: facts, about: project ? .project : .task)
        let owner = self.owner([item])
        let actionState: ActionState = switch kind {
        case .stoppedAction: .stopped
        case .unconfirmedAction: started ? .started : .approved
        default: approvalState
        }
        let page = TaskPage(
            task: TaskScreenFixtures.summary(.finishing, id: Fixtures.taskID, builder: Self.builderID),
            criteria: [
                TaskScreenFixtures.criterion("Keep the title", taskID: Fixtures.taskID, id: Self.criterionID),
                TaskScreenFixtures.criterion(
                    "Correct the totals", taskID: Fixtures.taskID, position: 2, id: Self.anotherCriterionID),
                TaskScreenFixtures.criterion(
                    "Review the work", taskID: Fixtures.taskID, position: 3, kind: .review, id: Self.reviewID),
            ],
            actions: [
                OutwardAction(
                    id: Self.actionID, taskID: Fixtures.taskID, kind: .publish,
                    description: description, state: actionState),
                OutwardAction(
                    id: Self.secondActionID, taskID: Fixtures.taskID, kind: .send,
                    description: "the invoice", state: .approved, approvedByKind: .owner, position: 2),
            ],
            questions: [
                Question(
                    id: Self.questionID, taskID: Fixtures.taskID, askingSeatID: Self.builderID,
                    text: "Which rounding rule?", assumption: "round half up", blocking: blocking, outcome: .passedOn)
            ],
            names: [LogName(kind: .seat, id: Self.builderID, name: "Builder One")],
            reviewerSeatExists: true, asOfSeq: 51, ruleChecks: checked ? [Fixtures.check()] : [],
            anyActionStarted: started)
        owner.script {
            $0.task = { _ in page }
            $0.seats = {
                SeatsList(seats: [
                    Seat(id: Self.builderID, name: "Builder One", provider: .codex, role: .builder, enabled: enabled),
                    Seat(id: Self.approverID, name: "Review Desk", provider: .claude, role: .orchestrator),
                ], asOfSeq: 51)
            }
            $0.listProjects = {
                ProjectsList(projects: [Project(id: Self.projectID, name: "Invoices", goal: "Correct totals", briefVersion: 0)])
            }
            $0.answerQuestion = { _, _, key in TaskScreenFixtures.plain(.answerQuestion, key: key) }
            $0.approveAction = { _, key in TaskScreenFixtures.plain(.approveAction, key: key) }
            $0.stopAction = { _, key in TaskScreenFixtures.plain(.stopAction, key: key) }
            $0.waiveAction = { _, key in TaskScreenFixtures.plain(.waiveAction, key: key) }
            $0.returnForRework = { _, _, key in TaskScreenFixtures.plain(.returnForRework, key: key) }
            $0.overrideCheck = { _, _, key in TaskScreenFixtures.plain(.overrideCheck, key: key) }
            $0.offerTaskAgain = { _, key in TaskScreenFixtures.plain(.offerTaskAgain, key: key) }
            $0.markActionDone = { _, key in TaskScreenFixtures.plain(.markActionDone, key: key) }
            $0.grantAccess = { _, key in TaskScreenFixtures.plain(.grantAccess, key: key) }
            $0.cancelTask = { _, key in TaskScreenFixtures.plain(.cancel, key: key) }
            $0.changeTaskCap = { _, _, key in TaskScreenFixtures.plain(.changeTaskCap, key: key) }
            $0.changeBudget = { _, _, key in TaskScreenFixtures.plain(.changeBudget, key: key) }
            $0.resumeProject = { _, key in TaskScreenFixtures.plain(.resumeProject, key: key) }
        }
        return (makeModel(owner, locale: locale), owner, item)
    }

    private func expectCall(
        _ owner: FakeOwnerAPI, _ operation: ContractOperation, id: UUID, body: JSONValue? = nil
    ) {
        let call = Fixtures.calls(owner, operation).last
        #expect(call?.path == ["id": id.contractString])
        #expect(call?.key != nil)
        #expect(call?.body == body)
    }

    @Test("a question shows both answers, and Keep that sends the worker's assumption", arguments: [false, true])
    func milestoneQuestion(blocking: Bool) async throws {
        let (model, owner, item) = milestoneFive(.questionPassedOn, blocking: blocking)
        await model.load()
        let row = try #require(model.rows.first)
        #expect(row.heading == "Builder One asked while working on Fix the totals on the invoice page")
        #expect(row.body.contains("Which rounding rule?"))
        let line = blocking ? "It is waiting for your answer." : "It is assuming round half up and has kept working."
        #expect(row.body.contains(line))
        #expect(row.buttons.map(\.label) == ["Keep that", "Answer differently"])
        await model.perform(.keepAssumption, on: item.id)
        expectCall(owner, .answerQuestion, id: Self.questionID, body: .object(["answer": .string("round half up")]))
        await model.perform(.answerDifferently, on: item.id)
        model.promptText = "round to even"
        await model.confirmPrompt()
        expectCall(owner, .answerQuestion, id: Self.questionID, body: .object(["answer": .string("round to even")]))
        #expect(Fixtures.calls(owner, .answerQuestion).count == 2)
    }

    @Test("approval names the action and routes both choices to that action")
    func milestoneApproval() async throws {
        let (model, owner, item) = milestoneFive(.approval)
        await model.load()
        let row = try #require(model.rows.first)
        #expect(row.heading == "Publish the release notes?")
        #expect(row.body == "Fix the totals on the invoice page passed its review. Publishing cannot be undone.")
        #expect(row.buttons.map(\.label) == ["Approve", "Do not publish"])
        await model.perform(.approve, on: item.id)
        await model.perform(.stop, on: item.id)
        expectCall(owner, .approveAction, id: Self.actionID)
        expectCall(owner, .stopAction, id: Self.actionID)
    }

    @Test("a deploy's displayed numbered Approve and Stop name the item, its revision and the digest shown (FR-176)")
    func deployApprovalBinding() async throws {
        let digest = String(repeating: "9", count: 64)
        let shown: JSONValue = .object(["image_digest": .string(digest)])
        var item = Fixtures.item(
            .approval, seq: 50, task: Fixtures.taskID, choices: [.approve, .stop],
            facts: ["action_id": .string(Self.actionID.contractString)], about: .task)
        item.revision = 4
        item.solutions = [
            InboxSolution(choice: .approve, text: "Approve deploying image \(digest).", shownValues: ["image_digest": .string(digest)]),
            InboxSolution(choice: .stop, text: "Stop deploying image \(digest).", shownValues: ["image_digest": .string(digest)]),
        ]
        let owner = self.owner([item])
        let model = makeModel(owner)
        await model.load()
        let row = try #require(model.rows.first)
        #expect(row.solutions.map(\.choice) == [.approve, .stop])
        // The row's plain buttons are not how a revisioned item is answered.
        await model.perform(.approve, on: row.id)
        #expect(owner.calls.allSatisfy { $0.operation != .approveAction })

        await model.pick(number: 1, on: row)
        let approve = try #require(owner.calls.last { $0.operation == .approveAction })
        #expect(approve.path == ["id": Self.actionID.contractString])
        #expect(approve.body == .object(["binding": .object([
            "item_id": .string(item.id.contractString), "revision": .number(4), "choice": .string("approve"),
            "shown_values": shown,
        ])]))
        await model.pick(number: 2, on: row)
        let stop = try #require(owner.calls.last { $0.operation == .stopAction })
        #expect(stop.body?["binding"]?["choice"] == .string("stop"))
        #expect(stop.body?["binding"]?["shown_values"] == shown)
    }

    @Test("an action sentence uses its verb once in the approval and unconfirmed item")
    func actionSentence() async {
        let (approval, _, _) = milestoneFive(.approval, description: "Publish the sample page.")
        await approval.load()
        #expect(approval.rows.first?.heading == "Publish the sample page?")

        let (unconfirmed, _, _) = milestoneFive(.unconfirmedAction, description: "Publish the sample page.")
        await unconfirmed.load()
        #expect(unconfirmed.rows.first?.body.contains("publish the sample page, approved") == true)
        #expect(unconfirmed.rows.first?.body.localizedCaseInsensitiveContains("publish publish") == false)
    }

    @Test("an unrefreshed approval item cannot approve an action the task now shows as stopped")
    func staleApprovalItem() async {
        let (model, owner, item) = milestoneFive(.approval, approvalState: .stopped)
        await model.load()
        #expect(model.rows.first?.buttons.isEmpty == true)
        await model.perform(.approve, on: item.id)
        #expect(Fixtures.calls(owner, .approveAction).isEmpty)
    }

    @Test("a stopped action never offers Approve and rework sends only the chosen build criteria")
    func milestoneStopped() async throws {
        let (model, owner, item) = milestoneFive(.stoppedAction, checked: true)
        await model.load()
        let row = try #require(model.rows.first)
        #expect(row.heading == "Publish was stopped")
        #expect(row.reason == Fixtures.reason)
        #expect(row.buttons.map(\.label) == ["Skip it", "Send the task back", "Cancel task", "Let it through once"])
        await model.perform(.approve, on: item.id)
        #expect(Fixtures.calls(owner, .approveAction).isEmpty)
        await model.perform(.returnForRework, on: item.id)
        model.selectedCriterionIDs = [Self.anotherCriterionID, Self.reviewID]
        await model.confirmPrompt()
        expectCall(owner, .returnForRework, id: Fixtures.taskID, body: .object([
            "criterion_ids": .array([.string(Self.anotherCriterionID.contractString)])
        ]))
        await model.perform(.letThroughOnce, on: item.id)
        model.letThroughReason = "I reviewed the changes."
        await model.confirmLetThrough()
        expectCall(owner, .overrideCheck, id: Fixtures.checkID, body: .object(["reason": .string("I reviewed the changes.")]))
        await model.perform(.waive(Self.actionID), on: item.id)
        expectCall(owner, .waiveAction, id: Self.actionID)
        await model.perform(.cancelTask, on: item.id)
        #expect(Fixtures.calls(owner, .cancelTask).isEmpty)
        await model.confirmCancel()
        expectCall(owner, .cancelTask, id: Fixtures.taskID)
    }

    @Test("a stopped action with a start and no failed check hides rework and the rule exception")
    func milestoneStoppedGuards() async throws {
        let (model, owner, item) = milestoneFive(.stoppedAction, started: true)
        await model.load()
        let row = try #require(model.rows.first)
        #expect(row.buttons.map(\.label) == ["Skip it", "Cancel task"])
        await model.perform(.returnForRework, on: item.id)
        model.selectedCriterionIDs = [Self.criterionID]
        await model.confirmPrompt()
        await model.perform(.letThroughOnce, on: item.id)
        model.letThroughReason = "I reviewed the changes."
        await model.confirmLetThrough()
        #expect(Fixtures.calls(owner, .returnForRework).isEmpty)
        #expect(Fixtures.calls(owner, .overrideCheck).isEmpty)
    }

    @Test("an unconfirmed item names the approver and start, and routes choices for each action", arguments: [false, true])
    func milestoneUnconfirmed(enabled: Bool) async throws {
        let (model, owner, item) = milestoneFive(
            .unconfirmedAction, started: enabled, enabled: enabled, ownerApproved: !enabled)
        await model.load()
        let row = try #require(model.rows.first)
        #expect(row.heading == "Did publishing happen?")
        #expect(row.body.contains("Builder One was to publish the release notes"))
        #expect(row.body.contains(enabled ? "approved by Review Desk" : "approved by you"))
        #expect(row.body.contains(enabled ? "after it said it had started" : "before it said it had started"))
        #expect(row.body.contains("the invoice"))
        #expect(row.buttons.contains { $0.label == "Ask Builder One again" } == enabled)
        await model.perform(.offerAgain, on: item.id)
        if enabled {
            expectCall(owner, .offerTaskAgain, id: Fixtures.taskID)
        } else {
            #expect(Fixtures.calls(owner, .offerTaskAgain).isEmpty)
        }
        await model.perform(.markDone(Self.secondActionID), on: item.id)
        await model.perform(.waive(Self.actionID), on: item.id)
        expectCall(owner, .markActionDone, id: Self.secondActionID)
        expectCall(owner, .waiveAction, id: Self.actionID)
        await model.perform(.cancelTask, on: item.id)
        await model.confirmCancel()
        expectCall(owner, .cancelTask, id: Fixtures.taskID)
    }

    @Test("granting access and cancelling use the task ID")
    func milestoneAccess() async throws {
        let (model, owner, item) = milestoneFive(.accessRequest)
        await model.load()
        let row = try #require(model.rows.first)
        #expect(row.heading == "Builder One needs access")
        #expect(row.buttons.map(\.label) == ["I have given access", "Cancel task"])
        await model.perform(.grantAccess, on: item.id)
        expectCall(owner, .grantAccess, id: Fixtures.taskID)
        await model.perform(.cancelTask, on: item.id)
        await model.confirmCancel()
        expectCall(owner, .cancelTask, id: Fixtures.taskID)
    }

    @Test("Needs you validates and sends amounts in the Mac’s number format",
          arguments: [NeedsYouItem.taskBudgetReached, .projectBudgetReached])
    func localizedBudget(kind: NeedsYouItem) async {
        let (model, owner, item) = milestoneFive(kind, locale: Locale(identifier: "de_DE"))
        let isCap = kind == .taskBudgetReached
        let operation: ContractOperation = isCap ? .changeTaskCap : .changeBudget
        await model.load()
        await model.perform(isCap ? .raiseCap : .changeBudget, on: item.id)
        for invalid in ["100000000,00", "100000000", "12.50", "12,505"] {
            model.promptText = invalid
            #expect(!model.canConfirmPrompt)
        }
        model.promptText = "12,50"
        #expect(model.canConfirmPrompt)
        await model.confirmPrompt()
        expectCall(owner, operation, id: isCap ? Fixtures.taskID : Self.projectID,
                   body: .object([isCap ? "budget_cap" : "budget": .number(12.5)]))
    }

    @Test("task and project budget items send dollar amounts, and a blank project budget clears the limit")
    func milestoneBudgets() async throws {
        let (taskModel, taskOwner, taskItem) = milestoneFive(.taskBudgetReached)
        await taskModel.load()
        let taskRow = try #require(taskModel.rows.first)
        #expect(taskRow.heading == "Fix the totals on the invoice page reached its spending limit")
        #expect(taskRow.body == "$0.00 reported")
        #expect(taskRow.buttons.map(\.label) == ["Raise the limit", "Cancel task"])
        await taskModel.perform(.raiseCap, on: taskItem.id)
        taskModel.promptText = "25.375"
        await taskModel.confirmPrompt()
        #expect(Fixtures.calls(taskOwner, .changeTaskCap).isEmpty)
        taskModel.promptText = "25.37"
        await taskModel.confirmPrompt()
        expectCall(taskOwner, .changeTaskCap, id: Fixtures.taskID, body: .object(["budget_cap": .number(25.37)]))
        await taskModel.perform(.cancelTask, on: taskItem.id)
        await taskModel.confirmCancel()
        expectCall(taskOwner, .cancelTask, id: Fixtures.taskID)

        let (projectModel, projectOwner, projectItem) = milestoneFive(.projectBudgetReached)
        await projectModel.load()
        let projectRow = try #require(projectModel.rows.first)
        #expect(projectRow.heading == "Invoices reached its budget")
        #expect(projectRow.body == "$0.00 reported")
        #expect(projectRow.buttons.map(\.label) == ["Change the budget", "Continue anyway"])
        await projectModel.perform(.changeBudget, on: projectItem.id)
        projectModel.promptText = ""
        await projectModel.confirmPrompt()
        expectCall(projectOwner, .changeBudget, id: Self.projectID, body: .object(["budget": .null]))
        await projectModel.perform(.resumeProject, on: projectItem.id)
        expectCall(projectOwner, .resumeProject, id: Self.projectID)
    }
}

extension NeedsYouModelTests {
    @Test("The items for agent-added tasks use their contract choices and report the workspace cap")
    func agentAddedTasks() {
        let incomplete = NeedsYouFixtures.item(.agentTaskIncomplete, seq: 1, choices: [.completeContract, .draftContract, .cancel])
        let atLimit = NeedsYouFixtures.item(.agentTasksAtLimit, seq: 2, task: nil, about: .workspace)
        let names = NeedsYouNames()
        #expect(NeedsYouWords.heading(for: incomplete, names: names) == "A task an agent added needs its contract")
        #expect(NeedsYouWords.buttons(for: incomplete, names: names).map(\.label) ==
                ["Complete the contract", "Ask a planner to draft it", "Cancel task"])
        #expect(NeedsYouWords.heading(for: atLimit, names: names) == "Agents have added 50 open tasks")
        #expect(NeedsYouWords.buttons(for: atLimit, names: names).isEmpty)
    }

    @Test("Completing opens the editor, asking for a draft and cancelling use the correct task")
    func actsOnAgentTask() async throws {
        let item = NeedsYouFixtures.item(.agentTaskIncomplete, seq: 6, choices: [.completeContract, .draftContract, .cancel])
        let owner = owner([item])
        owner.script {
            $0.draftContract = { _, key in .pending(key: key.value, command: .draftContract) }
            $0.cancelTask = { _, key in AgentFixtures.plain(.cancel, key: key) }
        }
        let opened = Locked<[UUID]>([])
        let model = makeModel(owner, opened: opened)
        await model.load()
        await model.perform(.completeContract, on: item.id)
        #expect(opened.value == [item.aboutID])
        await model.perform(.draftContract, on: item.id)
        let draft = try #require(AgentFixtures.calls(owner, .draftContract).first)
        #expect(draft.path["id"] == item.aboutID.contractString)
        #expect(model.failure(for: item.id) == nil)
        await model.perform(.cancelTask, on: item.id)
        #expect(model.confirmingCancel == item.id)
        await model.confirmCancel()
        let cancel = try #require(AgentFixtures.calls(owner, .cancelTask).first)
        #expect(cancel.path["id"] == item.aboutID.contractString)
    }

}
