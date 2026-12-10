import Foundation

/// What the owner typed into the form: the values of Add task and of
/// Complete contract, which sends the same values again (IN-20). Shared by the
/// Add task sheet and by the form on a Backlog task's page (MA-16). It holds no
/// SwiftUI, so that an end-to-end run builds its commands with the form's own
/// code (`AddTaskSave`).
public struct ContractDraft: Equatable, Sendable {
    /// The words of the independent review the form adds after the criteria
    /// the owner typed; the app's `AddTaskCopy.reviewCriterion` shows them.
    public static let reviewCriterion = "An independent reviewer agrees."

    public var title = ""
    public var details = ""
    /// The usual form has one build criterion per line. Retained criteria which
    /// cannot round-trip through that form each get a multiline field instead.
    private var lines = ""
    public var individualCriteria: [BuildCriterionField]?
    public var criteriaText: String {
        get { individualCriteria?.map(\.text).joined(separator: "\n") ?? lines }
        set {
            individualCriteria = nil
            lines = newValue
        }
    }

    public init() {}

    public mutating func fillCriteria(from saved: [Criterion]) {
        let ordered = saved.sorted { $0.position < $1.position }
        fillBuildCriteria(ordered.filter { $0.kind == .build }.map { BuildCriterionField(id: $0.id, text: $0.text) })
        reviewCriterionText = ordered.first { $0.kind == .review }?.text ?? Self.reviewCriterion
    }

    public mutating func fillCriteria(from suggested: [CriterionInput]) {
        fillBuildCriteria(suggested.filter { $0.kind == .build }.map { BuildCriterionField(text: $0.text) })
        if let review = suggested.first(where: { $0.kind == .review }) { reviewCriterionText = review.text }
    }

    private mutating func fillBuildCriteria(_ fields: [BuildCriterionField]) {
        let texts = fields.map(\.text)
        criteriaText = texts.joined(separator: "\n")
        if lineCriteria != texts {
            lines = ""
            individualCriteria = fields
        }
    }

    private var lineCriteria: [String] {
        lines.split(whereSeparator: \.isNewline).compactMap { Self.nonEmpty(String($0)) }
    }

    private var buildCriteria: [String] {
        individualCriteria?.map(\.text).filter { Self.nonEmpty($0) != nil } ?? lineCriteria
    }
    public var tags: [TagDraft] = []
    public var labelIDs: [UUID] = []
    public var actions: [OutwardActionDraft] = []
    public var minimumStrength = ""
    public var spendingLimit = ""
    public var priority: Priority = .normal
    public var workReference = ""
    /// The words of the independent review. A task that has one keeps its own
    /// words when the owner changes the task (HM-49).
    public var reviewCriterionText = ContractDraft.reviewCriterion

    public var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Whether an outward action has no description yet.
    public var hasIncompleteActions: Bool {
        actions.contains { $0.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Whether Save task may send it: a title, and every action described.
    public var isComplete: Bool { !trimmedTitle.isEmpty && !hasIncompleteActions }

    /// Preserve the original formatting, including in details folded on upgrade.
    private var detailsInput: String? { Self.nonEmpty(details) == nil ? nil : details }

    private static func nonEmpty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The criteria the owner typed, then the independent review, which is
    /// always last (the server asks the client for it; trace 09).
    public var criteria: [CriterionInput] {
        let typed = buildCriteria.map { CriterionInput(text: $0, kind: .build) }
        return typed + [CriterionInput(text: reviewCriterionText, kind: .review)]
    }

    private var actionInputs: [ActionInput] {
        actions.map(\.input)
    }

    /// Add task: keep the details even if Complete contract has yet to run.
    /// Criteria go with Complete contract.
    public func addRequest(projectID: UUID?, state: TaskState = .backlog) -> AddTaskRequest {
        var request = AddTaskRequest(
            title: trimmedTitle, details: detailsInput, actions: actions.isEmpty ? nil : actionInputs,
            projectID: projectID, priority: priority, workReference: Self.nonEmpty(workReference), state: state,
            labelIDs: labelIDs.isEmpty ? nil : labelIDs)
        request.tags = tags.isEmpty ? nil : tags.map(\.input)
        return request
    }

    /// Save as an idea: Add task alone, into Ideas. It keeps the details
    /// and leaves the criteria out, which are the contract's and go with
    /// Complete contract after Move to Backlog (HM-48).
    public func ideaRequest(projectID: UUID?) -> AddTaskRequest {
        addRequest(projectID: projectID, state: .ideas)
    }

    /// Whether the owner typed criteria, which an idea does not keep.
    public var hasTypedCriteria: Bool {
        !buildCriteria.isEmpty
    }

    /// Complete contract: every field, the form's values sent again.
    public func completeRequest() -> CompleteContractRequest {
        CompleteContractRequest(
            title: trimmedTitle, details: detailsInput, criteria: criteria,
            actions: actionInputs, workReference: Self.nonEmpty(workReference))
    }
}

public struct BuildCriterionField: Equatable, Identifiable, Sendable {
    public let id: UUID
    public var text: String

    public init(id: UUID = UUID(), text: String) {
        self.id = id
        self.text = text
    }
}

public struct OutwardActionDraft: Equatable, Identifiable, Sendable {
    public let id = UUID()
    /// The existing action this is, sent back so the server keeps its row and
    /// who added it (FR-211); nil for an action typed in the form.
    public var actionID: UUID?
    public var kind: ActionKind = .publish
    public var description = ""
    /// The advisory condition (FR-212); empty when there is none.
    public var condition = ""
    /// The agent that added the existing action this is, with the kind and
    /// description it had (FR-211); nil for an action the owner wrote.
    public var agentMark: AgentActionMark?

    /// Whether the edit changed the kind or description of an action an agent
    /// added: the server then replaces it with an action of the owner's
    /// (FR-211), which the approval policy may approve.
    public var losesAgentMark: Bool {
        guard let agentMark else { return false }
        return kind != agentMark.kind || description != agentMark.description
    }

    /// The longest condition the server takes.
    public static let conditionLimit = 500

    public init(
        kind: ActionKind = .publish, description: String = "", actionID: UUID? = nil, condition: String = ""
    ) {
        self.kind = kind
        self.description = description
        self.actionID = actionID
        self.condition = condition
    }

    public init(_ input: ActionInput) {
        self.init(kind: input.kind, description: input.description, actionID: input.id, condition: input.condition ?? "")
    }

    /// What is sent: the condition trimmed and cut to the limit, nil when empty.
    var input: ActionInput {
        let trimmed = condition.trimmingCharacters(in: .whitespacesAndNewlines)
        return ActionInput(
            kind: kind, description: description, id: actionID,
            condition: trimmed.isEmpty ? nil : String(trimmed.prefix(Self.conditionLimit)))
    }
}

/// Who added an existing action, and the kind and description that keep the
/// mark (FR-211).
public struct AgentActionMark: Equatable, Sendable {
    public let seatID: UUID
    public let kind: ActionKind
    public let description: String

    public init(seatID: UUID, kind: ActionKind, description: String) {
        self.seatID = seatID
        self.kind = kind
        self.description = description
    }
}

/// A Blocked or Warning tag as the form holds it, with what the form shows.
public struct TagDraft: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var input: ContractTag
    public let title: String?
    public let statement: String?

    public init(kind: TagKind, statement: String) {
        id = UUID()
        input = ContractTag(kind: kind, statement: statement)
        title = nil
        self.statement = statement
    }

    public init(kind: TagKind, taskID: UUID, title: String) {
        id = UUID()
        input = ContractTag(kind: kind, targetTaskID: taskID)
        self.title = title
        statement = nil
    }

    public init(_ entry: OwnerTaskTag) {
        id = entry.id
        input = ContractTag(keeping: entry.tag)
        title = entry.relatedTask?.title
        statement = entry.tag.statement
    }

    public static func allowsBlocked(_ state: TaskState) -> Bool {
        [.ideas, .backlog, .ready, .working].contains(state)
    }

    /// Whether the editors offer the Wait kind for a new tag or a change: the
    /// server offers it and the task is in Ideas, Backlog or Ready with no
    /// holder (FR-222). Open Wait tags that already exist show either way.
    public static func allowsWait(_ page: TaskPage) -> Bool {
        page.waitTagsOffered && [.ideas, .backlog, .ready].contains(page.task.state) && page.task.holderSeatID == nil
    }

    /// The kinds a picker offers for a tag of `current` kind (nil for a new
    /// tag). A tag's own kind always stays a choice, so a Wait tag that exists
    /// is never hidden; Wait is offered otherwise only for a tag that names a task.
    public static func kindChoices(
        current: TagKind?, namesTask: Bool, allowsBlocked: Bool, allowsWait: Bool
    ) -> [TagKind] {
        var kinds: [TagKind] = [.warning]
        if allowsBlocked || current == .blocked { kinds.append(.blocked) }
        if current == .wait || (allowsWait && namesTask) { kinds.append(.wait) }
        return kinds
    }
}

extension CommandOutcome {
    /// Whether the server took the command: completed, or still waiting for the
    /// checks of a rule, which is not a failure (RD-27). A refusal throws.
    public func acceptedWhilePending() throws {
        if outcome == .pending { return }
        _ = try completedResult()
    }
}

/// What Save task and Save as an idea send, and the keys they keep between
/// presses (MA-13, SM-4, MA-16, HM-48). The Add task form drives it, and an
/// end-to-end run adds its task through it.
///
/// Save task sends Add task and then Complete contract, each under its own
/// key. A key is kept while its command has not been answered, so sending
/// again sends the same command and a repeat writes nothing twice; the form
/// drops the keys when it changes (`forgetKeys`), because the server refuses
/// one key with two bodies. If Add task worked and Complete contract did not,
/// the task is in Backlog: the next save sends only Complete contract, to
/// that task.
public struct AddTaskSave: Equatable, Sendable {
    public enum Failure: Error, Equatable, Sendable {
        /// The draft has no title, or an action has no description.
        case incomplete
    }

    public private(set) var addKey: IdempotencyKey?
    public private(set) var completeKey: IdempotencyKey?
    public private(set) var ideaKey: IdempotencyKey?
    /// The task Add task created, once it has answered.
    public private(set) var createdTaskID: UUID?

    public init() {}

    /// The form changed: no kept key may carry another body.
    public mutating func forgetKeys() {
        addKey = nil
        completeKey = nil
        ideaKey = nil
    }

    /// The project changed, which only Add task carries.
    public mutating func forgetAddKeys() {
        addKey = nil
        ideaKey = nil
    }

    /// Save task: Add task into Backlog unless it already answered, then
    /// Complete contract. Returns the task and Complete contract's answer,
    /// which is `pending` while a rule's check runs (RD-27). A refusal throws,
    /// and the keys sent so far are kept for the next try.
    @discardableResult
    public mutating func save(
        _ draft: ContractDraft, projectID: UUID?, api: any OwnerAPI
    ) async throws -> (taskID: UUID, contract: PlainOutcome) {
        guard draft.isComplete else { throw Failure.incomplete }
        if createdTaskID == nil {
            let key = addKey ?? IdempotencyKey()
            addKey = key
            let outcome = try await api.addTask(draft.addRequest(projectID: projectID), key: key)
            guard let created = try outcome.completedResult() else { throw LeverageClientError.invalidBody }
            createdTaskID = created.taskID
        }
        guard let taskID = createdTaskID else { throw LeverageClientError.invalidBody }
        let key = completeKey ?? IdempotencyKey()
        completeKey = key
        let contract = try await api.completeContract(taskID: taskID, draft.completeRequest(), key: key)
        try contract.acceptedWhilePending()
        return (taskID, contract)
    }

    /// Save as an idea: Add task alone, into Ideas (HM-48). Returns the task.
    @discardableResult
    public mutating func saveAsIdea(_ draft: ContractDraft, projectID: UUID?, api: any OwnerAPI) async throws -> UUID {
        guard draft.isComplete else { throw Failure.incomplete }
        let key = ideaKey ?? IdempotencyKey()
        ideaKey = key
        let outcome = try await api.addTask(draft.ideaRequest(projectID: projectID), key: key)
        guard let created = try outcome.completedResult() else { throw LeverageClientError.invalidBody }
        return created.taskID
    }
}

/// Derives a concise task title and full prompt details from a plain-English
/// prompt and an optional custom title.
public enum TaskPromptText {
    public static let titleLimit = 300
    public static let autoTitleLimit = 100
    public static let detailsLimit = 24_002

    public static func resolve(prompt: String, customTitle: String = "") -> (title: String, details: String) {
        let trimmedPrompt = normalize(prompt)
        let trimmedCustom = normalize(customTitle)
        if !trimmedCustom.isEmpty {
            let title = cap(collapseWhitespace(trimmedCustom), maxScalars: titleLimit)
            return (title: title, details: capDetails(trimmedPrompt))
        }
        guard !trimmedPrompt.isEmpty else {
            return (title: "", details: "")
        }
        let firstLine = trimmedPrompt
            .split(omittingEmptySubsequences: true, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        let stripped = stripLeadingMarkdownPrefix(firstLine)
        let collapsed = collapseWhitespace(stripped)
        let title = cap(autoTitle(collapsed), maxScalars: titleLimit)
        let boundedDetails = capDetails(trimmedPrompt)
        let details = boundedDetails == title ? "" : boundedDetails
        return (title: title, details: details)
    }

    /// Slices `text` on `Character` boundaries so its Unicode scalar count is
    /// at most `maxScalars`, without splitting a multi-scalar grapheme cluster.
    public static func boundedPrefix(_ text: String, maxScalars: Int) -> String {
        guard text.unicodeScalars.count > maxScalars else { return text }
        return String(text[..<cutEndIndex(in: text, maxScalars: maxScalars)])
    }

    private static func normalize(_ text: String) -> String {
        text.replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func capDetails(_ text: String) -> String {
        text.unicodeScalars.count > detailsLimit ? cap(text, maxScalars: detailsLimit, suffix: "…") : text
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).map(String.init).joined(separator: " ")
    }

    private static func stripLeadingMarkdownPrefix(_ line: String) -> String {
        let patterns = [
            #"^#{1,6}\s+"#,
            #"^>\s*"#,
            #"^[-*+]\s+"#,
            #"^\d{1,4}[.)]\s+"#,
        ]
        for pattern in patterns {
            if let range = line.range(of: pattern, options: .regularExpression) {
                let remainder = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                return remainder.isEmpty ? line : remainder
            }
        }
        return line
    }

    private static func autoTitle(_ collapsed: String) -> String {
        guard collapsed.unicodeScalars.count > autoTitleLimit else { return collapsed }
        if let sentence = sentencePrefix(in: collapsed, maxScalars: autoTitleLimit) {
            return sentence
        }
        return cap(collapsed, maxScalars: autoTitleLimit, suffix: "…")
    }

    private static func sentencePrefix(in text: String, maxScalars: Int) -> String? {
        let limit = cutEndIndex(in: text, maxScalars: maxScalars)
        var bestEnd: String.Index?
        var scalarsSoFar = 0
        var index = text.startIndex
        while index < limit {
            let next = text.index(after: index)
            scalarsSoFar += text[index..<next].unicodeScalars.count
            let ch = text[index]
            if (ch == "." || ch == "!" || ch == "?"),
               next < text.endIndex,
               text[next].isWhitespace,
               scalarsSoFar >= 12 {
                bestEnd = next
            }
            index = next
        }
        guard let bestEnd else { return nil }
        return String(text[..<bestEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cap(_ text: String, maxScalars: Int, suffix: String = "") -> String {
        guard text.unicodeScalars.count > maxScalars else { return text }
        let suffixScalars = suffix.unicodeScalars.count
        let budget = max(0, maxScalars - suffixScalars)
        guard budget > 0 else { return boundedPrefix(suffix, maxScalars: maxScalars) }
        let end = cutEndIndex(in: text, maxScalars: budget)
        var cut = String(text[..<end])
        let nextIsBoundary = end >= text.endIndex || text[end].isWhitespace
        if !nextIsBoundary, let lastSpace = cut.lastIndex(where: \.isWhitespace) {
            let trimmed = String(cut[..<lastSpace]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { cut = trimmed }
        } else {
            cut = cut.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return cut + suffix
    }

    private static func cutEndIndex(in text: String, maxScalars: Int) -> String.Index {
        guard maxScalars > 0 else { return text.startIndex }
        var count = 0
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(after: index)
            let charScalars = text[index..<next].unicodeScalars.count
            if count + charScalars > maxScalars { break }
            count += charScalars
            index = next
        }
        return index
    }
}
