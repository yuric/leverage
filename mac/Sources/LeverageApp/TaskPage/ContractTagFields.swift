import LeverageKit
import SwiftUI

struct TagDraft: Identifiable, Equatable, Sendable {
    let id: UUID
    var input: ContractTag
    let title: String?
    let statement: String?

    init(kind: TagKind, statement: String) {
        id = UUID()
        input = ContractTag(kind: kind, statement: statement)
        title = nil
        self.statement = statement
    }

    init(kind: TagKind, taskID: UUID, title: String) {
        id = UUID()
        input = ContractTag(kind: kind, targetTaskID: taskID)
        self.title = title
        statement = nil
    }

    init(_ entry: OwnerTaskTag) {
        id = entry.id
        input = ContractTag(keeping: entry.tag)
        title = entry.relatedTask?.title
        statement = entry.tag.statement
    }

    static func allowsBlocked(_ state: TaskState) -> Bool {
        [.ideas, .backlog, .ready, .working].contains(state)
    }
}

struct ContractTagFields: View {
    @Binding var tags: [TagDraft]
    let api: any OwnerAPI
    var taskID: UUID?
    var allowsBlocked = true

    var body: some View {
        FormField(label: TaskTagCopy.tags) {
            VStack(alignment: .leading) {
                ForEach($tags) { $tag in
                    HStack {
                        Text(verbatim: TaskTagCopy.label(kind: tag.input.kind, title: tag.title, statement: tag.statement))
                        Picker(TaskTagCopy.kind, selection: $tag.input.kind) {
                            if allowsBlocked || tag.input.kind == .blocked { Text(TaskTagCopy.blocked).tag(TagKind.blocked) }
                            Text(TaskTagCopy.warning).tag(TagKind.warning)
                        }
                        .accessibilityLabel(TaskTagCopy.change)
                        Button(TaskTagCopy.remove) { tags.removeAll { $0.id == tag.id } }
                            .accessibilityLabel(TaskTagCopy.remove)
                    }
                }
                if tags.count < 20 {
                    TagComposer(api: api, taskID: taskID, allowsBlocked: allowsBlocked) { tags.append($0) }
                }
            }
        }
    }
}

struct TagComposer: View {
    let api: any OwnerAPI
    let taskID: UUID?
    let allowsBlocked: Bool
    var clearsAfterAdding = true
    let add: (TagDraft) -> Void
    @State private var kind: TagKind = .warning
    @State private var namesTask = false
    @State private var text = ""
    @State private var selected: WorkspaceSearch.Result?
    @State private var results: [WorkspaceSearch.Result] = []
    @State private var searchStatus = ""

    var body: some View {
        VStack(alignment: .leading) {
            Picker(TaskTagCopy.kind, selection: $kind) {
                Text(TaskTagCopy.warning).tag(TagKind.warning)
                if allowsBlocked { Text(TaskTagCopy.blocked).tag(TagKind.blocked) }
            }.accessibilityLabel(TaskTagCopy.kind)
            Picker(TaskTagCopy.target, selection: $namesTask) {
                Text(TaskTagCopy.statement).tag(false)
                Text(TaskTagCopy.task).tag(true)
            }.pickerStyle(.segmented).accessibilityLabel(TaskTagCopy.target)
            TextField(namesTask ? TaskTagCopy.search : TaskTagCopy.statement, text: $text)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(namesTask ? TaskTagCopy.search : TaskTagCopy.statement)
                .onChange(of: text) { _, value in
                    if selected?.name != value { selected = nil }
                }
            if namesTask, selected == nil {
                ForEach(results, id: \.id) { result in
                    Button(result.name) {
                        selected = result
                        text = result.name
                    }.accessibilityLabel(result.name)
                }
                if !searchStatus.isEmpty { Text(verbatim: searchStatus) }
            }
            Button(TaskTagCopy.add) {
                guard let entry else { return }
                add(entry)
                if clearsAfterAdding { reset() }
            }.disabled(entry == nil).accessibilityLabel(TaskTagCopy.add)
        }
        .onChange(of: namesTask) { reset() }
        .onChange(of: allowsBlocked) { if !allowsBlocked { kind = .warning } }
        .task(id: namesTask ? text : "") { await search() }
    }

    private var entry: TagDraft? {
        if namesTask {
            guard let selected, selected.name == text, let id = UUID(uuidString: selected.id) else { return nil }
            return TagDraft(kind: kind, taskID: id, title: selected.name)
        }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.unicodeScalars.count <= 200 else { return nil }
        return TagDraft(kind: kind, statement: value)
    }

    private func reset() {
        selected = nil
        text = ""
        results = []
        searchStatus = ""
    }

    private func search() async {
        results = []
        searchStatus = ""
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard namesTask, selected == nil, !query.isEmpty else { return }
        do {
            try await Task.sleep(for: .milliseconds(120))
            let response = try await api.searchWorkspace(query: query)
            try Task.checkCancellation()
            results = response.results.filter { $0.kind == .task && UUID(uuidString: $0.id) != taskID }
            if results.isEmpty { searchStatus = TaskTagCopy.empty }
        } catch {
            if !Task.isCancelled { searchStatus = TaskTagCopy.searchFailed }
        }
    }
}
