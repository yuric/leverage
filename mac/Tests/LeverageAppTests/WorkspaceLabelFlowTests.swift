import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

@MainActor
struct WorkspaceLabelFlowTests {
    @Test func addTaskWritesLabelsWithTheTaskAndDoesNotResendThemAfterAContractFailure() async throws {
        let owner = FakeOwnerAPI()
        let label = UUID()
        let task = UUID()
        let attempts = Locked(0)
        owner.script {
            $0.addTask = { _, key in .completed(.init(taskID: task), key: key.value, command: .addTask) }
            $0.completeContract = { id, _, key in
                #expect(id == task)
                if attempts.update({ $0 += 1; return $0 }) == 1 { throw URLError(.networkConnectionLost) }
                return .completed(nil, key: key.value, command: .completeContract)
            }
        }
        let model = AddTaskModel(api: owner, onSaved: {})
        model.title = "Review the mockups"
        model.selectedLabelIDs = [label]
        await model.save()
        #expect(!model.canChooseLabels)
        await model.save()
        let adds = owner.calls.filter { $0.operation == .addTask }
        try #require(adds.count == 1)
        #expect(adds[0].body?["label_ids"] == .array([.string(label.contractString)]))
        #expect(owner.calls.filter { $0.operation == .completeContract }.count == 2)
    }

    @Test func setLabelsIsBoundToTheTaskAndReusesTheSameRetryKeyFromItsCommandFlow() async throws {
        let owner = FakeOwnerAPI()
        let task = TaskScreenFixtures.summary(.ready)
        let label = WorkspaceLabel(id: UUID(), name: "Design", colour: .teal)
        let attempts = Locked(0)
        owner.script {
            $0.task = { _ in TaskPage(task: task, reviewerSeatExists: false, asOfSeq: 1) }
            $0.setTaskLabels = { id, labels, key in
                #expect(id == task.id && labels == [label.id])
                if attempts.update({ $0 += 1; return $0 }) == 1 { throw URLError(.networkConnectionLost) }
                return .completed(nil, key: key.value, command: .setTaskLabels)
            }
        }
        let model = TaskPageModel(taskID: task.id, api: owner, noteRead: { _ in })
        await model.load()
        #expect(model.allows(.setLabels))
        await model.perform(.setLabels)
        #expect(model.showsLabelPicker)
        #expect(!(await model.changeLabels(to: [label.id])))
        #expect(model.showsLabelPicker)
        #expect(await model.changeLabels(to: [label.id]))
        #expect(!model.showsLabelPicker)
        let writes = owner.calls.filter { $0.operation == .setTaskLabels }
        try #require(writes.count == 2)
        #expect(writes[0].key == writes[1].key)
        #expect(writes[1].path["id"] == task.id.contractString)
    }

    @Test func managementCreatesRecoloursAndRemovesTheChosenLabel() async throws {
        let owner = FakeOwnerAPI()
        let id = UUID()
        let labels = Locked<[WorkspaceLabel]>([])
        owner.script {
            $0.labels = { LabelsList(labels: labels.value) }
            $0.createLabel = { request, key in
                labels.value = [.init(id: id, name: request.name, colour: request.colour)]
                return .completed(.init(labelID: id), key: key.value, command: .createLabel)
            }
            $0.changeLabel = { labelID, request, key in
                #expect(labelID == id)
                labels.value = [.init(id: id, name: request.name, colour: request.colour)]
                return .completed(nil, key: key.value, command: .changeLabel)
            }
            $0.removeLabel = { labelID, key in
                #expect(labelID == id)
                labels.value = []
                return .completed(nil, key: key.value, command: .removeLabel)
            }
        }
        let model = WorkspaceLabelsModel(api: owner)
        #expect(await model.perform(.create(LabelRequest(name: "Design", colour: .blue))))
        #expect(model.labels.first?.name == "Design")
        #expect(await model.perform(.edit(id, LabelRequest(name: "Review", colour: .purple))))
        #expect(model.labels.first?.colour == .purple)
        #expect(await model.perform(.remove(id)))
        #expect(model.labels.isEmpty)
        #expect(owner.calls.filter { $0.operation.method == .post }.map(\.operation) == [.createLabel, .changeLabel, .removeLabel])
    }
}
