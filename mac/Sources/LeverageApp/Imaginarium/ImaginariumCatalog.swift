import Foundation
import LeverageKit

extension ImaginariumCatalog {
    /// The entries in `category` (all when nil) whose title, description or
    /// category name holds `search`, as the gallery's design matches them.
    func filteredEntries(category: String?, search: String) -> [Entry] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let names = Dictionary(categories.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return entries.filter { entry in
            (category == nil || category == entry.category) &&
                (query.isEmpty || entry.title.localizedStandardContains(query) ||
                    entry.description.localizedStandardContains(query) ||
                    (names[entry.category]?.localizedStandardContains(query) ?? false))
        }
    }
}

extension ImaginariumCatalog.Entry {
    // Computed, because a Regex is not Sendable and cannot be a shared static.
    private static var placeholder: Regex<(Substring, Substring)> { /\{([a-z][a-z0-9_]*)\}/ }

    /// Replaces each `{key}` with the owner's value or the fill-in's default.
    func filledPrompt(_ values: [String: String] = [:]) -> String {
        prompt.replacing(Self.placeholder) { match in
            let key = String(match.output.1)
            return values[key] ?? fills.first { $0.key == key }?.defaultValue ?? String(match.output.0)
        }
    }
}
