import Foundation
import LeverageKit
import Testing

@testable import LeverageApp

/// The Analytics section's words (FR-155 to FR-169): the PRD's sentences,
/// the owner-facing copy rule, and placeholders the screen fills in.
@Suite("Analytics copy")
struct AnalyticsCopyTests {
    @Test("the section uses the PRD's sentences")
    func prdSentences() {
        #expect(AnalyticsCopy.work(AnalyticsWork(rawValue: "propose_solutions")).text == "Suggesting solutions")
        #expect(AnalyticsCopy.title.text == "Analytics")
        #expect(AnalyticsCopy.loginNote.text == "Runs on a login report tokens, not spend, so their spend isn't shown.")
        #expect(AnalyticsCopy.noCeiling.text == "No ceiling set")
        #expect(AnalyticsCopy.notRecordedBefore.filled(["date": "Nov 20"]) == "Not recorded before Nov 20")
        #expect(AnalyticsCopy.contentDeleted.text == "Content deleted")
        #expect(AnalyticsCopy.removedCredential.text == "Removed credential")
        #expect(AnalyticsCopy.selfConnected.text == "Agents that connect on their own")
        #expect(AnalyticsCopy.stepWaitReady.text == "Waiting for an agent to start")
        #expect(AnalyticsCopy.stepWaitOwner.text == "Waiting on you")
        #expect(AnalyticsCopy.dash.text == "—")
    }

    @Test("every sentence with an amount of money says it was reported")
    func amountsSayReported() {
        for copy in AnalyticsCopy.allCases where copy.text.contains("{amount}") {
            #expect(copy.text.contains("reported"), "\(copy): \(copy.text)")
        }
    }

    @Test("no sentence says seat, hold, lease, poll, round or override, nor the raw ids of the contract")
    func ownerWords() {
        let banned = #"\b(?:seats?|holds?|held|leases?|leased|polls?|polling|rounds?|overrides?|overridden)\b"#
        for text in AnalyticsCopy.allTexts {
            #expect(text.range(of: banned, options: [.regularExpression, .caseInsensitive]) == nil, "\(text)")
            #expect(!text.contains("_"), "\(text)")
        }
    }

    @Test("every placeholder is one the screen fills in")
    func placeholders() throws {
        let known: Set<String> = [
            "time", "date", "amount", "count", "share", "total", "median", "p90", "label", "value", "done", "added",
            "cancelled", "opened", "open", "on", "off", "passed", "failed", "limits", "signOuts", "work", "account",
            "from", "to", "budget", "step",
        ]
        let regex = try NSRegularExpression(pattern: #"\{(\w+)\}"#)
        for text in AnalyticsCopy.allTexts {
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                let name = Range(match.range(at: 1), in: text).map { String(text[$0]) } ?? ""
                #expect(known.contains(name), "\(name) in \(text)")
            }
        }
    }

    @Test("every step kind, wait reason, Needs you kind, check result and task state has its own plain name")
    func everyCaseNamed() {
        let steps = StepKind.allCases.map { AnalyticsCopy.step($0).text }
        #expect(Set(steps).count == steps.count)
        let reasons = HoldReason.allCases.map { AnalyticsCopy.reason($0).text }
        #expect(Set(reasons).count == reasons.count)
        let items = NeedsYouItem.allCases.map { AnalyticsCopy.item($0).text }
        #expect(Set(items).count == items.count)
        let results = AnalyticsCheckResult.allCases.map { AnalyticsCopy.result($0).text }
        #expect(Set(results).count == results.count)
        let states = TaskState.allCases.map { AnalyticsCopy.state($0).text }
        #expect(Set(states).count == states.count)
    }
}
