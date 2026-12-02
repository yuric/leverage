import Foundation
import LeverageKit

/// The Analytics screen's answers, made from the contract's own examples
/// (api/contract/openapi.json), changed where a test needs it. SwiftPM takes
/// no resources from outside mac/, so the file is found from this one's path.
enum AnalyticsFixtures {
    static let losAngeles = TimeZone(identifier: "America/Los_Angeles")!
    static let usEnglish = Locale(identifier: "en_US")
    static let task = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    static let seat = UUID(uuidString: "00000000-0000-4000-8000-000000000003")!
    static let rule = UUID(uuidString: "00000000-0000-4000-8000-000000000004")!

    nonisolated(unsafe) private static let openAPI: [String: Any] = {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("api/contract/openapi.json")
        do {
            let data = try Data(contentsOf: file)
            return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        } catch {
            fatalError("cannot read api/contract/openapi.json: \(error)")
        }
    }()

    /// The first example of a component, as plain JSON objects.
    static func example(_ component: String) -> [String: Any] {
        let schemas = (openAPI["components"] as? [String: Any])?["schemas"] as? [String: Any]
        let examples = (schemas?[component] as? [String: Any])?["examples"] as? [Any]
        guard let first = examples?.first as? [String: Any] else { fatalError("no example of \(component)") }
        return first
    }

    /// A change to the example: the value at a path of keys and indexes.
    struct Change {
        let path: [Any]
        let value: Any

        init(_ path: Any..., to value: Any) {
            self.path = path
            self.value = value
        }
    }

    static func figures(_ changes: [Change] = []) throws -> Analytics {
        try decode(Analytics.self, from: example("Analytics"), changes)
    }

    static func taskList(_ changes: [Change] = []) throws -> AnalyticsTaskList {
        try decode(AnalyticsTaskList.self, from: example("AnalyticsTaskList"), changes)
    }

    /// The example with the edge cases the screen must show: a removed agent
    /// and rule, deleted content, an empty median, and no ceiling.
    static var edges: [Change] { [
        Change("throughput", "time_to_done", to: ["count": 0, "median_seconds": NSNull(), "p90_seconds": NSNull()]),
        Change("agents", "seats", 0, "seat", "removed", to: true),
        Change("reviews", "by_reviewer", 0, "seat", "removed", to: true),
        Change("rule_checks", "rules", 0, "rule", "removed", to: true),
        Change("criteria", "top_criteria", 0, "task", "title", to: NSNull()),
        Change("criteria", "top_criteria", 0, "task", "content_deleted", to: true),
        Change("criteria", "top_criteria", 0, "text", to: NSNull()),
        Change("spend", "top_tasks", 0, "task", "title", to: NSNull()),
        Change("spend", "top_tasks", 0, "task", "content_deleted", to: true),
        Change("interruptions", "recovery", "ceiling_seconds", to: NSNull()),
        Change("interruptions", "recovery", "above_ceiling", to: NSNull()),
    ] }

    private static func decode<Model: Decodable>(
        _ type: Model.Type, from example: [String: Any], _ changes: [Change]
    ) throws -> Model {
        var root: Any = example
        for change in changes { root = set(root, change.path[...], change.value) }
        let data = try JSONSerialization.data(withJSONObject: root)
        return try LeverageJSON.decoder().decode(Model.self, from: data)
    }

    private static func set(_ node: Any, _ path: ArraySlice<Any>, _ value: Any) -> Any {
        guard let head = path.first else { return value }
        if let key = head as? String, var object = node as? [String: Any] {
            object[key] = set(object[key] ?? NSNull(), path.dropFirst(), value)
            return object
        }
        if let index = head as? Int, var array = node as? [Any], array.indices.contains(index) {
            array[index] = set(array[index], path.dropFirst(), value)
            return array
        }
        fatalError("no \(head) in the example")
    }
}
