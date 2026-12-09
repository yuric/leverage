import Foundation
import LeverageKit

enum CodexUsageParser {
    static func parse(rateLimits: Data, usage: Data?) -> UsageReading {
        let decoder = JSONDecoder()
        guard let rateReply = try? decoder.decode([String: JSONValue].self, from: rateLimits),
              let snapshots = rateReply["rateLimits"]?.objectValue
        else { return UsageReading(state: .unavailable) }

        var summary: [String: JSONValue]?
        if let usage, !usage.isEmpty {
            guard let usageReply = try? decoder.decode([String: JSONValue].self, from: usage) else {
                return UsageReading(state: .unavailable)
            }
            if let summaryValue = usageReply["summary"], summaryValue != .null {
                guard let object = summaryValue.objectValue else {
                    return UsageReading(state: .unavailable)
                }
                summary = object
            }
        }

        let limits = [snapshots["primary"], snapshots["secondary"]].compactMap(limit)
        let perModel = perModelLimits(
            rateReply["rateLimitsByLimitId"]?.objectValue,
            primaryLimitID: snapshots["limitId"]?.stringValue)
        let activityFigures = summary.map { summary in
            [
                activity("Lifetime tokens", count: summary["lifetimeTokens"]),
                activity("Peak daily tokens", count: summary["peakDailyTokens"]),
            ].compactMap { $0 }
        } ?? []

        return UsageReading(
            state: .ok,
            figures: UsageParsing.capFigures(limits + perModel + activityFigures),
            resets: resets(rateReply["rateLimitResetCredits"]))
    }

    private static func limit(_ snapshot: JSONValue?) -> Figure? {
        guard let snapshot, let percent = snapshot["usedPercent"]?.numberValue, (0...100).contains(percent)
        else { return nil }

        let window: LimitWindow
        let label: String
        switch snapshot["windowDurationMins"]?.intValue {
        case 300: (window, label) = (.fiveHour, "5-hour window")
        case 10_080: (window, label) = (.weekly, "Weekly window")
        default: return nil
        }
        let value = snapshot["resetsAt"]
        let resetAt = date(value)
        guard value == nil || value == .null || resetAt != nil else { return nil }
        return Figure(
            label: label, kind: .limit, window: window, percentUsed: (percent * 10).rounded() / 10,
            resetAt: resetAt, value: nil)
    }

    private static func perModelLimits(
        _ byLimitID: [String: JSONValue]?, primaryLimitID: String?
    ) -> [Figure] {
        guard let byLimitID else { return [] }
        var figures: [Figure] = []

        for key in byLimitID.keys.sorted() {
            if key == "codex" || (primaryLimitID != nil && key == primaryLimitID) { continue }
            guard let bucket = byLimitID[key]?.objectValue else { continue }
            if let bucketID = bucket["limitId"]?.stringValue,
               bucketID == "codex" || (primaryLimitID != nil && bucketID == primaryLimitID) {
                continue
            }

            let rawName = nonEmpty(bucket["limitName"]?.stringValue)
                ?? nonEmpty(bucket["normalModelSlug"]?.stringValue)
                ?? key

            struct ParsedSnapshot {
                let slotTag: String
                let windowTag: String
                let percentUsed: Double
                let resetAt: Date?
            }

            let candidates: [(slot: String, value: JSONValue?)] = [
                ("primary", bucket["primary"]),
                ("secondary", bucket["secondary"]),
            ]
            var valid: [ParsedSnapshot] = []
            for (slot, rawSnapshot) in candidates {
                guard let snapshot = rawSnapshot?.objectValue,
                      let rawPercent = snapshot["usedPercent"]?.numberValue,
                      let percentUsed = UsageParsing.clampedPercent(rawPercent)
                else { continue }
                let resetValue = snapshot["resetsAt"]
                let resetAt = date(resetValue)
                guard resetValue == nil || resetValue == .null || resetAt != nil else { continue }
                let windowTag: String
                switch snapshot["windowDurationMins"]?.intValue {
                case 300: windowTag = "5h"
                case 10_080: windowTag = "Weekly"
                default: windowTag = slot == "secondary" ? "Weekly" : "5h"
                }
                valid.append(ParsedSnapshot(
                    slotTag: slot, windowTag: windowTag, percentUsed: percentUsed, resetAt: resetAt))
            }

            if valid.count == 1, let single = valid.first {
                let label = UsageParsing.sanitizeLabel(rawName, fallback: "Per-model limit") ?? "Per-model limit"
                figures.append(Figure(
                    label: label, kind: .limit, window: .perModel,
                    percentUsed: single.percentUsed, resetAt: single.resetAt, value: nil))
            } else if valid.count >= 2 {
                let distinctTags = Set(valid.map(\.windowTag)).count == valid.count
                for entry in valid {
                    let tag = distinctTags ? entry.windowTag : entry.slotTag
                    let label = UsageParsing.taggedLabel(base: rawName, tag: tag, fallback: "Per-model limit")
                    figures.append(Figure(
                        label: label, kind: .limit, window: .perModel,
                        percentUsed: entry.percentUsed, resetAt: entry.resetAt, value: nil))
                }
            }
        }
        return figures
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func activity(_ label: String, count: JSONValue?) -> Figure? {
        guard let count = count?.intValue, count >= 0, let number = Double(exactly: count) else { return nil }
        return Figure(label: label, kind: .activity, window: nil, percentUsed: nil, resetAt: nil, value: .number(number))
    }

    private static func resets(_ source: JSONValue?) -> [Reset]? {
        guard let source, let count = source["availableCount"]?.intValue, count >= 0 else { return nil }
        if count == 0 { return [] }
        let listed = source["credits"]
        let credits = listed?.arrayValue ?? []
        guard listed == nil || listed == .null || listed?.arrayValue != nil else { return nil }
        var countsByExpiry: [Date?: Int] = [:]
        var listedCount = 0
        for credit in credits {
            guard let status = credit["status"]?.stringValue, let type = credit["resetType"]?.stringValue
            else { return nil }
            guard status == "available", type == "codexRateLimits" else { continue }
            let expiry = credit["expiresAt"]
            let expiresAt = date(expiry)
            guard expiry == nil || expiry == .null || expiresAt != nil else { return nil }
            countsByExpiry[expiresAt, default: 0] += 1
            listedCount += 1
        }
        guard listedCount <= count else { return nil }
        if count > credits.count {
            countsByExpiry[nil, default: 0] += count - credits.count
        }
        // Sending a truncated list would misstate the number of resets.
        guard countsByExpiry.count <= 16 else { return nil }
        return countsByExpiry.sorted { lhs, rhs in
            guard let expiry = lhs.key else { return false }
            return rhs.key.map { expiry < $0 } ?? true
        }.map { Reset(count: $0.value, kind: .full, expiresAt: $0.key) }
    }

    private static func date(_ value: JSONValue?) -> Date? {
        // The app-server supplies integer seconds. Only years representable
        // by the contract's four-digit RFC 3339 dates can be reported.
        guard let seconds = value?.intValue, (-62_135_596_800...253_402_300_799).contains(seconds)
        else { return nil }
        return Date(timeIntervalSince1970: Double(seconds))
    }
}
