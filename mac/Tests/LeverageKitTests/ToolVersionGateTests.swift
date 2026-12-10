import Testing

@testable import LeverageKit

@Suite("ToolVersionGate")
struct ToolVersionGateTests {
    @Test("accepts exact and newer same-major versions")
    func acceptsSameMajorAtOrAboveMinimum() {
        #expect(ToolVersionGate.accepts("2.1.325 (Claude Code)", testedVersions: ["2.1.325"]))
        #expect(ToolVersionGate.accepts("2.1.341 (Claude Code)", testedVersions: ["2.1.325", "2.1.340"]))
        #expect(ToolVersionGate.accepts("2.1.3250", testedVersions: ["2.1.325"]))
        #expect(ToolVersionGate.accepts("codex-cli 0.169.0", testedVersions: ["Codex 0.169.0"]))
        #expect(ToolVersionGate.accepts("codex-cli 0.175.0", testedVersions: ["0.169.0", "0.174.0"]))
        #expect(ToolVersionGate.accepts("1.5.28", testedVersions: ["1.5.27"]))
        #expect(ToolVersionGate.accepts("grok 1.0.107", testedVersions: ["1.0.106"]))
        #expect(ToolVersionGate.accepts("grok 1.1.0", testedVersions: ["1.0.106"]))
        #expect(ToolVersionGate.accepts("codex 0.1.3 (built)", testedVersions: ["v0.1.2"]))
    }

    @Test("rejects older versions, major bumps, mismatched arity, and malformed strings")
    func rejectsOutOfRangeAndMalformed() {
        #expect(!ToolVersionGate.accepts("1.5.26", testedVersions: ["1.5.27"]))
        #expect(!ToolVersionGate.accepts("codex-cli 0.168.0", testedVersions: ["0.169.0", "0.174.0"]))
        #expect(!ToolVersionGate.accepts("0.0.0-untested", testedVersions: ["0.169.0"]))
        #expect(!ToolVersionGate.accepts("2.1.324", testedVersions: ["2.1.325"]))
        #expect(!ToolVersionGate.accepts("grok 1.0.105", testedVersions: ["1.0.106"]))
        #expect(!ToolVersionGate.accepts("2.0.0", testedVersions: ["1.5.27"]))
        #expect(!ToolVersionGate.accepts("1.0.0", testedVersions: ["0.174.0"]))
        #expect(!ToolVersionGate.accepts("3.0.0", testedVersions: ["2.1.340"]))
        #expect(!ToolVersionGate.accepts("2.1.325.1", testedVersions: ["2.1.325"]))
        #expect(!ToolVersionGate.accepts("1.5", testedVersions: ["1.5.27"]))
        #expect(!ToolVersionGate.accepts("unknown", testedVersions: ["unknown"]))
        #expect(!ToolVersionGate.accepts("unknown", testedVersions: ["1.5.27"]))
        #expect(!ToolVersionGate.accepts("2.1.325", testedVersions: []))
        #expect(!ToolVersionGate.accepts("", testedVersions: ["1.5.27"]))
        #expect(!ToolVersionGate.accepts("42", testedVersions: ["42"]))
        #expect(!ToolVersionGate.accepts(".1.5.28", testedVersions: ["1.5.27"]))
        #expect(!ToolVersionGate.accepts("1.5.28.", testedVersions: ["1.5.27"]))
        #expect(!ToolVersionGate.accepts("1..5.28", testedVersions: ["1.5.27"]))
        #expect(!ToolVersionGate.accepts("-1.5.28", testedVersions: ["1.5.27"]))
        #expect(!ToolVersionGate.accepts("agy -1.5.28", testedVersions: ["1.5.27"]))
        #expect(!ToolVersionGate.accepts("(-1.5.28)", testedVersions: ["1.5.27"]))
        #expect(!ToolVersionGate.accepts("--1.5.28", testedVersions: ["1.5.27"]))
        #expect(!ToolVersionGate.accepts("1.5.28-alpha", testedVersions: ["1.5.28"]))
        #expect(!ToolVersionGate.accepts("0.169.0-rc1", testedVersions: ["0.169.0"]))
        #expect(!ToolVersionGate.accepts("0.169.0-untested", testedVersions: ["0.169.0"]))
        #expect(!ToolVersionGate.accepts("1.5.28-alpha", testedVersions: ["1.5.27"]))
        #expect(!ToolVersionGate.accepts("1.5.28\u{0000}0.0.1", testedVersions: ["1.5.27"]))
        #expect(!ToolVersionGate.accepts("1.99999999999999999999999999.0", testedVersions: ["1.5.27"]))
    }

    @Test("extracts dotted numeric version strings cleanly")
    func extractsVersionNumber() {
        #expect(ToolVersionGate.versionNumber(in: "codex 9.8.7 (built)") == "9.8.7")
        #expect(ToolVersionGate.versionNumber(in: "v0.1.2") == "0.1.2")
        #expect(ToolVersionGate.versionNumber(in: "2.1.340 (Claude Code)") == "2.1.340")
        #expect(ToolVersionGate.versionNumber(in: "unknown") == nil)
        #expect(ToolVersionGate.versionNumber(in: ".1.2.3") == nil)
        #expect(ToolVersionGate.versionNumber(in: "1.2.3.") == nil)
        #expect(ToolVersionGate.versionNumber(in: "1..2.3") == nil)
        #expect(ToolVersionGate.versionNumber(in: "-1.2.3") == nil)
        #expect(ToolVersionGate.versionNumber(in: "(-1.2.3)") == nil)
        #expect(ToolVersionGate.versionNumber(in: "--1.2.3") == nil)
        #expect(ToolVersionGate.versionNumber(in: "1.5.28-alpha") == nil)
        #expect(ToolVersionGate.versionNumber(in: "1.5.28\u{0000}0.0.1") == nil)
        #expect(ToolVersionGate.versionNumber(in: "42") == nil)
    }
}
