import Foundation
import LeverageKit

/// What the server's subagents switch says about one tool run (FR-219,
/// ADR 0046 item 5). The claim's or the review start's result says whether
/// the switch is on, and the runner reads it there for that run.
enum SubagentPermission: Equatable, Sendable {
    /// The switch is off, or the run's result did not say it is on: the
    /// run is as it was before FR-219 to FR-221, apart from FR-221.
    case asBefore
    /// The switch is on, and this is a build run on the task the seat holds
    /// or a review run on the review it holds.
    case allowed
    /// The switch is on, and this is another run, such as an approved
    /// outward action.
    case notAllowed
}

/// What the runner does with a tool's subagents in one run (FR-219, FR-221).
enum SubagentDecision: Equatable, Sendable {
    /// They are left as the tool has them, as before.
    case asTheToolHasThem
    /// The runner turns them off by the descriptor's way; `current` says
    /// whether that fact was checked on the run's tool version.
    case turnedOff(SubagentOffWay, current: Bool)
}

/// The decision of FR-219 and FR-221, from the harness's two subagent
/// facts (ADR 0046 item 3). It does no I/O.
///
/// A way to turn subagents off is applied only once its source's evidence
/// is `probe`: FR-221 is not built for a way until the maintainer's probe
/// shows that it stops a subagent (IMPLEMENTATION.md question 63). Until
/// then the way changes no run, whatever the switch says. No run is ever
/// refused here: FR-221's refusal of a token run whose harness names no way
/// waits for the owner to accept it, as the requirement itself says.
enum SubagentPolicy {
    static func decide(
        facts: SubagentFacts, permission: SubagentPermission, tokenRun: Bool, toolVersion: String?
    ) -> SubagentDecision {
        // A login run changes only through FR-219, while its switch is on.
        if !tokenRun && permission == .asBefore { return .asTheToolHasThem }
        // A reading said to include subagents counts only on the version it
        // was checked on; on any other it is unknown (FR-221).
        let readsUsage = facts.usageRead.value == .yes
            && current(factVersion: facts.usageReadVersion, toolVersion: toolVersion)
        if readsUsage && permission != .notAllowed { return .asTheToolHasThem }
        guard let way = applicableWay(facts) else { return .asTheToolHasThem }
        return .turnedOff(way, current: current(factVersion: facts.offVersion, toolVersion: toolVersion))
    }

    /// The way the runner may apply: one the descriptor names whose
    /// evidence is a probe's. Nil for none, and for a way read only from
    /// documentation or never run.
    static func applicableWay(_ facts: SubagentFacts) -> SubagentOffWay? {
        guard facts.off.value != .noneKnown else { return nil }
        switch facts.off.evidence {
        case .probe, .probeFullEnvironment: return facts.off.value
        case .help, .documented, .unverified, .schema, .prd: return nil
        }
    }

    /// Whether a fact checked on `factVersion` holds for the tool version
    /// the helper read (`opencode 2.4.3`, `v2.4.3`): the first
    /// `major.minor.patch` in it must be the same. A fact never checked, or
    /// a version the runner cannot read, is not current.
    static func current(factVersion: String?, toolVersion: String?) -> Bool {
        guard let factVersion, let read = version(in: toolVersion) else { return false }
        return read == factVersion
    }

    /// The first `major.minor.patch` in `text`, or nil.
    static func version(in text: String?) -> String? {
        guard let text,
              let range = text.range(of: #"(?<![0-9.])[0-9]+\.[0-9]+\.[0-9]+"#, options: .regularExpression)
        else { return nil }
        return String(text[range])
    }

    /// The run record's note when a way was applied (FR-221).
    static func note(_ way: SubagentOffWay, current: Bool) -> String {
        "Subagents were turned off for this run by the harness descriptor's way (\(way.rawValue)); "
            + (current ? "that fact was checked on this tool version." : "that fact was not checked on this tool version.")
    }
}

/// Whether each claim this runner made said the switch was on (FR-219),
/// by the task's or the review's id. A run that continues work this runner
/// did not claim reads no claim result and runs as before.
final class SubagentSwitchBook: @unchecked Sendable {
    private let lock = NSLock()
    private var on: Set<UUID> = []

    func record(_ enabled: Bool?, for id: UUID) {
        lock.withLock {
            if enabled == true { on.insert(id) } else { on.remove(id) }
        }
    }

    func isOn(_ id: UUID) -> Bool { lock.withLock { on.contains(id) } }

    func forget(_ id: UUID) { lock.withLock { _ = on.remove(id) } }
}

extension Prompts {
    /// The runner's own trusted text while the switch is on, in a build or
    /// a review run (FR-219).
    static let subagentsAllowed = """
        You may start subagents for this work. They work in this folder, under these instructions, and count \
        as you: anything they do is yours, and an outward action still needs its approval. They have no task \
        of their own. Give them no Leverage token.
        """

    /// The prompt with the switch's text before its quoted part, so that it
    /// is an instruction, not quoted material. A prompt with no quoted part
    /// gets it at its end.
    static func withSubagentsAllowed(_ prompt: String) -> String {
        let marker = "\n\nEverything below is quoted"
        if let range = prompt.range(of: marker) {
            return prompt.replacingCharacters(in: range, with: "\n\n" + subagentsAllowed + marker)
        }
        return prompt + "\n\n" + subagentsAllowed
    }
}
