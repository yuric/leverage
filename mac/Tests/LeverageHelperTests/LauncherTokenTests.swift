import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

/// The helper's side of the token channel (FR-069, ADR 0024 items 4, 6 and
/// 8): for a `start_seat` whose credential kind is `api_token`, the token
/// read from the vault goes once, as one line, to the runner's standard
/// input, which is then closed; the environment only says the kind. A login
/// keeps /dev/null. The runner here is `token_runner.sh`, which records the
/// sizes of what it read and never the bytes.
///
/// Most starts here use a login's provider, Claude, with the request's kind
/// set to `api_token`: the kind is what the helper goes by, never the
/// provider (ADR 0024 item 6); the runner refuses such a run itself. The
/// last tests start a token provider's run, which the helper finds opencode
/// for (ADR 0024 item 5).
@Suite("Launcher token channel", .timeLimit(.minutes(Patience.minutes(1))))
struct LauncherTokenTests {
    /// Made up, in the shape the other token tests use.
    static let token = "LVRG-TOKEN-5eedc0de4b1a"
    static let marker = "LVRG-TOKEN-"

    private struct Seat {
        let seat = UUID()
        let credential = UUID()
    }

    private func tokenRequest(_ seat: Seat, provider: Provider = .claude) -> HelperRequest {
        helperRequest(
            .startSeat, seat: seat.seat, credential: seat.credential,
            params: .init(provider: provider, credentialKind: .apiToken, role: .builder))
    }

    private func started(_ rig: HelperRig) async throws -> StandInTokenRunnerStart {
        _ = try await eventually { try rig.tools.tokenRunnerStarts().count == 1 }
        return try #require(try rig.tools.tokenRunnerStarts().first)
    }

    /// Everything the helper left where the token must never be: its log,
    /// the seat's log file and every body it sent.
    private func everythingPrinted(_ rig: HelperRig, _ log: CapturedLog, seat: Seat) -> String {
        let seatLog = rig.support.appendingPathComponent("logs/seat-\(seat.seat.contractString).log")
        return [
            log.text, rig.everythingSent(),
            (try? String(contentsOf: seatLog, encoding: .utf8)) ?? "",
        ].joined(separator: "\n")
    }

    @Test("the seat token and then the API token are written once to the runner's standard input, then closed")
    func tokenOnStandardInput() async throws {
        let rig = try HelperRig(tokenRunner: true)
        let log = CapturedLog()
        let vault = MemoryTokenVault()
        let seat = Seat()
        try vault.store(ProviderToken(provider: .claude, value: Self.token), credentialID: seat.credential)
        let launcher = Launcher(api: rig.api, settings: rig.settings, timings: fastTimings, log: log.log, vault: vault)

        let result = await launcher.start(tokenRequest(seat))
        let start = try await started(rig)
        // The stand-in reads to end of file, so its record proves the close.
        _ = await eventually { !rig.calls(.reportRunStopped).isEmpty }

        #expect(result.outcome == .finished)
        #expect(!start.stdinIsDevNull)
        #expect(start.inputBytes == MadeUp.seatToken.utf8.count + 1 + Self.token.utf8.count + 1)
        #expect(start.inputLines == 2)
        #expect(start.endsWithNewline)
        #expect(start.seatTokenLine == MadeUp.seatToken)
        #expect(start.linesHoldingMarker == [false, true])

        #expect(start.env[EnvironmentKeys.credentialKind] == "api_token")
        #expect(start.env[EnvironmentKeys.settingsDir] == nil)
        #expect(start.env[EnvironmentKeys.seatToken] == nil)
        for (name, value) in start.env {
            #expect(!value.contains(Self.marker), "the API token is in \(name)")
            #expect(!value.contains(MadeUp.seatToken), "the seat token is in \(name)")
        }
        #expect(!start.argv.contains { $0.contains(Self.marker) })
        #expect(!everythingPrinted(rig, log, seat: seat).contains(Self.marker))
        #expect(log.text.contains("started the run of seat \(seat.seat.contractString)"))
        await launcher.stopAll()
    }

    @Test("a login's runner reads only the seat token's line and is not told a credential kind")
    func loginReadsSeatTokenLine() async throws {
        let rig = try HelperRig(tokenRunner: true)
        let vault = MemoryTokenVault()
        let launcher = Launcher(api: rig.api, settings: rig.settings, timings: fastTimings, log: quietLog, vault: vault)
        let seats = [Seat(), Seat()]

        for (kind, seat) in zip([nil, CredentialKind.login], seats) {
            // A token stored for the same credential is never read for a login.
            try vault.store(ProviderToken(provider: .claude, value: Self.token), credentialID: seat.credential)
            _ = try rig.folders.createFresh(for: seat.credential)
            let result = await launcher.start(helperRequest(
                .startSeat, seat: seat.seat, credential: seat.credential,
                params: .init(provider: .claude, credentialKind: kind, role: .builder)))
            #expect(result.outcome == .finished)
        }
        _ = try await eventually { try rig.tools.tokenRunnerStarts().count == 2 }
        let starts = try rig.tools.tokenRunnerStarts()

        #expect(starts.count == 2)
        for start in starts {
            #expect(!start.stdinIsDevNull)
            #expect(start.inputLines == 1)
            #expect(start.inputBytes == MadeUp.seatToken.utf8.count + 1)
            #expect(start.seatTokenLine == MadeUp.seatToken)
            #expect(!start.holdsMarker)
            #expect(start.env[EnvironmentKeys.seatToken] == nil)
            #expect(start.env[EnvironmentKeys.credentialKind] == nil)
            #expect(seats.map { rig.folders.folder(for: $0.credential).path }
                .contains(start.env[EnvironmentKeys.settingsDir] ?? ""))
        }
        await launcher.stopAll()
    }

    @Test("a token missing from the vault, or saved for another provider, fails as a sign-in and starts nothing")
    func missingTokenStartsNothing() async throws {
        let rig = try HelperRig(tokenRunner: true)
        let log = CapturedLog()
        let vault = MemoryTokenVault()
        let other = Seat()
        try vault.store(ProviderToken(provider: .codex, value: Self.token), credentialID: other.credential)
        let launcher = Launcher(api: rig.api, settings: rig.settings, timings: fastTimings, log: log.log, vault: vault)

        for seat in [Seat(), other] {
            let result = await launcher.start(tokenRequest(seat))
            #expect(result.outcome == .failed)
            #expect(result.checks == [HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn)])
            #expect(result.toolVersion == "0.0.1 (Claude Code stand-in)")
        }

        // Nothing was asked for, so no running seat's token ended (HD-2).
        #expect(rig.calls(.issueSeatToken).isEmpty)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try rig.tools.tokenRunnerStarts().isEmpty)
        #expect(await launcher.runningSeats().isEmpty)
        #expect(log.text.contains("has no API token in the token store"))
        #expect(log.text.contains("was saved for another provider"))
        #expect(!log.text.contains(Self.marker))
    }

    @Test("an API token that holds a control character fails as a sign-in and starts nothing")
    func tokenNotOneLineStartsNothing() async throws {
        let rig = try HelperRig(tokenRunner: true)
        let log = CapturedLog()
        let vault = MemoryTokenVault()
        let seat = Seat()
        try vault.store(
            ProviderToken(provider: .claude, value: Self.token + "\nsecond line"), credentialID: seat.credential)
        let launcher = Launcher(api: rig.api, settings: rig.settings, timings: fastTimings, log: log.log, vault: vault)

        let result = await launcher.start(tokenRequest(seat))

        #expect(result.outcome == .failed)
        #expect(result.checks == [HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn)])
        // Refused before any seat's token was asked for (HD-2).
        #expect(rig.calls(.issueSeatToken).isEmpty)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try rig.tools.tokenRunnerStarts().isEmpty)
        #expect(log.text.contains("is not one line of text"))
        #expect(!log.text.contains(Self.marker))
    }

    @Test("a token store that cannot be read fails as a sign-in and logs no value")
    func unreadableVault() async throws {
        let rig = try HelperRig(tokenRunner: true)
        let log = CapturedLog()
        let launcher = Launcher(
            api: rig.api, settings: rig.settings, timings: fastTimings, log: log.log, vault: FailingVault())

        let result = await launcher.start(tokenRequest(Seat()))

        #expect(result.checks == [HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn)])
        #expect(rig.calls(.issueSeatToken).isEmpty)
        #expect(log.text.contains("the token store could not be read"))
    }

    @Test("the runner request of a token run says the kind and carries no token")
    func runnerRequestCarriesNoToken() throws {
        let rig = try HelperRig(tokenRunner: true)
        let launcher = rig.launcher()
        let made = launcher.runnerRequest(
            seatID: UUID(),
            params: .init(provider: .claude, credentialKind: .apiToken, role: .builder),
            tool: LocatedTool(path: rig.tools.tool("claude").path, version: "1"), accountFolder: nil)

        #expect(made.environment[EnvironmentKeys.credentialKind] == "api_token")
        #expect(made.environment[EnvironmentKeys.settingsDir] == nil)
        let login = launcher.runnerRequest(
            seatID: UUID(), params: .init(provider: .claude, role: .builder),
            tool: LocatedTool(path: rig.tools.tool("claude").path, version: "1"), accountFolder: nil)
        #expect(login.environment[EnvironmentKeys.credentialKind] == nil)
    }

    @Test("a token provider's start finds opencode, and the runner is told its version and the spend ceiling")
    func tokenProviderFindsOpenCode() async throws {
        let rig = try HelperRig(tokenRunner: true)
        let log = CapturedLog()
        let vault = MemoryTokenVault()
        let seat = Seat()
        try vault.store(ProviderToken(provider: .openrouter, value: Self.token), credentialID: seat.credential)
        let launcher = Launcher(api: rig.api, settings: rig.settings, timings: fastTimings, log: log.log, vault: vault)

        let result = await launcher.start(helperRequest(
            .startSeat, seat: seat.seat, credential: seat.credential,
            params: .init(
                provider: .openrouter, credentialKind: .apiToken, role: .builder,
                model: "anthropic/claude-sonnet-5.5", harness: .opencode, runSpendCeiling: "2.00")))
        let start = try await started(rig)

        #expect(result.outcome == .finished)
        // The version the helper read from the stand-in opencode's --version.
        #expect(result.toolVersion == "2.0.0-standin")
        #expect(start.env[EnvironmentKeys.toolPath] == rig.tools.tool("opencode").path)
        #expect(start.env[EnvironmentKeys.toolVersion] == "2.0.0-standin")
        #expect(start.env[EnvironmentKeys.runSpendCeiling] == "2.00")
        #expect(start.env[EnvironmentKeys.provider] == "openrouter")
        #expect(start.env[EnvironmentKeys.model] == "anthropic/claude-sonnet-5.5")
        #expect(start.env[EnvironmentKeys.settingsDir] == nil)
        #expect(start.inputLines == 2)
        #expect(start.linesHoldingMarker == [false, true])
        #expect(!start.env.values.contains { $0.contains(Self.marker) })
        #expect(!everythingPrinted(rig, log, seat: seat).contains(Self.marker))
        _ = await eventually { !rig.calls(.reportRunStarted).isEmpty }
        #expect(rig.calls(.reportRunStarted).first?.body?["tool_version"] == .string("2.0.0-standin"))
        await launcher.stopAll()
    }

    @Test("a login's start is told no spend ceiling, and a start that names another harness starts nothing")
    func ceilingAndHarness() async throws {
        let rig = try HelperRig(tokenRunner: true)
        let launcher = rig.launcher()
        let login = launcher.runnerRequest(
            seatID: UUID(),
            params: .init(provider: .claude, role: .builder, runSpendCeiling: "2.00"),
            tool: LocatedTool(path: rig.tools.tool("claude").path, version: "1"), accountFolder: nil)
        #expect(login.environment[EnvironmentKeys.runSpendCeiling] == nil)
        #expect(login.environment[EnvironmentKeys.toolVersion] == "1")

        let log = CapturedLog()
        let vault = MemoryTokenVault()
        let seat = Seat()
        try vault.store(ProviderToken(provider: .openrouter, value: Self.token), credentialID: seat.credential)
        let strict = Launcher(api: rig.api, settings: rig.settings, timings: fastTimings, log: log.log, vault: vault)
        let result = await strict.start(helperRequest(
            .startSeat, seat: seat.seat, credential: seat.credential,
            params: .init(provider: .openrouter, credentialKind: .apiToken, role: .builder, harness: .codex)))
        #expect(result.outcome == .failed)
        #expect(rig.calls(.issueSeatToken).isEmpty)
        #expect(log.text.contains("codex does not run openrouter's credentials"))
    }

    @Test("the helper removes every leftover run folder when it starts, never following a link out")
    func leftoverRunFoldersRemovedAtStart() async throws {
        let rig = try HelperRig()
        let outside = try rig.folder.folder("outside")
        let kept = outside.appendingPathComponent("kept.txt")
        try Data("kept".utf8).write(to: kept)
        let left = RunFolders.folder(supportFolder: rig.support.path, runID: UUID())
        try RunFolders.create(left)
        try Data("state".utf8).write(to: left.appendingPathComponent("opencode.db"))
        try FileManager.default.createSymbolicLink(
            at: left.appendingPathComponent("link-out"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(
            at: RunFolders.root(supportFolder: rig.support.path).appendingPathComponent("top-link"),
            withDestinationURL: outside)
        let log = CapturedLog()
        let runtime = HelperRuntime(api: rig.api, settings: rig.settings, timings: fastTimings, log: log.log)

        let running = Task { await runtime.run() }
        let emptied = try await eventually {
            try FileManager.default.contentsOfDirectory(
                atPath: RunFolders.root(supportFolder: rig.support.path).path).isEmpty
        }
        await runtime.shutdown()
        _ = await running.value

        #expect(emptied)
        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(log.text.contains("removed 2 leftover run folder(s)"))
    }
}

/// A vault whose store cannot be read, as a locked Keychain.
private struct FailingVault: TokenVault {
    struct Unavailable: Error {}
    func store(_ token: ProviderToken, credentialID: UUID) throws { throw Unavailable() }
    func read(credentialID: UUID) throws -> ProviderToken? { throw Unavailable() }
    func delete(credentialID: UUID) throws { throw Unavailable() }
    func savedItems() throws -> [TokenVaultItem] { throw Unavailable() }
    func mark(credentialID: UUID, workspaceID: UUID) throws { throw Unavailable() }
    func delete(credentialID: UUID, markedWith workspaceID: UUID) throws { throw Unavailable() }
}
