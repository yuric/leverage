# First orchestrated run: delivering Leverage through Leverage

This file is the prompt, plan, decisions and issue log for the first run in
which an agent creates the repository's open work as Leverage tasks, takes the
orchestrator's jobs, and sees each task through to a merged pull request. The
aim is that a second run of the same task set needs no manual step.

Written 2026-11-30 from `main` at `36e70fb`. Status of every PRD comes from
the audit of that commit (see [The audit](#the-audit)).

For the current status of the nine gaps found here, see
[Orchestration issue 59](../IMPLEMENTATION.md#orchestration-issue-59).

## Change of plan

On 2026-11-30, before go, the owner decided to deliver the tasks directly:
one Claude Code session orchestrates Claude Code subagents and Codex, each
task on its own branch and pull request, instead of creating them in
Leverage. The gaps that stopped the Leverage route are filed, generalized
for any agent-run delivery, as
[issue #59](https://github.com/yuric/leverage/issues/59). The waves, task
scopes and decisions below still apply; the Leverage seat and setup steps
do not. Live progress was on a private tracker page the orchestrator
updated; this file's [Tracker](#tracker) is the record in the repository.

## Tracker

Ticked when the task's pull request is merged.

- [x] H0 Merge PR #56 ([#56](https://github.com/yuric/leverage/pull/56))
- [x] H0b Delete the seven stale remote branches (each tip matched its merged
  pull request)
- [x] H1 Bring IMPLEMENTATION.md up to date
  ([#60](https://github.com/yuric/leverage/pull/60))
- [x] H2 This plan and tracker
  ([#61](https://github.com/yuric/leverage/pull/61))
- [x] H3 Fix the change_seat random-walk failure
  ([#81](https://github.com/yuric/leverage/pull/81))
- [x] H4 Make the walk determinism test reproducible and fix it ([#88](https://github.com/yuric/leverage/pull/88))
- [x] H5 Changelog fragments in changelog.d/
  ([#84](https://github.com/yuric/leverage/pull/84))
- [x] A1 Provider and harness descriptors and the guide
  ([#65](https://github.com/yuric/leverage/pull/65))
- [x] A2 `Leverage::Providers` in Rails
  ([#71](https://github.com/yuric/leverage/pull/71))
- [x] A3 `single_login` column
  ([#75](https://github.com/yuric/leverage/pull/75))
- [x] A4 Mac app and helper read the tables
  ([#70](https://github.com/yuric/leverage/pull/70))
- [x] A5 Provider lints and the Credentials table check
  ([#74](https://github.com/yuric/leverage/pull/74))
- [x] A6 Grok search folder ([#79](https://github.com/yuric/leverage/pull/79))
- [x] A7 Runner split ([#72](https://github.com/yuric/leverage/pull/72))
- [x] A8 Harness translations
  ([#80](https://github.com/yuric/leverage/pull/80))
- [x] A9 `ProviderHTTP` executor
  ([#83](https://github.com/yuric/leverage/pull/83))
- [x] A10 Pinned descriptor sources and the provider-name lint
  ([#85](https://github.com/yuric/leverage/pull/85))
- [x] B1 Export workspace (FR-085)
  ([#64](https://github.com/yuric/leverage/pull/64))
- [x] B2 Account deletion (FR-086)
  ([#67](https://github.com/yuric/leverage/pull/67))
- [x] B3 Privacy and Terms pages (drafts with owner placeholders)
  ([#73](https://github.com/yuric/leverage/pull/73))
- [x] C1 Offline-lease clock checks
  ([#63](https://github.com/yuric/leverage/pull/63))
- [x] C2 Bundle check for development sign-in routes
  ([#76](https://github.com/yuric/leverage/pull/76))
- [x] C3 Release-withdrawal drill
  ([#77](https://github.com/yuric/leverage/pull/77))
- [x] D1 ADR 0023, the subscription service
  ([#62](https://github.com/yuric/leverage/pull/62))
- [x] D2 Local subscription state and the plan line
  ([#66](https://github.com/yuric/leverage/pull/66))
- [x] D3 Subscription service, Stripe sandbox
  ([#68](https://github.com/yuric/leverage/pull/68))
- [x] D3b Account deletion while Stripe still bills
  ([#82](https://github.com/yuric/leverage/pull/82))
- [x] D4 Mac subscription screens
  ([#78](https://github.com/yuric/leverage/pull/78))
- [x] D5 Subscription service gaps D4 found ([#87](https://github.com/yuric/leverage/pull/87))

## The prompt

Paste this to restart or resume the run in a new session:

> You are the orchestrator of the first orchestrated run described in
> `docs/runs/first-orchestrated-run.md`. Read the whole file first. Use the
> two seats in [Seats](#seats) (their tokens are in files outside the
> repository, never in chat or the repository). Follow [How the run works](#how-the-run-works):
> create the tasks of the current wave through `POST /v1/tasks` with the
> creator seat, take jobs with the orchestrator seat, track every task to
> Done, verify and merge its pull request, then open the next wave. Log every
> manual step, bottleneck, bug and missing rule in [Issue log](#issue-log) and
> [Manual steps](#manual-steps) as it happens. When you are completely
> blocked, solve the blocker with a subagent through its own pull request,
> log it, and continue. Stop when every task in [The tasks](#the-tasks) is
> merged or marked owner-blocked.

## Decisions

Owner answers on 2026-11-30:

| Question | Decision |
| --- | --- |
| Scope | All four lanes and housekeeping: A Providers phase 1, B Export and account deletion (with the legal pages), C release-check scripts, D Subscription. |
| Providers phase 2 (how a task runs on an API token) | Deferred. Deliver phase 1 only (ADR 0022 migration steps 2 to 10); decide 2a or 2b after it lands. |
| Subscription decisions | Use the orchestrator's defaults below, recorded here and in ADR 0023; the owner reviews them before anything goes live. |
| Orchestrator authority | May merge a pull request once CI passes and Leverage's cross-provider review passed; may upgrade the local Leverage install to `main` after a backup; may answer builders' engineering questions (product questions still go to Needs you); may delete remote branches whose work is on `main`, after diffing each. |

Orchestrator decisions, made under that authority:

| Topic | Decision | Why |
| --- | --- | --- |
| Who builds and reviews | The app-run General seats on the owner's logins. The provider rule sends each review to the other provider. | The run exists to exercise the product. It is also the first real builder and reviewer run, which IMPLEMENTATION.md lists as unverified. |
| Where the work is | One standalone clone per task under `~/Documents/Codebase/leverage-run1/<task id>/`, on branch `run1/<task id>`, named as the task's work reference. Not a git worktree. | A worktree's `.git` points outside the folder, and Codex's `workspace-write` sandbox cannot write there, so a builder could not commit. |
| Pushing, pull requests, merging | The orchestrator does them after the task reaches Done. Builders commit on the branch and never push. | An agent's Add task cannot carry outward actions (UX-11b), so a builder has no approved action for it. |
| Verification the builder cannot run | Builders run what their tool allows and say in the handoff note which checks they could not run. The orchestrator runs the full checks in the clone before pushing. | Claude builds run in `acceptEdits` mode and Codex builds in a sandbox; neither is known to run Docker or `swift test` here. |
| Order between tasks | Waves. A task is created only when the tasks it depends on are merged. | Leverage has no dependency between tasks; a created task is Ready at once. |
| Upgrade first | Rebuild the app from `main` and install it over `~/Applications/Leverage.app` before the first wave, after a database dump. | The install runs `adab425`, which lacks the task-claim lease rules (#54) and later fixes. |
| Housekeeping outside Leverage | Merge PR #56, and delete the stale branches after a diff, directly. | Both are single actions under the owner's authority, not build work. |

Subscription defaults (decision D). The owner may change any of them; each is
written into ADR 0023 and the PRD's Open decisions as "chosen in the first
orchestrated run, awaiting the owner":

| Open decision | Default |
| --- | --- |
| What each plan includes | Every plan includes the whole app. Plans differ in support only: Starter ($7) community support through GitHub; Plus ($20) private email support, answered within 3 business days; Pro ($100) private email support within 1 business day. The plan cards say this in placeholder copy marked for the owner. |
| Using Leverage with no subscription | The app works fully. The row says "No subscription". Nothing is limited. |
| A failed payment | Stripe retries for 14 days and the app shows that date. At that date the subscription ends and private support ends with it; nothing in the app stops. |
| Changing plans mid-month | Stripe's default proration: the difference is added to or credited on the next invoice. |
| Support for subscribers | One line in MAINTENANCE.md: subscribers get the support of their plan; everyone else, as the MIT License says, is owed none. |
| Where the service runs | Inside the hosted `accounts/` service (ADR 0020, 0021), in tables of its own. The owner is bound to a Stripe Customer by the hosted account's verified email, which answers the binding question in `docs/subscription/billing-handoff.md`. |
| Tax and privacy | Stripe Tax on. The Privacy page names Stripe as the payment processor. |
| Stripe account | One Stripe account; its sandbox for development and tests; live mode only after the owner's go-live. The owner creates the account and adds the sandbox keys. No live key is ever used in the run. |
| Checkout | Stripe-hosted Checkout in subscription mode with card, Link and Apple Pay. ADR 0023 confirms Link and Apple Pay support in Stripe's documents. |

Still the owner's, not decided here:

- The four Imaginarium open questions ([docs/imaginarium/PRD.md](../imaginarium/PRD.md#decided-questions)).
- The operator's legal name and the private support contact for the Privacy
  and Terms pages. Task B3 drafts both pages with marked placeholders.
- The recovery time ceiling (Rules > Workspace settings).
- Creating the Stripe account and pasting its sandbox keys (task D3's
  acceptance).

## Setup before go

Done by the orchestrator unless marked **owner**:

1. Dump the database: `docker exec leverage-app-api-1 bin/backup` (or the
   app's own dump), and confirm the file under `~/Library/Application
   Support/leverage/backups/`.
2. Build from `main`: `scripts/build_app.sh`. Quit Leverage, move the old
   `~/Applications/Leverage.app` aside, install `dist/Leverage.app`, open it,
   and check `/v1/health` and the roster. DEPLOY.md then said the steps of an
   upgrade were TBD, so every step taken here is logged as a manual step.
3. **Owner:** create a project named "Leverage delivery" with this brief:
   "Work on the Leverage repository. Read AGENTS.md and the task's PRD
   section first. Commit on the task's branch in the work folder; never
   push. Say in the handoff note which checks you ran and which your tool
   could not run."
4. **Owner:** in Agents, connect these seats and paste each landing prompt to
   the orchestrator (see [Seats](#seats)):
   - Remove the never-connected "Claude Orch" seat, and connect **Run
     orchestrator**: Orchestrator role, by prompt, HTTP calls, Create tasks
     off.
   - Connect **Run creator**: Orchestrator role, by prompt, HTTP calls, Work
     on tasks off, Create tasks on.
   - Connect a second app-run General seat on the second Codex login, and,
     if Connect allows it, a second General seat on the Claude login, so
     that four builders can run at once.
5. Make the clones of wave 0 and wave 1 (see [How the run works](#how-the-run-works)).

## Seats

| Seat | Role | Connection | Permissions | Used for |
| --- | --- | --- | --- | --- |
| Run orchestrator | Orchestrator | Prompt, HTTP | Work on tasks on, Create tasks off | Rule checks, approvals, questions routed to the orchestrator |
| Run creator | Orchestrator | Prompt, HTTP | Work on tasks off, Create tasks on | `POST /v1/tasks` only; it never claims, so the lineage limit never applies |
| Claude General | General | App-run, Claude login | All on | Build, review, jobs |
| Codex General (×2) | General | App-run, one per Codex login | All on | Build, review, jobs |

The two landing-prompt tokens are kept in two files outside the
repository, mode 0600, and sent with `curl -H @file`
as DEPLOY.md requires. They are never written to the repository, a log or
chat output.

Why two seats for the orchestrator: when the run was planned,
`Leverage::AgentTasks.limit` refused an Add task when the task of the seat's
latest claim, a `job.claimed` included, was added by an agent, so a single seat
would have lost Create tasks after its first job on a run task. Logged as issue
I-1; fixed since (the lineage read counts only `task.claimed` and
`review.started`).

## How the run works

For each task, in wave order:

1. **Clone.** `git clone --quiet https://github.com/yuric/leverage.git
   ~/Documents/Codebase/leverage-run1/<id>` (or a local clone with the
   GitHub remote set), then `git switch -c run1/<id>`.
2. **Create.** With the creator seat, `POST /v1/tasks` with the task's title,
   details (the shared builder block below, then the task's own section),
   criteria (its build criteria, then exactly one review criterion), the
   "Leverage delivery" project, its priority, and the clone's path as work
   reference. Record the task id in [Progress](#progress).
3. **Orchestrate.** Keep the orchestrator seat polling `GET /v1/next?wait=30`
   in a background loop that wakes the orchestrator when a `job` appears, so
   that each job is claimed inside its 2-minute queue timeout. Answer
   builders' engineering questions; send product questions on to the owner.
4. **Track.** Read the board from the database read-only
   (`docker exec leverage-app-db-1 psql -U leverage -d leverage_production`),
   since no agent seat may read the board. Logged as issue I-2.
5. **Land.** At Done: in the clone, `git fetch origin && git rebase
   origin/main`, run the task's checks and the repository checks the change
   touches, push, open the pull request from the template (AI-assistance
   boxes unticked, `Co-Authored-By` trailers checked), wait for CI, and merge
   with squash. If a check fails, fix it with a subagent on the same branch
   and log it.
6. **Advance.** When a wave's tasks are merged, clone and create the next
   wave.

### Shared builder block

Every task's details start with this text:

> Repository: Leverage. Follow AGENTS.md and the engineering practices in
> docs/ARCHITECTURE.md (test-driven: write the failing test first). Your
> work folder is a clone on branch `run1/<id>`. Commit there with
> Conventional Commit messages and a `Co-Authored-By` trailer naming your
> tool; never push, never open a pull request, never touch another folder.
> Run the checks named below that your tool can run. In the handoff note,
> list each check with its result, and name every check you could not run
> and why. Keep docs in step (CHANGELOG Unreleased, IMPLEMENTATION.md when
> the task says so). If something is undecided, ask a question; do not
> guess.

## The tasks

ETAs are elapsed working days for one builder seat, the orchestrator's guess.
"Checks" lists what proves the task; the AGENTS.md checks on changed files
apply to every task.

### Wave 0: pilot (housekeeping)

| ID | Title | Criteria (build) | Checks | ETA |
| --- | --- | --- | --- | --- |
| H1 | Bring IMPLEMENTATION.md and AGENTS.md up to date with `main` | "In flight", "Current state" and "Recent merges" match the merged PRs #45 to #57; the stale branch notes are gone; the four Imaginarium open questions are listed under Questions for the owner; AGENTS.md "Current state" matches | markdownlint, `check_prd_ids.py`, link check | 0.5 |

H1 goes first and alone, so that the whole loop (create, check, claim,
build, review, Done, land) is seen once before the lanes fan out. Before it:
merge PR #56 and delete the stale branches (orchestrator, directly).

### Wave 1: the four lanes start

| ID | Lane | Title | PRD | Criteria (build) | Checks | ETA |
| --- | --- | --- | --- | --- | --- | --- |
| A1 | A | Add provider and harness descriptors and the guide to adding a provider | FR-059, FR-084; ADR 0022 step 2 | `api/contract/providers/*.json` for the 9 credential kinds and `harnesses/*.json` for the 4 harnesses, each with `schema_version` and sources; JSON schemas with the base-address host allow-list (FR-078); the generator emits the Swift tables; contract tests; `api/contract/providers/README.md` (the guide), plus pointer READMEs in `api/contract/harnesses/` and `mac/Sources/LeverageRunner/Harnesses/` | contract tests, `generate_swift_contract.py --check`, `check_registry.py`, `check_model_catalog.py` | 3–5 |
| B1 | B | Export workspace | first-public-release "Privacy, support and recovery" | Owner command and endpoint that writes readable projects, task details and results; excludes Keychain items, sessions, server credentials and tokens; Mac menu entry; secret scan over an export; restore keeps the ownership check | API tests, Swift tests, `secret_scan.py` | 3–4 |
| C1 | C | Offline-lease clock checks | FR-053; release gates | A script with a controlled clock covering clock rollback, the 7-day edge, revocation and a simulated Docker VM reboot; runs in CI | the new script, `ci.yml` lint | 2 |
| D1 | D | ADR 0023: the subscription service | FR-024 | ADR with every default in [Decisions](#decisions), the AR-004 declaration for Stripe, the Open decisions rows updated, MAINTENANCE.md support line | markdownlint, `check_rules.py` | 1 |

### Wave 2

| ID | Lane | Title | Depends on | ETA |
| --- | --- | --- | --- | --- |
| A2 | A | `Leverage::Providers` in Rails: group maps, `can_review?`, the nine kind checks, one `ProviderName` (FR-060, FR-061, FR-063) | A1 | 2–3 |
| A3 | A | `single_login` column with partial unique index, duplicate pre-check migration, restore drill (FR-064) | A1 | 1 |
| A4 | A | Mac app and helper read the generated tables (FR-062) | A1 | 2–3 |
| A5 | A | Lints: `check_provider_ids.py` and the Credentials tables in `check_contract_tables.py`, with self-tests (FR-083) | A1 | 1–2 |
| A7 | A | Runner split: `RunConfiguration` and `ToolSettings`, sign-in probe into `Interruption`, `Launcher` branches on runtime (FR-066) | A1 | 3–5 |
| B2 | B | Account deletion in `accounts/`, with the web and Mac entry points and its tests | B1 merged (shared Mac files) | 2–3 |
| C2 | C | Packaged-bundle check that no development sign-in or setup endpoint grants access | C1 | 1 |
| D2 | D | Local subscription state, the account row's plan line and "Card declined"/"No subscription" (FR-001, FR-002, FR-023), the Needs you Subscription item in the contract (FR-018) | D1 | 2–3 |

### Wave 3

| ID | Lane | Title | Depends on | ETA |
| --- | --- | --- | --- | --- |
| A6 | A | `~/.grok/bin` becomes the grok harness's search folder only; end-to-end runs per tool | A7 | 1 |
| A8 | A | Harness translations: each `ProviderShape` and its detector into `Harnesses/<X>/`; exhaustive `Harness` switch; fixture tests run over harnesses (FR-068) | A7 | 2–3 |
| B3 | B | Privacy and Terms pages and the support route, with placeholders for the operator and contact | B2 | 1 |
| C3 | C | Release-withdrawal drill against the manifest | C2 | 1–2 |
| D3 | D | Subscription service in `accounts/`, Stripe sandbox: Checkout and portal sessions, signed webhook with event-id dedupe, owner-state endpoint, idempotency (FR-021 to FR-023) | D1, D2 | 4–6 |

### Wave 4

| ID | Lane | Title | Depends on | ETA |
| --- | --- | --- | --- | --- |
| A9 | A | `ProviderHTTP` executor with every guard; `RunEvidence` and `HTTPReplyRecord`; `Detector` takes `RunEvidence` (FR-067, FR-079, FR-081) | A8 | 3–5 |
| D4 | D | Mac plan picker, Checkout handoff, Subscription page, Update, Change plan, Cancel, failed-payment Needs you (FR-007 to FR-020) | D3 | 5–7 |

Totals: 21 tasks. With four builder seats the run is roughly five to seven
weeks elapsed, most of it lane A. Lanes B, C and D's first half land within
about two weeks.

## Progress

| ID | Task id | Clone | State | PR | Notes |
| --- | --- | --- | --- | --- | --- |
| H1 | | | not created | | |

## Issue log

Every bottleneck, bug, missing rule or doc gap met during the run. Category
is one of: manual step, bottleneck, bug, missing rule, doc gap, tool limit.

| # | When | Task | Category | What happened | What was done | Proposed fix | Status |
| --- | --- | --- | --- | --- | --- | --- | --- |
| I-1 | before go | all | missing rule | An agent seat that claims a job on an agent-added task can no longer add tasks (`AgentTasks.limit`, lineage by latest claim). An orchestrator cannot both judge and create. | Two seats: a creator that never claims and an orchestrator without Create tasks. | Exempt `job.claimed` from the lineage read, or let the owner mark one seat as the run's planner. | fixed: `AgentTasks::CLAIMS` omits job claims (#157); test `a job claim does not cost a seat its Create tasks permission` in `api/test/engine/agent_tasks_test.rb` |
| I-2 | before go | all | bottleneck | No agent seat may read the board, so the orchestrator cannot track progress through the interface. | Read the database read-only. | A read-only "run status" call for a seat the owner allows, or an owner-issued read token. | open |
| I-3 | before go | all | tool limit | Claude builds run in `acceptEdits` mode and Codex builds in a `workspace-write` sandbox; neither is known to run Docker, `swift test` or `git commit` in a worktree. | Standalone clones; the orchestrator runs the checks before pushing. | Decide in the PRD what a build may run (a build command allow-list per project), so the builder and reviewer can verify. | open, confirm in H1 |
| I-4 | before go | all | missing rule | An agent's Add task has no dependency between tasks; a created task is Ready at once. | Waves. | A "waits for" link between tasks. | open |
| I-5 | before go | all | missing rule | An agent's Add task cannot carry outward actions, so push, pull request and merge happen outside Leverage. | The orchestrator lands each task. | Let an owner-allowed seat add tasks with outward actions that still need approval. | open |
| I-6 | before go | upgrade | doc gap | DEPLOY.md said the steps of an upgrade are TBD. | Logged as manual steps when the upgrade runs. | Write the upgrade procedure. | fixed: [Upgrading](../DEPLOY.md#upgrading-the-app) |
| I-7 | run | all | bottleneck | Every PR added to CHANGELOG.md Unreleased, so each merge put the other open PRs in conflict and restarted their ~35-minute CI. | Merged main into each by hand, then with a helper script. | Changelog fragments in `changelog.d/` (#84). | fixed |
| I-8 | run | C1, C2, B3, A5 | tool limit | Codex's `workspace-write` sandbox cannot write `.git`, run Docker or open local sockets, even in a standalone clone. | The orchestrator or a subagent verified, committed and opened each PR. | Give the runner a documented way for a sandboxed tool to commit, or keep Codex to drafts. | open |
| I-9 | run | C2, B3, A5 | manual step | `codex exec` started in the background waited for standard input and did nothing for 30 to 60 minutes. | Restarted with `< /dev/null`. | Always close standard input when starting a tool headless. | fixed in practice |
| I-10 | run | A3, #67, #68 | bug | Two open PRs added a migration with the same version; with both merged the account service would not start. | Renumbered one before merge. | A CI check that migration versions are unique across open PRs, or versions from a timestamp. | open |
| I-11 | run | A1, A3, A4 | doc gap | Descriptor sources cited live line numbers that went stale as code moved. | Pinned to permalinks (#85). | Generator refuses unpinned sources (#85). | fixed |
| I-12 | run | #80, #78 | bug | Random walks found two engine faults on main: a no-op `change_seat` opened a Needs you item (#81), and jobs queued together were claimed in random-UUID order, so two walks with one seed differed (#88). | #81, #88. | Every walk failure prints its seed (#88). | fixed |
| I-13 | run | #83 | bottleneck | A PR built on another PR's branch conflicted in 13 files after the base PR was squash-merged. | Merged main, taking a clean replay of its own commits. | Build dependent work only after the base merges, or stack with a tool that rebases. | open |
| I-14 | run | all | ops | Agents left compose projects running and Docker ran out of network address pools. | Stopped finished projects and removed empty networks. | Every agent runs `docker compose down -v` when it finishes. | open |
| I-15 | run | #68 | mistake | The orchestrator committed CHANGELOG conflict markers when the merge helper stopped on other files. | Fixed; the helper now always resolves CHANGELOG and refuses to push with markers. | Same. | fixed |

## Outcome

All 29 tasks were done between 2026-11-30 and 2026-12-01: PR #56 merged, the
stale branches deleted, and 28 pull requests merged, every one from PR #60 to
PR #88 except PR #69, which was not from this run. What remains is the
owner's: ADR 0023 and its addendum, the Stripe sandbox, the Privacy and Terms
placeholders and legal review, and the open questions listed in the pull
requests. The owner chose path 2a for Providers phase 2 on 2026-12-01; that
run is recorded in [phase-2a-run.md](phase-2a-run.md).

## Manual steps

Every step the orchestrator or owner did by hand that a rerun should not
need. The run is a success when a rerun's table is empty.

| # | Step | Who | Why it was needed | Removed by |
| --- | --- | --- | --- | --- |
| M-1 | Verify, commit and open a PR for each Codex task | orchestrator | Codex's sandbox cannot commit or run Docker (I-8) | open |
| M-2 | Merge main into open PRs after each merge | orchestrator | CHANGELOG conflicts (I-7) | #84 |
| M-3 | Re-run a flaky CI job | orchestrator | Walk nondeterminism (I-12) | #88 |
| M-4 | Renumber a duplicate migration | orchestrator | I-10 | open |

## The audit

From the 2026-11-30 audit of `36e70fb`:

- Complete in code: the core loop through Credentials (FR-045 to FR-050,
  FR-055 to FR-058), Imaginarium, Onboarding, hosted sign-in except FR-053's
  clock checks.
- Partial: Subscription (FR-001, FR-002 lack the plan line; FR-007 to FR-024
  not started), First public release (tooling done; export, deletion, legal
  pages and release checks open).
- Not started: Providers and harnesses (FR-059 to FR-084).
- Every flow is shown with stand-in tools only; real builder, reviewer and
  planner runs are unverified. This run is the first of them.
