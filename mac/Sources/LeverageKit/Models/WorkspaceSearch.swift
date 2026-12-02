/// The named destinations returned by the owner's command menu search (FR-146).
public struct WorkspaceSearch: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case task, project, view, label, agent, screen, action
    }

    public struct Result: Codable, Equatable, Sendable {
        public let kind: Kind
        public let id: String
        public let name: String

        public init(kind: Kind, id: String, name: String) {
            self.kind = kind
            self.id = id
            self.name = name
        }
    }

    public let results: [Result]

    public init(results: [Result]) {
        self.results = results
    }
}
