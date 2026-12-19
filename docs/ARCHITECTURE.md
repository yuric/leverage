# Architecture

| | |
|---|---|
| **Status** | Rules in force. The Core loop, Handoff, Rule checks, Questions and approvals, and Credentials are built. The owner's Mac runs the API, the timer sweep, daily backups, the Mac app and its agents. Agents can connect directly over HTTP or through the MCP server. |
| **Last updated** | 2026-12-01 |

This document describes how Leverage is built: its components, how they
communicate, where data lives, and why the design is the way it is. It
describes the system **as it exists**, not as it is hoped to be. Planned work
belongs in the PRD or in issues.

The technology choices are recorded under
[Technology choices](#technology-choices), the components under
[Components](#components), the contract and what crosses each boundary under
[Data](#data), [Interfaces](#interfaces), [Providers' tools](#providers-tools)
and [Trust boundaries](#trust-boundaries). The [rules](#rules) are in force
now.

## Rules

These rules apply to every change, whoever or whatever writes it. Each rule
has a stable ID that is never reused. A pull request answers every **Active**
rule. A **Pending** rule is agreed but does not apply yet; its status names
the pull request that activates it. A **Retired** rule keeps its row and its
heading, so that its ID stays taken, and is no longer answered.

Pending rules are the one exception to this document describing only what
exists. They are recorded before they apply so that the first code is written
knowing them.

| ID | Rule | Status |
|----|------|--------|
| AR-001 | [Requirement-scoped pull requests](#ar-001-requirement-scoped-pull-requests) | Active |
| AR-002 | [One authoritative home per fact](#ar-002-one-authoritative-home-per-fact) | Active |
| AR-003 | [Decision record for hard-to-reverse choices](#ar-003-decision-record-for-hard-to-reverse-choices) | Active |
| AR-004 | [Declared, pinned, justified dependencies](#ar-004-declared-pinned-justified-dependencies) | Active |
| AR-005 | [Declared dependency direction](#ar-005-declared-dependency-direction) | Active |
| AR-006 | [One mechanism per cross-cutting concern](#ar-006-one-mechanism-per-cross-cutting-concern) | Active |
| AR-007 | [Tests that fail before the change, never silently weakened](#ar-007-tests-that-fail-before-the-change-never-silently-weakened) | Active |

A product source file is a source file outside `docs/`, `scripts/`, `mcp/`,
`.github/`, and `.agents/`.

### How the rules are applied

1. **Read them before changing anything.** [AGENTS.md](../AGENTS.md) sends
   every agent here first.
2. **Answer them in the pull request.** The description has an "Architecture
   rules" section with one line per active rule, as a bulleted or numbered
   list:

   ```text
   - AR-001: Complies — implements #12
   - AR-003: N/A — no technology or boundary is chosen or changed
   - AR-004: Deviates — docs/adr/0002-short-title.md
   ```

   - `Complies` means the rule covers something in the change and the change
     follows it. Say in a few words what you checked.
   - `N/A` means nothing in the change is covered by the rule. Give the
     reason, in at least two words. AR-001 covers every pull request, so it
     is never `N/A`.
   - `Deviates` means the change breaks the rule and the maintainer has
     agreed to that. For AR-001, give the reason on the line. For any other
     rule the deviation stays in the repository after the merge, so name an
     ADR with status `Accepted` that records why; it may be added by the same
     pull request.

   An answer and its reason go on one line, or continue on indented lines
   directly below it. The section must be visible to a reader: answers inside
   an HTML comment or a code block do not count.
3. **A required check verifies the answers.** `scripts/check_rules.py` runs as
   the "Rules compliance" check. It fails while any active rule lacks an
   answer in one of those forms, and it runs the mechanical part of each
   rule, listed under the rule as "Checked automatically". It takes the rule
   list from the base branch as well as from the pull request, so a pull
   request cannot drop a rule to avoid answering it. A pull request that was
   already passing when a rule became active answers the rule at its next
   push or edit; the check does not rerun on its own. The check does not
   follow symbolic links in the files that decide its result, and it fails
   when git cannot tell it what the pull request changed.
4. **Review judges what the check cannot.**
   - The check proves that each rule was answered in the right form, not
     that the answer is true.
   - The check runs the pull request's own copy of the script and the
     workflow, so a pull request can change the check. When one changes the
     scripts, a workflow, the template, or this section, the check says so in
     a warning.
   - Every `Deviates` answer also produces a warning.
   - Nothing forces anyone to read the answers or the warnings. The ruleset
     on `main` requires no approving review, because a sole maintainer cannot
     approve their own pull request. The maintainer reads them before
     merging.

Dependabot proposes updates for the actions, the API's gems and its two
pinned container images ([.github/dependabot.yml](../.github/dependabot.yml)).
The two image entries are unverified until Dependabot's first run on them.
Its pull requests are exempt from the "Architecture rules" section,
because Dependabot cannot fill it in. The checks on what the change adds still
run on them, and with no answers there is no `N/A` to soften one. A bot's
description is upstream release notes, so the IDs in it are not resolved.

To add, change, activate, or retire a rule, change this section in a pull
request. Activating a rule adds its line to the
[pull request template](../.github/PULL_REQUEST_TEMPLATE.md) and retiring one
removes it; the check fails if the template and the active rules differ.
The pull request that retires a rule still answers it, because the rule is
active on the base branch. A pull request that deletes a rule's row or heading
fails the check: set the rule's status to `Retired` instead.

### AR-001 Requirement-scoped pull requests

Every pull request has one purpose and names what it implements: requirement
IDs from the [PRD](PRD.md), an issue or pull request, or, when there is
neither, the purpose itself in a few words. It changes only what that
requires, plus the bookkeeping the project asks for (the changelog, `AUTHORS`,
and the documents the change affects). Unrequested features, speculative
configuration, and unrelated edits are left out. So is a layer of indirection
(an interface, base class, wrapper, or plug-in point) that the requirement
does not ask for and that has only one implementation behind it; a test
stand-in counts as a second. An unrelated problem is reported as an issue, or
through [SECURITY.md](../SECURITY.md) if it is security-sensitive. This rule
does not replace the [scope policy](../MAINTENANCE.md#scope): a feature still
needs a requirement in the PRD first.

- **Checked automatically:** the answer is `Complies` followed by a
  requirement ID, an issue or pull request number, or a purpose of at least
  two words; or it is `Deviates` followed by a reason.
- **Left to review:** whether the requirement or number cited is real and is
  the reason for the change (a placeholder row in the PRD and a number that
  does not exist both pass the check), and whether the change contains only
  what was required.

### AR-002 One authoritative home per fact

Each of these facts has one home: a requirement in the [PRD](PRD.md), an
architecture decision in its [ADR](#architecture-decision-records), an
architecture rule (`AR-…`) in this section, and an interface definition in
this document. Other files and pull requests refer to them by ID or link and
do not restate them. Naming a rule's subject next to its ID is a reference;
repeating its conditions is a restatement. A generated file whose source is
in the repository is changed only by changing that source and regenerating
it.

- **Checked automatically:** every well-formed `FR-`, `NFR-`, and `AR-` ID
  (prefix, hyphen, three digits) used in a pull request description or in a
  Markdown file under `docs/` is defined in its home, and every `AR-` ID used
  in any Markdown file is defined here. A description may also name an ID
  that the pull request removes. Text inside HTML comments and fenced code
  blocks is not read. `docs/research/` is left out because it is an archive,
  and Markdown files outside `docs/` use requirement IDs only as format
  examples.
- **Left to review:** whether prose restates a fact that already has a home.
  A generated file is compared with a fresh run only where CI runs its
  generator with `--check`; today that is
  `mac/Sources/LeverageKit/Generated/Contract.swift`, from
  `scripts/generate_swift_contract.py`.

### AR-003 Decision record for hard-to-reverse choices

A pull request that makes or changes a hard-to-reverse choice adds an ADR in
`docs/adr/` with status `Accepted`; merging the pull request is the
maintainer's acceptance. Such choices include a language, runtime, framework,
datastore, external service, and component boundary. A change that
contradicts an accepted ADR supersedes that ADR in the same pull request; an
author who does not have the maintainer's agreement to do that stops and asks
first. The format is under
[Architecture decision records](#architecture-decision-records).

- **Checked automatically:**
  - Every file under `docs/adr/` is an ADR with a valid name, a unique
    number, and a valid status, and a superseded ADR names a successor that
    exists.
  - A pull request that adds the repository's first dependency manifest of a
    kind (`package.json`, `go.mod`, `pyproject.toml`, a `Dockerfile`, and the
    like) adds or changes an ADR.
  - A pull request that changes the [Components](#components) or
    [Technology choices](#technology-choices) section adds or changes an ADR.
    Answering `N/A` turns this one failure into a warning, for a change of
    wording only.
- **Left to review:** whether a choice is hard to reverse, whether the ADR
  says what was decided and has the right status, and whether a change
  contradicts an accepted ADR. A language introduced without a manifest is
  not detected.

### AR-004 Declared, pinned, justified dependencies

A pull request that adds a direct dependency (a library, tool, GitHub Action,
or external service) names each one in its description with its license, its
pinned version or commit SHA, and why existing code or the standard library
does not suffice. A library or tool must exist in its ecosystem's official
registry, and its license must be compatible with the MIT License.

- **Checked automatically:** every `uses:` in a workflow under
  `.github/workflows/` or in an action definition (`action.yml`) is written
  on one line and pinned to a full commit SHA, or to a digest for a container
  image. A third-party action or container image that the pull request adds
  is named in the description, and the answer is then not `N/A`.
- **Left to review:** the license, the justification, whether the package is
  the real one, and whether a changed SHA is the release it claims to be.
  The library manifests (`api/Gemfile`, `api/Gemfile.lock`,
  `mac/Package.swift`) and the image and package lines in `api/Dockerfile`
  and `compose.yaml` are not checked automatically: a reviewer compares them
  with the description.

### AR-005 Declared dependency direction

Code imports only along the dependency directions listed under
[Components](#components). A pull request that needs a new direction changes
that list, with an ADR, in the same pull request.

- **Checked automatically:** `scripts/check_imports.py`, the "Import
  directions" job in CI, reads the
  [allowed dependency directions](#allowed-dependency-directions) and fails
  when a Swift file imports a code unit its own unit may not import, when a
  Ruby file loads a file outside its unit's folder, or when a Swift or Ruby
  file outside `docs/`, `scripts/`, `mcp/`, `.github/`, and `.agents/` is in no listed
  unit (`mac/Package.swift`, the package manifest, excepted). Because the
  list is in the Components section, changing it also needs an ADR under
  rule AR-003.
- **Left to review:** a dependency the check cannot see: a file loaded
  through a computed path, a target dependency in `mac/Package.swift` that
  no source file imports, and a call between components that is not an
  import (the Mac side reaches the API only over HTTP).

### AR-006 One mechanism per cross-cutting concern

Each cross-cutting concern (errors, logging, configuration, persistence,
shared helpers) has one designated mechanism, named in this document. A pull
request uses it and does not add a second mechanism or a duplicate of
something it already provides.

The mechanisms are listed under
[Cross-cutting mechanisms](#cross-cutting-mechanisms).

- **Checked automatically:** nothing.
- **Left to review:** whether a change uses the listed mechanism, and
  whether it adds a second one. A change that needs a new mechanism, or a
  first one where the list says "none yet", changes the list in the same
  pull request.

### AR-007 Tests that fail before the change, never silently weakened

A pull request that changes behavior adds or updates at least one test that
fails on the base branch and passes with the change. It does not delete,
skip, or loosen an existing assertion unless its description names the
assertion and the reason.

- **Checked automatically:** for the API and the Mac side only. Their
  product source is any file under `api/` or `mac/` that is not Markdown and
  not in a test folder. A test file is a `.rb` or `.swift` file under
  `api/test/` (for `api/`) or `mac/Tests/` (for `mac/`), and it counts only
  for its own component and only if the lines the pull request adds to it
  include an assertion.
  - A pull request that adds, changes, or deletes product source in a
    component, and adds no assertion to a test file of that component,
    fails. Answering `N/A` with a reason turns the failure into a warning,
    for a change with no behavior in it; a `Deviates` answer with its
    accepted ADR passes. A bot's pull request is held to this too; a
    maintainer answers for it by adding an AR-007 line to its description.
  - A pull request that removes or changes an assertion line or a test
    definition line (`test "..."`, `def test_`, `@Test`, `func test`) in an
    existing test file, deletes a test file that has assertions, or adds a
    skip to an existing test file gets a warning that names the file and the
    lines. The description must name each one and the reason.
- **Left to review:** product source outside `api/` and `mac/` (a Swift or
  Ruby file there also fails the AR-005 check until its unit is listed),
  whether the new test fails on the base branch, whether it tests the
  behavior that changed, whether a warned line really weakens the test,
  whether the description names it, and other ways to disable a test that
  the check does not recognize.

## Engineering practices

These are how the work is done. The [rules](#rules) say what a pull request
must satisfy; where a practice is also a rule, the rule is the authority.

- **Test-driven development.** Write the test first, see it fail, make it
  pass, then tidy with the tests green. Rule AR-007 is the requirement. To
  show it, commit the test before the code, or quote the test's failure on
  the base branch under "How it was verified".
- **The contract first.** What two parts share (tables, event types, the
  fixed lists, the interface schema) is written and reviewed before either
  part is built, and it lives in one place. Parts are built against it, with
  stand-ins where the other side does not exist yet.
- **Small steps that leave `main` working.** Every merge leaves the checks
  green and the product runnable; how work is split into pull requests is
  [AR-001](#ar-001-requirement-scoped-pull-requests).
- **Tests at the level of the behavior.** Unit tests for rules that are pure
  logic, tests against the interface schema for every call, and a run of the
  whole task loop for what crosses parts. A provider's tool is replaced by a
  stand-in in automated tests; nothing in CI calls a provider.
- **No secret in the repository, a log, an event, a fixture or a
  screenshot.** Tests use made-up values. Records name a credential by its
  id. No tracked file names a real user's home folder
  (`scripts/check_home_paths.py`).
- **An adversarial review before merge in a delegated run.** In a run
  delegated under [CONTRIBUTING.md](../CONTRIBUTING.md#ai-assisted-contributions),
  a reviewer who did not write the change tries to break it, and its
  findings are fixed or answered in the pull request.
- **Documents in step.** A change that alters behavior, structure,
  configuration or deployment updates the matching document, and
  [IMPLEMENTATION.md](IMPLEMENTATION.md), in the same pull request.

## System overview

```mermaid
flowchart LR
  subgraph mac["Owner's Mac"]
    app["LeverageApp (with LeverageAppServices)"]
    helper["LeverageHelper"]
    runner["LeverageRunner, one per running seat"]
    tool["The provider's tool"]
    client["An agent that connects through MCP"]
    mcp["LeverageMCP"]
    backups[("backups folder")]
    subgraph docker["Server: native runtime, or Docker containers in a source build"]
      api["api (Rails)"]
      sweep["sweep"]
      backup["backup"]
      db[("db (PostgreSQL)")]
    end
  end
  providerApi["Provider API"]
  app -- "starts the native runtime, or docker compose" --> docker
  app -- "credential messages on standard input" --> helper
  helper -- "HTTPS, token check and usage" --> providerApi
  helper -- "starts usage session" --> tool
  app -- "starts, token first on standard input" --> helper
  helper -- "starts, seat token on standard input, account and work in its environment" --> runner
  runner -- "exit code 5 and one line: limit or signed out" --> helper
  runner -- "starts, no Leverage token" --> tool
  app -- "HTTP, 127.0.0.1" --> api
  helper -- "HTTP, 127.0.0.1" --> api
  runner -- "HTTP, 127.0.0.1" --> api
  client -- "MCP over standard input and output" --> mcp
  mcp -- "HTTP, 127.0.0.1" --> api
  api --> db
  sweep --> db
  backup --> db
  backup -- "one dump a day" --> backups
```

Leverage runs on the owner's Mac. The Mac app starts the server's four
parts: the API, the sweep that applies due timers, the daily backup
([ADR 0010](adr/0010-daily-backup-and-restore.md)) and PostgreSQL. The
public app runs them natively, from a signed Ruby, Rails and PostgreSQL
runtime inside the app, with no Docker
([ADR 0032](adr/0032-evaluate-an-app-managed-linux-runtime.md)). A build
from source runs them as containers through Docker Desktop
([ADR 0004](adr/0004-one-app-bundle-for-the-first-run.md)). Once
the owner signs in, the app starts the helper, which polls the server for
its requests: it adds and verifies credentials, reads usage, signs a
login in again,
installs a provider's tool, and starts and stops a `LeverageRunner` for
each seat the app runs, each on the account the server names. A runner
claims tasks or reviews over the agent interface and drives the provider's
tool for each criterion or review. An orchestrator checks rules, handles
questions and decides action approvals. A planner drafts contracts. The
runner drives the tool for each job. A General seat can take work in any
of those roles from the same loop. When a tool run fails because its
account reached a limit or is signed out, the runner tells the helper in
one line. The helper reports it, and the server continues the work on the
next account in the Handoff order or
holds it ([ADR 0008](adr/0008-how-a-run-moves-to-another-account.md)).
Every change goes through the API's transition function, which appends the
event log in the same transaction, and asks the owner's rules at a task's
gated moves ([ADR 0011](adr/0011-gating-reads-and-the-transition-function-writes.md)).
A seat that connects on its own gets a landing prompt with its token and
reads `GET /v1/join` for its instructions. It works through the same agent
interface, directly or through [LeverageMCP](#mcp-server-leveragemcp).

## Components

Nine product units exist: the API, the account service, the hosting
service and six Swift units. [ADR 0001](adr/0001-rails-api-postgresql-and-a-mac-client.md) and
[ADR 0005](adr/0005-code-units-of-the-core-loop.md) record the original
units. [ADR 0014](adr/0014-the-mcp-server-is-a-swift-program-over-standard-input-and-output.md)
adds the MCP server, and
[ADR 0020](adr/0020-hosted-leverage-accounts.md) and
[ADR 0021](adr/0021-host-the-account-service-on-aws.md) the account
service, and
[ADR 0030](adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md)
the hosting service. The account service and the hosting service are the
units that do not run on the owner's Mac.

### API

- **Responsibility:** the server of a workspace. It serves the operations
  listed in `Leverage::Http::RouteTable` (see [Interfaces](#interfaces)):
  the owner's sign-in and commands, the agent calls of the five roles, and
  the helper's calls. Every change is a command through
  `Leverage::Transitions.apply`, the one writer: it takes the workspace's
  lock, finds a stored outcome by idempotency key, applies due timers,
  picks a refusal by the registry's precedence, asks the rules through
  `Transitions::Gate`, runs the command's entry, appends its events and
  moves the steps in the same transaction, and stores the outcome. Reads are
  `Leverage::Reads::*`, which write nothing; the owner's reads run in one
  repeatable-read snapshot and carry the log position they saw.
  Three writes go beside the transition function, each under the
  workspace lock and with no event, because a read or a poll causes them:
  `Transitions::MarkRead` (an outcome or a helper request the caller has
  been told about), `Transitions::MarkQuestionRead` (an answer the asking
  seat has read) and `Transitions::RecordPoll` (a seat's, the helper's or
  the owner's last poll or use). A fourth, the board read's rate-limit
  count (`BoardReadCount.record!`, FR-214, proposed, behind
  `LEVERAGE_BOARD_READ_ENABLED`), takes a lock of its own seat instead of
  the workspace's, so that one seat's reads never wait on the workspace's
  commands.
  `Leverage::Candidates` reads a seat's candidates in the Handoff order and
  which of them is available; `Leverage::Handoff` is what happens to a
  piece of work when its account stops or becomes available again (switch
  to the next candidate, hold the task, release the review, or close a
  credential hold), and the only caller of `Holds` for the two credential
  reasons; `SeatRuns.ensure_run_on` asks the helper for a run on the
  account the work is recorded on
  ([ADR 0008](adr/0008-how-a-run-moves-to-another-account.md)).
  `Leverage::Backup` makes and prunes the daily dumps and restores one
  ([ADR 0010](adr/0010-daily-backup-and-restore.md)).

  The owner's rules
  ([ADR 0011](adr/0011-gating-reads-and-the-transition-function-writes.md)):
  `Leverage::Rules::Engine`, the gating implementation, decides from the
  rule tables and the log and writes nothing; `Transitions::Gate` asks it
  at an entry's hook with the hashed inputs of `Leverage::HookInputs` and
  applies the answer: perform the entry, store the command as a pending
  transition and answer `pending`, or take the hook's failed-gate effect.
  An app checker (two are built: the acceptance-criteria count and the
  provider rule) answers inside the command; a model check is a
  `rule_check` job. The writers each own what they name: `RuleChecks` the
  check rows and every `check.*` event, `Jobs` the jobs and `job.*`,
  `PendingTransitions` a waiting command and its later outcome, which it
  completes as the requester, refuses or cancels, and `RuleRecords` the
  rules and their versions. A waiting command ended from outside goes
  through `PendingTransitions.cancel` alone. `RolePresence` reads polls
  in the last 90 seconds for enabled Orchestrator seats that have an
  available account or connect on their own. A check waits while its
  `rule_check` or `approval` job is queued or while it is held with
  `check_error`. While a check waits, a General seat must have polled in
  the last 90 seconds and either hold an orchestrator job or hold nothing
  and be a seat that could claim it (Jobs.next_for). A check held with
  `check_error` is considered as a new attempt. The same set of waiting
  checks drives `orchestrator_offline`. The timer queues an errored rule
  check again when a counting General seat passes the job claim tests
  for that attempt, independently of queue order. A counting Orchestrator
  can take it once free. Errored claim-check holds close on recovery so the
  next claim checks afresh.
  [PRD check errors and presence](PRD.md#when-a-check-cannot-run)

  `ReviewerEligibility` opens and resolves "No reviewer is eligible".
  In a workspace with a General seat, the board and task page share the
  independent reviewer reading for each unassigned review, including
  when the provider rule is off. Their account waits include General
  seats. Ready account waits use `Eligibility.claim_standing?`, the
  same standing test the engine uses to determine the Ready step's
  account wait cause.
  Four timers time out a check's or a draft's job in the queue and in its
  run, and two workspace timers, `orchestrator_offline` and
  `reviewer_eligibility`, run on every sweep. The 120 seconds within which
  a stopped orchestrator's item opens rest on two numbers: the sweep every
  15 seconds and a seat's last poll written at most every 10 (90 + 10 +
  15); a busy reference runner keeps polling every 30 seconds while its
  tool runs, and the join instructions tell an agent that connects on
  its own when to poll. `bin/rails leverage:install_shipped_rules`, which
  the image's entrypoint in a build from source, and the native runtime
  in the public app, run before the server starts, writes the seven
  shipped rules of a workspace that has none.

  The `agent_restart` workspace timer applies FR-048 and FR-049 through
  the transition function. `SeatRuns.placement` chooses the credential
  and any work to continue for the same `start_seat` helper request used
  by Start. PostgreSQL keeps the seat's next due time, pending request
  and current run's token issuance time. The transition rechecks the
  authenticated token under the workspace lock for qualifying work and
  records the reset alongside that work. The log audit checks the links
  to completed work, helper requests and Needs you items. Replay checks
  the count and item. The roster read uses `RolePresence` to evaluate
  the last poll for a seat that connects on its own (FR-050).

  A task reaches Done in one place, `Finishing.complete`, which
  `Finishing.settle` ([ADR 0015](adr/0015-one-method-decides-what-a-finishing-task-does-next.md)),
  Report action done, Record deploy receipt and Review passes with no
  outward action call. It ends the lease, sets Done with no holder and
  no resume pending, writes `task.done` and withdraws question jobs.
  `Actions.all_resolved?` and `Actions.last_open?` decide whether an
  action is left. `Transitions::Context#emit` raises for a `task.done`
  written outside `Finishing.complete`; `api/test/engine/one_completion_test.rb`
  shows the raise and scans the code as a backstop. Review passes still
  sets the task's state from its state table row, `done` here, before it
  calls `Finishing.complete`.
- **Owns:** the PostgreSQL database and the HTTP interface under `/v1`.
- **Depends on:** PostgreSQL, and the gems in `api/Gemfile`. In a build
  for hosted sign-in (its sealed `leverage-owner-auth` is `hosted`: under
  `/etc` in the Linux image, in `api/config/native-release` in the native
  runtime, `Leverage::ReleasePaths`), `Leverage::HostedAccount` redeems a
  workspace grant at the account service over HTTPS, at a host fixed in
  the code
  ([ADR 0020](adr/0020-hosted-leverage-accounts.md)); that is its one call
  to another component, and it imports none.
- **Code:** `api/`, a Rails application in API mode; tests in `api/test/`.
  `api/lib/leverage/` holds the transition function (`transitions.rb`,
  `transitions/`, one entry per command in `transitions/entries/`), its
  parts (`event_log.rb`, `workspace_lock.rb`, `idempotency.rb`,
  `steps.rb`, `holds.rb`, `leases.rb`, `timers.rb`, `eligibility.rb`,
  `briefing.rb`, `tokens.rb`, `seat_runs.rb`, `candidates.rb`,
  `handoff.rb`, `contract_diff.rb`, and for the rules `hook_inputs.rb`,
  `transitions/gate.rb`, `pending_transitions.rb`, `rule_checks.rb`,
  `jobs.rb`, `job_inputs.rb`, `rule_records.rb`, `role_presence.rb`,
  `reviewer_eligibility.rb`), the engine (`rules/`, which reads only), the
  sweep (`sweep.rb`, `api/bin/sweep`), the backup (`backup.rb`,
  `api/bin/backup`, `api/bin/restore`), the reads (among them
  `reads/inbox.rb`, `reads/recovery_times.rb`, `reads/rules.rb`,
  `reads/rule_timing.rb` and `reads/task_timeline.rb`), `Leverage::Replay`
  and `Leverage::LogAudit` (run by `bin/rails leverage:verify_log`;
  `Leverage::StepRepair` rebuilds from the log the steps a migration or a
  restore finds stored before the step tracker read `task.created`'s
  criteria;
  `bin/rails leverage:recovery_times` prints every recovery time and
  `bin/rails leverage:rule_timing` each rule's runs and times),
  milestone 1's `Leverage::Contract` and `Leverage::Gating`, and
  `Leverage::Providers` (`providers.rb`), the one reader of the provider
  and harness descriptors ([ADR 0022](adr/0022-providers-and-harnesses.md)):
  no other server code names a provider.
  `api/script/evals/build_inputs.rb` builds the eval suite's job inputs.
  `api/config/role_files/` holds the role files for Builder, Reviewer,
  Planner and Orchestrator. A General briefing has no role file.
  `roles.json` supplies the General briefing's `work_rules` and each job
  material's `job_rules`. The join instructions use the same sentences
  for the relevant kind of work.
  The templates in `api/config/` are `landing_prompt.txt.erb`,
  `join_http.md.erb` and `join_mcp.md.erb`. In a build from source the API
  image runs in the `api`, `sweep` and `backup` containers that
  `compose.yaml` describes. In the public app the native runtime
  (`scripts/runtime-prototype/native/runtime.rb`) runs the same three as
  processes on the Mac.

### Shared Swift library (LeverageKit)

- **Responsibility:** what the Mac side's programs share: the clients of
  the three interfaces (`OwnerClient`, `AgentClient`, `HelperClient`
  behind the protocols `OwnerAPI`, `AgentAPI`, `HelperAPI`), sent through
  `HTTPTransport`; the contract's models; the contract's fixed lists and
  operations in `Generated/Contract.swift`, written by
  `scripts/generate_swift_contract.py`; `Subprocess`, `Log` and
  `Redaction`; `ProviderCatalog` (with the model each tool names as its
  default, where it names one); `EnvironmentKeys`; and the protocols the
  app's screens depend on (`AppRuntime`, with `Notifying`,
  `InboxCursorStoring` and `SetupProgressStoring`); and the contract form's
  values and what Save task sends (`ContractDraft` and `AddTaskSave`), which
  the app's `AddTaskModel` and the end-to-end runs both call, so that those
  runs add their task through the form's own code. `Detection/` holds the
  `Detector` protocol, its rules' reply files, the `RunEvidence` of a
  failed run (a tool run's `ToolRunRecord`, or a failed provider request's
  `HTTPReplyRecord`: the status, the allowed response headers and two
  error fields of at most 64 bytes each), the `HTTPOutcomes` evaluator
  that judges a reply record from the provider's rules, and the
  `RunOutcome` a detector answers: limit (with its window and stated reset
  time), short rate limit, signed out or failed
  ([ADR 0009](adr/0009-detectors-from-recorded-and-made-replies.md),
  [ADR 0022](adr/0022-providers-and-harnesses.md)); the detectors
  themselves are the runner's harness translations. `ProviderHTTP` is the
  one executor of provider HTTP on the Mac, with `BundledProgram`, which
  tells whether a program runs from an app bundle, and
  `Providers/TokenValidity` gives a token's verdict from its validity
  reply;
  `SignInStatus` asks a tool's status command whether an account is
  signed in and keeps nothing of its output; `ToolVersionGate` gates
  login usage readers, account facts, and UI status on same-major `>=`
  tested versions ([ADR 0018](adr/0018-usage-readers-and-their-tested-versions.md)); `RunEndReport` is the one line
  a runner prints when its account stops, naming the task, the review or
  the job it was on. The models of the rules, the rule checks, the jobs and
  a task's timing are in `Models/`. The registry's list of providers that
  met both eval bars is `ContractLists.orchestratorTestedProviders`.
  The generator also writes the agent tool schemas to
  `Generated/AgentTools.swift` from the interface contract, and the model
  catalog to `Generated/ModelCatalog.swift`. The clients of the account
  service are here too: `HostedSessionClient` (sign-in and the account
  calls), `HostedAccountAccess` (the hosted session and its offline
  lease in the Keychain, see [Hosted workspace access](#hosted-workspace-access))
  and `HostedSubscriptionClient` (see
  [The subscription service's client](#the-subscription-services-client)).
  `ReleaseGate` reads the release record the packaged API also reads
  ([DEPLOY.md](DEPLOY.md#release-status-and-rollback)).
- **Owns:** every HTTP call from the Mac side to the API and to the
  account service, and the decoding of the answers.
- **Depends on:** Foundation (`FoundationNetworking` where it exists), the C
  library, the API over HTTP and the account service over HTTPS.
- **Code:** `mac/Sources/LeverageKit/`; tests in `mac/Tests/LeverageKitTests/`.

### Reference runner (LeverageRunner)

- **Responsibility:** one seat's work, as a process the helper starts. It
  long-polls `GET /v1/next`, claims a task or a review, acknowledges the
  briefing, heartbeats the lease, runs the provider's tool for each open
  criterion (a builder) or once per review (a reviewer), reads the marker
  lines `LEVERAGE-EVIDENCE`, `LEVERAGE-CANNOT`, `LEVERAGE-CRITERION` and
  `LEVERAGE-NOTES` from the answer, and sends the calls. One translation
  per harness, in `Harnesses/<Harness>/<Harness>Translation.swift`, gives
  the tool's arguments, reads its answer and holds its limit and sign-out
  rules; `HarnessTranslations.translation(for:)` switches over every
  harness with no `default` (see [Providers' tools](#providers-tools)).
  `LeverageRunner probe` runs one test prompt, for the helper's `test_prompt`
  check, and on exit `1` writes one JSON `{"error":...}` line with a bounded,
  sanitized failure message to standard output while logging nothing from tool
  output. On a stop signal it
  ends the tool's process group, gives back what it holds and exits 0.
  A failed tool run or a work reference that names no folder on this Mac
  gives the work back. The builder handles `LEVERAGE-CANNOT` as described
  in [Clients](PRD.md#clients). After a release, the runner waits a second
  before it polls again because the server offers released work straight
  back to the seat. Three failed
  tool runs in a row, or three flows in a row that end by giving their
  work back, end the runner with code 4, which the helper reports as a
  run stopped with `error`.
  After a failed tool run of a seat with a credential, `Interruption` asks
  the detection of the harness's translation and, when that settles
  nothing, `SignInStatus`;
  it retries a short rate limit after 5, 15 and 45 seconds. A failed
  provider request's record would be judged by the provider's
  `HTTPOutcomes` instead, with its rate limit a failure; no run sends one
  yet, and `RunnerHTTP` builds the runner's `ProviderHTTP` from its own
  program for the run that will. A tool's answer carries its `RunUsage`
  (input, output and cache tokens, and a stated cost); the run reports
  its input and output tokens, as before. On a limit or
  a sign-out it stops heartbeating, gives back nothing, prints one
  `RunEndReport` line on standard output and exits 5. Started with work to
  continue (`LEVERAGE_CONTINUE_TASK_ID` or `LEVERAGE_CONTINUE_REVIEW_ID`),
  it goes on from that work's first criterion that has not passed. A
  builder's or reviewer's prompt carries the briefing's rules as quoted
  material. A command that answers `pending` is asked for again by its key
  until it is decided; a submit refused `blocked_by_rule` is worked again
  with the rule's name and reason as quoted material, up to the server's
  re-run limit. The builder runs approved actions in `FinishingFlow` and
  reports the work through the agent interface. `JobFlow` claims one job
  and calls `CheckJob`, `DraftJob`, `QuestionJob` or `ApprovalJob`. The
  runner sends the result once and asks `GET /v1/next` every 30 seconds
  while the tool runs.
  [ADR 0012](adr/0012-how-task-text-reaches-a-checker.md)
  The General runner uses `SeatRole.actsAs` to take
  jobs, reviews and tasks in one polling loop. While idle it is offered
  a job first, then a review, then a task. Its build and review prompts
  give the briefing's `work_rules` before quoted task text. Its fresh
  job prompts give `job_rules` from the material. General eval mode
  measures these job prompts on app-managed default models.
  It writes no role, skill or Markdown file into a work folder.
  Each builder tool run is recorded in the run's transcript
  (`TranscriptRecorder`, FR-200): the prompt is sent with
  `record_transcript` before the tool starts, then what the harness's
  translation reads from its output, redacted of the seat token and a
  token run's key and then of any credential `Redaction.redactingTokens`
  knows by its shape, also in JSON-escaped text, within a window of
  about 25,000 characters past the 8,000 kept, and an interruption's note
  before the `RunEndReport`.
  What it recorded is sent before a submit or a release, while the seat
  still holds the task; the server then ends the run, and the runner's
  next flow on the task records from position 0.
  [ADR 0036](adr/0036-run-transcripts-kept-by-leverage.md)
  `LeverageRunner eval` runs the two eval suites through the production
  `CheckJob` or `ApprovalJob` without serving the HTTP API.
  [ADR 0013](adr/0013-eval-suites-for-rules-a-model-judges.md)
- **Owns:** nothing stored. It makes `<work root>/<task id>/` when a task
  names no folder, and `<work root>/jobs/<random id>/` for each tool run
  of a check or draft job, removed after the run. A mention reply's or a
  recommendation's run gets a new folder in the system's temporary folder
  instead, `leverage-mention-<id>` or `leverage-recommendation-<id>`, also
  removed after it ([ADR 0033](adr/0033-best-effort-isolation-for-app-run-replies.md)).
  A builder whose briefing lists earlier runs gets
  `leverage-transcripts-<random>` there too, holding their transcripts,
  removed when its work on the task ends (FR-201). It runs no tool in a folder that
  `WorkFolder.mayRunTool` refuses (see
  [Trust boundaries](#trust-boundaries)).
- **Depends on:** LeverageKit.
- **Code:** `mac/Sources/LeverageRunner/`; tests in
  `mac/Tests/LeverageRunnerTests/`.

### MCP server (LeverageMCP)

- **Responsibility** is to expose the agent interface as tools over MCP.
  The client's settings start the process. `ToolCatalog` lists the
  generated tools for the configured role, and `ToolCaller` forwards
  calls through the shared HTTP transport. The `get_join` tool reads
  the MCP form of the join instructions. The server keeps the current
  task or review in memory for heartbeats and work calls.
  [ADR 0014](adr/0014-the-mcp-server-is-a-swift-program-over-standard-input-and-output.md)
- **Owns** the MCP session, with the Rails API authoritative for seat
  authorization, idempotency and work state.
- **Depends on** LeverageKit, Foundation and CoreFoundation.
- **Code** lives in `mac/Sources/LeverageMCP/`, with tests in
  `mac/Tests/LeverageMCPTests/`.

### Mac helper (LeverageHelper)

- **Responsibility:** a command-line program the app starts with the
  helper's token. It long-polls `GET /v1/helper/next` and does one request
  at a time: the three login checks of Add credential and Verify (tool
  installed, signed in, test prompt), with progress per check and bounded,
  redacted `detail` on failed post-sign-in checks (`test_prompt` and
  `token_works`), never on `signed_in` or `tool_installed`; installing
  a provider's tool from its catalog source after the owner confirmed;
  starting a seat's run (seat-token pickup, then `LeverageRunner` with the
  token on its standard input and the account and the work to continue in
  its environment) and
  stopping it; and Sign in again (`SignInAgain`: the provider's own
  sign-in, then the verify checks). A start for a seat whose run is alive
  is a hand-over: the new token first, then the old run is stopped, then
  the new one starts. A seat of any of the five roles is started the same
  way. When a runner exits 5 the helper reads its last line
  and sends `report_limit` or `report_signed_out`, with the job's id when
  the run was on a job (`InterruptionReporter`). It never adopts an existing
  account folder: Add always starts from a new, empty one. It stops its
  runs and exits when its token answers `401` (exit 3) or when the app that
  started it is gone (`ParentWatch`, in LeverageKit), also when it was
  gone before the helper looked (its parent is launchd). A runner watches
  the helper the same way and stops as on SIGTERM when the helper is gone,
  also when it was gone before the runner looked.
  How long each part of a stop is given is `StopTimings`, in LeverageKit:
  the app waits 16 seconds for the helper, the helper 10 for a runner, and
  a runner 4 to give back what its seat holds.
- `UsageRead` runs a version-gated login reader or asks LeverageKit's
  `ProviderHTTP` for a token provider's reply, and the token check takes
  its verdict from LeverageKit's `TokenValidity`. It reports the reading separately from
  the check outcome. `LocalChannel` decodes credential messages.
  `PendingTokens` holds a pasted value until Add checks it. The vault
  saves successful tokens by credential ID. `CredentialCleanup` cancels
  work for a forgotten credential and handles local deletion.
  `StartupCredentialSweep` runs once before the request loop's first look:
  it reads `GET /v1/helper/credentials` (the workspace and its credential
  ids) and deletes a saved token or account folder marked with that
  workspace whose id is not listed. A failed, late or empty list deletes
  nothing. Tokens carry the mark as their Keychain item's comment, folders
  as a `.leverage-workspace` file; what has no mark is never deleted.
- **Owns:** the account folders, the tools Leverage installed, and the
  runs' logs, under the support folder (see [Data](#data)).
- **Depends on:** LeverageKit, Foundation and macOS Security when available.
- **Code:** `mac/Sources/LeverageHelper/`; tests in
  `mac/Tests/LeverageHelperTests/`.

### Mac app services (LeverageAppServices)

- **Responsibility:** what the app does outside its window, without
  SwiftUI: `ManagedGuestServer` (the workspace in the app bundle: in the
  public build the signed native workspace, in the managed-candidate build
  the Linux `WorkspaceGuest`; its start, the wait for its endpoint, and
  its stop) with `InstalledBeta*` (the public build's move of a Docker
  beta's workspace into it, described in
  [the native workspace's README](../scripts/runtime-prototype/native/README.md));
  `ServerFiles` (the server folder) and `ServerSupervisor` (Docker
  Desktop, `docker compose up -d`, the wait for health), which only a build
  from source uses; `DockerLocator` (the `docker` program in four known
  folders, for `ServerSupervisor` and the beta's move, and the
  executable-file check `HelperSupervisor` also uses); `HelperSupervisor` (the
  helper's token, process, standard input, restart and stop), `AppLock` (one app
  per support folder), `SessionStore` (`KeychainSessionStore` and
  `MemorySessionStore`), `ProcessRunner` for docker's commands,
  `UserNotifier` (macOS notifications through the platform's
  `UserNotifications`), `InboxCursorStore` (the last Needs you item
  announced), `SetupProgressStore` (the owner's choice about first-run
  setup), `SubscriptionStore` (the subscription's state as the Mac last
  learned it), `SupportFolder` (where the support folder is) and
  `AppLogFile` (the app's own `logs/app.log`). `ServerFiles` also makes
  the backups folder.
- **Owns:** the server folder, the backups folder, the inbox cursor file,
  the setup choice file, `subscription-accounts-v3.json`, its copy
  `subscription-accounts-v3-unreadable-entry.json`, the set-aside
  `subscription-v1.json` and `subscription-accounts-v2-original.json`,
  `logs/app.log` and the owner's session in the Keychain.
- **Depends on:** LeverageKit and Foundation.
- **Code:** `mac/Sources/LeverageAppServices/`; tests in
  `mac/Tests/LeverageAppServicesTests/`.

### Mac app (LeverageApp)

- **Responsibility:** the owner's window. It starts the server and, after
  sign-in, the helper; creates the owner's sign-in on a new installation,
  signs in and out; and shows the board (with the Ideas lane), the task
  page with its log, its Timing section, its rule checklist with "Let it
  through once" and "Run it again", and "Draft the details", Change the
  task, Pause and Continue, the Add task form (with Save as an idea), Needs
  you, the Agent roster with Connect for the five roles, Pause, Resume,
  Change and Remove, the Credentials list with Add credential, Refresh,
  Verify all, usage and resets where available, and row actions, the
  Handoff tab with a reorderable list and its eight fixed rules, and
  the Rules tab with Rules and Workspace settings, Projects, Activity and
  Decided for you. The app's Settings window keeps its appearance choice
  in macOS preferences and, for a hosted account, offers Delete Account,
  which calls the account service with the Keychain bearer and the
  password and then revokes the device session as Sign out does. The sidebar account menu reads the sign-in email
  for the current owner session, opens the same native Settings window
  and calls the same sign-out action as the Leverage menu. The task page
  includes questions, outward actions and task settings.
  On a new installation the signed-in window opens on the setup assistant,
  and after that is left the task board carries the setup checklist with
  its spotlight ([onboarding/PRD.md](onboarding/PRD.md)). `SetupModel`
  reads the four steps from the logins, the agents and the board each
  time, and keeps only the owner's choice, through `SetupProgressStoring`.
  `InboxWatcher` announces each Needs you item once, through
  `Notifying`, and keeps the count on the tab. The restart item uses the
  existing Start command and a link to Agents. Every owner-facing sentence
  is a case of a copy catalog, checked against the PRD's banned terms by
  `CopyTests`. `Live.swift` builds the real services (`LiveSettings`, the
  support folder's lock, the notifier and the inbox cursor); the image tag
  comes from the bundle's `LeverageAPIImageTag`.
- **Owns:** nothing stored itself; the services above keep the session and
  the inbox cursor.
- **Depends on:** LeverageKit, LeverageAppServices and SwiftUI.
- **Code:** `mac/Sources/LeverageApp/` (`Shell/`, `SignIn/`, `Board/`,
  `AddTask/`, `TaskPage/`, `NeedsYou/`, `Agents/`, `Credentials/`,
  `Handoff/`, `Settings/`, `Design/`); tests in
  `mac/Tests/LeverageAppTests/`. `scripts/build_app.sh` assembles
  `dist/Leverage.app` from it, the helper, the runner, the MCP server and
  `mac/Packaging/`.

### Account service (accounts)

- **Responsibility:** the hosted Leverage account, shared by the web and
  the Mac ([ADR 0020](adr/0020-hosted-leverage-accounts.md)): signup,
  email verification, sign-in with separately revocable browser and
  native sessions, password recovery, email change and account deletion;
  the one-minute workspace grant that the Mac obtains with its native
  bearer and the API redeems; the subscription service, with Stripe
  Checkout, the customer portal and signed Stripe events
  ([ADR 0023](adr/0023-the-subscription-service.md)); and the admin page
  at `/admin` for verified admins
  ([admin PRD](admin/PRD.md#what-ships-first)), whose profile images
  Active Storage keeps in S3
  ([ADR 0026](adr/0026-store-profile-images-on-s3-with-active-storage.md)).
  It also receives [legacy Mac interactions](../accounts/README.md#mac-interaction-analytics)
  from older Mac builds.
  For [Hosted apps](hosted-apps/PRD.md) it answers the hosting service's
  calls under `/hosting/v1/` (the session check, the live apps limit and
  gate codes), sends a signed-in owner or admin through the gate with a
  one-time code, and shows an account's apps on the admin page
  ([ADR 0031](adr/0031-the-account-service-roles-call-the-hosting-admin-api.md)).
  A second process of the same image, `bin/mail-worker`, delivers the mail
  outbox tables and the hosting service's account states and teardown
  requests, and prunes expired sessions, grants, gate codes, rate counters
  and Stripe events. It is a Rails application of its own, with its own
  PostgreSQL database; it shares no code, table or contract file with the
  API.
- **Owns:** its PostgreSQL database (RDS in production), the account
  host's HTTP interface (described by its controllers and tests, not by
  `api/contract/`), the Stripe customer binding and the profile image
  bucket.
- **Depends on:** PostgreSQL, the gems in `accounts/Gemfile`, Stripe, SES
  or an SMTP server for mail, S3, STS (only to forward the hosting
  service's signed identity requests), and the hosting service's admin
  API over HTTP, signed with SigV4
  ([hosting-api.md](hosted-apps/hosting-api.md#account-service-calls)).
- **Errors:** a native caller gets `{"error": "<message>"}`, a browser an
  HTML page (`ApplicationController#problem`).
- **Runs on:** AWS, from the templates in `infra/accounts/`
  ([ADR 0031](adr/0031-the-account-service-roles-call-the-hosting-admin-api.md),
  [operations](../infra/accounts/README.md)).
- **Code:** `accounts/`; tests in `accounts/test/`, run by
  `accounts/compose.test.yaml` ([its README](../accounts/README.md)).

### Hosting service (hosting)

- **Responsibility:** [Hosted apps](hosted-apps/PRD.md) on AWS
  ([ADR 0030](adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md)):
  push grants, deploys with their signed receipts, Share and Remove app
  for the Mac helper; the router with the gate, waking and static sites;
  the admin API, account states and teardowns for the account service;
  and the scheduled warm invoke, daily database wake, figures, database
  guard and visitor salt.
  Its HTTP interface is [hosting-api.md](hosted-apps/hosting-api.md). It
  is Ruby with no framework, run as Lambda functions from one code unit;
  it shares no code, table or contract file with the API or the account
  service.
- **Owns:** its three DynamoDB tables (records, the name table and the
  figures), the static sites' S3 bucket, each app's ECR repository,
  function, and database and login on the shared Aurora cluster, and the
  receipt key in KMS.
- **Depends on:** the gems in `hosting/Gemfile` (the AWS SDK's service
  gems), the AWS services above, and the account service, over HTTP, for
  hosted sessions, the live apps limit and gate codes. Every AWS call is
  behind an adapter in `hosting/lib/hosting/aws/`; the domain code takes
  the adapters as arguments, and its tests use in-memory fakes.
- **Errors:** `Hosting::Error`, answered as the API's transport error
  shape, `{"error":{"code","message"}}`, with the codes of
  [hosting-api.md](hosted-apps/hosting-api.md#error-codes); a 5xx answer
  hides the message.
- **Runs on:** AWS, in the apps account, from the templates in
  `infra/hosted-apps/` ([operations](../infra/hosted-apps/README.md)).
- **Code:** `hosting/`; tests in `hosting/test/`, run by
  `hosting/compose.test.yaml` with no network.

### Test units

`LeverageTestSupport` holds what the Swift tests share: the stand-in tool
locator, temporary folders, `StubURLProtocol` and in-memory fakes of the
three API protocols and of the app's runtime, among them `FakeNotifier`
and `FakeInboxCursorStore`. `LeverageEndToEndTests` runs the built helper
and runner against the real API. `scripts/e2e_core_loop.sh` also runs
Prompt agents against the real API to check joining, removing the seat,
reporting a model and effort, adding a task and enforcing Deliver.
`scripts/e2e_handoff.sh` runs the nine interrupted cases, and
`scripts/e2e_rule_checks.sh` runs the eleven rule-check cases.
`scripts/e2e_questions_approvals.sh` adds eight runs and starts the built
MCP server against the real API with `ScriptedMCPClient`.
`LeverageMCPTests` checks protocol, process, tool and heartbeat behavior.
`mac/Tests/StandIns/` holds the stand-in tools (`claude`, `codex`, `agy`,
`grok`, an installer and an archive) in Python and shell, and under
`replies/` the provider replies the detectors are tested against and the
stand-ins play; it is not a code unit.

### Allowed dependency directions

Code imports only along these directions (rule AR-005). Each code unit is a
Swift target or a Rails application; "may import" lists the other code
units it may import, and nothing else of ours. Platform modules and
libraries are not code units: rule AR-004 covers them. Across components,
the Mac side reaches the API only over HTTP, through LeverageKit, and the
API calls nothing on the Mac side.

The runner and the helper never import each other: the helper starts the
runner as a process. The app imports neither: it reaches the helper only
through the server and by starting its process. The units and their
directions are recorded in [ADR 0005](adr/0005-code-units-of-the-core-loop.md)
and [ADR 0014](adr/0014-the-mcp-server-is-a-swift-program-over-standard-input-and-output.md).

| Code unit | Folder | May import |
|---|---|---|
| `LeverageKit` | `mac/Sources/LeverageKit/` | nothing |
| `LeverageRunner` | `mac/Sources/LeverageRunner/` | `LeverageKit` |
| `LeverageMCP` | `mac/Sources/LeverageMCP/` | `LeverageKit` |
| `LeverageHelper` | `mac/Sources/LeverageHelper/` | `LeverageKit` |
| `LeverageAppServices` | `mac/Sources/LeverageAppServices/` | `LeverageKit` |
| `LeverageApp` | `mac/Sources/LeverageApp/` | `LeverageKit`, `LeverageAppServices` |
| `LeverageTestSupport` | `mac/Tests/LeverageTestSupport/` | `LeverageKit` |
| `LeverageKitTests` | `mac/Tests/LeverageKitTests/` | `LeverageKit`, `LeverageTestSupport` |
| `LeverageRunnerTests` | `mac/Tests/LeverageRunnerTests/` | `LeverageKit`, `LeverageRunner`, `LeverageTestSupport` |
| `LeverageMCPTests` | `mac/Tests/LeverageMCPTests/` | `LeverageKit`, `LeverageMCP`, `LeverageTestSupport` |
| `LeverageHelperTests` | `mac/Tests/LeverageHelperTests/` | `LeverageKit`, `LeverageHelper`, `LeverageTestSupport` |
| `LeverageAppServicesTests` | `mac/Tests/LeverageAppServicesTests/` | `LeverageKit`, `LeverageAppServices`, `LeverageTestSupport` |
| `LeverageAppTests` | `mac/Tests/LeverageAppTests/` | `LeverageKit`, `LeverageApp`, `LeverageTestSupport` |
| `LeverageEndToEndTests` | `mac/Tests/LeverageEndToEndTests/` | `LeverageKit`, `LeverageTestSupport` |
| `api` | `api/` | nothing |
| `accounts` | `accounts/` | nothing |
| `hosting` | `hosting/` | nothing |

`python3 scripts/check_imports.py` checks the code against this table.

## Cross-cutting mechanisms

Each concern has one mechanism on each side (rule AR-006). "None yet" means
the first change that needs one chooses it and adds it here.

| Concern | API (`api/`) | Mac side (`mac/`) |
|---|---|---|
| Errors | `ApplicationController` answers every error with the contract's transport error body, `{"error":{"code","message"}}`, with codes defined in the interface schema, including `423 workspace_locked` for a valid bearer that cannot currently access its hosted workspace. Errors raised before a controller runs go through `ApplicationController.exceptions_app`, and `BodySizeLimit` and `JsonBodiesOnly` (`api/lib/middleware/`) answer a body over 4 MiB and a body not sent as JSON `400 malformed` in the same shape. A 5xx answer hides the message, which is logged. A refusal from a command answers `409` with the outcome body. | `LeverageClientError` in LeverageKit for what the clients raise (a transport error with its code, a refusal, an unexpected status or body); a network failure passes through as the `URLError` that `URLSession` threw. The account host answers `{"error"}` instead, so its clients raise their own: `HostedSessionError` for sign-in and `SubscriptionServiceError` for the subscription service. |
| Logging | `Rails.logger`; in production to standard output, tagged with the request ID. Each command adds one line, `leverage.command`, with the command, the caller, the key, the outcome, the refusal code, four timings (the lock wait, the event and step writes, the whole transition and the time in `Transitions::Gate`) and the rule a `blocked_by_rule` refusal names (`Leverage::CommandLog`); never a header, a body or a rule's reason. A logged parameter keeps its key, and its value only when the value is an id, a number or true or false: every other text, task text and a rule's words among it, is `[FILTERED]`, and so is anything shaped like a token. | `Log` in LeverageKit: one line per message to standard error, `<UTC time> <component> <level>: <message>`, after `Redaction` removes tokens (keeping their prefix), bearer values and email addresses. The app sends the helper's output to `<support folder>/logs/helper.log`, and the helper each run's to `logs/seat-<id>.log`; the app's server and helper supervisors also keep their lines in `logs/app.log`; each is replaced once it passes 5 MB. |
| Configuration | Environment variables, read under `api/config/`: in a build from source set from `.env` through `compose.yaml`, in the public app set by the native runtime (`runtime.rb`). The backup's are `BACKUP_DIR`, `BACKUP_KEEP` and `BACKUP_EVERY_HOURS`; in a build from source the host folder is `LEVERAGE_BACKUP_DIR`. | The process environment, every name in `EnvironmentKeys` in LeverageKit (`LEVERAGE_API_URL` and the rest, among them the run's `LEVERAGE_CREDENTIAL_ID`, `LEVERAGE_CONTINUE_TASK_ID` and `LEVERAGE_CONTINUE_REVIEW_ID`, the app's `LEVERAGE_NOTIFICATIONS`, and `LEVERAGE_EVAL` and `LEVERAGE_EVAL_REAL`, read only by `LeverageRunner eval` and `scripts/eval_rule.sh`; [DEPLOY.md](DEPLOY.md) lists them). The helper also reads `LEVERAGE_TOKEN_STORE`, `LEVERAGE_PROVIDER_API_BASE` and `LEVERAGE_READ_TIMEOUT_SECONDS`; a development helper hands the loopback override it accepted to the runner, and a bundled program refuses one. The bundle's image tag is the `Info.plist` key `LeverageAPIImageTag`. |
| Persistence | Active Record on PostgreSQL; the record of each backup is the `backup_runs` table. | `KeychainSessionStore` keeps the owner's session, and this Mac's device token for the account service ([ADR 0050](adr/0050-limiting-sign-in-guesses-per-account.md)). API calls keep nothing on disk: `HTTPTransport.uncachedSession` has no URL cache and no cookies. The bundled helper uses `KeychainTokenVault` for one item per verified API token. Development and smoke helpers use the memory vault. External MCP client settings may contain a self-connected seat's token. The app keeps the appearance choice in macOS preferences through `ThemeSelection` (`appAppearance` for the standard base, `appThemeID` for an optional folder theme and `appThemeBase` to detect a choice made by an older build, and `appThemeLayouts` for explicit layout choices keyed by theme ID). The subscription's state is a file in the support folder, `subscription-accounts-v3.json`, kept by `SubscriptionStore` in LeverageAppServices, as the inbox cursor and the setup choice are kept by their stores. The runner keeps its marks of paid recommendation attempts under `solution-attempts` in the support folder (`SolutionsJob`), and each mention cost report, from the moment the run's usage is known until the API has answered it for good, in a file of its own under `mention-costs/<seat id>` (`LateMentionCosts`, FR-129; the helper gives the runner `LEVERAGE_SEAT_ID`): ids, key and usage, no secret. Export Workspace (FR-085) writes only through `WorkspaceExportWriter`, into a new folder the owner picks, readable by the owner alone. [ADR 0017](adr/0017-api-tokens-the-keychain-and-the-local-channel.md) |
| Notifications | None. | `Notifying` in LeverageKit's `AppRuntime`; the real one is `UserNotifier` in LeverageAppServices, on the platform's `UserNotifications`, made only by `UserNotifier.make(bundleURL:environment:)` and only for a `.app` bundle with `LEVERAGE_NOTIFICATIONS` not `off`; everywhere else, tests included, the form that posts nothing. `InboxWatcher` in LeverageApp is its caller for the server's items, and `SubscriptionModel` for the Subscription item the app opens itself. |
| Backups | `Leverage::Backup` (`api/lib/leverage/backup.rb`), run by `api/bin/backup` in the `backup` service and by `api/bin/restore` ([ADR 0010](adr/0010-daily-backup-and-restore.md)). | None: the app only makes the folder (`ServerFiles`). |
| How a run ends for a reason | `report_limit` and `report_signed_out` (`report_job_limit` and `report_job_signed_out` for a job's run) through the transition function; `Leverage::Handoff` decides what follows. | The harness translation's detection in LeverageRunner for a tool run, LeverageKit's `HTTPOutcomes` for a failed provider request, and `SignInStatus` in LeverageKit, asked by the runner's `Interruption`; exit code 5 with one `RunEndReport` line on standard output; the helper's `InterruptionReporter` sends the report ([ADR 0008](adr/0008-how-a-run-moves-to-another-account.md)). |
| Child processes | None. | `Subprocess` in LeverageKit uses an absolute program path, an allow-listed environment, its own process group, drained outputs and a time limit or stop that ends the group. Standard input defaults to `/dev/null`. The session form keeps input open for the helper channel and Codex app-server. `ProviderCatalog.toolEnvironment` builds the tool environment and `HelperSupervisor` builds the helper's environment. Docker gets only `HOME` and `PATH`. |
| Requests to a provider's API | None. | `ProviderHTTP` in LeverageKit uses an ephemeral `URLSession` for a single bounded GET and returns only the catalog's allowed response headers. The helper sends its token checks and usage reads through it; the runner's `RunnerHTTP` builds it from the runner's own program. The runner's one provider request is the token sign-in check: after a token's tool run fails in a way no rule names, `ProviderSecret.signInAnswer` sends one authenticated GET to the provider's model listing ([ADR 0024](adr/0024-tokens-through-opencode.md) item 13). That check is not a run's work: no run sends its own provider request yet, whose record `HTTPOutcomes` would judge. In a test process `ProviderHTTPTestGuard` lets it send only to the loopback override or an in-memory `ProviderHTTP.StandIn` (FR-074). The Leverage API's `HTTPTransport` uses separate authentication and exposes no headers. |
| App to helper | Helper work is queued through the owner interface. | `HelperSupervisor` starts and stops the helper and sends the messages in [Interfaces](#interfaces) on standard input, its token first. The support folder holds the pending cleanup queue described in [ADR 0017](adr/0017-api-tokens-the-keychain-and-the-local-channel.md). |
| Shared helpers | `Leverage::Contract` (`api/lib/leverage/contract.rb`) reads `api/contract/` and validates a payload against its schema with `json_schemer`. | LeverageKit. |

The hosting service (`hosting/`) has one mechanism for each concern: errors
are `Hosting::Error`, answered in the transport error shape; logging is one
JSON line per event on standard output, which Lambda sends to the
function's log group, with no address, token or secret in it (the router's
lines are the figures' source, HA-20); configuration is the function's
environment, read by `Hosting::Config`; persistence is DynamoDB through
`Hosting::Store` and its key-value adapter, the first use of DynamoDB in
the project, chosen in
[ADR 0030](adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#hosting-service)
so that serving a page never wakes the shared cluster.

The helper's environment includes the API address, the support folder
and the allowed launch settings, including `LEVERAGE_TOKEN_STORE`; its own
token is the first line of its standard input. A runner's environment
holds the run's inputs, `HOME`, `TMPDIR`, `LANG`, `USER` and
`PATH=/usr/bin:/bin`; its seat token is the first line of its standard
input. No token is in a process environment the app or the helper sets,
since any process of the same user can read another's startup
environment. A provider's
tool gets `PATH`, `HOME`, `TMPDIR`, `LANG`, its account folder variable,
`USER` for Claude, and any fixed variables its descriptor sets under
`tool.set_environment` (`GROK_DISABLE_AUTOUPDATER=1` for Grok).

## Data

- **Where.** PostgreSQL is the only store of the workspace: in a build
  from source in the `db` container, in the public app in the native
  runtime's cluster under `native/` in the support folder. The PRD's [Data model](PRD.md#data-model) is the requirement;
  `api/db/structure.sql` is the schema, built by the migrations in
  `api/db/migrate/`. It has the tables the Data model names plus
  `sessions`, `helper_requests` and `briefing_acknowledgements` (owner
  sign-in, the helper's requests and briefing acknowledgements),
  and each but `workspaces`, `backup_runs` and `imaginarium_catalogs` has a
  `workspace_id` with a foreign key. A dump is of the whole database. The Core loop added
  `helper_requests.params` and `helper_requests.progress` (the non-secret
  inputs of a request, and per-check progress) and `seats.wanted_running`.
  The Handoff milestone added `backup_runs`, `credentials.limited_since`
  (a limit was reported; `limited_until` is set only with it),
  `seats.run_credential_id` (the account the seat's current run is on) and
  `seats.run_stop_reason`. `credentials.single_login` is the provider
  descriptor's fact, copied by Add credential; one partial unique index
  on it replaced the Gemini-only index (PRD FR-064). The Rule checks milestone added
  `pending_transitions.params` and `jobs.attempt_number` and no table: the
  rules live in `rules` and `rule_versions`, a check in `rule_checks` with
  one `rule_check_attempts` row per attempt and one `jobs` row per model
  attempt, and a waiting command in `pending_transitions`.
  `task_runs` and `task_run_entries` hold each builder run and its
  transcript ([ADR 0036](adr/0036-run-transcripts-kept-by-leverage.md));
  `Leverage::TaskRuns` alone writes them, outside the event log and the
  replay.
  `pending_transitions.params` is the request the command will complete
  with; it is task text, a check refuses it unless the transition is
  `pending`, and the transition empties it when it completes, is refused
  or is cancelled. CI migrates from zero, with `structure.sql` moved
  away so the migrations run, and fails when the result differs from the
  committed file. From the Core loop on, migrations only go forward.
- **Who writes.** Workspace changes go through `Leverage::Transitions`. The
  sweep writes its own `sweep_runs` rows. The database owner installs and
  publishes catalog revisions following [Deployment](DEPLOY.md#publishing-an-imaginarium-catalog). Only `Leverage::EventLog`
  inserts into `events`, no controller or read writes, and no file under
  `api/lib/leverage/rules/` calls a writing Active Record method; a static
  test holds all three. The one row a read causes is the board read's
  rate-limit count in `board_read_counts` (FR-214, proposed, behind
  `LEVERAGE_BOARD_READ_ENABLED`), which the `BoardReadCount` model writes
  before the read's snapshot opens, outside the event log and the replay,
  as `hosted_adoption_attempts` is written. Each read deletes its seat's
  rows older than 60 seconds before it counts, so a seat keeps at most 30
  rows, and seats are never deleted. The schema itself refuses what
  the PRD forbids:
  - `events` and `rule_versions` are append-only: a trigger refuses
    `UPDATE`, `DELETE` and `TRUNCATE` for every role. The server and the
    sweep log in as `leverage_api`, a member of `leverage_app`, which has
    no right to change either even with a trigger switched off
    ([ADR 0007](adr/0007-sweep-service-and-database-login-role.md)).
  - `imaginarium_catalogs` is also append-only. Each row stores a complete
    JSON revision, so a read gets its prompts and image bytes together.
  - A task's state changes only in a transaction that writes an event for
    that task in its workspace: two deferred constraint triggers on
    `tasks` check at commit for an `events` row whose `xact_id` (set by
    default to `pg_current_xact_id()`) is the transaction's own. A
    transaction id means nothing outside its cluster, so `bin/restore`
    sets `xact_id` to 0, which no transaction has, on every event it
    restores.
  - `rule_checks (rule_id, rule_version_id)` and `rules (id,
    current_version)` are composite foreign keys, so a check's version and
    a rule's current version belong to that rule.
  - A seat reviews at most one review at a time: the unique index on
    `reviews.reviewer_seat_id` counts only reviews with no verdict.
  - The `leverage_app` role (`NOLOGIN`, kept by the `db:grants` task after
    every task that builds or changes the schema) has `SELECT, INSERT` on
    `events` and `rule_versions`, `SELECT` only on `backup_runs`,
    `imaginarium_catalogs` and Rails' own `schema_migrations` and
    `ar_internal_metadata` (which only
    the owner role's migrations write), `SELECT, INSERT, UPDATE, DELETE`
    on every other table, and no `TRUNCATE`.
    Migrations, tests, the backup, the restore and other commands use the
    database's owner role. Runs of `db:grants` go one at a time across the
    cluster, under an advisory lock taken in the `postgres` database, since
    two at once fail with "tuple concurrently updated".
- **What is never stored.** No column holds a token or a password in the
  clear: the only such names are `token_hash` (`sessions`, `helpers`,
  `seats`, a SHA-256 hex digest) and `users.password_digest` (bcrypt). A
  check constraint refuses any key named `token` or ending in `_token`, in
  any letter case and at any depth, in `commands.result`,
  `commands.refusal`, `helper_requests.result`, `helper_requests.params`
  and `helper_requests.progress`; the last two also refuse a key named
  `name`. A count named `tokens` is allowed. A credential is a row with a
  name, a kind and a state; no login, sign-in token, settings folder or
  keychain reference has a column.
- **How long.** The sweep deletes `commands` rows (the idempotency keys and
  stored outcomes) and `sweep_runs` rows older than 7 days. Delete content clears the applicable content columns while keeping
  the event log and timing records. Claim receipts store references to
  comments from the original briefing. Reads resolve those references
  against the content table.
- **Credential readings.** The server keeps typed figures, resets,
  observation time, state and tool version in `credential_readings`.
  The Credentials snapshot shows the newest observed reading per added
  credential. Removing a credential deletes its readings. The sweep
  deletes finished and failed `read_usage` requests after seven days.
  Plan and account email are kept in their credential row.
- **Backups.** The `backup` service dumps the whole database once a day
  (`pg_dump` custom format) into a folder on the Mac, outside the
  database's own storage (Docker's volume in a build from source,
  `native/` in the public app): the app's `<support folder>/backups`, folder 0700, each file
  0600. It keeps the newest 14 dumps that its `backup_runs` rows name and
  never touches another file. A dump holds personal data (the owner's
  email and password digest, account names, every task's text) and no
  provider secret. `bin/restore` makes the database again from one dump
  and passes only if the replay test passes
  ([ADR 0010](adr/0010-daily-backup-and-restore.md);
  [DEPLOY.md](DEPLOY.md) says how).
- **Values.** Closed values are plain `text` columns, checked by the
  application against `api/contract/registry.json`; there is no PostgreSQL
  enum type. Durations that are settings are integer seconds.
- **On the Mac.** Under the support folder, `~/Library/Application
  Support/leverage` (or `LEVERAGE_SUPPORT_DIR`): in a build from source
  `server/` (the compose file and the `.env` with the database passwords
  and `SECRET_KEY_BASE`, folder 0700, files 0600), in the public app
  `native/` (the database cluster and `database-secrets.json` with the
  database passwords and `SECRET_KEY_BASE`, folder 0700, file 0600),
  `accounts/<credential id>/` (a Claude or Codex
  login's own settings folder, made new by Add and removed after a failed
  Add or confirmed Remove), `tools/<provider>/` (a tool Leverage unpacked),
  `work/<task id>/` (a task's folder when it names none), `runs/<run
  id>/` (a run on an API token's own folder, mode 0700, holding no secret,
  removed when the run ends and emptied at the helper's start), `logs/`
  (`app.log`, `helper.log`, one `seat-<id>.log` per run and, in the
  public app, `native-workspace.log`), `backups/` (the daily
  dumps, folder 0700), `inbox-cursor` (mode 0600: one number, the `seq` of
  the last Needs you item the app announced, so that each is announced
  once across restarts), `subscription-accounts-v3.json` (mode 0600: the
  subscription's state and payment method summary as the Mac last learned
  them, outside the event log, FR-016, FR-023, kept per hosted account id
  and shown only to that signed-in account; saving a failed payment keeps
  the notes already kept on it for that account),
  `subscription-accounts-v2-original.json` (the version 2
  `subscription-accounts.json` that source builds between the releases
  wrote and no released build did, moved aside unchanged at the public
  app's start; nothing of it is read, shown or taken in, and nothing is
  written to `subscription-accounts.json` again), `subscription-v1.json` (an
  earlier build's `subscription.json`, set aside unchanged at the public
  app's start and never deleted; it names no account, so nothing of it is
  shown to any account, and the subscription service supplies the state
  again; a failed payment it holds was announced by that build, and is
  not announced again),
  `revoked-leases/` (the record of revocations, see
  [Hosted workspace access](#hosted-workspace-access)) and `app.lock`. A
  provider's own sign-in lives in its per-credential settings folder under
  `accounts/<credential-id>` (or, if a descriptor ever declares
  `single_login: true`, where the tool keeps it). Interactive sign-ins are
  serialized per provider within a shared timeout budget, and concurrent usage
  reads and verifications are adaptively throttled in `LeverageHelper` (base 4,
  scaling smoothly for large team bursts so queued reads finish within the
  90-second pickup window). For Gemini (`agy`), `accounts/<credential-id>` also
  acts as `HOME` so Antigravity transcripts and state accumulate there until the
  credential is removed (deleting `.leverage-workspace` inside it would leave
  the folder skipped by startup cleanup as a safety measure). The bundled
  helper keeps API tokens in the Keychain as
  described in [ADR 0017](adr/0017-api-tokens-the-keychain-and-the-local-channel.md).
  A support folder other than the standard one gets a Keychain account
  for the session (`owner-session-<suffix>`) of its own and, in a build
  from source, a compose project (`leverage-app-<suffix>`, unless
  `LEVERAGE_COMPOSE_PROJECT` names one), the suffix drawn from the
  folder's path, so that it never signs the owner out or replaces the
  owner's containers.
  Optional local [theme folders](themes/PRD.md) live under `Themes/`.
  The signed app carries the bundled ones in `Contents/Resources/Themes/`.
  The selection lives in macOS preferences as described under Persistence.
  `ThemeLinks` resolves optional versioned links to built-in SwiftUI
  views under `Capabilities/`. Views read the opted-in layout from the
  environment and reuse the window’s existing models and commands.
  Theme folders supply data only. Invalid links fail independently.
- **Reply files.** `mac/Tests/StandIns/replies/` holds 61 test replies.
  Run and status fixtures follow
  [ADR 0009](adr/0009-detectors-from-recorded-and-made-replies.md).
  Usage fixtures contain made-up data and are checked by
  `scripts/check_reply_fixtures.py`. The product keeps the typed reading
  alone. Scrubbed developer captures stay outside the repository.
  [ADR 0018](adr/0018-usage-readers-and-their-tested-versions.md)
- **Eval suites.** [Specific details](../evals/specific-details/README.md)
  and [outward action approvals](../evals/approves-actions/README.md)
  hold made-up cases, numeric bars, run records and per-model results.
  Results record model verdicts or decisions, short reasons, tokens,
  elapsed time and provenance hashes. The scorer keeps no raw tool output.
  [ADR 0013](adr/0013-eval-suites-for-rules-a-model-judges.md)

### Hosted workspace access

The Mac stores its offline lease budget with the local bearer in one
Keychain item. It pairs `mach_continuous_time`, which includes Mac sleep,
with `kern.bootsessionuuid` to compare elapsed readings from the same
boot. It observes the budget while the app is open and persists a checkpoint
after a minute of spending, at expiry, on a boot change, and on clean quit.

The device API stores a separate budget in the session row and pairs a
clock that counts sleep with the boot it was read in
(`LeaseClockSource`): Linux `CLOCK_BOOTTIME` and the kernel's boot ID on
Linux, the Mac's `CLOCK_MONOTONIC_RAW` and
`kern.bootsessionuuid` in the native workspace. The sweep checks all hosted
sessions every 15 seconds. A sweep or request checkpoints after a minute
of spending and forces a checkpoint when it detects a boot change or
expiry. Both sides initialize legacy budgets when they first read the
earlier lease. The [offline access requirement](PRD.md#hosted-workspace-access)
defines how those budgets are spent and renewed.

Three invariants keep a sign-out and an account's workspace to
themselves, each enforced in one place. A fourth keeps the subscription
file to its accounts, and follows them:

- **The lease names its hosted session.** The lease keeps the SHA-256 of
  the hosted session it was validated with (`hostedSession`), so a
  hosted session of another account is told from the Mac's own data,
  with no network. `HostedAccountAccess.usableLease` is the one check
  before an offline reopen and before a renewal. A lease an earlier build
  stored names none, and nothing that build stored links the two: the
  hosted session is a random string, and the lease names only its
  account. Such a lease is kept and never used offline; the first online
  validation says whose the session is and binds the lease it grants, so
  an upgrade needs the internet once (FR-053's residual case). Online, a hosted
  session of another account answers `wrongOwner`, with no offline
  fallback, and is cleared and revoked.
- **One record of revocations.** `revoked-leases/` (`RevocationRecord`)
  holds one empty file per local lease whose revocation has begun, named
  by the SHA-256 of its token, `pending` when no lease could be named,
  and `session-<SHA-256>` (or `session-unknown`) for a hosted session
  signed out here, so it holds no secret. A hosted account the account
  service confirmed as deleted has `account-<SHA-256 of its id>`, which
  names every lease of that account, whichever sign-in granted it, and
  no other account's; it is never removed. Only these names are the
  record; any other file there is ignored. A revocation is recorded
  exactly when one of its files is written, and whatever begins one
  writes the record first, from what the process holds in memory, before
  it asks the Keychain anything: an expiry as soon as it is observed, a
  sign-out before the hosted session is read. Sign out writes
  `session-unknown` before it reads the Keychain, since the hosted
  session stored may be another than the one the workspace was opened
  with, and removes it once the stored one is named or there is none.
  Each Sign out asks the account service to revoke the hosted session it
  read itself, and only that answer settles it: a hosted session an
  earlier Sign out of the same process read is revoked again when it can
  be, and its answer, however late, settles nothing of the next. A process that ends while
  the Keychain is still answering leaves the revocation recorded.
  `HostedAccountAccess.revocation(for:)` answers absent, present or
  unreadable: every restore, offline or online, asks it first and opens
  and renews nothing while it is not absent. A record that cannot be read
  blocks and revokes nothing; the listing is read again by the next
  restore, so the offline time left is there once it can be read. A
  cleanup revokes the stored lease only when a file that was read, or the
  Keychain's mark, names it, and removes only the files of what the
  device API acknowledged; `pending` only when its own listing read it
  and no revocation began meanwhile. A new grant empties the record except the files of
  revocations still waiting and of deleted accounts, and a grant
  answered for a deleted account is refused and its device session
  revoked. The Keychain's mark on the lease is still
  written for earlier builds but is not a record. Sign out settles two
  halves apart: the lease (recorded, or acknowledged by the device API)
  and the hosted session (forgotten by the Keychain, or revoked by the
  account service). The hosted session's file keeps this build from
  using a hosted session the Keychain kept, but does not settle that
  half, since a build before the record reads the Keychain alone: while
  it is unsettled the Sign in screen says the sign-out was not saved, at
  later launches too, and each launch forgets and revokes it again.
  While either half is unsettled the process reopens nothing until a new
  sign-in.
- **One gate for the session's sends.** `AppModel` opens a `SessionGate`
  for each signed-in session and binds the session's clients to it: the
  owner's (`OwnerAPI.sending(while:)`), the subscription service's and
  the hosting service's (`sending(while:)` on each). Each starts its URL
  task through `GatedSend`, inside the gate's lock, so no request starts
  once the gate is closed, whichever bearer it read before. Every way
  the session ends closes the gate first, before the record, the
  Keychain or the network is asked anything: `AppModel.signOut` and
  `AppModel.endHostedSession` (a 401 of the device API or of the
  subscription service, a locked workspace, a failed check of the hosted
  account) close it themselves, and `HostedAccountAccess` runs the
  app's closing of it at its one entry, `ending()`, which a revocation
  begun for any reason, a sign-out, an expiry seen, a hosted session of
  another account and a deleted account all pass first. A reply ends or
  clears only the state it was asked in: `HostedAccountAccess` checks
  its generation after a validation or an exchange, the opening
  (`OpenHostedSession.Opening`) after an account deletion's refusal, and the count
  of sign-outs after a revocation of a hosted session, and `AppModel`
  checks the session's generation in every handler. Account deletion's
  request starts under the gate. A deletion's refusal (its 401) is of
  the hosted session it was sent with, so it ends only its own opening.
  A deletion's confirmation is of the account: `revokeDeleted` takes
  the account id the opening captured and, record first, revokes every
  lease, hosted session and device session of that account that is
  open, in use or stored, also ones of a sign-in made while the
  deletion was on its way. It asks each lease on its own whose it is
  and never begins a general revocation, so a lease of another account
  stored meanwhile is neither marked nor signed out. `AppModel` ends a
  session opened since for the same account, and says the account is
  deleted on the Sign in form when none has opened. The device
  sign-out, the hosted session's validation, exchange and revocation,
  and the helper's calls with the hosted session it was given at start
  are not bound to the gate; the helper is stopped when the session has
  ended.
- **The open workspace's hosted session is the only one sent for it.**
  `HostedAccountAccess.openSession` (`OpenHostedSession`) hands out the
  stored hosted session only while the workspace is open and only when
  its SHA-256 is the one the open lease names; otherwise it throws, and
  nothing is sent. The subscription service's client, the hosting
  service's client, the helper's hand-off at its start and account
  deletion take the hosted session from it and never from the Keychain
  store, so a hosted session stored since the workspace opened, of
  whichever account, is not combined with what the open screens hold.
  `HostedAccountAccess` alone reads the store itself, to restore, where
  the account service says whose the session is before anything is
  renewed or opened, and to sign out, where it revokes and forgets what
  is stored.
- **The subscription file never shows or promotes data of unknown
  provenance.** `SubscriptionStore` keeps version 3 per hosted account
  and moves the files of earlier builds aside at once, unchanged. The
  version 2 file, which no released build wrote, is never read. The
  released builds' `subscription.json` names no account, so nothing of
  it is shown. One function says
  whether two failed payments are the same,
  `SubscriptionPaymentDue.isSamePayment`. The service names the invoice
  (`invoice_id`), and when both payments carry one the ids alone
  answer. A payment kept before the service named it carries none: then
  it is the plan, the amount and the currency (US dollars where an
  earlier build kept none), with dates that are equal or that the
  service's move of one invoice's first failure explains. An entry of
  the `earlier` list matched that way to a payment the service names
  is bound to that invoice from then on, so no other invoice matches
  it or its notes. Notes follow
  that payment alone, and a failed payment is announced once: `keep`
  answers what the history holds of it (`PaymentNews`), from the
  account's entry in version 3 and the released builds' set-aside
  files. While one of those files cannot be listed, read or decoded, the
  answer is unknown, never new: the question is kept in the file, and
  the first save that can read them answers it, a note's included;
  `SubscriptionModel` announces only an answer of new, in the flow of
  the save that gave it. It reads the snapshot and its question in one
  read of the store (`held`), and shows the service's answers in the
  order they were asked for: a read answered after a later request's
  answer was shown is dropped, and a plan change or a cancel, which
  takes its place when it is sent, is followed by a new read when it
  overlapped any other request, one still unanswered when it was sent
  or one sent before its answer came. No write drops a note
  (`SubscriptionKept.keeping(_:over:earlier:)`, which the store calls
  for every save): notes stay with their failed payment in the
  snapshot, or move with it to the account's `earlier` list and come
  back when that payment is kept again, and a payment that list holds
  is not announced again; a payment whose announcement was undecided
  takes its question to the list and brings it back. No write replaces
  what it could not read: the store reads the file as a tree of JSON
  values, and one function (`Contents.take`) decodes each part of the
  account being saved whole (its snapshot, its `earlier` list, each
  payment of it, its `undecided` payment) or keeps it as the value it
  was written as. A snapshot whose status disagrees with what it holds
  (a failed payment's details or notes under another status) counts as
  not decodable. A part that is there and cannot be decoded is never
  taken for a missing one: the whole file is first copied aside
  unchanged, the part moves as written to the account's list under
  `unreadable`, which every later write carries, and its readable notes
  go to the next failed payment kept for the account. A key of the file
  the build does not know is written back.

Earlier-password proofs run under the workspace lock. Retry timestamps
use the PostgreSQL clock. The persisted account rows track individual
waits and membership in the workspace retry pool. A row without a hosted
account ID tracks the wait shared by overflow accounts.

### The subscription service's client

`HostedSubscriptionClient` in LeverageKit is the app's client of the
subscription service at the account host ([ADR 0023](adr/0023-the-subscription-service.md)).
It takes the native session's bearer for each call from
`HostedAccountAccess.openSession`, which hands it out only for the open
workspace's lease, and follows no redirect. It reads the
subscription and its receipts, opens and expires Checkout, changes the plan,
cancels the subscription and opens Stripe's customer portal; the app opens
the pages it answers with, receipts' included, in the default browser and
logs none of their URLs. Receipts are kept in memory only. `Live` passes it only in the public build, where
the hosted session exists; every other build passes
`NoSubscriptionService`, which has no subscription and opens nothing. The
local API never holds the bearer and never calls the service.

## Interfaces

`api/contract/` is the definition of every interface between two parts of
Leverage; [its README](../api/contract/README.md) says how each file is
written and read. This section is the pointer AR-002 asks for, and states
the stability rules.

| Interface | Defined in |
| --- | --- |
| Optional Mac interactions (FR-225) | `POST https://macinteractionkit.ageoflever.com/v1/batch` with the Leverage project's publishable app key as bearer. With "Also share screenshots" on, each picture goes to `PUT https://macinteractionkit.ageoflever.com/v1/frames/<sha256>` with the same key. The [MacInteractionKit wire contract](https://github.com/yuric/MacInteractionKit/blob/e2a31aed28bb7ec0515f8345173d2555ec358009/Service/README.md#wire-contract) defines schema 1 layout and frame events, batching and deduplication. Older builds use the [legacy account endpoint](../accounts/README.md#mac-interaction-analytics). |
| The agent, owner and helper HTTP interfaces | `api/contract/openapi.json` (OpenAPI 3.1, tags `agent`, `owner`, `helper`) |
| Which operations are served | `Leverage::Http::RouteTable` (`api/lib/leverage/http/route_table.rb`); `config/routes.rb` draws each from the registry's method and path |
| Events: types and payloads | `api/contract/registry.json` and `api/contract/payloads/<type>.v<n>.json` |
| The fixed lists every part uses | `api/contract/registry.json`; on the Mac side, `mac/Sources/LeverageKit/Generated/Contract.swift`, generated from it |
| States, commands, steps, hooks, jobs, roles, timers, Needs you | `api/contract/*.json`, one file each |
| The transition function and rule gating, in process | `Leverage::Gating` (`api/lib/leverage/gating.rb`) and the conformance suite `api/test/support/gating_conformance.rb` |
| Credential readers | `api/contract/readers.json` |
| Models and efforts | `api/contract/models.json` and its generated Swift copy in `mac/Sources/LeverageKit/Generated/ModelCatalog.swift` |
| Provider and harness descriptors | `api/contract/providers/<provider>.json` and `api/contract/harnesses/<harness>.json` ([ADR 0022](adr/0022-providers-and-harnesses.md)), read on the server only by `Leverage::Providers` (`api/lib/leverage/providers.rb`), generated into `mac/Sources/LeverageKit/Generated/Contract.swift` and `mac/Tests/StandIns/providers.json`; [the guide to adding a provider](../api/contract/providers/README.md) |
| Expected behavior, end to end | `api/contract/traces/` (25 golden traces, all run whole) |
| Agent MCP tools | `api/contract/openapi.json`, `api/contract/roles.json` and the session behavior in [ADR 0014](adr/0014-the-mcp-server-is-a-swift-program-over-standard-input-and-output.md) |
| The provider's tool | Its command line, driven by the runner (see [Providers' tools](#providers-tools)) |

`GET /v1/join` is an authenticated seat read that leaves poll-based
presence unchanged. It returns the instructions for the seat's role and
connection, including the polling loop. The short landing prompt is
issued once by the owner command `issue_landing_prompt`. The contract
README records the routes and how they connect.

On standard input, the helper accepts one UTF-8 JSON object per line.
The first line is `helper_token` (version 1), which carries the helper's
own token and nothing else; the helper reads it at start, does not start
without it, and ignores one that comes later. Both `token` (version 2), `forget` (version 1), and `sign_in_code` (version 1) of
`LocalHelperMessage` carry `credential_id`, while `cancel_request` (version 1)
carries `request_id`. The `token` message also carries the selected provider
and the pasted value, and `sign_in_code` carries the one-shot OAuth code handed
locally to an interactive sign-in tool's standard input without forgetting the
credential on `cancel_request`. The message decoder refuses malformed lines and
uses a payload-free diagnostic.

- **Commands.** Every call that changes something is a `POST` that carries
  an `Idempotency-Key` header and answers one outcome body: 200 completed,
  202 pending, 409 refused with a code from the registry's `refusals`. A
  repeat of the key writes no events. A stored job claim exposes material
  only while the seat still holds the job in its current role and project.
  Delete content clears stored claim copies of the deleted material.
- **Events** are versioned. A released payload version is never edited: a
  change adds a new version, the server writes the newest, every reader
  handles every listed version, and old events are never rewritten.
- **Lists.** A value of a list the PRD tables changes the PRD first.
  `scripts/check_registry.py` and `scripts/check_contract_tables.py` fail
  in CI when the PRD and the contract differ, and
  `scripts/generate_swift_contract.py --check` when the Swift copy is
  stale.
- **Provisional parts** are marked: owner reads with `x-provisional: true`
  in `openapi.json`, and readers with `provisional: true` in
  `readers.json`. They may change without a new version until they are
  marked final.

## Providers' tools

[ADR 0045](adr/0045-what-a-build-may-run.md) governs project checks.
The owner writes `projects.build_commands` through
`POST /v1/owner/projects/{id}/build-commands`. The API and generated Swift
rules share `api/contract/build_commands.json`. The runner grants commands
only on a matching harness version. It records each summary through
`record_transcript` as a bounded note prefixed with `Ready to commit` and
a newline, followed by JSON. The run's `commit_summary` projects the
latest matching note under the existing transcript access and deletion
rules. No separate copy of the summary or file hashes is persisted.

The runner and the helper drive four login providers' tools, and opencode
for an API token, from the harness descriptors in
`api/contract/harnesses/`, read through `ProviderCatalog` in LeverageKit,
which builds each login's and each token provider's entry from them, and
one translation per harness in `LeverageRunner`. The app and the
helper ask `ProviderTables` which harness runs a provider and what it can
do. The API validates model and effort against the same
[model catalog](#interfaces) that supplies the Mac app's choices. Each
tool fact below carries how far it is proven: `probe` ran on the
owner's Mac on 2026-11-19 under the allow-listed environment; `help` is in
the tool's own `--help`, never run; `documented` is in the vendor's
documentation, never run; `unverified` is none of these. Nothing below
`probe` is called proven.

| Provider (tool) | Account | Status and sign-in | Installer | Reviewer run | Builder run differs by |
| --- | --- | --- | --- | --- | --- |
| Claude (Claude Code, `claude`) | `CLAUDE_CONFIG_DIR` (`probe`); needs `USER` (`probe`) | `claude auth status`, field `loggedIn` (`probe`); `claude auth login` (`help`) | `https://claude.ai/install.sh` with `/bin/bash` (`documented`) | `claude -p <prompt> --output-format json --no-session-persistence --permission-mode dontAsk` (`probe`), with `--strict-mcp-config --setting-sources user` (`help`) | `--permission-mode acceptEdits`, `--model`, `--effort` (`help`) |
| Codex (Codex, `codex`) | `CODEX_HOME` (`probe`) | `codex login status`, signed out when it says "Not logged in" (`probe`); `codex login` (`help`) | `https://chatgpt.com/codex/install.sh` with `/bin/sh` (`documented`) | `codex exec <prompt> --json --sandbox read-only --skip-git-repo-check --ephemeral -C <dir> -o <file>` (`probe`) | `--sandbox workspace-write`, `-m` (`help`); no effort is passed, and Connect asks for none |
| Gemini (Antigravity, `agy`) | `HOME` (`probe`, path resolution only; signed-in round-trip unverified) with account-scoped `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` (`probe`, omitted on `--version` and dev-login runs so host Keychain keeps working), storing file-backed tokens under `<accountFolder>/.gemini/antigravity-cli`; `PATH` keeps the host `HOME` search folders and `account_home_passthrough` passes host config/cache paths (`GIT_CONFIG_GLOBAL`, `DOCKER_CONFIG`, `GH_CONFIG_DIR`, `NPM_CONFIG_USERCONFIG`, `CARGO_HOME`, `RUSTUP_HOME`, `GOPATH`, `XDG_CACHE_HOME`) | A test prompt checks readiness across versions. When `agy login --help` advertises `--no-browser`, the helper runs `agy login --no-browser` and opens the verified Google HTTPS link from stdout. The masked field sends the code locally to the helper, which writes it to that child’s stdin. Older versions use `agy acp` JSON-RPC loopback (`probe`, `initialize` / `authenticate` with `oauth-personal` and `oauth-business` fallback). Both report `waiting_for_sign_in`, so the field is optional. | `https://antigravity.google/cli/install.sh` with `/bin/bash` (`documented`) | Not offered: `agy -p <prompt> --output-format json --print-timeout <n>s --mode plan` answered with a plan, not the word asked for (`probe`), so the runner refuses a Gemini reviewer and Connect does not list a Gemini login for one | Builder: the same without `--mode plan`, with `--mode accept-edits`, `--model`, `--effort` (`help`) |
| Grok (Grok Build, `grok`) | `GROK_HOME` (`documented`; offline signed-out probe only, signed-in round-trip unverified), plus per-account `GROK_LEADER_SOCKET` under `TMPDIR` (`probe`, keeping Unix socket paths within macOS's 104-byte `sun_path` limit) while keeping host `HOME` | `grok models`, signed out when it says "You are not authenticated." (`probe`); `grok login --oauth` (`help`) | The helper's own install, not xAI's script: the version from `https://x.ai/cli/stable`, then `https://x.ai/cli/grok-<version>-macos-aarch64`, x.ai only (a redirect to another host is refused; one within x.ai is followed), at most 512 MB, run only after `codesign --verify --strict --all-architectures --check-notarization` finds team 5Y6N3AJ54S and notarization, renamed into `~/.grok/bin/grok`, its `--version` matched to the version, and removed when it does not match; every run of `grok` has `GROK_DISABLE_AUTOUPDATER=1` (`documented`); by hand, `https://x.ai/cli/install.sh` with `bash` | `grok -p <prompt> --cwd <dir> --output-format json --permission-mode plan` (`help`); the answer's `text`, its `usage` read as the run's tokens, its `sessionId` as the thread (`documented`) | `--permission-mode acceptEdits`, `-m` (`help`); no effort is passed, and Connect asks for none |

An API token runs on opencode, the one harness that accepts its provider's
wire family, `openai_chat`
([ADR 0024](adr/0024-tokens-through-opencode.md)). Every fact about it is
read in opencode's source at release 2.4.3 and none has run (`unverified`);
the automated runs use a stand-in opencode.

| Harness (tool) | Credential and state | Command line | Reading |
| --- | --- | --- | --- |
| opencode (`opencode`, 2.x only; the runner refuses 1.x or a version it cannot read, from `LEVERAGE_TOOL_VERSION`) | The token in `LEVERAGE_OPENCODE_API_KEY` of the tool's own environment only; `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_CACHE_HOME` and `XDG_STATE_HOME` under the run's folder; `OPENCODE_DB=:memory:` and the switches that skip project settings, `CLAUDE.md`, the model list fetch and the update check; the provider, model and agents inline in `OPENCODE_CONFIG_CONTENT` | `opencode run --standalone --format json --model leverage/<model> --agent leverage-build` for a build or an approved action, `--agent leverage-readonly` (read, glob, grep and list only) for the rest; the prompt on standard input, then closed; never `--auto` | The text of the last step that stops; usage summed over `step_finish`, priced from the model catalog, never opencode's own cost; an `error` line, or a `retry` line with 429 or 402 at which the runner stops the tool, judged by the provider's `http_outcomes` |

A token run is refused before any tool starts when its model has no
catalog price or does not support tools. The runner sums each request's
spend while the tool runs and stops the tool once the run's spend reaches
`LEVERAGE_RUN_SPEND_CEILING`, the `start_seat` request's
`run_spend_ceiling`; a builder then reports the spend with
`run_ceiling_reached` and waits on hold, and a check or a draft reports it
with `report_cost` on its task, with `run_ceiling_reached`, and sends no
result. With no ceiling, no run is stopped for its spend. A token run that
fails part way reports the requests it finished: a builder in
`report_cost`, a question or an approval in its result, and a check or a
draft that sends no result in `report_cost` on its task. A token has no
status command: after a failure no
reply settles, the runner asks the provider's validity request.

An orchestrator's rule check and a planner's draft run each tool in its
check mode, the answering check the helper's test prompt uses, in a new
empty folder ([ADR 0012](adr/0012-how-task-text-reaches-a-checker.md)).
The model and effort are passed only when the seat sets them. Claude's,
Codex's and Antigravity's check runs ran on the owner's Mac on 2026-11-20,
in the eval suite's run and the real checks through the server, at each
tool's default model (`probe`); Grok's has never run.

| Provider | Check run | Evidence |
| --- | --- | --- |
| Claude | `claude -p <prompt> --output-format json --no-session-persistence --permission-mode dontAsk --strict-mcp-config --setting-sources user --tools ""` | `probe` |
| Codex | `codex exec <prompt> --json --sandbox read-only --skip-git-repo-check --ephemeral -C <empty folder> -o <file>` | `probe` |
| Gemini | `agy -p <prompt> --output-format json --print-timeout <n>s`, never `--mode plan` | `probe` |
| Grok | `grok -p <prompt> --cwd <empty folder> --output-format json` | `help` |

The managing agent ran Claude Code 2.1.325 as a builder over MCP with
`--mcp-config <file> --strict-mcp-config --allowedTools mcp__leverage`
(`probe`). The client asked for protocol revision 2025-11-25, and the
task reached Done with a stand-in reviewer.

A job's run also passes the seat's model and effort when the seat sets
them (`--model` and `--effort` for Claude and Antigravity, `-m` for Codex
and Grok), at the `help` level: every check that has run so far ran with
no model set, so these flags have never run in check mode.

No tool run of any kind is started with a prompt over 512 KiB, because a
tool gets its prompt as one argument and the Mac starts no program whose
arguments pass 1 MiB. opencode reads its prompt on standard input instead,
under the same limit. The runner then starts no tool and logs the reason
with both sizes. For a job it sends no result, so a check ends in `error`
after its two run timeouts, and a draft is dropped after its second. For
a build, a review or an outward action it counts a failed tool run and
gives the work back, and three in a row end the runner with code 4. The
server's length limits on task text, and on the text of a question, its
assumption, an answer and a project's brief, make that rare, not
impossible: they count characters, not bytes, and not the evidence rows,
the answered questions and the review notes a task gathers, so a large
enough task, with many evidence rows or text in multibyte characters,
still makes its checks end in `error` and cannot be built or reviewed by
a runner.

The test prompt of Claude, Codex and Antigravity answered "ready" under the
allow-listed environment (`probe`); Grok was signed out, so no prompt ran.
No installer and no sign-in command has been run by an agent. The runner
closes the tool's standard input (opencode's once the prompt is written),
runs it in the task's folder (a job's
run in its empty folder) under a time limit, and passes no flag that
skips permissions or sandboxing.
An installer is downloaded only over HTTPS from a host its catalog entry
lists.

A tool is looked for in `<support folder>/tools/<provider>/`,
`~/.local/bin`, `/opt/homebrew/bin` and `/usr/local/bin`, then in its own
harness's `tool.extra_search_folders`, which are relative to the home
folder (Grok Build's `~/.grok/bin` and opencode's `~/.opencode/bin`), and last on the helper's
`PATH`. A tool the helper installs as a signed program (Grok Build) is
looked for first in the folder it installs into, so the program whose
signature was checked is the one the add checks, sign-in and runs find,
not another of that name in a shared folder. Its `PATH` is its own folder, those folders without the helper's
`PATH`, and `/usr/bin:/bin`, so no tool sees another harness's extra
folders. With `LEVERAGE_TOOL_DIR` set, that folder is the only one.

How a limit and a sign-out are recognised in each tool's failed run is
[ADR 0009](adr/0009-detectors-from-recorded-and-made-replies.md). Every
limit reply the detectors are written to is made, not observed; which
replies are recorded and which are made, per provider, is in
[IMPLEMENTATION.md](IMPLEMENTATION.md#what-the-handoff-milestone-proves-and-how-far). Sign in
again uses each tool's own sign-in, as Add credential does. Add credential
sets a login's model to the one its tool names as its default where it
names one (Claude `claude-opus-5-5` and Grok `grok-4.6`, each seen in a
run with the agent's whole environment, not the allow-list), and leaves it
empty for Codex and Antigravity, which name none; empty means the tool's
own default.

### Usage readers

The catalog distinguishes tool help, vendor documentation, generated
protocol schema, a recorded developer probe and facts stated in the PRD.
All nine contract entries remain provisional.

| Provider | Source and evidence | Shipped reader |
| --- | --- | --- |
| Claude login | `claude -p --verbose --input-format stream-json --output-format stream-json` (`control_request` `get_usage`) recorded against CLI 2.1.325 and 2.1.340, plus `.claude.json` fallback. | `2.1.325`, `2.1.340`. Session, weekly, per-model limits, extra usage when enabled, and reset credits (`cedar_ember` or cache). |
| Codex login | `codex app-server` over JSON lines. Generated protocol schema and recorded sessions for CLI 0.169.0 and 0.174.0. | `0.169.0`, `0.174.0`. Five-hour, weekly, and per-model limits, optional usage summary, and eligible reset credits. |
| Gemini login | `agy usage --json` recorded against Antigravity CLI 1.5.27 (`verified: false` in the contract pending full UI reconciliation). | `1.5.27`, `1.5.28`. Weekly, 5-hour, and third-party model group limits. |
| Grok login | `grok agent stdio` JSON-RPC 2.0 (`initialize`, `_x.ai/billing`, and `_x.ai/auth/info` for facts) recorded against CLI 1.0.106. | `1.0.106`. Billing period window and reset, credit usage percent when reported, on-demand spend, and prepaid balance. |
| OpenRouter token | Catalog GET, documentation and made replies. | Spending-use percentage, amount left and period usage when supplied. |
| Claude API token | Catalog GET, documentation and made replies. | Requests remaining when the named header is present. |
| OpenAI API token | Catalog GET, documentation and made replies. | Requests remaining when the named header is present. |
| Gemini API token | Catalog GET, documentation and made replies. | Reading state. |
| Grok API token | Catalog GET, documentation and made replies. | Reading state. |

The workspace sweep queues up to 50 due reads for active credentials
whose readings were stored more than nine minutes ago or are missing.
It requires a helper report in the last 90 seconds. A passed Add queues
the first read. Refresh queues an active
credential even if it has a recent reading. Refresh and the sweep end
abandoned pickups after 90 seconds, so a lost pickup can be retried.
The helper budgets 15 seconds for a read. Each login usage session or
command runs in an empty temporary working directory and stops and reaps
the child after collecting the required replies. Existing version and
sign-in preflights keep their usual working directory. `ToolVersionGate`
in LeverageKit accepts installed tool versions of the same component count
and major version at or above a recorded version (`v[0] == t[0]` and
`v >= t`), while rejecting major bumps, older versions, and non-numeric
strings.
[ADR 0018](adr/0018-usage-readers-and-their-tested-versions.md)

## Trust boundaries

The Core loop is the first code that crosses the line between the Mac and
the server. Security review starts here; see [SECURITY.md](../SECURITY.md).

- **Network.** The API listens on `127.0.0.1` only: `compose.yaml`
  publishes it there in a build from source, and the native runtime binds
  it there in the public app (`runtime.rb`). Every Mac-side program calls
  it over plain HTTP. Nothing else on the
  network can reach it. In production the API answers only a request
  addressed to `127.0.0.1`, `localhost` or `[::1]` (`config.hosts`), so a
  web page in the owner's browser that rebinds its own name to the
  loopback address is refused `403`. No name that the network's resolver
  answers is on the list, the compose service name `api` of a build from
  source included; the speed run's driver reaches the API by that name and sends a loopback
  `Host`. Before the server leaves the Mac the transport
  must become HTTPS ([ADR 0006](adr/0006-owner-sign-in-and-tokens.md));
  `Configuration` already accepts an `https` address.
- **Callers and their tokens.** Three callers reach the server, each with
  its own bearer token (`lvo_` owner session, `lvh_` helper, `lvs_` seat):
  32 random bytes, shown once, stored only as a SHA-256 digest.
  `x-leverage-caller` on each operation and `roles.json` say which caller
  may run it, and a token of another kind answers `401`.
  - The owner's session is made by sign-in or setup, kept in the owner's
    login Keychain, and ended by sign-out. It has no expiry. Wrong
    passwords are counted in the server process
    (`Leverage::Http::SignInThrottle`): after ten inside a minute no
    password is compared, at sign-in or at setup, until a minute has
    passed since the oldest, and sign-in answers `401` with a message
    that says to wait. A program on the Mac can keep sign-in refused that
    way; a session that is already open is not affected. A restart of
    the server clears the count.
  - The helper's token is made by the app's `issue_helper_token` each time
    the app starts the helper, reaches the helper only as the first line
    of its standard input and lives only in the helper's memory, and ends
    when the next one is issued.
  - A seat's token is made by the helper's seat-token pickup for a seat
    the app runs, reaches its runner only as the first line of the
    runner's standard input and lives only in the runner's memory, never
    in its environment; it ends at
    the next pickup, when the run is reported stopped, and when the seat is
    removed. A seat that connects on its own receives its token only in
    the landing prompt issued by Connect. Remove ends the token, and the
    Prompt agent stops on `401`. Over HTTP the prompt and the join
    instructions tell that agent to keep the token in one file, in a
    folder only its account can read, and to send the header from the
    file: a program's arguments can be read by every account on the Mac,
    so the token is never to be on a command line. Whether the agent
    does so is the agent's to keep. An MCP client starts `LeverageMCP` using
    the seat token from the client's settings as `LEVERAGE_SEAT_TOKEN` in
    the child environment. The MCP server uses the token for API
    authentication and never logs it. The settings
    that start the child may hold the token. The app and runner do not
    store it there. [ADR 0014](adr/0014-the-mcp-server-is-a-swift-program-over-standard-input-and-output.md)
  - None of the three is written to disk by a call. Every API client on
    the Mac (the app's, the helper's, the runner's and the MCP server's)
    sends its calls through one session, `HTTPTransport.uncachedSession`,
    which has no URL cache, no cookies and no stored credentials. A
    session with a cache would keep each answer, and its request with the
    bearer token, in plain files under `~/Library/Caches`, as versions
    before this one did; each program removes those files of its own when
    it starts (`LeftoverURLCache`).
- **The setup call.** `POST /v1/owner/setup` needs no token and creates the
  one owner. It answers `404` once an owner exists; until then any program
  on the Mac that can reach the loopback address could call it.
- **Untrusted input.** Everything a seat sends (contract text, notes,
  evidence), every helper report and everything a provider's tool prints
  is untrusted. Of a tool's output the runner reads only its marker lines,
  and quoted material in a prompt has its marker words neutralised. A link
  in evidence or a work reference is shown as plain text and never
  fetched. A work reference chooses the folder a build's tool may change,
  and a seat may write it, so the runner uses no reference that names the
  Mac's root, the home folder or a folder above it, Leverage's support
  folder or its contents except a task folder under the work root and the
  assigned review snapshot, or `~/Library` outside `CloudStorage` and `Mobile Documents`. It
  compares folders by what they are on disk, so a link to one of them is
  refused too. The folder's path is never part of a prompt. An event
  payload holds only ids, numbers, digests and values
  from closed lists, never free text; the one exception is `model`, a
  model name of at most 128 characters from a fixed character set with no
  `@`. An installer's address must be HTTPS on a host its catalog entry
  lists, also after a redirect. A waiting poll holds a thread of the
  server's pool, so a seat and the helper each have one waiting poll at
  a time (`Leverage::LongPoll`'s key): a newer `GET /v1/next` or
  `GET /v1/helper/next` ends the older, which answers nothing within
  250 ms. A look that does not wait (`wait=0`) ends none. A request
  body over 4 MiB is answered `400` from its stated length, before it is
  read, for any method and path (`BodySizeLimit`); the contract's length
  limits bound the text fields inside that. A body with a NUL character
  in any key or text is `422 invalid` (`RequestSchema`): JSON can carry
  one, and PostgreSQL text and bcrypt cannot take it. The key in the path
  of the two command outcome reads is looked up only when it has the form
  of an idempotency key.
  For a Hosted apps review, claim and briefing refresh name the helper’s
  read-only snapshot and carry its recorded digest. Before running the tool,
  the reviewer verifies the exact task directory, read-only files, contained
  links and canonical archive digest (FR-173).
- **Task text reaches a checker only as material**
  ([ADR 0012](adr/0012-how-task-text-reaches-a-checker.md)). In a rule
  check, draft, question or approval prompt every piece of task text, the contract
  included, is inside a block marked with a nonce made for that run, with
  every marker in the text broken (no run of `<` longer than two, and no
  `LEVERAGE` followed by a hyphen or a dash that looks like one), and the
  verdict is read only from lines that carry the nonce; anything
  else the tool prints is dropped unlogged. A rule's instruction is the owner's
  text and stands outside the blocks, as the checker's instruction. A
  checker's run starts in a new empty folder, which is not a wall. What a
  checker's run can reach if an instruction in task text got past the
  frame differs by provider. ADR 0012, decision 4, records the reach of
  each provider's check mode. The same table applies to the run that
  decides an outward action approval.

  A checker's reason is at most 500 characters, stays in its row, and
  reaches a builder's tool only as quoted material. A refused command's
  log line holds its code and the rule's id, never the reason.
- **A tool's output never leaves the runner.** A detector is given a
  failed run's exit status and outputs in memory only (`ToolRunRecord`,
  whose description shows sizes, never text) and gives back a kind; only
  the kind, the window and a stated reset time reach the helper, in the
  `RunEndReport` line, and the logs say only the kind. On a failed
  `test_prompt` probe only, `LeverageRunner probe` emits one bounded,
  sanitized diagnostic JSON line on standard output so the helper can surface
  post-sign-in provider errors without logging raw tool output. A status command
  prints the account's email, organisation and plan, so `SignInStatus`
  reads its one signed-in field and keeps, logs and returns nothing else;
  it answers signed out only on the tool's own signed-out reply. Grok's
  standard output is the agent's answer and is never read for a limit or a
  sign-out, nor is any run a signal killed. A failed provider request is
  judged from an `HTTPReplyRecord` only: its status, the provider's
  allowed headers and two error fields of at most 64 bytes each, never
  the token or any other byte of the body (FR-067).
- **Provider API tokens.** The secure field sends the pasted value to the
  helper over standard input. The Rails Add request carries the fixed
  mask. The helper checks the value at the locally selected catalog
  endpoint and saves the provider with the value after a pass. Verify and
  usage use that provider binding. Check and usage calls send
  authentication in a header. The sender refuses redirects, limits the
  body to 1 MiB, uses no cookies or cache, and gives the reader only
  named headers.
  The loopback test override is refused by a bundled program, the
  helper or the runner, and accepts only a marked made-up token. The app's helper environment omits the
  override. [ADR 0017](adr/0017-api-tokens-the-keychain-and-the-local-channel.md)
- **A token's way to a run** (FR-069). For a `start_seat` whose
  `credential_kind` is `api_token`, the launcher reads the token from the
  vault before it asks for the seat token; a token that is missing, cannot
  be read or was saved for another provider fails the start as a sign-in
  does. It sets `LEVERAGE_CREDENTIAL_KIND=api_token` and writes the token
  once, as the line after the seat token's, to the runner's standard
  input, which it then closes (`Subprocess.start(_:input:)`); a login's
  runner reads only the seat token's line. The runner reads the API token's
  line only for `api_token`, at most 8 KiB within 5 seconds, and holds it as a `ProviderSecret`, which prints a mask and is
  not Codable. A token run needs no account folder. The tool's environment
  never holds the token: `ToolSettings.keyEnvironment(variable:)` gives it
  to a harness whose descriptor names a key variable, opencode's
  `LEVERAGE_OPENCODE_API_KEY`, in that run's child environment alone (see
  [Providers' tools](#providers-tools)). A token run also has `runs/<run id>/` in the support folder, mode
  0700, which the runner removes when the run ends, a stop signal
  included, and the helper empties `runs/` when it starts, never following
  a link. [ADR 0024](adr/0024-tokens-through-opencode.md)
- **Usage and account facts.** Readers treat replies as bounded, untrusted
  input and keep no raw reply. Claude runs stream-JSON `get_usage`
  control requests under `CLAUDE_CONFIG_DIR`. The Codex session checks the
  account home during initialization and runs `initialize`, `account/read`
  with refresh disabled, `account/rateLimits/read` and `account/usage/read`.
  Gemini runs `agy usage --json`. Grok runs `grok agent stdio` (`initialize`
  and `_x.ai/billing`, plus `_x.ai/auth/info` for facts). Claude, Codex and
  Grok account facts supply plan and email on Add and Verify. The API keeps
  each in the credential row and filters both from request logs. The
  provisional Claude cache reads one entry from a regular `.claude.json`
  under the account folder, keeps its fetch time and reset value in memory,
  and retains no file contents. The API checks reading identity, time, schema
  and field bounds.
- **The helper's reports are checked against what the seat holds.** A
  limit or sign-out report must name a credential that is an added login,
  a seat with a credential, and exactly one task, review or job; it is refused
  when the seat does not hold that work, or when the credential is not the
  one recorded for it. A refused report marks no credential and writes no
  event.
- **Reply files are scrubbed and checked.** A recorded reply keeps the
  tool's wording and loses its session ids, request ids, account folders
  and the like; `scripts/check_reply_fixtures.py` refuses an email, a token
  prefix, a real id or a named field with a real value, and the
  end-to-end secret scan fails if a reply's marker or long line is found
  outside the stand-ins' folder.
- **Secrets.** A provider login, sign-in token, link, code or API token
  stays out of the Leverage API, stored outcomes, events and logs.
  The reference runner's
  allow-listed tool environment excludes every Leverage token. A tool
  acting as an external MCP client needs access to the seat token via
  its settings, to pass it to the MCP process as described above. The helper's
  requests carry only non-secret inputs (`params`). The landing prompt
  contains the seat's token, so the API returns both only in the one-time
  response and keeps only the token's digest. A request body sent in any
  format other than JSON is answered `400` before Rails reads it, for any
  method and path (`JsonBodiesOnly`). A sign-in sent as a form, even to a
  mistyped path, never reaches the request log. The end-to-end runs, which
  start the server with Compose, scan the containers' logs, the helper's
  and runs' logs and a dump of the database for every secret they used and anything shaped like a token
  (`scripts/secret_scan.py`); the rule-check run also looks for any
  nonce-shaped marker in a log and for each test's marker words, written
  into its task text, rule, override reason and checker's reason, in the
  event payloads and the logs.
- **Privilege changes.** The owner's commands, the seats' calls and the
  helper's calls are separate operations with separate schemes. In the
  database, migrations run as the owner role, and the server and the sweep
  log in as `leverage_api`, which cannot change the event log; every table
  but `workspaces` and `backup_runs` is scoped by `workspace_id`. The
  `backup` service connects as the owner role and gives the password to
  `pg_dump` and `pg_restore` in their environment, never in an argument.
  In a build from source every container of the image holds that
  password, and the server folder's `.env` holds the database passwords
  and `SECRET_KEY_BASE`. In the public app the native runtime gives the
  owner role's password only to the backup and its own setup steps, not
  to the API or the sweep, and keeps the secrets in
  `native/database-secrets.json`. Either file is readable only by the
  owner's Mac account.
- **Backups hold personal data.** A dump holds the owner's email and
  password digest, account names and every task's text, and no provider
  secret. The folder is mode 0700 and each dump 0600 on the Mac; it is not
  copied off the Mac.
- **What is not protected.** Agents run as the owner's own Mac account
  (PRD, Risks): a provider's tool can read whatever that account can, and
  Leverage gates only what goes through it. A seat that connects on its
  own is whatever program holds its token. For Codex, Gemini and Grok the
  quote frame is the only wall between task text and a checker's reach
  (the table above).

## Technology choices

Each choice is recorded in the ADR named beside it.

| Part | Choice | Decided in |
| --- | --- | --- |
| Backend | Ruby on Rails, API mode, in `api/` | [ADR 0001](adr/0001-rails-api-postgresql-and-a-mac-client.md) |
| Datastore | PostgreSQL | [ADR 0001](adr/0001-rails-api-postgresql-and-a-mac-client.md) |
| Hosting | A server the owner controls, one installation per owner; for the first run, the owner's Mac | [ADR 0001](adr/0001-rails-api-postgresql-and-a-mac-client.md) |
| Docker containers | In a build from source, the backend ships as a container image and the backend and PostgreSQL run in Docker containers; the public app runs both natively | [ADR 0001](adr/0001-rails-api-postgresql-and-a-mac-client.md), [ADR 0032](adr/0032-evaluate-an-app-managed-linux-runtime.md) |
| Owner's interface | A native Mac app in Swift with SwiftUI, a thin client of the API, in `mac/` | [ADR 0001](adr/0001-rails-api-postgresql-and-a-mac-client.md) |
| Mac helper | Runs the providers' tools on the owner's Mac; written in Swift, in `mac/` | [ADR 0001](adr/0001-rails-api-postgresql-and-a-mac-client.md) |
| Ruby and Rails | Ruby 4.0.10 (image `ruby:4.0.10-slim` in a build from source, built into the native runtime in the public app), Rails 8.1.4.1; gem versions fixed in `api/Gemfile.lock` | [ADR 0002](adr/0002-pinned-versions-test-tools-and-code-units.md) |
| PostgreSQL version | 17.12 (image `postgres:17.12-trixie` in a build from source, bundled in the native runtime in the public app) | [ADR 0002](adr/0002-pinned-versions-test-tools-and-code-units.md) |
| API checks | Minitest, RuboCop (`rubocop-rails-omakase`); no security scanner (question 6 in [IMPLEMENTATION.md](IMPLEMENTATION.md#questions-for-the-owner)) | [ADR 0002](adr/0002-pinned-versions-test-tools-and-code-units.md) |
| Mac interaction capture | MacInteractionKit 1.6.0 in LeverageApp only. The immutable SwiftPM revision is in `mac/Package.swift`. | [ADR 0057](adr/0057-mac-recording-defaults.md), [ADR 0058](adr/0058-mac-interaction-screenshots.md) |
| Swift | Swift tools version 6.2, macOS 14 or later. Public Mac builds link Sparkle 2.9.5 for owner-initiated installation ([ADR 0027](adr/0027-owner-initiated-mac-updates.md)) | [ADR 0002](adr/0002-pinned-versions-test-tools-and-code-units.md) |
| Swift tests | Swift Testing | [ADR 0002](adr/0002-pinned-versions-test-tools-and-code-units.md) |
| Continuous integration | GitHub Actions: `ubuntu-24.04` for the API, the import check and the `e2e` job (the whole loop, with the helper and the runner built for Linux), `macos-26` for Swift and the app bundle | [ADR 0002](adr/0002-pinned-versions-test-tools-and-code-units.md), [ADR 0005](adr/0005-code-units-of-the-core-loop.md) |
| Code units | `api`, `accounts`, `hosting`, and the Swift units `LeverageKit`, `LeverageRunner`, `LeverageMCP`, `LeverageHelper`, `LeverageAppServices`, `LeverageApp`, with their test units, under [Components](#allowed-dependency-directions); build subsets by `LEVERAGE_ONLY` | [ADR 0005](adr/0005-code-units-of-the-core-loop.md), [ADR 0014](adr/0014-the-mcp-server-is-a-swift-program-over-standard-input-and-output.md), [ADR 0020](adr/0020-hosted-leverage-accounts.md) |
| The contract | JSON data files with JSON Schema 2020-12, OpenAPI 3.1, `structure.sql`, the `leverage_app` role, `json_schemer` 2.5.0 | [ADR 0003](adr/0003-contract-format.md) |
| Packaging | One app bundle starts the server and the helper as its child. Direct Apple Silicon distribution uses a signed disk image whose app carries the signed native workspace and needs no Docker. A build from source starts the server through Docker Desktop. | [ADR 0004](adr/0004-one-app-bundle-for-the-first-run.md), [ADR 0019](adr/0019-mac-release-disk-images.md), [ADR 0032](adr/0032-evaluate-an-app-managed-linux-runtime.md) |
| Owner sign-in and tokens | `bcrypt` 3.1.22 for the password; opaque prefixed tokens stored as SHA-256; plain HTTP on loopback | [ADR 0006](adr/0006-owner-sign-in-and-tokens.md) |
| Timers and the database login | A `sweep` service from the API's code (a container of its image in a build from source, a process of the native runtime in the public app), no job runner; long polls by looking again; the server and the sweep log in as `leverage_api` | [ADR 0007](adr/0007-sweep-service-and-database-login-role.md) |
| Handoff between accounts | A run on one account for its whole life; the server asks the helper for a run on the account the work is recorded on; the runner tells the helper by exit code 5 and one line | [ADR 0008](adr/0008-how-a-run-moves-to-another-account.md) |
| Limit and sign-out detection | One detector per harness, in its translation in LeverageRunner ([ADR 0022](adr/0022-providers-and-harnesses.md)), written to recorded and made reply files kept under `mac/Tests/StandIns/replies/` | [ADR 0009](adr/0009-detectors-from-recorded-and-made-replies.md) |
| Backups | A `backup` service from the API's code, run as the sweep is: `pg_dump` once a day to a folder on the Mac, `bin/restore` with the replay test; no new dependency | [ADR 0010](adr/0010-daily-backup-and-restore.md) |
| Notifications | The platform's `UserNotifications`, a module of macOS, not a dependency to pin | No ADR: nothing is chosen beyond the platform the Mac app already targets |
| Rule gating | The engine reads and decides; `Transitions::Gate` and four writers write; a waiting command is stored whole and finished by its own entry as its requester; no new dependency | [ADR 0011](adr/0011-gating-reads-and-the-transition-function-writes.md) |
| Model checks | An orchestrator agent runs each check as a job with the provider's tool in its check mode, task text in nonce-marked quote blocks, in an empty folder | [ADR 0012](adr/0012-how-task-text-reaches-a-checker.md) |
| Eval suites | A folder per suite. CI scores the committed runs without using a provider | [ADR 0013](adr/0013-eval-suites-for-rules-a-model-judges.md) |
| MCP server | Swift executable over standard input and output, using the shared HTTP transport and generated agent tool schemas | [ADR 0014](adr/0014-the-mcp-server-is-a-swift-program-over-standard-input-and-output.md) |
| Provider API tokens | The platform's Security framework and the helper's local channel. The five provider services are catalog endpoints. | [ADR 0017](adr/0017-api-tokens-the-keychain-and-the-local-channel.md) |
| Usage readers | Bounded parsers in the helper. Login usage requires a same-major tool version at or above a recorded version (`ToolVersionGate`). | [ADR 0018](adr/0018-usage-readers-and-their-tested-versions.md) |
| Finishing | A shared settlement path for action decisions and one scan for delayed leases | [ADR 0015](adr/0015-one-method-decides-what-a-finishing-task-does-next.md) |
| Hosted accounts | A Rails service of its own, with its own PostgreSQL database, for web and Mac sign-in; the Mac keeps a native bearer in the Keychain and the API redeems a single-use workspace grant | [ADR 0020](adr/0020-hosted-leverage-accounts.md) |
| Account service hosting | ECS Fargate in us-east-1, RDS PostgreSQL, SES for mail, a web task role for the profile-image bucket, both task roles allowed the hosting admin API's function URL, from CloudFormation templates in `infra/accounts/` | [ADR 0028](adr/0028-host-the-account-service-with-a-web-task-role.md), superseding [ADR 0021](adr/0021-host-the-account-service-on-aws.md), with its role scopes amended by [ADR 0031](adr/0031-the-account-service-roles-call-the-hosting-admin-api.md) and its HTTPS listener by [ADR 0056](adr/0056-accounts-http-api.md) |
| Hosted apps | The hosting service in `hosting/`, Ruby on Lambda with the AWS SDK's service gems pinned in `hosting/Gemfile.lock`; DynamoDB for its records; one Lambda function per app with the Lambda Web Adapter; Aurora Serverless v2 PostgreSQL; CloudFront; a KMS P-256 receipt key; from CloudFormation templates in `infra/hosted-apps/` | [ADR 0030](adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md) |
| Generated app images | The helper's generated Dockerfiles (`mac/Sources/LeverageHelper/HostedApps/AppManifest.swift`), built on the owner's Mac for `linux/arm64`: a static site `FROM scratch`; a web app on `public.ecr.aws/docker/library/node:22.20.0-slim@sha256:b21fe589dfbe5cc39365d0544b9be3f1f33f55f3c86c87a76ff65a02f8f5848e` (Node.js, MIT) with the AWS Lambda Web Adapter 0.9.1 from `public.ecr.aws/awsguru/aws-lambda-adapter:0.9.1@sha256:46d6625e68cbbdd2efab4a20245977664513f13ffef47915b000d431adcea0b4` (Apache-2.0), which Lambda needs to serve an HTTP app and which no standard library replaces; a Node.js standard-library front in the image answers the hosting service's events | [ADR 0030](adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md) |
| Subscriptions | Part of the account service; Stripe Checkout, the customer portal and signed webhooks | [ADR 0023](adr/0023-the-subscription-service.md) |
| API tokens' runs | opencode 2, driven by the runner, for every token provider | [ADR 0024](adr/0024-tokens-through-opencode.md) |
| Marketing beta requests | Removed from the marketing page | [ADR 0025](adr/0025-route-marketing-beta-requests-to-owner-intake.md) (Deprecated) |
| Hosted profile images | Rails Active Storage stores attachments in PostgreSQL and objects in a private S3 bucket. | [ADR 0026](adr/0026-store-profile-images-on-s3-with-active-storage.md) |
| Overturn after action completion | A durable event on the action | [ADR 0016](adr/0016-an-overturned-approval-that-changes-nothing-is-an-event.md) |

## Architecture decision records

Significant, hard-to-reverse decisions are recorded as short ADRs in
`docs/adr/`, one file each, numbered upward from `0001`
(`0001-short-title.md`). The folder holds nothing else. Rule AR-003 says when
an ADR is required, and "How the rules are applied" says when one records an
agreed deviation from a rule. Each ADR follows this outline and stays short:

```markdown
# 0001. Short title

Status: Accepted

## Context

## Decision

## Alternatives considered

## Consequences
```

The status is one of `Proposed`, `Accepted`, `Rejected`, `Deprecated`, or
`Superseded by 0002` (the number of the ADR that replaces it). Only an
accepted ADR is binding, and the maintainer accepts one by merging the pull
request that gives it that status. `Deprecated` marks a decision that no
longer applies and has no successor. Once an ADR is accepted its decision is
not rewritten: only its status line changes, apart from repairs such as a
broken link, and a later ADR supersedes it. If two open pull requests take
the same number, the second to merge takes the next one.

Recorded so far (`scripts/check_rules.py` fails when an ADR file is
missing from this list):

- [0001. Rails API with PostgreSQL, a Mac client and a Mac helper](adr/0001-rails-api-postgresql-and-a-mac-client.md)
- [0002. Pinned versions, test tools and code units of the skeleton](adr/0002-pinned-versions-test-tools-and-code-units.md) (Superseded by 0027)
- [0003. The contract's format](adr/0003-contract-format.md)
- [0004. One app bundle for the first run](adr/0004-one-app-bundle-for-the-first-run.md)
- [0005. Code units of the core loop](adr/0005-code-units-of-the-core-loop.md)
- [0006. Owner sign-in and tokens](adr/0006-owner-sign-in-and-tokens.md)
- [0007. The sweep service and the database login role](adr/0007-sweep-service-and-database-login-role.md)
- [0008. How a run moves to another account](adr/0008-how-a-run-moves-to-another-account.md)
- [0009. Detectors from recorded and made replies](adr/0009-detectors-from-recorded-and-made-replies.md)
- [0010. Daily backup and restore](adr/0010-daily-backup-and-restore.md)
- [0011. Gating reads and the transition function writes](adr/0011-gating-reads-and-the-transition-function-writes.md)
- [0012. How task text reaches a checker](adr/0012-how-task-text-reaches-a-checker.md)
- [0013. Eval suites for rules a model judges](adr/0013-eval-suites-for-rules-a-model-judges.md)
- [0014. The MCP server is a Swift program over standard input and output](adr/0014-the-mcp-server-is-a-swift-program-over-standard-input-and-output.md)
- [0015. One method decides what a Finishing task does next](adr/0015-one-method-decides-what-a-finishing-task-does-next.md)
- [0016. An overturned approval that changes nothing is an event](adr/0016-an-overturned-approval-that-changes-nothing-is-an-event.md)
- [0017. API tokens, the Keychain and the local channel](adr/0017-api-tokens-the-keychain-and-the-local-channel.md)
- [0018. Usage readers and their tested versions](adr/0018-usage-readers-and-their-tested-versions.md)
- [0019. Direct Mac releases on notarized disk images](adr/0019-mac-release-disk-images.md)
- [0020. One hosted Leverage account for web and Mac](adr/0020-hosted-leverage-accounts.md)
- [0021. Host the account service on AWS](adr/0021-host-the-account-service-on-aws.md) (Superseded by 0028)
- [0022. Providers and harnesses](adr/0022-providers-and-harnesses.md)
- [0023. The subscription service](adr/0023-the-subscription-service.md)
- [0024. An API token carries out work through opencode](adr/0024-tokens-through-opencode.md)
- [0025. Route marketing beta requests to owner intake](adr/0025-route-marketing-beta-requests-to-owner-intake.md) (Deprecated)
- [0026. Store profile images on S3 with Active Storage](adr/0026-store-profile-images-on-s3-with-active-storage.md)
- [0027. Owner-initiated Mac updates](adr/0027-owner-initiated-mac-updates.md)
- [0028. Host the account service on AWS, with a web task role for images](adr/0028-host-the-account-service-with-a-web-task-role.md)
- [0029. Bind a mention reply to one attempt](adr/0029-bind-a-mention-reply-to-one-attempt.md)
- [0030. Host apps on Lambda and Aurora in a shared apps account](adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md)
- [0031. The account service's task roles call the hosting admin API](adr/0031-the-account-service-roles-call-the-hosting-admin-api.md)
- [0032. Evaluate an app-managed Linux runtime](adr/0032-evaluate-an-app-managed-linux-runtime.md)
- [0033. Best-effort isolation for app-run replies and recommendations](adr/0033-best-effort-isolation-for-app-run-replies.md)
- [0034. Each source build tags its own API image](adr/0034-each-source-build-tags-its-own-api-image.md)
- [0035. One fenced lease per app database](adr/0035-one-fenced-lease-per-app-database.md)
- [0036. Run transcripts kept by Leverage](adr/0036-run-transcripts-kept-by-leverage.md)
- [0037. Subscription plans in an admin-edited table of the account service](adr/0037-subscription-plans-in-an-admin-edited-table.md)
- [0038. Swap the restored database in by rename](adr/0038-swap-the-restored-database-in-by-rename.md) (Proposed)
- [0039. Seed the plans of an empty account service database](adr/0039-seed-the-plans-of-an-empty-accounts-database.md) (Proposed)
- [0040. Account deletion reads every subscription from Stripe](adr/0040-deletion-reads-every-subscription-from-stripe.md) (Proposed)
- [0041. One hosted account per workspace, a deletion notice that keeps Sign in, and the invoice identity's residuals](adr/0041-one-hosted-account-per-workspace-and-kept-invoice-identity.md)
- [0042. Agents manage agents inside the owner's grant](adr/0042-agents-manage-agents-inside-the-owners-grant.md)
- [0043. Outward actions an agent adds](adr/0043-outward-actions-an-agent-adds.md) (Proposed)
- [0044. A project-scoped board read for seats](adr/0044-a-project-scoped-board-read-for-seats.md) (Proposed)
- [0045. What a build may run](adr/0045-what-a-build-may-run.md) (Accepted)
- [0046. Subagents run inside the seat's run and report through it](adr/0046-subagents-run-inside-the-seats-run.md) (Proposed)
- [0047. Waiting for other tasks as a third tag kind](adr/0047-waiting-for-other-tasks-as-a-tag-kind.md) (Proposed)
- [0048. Named writes beside the transition function](adr/0048-named-writes-beside-the-transition-function.md) (Proposed)
- [0049. Hosted sessions expire, and a seat that connects on its own keeps its token](adr/0049-hosted-sessions-expire-and-a-seat-that-connects-on-its-own-keeps-its-token.md) (Proposed)
- [0050. Limiting sign-in guesses per account](adr/0050-limiting-sign-in-guesses-per-account.md) (Accepted)
- [0051. Tokens reach the helper and the runner on standard input](adr/0051-tokens-reach-the-helper-and-runner-on-standard-input.md) (Proposed)
- [0052. The hosting service's events carry a per-app token](adr/0052-the-hosting-services-events-carry-a-per-app-token.md) (Proposed)
- [0053. Upgrades are paid when they are made](adr/0053-upgrades-are-paid-when-made.md) (Accepted)
- [0054. Optional Mac interaction analytics](adr/0054-optional-mac-interaction-analytics.md) (Superseded by 0055)
- [0055. Send Mac interactions to hosted MacInteractionKit](adr/0055-hosted-macinteractionkit.md) (Superseded by 0057)
- [0056. Route accounts through an HTTP API](adr/0056-accounts-http-api.md) (Accepted)
- [0057. Mac recording defaults and delivery](adr/0057-mac-recording-defaults.md) (Accepted)
- [0058. Optional screenshots in Mac interaction sharing](adr/0058-mac-interaction-screenshots.md) (Accepted)
