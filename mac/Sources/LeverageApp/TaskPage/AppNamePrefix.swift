import Foundation

/// The prefix of an app's new name, checked as the hosting service checks it
/// (HA-28; `blocked_name?` and `rename_prefix?` in the hosting service's
/// ids), so the owner is told before anything is sent: 1 to 42 lowercase
/// letters, digits and single hyphens, starting and ending with a letter or
/// digit, holding no blocked word (`isBlocked`). The hosting service decides
/// in the end.
enum AppNamePrefix {
    /// Why a prefix is not allowed.
    enum Problem: Equatable, Sendable {
        case empty, tooLong, badCharacters, badEnds, doubleHyphen, blockedWord
    }

    /// The longest prefix HA-28 allows.
    static let maxLength = 42

    /// The words a prefix is checked for (HA-28), the lists of
    /// api/contract/app_names.json, whose cases the tests check this copy
    /// against. Leverage's own names, refused anywhere in the name.
    static let leverageNames = ["leverage", "ageoflever"]
    /// Words of sign-in pages, refused as a whole part between hyphens.
    static let signInWords = ["login", "signin", "verify", "account", "secure", "wallet", "bank"]
    /// Brands sign-in pages imitate, refused at the start of a part. Only an
    /// admin may allow one, on the admin page.
    static let brands = ["paypal", "apple", "google", "microsoft", "amazon", "stripe"]

    /// How a person may read a name, as the hosting service reads it: 1, i
    /// and l as one letter, 0, 3 and 5 as o, e and s, and each 4, 7 and 8
    /// as a, t and b or dropped, each one either way whatever the others are
    /// read as; the other digits are dropped. rn reads as m and vv as w.
    private static let oneLike: [Character: Character] = ["1": "l", "i": "l"]
    private static let letterDigits: [Character: Character] = ["0": "o", "3": "e", "5": "s"]
    private static let eitherDigits: [(digit: Character, letter: Character)] = [("4", "a"), ("7", "t"), ("8", "b")]
    private static let letterPairs: [Character: [String]] = ["m": ["m", "rn"], "w": ["w", "vv"]]

    /// `text` as a person may read it, its hyphens dropped, its 4, 7 and 8
    /// still to be read (`pattern`).
    private static func read(_ text: String) -> String {
        String(text.lowercased().filter { $0 != "-" }.map { oneLike[$0] ?? $0 }.compactMap { character -> Character? in
            if let letter = letterDigits[character] { return letter }
            if eitherDigits.contains(where: { $0.digit == character }) { return character }
            return character.isASCII && character.isNumber ? nil : character
        })
    }

    /// A blocked word as a read text may hold it: any of its spellings, each
    /// a, t and b also written as its digit, and any 4, 7 or 8, dropped,
    /// before, between and after its letters. `head` and `tail` anchor it.
    private static func pattern(_ word: String, head: String = "", tail: String = "") -> NSRegularExpression {
        let dropped = "[" + String(eitherDigits.map(\.digit)) + "]*"
        let spelled = spellings(word).map { spelling in
            spelling.map { character in
                eitherDigits.first { $0.letter == character }.map { "[\($0.letter)\($0.digit)]" } ?? String(character)
            }.joined(separator: dropped)
        }
        // Built from the fixed lists above, so it always compiles.
        return try! NSRegularExpression(pattern: head + dropped + "(?:" + spelled.joined(separator: "|") + ")" + dropped + tail)
    }

    private static let anywhere = leverageNames.map { pattern($0) }
    private static let wholePart = signInWords.map { pattern($0, head: #"\A"#, tail: #"\z"#) }
    private static let partStart = brands.map { pattern($0, head: #"\A"#) }

    private static func matches(_ expression: NSRegularExpression, _ text: String) -> Bool {
        expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Every spelling of a blocked word a reading may hold.
    private static func spellings(_ word: String) -> [String] {
        word.map { oneLike[$0] ?? $0 }.reduce([""]) { heads, character in
            heads.flatMap { head in (letterPairs[character] ?? [String(character)]).map { head + $0 } }
        }
    }

    /// Whether a name, read as a person would read it, holds a blocked word:
    /// one of `leverageNames` anywhere, its hyphens dropped; one of
    /// `signInWords` as a whole part between hyphens; or a part that starts
    /// with one of `brands` (HA-28).
    static func isBlocked(_ name: String) -> Bool {
        let whole = read(name)
        let parts = name.split(separator: "-", omittingEmptySubsequences: false).map { read(String($0)) }
        return anywhere.contains { matches($0, whole) }
            || wholePart.contains { expression in parts.contains { matches(expression, $0) } }
            || partStart.contains { expression in parts.contains { matches(expression, $0) } }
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
