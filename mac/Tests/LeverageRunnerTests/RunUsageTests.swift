import Foundation
import LeverageKit
import Testing

@testable import LeverageRunner

/// A run's usage (ADR 0022 step 10, FR-077's shape): input, output and cache
/// tokens, and the provider's cost where it states one. The tokens a run
/// reports today are its input and output tokens, as before; spend is not
/// computed from it yet.
@Suite("Run usage")
struct RunUsageTests {
    @Test("a run reports its input and output tokens, as before, and not its cache tokens")
    func reportedTokens() {
        let usage = RunUsage(inputTokens: 120, outputTokens: 30, cacheReadTokens: 500, cacheWriteTokens: 70)
        #expect(usage.tokens == 150)
        #expect(RunUsage.none.tokens == 0)
        #expect(RunUsage.none == RunUsage(inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, cacheWriteTokens: 0))
        #expect(RunUsage.none.cost == nil)
    }

    @Test("the reported tokens stop at the largest whole number")
    func saturatingTokens() {
        #expect(RunUsage(inputTokens: Int.max, outputTokens: 1).tokens == Int.max)
    }

    @Test("two usages add field by field, each stopping at the largest whole number, and a cost only where stated")
    func adding() {
        let first = RunUsage(inputTokens: 1, outputTokens: 2, cacheReadTokens: 3, cacheWriteTokens: 4)
        let second = RunUsage(inputTokens: 10, outputTokens: 20, cacheReadTokens: 30, cacheWriteTokens: 40,
                              cost: Decimal(string: "0.25"))
        let sum = first.adding(second)
        #expect(sum == RunUsage(inputTokens: 11, outputTokens: 22, cacheReadTokens: 33, cacheWriteTokens: 44,
                                cost: Decimal(string: "0.25")))
        #expect(first.adding(first).cost == nil)
        #expect(second.adding(second).cost == Decimal(string: "0.5"))
        let huge = RunUsage(inputTokens: Int.max, outputTokens: Int.max, cacheReadTokens: Int.max, cacheWriteTokens: 1)
        #expect(huge.adding(huge) == RunUsage(
            inputTokens: Int.max, outputTokens: Int.max, cacheReadTokens: Int.max, cacheWriteTokens: 2))
    }

    @Test("a tool's usage object gives input and output tokens; no tool's output gives cache tokens or a cost yet")
    func fromToolUsage() {
        let usage = HarnessTranslations.usage(["input_tokens": 120, "output_tokens": 30, "total_tokens": 150])
        #expect(usage == RunUsage(inputTokens: 120, outputTokens: 30))
        #expect(HarnessTranslations.usage(nil) == .none)
        #expect(HarnessTranslations.usage("150") == .none)
    }

    @Test("each harness's answer carries its usage", arguments: [
        (LeverageKit.Harness.claudeCode, #"{"type":"result","is_error":false,"result":"ready","usage":{"input_tokens":120,"output_tokens":30}}"#,
         RunUsage(inputTokens: 120, outputTokens: 30)),
        (.agy, #"{"status":"SUCCESS","response":"ready","usage":{"input_tokens":90,"output_tokens":20}}"#,
         RunUsage(inputTokens: 90, outputTokens: 20)),
        (.codex, """
            {"type":"turn.completed","usage":{"input_tokens":200,"output_tokens":40}}
            {"type":"turn.completed","usage":{"input_tokens":5,"output_tokens":1}}
            """, RunUsage(inputTokens: 205, outputTokens: 41)),
        (.grok, #"{"text":"ready","usage":{"input_tokens":70,"cache_read_input_tokens":5,"output_tokens":15}}"#,
         RunUsage(inputTokens: 70, outputTokens: 15, cacheReadTokens: 5)),
    ])
    func answerUsage(harness: LeverageKit.Harness, output: String, usage: RunUsage) throws {
        let answer = try HarnessTranslations.translation(for: harness)
            .read(standardOutput: Data(output.utf8), outputFile: Data("ready".utf8))
        #expect(answer.usage == usage)
    }
}
