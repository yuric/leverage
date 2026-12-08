import Foundation
import LeverageKit
import Observation

/// A piece of evidence on a criterion: a link or a note, shown as plain text
/// and never opened (L533).
struct EvidenceRow: Identifiable, Equatable, Sendable {
    let id: UUID
    let kindText: String
    let value: String
}

/// One criterion of the task with where it stands and its evidence.
struct CriterionRow: Identifiable, Equatable, Sendable {
    let id: UUID
    let text: String
    let stateText: String
    let isDone: Bool
    let evidence: [EvidenceRow]
}

struct TaskThreadEntry: Identifiable {
    enum ID: Hashable {
        case comment(UUID)
        case question(UUID)
        case answer(UUID)
    }

    let id: ID
    let at: Date
    let author: String?
    let text: String
    var questionText: String? = nil
}

/// One task's page (L799, MA-9, MA-29, HM-43 to HM-49): the contract, the
/// criteria with their evidence, where the work is, comments, activity, and what the owner
/// can do: Send to agents for a task left in Backlog (MA-16), Move to Backlog
/// for an idea, Change the task, Pause this task and Continue this task, Allow
/// one more try and Cancel task for a task paused at the limit, and Cancel task
/// for any task not finished.
///
/// A command's key is kept until it works, so Retry sends the same command and
/// a repeat writes nothing twice (IN-9). The form of a Backlog task is not
/// overwritten by a later read while the owner has typed into it.
@MainActor
@Observable
final class TaskPageModel {
    enum State: Equatable, Sendable {
        case loading
        case loaded
        case notFound
        case failed(ShellCopy)
        /// The sign-in ended. The shell returns the app to Sign in.
        case signedOut
    }

    enum History: Hashable {
        case comments
        case activity
    }

    enum HistoryAction: Equatable {
        case comment
        case mention(UUID)
        case answer(UUID)
    }

    let taskID: UUID
    private(set) var state: State = .loading
    private(set) var page: TaskPage?
    var selectedHistory: History = .comments
    var commentDraft = MentionDraft()
    var commentAskingAnotherThan: UUID?
    var commentText: String {
        get { commentDraft.text }
        set { commentDraft.text = newValue }
    }
    var showsDelegatePicker = false
    var showsLabelPicker = false
    @ObservationIgnored private var labelRetry: (ids: [UUID], key: IdempotencyKey)?
    var delegation: TaskDelegation? { page?.delegation }
    var delegateChoices: [NamedSeat] { delegation?.choices ?? [] }
    var canClearDelegate: Bool { delegation?.canClear == true }
    @ObservationIgnored private var delegateRetry: (seat: UUID?, key: IdempotencyKey)?
    @ObservationIgnored private var mentionKeys: [UUID: [Bool: IdempotencyKey]] = [:]
    var answerTexts: [UUID: String] = [:]
    /// The form of a Backlog task.
    var draft = ContractDraft() {
        didSet {
            guard !prefilling, draft != oldValue else { return }
            draftTouched = true
            sendKey = nil
            sendRequest = nil
        }
    }
    var tagCommand: TaskPageCommand?
    @ObservationIgnored private var tagRetry: (action: OwnerTagAction, key: IdempotencyKey)?

    var canManageTags: Bool {
        guard let page else { return false }
        return !isContentDeleted && ![.done, .cancelled].contains(page.task.state)
    }
    var allowsBlockedTag: Bool { page.map { TagDraft.allowsBlocked($0.task.state) } ?? false }
    var allowsWaitTag: Bool { page.map(TagDraft.allowsWait) ?? false }

    /// The kinds a tag can be changed to now. An open Wait tag can always be
    /// changed away from Wait, whether or not new Wait tags are offered.
    func changeTargets(for tag: TaskTag) -> [TagKind] {
        TagDraft.kindChoices(
            current: tag.kind, namesTask: tag.targetTaskID != nil, allowsBlocked: allowsBlockedTag, allowsWait: allowsWaitTag
        ).filter { $0 != tag.kind }
    }

    func updateTag(_ action: OwnerTagAction) async {
        guard canManageTags, !isBusy else { return }
        let key = tagRetry.flatMap { $0.action == action ? $0.key : nil } ?? IdempotencyKey()
        tagRetry = (action, key)
        let saved = await run { _ = try await self.api.updateTag(taskID: self.taskID, action, key: key).completedResult() }
        if saved || !keyIsKept { tagRetry = nil }
        if saved { tagCommand = nil }
        if saved || !keyIsKept { await load() }
    }

    private(set) var isBusy = false
    /// Why the last button did not work.
    private(set) var actionFailure: ShellCopy?
    private var historyFailure: (action: HistoryAction, copy: ShellCopy)?
    /// The error of the last command that failed, which says whether its key is kept.
    @ObservationIgnored private var lastError: (any Error)?
    private(set) var isConfirmingCancel = false

    @ObservationIgnored private let api: any OwnerAPI
    @ObservationIgnored private let noteRead: @MainActor (Int) -> Void
    @ObservationIgnored private var subscription: EventFeed.Subscription?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var menuRead: Task<Void, Never>?
    @ObservationIgnored private var prefilling = false
    @ObservationIgnored private var draftTouched = false
    @ObservationIgnored private var sendKey: IdempotencyKey?
    @ObservationIgnored private var sendRequest: CompleteContractRequest?
    @ObservationIgnored private var allowKey: IdempotencyKey?
    @ObservationIgnored private var cancelKey: IdempotencyKey?
    @ObservationIgnored private var deleteContentKey: IdempotencyKey?
    @ObservationIgnored private var promoteKey: IdempotencyKey?
    @ObservationIgnored private var holdKey: IdempotencyKey?
    @ObservationIgnored private var resumeKey: IdempotencyKey?
    @ObservationIgnored private var rerunKeys: [UUID: IdempotencyKey] = [:]
    @ObservationIgnored private var draftKey: IdempotencyKey?
    @ObservationIgnored private var commentRetry: (request: AddCommentRequest, key: IdempotencyKey)?
    @ObservationIgnored private var answerRetries: [UUID: (text: String, key: IdempotencyKey)] = [:]
    @ObservationIgnored private var accounts: [UUID: CardAccount] = [:]
    @ObservationIgnored private var accountNames: [UUID: String] = [:]

    @ObservationIgnored let clock: ResetClock
    /// Opened from Needs you's Change the task: the first read opens the
    /// editor (HM-24, HM-49).
    @ObservationIgnored private var editOnOpen: Bool

    /// The Live app card of a task with Deploy a live app (FR-181).
    let liveApp: LiveAppCardModel

    /// How long an open page waits before it reads again by itself while
    /// a Share or a Remove app of its live app is being made
    /// (`readAgainWhilePending`).
    @ObservationIgnored private let pendingRead: Duration
    @ObservationIgnored private var pendingReader: Task<Void, Never>?

    /// `hosting` reads the task's live app with the Mac's hosted session;
    /// nil where there is none, and the card then shows no address.
    init(
        taskID: UUID, api: any OwnerAPI, noteRead: @escaping @MainActor (Int) -> Void, clock: ResetClock = .system,
        editOnOpen: Bool = false, hosting: (any HostingAPI)? = nil, pendingRead: Duration = .seconds(5),
        copy: @escaping @MainActor (String) -> Void = { _ in }, openURL: @escaping @MainActor (URL) -> Void = { _ in }
    ) {
        self.taskID = taskID
        self.pendingRead = pendingRead
        self.api = api
        self.noteRead = noteRead
        self.clock = clock
        self.editOnOpen = editOnOpen
        liveApp = LiveAppCardModel(api: api, hosting: hosting, copy: copy, openURL: openURL)
        liveApp.onChanged = { [weak self] in await self?.load() }
    }

    // MARK: what the page shows

    var title: String { isContentDeleted ? TaskPageCopy.deletedTask.text : (page?.task.title ?? "") }
    var details: String? { nonEmpty(page?.task.details) }
    var workReference: String? { nonEmpty(page?.task.workReference) }

    var priorityText: String {
        switch page?.task.priority ?? .normal {
        case .low: AddTaskCopy.priorityLow.text
        case .normal: AddTaskCopy.priorityNormal.text
        case .high: AddTaskCopy.priorityHigh.text
        }
    }

    private func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    private var seatNames: [UUID: String] {
        guard let page else { return [:] }
        return Dictionary(
            page.names.filter { $0.kind == .seat }.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    var openHolds: [Hold] { page?.holds.filter { $0.closedAt == nil } ?? [] }

    /// The names of the accounts the page can say: the read's own names, and
    /// where the accounts could be read, the provider and name as the owner knows them.
    private var cardAccounts: [UUID: CardAccount] {
        guard let page else { return [:] }
        var known = Dictionary(
            page.names.filter { $0.kind == .credential }.map { ($0.id, CardAccount(name: $0.name)) },
            uniquingKeysWith: { first, _ in first })
        known.merge(accounts) { _, read in read }
        return known
    }

    /// The card's words for this task, from the read: the account it waits
    /// for and when it resets are the card's own fields (HE-15, HE-16).
    var status: CardContent? {
        guard let page else { return nil }
        let holds = openHolds
        let card = BoardTask(
            task: page.task, blocked: !holds.isEmpty, holdReasons: holds.map(\.reason),
            waitingForCredentialID: page.waitingForCredentialID, waitingUntil: page.waitingUntil,
            checking: page.pending != nil && holds.isEmpty, checkReason: contractCheckReason)
        return CardWording.content(
            for: card, seatNames: seatNames, reviewerSeatExists: page.reviewerSeatExists, accounts: cardAccounts,
            clock: clock)
    }

    var criteria: [CriterionRow] {
        (page?.criteria ?? []).sorted { $0.position < $1.position }.map { criterion in
            let stateText: String
            switch criterion.state {
            case .open: stateText = TaskPageCopy.criterionOpen.text
            case .started: stateText = TaskPageCopy.criterionStarted.text
            case .passed: stateText = TaskPageCopy.criterionPassed.text
            }
            let evidence = criterion.evidence.map {
                EvidenceRow(
                    id: $0.id,
                    kindText: $0.kind == .link ? TaskPageCopy.evidenceLink.text : TaskPageCopy.evidenceNote.text,
                    value: $0.value)
            }
            return CriterionRow(
                id: criterion.id, text: criterion.text, stateText: stateText, isDone: criterion.state == .passed,
                evidence: evidence)
        }
    }

    var log: [LogEntry] {
        guard let page else { return [] }
        return TaskLog.entries(
            events: page.events, names: page.names, criteria: page.criteria, recoveryTimes: page.recoveryTimes,
            accounts: accountNames, ruleChecks: page.ruleChecks, clock: clock, runs: page.runs)
    }

    /// The Runs list, oldest first; empty for a task with no run (FR-204).
    var runRows: [RunRow] {
        (page?.runs ?? []).sorted { $0.position < $1.position }.map(RunRow.init)
    }

    /// The sheet that shows a run's transcript, while it is open.
    private(set) var transcript: RunTranscriptModel?

    func openTranscript(_ run: TaskRun) { transcript = RunTranscriptModel(run: run, api: api) }

    func closeTranscript() { transcript = nil }

    var thread: [TaskThreadEntry] {
        guard let page, !isContentDeleted else { return [] }
        let names = seatNames
        var entries = page.comments.map { comment in
            TaskThreadEntry(
                id: .comment(comment.id), at: comment.createdAt,
                author: Self.actorName(comment.authorKind == .owner ? .owner : .seat, comment.authorSeatID, names: names),
                text: comment.text)
        }
        for question in page.questions {
            entries.append(TaskThreadEntry(
                id: .question(question.id), at: question.askedAt,
                author: Self.actorName(.seat, question.askingSeatID, names: names), text: question.text))
            if question.outcome == .answered, let answer = nonEmpty(question.answer) {
                entries.append(TaskThreadEntry(
                    id: .answer(question.id), at: question.answeredAt ?? question.askedAt,
                    author: Self.actorName(question.answeredByKind, question.answeredByID, names: names),
                    text: answer, questionText: question.text))
            }
        }
        return entries.sorted { $0.at < $1.at }
    }

    var showsCommentComposer: Bool { page != nil && !isContentDeleted }
    var isCommentTooLong: Bool { commentText.unicodeScalars.count > AddCommentRequest.textLimit }
    var canAddComment: Bool {
        showsCommentComposer && !isBusy && !isCommentTooLong && nonEmpty(commentText) != nil &&
            (canMentionInComment || commentDraft.seatIDs.isEmpty)
    }
    var canMentionInComment: Bool { showsCommentComposer && page?.task.state != .cancelled }

    func mentions(for entry: TaskThreadEntry) -> [OwnerMentionStatus] {
        guard case .comment(let id) = entry.id, let page,
              let comment = page.comments.first(where: { $0.id == id }) else { return [] }
        let ids = Set(comment.mentionIDs)
        return page.mentions.filter { ids.contains($0.id) }
    }

    func mentionedName(_ id: UUID?) -> String {
        id.flatMap { seatNames[$0] } ?? BoardCopy.anAgent.text
    }

    func isWaitingForAnswer(_ questionID: UUID) -> Bool {
        guard let page, !isContentDeleted,
              page.questions.contains(where: { $0.id == questionID && $0.outcome == .passedOn })
        else { return false }
        return page.inboxItems.contains {
            $0.kind == .questionPassedOn && $0.state == .open && $0.questionID == questionID
        }
    }

    func canAnswer(_ questionID: UUID) -> Bool {
        !isBusy && nonEmpty(answerTexts[questionID]) != nil && isWaitingForAnswer(questionID)
    }

    func failure(for action: HistoryAction) -> ShellCopy? {
        historyFailure?.action == action ? historyFailure?.copy : nil
    }

    var actions: [TaskActionRow] {
        let names = seatNames
        return (page?.actions ?? []).sorted { $0.position < $1.position }.map { action in
            TaskActionRow(
                id: action.id, kind: TaskPageCopy.actionKind(action.kind).text, description: action.description,
                state: TaskPageCopy.actionState(action.state).text,
                approvedBy: Self.actorName(action.approvedByKind, action.approvedByID, names: names),
                condition: nonEmpty(action.condition),
                addedBy: action.addedBySeatID.map { names[$0] ?? TaskPageCopy.anAgent.text },
                builderReport: action.startEvidence.map(TaskActionReport.init))
        }
    }

    private static func actorName(_ kind: ActorKind?, _ id: UUID?, names: [UUID: String]) -> String? {
        switch kind {
        case .owner: TaskPageCopy.you.text
        case .seat: id.flatMap { names[$0] } ?? TaskPageCopy.anAgent.text
        case .app: TaskPageCopy.leverage.text
        case nil: nil
        }
    }

    var cancelExplanation: String {
        let explanation = TaskPageCopy.cancelExplanation.text
        guard page?.anyActionStarted == true else { return explanation }
        return explanation + "\n\n" + TaskPageCopy.cancelActionStarted.text
    }

    var isContentDeleted: Bool {
        page?.events.contains { $0.type == .contentDeleted && $0.taskID == taskID } == true
    }

    var canDeleteContent: Bool {
        guard let task = page?.task, !isBusy, !isContentDeleted else { return false }
        return task.state == .done || task.state == .cancelled
    }

    private(set) var isConfirmingDeleteContent = false

    func askToDeleteContent() {
        guard canDeleteContent else { return }
        isConfirmingDeleteContent = true
    }

    func dismissDeleteContent() { isConfirmingDeleteContent = false }

    func confirmDeleteContent() async {
        dismissDeleteContent()
        guard canDeleteContent else { return }
        let key = deleteContentKey ?? IdempotencyKey()
        deleteContentKey = key
        let deleted = await run {
            _ = try await self.api.deleteTaskContent(taskID: self.taskID, key: key).completedResult()
        }
        if deleted {
            deleteContentKey = nil
            page = nil
            state = .loading
            await load()
        } else if !keyIsKept {
            deleteContentKey = nil
        }
    }

    var canChangeSettings: Bool { page != nil && !isBusy && !isContentDeleted }
    private(set) var settings: TaskSettingsModel?

    func beginChangingSettings() {
        guard canChangeSettings, let task = page?.task else { return }
        settings = TaskSettingsModel(
            task: task, api: api,
            didChange: { [weak self] in Task { await self?.load() } })
    }

    func endChangingSettings() { settings = nil }

    // MARK: what the owner can do

    /// A task left in Backlog shows its form, filled in (MA-16).
    var showsContractForm: Bool { page?.task.state == .backlog }

    /// A task whose command waits for its checks is not sent again (RD-27).
    var canSend: Bool { showsContractForm && !isBusy && page?.pending == nil && !draft.trimmedTitle.isEmpty }

    /// A task paused at the round limit offers two choices (MA-29).
    var needsRoundDecision: Bool {
        guard let state = page?.task.state, state != .done, state != .cancelled else { return false }
        return openHolds.contains { $0.reason == .roundsExceeded }
    }

    /// Every task that is not Done or Cancelled can be cancelled (MA-29).
    var canCancel: Bool {
        guard let state = page?.task.state else { return false }
        return state != .done && state != .cancelled && !isBusy
    }

    /// An idea moves to Backlog (HM-45).
    var canMoveToBacklog: Bool { page?.task.state == .ideas && !isBusy }

    /// Pause this task while it can still have work and is not paused by the owner.
    var canPause: Bool {
        guard let state = page?.task.state, !isBusy else { return false }
        return [.backlog, .ready, .working, .inReview, .finishing].contains(state) && !hasOwnerPause
    }

    /// Continue this task: only while the owner's own pause is open.
    var canContinue: Bool {
        guard let state = page?.task.state, state != .done, state != .cancelled, !isBusy else { return false }
        return hasOwnerPause
    }

    private var hasOwnerPause: Bool { openHolds.contains { $0.reason == .ownerHold } }

    /// Change the task: the contract editor, for a task an agent may be working on.
    /// A Backlog task shows its form instead (MA-16), and an idea moves first.
    var canChangeTask: Bool {
        guard let state = page?.task.state else { return false }
        return [.ready, .working, .inReview].contains(state)
    }

    private(set) var editor: EditContractModel?
    /// The sheet that asks why a check is let through, while it is open.
    private(set) var letThrough: LetThroughModel?

    /// Let it through once: opens the sheet that asks why, for a check the page says can be let through.
    func askToLetThrough(_ checkID: UUID) {
        guard let page, let check = page.ruleChecks.first(where: { $0.id == checkID }),
            check.canOverride, check.overriddenAt == nil
        else { return }
        letThrough = LetThroughModel(
            check: check, page: page, api: api,
            onDone: { [weak self] in
                self?.letThrough = nil
                Task { await self?.load() }
            })
    }

    func dismissLetThrough() { letThrough = nil }

    /// Run it again, for an errored check: the same command is sent again until it works.
    func runAgain(_ checkID: UUID) async {
        guard checks.first(where: { $0.id == checkID })?.canRunAgain == true else { return }
        let key = rerunKeys[checkID] ?? IdempotencyKey()
        rerunKeys[checkID] = key
        let sent = await run { try await self.api.rerunCheck(checkID: checkID, key: key).acceptedWhilePending() }
        if sent {
            rerunKeys[checkID] = nil
            await load()
        } else if !keyIsKept {
            rerunKeys[checkID] = nil
        }
    }

    /// Draft the details: a planner writes the contract of a Backlog task.
    func draftDetails() async {
        guard canDraftDetails else { return }
        let key = draftKey ?? IdempotencyKey()
        draftKey = key
        let sent = await run { try await self.api.draftContract(taskID: self.taskID, key: key).acceptedWhilePending() }
        if sent {
            draftKey = nil
            await load()
        } else if !keyIsKept {
            draftKey = nil
        }
    }

    func moveToBacklog() async {
        guard canMoveToBacklog else { return }
        let key = promoteKey ?? IdempotencyKey()
        promoteKey = key
        let moved = await run { _ = try await self.api.promoteTask(taskID: self.taskID, key: key).completedResult() }
        if moved {
            promoteKey = nil
            await load()
        } else if !keyIsKept {
            promoteKey = nil
        }
    }

    func pauseTask() async {
        guard canPause else { return }
        let key = holdKey ?? IdempotencyKey()
        holdKey = key
        let paused = await run { _ = try await self.api.holdTask(taskID: self.taskID, key: key).completedResult() }
        if paused {
            holdKey = nil
            await load()
        } else if !keyIsKept {
            holdKey = nil
        }
    }

    func continueTask() async {
        guard canContinue else { return }
        let key = resumeKey ?? IdempotencyKey()
        resumeKey = key
        let resumed = await run { _ = try await self.api.resumeTask(taskID: self.taskID, key: key).completedResult() }
        if resumed {
            resumeKey = nil
            await load()
        } else if !keyIsKept {
            resumeKey = nil
        }
    }

    /// Opens the editor, filled in with the task's contract (HM-49).
    func beginEditing() {
        guard canChangeTask, let page else { return }
        editor = EditContractModel(
            page: page, api: api,
            onSaved: { [weak self] in
                self?.editor = nil
                Task { await self?.load() }
            })
    }

    func endEditing() { editor = nil }

    // MARK: reading

    /// The menu can open the page before its first read finishes. Keep
    /// that read available when dismissing the menu cancels its view task.
    func loadIfNeeded() async {
        guard page == nil else { return }
        if let menuRead {
            await menuRead.value
            return
        }
        let read = Task { await load() }
        menuRead = read
        await read.value
        menuRead = nil
    }

    /// When no menu read is running, the newly shown page reads for itself.
    func loadOnPresentation() async {
        if let menuRead {
            await menuRead.value
        } else {
            await load()
        }
    }

    func load() async {
        generation += 1
        let mine = generation
        do {
            let read = try await api.task(id: taskID)
            var position = read.asOfSeq
            var readAccounts = accounts
            if read.waitingForCredentialID != nil || read.names.contains(where: { $0.kind == .credential })
                || read.holds.contains(where: { $0.credentialID != nil }) {
                // The provider and the reset time are a nicety: the page still names the account without them.
                do {
                    let list = try await api.credentials()
                    readAccounts = Dictionary(
                        list.credentials.map { ($0.credential.id, CardAccount(of: $0.credential)) },
                        uniquingKeysWith: { first, _ in first })
                    position = min(position, list.asOfSeq)
                } catch let error as TransportError where error.code == .unauthenticated {
                    throw error
                } catch is CancellationError {
                    throw CancellationError()
                } catch {}
            }
            guard mine == generation else { return }
            accounts = readAccounts
            accountNames = readAccounts.mapValues(\.name)
            page = read
            readAgainWhilePending()
            prefillIfUntouched(from: read)
            state = .loaded
            noteRead(position)
            await liveApp.update(page: read)
            guard mine == generation else { return }
            if editOnOpen {
                editOnOpen = false
                beginEditing()
            }
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch let error as TransportError where error.code == .unauthenticated {
            if mine == generation { state = .signedOut }
        } catch let error as TransportError where error.code == .notFound {
            if mine == generation { state = .notFound }
        } catch {
            if mine == generation {
                state = .failed(ShellCopy.sentence(for: error))
                readAgainWhilePending()
            }
        }
    }

    /// A change of the live app can end with no event to read again for:
    /// the removal of an earlier deploy that left the app there writes
    /// none, and the events tail skips empty batches. So while the page
    /// is open (`attach`) and its last read shows a change being made, it
    /// reads once more after `pendingRead`, and so on until a read shows
    /// none. A read that fails keeps the last page, and with it the wait.
    private func readAgainWhilePending() {
        pendingReader?.cancel()
        pendingReader = nil
        guard subscription != nil, let card = page?.liveApp,
              card.pending != nil || card.awaitingChangeAcknowledgment else { return }
        pendingReader = Task { [weak self, pendingRead] in
            try? await Task.sleep(for: pendingRead)
            guard !Task.isCancelled, let self else { return }
            // This task is done waiting: the read it starts must not
            // cancel it.
            self.pendingReader = nil
            await self.load()
        }
    }

    private func prefillIfUntouched(from page: TaskPage) {
        guard page.task.state == .backlog, !draftTouched else { return }
        var filled = ContractDraft()
        filled.title = page.task.title
        filled.details = page.task.details ?? ""
        filled.workReference = page.task.workReference ?? ""
        filled.priority = page.task.priority
        filled.fillCriteria(from: page.criteria)
        prefilling = true
        draft = filled
        prefilling = false
    }

    /// Reads again each time the events tail delivers a batch, and by
    /// itself while a change of the live app is being made.
    func attach(to feed: EventFeed) {
        subscription?.cancel()
        subscription = feed.subscribe { [weak self] _ in
            Task { await self?.load() }
        }
        readAgainWhilePending()
    }

    func detach() {
        subscription?.cancel()
        subscription = nil
        readAgainWhilePending()
    }

    // MARK: commands

    func addComment() async {
        guard canAddComment else { return }
        let snapshot = commentDraft
        let request = AddCommentRequest(text: snapshot.text, mentionedSeatIDs: snapshot.seatIDs)
        let key = (commentRetry?.request == request ? commentRetry?.key : nil) ?? IdempotencyKey()
        commentRetry = (request, key)
        let sent = await run(historyAction: .comment) {
            _ = try await self.api.addComment(taskID: self.taskID, request, key: key).completedResult()
        }
        if sent {
            commentRetry = nil
            if commentDraft == snapshot { commentDraft = MentionDraft() }
            await load()
        } else if !keyIsKept {
            commentRetry = nil
        }
    }

    @discardableResult
    func changeLabels(to selection: Set<UUID>) async -> Bool {
        guard allows(.setLabels), selection.count <= SetTaskLabelsRequest.limit else { return false }
        let ids = selection.sorted { $0.contractString < $1.contractString }
        let key = labelRetry.flatMap { $0.ids == ids ? $0.key : nil } ?? IdempotencyKey()
        labelRetry = (ids, key)
        let changed = await run {
            _ = try await self.api.setTaskLabels(taskID: self.taskID, labelIDs: ids, key: key).completedResult()
        }
        if changed { showsLabelPicker = false }
        if changed || !keyIsKept {
            labelRetry = nil
            await load()
        }
        return changed
    }

    func changeDelegate(to seatID: UUID?) async {
        guard !isBusy else { return }
        if let seatID {
            guard delegateChoices.contains(where: { $0.id == seatID }) else { return }
        } else {
            guard canClearDelegate else { return }
        }
        let key = delegateRetry.flatMap { $0.seat == seatID ? $0.key : nil } ?? IdempotencyKey()
        delegateRetry = (seatID, key)
        let changed = await run {
            let answer = if let seatID {
                try await self.api.setDelegate(taskID: self.taskID, seatID: seatID, key: key)
            } else {
                try await self.api.clearDelegate(taskID: self.taskID, key: key)
            }
            _ = try answer.completedResult()
        }
        if changed { showsDelegatePicker = false }
        if changed || !keyIsKept {
            delegateRetry = nil
            await load()
        }
    }

    func updateMention(_ shown: OwnerMentionStatus, rearm: Bool) async {
        let id = shown.id
        guard !isBusy, let current = page?.mentions.first(where: { $0.id == id }) else { return }
        if rearm {
            guard shown.canAskAgain else { return }
        } else {
            guard current.state == .waiting || current.state == .started else { return }
        }
        let fixedKey = rearm ? shown.askAgainKey : nil
        let key = fixedKey ?? mentionKeys[id, default: [:]][rearm] ?? IdempotencyKey()
        if fixedKey == nil { mentionKeys[id, default: [:]][rearm] = key }
        let changed = await run(historyAction: .mention(id)) {
            let result = if rearm {
                try await self.api.askMentionAgain(mentionID: id, key: key)
            } else {
                try await self.api.withdrawMention(mentionID: id, key: key)
            }
            _ = try result.completedResult()
        }
        if changed || !keyIsKept {
            mentionKeys[id, default: [:]][rearm] = nil
            await load()
        }
    }

    func answer(_ questionID: UUID) async {
        guard canAnswer(questionID), let draft = answerTexts[questionID] else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let retry = answerRetries[questionID]
        let key = (retry?.text == text ? retry?.key : nil) ?? IdempotencyKey()
        answerRetries[questionID] = (text, key)
        let sent = await run(historyAction: .answer(questionID)) {
            _ = try await self.api.answerQuestion(questionID: questionID, AnswerQuestionRequest(answer: text), key: key)
                .completedResult()
        }
        if sent {
            answerRetries[questionID] = nil
            if answerTexts[questionID] == draft { answerTexts[questionID] = nil }
            await load()
        } else if !keyIsKept {
            answerRetries[questionID] = nil
        }
    }

    /// Send to agents: Complete contract with the form's values (MA-16).
    func sendToAgents() async {
        guard canSend, let page else { return }
        let key = sendKey ?? IdempotencyKey()
        sendKey = key
        let request = sendRequest ?? page.retainingContractFields(in: draft.completeRequest())
        sendRequest = request
        let sent = await run {
            try await self.api.completeContract(taskID: self.taskID, request, key: key).acceptedWhilePending()
        }
        if sent {
            sendKey = nil
            sendRequest = nil
            draftTouched = false
            await load()
        } else if !keyIsKept {
            sendKey = nil
            sendRequest = nil
        }
    }

    /// Allow one more try for a task paused at the round limit.
    func allowAnotherRound() async {
        let key = allowKey ?? IdempotencyKey()
        allowKey = key
        let allowed = await run { _ = try await self.api.allowAnotherRound(taskID: self.taskID, key: key).completedResult() }
        if allowed {
            allowKey = nil
            await load()
        }
    }

    func askToCancel() {
        guard canCancel else { return }
        isConfirmingCancel = true
    }

    func dismissCancel() { isConfirmingCancel = false }

    /// Cancel task, after the owner confirmed.
    func confirmCancel() async {
        isConfirmingCancel = false
        let key = cancelKey ?? IdempotencyKey()
        cancelKey = key
        let cancelled = await run { _ = try await self.api.cancelTask(taskID: self.taskID, key: key).completedResult() }
        if cancelled {
            cancelKey = nil
            await load()
        }
    }

    /// Runs one command: busy while it is out, its failure kept as a plain line.
    private func run(historyAction: HistoryAction? = nil, _ command: () async throws -> Void) async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        actionFailure = nil
        historyFailure = nil
        lastError = nil
        defer { isBusy = false }
        do {
            try await command()
            return true
        } catch {
            lastError = error
            let copy = ShellCopy.sentence(for: error)
            if let historyAction {
                historyFailure = (historyAction, copy)
            } else {
                actionFailure = copy
            }
            return false
        }
    }

    /// Whether the last command that failed keeps its key for the next press
    /// (`IdempotencyKey.isKept(after:)`): not after a refusal.
    private var keyIsKept: Bool { lastError.map(IdempotencyKey.isKept(after:)) ?? true }
}

extension TaskPage {
    /// The task's actions as read. An action with a condition or an agent's
    /// mark goes back with its id and condition, so the server keeps its row
    /// and its mark (FR-211); any other is sent as before, and the server
    /// matches it by kind, description and condition.
    var contractActions: [ActionInput] {
        actions.sorted { $0.position < $1.position }.map { action in
            let identified = action.condition != nil || action.addedBySeatID != nil
            return ActionInput(
                kind: action.kind, description: action.description, id: identified ? action.id : nil,
                condition: action.condition)
        }
    }

    /// The details form edits the written contract and leaves these fields as
    /// they were read. Complete and Edit accept a whole contract.
    func retainingContractFields(in request: CompleteContractRequest) -> CompleteContractRequest {
        CompleteContractRequest(
            title: request.title, details: request.details, criteria: request.criteria,
            actions: contractActions, minimumStrengthRank: task.minimumStrengthRank, budgetCap: task.budgetCap,
            workReference: request.workReference)
    }
}
