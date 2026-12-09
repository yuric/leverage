import Foundation
import LeverageKit

enum ClaudeUsageParser {
    private static let signedOutPhrases = [
        "not logged in",
        "logged out",
        "please run /login",
        "please sign in",
        "please log in",
        "sign in required",
        "login required",
        "authentication required",
        "authentication failed",
        "authentication_error",
        "unauthenticated",
        "unauthorized",
    ]

    static func isSignedOutText(_ text: String) -> Bool {
        let lower = text.lowercased()
        return signedOutPhrases.contains { lower.contains($0) }
    }

    static func parse(_ stdout: Data) -> UsageReading {
        guard !stdout.isEmpty else { return UsageReading(state: .unavailable) }
        let decoder = JSONDecoder()

        for line in stdout.split(whereSeparator: { $0 == 10 || $0 == 13 }) {
            let trimmed = line.drop(while: isSpace)
            guard !trimmed.isEmpty, trimmed.first == UInt8(ascii: "{"),
                  let object = try? decoder.decode([String: JSONValue].self, from: Data(trimmed))
            else { continue }
            if let reading = parseControlResponse(object) {
                return reading
            }
        }

        if let whole = try? decoder.decode([String: JSONValue].self, from: stdout) {
            if let reading = parseControlResponse(whole) {
                return reading
            }
            if whole["rate_limits_available"] != nil || whole["rate_limits"] != nil {
                return parsePayload(whole)
            }
        }

        return UsageReading(state: .unavailable)
    }

    private static func parseControlResponse(_ object: [String: JSONValue]) -> UsageReading? {
        guard object["type"]?.stringValue == "control_response",
              let response = object["response"]?.objectValue
        else { return nil }
        if let requestID = response["request_id"], requestID != .null, requestID.stringValue != "u1" {
            return nil
        }
        guard response["subtype"]?.stringValue == "success" else {
            let errorText = response["error"]?.stringValue
                ?? response["error"]?["message"]?.stringValue
                ?? response["message"]?.stringValue
                ?? ""
            return UsageReading(state: isSignedOutText(errorText) ? .signedOut : .unavailable)
        }
        guard let payload = response["response"]?.objectValue else {
            return UsageReading(state: .unavailable)
        }
        return parsePayload(payload)
    }

    private static func parsePayload(_ payload: [String: JSONValue]) -> UsageReading {
        guard payload["rate_limits_available"] == .bool(true),
              let rateLimits = payload["rate_limits"]?.objectValue
        else { return UsageReading(state: .unavailable) }

        var figures: [Figure] = []
        var hasWeeklyAll = false
        var hasSession = false
        var hasWeeklyScoped = false

        if let limits = rateLimits["limits"]?.arrayValue {
            for item in limits {
                guard let entry = item.objectValue,
                      let kind = entry["kind"]?.stringValue
                else { continue }

                let rawPercent = entry["percent_precise"]?.numberValue ?? entry["percent"]?.numberValue
                guard let rawPercent, let percentUsed = UsageParsing.clampedPercent(rawPercent) else { continue }
                guard let resetAt = parseOptionalReset(entry["resets_at"]) else { continue }

                switch kind {
                case "weekly_all":
                    guard !hasWeeklyAll else { continue }
                    figures.append(Figure(
                        label: "Week, all models", kind: .limit, window: .weekly,
                        percentUsed: percentUsed, resetAt: resetAt.value, value: nil))
                    hasWeeklyAll = true
                case "session":
                    guard !hasSession else { continue }
                    figures.append(Figure(
                        label: "5-hour session", kind: .limit, window: .fiveHour,
                        percentUsed: percentUsed, resetAt: resetAt.value, value: nil))
                    hasSession = true
                case "weekly_scoped":
                    let rawName = entry["scope"]?["model"]?["display_name"]?.stringValue
                        ?? entry["scope"]?["surface"]?["display_name"]?.stringValue
                        ?? ""
                    let label = UsageParsing.sanitizeLabel(rawName, fallback: "Week, per model") ?? "Week, per model"
                    figures.append(Figure(
                        label: label, kind: .limit, window: .perModel,
                        percentUsed: percentUsed, resetAt: resetAt.value, value: nil))
                    hasWeeklyScoped = true
                default:
                    continue
                }
            }
        }

        if !hasWeeklyAll, let sevenDay = rateLimits["seven_day"]?.objectValue,
           let figure = classicFigure(sevenDay, label: "Week, all models", window: .weekly) {
            figures.append(figure)
        }
        if !hasSession, let fiveHour = rateLimits["five_hour"]?.objectValue,
           let figure = classicFigure(fiveHour, label: "5-hour session", window: .fiveHour) {
            figures.append(figure)
        }
        if !hasWeeklyScoped {
            var seenPerModel: Set<String> = []
            if let modelScoped = rateLimits["model_scoped"]?.arrayValue {
                for item in modelScoped {
                    guard let entry = item.objectValue else { continue }
                    let rawName = entry["display_name"]?.stringValue ?? ""
                    let label = UsageParsing.sanitizeLabel(rawName, fallback: "Week, per model") ?? "Week, per model"
                    guard let figure = classicFigure(entry, label: label, window: .perModel) else { continue }
                    figures.append(figure)
                    seenPerModel.insert(label.lowercased())
                }
            }
            if !seenPerModel.contains("sonnet"), let sonnet = rateLimits["seven_day_sonnet"]?.objectValue,
               let figure = classicFigure(sonnet, label: "Sonnet", window: .perModel) {
                figures.append(figure)
            }
            if !seenPerModel.contains("opus"), let opus = rateLimits["seven_day_opus"]?.objectValue,
               let figure = classicFigure(opus, label: "Opus", window: .perModel) {
                figures.append(figure)
            }
        }

        if let extra = rateLimits["extra_usage"]?.objectValue,
           extra["is_enabled"] == .bool(true),
           let rawPercent = extra["utilization"]?.numberValue,
           let percentUsed = UsageParsing.clampedPercent(rawPercent) {
            figures.append(Figure(
                label: "Extra usage", kind: .limit, window: .spend,
                percentUsed: percentUsed, resetAt: nil, value: nil))
        }

        let resets = ClaudeResetCache.parseCedarEmber(rateLimits["cedar_ember"])
        return UsageReading(state: .ok, figures: UsageParsing.capFigures(figures), resets: resets)
    }

    private static func classicFigure(
        _ entry: [String: JSONValue], label: String, window: LimitWindow
    ) -> Figure? {
        let rawPercent = entry["utilization_precise"]?.numberValue ?? entry["utilization"]?.numberValue
        guard let rawPercent, let percentUsed = UsageParsing.clampedPercent(rawPercent) else { return nil }
        guard let resetAt = parseOptionalReset(entry["resets_at"]) else { return nil }
        return Figure(
            label: label, kind: .limit, window: window,
            percentUsed: percentUsed, resetAt: resetAt.value, value: nil)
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

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 10 || byte == 13
    }
}
