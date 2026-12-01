import Foundation
import LeverageKit

/// What one run used (ADR 0022, the shape of PRD FR-077): its input, output
/// and cache tokens, and the provider's own cost where it states one. Its
/// `tokens` are reported through `report_cost` and a job's result. A run on
/// an API token also reports a spend, which `RunPricing` computes from the
/// model catalog's prices, never from a tool's own cost (ADR 0024 item 15).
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

    /// The tokens of the request's prompt: input, cache reads and cache
    /// writes, which decide a long-prompt price tier.
    var promptTokens: Int {
        HarnessTranslations.sum(HarnessTranslations.sum(inputTokens, cacheReadTokens), cacheWriteTokens)
    }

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

/// What a tool run paid for: the tokens and the spend it reports (FR-077).
/// A login's failed run reports none, as before.
struct RunSpent: Equatable, Sendable {
    var tokens: Int
    var spend: Decimal

    static let none = RunSpent(tokens: 0, spend: 0)

    /// This and `other` together.
    func adding(_ other: RunSpent) -> RunSpent {
        RunSpent(tokens: HarnessTranslations.sum(tokens, other.tokens), spend: spend + other.spend)
    }
}

/// The prices a run on an API token is charged at (FR-077, ADR 0024 items
/// 14 and 15): its provider's catalog entry for the seat's model. A run on
/// a model with no catalog price is refused before any tool starts
/// (`RunConfiguration`), so every token run has one; a login has none and
/// reports a spend of 0 (CL-11).
struct RunPricing: Equatable, Sendable {
    let price: CatalogPrice

    /// One million: catalog prices are US dollars per million tokens.
    private static let perMillion = Decimal(1_000_000)

    /// The spend of one request's usage, in US dollars. A long-prompt tier
    /// applies to the whole request whose prompt reaches it; a cache write
    /// with no stated price counts at the input price. Reasoning tokens are
    /// output tokens.
    func spend(of request: RunUsage) -> Decimal {
        let rates = price.rates(promptTokens: request.promptTokens)
        var total = Decimal(request.inputTokens) * rates.input
        total += Decimal(request.outputTokens) * rates.output
        total += Decimal(request.cacheReadTokens) * rates.cacheRead
        total += Decimal(request.cacheWriteTokens) * (rates.cacheWrite ?? rates.input)
        return total / Self.perMillion
    }

    /// The spend of the requests in a tool's standard output, each priced
    /// on its own, as `translation` reads them.
    func spend(ofOutput output: Data, translation: any HarnessTranslation) -> Decimal {
        var total = Decimal(0)
        for line in output.split(separator: UInt8(ascii: "\n")) {
            if case .usage(let request) = translation.watch(line: Data(line)) { total += spend(of: request) }
        }
        return total
    }
}

/// A token run's running spend, against its per-run ceiling (FR-077, ADR
/// 0024 item 16). With no ceiling it never says to stop.
struct SpendMeter: Sendable {
    let pricing: RunPricing?
    let ceiling: Decimal?
    private(set) var spend = Decimal(0)
    private(set) var usage = RunUsage.none

    init(pricing: RunPricing?, ceiling: Decimal?) {
        self.pricing = pricing
        self.ceiling = ceiling
    }

    /// Adds one request's usage and spend.
    mutating func add(_ request: RunUsage) {
        usage = usage.adding(request)
        if let pricing { spend += pricing.spend(of: request) }
    }

    /// Whether the run's spend has reached its ceiling.
    var reachedCeiling: Bool {
        guard let ceiling else { return false }
        return spend >= ceiling
    }
}
