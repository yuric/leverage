import Foundation

/// The published Imaginarium prompt catalog (FR-026 to FR-029).
public struct ImaginariumCatalog: Decodable, Equatable, Sendable {
    public let version: Int
    public let categories: [Category]
    public let entries: [Entry]

    public init(version: Int, categories: [Category], entries: [Entry]) {
        self.version = version
        self.categories = categories
        self.entries = entries
    }

    public struct Category: Decodable, Equatable, Sendable, Identifiable {
        public let id: String
        public let name: String

        public init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    /// A blank the owner fills in; the prompt names it as `{key}`.
    public struct Fill: Decodable, Equatable, Sendable {
        public let key: String
        public let label: String
        public let defaultValue: String

        public init(key: String, label: String, defaultValue: String) {
            self.key = key
            self.label = label
            self.defaultValue = defaultValue
        }

        enum CodingKeys: String, CodingKey {
            case key, label
            case defaultValue = "default"
        }
    }

    public enum Need: String, Decodable, Equatable, Sendable {
        case imageTool = "image_tool"
    }

    public struct Entry: Decodable, Equatable, Sendable, Identifiable {
        public let id: String
        public let category: String
        public let title: String
        public let description: String
        public let minutes: Int
        public let fills: [Fill]
        public let prompt: String
        public let doneWhen: [String]
        public let needs: [Need]
        /// The cover JPEG, represented as Base64 in JSON.
        public let image: Data

        public init(
            id: String, category: String, title: String, description: String, minutes: Int, fills: [Fill],
            prompt: String, doneWhen: [String], needs: [Need], image: Data
        ) {
            self.id = id
            self.category = category
            self.title = title
            self.description = description
            self.minutes = minutes
            self.fills = fills
            self.prompt = prompt
            self.doneWhen = doneWhen
            self.needs = needs
            self.image = image
        }

        enum CodingKeys: String, CodingKey {
            case id, category, title, description, minutes, fills, prompt, needs, image
            case doneWhen = "done_when"
        }
    }
}
