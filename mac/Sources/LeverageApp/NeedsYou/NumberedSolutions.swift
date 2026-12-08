import Foundation
import LeverageKit

/// The snapshot captured by the button, shortcut, or text field. In particular,
/// saving an editor never looks up its item by its new list position or revision.
struct NumberedPick: Identifiable, Equatable {
    let row: NeedsYouRow
    let solution: InboxSolution
    var id: UUID { row.id }
    var mention: OwnerMentionEntry? {
        guard let id = solution.shownValues["mention_id"]?.stringValue.flatMap(UUID.init(uuidString:)) else { return nil }
        return row.item?.mentions.first { $0.id == id }
    }
    var binding: SolutionBinding? {
        row.item?.revision.map {
            SolutionBinding(itemID: row.id, revision: $0, choice: solution.choice, shownValues: solution.shownValues)
        }
    }
}

extension InboxSolution {
    var attributedReason: String? {
        guard recommended, let reason else { return nil }
        return AgentReasonCopy.attributed(reason, to: NeedsYouCopy.orchestratorSource.text)
    }
}

/// The criteria selector of a Return for rework solution: the task's build
/// criteria, with those the solution recommends selected. Needs you and the
/// Live app card both open it.
struct ReworkSelection: Equatable {
    let criteria: [Criterion]
    var selected: Set<UUID>

    init(page: TaskPage, binding: SolutionBinding) {
        criteria = page.criteria.filter { $0.kind == .build }
        selected = Set(binding.shownValues["criterion_ids"]?.arrayValue?.compactMap {
            $0.stringValue.flatMap(UUID.init(uuidString:))
        } ?? [])
    }

    init(criteria: [Criterion], selected: Set<UUID>) {
        self.criteria = criteria
        self.selected = selected
    }

    /// The selected criteria, in the task's order, as Return for rework sends them.
    var selectedIDs: [UUID] { criteria.map(\.id).filter(selected.contains) }

    var criterionIDs: JSONValue { .array(selectedIDs.map { .string($0.contractString) }) }
}

struct OtherSolutionDraft {
    let pick: NumberedPick
    var sourceID: UUID?
    var text = ""
}

extension NeedsYouModel {
    func numberedRow(displayed row: NeedsYouRow?, focused id: UUID?, number: Int) -> NeedsYouRow? {
        guard let row, row.id == id, number > 0, row.solutions.indices.contains(number - 1),
              rows.contains(where: { $0.id == row.id }) else { return nil }
        return row
    }

    func pick(number: Int, on row: NeedsYouRow, sourceID: UUID? = nil) async {
        guard number > 0, row.solutions.indices.contains(number - 1), !isBusy(row.id),
              solutionEditor == nil, openingSolution == nil else { return }
        let pick = NumberedPick(row: row, solution: row.solutions[number - 1])
        if pick.solution.choice == .other {
            focusOther(on: row, sourceID: sourceID)
            return
        }
        if let due = row.localPayment {
            guard let current = rows.first(where: { $0.id == row.id }),
                  current.localPayment == due, current.localNotes == row.localNotes else { stale(row); return }
            if pick.solution.choice == .updatePaymentMethod { openPaymentUpdate() }
            if pick.solution.choice == .openSubscription { openSubscription() }
            return
        }
        guard let binding = pick.binding, let item = row.item else { return }
        failures[row.id] = nil
        switch binding.choice {
        case .openTask, .openAgents:
            await navigate(binding, from: row)
        case .editContract, .completeContract, .returnForRework:
            guard let page = await pageForEditor(pick) else { return }
            if binding.choice == .returnForRework {
                let selection = ReworkSelection(page: page, binding: binding)
                solutionCriteria = selection.criteria
                selectedSolutionCriteria = selection.selected
            } else {
                contractEditor = EditContractModel(page: page, api: api, binding: binding) { [weak self] in
                    self?.dismissSolution()
                    Task { await self?.load() }
                }
            }
            solutionEditor = pick
        case .waive, .markDone:
            if item.actionIDs.count > 1 {
                guard let page = await pageForEditor(pick) else { return }
                selectableActions = page.actions.filter {
                    item.actionIDs.contains($0.id) && ($0.state == .approved || $0.state == .started)
                }
                solutionEditor = pick
            } else { await submit(pick) }
        case .raiseCap, .changeBudget:
            if binding.choice == .raiseCap {
                guard let page = await pageForEditor(pick) else { return }
                solutionCapFloor = max(page.task.budgetCap ?? 0, page.task.spent)
            }
            let key = binding.choice == .raiseCap ? "budget_cap" : "budget"
            solutionText = binding.shownValues[key]?.numberValue?.formatted(
                .number.grouping(.never).precision(.fractionLength(2...6)).locale(locale)) ?? ""
            solutionEditor = pick
        case .reply:
            guard pick.mention != nil else { return }
            solutionText = ""
            solutionEditor = pick
        case .overrideOnce, .connectSeat, .cancel, .turnRuleOff, .remove:
            solutionText = binding.shownValues["reason"]?.stringValue ?? ""
            solutionEditor = pick
        default:
            await submit(pick)
        }
    }

    private func pageForEditor(_ pick: NumberedPick) async -> TaskPage? {
        guard let id = pick.row.taskID else { return nil }
        openingSolution = pick.id
        busy.insert(pick.id)
        defer {
            busy.remove(pick.id)
            openingSolution = nil
        }
        do { return try await api.task(id: id) }
        catch { failures[pick.id] = ShellCopy.sentence(for: error).text; return nil }
    }

    func focusOther(on row: NeedsYouRow, sourceID: UUID?) {
        guard let other = row.solutions.first(where: { $0.choice == .other }) else { return }
        if let draft = otherDrafts[row.id], !draft.text.isEmpty {
            otherDrafts[row.id]?.sourceID = sourceID
        } else {
            otherDrafts[row.id] = OtherSolutionDraft(pick: NumberedPick(row: row, solution: other), sourceID: sourceID)
        }
        otherSourceID = sourceID
        otherFocus = row.id
    }

    func typeOther(_ text: String, on row: NeedsYouRow, sourceID: UUID? = nil) {
        if otherDrafts[row.id] == nil || otherDrafts[row.id]?.sourceID != sourceID {
            focusOther(on: row, sourceID: sourceID)
        }
        otherDrafts[row.id]?.text = text
    }

    func otherCanSubmit(_ id: UUID) -> Bool {
        guard let draft = otherDrafts[id] else { return false }
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !isBusy(id) && !text.isEmpty && text.count <= 4_000
    }

    func submitOther(on id: UUID, settles: Bool = false) async {
        guard let draft = otherDrafts[id] else { return }
        await submitOther(draft, settles: settles)
    }

    func submitOther(_ draft: OtherSolutionDraft, settles: Bool = false) async {
        let id = draft.pick.id
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isBusy(id), !text.isEmpty, text.count <= 4_000 else { return }
        if let due = draft.pick.row.localPayment {
            do {
                try saveLocalNote(due, draft.pick.row.localNotes.count, text)
                otherDrafts[id] = nil
                failures[id] = nil
            } catch {
                failures[id] = ShellCopy.sentence(for: error).text
                if case LeverageClientError.refused(let refusal) = error, refusal.code == .invalidState {
                    otherDrafts[id] = nil
                    unavailableSolution = draft.pick.row.heading
                }
            }
            return
        }
        await submit(draft.pick, enteredText: text, settles: settles)
    }

    func dismissSolution() {
        solutionEditor = nil
        contractEditor = nil
        solutionText = ""
        solutionCapFloor = nil
        solutionCriteria = []
        selectedSolutionCriteria = []
        selectableActions = []
    }

    var canConfirmSolution: Bool {
        guard let pick = solutionEditor, !isBusy(pick.id) else { return false }
        let text = solutionText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch pick.solution.choice {
        case .reply: return !text.isEmpty && text.unicodeScalars.count <= AddCommentRequest.textLimit
        case .overrideOnce: return !text.isEmpty
        case .raiseCap: return enteredSolutionCap(text) != nil
        case .changeBudget: return text.isEmpty || SpendingAmount.parse(text, locale: locale, fractionDigits: 6) != nil
        default: return true
        }
    }

    var solutionCapInvalid: Bool {
        let text = solutionText.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && enteredSolutionCap(text) == nil
    }

    private func enteredSolutionCap(_ text: String) -> Decimal? {
        guard let floor = solutionCapFloor, let amount = SpendingAmount.parse(text, locale: locale, fractionDigits: 6),
              amount > floor else { return nil }
        return amount
    }

    func confirmSolution(actionID: UUID? = nil) async {
        guard canConfirmSolution, let pick = solutionEditor else { return }
        await submit(pick, enteredText: solutionText.trimmingCharacters(in: .whitespacesAndNewlines), actionID: actionID)
    }

    func openContextTask(_ row: NeedsYouRow) async {
        guard row.taskID != nil, let revision = row.item?.revision else { return }
        let binding = SolutionBinding(itemID: row.id, revision: revision, choice: .openTask, shownValues: [:])
        await navigate(binding, from: row)
    }

    private func navigate(_ binding: SolutionBinding, from row: NeedsYouRow) async {
        guard !isBusy(row.id) else { return }
        busy.insert(row.id)
        failures[row.id] = nil
        defer { busy.remove(row.id) }
        do {
            let destination = try await api.inboxNavigation(binding)
            switch destination.screen {
            case .agents: openAgents()
            case .task: if let task = destination.taskID { openTask(task, false) }
            }
        } catch {
            failures[row.id] = ShellCopy.sentence(for: error).text
            if case LeverageClientError.refused(let refusal) = error, refusal.code == .invalidState {
                unavailableSolution = row.heading
            }
        }
    }

    private func stale(_ row: NeedsYouRow) {
        unavailableSolution = row.heading
        failures[row.id] = ShellCopy.sentence(for: LeverageClientError.refused(
            Refusal(code: .invalidState, ruleID: nil, reason: nil))).text
    }

    private func submit(_ pick: NumberedPick, enteredText: String = "", settles: Bool = false, actionID: UUID? = nil) async {
        let id = pick.id
        guard !isBusy(id), let item = pick.row.item, var binding = pick.binding else { return }
        let choice = binding.choice
        if choice == .other {
            binding.shownValues[item.kind == .questionPassedOn ? "answer" : "text"] = .string(enteredText)
            if item.kind == .accessRequest { binding.shownValues["settles"] = .bool(settles) }
        }
        guard let command = solutionCommand(
            for: item, binding: binding, enteredText: enteredText, settles: settles, actionID: actionID) else {
            stale(pick.row)
            return
        }
        busy.insert(id)
        failures[id] = nil
        defer { busy.remove(id) }
        let key = solutionKeys[command] ?? IdempotencyKey()
        solutionKeys[command] = key
        do {
            let outcome = try await api.submitSolution(command, key: key)
            if command.operation == .draftContract { try outcome.acceptedWhilePending() }
            else { _ = try outcome.completedResult() }
            solutionKeys[command] = nil
            if command.operation == .addTaskComment { commentedItems.insert(id) }
            if choice == .other { otherDrafts[id] = nil }
            if solutionEditor?.id == id { dismissSolution() }
            if let credential = pick.row.credentialID {
                if choice == .remove { try? await helper?.send(.forget(credentialID: credential)) }
                if let request = outcome.helperRequestID, choice == .verify || choice == .signInAgain {
                    await followCredentialChoice(choice, id: id, credential: credential, request: request)
                }
            }
            await load()
        } catch {
            if CommandKey.wasAnswered(error) { solutionKeys[command] = nil }
            if case LeverageClientError.refused(let refusal) = error, refusal.code == .invalidState {
                if choice == .raiseCap, let reason = refusal.reason {
                    failures[id] = reason
                    return
                }
                if choice == .other { otherDrafts[id] = nil }
                if solutionEditor?.id == id { dismissSolution() }
                await load()
                if !rows.contains(where: { $0.id == id }) { unavailableSolution = pick.row.heading }
            }
            failures[id] = ShellCopy.sentence(for: error).text
        }
    }

    private func followCredentialChoice(_ choice: InboxChoice, id: UUID, credential: UUID, request: UUID) async {
        let provider = names.provider(of: credential) ?? ProviderTables.generated.defaultProvider
        if choice == .verify { verifying.insert(id) }
        else { waitingForSignIn.insert(id); waitingProviders[id] = provider }
        defer { verifying.remove(id); waitingForSignIn.remove(id); waitingProviders[id] = nil }
        do {
            if let result = try await HelperRequestFollower(api: api, timing: timing)
                .follow(request, giveUpAfter: timing.giveUpAfter), !result.succeeded {
                if choice == .verify {
                    failures[id] = AddTokenCopy.verifyFailureLine(for: result.failedCheck?.failure, provider: ProviderNames.name(provider))
                } else {
                    failures[id] = CredentialsCopy.failureLine(for: result, provider: provider)
                }
            }
        } catch { failures[id] = ShellCopy.sentence(for: error).text }
    }

    /// Maps each numbered option to the same contract operation its individual screen uses.
    private func solutionCommand(
        for item: InboxItem, binding: SolutionBinding, enteredText: String, settles: Bool, actionID: UUID?
    ) -> InboxSolutionCommand? {
        let shown = binding.shownValues
        func command(_ op: ContractOperation, _ id: UUID?, _ fields: [String: JSONValue] = [:],
                     request: UUID? = nil) -> InboxSolutionCommand? {
            id.map { InboxSolutionCommand(op, id: $0, requestID: request, fields: fields, binding: binding) }
        }
        let task = item.aboutKind == .task ? item.aboutID : nil
        let request = item.facts["access_request_id"]?.stringValue.flatMap(UUID.init(uuidString:))
        let action = actionID ?? item.actionID ?? (item.actionIDs.count == 1 ? item.actionIDs.first : nil)
        switch binding.choice {
        case .reply, .dismiss:
            guard let mention = shown["mention_id"]?.stringValue.flatMap(UUID.init(uuidString:)),
                  item.mentions.contains(where: { $0.id == mention }) else { return nil }
            return binding.choice == .reply
                ? command(.replyToAgentMention, mention, ["text": .string(enteredText)])
                : command(.dismissAgentMention, mention)
        case .other where item.kind == .questionPassedOn:
            return command(.answerQuestion, item.questionID, ["answer": .string(enteredText)])
        case .markAccessGranted where item.kind == .accessRequest,
             .saveResponse where item.kind == .accessRequest,
             .other where item.kind == .accessRequest:
            guard let request, let text = shown["text"] ?? shown["note"] else { return nil }
            if binding.choice == .markAccessGranted || settles {
                return command(.grantAccess, task, ["note": text, "access_request_id": .string(request.contractString)])
            }
            return command(.saveAccessResponse, task, ["text": text], request: request)
        case .other:
            return command(task == nil ? .addInboxNote : .addTaskComment, task ?? item.id, ["text": .string(enteredText)])
        case .answer:
            guard let answer = shown["answer"] ?? shown["text"] else { return nil }
            return command(.answerQuestion, item.questionID, ["answer": answer])
        case .tryAgain where item.kind == .snapshotFailed: return command(.retrySnapshot, task)
        case .tryAgain where item.kind == .buildUnavailable: return command(.retryBuild, action)
        case .tryAgain where item.kind == .deployFailed: return command(.retryDeploy, action)
        case .tryAgain where item.kind == .appChangeFailed: return command(.removeApp, action)
        case .approve: return command(.approveAction, action)
        case .stop: return command(.stopAction, action)
        case .waive: return command(.waiveAction, action)
        case .markDone: return command(.markActionDone, action)
        case .removeWait: return command(.removeWait, task)
        case .offerAgain: return command(.offerTaskAgain, task)
        case .allowAnotherRound: return command(.allowAnotherRound, task)
        case .draftContract: return command(.draftContract, task)
        case .cancel: return command(.cancelTask, task)
        case .runAgain: return command(.rerunCheck, item.ruleCheckID)
        case .overrideOnce: return command(.overrideCheck, item.ruleCheckID, ["reason": .string(enteredText)])
        case .turnRuleOff: return command(.disableRule, NeedsYouWords.ruleID(of: item))
        case .raiseCap:
            guard let amount = enteredSolutionCap(enteredText) else { return nil }
            return command(.changeTaskCap, item.aboutID, ["budget_cap": .number(NSDecimalNumber(decimal: amount).doubleValue)])
        case .changeBudget:
            let amount = SpendingAmount.parse(enteredText, locale: locale, fractionDigits: 6)
            return command(.changeBudget, item.aboutID, ["budget": amount.map { .number(NSDecimalNumber(decimal: $0).doubleValue) } ?? .null])
        case .returnForRework:
            return command(.returnForRework, task, ["criterion_ids": ReworkSelection(
                criteria: solutionCriteria, selected: selectedSolutionCriteria).criterionIDs])
        case .resumeProject: return command(.resumeProject, item.aboutID)
        case .start: return command(.startSeat, item.aboutID)
        case .signInAgain: return command(.signInAgain, NeedsYouWords.credentialID(of: item))
        case .verify: return command(.verifyCredential, NeedsYouWords.credentialID(of: item))
        case .remove: return command(.removeCredential, NeedsYouWords.credentialID(of: item))
        default: return nil
        }
    }
}


extension ScreenContext {
    func pickInboxNumber(_ number: Int, displayed: NeedsYouRow?) -> Bool {
        guard navigator.place == .needsYou, needsYou.solutionEditor == nil,
              let row = needsYou.numberedRow(displayed: displayed, focused: navigator.openInboxID ?? navigator.selectedInboxID,
                                             number: number) else { return false }
        Task { await needsYou.pick(number: number, on: row) }
        return true
    }
}
