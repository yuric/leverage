import Foundation

/// What one run used (ADR 0022, the shape of PRD FR-077): its input, output
/// and cache tokens, and the provider's own cost where it states one. Only
/// `tokens` is reported today, through `report_cost` and a job's result,
/// with a spend of 0. Computing spend from the model catalog's prices, the
/// per-run ceiling and reporting during a run come with the first token run
/// (migration step 12).
struct RunUsage: Equatable, Sendable {
    let inputTokens: Int
    let outputTokens: Int
    /// Input tokens read from the provider's cache.
    let cacheReadTokens: Int
    /// Input tokens written to the provider's cache.
    let cacheWriteTokens: Int
    /// The provider's cost of the run in US dollars, when its reply states
    /// one; nil otherwise. No command-line harness's output is read for one.
    let cost: Decimal?

    /// No usage: what a tool whose output gives none reports (CL-11).
    static let none = RunUsage()

    init(
        inputTokens: Int = 0, outputTokens: Int = 0, cacheReadTokens: Int = 0, cacheWriteTokens: Int = 0,
        cost: Decimal? = nil
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.cost = cost
    }

    /// The tokens a run reports: its input and output tokens, as before
    /// this type. It stops at the largest whole number.
    var tokens: Int { HarnessTranslations.sum(inputTokens, outputTokens) }

    /// This usage and `other` together, field by field, each stopping at
    /// the largest whole number; a cost only where either states one.
    func adding(_ other: RunUsage) -> RunUsage {
        let sum = HarnessTranslations.sum
        let costs = [cost, other.cost].compactMap { $0 }
        return RunUsage(
            inputTokens: sum(inputTokens, other.inputTokens), outputTokens: sum(outputTokens, other.outputTokens),
            cacheReadTokens: sum(cacheReadTokens, other.cacheReadTokens),
            cacheWriteTokens: sum(cacheWriteTokens, other.cacheWriteTokens),
            cost: costs.isEmpty ? nil : costs.reduce(0, +))
    }
}
