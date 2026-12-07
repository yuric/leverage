import Foundation
import LeverageKit

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Starts and stops the seats the app runs (L62, L588, L589, PK-7, CL-23).
///
/// A start finds the tool and the folder of the request's credential, picks
/// up a fresh seat token, and writes it as the first line of the standard
/// input of the `LeverageRunner` process it starts: never into its
/// environment, which any process of the same user can read, nor an
/// argument, a file, a log or a report. The helper's own token is never
/// passed on. The run is given
/// the credential, the model and effort of the request's `params`, and the
/// task or review to continue (plan HD-1, HD-9).
///
/// A start for a seat whose run is alive hands over (HD-2): the new token
/// first, which ends the old run's, then the old run is stopped as any run
/// is, then the new one starts; the old run's end is not reported (HD-10).
///
/// A run on an API token (the request's `credential_kind` is `api_token`)
/// gets no account folder. The helper reads the token from the token vault
/// and writes it once, as the line after the seat token's, to the runner's
/// standard input; the environment says only `LEVERAGE_CREDENTIAL_KIND`
/// (FR-069, ADR 0024 item 8). Either way the input is closed once written.
///
/// A seat's starts and stops are done one at a time, in the order they
/// reach the launcher (`SeatWork`), though the request loop does every
/// request at once. A stop that came while a start of the same seat was
/// under way would otherwise end the old run while the start went on to
/// begin a new one on another account: that run's token was issued before
/// the stop, the old run's report names a credential the seat is no
/// longer on, and nothing would ever stop the new run.
///
/// When a run ends by a stop or by itself, `report_run_stopped` says so;
/// when it ends with code 5 and its report line, the account stopped and
/// `InterruptionReporter` sends `report_limit` or `report_signed_out`
/// instead (HD-6, HD-10).
final class Launcher: Sendable {
    let api: any HelperAPI
    let settings: HelperSettings
    let timings: HelperTimings
    let log: Log
    let registry = RunRegistry()
    /// A seat's starts and stops, one at a time.
    private let seatWork = SeatWork()
    /// Where an API token's value is read at a start, and nowhere else.
    private let vault: any TokenVault
    private let now: @Sendable () -> Date
    /// The runtime of the harness that runs a provider's credential, or nil
    /// when no harness runs it (ADR 0022).
    private let runtime: @Sendable (Provider) -> HarnessRuntime?

    init(
        api: any HelperAPI, settings: HelperSettings, timings: HelperTimings, log: Log,
        vault: any TokenVault = MemoryTokenVault(),
        now: @escaping @Sendable () -> Date = { Date() },
        runtime: @escaping @Sendable (Provider) -> HarnessRuntime? = Launcher.harnessRuntime(for:)
    ) {
        self.api = api
        self.settings = settings
        self.timings = timings
        self.log = log
        self.vault = vault
        self.now = now
        self.runtime = runtime
    }

    /// The runtime of the one harness whose descriptor accepts `provider`'s
    /// credential; nil when none does, or more than one. The runner asks
    /// `ProviderTables` the same question.
    static func harnessRuntime(for provider: Provider) -> HarnessRuntime? {
        ProviderTables.generated.harness(for: provider)?.runtime
    }

    private var locator: ToolLocator { ToolLocator(settings: settings, timings: timings) }

    func runningSeats() async -> [UUID] { await registry.seats }

    // MARK: Start

    func start(_ request: HelperRequest) async -> HelperRequestResult {
        guard let seat = request.seatID else { return await startRun(request) }
        return await seatWork.one(for: seat) { await self.startRun(request) }
    }

    private func startRun(_ request: HelperRequest) async -> HelperRequestResult {
        func failed(_ checks: [HelperCheckResult] = [], version: String? = nil) -> HelperRequestResult {
            HelperRequestResult(outcome: .failed, checks: checks, toolVersion: version)
        }
        guard let seat = request.seatID, let credential = request.credentialID,
              request.params.role != nil, let provider = request.params.provider
        else {
            log.error("start_seat request \(request.id.contractString) lacks its seat, credential or role")
            return failed()
        }
        // The request says which kind of credential it is; the helper never
        // infers a token run (ADR 0024 item 6). None is a login, as before.
        let kind = request.params.credentialKind ?? .login
        // The harness's runtime decides what is located, before anything is
        // (ADR 0022). Only a command-line tool is run today.
        switch runtime(provider) {
        case .cliTool?:
            break
        case .leverageLoop?:
            log.error(
                "start_seat request \(request.id.contractString): \(provider.rawValue) runs on Leverage's own loop, "
                    + "which this helper cannot start yet")
            return failed()
        case nil:
            log.error(
                "start_seat request \(request.id.contractString): no harness runs \(provider.rawValue)'s "
                    + "\(kind.rawValue) yet")
            return failed()
        }
        // A request that names a harness names the one that runs its
        // provider (ADR 0024 item 6); any other is not started on a guess.
        if let named = request.params.harness, named != ProviderTables.generated.harness(for: provider)?.harness {
            log.error(
                "start_seat request \(request.id.contractString): \(named.rawValue) does not run "
                    + "\(provider.rawValue)'s credentials")
            return failed()
        }
        guard let entry = ProviderCatalog.entry(for: provider.rawValue) else {
            log.error(
                "start_seat request \(request.id.contractString): \(provider.rawValue) has no tool to run")
            return failed()
        }
        guard let tool = await locator.locate(entry) else {
            return failed([HelperCheckResult(check: .toolInstalled, passed: false, failure: .notInstalled)])
        }
        let notSignedIn = [HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn)]
        var accountFolder: URL?
        // A token's line, held only until it is written to the runner, and
        // zeroed however the start ends.
        var providerLine: Data?
        defer { if let count = providerLine?.count { providerLine?.resetBytes(in: 0..<count) } }
        switch kind {
        case .login:
            if entry.accountFolderVariable.value != nil {
                // Never the Mac's own sign-in: only the folder the add made.
                accountFolder = AccountFolders(supportFolder: settings.supportFolder).existing(for: credential)
                if accountFolder == nil { return failed(notSignedIn, version: tool.version) }
            }
        case .apiToken:
            // Read before the seat token is asked for, so a missing token
            // ends no running seat's token (HD-2).
            guard let value = readProviderToken(credential, provider: provider, request: request) else {
                return failed(notSignedIn, version: tool.version)
            }
            // Never a line the runner would read as more than the token.
            guard let line = try? StandardInputLine.framed(value) else {
                log.error(
                    "start_seat request \(request.id.contractString): the API token of credential "
                        + "\(credential.contractString) is not one line of text")
                return failed(notSignedIn, version: tool.version)
            }
            providerLine = line
        }

        // The token first (HD-2): when it is not given, a run of the seat
        // that is alive goes on as it was.
        guard let token = await pickUpSeatToken(request) else { return failed(version: tool.version) }
        guard var seatLine = try? StandardInputLine.framed(token) else {
            log.error("the seat token of request \(request.id.contractString) is not one line of text")
            return failed(version: tool.version)
        }
        defer { seatLine.resetBytes(in: 0..<seatLine.count) }
        // A start of a seat that is running hands its run over: the old
        // run's token has just ended, so its release is refused and it
        // gives nothing back (HD-2).
        if let earlier = await registry.run(for: seat) {
            await earlier.handOver()
            await registry.remove(earlier)
            log.info("handed the run of seat \(seat.contractString) over to a new run")
        }

        let process: RunningSubprocess
        do {
            try FileManager.default.createDirectory(at: settings.logsFolder, withIntermediateDirectories: true)
            let runner = runnerRequest(
                seatID: seat, params: request.params, tool: tool, accountFolder: accountFolder,
                credentialID: credential)
            // The seat token's line, then a token run's API token's line,
            // on standard input, closed at once (FR-069). The lines are
            // zeroed here and the start zeroes its input once written, so
            // no copy waits out a failed start.
            var input = Data(capacity: seatLine.count + (providerLine?.count ?? 0))
            input.append(seatLine)
            if let line = providerLine { input.append(line) }
            seatLine.resetBytes(in: 0..<seatLine.count)
            if let count = providerLine?.count { providerLine?.resetBytes(in: 0..<count) }
            process = try await Subprocess.start(runner, input: consume input)
        } catch {
            // Why, for the owner's log: the error names a path or how the
            // runner ended, never the tokens.
            log.error("could not start the run of seat \(seat.contractString): \(error)")
            return failed(version: tool.version)
        }
        let run = SeatRun(seatID: seat, credentialID: credential, toolVersion: tool.version, process: process)
        // In the registry before it is watched, so a run that ends at once
        // is not left in it.
        await registry.add(run)
        log.info("started the run of seat \(seat.contractString)")

        let started = Task {
            await self.send(.reportRunStarted, seat: seat) { key in
                try await self.api.reportRunStarted(
                    seatID: seat,
                    RunStartedReport(credentialID: credential, observedAt: self.now(), toolVersion: tool.version),
                    key: key)
            }
        }
        run.watch(with: Task { await self.watchUntilEnd(run, after: started) })
        await withTaskCancellationHandler { await started.value } onCancel: { started.cancel() }
        return HelperRequestResult(outcome: .finished, checks: [], toolVersion: tool.version)
    }

    /// The API token of `credential` from the vault; nil, logged without
    /// any value, when it is not there, cannot be read or was saved for
    /// another provider.
    private func readProviderToken(_ credential: UUID, provider: Provider, request: HelperRequest) -> String? {
        let stored: ProviderToken?
        do {
            stored = try vault.read(credentialID: credential)
        } catch {
            log.error("start_seat request \(request.id.contractString): the token store could not be read")
            return nil
        }
        guard let stored else {
            log.error(
                "start_seat request \(request.id.contractString): credential \(credential.contractString) "
                    + "has no API token in the token store")
            return nil
        }
        guard stored.provider == provider else {
            log.error(
                "start_seat request \(request.id.contractString): the API token of credential "
                    + "\(credential.contractString) was saved for another provider")
            return nil
        }
        return stored.value
    }

    /// The seat's fresh token (PK-7). A repeated answer carries none, so it
    /// is asked once more with a new key; a second one starts no run.
    private func pickUpSeatToken(_ request: HelperRequest) async -> String? {
        for _ in 0..<2 {
            do {
                let outcome = try await api.issueSeatToken(requestID: request.id, key: IdempotencyKey())
                switch try outcome.completedResult() {
                case .shown(let pickup)?: return pickup.seatToken
                case .repeated?, nil: continue
                }
            } catch {
                log.warning("the seat token of request \(request.id.contractString) was not given")
                return nil
            }
        }
        log.warning("the seat token of request \(request.id.contractString) was not given")
        return nil
    }

    /// The runner's process: its program behind `/bin/sh`, which only sends
    /// its standard error, its log, to the seat's log file and then becomes
    /// the runner. Its standard output stays on the pipe the helper reads,
    /// where the runner prints its one report line (HD-6). It holds no
    /// token: the seat token and a token run's API token go on standard
    /// input. A run on an API token is told so by `LEVERAGE_CREDENTIAL_KIND`.
    func runnerRequest(
        seatID: UUID, params: HelperRequestParams, tool: LocatedTool, accountFolder: URL?,
        credentialID: UUID? = nil
    ) -> SubprocessRequest {
        var values = [
            EnvironmentKeys.apiURL: settings.apiBaseURL.absoluteString,
            EnvironmentKeys.seatID: seatID.contractString,
        ]
        if let credentialID { values[EnvironmentKeys.credentialID] = credentialID.contractString }
        if params.credentialKind == .apiToken {
            values[EnvironmentKeys.credentialKind] = CredentialKind.apiToken.rawValue
            // The runner stops the tool once the run's spend reaches it
            // (FR-077, ADR 0024 item 16); it refuses a value that is no
            // amount, so it is passed as the request gave it.
            if let ceiling = params.runSpendCeiling, !ceiling.isEmpty {
                values[EnvironmentKeys.runSpendCeiling] = ceiling
            }
        }
        if let role = params.role { values[EnvironmentKeys.seatRole] = role.rawValue }
        if let model = params.model, !model.isEmpty { values[EnvironmentKeys.model] = model }
        if let effort = params.effort, !effort.isEmpty { values[EnvironmentKeys.effort] = effort }
        if let task = params.taskID {
            values[EnvironmentKeys.continueTaskID] = task.contractString
        } else if let review = params.reviewID {
            values[EnvironmentKeys.continueReviewID] = review.contractString
        }
        let environment = RunnerEnvironment.build(
            settings: settings, provider: params.provider?.rawValue ?? "", tool: tool,
            accountFolder: accountFolder, setting: values)
        return SubprocessRequest(
            executable: "/bin/sh",
            arguments: ["-c", #"log=$1; shift; exec "$@" 2>>"$log""#, "sh", logFile(for: seatID).path,
                        settings.runnerPath],
            environment: environment,
            gracePeriod: timings.stopGrace,
            maximumOutputBytes: Self.runnerOutputLimit)
    }

    /// The most of the runner's standard output kept in memory. It prints
    /// one short line, and only when its account stops.
    static let runnerOutputLimit = 1 << 20

    func logFile(for seat: UUID) -> URL {
        settings.logsFolder.appendingPathComponent("seat-\(seat.contractString).log")
    }

    // MARK: Stop

    /// Stops the seat's run, after any start of the seat under way has
    /// finished, so the run that start began is the one stopped.
    func stop(_ request: HelperRequest) async -> HelperRequestResult {
        if let seat = request.seatID {
            await seatWork.one(for: seat) {
                guard let run = await self.registry.run(for: seat) else { return }
                await run.stop()
                await self.registry.remove(run)
                self.log.info("stopped the run of seat \(seat.contractString)")
            }
        }
        return HelperRequestResult(outcome: .finished, checks: [], toolVersion: nil)
    }

    /// Stops every run at once and waits until each end is reported.
    func stopAll() async {
        let runs = await registry.all
        await withTaskGroup(of: Void.self) { group in
            for run in runs {
                group.addTask {
                    await run.stop()
                    await self.registry.remove(run)
                }
            }
        }
    }

    // MARK: The end of a run

    private func watchUntilEnd(_ run: SeatRun, after started: Task<Void, Never>) async {
        let logWatch = Task { await self.keepLogSmall(run.seatID) }
        defer { logWatch.cancel() }
        let result = await run.process.wait()
        // An immediate exit can finish while the start report is in flight.
        // Keep the reports ordered so the server ends with the stopped state.
        await started.value
        await registry.remove(run)
        if run.wasHandedOver {
            // The new run's report_run_started follows (HD-10).
            log.info("the run of seat \(run.seatID.contractString) ended: handed over")
            return
        }
        if result.termination == .exited(Self.accountStoppedCode) {
            if let end = try? RunEndReport(lastLineOf: result.standardOutput) {
                log.info("the run of seat \(run.seatID.contractString) ended: \(end.kind.rawValue)")
                _ = await InterruptionReporter(api: api, timings: timings, log: log)
                    .report(end, seatID: run.seatID, credentialID: run.credentialID, toolVersion: run.toolVersion)
                return
            }
            // HD-6: a code 5 with no readable line is code 4.
            log.warning("the run of seat \(run.seatID.contractString) gave code 5 with no readable report line")
        }
        let reason = Self.stopReason(result, stopAsked: run.stopWasAsked)
        log.info("the run of seat \(run.seatID.contractString) ended: \(reason.rawValue)")
        await send(.reportRunStopped, seat: run.seatID) { key in
            try await self.api.reportRunStopped(
                seatID: run.seatID,
                RunStoppedReport(credentialID: run.credentialID, observedAt: self.now(), stopReason: reason),
                key: key)
        }
    }

    /// The runner's exit code when its account stopped, a limit or a
    /// sign-out, with its report line on standard output (HD-6).
    static let accountStoppedCode: Int32 = 5

    /// `stopped` when the helper stopped it, `finished` when the runner
    /// exited 0 by itself, `error` otherwise (three failed tool runs or
    /// three flows that gave their work back, CL-22, a code 5 with no
    /// readable report line, HD-6, or a crash).
    static func stopReason(_ result: SubprocessResult, stopAsked: Bool) -> RunStopReason {
        if stopAsked || result.endedBy == .stop { return .stopped }
        if result.termination == .exited(0) { return .finished }
        return .error
    }

    /// Replaces the seat's log when it passes the limit (CL-29): at the
    /// start and then every `logCheckEvery`. The runner appends, so it
    /// goes on writing at the new end.
    private func keepLogSmall(_ seat: UUID) async {
        let file = logFile(for: seat)
        while !Task.isCancelled {
            if let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int,
               size > timings.logLimitBytes {
                truncate(file.path, 0)
            }
            try? await Task.sleep(for: timings.logCheckEvery)
        }
    }

    /// Sends a report with a key of its own, kept for the transport's
    /// retries; a failure is logged and nothing else.
    private func send(
        _ operation: ContractOperation, seat: UUID, _ call: @Sendable (IdempotencyKey) async throws -> PlainOutcome
    ) async {
        do {
            _ = try await call(IdempotencyKey())
        } catch {
            log.warning("\(operation.rawValue) for seat \(seat.contractString) was not accepted")
        }
    }
}
