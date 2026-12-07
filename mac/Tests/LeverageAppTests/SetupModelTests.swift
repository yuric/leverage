import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

private typealias Fixtures = AgentFixtures

/// Made-up workspaces for the setup tests.
enum SetupFixtures {
    static func task(_ title: String, _ state: TaskState) -> BoardTask {
        BoardTask(task: TaskSummary(
            id: UUID(), title: title, details: nil, state: state, round: 0, workReference: nil,
            priority: .normal))
    }

    static func board(_ tasks: [BoardTask] = [], asOfSeq: Int = 9) -> Board {
        Board(tasks: tasks, asOfSeq: asOfSeq, reviewerSeatExists: true)
    }

    /// A workspace with nothing in it, whose log holds only what sign-up
    /// writes (api/test/engine/entries/create_owner_test.rb).
    static func emptyOwner(history: [EventRecord]? = nil) -> FakeOwnerAPI {
        let owner = Fixtures.owner(
            seats: SeatsList(seats: [], asOfSeq: 3), credentials: CredentialsList(credentials: [], asOfSeq: 3),
            board: board(asOfSeq: 3))
        answerHistory(owner, history ?? newWorkspaceLog)
        return owner
    }

    /// The owner's events read answers `history` from the start of the log,
    /// in pages of at most `limit`.
    static func answerHistory(_ owner: FakeOwnerAPI, _ history: [EventRecord]) {
        owner.script {
            $0.events = { after, limit, _ in
                let page = Array(history.filter { $0.seq > after }.prefix(limit ?? 100))
                return EventsPage(events: page, nextAfterSeq: page.last?.seq ?? after)
            }
        }
    }

    static func logEvent(_ seq: Int, _ type: EventType, payload: [String: JSONValue] = [:]) -> EventRecord {
        EventRecord(id: UUID(), workspaceID: UUID(), seq: seq, at: Date(), type: type, actorKind: .owner, payload: payload)
    }

    /// A brand-new workspace's log: a rule.created for each shipped rule,
    /// the Imaginarium project and the three default views.
    static let newWorkspaceLog: [EventRecord] =
        (1...11).map { logEvent($0, .ruleCreated) } + [logEvent(12, .projectCreated)]
        + (13...15).map { logEvent($0, .viewSaved) }

    static let twoLogins = Fixtures.credentials()
    static let oneLogin = CredentialsList(
        credentials: [Fixtures.credential(Fixtures.loginID, name: "Personal", provider: .claude, position: 1)], asOfSeq: 11)
    static let twoAgents = SeatsList(
        seats: [
            Fixtures.seat(Fixtures.builderID, name: "Claude, Personal", role: .general, credential: Fixtures.loginID),
            Fixtures.seat(
                Fixtures.reviewerID, name: "Codex, Team", role: .general, provider: .codex, credential: Fixtures.secondLoginID),
        ], asOfSeq: 12)
}

@MainActor
@Suite("SetupModel")
struct SetupModelTests {
    private typealias Facts = SetupModel.Facts

    private func facts(
        credentials: CredentialsList = CredentialsList(credentials: [], asOfSeq: 1),
        seats: SeatsList = SeatsList(seats: [], asOfSeq: 1), tasks: [BoardTask] = []
    ) -> Facts {
        Facts(credentials: credentials.credentials.map(\.credential), seats: seats.seats, tasks: tasks.map(\.task))
    }

    private func makeModel(
        _ owner: FakeOwnerAPI, choice: SetupChoice = .notChosen, reads: Locked<[Int]> = Locked([])
    ) -> (SetupModel, FakeSetupProgressStore) {
        let store = FakeSetupProgressStore(stored: choice)
        return (SetupModel(api: owner, store: store, noteRead: { seq in reads.update { $0.append(seq) } }), store)
    }

    // MARK: the facts

    @Test("a workspace with nothing in it has no step done and starts at logins")
    func emptyFacts() {
        let empty = facts()
        #expect(empty.isEmpty)
        #expect(empty.doneCount == 0)
        #expect(empty.current == .logins)
        #expect(!empty.allDone)
    }

    @Test("logins are done with two providers, not with two logins of one")
    func loginsNeedTwoProviders() {
        let sameProvider = CredentialsList(
            credentials: [
                Fixtures.credential(Fixtures.loginID, name: "Personal", provider: .claude, position: 1),
                Fixtures.credential(Fixtures.secondLoginID, name: "Work", provider: .claude, position: 2),
            ], asOfSeq: 1)
        #expect(!facts(credentials: sameProvider).isDone(.logins))
        #expect(facts(credentials: sameProvider).loginProviders == [.claude])
        #expect(!facts(credentials: SetupFixtures.oneLogin).isDone(.logins))
        #expect(facts(credentials: SetupFixtures.twoLogins).isDone(.logins))
        #expect(facts(credentials: SetupFixtures.twoLogins).credentials.map(\.label) == ["Claude, Personal", "Codex, Team"])
    }

    @Test("an API token is not a login an agent can run on")
    func tokensDoNotCount() {
        let token = CredentialWithReading(credential: Credential(
            id: UUID(), kind: .apiToken, provider: .openrouter, name: "Spare", position: 2))
        let list = CredentialsList(credentials: SetupFixtures.oneLogin.credentials + [token], asOfSeq: 1)
        #expect(facts(credentials: list).credentials.count == 1)
        #expect(!facts(credentials: list).isDone(.logins))
        #expect(!facts(credentials: list).isEmpty)
    }

    @Test("one login and a working token of another provider leave Add two logins open (OB-1, V95)")
    func loginAndWorkingTokenIsNotTwoLogins() {
        let list = CredentialsList(
            credentials: SetupFixtures.oneLogin.credentials + [SetupPoints.openrouterToken], asOfSeq: 1)
        let read = facts(credentials: list)
        #expect(read.credentials.count == 2)
        #expect(read.logins.count == 1)
        #expect(read.loginProviders == [.claude])
        #expect(!read.isDone(.logins))
        #expect(read.current == .logins)
        #expect(read.doneCount == 0)
    }

    @Test("a Claude login and a Claude API token are one provider, so two agents on them do not complete Agents (V98)")
    func agentsCountByVendor() {
        let seats = SeatsList(seats: [SetupPoints.claudeAgent, SetupPoints.claudeTokenAgent], asOfSeq: 1)
        let read = facts(seats: seats)
        #expect(read.agents.count == 2)
        #expect(read.agentProviders == [.claude])
        #expect(!read.isDone(.agents))
        // OpenRouter counts as its own provider.
        let other = Fixtures.seat(UUID(), name: "Router", provider: .openrouter)
        #expect(facts(seats: SeatsList(seats: [SetupPoints.claudeAgent, other], asOfSeq: 1)).isDone(.agents))
    }

    @Test("agents are done with agents of two providers, and a removed agent does not count")
    func agentsNeedTwoProviders() {
        #expect(facts(seats: SetupFixtures.twoAgents).isDone(.agents))
        var seats = [SetupFixtures.twoAgents.seats[0]]
        seats.append(Fixtures.seat(UUID(), name: "Gone", provider: .codex, removed: Date()))
        let one = facts(seats: SeatsList(seats: seats, asOfSeq: 1))
        #expect(!one.isDone(.agents))
        #expect(one.agents.map(\.name) == ["Claude, Personal"])
    }

    @Test("the next login without an agent is the first in the handoff order that no agent runs on")
    func nextCredentialWithoutAgent() {
        let none = facts(credentials: SetupFixtures.twoLogins)
        #expect(none.nextCredentialWithoutAgent?.label == "Claude, Personal")
        let one = facts(
            credentials: SetupFixtures.twoLogins, seats: SeatsList(seats: [SetupFixtures.twoAgents.seats[0]], asOfSeq: 1))
        #expect(one.nextCredentialWithoutAgent?.label == "Codex, Team")
        #expect(facts(credentials: SetupFixtures.twoLogins, seats: SetupFixtures.twoAgents).nextCredentialWithoutAgent == nil)
    }

    @Test("a task counts as sent once it has left Ideas and Backlog, and as done once it is Done")
    func taskSteps() {
        for state in [TaskState.ideas, .backlog, .cancelled] {
            let waiting = facts(tasks: [SetupFixtures.task("An idea", state)])
            #expect(!waiting.isDone(.firstTask), "\(state)")
            #expect(!waiting.isEmpty)
        }
        for state in [TaskState.ready, .working, .inReview, .finishing] {
            let sent = facts(tasks: [SetupFixtures.task("Pocket to-do", state)])
            #expect(sent.isDone(.firstTask), "\(state)")
            #expect(!sent.isDone(.done))
        }
        let done = facts(tasks: [SetupFixtures.task("Pocket to-do", .done)])
        #expect(done.isDone(.firstTask))
        #expect(done.doneTask?.title == "Pocket to-do")
    }

    @Test("the sent task is the first the board lists that has left Ideas and Backlog")
    func sentTask() {
        #expect(facts(tasks: [SetupFixtures.task("An idea", .ideas)]).sentTask == nil)
        let tasks = [
            SetupFixtures.task("An idea", .backlog), SetupFixtures.task("Pocket to-do", .working),
            SetupFixtures.task("Later", .ready),
        ]
        #expect(facts(tasks: tasks).sentTask?.title == "Pocket to-do")
        #expect(facts(tasks: tasks).sentTask?.id == tasks[1].task.id)
    }

    @Test("the current step is the first that is not done, whatever was done after it")
    func currentStep() {
        let taskOnly = facts(tasks: [SetupFixtures.task("Pocket to-do", .ready)])
        #expect(taskOnly.current == .logins)
        #expect(taskOnly.doneCount == 1)
        let all = facts(
            credentials: SetupFixtures.twoLogins, seats: SetupFixtures.twoAgents,
            tasks: [SetupFixtures.task("Pocket to-do", .done)])
        #expect(all.allDone)
        #expect(all.current == nil)
    }

    @Test("a free agent name is the login's own, or the first copy no agent has and none is planned")
    func freeAgentName() {
        let login = SetupModel.WorkCredential(id: Fixtures.loginID, provider: .claude, label: "Claude, Personal")
        #expect(facts().freeAgentName(for: login) == "Claude, Personal")
        let taken = facts(seats: SeatsList(
            seats: [
                Fixtures.seat(UUID(), name: "Claude, Personal"), Fixtures.seat(UUID(), name: "Claude, Personal 3"),
            ], asOfSeq: 1))
        #expect(taken.freeAgentName(for: login) == "Claude, Personal 2")
        #expect(taken.freeAgentName(for: login, besides: ["Claude, Personal 2"]) == "Claude, Personal 4")
    }

    // MARK: what the first read decides

    @Test("the first read decides by the kept choice and what is true", arguments: [
        // choice, logins, agents, task state, presentation, kept
        (SetupChoice.notChosen, 0, 0, TaskState?.none, SetupModel.Presentation.assistant, SetupChoice?.some(.started)),
        // OB-6: a workspace that already holds something keeps that the
        // assistant is behind it, so it never gets the assistant later.
        (.notChosen, 1, 0, nil, .checklist, .skipped),
        (.notChosen, 2, 2, .working, .checklist, .skipped),
        (.notChosen, 2, 2, .done, .none, .finished),
        (.started, 0, 0, nil, .assistant, nil),
        (.started, 1, 0, nil, .assistant, nil),
        (.started, 2, 2, nil, .assistant, nil),
        (.started, 2, 2, .ready, .none, .finished),
        (.skipped, 0, 0, nil, .checklist, nil),
        (.skipped, 2, 2, .working, .checklist, nil),
        (.skipped, 2, 2, .done, .none, .finished),
        (.finished, 0, 0, nil, .none, nil),
        (.finished, 1, 1, .ready, .none, nil),
    ])
    func entry(
        choice: SetupChoice, logins: Int, agents: Int, task: TaskState?, presentation: SetupModel.Presentation,
        kept: SetupChoice?
    ) {
        let credentials = CredentialsList(credentials: Array(SetupFixtures.twoLogins.credentials.prefix(logins)), asOfSeq: 1)
        let seats = SeatsList(seats: Array(SetupFixtures.twoAgents.seats.prefix(agents)), asOfSeq: 1)
        let answer = SetupModel.entry(
            choice: choice,
            facts: facts(credentials: credentials, seats: seats, tasks: task.map { [SetupFixtures.task("Pocket to-do", $0)] } ?? []))
        #expect(answer.presentation == presentation)
        #expect(answer.keep == kept)
    }

    // MARK: reading

    @Test("nothing is decided before the first read")
    func startsUndecided() {
        let (model, store) = makeModel(SetupFixtures.emptyOwner())
        #expect(model.presentation == .undecided)
        #expect(store.saves.value.isEmpty)
    }

    @Test("a new installation opens the assistant and keeps that it was opened")
    func newInstallation() async {
        let reads = Locked<[Int]>([])
        let (model, store) = makeModel(SetupFixtures.emptyOwner(), reads: reads)
        await model.load()
        #expect(model.presentation == .assistant)
        #expect(store.saves.value == [.started])
        #expect(reads.value == [3])
    }

    @Test("the position noted is the lowest of the three reads")
    func notesLowestPosition() async {
        let reads = Locked<[Int]>([])
        let (model, _) = makeModel(Fixtures.owner(), choice: .skipped, reads: reads)
        await model.load()
        #expect(reads.value == [9])
    }

    @Test("a step turning true never moves the owner out of the assistant")
    func stepsDoNotMoveTheOwner() async {
        let owner = SetupFixtures.emptyOwner()
        let (model, store) = makeModel(owner)
        await model.load()
        owner.script {
            $0.credentials = { SetupFixtures.twoLogins }
            $0.seats = { SetupFixtures.twoAgents }
            $0.board = { SetupFixtures.board([SetupFixtures.task("Pocket to-do", .done)]) }
        }
        await model.load()
        #expect(model.facts.allDone)
        #expect(model.presentation == .assistant)
        #expect(store.saves.value == [.started])
    }

    @Test("when the first read fails the app shows as it is, and a later read brings the checklist, not the assistant")
    func failedFirstRead() async {
        let owner = FakeOwnerAPI()
        let (model, store) = makeModel(owner)
        await model.load()
        #expect(model.presentation == .none)
        #expect(store.saves.value.isEmpty)

        owner.script {
            $0.credentials = { CredentialsList(credentials: [], asOfSeq: 3) }
            $0.seats = { SeatsList(seats: [], asOfSeq: 3) }
            $0.board = { SetupFixtures.board(asOfSeq: 3) }
        }
        SetupFixtures.answerHistory(owner, SetupFixtures.newWorkspaceLog)
        await model.load()
        #expect(model.presentation == .checklist)
        #expect(store.saves.value == [.skipped])
    }

    @Test("a read that fails later changes nothing")
    func laterFailureKeepsWhatWasRead() async {
        let owner = Fixtures.owner()
        let (model, _) = makeModel(owner, choice: .skipped)
        await model.load()
        let before = model.facts
        owner.script { $0.seats = { throw URLError(.timedOut) } }
        await model.load()
        #expect(model.presentation == .checklist)
        #expect(model.facts == before)
    }

    @Test("a batch of events reads the workspace again")
    func eventsReadAgain() async {
        let owner = SetupFixtures.emptyOwner()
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
        let store = FakeSetupProgressStore(stored: .skipped)
        let model = SetupModel(api: owner, store: store, noteRead: { feed.noteRead(asOfSeq: $0) })
        model.attach(to: feed)
        await model.load()
        #expect(model.facts.credentials.isEmpty)

        owner.script { $0.credentials = { SetupFixtures.oneLogin } }
        batches.update { $0.append(EventsPage(events: [ShellFixtures.event(seq: 12)], nextAfterSeq: 12)) }
        #expect(await ShellFixtures.eventually { model.facts.credentials.count == 1 })
        model.detach()
        feed.stop()
    }

    @Test("once setup is over, events read nothing; before that, and after a failed first read, they do")
    func readsOnlyWhileSetupNeedsIt() async {
        let (fresh, _) = makeModel(SetupFixtures.emptyOwner())
        #expect(fresh.needsReading)
        await fresh.load()
        #expect(fresh.needsReading)
        fresh.skipAssistant()
        #expect(fresh.needsReading)
        fresh.finishChecklist()
        #expect(!fresh.needsReading)

        let (failed, _) = makeModel(FakeOwnerAPI())
        await failed.load()
        #expect(failed.presentation == .none)
        #expect(failed.needsReading)

        let (over, _) = makeModel(Fixtures.owner(), choice: .finished)
        await over.load()
        #expect(!over.needsReading)
    }

    @Test("an existing workspace that later holds nothing still never gets the assistant (OB-6)")
    func existingWorkspaceNeverGetsTheAssistant() async {
        let store = FakeSetupProgressStore(stored: .notChosen)
        let owner = Fixtures.owner(
            seats: SeatsList(seats: [SetupFixtures.twoAgents.seats[0]], asOfSeq: 3),
            credentials: CredentialsList(credentials: [], asOfSeq: 3), board: SetupFixtures.board(asOfSeq: 3))
        let first = SetupModel(api: owner, store: store)
        await first.load()
        #expect(first.presentation == .checklist)
        #expect(store.stored.value == .skipped)

        // The only agent is removed: the workspace now looks new.
        owner.script { $0.seats = { SeatsList(seats: [], asOfSeq: 4) } }
        let relaunched = SetupModel(api: owner, store: store)
        await relaunched.load()
        #expect(relaunched.presentation == .checklist)
    }

    @Test("a launch after setup is over reads no logins, agents or tasks for setup (OB-9)")
    func finishedSetupReadsNothing() async {
        let owner = Fixtures.owner()
        let reads = Locked<[Int]>([])
        let (model, store) = makeModel(owner, choice: .finished, reads: reads)
        await model.load()
        #expect(model.presentation == .none)
        #expect(!model.needsReading)
        #expect(store.saves.value.isEmpty)
        #expect(reads.value.isEmpty)
        let setupReads = owner.calls.filter { [.listCredentials, .listSeats, .getBoard].contains($0.operation) }
        #expect(setupReads.isEmpty)
    }

    @Test("after setup is over the events tail still starts, from the side pane's read (OB-9)")
    func finishedSetupStillStartsTheFeed() async {
        let rig = ShellRig()
        rig.runtime.fakeSetupProgress.stored.value = .finished
        let tails = Locked<[Int]>([])
        rig.owner.script {
            $0.seats = { SeatsList(seats: [], asOfSeq: 7) }
            $0.listProjects = { ProjectsList(projects: []) }
            $0.events = { after, _, _ in
                tails.update { $0.append(after) }
                try await Task.sleep(for: .milliseconds(10))
                return EventsPage(events: [], nextAfterSeq: after)
            }
        }
        let feed = EventFeed(owner: rig.owner)
        let context = ScreenContext(
            owner: rig.owner, feed: feed, health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper),
            runtime: rig.runtime)
        // What the signed-in window runs once setup is over: setup, and the side pane.
        let setup = Task { await context.watchSetup() }
        let pane = Task { await context.watchProjects() }
        defer {
            setup.cancel()
            pane.cancel()
            feed.stop()
        }
        #expect(await ShellFixtures.eventually { tails.value.first == 7 })
        #expect(context.setup.presentation == .none)
        let setupReads = rig.owner.calls.filter { [.listCredentials, .getBoard].contains($0.operation) }
        #expect(setupReads.isEmpty)
    }

    @Test("a workspace whose only credential is a working API token is new: it opens the assistant (OB-3, OB-6)")
    func workingTokenAloneIsANewInstallation() {
        // A token with a model carries out work, so the Agents screen offers
        // it (OB-15); whether it counts toward Add two logins is question 44.
        // It is not a login, an agent or a task, so the workspace is new.
        let token = CredentialWithReading(credential: Credential(
            id: UUID(), kind: .apiToken, provider: .openrouter, name: "Spare", position: 1,
            model: "made-up/model", runSpendCeiling: "5"))
        let tokenOnly = facts(credentials: CredentialsList(credentials: [token], asOfSeq: 1))
        #expect(tokenOnly.credentials.count == 1)
        #expect(tokenOnly.isEmpty)
        let answer = SetupModel.entry(choice: .notChosen, facts: tokenOnly)
        #expect(answer.presentation == .assistant)
        #expect(answer.keep == .started)
    }

    @Test("once setup is over, a later load on the same model reads nothing (OB-9)")
    func laterLoadsAfterSetupReadNothing() async {
        let started = Fixtures.owner()
        let (over, _) = makeModel(started, choice: .finished)
        await over.load()
        await over.load()
        #expect(over.presentation == .none)
        #expect(started.calls.filter { $0.operation == .listCredentials }.isEmpty)

        let owner = Fixtures.owner()
        let (model, _) = makeModel(owner, choice: .skipped)
        await model.load()
        model.finishChecklist()
        let before = owner.calls.count
        await model.load()
        #expect(owner.calls.count == before)
    }

    @Test("closing and reopening the window after setup is over reads nothing for setup (OB-9)")
    func reopenedWindowReadsNothing() async {
        let rig = ShellRig()
        rig.runtime.fakeSetupProgress.stored.value = .skipped
        rig.owner.script {
            $0.seats = { SetupFixtures.twoAgents }
            $0.credentials = { SetupFixtures.twoLogins }
            $0.board = { SetupFixtures.board() }
            $0.events = { after, _, _ in
                try await Task.sleep(for: .milliseconds(10))
                return EventsPage(events: [], nextAfterSeq: after)
            }
        }
        let feed = EventFeed(owner: rig.owner)
        let context = ScreenContext(
            owner: rig.owner, feed: feed, health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper),
            runtime: rig.runtime)
        defer { feed.stop() }
        let first = Task { await context.watchSetup() }
        #expect(await ShellFixtures.eventually { context.setup.presentation == .checklist })
        context.setup.finishChecklist()
        first.cancel()
        await first.value
        let reads = rig.owner.calls.filter { $0.operation == .listCredentials }.count

        // The same live model, as when the main window is opened again from the Dock.
        let reopened = Task { await context.watchSetup() }
        try? await Task.sleep(for: .milliseconds(100))
        reopened.cancel()
        await reopened.value
        #expect(context.setup.presentation == .none)
        #expect(rig.owner.calls.filter { $0.operation == .listCredentials }.count == reads)
    }

    @Test("an upgraded workspace whose agent was removed under an earlier build gets the checklist (OB-6)")
    func emptiedWorkspaceFromAnEarlierBuild() async {
        // What an earlier build left: no kept choice, nothing in the three
        // reads, and the agent's connection and removal in the log.
        let history = SetupFixtures.newWorkspaceLog + [
            SetupFixtures.logEvent(16, .seatConnected), SetupFixtures.logEvent(17, .seatRemoved),
        ]
        let (model, store) = makeModel(SetupFixtures.emptyOwner(history: history))
        await model.load()
        #expect(model.presentation == .checklist)
        #expect(store.saves.value == [.skipped])
    }

    @Test("what the log shows of a login, an agent or a task decides whether an empty workspace held one", arguments: [
        (EventType.seatConnected, [String: JSONValue](), true),
        (.taskCreated, [:], true),
        (.credentialAdded, ["model": .null, "run_spend_ceiling": .null], true),
        (.credentialAdded, [:], true),
        // A token carries its per-run spend ceiling; a token is not a login.
        (.credentialAdded, ["model": .string("made-up/model"), "run_spend_ceiling": .number(2)], false),
        (.ruleChanged, [:], false),
    ])
    func historyThatCounts(type: EventType, payload: [String: JSONValue], held: Bool) async {
        let history = SetupFixtures.newWorkspaceLog + [SetupFixtures.logEvent(16, type, payload: payload)]
        let (model, store) = makeModel(SetupFixtures.emptyOwner(history: history))
        await model.load()
        #expect(model.presentation == (held ? .checklist : .assistant))
        #expect(store.saves.value == [held ? .skipped : .started])
    }

    @Test("the log is read page by page, no further than the reads' position")
    func historyIsBounded() async {
        let owner = SetupFixtures.emptyOwner(
            history: SetupFixtures.newWorkspaceLog + [SetupFixtures.logEvent(16, .seatConnected)])
        owner.script { $0.seats = { SeatsList(seats: [], asOfSeq: 20) } }
        let limits = Locked<[Int]>([])
        let history = SetupFixtures.newWorkspaceLog + [SetupFixtures.logEvent(16, .seatConnected)]
        owner.script {
            $0.events = { after, _, _ in
                limits.update { $0.append(after) }
                let page = Array(history.filter { $0.seq > after }.prefix(10))
                return EventsPage(events: page, nextAfterSeq: page.last?.seq ?? after)
            }
        }
        let (model, store) = makeModel(owner)
        await model.load()
        // Positions: seats 20, credentials and board 3; the log is read past
        // the first page until the agent's connection.
        #expect(limits.value == [0, 10])
        #expect(store.saves.value == [.skipped])

        let fresh = SetupFixtures.emptyOwner()
        let (newModel, _) = makeModel(fresh)
        await newModel.load()
        #expect(fresh.calls.filter { $0.operation == .listEvents }.count == 1)
    }

    @Test("when the log cannot be read, nothing is kept and a later read decides")
    func historyReadFails() async {
        let owner = SetupFixtures.emptyOwner()
        owner.script { $0.events = { _, _, _ in throw URLError(.timedOut) } }
        let (model, store) = makeModel(owner)
        await model.load()
        #expect(model.presentation == .none)
        #expect(store.saves.value.isEmpty)
        #expect(model.needsReading)
    }

    @Test("a refresh in flight when the checklist is hidden sends no further read (OB-9)")
    func refreshInFlightStops() async {
        let owner = Fixtures.owner()
        let (model, _) = makeModel(owner, choice: .skipped)
        await model.load()
        let held = Locked(true)
        owner.script {
            $0.credentials = {
                while held.value { try await Task.sleep(for: .milliseconds(2)) }
                return Fixtures.credentials()
            }
        }
        let before = owner.calls.count
        let refresh = Task { await model.load() }
        #expect(await ShellFixtures.eventually { owner.calls.count == before + 1 })
        model.finishChecklist()
        held.value = false
        await refresh.value
        #expect(owner.calls.dropFirst(before).map(\.operation) == [.listCredentials])
    }

    @Test("only the first read seeds the events tail")
    func seedsOnce() async {
        let reads = Locked<[Int]>([])
        let (model, _) = makeModel(Fixtures.owner(), choice: .skipped, reads: reads)
        await model.load()
        await model.load()
        #expect(reads.value == [9])
    }

    // MARK: the owner's choices

    @Test("Set up later closes the assistant, brings the checklist with its spotlight on, and is kept")
    func skip() async {
        let (model, store) = makeModel(SetupFixtures.emptyOwner())
        await model.load()
        model.spotlightOn = false
        model.skipAssistant()
        #expect(model.presentation == .checklist)
        #expect(model.spotlightOn)
        #expect(store.stored.value == .skipped)
    }

    @Test("sending the first task ends setup, names the task once, and is kept")
    func finishAssistant() async {
        let (model, store) = makeModel(SetupFixtures.emptyOwner())
        await model.load()
        model.finishAssistant(sentTask: "Pocket to-do")
        #expect(model.presentation == .none)
        #expect(model.sentTaskTitle == "Pocket to-do")
        #expect(store.stored.value == .finished)
        model.dismissSentTaskLine()
        #expect(model.sentTaskTitle == nil)
    }

    @Test("Finish setup and Hide this end the checklist and are kept")
    func finishChecklist() async {
        let (model, store) = makeModel(Fixtures.owner(), choice: .skipped)
        await model.load()
        model.finishChecklist()
        #expect(model.presentation == .none)
        #expect(store.stored.value == .finished)
    }

    @Test("a choice does nothing from the wrong screen")
    func choicesAreGuarded() async {
        let (model, store) = makeModel(Fixtures.owner(), choice: .skipped)
        await model.load()
        model.skipAssistant()
        model.finishAssistant(sentTask: "x")
        #expect(model.presentation == .checklist)
        #expect(model.sentTaskTitle == nil)
        #expect(store.saves.value.isEmpty)
    }

    @Test("a choice that cannot be kept still holds until the app quits")
    func unkeptChoiceHolds() async {
        let (model, store) = makeModel(SetupFixtures.emptyOwner())
        store.failure.value = URLError(.cannotWriteToFile)
        await model.load()
        #expect(model.presentation == .assistant)
        model.skipAssistant()
        #expect(model.presentation == .checklist)
        #expect(store.stored.value == .notChosen)
    }
}
