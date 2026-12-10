import Foundation
import LeverageKit
import Testing

@testable import LeverageApp

@Suite("CredentialRow")
struct CredentialRowTests {
    private let now = Date(timeIntervalSince1970: 1_780_000_600)
    private let id = UUID()

    private func row(
        kind: CredentialKind = .login, provider: Provider = .codex, state: CredentialState = .active,
        reading: ReadingState = .ok, secondsOld: TimeInterval = 0, version: String? = nil,
        testedVersions: [String]? = nil, figures: [Figure] = [], resets: [Reset]? = nil, model: String? = nil,
        tables: ProviderTables = .generated
    ) -> CredentialRow {
        CredentialRow(
            CredentialWithReading(
                credential: Credential(id: id, kind: kind, provider: provider, name: "Work", state: state,
                                       position: 1, model: model),
                reading: CredentialReading(credentialID: id, observedAt: now.addingTimeInterval(-secondsOld),
                                           state: reading, toolVersion: version, figures: figures, resets: resets)),
            now: now, calendar: AgentFixtures.utc, locale: AgentFixtures.usEnglish, testedVersions: testedVersions,
            tables: tables)
    }

    @Test("each supplied figure has one tile and zero remains zero")
    func figures() throws {
        let later = now.addingTimeInterval(86_400)
        let figures = [
            Figure(label: "Five-hour session", kind: .limit, window: .fiveHour, percentUsed: 0, resetAt: later, value: nil),
            Figure(label: "Lifetime tokens", kind: .activity, window: nil, percentUsed: nil, resetAt: nil, value: .number(0)),
            Figure(label: "Reported value", kind: .allowance, window: nil, percentUsed: nil, resetAt: nil, value: .string("2 / 3")),
        ]
        let tiles = row(figures: figures).figures
        #expect(tiles.map(\.label) == figures.map(\.label))
        #expect(tiles.map(\.value) == ["0% used", "0", "2 / 3"])
        let first = try #require(tiles.first)
        let at = now
        let clock = ResetClock(now: { at }, calendar: AgentFixtures.utc, locale: AgentFixtures.usEnglish)
        #expect(first.resetLine == "Resets \(ResetTime.text(for: later, clock: clock)).")
    }

    @Test("resets distinguish missing, empty and zero, and tokens omit the line")
    func resets() {
        #expect(row().resetsLine == "Available resets: —")
        #expect(row(resets: []).resetsLine == "Available resets: 0")
        #expect(row(resets: [Reset(count: 0, kind: .full, expiresAt: nil)]).resetsLine == "Available resets: 0")
        #expect(row(resets: [Reset(count: 2, kind: .full, expiresAt: nil)]).resetsLine == "Available resets: 2 full")
        #expect(row(kind: .apiToken, provider: .openaiApi, resets: []).resetsLine == nil)
    }

    @Test("reading age appears only when strictly older than ten minutes")
    func age() {
        #expect(row(secondsOld: 600).ageLine == nil)
        #expect(row(secondsOld: -1).ageLine == nil)
        #expect(row(secondsOld: 601).ageLine != nil)
    }

    @Test("unavailable distinguishes a reader missing, a version mismatch and a temporary failure")
    func unavailable() {
        #expect(row(provider: .gemini, reading: .unavailable, testedVersions: []).readingLine ==
                "Unavailable. Leverage does not read usage for Gemini yet.")
        #expect(row(reading: .unavailable, version: "codex 9.8.7 (built)", testedVersions: ["v0.1.2"]).readingLine ==
                "Unavailable. Leverage has not been checked with Codex 9.8.7 yet.")
        #expect(row(reading: .unavailable, version: "codex 1.0.0 (built)", testedVersions: ["v0.1.2"]).readingLine ==
                "Unavailable. Leverage has not been checked with Codex 1.0.0 yet.")
        #expect(row(reading: .unavailable, version: "codex 0.1.1 (built)", testedVersions: ["v0.1.2"]).readingLine ==
                "Unavailable. Leverage has not been checked with Codex 0.1.1 yet.")
        #expect(row(reading: .unavailable, version: "codex 0.1.2 (built)", testedVersions: ["v0.1.2"]).readingLine ==
                "Unavailable right now.")
        #expect(row(reading: .unavailable, version: "codex 0.1.3 (built)", testedVersions: ["v0.1.2"]).readingLine ==
                "Unavailable right now.")
        #expect(row(reading: .unavailable, testedVersions: ["v0.1.2"]).readingLine == "Unavailable right now.")
        #expect(row(reading: .unavailable, version: "unknown", testedVersions: ["v0.1.2"]).readingLine ==
                "Unavailable right now.")
        #expect(row(reading: .unavailable, version: "codex 0.1.2-alpha", testedVersions: ["v0.1.2"]).readingLine ==
                "Unavailable right now.")
        #expect(row(kind: .apiToken, provider: .openrouter, reading: .unavailable).readingLine == "Unavailable right now.")
    }

    @Test("a signed-out reading leaves a login's status dot alone")
    func signedOutReading() {
        let active = row(reading: .signedOut)
        #expect(!active.isSignedOut)
        #expect(active.usage.isEmpty)
        #expect(active.readingLine == "Looked signed out when last read. Choose Verify to check.")
        #expect(row(state: .signedOut).isSignedOut)
    }

    @Test("a stopped token says to remove and add it again and has no sign-in action or model")
    func token() {
        // A token of a provider that does not carry out work: every one does
        // now, so the tables are the ones from before the switch-on (FR-071).
        let token = row(kind: .apiToken, provider: .openrouter, state: .signedOut, model: "Example", tables: .tokensOff)
        #expect(token.usage == "This token no longer works. Remove it and add it again.")
        #expect(token.tokenLine == "Not used for work yet. Leverage checks it and shows what its provider reports.")
        #expect(token.modelLine == nil)
        #expect(token.actions == [.rename, .verify, .remove])
    }

    @Test("a token whose provider runs work shows its model, its ceiling and that a build's commands can read it, and its ceiling can be changed")
    func workingToken() {
        let tables = ProviderTables.madeUp(tokensRunWork: [.claudeApi])
        let entry = AgentFixtures.token(id, name: "Work", model: "claude-sonnet-5-5", ceiling: "2.5", position: 1)
        let token = CredentialRow(entry, now: now, calendar: AgentFixtures.utc, locale: AgentFixtures.usEnglish, tables: tables)
        #expect(token.runsWork)
        #expect(token.modelLine == "Runs claude-sonnet-5-5")
        #expect(token.ceilingLine == "A run stops when it has spent $2.50.")
        #expect(token.ceiling == Decimal(string: "2.5"))
        #expect(token.keyLine == "Commands a build runs can read this token.")
        #expect(token.tokenLine == nil)
        #expect(token.actions == [.rename, .changeCeiling, .verify, .remove])

        // The same token while its provider does not run work (FR-071).
        let idle = CredentialRow(
            entry, now: now, calendar: AgentFixtures.utc, locale: AgentFixtures.usEnglish, tables: .tokensOff)
        #expect(!idle.runsWork)
        #expect(idle.tokenLine == "Not used for work yet. Leverage checks it and shows what its provider reports.")
        #expect(idle.modelLine == nil)
        #expect(idle.ceilingLine == nil)
        #expect(idle.keyLine == nil)
        #expect(idle.actions == [.rename, .verify, .remove])
    }

    @Test("a working token added before it had a model says it is not used for work, and how to give it one (ADR 0024 item 7)")
    func workingTokenWithoutModel() {
        let tables = ProviderTables.madeUp(tokensRunWork: [.claudeApi])
        let entry = AgentFixtures.token(id, name: "Work", model: nil, ceiling: nil, position: 1)
        let token = CredentialRow(entry, now: now, calendar: AgentFixtures.utc, locale: AgentFixtures.usEnglish, tables: tables)
        #expect(!token.runsWork)
        #expect(token.tokenLine == "Not used for work: it has no model. Remove it and add it again to choose one.")
        #expect(token.modelLine == nil)
        #expect(token.ceilingLine == nil)
        #expect(token.actions == [.rename, .verify, .remove])
    }

    @Test("a stopped working token keeps Verify and Remove and never offers Sign in again (FR-065)")
    func stoppedWorkingToken() {
        let tables = ProviderTables.madeUp(tokensRunWork: [.openrouter])
        let entry = AgentFixtures.token(id, name: "Work", provider: .openrouter, state: .signedOut, model: "x-ai/grok-4.7", position: 1)
        let token = CredentialRow(entry, now: now, calendar: AgentFixtures.utc, locale: AgentFixtures.usEnglish, tables: tables)
        #expect(!token.canSignInAgain)
        #expect(token.actions.contains(.verify) && token.actions.contains(.remove))
        #expect(!token.actions.contains(.signInAgain))
    }

    @Test("logins have four menu items and show the handoff model only when set")
    func login() {
        #expect(row().actions == [.rename, .verify, .signInAgain, .remove])
        #expect(row().modelLine == nil)
        #expect(row(model: "Example").modelLine == "Uses Example when work moves here from another provider")
    }
}
