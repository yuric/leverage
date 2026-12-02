import Foundation
import LeverageKit

/// What the runner does after a failed run (plan §2.2, HD-5): ask the
/// detector of the provider's harness for a tool run's record, or the
/// provider's `http_outcomes` for a failed provider request's record (ADR
/// 0022 §1.4), retry a short rate limit in place, ask `SignInStatus` when the
/// evidence does not settle it, and decide between "go on as milestone 2
/// does" and "this account stopped". It logs the outcome's kind and nothing
/// a tool or a provider sent.
struct Interruption: Sendable {
    /// What follows one failed run.
    enum Decision: Equatable, Sendable {
        /// Not an interruption: CL-22's failure, as milestone 2 treats it.
        case goOnAsBefore
        /// A short rate limit that names no window: run the tool again.
        case retryInPlace
        /// The account stopped: end the tool and the heartbeat, release
        /// nothing, and hand the report to `main`.
        case accountStopped(RunOutcome)
    }

    /// What a tool run came to once the interruption had its say.
    enum Result: Equatable, Sendable {
        case answered(ToolAnswer)
        /// CL-22's failure.
        case failed(ToolFailure)
        /// The account stopped; the report `main` prints.
        case accountStopped(RunEndReport)
    }

    /// The waits before the three retries of a short rate limit (HD-7).
    static let rateLimitWaits: [Duration] = [.seconds(5), .seconds(15), .seconds(45)]
    /// How long the status command may take.
    static let statusTimeLimit: Duration = .seconds(30)

    /// The seat's provider.
    let provider: Provider
    /// The harness that runs the provider's credential, whose translation
    /// reads a failed run; nil for a provider no harness runs.
    let harness: Harness?
    /// Whether the seat runs on a login of its own; a run with no
    /// credential detects nothing (HM-19).
    let hasCredential: Bool
    let waits: [Duration]
    let signInStatus: @Sendable () async -> SignInAnswer
    /// The provider's `http_outcomes` rules; tests set their own.
    let httpRules: @Sendable (Provider) -> [HTTPOutcomeRule]
    let log: Log?

    init(
        provider: Provider, hasCredential: Bool, waits: [Duration] = Interruption.rateLimitWaits,
        signInStatus: @escaping @Sendable () async -> SignInAnswer = { .noStatusCommand },
        httpRules: @escaping @Sendable (Provider) -> [HTTPOutcomeRule] = HTTPOutcomes.rules(for:), log: Log? = nil
    ) {
        self.provider = provider
        harness = ProviderTables.generated.harness(for: provider)?.harness
        self.hasCredential = hasCredential
        self.waits = waits
        self.signInStatus = signInStatus
        self.httpRules = httpRules
        self.log = log
    }

    /// The runner's: the seat's run, with the credential the run is on, if
    /// any, and the sign-in probe of the run's runtime.
    static func runner(run: RunConfiguration, credentialID: UUID?, log: Log) -> Interruption {
        Interruption(
            provider: run.provider, hasCredential: credentialID != nil,
            signInStatus: signInProbe(for: run, log: log), log: log)
    }

    /// What asks whether the run's credential is still signed in, by the
    /// harness's runtime (ADR 0022). A login's command-line tool's is its
    /// status command, run with the tool's own environment (CL-10), so it
    /// reads the same account folder as the run. A token has no status
    /// command: its probe is the provider's validity request, judged by
    /// `TokenValidity` (ADR 0024 item 13).
    static func signInProbe(for run: RunConfiguration, log: Log) -> @Sendable () async -> SignInAnswer {
        switch run.runtime {
        case .cliTool(let tool):
            if let token = run.providerToken {
                let provider = run.provider
                return {
                    await token.signInAnswer(
                        provider: provider, timeLimit: Interruption.statusTimeLimit,
                        environment: ProcessInfo.processInfo.environment, log: log)
                }
            }
            return {
                await SignInStatus.check(
                    tool.entry, toolPath: tool.toolPath, environment: tool.toolEnvironment,
                    timeLimit: Interruption.statusTimeLimit, log: log)
            }
        }
    }

    /// The decision after `evidence`, of the failed run that ended at `now`.
    /// A run with no credential, or of a provider no harness runs, goes on
    /// as before. Otherwise the harness's translation reads a tool run's
    /// record, and the provider's `http_outcomes` a provider reply's record;
    /// a failure they do not settle is a sign-out only when the sign-in
    /// probe says signed out (HD-5).
    func decide(after evidence: RunEvidence, at now: Date, probeSignIn: Bool = true) async -> Decision {
        guard hasCredential, let harness else { return .goOnAsBefore }
        let outcome: RunOutcome
        switch evidence {
        case .process:
            outcome = HarnessTranslations.translation(for: harness, provider: provider).outcome(of: evidence, at: now)
            log?.info("the failed tool run reads as \(outcome.name)")
        case .http(let reply):
            outcome = HTTPOutcomes.outcome(of: reply, rules: httpRules(provider))
            log?.info("the failed provider request reads as \(outcome.name)")
        }
        switch outcome {
        case .limit, .signedOut:
            return .accountStopped(outcome)
        case .rateLimited:
            // A provider request is retried by the loop that sent it (ADR
            // 0022 §1.4): running a partly done, paid loop again is not
            // idempotent, so its rate limit is a failure here.
            if case .http = evidence { return .goOnAsBefore }
            return .retryInPlace
        case .failed:
            guard probeSignIn else { return .goOnAsBefore }
            switch await signInStatus() {
            case .signedOut: return .accountStopped(.signedOut)
            // A status command that said nothing is no sign-out: the run
            // counts as a failure, as in milestone 2 (CL-22).
            case .signedIn, .noStatusCommand, .couldNotTell: return .goOnAsBefore
            }
        }
    }

    /// Runs `attempt`, the tool's run for `subject`. A short rate limit is
    /// run again after each of `waits` (the caller's heartbeat runs on
    /// meanwhile) and is then a failure; a limit or a sign-out is the
    /// account's stop, with the report `main` prints (HD-6, HD-7).
    func run(for subject: InterruptedWork, _ attempt: @Sendable () async throws -> ToolRun) async throws -> Result {
        var retries = 0
        while true {
            let failure: ToolFailure
            let evidence: RunEvidence
            switch try await attempt() {
            case .answered(let answer):
                return .answered(answer)
            case .failed(let failed, nil):
                return .failed(failed)
            case .failed(let failed, let run?):
                failure = failed
                evidence = run
            }
            let observedAt = Date()
            switch await decide(after: evidence, at: observedAt) {
            case .goOnAsBefore:
                return .failed(failure)
            case .accountStopped(let outcome):
                return .accountStopped(Self.report(outcome, of: subject, at: observedAt))
            case .retryInPlace:
                guard retries < waits.count else {
                    log?.info("the short rate limit outlasted \(waits.count) retries")
                    return .failed(failure)
                }
                try await Task.sleep(for: waits[retries])
                retries += 1
            }
        }
    }

    /// The report of an account that stopped: the kind, the window and the
    /// reset time the reply stated, the work, and when it was seen. The
    /// tool's version is left to the helper, which found the tool and knows
    /// it (HD-6).
    ///
    /// TODO(PRD FR-081, ADR 0022 migration step 12b): a run with no
    /// command-line tool reports as its tool version
    /// `leverage-runner/<version>+<wire family>/<reply revision>`, the
    /// runner's version, the wire family and the revision of that family's
    /// recorded replies, since no helper-found tool has a version. No such
    /// run exists yet, so every report leaves the version to the helper.
    static func report(_ outcome: RunOutcome, of subject: InterruptedWork, at observedAt: Date) -> RunEndReport {
        var taskID: UUID?, reviewID: UUID?, jobID: UUID?, attemptID: UUID?
        switch subject {
        case .task(let id): taskID = id
        case .review(let id): reviewID = id
        case .job(let id): jobID = id
        case .mentionAttempt(let id): attemptID = id
        }
        if case .limit(let window, let resetAt) = outcome {
            return RunEndReport(
                kind: .limit, window: window, resetAt: resetAt, taskID: taskID, reviewID: reviewID, jobID: jobID, mentionAttemptID: attemptID,
                toolVersion: nil, observedAt: observedAt)
        }
        return RunEndReport(
            kind: .signedOut, window: nil, resetAt: nil, taskID: taskID, reviewID: reviewID, jobID: jobID, mentionAttemptID: attemptID,
            toolVersion: nil, observedAt: observedAt)
    }
}
