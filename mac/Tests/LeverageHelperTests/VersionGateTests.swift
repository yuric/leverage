import Testing

@testable import LeverageHelper

@Suite("Reader version gate")
struct VersionGateTests {
    @Test func acceptsSameMajorAtOrAboveTestedVersions() {
        #expect(VersionGate.accepts("2.1.325 (Claude Code)", testedVersions: ["2.1.325"]))
        #expect(VersionGate.accepts("codex-cli 0.169.0", testedVersions: ["Codex 0.169.0"]))
        #expect(VersionGate.accepts("2.1.3250", testedVersions: ["2.1.325"]))
        #expect(VersionGate.accepts("1.5.28", testedVersions: ["1.5.27"]))
        #expect(VersionGate.accepts("2.1.341 (Claude Code)", testedVersions: ["2.1.325", "2.1.340"]))
        #expect(VersionGate.accepts("codex-cli 0.175.0", testedVersions: ["0.169.0", "0.174.0"]))
        #expect(VersionGate.accepts("grok 1.0.107", testedVersions: ["1.0.106"]))
        #expect(!VersionGate.accepts("1.5.26", testedVersions: ["1.5.27"]))
        #expect(!VersionGate.accepts("codex-cli 0.168.0", testedVersions: ["0.169.0", "0.174.0"]))
        #expect(!VersionGate.accepts("2.0.0", testedVersions: ["1.5.27"]))
        #expect(!VersionGate.accepts("3.0.0", testedVersions: ["2.1.325"]))
        #expect(!VersionGate.accepts("1.0.0", testedVersions: ["0.174.0"]))
        #expect(!VersionGate.accepts("2.1.325.1", testedVersions: ["2.1.325"]))
        #expect(!VersionGate.accepts("unknown", testedVersions: ["unknown"]))
        #expect(!VersionGate.accepts("2.1.325", testedVersions: []))
        #expect(!VersionGate.accepts(".1.5.28", testedVersions: ["1.5.27"]))
        #expect(!VersionGate.accepts("1.5.28.", testedVersions: ["1.5.27"]))
        #expect(!VersionGate.accepts("1..5.28", testedVersions: ["1.5.27"]))
        #expect(!VersionGate.accepts("-1.5.28", testedVersions: ["1.5.27"]))
    }
}
