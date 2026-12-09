import Foundation
import LeverageKit

enum UsageParsing {
    static let maxFigures = 32
    static let maxLabelScalars = 80

    /// Parses RFC 3339 / ISO 8601 timestamps including arbitrary-precision
    /// fractional seconds and `Z` / `+HH:MM` / `-HH:MM` / `+HHMM` / `-HHMM` offsets.
    /// Rejects non-existent calendar dates (e.g. Feb 30) and years outside `0001...9999`.
    static func parseISO8601(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = normalizeCompactOffset(trimmed)
        guard let yearMonthDay = dateComponents(in: normalized),
              isValidCalendarDate(year: yearMonthDay.year, month: yearMonthDay.month, day: yearMonthDay.day),
              let parsed = LeverageJSON.date(from: normalized)
        else { return nil }
        let seconds = parsed.timeIntervalSince1970
        guard (-62_135_596_800...253_402_300_799).contains(seconds) else { return nil }
        return parsed
    }

    /// Rejects non-finite and negative percentages, rounds to 0.1, and clamps > 100 to 100.0.
    static func clampedPercent(_ raw: Double) -> Double? {
        guard raw.isFinite, raw >= 0 else { return nil }
        return min(100.0, (raw * 10.0).rounded() / 10.0)
    }

    /// Redacts secrets, emails, sensitive headers, and home paths using two-pass
    /// boundary-safe redaction, strips control characters and ANSI escapes,
    /// collapses whitespace, and bounds output and fallback to `maxScalars`.
    static func sanitizeLabel(_ raw: String, fallback: String? = nil, maxScalars: Int = maxLabelScalars) -> String? {
        guard maxScalars > 0 else { return nil }
        let clampedFallback = fallback.flatMap {
            sanitizeLabel($0, fallback: nil, maxScalars: maxScalars)
        }
        let redacted = Redaction.redactSensitiveText(
            raw, includeEmails: true, strippingControls: true, preservingNewlines: false)
        let flat = redacted
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return clampScalars(flat, maxScalars: maxScalars) ?? clampedFallback
    }

    private static func clampScalars(_ text: String, maxScalars: Int) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxScalars > 0 else { return nil }
        let bounded = String(trimmed.unicodeScalars.prefix(maxScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return bounded.isEmpty ? nil : bounded
    }

    /// Builds `"<base> (<tag>)"` while guaranteeing the combined string stays within `maxLabelScalars`.
    static func taggedLabel(base: String, tag: String, fallback: String) -> String {
        let safeFallback = sanitizeLabel(fallback, fallback: nil, maxScalars: maxLabelScalars) ?? "Limit"
        let cleanTag = sanitizeLabel(tag, fallback: nil, maxScalars: maxLabelScalars) ?? ""
        guard !cleanTag.isEmpty else {
            return sanitizeLabel(base, fallback: safeFallback) ?? safeFallback
        }
        let suffix = " (\(cleanTag))"
        let suffixScalars = suffix.unicodeScalars.count
        if suffixScalars >= maxLabelScalars {
            return clampScalars(suffix, maxScalars: maxLabelScalars) ?? safeFallback
        }
        let allowedBase = maxLabelScalars - suffixScalars
        let cleanBase = sanitizeLabel(base, fallback: safeFallback, maxScalars: allowedBase)
            ?? clampScalars(safeFallback, maxScalars: allowedBase)
        guard let cleanBase, !cleanBase.isEmpty else {
            return cleanTag
        }
        return cleanBase + suffix
    }

    static func capFigures(_ figures: [Figure]) -> [Figure] {
        Array(figures.prefix(maxFigures))
    }

    private static func normalizeCompactOffset(_ text: String) -> String {
        let utf8 = Array(text.utf8)
        guard utf8.count >= 5 else { return text }
        let signIndex = utf8.count - 5
        let sign = utf8[signIndex]
        guard sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-") else { return text }
        let digits = utf8[(signIndex + 1)...]
        guard digits.allSatisfy({ (48...57).contains($0) }) else { return text }
        // Only insert colon if preceded by second digit or fractional digit (not e.g. missing time).
        guard signIndex > 0, (48...57).contains(utf8[signIndex - 1]) else { return text }
        let prefix = String(decoding: utf8[..<signIndex], as: UTF8.self)
        let hh = String(decoding: utf8[(signIndex + 1)...(signIndex + 2)], as: UTF8.self)
        let mm = String(decoding: utf8[(signIndex + 3)...(signIndex + 4)], as: UTF8.self)
        return "\(prefix)\(UnicodeScalar(sign))\(hh):\(mm)"
    }

    private static func dateComponents(in text: String) -> (year: Int, month: Int, day: Int)? {
        let bytes = Array(text.utf8)
        guard bytes.count >= 10, bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-") else { return nil }
        guard let year = Int(String(decoding: bytes[0..<4], as: UTF8.self)),
              let month = Int(String(decoding: bytes[5..<7], as: UTF8.self)),
              let day = Int(String(decoding: bytes[8..<10], as: UTF8.self))
        else { return nil }
        return (year, month, day)
    }

    private static func isValidCalendarDate(year: Int, month: Int, day: Int) -> Bool {
        guard (1...9999).contains(year), (1...12).contains(month), day >= 1 else { return false }
        let maxDay: Int
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: maxDay = 31
        case 4, 6, 9, 11: maxDay = 30
        case 2:
            let leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            maxDay = leap ? 29 : 28
        default: return false
        }
        return day <= maxDay
    }
}
