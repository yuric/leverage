import Foundation

extension OwnerClient {
    public func labels() async throws -> LabelsList {
        try await transport.read(.listLabels)
    }

    public func createLabel(_ request: LabelRequest, key: IdempotencyKey) async throws -> CommandOutcome<LabelCreated> {
        try await transport.command(.createLabel, body: request, key: key)
    }

    public func changeLabel(id: UUID, _ request: LabelRequest, key: IdempotencyKey) async throws -> PlainOutcome {
        try await transport.command(.changeLabel, path: ["id": id.contractString], body: request, key: key)
    }

    public func removeLabel(id: UUID, key: IdempotencyKey) async throws -> PlainOutcome {
        try await transport.command(.removeLabel, path: ["id": id.contractString], key: key)
    }

    public func setTaskLabels(taskID: UUID, labelIDs: [UUID], key: IdempotencyKey) async throws -> PlainOutcome {
        try await transport.command(.setTaskLabels, path: ["id": taskID.contractString],
                                    body: SetTaskLabelsRequest(labelIDs: labelIDs), key: key)
    }

    public func views() async throws -> ViewsList {
        try await transport.read(.listViews)
    }

    public func viewTasks(id: UUID) async throws -> ViewTasks {
        try await transport.read(.getViewTasks, path: ["id": id.contractString])
    }

    public func saveView(_ request: SaveViewRequest, key: IdempotencyKey) async throws -> CommandOutcome<ViewSaved> {
        try await transport.command(.saveView, body: request, key: key)
    }

    public func removeView(id: UUID, key: IdempotencyKey) async throws -> PlainOutcome {
        try await transport.command(.removeView, path: ["id": id.contractString], key: key)
    }
}
