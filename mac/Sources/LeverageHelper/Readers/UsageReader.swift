import Foundation
import LeverageKit

struct UsageReading: Equatable, Sendable {
    let state: ReadingState
    var figures: [Figure] = []
    var resets: [Reset]?
}

struct ReaderAccount: Sendable {
    let entry: ProviderEntry
    let tool: LocatedTool
    let accountFolder: URL?
    let environment: [String: String]
    let workingDirectory: URL
    let deadline: ContinuousClock.Instant
}

protocol UsageReader: Sendable {
    func read(_ account: ReaderAccount) async throws -> UsageReading
}

enum UsageReaders {
    typealias Lookup = @Sendable (Provider) -> (any UsageReader)?

    /// The usage reader of the harness that runs the provider's logins.
    static func reader(for provider: Provider) -> (any UsageReader)? {
        switch ProviderTables.generated.harness(for: provider)?.harness {
        case .codex: CodexUsageReader()
        // Claude Code's recorded envelope has no recoverable quota grammar.
        // opencode runs only tokens, whose usage the token readers read.
        case .claudeCode, .agy, .grok, .opencode, nil: nil
        }
    }
}
