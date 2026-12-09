import Foundation
import LeverageKit

enum GrokUsageParser {
    static func parse(_ data: Data) -> UsageReading {
        guard !data.isEmpty,
              let root = try? JSONDecoder().decode([String: JSONValue].self, from: data)
        else { return UsageReading(state: .unavailable) }

        if let error = root["error"], error != .null {
            let code = error["code"]?.intValue
            let message = error["message"]?.stringValue ?? ""
            if code == -32000
                || message.localizedCaseInsensitiveContains("authentication required")
                || message.localizedCaseInsensitiveContains("not authenticated") {
                return UsageReading(state: .signedOut)
            }
            return UsageReading(state: .unavailable)
        }

        let payload = root["result"]?.objectValue ?? root
        guard let config = payload["config"]?.objectValue else {
            return UsageReading(state: .unavailable)
        }

        let currentPeriod = config["currentPeriod"]?.objectValue
        let periodEnd = parsePeriodEnd(currentPeriod: currentPeriod, config: config)
        let periodType = currentPeriod?["type"]?.stringValue ?? ""
        let periodLabel = periodType.hasSuffix("MONTHLY") ? "Monthly limit" : "Weekly limit"

        var figures: [Figure] = []

        if let rawCreditPct = config["creditUsagePercent"], rawCreditPct != .null {
            if let value = rawCreditPct.numberValue, let percentUsed = UsageParsing.clampedPercent(value) {
                figures.append(Figure(
                    label: periodLabel, kind: .limit, window: .weekly,
                    percentUsed: percentUsed, resetAt: periodEnd, value: nil))
            }
        } else if let periodEnd {
            let tierValue: JSONValue? = payload["subscription_tier"]?.stringValue.flatMap {
                UsageParsing.sanitizeLabel($0, fallback: nil).map { .string($0) }
            }
            figures.append(Figure(
                label: periodLabel, kind: .limit, window: .weekly,
                percentUsed: nil, resetAt: periodEnd, value: tierValue))
        }

        if let capVal = config["onDemandCap"]?["val"]?.numberValue,
           capVal.isFinite, capVal > 0,
           let usedVal = config["onDemandUsed"]?["val"]?.numberValue,
           usedVal.isFinite, usedVal >= 0,
           let percentUsed = UsageParsing.clampedPercent((usedVal / capVal) * 100.0) {
            figures.append(Figure(
                label: "On-demand spend", kind: .limit, window: .spend,
                percentUsed: percentUsed, resetAt: periodEnd, value: nil))
        }

        if let balanceVal = config["prepaidBalance"]?["val"]?.numberValue,
           balanceVal.isFinite, balanceVal > 0 {
            let dollars = ((balanceVal / 100.0) * 100.0).rounded() / 100.0
            figures.append(Figure(
                label: "Credits remaining", kind: .allowance, window: nil,
                percentUsed: nil, resetAt: nil, value: .number(dollars)))
        }

        let capped = UsageParsing.capFigures(figures)
        guard !capped.isEmpty else { return UsageReading(state: .unavailable) }
        return UsageReading(state: .ok, figures: capped, resets: nil)
    }

    private static func parsePeriodEnd(
        currentPeriod: [String: JSONValue]?, config: [String: JSONValue]
    ) -> Date? {
        if let rawEnd = currentPeriod?["end"], rawEnd != .null {
            guard let text = rawEnd.stringValue else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return UsageParsing.parseISO8601(trimmed)
            }
        }
        if let rawBillingEnd = config["billingPeriodEnd"], rawBillingEnd != .null {
            guard let text = rawBillingEnd.stringValue else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return UsageParsing.parseISO8601(trimmed)
            }
        }
        return nil
    }
}
