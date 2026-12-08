import Foundation
import LeverageKit
import Observation

/// One Needs you item as a row of the screen.
struct NeedsYouRow: Identifiable, Equatable, Sendable {
    let id: UUID
    let kind: NeedsYouItem
    let taskID: UUID?
    let credentialID: UUID?
    let heading: String
    let body: String
    let buttons: [NeedsYouButton]
    var item: InboxItem?
    var hasTaskComment = false
    var localPayment: SubscriptionPaymentDue?
    var localNotes: [InboxNote] = []

    var solutions: [InboxSolution] {
        if let item { return item.revision == nil ? [] : item.solutions ?? [] }
        guard localPayment != nil else { return [] }
        return [
            InboxSolution(choice: .updatePaymentMethod, text: SubscriptionCopy.updatePaymentMethod.text),
            InboxSolution(choice: .openSubscription, text: SubscriptionCopy.openSubscription.text),
            InboxSolution(choice: .other, text: NeedsYouCopy.other.text)
        ]
    }

    /// The rule the item is about, by its name; nil when it names none or the read could not say.
    var ruleName: String?
    /// What the check said, as the checker wrote it: data, never an instruction.
    var reason: String?
    /// The rule and the rule check the item names, for its buttons.
    var ruleID: UUID?
    var checkID: UUID?
    var actionMayHaveStarted = false
    /// The chip above the heading; only Leverage's own Subscription item has one (FR-018).
    var chip: String?
}

/// The Needs you screen (HM-21, HM-24): the open items from `list_inbox`, a
/// row for each, and the commands of its buttons. An item of a kind the app
/// cannot read in full remains visible. The items the app opens itself
/// (the Subscription item, FR-018) come first, from `localRows`.
@MainActor
@Observable
final class NeedsYouModel {
    enum State: Equatable, Sendable {
        case loading
        case loaded
        case failed(ShellCopy)
        /// The sign-in ended. The shell returns the app to Sign in.
        case signedOut
    }

    private(set) var state: State = .loading
    /// Every row: the app's own items, then the server's.
    var rows: [NeedsYouRow] { localRows() + listedRows }
    private var listedRows: [NeedsYouRow] = []
    @ObservationIgnored private var items: [UUID: InboxItem] = [:]
    /// The row whose Cancel task is waiting for the owner's answer.
    private(set) var confirmingCancel: UUID?
    var waitingForSignIn: Set<UUID> = []
    /// The provider of the account each waiting row signs in to.
    var waitingProviders: [UUID: Provider] = [:]
    var signInCodeWaiting: Set<UUID> = []
    private var signInCodeCredentials: [UUID: UUID] = [:]
    private var signInCodeInputs: [UUID: String] = [:]
    private var submittingSignInCodes: Set<UUID> = []
    private var signInCodeFailures: [UUID: String] = [:]
    var busy: Set<UUID> = []
    var failures: [UUID: String] = [:]

    @ObservationIgnored let api: any OwnerAPI
    @ObservationIgnored let tables: ProviderTables
    @ObservationIgnored private let noteRead: @MainActor (Int) -> Void
    @ObservationIgnored let openTask: @MainActor (UUID, Bool) -> Void
    @ObservationIgnored let timing: FollowTiming
    let locale: Locale
    @ObservationIgnored let openAgents: @MainActor () -> Void
    @ObservationIgnored private let localRows: @MainActor () -> [NeedsYouRow]
    @ObservationIgnored let saveLocalNote: @MainActor (SubscriptionPaymentDue, Int, String) throws -> Void
    @ObservationIgnored let openPaymentUpdate: @MainActor () -> Void
    @ObservationIgnored let openSubscription: @MainActor () -> Void
    /// Told to forget a token removed from its item, as Credentials does.
    @ObservationIgnored let helper: (any HelperSupervising)?
    /// The key of each command sent, kept until the server has answered it.
    @ObservationIgnored private var keys: [String: IdempotencyKey] = [:]
    @ObservationIgnored var names = NeedsYouNames()
    /// What the rule items name, read each time the screen reads (the rule of
    /// each check, by the check's id, and the name of each rule, by its id).
    @ObservationIgnored private var checkNotes: [UUID: CheckNote] = [:]
    @ObservationIgnored private var ruleNames: [UUID: String] = [:]
    @ObservationIgnored private var subscription: EventFeed.Subscription?
    @ObservationIgnored private var generation = 0

    init(
        api: any OwnerAPI, noteRead: @escaping @MainActor (Int) -> Void,
        openTask: @escaping @MainActor (UUID, Bool) -> Void, openAgents: @escaping @MainActor () -> Void = {},
        timing: FollowTiming = .normal, locale: Locale = .current,
        localRows: @escaping @MainActor () -> [NeedsYouRow] = { [] },
        saveLocalNote: @escaping @MainActor (SubscriptionPaymentDue, Int, String) throws -> Void = { _, _, _ in
            throw LeverageClientError.refused(Refusal(code: .invalidState, ruleID: nil, reason: nil))
        },
        openPaymentUpdate: @escaping @MainActor () -> Void = {},
        openSubscription: @escaping @MainActor () -> Void = {},
        helper: (any HelperSupervising)? = nil,
        tables: ProviderTables = .generated
    ) {
        self.api = api
        self.tables = tables
        self.helper = helper
        self.noteRead = noteRead
        self.openTask = openTask
        self.openAgents = openAgents
        self.localRows = localRows
        self.saveLocalNote = saveLocalNote
        self.openPaymentUpdate = openPaymentUpdate
        self.openSubscription = openSubscription
        self.timing = timing
        self.locale = locale
    }

    var unavailableSolution: String?
    var openingSolution: UUID?
    var solutionEditor: NumberedPick?
    var solutionText = ""
    var solutionCapFloor: Decimal?
    var solutionCriteria: [Criterion] = []
    var selectedSolutionCriteria = Set<UUID>()
    var selectableActions: [OutwardAction] = []
    var contractEditor: EditContractModel?
    var otherDrafts: [UUID: OtherSolutionDraft] = [:]
    var otherFocus: UUID?
    var otherSourceID: UUID?
    var commentedItems = Set<UUID>()
    @ObservationIgnored var solutionKeys: [InboxSolutionCommand: IdempotencyKey] = [:]

    // MARK: Let it through once, and Turn the rule off

    /// The row whose "Let it through once" is waiting for the owner's reason.
    private(set) var letThroughRow: UUID?
    var letThroughReason = ""
    /// The row whose "Turn the rule off" is waiting for the owner's answer.
    private(set) var confirmingTurnOff: UUID?

    private var trimmedReason: String { letThroughReason.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Whether the reason is written and nothing else is out for the row.
    var canLetThrough: Bool {
        guard let id = letThroughRow else { return false }
        return !trimmedReason.isEmpty && !busy.contains(id)
    }

    func dismissLetThrough() {
        letThroughRow = nil
        letThroughReason = ""
    }

    /// Sends the owner's reason with the override of the check the item
    /// names. The reason is kept, with a plain line on the row, when the
    /// command did not work.
    func confirmLetThrough() async {
        guard canLetThrough, let id = letThroughRow, let check = rows.first(where: { $0.id == id })?.checkID else {
            return
        }
        let reason = trimmedReason
        await command(on: id, name: "let-through-\(reason)") { key in
            _ = try await self.api.overrideCheck(checkID: check, OverrideCheckRequest(reason: reason), key: key)
                .completedResult()
            self.dismissLetThrough()
        }
    }

    func dismissTurnOff() { confirmingTurnOff = nil }

    /// Turn the rule off, after the owner confirmed: it ends the rule's
    /// checks in flight and lets the work they held continue.
    func confirmTurnOff() async {
        guard let id = confirmingTurnOff, let rule = rows.first(where: { $0.id == id })?.ruleID else { return }
        confirmingTurnOff = nil
        await command(on: id, name: "turn-off") { key in
            _ = try await self.api.disableRule(ruleID: rule, key: key).completedResult()
        }
    }

    // MARK: Remove, on a token that stopped working

    /// The row whose Remove is waiting for the owner's answer.
    private(set) var confirmingRemove: UUID?
    /// The rows whose Verify is following the helper's checks.
    var verifying: Set<UUID> = []

    /// "Remove Claude API, Work?", as Credentials asks it.
    func removeQuestion(for id: UUID) -> String? {
        guard let row = rows.first(where: { $0.id == id }) else { return nil }
        return CredentialsCopy.removeTitle.filled(["name": names.accountName(row.credentialID)])
    }

    func dismissRemove() { confirmingRemove = nil }

    /// Remove, after the owner confirmed: removes the token, then tells the
    /// helper to forget it on this Mac. The helper records that before it
    /// sends, so the cleanup resumes when it starts if it is not running now.
    func confirmRemove() async {
        guard let id = confirmingRemove, let credential = rows.first(where: { $0.id == id })?.credentialID else { return }
        confirmingRemove = nil
        await command(on: id, name: "remove", reads: false) { key in
            _ = try await self.api.removeCredential(credentialID: credential, key: key).completedResult()
            try? await self.helper?.send(.forget(credentialID: credential))
        }
        await load()
    }

    func isWaitingForSignIn(_ id: UUID) -> Bool { waitingForSignIn.contains(id) }
    func isWaitingForSignInCode(_ id: UUID) -> Bool { signInCodeWaiting.contains(id) }
    func signInCodeInput(for id: UUID) -> String { signInCodeInputs[id] ?? "" }
    func signInCodeFailure(for id: UUID) -> String? { signInCodeFailures[id] }

    func setSignInCodeInput(_ code: String, for id: UUID) {
        signInCodeInputs[id] = code
        signInCodeFailures[id] = nil
    }

    func canSubmitSignInCode(_ id: UUID) -> Bool {
        let trimmed = (signInCodeInputs[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return isWaitingForSignInCode(id) && !submittingSignInCodes.contains(id)
            && !trimmed.isEmpty && !trimmed.contains("\n") && !trimmed.contains("\r")
    }

    func discardSignInCodeInput(for id: UUID) {
        signInCodeInputs.removeValue(forKey: id)
        signInCodeFailures.removeValue(forKey: id)
    }

    func submitSignInCode(for rowID: UUID) async {
        guard canSubmitSignInCode(rowID),
              let credentialID = signInCodeCredentials[rowID] ?? rows.first(where: { $0.id == rowID })?.credentialID
        else { return }
        let code = (signInCodeInputs[rowID] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        submittingSignInCodes.insert(rowID)
        discardSignInCodeInput(for: rowID)
        defer { submittingSignInCodes.remove(rowID) }
        guard let helper else {
            signInCodeFailures[rowID] = CredentialsCopy.signInCodeHelperDown.text
            return
        }
        do {
            try await helper.send(.signInCode(credentialID: credentialID, code: code))
        } catch {
            if !Task.isCancelled {
                signInCodeFailures[rowID] = CredentialsCopy.signInCodeHelperDown.text
            }
        }
    }

    /// The line a row shows while its Sign in again or its Verify runs.
    func progressLine(_ id: UUID) -> String? {
        signInWaitingLine(id) ?? (verifying.contains(id) ? CredentialsCopy.verifying.text : nil)
    }
    /// The line a row shows while Sign in again waits for the owner, or nil.
    func signInWaitingLine(_ id: UUID) -> String? {
        guard waitingForSignIn.contains(id) else { return nil }
        if let provider = waitingProviders[id], tables.readsSignInCodeFromTerminal(provider) {
            return signInCodeWaiting.contains(id)
                ? NeedsYouCopy.signInWaitingCode.filled(["tool": ProviderNames.tool(provider)])
                : CredentialsCopy.verifying.text
        }
        return NeedsYouCopy.signInWaiting.text
    }
    func isBusy(_ id: UUID) -> Bool { busy.contains(id) }
    /// The line a command that did not work left on that row.
    func failure(for id: UUID) -> String? { failures[id] }

    // MARK: reading

    /// Reads the board and the credentials for their names, then the open
    /// items. A read that fails keeps the rows already shown.
    func load() async {
        generation += 1
        let mine = generation
        do {
            // The names first: their position is where the events tail starts,
            // so an event between the two reads is delivered again, not lost.
            var seq: Int?
            var readNames = NeedsYouNames()
            do {
                let read = try await NeedsYouNames.read(from: api)
                readNames = read.names
                seq = read.asOfSeq
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as TransportError where error.code == .unauthenticated {
                throw error
            } catch {
                // Without names the items still show, with plain stand-ins.
            }
            let page = try await api.listInbox(afterSeq: nil, wait: nil)
            let open = page.items.filter { $0.state == .open }.sorted { $0.openedSeq < $1.openedSeq }
            readNames = try await readNames.addingDetails(for: open, from: api)
            let notes = try await readRuleNotes(for: open, names: readNames)
            guard mine == generation else { return }
            names = readNames
            items = Dictionary(uniqueKeysWithValues: open.map { ($0.id, $0) })
            (checkNotes, ruleNames) = notes
            listedRows = open.map { row(for: $0) }
            let live = Set(rows.map(\.id))
            failures = failures.filter { live.contains($0.key) }
            let legacy = Set(listedRows.filter { $0.item?.revision == nil }.map(\.id))
            if let confirming = confirmingCancel, !legacy.contains(confirming) { confirmingCancel = nil }
            if let confirming = confirmingRemove, !legacy.contains(confirming) { confirmingRemove = nil }
            if let asking = letThroughRow, !legacy.contains(asking) { dismissLetThrough() }
            if let asking = confirmingTurnOff, !legacy.contains(asking) { confirmingTurnOff = nil }
            if let prompt, !hasChoice(prompt.action, on: prompt.id) { dismissPrompt() }
            state = .loaded
            if let seq { noteRead(seq) }
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch let error as TransportError where error.code == .unauthenticated {
            if mine == generation { state = .signedOut }
        } catch {
            if mine == generation { state = .failed(ShellCopy.sentence(for: error)) }
        }
    }

    /// A check as the task page reads it: the rule's name and what the check said.
    private struct CheckNote {
        let ruleName: String
        let reason: String?
    }

    /// Reads the rule's name and the reason for each item that names a rule.
    /// A task's page is read once however many of its checks are named, and
    /// the rules list only when a name is still missing. A read that fails
    /// leaves the row without them; a 401 or a cancel ends the load.
    private func readRuleNotes(
        for items: [InboxItem], names: NeedsYouNames
    ) async throws -> ([UUID: CheckNote], [UUID: String]) {
        let ruleItems = items.filter { NeedsYouWords.namesARule($0.kind) || $0.kind == .stoppedAction }
        guard !ruleItems.isEmpty else { return ([:], [:]) }
        var notes: [UUID: CheckNote] = [:]
        var tasks: [UUID] = []
        for item in ruleItems where NeedsYouWords.checkID(of: item) != nil {
            if let task = NeedsYouWords.taskID(of: item), !tasks.contains(task) { tasks.append(task) }
        }
        for task in tasks {
            do {
                let page: TaskPage
                if let read = names.pages[task] {
                    page = read
                } else {
                    page = try await api.task(id: task)
                }
                for check in page.ruleChecks {
                    let reason = check.reason?.trimmingCharacters(in: .whitespacesAndNewlines)
                    notes[check.id] = CheckNote(
                        ruleName: check.ruleName, reason: reason.flatMap { $0.isEmpty ? nil : $0 })
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as TransportError where error.code == .unauthenticated {
                throw error
            } catch {}
        }
        var rules: [UUID: String] = [:]
        let missing = ruleItems.contains { item in
            NeedsYouWords.checkID(of: item).flatMap { notes[$0] } == nil && NeedsYouWords.ruleID(of: item) != nil
        }
        if missing {
            do {
                for row in try await api.listRules().rules { rules[row.rule.id] = row.version.name }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as TransportError where error.code == .unauthenticated {
                throw error
            } catch {}
        }
        return (notes, rules)
    }

    func row(for item: InboxItem) -> NeedsYouRow {
        let check = NeedsYouWords.checkID(of: item)
        let rule = NeedsYouWords.ruleID(of: item)
        let note = check.flatMap { checkNotes[$0] }
        var row = NeedsYouRow(
            id: item.id, kind: item.kind, taskID: NeedsYouWords.taskID(of: item),
            credentialID: NeedsYouWords.credentialID(of: item),
            heading: NeedsYouWords.heading(for: item, names: names),
            body: NeedsYouWords.body(for: item, names: names), buttons: NeedsYouWords.buttons(for: item, names: names))
        row.item = item
        if item.aboutKind == .task, let events = names.page(for: item)?.events {
            let comments = Set(events.filter { $0.type == .commentAdded && $0.taskID == item.aboutID }.map(\.id))
            row.hasTaskComment = events.contains {
                $0.type == .inboxRevised && $0.subjectID == item.id && $0.causeID.map(comments.contains) == true
            }
        }
        row.ruleName = note?.ruleName ?? rule.flatMap { ruleNames[$0] }
        row.reason = note?.reason ?? (item.kind == .stoppedAction ? item.detail : nil)
        row.ruleID = rule
        row.checkID = check
        row.actionMayHaveStarted = NeedsYouWords.hasStarted(item, page: names.page(for: item))
        return row
    }

    /// Reads again each time the events tail delivers a batch.
    func attach(to feed: EventFeed) {
        subscription?.cancel()
        subscription = feed.subscribe { [weak self] _ in
            Task { await self?.load() }
        }
    }

    func detach() {
        subscription?.cancel()
        subscription = nil
    }

    // MARK: Sheets

    struct Prompt: Identifiable {
        let id: UUID
        let action: NeedsYouButton.Action
    }

    private(set) var prompt: Prompt?
    var promptText = ""
    var selectedCriterionIDs: Set<UUID> = []

    var reworkCriteria: [Criterion] {
        guard let prompt, let item = items[prompt.id] else { return [] }
        return names.page(for: item)?.criteria.filter { $0.kind == .build } ?? []
    }

    private var trimmedPrompt: String { promptText.trimmingCharacters(in: .whitespacesAndNewlines) }

    var canConfirmPrompt: Bool {
        guard let prompt, !isBusy(prompt.id), hasChoice(prompt.action, on: prompt.id) else { return false }
        switch prompt.action {
        case .answerDifferently: return !trimmedPrompt.isEmpty
        case .returnForRework: return true
        case .raiseCap, .changeBudget: return trimmedPrompt.isEmpty || enteredAmount != nil
        default: return false
        }
    }

    private var enteredAmount: Decimal? {
        SpendingAmount.parse(trimmedPrompt, locale: locale)
    }

    private func showPrompt(_ action: NeedsYouButton.Action, on id: UUID) {
        promptText = ""
        selectedCriterionIDs = []
        prompt = Prompt(id: id, action: action)
    }

    func dismissPrompt() {
        prompt = nil
        promptText = ""
        selectedCriterionIDs = []
    }

    func confirmPrompt() async {
        guard canConfirmPrompt, let prompt, let item = items[prompt.id] else { return }
        let id = prompt.id
        switch prompt.action {
        case .answerDifferently:
            guard let question = item.questionID else { return }
            await answer(question, with: trimmedPrompt, on: id)
        case .returnForRework:
            guard let task = NeedsYouWords.taskID(of: item) else { return }
            let criteria = reworkCriteria.map(\.id).filter(selectedCriterionIDs.contains)
            await command(on: id, name: "rework-\(criteria)") { key in
                _ = try await self.api.returnForRework(
                    taskID: task, ReturnForReworkRequest(criterionIDs: criteria), key: key
                ).completedResult()
                self.dismissPrompt()
            }
        case .raiseCap:
            guard let task = NeedsYouWords.taskID(of: item) else { return }
            let request = ChangeTaskCapRequest(budgetCap: enteredAmount)
            await command(on: id, name: "cap-\(trimmedPrompt)") { key in
                _ = try await self.api.changeTaskCap(taskID: task, request, key: key).completedResult()
                self.dismissPrompt()
            }
        case .changeBudget:
            let request = ChangeBudgetRequest(budget: enteredAmount)
            await command(on: id, name: "budget-\(trimmedPrompt)") { key in
                _ = try await self.api.changeBudget(projectID: item.aboutID, request, key: key).completedResult()
                self.dismissPrompt()
            }
        default: return
        }
    }

    private func answer(_ question: UUID, with text: String, on id: UUID) async {
        await command(on: id, name: "answer-\(text)") { key in
            _ = try await self.api.answerQuestion(
                questionID: question, AnswerQuestionRequest(answer: text), key: key
            ).completedResult()
            if self.prompt?.id == id { self.dismissPrompt() }
        }
    }

    private func hasChoice(_ action: NeedsYouButton.Action, on id: UUID) -> Bool {
        rows.first { $0.id == id && $0.item?.revision == nil }?.buttons.contains { $0.action == action } == true
    }

    // MARK: the buttons

    /// Runs a button of a row. A button the row does not have sends nothing.
    func perform(_ action: NeedsYouButton.Action, on rowID: UUID) async {
        guard let row = rows.first(where: { $0.id == rowID }), hasChoice(action, on: rowID),
              !busy.contains(rowID)
        else { return }
        switch action {
        case .signInAgain: await signInAgain(row)
        case .verify: await verifyToken(row)
        case .remove: confirmingRemove = rowID
        case .allowAnotherTry: await allowAnotherTry(row)
        case .changeTask, .completeContract: if let task = row.taskID { openTask(task, true) }
        case .openTask: if let task = row.taskID { openTask(task, false) }
        case .draftContract:
            guard let task = row.taskID else { return }
            await command(on: rowID, name: CommandName.draftContract.rawValue) { key in
                try await self.api.draftContract(taskID: task, key: key).acceptedWhilePending()
            }
        case .cancelTask: confirmingCancel = rowID
        case .letThroughOnce:
            guard row.checkID != nil else { return }
            letThroughRow = rowID
            letThroughReason = ""
        case .runAgain: await runAgain(row)
        case .turnRuleOff:
            guard row.ruleID != nil else { return }
            confirmingTurnOff = rowID
        case .connectAgent, .openAgents: openAgents()
        // Both leave the item open: it closes when the payment is made (FR-019).
        case .updatePaymentMethod: openPaymentUpdate()
        case .openSubscription: openSubscription()
        case .startAgent:
            guard let id = items[rowID]?.aboutID else { return }
            await run(on: rowID, command: .startSeat, subject: id) { try await self.api.startSeat(seatID: id, key: $0) }
        case .answerDifferently, .returnForRework, .raiseCap, .changeBudget:
            showPrompt(action, on: rowID)
        case .keepAssumption:
            guard let item = items[rowID],
                  let question = NeedsYouWords.question(in: item, page: names.page(for: item)) else { return }
            await answer(question.id, with: question.assumption, on: rowID)
        case .approve:
            // A revisioned item, such as a deploy's approval, which names the
            // image shown (FR-176), is answered through its numbered solutions.
            guard let id = items[rowID]?.actionID else { return }
            await run(on: rowID, command: .approveAction, subject: id) { try await self.api.approveAction(actionID: id, key: $0) }
        case .stop:
            guard let id = items[rowID]?.actionID else { return }
            await run(on: rowID, command: .stopAction, subject: id) { try await self.api.stopAction(actionID: id, key: $0) }
        case .markDone(let id):
            await run(on: rowID, command: .markActionDone, subject: id) { try await self.api.markActionDone(actionID: id, key: $0) }
        case .waive(let id):
            await run(on: rowID, command: .waiveAction, subject: id) { try await self.api.waiveAction(actionID: id, key: $0) }
        case .tryAgain: await tryAgain(row)
        case .removeWait:
            guard let id = row.taskID else { return }
            await run(on: rowID, command: .removeWait, subject: id) { try await self.api.removeWait(taskID: id, key: $0) }
        case .offerAgain:
            guard let id = row.taskID else { return }
            await run(on: rowID, command: .offerTaskAgain, subject: id) { try await self.api.offerTaskAgain(taskID: id, key: $0) }
        case .grantAccess:
            guard let id = row.taskID else { return }
            await run(on: rowID, command: .grantAccess, subject: id) { try await self.api.grantAccess(taskID: id, key: $0) }
        case .resumeProject:
            guard let id = items[rowID]?.aboutID else { return }
            await run(on: rowID, command: .resumeProject, subject: id) { try await self.api.resumeProject(projectID: id, key: $0) }
        }
    }

    private func run(
        on row: UUID, command operation: CommandName, subject: UUID,
        _ send: (IdempotencyKey) async throws -> PlainOutcome
    ) async {
        await command(on: row, name: "\(operation.rawValue)-\(subject)") { key in
            _ = try await send(key).completedResult()
        }
    }

    func dismissCancel() { confirmingCancel = nil }

    /// Cancel task, after the owner confirmed.
    func confirmCancel() async {
        guard let id = confirmingCancel, let task = rows.first(where: { $0.id == id })?.taskID else { return }
        confirmingCancel = nil
        await command(on: id, name: "cancel") { key in
            _ = try await self.api.cancelTask(taskID: task, key: key).completedResult()
        }
    }

    /// Try again on a Hosted apps item: the retry of its own kind (FR-173,
    /// FR-175, FR-180, FR-187). A snapshot is retried on the task, a build or a
    /// deploy on the Deploy a live app.
    private func tryAgain(_ row: NeedsYouRow) async {
        switch row.kind {
        case .snapshotFailed:
            guard let task = row.taskID else { return }
            await run(on: row.id, command: .retrySnapshot, subject: task) { try await self.api.retrySnapshot(taskID: task, key: $0) }
        case .buildUnavailable:
            guard let id = items[row.id]?.actionID else { return }
            await run(on: row.id, command: .retryBuild, subject: id) { try await self.api.retryBuild(actionID: id, key: $0) }
        case .deployFailed:
            guard let id = items[row.id]?.actionID else { return }
            await run(on: row.id, command: .retryDeploy, subject: id) { try await self.api.retryDeploy(actionID: id, key: $0) }
        // A teardown a Waive or a Cancel asked for, asked for again: the item
        // stays open until the helper reports it done.
        case .appChangeFailed:
            guard let id = items[row.id]?.actionID else { return }
            await run(on: row.id, command: .removeApp, subject: id) { try await self.api.removeApp(actionID: id, key: $0) }
        default: return
        }
    }

    private func runAgain(_ row: NeedsYouRow) async {
        guard let check = row.checkID else { return }
        await command(on: row.id, name: "rerun") { key in
            _ = try await self.api.rerunCheck(checkID: check, key: key).completedResult()
        }
    }

    private func allowAnotherTry(_ row: NeedsYouRow) async {
        guard let task = row.taskID else { return }
        await command(on: row.id, name: "allow") { key in
            _ = try await self.api.allowAnotherRound(taskID: task, key: key).completedResult()
        }
    }

    /// Sign in again: asks the helper to open the provider's sign-in, shows
    /// that it is waiting for the owner, follows the request to its end, and
    /// reads again (MA-17).
    private func signInAgain(_ row: NeedsYouRow) async {
        guard let credential = row.credentialID else { return }
        let provider = names.provider(of: credential)
        await command(on: row.id, name: "signin", reads: false) { key in
            let outcome = try await self.api.signInAgain(credentialID: credential, key: key)
            _ = try outcome.completedResult()
            guard let requestID = outcome.helperRequestID else { return }
            self.keys["signin-\(row.id)"] = nil
            try await self.followSignInRequest(requestID, rowID: row.id, credentialID: credential, provider: provider)
        }
        await load()
    }

    func followSignInRequest(_ requestID: UUID, rowID: UUID, credentialID: UUID, provider: Provider?) async throws {
        waitingForSignIn.insert(rowID)
        waitingProviders[rowID] = provider
        signInCodeCredentials[rowID] = credentialID
        defer {
            waitingForSignIn.remove(rowID)
            waitingProviders[rowID] = nil
            signInCodeWaiting.remove(rowID)
            signInCodeCredentials[rowID] = nil
            discardSignInCodeInput(for: rowID)
        }
        let follower = HelperRequestFollower(api: api, timing: timing)
        if let request = try await follower.follow(
            requestID, giveUpAfter: timing.giveUpAfter,
            update: { [weak self] update in
                self?.applySignInProgress(update, rowID: rowID, provider: provider)
            }
        ), !request.succeeded {
            failures[rowID] = CredentialsCopy.failureLine(for: request, provider: provider ?? tables.defaultProvider)
        }
    }

    private func applySignInProgress(_ request: HelperRequest, rowID: UUID, provider: Provider?) {
        let waiting = request.progress.last(where: { $0.check == .signedIn })?.state == .waitingForSignIn
            || (request.progress.last(where: { $0.state == .waitingForSignIn })?.check == .signedIn)
        if waiting, let provider, tables.readsSignInCodeFromTerminal(provider) {
            signInCodeWaiting.insert(rowID)
        } else {
            signInCodeWaiting.remove(rowID)
            discardSignInCodeInput(for: rowID)
        }
    }

    /// Verify, on a token that stopped working: runs the token's check again,
    /// follows the request to its end and reads again. A token found working
    /// closes the item (FR-065).
    private func verifyToken(_ row: NeedsYouRow) async {
        guard let credential = row.credentialID else { return }
        let provider = names.provider(of: credential).map(ProviderNames.name) ?? NeedsYouCopy.itsProvider.text
        await command(on: row.id, name: "verify", reads: false) { key in
            let outcome = try await self.api.verifyCredential(credentialID: credential, key: key)
            _ = try outcome.completedResult()
            guard let requestID = outcome.helperRequestID else { return }
            self.keys["verify-\(row.id)"] = nil
            self.verifying.insert(row.id)
            defer { self.verifying.remove(row.id) }
            let follower = HelperRequestFollower(api: self.api, timing: self.timing)
            if let request = try await follower.follow(requestID, giveUpAfter: self.timing.giveUpAfter),
               !request.succeeded {
                self.failures[row.id] = AddTokenCopy.verifyFailureLine(for: request.failedCheck?.failure, provider: provider)
            }
        }
        await load()
    }

    /// Runs one command on a row: busy while it is out, its key kept until the
    /// server answered, and its failure kept as a plain line.
    private func command(
        on id: UUID, name: String, reads: Bool = true, _ send: (IdempotencyKey) async throws -> Void
    ) async {
        let slot = "\(name)-\(id)"
        let key = keys[slot] ?? IdempotencyKey()
        keys[slot] = key
        busy.insert(id)
        failures[id] = nil
        defer { busy.remove(id) }
        do {
            try await send(key)
            keys[slot] = nil
            if reads { await load() }
        } catch is CancellationError {
            return
        } catch {
            if CommandKey.wasAnswered(error) { keys[slot] = nil }
            failures[id] = ShellCopy.sentence(for: error).text
        }
    }
}
