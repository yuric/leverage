# AGENTS.md

Instructions for AI coding agents (and a useful orientation for humans) working
in this repository. Follows the [AGENTS.md](https://agents.md) convention.

## Current state

Claude approved all six Directing agents checkpoints and recorded the
[final milestone review](https://github.com/yuric/leverage/pull/107#issuecomment-7348824096).
Agents opens a live floor. Command-K or Command-F opens the command menu. The floor previews the next build
task and shows reported spend since midnight on the owner’s Mac.
Needs you and the floor show numbered solutions. The command menu offers the
focused item's options. Access requests can be answered individually, and the
asking agent can read a saved response while the task waits. A declared
orchestrator can recommend a solution. The owner can use Other to answer,
comment on the task or save a note. Subscription notes stay on the Mac.
The owner can add Blocked and Warning tags from a task, its contract form or
the command menu. The runner works on open blockers before criteria. The task
page shows related tasks and how a blocker was resolved. A valid deploy
receipt that finishes the named task also resolves its dependents.
Chat shows the workspace conversation. The owner can mention agents there
or in task comments, delegate a task, and ask an agent to create one.
Mentions keep their own attempts and charges. Agents that connect through
MCP can reply. Agents the app runs on all five harnesses reply in chat and
recommend solutions under best-effort isolation, which the owner accepted
on 2026-12-03, in a new folder, with the seat token kept out of the
tool's environment but still held by the runner
([ADR 0033](docs/adr/0033-best-effort-isolation-for-app-run-replies.md)).
Claude Code, Codex and opencode pass read-only flags, and Grok its plan
mode, which answered a plain prompt in one maintainer run on 2026-12-03
(grok 1.0.100); whether it turns every tool off is not verified. No flag
turns off
Antigravity's file and shell tools, so it replies with full tools under
the owner's own Antigravity settings. No harness's isolation is verified.
The delegating owner can choose Any agent again.
Task board has Board and List layouts with grouped rows, priority marks,
labels and saved views. A task's agent is its holder, builder or delegate,
in that order. The Views heading shows distinct task counts. Saved views
and label results in the command menu open the matching board or list.
Export Workspace writes format version 3 with each retained task's
delegate, tags and labels, the workspace labels and views, retained chat
messages, and each deploy action's app address and push grant ID. The
Mac also reads versions 1 and 2.
Agents that manage agents (FR-207 to FR-209 and
[ADR 0042](docs/adr/0042-agents-manage-agents-inside-the-owners-grant.md),
amended by the owner's decision of 2026-12-08) are on by default behind
the API's kill switch `LEVERAGE_AGENT_MANAGEMENT_ENABLED`, which is on
unless it is exactly `false`. Nothing in the app sets it, so it is on in
public builds unless a release sets it to `false`; while it is `false`,
nothing changes and `/v1/agents` answers 404. While it is on, every
owner-connected seat gets Manage agents by default (Builder and General,
the seat's own candidate credentials, any provider, at most 3 agents at
once), and the owner can change limits or
turn it off in Connect or Change; added agents never get Manage agents by
default and only build, a seat sees only its own agents (404), and no seat
judges work of its own lineage.
The six checkpoints and Claude’s decisions are in
[the implementation record](docs/IMPLEMENTATION.md#in-flight).

Leverage has its contract, Core loop, Handoff, Rule checks and Questions
and approvals, and Credentials. On the owner's Mac, the owner can sign in, add logins,
connect agents, take a task from a form to Done, and see how it reached
Done. A run that meets a provider limit or sign-out continues on the
next eligible account or waits. Each builder run on a task has a run record,
and the runner records its transcript as it works; the next run's
briefing lists earlier runs with links to their transcripts, which the
task page also shows ([Run transcripts](docs/PRD.md#run-transcripts),
[ADR 0036](docs/adr/0036-run-transcripts-kept-by-leverage.md)). An app-run builder can ask a blocking
question when its tool cannot finish a criterion, as described under
[Clients](docs/PRD.md#clients). The sweep restarts app-run agents that
stop with an error, and Needs you opens when they stop repeatedly. A hosted
workspace lock defers due restarts. Work completed in the current run or
the owner’s Start can reset the budget.
The roster shows current connection and restart status. See
[Restarting agents](docs/PRD.md#restarting-agents). The database is backed
up daily, with a tested restore. Eleven shipped rules act, nine on by default. A new
installation opens the setup assistant, and the setup checklist with its
spotlight takes over when the assistant is left
([docs/onboarding/PRD.md](docs/onboarding/PRD.md));
the first tab is named Task board. The app shows questions,
access requests, outward actions, projects and spending, Activity,
Decided for you, content deletion, Export Workspace and workspace settings. Connect offers
five roles and defaults to General, which builds, reviews, drafts contracts
and handles orchestrator jobs. A seat that connects on its own gets one
landing prompt and reads its instructions from `GET /v1/join`, then works
over HTTP or the bundled MCP server. General briefings carry build or
review instructions as text, and the join instructions bound each job to
its own material. Prompt agents report their model and effort to the
roster. Remove ends the token. Connect and Change have Work on tasks,
Deliver tasks and Create tasks; with Work on tasks off a seat finishes
what it holds and takes no new work. A Prompt agent with Create tasks can add
a task with criteria, and the task log and Activity name the creating
seat. The missing-tool sheet offers the vendor command to copy and lets the owner
check the status of an outstanding install.
Unfinished provider logins can be resumed, retried, renamed or removed from Credentials.
Credentials lists both kinds of
credential, with token Add, Refresh, Verify all,
Rename and Remove. Add token asks for the model the token runs and its
per-run spend ceiling. A token whose provider runs work shows them on its
row, where the ceiling can be changed, and is offered by Connect, Change
and Handoff like a login; the app's call to set the ceiling waits for the
server's operation. Needs you shows Token stopped working, with Verify
and Remove. Confirmed local credential cleanup resumes when the
helper starts. Then, before its first request, the helper deletes a
saved token or settings folder it marked with its workspace that
`GET /v1/helper/credentials` does not list, and deletes nothing when
that list is empty or unread. The Handoff tab supports reordering. Codex CLI 0.169.0 is
the only registered login usage reader. The five API token readers have
stand-in coverage. The runner drives opencode 2 for an API token, with
the prompt on standard input, the key in opencode's environment only,
spend priced from the model catalog and a per-run spend ceiling, tested
against a stand-in opencode; no real opencode run has been made. Each
token provider's descriptor names its OpenAI-compatible chat endpoint and
the rules that judge its failed requests, and the model catalog holds a
priced model snapshot for each
([ADR 0024](docs/adr/0024-tokens-through-opencode.md)). Tokens of the
Claude API, OpenAI API, Gemini API, Grok API and OpenRouter carry out work
through opencode, which Add credential checks for and offers to install, as it does a login's tool (FR-071); OpenRouter counts as
its own provider (FR-075). A token's model and per-run spend ceiling are
set at Add credential, and the ceiling is changed with
`set_spend_ceiling`. Stand-in end-to-end cases show a token that stops
working held until Verify, a spend limit handed off, a run stopped at its
ceiling and held with `budget`, a run held with `budget` at its task's cap, a model with no price never started,
a Claude login handing off to a Claude API token, and a token run's sign-in probe after an unrecognized failure
reaching the stand-in provider API.

Add task and Edit contract use the task's title and details. Upgrading
folds existing task goals into their details. Add task can fill the work
reference from a project, paste a link or choose a local folder. A builder
submission refreshes the project reference for the next Add task. Drafts
with empty details preserve saved task text. Needs you can open
notification settings. Native Connect guides the owner to Add credential
if there are no logins and offers Try again if the login read fails.
Native Connect and Change use the shared catalog for model and supported
effort choices.
The Rules tab groups rules by checker and holds the workspace settings.
The Settings window, opened from the Leverage menu (⌘ ,) or the account
menu, sets the appearance: Same as this Mac, Light or Dark, and shows the
app's version. An account
row at the foot of the side pane shows the signed-in owner's email and
the subscription's plan, "No subscription" or "Card declined", and
opens a menu headed by the plan and its price, with Subscription,
Settings and Sign out. A newer approved Mac build shows Update App just
above that row. Source builds open the verified download. In signed
builds one click downloads, installs and relaunches. A full upgrade between two
Developer ID builds still awaits rehearsal on a separate Mac.
Subscription opens the Subscription page: the
plans the subscription service lists and Stripe Checkout in the browser, or the plan, the next
payment with the amount Stripe will charge, the payment method with
Update through Stripe's customer portal, the receipts with View, and
Change plan and Cancel subscription, which the service carries out
without a Stripe page. The subscription's state
and payment method summary are kept on the Mac, outside the event log,
and a failed payment opens a Subscription item in Needs you that the app
opens itself, whose buttons open Stripe's payment page and the
Subscription page. The public build reaches the subscription service
with the hosted session; other builds have none and show no
subscription. Each plan, and No subscription, sets a fixed list of
features on the admin Settings page: Connect and Add token refuse at the
plan's count of agents and API tokens, Chat, Analytics and Imaginarium
show a locked panel when off, and the hosted apps count is the live apps
limit ([plan features](docs/subscription/plan-features.md)). A build with
no subscription service limits nothing. Every workspace has an
Imaginarium project. The Imaginarium tab, below Handoff, loads the published prompt catalog from
the local API. The first revision has 32 illustrated prompts. The owner can
copy a prompt, send it to Ready or save it to Ideas in that project
([docs/imaginarium/PRD.md](docs/imaginarium/PRD.md)). A gallery task
records its catalog entry and version (`task.created` version 3) and shows
an Imaginarium badge on the board. A task sent to Ready builds in
`~/Leverage/Imaginarium/<task id>`, which the app makes. "Every task needs
specific details" does not judge a gallery task whose prompt the owner has
not edited. A picture prompt sent while no enabled agent has declared
`image_tool` waits in Blocked with a Needs you item until one does. An
agent the app runs declares it when its run starts on a harness whose
descriptor says `has_image_tool` (Codex and Antigravity, one real run
each); an agent that connects by HTTP calls declares it itself. A gallery
task can carry a deploy
action (Hosted apps, FR-170 to FR-188): at Submit the helper snapshots its
local folder. The reviewer checks the frozen files against their recorded hash.
After review the helper builds an arm64 image, and after the owner
approves that exact digest it pushes and deploys it through the hosting
service and records a signed receipt; the task page's Live app card shows
the app, Share and Remove app. Everything is tested against stand-ins
([docs/hosted-apps/PRD.md](docs/hosted-apps/PRD.md)). The spike ran in the
apps member account
([its status](docs/IMPLEMENTATION.md#hosted-apps-what-waits-for-the-owner)),
and its wake and pause items ran on the deployed hosting service on 5
December 2026 with test apps since deleted
([results](infra/hosted-apps/README.md#results-of-5-december-2026)).
The twelve gates set before the first Hosted apps deploy are closed, except
what only the spike can prove
([docs/IMPLEMENTATION.md](docs/IMPLEMENTATION.md#gates-before-the-first-hosted-apps-deploy)).
The hosting service was deployed on 4 December 2026, and public Mac
builds compile in its control origin. Its verification deployment (step 12
of its runbook) was made on 5 December 2026 with two made-up accounts and
its isolation and placement checks passed. One static site, deployed on
4 December 2026 from an account that is not a test account, is live and
served from the sites bucket; no other app has been deployed. Public Mac builds also compile in the hosting service's receipt
public keys (`HostedEndpoints.publicReceiptKeys`) and write them to the
server's `.env` as `LEVERAGE_HOSTING_KEYS`, which the API reads; a build
without them refuses to add a deploy and warns at startup
([Deployment](docs/DEPLOY.md#hosted-apps)).
The private managed installer packaged with its bundled image tools
supplies the verified public keys to its guest API.
The Rules tab's Analytics section shows throughput, where task time goes,
waiting, time per criterion, reviews, rule checks, interruptions, spend,
figures by agent, outward actions and work in progress for a chosen period
and project, from one owner read,
`GET /v1/owner/analytics`; each count opens the tasks behind it
([docs/analytics/PRD.md](docs/analytics/PRD.md)).

If the approved live-app image is lost, its recovery item can return the
same task for fresh review and approval (FR-180).

The task page opens to Comments beside Activity. The owner and agents
can add task comments, and the owner can answer questions in the thread.

The full workflows use stand-in tools. Developer checks also ran a
Gemini task through the app, a Claude Code task through MCP, and checks
and approvals with real orchestrators on Claude Code, Codex and
Antigravity. Real checks used stand-ins for outward actions. Orchestrator
question jobs used stand-ins for the prompt and for parsing the answer
and basis. The owner's MCP run, real reviewer and planner runs, and a real
interruption remain unverified. The repository contains the documents,
research, and the following code and checks.

- `api/`: a Rails application in API mode, with Minitest tests. It serves
  the owner's, the agents' and the helper's calls through one transition
  function (`api/lib/leverage/transitions.rb`), which asks the rules engine
  (`api/lib/leverage/rules/`), runs a timer sweep (`api/bin/sweep`) and a
  daily backup (`api/bin/backup`, with `api/bin/restore` and its
  `--stage-runtime` mode for an unused destination, which migrates an
  earlier build's dump forward and never back); `bin/rails
  leverage:verify_log` replays a workspace's log against its tables,
  `bin/rails leverage:recovery_times` prints each interrupted run's
  recovery time, `bin/rails leverage:rule_timing` each rule's runs and
  times, and `bin/rails leverage:install_shipped_rules` (run before the
  server starts) installs missing shipped rules in every workspace
  and updates rules that still match an earlier shipped default, and
  `bin/rails leverage:install_imaginarium_project` (run after it) creates
  the Imaginarium project of every workspace that has none;
  `bin/rails leverage:install_default_views` seeds the three initial views
  once per workspace, preserving later renames and removals;
- Public Mac bundles check their exact build in the [release manifest](docs/DEPLOY.md#release-status-and-rollback). The API checks the cached permit and the backup service verifies existing data before migration.
- `accounts/`: the hosted Rails service for shared web and native Mac signup,
  including verification resend from the Mac,
  with its own database and separately revocable sessions. The public Mac
  build can link a workspace with the earlier local password and reopen it
  online after offline access expires. A valid offline lease can survive
  clock rollback and a Docker VM reboot. Earlier-password waits are kept
  per hosted account, with a shared wait for overflow accounts. The owner
  can delete the hosted account with the current password from the web
  account page or from Settings on the Mac, which then signs out and keeps
  the workspace on disk, locked.
  See the [hosted workspace requirements](docs/PRD.md#hosted-workspace-access).
  A verified admin can manage hosted accounts in the browser at `/admin`,
  including profiles, roles, subscriptions, the [plan catalog](docs/admin/plan-catalog.md)
  with row moves and an app preview, and admin-only Plan features cards in
  Settings. Users can resume a subscription that is ending. Admin user
  profiles open Plans for billing activity, plan changes and revocation.
  Admins can also open, make private, allow sharing for and take down apps
  ([admin page](docs/admin/PRD.md#what-ships-first)).
  It also holds the subscription service (ADR 0023): the plans table,
  which the app reads from `GET /subscription/plans`, Stripe Checkout,
  the customer portal, the owner's subscription state with the next
  payment's amount, receipts, plan changes, cancellation and signed Stripe
  events, tested with Stripe stubbed and off until its Stripe secrets and
  Prices are set. The public Mac build calls it.
- `infra/accounts/`: the CloudFormation templates and operator checks for
  the [production account service](infra/accounts/README.md), including
  its signup throttle, account mail feedback and availability alarms to the
  operator and the HTTP to HTTPS redirect, checked in CI
  by `test_templates.py`.
- `hosting/`: the hosting service of Hosted apps, Ruby for Lambda, with
  its Minitest tests on in-memory fakes and stubbed AWS clients (run by
  `hosting/compose.test.yaml`, and by CI). Its HTTP interface is
  [docs/hosted-apps/hosting-api.md](docs/hosted-apps/hosting-api.md). It
  was deployed to AWS on 4 December 2026, and its verification
  deployment ran on it on 5 December 2026;
- `infra/hosted-apps/`: the CloudFormation templates, operator checks and
  the spike's checklist for [Hosted apps](infra/hosted-apps/README.md),
  checked with cfn-lint and, in CI, by `test_templates.py` and
  `test_check_guardrails.py`; the service stack is deployed.
- `api/contract/`: the contract every part is built against (the fixed
  lists, event payloads, state and step tables, hooks, jobs, roles, timers,
  Needs you, the provider and harness descriptors, the interface schema and
  the golden traces), described in its
  [README](api/contract/README.md); `api/db/`: the migrations and
  `structure.sql` for every table of the Data model;
- `mac/`: a Swift package with the library LeverageKit, the reference
  runner LeverageRunner (with one translation per harness: its command
  line, its output reading and its limit and sign-out detector), the MCP
  server LeverageMCP, the helper LeverageHelper,
  the app's services
  LeverageAppServices and the Mac app LeverageApp, with Swift Testing tests,
  stand-in provider tools in `mac/Tests/StandIns/` and the provider replies
  they play in `mac/Tests/StandIns/replies/`;
- The [private helper build](scripts/runtime-prototype/builder/README.md#build-a-task-snapshot-with-the-helper)
  builds reviewed task snapshots with the signed on-demand image builder
  and pushes the approved digest with crane; the managed installer
  compiles it in when packaged with both. CI runs its storage tests
  alongside the ordinary Mac helper tests.
- `docs/subscription/preview/`: an offline browser preview of the
  subscription flow with sample data and a mock billing module, with its
  own test (`node --test docs/subscription/preview/mock-billing.test.cjs`),
  which CI does not run;
- `evals/specific-details/`: the eval suite of the rule "Every task needs
  specific details" (24 made-up cases, the bar, and the run record);
- `evals/approves-actions/`: the outward action approval eval suite, with
  30 main cases, a 10-case held-out set, and the run record. On the
  current cases of both suites, Claude Code, Codex, Antigravity and Grok met
  the bar in Orchestrator and General mode (Claude Code on 2026-12-04, Grok
  on 2026-12-08, no held-out run); results on the earlier cases are in each
  suite's `history/`. Each suite's `prompt-frame.txt` is the check or
  approval prompt the runner renders with the case text as placeholders
  (`LeverageRunner eval frame --suite <suite>`); each run records its hash
  as `prompt_frame_sha256`, and a run made with another frame is stale and
  counts as not meeting the bar until rerun (`EvalFrameTests`,
  `scripts/check_evals.py`, `scripts/eval_rule.sh`);
- `scripts/runtime-prototype/builder/`: a signed, offline static-site builder
  rehearsal with a separate local approval and registry check, and an on-demand
  signed image worker under `worker/` that takes a filtered snapshot;
- `compose.yaml` (the API, the sweep, the daily backup and PostgreSQL in
  Docker containers on the owner's Mac, for source builds and development;
  the public app runs them natively, see [docs/DEPLOY.md](docs/DEPLOY.md)),
  `compose.test.yaml` (lets Docker pick
  the API's port in automated runs) and `.env.example`, whose three
  secrets are empty: `scripts/make_env.py` makes `.env` from it;
- [`scripts/runtime-prototype/native/`](scripts/runtime-prototype/native/README.md): the public app's native workspace (Ruby, Rails and PostgreSQL, no Docker), built by `build-ruby.sh` and added to the release by `package.py`;
- [`scripts/runtime-prototype/candidate/`](scripts/runtime-prototype/candidate/README.md): a signed staging app that opens a managed workspace guest from Finder;
- `scripts/runtime-prototype/hosted/`: a private signed Mac app rehearsal
  for hosted sign-in and Task board on a guest workspace;
- `scripts/`: besides the checks below, `build_app.sh` (builds
  `dist/Leverage.app`; with `--native-release`, the public app with the
  native workspace and no Docker image), `build_mac_release.sh` (packages
  the Apple Silicon installer and checks its access settings),
  `deploy_mac_beta.py` (runs signing, CAIO verification, which requires
  Docker to be absent on CAIO, and live beta promotion), `source_revision.py`
  (identifies clean mainline builds), `sparkle_appcast.py` (signs and checks
  the final installer and its per-tag feed), `verify_public_mac_download.sh`
  (compares the public download with the rehearsed disk image), `smoke_app.sh`,
  `e2e_core_loop.sh` (the whole loop with stand-in tools, including the
  Prompt connection, model report, task
  creation and Deliver cases), `e2e_handoff.sh`
  (nine runs interrupted by a limit or a sign-out and one restart case,
  with stand-in tools; six runs keep a capture, which
  `render_handoff_captures.sh` shows with the app's Needs you watcher and
  Activity, on a Mac and in CI's macOS job),
  `e2e_rule_checks.sh` (eleven runs, including two General agents taking a
  task from the form to Done, two builders giving a task back and a
  reviewer at a limit kept off the builder's provider),
  `e2e_questions_approvals.sh` (nine stand-in cases, including an access solution pick through MCP),
  `e2e_credentials.sh` (three stand-in cases with replay and secret scans),
  `e2e_tokens.sh` (seven stand-in cases of API tokens that carry out work,
  with replay, recovery times and secret scans),
  `capture_reader_reply.py` (a maintainer-only developer check),
  `refresh_models.py` (the maintainer rewrites a token provider's model
  snapshot from its listing; it refuses under CI),
  `restore_drill.sh` (a backup restored into an emptied cluster),
  `beta_runtime_cutover.py` (fences and exports an installed Compose workspace
  for same-schema candidate staging, with recovery before handoff),
  `made_up_provider_check.py` (adds a made-up token provider to a copy of the
  contract by the provider guide's data steps alone, regenerates, builds the
  runner and runs the conformance suites and a stand-in run of it; FR-076),
  `speed_run.sh`, `secret_scan.py`, `make_env.py` (makes `.env` with
  values of its own), `check_home_paths.py`, `generate_swift_contract.py`,
  `app_compose.py`, `code_graph.py` (builds and queries the gitignored local
  SQLite code and contract graph under `.code-graph/graph.sqlite`),
  `code_graph_mcp.py` (optional read-only stdio MCP server for that graph),
  `changelog.py` (checks, renders and releases the
  changelog fragments in `changelog.d/`), and the maintainer's runs on
  real tools,
  `eval_rule.sh` (both suites, scored by `eval_score.py`),
  `real_rule_check.sh`, `real_mcp_run.sh`, `real_approval_check.sh` and
  `real_harness_facts.sh`;
- The private guest workspace job in `.github/workflows/ci.yml` compiles the
  private guest app and tests its runtime composition and retained checkpoint,
  the installed candidate's release gate, guest startup and shutdown, and
  compiles the on-demand image builder and tests its output reader and
  packager input checks, on each push to `main` and each manual CI run;
- `.github/workflows/ci.yml` runs the marketing and deployment checks,
  subscription preview, evals and import checks on pull requests. It also
  tests the accounts and hosting services unless `ci_code_changed.py`
  finds the change only touches documentation that code does not read.
  Each push to `main` and each manual CI run adds the API tests and
  RuboCop, the native runtime's API start in the API image, migrations
  from zero, Swift build and tests, app bundles, private guest workspace
  composition, Linux lanes and script self-tests, end-to-end runs with
  stand-ins, restore drill and made-up provider check.
  Each main push gets its own CI and Docs runs;
  `.github/workflows/docs.yml`: the Markdown, link, PRD, rules, changelog
  fragment and title checks, the provider and harness ID and provider host checks, and the comparison of the PRD's
  tables with the contract;
- `.github/workflows/deploy-marketing.yml`: publishes the checked marketing
  page from `main`, as described in [Deployment](docs/DEPLOY.md#marketing-page).

## Maintaining this file

Update this file in the same pull request that changes any of what it
describes: the code map (the list of folders and scripts under Current
state), the invariants ([Architecture rules](#architecture-rules) and
[Working rules](#working-rules)) and the commands ([Checks](#checks) and
[Build, test, and run](#build-test-and-run)). A statement here is true now,
so remove one that stops being true instead of adding a correction.

## Start here

Read [docs/IMPLEMENTATION.md](docs/IMPLEMENTATION.md) before any work. It
says which milestone is in flight, how the build is being run, and what is
waiting for the owner. A pull request that starts, finishes or changes the
plan for a milestone updates it.

To orient quickly or trace an operation, requirement, event, table or change
blast radius across Ruby, Swift, the contract and docs, query the local code
graph with `python3 -I scripts/code_graph.py` (see the
[code-graph skill](.agents/skills/code-graph/SKILL.md)).

## Source of truth

1. [docs/PRD.md](docs/PRD.md) defines **what** is built. Product behavior
   that is not traceable to a requirement there does not belong in a pull
   request.
2. [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) defines **how** it is built.
3. [docs/DEPLOY.md](docs/DEPLOY.md) defines how it is shipped and operated.
4. [MAINTENANCE.md](MAINTENANCE.md) defines scope limits and what gets
   declined.
5. [docs/IMPLEMENTATION.md](docs/IMPLEMENTATION.md) records progress, and
   holds the terms of a delegated run while one is in progress. It defines
   nothing about the product.

Sections marked _TBD_ are undecided. Do not fill them in by guessing, and do
not treat a plausible assumption as a decision. If a task depends on something
undecided, stop and ask, or open an issue.

In a delegated run (see
[CONTRIBUTING.md](CONTRIBUTING.md#ai-assisted-contributions)), record the
question and what you chose under "Questions for the owner" in
[docs/IMPLEMENTATION.md](docs/IMPLEMENTATION.md), and continue. A delegated
run does not supersede an accepted ADR and does not answer Deviates to a
rule. It records the question and takes a path that needs neither. Every ADR
it adds is listed in IMPLEMENTATION.md as waiting for the owner until the
owner has read it.

## Architecture rules

- **Read the rules before you change anything.** They are in the
  [Rules](docs/ARCHITECTURE.md#rules) section of the architecture document,
  with IDs that start `AR-`. Every rule marked Active applies to your change.
- **Check your pull request against them before you open or update it.**
  Follow the [check-rules skill](.agents/skills/check-rules/SKILL.md): it
  answers every active rule from the evidence in your diff, not from memory.
  `.claude/skills` is a symbolic link to `.agents/skills`; if it is a plain
  file in your checkout, read `.agents/skills/` directly.

## Working rules

- **Adding a provider or harness?** Start at the guide
  [Adding a provider or a harness](api/contract/providers/README.md)
  (PRD FR-084): it names every file to change and every check to run. The
  architecture is [ADR 0022](docs/adr/0022-providers-and-harnesses.md).
- **Follow the engineering practices.** They are in
  [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#engineering-practices):
  test-driven development first.
- **Do not invent requirements.** Propose them as a change to the PRD and let a
  maintainer accept them.
- **Use the PRD's terms.** The [Terms](docs/PRD.md#terms) table names the
  things Leverage is made of. Use those words, with those meanings, in
  documents, issues, pull requests, and code. Do not coin a synonym or reuse a
  term for something else; a new or changed term is a change to the PRD.
- **Verify before you claim.** Statements about how the project works must come
  from reading the current files, not from comments, older docs, or
  expectation. If something is unverified, say so. Run the checks below before
  reporting work as done.
- **Keep docs in step with reality.** A change that alters behavior,
  architecture, configuration, or deployment updates the matching document in
  the same pull request.
- **Never commit secrets.** No credentials, tokens, keys, or personal data, in
  code, docs, tests, fixtures, or commit messages. Use placeholders.
- **Stay in scope.** One purpose per pull request; rule AR-001 defines it.
- **Do not add a dependency or service without declaring it.** Rule AR-004
  says what to declare.
- **Security-sensitive findings go through [SECURITY.md](SECURITY.md)**, not
  public issues or pull requests.

## Workflow

- `main` is protected by a repository ruleset: direct pushes, force pushes,
  and deletion are rejected. Every change, including the maintainer's, lands
  through a pull request whose checks have passed. Do not try to work around
  the ruleset; if it blocks something legitimate, say so and stop.
- Branch from `main`, open a pull request, and fill in the template, including
  the architecture rules and AI assistance sections. `gh pr create` with
  `--body` or `--body-file` skips the template, so start the description from
  the template file yourself.
- In the AI assistance section, name the tool and what it did, and leave both
  boxes unticked: the person you work for ticks one after reading the change.
- Do not open a pull request that the person you work for has not asked for
  or seen. See "No unattended agents" in
  [CONTRIBUTING.md](CONTRIBUTING.md#ai-assisted-contributions). The one
  exception is a delegated run the maintainer started, described there.
- Pull request titles and commit messages follow
  [Conventional Commits](https://www.conventionalcommits.org/)
  (`docs:`, `feat:`, `fix:`, `chore:` …), written in the imperative, explaining
  why when it is not obvious. The pull request title is checked automatically.
- Reference requirement IDs from the PRD (`FR-001`, `NFR-001`) in commits and
  pull requests that implement them.
- Record a user-visible change as a file of its own in `changelog.d/`
  (format in [changelog.d/README.md](changelog.d/README.md)), not as an
  edit of the `Unreleased` section of [CHANGELOG.md](CHANGELOG.md): the
  fragments never conflict between parallel pull requests, and a release
  folds them in with `scripts/changelog.py --release`.
- Disclose AI assistance: commits authored with an agent carry a
  `Co-Authored-By` trailer naming it. An agent adds the trailer itself
  when its tool does not, on every commit, including documentation and
  follow-up commits, and checks before it pushes that
  `git log --no-merges --format='%h %(trailers:key=Co-Authored-By,valueonly)' origin/main..HEAD`
  shows a trailer on each line. A human remains responsible for every
  change that is merged. The full policy is in
  [CONTRIBUTING.md](CONTRIBUTING.md#ai-assisted-contributions).

## Checks

These commands cover the pull request checks and the additional checks
in full CI. Run them locally before reporting work as done. The workflow
map above describes when GitHub runs each suite.

```bash
npx --yes markdownlint-cli2@0.24.2 "**/*.md"               # Markdown lint, CI's version
lychee --offline --include-fragments './**/*.md'     # links between files
python3 scripts/check_prd_ids.py                     # PRD requirement IDs
python3 scripts/check_rules.py                       # architecture rules
python3 scripts/test_check_rules.py                  # self-test of that check
python3 -I scripts/changelog.py --check --base origin/main  # changelog.d/ fragments, no direct Unreleased edit
python3 -I scripts/test_changelog.py                 # self-test of that script
python3 scripts/check_imports.py                     # dependency directions
python3 scripts/test_check_imports.py                # self-test of that check
python3 -I scripts/test_code_graph.py                # self-test of the local code graph and MCP server
python3 scripts/check_registry.py                    # PRD lists vs the registry
python3 scripts/test_check_registry.py               # self-test of that check
python3 -I scripts/check_provider_ids.py             # provider IDs in the contract, provider names in code
python3 -I scripts/test_check_provider_ids.py        # self-test of that check
python3 -I scripts/check_provider_hosts.py           # no provider host outside the descriptors, their copies, tests and docs
python3 -I scripts/test_check_provider_hosts.py      # self-test of that check
python3 -I scripts/check_image_secrets.py            # secret shapes in tracked images' bytes and metadata (pixels are not read)
python3 -I scripts/test_check_image_secrets.py       # self-test of that check
python3 scripts/check_contract_tables.py             # PRD tables vs the contract
python3 scripts/test_check_contract_tables.py        # self-test of that check
python3 -I scripts/generate_swift_contract.py --check  # Swift copy of the contract is current
python3 -I scripts/test_generate_swift_contract.py   # self-test of the generator
python3 -I scripts/check_model_catalog.py            # model catalog and its use agree
python3 -I scripts/test_check_model_catalog.py       # self-test of the catalog check
python3 -I scripts/test_made_up_provider_check.py    # the data-only claim, quick (copy, add a provider, regenerate, check)
python3 -I scripts/test_refresh_models.py            # self-test of the maintainer's snapshot refresh
python3 -I scripts/test_beta_runtime_cutover.py       # crash recovery and fencing for an installed beta
python3 -I scripts/test_app_compose.py               # self-test of the bundle's compose file
python3 -I scripts/test_secret_scan.py               # self-test of the secret scan
python3 -I scripts/test_make_env.py                  # the .env generator, and the example's empty secrets
python3 -I scripts/check_reply_fixtures.py           # reply files hold no account detail
python3 -I scripts/test_capture_reader_reply.py      # capture guard and scrub self-test
python3 -I scripts/test_check_reply_fixtures.py      # self-test of that check
python3 -I scripts/check_migration_versions.py --base origin/main  # unique versions; the branch adds only above main and keeps its files
python3 -I scripts/test_check_migration_versions.py  # self-test of that check
python3 -I scripts/test_swift_test_complete.py      # self-test of the check that a swift test run ran every test
python3 -I scripts/check_home_paths.py               # no tracked file names a home folder
python3 -I scripts/test_ci_code_changed.py           # self-test of CI's docs-only decision
python3 -I scripts/test_ci_workflows.py              # PR and main workflow coverage
python3 -I scripts/test_check_home_paths.py          # self-test of that check
python3 -I scripts/test_e2e_core_loop.py             # the end-to-end script's plumbing, CI's steps
python3 -I scripts/test_speed_report.py              # self-test of the speed report
python3 -I scripts/test_real_gemini_through_app.py   # the real Gemini check's refusals
python3 -I scripts/test_real_provider_run.py         # the developer check, with stand-in tools
python3 -I scripts/test_real_harness_facts.py        # the harness facts check, with stand-in tools
python3 -I mac/Tests/StandIns/test_provider_tool.py  # self-test of the stand-in tools
python3 -I scripts/check_evals.py                    # both suites' cases, results and registry list
python3 -I scripts/test_check_evals.py               # self-test of that check
python3 -I scripts/test_eval_score.py                # self-test of the eval scorer
bash scripts/test_eval_rule.sh                       # the eval script's refusals and plumbing, stand-in tools
bash scripts/test_real_rule_check.sh                 # the real rule check's refusals and plumbing
bash scripts/test_real_mention_isolation_check.sh    # the isolated invocation guard, using stand-ins
bash scripts/test_real_mcp_run.sh                    # the MCP check against stand-ins
bash scripts/test_real_approval_check.sh             # the approval check against stand-ins
node --test docs/subscription/preview/mock-billing.test.cjs  # the subscription preview's mock model
node --test scripts/test_marketing_demo.mjs          # the marketing page and its demo (needs Node)
node --test infra/hosted-apps/test_viewer_function.mjs  # the CloudFront viewer function, from service.yaml
python3 -I scripts/test_hosted_apps_cost_model.py     # the Hosted apps cost model, its bars and its document
node --test accounts/test/javascript/admin_confirm_email_test.mjs  # the admin Delete confirmation's typed-email guard
python3 -I infra/hosted-apps/test_templates.py       # what CloudFormation refuses in the Hosted apps templates
python3 -I infra/hosted-apps/test_check_guardrails.py  # check-guardrails.sh against a stand-in aws
python3 -I infra/accounts/test_templates.py          # the account service's alarms and HTTP redirect
python3 -I infra/accounts/test_release.py            # accounts image and change set verification
python3 -I scripts/test_require_main_ci.py           # exact main CI and Docs push results
bash scripts/test_deploy_marketing_page.sh           # the marketing deployment script, against stand-ins
bash scripts/test_check_release_bundle_access.sh    # public bundle access settings, against stand-in bundles
python3 -I scripts/test_mac_release_channel.py       # the release channel and the withdrawal drill's catalogs
python3 -I scripts/test_source_revision.py           # mainline source revision and legacy builds
python3 -I scripts/test_sparkle_appcast.py           # appcast contract and atomic signing
python3 -I scripts/test_deploy_mac_beta.py           # signing, retry and promotion against stand-ins
python3 -I scripts/test_make_sbom.py                 # the release SBOM, byte for byte, and the beta release's SBOM steps
node --test scripts/test_beta_download.mjs           # the website's Download buttons follow those catalogs
```

On a Mac, build the public variant with `LEVERAGE_PUBLIC_RELEASE=1` and
run `python3 -I scripts/test_sparkle_signing.py --sparkle-bin
mac/.build/artifacts/sparkle/Sparkle/bin`. This signs a disposable
installer and appcast with the pinned tools. When building in a Swift
scratch folder, use its `artifacts/sparkle/Sparkle/bin` directory.

After changing anything under `api/contract/registry.json` or the
interface schema's enums, run `python3 scripts/generate_swift_contract.py`
and commit the regenerated `mac/Sources/LeverageKit/Generated/Contract.swift`.

Full CI runs on every push to `main`. To test a branch with the same
suites before merge, run `gh workflow run ci.yml --ref <branch>`.
Releases require successful push runs for the selected main commit.

With a base commit and a description file, `check_rules.py` also checks a
pull request:
`python3 scripts/check_rules.py --base origin/main --body-file <file>`.
The two options only work together.

If a tool is not installed, say which check you could not run instead of
claiming it passed.

## GitHub Actions

Workflows in `.github/workflows/` follow these rules. Keep to them when adding
or changing one:

- Set `permissions:` explicitly, and grant the least that works. The default
  is `contents: read`.
- Pin every third-party action to a full commit SHA, with the version in a
  trailing comment. Never pin to a tag or branch. Dependabot proposes the
  updates, and the "Rules compliance" check fails on an unpinned action.
- Never use the `pull_request_target` trigger.
- Pass untrusted values (titles, branch names, issue text) to scripts through
  `env:`, never by interpolating `${{ … }}` into a `run:` script.

## Build, test, and run

Run these before reporting work as done. Ruby is never run on the Mac
itself: every Ruby and Rails command runs in the `api` container. Run them
from the repository root unless a line says otherwise.

Once, to configure (it makes `.env` from `.env.example`, with random
secrets of its own, and never writes over one that is there; the
end-to-end scripts run it too when there is no `.env`):

```bash
python3 -I scripts/make_env.py
```

The API (`api/`):

```bash
docker compose build api                             # build the API image
docker compose run --rm api bin/rails test           # tests, against PostgreSQL
docker compose run --rm api bin/rails test test/performance/directing_reads.rb  # 100 reads each with 50 agents and 10,000 tasks
docker compose run --rm api bin/rails zeitwerk:check # autoloading
docker compose run --rm -e SEED=1 -e WALKS=1000 api bin/rails test test/engine/step_partition_test.rb  # 1000 random walks
docker compose run --rm --no-deps api bin/rubocop    # style
docker compose up -d                                 # run the API, the sweep, the database and the daily backup (into ./backups)
curl -s http://127.0.0.1:3000/v1/health              # check it answers
docker compose exec -T api bin/rails leverage:verify_log  # replay every workspace's log
docker compose exec -T api bin/rails leverage:recovery_times  # every recovery time
docker compose exec -T api bin/rails leverage:rule_timing  # each rule's runs and times
docker compose down                                  # stop; the data is kept
```

`API_PORT` in `.env` moves the API off port 3000 when that port is taken;
use the same port in the `curl` line. An automated `up` adds
`-f compose.yaml -f compose.test.yaml`, so that Docker picks the port, and
reads it with `docker compose -f compose.yaml -f compose.test.yaml port api
3000`.

The contract tests need no database. While you change the code, run them
from your checkout through a bind mount, without rebuilding the image:

```bash
docker compose run --rm --no-deps --entrypoint "" -v "$PWD/api:/rails" api bin/contract_test
```

When several checkouts (git worktrees) of this repository, or several
agents in one checkout, run containers at once, export
`COMPOSE_PROJECT_NAME` and `API_IMAGE_TAG` with a value of their own in
each, so that each has its own containers, image tag and database volume.

The Mac side (`mac/`):

```bash
cd mac
swift build                                          # build every target
swift test                                           # tests
```

`LEVERAGE_ONLY=<lane>` builds and tests one lane of the package: `kit`,
`runner`, `helper`, `services`, `app`, `mcp` or `e2e`. CI builds the
`e2e` lane on Linux, including the MCP server.
When several agents work at once, each builds its own lane in its own
`--scratch-path`, so that a half-written file in one lane never stops
another from compiling.

On a slow machine, such as GitHub's three-core macOS runner, run the tests
one at a time and with more patience, as CI does:

```bash
LEVERAGE_TEST_PATIENCE=4 swift test --no-parallel
```

`LEVERAGE_TEST_PATIENCE` multiplies only the waits for something that must
happen, the ceilings a stand-in or a fake has to answer within, and the
suites' time limits; a limit whose shortness a test checks is never
multiplied. Unset, it is 1.

A test process can leave with status 0 before the run ends, with no
failure and no summary, so the Swift job in CI runs each of its
`swift test` steps through `scripts/swift_test_complete.py`. It fails the
run unless Swift Testing's event stream ends the run and ends every test
it planned to run. Run a lane
through it the same way, from the repository root, with
`--package-path mac` and the arguments `swift test` would take:

```bash
LEVERAGE_ONLY=app LEVERAGE_TEST_PATIENCE=4 python3 -I scripts/swift_test_complete.py --package-path mac --no-parallel
```

The whole product, from the repository root (Docker and Swift, nothing
else):

```bash
scripts/e2e_core_loop.sh                             # 15 cases including mentions over HTTP, MCP and four app-run seats, and a delegated claim
scripts/e2e_workspace_export_erasure.sh              # Mac only: erase content and inspect both real export files
scripts/e2e_workspace_export_erasure.sh --saved-view-refresh  # Mac only: time the saved list and count on the local API
scripts/e2e_workspace_export_erasure.sh --floor-refresh  # Mac only: time a claim and a connection boundary on the Agents floor
scripts/e2e_handoff.sh                               # nine interrupted runs and a restart case, one compose project each
scripts/e2e_rule_checks.sh                           # eleven runs, one compose project each
scripts/e2e_questions_approvals.sh                   # nine runs with stand-ins, including MCP
scripts/e2e_credentials.sh                          # three stand-in Credentials cases
scripts/e2e_tokens.sh                                # seven stand-in cases of tokens that carry out work
scripts/restore_drill.sh                             # back up, empty the cluster, restore, replay
python3 -I scripts/made_up_provider_check.py         # a made-up provider by data alone: build the runner lane, run its suites
scripts/speed_run.sh                                 # 50 seats for 120 s; prints the speed table
scripts/build_app.sh && scripts/smoke_app.sh         # build dist/Leverage.app, open it, check its server
```

Each starts a compose project of its own and removes it, also on failure.
`e2e_handoff.sh` and `restore_drill.sh` also make a backup folder of their
own (mode 1777, sticky) under `TMPDIR`; they use the image `API_IMAGE_TAG` names
when it is set. Anything else that starts the `backup` service, or runs
`bin/backup` or `bin/restore`, exports `LEVERAGE_BACKUP_DIR` to a folder of
its own first, so that nothing writes into the checkout's `./backups`.
`smoke_app.sh` uses a support folder and a compose project of its own
(`leverage-smoke-<pid>`), sets `LEVERAGE_NOTIFICATIONS=off` and
`LEVERAGE_TOKEN_STORE=memory`, signs up a made-up owner (the
backup dumps no database without a workspace) and waits for the first
dump. No automated test calls a real provider: the
tests find the providers' tools only through `LEVERAGE_TOOL_DIR`, on the
stand-ins. `scripts/real_gemini_through_app.sh` runs only with
`LEVERAGE_REAL_PROVIDER=gemini` and never in CI.

A developer check with a real tool already signed in on the Mac, never in
CI, run only by the maintainer or the managing agent of a delegated run:

```bash
LEVERAGE_REAL_PROVIDER=claude scripts/real_provider_run.sh claude   # or codex, gemini, grok
```

It sends one build prompt through the runner's tool driver and proves the
driver's flags only. Its self-test runs in the `e2e` job with stand-in
tools.

The eval suites and the real developer checks reach real tools too, and
are run only by the maintainer or the managing agent of a delegated run,
never in CI, each with its switch set by hand (`LEVERAGE_EVAL_REAL=1`,
`LEVERAGE_REAL_PROVIDER`, with `LEVERAGE_REAL_MCP=1` for the MCP check):

```bash
LEVERAGE_EVAL=specific-details LEVERAGE_EVAL_REAL=1 scripts/eval_rule.sh specific-details
LEVERAGE_EVAL=approves-actions LEVERAGE_EVAL_REAL=1 scripts/eval_rule.sh approves-actions
LEVERAGE_REAL_MCP=1 LEVERAGE_REAL_PROVIDER=claude scripts/real_mcp_run.sh claude
LEVERAGE_REAL_PROVIDER=claude scripts/real_approval_check.sh claude   # or codex, gemini, grok
LEVERAGE_REAL_PROVIDER=claude scripts/real_rule_check.sh claude   # or codex, gemini, grok; gemini --through-app
LEVERAGE_REAL_PROVIDER=claude scripts/real_harness_facts.sh claude    # can_run_commands, can_act, can_review
```

The harness facts check runs a build, an approved action that stays in its
work folder, and a review with the arguments a seat's run gives the tool,
prints each fact with its evidence, and never edits a descriptor. It
refuses when the Claude Code settings it loads have hooks or added
folders, and reports a fact that needs the shell as not attributable when
they could grant the shell.

No other agent sets these switches. Against the stand-ins, with
`LEVERAGE_TOOL_DIR` on a copy of `mac/Tests/StandIns/bin` and the switch
unset, anyone may run the offline self-tests above. The eval script with a
stand-in tool directory also takes `--out <folder>`.
How to run and operate it all is in [docs/DEPLOY.md](docs/DEPLOY.md).

## Documentation style

- Markdown, wrapped at about 80 columns, one sentence of purpose at the top of
  every document.
- Write what is true now. Plans go in the PRD or in issues.
- Prefer a short, correct document to a long, speculative one.
