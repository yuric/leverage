import Foundation

/// The prefix of an app's new name, checked as the hosting service checks it
/// (HA-28; `blocked_name?` and `rename_prefix?` in the hosting service's
/// ids), so the owner is told before anything is sent: 1 to 42 lowercase
/// letters, digits and single hyphens, starting and ending with a letter or
/// digit, holding no blocked word. The hosting service decides in the end.
enum AppNamePrefix {
    /// Why a prefix is not allowed.
    enum Problem: Equatable, Sendable {
        case empty, tooLong, badCharacters, badEnds, doubleHyphen, blockedWord
    }

    /// The longest prefix HA-28 allows.
    static let maxLength = 42

    /// Words no prefix may hold (HA-28), as a person would read it.
    static let blockedWords = [
        "leverage", "ageoflever", "login", "signin", "verify", "account", "secure", "wallet", "bank", "paypal",
        "apple", "google", "microsoft", "amazon", "stripe",
    ]

    /// Whether a name, read as a person would read it, holds a blocked word:
    /// in lower case, with 0, 1, 3 and 5 read as o, l, e and s, then the
    /// hyphens and the other digits dropped (HA-28).
    static func isBlocked(_ name: String) -> Bool {
        let lookalikes: [Character: Character] = ["0": "o", "1": "l", "3": "e", "5": "s"]
        let read = String(name.lowercased().compactMap { character -> Character? in
            if let letter = lookalikes[character] { return letter }
            return character == "-" || (character.isASCII && character.isNumber) ? nil : character
        })
        return blockedWords.contains { read.contains($0) }
    }

    /// The first thing wrong with `prefix`, or nil when it is allowed.
    static func problem(_ prefix: String) -> Problem? {
        if prefix.isEmpty { return .empty }
        if prefix.count > maxLength { return .tooLong }
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        if !prefix.allSatisfy({ allowed.contains($0) }) { return .badCharacters }
        if prefix.hasPrefix("-") || prefix.hasSuffix("-") { return .badEnds }
        if prefix.contains("--") { return .doubleHyphen }
        if isBlocked(prefix) { return .blockedWord }
        return nil
    }

    /// The address the prefix gives, on the app's current domain: the
    /// current address's host without its first label, with the four
    /// characters Leverage adds shown as `placeholder`. Nil when the current
    /// address has no such domain.
    static func preview(prefix: String, current: URL?, placeholder: String = "????") -> String? {
        guard let current, let host = current.host else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 1 else { return nil }
        let domain = labels.dropFirst().joined(separator: ".")
        let port = current.port.map { ":\($0)" } ?? ""
        return "\(current.scheme ?? "https")://\(prefix)-\(placeholder).\(domain)\(port)"
    }
}
