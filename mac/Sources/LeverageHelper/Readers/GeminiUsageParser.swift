import Foundation
import LeverageKit

enum GeminiUsageParser {
    private static let signedOutPhrase = "please sign in to view account usage"

    static func isSignedOutText(_ text: String) -> Bool {
        text.lowercased().contains(signedOutPhrase)
    }

    static func parse(_ stdout: Data) -> UsageReading {
        guard !stdout.isEmpty else { return UsageReading(state: .unavailable) }
        let rawText = String(decoding: stdout, as: UTF8.self)
        if isSignedOutText(rawText) {
            return UsageReading(state: .signedOut)
        }
        guard let root = try? JSONDecoder().decode([String: JSONValue].self, from: stdout) else {
            return UsageReading(state: .unavailable)
        }
        if let status = root["status"]?.stringValue, status != "SUCCESS" {
            let detail = [
                root["error"]?.stringValue,
                root["error"]?["message"]?.stringValue,
                root["message"]?.stringValue,
            ].compactMap { $0 }.joined(separator: " ")
            return UsageReading(state: isSignedOutText(detail) ? .signedOut : .unavailable)
        }

        let groups = root["command"]?["data"]?["groups"]?.arrayValue ?? root["groups"]?.arrayValue
        guard let groups, !groups.isEmpty else { return UsageReading(state: .unavailable) }

        let primaryIndex = groups.firstIndex {
            $0["name"]?.stringValue?.localizedCaseInsensitiveContains("gemini") == true
        } ?? (groups.count == 1 ? 0 : nil)

        var figures: [Figure] = []
        for (index, rawGroup) in groups.enumerated() {
            guard let group = rawGroup.objectValue,
                  let buckets = group["buckets"]?.arrayValue
            else { continue }
            let groupName = group["name"]?.stringValue ?? ""
            let isPrimary = index == primaryIndex

            for rawBucket in buckets {
                guard let bucket = rawBucket.objectValue else { continue }
                if bucket["disabled"] == .bool(true) { continue }
                guard let remaining = bucket["remaining_fraction"]?.numberValue,
                      remaining.isFinite, remaining >= 0, remaining <= 1
                else { continue }
                guard let resetAt = parseOptionalReset(bucket["reset_time"]) else { continue }

                let percentUsed = max(0.0, min(100.0, ((1.0 - remaining) * 1000.0).rounded() / 10.0))
                let windowValue = bucket["window"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let idValue = bucket["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let bucketName = bucket["name"]?.stringValue ?? ""

                if isPrimary {
                    if windowValue == "weekly" || idValue == "gemini-weekly" {
                        figures.append(Figure(
                            label: "Weekly", kind: .limit, window: .weekly,
                            percentUsed: percentUsed, resetAt: resetAt.value, value: nil))
                    } else if windowValue == "5h" || idValue == "gemini-5h" {
                        figures.append(Figure(
                            label: "5-hour", kind: .limit, window: .fiveHour,
                            percentUsed: percentUsed, resetAt: resetAt.value, value: nil))
                    } else {
                        let label = UsageParsing.sanitizeLabel(bucketName, fallback: "Per-model quota")
                            ?? "Per-model quota"
                        figures.append(Figure(
                            label: label, kind: .limit, window: .perModel,
                            percentUsed: percentUsed, resetAt: resetAt.value, value: nil))
                    }
                } else {
                    let label = secondaryLabel(
                        groupName: groupName, window: windowValue, id: idValue, bucketName: bucketName)
                    figures.append(Figure(
                        label: label, kind: .limit, window: .perModel,
                        percentUsed: percentUsed, resetAt: resetAt.value, value: nil))
                }
            }
        }

        let capped = UsageParsing.capFigures(figures)
        guard !capped.isEmpty else { return UsageReading(state: .unavailable) }
        return UsageReading(state: .ok, figures: capped, resets: nil)
    }

    private static func secondaryLabel(
        groupName: String, window: String?, id: String?, bucketName: String
    ) -> String {
        let group = conciseGroupName(groupName)
        let tag: String
        if window == "weekly" || id?.hasSuffix("-weekly") == true {
            tag = "Weekly"
        } else if window == "5h" || id?.hasSuffix("-5h") == true {
            tag = "5h"
        } else {
            tag = UsageParsing.sanitizeLabel(bucketName, fallback: nil) ?? window ?? id ?? ""
        }
        if let group, !tag.isEmpty {
            return UsageParsing.taggedLabel(base: group, tag: tag, fallback: "Per-model quota")
        }
        let fallbackSource = bucketName.isEmpty ? (group ?? tag) : bucketName
        return UsageParsing.sanitizeLabel(fallbackSource, fallback: "Per-model quota") ?? "Per-model quota"
    }

    private static func conciseGroupName(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.lowercased().hasSuffix(" models") {
            text = String(text.dropLast(" models".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        text = text.replacingOccurrences(of: " and ", with: " & ")
        return UsageParsing.sanitizeLabel(text, fallback: nil)
    }

    private struct OptionalReset { let value: Date? }

    private static func parseOptionalReset(_ raw: JSONValue?) -> OptionalReset? {
        guard let raw, raw != .null else { return OptionalReset(value: nil) }
        guard let text = raw.stringValue else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return OptionalReset(value: nil) }
        guard let parsed = UsageParsing.parseISO8601(trimmed) else { return nil }
        return OptionalReset(value: parsed)
    }
}
