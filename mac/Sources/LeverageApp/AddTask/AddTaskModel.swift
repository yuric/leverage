import Foundation
import LeverageKit
import Observation

extension AddTaskModel {
    /// The kinds the form offers for an action: never Deploy a live app,
    /// which only a deployable Imaginarium entry adds and Add task refuses
    /// (FR-170), unless the action already is one, so that editing a
    /// contract keeps it.
    nonisolated static func offeredKinds(keeping current: ActionKind) -> [ActionKind] {
        let offered = ActionKind.allCases.filter { $0 != .deploy }
        return offered.contains(current) ? offered : offered + [current]
    }
}

struct AddTaskProjectChoice: Equatable, Identifiable {
    let id: UUID?
    let name: String
}

/// The Add task form: Save task sends Add task and then Complete contract, each
/// under its own key (MA-13, SM-4).
///
/// A key is kept while its command has not been answered, so pressing Save task
/// again sends the same command and a repeat writes nothing twice; it is dropped
/// when the form changes, because the server refuses one key with two bodies. If
/// Add task worked and Complete contract did not, the task is in Backlog: the
/// next press sends only Complete contract, to that task (MA-16).
@MainActor
@Observable
final class AddTaskModel {
    enum State: Equatable, Sendable {
        case editing
        case saving
        case saved
        case failed(ShellCopy)
    }

    private(set) var state: State = .editing

    private(set) var draft = ContractDraft() {
        didSet {
            guard draft != oldValue else { return }
            sending.forgetKeys()
        }
    }

    var tags: [TagDraft] {
        get { draft.tags }
        set { draft.tags = newValue }
    }

    var selectedLabelIDs: Set<UUID> {
        get { Set(draft.labelIDs) }
        set {
            guard canChooseLabels, newValue.count <= SetTaskLabelsRequest.limit else { return }
            draft.labelIDs = newValue.sorted { $0.contractString < $1.contractString }
        }
    }

    var prompt = "" {
        didSet {
            guard prompt != oldValue else { return }
            syncDraftText()
        }
    }
    var customTitle = "" {
        didSet {
            guard customTitle != oldValue else { return }
            syncDraftText()
        }
    }

    var title: String {
        get { draft.title }
        set { customTitle = newValue }
    }
    var details: String {
        get { draft.details }
        set { prompt = newValue }
    }
    var criteriaText: String {
        get { draft.criteriaText }
        set { draft.criteriaText = newValue }
    }
    var priority: Priority {
        get { draft.priority }
        set { draft.priority = newValue }
    }
    var workReference: String {
        get { draft.workReference }
        set {
            workReferenceSource = .owner
            draft.workReference = newValue
        }
    }

    @ObservationIgnored let api: any OwnerAPI
    @ObservationIgnored private let outcome: @MainActor (StaticString) -> Void
    @ObservationIgnored private let onSaved: @MainActor () -> Void
    /// The keys Save task and Save as an idea keep between presses, and the
    /// task Add task created (LeverageKit's `AddTaskSave`).
    @ObservationIgnored private var sending = AddTaskSave()
    private var createdTaskID: UUID? { sending.createdTaskID }
    @ObservationIgnored private var rulesRead = false

    /// The keys of the two shipped rules the form's words follow.
    private static let acceptanceCriteriaKey = "acceptance_criteria"
    private static let providerRuleKey = "different_provider_review"

    private(set) var acceptanceCriteriaRuleOn = false
    private(set) var providerRuleOn = false
    /// Whether the server accepts new Wait tags (FR-222), read with the rules.
    private(set) var waitTagsOffered = false

    private var selectedProjectID: UUID?
    @ObservationIgnored private var projects: [Project] = []

    private enum WorkReferenceSource {
        case empty, project, owner
    }

    @ObservationIgnored private var workReferenceSource: WorkReferenceSource = .empty

    var projectID: UUID? {
        get { selectedProjectID }
        set {
            guard canChooseProject, newValue != selectedProjectID else { return }
            selectedProjectID = newValue
            sending.forgetAddKeys()
            if workReferenceSource == .project || workReference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                fillProjectWorkReference()
            }
        }
    }

    var actions: [OutwardActionDraft] {
        get { draft.actions }
        set { draft.actions = newValue }
    }

    init(api: any OwnerAPI, boardFilter: BoardFilter = BoardFilter(),
         outcome: @escaping @MainActor (StaticString) -> Void = { _ in }, onSaved: @escaping @MainActor () -> Void) {
        self.api = api
        self.outcome = outcome
        self.onSaved = onSaved
        selectedProjectID = boardFilter.projectID
    }

    /// After Add task creates the Backlog task, a retry only completes its contract.
    var canChooseProject: Bool { !isBusy && state != .saved && createdTaskID == nil }
    var canChooseLabels: Bool { canChooseProject }

    /// A project selected on the board can be known before its metadata arrives.
    func updateProjects(_ projects: [Project]) {
        self.projects = projects
        if canChooseProject, selectedProjectID != nil, workReferenceSource == .empty {
            fillProjectWorkReference()
        }
    }

    private func fillProjectWorkReference() {
        let project = projects.first { $0.id == selectedProjectID && $0.contentDeletedAt == nil }
        let reference = project?.latestWorkReference ?? ""
        let isEmpty = reference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        draft.workReference = isEmpty ? "" : reference
        workReferenceSource = isEmpty ? .empty : .project
    }

    func projectChoices(_ projects: [Project]) -> [AddTaskProjectChoice] {
        var choices = [AddTaskProjectChoice(id: nil, name: AddTaskCopy.noProject.text)]
        choices += projects.map { AddTaskProjectChoice(id: $0.id, name: ProjectsCopy.projectName($0)) }
        if let projectID, !projects.contains(where: { $0.id == projectID }) {
            choices.append(AddTaskProjectChoice(id: projectID, name: BoardCopy.selectedProject.text))
        }
        return choices
    }

    func selectedProjectName(in projects: [Project]) -> String {
        projectChoices(projects).first { $0.id == selectedProjectID }?.name ?? AddTaskCopy.noProject.text
    }

    static func priorityCopy(for priority: Priority) -> AddTaskCopy {
        switch priority {
        case .low: .priorityLow
        case .normal: .priorityNormal
        case .high: .priorityHigh
        }
    }

    var priorityCopy: AddTaskCopy { Self.priorityCopy(for: priority) }

    var readyBannerCopy: AddTaskCopy { providerRuleOn ? .readyBannerProviderRule : .readyBanner }

    var hasTypedCriteria: Bool { draft.hasTypedCriteria }

    var hasAdvancedCustomizations: Bool {
        !customTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || draft.hasTypedCriteria
            || !draft.actions.isEmpty
            || !draft.labelIDs.isEmpty
            || !draft.tags.isEmpty
    }

    var workReferenceBadge: String? {
        let trimmed = workReference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let display: String
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty {
            let last = url.lastPathComponent
            if !last.isEmpty, last != "/", "\(host)/\(last)".count <= 28 {
                display = "\(host)/\(last)"
            } else {
                display = host
            }
        } else {
            let name = URL(fileURLWithPath: trimmed).lastPathComponent
            display = (!name.isEmpty && name != "/" && name != "~") ? name : trimmed
        }
        guard display.count > 28 else { return display }
        return String(display.prefix(27)) + "…"
    }

    func addAction() {
        actions.append(OutwardActionDraft())
    }

    func removeAction(id: UUID) {
        actions.removeAll { $0.id == id }
    }

    var hasIncompleteActions: Bool { draft.hasIncompleteActions }

    var isBusy: Bool { state == .saving }

    /// Whether the form is ready to save.
    var canSave: Bool {
        !isBusy && state != .saved && draft.isComplete
    }

    /// The failure line, if the last try did not work.
    var failure: ShellCopy? {
        if case .failed(let copy) = state { copy } else { nil }
    }

    /// The task was added to Backlog but its contract was not sent.
    var savedWithoutContract: Bool {
        if case .failed = state { createdTaskID != nil } else { false }
    }

    /// Whether Save as an idea is on: there is a title, nothing is being sent,
    /// and Save task has not already added this task to Backlog.
    var canSaveAsIdea: Bool { canSave && createdTaskID == nil }

    /// Reads the rules once when the form opens, for its hint and its footnote
    /// (RM-3). The words are a nicety: a list that cannot be read leaves them as
    /// milestone 2 had them, and the form works all the same.
    func loadRules() async {
        guard !rulesRead else { return }
        rulesRead = true
        guard let list = try? await api.listRules() else { return }
        acceptanceCriteriaRuleOn = list.rules.contains { $0.rule.key == Self.acceptanceCriteriaKey && $0.rule.enabled }
        providerRuleOn = list.rules.contains { $0.rule.key == Self.providerRuleKey && $0.rule.enabled }
        agentActionsEnabled = list.agentActionsEnabled == true
        waitTagsOffered = list.waitTagsOffered
    }

    /// Whether the server's agent actions switch is on, from the rules read;
    /// only then may the form add or change an action's condition (FR-210).
    private(set) var agentActionsEnabled = false

    /// The line under the criteria: while the acceptance-criteria rule is on it
    /// says an empty task waits in Backlog (RD-27).
    var criteriaHint: AddTaskCopy { acceptanceCriteriaRuleOn ? .criteriaHintRuleOn : .criteriaHint }

    /// The line under the form: while the provider rule is on it says another
    /// provider reviews (RD-27).
    var footnote: AddTaskCopy { providerRuleOn ? .footnoteProviderRule : .footnote }

    /// Whether the criteria typed would be left out of an idea (HM-48).
    var ideaDropsCriteria: Bool { draft.hasTypedCriteria }

    /// Save as an idea: Add task alone, into Ideas (HM-48).
    func saveAsIdea() async {
        guard canSaveAsIdea else { return }
        state = .saving
        outcome("task.start")
        let sent = draft
        var sending = self.sending
        do {
            try await sending.saveAsIdea(sent, projectID: projectID, api: api)
            keep(sending, after: sent)
            state = .saved
            outcome("task.idea")
            onSaved()
        } catch {
            keep(sending, after: sent)
            state = .failed(ShellCopy.sentence(for: error))
            outcome(savedWithoutContract ? "task.partial" : "task.failed")
        }
    }

    /// Sends Add task and then Complete contract.
    func save() async {
        guard canSave else { return }
        state = .saving
        outcome("task.start")
        let sent = draft
        var sending = self.sending
        do {
            try await sending.save(sent, projectID: projectID, api: api)
            keep(sending, after: sent)
            state = .saved
            outcome("task.saved")
            onSaved()
        } catch {
            keep(sending, after: sent)
            state = .failed(ShellCopy.sentence(for: error))
            outcome(savedWithoutContract ? "task.partial" : "task.failed")
        }
    }

    /// Keeps what the press sent, its keys and the created task, unless the
    /// form changed meanwhile: then the keys go, as they do on any change.
    private func keep(_ progress: AddTaskSave, after draftSent: ContractDraft) {
        var kept = progress
        if draft != draftSent { kept.forgetKeys() }
        sending = kept
    }

    private func syncDraftText() {
        let resolved = TaskPromptText.resolve(prompt: prompt, customTitle: customTitle)
        var updated = draft
        updated.title = resolved.title
        updated.details = resolved.details
        if updated != draft {
            draft = updated
        }
    }
}
