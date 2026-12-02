import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

@Suite("Workspace export erasure against the API", .enabled(
    if: ProcessInfo.processInfo.environment["LEVERAGE_E2E_EXPORT_ERASURE"] == "1"))
struct WorkspaceExportErasureIntegrationTests {
    @Test("FR-136 erases task and chat content from the real workspace and both written exports")
    func workspaceExportErasure() async throws {
        let baseURL = try OwnerAppIntegrationFixture.apiURL()
        let owner = try await OwnerAppIntegrationFixture.freshOwner(email: "export-erasure@example.invalid")
        let agent = try await promptAgent(owner: owner, at: baseURL)
        let taskTitle = "Erase the lantern fixture"
        let taskDetails = "Private lantern fixture details"
        let workReference = "https://example.invalid/lantern-fixture"
        let taskOpening = "Owner task mention about the lantern fixture"
        let taskReply = "Agent task mention reply about the lantern fixture"
        let ordinaryComment = "Another private lantern fixture comment"
        let chatOpening = "Erase this chat message about the lantern fixture"
        let retainedTitle = "Keep the orchard sibling"
        let retainedDetails = "Retained orchard fixture details"
        let retainedChat = "Keep this separate chat message"
        let task = try await addTask(owner: owner, AddTaskRequest(
            title: taskTitle, details: taskDetails, workReference: workReference, state: .ideas))
        let retained = try await addTask(owner: owner, AddTaskRequest(
            title: retainedTitle, details: retainedDetails, state: .ideas))

        let delegateName = "Silent orchard delegate"
        let delegateReceipt = try await owner.connectSeat(
            ConnectSeatRequest(name: delegateName, role: .builder, provider: .claude), key: IdempotencyKey())
        let delegate = try #require(try delegateReceipt.completedResult()).seatID
        _ = try await owner.setDelegate(taskID: retained, seatID: delegate, key: IdempotencyKey()).completedResult()
        _ = try await owner.cancelTask(taskID: retained, key: IdempotencyKey()).completedResult()
        let labelName = "Orchard review label"
        let labelReceipt = try await owner.createLabel(.init(name: labelName, colour: .green), key: IdempotencyKey())
        let label = try #require(try labelReceipt.completedResult()).labelID
        let viewName = "Orchard review"
        let filters = ViewFilters(agentIDs: [delegate], delegateSeatIDs: [nil], labelIDs: [label])
        let saved = try await owner.saveView(
            .init(name: viewName, position: 3, filters: filters, layout: .list, grouping: .agent, sorting: .priority),
            key: IdempotencyKey())
        let viewID = try #require(try saved.completedResult()).viewID

        let comment = try await owner.addComment(taskID: task, .init(text: taskOpening, mentionedSeatIDs: [agent.id]),
                                                 key: IdempotencyKey())
        let taskMentionIDs = try #require(try comment.completedResult()).mentionIDs
        let taskMention = try #require(taskMentionIDs.first)
        let taskAttempt = try await start(agent.client, mention: taskMention)
        _ = try await agent.client.replyToMention(
            mentionID: taskMention, .init(attemptID: taskAttempt, text: taskReply), key: IdempotencyKey()).completedResult()
        _ = try await owner.addComment(taskID: task, .init(text: ordinaryComment), key: IdempotencyKey()).completedResult()

        let doomedChat = try await owner.postChatMessage(
            .init(text: chatOpening, taskID: task, mentionedSeatIDs: [agent.id]), key: IdempotencyKey())
        let doomed = try #require(try doomedChat.completedResult())
        let chatMention = try #require(doomed.mentionIDs.first)
        let chatAttempt = try await start(agent.client, mention: chatMention)
        let keptChat = try await owner.postChatMessage(.init(text: retainedChat, taskID: task), key: IdempotencyKey())
        let kept = try #require(try keptChat.completedResult())

        let beforeChat = try await owner.ownerChat(before: nil)
        let opening = try #require(beforeChat.messages.first { $0.id == doomed.messageID })
        #expect(opening.message.text == chatOpening)
        #expect(opening.message.attachedTask?.title == taskTitle)
        #expect(opening.mentions.first?.state == .started)

        let directories = try TemporaryFolder(prefix: "leverage-export-erasure")
        defer { directories.remove() }
        let job = WorkspaceExportJob(api: owner)
        let before = try await job.run(into: directories.folder("before"))
        let taskText = [taskTitle, taskDetails, workReference, taskOpening, taskReply, ordinaryComment]
        let retainedText = [retainedTitle, retainedDetails, retainedChat, delegateName, viewName]
        try checkFiles(before, include: taskText + retainedText + [chatOpening, labelName], exclude: [])
        let beforeJSON = try readJSON(before)
        #expect(beforeJSON.formatVersion == 2)
        #expect(beforeJSON.views?.first { $0.view.id == viewID }?.missingLabelIDs == [])
        #expect(Set(beforeJSON.tasks.map(\.id)) == [task.contractString, retained.contractString])
        #expect(beforeJSON.deletedTasks == 0)

        _ = try await owner.deleteChatMessage(messageID: doomed.messageID, key: IdempotencyKey()).completedResult()
        let rejected = try await agent.client.replyToMention(
            mentionID: chatMention, .init(attemptID: chatAttempt, text: "A late chat reply"), key: IdempotencyKey())
        #expect(rejected.refusal?.code == .invalidState)
        _ = try await owner.cancelTask(taskID: task, key: IdempotencyKey()).completedResult()
        _ = try await owner.deleteTaskContent(taskID: task, key: IdempotencyKey()).completedResult()

        let afterChat = try await owner.ownerChat(before: nil)
        let erasedOpening = try #require(afterChat.messages.first { $0.id == doomed.messageID })
        #expect(erasedOpening.message.text == nil && erasedOpening.message.deletedAt != nil)
        #expect(erasedOpening.mentions.first?.state == .withdrawn)
        let attachment = try #require(afterChat.messages.first { $0.id == kept.messageID })
        #expect(attachment.message.text == retainedChat)
        #expect(attachment.message.attachedTask == ChatTask(title: "a deleted task", state: .cancelled))
        #expect(try await owner.task(id: task).comments.isEmpty)

        _ = try await owner.removeSeat(seatID: delegate, key: IdempotencyKey()).completedResult()
        _ = try await owner.removeLabel(id: label, key: IdempotencyKey()).completedResult()
        let after = try await job.run(into: directories.folder("after"))
        try checkFiles(after, include: retainedText, exclude: taskText + [chatOpening, "A late chat reply", labelName])
        let afterJSON = try readJSON(after)
        #expect(afterJSON.tasks.map(\.id) == [retained.contractString])
        #expect(afterJSON.deletedTasks == 1)
        #expect(afterJSON.tasks.first?.delegateSeatID == delegate.contractString)
        #expect(afterJSON.tasks.first?.delegateName == delegateName)
        #expect(afterJSON.formatVersion == 2)
        let exportedView = try #require(afterJSON.views?.first { $0.view.id == viewID })
        #expect(exportedView.missingLabelIDs == [label])
        #expect(exportedView.filterAgents?.map(\.name) == [delegateName])
        #expect(exportedView.filterAgents?.map(\.id) == [delegate.contractString])
        let markdown = try String(contentsOf: after.appending(path: WorkspaceExportWriter.markdownName), encoding: .utf8)
        #expect(markdown.contains("Agents: \(delegateName)"))
        #expect(markdown.contains("Delegate: No delegate"))
        #expect(markdown.contains("Removed labels: \(label.contractString)"))
    }

    private func promptAgent(owner: OwnerClient, at url: URL) async throws -> (id: UUID, client: AgentClient) {
        let seat = try await owner.connectSeat(
            ConnectSeatRequest(name: "Export erasure fixture builder", role: .builder, provider: .claude),
            key: IdempotencyKey())
        let seatID = try #require(try seat.completedResult()).seatID
        let prompt = try await owner.issueLandingPrompt(seatID: seatID, connection: .http, key: IdempotencyKey())
        guard case .shown(let issued)? = try prompt.completedResult() else { throw FixtureError.missingPrompt }
        let client = AgentClient(baseURL: url, seatToken: issued.seatToken)
        _ = try await client.declareCapabilities(.init([.mention]), key: IdempotencyKey()).completedResult()
        return (seatID, client)
    }

    private func addTask(owner: OwnerClient, _ request: AddTaskRequest) async throws -> UUID {
        let result = try await owner.addTask(request, key: IdempotencyKey())
        return try #require(try result.completedResult()).taskID
    }

    private func start(_ agent: AgentClient, mention: UUID) async throws -> UUID {
        let result = try await agent.startMention(mentionID: mention, key: IdempotencyKey())
        return try #require(try result.completedResult()).attemptID
    }

    private func checkFiles(_ folder: URL, include: [String], exclude: [String]) throws {
        for filename in [WorkspaceExportWriter.jsonName, WorkspaceExportWriter.markdownName] {
            let text = try String(contentsOf: folder.appendingPathComponent(filename), encoding: .utf8)
            for value in include { #expect(text.contains(value), "missing in \(filename): \(value)") }
            for value in exclude { #expect(!text.contains(value), "retained in \(filename): \(value)") }
        }
    }

    private func readJSON(_ folder: URL) throws -> WorkspaceExport {
        let data = try Data(contentsOf: folder.appendingPathComponent(WorkspaceExportWriter.jsonName))
        return try JSONDecoder().decode(WorkspaceExport.self, from: data)
    }

    private enum FixtureError: Error { case missingPrompt }
}
