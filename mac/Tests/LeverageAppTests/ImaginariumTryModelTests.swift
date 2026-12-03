import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

@MainActor
@Suite("Imaginarium Try it")
struct ImaginariumTryModelTests {
    private let project = UUID()
    /// The home folder the model makes gallery task folders in.
    private let home: TemporaryFolder
    private let taskID = UUID()

    init() throws {
        home = try TemporaryFolder(prefix: "leverage-imaginarium-home")
    }

    private func makeModel(_ owner: FakeOwnerAPI = FakeOwnerAPI()) -> ImaginariumTryModel {
        ImaginariumTryModel(entry: ImaginariumFixtures.app, catalogVersion: 7, api: owner, home: home.url)
    }

    private func owner() -> FakeOwnerAPI {
        let api = FakeOwnerAPI()
        let id = taskID
        api.script {
            $0.addTask = { _, key in .completed(TaskCreatedResult(taskID: id), key: key.value, command: .addTask) }
            $0.completeContract = { _, _, key in .completed(nil, key: key.value, command: .completeContract) }
            $0.task = { taskID in
                TaskPage(task: TaskSummary(id: taskID, title: "Pocket to-do", state: .ready), reviewerSeatExists: true, asOfSeq: 1)
            }
        }
        return api
    }

    @Test func editingKeepsTheOwnersTextUntilTheyUndoIt() {
        let model = makeModel()
        #expect(model.prompt == "Build a to-do app styled like paper.")
        model.fills["look"] = "glass"
        #expect(model.prompt == "Build a to-do app styled like glass.")
        model.prompt = "My edited prompt."
        model.fills["look"] = "wood"
        #expect(model.prompt == "My edited prompt.")
        #expect(model.isEdited)
        model.undoEdits()
        #expect(model.prompt == "Build a to-do app styled like wood.")
        #expect(!model.isEdited)
    }

    @Test("Copy prompt copies the prompt as shown, sends nothing, and says Copied until the prompt changes (FR-037)")
    func copyPromptStaysOnThisMac() {
        let api = FakeOwnerAPI()
        let model = makeModel(api)
        let board = AgentFixtures.pasteboard()
        model.fills["look"] = "glass"
        #expect(!model.copied)

        model.copyPrompt(to: board.copy)

        #expect(board.copied.value == ["Build a to-do app styled like glass."])
        #expect(model.copied)
        #expect(api.calls.isEmpty)
        #expect(model.state == .editing)
        model.fills["look"] = "wood"
        #expect(!model.copied)
        model.copyPrompt(to: board.copy)
        model.prompt = "My edited prompt."
        #expect(!model.copied)
        model.copyPrompt(to: board.copy)
        #expect(board.copied.value.last == "My edited prompt.")
        #expect(model.copied)
    }

    @Test func ideasSavesThePromptAndCriteriaOnce() async throws {
        let api = owner()
        let model = makeModel(api)
        model.prompt = "Make a checklist.\n"
        await model.submit(.ideas, projectID: project)
        await model.submit(.ideas, projectID: project)
        let added = try api.call(at: 0)
        #expect(api.calls.map(\.operation) == [.addTask])
        #expect(added.body?["state"] == .string("ideas"))
        #expect(added.body?["details"] == .string("Make a checklist.\n"))
        #expect(added.body?["criteria"] == FakeCall.json(model.criteria))
        #expect(added.body?["imaginarium"]?["entry_id"] == .string("pocket-to-do"))
        #expect(added.body?["imaginarium"]?["catalog_version"] == FakeCall.json(7))
        #expect(model.criteria.last?.kind == .review)
        #expect(model.state == .saved(.ideas, reason: nil))
        #expect(model.savedProjectID == project)
    }

    @Test func readyCompletesTheStoredTaskAndKeepsItsKeysOnRetry() async throws {
        let api = owner()
        api.script { $0.completeContract = { _, _, _ in throw URLError(.timedOut) } }
        let model = makeModel(api)
        await model.submit(.ready, projectID: project)
        let first = try api.call(at: 1)
        api.script { $0.completeContract = { _, _, key in .completed(nil, key: key.value, command: .completeContract) } }
        await model.retry()
        #expect(api.calls.map(\.operation) == [.addTask, .completeContract, .completeContract, .getTask])
        #expect(first == (try api.call(at: 2)))
        #expect(first.body?["criteria"] == FakeCall.json(model.criteria))
        #expect((try api.call(at: 0)).body?["criteria"] == nil)
        #expect(model.state == .saved(.ready, reason: nil))
    }

    @Test("Send to Ready sends the catalog's checks as criteria and the prompt shown, unedited or edited, as details")
    func readySendsTheShownPromptAsDetails() async throws {
        let unedited = owner()
        let shown = makeModel(unedited)
        shown.fills["look"] = "glass"
        await shown.submit(.ready, projectID: project)
        #expect((try unedited.call(at: 0)).body?["details"] == .string("Build a to-do app styled like glass."))
        #expect((try unedited.call(at: 1)).body?["details"] == .string("Build a to-do app styled like glass."))
        #expect(shown.criteria.dropLast().map(\.text) == ImaginariumFixtures.app.doneWhen)
        #expect(shown.criteria.dropLast().allSatisfy { $0.kind == .build })
        #expect((try unedited.call(at: 1)).body?["criteria"] == FakeCall.json(shown.criteria))

        let edited = owner()
        let changed = makeModel(edited)
        changed.prompt = "My edited prompt."
        await changed.submit(.ready, projectID: project)
        #expect((try edited.call(at: 0)).body?["details"] == .string("My edited prompt."))
        #expect((try edited.call(at: 1)).body?["details"] == .string("My edited prompt."))
        #expect(changed.state == .saved(.ready, reason: nil))
    }

    /// The owner's answer of 2026-12-03 (FR-038): each gallery task sent to
    /// Ready builds in a new folder of its own, `~/Leverage/Imaginarium/<task>`.
    @Test("Send to Ready makes the task's own folder and sends it as the work reference (FR-038)")
    func readyBuildsInItsOwnImaginariumFolder() async throws {
        let api = owner()
        let model = makeModel(api)
        await model.submit(.ready, projectID: project)

        let reference = "~/Leverage/Imaginarium/\(taskID.uuidString.lowercased())"
        #expect((try api.call(at: 1)).body?["work_reference"] == .string(reference))
        #expect((try api.call(at: 0)).body?["work_reference"] == nil)
        var isFolder: ObjCBool = false
        let folder = home.url.appendingPathComponent(String(reference.dropFirst(2)))
        #expect(FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder) && isFolder.boolValue)
        #expect(model.state == .saved(.ready, reason: nil))
    }

    @Test("Save to Ideas makes no folder and sets no work reference")
    func ideasMakesNoFolder() async throws {
        let api = owner()
        await makeModel(api).submit(.ideas, projectID: project)
        #expect((try api.call(at: 0)).body?["work_reference"] == nil)
        #expect(!FileManager.default.fileExists(atPath: home.url.appendingPathComponent("Leverage").path))
    }

    @Test("a folder that cannot be made stops Send to Ready before Complete contract, and Try again sends it")
    func folderThatCannotBeMadeFailsTheSend() async throws {
        let api = owner()
        let blocker = home.url.appendingPathComponent("Leverage")
        try Data().write(to: blocker)
        let model = makeModel(api)
        await model.submit(.ready, projectID: project)
        #expect(api.calls.map(\.operation) == [.addTask])
        #expect(model.state == .failed(ImaginariumCopy.folderUnavailable.text))

        try FileManager.default.removeItem(at: blocker)
        await model.retry()
        #expect(api.calls.map(\.operation) == [.addTask, .completeContract, .getTask])
        #expect(model.state == .saved(.ready, reason: nil))
    }

    @Test func aCompletedRuleCheckCanLeaveTheTaskInBacklogWithItsReason() async {
        let api = owner()
        api.script {
            $0.completeContract = { _, _, key in .pending(key: key.value, command: .completeContract) }
            $0.command = { key in .completed(nil, key: key.value, command: .completeContract) }
            $0.task = { taskID in
                let rule = UUID()
                let at = Date()
                return TaskPage(
                    task: TaskSummary(id: taskID, title: "Pocket to-do", state: .backlog),
                    holds: [Hold(id: UUID(), taskID: taskID, reason: .contractIncomplete, ruleID: rule, openedAt: at)],
                    reviewerSeatExists: true, asOfSeq: 1,
                    ruleChecks: [RuleCheckRow(
                        id: UUID(), ruleID: rule, ruleName: "Specific details", ruleVersionID: UUID(),
                        version: 1, versionSavedAt: at, hook: .taskBeforeReady, momentName: "Before Ready", checker: .model,
                        result: .failed, reason: "Name the intended audience.")])
            }
        }
        let model = makeModel(api)
        await model.submit(.ready, projectID: project)
        #expect(model.state == .checking)
        await model.checkStatus()
        #expect(model.state == .saved(.backlog, reason: "Name the intended audience."))
    }

    @Test func rejectedAddLetsTheOwnerChangeThePrompt() async throws {
        let api = owner()
        api.script { $0.addTask = { _, _ in throw TransportError(code: .invalid, message: "Check these details.") } }
        let model = makeModel(api)
        await model.submit(.ideas, projectID: project)
        #expect(model.canEdit)
        let id = UUID()
        api.script { $0.addTask = { _, key in .completed(TaskCreatedResult(taskID: id), key: key.value, command: .addTask) } }
        model.prompt = "Simplify the prompt."
        await model.submit(.ideas, projectID: project)
        #expect((try api.call(at: 1)).body?["details"] == .string("Simplify the prompt."))
        #expect((try api.call(at: 0)).key != (try api.call(at: 1)).key)
        #expect(model.state == .saved(.ideas, reason: nil))
    }
}
