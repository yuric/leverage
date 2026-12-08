import Foundation
import LeverageKit
import Observation

/// The contract editor of a task that already has a contract: the same form as
/// Add task, filled in with the task's own words (HM-49, HE-25).
///
/// Save sends Edit contract. Save and send to agents sends it and then Complete
/// contract, as the form does for a new task. Criteria the owner leaves as they
/// were are sent with their text untouched, so the server keeps them with what
/// has passed (HE-25); the independent review keeps the words it has.
///
/// A key is kept while its command has not been answered, so pressing the button
/// again sends the same command; it is dropped when the form changes, because the
/// server refuses one key with two bodies. If the edit worked and Complete
/// contract did not, the next press sends only Complete contract.
@MainActor
@Observable
final class EditContractModel {
    enum State: Equatable, Sendable {
        case editing
        case saving
        case saved
        case failed(ShellCopy)
        /// The server refused with a reason the owner can act on.
        case refused(String)
    }

    private(set) var state: State = .editing

    var draft: ContractDraft {
        didSet {
            guard draft != oldValue else { return }
            editKey = nil
            completeKey = nil
            edited = false
        }
    }

    let binding: SolutionBinding?
    private(set) var hasSuggestedContract = false
    let taskID: UUID
    var projectID: UUID? { page.task.projectID }
    /// What Save does, said first from a state where an agent may be at work (HM-49).
    let warning: AddTaskCopy?

    @ObservationIgnored private let page: TaskPage
    @ObservationIgnored let api: any OwnerAPI
    @ObservationIgnored private let onSaved: @MainActor () -> Void
    @ObservationIgnored private var editKey: IdempotencyKey?
    @ObservationIgnored private var completeKey: IdempotencyKey?
    /// The edit worked for this form; only Complete contract is left to send.
    @ObservationIgnored private var edited = false

    init(page: TaskPage, api: any OwnerAPI, binding: SolutionBinding? = nil, onSaved: @escaping @MainActor () -> Void) {
        self.binding = binding
        taskID = page.task.id
        self.page = page
        self.api = api
        self.onSaved = onSaved
        // An agent stops only where one holds the task: a builder in Working,
        // a reviewer on an In review task's open review. Ready has no holder.
        let reviewerHolds = page.reviews.contains { $0.reviewerSeatID != nil && $0.verdict == nil }
        switch page.task.state {
        case .working: warning = .editWarning
        case .inReview: warning = reviewerHolds ? .editWarning : .editWarningNoAgent
        case .ready: warning = .editWarningNoAgent
        default: warning = nil
        }

        var filled = ContractDraft()
        filled.tags = (page.tags ?? []).map(TagDraft.init)
        filled.title = page.task.title
        filled.details = page.task.details ?? ""
        filled.workReference = page.task.workReference ?? ""
        filled.priority = page.task.priority
        filled.fillCriteria(from: page.criteria)
        if let value = binding?.shownValues["contract"],
           let data = try? LeverageJSON.encoder().encode(value),
           let suggested = try? LeverageJSON.decoder().decode(CompleteContractRequest.self, from: data) {
            hasSuggestedContract = true
            filled.actions = suggested.actions.map { OutwardActionDraft(kind: $0.kind, description: $0.description) }
            filled.minimumStrength = suggested.minimumStrengthRank.map(String.init) ?? ""
            filled.spendingLimit = suggested.budgetCap?.formatted(
                .number.grouping(.never).precision(.fractionLength(0...6)).locale(.current)) ?? ""
            filled.title = suggested.title
            filled.details = suggested.details ?? ""
            filled.workReference = suggested.workReference ?? ""
            filled.fillCriteria(from: suggested.criteria)
        }
        draft = filled
    }

    var allowsBlockedTag: Bool { TagDraft.allowsBlocked(page.task.state) }
    var allowsWaitTag: Bool { TagDraft.allowsWait(page) }

    /// The kinds the picker of a tag in the form offers; its own kind stays one.
    func kindChoices(for tag: TagDraft) -> [TagKind] {
        TagDraft.kindChoices(
            current: tag.input.kind, namesTask: tag.title != nil, allowsBlocked: allowsBlockedTag, allowsWait: allowsWaitTag)
    }

    /// The kinds offered for a tag about to be added.
    func newTagKindChoices(namingTask: Bool) -> [TagKind] {
        TagDraft.kindChoices(current: nil, namesTask: namingTask, allowsBlocked: allowsBlockedTag, allowsWait: allowsWaitTag)
    }

    var isBusy: Bool { state == .saving }

    /// Whether the buttons are on: there is a title and nothing is being sent.
    var canSave: Bool {
        guard !isBusy, state != .saved, !draft.trimmedTitle.isEmpty else { return false }
        guard hasSuggestedContract else { return true }
        return !draft.reviewCriterionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !draft.actions.contains { $0.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            && (draft.spendingLimit.isEmpty || SpendingAmount.parse(draft.spendingLimit, locale: .current, fractionDigits: 6) != nil)
            && (draft.minimumStrength.isEmpty || Int(draft.minimumStrength).map { $0 >= 0 } == true)
    }

    /// The failure line, if the last try did not work.
    var failure: ShellCopy? {
        if case .failed(let copy) = state { copy } else { nil }
    }

    /// The line that says why the last try did not work: the server's reason
    /// when it refused with one, otherwise the plain sentence for the error.
    var failureLine: String? {
        switch state {
        case .failed(let copy): copy.text
        case .refused(let reason): reason
        default: nil
        }
    }

    /// The edit was saved but the task was not sent to agents.
    var savedWithoutSending: Bool {
        switch state {
        case .failed, .refused: edited
        default: false
        }
    }

    /// Save: Edit contract alone.
    func save() async { await send(thenComplete: false) }

    /// Save and send to agents: Edit contract, then Complete contract.
    func saveAndSend() async { await send(thenComplete: true) }

    private func send(thenComplete: Bool) async {
        guard canSave else { return }
        state = .saving
        var request = page.retainingContractFields(in: draft.completeRequest())
        if hasSuggestedContract {
            let edited = draft.completeRequest()
            request = CompleteContractRequest(
                title: edited.title, details: edited.details, criteria: edited.criteria, actions: edited.actions,
                minimumStrengthRank: Int(draft.minimumStrength),
                budgetCap: SpendingAmount.parse(draft.spendingLimit, locale: .current, fractionDigits: 6),
                workReference: edited.workReference)
        }
        let initialTags = (page.tags ?? []).map(TagDraft.init)
        if draft.tags != initialTags { request.tags = draft.tags.map(\.input) }
        request.binding = binding
        do {
            if !edited, binding?.choice != .completeContract {
                let key = editKey ?? IdempotencyKey()
                editKey = key
                _ = try await api.editContract(taskID: taskID, request, key: key).completedResult()
                edited = true
            }
            if binding?.choice == .completeContract || (thenComplete && binding == nil) {
                if edited { request.tags = nil }
                let key = completeKey ?? IdempotencyKey()
                completeKey = key
                try await api.completeContract(taskID: taskID, request, key: key).acceptedWhilePending()
            }
            state = .saved
            onSaved()
        } catch LeverageClientError.refused(let refusal)
            where refusal.code == .invalidState && !(refusal.reason ?? "").isEmpty {
            state = .refused(refusal.reason ?? "")
        } catch {
            state = .failed(ShellCopy.sentence(for: error))
        }
    }
}
