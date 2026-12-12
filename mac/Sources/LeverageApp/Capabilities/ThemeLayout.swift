import SwiftUI

/// Only compiled-in interactions can be linked from a theme (FR-005).
struct ThemeLayout: Equatable, Sendable {
    enum Navigation: String, Sendable { case bar, rail }
    var navigation: Navigation?
    var expandableRows = false
    var compactRows = false
    var solidRows = false
    var agentGlobe = false
    var floatingChat = false
}

extension EnvironmentValues {
    @Entry var themeLayout = ThemeLayout()
}

/// Resolve each link independently. A bad optional link must not prevent a
/// folder opening or mask a second declaration of the same capability.
struct ThemeLinks: Decodable, Equatable, Sendable {
    private(set) var layout = ThemeLayout()
    private(set) var skipped = false

    init(from decoder: Decoder) throws {
        guard var links = try? decoder.unkeyedContainer() else { skipped = true; return }
        var unique: [String: [String: Option]] = [:]
        var duplicates: Set<String> = []
        while !links.isAtEnd {
            let link = try links.superDecoder()
            guard var fields = try? [String: Option](from: link),
                  case .text(let id) = fields.removeValue(forKey: "id") else {
                skipped = true
                continue
            }
            if unique.updateValue(fields, forKey: id) != nil { duplicates.insert(id) }
        }
        for (id, var fields) in unique {
            guard !duplicates.contains(id), fields.removeValue(forKey: "version") == .number(1) else {
                skipped = true
                continue
            }
            switch id {
            case "floating-navigation":
                guard case .text(let style) = fields["style"], fields.count == 1,
                      let navigation = ThemeLayout.Navigation(rawValue: style) else {
                    skipped = true
                    continue
                }
                layout.navigation = navigation
            case "agent-globe" where fields.isEmpty:
                layout.agentGlobe = true
            case "floating-chat" where fields.isEmpty:
                layout.floatingChat = true
            case "expandable-task-rows":
                guard fields.count == 2,
                      case .text(let density) = fields["density"], ["compact", "regular"].contains(density),
                      case .text(let surface) = fields["surface"], ["solid", "glass"].contains(surface) else {
                    skipped = true
                    continue
                }
                layout.expandableRows = true
                layout.compactRows = density == "compact"
                layout.solidRows = surface == "solid"
            default:
                skipped = true
            }
        }
    }

    private enum Option: Decodable, Equatable {
        case text(String), number(Int), invalid
        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let string = try? value.decode(String.self) { self = .text(string) }
            else if let number = try? value.decode(Int.self) { self = .number(number) }
            else { self = .invalid }
        }
    }
}
