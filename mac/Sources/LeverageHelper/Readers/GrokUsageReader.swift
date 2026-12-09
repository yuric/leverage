import Foundation

struct GrokUsageReader: UsageReader {
    func read(_ account: ReaderAccount) async throws -> UsageReading {
        switch await GrokAgentStdio.usage(account) {
        case .signedOut:
            return UsageReading(state: .signedOut)
        case .unavailable:
            return UsageReading(state: .unavailable)
        case .response(let data):
            return GrokUsageParser.parse(data)
        }
    }
}
