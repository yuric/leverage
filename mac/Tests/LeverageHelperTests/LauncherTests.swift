import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The launcher starts and stops a seat the app runs (L62, L588, L589,
/// PK-7, CL-23). The runner is the stand-in runner, which records its
/// arguments and environment and runs until it is stopped.
@Suite("Launcher", .timeLimit(.minutes(Patience.minutes(1))))
struct LauncherTests {
    private struct Seat {
        let seat = UUID()
        let credential = UUID()
    }

    /// A start_seat request for a builder on a Claude login whose folder
    /// the add made.
    private func startRequest(_ rig: HelperRig, _ seat: Seat, provider: Provider = .claude) throws -> HelperRequest {
        if ProviderCatalog.entry(for: provider.rawValue)?.accountFolderVariable.value != nil {
            _ = try rig.folders.createFresh(for: seat.credential)
        }
        return helperRequest(
            .startSeat, seat: seat.seat, credential: seat.credential,
            params: .init(provider: provider, role: .builder, model: "model-from-the-seat", effort: nil))
    }

    private func startedRunner(_ rig: HelperRig, count: Int = 1) async throws -> [StandInRunnerStart] {
        _ = try await eventually { try rig.tools.runnerStarts().count >= count }
        return try rig.tools.runnerStarts()
    }

    @Test("the seat token goes to the runner on its standard input, in no environment or argument; the helper's nowhere")
    func tokenOnStandardInputOnly() async throws {
        let rig = try HelperRig()
        let seat = Seat()
        let launcher = rig.launcher()

        let result = await launcher.start(try startRequest(rig, seat))
        let start = try #require(try await startedRunner(rig).first)
        defer { kill(start.pid, SIGKILL); kill(start.childPid, SIGKILL) }

        #expect(result.outcome == .finished)
        // A same-user process can read another's startup environment, so
        // the token is never in it.
        #expect(start.stdinFirstLine == MadeUp.seatToken)
        #expect(start.env[EnvironmentKeys.seatToken] == nil)
        #expect(!start.argv.contains { $0.contains(MadeUp.seatToken) })
        for (name, value) in start.env {
            #expect(!value.contains(MadeUp.seatToken), "the seat token is in \(name)")
            #expect(!value.contains(MadeUp.helperToken), "the helper's token is in \(name)")
            #expect(!value.contains("lvo_"), "an owner session is in \(name)")
        }
        #expect(start.env[EnvironmentKeys.helperToken] == nil)
        // Only the developer check may lift the account-folder rule (PV-6).
        #expect(start.env[EnvironmentKeys.devToolLogin] == nil)
        #expect(start.env["SOME_OTHER_SECRET"] == nil)

        #expect(start.env[EnvironmentKeys.seatRole] == "builder")
        #expect(start.env[EnvironmentKeys.provider] == "claude")
        #expect(start.env[EnvironmentKeys.model] == "model-from-the-seat")
        #expect(start.env[EnvironmentKeys.effort] == nil)
        #expect(start.env[EnvironmentKeys.toolPath] == rig.tools.tool("claude").path)
        #expect(start.env[EnvironmentKeys.settingsDir] == rig.folders.folder(for: seat.credential).path)
        #expect(start.env[EnvironmentKeys.apiURL] == rig.settings.apiBaseURL.absoluteString)
        #expect(start.env[EnvironmentKeys.workRoot] == rig.support.appendingPathComponent("work").path)
        #expect(start.env[EnvironmentKeys.toolDir] == rig.toolDir.path)
        #expect(start.env["HOME"] == rig.home.path)
        #expect(start.env["USER"] == "standin-user")

        // The request the launcher builds carries no token: not in its
        // arguments, not in its environment.
        let made = launcher.runnerRequest(
            seatID: seat.seat, params: try startRequest(rig, Seat()).params,
            tool: LocatedTool(path: rig.tools.tool("claude").path, version: "1"), accountFolder: nil)
        #expect(!made.arguments.contains { $0.contains(MadeUp.seatToken) })
        #expect(!made.executable.contains(MadeUp.seatToken))
        #expect(made.environment[EnvironmentKeys.seatToken] == nil)
        #expect(!made.environment.values.contains { $0.contains(MadeUp.seatToken) })
        #expect(made.environment[EnvironmentKeys.seatID] == seat.seat.contractString,
                "the runner keeps its unsent mention costs under its seat")

        let started = try #require(rig.calls(.reportRunStarted).first)
        #expect(started.path["id"] == seat.seat.contractString)
        #expect(started.body?["credential_id"]?.stringValue == seat.credential.contractString)
        #expect(started.body?["tool_version"]?.stringValue == "0.0.1 (Claude Code stand-in)")
        #expect(!rig.everythingSent().contains(MadeUp.seatToken))
        await launcher.stopAll()
    }

    @Test("a seat of each of the four roles starts alike: the same keys, the token on standard input, its role named")
    func fourRolesStartAlike() async throws {
        let rig = try HelperRig()
        let launcher = rig.launcher()
        let roles: [SeatRole] = [.builder, .reviewer, .orchestrator, .planner]
        let seats = roles.map { _ in Seat() }
        for seat in seats { _ = try rig.folders.createFresh(for: seat.credential) }

        var finished: [Bool] = []
        for (role, seat) in zip(roles, seats) {
            let result = await launcher.start(helperRequest(
                .startSeat, seat: seat.seat, credential: seat.credential,
                params: .init(provider: .claude, role: role, model: "model-from-the-seat", effort: nil)))
            finished.append(result.outcome == .finished)
        }
        var starts: [StandInRunnerStart] = []
        defer { for start in starts { kill(start.pid, SIGKILL); kill(start.childPid, SIGKILL) } }
        starts = try await startedRunner(rig, count: roles.count)

        #expect(finished == roles.map { _ in true })
        // Each start is matched to its seat by its credential, not by order.
        func start(of seat: Seat) throws -> StandInRunnerStart {
            try #require(starts.first { $0.env[EnvironmentKeys.credentialID] == seat.credential.contractString })
        }
        let baseline = Set(try start(of: seats[0]).env.keys)
        for (role, seat) in zip(roles, seats) {
            let run = try start(of: seat)
            #expect(run.env[EnvironmentKeys.seatRole] == role.rawValue)
            #expect(run.stdinFirstLine == MadeUp.seatToken)
            #expect(run.env[EnvironmentKeys.seatToken] == nil)
            #expect(!run.argv.contains { $0.contains(MadeUp.seatToken) })
            #expect(run.env[EnvironmentKeys.helperToken] == nil)
            #expect(run.env[EnvironmentKeys.provider] == "claude")
            #expect(run.env[EnvironmentKeys.model] == "model-from-the-seat")
            #expect(run.env[EnvironmentKeys.settingsDir] == rig.folders.folder(for: seat.credential).path)
            #expect(run.env[EnvironmentKeys.continueTaskID] == nil)
            #expect(run.env[EnvironmentKeys.continueReviewID] == nil)
            #expect(Set(run.env.keys) == baseline, "the environment keys of a \(role.rawValue) seat differ")
        }
        await launcher.stopAll()
    }

    @Test("a Gemini seat gets its isolated account settings folder")
    func folderForGemini() async throws {
        let rig = try HelperRig()
        let seat = Seat()
        let launcher = rig.launcher()

        let result = await launcher.start(try startRequest(rig, seat, provider: .gemini))
        let start = try #require(try await startedRunner(rig).first)

        #expect(result.outcome == .finished)
        #expect(start.env[EnvironmentKeys.settingsDir] == rig.folders.folder(for: seat.credential).path)
        #expect(start.env[EnvironmentKeys.toolPath] == rig.tools.tool("agy").path)
        await launcher.stopAll()
    }

    @Test("a stop ends the run and everything it started, and reports it stopped")
    func stopEndsTheRun() async throws {
        let rig = try HelperRig()
        let seat = Seat()
        let launcher = rig.launcher()
        _ = await launcher.start(try startRequest(rig, seat))
        let start = try #require(try await startedRunner(rig).first)
        #expect(isAlive(start.pid) && isAlive(start.childPid))

        let result = await launcher.stop(helperRequest(.stopSeat, seat: seat.seat))

        #expect(result.outcome == .finished)
        #expect(await eventually { !isAlive(start.pid) && !isAlive(start.childPid) })
        let stopped = try #require(rig.calls(.reportRunStopped).first)
        #expect(stopped.path["id"] == seat.seat.contractString)
        #expect(stopped.body?["stop_reason"]?.stringValue == "stopped")
        #expect(stopped.body?["credential_id"]?.stringValue == seat.credential.contractString)
        #expect(await launcher.runningSeats().isEmpty)
    }

    @Test("a run that ends by itself is reported stopped as finished")
    func runEndsByItself() async throws {
        let rig = try HelperRig()
        let seat = Seat()
        let launcher = rig.launcher()
        _ = await launcher.start(try startRequest(rig, seat))
        let start = try #require(try await startedRunner(rig).first)

        // The stand-in runner exits 0 when its child ends.
        kill(start.childPid, SIGKILL)

        #expect(await eventually { !rig.calls(.reportRunStopped).isEmpty })
        let stopped = try #require(rig.calls(.reportRunStopped).first)
        #expect(stopped.body?["stop_reason"]?.stringValue == "finished")
        #expect(await launcher.runningSeats().isEmpty)
    }

    @Test("an immediate error is reported after the server answers the run's start")
    func immediateErrorAfterStart() async throws {
        let rig = try HelperRig(runner: URL(fileURLWithPath: "/usr/bin/false"))
        let seat = Seat()
        let launcher = rig.launcher()
        let startAnswered = Locked(false)
        let answeredWhenStopped = Locked<Bool?>(nil)
        rig.api.script {
            $0.reportRunStarted = { id, _, key in
                // Let the process finish while the start report is in flight.
                _ = await launcher.registry.run(for: id)?.process.wait()
                _ = await eventually(within: 1) { answeredWhenStopped.value != nil }
                startAnswered.value = true
                return .completed(.object([:]), key: key.value, command: .reportRunStarted)
            }
            $0.reportRunStopped = { _, _, key in
                answeredWhenStopped.value = startAnswered.value
                return .completed(.object([:]), key: key.value, command: .reportRunStopped)
            }
        }

        let result = await launcher.start(try startRequest(rig, seat))
        #expect(result.outcome == .finished)
        #expect(await eventually { answeredWhenStopped.value != nil })
        #expect(answeredWhenStopped.value == true)
        #expect(rig.calls(.reportRunStopped).first?.body?["stop_reason"]?.stringValue == "error")
        #expect(await launcher.runningSeats().isEmpty)
    }

    @Test("a repeated seat-token answer carries no token: it is asked once more, and with none no run starts")
    func repeatedPickupStartsNoRun() async throws {
        let rig = try HelperRig()
        rig.api.script {
            $0.issueSeatToken = { request, key in
                .completed(
                    .repeated(SeatTokenPickupRepeated(helperRequestID: request, seatID: UUID())),
                    key: key.value, command: .issueSeatToken)
            }
        }
        let launcher = rig.launcher()

        let result = await launcher.start(try startRequest(rig, Seat()))

        #expect(result.outcome == .failed)
        let pickups = rig.calls(.issueSeatToken)
        #expect(pickups.count == 2)
        #expect(Set(pickups.compactMap(\.key)).count == 2)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try rig.tools.runnerStarts().isEmpty)
        #expect(rig.calls(.reportRunStarted).isEmpty)
        #expect(await launcher.runningSeats().isEmpty)
    }

    @Test("a seat token that is empty or holds a control character starts no run and is never written")
    func seatTokenNotOneLineStartsNoRun() async throws {
        for bad in ["", "lvs_madeUpFirst\nLEVERAGE_INJECTED", "lvs_madeUp\u{7F}Tail"] {
            let rig = try HelperRig()
            let log = CapturedLog()
            rig.api.script {
                $0.issueSeatToken = { request, key in
                    .completed(
                        .shown(SeatTokenPickup(helperRequestID: request, seatID: UUID(), seatToken: bad)),
                        key: key.value, command: .issueSeatToken)
                }
            }
            let launcher = Launcher(api: rig.api, settings: rig.settings, timings: fastTimings, log: log.log)

            let result = await launcher.start(try startRequest(rig, Seat()))

            #expect(result.outcome == .failed)
            try await Task.sleep(for: .milliseconds(300))
            #expect(try rig.tools.runnerStarts().isEmpty)
            #expect(rig.calls(.reportRunStarted).isEmpty)
            #expect(log.text.contains("is not one line of text"))
            #expect(bad.isEmpty || !log.text.contains("lvs_madeUp"))
        }
    }

    @Test("a run that cannot be started fails its start, and the helper's log says why")
    func startFailureIsLogged() async throws {
        let rig = try HelperRig()
        let log = CapturedLog()
        // A file where the logs folder goes, so the start fails before the
        // runner does; any start error takes this path.
        let logs = rig.settings.logsFolder
        try FileManager.default.createDirectory(at: logs.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: logs)
        // The error the launcher will meet, as this system words it.
        var met: String?
        do {
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        } catch {
            met = "\(error)"
        }
        // Up to the address of the error under it, which differs each time.
        let reason = try #require(met?.components(separatedBy: "NSUnderlyingError=0x").first)
        let launcher = Launcher(api: rig.api, settings: rig.settings, timings: fastTimings, log: log.log)
        let seat = Seat()

        let result = await launcher.start(try startRequest(rig, seat))

        #expect(result.outcome == .failed)
        #expect(try rig.tools.runnerStarts().isEmpty)
        // The error itself follows the colon.
        #expect(reason.contains(logs.lastPathComponent))
        #expect(
            log.text.contains("could not start the run of seat \(seat.seat.contractString): \(reason)"),
            "\(log.text)")
        #expect(!log.text.contains("lvs_"))
    }

    @Test("a refused seat-token pickup starts no run")
    func refusedPickupStartsNoRun() async throws {
        let rig = try HelperRig()
        rig.api.script {
            $0.issueSeatToken = { _, key in
                .refused(Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value, command: .issueSeatToken)
            }
        }
        let launcher = rig.launcher()

        let result = await launcher.start(try startRequest(rig, Seat()))

        #expect(result.outcome == .failed)
        #expect(try rig.tools.runnerStarts().isEmpty)
    }

    @Test("a seat whose tool is not installed fails to start, and no token is asked for")
    func missingToolStartsNothing() async throws {
        let rig = try HelperRig(emptyToolDir: true)
        let launcher = rig.launcher()

        let result = await launcher.start(try startRequest(rig, Seat()))

        #expect(result.outcome == .failed)
        #expect(result.checks == [HelperCheckResult(check: .toolInstalled, passed: false, failure: .notInstalled)])
        #expect(rig.calls(.issueSeatToken).isEmpty)
    }

    // ADR 0022: the launcher branches on the harness's runtime before it
    // locates anything. Only a command-line tool is run today; an API token
    // runs on opencode's (ADR 0024 item 1).
    @Test("every login and every API token runs on a command-line harness")
    func runtimeOfEachProvider() {
        for provider in Provider.allCases {
            #expect(Launcher.harnessRuntime(for: provider) == .cliTool, "\(provider)")
        }
    }

    @Test("a seat whose harness runs on Leverage's own loop is refused before anything is located or asked for")
    func leverageLoopStartsNothing() async throws {
        let rig = try HelperRig()
        let launcher = Launcher(
            api: rig.api, settings: rig.settings, timings: fastTimings, log: quietLog, runtime: { _ in .leverageLoop })

        let result = await launcher.start(try startRequest(rig, Seat()))

        #expect(result.outcome == .failed)
        #expect(result.checks.isEmpty)
        #expect(result.toolVersion == nil)
        #expect(rig.calls(.issueSeatToken).isEmpty)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try rig.tools.runnerStarts().isEmpty)
        #expect(rig.calls(.reportRunStarted).isEmpty)
        #expect(await launcher.runningSeats().isEmpty)
    }

    @Test("a Claude seat whose login has no folder fails to start: the helper never falls back to the Mac's sign-in")
    func missingFolderStartsNothing() async throws {
        let rig = try HelperRig()
        let launcher = rig.launcher()
        let request = helperRequest(
            .startSeat, seat: UUID(), credential: UUID(), params: .init(provider: .claude, role: .reviewer))

        let result = await launcher.start(request)

        #expect(result.outcome == .failed)
        #expect(result.checks == [HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn)])
        #expect(rig.calls(.issueSeatToken).isEmpty)
    }

    @Test("a second start of a running seat replaces its run")
    func secondStartReplaces() async throws {
        let rig = try HelperRig()
        let seat = Seat()
        let launcher = rig.launcher()
        let request = try startRequest(rig, seat)
        _ = await launcher.start(request)
        let first = try #require(try await startedRunner(rig).first)

        _ = await launcher.start(helperRequest(
            .startSeat, seat: seat.seat, credential: seat.credential, params: request.params))
        let starts = try await startedRunner(rig, count: 2)

        #expect(starts.count == 2)
        #expect(await eventually { !isAlive(first.pid) })
        #expect(await launcher.runningSeats() == [seat.seat])
        await launcher.stopAll()
    }

    /// The sweep moves an idle seat to its first available account with a
    /// start, and the owner's Stop can reach the helper while that start is
    /// under way. The stop waits for the start, then stops the run it
    /// began, and reports it on the new account; the new run is never left
    /// running with no stop to end it.
    @Test("a stop that comes while a start of the seat is under way stops the run that start began")
    func stopDuringStartStopsTheNewRun() async throws {
        let rig = try HelperRig()
        let seat = Seat()
        let moved = UUID()
        _ = try rig.folders.createFresh(for: moved)
        let pickups = Locked(0)
        let tokenMayGo = Locked(false)
        rig.api.script {
            $0.issueSeatToken = { request, key in
                if pickups.update({ $0 += 1; return $0 }) == 2 { _ = await eventually(within: 30) { tokenMayGo.value } }
                return .completed(
                    .shown(SeatTokenPickup(helperRequestID: request, seatID: seat.seat, seatToken: MadeUp.seatToken)),
                    key: key.value, command: .issueSeatToken)
            }
        }
        let launcher = rig.launcher()
        let request = try startRequest(rig, seat)
        _ = await launcher.start(request)
        let first = try #require(try await startedRunner(rig).first)

        let move = Task {
            await launcher.start(helperRequest(.startSeat, seat: seat.seat, credential: moved, params: request.params))
        }
        #expect(await eventually { pickups.value == 2 })
        let stop = Task { await launcher.stop(helperRequest(.stopSeat, seat: seat.seat)) }
        try await Task.sleep(for: .milliseconds(300))
        tokenMayGo.value = true

        #expect(await move.value.outcome == .finished)
        #expect(await stop.value.outcome == .finished)
        #expect(await eventually { !isAlive(first.pid) && !isAlive(first.childPid) })
        #expect(await launcher.runningSeats().isEmpty, "no run of the seat is left after the stop")
        let started = rig.calls(.reportRunStarted).compactMap { $0.body?["credential_id"]?.stringValue }
        #expect(started == [seat.credential.contractString, moved.contractString], "the move's run began")
        // The stand-in runner may be stopped before it records its start:
        // none it recorded is left alive.
        for start in try rig.tools.runnerStarts() {
            #expect(await eventually { !isAlive(start.pid) && !isAlive(start.childPid) })
        }
        let stopped = rig.calls(.reportRunStopped)
        #expect(stopped.count == 1, "the handed-over run's end is not reported")
        #expect(stopped.last?.body?["credential_id"]?.stringValue == moved.contractString)
        #expect(stopped.last?.body?["stop_reason"]?.stringValue == "stopped")
    }

    // MARK: Milestone 3: the run's account, model and work (HD-1, HD-9)

    @Test("a start names the request's credential, its account folder, the params' model and effort, and the task")
    func startNamesAccountAndWork() async throws {
        let rig = try HelperRig()
        let seat = Seat()
        let task = UUID()
        _ = try rig.folders.createFresh(for: seat.credential)
        // Another login's folder, which this run must not get.
        _ = try rig.folders.createFresh(for: UUID())
        let launcher = rig.launcher()

        let result = await launcher.start(helperRequest(
            .startSeat, seat: seat.seat, credential: seat.credential,
            params: .init(provider: .codex, role: .builder, model: "made-up-model", effort: "high", taskID: task)))
        let start = try #require(try await startedRunner(rig).first)

        #expect(result.outcome == .finished)
        #expect(start.env[EnvironmentKeys.credentialID] == seat.credential.contractString)
        #expect(start.env[EnvironmentKeys.settingsDir] == rig.folders.folder(for: seat.credential).path)
        #expect(start.env[EnvironmentKeys.provider] == "codex")
        #expect(start.env[EnvironmentKeys.toolPath] == rig.tools.tool("codex").path)
        #expect(start.env[EnvironmentKeys.model] == "made-up-model")
        #expect(start.env[EnvironmentKeys.effort] == "high")
        #expect(start.env[EnvironmentKeys.continueTaskID] == task.contractString)
        #expect(start.env[EnvironmentKeys.continueReviewID] == nil)
        await launcher.stopAll()
    }

    @Test("a start for a review to continue names the review, and a start with no work names none")
    func startNamesReviewOrNothing() async throws {
        let rig = try HelperRig()
        let reviewing = Seat()
        let idle = Seat()
        let review = UUID()
        _ = try rig.folders.createFresh(for: reviewing.credential)
        _ = try rig.folders.createFresh(for: idle.credential)
        let launcher = rig.launcher()

        _ = await launcher.start(helperRequest(
            .startSeat, seat: reviewing.seat, credential: reviewing.credential,
            params: .init(provider: .claude, role: .reviewer, reviewID: review)))
        _ = await launcher.start(helperRequest(
            .startSeat, seat: idle.seat, credential: idle.credential, params: .init(provider: .claude, role: .builder)))
        let starts = try await startedRunner(rig, count: 2)
        func started(_ seat: Seat) -> StandInRunnerStart? {
            starts.first { $0.env[EnvironmentKeys.settingsDir] == rig.folders.folder(for: seat.credential).path }
        }

        let first = try #require(started(reviewing))
        #expect(first.env[EnvironmentKeys.credentialID] == reviewing.credential.contractString)
        #expect(first.env[EnvironmentKeys.continueReviewID] == review.contractString)
        #expect(first.env[EnvironmentKeys.continueTaskID] == nil)
        let second = try #require(started(idle))
        #expect(second.env[EnvironmentKeys.credentialID] == idle.credential.contractString)
        #expect(second.env[EnvironmentKeys.continueReviewID] == nil)
        #expect(second.env[EnvironmentKeys.continueTaskID] == nil)
        // The model and effort are the tool's own when the params name none.
        #expect(second.env[EnvironmentKeys.model] == nil)
        #expect(second.env[EnvironmentKeys.effort] == nil)
        await launcher.stopAll()
    }

    // MARK: Milestone 3: the hand-over (HD-2, HD-10)

    @Test("a start for a seat whose run is alive asks for the token first, then stops the old run, then starts the new, and reports no run stopped")
    func handOverOrder() async throws {
        let rig = try HelperRig()
        let seat = Seat()
        let next = UUID()
        _ = try rig.folders.createFresh(for: next)
        let launcher = rig.launcher()
        _ = await launcher.start(try startRequest(rig, seat))
        let first = try #require(try await startedRunner(rig).first)
        let oldRunAliveAtPickup = Flags()
        rig.api.script {
            $0.issueSeatToken = { request, key in
                oldRunAliveAtPickup.append(isAlive(first.pid))
                return .completed(
                    .shown(SeatTokenPickup(helperRequestID: request, seatID: seat.seat, seatToken: MadeUp.seatToken)),
                    key: key.value, command: .issueSeatToken)
            }
        }

        let result = await launcher.start(helperRequest(
            .startSeat, seat: seat.seat, credential: next, params: .init(provider: .claude, role: .builder)))
        let starts = try await startedRunner(rig, count: 2)

        #expect(result.outcome == .finished)
        #expect(oldRunAliveAtPickup.values == [true])
        #expect(await eventually { !isAlive(first.pid) && !isAlive(first.childPid) })
        let second = try #require(starts.first { $0.pid != first.pid })
        #expect(second.env[EnvironmentKeys.credentialID] == next.contractString)
        #expect(isAlive(second.pid))
        try await Task.sleep(for: .milliseconds(300))
        // The old run's end is not reported: the new run's start follows.
        #expect(rig.calls(.reportRunStopped).isEmpty)
        #expect(rig.calls(.reportRunStarted).count == 2)
        #expect(rig.calls(.reportRunStarted).last?.body?["credential_id"]?.stringValue == next.contractString)
        #expect(await launcher.runningSeats() == [seat.seat])
        await launcher.stopAll()
    }

    @Test("a role change to or from General replaces the run without reporting a stop",
          arguments: [SeatRole.builder, .general])
    func generalRoleChangeHandsOver(oldRole: SeatRole) async throws {
        let rig = try HelperRig()
        let seat = Seat()
        _ = try rig.folders.createFresh(for: seat.credential)
        let launcher = rig.launcher()
        let newRole: SeatRole = oldRole == .general ? .builder : .general
        let firstRequest = helperRequest(
            .startSeat, seat: seat.seat, credential: seat.credential, params: .init(provider: .gemini, role: oldRole))
        let nextRequest = helperRequest(
            .startSeat, seat: seat.seat, credential: seat.credential, params: .init(provider: .gemini, role: newRole))

        do {
            let firstResult = await launcher.start(firstRequest)
            try #require(firstResult.outcome == .finished)
            let first = try #require(try await startedRunner(rig).first)
            #expect(first.env[EnvironmentKeys.seatRole] == oldRole.rawValue)
            #expect(isAlive(first.pid))

            let nextResult = await launcher.start(nextRequest)
            try #require(nextResult.outcome == .finished)
            let starts = try await startedRunner(rig, count: 2)
            let replacement = try #require(starts.first { $0.pid != first.pid })
            #expect(starts.count == 2)
            #expect(await eventually { !isAlive(first.pid) && !isAlive(first.childPid) })
            #expect(replacement.env[EnvironmentKeys.seatRole] == newRole.rawValue)
            #expect(isAlive(replacement.pid))
            #expect(await launcher.runningSeats() == [seat.seat])
            #expect(rig.calls(.reportRunStarted).map { $0.path["id"] } == Array(repeating: seat.seat.contractString, count: 2))
            #expect(rig.calls(.reportRunStopped).isEmpty)
        } catch {
            await launcher.stopAll()
            throw error
        }
        await launcher.stopAll()
    }

    @Test("a General launch passes through the task or review to continue")
    func generalContinuesWork() throws {
        let rig = try HelperRig()
        let seat = Seat()
        let launcher = rig.launcher()
        let tool = LocatedTool(path: rig.tools.tool("claude").path, version: "1")
        let task = UUID()
        let review = UUID()

        let building = launcher.runnerRequest(
            seatID: seat.seat,
            params: .init(provider: .claude, role: .general, taskID: task), tool: tool, accountFolder: nil)
        let reviewing = launcher.runnerRequest(
            seatID: seat.seat,
            params: .init(provider: .claude, role: .general, reviewID: review), tool: tool, accountFolder: nil)

        #expect(building.environment[EnvironmentKeys.seatRole] == "general")
        #expect(building.environment[EnvironmentKeys.continueTaskID] == task.contractString)
        #expect(building.environment[EnvironmentKeys.continueReviewID] == nil)
        #expect(reviewing.environment[EnvironmentKeys.seatRole] == "general")
        #expect(reviewing.environment[EnvironmentKeys.continueTaskID] == nil)
        #expect(reviewing.environment[EnvironmentKeys.continueReviewID] == review.contractString)
    }

    @Test("a hand-over whose token is not given leaves the old run as it was")
    func handOverWithNoTokenKeepsTheRun() async throws {
        let rig = try HelperRig()
        let seat = Seat()
        let launcher = rig.launcher()
        _ = await launcher.start(try startRequest(rig, seat))
        let first = try #require(try await startedRunner(rig).first)
        rig.api.script {
            $0.issueSeatToken = { _, key in
                .refused(Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value, command: .issueSeatToken)
            }
        }

        let result = await launcher.start(try startRequest(rig, Seat(), provider: .claude).withSeat(seat.seat))

        #expect(result.outcome == .failed)
        try await Task.sleep(for: .milliseconds(300))
        #expect(isAlive(first.pid))
        #expect(try rig.tools.runnerStarts().count == 1)
        #expect(rig.calls(.reportRunStopped).isEmpty)
        #expect(await launcher.runningSeats() == [seat.seat])
        await launcher.stopAll()
    }

    @Test("the runner's standard output does not go to the seat's log; its standard error does")
    func onlyStandardErrorToTheLog() async throws {
        let rig = try HelperRig()
        let seat = Seat()
        let script = rig.folder.url.appendingPathComponent("two-outputs-runner.sh")
        try Data("""
            #!/bin/sh
            echo "MADE-UP-STANDARD-OUTPUT"
            echo "MADE-UP-STANDARD-ERROR" >&2
            exit 0

            """.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        rig.settings.runnerPath = script.path
        let launcher = rig.launcher()

        _ = await launcher.start(try startRequest(rig, seat))

        #expect(await eventually { !rig.calls(.reportRunStopped).isEmpty })
        let log = try String(contentsOf: launcher.logFile(for: seat.seat), encoding: .utf8)
        #expect(log.contains("MADE-UP-STANDARD-ERROR"))
        #expect(!log.contains("MADE-UP-STANDARD-OUTPUT"))
        #expect(rig.calls(.reportRunStopped).first?.body?["stop_reason"]?.stringValue == "finished")
        #expect(await launcher.runningSeats().isEmpty)
    }

    @Test("stopping every run ends them all and reports each stopped")
    func stopAll() async throws {
        let rig = try HelperRig()
        let launcher = rig.launcher()
        _ = await launcher.start(try startRequest(rig, Seat()))
        _ = await launcher.start(try startRequest(rig, Seat(), provider: .codex))
        let starts = try await startedRunner(rig, count: 2)

        await launcher.stopAll()

        #expect(starts.count == 2)
        for start in starts {
            #expect(await eventually { !isAlive(start.pid) && !isAlive(start.childPid) })
        }
        #expect(rig.calls(.reportRunStopped).count == 2)
        #expect(await launcher.runningSeats().isEmpty)
    }

    @Test("each run's output goes to its own log file in the support folder")
    func runLog() async throws {
        let rig = try HelperRig()
        let seat = Seat()
        let launcher = rig.launcher()
        _ = await launcher.start(try startRequest(rig, seat))
        _ = try await startedRunner(rig)

        let log = rig.support.appendingPathComponent("logs/seat-\(seat.seat.contractString).log")
        #expect(FileManager.default.fileExists(atPath: log.path))
        await launcher.stopAll()
    }
}

/// Values appended from any task.
final class Flags: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Bool] = []

    func append(_ value: Bool) { lock.withLock { stored.append(value) } }
    var values: [Bool] { lock.withLock { stored } }
}

extension HelperRequest {
    /// The same request for another seat.
    func withSeat(_ seat: UUID) -> HelperRequest {
        HelperRequest(
            id: id, kind: kind, seatID: seat, credentialID: credentialID, state: state, requestedAt: requestedAt,
            pickedUpAt: pickedUpAt, params: params)
    }
}
