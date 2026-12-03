import Foundation

/// How long something took, in words: "45 seconds", "25 minutes", "1 hour 5 minutes".
/// Under a minute it counts seconds, under an hour whole minutes, and beyond
/// that hours and the minutes left over.
///
/// With `showingSeconds` it keeps the seconds beyond a minute too ("1 hour 5
/// minutes 55 seconds"), for figures that must add up on screen.
enum DurationWords {
    static func text(seconds: Int, showingSeconds: Bool = false) -> String {
        let total = max(0, seconds)
        if showingSeconds && total >= 60 {
            let parts = [(total / 3600, "hour"), ((total % 3600) / 60, "minute"), (total % 60, "second")]
            return parts.filter { $0.0 > 0 }.map { unit($0.0, $0.1) }.joined(separator: " ")
        }
        if total < 60 { return unit(total, "second") }
        if total < 3600 { return unit(total / 60, "minute") }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        return minutes == 0 ? unit(hours, "hour") : "\(unit(hours, "hour")) \(unit(minutes, "minute"))"
    }

    private static func unit(_ count: Int, _ name: String) -> String {
        "\(count) \(name)\(count == 1 ? "" : "s")"
    }
}
