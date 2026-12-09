import Foundation
import LeverageKit
import Testing
@testable import LeverageHelper

struct GrokUsageParserTests {
    @Test("parses live CAIO billing response with weekly reset, fractional +00:00 offset, and tier without faking 0%")
    func parsesLiveBillingResponse() {
        let json = """
        {
          "config": {
            "currentPeriod": {
              "type": "USAGE_PERIOD_TYPE_WEEKLY",
              "start": "2026-12-07T10:30:34.740197+00:00",
              "end": "2026-12-14T10:30:34.740197+00:00"
            },
            "onDemandCap": {"val": 0},
            "onDemandUsed": {"val": 0},
            "prepaidBalance": {"val": 0},
            "isUnifiedBillingUser": true,
            "billingPeriodStart": "2026-12-07T10:30:34.740197+00:00",
            "billingPeriodEnd": "2026-12-14T10:30:34.740197+00:00"
          },
          "subscription_tier": "Free"
        }
        """
        let reading = GrokUsageParser.parse(Data(json.utf8))
        #expect(reading.state == .ok)
        #expect(reading.resets == nil)
        #expect(reading.figures == [
            Figure(
                label: "Weekly limit",
                kind: .limit,
                window: .weekly,
                percentUsed: nil,
                resetAt: UsageParsing.parseISO8601("2026-12-14T10:30:34.740197+00:00"),
                value: .string("Free")),
        ])
    }

    @Test("parses monthly period, creditUsagePercent with clamping, on-demand spend, and prepaid balance")
    func parsesMonthlySpendAndPrepaid() {
        let json = """
        {
          "jsonrpc": "2.0",
          "id": 2,
          "result": {
            "config": {
              "currentPeriod": {
                "type": "USAGE_PERIOD_TYPE_MONTHLY",
                "end": null
              },
              "billingPeriodEnd": "2027-01-01T00:00:00+00:00",
              "creditUsagePercent": 112.4,
              "onDemandCap": {"val": 2000},
              "onDemandUsed": {"val": 500},
              "prepaidBalance": {"val": 1250}
            },
            "subscription_tier": "SuperGrok"
          }
        }
        """
        let reading = GrokUsageParser.parse(Data(json.utf8))
        #expect(reading.state == .ok)
        #expect(reading.figures == [
            Figure(
                label: "Monthly limit", kind: .limit, window: .weekly, percentUsed: 100.0,
                resetAt: UsageParsing.parseISO8601("2027-01-01T00:00:00+00:00"), value: nil),
            Figure(
                label: "On-demand spend", kind: .limit, window: .spend, percentUsed: 25.0,
                resetAt: UsageParsing.parseISO8601("2027-01-01T00:00:00+00:00"), value: nil),
            Figure(
                label: "Credits remaining", kind: .allowance, window: nil, percentUsed: nil,
                resetAt: nil, value: .number(12.5)),
        ])
    }

    @Test("handles JSON-RPC auth errors, negative creditUsagePercent, and missing config")
    func handlesErrorsAndInvalidValues() {
        let rpcSignedOut = #"{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"Authentication required"}}"#
        #expect(GrokUsageParser.parse(Data(rpcSignedOut.utf8)) == UsageReading(state: .signedOut))

        let authMessageOnly = #"{"jsonrpc":"2.0","id":2,"error":{"code":-32603,"message":"Authentication required for billing"}}"#
        #expect(GrokUsageParser.parse(Data(authMessageOnly.utf8)) == UsageReading(state: .signedOut))

        let otherError = #"{"jsonrpc":"2.0","id":2,"error":{"code":-32601,"message":"Method not found"}}"#
        #expect(GrokUsageParser.parse(Data(otherError.utf8)) == UsageReading(state: .unavailable))

        let negative = #"{"config":{"creditUsagePercent":-5,"onDemandCap":{"val":0},"prepaidBalance":{"val":0}}}"#
        #expect(GrokUsageParser.parse(Data(negative.utf8)) == UsageReading(state: .unavailable))

        let fallbackEnd = """
        {
          "config": {
            "currentPeriod": { "type": "USAGE_PERIOD_TYPE_WEEKLY", "end": "not-a-date" },
            "billingPeriodEnd": "2026-12-14T10:30:34.740197+00:00"
          },
          "subscription_tier": "Free"
        }
        """
        let reading = GrokUsageParser.parse(Data(fallbackEnd.utf8))
        #expect(reading.state == .ok)
        #expect(reading.figures.first?.resetAt == UsageParsing.parseISO8601("2026-12-14T10:30:34.740197+00:00"))
    }
}
