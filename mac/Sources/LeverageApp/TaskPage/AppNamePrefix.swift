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

    /// How a person may read a name, as the hosting service reads it: i and
    /// l as one letter, and each 0, 1, 3, 4, 5, 7 and 8 as the letter it
    /// resembles, o, l, e, a, s, t and b, or dropped, each one either way
    /// whatever the others are read as; the other digits are dropped. rn
    /// reads as m and vv as w.
    private static let oneLike: [Character: Character] = ["i": "l"]
    private static let eitherDigits: [Character: Character] = [
        "0": "o", "1": "l", "3": "e", "4": "a", "5": "s", "7": "t", "8": "b",
    ]
    private static let letterPairs: [Character: [String]] = ["m": ["m", "rn"], "w": ["w", "vv"]]

    /// `text` as a person may read it, its hyphens dropped, its
    /// `eitherDigits` still to be read (`holds`).
    private static func read(_ text: String) -> [Character] {
        text.lowercased().filter { $0 != "-" }.map { oneLike[$0] ?? $0 }.compactMap { character -> Character? in
            if eitherDigits[character] != nil { return character }
            return character.isASCII && character.isNumber ? nil : character
        }
    }

    /// Every spelling of a blocked word a reading may hold.
    private static func spellings(_ word: String) -> [[Character]] {
        let folded: [Character] = word.map { oneLike[$0] ?? $0 }
        let spelled: [String] = folded.reduce([""]) { heads, character in
            heads.flatMap { head in (letterPairs[character] ?? [String(character)]).map { head + $0 } }
        }
        return spelled.map { Array($0) }
    }

    private static let anywhere = leverageNames.flatMap(spellings)
    private static let wholePart = signInWords.flatMap(spellings)
    private static let partStart = brands.flatMap(spellings)

    /// Whether a read `text` holds `spelling`, its letters in turn, with each
    /// of `eitherDigits` read as its letter or dropped, each one either way:
    /// anywhere, at the text's start (`atStart`), or as the whole of it
    /// (`atStart` and `toEnd`). It follows every way of reading the text at
    /// once, as the counts of the spelling's letters read so far, so its
    /// time grows with the text's length times the spelling's.
    private static func holds(_ text: [Character], _ spelling: [Character], atStart: Bool, toEnd: Bool) -> Bool {
        var counts: Set<Int> = [0]
        for character in text {
            if !toEnd && counts.contains(spelling.count) { return true }
            let letter = eitherDigits[character]
            var next: Set<Int> = atStart ? [] : [0]
            for count in counts {
                if letter != nil { next.insert(count) }
                if count < spelling.count && (character == spelling[count] || letter == spelling[count]) {
                    next.insert(count + 1)
                }
            }
            if next.isEmpty { return false }
            counts = next
        }
        return counts.contains(spelling.count)
    }

    /// Whether a name, read as a person would read it, holds a blocked word:
    /// one of `leverageNames` anywhere, its hyphens dropped; one of
    /// `signInWords` as a whole part between hyphens; or a part that starts
    /// with one of `brands` (HA-28).
    static func isBlocked(_ name: String) -> Bool {
        let whole = read(name)
        let parts = name.split(separator: "-", omittingEmptySubsequences: false).map { read(String($0)) }
        return anywhere.contains { holds(whole, $0, atStart: false, toEnd: false) }
            || wholePart.contains { spelling in parts.contains { holds($0, spelling, atStart: true, toEnd: true) } }
            || partStart.contains { spelling in parts.contains { holds($0, spelling, atStart: true, toEnd: false) } }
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
