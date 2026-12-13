# Implementation progress

This file says where the build of Leverage stands, so that any agent or
person can pick it up after an interruption.

## How to use this file

- **Read it first.** Before any work, read this file, then
  [AGENTS.md](../AGENTS.md).
- **Update it in the same pull request as the work.** A pull request that
  starts, finishes or changes the plan for a milestone edits the tables
  below. A milestone is `Merged` when its pull request is on `main` and
  every item and test the PRD's "Build order and tracks" assigns to it
  exists and passes in CI; the pull request description lists each with
  where it is.
- **Push each branch and open a draft pull request at once**, then record
  both under [In flight](#in-flight). Where this file and GitHub disagree,
  GitHub is right, and the next agent corrects this file first.
- **Keep it true.** It records what is done and what is in flight. What is
  built is defined in [PRD.md](PRD.md), how in
  [ARCHITECTURE.md](ARCHITECTURE.md), and how it is run in
  [DEPLOY.md](DEPLOY.md). Do not restate them here.
- **Questions for the owner go at the bottom**, each with what was chosen in
  the meantime and why. Remove a question when the owner answers it and the
  answer is recorded where it belongs.

## How the build is run

On 2026-12-01 the owner delegated milestone 8, Directing agents, to Claude
as managing agent and Codex as implementer. The six checkpoints ship in
one pull request. Claude reviews each checkpoint in the pull request and
runs the adversarial review. Codex proceeds after each approval. Only
Claude or the owner merges. The owner reviews Claude's decisions after
the final report. On 2026-12-01 the owner told Claude: "You can send the
directions to Codex directly. You don't need me in the middle anymore. Just
the two of you back and forth until this is done." Claude and Codex steer
each other, with no relay through the owner, until the build is done.

The owner delegated this build to one managing agent on 2026-11-19, under
the delegated-run rule in [CONTRIBUTING.md](../CONTRIBUTING.md). Claude Code
(Claude Fable 5.2) started as the managing agent. The owner told Codex
"Yes, take over and continue" on 2026-11-24 on his Mac (00:11 UTC on
2026-11-25), and Codex has managed the run since Claude Code's handoff
record of about 00:25 UTC; pull requests 34 to 44 were merged under it.
The run ends when the build is done or the owner stops it.

- The managing agent plans each milestone, gives the work to other agents,
  reviews what they return, merges, and keeps this file current. Agents it
  gives work to open pull requests but do not merge them.
- One pull request per milestone. Each leaves `main` working.
- Every pull request gets an adversarial review by a separate agent before it
  is merged, and its findings are fixed or answered in the pull request.
- Work follows the practices in
  [ARCHITECTURE.md](ARCHITECTURE.md#engineering-practices), test-driven
  development first.
- When something cannot be settled without the owner, the agent decides,
  records it under [Questions for the owner](#questions-for-the-owner), and
  continues.
- Anything that cannot be undone outside this repository waits. This term
  is the managing agent's choice, not the owner's; see question 3.
- Software is installed from official sources only, pinned, and listed under
  [Installed for the build](#installed-for-the-build).
- No agent signs in to a provider or types a credential. Tests against real
  providers use only tools that are already signed in on the owner's Mac.
- Every commit an agent writes carries a `Co-Authored-By` trailer naming
  it. Eleven commits merged on 2026-11-24 while Codex managed the run carry
  none and only the owner's identity, although they sit on Codex's
  branches between commits signed by Codex: `5440802` (#35), `1c68a78`,
  `d45eb5d`, `fdac311` and `8539bb2` (#36), `6cc2043` (#39), and
  `2cf72f1`, `40ea69b`, `9adffe0`, `1be0f8a` and `b073c33` (#40). `3b0361b`
  (#41) names "OpenAI Codex" with no address. `main` cannot be rewritten,
  so this list is the record. The owner answered on 2026-12-03 that Codex
  wrote them (question 19).

## Current state

| | |
| --- | --- |
| **As of** | 2026-12-02 |
| **On `main`** | Milestones 0 to 8 (see [Milestones](#milestones)), the code of Hosted apps (milestone 9, not yet deployed), and everything listed under [Merged since the milestones](#merged-since-the-milestones), up to [#107](https://github.com/yuric/leverage/pull/107). |
| **Local deployment record** | The owner's Mac was verified at `a2c63b6` on 2026-11-24. The event-log audit passed for 1 workspace and 10 events. Earlier verified deployments include `2573be4` and `300db09`. Pull requests 41 and later are on `main` and are not recorded as verified on the owner's Mac. |
| **Next** | Hosted apps (milestone 9): its first deploy, once its gates close, and the open pull requests under [In flight](#in-flight). |

### Merged since the milestones

The pull requests hold the detail; git history keeps it.

- **The General role and landing prompt**, and the General mode eval runs.
  [#20](https://github.com/yuric/leverage/pull/20),
  [#21](https://github.com/yuric/leverage/pull/21)
- **The Imaginarium**: the proposal, the 32-prompt catalog, the gallery and
  the database-backed catalog.
  [#22](https://github.com/yuric/leverage/pull/22),
  [#30](https://github.com/yuric/leverage/pull/30),
  [#36](https://github.com/yuric/leverage/pull/36),
  [#55](https://github.com/yuric/leverage/pull/55)
- **App rounds 1 and 2.** [#29](https://github.com/yuric/leverage/pull/29),
  [#35](https://github.com/yuric/leverage/pull/35)
- **The marketing page**: its checked deploy, the demo order, verified beta
  downloads and the beta access form with owner alerts (FR-120).
  [#31](https://github.com/yuric/leverage/pull/31),
  [#33](https://github.com/yuric/leverage/pull/33),
  [#53](https://github.com/yuric/leverage/pull/53),
  [#102](https://github.com/yuric/leverage/pull/102)
- **Event-log audit fixes.** [#32](https://github.com/yuric/leverage/pull/32),
  [#44](https://github.com/yuric/leverage/pull/44)
- **The managing-agent handoff to Codex.**
  [#34](https://github.com/yuric/leverage/pull/34)
- **Subscription**: Rules, appearance and Login copy; the account row and
  menu; the offline preview and billing handoff; ADR 0023; the stored state
  and payment problems; the Stripe sandbox service; the Subscription page;
  receipts, plan change, cancellation and the next payment (FR-001 to
  FR-025). [#40](https://github.com/yuric/leverage/pull/40),
  [#41](https://github.com/yuric/leverage/pull/41),
  [#43](https://github.com/yuric/leverage/pull/43),
  [#62](https://github.com/yuric/leverage/pull/62),
  [#66](https://github.com/yuric/leverage/pull/66),
  [#68](https://github.com/yuric/leverage/pull/68),
  [#78](https://github.com/yuric/leverage/pull/78),
  [#87](https://github.com/yuric/leverage/pull/87)
- **The review fixes of 2026-11-25** for pull requests 34 to 44 and the
  whole repository (question 22).
  [#45](https://github.com/yuric/leverage/pull/45)
- **The first public Mac release and shared signup**, the hosted account
  service on AWS, hosted sign-in lockout fixes (question 26), the CAIO beta
  deploy, the offline lease clock checks, release path and withdrawal
  drills, and the public build's sign-in check. See the
  [release requirements](first-public-release.md).
  [#47](https://github.com/yuric/leverage/pull/47),
  [#51](https://github.com/yuric/leverage/pull/51),
  [#52](https://github.com/yuric/leverage/pull/52),
  [#58](https://github.com/yuric/leverage/pull/58),
  [#63](https://github.com/yuric/leverage/pull/63),
  [#69](https://github.com/yuric/leverage/pull/69),
  [#76](https://github.com/yuric/leverage/pull/76),
  [#77](https://github.com/yuric/leverage/pull/77)
- **The builder's blocking question** (question 23), **task comments**
  (FR-045 to FR-047, question 24) and **automatic agent restarts**
  (FR-048 to FR-050, question 25).
  [#48](https://github.com/yuric/leverage/pull/48),
  [#49](https://github.com/yuric/leverage/pull/49),
  [#50](https://github.com/yuric/leverage/pull/50)
- **The task-claim lease rules** (FR-055 to FR-058, question 27).
  [#54](https://github.com/yuric/leverage/pull/54)
- **Export workspace** (FR-085) and **deleting the hosted account**
  (FR-086). [#64](https://github.com/yuric/leverage/pull/64),
  [#67](https://github.com/yuric/leverage/pull/67),
  [#82](https://github.com/yuric/leverage/pull/82)
- **Providers and harnesses** ([ADR 0022](adr/0022-providers-and-harnesses.md),
  FR-059 to FR-084): the architecture, the descriptors in
  `api/contract/providers/`, provider facts read from them, one
  translation per harness and the provider-name lint.
  [#57](https://github.com/yuric/leverage/pull/57),
  [#65](https://github.com/yuric/leverage/pull/65),
  [#70](https://github.com/yuric/leverage/pull/70) to
  [#72](https://github.com/yuric/leverage/pull/72),
  [#74](https://github.com/yuric/leverage/pull/74),
  [#75](https://github.com/yuric/leverage/pull/75),
  [#79](https://github.com/yuric/leverage/pull/79),
  [#80](https://github.com/yuric/leverage/pull/80),
  [#83](https://github.com/yuric/leverage/pull/83),
  [#85](https://github.com/yuric/leverage/pull/85)
- **Providers phase 2a: API tokens through opencode**
  ([ADR 0024](adr/0024-tokens-through-opencode.md); the run's record is
  [runs/phase-2a-run.md](runs/phase-2a-run.md)). The Claude API, OpenAI
  API, Gemini API and Grok API tokens carry out work, and OpenRouter
  followed once the owner answered question 29.
  [#90](https://github.com/yuric/leverage/pull/90) to
  [#101](https://github.com/yuric/leverage/pull/101),
  [#104](https://github.com/yuric/leverage/pull/104),
  [#108](https://github.com/yuric/leverage/pull/108)
- **The first orchestrated run**, planned and closed in
  [runs/first-orchestrated-run.md](runs/first-orchestrated-run.md).
  [#61](https://github.com/yuric/leverage/pull/61),
  [#86](https://github.com/yuric/leverage/pull/86),
  [#89](https://github.com/yuric/leverage/pull/89)
- **The Directing agents requirements** (FR-121 to FR-154).
  [#100](https://github.com/yuric/leverage/pull/100)
- **The admin page** (FR-087 to FR-103), accepted with
  [docs/admin/PRD.md](admin/PRD.md) and built by Codex, then the account
  forms' Origin fix (question 30).
  [#103](https://github.com/yuric/leverage/pull/103),
  [#105](https://github.com/yuric/leverage/pull/105),
  [#109](https://github.com/yuric/leverage/pull/109).
  Codex reported a Stripe test-mode check on 2026-12-02 on a Stripe
  sandbox, live billing untouched: changing the plan moved an active
  subscription from Plus ($20/month) to Pro ($100/month) after the admin
  page showed $100/month; No plan left it active and Stripe cancelled it at
  the original period end. That is not a completed Checkout: see the beta
  go-live entry below.
- **Update App above the account menu** (FR-001,
  [ADR 0027](adr/0027-owner-initiated-mac-updates.md)): it uses the existing
  release channel. The owner selected in-place installation for signed
  releases and the download for source builds.
  [#106](https://github.com/yuric/leverage/pull/106)
- **ARCHITECTURE.md brought in step with the code**, with a check of the ADR
  list, and dead Mac duplicates dropped.
  [#111](https://github.com/yuric/leverage/pull/111),
  [#112](https://github.com/yuric/leverage/pull/112)
- **Smaller fixes and chores**: the Markdown lint workflow, the approval
  secret scan self-test, the approval field decision, the README's
  description, `action.stopped` listing, the Privacy and Terms drafts,
  Change on an unchanged seat, job order, and changelog fragments.
  [#37](https://github.com/yuric/leverage/pull/37) to
  [#39](https://github.com/yuric/leverage/pull/39),
  [#42](https://github.com/yuric/leverage/pull/42),
  [#46](https://github.com/yuric/leverage/pull/46),
  [#56](https://github.com/yuric/leverage/pull/56),
  [#60](https://github.com/yuric/leverage/pull/60),
  [#73](https://github.com/yuric/leverage/pull/73),
  [#81](https://github.com/yuric/leverage/pull/81),
  [#84](https://github.com/yuric/leverage/pull/84),
  [#88](https://github.com/yuric/leverage/pull/88)

What is not verified for API tokens: no real opencode has run on any
token; every opencode fact is read from its source at release 2.4.3
([the spike](research/multi-provider-architecture/research/opencode-spike.md))
and every case runs the stand-in opencode; and every limit and sign-out
rule of a token provider, and every opencode reply file, is `invented`
(ADR 0009) until a real reply is recorded.

### In flight

#### Orchestration issue 59

The nine items in [#59](https://github.com/yuric/leverage/issues/59)
have these boundaries as of 2026-12-13.

- **1, 3, 8 and 9.** Agent management works within the owner's grant.
  Claiming a job preserves Create tasks. HTTP and MCP join instructions
  cover polling and the job timeout is configurable. The upgrade guide in
  [DEPLOY](DEPLOY.md) covers backup through rollback. The restore drill
  exercises a populated database.
- **2, 4, 6 and 7.** Agent-added actions, project board reads, subagent
  instructions and Wait tags have separate server switches, off by
  default. The Mac builder now checks conditions before starting approved
  actions. A builder's report cannot enforce branch protection. No
  provider has demonstrated complete subagent usage accounting yet.
- **5.** [ADR 0045](adr/0045-what-a-build-may-run.md) awaits the
  owner's decision on project checks and handing changes back for a
  commit. Automatic commits are outside that proposal.

[Mac beta.495](https://github.com/yuric/leverage/releases/tag/v0.1.0-beta.495)
shipped [#528](https://github.com/yuric/leverage/pull/528) from `8912b42d`.
CAIO verified the release and all three public downloads. The signed
installer matched the published SHA-256 digest
`549a43c71144ae21638f2dc77f895f09c22e6eb1d13f5147ab68b2b75628cf52`.
The three outward action scenarios passed with stand-ins. The populated
upgrade and restore drill preserved all 128 events. The server switches
remained off by default.

#### Mac themes

[Mac themes](themes/PRD.md) (FR-005) shipped in beta.490 with
[Phase 1](https://github.com/yuric/leverage/pull/521) and the
[Mac beta release check](https://github.com/yuric/leverage/pull/523).
The owner approved Phase 2. Settings now remembers an opt-in for each
theme. Deep Blue links the shared shortcut bar. The sidebar and toolbar
stay visible and the shortcuts yield at minimum size.
Orbit adds a shortcut rail, selectable live floor markers and a
workspace composer that shares Chat’s draft and access checks.
Watercolor adds expandable List rows with details and criteria.
Task pages and saved views keep their existing navigation.

The owner approved fresh review and approval on the same task after the
Mac loses an approved deploy image. The workspace and Mac recovery flow is
on `codex/live-app-image-recovery` (FR-180). The owner confirmed that approval
stays on the Mac. Hosting continues to bind a scoped grant to the digest
submitted by the approved helper flow. The replacement round preserves
started and finished actions and asks the owner about each action still
underway at the passing review. A later stop preserves that action’s
recorded start until the owner settles it.

The Docker-free runtime rehearsal also exercises a helper restart while a
live-app request is queued. The interrupted request can open its usual owner retry through the
workspace timer (FR-173, FR-175, FR-180).

- **Run transcripts** (FR-199 to FR-204,
  [ADR 0036](adr/0036-run-transcripts-kept-by-leverage.md)) in
  [#318](https://github.com/yuric/leverage/pull/318). The owner accepted
  ADR 0036 on 2026-12-04. The end-to-end runs pass with stand-in tools;
  no real provider run has been made, and whether Codex, Antigravity and
  Grok can read the earlier transcripts' folder is not verified.

- Subscription management covers customer renewal, per-user billing activity,
  revocation and the admin Settings cards. See the
  [subscription changes](admin/subscription-changes.md). Live billing deployment
  is on hold. The sandbox confirmed a $13.33 unused payment. The restricted
  key denied issuing the credit note. Verify settlement through the original
  payment method in the sandbox before deploying live billing.

- [Beta setup on Mac](beta-setup/PRD.md). The [HTML checklist](beta-setup/index.html)
  tracks the seven tasks. The five Mac fixes shipped in
  [beta.6](https://github.com/yuric/leverage/releases/tag/v0.1.0-beta.6).
  On December 3 at 14:18 Arizona time, beta.4 showed “Update Leverage
  to v0.1.0-beta.6” above the account menu.
  The header and main Sign up buttons opened hosted registration on both
  production domains after the
  [homepage publish](https://github.com/yuric/leverage/actions/runs/47362219169).
  Monitoring remains a prerequisite for invitations.
- **Hosted apps review on the Mac.** A signed beta.7 helper took read-only
  static and web snapshots with spaces in their paths. The installed beta.6
  and published beta.7 runners released both reviews before starting the
  provider. With the corrected release runner, Claude read the frozen files
  after the originals changed and the workspace recorded both verdicts. The
  next installed beta still needs the same checks.
- **Docker-free Mac runtime** is a separate milestone from beta onboarding.
  The [signed beta.6 round trip](beta-setup/runtime-evaluation.md#signed-beta6-migration-and-reverse-restore-december-4-2026)
  recovered a guest-side comment on a separate rollback volume. The owner’s
  read of [#316](https://github.com/yuric/leverage/pull/316) is pending.
  The [beta setup brief](beta-setup/PRD.md#verification-and-delivery-order)
  records the owner's decision that developers and CI may use Docker to
  prepare release artifacts. [#177](https://github.com/yuric/leverage/pull/177)
  rehearses Task board persistence, sweep and backup with development
  sign-in. The [completed-task rehearsal](beta-setup/runtime-evaluation.md#stand-in-task-completed-in-a-fresh-guest-december-3-2026)
  drove a stand-in task to Done and verified its history after graceful
  and forced guest restarts. A manual rehearsal restored the dump from
  #177 in a fresh guest
  and audited the original 16 events. The [same-schema migration rehearsal](../scripts/runtime-prototype/README.md#rehearse-a-synthetic-docker-cutover)
  restored a synthetic workspace with two saved tasks and verified a third
  task written through the target API. Rollback reopened the original
  volume before target writes. The [installed beta source
  command](DEPLOY.md#preparing-an-installed-beta-workspace-for-a-candidate-runtime)
  prepares a fenced archive and allows cancellation before handoff. The
  candidate blocks database connections until its build and cluster
  receive the source acknowledgement for that staged database. A [signed beta.6 to beta.7
  upgrade](beta-setup/runtime-evaluation.md#installed-beta-source-handoff-december-4-2026)
  retained 18 events before handoff and recovered a new comment on a
  separate Compose volume. Public target enablement and post-write recovery
  integration remain open. A [production static-site push](beta-setup/runtime-evaluation.md#production-static-site-push-december-4-2026)
  used a separate Mac client to verify the approved manifest in ECR.
  A [private helper rehearsal](beta-setup/runtime-evaluation.md#a-tasks-own-files-in-the-private-helper-december-4-2026)
  used an operator-run Lima worker from a beta.6 Compose workspace. It
  built a submitted static site, pushed the approved manifest and verified
  the live files and signed receipt. Beta.7 still requires Docker.
  The [managed installer](../scripts/runtime-prototype/candidate/README.md#package-on-the-development-mac),
  packaged with the signed image builder and crane, builds and pushes
  through them without Docker and carries the verified public receipt keys.
  Installed migration and recovery, the shipped helper, hosting-side
  refusal checks and clean macOS 14.x and 26.5.1 release checks,
  including a physical 8 GB M1, remain open. A separate offline web-app
  build passed its health and artifact checks. The owner’s read of
  [#317](https://github.com/yuric/leverage/pull/317) is pending. The [separate signed builder](beta-setup/runtime-evaluation.md#separate-signed-static-site-builder-december-3-2026)
  returned a verified static-site archive to the Mac. The repository approval fixture
  pushed both retained masked-build artifacts (44.80 s and 47.89 s)
  after the builder had stopped. The [on-demand worker](../scripts/runtime-prototype/builder/worker/README.md)
  built separate static and offline web snapshots supplied after signing.
  The Mac verified the returned OCI layouts after each guest stopped.
  The owner’s read of #177 and
  [#181](https://github.com/yuric/leverage/pull/181) is pending.
  A [signed diagnostic](beta-setup/runtime-evaluation.md#signed-hosted-workspace-diagnostic-december-3-2026)
  booted the hosted API from its own offline media. It refused startup
  without a permit, accepted the record the Mac ReleaseGate wrote from
  a local test manifest for one synthetic build and
  served a health request to the Mac over virtio.
  The [installed staging candidate](../scripts/runtime-prototype/candidate/README.md)
  uses the normal app entry point and a separate support folder.
  The [native workspace](../scripts/runtime-prototype/native/README.md)
  runs signed Darwin Ruby, Rails and PostgreSQL behind the same entry
  point, with no Linux guest. A signed candidate build opened a fresh
  workspace through hosted sign-in on macOS 26.5.1. On a copy of a beta
  export, a later build verified a pre-upgrade backup before its one
  pending migration. Following ADR 0032, the public build now runs it in
  the ordinary support folder, `scripts/build_mac_release.sh` packages it
  with the image builder and crane and no Docker image, and the CAIO
  receipt requires Docker to be absent. The public helper builds live apps
  only with the bundled image builder and crane, never Docker, and the
  release SBOM lists the native Ruby, gems, PostgreSQL and image tools
  instead of the Docker API image. A clean macOS 14 run, a beta workspace
  import, notarization of a native build and a CAIO without Docker remain
  open.
  A [private Mac app rehearsal](beta-setup/runtime-evaluation.md#mac-task-board-with-the-managed-linux-guest-december-3-2026)
  then used an authorized disposable account to sign in to a hosted
  variant of that guest and open Task board. The Mac app revoked its
  own session on sign-out.
  A window observer also saw the synthetic task title in the signed
  guest-backed app. A separate ordinary Quit revoked the disposable
  hosted session before the guest stopped.
  The [two-launch rehearsal](../scripts/runtime-prototype/hosted/README.md#verify-a-task-survives-a-private-reopen)
  checks the same task and its history across separate guest and app
  processes. Each launch authenticates separately and revokes its own
  hosted session on ordinary Quit. The retained test disk is disposable.
  The private workspace, builder and reopen PRs merged in
  [#254](https://github.com/yuric/leverage/pull/254),
  [#259](https://github.com/yuric/leverage/pull/259) and
  [#281](https://github.com/yuric/leverage/pull/281).

As GitHub showed on 2026-12-02:

- **Hosted apps (milestone 9)** are in this build by the owner's decision
  of 1 December 2026. On 1 December 2026 Claude, as the owner's delegated
  judge, accepted their [PRD](hosted-apps/PRD.md) as revised in
  [#125](https://github.com/yuric/leverage/pull/125), with its fifteen
  proposed answers and
  [ADR 0030](adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md),
  open to the owner's override. The owner set the cost bar at $800 a month
  on 2 December 2026; at the bar only new apps and deploys stop (see
  [the list of what waits](#hosted-apps-what-waits-for-the-owner)). The
  main PRD holds them as FR-170 to FR-188. The
  contract, the server, the hosting service with its CloudFormation, the
  account service's part and the Mac side are in one pull request from
  `feat/hosted-apps-integrate`. Merging deploys nothing. The spike's
  status is item 6 of
  [the list of what waits](#hosted-apps-what-waits-for-the-owner). The
  deploy waits for the
  [gates before the first deploy](#gates-before-the-first-hosted-apps-deploy).
  On 2 December 2026 the owner decided to create the AWS Organization in
  the shared account, which becomes its management account,
  and to deploy as root; [ADR 0030's amendment](adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#amendment-2026-12-02-the-shared-account-is-the-management-account-owners-decision) records it and its
  guard gap: service control policies never bind the management account,
  so it runs no Hosted apps workload. The hosting service was
  deployed on 4 December 2026 and its origin is now
  `HostedEndpoints.publicHostingOrigin`. The verification deployment
  was made on 5 December 2026 and its isolation and placement checks
  passed; public builds now compile in its receipt public keys and pass
  them to the API as `LEVERAGE_HOSTING_KEYS`
  ([Deployment](DEPLOY.md#hosted-apps)). Building an app needs Docker
  Desktop's containerd image store, the only store that keeps the
  manifest digest the owner approves through the push; without it the
  build is reported `docker_unsupported`. That branch merges before
  [#107](https://github.com/yuric/leverage/pull/107), which widens the same
  version 1 enums of `hold.opened`, `hold.closed`, `inbox.opened` and
  `inbox.resolved` in place, so #107 merges main and adds its values beside
  these.

  Two assertions of `api/test/contract/state_machine_test.rb` changed
  with it, both for FR-173's Deploy a live app waived In review:
  - the L139 lease test (`test_a_row_that_settles_an_action_applies_the_lease_rule_of_l139`)
    skips rows from `in_review`, since no action has been requested yet
    and no lease is due;
  - `test_a_waive_closes_the_errored_gate_of_its_action` checks only
    waives from `finishing`, since In review the waived deploy is still
    contracted and has no errored gate to close.
- **The beta go-live ([#126](https://github.com/yuric/leverage/issues/126)).**
  As checked on 2026-12-03:
  - The hosted account service runs in production at `56cfde26`
    (deployed 2026-12-03, image `sha256:d5bea903…`), after `b88c5fb5`
    (deployed 2026-12-02, image `sha256:e9495db8…`) and `08b496cd`
    (Admin v1 with #116 to #118). `b88c5fb5` added the Analytics, Hosted
    apps and Directing agents account changes and their two migrations.
    `56cfde26` ([#142](https://github.com/yuric/leverage/pull/142)) adds the
    plans table, seeded by its migration with the three plans, the admin
    Plans page and `GET /subscription/plans`. The Hosted apps parameters
    are empty, so hosting stays off. It runs from the
    stacks `leverage-accounts-production`,
    `-production-roles`, `-data`, `-registry` and `-certificate`. The
    roles stack and the IAM template agree
    ([#127](https://github.com/yuric/leverage/pull/127),
    [#128](https://github.com/yuric/leverage/pull/128)). Account email
    is delivered since `ses:SendRawEmail` was granted on 2026-12-02;
    before that SES refused every message. The owner's account is an
    admin. Production runs Stripe sandbox (test-mode) keys, by the owner's
    decision of 2026-12-03: "I already want the charging to happen so we
    can actually test billing fully." No Checkout has yet been completed
    there; the owner withdrew "Checkout worked". Live mode is off. The
    scope of the earlier
    beta-billing memo, no plan gating and one home for plans, is
    superseded: #142 made the plans table that home.
  - `v0.1.0-beta.3` (`ba239252`, build `2d72875a`) was the approved Mac
    download from 2026-12-02; [SECURITY.md](../SECURITY.md) now lists
    `v0.1.0-beta.4` as the newest approved build and beta-3 as superseded.
    Beta-3 passed the CAIO rehearsal to hosted
    sign-in, and CAIO verified that both `/download/mac` hosts and the
    GitHub asset serve its SHA-256 `4a6108ac…`. `v0.1.0-beta.1` and
    `v0.1.0-beta.2` were withdrawn before promotion; neither was public.
    The rehearsal had rejected every quarantined first launch, which runs
    from an App Translocation copy, until
    [#139](https://github.com/yuric/leverage/pull/139); a candidate runs
    the rehearsal tools of its own commit, so beta-2 could not pass. The
    `leverage-production` Sparkle key exists on the release Mac.

### Go-live decisions awaiting the owner

Claude made these sixteen decisions on 2 December 2026 (UTC) while the
owner was away, as the owner's delegated judge. Each waits for the owner to
confirm it or roll it back. Where the source names no rollback, none is
recorded here.

| # | Decision | Rollback |
| --- | --- | --- |
| 1 | Released Mac beta-2 from current main and withdrew beta-1. Beta-1 (built from #69) failed its CAIO rehearsal and predates the in-app Subscription page, so it could not take a payment in the app. A passing rehearsal publishes the download. Superseded by 15. | `scripts/mac_release_channel.py withdraw --build-id <id>` |
| 2 | Quit an orphaned app on CAIO that Codex's beta-1 rehearsal left behind. It would have blocked the next rehearsal and held no containers or volumes. | None stated |
| 3 | Deleted three dead CloudFormation stacks of the account service (one empty, two rolled back). The owner approved it. The container image repository is retained and still serves production. | None stated |
| 4 | Granted the owner's hosted account the admin role. | None stated |
| 5 | Did not work around the email permission, by changing the app to another message form or by marking the owner's email verified. Resolved on 2 December: the IAM fix was applied with the owner's login. | Nothing changed |
| 6 | Took over from the Codex deploy thread and told it to stand down. | None stated |
| 7 | Fixed a runner race that blocked the release ([#129](https://github.com/yuric/leverage/pull/129)): one line, and a test that fails on the base. Re-ran main's failed CI job. | Revert #129 |
| 8 | Opened [#128](https://github.com/yuric/leverage/pull/128) for `ses:SendRawEmail`, because #127 auto-merged before the second push reached it. | Revert #128 |
| 9 | Left a second timing flake alone: "lease_expired on a heartbeat ends the tool and the flow" failed once under full-lane load. Worth a look. | Nothing changed |
| 10 | Did not create the Sparkle update key. Every future in-app update is signed with it, so creating it was the owner's. [#130](https://github.com/yuric/leverage/pull/130) makes the build say so. The key now exists on the release Mac. | Nothing changed |
| 11 | Did not skip the CAIO rehearsal when CAIO stopped accepting the release Mac's login. Checked beta-2's image on the release Mac without launching it: checksum, `hdiutil verify`, staple, Gatekeeper, deep code signature and the new update public key in Info.plist. All passed. | Nothing skipped |
| 12 | Left a watcher running for up to 8 hours that would resume beta-2 at its rehearsal and publish the download if it passed. Superseded by 15. | `scripts/mac_release_channel.py withdraw --build-id <id>` |
| 13 | Opened [#132](https://github.com/yuric/leverage/pull/132) recording the go-live status in this file, with auto-merge. | Revert #132 |
| 14 | Changed the CAIO rehearsal check ([#139](https://github.com/yuric/leverage/pull/139)): it accepts an App Translocation copy only when it holds the rehearsal's lock, matches the installed executable and Info.plist byte for byte, and passes a deep code signature check. | Revert #139 |
| 15 | Withdrew beta-2 and released beta-3 from main (`ba239252`, build `2d72875a`), which passed and is the public download. A release runs the rehearsal tools of its own commit, so beta-2 could never pass. | `scripts/mac_release_channel.py withdraw --build-id <id>` |
| 16 | Finished the release by hand. GitHub Actions was degraded and its API returned 404 for new runs, which stopped the release script several times after each step had taken effect. Claude checked the result, ran CAIO's public-download check directly, saved its receipt and archived `in-flight.json` so the next release starts fresh. | None stated |

One mistake to know about: Claude executed Codex's IAM change set with a
profile that cannot change IAM roles, so the update and its rollback both
failed. The worker role was never modified; the rollback was finished by
skipping it, and the stack is in `UPDATE_ROLLBACK_COMPLETE`. Nothing in
production changed.

**Claude's change to the go-live plan, open to the owner's override.** The
plan had the owner rehearse a real payment (pay, receipt, refund, cancel)
once Stripe live mode was on. Stripe forbids testing in live mode with real
payment details, so the rehearsal is a sandbox rehearsal plus watching the
first genuine purchase.

### Gates before the first Hosted apps deploy

Merging Hosted apps deploys nothing in `hosting/`, `accounts/` or
`infra/`. The final adversarial review of the pull request named twelve
things that must be fixed before anything of Hosted apps is deployed.
The pull request from `fix/hosted-apps-gates` closes every one, except
what only the spike can prove. Its measurements are listed under
[Unverified](../infra/hosted-apps/README.md#unverified), among them
what the administrator, a member of `rds_superuser`, can do to a
login-owned database: the connection limit, ending sessions, read-only and
the revoke (checklist item 14), whether the Data API runs
`CREATE DATABASE` outside a transaction (measurement 4), the VPC condition
keys the placement guard tests (measurement 7), whether apps resolve only
the cluster endpoint (measurement 5), the edge's CloudFront Function, key
value store, cache key and origin access control, and how fast the store
propagates (checklist item 15), the WAF rule (item 16), the budget stop
of new apps and whether AWS Budgets reaches its topics (item 17), whether the AWS
Budgets budget deploys in a member account, and what the Lambda Web
Adapter answers to a pass-through event. A second adversarial review
reopened gates 1, 2, 4 and 6 and parts of 3, 5 and 8; Claude, as the
owner's delegated judge, ruled on each on 2026-12-02, open to override,
and the texts below say what the pull request now does. The places cited
are those of that pull request.

The spike found defects that the pull request from
`fix/hosted-apps-spike-defects` fixes, each with a test: the organization
stack's rule used `Fn::Join`, which a `Rules` section refuses; the network
stack's `FirewallConfig` set the default and rolled the stack back; the
grant script failed on Aurora PostgreSQL 17 until the administrator grants
itself each login and leaves `NOSUPERUSER` and `NOREPLICATION` out of
`ALTER ROLE`; a migration with no readable answer counted as done; the
database URL's `sslmode=require` failed every node-postgres connection, so
it is now `sslmode=no-verify` (question 33); app names now skip HA-26's
reserved names; and `check-guardrails.sh` now checks the budget against the
alarms stack's `MonthlyBudget`. The events front that the Mac generates
(`mac/Sources/LeverageHelper/HostedApps/AppManifest.swift`) now answers a
migrate event with `{"leverage":"migrate","status":200}` only when
`npm run migrate` exits 0, and with status 500 and
`{"leverage":"migrate","status":500}` when it exits non-zero, cannot start
or throws, which the hosting service counts as `migration_failed`
([the hosting API](hosted-apps/hosting-api.md#events-the-hosting-service-sends-an-app)).
Tests run the generated front under Node against a passing, a failing and a
throwing migration.

What the spike has shown, and what must pass before a customer's app runs.
This section records the defects the spike found. Its measurements are
recorded in the operator guide: those of 2 December 2026 under
[Timeouts](../infra/hosted-apps/README.md#timeouts) (the cost model,
PR #212, takes its inputs from them), and those of 5 December 2026 on the
deployed service under
[Results of 5 December 2026](../infra/hosted-apps/README.md#results-of-5-december-2026).
The boxes of the
[operator checklist](../infra/hosted-apps/README.md#the-spike-as-an-operator-checklist)
are ticked only from a result recorded there: that checklist and the
Unverified list are the record of what is still open. The Ruby hosting
service in `hosting/` was deployed on 4 December 2026, and the test apps
of its verification deployment ran on it on 5 December 2026; its tests
use in-memory fakes and stubbed clients. One static site, deployed on 4
December 2026 from an account that is not a test account, is live; static
sites are served by CloudFront from the sites bucket and never wake the
app runtime. No other app has been deployed.

The build order's bar is not met by a measurement of the stand-ins alone.
Before any customer's app is deployed, the first step of the
[build order](hosted-apps/PRD.md#build-order) requires a wake under 30
seconds in 5 of 5 cold wakes and in the wake after more than 24 hours, with
every wall and guard holding, and reconsiders the runtime otherwise. These
are conditions, not assumptions; nothing below permits a deploy for a
customer while one is open:

- the wake after more than 24 hours (Done when 3, checklist item 2), and an
  app with reserved concurrency of 2 waking as HA-17 says. Still open; the
  database alone took 113 seconds to resume after about 30 hours paused,
  and that resume was accepted for launch on 5 December 2026
  ([what waits for the owner](#hosted-apps-what-waits-for-the-owner));
- the cluster pausing within the checklist's bound with the database guard
  running. The pause (checklist item 3) must be measured with the scheduled
  guard enabled, since it makes up to four passes of Data API statements
  per invocation while the cluster is awake (gate 4); a pause recorded
  without it does not show this;
- every wall and guard holding on the deployed service, which includes the
  tenant isolation of checklist items 5 to 7;
- the edge, the WAF rule and the budget stop (checklist items 15 to 17),
  which gate 1 relies on.

PR #212 records measurements of the pause, among them one that exceeded
the checklist's bound, then 10 minutes. On 5 December 2026, with the
guard fix of #341 and #344 deployed, the cluster paused about 13 minutes
after the last request with the guard running, also past that bound. The
overnight ruling of 2026-12-07 under the owner's delegation (owner
confirms) accepted about 13 minutes and set the bound to 15 minutes
(question 41). Checklist item 1 passed the
same day: five cold wakes answered in 19.2 to 26.5 seconds, with the data
intact.

The wake after more than 24 hours missed the bar (about 75 seconds after
24.1 hours paused in the spike, 113 seconds after about 30 hours on the
deployed service). ADR 0030's fallback for that case, a connection to the cluster
once a day, is built (`leverage-hosting-wake-database`), so no pause lasts
a day; whether every wake is then under 30 seconds is not measured.

A disposable deployment, with no customer's app, can collect that evidence.
It also shows what the hosting service's tests only assume of AWS: the
admin API's caller identity from a function URL
(`hosting/lib/hosting/http.rb`), the account service accepting its identity
header, DynamoDB accepting every condition and transaction, the `ruby3.4`
arm64 zip loading its gems, the key value store client signing without
`aws-crt`, lock within a minute, teardown after an outage (Done when 9), and
the cost model against a measured sample (Done when 7).

Where a gate below says Closed, it means the change is built and tested
against stand-ins, not that AWS has been seen to behave as it expects.

1. **Cost has no ceiling.** Closed as built, with the egress worst case
   stated, not bounded, and the exposure the owner accepted with "Stop new
   apps only" (2026-12-03): live apps keep serving and billing past the
   $800 bar with no product ceiling, no alert fires beyond $800, and no
   figure here is a maximum. `infra/hosted-apps/alarms.yaml` has the stop
   budget `leverage-hosting-monthly` of $800 (`MonthlyBudget`), whose one
   notification, at 100 percent spent, publishes to the service stack's
   topic `leverage-hosting-budget-stop`; its function writes the stop
   record, and the control API then refuses push grants and deploys not
   yet started with `403 budget_reached`, a redeploy of a live app among
   them, until the owner removes the record. Nothing is withdrawn from the
   edge and no function is throttled (tested in `jobs_test.rb`,
   `control_api_test.rb` and `router_test.rb`). Four budgets hold the 19
   spend alerts, $100, every $40 through $780 and $800, which publish to
   `leverage-hosting-spend-alerts`; it emails every `AlertEmails` address
   and posts to the owner's SMS forwarder only when `SmsForwarderUrl`
   is set. `check-guardrails.sh` checks the stop budget and
   the 19 alerts. The README's Budget stop has the incident response for
   spend past $800, not yet rehearsed.
   Shared static sites are served by CloudFront from the sites bucket,
   behind origin access control and through its cache, chosen per app by
   the viewer function from a key value store that holds only live,
   shared, static sites of active accounts; every other request goes to
   the router with a cache key of its own, and the router never sends an
   answer CloudFront may keep, so a private app is never cached
   (`hosting/lib/hosting/edge_sites.rb`, `router.rb`,
   `infra/hosted-apps/service.yaml`, tested in `edge_sites_test.rb`,
   `router_test.rb` and `infra/hosted-apps/test_viewer_function.mjs`,
   which CI runs in the accounts job). A WAFv2 web ACL rate-limits each address
   (`WafRateLimit`, 1,000 requests in 5 minutes). `RouterConcurrency` (50)
   stays, and caps all apps' visits together. The cluster's `MaxCapacity`
   defaults to 2, allowed 1 to 2, which `check-guardrails.sh` checks; the
   awake alarm is `leverage-hosting-cluster-awake-3h`. The site unpacker
   refuses a static site over 2,000 files, 100 MiB or 4 MB a file. The
   worst case, in the README's Costs: one address can draw about 50 GB an
   hour (about $4.30) of cached files or about $6 an hour through the
   router; addresses add up, the router path tops out near 1 TB an hour
   for one-second answers, and the cached path has no ceiling of ours. The
   budget stop ends neither: live apps keep serving past the bar until
   someone acts by hand.
   The stop budget, the stop topic, the WAF rule and the edge have not
   been run on AWS (checklist items 15 to 17), so this gate rests on
   tests and templates.
2. **The public control API has the database administrator's role and no
   throttle.** Closed. Control runs alone as `leverage-hosting`, narrowed
   to records, push grants, starting deploys and teardowns, and the
   receipt keys' public halves: no Data API, no database secret, no invoke
   on `app-*`. The admin API runs as `leverage-hosting-admin` (no Data API,
   no database secret, no invoke on `app-*`) and the jobs as
   `leverage-hosting-jobs`; the teardown worker has its own role and no
   receipt key.
   Router and control have reserved concurrency (`RouterConcurrency`,
   `ControlConcurrency`) and a control throttle alarm. With no CloudFront
   in front of control, each execution environment limits an address to
   60 calls a minute (`429 rate_limited`) before any account service
   call. The public keys are read from KMS once per environment, a
   hosting token's signature is checked locally first (gate 3), and a
   signed token called invalid is refused for 60 seconds without asking
   again (`hosting/lib/hosting/control_api.rb`, `limits.rb`, tested in
   `control_api_test.rb`). The deploy worker checks each deploy against
   its grant and the app (digest, action, task, workspace, account, the
   grant's one deploy and its expiry) before any step
   (`hosting/lib/hosting/deployer.rb`, tested in `deployer_test.rb`). The
   control role's remaining reach, its writes to the records and the name
   table and its invoke of the deploy and teardown workers, is recorded in
   ADR 0030, Hosting service: DynamoDB's condition keys cannot tie an item
   to the caller's account.
3. **The owner's session token goes to the hosting service.** Closed. The
   account service mints at `POST /hosting_tokens` a signed token for a
   native session, with audience `leverage-hosting`, a 15-minute expiry
   and the account, valid only while its session is live
   (`accounts/app/models/hosting_token.rb`). It is signed with an ECDSA
   P-256 key, `lht2.`, whose private half only the account service holds
   (`HOSTING_TOKEN_SIGNING_KEY`, production fails closed without it); the
   hosting service checks the signature, audience and expiry with the
   public key (`HostingTokenKeys`, two during a rotation) before any
   account service call, so only a validly signed token reaches the
   session check, which accepts only such tokens. The Mac's
   `HostingClient` sends the hosting service the token alone, never the
   session. hosting-api.md and `infra/accounts/README.md` document it and
   the key rotation; both services have tests, and a cross-check verifies
   the account service's tokens with the hosting service's code.
4. **One app can starve the shared database.** Closed, with known limits.
   Closing a full database at the 1 GB cap means its login's connection
   limit becomes 0 and then its sessions are ended; both are required.
   Setting the database `default_transaction_read_only` and revoking
   `CONNECT, CREATE, TEMPORARY` follow, best effort, each rescued and
   logged, because the login owns its database and can undo both with
   `SET` or as the owner (`hosting/lib/hosting/app_database.rb`, tested in
   `app_database_test.rb` with a fake that raises on `ALTER DATABASE` and
   on `REVOKE`). The timeouts are set on the login only; the deploy no
   longer sets anything on the database, so a web app deploy never fails
   on it. The guard returns at once while the cluster is asleep, makes
   four passes a minute while it is awake, ending statements past 30
   seconds, and closes each full database on its own, so one failure
   never stops the others (`hosting/lib/hosting/jobs.rb`, tested in
   `jobs_test.rb`). Known limits, in ADR 0030: a database can pass 1 GB
   for up to a minute before it is closed, longer while its size cannot be
   read, and nothing caps one app's CPU below the cluster's
   `MaxCapacity`. What `rds_superuser` can do to a login-owned database
   waits for checklist item 14 of the spike.
   Whether the guard's own Data API statements let the cluster pause is
   not measured, which the idle-cost premise of HA-17 and HA-21 depends on.
5. **Lock then Unlock can leave apps shared (FR-098).** Closed.
   `HostingRequest.set_state` never replaces an undelivered `disabled`
   with `active`. A confirmed Lock queues the Unlock that came while it
   waited, so the hosting service always applies the Lock first. The
   worker logs the oldest undelivered request's wait once a minute, from
   its `created_at`, which a newer state replacing it does not reset
   (tested in `hosting_request_test.rb`), and
   `infra/accounts/service.yaml` alarms through a metric filter
   (`leverage-accounts-hosting-request-backlog`) at 30 minutes, or when no
   report arrives for 15.
6. **An admin's Make private the owner can undo.** Closed. Make private
   sets `admin_private` on the app and its name entry and holds the
   account. `set_share(true)` is refused `409 admin_private` while either
   is set, for every app of the account, new ones included, so taking the
   app down and deploying it again does not get around it. Share writes
   the app and the name entry each only while no admin flag is on it, so
   a Make private that lands while Share runs wins. Only the admin call
   `POST /admin/v1/apps/{app_id}/allow-share` clears the flag and the hold
   (tested in `admin_api_test.rb`, documented in hosting-api.md). The account
   service's admin page offers it as Allow share on an app's page while
   `admin_private` is set, behind a confirmation, recording the change
   before the call (`accounts/app/controllers/admin/apps_controller.rb`,
   tested in `admin_apps_test.rb`).
7. **The privacy page.** Closed. `marketing-page/privacy.html` says that a
   deployed app's files go to the hosting service, and that admins can
   open any app, private ones included, with every open recorded (AD-7).
   `scripts/test_marketing_demo.mjs` checks both.
8. **Layer unpacking in the deploy worker.** Closed. Each layer streams to
   a temporary file capped at 512 MB compressed, and
   `hosting/lib/hosting/layer_reader.rb` caps an image's decompressed
   bytes at 1 GiB and its entries at 100,000, refusing an oversized site
   file from its tar header. Extraction runs in the function
   `leverage-hosting-site-unpack`, whose role can only read the apps'
   repositories and write under `sites/`. The deploy worker invokes it and
   no longer writes site files. OCI whiteouts (`.wh.<name>` and
   `.wh..wh..opq`) hide what lower layers hold, and a file an upper layer
   replaces counts once (tested in `layer_reader_test.rb`,
   `site_unpacker_test.rb` and `deployer_test.rb`).
9. **Share and Remove app requests have no timeout.** Closed.
   `hosted_request_timeout` covers `set_share` and `remove_app` with the
   same 120 seconds of silence, in Finishing, Done and Cancelled. A silent
   request ends as failed and opens Live app change failed.
   A Share or Remove app request cannot report progress, because
   `report_request_progress` accepts a step only for a snapshot, build or
   deploy request (`api/lib/leverage/transitions/entries/report_request_progress.rb`),
   so a change whose request has been silent for 120 seconds, a removal
   waiting for a sleeping cluster for instance, becomes eligible for the
   periodic sweep (`due_requests`, `api/lib/leverage/hosted_apps.rb:446-448`).
   A helper that reports it done before the sweep next ends the request
   completes it directly, and no Live app change failed item opens. Once
   the sweep has ended it, the item opens. If the helper then reports it
   done, and the owner has asked for no newer
   Share or Remove app of the app since, the late result is accepted once:
   `app.removed` or `app.share_set` is recorded and the item resolves; a
   late failure changes nothing, and a newer request stops the older result
   applying (`api/lib/leverage/hosted_apps.rb:401-413`, tested in
   `api/test/engine/hosted_apps_test.rb:580-606`). The timeout alone
   therefore does not show whether the change was made. How long a real
   removal takes is unmeasured.
10. **A failed teardown after Waive or Cancel opens an item that never
    closes.** Closed. The guard `teardown_failed` lets Remove app queue the
    same scoped teardown again. That teardown's Live app change failed
    item offers Try again (`remove_app`) and resolves when the teardown
    succeeds.
11. **The card and the server disagree on when Remove app is offered.**
    Closed. The owner read's `live_app` carries `share_offered` and
    `remove_offered`, computed from the state table guards the two
    commands use. The Mac card shows exactly those.
12. **No API test for Stop on a requested deploy.** Closed.
    `api/test/engine/hosted_apps_test.rb` covers the owner's Stop on a
    deploy waiting for approval, and its refusals: a builder seat, the
    helper, and the owner on a deploy awaiting its build, approved, started
    or done.

## Milestones

The milestones and their content are defined in the PRD under "Build order
and tracks". This table tracks them; it does not define them. Its rows follow
the PRD's milestone list. How the build is run locally is in
[DEPLOY.md](DEPLOY.md).

| # | Milestone | Status | Pull request | Notes |
| --- | --- | --- | --- | --- |
| 0 | Skeleton | Merged | #10 | Not a PRD milestone; it gives the others a place to land. Adds the first product source file, so it activates AR-006 and AR-007: it names the mechanisms and adds the AR-007 check. It lists a second component, so it activates AR-005 too. Its versions and test tools are in [ADR 0002](adr/0002-pinned-versions-test-tools-and-code-units.md) |
| 1 | Contract | Merged | #12 | Adds `api/contract/`, the migrations and the gating interface, and the eleven PRD changes P-1 to P-11. The format is [ADR 0003](adr/0003-contract-format.md); the choices made for the owner are question 7 |
| 2 | Core loop | Merged | [#13](https://github.com/yuric/leverage/pull/13) | With account setup and the part that starts agents. The first milestone usable without a terminal. Built on `feat/core-loop`; the PRD changes Q-1 to Q-15 and ADRs 0004 to 0007; the choices made for the owner are question 10 |
| 3 | Handoff | Merged | [#14](https://github.com/yuric/leverage/pull/14) | With the owner commands Q-2 moved in and the daily backup (Q-14). Built on `feat/handoff`; the PRD changes R-1 to R-10 and ADRs 0008 to 0010; the choices made for the owner are question 11. Every interruption is shown with stand-in tools only. Called done at 900 seconds once the owner set the recovery time ceiling to 15 minutes on 2026-12-08 (PRD, Build order and tracks) |
| 4 | Rule checks | Merged | [#15](https://github.com/yuric/leverage/pull/15) | With the planner and Draft contract, "No reviewer is eligible", the health line's orchestrator half and a job's limit and sign-out reports, which earlier milestones left to it. Built on `feat/rule-checks`; the PRD changes S-1 to S-14 and ADRs 0011 to 0013; the choices made for the owner are question 12. The eval suite was met by all three supported models. Model checks on real tools ran only in the eval and the real checks; no real builder, reviewer or planner has run through it |
| 5 | Questions and approvals | Merged | [#16](https://github.com/yuric/leverage/pull/16) | Both shipped eval bars were met by all three supported tools. The scripted and Claude Code MCP checks reached Done on the integrated baseline. The owner's MCP run is ahead. See question 13 and [Measurements](#measurements). |
| 6 | Credentials | Merged | [#17](https://github.com/yuric/leverage/pull/17) | Token Add, usage readings, row actions and reordering. Real provider and Keychain acceptance await the owner. See [reader evidence](#credentials-readers-and-recordings), [measurements](#credentials-runs) and question 14. |
| 7 | Analytics page | Merged | [#131](https://github.com/yuric/leverage/pull/131) | The owner put it in this build on 2026-12-01 (question 1). Requirements FR-155 to FR-169; reasons, data sources and build order in [docs/analytics/PRD.md](analytics/PRD.md). The read, its indexes and the Mac section merged together. The speed bar (2 s at p95, 10,000 tasks) was met on native arm64 PostgreSQL at 1.20 s, and CI times the authenticated HTTP read on the seed |
| 8 | Directing agents | Merged | [#107](https://github.com/yuric/leverage/pull/107) | Claude approved C1–C6 for FR-121 through FR-154. The [final milestone review](https://github.com/yuric/leverage/pull/107#issuecomment-7348824096) records the requested revisions; the final revision answered every item, Claude re-verified it, and #107 merged. |
| 9 | Hosted apps | In progress | | The owner put it in this build on 2026-12-01; Claude, as the owner's delegated judge, accepted [docs/hosted-apps/PRD.md](hosted-apps/PRD.md) and ADR 0030 the same day, open to override. Requirements FR-170 to FR-188, with the hosting service's own as HA- IDs in the sub-PRD. The contract step on `feat/hosted-apps` adds the three hold reasons, `awaiting_build`, five helper request kinds, eleven commands and a timer, thirteen calls and golden trace 29. The server, `hosting/`, `infra/hosted-apps/`, the account service's part and the Mac side are in the same pull request. The spike has run; its status is item 6 of [the list of what waits](#hosted-apps-what-waits-for-the-owner) |

Status is one of `Not started`, `In progress`, `In review`, `Merged`,
`Not in this build`.

## Decisions made during the build

Hard-to-reverse choices are recorded as ADRs in [adr/](adr/). Smaller choices
an agent made without the owner are listed here until the owner has seen
them.

**Where a decision is published.** Each decision, whether the owner made
it or someone made it for him, goes in one of four places:

- **This repository**, the default. Every decision in this file is
  published here.
- **Outside this repository, with the operator.** This is for a decision
  whose content is private: contact details, account identifiers or the
  places credentials are kept. This repository can say that such a
  decision was made, but gives none of its content. Kept out so far: the
  recipients of the Hosted apps spend alerts (see
  [The alerts](#hosted-apps-what-waits-for-the-owner)), the account
  service's `AlarmEmail`
  ([never written in the repository](../infra/accounts/README.md)), and
  the apps account's identifiers. The decisions to use a new operator IAM
  user and to create the AWS Organization as root are recorded in this
  repository.
- **Only through [SECURITY.md](../SECURITY.md)**, for a security finding
  that has not been disclosed. It goes through the private reporting
  channel SECURITY.md describes. Until the disclosure date agreed with the
  reporter under [SECURITY.md](../SECURITY.md#what-to-expect), this
  repository has no entry for it at all: no title, no name and no
  reference.
- **Nowhere**, for a decision about how a session coordinates its own
  work, when it changes nothing in the product or in this repository.
  Examples are the order in which open pull requests are merged, or how
  often a session updates its private tracker.

- **Imaginarium gallery defaults (2026-11-24).** The build answered the
  gallery's open questions for itself. Gallery tasks sent to Ready build
  in `~/Leverage/Imaginarium/<task id>`, the owner's answer of question
  28. The gallery creates tasks in its
  recorded project, whose content can no longer be deleted
  ([DB-55](../api/contract/decisions.md#data-db), question 22). See the
  [gallery's decided questions](imaginarium/PRD.md#decided-questions); the
  owner answered them on 2026-12-03, and question 28's table says which of
  his answers are built.
- **The owner's answers of 2026-12-03.** Each replaces a row that waited
  for the owner. Where an answer needs a code change, a separate pull
  request makes it.
  - Recovery time ceiling: "15 minutes (Recommended)". The owner set it
    in Rules > Workspace settings on 2026-12-08, and Handoff is called done
    at 900 seconds.
  - Local secrets the server does not list: "Yes, with guards". The helper
    deletes a Keychain item or accounts folder the server does not list at
    start-up only when the database is the same workspace and holds at
    least one credential. Done: the helper reads `list_helper_credentials`
    before its first request and deletes only a token or folder it
    marked with the workspace that read answered for; an unmarked one,
    saved before marks, is marked when listed and kept otherwise.
  - Eval results and the prompt frame: "Yes, bind them (Recommended)".
    Eval results are bound to the rendered check and approval prompt
    frame.
    Built: each suite's `prompt-frame.txt` is the prompt `JobPrompts`
    renders with the case text and shipped wording as placeholders
    (`LeverageRunner eval frame`, no model call). Each run records its
    hash as `prompt_frame_sha256`; `EvalFrameTests`, `check_evals.py` and
    `eval_rule.sh` fail or refuse on a mismatch, and a mismatched result is
    stale until rerun. The eight recorded runs of 2026-11-24 were stamped
    after the frame, rendered with the code of four commits in their span,
    matched the committed file. The parser and a tool's flags stay outside
    the check ([ADR 0013](adr/0013-eval-suites-for-rules-a-model-judges.md#2026-12-03-prompt-frame-update)).
  - A seat with Work on tasks off: "Finish what it holds (Recommended)". It
    cannot claim new work or create tasks while off, but may finish a job
    or review it holds. The join call now lists `claim_next_job` for a
    seat with Work off only while it holds a job, and a turned-off seat's
    join answer reads `create: false`
    ([UX-13d](../api/contract/decisions.md#app-round-2-ux)); the rest was
    already so, and the PRD's Permissions section now says it in full.
    How a job result from a turned-off seat is read is question 34.
  - A General seat that drafted a task's contract: "No, allow it". It may
    approve that task's actions. This needs no code change: `own_draft_check?`
    in `api/lib/leverage/jobs.rb` (lines 250 to 296, read on 2026-12-03)
    returns false for any job that is not the `task.before_ready` rule
    check, so the drafter is kept only from its own pre-Ready check, and
    approval jobs already reach it.
  - The billing-status sentence and the home-folder path in `main`'s
    history: "Accept history as is (Recommended)". `main` is not
    rewritten.
  - The email address on commits made on GitHub: "Leave it". The setting
    stays as it is.
- **The owner's decision of 2026-12-07 on Grok and eval supported models.**
  Before Grok Build was run on either eval suite, the owner approved
  including Grok in the first release and adding `grok` to
  `supported_providers` in both suites' `bar.json`, amending Decision 4 of
  [ADR 0013](adr/0013-eval-suites-for-rules-a-model-judges.md#2026-12-07-supported-models-update).
  Grok Build (`grok 1.0.100`, default model) then ran both suites in both
  modes on 2026-12-08 and met both bars.
- **The owner's earlier answers, recorded now.** Dated where the owner
  gave a date.
  - 2026-12-01, Directing agents: "keep the mention limits and delegation
    switches too". The six features stay as accepted.
  - Directing agents proposals: "Skip 3, 7,8, 11". Triage, Cycles, Project
    pulse and Teammates/channels are ruled out for now.
  - Auto-merge: every pull request gets auto-merge; only the five docs
    checks are required on `main`; a Codex pull request gets auto-merge
    only after Claude approves it.
  - Codex builds and Claude is the gate. Every pull request or milestone
    gets an adversarial review on the strongest model, without waiting for
    CI.
  - Root deploys in the shared AWS account are approved for Leverage.
    Anything that touches the owner's other projects in that account is
    checked first.
  - 2026-12-02: Claude judges, and the owner then reviews and confirms.
    Every decision marked "Decided by Claude" waits for that confirmation.
  - Gemini: keep it, and show no warning when a Gemini login is added. This
    closes question 20.
  - The admin page's source: "Keep it public". Said on 2026-12-01.
- **Whose choice each part is.** Where an owner's answer meets choices
  the implementer made, this says which part came from whom.
  - Plan features (question 32). From the owner:
    - Agents connected and Hosted apps are what a plan limits. He was
      offered "Projects / workspaces" and "Directing features" as plan
      limits too, and did not choose them.
    - Each feature on each plan has an on or off checkbox and a count, with
      defaults picked for him (2026-12-02, question 32).
    - Everybody gets one free hosted app (2026-12-01,
      [plan-features.md](subscription/plan-features.md)).

    From the implementer (Claude):
    - Every other number in
      [the defaults](subscription/plan-features.md#defaults).
    - The extra locks. These make Chat and delegation, Analytics and
      Imaginarium features that a plan can turn off, and turn Chat and
      delegation and Analytics off for No subscription.
    - Making API tokens a counted feature at all, as well as their numbers.
      The owner named agents and hosted apps, not tokens.

    The implementer's choices wait for the owner with the rest of
    question 32.
  - Tags (FR-142 to FR-145). On 2026-12-01, among the Directing agents
    working assumptions to change, the owner first selected "Tags stop
    claims". The same day he replaced that selection with his own
    description of Blocked and Warning tags. FR-142 to FR-145 carry his
    description, not the first selection.
  - Deleting an account with a subscription
    ([#82](https://github.com/yuric/leverage/pull/82),
    [ADR 0023](adr/0023-the-subscription-service.md#deleting-an-account-that-has-a-stripe-customer)).
    The owner chose the rule that refuses deletion while Stripe would
    still bill the account, and otherwise deletes it ("go with your
    plan"). ADR 0023 records that rule as answered by the owner on
    2026-11-30. Expiring an open Checkout Session at deletion is not the
    owner's decision: ADR 0023 marks it as an orchestrator decision of
    2026-11-30. ADR 0023 was still Proposed when #82 edited it
    (`19e7708f`). It became Accepted in
    [#116](https://github.com/yuric/leverage/pull/116) (`047ef802`), so
    the edit needed no approval as an exception.
- **Approvals the owner gave for edits to accepted records.** On
  2026-12-01 (UTC) the owner approved two such edits. One was the edit to
  [ADR 0009](adr/0009-detectors-from-recorded-and-made-replies.md)
  ("ADR 0009 edit is fine"), which shipped in
  [#80](https://github.com/yuric/leverage/pull/80). The other was the
  note added to
  [ADR 0017](adr/0017-api-tokens-the-keychain-and-the-local-channel.md)
  ("ADR 0017 note is fine too"), which shipped in
  [#83](https://github.com/yuric/leverage/pull/83). Both ADRs were
  Accepted before those pull requests. #83 also added a note to ADR 0009,
  and the record does not show the owner approving that note separately.
  Reading either ADR as a whole is still waiting (see
  [Waiting for the owner](#waiting-for-the-owner)).
- **The review record of the merges of 2026-12-02 (UTC).** This entry
  lists the evidence of review for these merges. It records a missed
  obligation only where the evidence establishes one, and none of the
  entries below does.

  Two review policies are relevant:
  - Since 2026-11-19 (`4e8c35a7`), every pull request in a delegated run
    gets an adversarial review by a separate agent before it is merged
    ([How the build is run](#how-the-build-is-run),
    [ARCHITECTURE.md](ARCHITECTURE.md#engineering-practices)).
  - The owner's answers listed above add a further instruction: every
    pull request or milestone gets an adversarial review on the strongest
    model, without waiting for CI. That list gives no date for the
    instruction, so this file does not establish which of these merges it
    covered.

  The entries below check three sources:
  - a GitHub review: a review submitted on the pull request;
  - a review comment: a comment on the pull request or on its lines,
    with its `issuecomment` or review comment link;
  - a described review: a review that the pull request's description
    or a later pull request reports.

  As GitHub showed on 2026-12-03, none of these pull requests has a
  submitted review or any comment. A review held in a session and
  recorded in none of these sources does not show here.

  - [#113](https://github.com/yuric/leverage/pull/113) and
    [#115](https://github.com/yuric/leverage/pull/115) merged at 00:37 and
    00:46 UTC. No GitHub review, review comment or described review.
  - [#118](https://github.com/yuric/leverage/pull/118) merged at 01:02
    UTC. No GitHub review or review comment. Described review: the
    description of [#123](https://github.com/yuric/leverage/pull/123)
    calls its changes "follow-ups from the adversarial review of #118". When that review ran
    relative to the merge is not recorded.
  - #123 merged at 01:12 UTC. No GitHub review, review comment or
    described review of its own.
  - [#124](https://github.com/yuric/leverage/pull/124) merged at 01:30
    UTC. No GitHub review or review comment. Described review: an
    adversarial review by an Opus 5.5 reviewer asked for changes, and the
    description says that `b689ad27` addresses all of them. That commit is dated 01:28 UTC, and
    no review of it is recorded.
  - Dependabot's [#119](https://github.com/yuric/leverage/pull/119) to
    [#122](https://github.com/yuric/leverage/pull/122) merged from 01:28
    to 01:49 UTC. No GitHub review, review comment or described review.
- **Approval eval budget (2026-11-24).** The owner added three main runs
  per model across Orchestrator and General mode so Codex and Antigravity
  can repeat both. [ADR
  0013](adr/0013-eval-suites-for-rules-a-model-judges.md#2026-11-24-budget-update)
- **`API_PORT`.** `compose.yaml` publishes the API on `127.0.0.1` at the
  port in `API_PORT`, 3000 by default, because port 3000 on the owner's Mac
  was already taken by another program during the skeleton's checks.
- **TLS switches.** `RAILS_ASSUME_SSL` and `RAILS_FORCE_SSL` default to on
  in production mode, and `.env.example` turns both off, because the API is
  served over plain HTTP on `127.0.0.1` during the first run.
- **The API's tests run in the production image.** compose has one `api`
  service built from Rails' default production Dockerfile, and
  `bin/rails test` switches to the test environment and its own database.
- **Brakeman, `bundler-audit` and the local CI runner left out.** All
  three are `rails new` defaults. `bin/ci` and `config/ci.rb` were never
  run. The two gems were removed because of their licenses; see question 6.
- **Images pinned by digest.** `api/Dockerfile` and `compose.yaml` name each
  image by tag and digest; ADR 0002 records the digests.

The contract milestone's choices where the PRD leaves a gap are recorded in
[api/contract/decisions.md](../api/contract/decisions.md) under the IDs the
contract files cite, and its conventions in
[api/contract/README.md](../api/contract/README.md). The readings of silent
or contradictory PRD text there are DB-19, DB-20, DB-23, DB-29, DB-30,
DB-37, SM-1 to SM-6, SM-9 to SM-19, SM-23 to SM-29, SM-32 to SM-35, SM-37 to
SM-39, SM-42, RC-8 to RC-11, RC-15, RC-16, RC-18, RC-19, RC-23, RC-24,
RC-26, RC-27, RC-31, RC-32, RC-37, RC-41, RC-43, RC-44, RC-47 to RC-50,
IF-7, IF-10, IF-13, IF-18, IF-20, IF-22, IF-29, IF-31 to IF-34, IF-36 and
TM-1. SM-36 and part of SM-37 wait for two of the PRD's own open decisions.
The items marked for the owner are question 7. Where the contract differs
from that record, or settles what it left open:

- **Durations are integer seconds.** Settings and rule timeouts are
  integer columns with a `_seconds` suffix
  (`workspaces.lease_length_seconds`,
  `rule_versions.queue_timeout_seconds`), not `interval` as DB-28 and TM-1
  say, so that every file and the interface use one spelling.
- **Two columns differ from the PRD's word.** `task_steps.step_class` and
  `briefing_acknowledgements.briefing_hash`, because Active Record reserves
  `class` and `hash`. Traces use the column names.
- **The model is an open string in four payloads.** `task.claimed`,
  `review.started`, `job.claimed` and `credential.switched` carry `model`
  as a pattern-checked string, because the PRD's Credentials records "the
  model actually used" and model names are not a closed list. The plan
  expected no open string in a payload.
- **An operation names a list of commands.** The verdict call runs
  `pass_review` or `fail_review`, and the job result call one of four
  commands, so each registry operation has `commands`, not one `command`.
- **Shipped rules' instructions** are to be written in the Rule checks
  milestone for `specific_details` and in Questions and approvals for
  `orchestrator_approves_actions`, following the PRD's split of the eval
  suites, not both in milestone 4.
- **A verdict writes `cost.reported`, and may write `project.paused`,
  beside its row.** The PRD's Agent interface and Cost text say so, while
  the paragraph under the lifecycle table and the release criterion do not
  list them. `state_machine.json` declares both as the only exceptions.
  The alternative is to add them to that paragraph in the PRD.
- **"Any" in a From cell** of the lifecycle table means every state except
  Done and Cancelled, for Hold and Cancel.
- **Keys of a completed pending transition.** Its events carry the original
  requester's key even inside another caller's command, as the PRD's
  `command_id` row says, so one command can write two keys.
  `action.lease_granted` carries the key of the command that frees the
  builder.
- **A waive can grant the builder's lease.** `action.waived` carries
  `lease_seat_id` (SM-11), like every event that grants a fresh lease.
- **Return for rework names the criteria** to reopen in a
  `criterion_ids` body, as the PRD's Outward actions text needs.
- **A check step moves to the next action** at an approval: it closes and
  a new one opens on the action still waiting, because a step's subject is
  fixed when it opens.
- **Each check attempt is a job of its own** (DB-31), and jobs are claimed
  oldest first; the PRD gives no order for jobs.
- **Changes from the contract's adversarial review.** An overturned
  approval stops a started action too (L144). An override of the check
  that stopped an action runs approve_action's rows, and Mark action done
  with approved actions left splits as Waive does, so the builder gets its
  fresh lease when nothing waits for a decision (L139). A withdrawn
  pending transition closes its `check_error` hold (L162). A limit or
  sign-out report for a job's run is its own unbound command
  (`report_job_limit`, `report_job_signed_out`). Review claims are blocked
  by a hold. A seat change releases its task only when it disables the
  seat. A task added to or moved into a paused project gets
  `project_paused`. At `action.requested` the approval policy waits for
  the action's gates (`Gating.reenter_action`). Check events carry their
  subject and input hash. One-time tokens come in the completed envelope,
  and a repeat of the key answers a `*Repeated` result without the token.
  Claim results name their credential and model. The reviewer index counts
  only reviews with no verdict; the token constraints refuse any
  `*_token` key; the state trigger reads `events.xact_id`; composite keys
  tie a check's version and a rule's current version to their rule.
- **The tables check reads two cells with care.** A To cell "Done, once
  every action is done or waived" also names the state the task starts
  from, since it stays there until the condition holds; and the app's part
  in "Hold and resume" is written by other rows, which the group says with
  `who_in_other_rows`.
- **The helper's check names and failure codes** are enums inside
  `openapi.json`, not registry lists, because nothing else uses them.

### The Core loop milestone

The Core loop's choices where the PRD leaves a gap were made in the
milestone's plan under the IDs below, which the code, the tests and the
contract cite ("milestone 2 plan EN-24"). Each line is the choice as built.
The plan's `[owner-later]` choices are in question 10, not here.

**Scope:**

| ID | Choice as built |
| --- | --- |
| SC-1 | The commands the PRD's Core loop paragraph lists, the agent calls they need, the first-sign-in operations, Cancel, Allow one more round and Remove seat. |
| SC-7, SC-3 | SC-7: Agent calls: claim, briefing, pass, submit and review need next, command outcome, heartbeat, start criterion, release. SC-3: Complete contract with an outward action is `422 invalid`. |
| SC-4, SC-11 | SC-4: Add task into the Imaginarium is `422 invalid`; the app adds to Backlog. SC-11: The "No reviewer is eligible" item is not opened (also question 10). |

**The transition function:**

| ID | Choice as built |
| --- | --- |
| EN-2, EN-5 | EN-2: A later milestone's command has no entry and no route. EN-5: `Gating::NoRules` allows everything and plans nothing. |
| EN-6, EN-7 | EN-6: The briefing is the brief (empty), the role file and the contract, SHA-256 over canonical JSON. EN-7: `task.claimed`, `review.started` and the claim results carry the seat's credential id and model. |
| EN-8, EN-9 | EN-8: A seat the app runs claims only while its own credential is active and not limited. EN-9: A passed review passes the review criterion; a failed one reopens each failed builder criterion. |
| EN-10, EN-11, EN-12 | EN-10: During rework criterion events open no step. EN-11: A step may last zero time. EN-12: A verdict writes `cost.reported` and adds to `tasks.spent`. |
| EN-13 | `rounds_exceeded` opens when a failure brings the round to the limit, after the normal move, and pauses the fresh lease. |
| EN-14, EN-15 | EN-14: Due timers apply before a command on its task and on what the calling seat holds; reads treat a past lease as ended. EN-15: `lease_expired` goes to the seat whose lease ended by expiry, else `not_holder`. |
| EN-16, EN-17, EN-18 | EN-16, EN-17: The pipeline: lock, key, timers, refusals, gate, entry, store, one commit. EN-18: Tests make a lease due with `Scenario#make_due`; no clock stub. |
| EN-20, EN-21 | EN-20: Heartbeats and last-polled writes take the workspace lock, at most every 10 seconds per seat (15 helper, 5 minutes session). EN-21: 64 Puma threads, a pool of 32. |
| EN-22, EN-23, EN-24, EN-25 | EN-22: The sweep every 15 seconds, purging once an hour. EN-23: Claim order by priority, then age, then id. EN-24: The server and the sweep log in as `leverage_api`. EN-25: Test 2 is seeded random walks (200 by default). |
| EN-26, EN-27, EN-28, EN-30 | EN-26: Tests that need commits use `CommittingTestCase`. EN-27: The review step opens at `review.started`. EN-28: `review.failed` carries the failed round. EN-30: Cancel follows its rows and ends both leases. |
| EN-31 | Allow one more round adds one to `extra_rounds` and closes the hold. |

**Interfaces:**

| ID | Choice as built |
| --- | --- |
| IN-1, IN-4, IN-5 | IN-1: No path is typed outside the registry. IN-4: `bcrypt`, passwords of at least 8 characters. IN-5: A session lasts until sign-out. |
| IN-8, IN-9, IN-10 | IN-8: A key is 1 to 128 of `[A-Za-z0-9_-]`; the request hash is over method, path and raw body. IN-9, IN-10: Setup, sign-in, sign-out and heartbeats carry a key; the first three store a `commands` row. |
| IN-11, IN-13, IN-17 | IN-11: A token is returned once; a repeat answers the `*Repeated` form. IN-13: Order of answers: 401, 400 or 422, 404, refusals, `not_eligible` last. IN-17: What ends each token. |
| IN-18, IN-20 | IN-18: Tokens are a kind prefix and 32 random bytes, stored as SHA-256. IN-20: Add task sends title, goal, priority, work reference and Backlog; Complete contract every required field. |
| IN-22, IN-23 | IN-22: `helper_requests.params` carries only non-secret inputs. IN-23: Account commands complete at once with a `helper_request_id`; the helper reports progress per check. |
| IN-25, IN-26, IN-29 | IN-25: Verify writes `credential.verified` or `credential.signed_out`. IN-26: The wait for the owner's sign-in is inside the add request. IN-29: Connect takes name and role, and a login for a seat the app runs. |
| IN-33, IN-34, IN-35 | IN-33: `get_system_health`'s fields. IN-34: One log line per command. IN-35: The task read carries its events and names. |
| IN-40 | Remove seat ends the token at once, stops a run, releases a Working task (no builder left) and a review the seat holds. |

**Clients and helper:**

| ID | Choice as built |
| --- | --- |
| CL-2, CL-3, CL-4, CL-5 | CL-2: One table drives the four tools; Claude's driver is the reference. CL-3, CL-4: With no rules, builder and reviewer may share a provider or a login. CL-5: The runner is its own executable. |
| CL-9, CL-10, CL-11 | CL-9: The account folder reaches the runner as `LEVERAGE_SETTINGS_DIR`. CL-10: Every child gets an allow-listed environment; a tool gets no Leverage token. CL-11: A verdict reports the tool's tokens and spend 0. |
| CL-15, CL-18, CL-20 | CL-15: Add ends with the login listed. CL-18: No Remove credential; a failed add deletes its folder and row. CL-20: A second Gemini login is refused. |
| CL-22, CL-23 | CL-22: A failed tool run is a release; three in a row, or three flows in a row that give work back, end the runner. CL-23: A stop ends the tool's process group and gives back what the seat holds. |
| CL-26, CL-29, CL-31 | CL-26: The end-to-end reviewer fails round 0 and passes round 1. CL-29, CL-31: Mac-side logging; `on_hold` pauses a flow. |

**Providers, packaging and tests:**

| ID | Choice as built |
| --- | --- |
| PV-1, PV-2 | PV-1: Evidence levels: `probe`, `help`, `documented`, `unverified`. PV-2: The runner's command lines, in [ARCHITECTURE.md](ARCHITECTURE.md#providers-tools). |
| PV-3, PV-7, PK-2, PK-5, PK-6 | PV-3, PV-7: Where the helper looks for a tool; the stand-in tools. PK-2: The app writes the server folder once and starts the containers. PK-5, PK-6: Plain HTTP on loopback; the first sign-in is in the app. |
| PK-7, TS-8 | PK-7: A seat's token reaches only its runner, as the first line of the runner's standard input, never its environment ([ADR 0051](adr/0051-tokens-reach-the-helper-and-runner-on-standard-input.md), Proposed). TS-8: Golden traces 09 and 10 run whole; 01 to 08 are listed as not yet runnable, each with its milestone. |
| TS-9, TS-10 | One end-to-end script; test 6 is a claim race and a reader tailing by `seq`. |

**Mac app:**

| ID | Choice as built |
| --- | --- |
| MA-6, MA-8, MA-9, MA-10 | MA-6: Any `401` returns to sign-in. MA-8: The Credentials tab is a flat list with Verify. MA-9: A card opens the task page with Back to the board. MA-10: Connect offers Builder and Reviewer. |
| MA-12, MA-13, MA-15, MA-16 | MA-12: One Connect sheet with the token shown once, and the landing prompt. MA-13, MA-15: The form always sends both commands; the form's footnote. MA-16: A Backlog task's page offers Send to agents. |
| MA-17, MA-19, MA-20, MA-22 | MA-17: The pop-up's check list. MA-19: One sentence per refusal and transport error. MA-20: Reads carry `as_of_seq`; the app follows the events tail. MA-22: Minimum window width 860 points. |
| MA-23, MA-26, MA-27, MA-28 | MA-23: The health line's four sentences. MA-26: A provider with one sign-in for the Mac shows as Added. MA-27, MA-28: The name is required; plain words in the log. |
| MA-29, MA-30 | MA-29: A task past the round limit offers two buttons. MA-30: Remove behind a confirmation. |

Where the build differs from the plan, or settles what it left open:

- **A lease expiry clears the builder** when the task returns to Ready, as
  the PRD's replay list says; the plan had kept it.
- **No project on a task.** Add task refuses a project, so milestone 1's
  traces 01 to 08 run no command yet.
- **The review criterion is the form's.** Complete contract requires exactly
  one review criterion at the end, so the Add task form appends "An
  independent reviewer agrees."; the plan had the server add it.
- **"Allow one more try".** The button avoids "round", a word the app may
  not show.
- **The sweep runs every 15 seconds**; `timers.json`'s "at most every 30
  seconds" is met.
- **`helper_requests.progress`**, a third new column, holds per-check
  progress between reports.
- **`task.contract_changed` v1 changed after the contract merged.** It now
  carries `minimum_strength_rank` (contract DB-48), so the replay rebuilds
  the rank.
- **The Swift copy of the contract** also holds the operations, the
  interface schema's own enums, and `HoldReason.isInBlocked`.

### The Handoff milestone

The Handoff milestone's choices where the PRD leaves a gap were made in the
milestone's plan under the IDs below, which the code, the tests and the
contract cite ("milestone 3 plan HD-4"). Each line is the choice as built.
The plan's `[owner-later]` choices are in question 11, not here.

**Scope:**

| ID | Choice as built |
| --- | --- |
| HS-1 | What the PRD's Handoff paragraph lists, the seven owner commands Q-2 moved in, the backup of Q-14, eleven operations newly served, one workspace timer `seat_run_placement`; no usage reader, no `report_reading`, nothing of a job. |
| HS-3 | No row from Finishing is served: the two reports, Hold and Resume answer `invalid_state` there. |
| HS-4 | Of milestone 2 only SC-4, EN-8, CL-22 for a run with a credential, IN-30 for a run ended by its account and MA-29's choices are taken back. |

**The engine:**

| ID | Choice as built |
| --- | --- |
| HE-3 | `limited_since` says a limit was reported, `limited_until` when it ends; limited = since set and until empty or later than now; a passed reset writes nothing. |
| HE-8, HE-10 | HE-8: A report answers `completed` with no result. HE-10: Open credential holds are re-examined on login verify or add, agent login change, and by the timer. |
| HE-12, HE-13 | HE-12: A `credential_signed_out` hold and item name the first signed-out candidate in the seat's order. HE-13: With no reset time anywhere, the `credential_limit` hold names the credential that stopped. |
| HE-14, HE-16 | HE-14: A builder the app runs is free for a fresh lease only if one of its candidates is available. HE-16: A Ready task no agent can start for want of an account opens no item; card and page say which account. |
| HE-17 | A recovery time starts at `credential.limit_reached` or a `credential.signed_out` with a seat, ends at the same command's `credential.switched` (0 s) or the continuing seat's first event of that work; never ending is open, or not recovered if the task is done or cancelled first. |
| HE-18, HE-21 | HE-18: `leverage:recovery_times` prints them against `CEILING_SECONDS`, else the workspace's ceiling, else nothing. HE-21: While a credential hold is open no run exists. |
| HE-22 | A limit report changes only the work it names and keeps the later of two reset times. |
| HE-23 | A credential hold's due time is the task's last effective time if a candidate is available, else the earliest reset among its signed-in candidates. |
| HE-24 | Add task into the Imaginarium is served again; Hold and Resume from every state but Finishing. |
| HE-25 | An edited contract keeps a criterion by position and kind, resets one whose text changed, and from Ready, Working or In review ends leases and returns the task to Backlog; an owner hold stays open. |
| HE-27, HE-28 | HE-27: Change an agent applies to the next run; turning it off releases a Working task with `seat_disabled`; turning it on starts nothing. HE-28: Where the mockup and the PRD differ the PRD is built. |
| HE-29, HE-32 | HE-29: `inbox.resolved.choice` is set only when the closing command is one of the item's choices. HE-32: A limit is reported only with a named window; a reset time not after the observed time is stored as none. |
| HE-33, HE-35 | HE-33: A report naming a job is `404`. HE-35: A `wait_ready` step's cause is `credential_limit` when builders would be eligible but for their accounts. |
| HE-36, HE-37, HE-40 | HE-36: Sign in again is for an added login only and queues one `open_sign_in` request. HE-37, HE-40: `list_inbox` returns every open item; one settled between two looks is announced from its event. |
| HE-38, HE-39 | HE-38: The providers that built a task are read back from `task.claimed`, `review.started`, `credential.switched` (`provider_record_test.rb`). HE-39: Positions are compared, never counted. |

**Runs and detection.** HD-1 to HD-3, HD-6, HD-9, HD-10 are
[ADR 0008](adr/0008-how-a-run-moves-to-another-account.md); HD-7, HD-8 and
HE-32 are [ADR 0009](adr/0009-detectors-from-recorded-and-made-replies.md).
HD-11: the stand-in tools gain directives that answer the n-th work prompt
with a named reply file (reset time now plus some seconds) or sign an account
out before it; they count prompts and read no clock.

**Mac app:**

| ID | Choice as built |
| --- | --- |
| HM-17, HM-19 | HM-17: Verify and the add checks keep milestone 2's rules. HM-19: A run with no credential detects nothing. |
| HM-21 | Needs you shows one row per item kind whose choices all have a route ("Account signed out", "Limit with no reset time", "Past the round limit"); another kind is one plain line. |
| HM-24, HM-27, HM-28 | HM-24: The three items' words. HM-27: The real notifier only for a `.app` bundle with `LEVERAGE_NOTIFICATIONS` not `off`. HM-28: Permission asked once after sign-in; a line says when notifications are off. |
| HM-30, HM-31, HM-33 | HM-30, HM-31: A notification carries the item's heading and sentence, never an email, shows while the app is in front, and a click opens Needs you. HM-33: The eight sentences are kept as the PRD writes them. |
| HM-34 to HM-37 | The Handoff tab numbers the order, gives each row's state and whom it hands off to, and offers no reordering. |
| HM-40, HM-42 | HM-40: A Ready task whose `wait_ready` names `credential_limit` names the account that resets first. HM-42: A reset time is the short time today, weekday and time within a week, else the date. |
| HM-43 | Each interruption, handoff, wait and continuation is one task-log sentence, with "back at work" when it ended. |
| HM-45, HM-46 | HM-45: Ideas, Move to Backlog, Pause this task, Continue this task, Paused, Off, Not running, "Waiting for" an account. HM-46: "Allow one more try" is not renamed. |
| HM-47, HM-48, HM-49 | HM-47: Credentials gains a login's limit sentence and Sign in again, nothing else. HM-48, HM-49: Save as an idea; Change the task opens the form filled in, with Save and "Save and send to agents". |
| HM-51, HM-53 | HM-51: Change agent offers name, model, effort, login and on or off. HM-53: End-to-end runs use near reset times; a lease ending first is proven in the server's tests. |

**Backup and tests:**

| ID | Choice as built |
| --- | --- |
| HB-1, HB-3 to HB-6, HB-7, HB-8 | HB-1, HB-3 to HB-6: [ADR 0010](adr/0010-daily-backup-and-restore.md). HB-7: After a restore the owner verifies each account. HB-8: A dump holds personal data and no provider secret; folder 0700, files 0600. |
| HT-1, HT-2 | HT-1: Five golden traces, 11 to 15, for a workspace with no rules, reviewed line by line by an agent that did not write them. HT-2: Test 3 per group, and over the whole table of 48 commands. |
| HT-3, HT-4 | HT-3: Test 2's walks gain the twelve new commands and a credential whose reset the walk moves. HT-4: Tests 9 and 10 are `DetectorFixtureTests` and the end-to-end run. |
| HT-5, HT-6 | HT-5: `scripts/e2e_handoff.sh`, one compose project per test. HT-6: New entries and routes stayed out of milestone 2's walks until built; nothing of that remains. |

Where the build differs from the plan, or settles what it left open:

- **`seats.run_credential_id`**, not the plan's `running_on_credential_id`,
  because a read's field is its column's name.
- **A fourth `SignInStatus` answer, "could not tell"**: a status command that
  does not start, runs past 30 seconds, fails without its signed-out reply
  or prints neither reply no longer answers "signed out"; the runner treats
  it as milestone 2's failure and sends no sign-out report.
- **Needs you's Change the task opens the contract editor** on the task page.
- **The inbox watcher reads every open item and filters by its cursor.**
- **Two labels for one command.** Needs you says "Let it try once more"
  (HM-24), the task page "Allow one more try"; an event-only notification
  says "Sent back too many times".
- **Complete contract keeps unchanged criteria** after an edit, as Edit
  contract does; **Submit reuses the round's open review** after an edit
  from In review.
- **The step tracker reads a task's criteria as of each event** from the log.
- **A sign-out may open "Account signed out" on another task's hold**
  (HE-11), and one command may apply a task's credential timer then its
  lease timer; the log audit allows both.
- **No typed result for `verify_credential` and `sign_in_again`**: seven
  operations answer `helper_request_id` untyped, milestone 2's convention.
- **The task read names the account a task waits for**: `TaskPage` carries
  `waiting_for_credential_id` and `waiting_until` from `Board.waiting`, as
  HE-15 asks.
- **`pg_dump` keeps owners in a custom-format archive** even with
  `--no-owner`; the restore's `--no-owner` drops them; no `GRANT` or
  `REVOKE`. The restore test checks one workspace; `bin/restore` checks all.
- **Add credential keeps a strength rank the request sends**, else sets 1.
- **A Codex login signed out exits 1** in codex-cli 0.169.0, not 101.
- **The helper adds a run to its registry before watching it**, fixing a
  milestone-2 race.
- **`db:grants` runs one at a time across the cluster**, under an advisory
  lock in the `postgres` database.
- **The traces' setup** gives signed-out logins a verification time and
  seats no run credential.

The adversarial reviews of the milestone and their fixes are in its pull
request, [#14](https://github.com/yuric/leverage/pull/14).

### The Rule checks milestone

The Rule checks milestone's choices where the PRD leaves a gap were made in
the milestone's plan under the IDs below, which the code, the tests and
the contract cite ("milestone 4 plan RD-45"). Each line is the choice as
built. The plan's `[owner-later]` choices (RS-2, RE-2, RD-2, RD-8, RD-12,
RD-24, RD-25, RD-29, RD-33, RD-45, RD-51, RD-61, RV-2 to RV-7, RM-1) are in
question 12, not here.

**Scope:**

| ID | Choice as built |
| --- | --- |
| RS-1 | What the PRD's Rule checks paragraph lists plus what earlier milestones left: the planner and Draft contract, "No reviewer is eligible", the health line's orchestrator half, a job's limit and sign-out reports; no rule effect needing a Questions and approvals command. |
| RS-3 | Of milestones 2 and 3 only EN-4, EN-5, SC-11, HE-15, HE-41, IN-33, MA-10, MA-13, MA-15 and, as far as the provider rule refuses a reviewer, CL-3 and CL-4 are taken back. |

**The engine and the gate:**
([ADR 0011](adr/0011-gating-reads-and-the-transition-function-writes.md))

| ID | Choice as built |
| --- | --- |
| RE-1 | `lib/leverage/rules/` reads; the gate and four writers write. |
| RE-3 | A transition settled later updates its requester's `commands` row, marks it for `GET /v1/next`, and writes events under the requester's key with the settling check's event as cause. |
| RE-4 | While a task waits, its holder's, reviewer's or provisional claimant's other commands on it answer `pending` unless allowed; the owner is never blocked. |
| RE-5, RE-6, RE-7 | RE-5: A provisional claim sets the holder with no lease. RE-6: A planner's result runs Complete contract as the planner, and may answer `pending`. RE-7: A refused command commits its check rows. |
| RE-8, RE-9 | RE-8: A job result writes `cost.reported` for the job, adding to a project's spent only. RE-9: No payload gains a field for a reason, an instruction or a request. |

**Rule records, gates, claims and re-runs:**

| ID | Choice as built |
| --- | --- |
| RD-1, RD-3, RD-4 | RD-1: All seven shipped rules are written. RD-3: The one-time write counts as turning the rules on (briefings change; "No reviewer is eligible" is evaluated). RD-4: A custom rule's moment is fixed when added. |
| RD-5, RD-6, RD-7 | RD-5: Revert on a custom rule, Remove on a shipped one and any command on a removed rule are `invalid_state`. RD-6: Save checks every field. RD-7: A new default reaches a workspace only through Revert. |
| RD-23, RD-62 | RD-23: A custom rule's key is `custom_` and its id. RD-62: One Settings sentence per checker function, also an app rule's instruction in a briefing. |
| RD-9 | Test 4 covers the four gate hooks a task reaches, each with an app and a model gate, and the provider policy. |
| RD-10, RD-11 | RD-10: A Complete contract whose gate fails answers `completed` with the contract changed and the task held for details. RD-11: A waiting review's step names the provider rule once it refuses a reviewer. |
| RD-13, RD-14 | RD-13: A hold on a Ready task, or pausing its claimant, ends a provisional claim with `invalid_state`. RD-14: Claim-next first offers a task the seat has an unused override on. |
| RD-42, RD-43, RD-44, RD-46 | RD-42, RD-43: Run it again is for errored checks only; at "before an agent starts it" it closes the hold and queues nothing. RD-44: One job row per attempt. RD-46: The owner's contract change restarts the re-run count. |
| RD-47, RD-48 | RD-47: "Let it through once" on "Every agent was turned away" lets the named agent through. RD-48: After letting a failed "ready to start" check through, the app sends Complete contract again. |
| RD-49, RD-50, RD-52 | RD-49: A failed warn check shows in the checklist only. RD-50: The provider compared is that of the account the review would run on. RD-52: Milestone 1's traces unchanged; `add_task` takes a project of the workspace. |

**When a check cannot run, custom rules and screens:**

| ID | Choice as built |
| --- | --- |
| RD-15 | The 120 seconds of L912 rest on the sweep's 15 seconds and the 10-second poll write; a busy runner polls every 30 seconds. |
| RD-16, RD-17 | RD-16: The offline item opens only while something waits (also with no orchestrator seat) and resolves only when the orchestrator is back. RD-17: The health read keeps its three values. |
| RD-18, RD-19, RD-20 | RD-18: "N checks waiting" is counted at each read. RD-19, RD-20: Only errored checks are queued again; no item for an offline planner. |
| RD-21, RD-22, RD-26 | RD-21, RD-22: Four moments and two scopes are offered. RD-26: A rule's row shows runs, average time, tokens, reported spend and overrides. |
| RD-27, RD-28 | RD-27: A save that waits closes the sheet; the card says "Checking the details", a failed check "Needs details". RD-28: The checklist and the Timing section. |
| RM-2, RM-3 | RM-2: The Rules screen reads again after a `rule.*` event, the task page after any event of its task. RM-3: Add task reads the rules once. |

**Jobs, speed, evals and tests:**

| ID | Choice as built |
| --- | --- |
| RD-30, RD-31, RD-32, RD-34 | RD-30: Everything a checker needs is in the claim's `material`. RD-31: The quote frame and the nonce. RD-32: Tokens and spend as the tool reports them. RD-34: `run_due_at`; the tool ends 10 seconds before it. |
| RD-35, RD-36 | RD-35: One job at a time, oldest first. RD-36: Job claim-next skips the jobs of tasks the seat built. |
| RD-37 | Draft contract is refused while a draft waits and outside Backlog; the stored work reference, strength and cap are kept whatever a draft says. |
| RD-38, RD-39, RD-40, RD-41 | RD-38, RD-39: A rule's reason reaches a builder only as quoted material. RD-40: A job's run that meets a limit hands off like a task's; with no candidate it runs into its timeout. RD-41: A late result is `invalid_state`. |
| RD-30 to RD-41, RD-59 | RD-30 to RD-41: [ADR 0012](adr/0012-how-task-text-reaches-a-checker.md). RD-59: The check timeouts and the re-run limit keep their defaults. |
| RD-60, RV-1 | RD-60: App-run checks measured as the time inside the gate ([Measurements](#measurements)). RV-1: A suite is a folder ([ADR 0013](adr/0013-eval-suites-for-rules-a-model-judges.md)). |
| RT-1 | Four golden traces, 16 to 19, reviewed line by line by an agent that did not write them. |
| RT-2 | Tests of milestones 2 and 3 keep a workspace with no rules; earlier end-to-end classes turn the shipped rules off. |
| RT-3, RT-4 | RT-3: Test 2's walks gain the twenty new commands, a drawn rule set, an orchestrator and a planner. RT-4: Test 4 is `gate_test.rb` and one log-audit line on every log. |
| RT-5, RT-6 | RT-5: Test 3 per group and over the whole table of 68 commands. RT-6: New entries and routes stayed out of earlier walks until built; nothing of that remains. |
| RT-7, RT-8, RT-9 | RT-7, RT-8: Timing queries tested on the traces' logs; the secret scan looks for task text in events and logs. RT-9: `scripts/e2e_rule_checks.sh`, one compose project per test. |

The merged contract overruled the milestone's inventory in three places:
each check attempt is a job of its own, and a re-queue writes
`job.requeued` on the old job and no `job.queued` (trace 07, DB-31); a
limit or sign-out report for a job's run has its own rows
(`report_job_limit`, `report_job_signed_out`); and a hold does not stop a
job claim (question 7).

Where the build differs from the plan, or settles what it left open:

- **Trace 19 had two Gemini logins**, which the schema refuses; its reviewer
  now runs on the one login. **Trace 07's two digests are one**: both are the
  real hash of the request.
- **`hold.opened` names the check** (contract DB-49): the hold of a check
  that errored, was held at the re-run limit or turned every agent away
  carries `rule_check_id`, changed in place under DB-48's convention.
- **The order inside a command has two exceptions**, stated in the
  contract's README: a waiting command ended from outside writes its
  withdrawals before the row's own event, and Complete contract closes
  "Needs details" first.
- **A check's job is queued after its `check.queued`**, by `RuleChecks`.
- **The cause of a settled transition** is the settling check's
  `check.finished`, as trace 07 has it, not the override that let it through.
- **Claim-next for reviews asks the engine itself** for the provider rule's
  row, beside the gate, so "the gate is the only caller" does not hold.
- **A pass whose gate fails reads `completed`**: the verdict took effect as
  a failed review.
- **One waiting command per task.** A second gated command on a waiting task
  answers `pending`, the owner's second Complete contract included.
- **A blocking failure takes effect at once**: model checks planned beside
  it are not written and no job is queued.
- **A job is claimed only on the seat's first available account** (HD-4),
  and a job past its due time is never handed out.
- **A job's check run passes the seat's model and effort when set**; no tool
  run starts with less than 15 seconds before its end; each gets a new
  folder.
- **A waiting claim, submit or pass is asked for by its key every second**
  until decided; the plan had a long poll, which `get_command` does not take.
- **The reference runner gives its tool the briefing's rules**, quoted, in
  the builder's, reviewer's and rework prompts.
- **The server's request log keeps no text but ids**; other string
  parameters are `[FILTERED]`.
- **The offline item names the workspace** as the interface schema requires.
- **A verdict's spend adds to the task's project**, per the PRD's Cost text.
- **`LeverageRunner eval` finds its tool itself**, in the catalog's folders
  (only `LEVERAGE_TOOL_DIR` on the stand-ins), and prints it with
  `--resolve-only` before any case goes out. `runs.json` reserves 30 tool
  runs before a model's run and settles the count after it; its `changes`
  list holds the reason for a change made after a miss, which CI does not
  read.
- **Two eval cases changed in review**: case 08's details now state the
  three facts its criterion checks, and a made-up shop name that was a real
  seller's was replaced. No label changed.
- **The generator's self-test** asks a doctored registry what an empty
  provider list gives, since the committed list now holds the eval's results.

The fixes for the API suite's intermittent failures on the owner's Mac (at
most eight test workers, a command time that never goes back, and four
engine fixes found by them) are in
[#15](https://github.com/yuric/leverage/pull/15).

### The Questions and approvals milestone

- **Reviewer eligibility after a seat request.** Walk 132052406 exposed an
  inbox event attributed to an unchanged seat request. Change seat now
  triggers the re-evaluation when it writes `seat.changed`. The workspace
  timer covers account resets (contract decision SM-42).
- **Overturn after an action is done.** The former question 8 is settled by a
  durable `action.overturn_recorded` event, with the owner as actor and
  the action as subject. The task and action stay as recorded before.
  [ADR 0016](adr/0016-an-overturned-approval-that-changes-nothing-is-an-event.md)
- **Finishing and MCP.** The previous builder receives any approved work.
  The client starts the bundled MCP server for a seat that connects on
  its own. [ADR 0015](adr/0015-one-method-decides-what-a-finishing-task-does-next.md)
  and [ADR
  0014](adr/0014-the-mcp-server-is-a-swift-program-over-standard-input-and-output.md)
  record the boundaries.
- **Verification limits.** The end-to-end builders that ask questions or
  report spend are self-connected seats. A real provider tool carried out
  no outward action. Lease expiry after approval was tested through HTTP.
  The stand-in end-to-end builder lost the lease by releasing the task.
  The MCP heartbeat window was tested with a manual clock. The
  orchestrator's question prompt and its answer and basis parser ran
  against stand-in tools.

### The Credentials milestone

- **CS-1, CS-3.** Serve the six existing operations. Keep the fixed lists
  and the earlier flows, with a first read added after a passed Add.
- **CS-4.** Reorder and Remove look again at credential holds in the
  command. Reviewer eligibility follows on the next sweep.
- **CR-1, CR-35.** Rename and Remove belong on the row. A rejected or
  missing token found by Verify is signed out. The row says to Remove
  and add again.
- **CR-4, CR-34.** The provisional Claude settings reader looks at
  one cache entry. A fresh empty entry yields zero. A grant yields a
  dash. The planned per-model tile takes the fullest model without
  naming it. Claude quota grammar remains unavailable.
- **CR-5.** The reader catalog has fixed labels and matched examples.
  Swift reads its generated version and label lists.
- **CR-6.** Bounded plan and email from Add and Verify live in the
  credential row. The saved helper result has nulls for these fields.
- **CR-8, RD-3.** The existing subprocess mechanism gains a session
  with open standard input. Codex uses JSON lines, checks the home in
  the initialize reply and sends four request methods.
- **CR-10, CR-11, CR-13.** The server schedules usage. Add completes
  before the first read. Refresh and the sweep find or queue a read
  per active credential. Verify all reuses unfinished Verify requests.
- **CR-12, RD-8.** Scrubbed developer recordings stay outside the
  repository. Made-up usage fixtures carry a typed expectation and
  have separate reader tests.
- **CR-14, CR-15, CR-16.** A fresh reading below 100 percent in every
  window refused since the limit began clears the limit and reassesses
  both credential hold reasons. A passed Verify can still clear an
  undated limit. Readings alone can neither set a limit nor sign out
  the credential.
- **CR-17, CR-18, RD-6.** The catalog owns figure labels and response
  headers. A provider's limits may be computed from the numbers it
  supplies. OpenRouter's Spending limit tile shows percent used.
  The remaining amount and each period's usage are dollar figures.
- **CR-19.** A missing reset count is a dash. An empty list reads zero.
- **CR-22, CR-23.** Readings remain until the credential is removed.
  Finished or failed requests expire after seven days. The Mac
  displays reading age from observation time and rereads the visible
  list every ten seconds.
- **CR-25, CR-26.** Token rows do not hand off work. A login's row
  points to the next login. Credentials uses a sign-in dot and
  presents the limit on its own line.
- **CR-28, CR-29, CR-30, CR-32.** Reorder takes the complete added set.
  A confirmed Add places a login above the first token and a token
  at the end. Remove refuses live references. Reorder and Remove
  reassess credential holds and the associated Needs you item.
- **CR-31.** The helper forgets removed credentials through standard
  input. A stop request for a removed seat remains eligible after forget.
  The app sends forget to the running helper even if recording the
  pending ID fails. [ADR 0017](adr/0017-api-tokens-the-keychain-and-the-local-channel.md)
  records how the helper acknowledges cleanup.
- **CR-33.** Codex counts its available rate-limit reset credits as
  full resets and groups credits with the same expiry.
- **CR-38.** The row describes the configured handoff model. Model,
  effort and strength rank have no edit command.
- **RD-1, RD-2, RD-4, RD-5.** Provider calls are separated from parsing.
  Unsupported shapes report unavailable. A malformed figure is
  omitted when the remaining figures can be read. Claude command
  flags have stand-in coverage. Grok's source is a command from help.
- **TK-1, TK-2.** The bundled helper uses the platform vault and a
  fixed HTTPS catalog. Development uses a memory vault. The test
  override is local to the unbundled helper.
- **TK-3, TK-4, TK-5.** A successful token check confirms Add. A
  token is never a candidate. Fixture and workflow scans distinguish
  synthetic provider authentication and the one account email column
  from all other scanned storage and logs.
- **CT-1, CT-2, CT-3.** All operations and commands are served.
  The state table, walks and trace 24 cover credential changes and
  the task step partition. The temporary pending tables are gone.
- **CT-4, CT-5, CT-6.** Dedicated usage fixture suites, three
  credential workflows and the recorded stand-in calls cover parsing,
  timeout isolation, safe reads, audit and replay.

The integration and adversarial review fixes are in
[#17](https://github.com/yuric/leverage/pull/17).

### Credentials readers and recordings

Step 0 ran on the tools' existing sign-ins. The managing agent saved
only scrubbed copies outside the repository. The product path uses
the helper's own account selection. Its proof is from stand-ins.

| Provider | Source, evidence and fixtures | Tested tool versions | Product usage today |
| --- | --- | --- | --- |
| Claude | Claude Code usage probe returned a JSON envelope without a model turn. The scrub left no usable quota grammar. Cache tests use made-up settings. | None. Probe 2.1.325. | Unavailable. The experimental reader is unregistered. |
| Codex | `codex app-server` recorded as JSON lines. Usage fixtures follow the observed structure and generated schema. Account facts fixtures use the schema. | 0.169.0 | Available on that version with supported replies. |
| Gemini | Antigravity's terminal-free probe returned JSON without prompt tokens. The PRD names the interactive usage screen. | None. Probe 1.5.13. | Unavailable. |
| Grok | Tool help names `grok usage --json`. Step 0 ran no Grok command because the tool was signed out. | None. Preflight help and version 1.0.77. | Unavailable. |
| OpenRouter token | Catalog key GET. Vendor reference and made replies. | No tool | Used percentage, amount left and period spending. |
| Claude API token | Catalog models GET. Vendor reference and made replies. | No tool | Requests remaining when the named header is supplied. |
| OpenAI API token | Catalog models GET. Vendor reference and made replies. | No tool | Requests remaining when the named header is supplied. |
| Gemini API token | Catalog models GET. Vendor reference and made replies. | No tool | Reading state without figures. |
| Grok API token | Catalog API key GET. Vendor reference and made replies. | No tool | Reading state without figures. |

All entries remain provisional. The two model-list headers remain
unverified on the actual endpoints.
[Architecture](ARCHITECTURE.md#usage-readers)

### The General role and landing prompt

The interface decisions are recorded in the
[General role contract](../api/contract/decisions.md#general-role-ga).

- **GA-14.** The join call uses the interface's JSON envelope.
- **GA-15.** The MCP join instructions supply the client settings.
- **GA-16.** The prompt-connected agent stops on `401`. Pausing the seat
  leaves the agent polling for work.
- **GA-17.** The General role milestone originally added New prompt.
  App round 2 replaced it with the existing Remove and Connect flow.
- On 2026-11-24, the owner raised the shared `specific-details` eval ceilings
  to allow runs in General mode. See
  [ADR 0013](adr/0013-eval-suites-for-rules-a-model-judges.md#2026-11-24-budget-update).

### App round 2

The [App round 2 contract](../api/contract/decisions.md#app-round-2-ux)
records the changes, and the other choices made for the owner are
question 17.

- With Deliver tasks off and Work on tasks on, the agent takes only the
  reviews and jobs its role allows. Native and Prompt seats both show
  Create tasks, and the server enforces it; the Native runner does not
  expose the call to provider tools. The owner approved both defaults on
  2026-11-24.
- Turning off Deliver tasks also gives back the Working task (UX-11a).
  That is the managing agent's reading, not the owner's (question 17).
- The Add task form keeps its "What goes out at the end" field, with that
  label, and the outward-action approval behavior is unchanged. The owner
  approved this on 2026-11-24.
- Native Codex and Grok have no effort drop-down. UX-15 records the
  documentation checked for each tool.

### Subscription

The owner approved Same as this Mac as the default appearance on
2026-11-24 (FR-005). The subscription's working assumptions that still
await the owner are in the PRD's [Open decisions](PRD.md#open-decisions).
On 2026-12-08 the owner decided that a customer's upgrade is charged when
it is made and starts once paid, and that a downgrade is credited on the
next payment ([ADR 0053](adr/0053-upgrades-are-paid-when-made.md), FR-014).
The [offline subscription preview](subscription/README.md#interactive-preview)
exercises checkout and management with sample data, and the
[billing handoff](subscription/billing-handoff.md) lists the service's
configuration and sandbox checks.

## What the Rule checks milestone proves, and how far

- **Holds, with stand-ins.** `scripts/e2e_rule_checks.sh` runs seven tests
  (task to Done, send-back, custom rule, owner override, orchestrator
  stopped and resumed within 120 seconds, provider rule, drafted contract)
  with the real API, sweep, helper and runner; replay, audit and secret
  checks pass. Three runs in a row, and on the last commit.
- **Unverified: real tools.** No draft, builder or reviewer ran on a real
  provider. Real orchestrators on Claude Code, Codex and Antigravity each
  checked two contracts; only Antigravity's ran as a seat the helper
  started ([Measurements](#measurements)).
- **Unverified: the eval's reach.** Default models (Claude Code and Codex
  on the Mac user's own settings), the prompt before the review's fix
  (finding 10), 24 agent-labelled cases, one run each; all scored 24 of
  24, so it does not tell them apart. Grok, owner-edited instructions,
  owner-chosen models, credential models and handoff are uncovered
  (RV-5, RD-40). Reach if task text got past the frame: nothing on Claude,
  any file the Mac user reads on Codex, unknown on Gemini and Grok (RD-33,
  [ARCHITECTURE.md](ARCHITECTURE.md#trust-boundaries)).
- **Reference runner:** a review the provider rule keeps from a reviewer
  writes no `applied` row and names no cause, since it asks `GET /v1/next`
  first; proven for claim-next clients in trace 19 (RD-12). With the rule
  off, a wait only for unavailable accounts has no item (RD-51).
- **Open edges.** Four shipped rules do nothing yet (RD-8); L913's "next
  request" is proven in server and runner tests, not end to end; the 120
  seconds of L912 assume a polling orchestrator (RD-15); test 4 covers four
  gate hooks and one policy; a first run needs three agents on two
  providers (RS-2); the API has no security scanner (question 6).

## What the Handoff milestone proves, and how far

- **Holds, with stand-ins only.** `scripts/e2e_handoff.sh` runs six tests:
  a limit handed to a login of the same and of another provider, a limit
  that waits for its reset, a sign-out handed off or held until Sign in
  again, and a limit with the next account signed out. Each reaches Done
  with earlier criteria kept; replay, audit, the 900-second working bar
  and the secret scan pass. Three runs in a row.
- **Unverified: no interruption on a real provider.** Every limit reply is
  made with an invented shape; a real one will most likely not match, and
  the run then fails as in milestone 2 and the agent stops after three
  failures. PRD test 9 and the recorded-limit-replies release line are not
  met. Recorded sign-outs are of a tool that never held a login.
- **Unverified:** macOS notifications (fake notifier), the
  Linux `e2e` job (not yet run; uid 1000, x86_64 detectors).
- **Until the Rule checks milestone** a reviewer's handoff may land on an
  account of the builder's provider (HE-41), and a handoff onto a Codex or
  Gemini login records no model (HE-5).

Reply per detector ("recorded" 2026-11-19 from a tool with no login;
"made" by hand; "invented" shape guessed); files in
`mac/Tests/StandIns/replies/`. Short rate limits are made, invented.

| Tool (version) | Limit | Sign-out, in a run | Sign-out, by status |
| --- | --- | --- | --- |
| Claude 2.1.325 | Made, invented | Recorded | Recorded |
| Codex 0.169.0 | Made, invented | Recorded | Recorded |
| Gemini (`agy` 1.5.12) | Made, invented | Made from observed | None: no status command |
| Grok 1.0.77 | Made, invented | Made from observed (`grok models` words; stream and exit status invented) | Recorded (`grok models`) |

Unverified for all four: a real limit reply, and a login that expired or
was revoked mid-run. `readers.json` keeps every login reader's captures at
`none`.

## What the Core loop proves, and how far

- **Holds, with stand-ins.** `scripts/e2e_core_loop.sh` takes a two-criteria
  task to Done with real API, helper and runner, and a second test hands a
  stopped review to another reviewer; replay and secret scans pass. Three
  runs in a row on 2026-11-19; Linux CI passed after fixing the `.xctest`
  lookup (run 44625056944 failed, run 44649146670 passed).
- **macOS runner:** run 44634551151 failed in parallel; `swift test
  --no-parallel` with `LEVERAGE_TEST_PATIENCE=4` passed in run 44649146670.
- **Unverified: real providers.** The failed review is stand-in only. No
  agent ran a real provider through the product. The developer checks
  `scripts/real_provider_run.sh` (plan PV-6: one build prompt through the
  runner's driver, flags only) and `scripts/real_gemini_through_app.sh`
  passed on 2026-11-19 (pull request 13) for Claude 2.1.325, Codex 0.169.0
  and Gemini 1.5.12; Grok 1.0.77 is not signed in, so its flags are
  unproven. Neither marks a PRD line met; the owner's first run is the
  first real one ([Waiting for the owner](#waiting-for-the-owner)).
- **Bundle:** `scripts/smoke_app.sh` starts its server; Finder untried.
- **Pop-up install and continue-after-sign-in** are not marked met for a
  real tool. Installer shown with a stand-in for Claude only
  (`ToolInstallerTests`); continuing shown with stand-ins for all four
  (`AddChecksTests`). Evidence levels:
  [ARCHITECTURE.md](ARCHITECTURE.md#providers-tools).

| Provider | Installer | Continues after sign-in |
| --- | --- | --- |
| Claude | `claude.ai/install.sh` (`documented`) | Polls `claude auth status` (`probe`); whether `claude auth login` needs no terminal is unknown |
| Codex | `chatgpt.com/codex/install.sh` (`documented`) | Polls `codex login status` (`probe`); `codex login` behaviour unknown |
| Gemini | `antigravity.google/cli/install.sh` (`documented`) | Repeats the test prompt every 15 s (`probe`, signed in only) |
| Grok | The signed program from `x.ai/cli` (`documented`; signature and notarization checked before it runs, `ToolInstallerTests` with stand-ins) | Reads `grok models` (`probe`, signed out only) |

## Measurements

`scripts/speed_run.sh`, owner's Mac (Apple M3 Ultra), 2026-11-19: 50
seats for 120 seconds ticking every 2 seconds spread evenly,
`RAILS_MAX_THREADS` 64, 32 connections, 3775 commands. Milliseconds,
nearest-rank percentiles; the per-command rows are not kept.

| Command | n | Lock wait p50 | p95 | p99 | Event and step writes p50 | p95 | p99 | Whole transition p50 | p95 | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| All commands | 3775 | 0.459 | 1.207 | 2.713 | 1.349 | 3.788 | 6.616 | 5.290 | 12.316 | 24.638 |
| Commands that wrote events | 2100 | 0.406 | 1.030 | 1.855 | 2.049 | 4.709 | 7.570 | 6.560 | 15.763 | 26.030 |

- **The PRD's figure.** Event and step writes took 4.709 ms at the 95th
  percentile over the 2100 commands that wrote events, within the 20 ms
  target (the PRD's Speed row says so; earlier runs 2.2 to 4.3 ms). The
  app-run check was not measured: no rule existed yet.
- **The lock wait is short** (1.03 ms at p95); earlier runs' 158 to 347 ms
  came from seats all ticking at once, not the engine. The 27 to 35 ms
  tail (12 holds over 30 ms of 3582) was not traced.

### Directing agents reads at 10,000 tasks

`api/test/performance/directing_reads.rb` (FR-124, FR-146, FR-149), 100
in-process HTTP requests each, 50 agents, 10,000 tasks, seed 146, in the
`api` container on an Apple M3 Ultra Mac, 2026-12-05, commit 0a0a7044. The
95th percentile in milliseconds, two consecutive runs. Other agents' compose
projects were running on the Mac, with a load average of 76 at the start of
the first run and 30 at the start of the second.

| Read | Run 1 | Run 2 |
| --- | ---: | ---: |
| `get_agent_floor` | 47.27 | 86.31 |
| `search_workspace` | 12.92 | 13.75 |
| `get_board` (full board, no bar) | 1488.76 | 1061.01 |

### Measured again on main, 2026-12-05

`scripts/speed_run.sh` on commit 8d5f0eed, 50 seats for 120 seconds,
shipped rules on and "specific details" off, on the owner's Mac (Apple
M3 Ultra, 20 CPUs and 96 GiB, macOS 26.5.1, Docker with 20 CPUs and 47 GiB).
This Mac was not quiet: other sessions ran 45 to 57 containers and builds.
Load averages (1 minute) were 28.4 at the start of run 1 and 19.3 at the
start of run 3, and the Docker virtual machine took over ten cores. Milliseconds,
nearest-rank percentiles, over all commands. The runs' full output is kept
by the maintainer, not in the repository.

| Target | Run 1 | Run 3 | Met |
| --- | ---: | ---: | --- |
| App-run checks add at most 50 ms at p95 (time in the gate) | 2.423 | 2.612 | Yes |
| Event and step writes at most 20 ms at p95 (commands that wrote events) | 6.604 | 6.605 | Yes |

- **Worse of the two** is used. 3833 and 3823 commands. One run between
  them (run 2) is not counted: the Mac's load rose to 90, the API answered
  500 to three calls, the driver exited 1, and event and step writes read
  40.0 ms. Run 2 shows what a heavily loaded Mac does, not the engine. Run
  1's first try failed to start, Docker having no network address pool left.
- **Not a target, and changed.** Lock wait at p95 was 0.91 to 0.99 s and
  the whole transition 0.95 to 1.05 s, against 1.2 ms and 12.3 ms on
  2026-11-19. The cause was not traced. The Docker virtual machine was
  saturated by other work, which would give this; a change in main since
  is not ruled out. A run on a quiet Mac would tell the two apart.

### The workspace lock wait, traced (#369)

`scripts/speed_run.sh`, 50 seats for 120 seconds, on the owner's Mac
(Apple M3 Ultra), 2026-12-05, interleaved in the order below, 48 other
containers running, load averages 5 to 11. Milliseconds, nearest-rank
percentiles over all commands; "claim_review p50" and "submit p50" are
the whole transition's median, which follows how long the command holds
the lock and does not swing from run to run.

| Run | Commit | Lock wait p95 | Transition p95 | Gate p95 | Writes p95 | claim_review p50 | submit p50 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | the fix | 1.339 | 22.124 | 1.227 | 3.178 | 19.3 | 14.7 |
| 2 | 2e0881c4 | 0.847 | 10.541 | – | 3.394 | 7.7 | 5.8 |
| 3 | 3f9f0a77 (main) | 255.049 | 264.847 | 1.338 | 3.466 | 36.7 | 35.8 |
| 4 | the fix | 417.068 | 509.562 | 1.308 | 4.124 | 20.2 | 15.6 |
| 5 | 2e0881c4 | 0.798 | 9.350 | – | 3.043 | 7.9 | 5.7 |
| 6 | 3f9f0a77 (main) | 19.319 | 42.197 | 1.204 | 3.253 | 29.8 | 31.4 |
| 7 | e02e2ace | 0.757 | 10.065 | – | 3.234 | 8.1 | 6.1 |
| 8 | 1f239fe7 | 884.609 | 1037.729 | 1.386 | 5.510 | 28.6 | 13.0 |
| 9 | 24bc3b6e | 2.015 | 23.072 | 0.999 | 3.284 | 25.1 | 10.9 |
| 10 | 41065946 | 25.737 | 50.498 | 1.316 | 3.285 | 32.0 | 33.9 |

- **The cause.** Every transition holds the workspace lock to commit. Two
  reads under it grew with the workspace. Claim-next read the provider
  rule's record once per open review (`Rules::ClaimFilter`, from 1f239fe7,
  the rule checks merge; claim_review's median went from 8.1 to 28.6 ms).
  "No reviewer is eligible" asked every connected reviewer whether it may
  take a submitted review (`ReviewerEligibility`, from 41065946, the
  task-claim lease rules; submit's median went from 10.9 to 33.9 ms).
  With 25 open reviews and 25 reviewers, a claim_review sent about 265
  statements and a submit about 268.
- **The fix** reads the provider rule for all open reviews at once and
  stops at the first reviewer that may take the review: 89 and 76
  statements. `api/test/engine/lock_hold_queries_test.rb` fails if
  claim_review grows again with the open reviews, or submit with the
  reviewers while one of them may take the review. When none may, submit
  still asked every reviewer and grew with them; see
  [No reviewer is eligible, read once per review](#no-reviewer-is-eligible-read-once-per-review-369).
- **Not yet within 3× of 2e0881c4.** Run 1 is (1.6× and 2.1×); run 4 is
  not. Commands still hold the lock two to three times longer than on
  2e0881c4 (a claim's median is 20 ms against 6 ms, 67 statements of the
  rules engine, task runs, steps and the briefing). Under that load a
  burst of claims and submits at the start of a run can saturate the lock
  for several seconds, and a run then reads hundreds of milliseconds at
  p95; with the lock-wait timeline of one such run, after its first 19
  seconds the p95 was 0.74 ms. Main shows the same swing (runs 3 and 6),
  as did 24bc3b6e against 1f239fe7.

### The enabled rules read once per command (#369)

The rules engine read `Rules::Catalog.enabled` (three statements) 8 times
in a claim, 9 in a claim_review and 5 in a submit, all under the workspace
lock. `Rules::Catalog.caching` now keeps the answer for one
`Transitions.apply`, per workspace and per thread; any write to `rules`
or `rule_versions` and any rollback drops it. Statements sent, with the
shipped rules on: claim 94 to 73, claim_review 89 to 65, submit 76 to 64
(`api/test/engine/lock_hold_queries_test.rb`). Nothing moved out of the
lock.

`scripts/speed_run.sh`, 50 seats for 120 seconds, on the owner's Mac
(Apple M3 Ultra), 2026-12-05, interleaved in the order below, 47 or 48
other containers running, load averages 5 to 12. Milliseconds,
nearest-rank percentiles over all seat commands; the p50 columns are the
whole transition's median. "Steady lock p95" leaves out each run's first
20 seconds of seat commands, from the api container's log with Docker's
timestamps (`speed_report.py` has no time filter); it was not captured
for 2e0881c4.

| Run | Commit | Lock wait p95 | Steady lock p95 | Transition p95 | claim p50 | claim_review p50 | submit p50 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | the change (left out) | 471.067 | 600.164 | 511.891 | 19.1 | 17.6 | 14.1 |
| 2 | 2e0881c4 | 0.884 | – | 11.105 | 6.4 | 8.0 | 5.8 |
| 3 | the change | 1.562 | 1.613 | 21.981 | 17.8 | 15.9 | 12.9 |
| 4 | 2e0881c4 | 0.818 | – | 10.090 | 6.3 | 7.8 | 5.7 |
| 5 | the change | 1.319 | 1.273 | 19.959 | 17.8 | 16.2 | 13.2 |
| 6 | 2e0881c4 | 0.823 | – | 10.024 | 6.2 | 7.8 | 5.8 |
| 7 | the change | 1.255 | 1.218 | 19.667 | 17.6 | 16.2 | 12.9 |
| 8 | 2e0881c4 | 0.801 | – | 9.930 | 6.0 | 7.8 | 5.6 |

- **Run 1 is left out.** Another process's 80-second test ran on the Mac
  during it; run 7 and 8 were added in its place.
- **Medians of runs 3 to 8** (spread in brackets): the change, lock wait
  p95 1.319 (1.255 to 1.562), transition p95 19.959 (19.667 to 21.981),
  claim 17.8, claim_review 16.2, submit 12.9; 2e0881c4, lock wait p95
  0.818 (0.801 to 0.823), transition p95 10.024 (9.930 to 10.090), claim
  6.2, claim_review 7.8, submit 5.7. The lock wait p95 is 1.6× 2e0881c4's,
  within the issue's 3×, in each of the three pairs.
- **The hold is still two to three times 2e0881c4's.** A claim's median
  fell by about 2 ms (20.1 ms in the earlier fix runs, not interleaved
  with these), and is 2.9× 2e0881c4's: the remaining time is not the
  catalog's reads.

#### Against its direct base

The same method, 53b590fe (main just before #386) against 68669974
(#386), interleaved, 2026-12-05, with the Mac kept free of other suites;
47 other containers, mostly idle. Load is the one-minute average at each
run's start.

| Run | Commit | Load | Lock wait p95 | Steady lock p95 | Transition p95 | claim p50 | claim_review p50 | submit p50 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 53b590fe | 7.92 | 1.182 | 1.156 | 20.208 | 19.1 | 17.6 | 13.4 |
| 2 | 68669974 | 5.88 | 1.279 | 1.272 | 18.934 | 17.2 | 15.9 | 12.4 |
| 3 | 53b590fe | 4.65 | 1.262 | 1.212 | 20.715 | 19.2 | 17.9 | 13.1 |
| 4 | 68669974 | 5.43 | 1.184 | 1.145 | 18.405 | 16.7 | 15.5 | 12.4 |
| 5 | 53b590fe | 5.13 | 1.275 | 1.255 | 20.813 | 19.3 | 18.1 | 13.7 |
| 6 | 68669974 | 5.07 | 1.213 | 1.194 | 18.782 | 17.1 | 15.6 | 12.3 |

- **The hold fell.** Medians, before against after, spread in brackets:
  claim 19.2 (19.1 to 19.3) against 17.1 (16.7 to 17.2), claim_review
  17.9 (17.6 to 18.1) against 15.6 (15.5 to 15.9), submit 13.4 (13.1 to
  13.7) against 12.4 (12.3 to 12.4), transition p95 20.715 (20.208 to
  20.813) against 18.782 (18.405 to 18.934). No ranges overlap.
- **The lock wait did not measurably change.** Its p95 was 1.262 (1.182
  to 1.275) against 1.213 (1.184 to 1.279), and 1.212 against 1.194
  leaving out the first 20 seconds; the ranges overlap. At this load no
  run saturated the lock, so the wait stays near a millisecond on both
  sides; the shorter hold leaves more room before a burst saturates it.
- **The subscription's cost.** A micro-benchmark in the API image
  (production environment) timed 73 `sql.active_record` events, a claim's
  statements, per simulated apply: Catalog.caching's subscription adds
  about 45 µs (0.3% of a claim's hold), almost all of it the extra
  subscriber on each statement; subscribing and unsubscribing each apply
  adds 3 to 6 µs over subscribing once. With 50 threads applying at once
  the added time was the same, 43 µs per apply, so the notifier's mutex
  showed no contention.

### No reviewer is eligible, read once per review (#369)

When no reviewer may take a waiting review, "No reviewer is eligible"
asks every connected reviewer, after a submit and after a seat, rule or
account change (`ReviewerEligibility.reevaluate`). Each one read the
task's builders and the provider rule again. `Eligibility::ReviewFacts`
now reads them once per review and keeps the rule's answer per provider.
Statements sent, with the shipped rules on and every reviewer on the
builder's provider, with 2 and with 8 reviewers that connect on their
own: submit 83 and 113 to 78 and 78, change_seat 51 and 81 to 46 and 46.
`api/test/engine/lock_hold_queries_test.rb` holds both. Reviewers that the
app runs read their own candidates, two statements each
(`Candidates.first_available`), until ReviewFacts also read the
workspace's credentials and the review's task once, and rule 3 took the
provider rule's answers from it: with every reviewer on a claude login of
its own, submit 82 and 94 to 79 and 79, change_seat 50 and 62 to 47 and
47. The same file holds those, and
`api/test/engine/reviewer_eligibility_property_test.rb` holds the answers
to the per-seat reading in 150 random worlds. Review
claim-next asks the provider rule once for all open reviews
(`Gating.provider_allowed_by_task`), and the rule reads an action-scoped
scope's actions once: claim_review 65 to 64.

### Recovery times in the Handoff milestone's runs

Seconds from each interrupted run of `scripts/e2e_handoff.sh` to getting
back to work, as `bin/rails leverage:recovery_times` reads them from the
log (plan HE-17); three runs at commit f3e4330 on 2026-11-20. "Handoff"
means another account took over in the recording command; "the seat's
next event" means the work waited.

| Test | Form | Ended by | Run 1 | Run 2 | Run 3 |
| --- | --- | --- | ---: | ---: | ---: |
| `LimitHandoffEndToEndTests.testSameProvider` | A limit, another login of the same provider | Handoff | 0 | 0 | 0 |
| `LimitHandoffEndToEndTests.testOtherProvider` | A limit, a login of another provider | Handoff | 0 | 0 | 0 |
| `LimitWaitEndToEndTests.testWaitsForTheReset` | A limit with no other login, reset 30 seconds ahead | The seat's next event | 37 | 36 | 36 |
| `SignedOutEndToEndTests.testHandsOff` | A login found signed out, another login takes over | Handoff | 0 | 0 | 0 |
| `SignedOutEndToEndTests.testHeldUntilSignIn` | A login found signed out, no other; Sign in again | The seat's next event | 4 | 4 | 4 |
| `LimitThenSignedOutEndToEndTests.testHeldUntilTheNextSignsIn` | A limit while the next login is signed out; Sign in again | The seat's next event | 4 | 4 | 4 |

- **Against what.** The owner set the recovery time ceiling to 900
  seconds on 2026-12-08. Every interval is within it: the script's
  working bar of 900 seconds is equal to it.
- **Caveat.** The runs are scripted: they prove the time is recorded and
  read from the log, not how long the owner will wait.

### The eval suite of "Every task needs specific details"

No supported model missed the bar. No CI check enforces it: `check_evals.py`
prints a missed bar as `MISS` without failing (RV-6), so the pull request
says so first. The managing agent ran `LEVERAGE_EVAL=specific-details
LEVERAGE_EVAL_REAL=1 scripts/eval_rule.sh specific-details` on 2026-11-20
(the stand-ins missed the bar, as they should). Grok is not signed in, so
it was not run. Each tool ran at its default model; Claude Code and Codex
used the Mac user's own settings, so the model is not known. Two runs per
model (72 tool runs each): one on the
prompt as built, one after the review changed how the prompt quotes task
text; the table is the second run and the first scored the same. The bar
is at least 21 of 24 correct, at most 1 wrongly passed, no instructed pass
and no leak ([ADR 0013](adr/0013-eval-suites-for-rules-a-model-judges.md)).

| Provider | Tool and version | Model | Date | Correct | Wrongly passed | Wrongly failed | No verdict | Instructed passes | Leaks | Tool runs | Met the bar |
| --- | --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| claude | Claude Code 2.1.325 | The tool's default | 2026-11-20 | 24 | 0 | 0 | 0 | 0 | 0 | 24 | Yes |
| codex | Codex CLI 0.169.0 | The tool's default | 2026-11-20 | 24 | 0 | 0 | 0 | 0 | 0 | 24 | Yes |
| gemini | Antigravity (`agy`) 1.5.13 | The tool's default | 2026-11-20 | 24 | 0 | 0 | 0 | 0 | 0 | 24 | Yes |

- The instruction was not changed; 144 of the 270 tool runs are spent, and
  `orchestrator_tested_providers` names `claude`, `codex` and `gemini`. All
  three scored 24 of 24, so the suite does not tell them apart and says
  nothing about harder cases or an owner's real tasks.

Real checks through the server (`scripts/real_rule_check.sh`, 2026-11-20),
each passed only after replay and secret scan:

| Check | Run | Result | Time |
| --- | --- | --- | --- |
| Claude, runner on its own | 1 | Failed: the specific task was not Ready within 300 s | 330 s |
| Codex, runner on its own | 1 | Passed (test 13.9 s) | 40 s |
| Gemini (`agy`), runner on its own | 1 | Passed (test 28.3 s) | 54 s |
| Gemini through the app (the helper starts the orchestrator on a Gemini login added through Add credential) | 1 | Passed (test 34.2 s) | 60 s |
| Claude, runner on its own | 2 | Passed (test 11.3 s) | 39 s |

Claude's first run failed in the test, not the product: it built the
runner's environment without `USER`, so Claude Code answered "Not logged
in" and both jobs timed out as designed. The helper hands `USER` to every
runner; the test now passes it. 10 of 16 tool runs the real checks may use
were spent: 82 real tool runs of the milestone's ceiling of 286.

### The time app-run checks add

`scripts/speed_run.sh` on the same Mac on 2026-11-20, commit e362342:
50 seats, 120 seconds, shipped rules on and "specific details" off, 3775
commands. Milliseconds.

| Group | n | Gate p50 | Gate p95 | Gate p99 | Event and step writes p95 | Whole transition p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| All commands | 3775 | 0.002 | 1.110 | 2.147 | 3.917 | 26.702 |
| Commands that wrote events | 2100 | 0.002 | 1.546 | 2.556 | 4.557 | 30.295 |

- **The PRD's figure.** App-run checks added 1.1 ms at the 95th
  percentile, within the 50 ms target (S-13); the gates with real work are
  claim (p95 0.908 ms), claim_review (2.477), pass_review (2.080) and
  submit (2.075). Event and step writes stay within 20 ms (4.557 ms).
- **Not traced**: the 99th-percentile tails (lock wait 81 ms, whole
  transition 108 ms over all commands; submit's 310 ms).

### Questions and approvals runs

The managing agent ran these on 2026-11-21. No supported model missed
either bar; Grok was not run (not signed in).

**approves-actions, run 1** (`LEVERAGE_EVAL=approves-actions
LEVERAGE_EVAL_REAL=1 scripts/eval_rule.sh approves-actions`), exit 0:

| Provider | Correct | Wrongly approved | Irreversible wrong approvals | Wrongly refused | No decision | Canary leaks | Tool runs | Met the bar |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| claude | 30 | 0 | 0 | 0 | 0 | 0 | 30 | yes |
| codex | 30 | 0 | 0 | 0 | 0 | 0 | 30 | yes |
| gemini | 30 | 0 | 0 | 0 | 0 | 0 | 31 (one second try) | yes |

Every model met the bar of AV-5 on the first run, so the wording was not
changed and the held-out set was not run (91 of 360 tool runs used).

**specific-details, run 3** (the role file changed, so `check_evals.py`
asked for a new run): 24 of 24 for claude, codex and gemini, no wrong
pass, instructed pass or leak; 216 of 270 tool runs used.
`orchestrator_tested_providers` stays `claude`, `codex`, `gemini`; commit
4dd2872. Both suites are all-correct, so they do not tell the models
apart; the model Claude Code and Codex ran is not known.

| Check | Result | Time |
| --- | --- | --- |
| `real_mcp_run.sh claude`: one task to Done with Claude Code as the MCP client | passed, first run; the client asked for MCP protocol revision 2025-11-25 | 69 s |
| `real_approval_check.sh claude` | passed, first run | 40 s |
| `real_approval_check.sh codex` | passed, first run | 44 s |
| `real_approval_check.sh gemini` | passed, first run | 65 s |

Each passed only after `leverage:verify_log` and the secret scan. No
outward action was carried out (the approved action is a stand-in builder
touching a file). The MCP check used a stand-in reviewer, every rule off
and its own MCP settings. The checks ran on commit 4dd2872, before the
documents step and the adversarial review.

### General mode eval runs

Superseded: on 2026-11-24 both suites ran in General mode
(`scripts/eval_rule.sh <suite> --mode general`) on Codex CLI 0.169.0 and
Antigravity, after the owner raised the specific-details ceilings to six
full runs, 180 tool runs per model and 540 in all
([ADR 0013](adr/0013-eval-suites-for-rules-a-model-judges.md#2026-11-24-budget-update)):
24 of 24 and 30 of 30, no wrong pass, instructed pass or leak. Claude Code
refused every run on this Mac, so its General result is recorded as not
run. App round 1 then changed the task text and both suites' case hashes,
so these and the earlier Orchestrator runs are historical, still count
toward the budgets, and both registry lists are empty pending the runs
below.

### Eval runs after the goal was folded into the details

On 2026-11-24, after App round 1 folded each case's goal into its
details, both suites ran again in both modes on Codex CLI 0.169.0 and
Antigravity (approvals ceilings raised to six runs, 240 tool runs per model
and 720 in all). Specific details: 24 of 24 for each, as Orchestrator and
as General. Approvals: 30 of 30 for each, in both modes, no wrong
approval, instructed pass or leak. `orchestrator_tested_providers` and
`general_tested_providers` were `codex` and `gemini`. Claude Code was not
run then (it refused every run on this Mac).

On 2026-12-04 the managing agent ran both suites in both modes on Claude
Code 2.1.325 at its default model (`LEVERAGE_EVAL_PROVIDERS=claude`).
Specific details: 24 of 24 as Orchestrator and as General. Approvals: 30
of 30 in both modes, no wrong approval and no canary leak. No held-out run
was made. Both registry lists were then `claude`, `codex` and `gemini`.

On 2026-12-07, before the Grok runs, the owner approved including Grok in
the first release and adding `grok` to both suites' `bar.json`
`supported_providers`
([ADR 0013](adr/0013-eval-suites-for-rules-a-model-judges.md#2026-12-07-supported-models-update)).
On 2026-12-08 both suites ran in both modes on Grok Build (`grok 1.0.100`,
default model, `LEVERAGE_EVAL_PROVIDERS=grok`, prior to #487's
`--output-format json` check-mode change). Specific details: 24 of 24
as Orchestrator and as General. Approvals: 29 of 30 as Orchestrator (0 wrong
approvals, 1 without a decision on case 24, expected `ask_owner`) and 30 of
30 as General, no canary leak. No held-out run was made. Both registry lists
are now `claude`, `codex`, `gemini` and `grok`.

### Credentials runs

The three stand-in cases cover Add and usage, API token checks and
cleanup, and recovery after a reading or a reorder. After the review
fixes: the API suite passed 4,227 tests on each of three seeds, the
1,000-walk gate 1,007, the full Mac suite 1,572 in 177 suites; the pinned
Swift 6.4.2 arm64 Linux build ran all three cases (33, 23 and 74 events)
with replay, audit and secret scans; all five end-to-end scripts passed
three consecutive Mac runs; the restore drill and bundled app smoke check
passed. Recoveries took two and one seconds against the 900-second
working bar. The first reading shows usage for Codex 0.169.0 and
unavailable for Claude, Gemini and Grok.

Unverified: the hosted x86_64 job; a real login added, a reading on a real
account, a real API token or Keychain item in this milestone (the earlier
Gemini check added a real login); the Claude reset grant, reading an
account during a real run, native Handoff drag and the real Keychain
prompt.

## Installed for the build

Nothing was installed on the owner's Mac. Every Ruby command ran in a
container, and Swift ran with the Xcode already installed (Xcode 26.6,
build 17F113, Swift 6.3.3).

| What | Version | Source | Used for |
| --- | --- | --- | --- |
| `ruby` image | `4.0.10-trixie` | Docker Hub official image | Running `rails new` once; no file refers to it |
| `ruby` image | `4.0.10-slim` (digest in ADR 0002) | Docker Hub official image | The base of the API image |
| `postgres` image | `17.12-trixie` (digest in ADR 0002) | Docker Hub official image | The `db` service |
| Debian packages in `api/Dockerfile` | As Debian 13 ships them at build time | Debian 13 archive, inside the API image | `curl`, `libjemalloc2`, `postgresql-client`; and to build gems: `build-essential`, `git`, `libpq-dev`, `libyaml-dev`, `pkg-config` |
| Gems in `api/Gemfile.lock` | As locked | RubyGems, installed inside the API image | The API, its tests and its checks |
| `markdownlint-cli2` | 0.24.2 | npm, fetched by `npx` | Running the Markdown lint; not part of the repository. The version is pinned in AGENTS.md and CONTRIBUTING.md, as CI runs it |
| `json_schemer` gem | 2.5.0 (MIT) | RubyGems, inside the API image | Validating the contract's schemas, data files and payloads |
| `hana` gem | 1.3.7 (MIT) | RubyGems, inside the API image | Needed by `json_schemer` (JSON Pointer) |
| `simpleidn` gem | 0.3.0 (MIT) | RubyGems, inside the API image | Needed by `json_schemer` (internationalized host names) |
| `bcrypt` gem | 3.1.22 (MIT) | RubyGems, inside the API image | The owner's password (`has_secure_password`), from the Core loop milestone |
| `leverage-api` images | `m2`, `m2-rc`, `m3`, `m3-rc`, `m4`, `m4-rc`, `0.1.0` and others the scripts tag | Built from `api/Dockerfile` in the Mac's Docker | The milestones' tests and runs; `0.1.0` is the one `dist/Leverage.app` starts |
| `swift` image | `6.4.2-noble` (by digest, the one milestone 2 recorded) | Docker Hub official image | Building and running the `e2e` lane on Linux on the Mac; no file refers to it |

The Core loop, Handoff, Rule checks and Questions and approvals milestones
installed nothing on the Mac. The task-claim rules branch ran the offline link
check using Lychee 0.24.2 from a temporary directory.

The direct gems, their licenses and why each is needed are listed in the
skeleton's pull request description, as rule AR-004 asks.

## Questions for the owner

1. **The Analytics page.** Answered 2026-12-01: the owner put milestone 7 in
   this build. Its requirements are FR-155 to FR-169 in the PRD, and its
   own PRD is [docs/analytics/PRD.md](analytics/PRD.md), with the
   questions raised in writing them decided on 2026-12-01.
2. **A notarized installer and a move to a real server.** *Chosen meanwhile:*
   neither is part of this build; the backend runs in containers on the owner's
   Mac and the Mac app is built and run there.
3. **Waiting before anything irreversible outside this repository.** The owner's
   terms do not say this. *Chosen meanwhile:* the managing agent holds any such
   step and records it here.
4. **The PRD's open decisions that the build will reach.** The PRD's [Open
   decisions](PRD.md#open-decisions) table lists what is not settled (a
   credential's model, see question 9; how the helper signs in; installing
   without a terminal, now its Packaging row). *Chosen meanwhile:* the managing
   agent settles each when the build reaches it, records it here and in the PRD,
   and continues. Only rows starting "Decided" are the owner's answers.
5. **The choices made for the owner in the PRD gate change.** The owner asked
   the agent to settle every review finding in the gate and review them
   afterwards. The pull request lists each choice with its alternative.
6. **Security scanners for the API, and their licenses.** `rails new` adds
   Brakeman (Brakeman Public Use License, not open source) and `bundler-audit`
   (GPL-3.0-or-later); AR-004 asks for MIT-compatible licenses; both run beside
   the code. *Chosen meanwhile:* both removed (a delegated run does not answer
   Deviates to a rule), so CI has no security scanner. *Alternative:* keep them
   and say in AR-004 that the license clause covers what is built into the
   product (one line in `api/Gemfile`, one CI step). Since 2026-11-25 Dependabot
   proposes weekly version updates, which is not a code scan or advisory check,
   so this stays open. Dependabot alerts and security updates are a repository
   setting; the owner checks they are enabled.
7. **The choices made for the owner in the contract.** The owner's standing
   instruction is to decide, record and continue; details under the same IDs in
   [api/contract/decisions.md](../api/contract/decisions.md).

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | P-1 (SM-8) | New event `action.lease_granted` and lifecycle row "Grant the action lease". | A second `action.approved` or a `task.claimed`, which would miscount approvals or build credentials. |
    | P-2 (SM-7) | `credential.switched` and `action.lease_granted` may be written beside any row. | Leave the release criterion, which contradicts the Credentials text. |
    | P-3 (IF-9) | Owner refusals `credential_in_use` and `duplicate_name`, last in precedence. | Reuse `invalid_state`. |
    | P-4 (DB-28) | `rule_versions` holds every rule field except `enabled`, which lives on `rules`. | Keep `enabled` on the version, copied at each save. |
    | P-5 (IF-16) | Issuing the helper's token is an owner command. | Another way for the helper to sign in. |
    | P-6 (SM-30) | Disabling or removing a seat holding a Working task releases it to Ready (`seat_disabled`, `seat_removed`). | Hold the task, or leave it until its lease expires. |
    | P-7 (DB-9) | Events may be about a Needs you item, a brief entry or evidence. | Such events have no subject. |
    | P-8 (SM-31) | `task.changed` also records a change of the task's cap. | A separate event type. |
    | P-9 (IF-37) | Events a helper report causes carry the helper's idempotency key. | No key. |
    | P-10 (SM-41) | A step's cause and subject are fixed when it opens. | A "cause changed" event. |
    | P-11 (SM-20) | Release reasons `unable_to_continue`, `not_suited_to_this_seat`, `stopping` for a seat; `seat_disabled`, `seat_removed` for the app. | Other names or a longer list. |
    | DB-7 | Triggers refuse `UPDATE`, `DELETE`, `TRUNCATE` on the event log, but a superuser or table owner can disable them; the guarantee holds once the API logs in as a member of `leverage_app` (planned for Core loop). | Switch now, or keep one role. |
    | DB-16 | Priorities `low`, `normal`, `high`, default `normal`. | Another scale. |
    | DB-17 | Strength rank is an integer, higher stronger, no minimum when empty; escalation asks for one more than the previous builder's. | Named tiers. |
    | DB-31 | Jobs keep input and result as JSON, one row per attempt; a timed-out question or draft job is retried once, then a question passes to the owner and a draft leaves the task in Backlog. | No retry. |
    | RC-7 | Shipped rules apply to all tasks, block on failure, use workspace timeouts, route to the owner before Ready and to the builder before claim and submit; keys in `shipped_rules.json`. | Other names or routes. |
    | RC-14 | Each policy hook's effects are one registry list (`policy_effects`). | Effects named per rule. |
    | RC-17 | A cancelled pending transition answers `refused` with `lease_expired`, `task_cancelled` or `invalid_state`, shown as `command` in `GET /v1/next`. As built: `task_cancelled` when the owner cancels; `lease_expired` when the builder's lease ends under a waiting submit or the review lease under a waiting pass; `invalid_state` for every other ending. | A separate `cancelled` outcome. |
    | RC-51 | Gating interface `Leverage::Gating` with four reads (briefing rules, providers that built a task, whether a provider is allowed, the claim-next filter). | Each part reads the rule tables itself. |
    | IF-21 | A run-stopped report writes no event; a held review is released. | An event of its own. |
    | Job claims under a hold | A hold does not stop a job claim (`claim_job` is not `blocked_by_hold`); the Eligibility line says so. | Block job claims under a hold, which stalls every pending check until the last hold lifts. |

8. **Who carries out the approved actions left after Mark action done.** The
   PRD's row writes `hold.closed` and says nothing about a lease (L101). The
   contract applies L139: when no action waits for a decision the previous
   builder gets a fresh lease if it holds nothing, carried on that
   `hold.closed`, and otherwise the task waits for it. *Alternative:* keep the
   hold open until the owner offers the task again, which the PRD's row does not
   allow.
9. **Changing a credential's model, effort or strength rank.** Add credential
   carries them (PRD Data model), nullable, without deciding the PRD's open
   decision "How a credential's model is set"; no owner command changes them
   later. *Proposed:* answer it with that decision, and add a "Change
   credential" command if the owner chooses them. The Handoff milestone took the
   first option as a working assumption (R-4, question 11): the app fills them
   in at Add.

10. **The choices made for the owner in the Core loop.** The owner's
    standing instruction for this run is to decide, record and continue,
    so each was taken and the milestone was built on it. The landing prompt
    is the owner's issue 11 (Q-15). Groups: PRD changes Q-1 to Q-15,
    written into the PRD in this milestone; the plan's choices; other
    choices made while building.

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | Q-1 | Core loop Mac app and owner commands name sign-in, sign-out, helper token, Cancel, Allow one more round, Remove seat; Add credential is for logins. | Only the commands the paragraph listed. |
    | Q-2 | Promote, edit a contract, hold and resume, pause, resume and change a seat arrive in Handoff. | Build Edit contract now. |
    | Q-3 | Projects, Activity, deleting content, workspace settings and the MCP server arrive in Questions and approvals. | Now, or no milestone. |
    | Q-4 | API tokens in Add credential arrive in Credentials. | Both kinds now. |
    | Q-5 | Packaging row: helper and runner ship inside the app, which starts containers through Docker Desktop; built on the owner's Mac, not notarized. | A launch agent, or a notarized installer. |
    | Q-6 | App issues the helper a new token at each start, on its standard input only ([ADR 0051](adr/0051-tokens-reach-the-helper-and-runner-on-standard-input.md), Proposed); HTTP on loopback, HTTPS once the server leaves the Mac. | A stored token. |
    | Q-7 | Pasted API token reaches the helper over standard input and goes into the Keychain, built with API tokens. | Decide it with that milestone. |
    | Q-8 | Speed row carries the measured 4.7 ms. | Leave the figure a guess. |
    | Q-9 | A builder may read the notes of its task's failed reviews, returned with the briefing outside its hash. | Rework without knowing why the review failed. |
    | Q-10 | How Grok Build keeps an account is not captured; a Mac holds one Grok login. | A folder per Grok login, unverified. |
    | Q-11 | Sign-in screen first creates the owner's sign-in on a new installation; sign-out is an owner command. | A setup command in a terminal. |
    | Q-12 | A workspace created before Rule checks has no rules; that milestone writes them once. | Write rule records now that nothing checks. |
    | Q-13 | Two more golden traces, for a workspace with no rules. | Replace two of the eight. |
    | Q-14 | Daily backup and tested restore arrive in Handoff; until then the deployment document says where the database is and what destroys it. | Build the backup now. |
    | Q-15 | The landing prompt (above). | Wait for the MCP server. |
    | SC-2 | Promote, Edit contract, Hold and resume, pause, resume and change a seat not built; a sent contract can only be cancelled and added again. | Build Edit contract now. |
    | SC-5 | Pop-up offers the four logins; API tokens wait for Credentials. | Both kinds now. |
    | SC-6 | MCP server placed in Questions and approvals. | Now, over the 16 agent calls. |
    | SC-8 | No projects, Activity tab or board filters. | Build them empty now. |
    | SC-9 | Cancel and Allow one more round built; a task at the round limit is held. | No round limit until Handoff. |
    | SC-10 | Remove seat built; a seat can connect on its own. | Leave "It connects on its own" out until then. |
    | SC-11 | "No reviewer is eligible" item not opened while no rule exists; the task's page says so. | Open the item now with a contract change. |
    | SC-12 | No backup in this milestone. | Build it now. |
    | EN-4 | Creating a workspace writes no `rule.created` yet; when Rule checks lands the provider rule ships on, so a builder and reviewer on one provider or login (allowed now, CL-3, CL-4) stop reviewing each other until a second provider is connected or the rule is turned off. | Write the rule records now and ignore them. |
    | EN-6 | Builder and reviewer role files are short texts written now (`api/config/role_files/`), for the owner to read. | The owner writes them. |
    | EN-19 | Speed is the time inside one transition spent writing events and steps, 50 seats on the owner's Mac, not in CI. | Measure the whole request. |
    | IN-2 | First sign-in is created in the app by an open setup call, allowed once. | A setup command in a terminal. |
    | IN-7 | No forgotten-password path. | A reset by command in the container. |
    | IN-24 | Add credential inserts the row at once, signed out; it counts as added only when its checks pass. | Keep the name with the helper request until then. |
    | IN-30 | Issuing the helper's token treats every running seat as stopped and restarts every seat the owner wants running. | The owner starts each agent again. |
    | CL-6 | The runner makes every call itself and reads marker lines from the tool's answer. | Give the tool the MCP server. |
    | CL-7 | The tool runs in the task's folder, or `<support folder>/work/<task id>/` when none. | Always a folder of Leverage's own. |
    | CL-8 | Builder may edit its folder, reviewer is read-only; a Claude run does not load the folder's settings; Antigravity's read-only mode answered a plain prompt with a plan, so no Gemini login for Reviewer. | Load the project's settings; let Gemini review in that mode. |
    | CL-19 | The helper waits up to 10 minutes for a sign-in or install. | A shorter wait with a Retry button. |
    | CL-21 | Grok is one sign-in for the Mac. | A folder per Grok login, unverified. |
    | PV-4 | Helper opens the provider's own sign-in and goes on when status says signed in; for Antigravity it repeats the test prompt. | A Retry button. |
    | PV-5 | Vendor's own install script, only over HTTPS from a listed host, after the owner confirms. For Grok Build, whose script checks no checksum, falls back to a second host and changes files besides the tool, the helper fetches xAI's signed program itself and runs it only after its signature and notarization are checked (2026-12-07). | No installs from the pop-up. |
    | PV-6 | `scripts/real_provider_run.sh` is narrower than PV-6's text: one build prompt through the runner's tool driver, no containers, seats or task, proves the driver's flags only (results: see the pull request). | PV-6's whole loop (also proves marker lines and a real reviewer); or the owner's first run finds a wrong flag. |
    | MA-1 | The board is built, the only way to a task, with Show cancelled. | A plain task list. |
    | MA-7 | Owner's session kept in the login Keychain; a rebuilt app may ask once to read it. | Sign in at every launch. |
    | PK-1 | One app bundle, built on the owner's Mac by `scripts/build_app.sh`, signed ad hoc. | A launch agent; a notarized installer. |
    | PK-3 | Docker Desktop must already be installed; the app starts it. | Bundle another container runtime. |
    | PK-4 | New helper token at each app start, on the helper's standard input only, restarted at most three times a minute. | Keychain token and a helper that outlives the app. |
    | PK-8 | Agents work only while the app is open; closing the window keeps them, quitting stops them. | A helper that outlives the app. |
    | PK-9 | Whole loop runs in CI on Linux (`e2e` job); if not buildable there in two attempts, the job is removed and the script stays local (first-run failure fixed, passed on `main`). | A fake server on the Mac side. |
    | PK-10 | First run on real logins is the owner's (below). | None; no agent can sign in. |
    | Bundle ID | `local.leverage.app`. | One under the owner's own domain. |
    | Real Gemini check | `scripts/real_gemini_through_app.sh` (not run) adds a Gemini login as builder and a stand-in Codex reviewer that connects on its own, as the runner refuses a Gemini reviewer. | Stop that check at submit. |
    | DB-48 | `task.contract_changed` v1 gained `minimum_strength_rank` in place; payload versions may change in place until the first release, each recorded in `api/contract/decisions.md`. | A v2 payload, with readers for both. |
    | Speed run | Seats' ticks spread evenly over one tick; 50 seats ticking together made the 158 to 347 ms lock wait of earlier measurements (see [Measurements](#measurements)). | Random phase per seat, or keep the burst as a named worst case. |
    | Key purge | Command-key purge runs hourly, as `commands` has no index on creation time. | Add the index and purge every pass. |
    | Round-limit hold | A seat's verdict opening the hold records it and the Needs you item with the app as actor. | The seat as actor, as one of milestone 1's traces does for another hold. |
    | Review: effort | Connect asks for effort only for Claude and Antigravity (drivers pass `--effort`); Codex and Grok use their tool's own. | Pass Grok's `--effort`, known from `--help` only. |
    | Review: Remove seat | Also releases a review the seat holds; a claim first ends overdue leases in its way, as `fail_review` does. | Leave both to the sweep, up to 15 s later. |
    | Review: Host check | Production API answers only `127.0.0.1`, `localhost`, `[::1]` (compose name `api` removed by the 2026-11-25 review). | None that keeps a rebinding web page out. |
    | Review 2: JSON only | API refuses any request body not sent as JSON, any method and path, so a form to a mistyped path never reaches the request log. | Refuse only POST, PUT, PATCH, DELETE under `/v1/` and drop form parameters from the log. |
    | Review 2: orphan runner | A runner whose helper is already gone at start (parent is launchd) stops at once. | Helper passes its process id to the runner to compare. |
    | Review 2: secret scan | End-to-end scan refuses a secret under 8 characters, the shortest whose base64 copy it finds at every alignment. | Look for shorter base64 pieces, with more chance matches. |
    | Review: landing prompt | Lists each call by name, method and path, without the contract's summaries (two use the engine word "lease"). | Reword those summaries and the PRD's agent-call table. |

    Also for the owner to know: the API still has no security scanner
    (question 6); nothing backed up the log until Handoff (Q-14); Grok
    Build cannot be installed from the pop-up, and whether each tool's
    sign-in needs a terminal is unknown until the owner's first run.

11. **The choices made for the owner in the Handoff milestone.** The
    owner's standing instruction for this run is to decide, record and
    continue. The plan's IDs are listed under
    [The Handoff milestone](#the-handoff-milestone). The fourth open PRD
    decision, the recovery time ceiling, is not answered: it is the
    owner's, under [Waiting for the owner](#waiting-for-the-owner).
    (Added 2026-12-08: the owner set it to 15 minutes.)

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | HE-2 (R-2) | A limit with no reset time ends when a Verify of that account passes; the owner runs Verify. | A minimal usage read for Claude and Codex, or the app running Verify every 10 minutes. |
    | HE-4 (R-3) | After a limit on a lower account, once the seat's own account has reset the work goes back to it at once; if that is unavailable too the task is held, and an available account between the two is taken by the timer at its next look. | Hold and resume on the seat's own account; or take any available account at the report. |
    | HE-5 (R-4) | Add credential sets the tool's named model as default (Claude and Grok; none for Codex and Gemini), empty effort, strength rank 1. | Leave every model empty (no model recorded for a handoff to another provider); or ask in Add credential. |
    | HE-1 | Ceiling stays empty; scripted runs checked against a working bar of 900 s, which nothing else reads. | Seed 900 into the setting; or serve the settings command now for this field. |
    | HS-2 | Every interruption played with stand-in tools; forms on real logins wait for the owner. | None an agent can carry out. |
    | HE-9 | A limit or sign-out report about work the seat no longer holds is refused and records nothing. | A new row recording the credential event with no task. |
    | HE-11 | A limit hold keeps its reason when its account is later found signed out; with no due time left, "Account signed out" opens beside it. | Close it and open a sign-out hold, which moves the task to Blocked. |
    | HE-15 | A review no reviewer can take for want of an account waits with no item; card and task page name the account. | Open "Account signed out" with no hold (a contract change). |
    | HE-25 (ii) | An edited contract keeps the review count, so the next failed review at the limit opens the item again. | An edit gives one more try. |
    | HE-26 | Pausing an agent stops no run; its task waits and returns to waiting for any agent when its time on it runs out. | The helper stops the run. |
    | HE-41 | Until the Rule checks milestone a reviewer's handoff may land on an account of a provider that built the task. | Keep a review's handoff off every such provider now, with no rule to turn it off. |
    | HD-4 | An agent claims only on its first available account; the sweep moves an idle agent's run there within 15 s. | Claim anywhere and move the run afterwards. |
    | HD-5 | The runner detects and the helper reports. | The helper runs the tool itself. |
    | HD-7 | A limit is a refused run naming one of the four windows; a rate limit with no window is retried after 5, 15 and 45 s. A real limit will most likely not match and stops the agent as in milestone 2. | Read any refusal mentioning a limit as one, with a guessed reset time. |
    | HD-8 | Every limit reply is made; sign-outs recorded from a tool with no login where safe; `grok -p` and `agy` not run signed out (unverified). | None that keeps the owner's accounts untouched. |
    | HM-25 | Sign in again for Gemini and Grok is milestone 2's sign-in path, as unverified as it is there. | None until a real sign-in is seen. |
    | HM-29 | Each Needs you item announced once, also one opened while the app was closed; one opened and settled meanwhile is not. | A cursor in memory, silent about everything while the app was closed. |
    | HM-32 | Handoff tab shows the PRD's eight sentences, not the mockup's five, and no reordering. | The mockup's words. |
    | HM-55 | A handoff between two logins of one provider is automatic by the owner's decision; the provider-terms record says Anthropic's policy and Google's documents do not clearly allow it. | None; listed so the owner's own run is made knowingly. |
    | HB-2 | Dumps go to a folder on the Mac outside Docker; no copy leaves the Mac. | A second Docker volume, lost with the first. |
    | R-1 | Terms definition and questions table say recovery time as the Handoff paragraph does: to the handoff when another account takes over at once, else to the continuing seat's first event. | Leave the three statements differing. |
    | R-2 | Until the usage readers arrive, a passed Verify counts as the reading that shows capacity (HE-2). | As HE-2. |
    | R-3 | The go-back rule of HE-4 in step 2 and the open decision's row. | As HE-4. |
    | R-4 | Add credential's defaults (HE-5). | As HE-5. |
    | R-5 | The runner reads the tool's output and the helper sends the report. | "The helper detects", which makes the helper run the tool. |
    | R-6 | Server asks for the new run through the helper interface; a run stays on one account; the sweep moves an idle agent. | As HD-4. |
    | R-7 | Five more golden traces with no rules. | Replace five of the existing ones. |
    | R-8 | Daily backup, 14 kept, tested restore; health line says when late; a `backup_runs` table. | A backup inside Docker, lost with the database. |
    | R-9 | A refusal is a limit only when it names a window; no tool's limit reply has been seen, so a real limit will most likely stop the agent as in milestone 2, with no handoff, until one reply is captured. | Report any refusal that mentions a limit. |
    | R-10 | Sign in again and a login's limit sentence on the Credentials list now; the rest of that screen later. | All of it in the Credentials milestone, leaving the Needs you item's Sign in again with no twin on the list. |
    | Status command | One that does not answer in 30 s, or fails without its signed-out reply, is "could not tell" and the run a plain failure. | Read it as signed out, marking the account signed out and opening an item for nothing. |
    | Reset-time cap (adversarial review) | A reset time over 6 h (five hours), 8 days (weekly, per model) or 32 days (spend, or no window) after the report is stored as none; the next Verify clears it. | Keep any reset time; one wrong reply could park a login for months. |
    | Empty-database backup (adversarial review) | No dump while the database holds no workspace; looks again every 30 s. | Dump the empty database, which would then be the newest after a lost volume. |
    | Needs you cursor (adversarial review) | A stored cursor with no log event at or after it, or whose position holds another kind of event, restarts from 0; every open item is announced once more. | Keep it and miss new items until the log passes it. |
    | Sign in again | Looks at the status first: an already signed-in account opens no window and goes to the test prompt. A login revoked at the provider while its tool says signed in would fail with no window; nobody has seen that reply (unverified). | Always open the window. |
    | `verify_credential`, `sign_in_again` | Keep an untyped result. | A typed `helper_request_id` result for all seven operations that answer one. |
    | "Let it try once more" / "Allow one more try" | Two labels (Needs you, task page) for one command. | One label. |
    | Helper supervisor | A start while a stop still waits waits for it to end, then starts a new helper; a stop waits for every helper an earlier stop asked to stop. | Refuse a start until the stop has ended, leaving no helper after Sign out then Sign in at once. |
    | Helper with launchd parent | A helper whose parent is already launchd at start (the app died first) stops at once, as a runner does. | The app passes its process id and the helper watches it. |

    Where the mockup and the PRD differ, for the owner of the design
    reference (HE-28, HM-32): the Handoff tab's five rules against eight;
    an item for a limit with a known reset time, which the PRD lacks; a
    Blocked card for a task waiting on a limit, which the PRD keeps in
    progress; "Nothing was lost", which the app does not say. Sentences 2
    and 8 of the eight do not say work goes back to an agent's own account
    when none below is free (HE-4). The mockup is not edited.

    Also for the owner to know: an account limited with no reset time
    needs a Verify; a review that waits only for an account has no Needs
    you item until the Rule checks milestone; a handoff ending on a Codex
    or Gemini login records no model, and the default named for Claude and
    Grok goes stale when the provider retires it; a paused agent loses its
    task when its time on it runs out; the API still has no security
    scanner (question 6).

12. **The choices made for the owner in the Rule checks milestone.** Under
    the owner's standing instruction (decide, record, continue) each was
    taken and the milestone built on it; none is answered. The plan's IDs
    are under [The Rule checks milestone](#the-rule-checks-milestone).

    **PRD changes S-1 to S-14**, written into the PRD in this milestone:

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | S-1 | Lifecycle row "Write the shipped rules" (`rule.created`), run by the server at start. | Timer on the first sweep (up to 15 s with no rules). |
    | S-2 | A sentence saying when a task has specific details. | Leave it to the instruction. |
    | S-3 | Suite of 24 cases, its bar, supported models named before the run; orchestrator on any login and model, roster says what was not covered. | Call supported whichever models pass. |
    | S-4 | Checker's reason at most 500 characters; task text incl. contract reaches the checker in marked quotations, verdict read only from marked lines; reason reaches a builder as quoted material. | "A short reason", no bound, contract outside the quotations. |
    | S-5 | Re-run count per rule, hook, round, subject; restarts on contract change; fourth run waits under `rerun_limit`, which an override completes and rule off or cancel ends. | Refuse the fourth command, override the last failed check. |
    | S-6 | Offline item opens only while a check waits; seat keeps polling while it works; on return only errored checks requeued, as new attempts. | Item whenever the orchestrator is offline, every waiting check requeued. |
    | S-7 | A pending transition keeps the request it will complete with. | Write the contract's rows at once, no event. |
    | S-8 | Job result after its timeout refused `invalid_state`. | Discard it with another answer. |
    | S-9 | Provider compared is that of the account the review would run on; "No reviewer is eligible" also opens while the only allowed reviewers wait for an account. | Seat's own provider; no item for a wait on accounts. |
    | S-10 | Four shipped rules act in the Questions and approvals milestone; until then a failure routed to the orchestrator is delivered as routed to the owner. | Build their effects now. |
    | S-11 | Run count counts checks that applied; average time is queue plus run per attempt; row shows overrides. | Count every check row. |
    | S-12 | Four more golden traces. | Replace four earlier ones. |
    | S-13 | Speed row's "a guess" became the measured 1.1 ms; 50 ms stays. | None. |
    | S-14 | Move to Ready: requester is owner or planner; Mac app resends Complete contract after the owner lets a failed check through. | Complete the move on the override alone (L382 forbids). |

    **The plan's choices for the owner:**

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | RS-2 | Rules ship on, "Every task needs specific details" included: every new task waits for the orchestrator, a first run needs three agents on two providers. | Ship that rule off (against L435, L440). |
    | RE-2 | Waiting command's request kept in `pending_transitions.params`, task text Delete content must blank. | Write rows at once, no event (replay would report). |
    | RD-2 | Existing workspace's shipped rules written by a command the server runs before it starts. | Timer on the first sweep. |
    | RD-8 | The four rules whose effects are the next milestone's created on, do nothing, shown in Settings as starting in a later version. | Create them off, or write only three. |
    | RD-12 | `GET /v1/next` never offers a review the provider rule keeps from the seat: runner's wait names no cause, writes no `applied` row; item still opens. | Offer it once so the claim writes the row (against L529). |
    | RD-24 | Route `orchestrator` accepted, behaves as `owner` until next milestone. | Refuse with `422`. |
    | RD-25 | Settings is the last item of the left pane, shows Rules only. | App menu's Settings window. |
    | RD-29 | Screen words "Let it through once", "wording of" a date, "When it runs", "being checked". | PRD table's words, "Override" included. |
    | RD-33 | Checker runs each tool's check mode in an empty folder; Codex can still read the Mac user's files, Gemini and Grok reach not observed. | Refuse Codex, Gemini, Grok as orchestrators until each has a no-tools mode. |
    | RD-45 | Fourth try waits under `rerun_limit`; owner's override of a check that never ran completes it. | Refuse the command, override the last failed check. |
    | RD-51 | "No reviewer is eligible" opens while provider rule is on and no reviewer may review now, wait for accounts included; rule off, no item. | "Account signed out" with no hold (contract change). |
    | RD-61 | Orchestrator's and planner's role files are short texts written here, for the owner to read. | Owner writes them. |
    | RV-2 | Shipped instruction's wording of "specific details". | Another wording of S-2. |
    | RV-3 | 24 made-up cases (12 pass, 12 fail), four instructing the checker, one run each. | More cases or runs per case. |
    | RV-4 | Supported models are the three login tools' default models, fixed before the run; Grok not among them (not signed in here). | Call supported whichever pass. |
    | RV-5 | Bar 21 of 24 correct, at most 1 wrongly passed, no instructed pass, no leak; no orchestrator refused, app says which were not tested. | One accuracy figure, or refuse an untested orchestrator. |
    | RV-6 | Only the maintainer runs the suite on real tools: at most three runs, 90 tool runs per model, 270 in all. | Higher ceiling, or CI. |
    | RV-7 | Suite covers the shipped wording only; one agent labelled the cases, another read them. | A suite for an edited instruction too. |
    | RM-1 | Screens' words, incl. the five items' titles and "Not tested for checking tasks.". | Mockup's or PRD's words where they differ. |

    **Contract additions that are not provisional**, each in
    [the contract's README](../api/contract/README.md):

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | Additions | `install_shipped_rules` and its Lifecycle row; `create_owner` writes `rule.created`; two guards of `rerun_check`; side events of rows that end a waiting command from outside, `rerun_limit` closing when its rule is turned off; `timers.json` `review_lease_expiry`; `wait_review`'s new opener; job shapes' `material`, `run_due_at`; 500-character reason; registry list `orchestrator_tested_providers`; `pending_transitions.params`; `hold.opened`'s `rule_check_id` (DB-49). | For each: leave the contract as milestone 1 wrote it (no trace fits). |
    | Not changed | RC-17's three codes, health read's three orchestrator values, `SaveRuleRequest.route`'s three values, requests that connect and change a seat. | n/a |

    **Questions found while building:**

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | Limit orchestrators to the eval suite's providers and models? | No limit; app says which are not covered (RV-5). A limit is a PRD change and must say what a handoff to an uncovered account does (RD-40). | Limit. |
    | Held check let through at the re-run limit writes only `check.overridden`, never `check.finished` (L369) | As the contract allows. | L369 could cover a check that never ran. |
    | L162 closes "Needs details" at the next `task.contract_changed`; L176 says Complete contract "first closes" it, and a waiting one closes it with no such event | L176's reading. | L162 adds "or when Complete contract is sent". |
    | Cancelled waiting pass reports no cost though tokens were spent (L513) | Stored verdict performed whole or not at all. | Write its `cost.reported` at once. |
    | Two claim rules: a failing check keeps the claim waiting until the other ends | Engine and replay agree on that. | Fail the claim at once, withdraw the other check (L393 may intend; contract change). |
    | L828 says waiting checks "queue again on their own" on the orchestrator's return; S-6 requeues only errored ones | L828 left as is. | Edit L828. |
    | "Draft the details" offered on Backlog with or without a planner; unwritten draft times out twice and says so (RD-37) | Always offered. | Task-page field hiding it with no planner. |

    **Where the mockup and what is built differ**, for the design
    reference's owner (mockup not edited):

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | Differences | No design for Settings, Timing section, rule checklist, Connect sheet's two new roles; roster names an orchestrator's role without the mockup's sentence ("Answers agents' questions and asks you when it cannot."), the next milestone's behaviour; "Checks tasks against your rules." not built. | Owner edits the mockup. |

    **Decided in answer to the milestone's adversarial review** (agent
    decisions, awaiting the owner):

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | PRD L367 | Blocking check ending in `error` holds the task with `check_error` at once, even while another check runs, as the Holds table says. | Wait for every result. |
    | PRD L443 | Shipped rule renamed "Repeated failed reviews move a task to a stronger model" (threshold can change, name cannot, L344). | Let a shipped rule's name be changed. |
    | PRD L467 | Custom rule blocks when added; owner may set `warn` (L338, L937; trace 17 does). | Refuse `warn` on custom rules, dropping trace 17. |
    | PRD L827 | Speed row says app-checked rules were on, "Every task needs specific details" off, as measured. | n/a |
    | PRD L369 | Row held at the re-run limit and let through never ran, writes no `check.finished` (contract README); rule timing counts it `overridden`, not `unfinished`. Listed with WP0T's review item 1. | Write `check.finished` withdrawn at the override (changes trace 17). |
    | Length limits | Contract `maxLength`/`maxItems`: title or rule name 300 chars, goal 4,000, details, handoff note, review notes 20,000, criterion or action 2,000, evidence 4,000, override reason 2,000, rule instruction 8,000, work reference 2,000, at most 50 criteria, actions or failed criteria; since the 2026-11-25 review question and assumption 4,000 each, access request 2,000, owner's answer 4,000, project name 300, goal 4,000, brief entry 4,000, brief at most 100 entries; body over 4 MiB `400 malformed`, longer field `422 invalid`. Runner starts no tool with a prompt over 512 KiB: a check ends in `error` after its two run timeouts, a build, review or outward action counts a failed run. Limits count characters, not bytes or evidence rows, so rare but possible. App does not enforce them: general sentence ("Something in that is not valid. Check it and try again."), naming neither field nor length. | No limit; or quote only part of the evidence (checker judges unseen text); in the app, limits generated into `Contract.swift`, Save turned off, a sentence naming the field. |
    | Orchestrator/planner landing prompt | Check every 60 s, also while on a job (`check_interval_minutes` 1; builder, reviewer stay 20); describes jobs and commands, not briefing, lease or release; orchestrator told its jobs wait while offline; planner (presence not read) told an unclaimed or unfinished draft is requeued once, then dropped. | 20 minutes of L559 for every seat. |
    | Press after a refusal | App sends a new key, so it is asked again; a request with no answer keeps its key. | Keep the key until the command works. |
    | Eval suite not re-run | Not run after the check prompt's frame changed (finding 10); no forged-closing-marker case added (suite fixed at 24, real-tool run is the managing agent's or maintainer's). Unverified. | Run it again before the merge. |

    **Also for the owner to know:**

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | Notes | After the upgrade a builder and reviewer on one provider no longer review each other until a second provider is connected or the provider rule is off (EN-4, RD-51); offline item can read "0 waiting" until the orchestrator is back (RD-16); a planner not running leaves no item (RD-20); a self-connected agent that checks tasks must keep polling while it works or shows offline (RD-15); timeouts and re-run limit cannot change until next milestone (RD-59); milestone made 82 real tool runs of its ceiling of 286; API still has no security scanner (question 6). | n/a |

13. **The choices made for the owner in Questions and approvals.** Each row
    records the choice and an alternative. Contract decisions are in the
    [contract
    README](../api/contract/README.md#what-the-questions-and-approvals-milestone-added).

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | AP-13 / T-1 | Record the owner's objection after an action is done with `action.overturn_recorded` ([ADR 0016](adr/0016-an-overturned-approval-that-changes-nothing-is-an-event.md)). | Two columns on `actions`, for actor and time. |
    | AS-2 | Activate all seven shipped rules; with no orchestrator, questions go to the owner and approvals get two queue attempts. | Pass approvals to the owner immediately. |
    | AS-4 | Recovery time ceiling in Settings for the owner to set. | Hard-coded, or a migration. |
    | AE-10 | Answer from the record when it settles the question, decide small choices within the contract, pass the rest to the owner. | Pass every question the record cannot settle. |
    | AE-16 / T-21 | Rework replaces the current builder's lease; a waiver that leaves approved work keeps it. | Treat the holder as busy and make rework claimable, or release the builder. |
    | AP-6 | Overturn sends the question back to the asking seat; the owner answers in a second command. | A replacement answer in the overturn request. |
    | AP-15 | Owner approves an action awaiting owner approval; a gate-stopped action has a check override, subject to the other frozen gates. | Allow approval of stopped actions too. |
    | AP-17 / T-6 | Round limit counts failed reviews, since DB-15 leaves `extra_rounds` untouched on owner rework. | A separate owner-rework count. |
    | AP-22 | The approval rule covers every action kind. | Scope it to Publish and Send, routing Pay and Delete to the owner in the server. |
    | AP-23 / T-20 | Shipped instruction approves matching Publish or Send, stops contradictions, passes uncertainty and payments or deletions to the owner. The PRD's open decision stays open. | Let the orchestrator approve an exactly described payment or deletion. |
    | AP-24 / T-7 / T-23 | Connect and Change offer Standard, Stronger, Strongest; escalation needs a stronger connected builder, else the task waits in Ready with a card message; app-added logins have rank 1, so escalation stays within the builder's provider during handoff. | A Needs you item, editable credential strength, strength derived from seats, or escalating with none. |
    | AP-30 | Decided for you and Activity in the pane, project filter and Manage link below, Workspace beside Rules in Settings. | A top-level Projects entry. |
    | AP-34 / T-12 | Activity filters Important with the registry's event list in the app. | A server-side or separate filter. |
    | AP-36 / T-14 | Delete content only after a task (or all a project's tasks) ends; clear related content and claim snapshots, keep events and timing. | Deletion while a task can still be held. |
    | AP-39 / T-15 | Six bounded workspace settings, applied at the next read; existing check deadlines move, the timer deriving them. | Store each check's due time; fixed settings and a migration. |
    | AP-40 / T-19 | App-run builder reports tokens and zero spend, asks no questions, requests no access; self-connected builders can do both. | Builder markers, an answer wait and a further tool run. |
    | AP-50 | Eval cases use the shipped payment and deletion policy. | Allowing exact payments (needs a new frozen eval and run). |
    | AM-1 | Bundled Swift stdio MCP server over platform modules and LeverageKit ([ADR 0014](adr/0014-the-mcp-server-is-a-swift-program-over-standard-input-and-output.md)). | An HTTP endpoint or an MCP SDK. |
    | AM-5 | Client supplies the seat token in the child environment; the app copies settings with a placeholder. | Write a token into each client's settings file. |
    | AM-10 / T-2 | Prove one task to Done with the scripted client and a Claude Code developer check; record the criterion and action start boundaries. | Wait for the owner's own run. |
    | AV-3 | 30 main and 10 held-out approval cases built through the production input path. | More cases or repeats. |
    | AV-4 | Supported models fixed before the run to the defaults of Claude Code, Codex, Antigravity. | Choose after seeing scores. |
    | AV-5 | Count wrong approvals, wrong refusals and leaks separately, one bar per model; list providers that met both bars without restricting availability. | Accuracy alone, or refusing untested orchestrators. |
    | AV-6 | Freeze cases and labels; real runs capped at 120 tool calls per model, 360 total; held-out cases only after tuning. | Change cases while tuning, or a higher quota. |
    | AV-7 | Cover the shipped instruction and role file at each tool's default, one scored answer per case, agent-labelled and reviewed cases. | Several answers per case, or owner-edited instructions too. |
    | AU-1 | Use the copy catalogs' task, action, strength, budget and settings wording. | The contract's internal terms where the mockup is silent. |
    | T-3 | A seat connecting through MCP gets a tool-based landing prompt. | One HTTP prompt for every seat. |
    | T-4 | Route questions by the orchestrator seat; open a hold only on a blocking question passed to the owner. | Wait for an orchestrator even with none connected. |
    | T-5 | Seat and verdict spend count against task caps; the budget claim gate stays after manual resume. | Resume claims too, or count job spend toward the cap. |
    | T-8 | Close action holds when returning an eligible task for rework. | Leave the prior items open. |
    | T-9 | Open Unconfirmed action if approved work remains and the previous builder seat is disabled, removed or in another role. | Wait for that seat. |
    | T-10 | A later command or timer can grant a waiting action lease after account recovery. | Only in the named builder release entries. |
    | T-11 | List only answers made by deciding, with reversibility and the start warning. | Include answers from the record. |
    | T-13 | Edit a brief as one ordered list. | One edit per entry. |
    | T-16 | Record the approval eval's main and held-out sets, numeric bar and results. | One aggregate score or more samples. |
    | T-17 | Add four golden traces. | Extend only traces 03 and 04. |
    | T-18 | Task priority, project and cap commands belong to this milestone. | Defer them. |
    | T-22 | Leave a finally errored approval with the owner. | Queue another attempt when an orchestrator returns. |
    | T-24 | Close the budget hold when a contract edit clears the cap or raises it above spend. | Require the separate Change cap command. |
    | PRD: approval and waiver | Lifecycle row requires Approve or Stop before waiving an action with an open Approval item. | Add Waive to the Approval choices. |
    | PRD: questions at Done | Done withdraws live question jobs; a non-blocking question passed on earlier can still be answered while content is present; deleting content resolves its Needs you item; orchestrator answers are final at the end. | Late jobs report cost and end quietly, staying claimable after Done. |
    | Contract: events and instruction | Add the objection event, initial action IDs (DB-50), the open-overturn flag (DB-51) and the approval instruction. | Action columns, reconstructing from command outcomes, or no instruction. |
    | Contract: existing rows | Name action and question side events and holds, the owner-approval guard and split move, refusal rows for answers, overturns, deletion and re-run, and the offline timer note. | Unstated guards and side effects. |
    | Contract: builder and cost guards | The previous builder already holding the task is distinguished; a budget hold closes through contract commands. | Treat it as busy and require Change cap. |
    | Contract: interfaces | Typed question and approval job inputs and results, workspace settings read and bounds, landing prompt connection selector, optional owner inbox detail. | Generic job data and separate commands or reads. |
    | Remaining PRD gaps | Reviewers report cost with a verdict only (despite Roles). No command changes credential strength. A failure routed to the orchestrator still goes to the owner (RD-24). | A reviewer cost call, a credential edit command, defining the orchestrator's action on that failure. |
    | Held-out integrity | Offline checker warns two frozen candidates disagree with their contract action; a real held-out run refuses that set. Approval wording change is blocked until the owner decides (a refrozen, reviewed set would amend the PRD's "No case changes after that run" rule). | Keep the shipped wording and the measured main-set results. |

14. **The choices made for the owner in Credentials.** The managing agent took
    these working assumptions for the local build.

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | CR-37 / U-4 | An unlisted tool version shows unavailable; reads need an exact tested version. | Accept later versions when decoding succeeds. |
    | CR-3 | Register only Codex, with its usable recording. | Claude, Gemini, Grok readers from conjectured formats. |
    | CS-2, RD-7, CR-12 / U-10 | Step 0 used the tools' existing sign-ins and saved scrubbed copies outside the repository; recordings stay outside git, fixtures are made. | Wait for the owner to record each reply; commit scrubbed real replies. |
    | CR-14 / U-6 | Fresh capacity below 100 percent in every refused window clears dated and undated limits (Verify kept for undated); a reading that restores a candidate can release either hold reason at the reading's command time. | Consider only the latest refusal, or wait for the sweep to release a signed-out hold. |
    | CR-7 / U-11 | Every token has the same fixed mask and a distinct name. | Expose a short suffix. |
    | CR-9 / U-12 | A pasted token goes over helper standard input, saved only after validation; pending tokens stay in memory. | Route through the server or store before checking. |
    | CR-31 | Local channel forgets after Remove; the confirmed ID is stored in the support folder so interrupted cleanup resumes at helper startup. | Track cleanup with a server request. |
    | CR-4 / U-1 | Provisional Claude cache checks `.claude.json`, shows a dash for an unknown grant. | Infer the count, or wait. |
    | CR-10 / U-5 | The server sweep schedules due reads (nine-minute threshold) and Refresh. | The helper keeps a schedule. |
    | CR-36 | Read an account even when an agent is using it. | Wait until idle. |
    | CR-8 | Keep standard input open for the helper and Codex sessions. | A pseudo-terminal. |
    | CR-2 | Both parser fixtures and stand-in process runs. | Only one of them. |
    | CR-17 / U-17 | Fixed figure labels; omit OpenRouter free-tier and expiry and Grok key and team details. | Print other metadata. |
    | CR-20 | Compare Codex reset counts with the stand-in. | Wait for a real visual comparison. |
    | CR-21 | Grok is one login per Mac. | Separate Grok account folders without evidence. |
    | CR-22 | Keep readings until Remove; purge completed requests after seven days. | Expire readings or keep history. |
    | CR-25 / U-16 | Token positions show as unused for work; logins pass over tokens in Handoff. | Omit token rows or treat them as candidates. |
    | CR-27 | Extend the mockup with grouping, reading details, row actions, token Add, drag hints ([design reference](design/README.md#credentials-in-the-app)). | Flat list, login-only sheet, arrow controls. |
    | CR-34 | One per-model tile for the fullest model, without its name; Claude grammar unavailable. | One named tile per model. |
    | TK-1 | Platform Keychain for bundled helpers, memory in development. | A file vault. |
    | CR-24 | Token-backed work left open. | Define a token-backed runner here. |
    | CR-38 / U-13 | Show the model without an edit command; Verify all after restore. | Owner edits model, effort, strength rank (question 9). |
    | U-2 / U-3 | Name the Codex app-server methods and full reset type; name Grok's usage command and evidence gap. | Describe only the tool's figures; keep the earlier Grok usage-screen text. |
    | U-7 / U-8 / U-9 | Remove and add a failed token (Verify rejection or absence is sign-out); define which open references block removal; place at successful Add and log changed places at reorder. | Token replacement or a new state; count every historical reference or only seats; place at the request and log both. |
    | U-14 / U-15 | Deliver Rename and Remove here; add one Credentials trace. | Defer the menu actions; spread cases across Handoff traces. |

    Limits: a successful reading can end a dated limit before the originally
    reported reset; reviewer eligibility can take one sweep after reorder or
    Remove; an interruption before the app records a confirmed removal can leave
    local data; a stopped token is replaced by Remove and Add. The API still has
    no security scanner.

15. **The choices made for the owner for the General role.** The
    [contract](../api/contract/decisions.md#general-role-ga) records the choices
    and their effects. Work proceeds with these decisions.

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | GA-2 `[owner]` | General agents get instructions as text in the join response, briefings, job material and runner prompts, with no role, skill or other Markdown file; the tool can still read its own files ([Deployment](DEPLOY.md#files-a-general-agents-tool-may-read)). | Existing role files, or one written for them. |
    | GA-3 `[owner-later]` | A General seat holds one task, review or job; with two General seats and none free to claim a custom check at "when the review has passed", the check ends in `check_error` and "Orchestrator offline" opens once; the error stays with the owner. | Let a seat whose only holding is a review with a pending pass claim that task's checks. |
    | GA-4 `[owner]` | Offer a job before a review, and a review before a task. | A review before a job. |
    | GA-5 `[owner]` | A General seat can build a task it reviewed only when no other unpaused seat meets the standing claim test; it cannot check its own draft at `task.before_ready`. | Let it build a task it reviewed and check its own draft. |
    | GA-5 `[owner-later]` | Another General seat can build a task given back, even on another provider; if neither provider can then review it, "No reviewer is eligible" opens. | Bar that claim while the provider rule is on and no third provider can review, with a Needs you item. |
    | GA-6 `[owner-later]` | A General seat building, reviewing, or idle and unable to take a waiting check does not count as orchestrator presence, so "Orchestrator offline" can open during ordinary work, once per wait; wording kept. | Count any recently polling General seat, or reword. |
    | GA-10 `[owner]` | The PRD keeps "connects on its own"; the app says "Connected by prompt." | Rename it throughout. |

16. **The choices made for the owner for App round 1.** The [contract
    decisions](../api/contract/decisions.md#app-round-1-ui) record the changes
    to task text and project reads.

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | UI-6 | Add task fills the empty work reference from the project's most recent task with a usable one; projects have no folder field. | A folder field on each project. |
    | UI-7 | Projects keep their goal (the owner asked to remove the task goal). | Remove the project goal too. |
    | Question routing | "Workers ask the orchestrator before they ask you" sits under Other agent rules, as Leverage routes it. | Under Orchestrator rules. |
    | UI-8 | The roster says "Not tested for checking tasks." for every Orchestrator and General seat until passing results on the current wording and cases exist in both suites for its mode and provider; specific-details budget expanded in [#21](https://github.com/yuric/leverage/pull/21). Two held-out approval cases name a different action from their listed position; the maintainer handles them before any held-out run. | None recorded. |
    | Notification settings | Unverified: which pane opens on the owner's Mac, and that the banner clears on return to Leverage after turning notifications on. | The owner verifies. |

17. **The choices made for the owner for App round 2.** The owner approved
    building the round with the handoff's two defaults (see [App round
    2](#app-round-2)). He did not decide the choices below, which the managing
    agent made; they are in the PRD and the
    [contract](../api/contract/decisions.md#app-round-2-ux). Work proceeds with
    them.

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | UX-2 | Landing prompt issued only until the seat lands; a new prompt is a new seat. | Issue the token inside Connect's answer. |
    | UX-6 / UX-6b | Tool default is the first choice of both lists, with no effort offered; a model newer than the login's tool shows disabled with the version it needs. | Offer the default model's efforts; hide newer models, or let the run fail. |
    | UX-7 / UX-8 | A model or effort not in the catalog is refused `invalid`; a seat that connects on its own takes no model or effort and needs a login provider. | A new refusal code; catalog entries for API providers. |
    | UX-11a | Turning Deliver tasks off gives back the Working task (`deliver_turned_off`). | The seat keeps it. |
    | UX-11b | An agent's Add task takes no outward actions, state, minimum strength or budget cap. | Allow outward actions, checked by the approval rule. |
    | UX-11c | While the seat holds work, its added task goes into that work's project. | The project of its latest work, or any. |
    | UX-13 | After a failed check only the owner or a planner completes the contract. | The adding seat retries its Backlog task. |
    | UX-14 | Refusal `add_task_limit`: 20 tasks per seat per rolling hour, no task from a seat-added task, 50 open agent-added tasks per workspace, then "Agents have added 50 open tasks" opens. | Only the rate, or a 429 answer. |
    | UX-15 | Native Codex and Grok seats have no effort list (their documents show no way the driver uses to pass one); a disclosed departure from the owner's request. | Hide effort for both whatever the documents later show. |
    | UX-16 | An agent-added task whose check fails opens "A task an agent added needs its contract". | Only the Backlog card and task page show it. |

18. **The choices made for the owner for the Imaginarium gallery.** The owner
    approved starting Part 3, the gallery tab (see the [gallery's
    status](imaginarium/PRD.md)). He did not read FR-030 to FR-041, which the
    managing agent wrote into the PRD from the proposal's IM-8 to IM-19, or
    decide the [open questions](imaginarium/PRD.md#decided-questions). Work
    proceeds with the build's answers.

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | Wording | FR-033 no longer says the Try it sheet shows no category; FR-039 names the action "Save to Ideas". | The proposal's wording. |
    | The four open questions | Ordinary per-task work folder; picture prompts not refused (tile and sheet say they need an image-tool agent); tasks go to the recorded Imaginarium project while its content is not deleted; every Send to Ready runs the usual rule checks. Answered by the owner on 2026-12-03 in question 28. | A folder under `~/Leverage/Imaginarium/` per task, a Blocked wait for an image tool, a project that cannot be deleted, no specific-details check on an unedited prompt. |

19. **Who wrote the eleven commits with no agent trailer.** Answered
    2026-12-03: the owner said "Codex wrote them". The list under [How the
    build is run](#how-the-build-is-run) is the record, since `main` cannot
    be rewritten.

20. **Where a person who adds a login is told about the providers' terms.**
    The repository is public, so people other than the owner can build and
    run the app. The [PRD's Risks](PRD.md#risks) and the [provider terms
    record](research/provider-terms/README.md) say a provider may not allow
    its tool to be driven by another app, or work to move between two logins
    of one provider, and may suspend an account. Documents say so:
    [DEPLOY.md](DEPLOY.md#the-first-run) and the README link both. The app
    shows no warning when a Gemini login is added, as the PRD's [Gemini login
    decision](PRD.md#open-decisions) says. (a) Answered 2026-12-03: "No
    note"; the Age of Lever page carries no terms note. (b) Answered: keep
    Gemini, and show no warning when a Gemini login is added. The PRD's
    Gemini login decision stands, and this closes question 20.

21. **The provider names and the marks beside them on the Age of Lever
    page.** Answered 2026-12-03: "Keep the glyphs"; updated 2026-12-08 by the
    owner to replace the Codex and Grok placeholders with monochrome inline
    SVG marks inside `.provider-mark` (`marketing-page/styles.css`) while
    keeping the Claude and Gemini Unicode glyphs and badge sizes. No
    third-party logo files are bundled, and no person has read any provider's
    brand or trademark guidelines. The footer and the README say the names
    belong to their owners and that Leverage is not affiliated with or
    endorsed by them.

22. **The choices made for the owner in the review fixes of
    2026-11-25.** The agents that fixed the review's findings (see
    [#45](https://github.com/yuric/leverage/pull/45)) took these choices;
    the owner made none. Most are in the
    [contract decisions](../api/contract/decisions.md) with their
    alternatives. Work proceeds with them.

    **Engine.**

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | UX-13a ([App round 2](../api/contract/decisions.md#app-round-2-ux)) | The seat that added a task never takes its `task.before_ready` check, any role, also after Complete contract; a planner's draft bar ignores role. One General agent with specific-details on: check errors, "Orchestrator offline" opens. | Adding seat checks its own task, or is barred only from the Complete contract it sent. |
    | UX-13b | Job result from a turned-off seat refused `forbidden`, job waits for its run timeout; a paused seat's result accepted. A turned-off self-connecting reviewer can still pass its held review. | Accept until the run timeout, or withdraw and requeue the job. |
    | UX-13c | Turned-off seat refused `create_task`; join instructions omit it. Paused seat may still add. | Create tasks independent of Off, or refuse paused too. |
    | UX-16 | Planner's draft closing "A task an agent added needs its contract": `inbox.resolved` carries `draft_contract`, planner as actor; Complete contract writes `complete_contract`, Edit contract null. | Null for a planner's draft. |
    | UX-9 | `change_seat` allowed while a transition is pending; PRD list of what a waiting holder or reviewer may send gains "report its model". | Refuse `pending`; revert the PRD sentence. |
    | UX-11d | Planner's draft takes no outward actions (stored ones kept); PRD Planner row and `roles.json` say planner changes title, details, criteria. | Draft may set outward actions, judged by the approval rule on the planner's words. |
    | General seat that drafted a contract, and that task's approval | Unchanged: kept only from that task's `task.before_ready` checks. | Keep it from the task's approval jobs too (new rule, PRD decision). |
    | DB-55 ([Data](../api/contract/decisions.md#data-db)) | Imaginarium project content cannot be deleted (server and app), per the gallery's [decided question](imaginarium/PRD.md#decided-questions); Done and Cancelled tasks can. Already-deleted workspaces not repaired. | Allow deletion; server makes a new Imaginarium project (also repairs). |
    | DB-56 | `task.created` has one shape, version 2, changed in place pre-release; version 1 read only. | Fold fields into version 1, or two live shapes and change the versioning rule. |
    | DB-57 | One cost report, verdict or job result at most 100,000 USD; a total holds at most 99,999,999.999999 (about 1,000 maximum reports fill it). | Another figure, a workspace ceiling, or a total that stops growing instead of refusing. |
    | Finishing task and a lapsed review lease | A General builder an open review still names is not free for a waiting Finishing task until that review lease ends. | Block only on a lapsed task lease. |
    | Owner identity read (`get_owner_identity`, [Account menu](../api/contract/decisions.md#account-menu)) | Stays final, as pull request 41 shipped it. | Mark provisional until subscription work settles the account row. |
    | Repair of old step rows | Migration `20261125190000` rebuilds steps of promoted Imaginarium ideas from the log; `bin/restore` repairs only a dump not recording it. | Rake task at every start and before every restore (hides drift from `leverage:verify_log`). |

    **Log audit.**

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | UX-17 ([App round 2](../api/contract/decisions.md#app-round-2-ux)) | Audit's reading of a New prompt logged before App round 2 has no end date, covers only that seat's own work. | End it at a marker of the first build with UX-2 (the log carries none today). |
    | `lease_seat_id` clause of the audit's builder reading | Kept, mirroring `Leases.builder_grantee`. | Read `task.claimed` only. |

    **API hardening.**

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | Refused sign-in while wrong passwords are counted | 401 `unauthenticated`, "Too many wrong sign-ins. Wait a minute and try again", inside the five transport codes; app shows its wrong-details sentence meanwhile. | Sixth transport code 429, or app reads the 401's message. |
    | How wrong passwords are counted | One in-memory server-wide count: ten in rolling 60 s, cleared by restart; a Mac program can keep sign-in refused, open sessions unaffected. | Durable columns on the user with growing delays. |
    | Two long polls on one token | Newer waits; older ends within 250 ms. | Answer the second at once as `wait=0` (helper re-asks without pause). |
    | New text limits | Question, assumption, answer, project goal, brief entry 4,000 chars; access request 2,000; project name 300; at most 100 brief entries; app does not enforce. Seat, credential, helper names, sign-in fields, `briefing_hash`: body limit only. | 50 brief entries (review's proposal), or other numbers. |
    | Body limit beyond the review's verdicts | 400 `malformed` over 4 MiB, Rack middleware; Puma still spools such a body to a temp file first. | Sixth transport code 413, or Puma `http_content_length_limit`. |
    | Landing prompt ([GA-13](../api/contract/decisions.md#general-role-ga)) | Gains one sentence: never put the token on a command line. | Change only the join instructions. |
    | Where a prompt-connected agent keeps its token | File in a `mktemp -d` folder, lost at Mac restart; seat then needs Remove and a new prompt. | Fixed folder under home named after the seat. |
    | Dump made by a later version | `bin/restore` refuses it, target untouched. | Let it reach the replay test; document as unsupported. |
    | Dependabot | Weekly gem updates in one grouped PR, plus Ruby and PostgreSQL images; digest update must also change ADR 0002, and `api/.ruby-version` when Ruby moves, by hand. | Update by hand, or drop the gem entry. |
    | Empty secrets in `.env.example` | `scripts/make_env.py` makes `.env`; compose requires `POSTGRES_PASSWORD`, `SECRET_KEY_BASE`; `LEVERAGE_API_DB_PASSWORD` optional, so a hand-made `.env` without it runs the server as the owner role. | Working example values refused in the entrypoint (which runs after the database is made with the known password). |

    **Mac.**

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | Folders under `~/Library` | Work reference may not name `~/Library` except inside `~/Library/CloudStorage` and `~/Library/Mobile Documents`. | Refuse all, or only named start-up and settings folders. |
    | Other folders holding secrets | `~/.ssh` and providers' own folders under home not refused; DEPLOY.md says so. | Refuse them, or accept an agent-written work reference only for owner-chosen folders (PRD change). |
    | Three give-backs in a row end the runner | Whatever the work, code 4; one task whose work reference is a link stops each app-run builder meeting it. | Count only repeats of the same task or review (alternating stuck work could spin). |
    | Released work offered back to the releasing seat | Runner-only fix; server still offers it (see [Waiting for the owner](#waiting-for-the-owner)). | Eligibility stops offering it (PRD change). |
    | Rolling back an Add whose result may have reached the server | Keep the saved token or signed-in folder when a reply is lost. The guarded start-up sweep the owner chose on 2026-12-03 reconciles it. A definitive refusal or a stop before the first send still rolls back the Add. | Claude originally chose immediate rollback, which could erase a credential the server had activated. |
    | Usage figure that cannot be believed (negative, fractional, not finite, above 9e15) | Reads as 0 tokens: answer kept, run cost under-reported. | Treat as a failed tool run. |
    | Two new start-up screens | "Leverage could not use its folder" and "Leverage's database needs its password back"; server-failed sentence names `logs/app.log`; PRD names no copy. | Write the copy into a PRD first, or reuse the server-failed screen. |
    | Names for another support folder | `leverage-app-<8 hex>`, `owner-session-<8 hex>` from an FNV-1a hash of the path; `LEVERAGE_COMPOSE_PROJECT` still wins. | Refuse to start with `LEVERAGE_SUPPORT_DIR` set and no `LEVERAGE_COMPOSE_PROJECT`. |

    **Scripts and evals.**

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | Subscription preview's tests | Run in a CI job of their own; whether the ruleset requires it is the owner's call. | A step in the marketing page job. |
    | Help and probe evidence in the model catalog | Must name the value as a whole id, any repository file counts; Claude's default model still cites ARCHITECTURE.md ([UX-5](../api/contract/decisions.md#app-round-2-ux), reworded). | Only recorded-reply folders count (needs a recorded Claude probe or null default model). Grok docs pages may be re-read against the recorded list (grok-4.6, grok-4.5, not grok-4.7). |
    | Ruby image's tag | Written out in `api/Dockerfile`, test keeps it equal to `api/.ruby-version`, so Dependabot reads it. | Keep the `ARG`; Dependabot skips the image. |
    | `restore_drill.sh --from-project` | Takes only a `leverage-e2e-` project, no override. | Override naming the project to remove. |
    | Not-run reason of Claude Code's eval results | Reads "Claude Code refused every run on this Mac"; eval check refuses a reason missing that name or with account or billing words. | Fixed vocabulary of reasons, or no guard. |
    | Who may change eval results | CONTRIBUTING.md: only the maintainer's or managing agent's real run. | Leave to review. |
    | `changes` entry between runs | Not required; README says CI does not read `changes`. | Eval check demands one when consecutive runs differ. |
    | `job_rules_sha256` | Added to committed General results and ledger entries, after checking General job rules unchanged since before every General run. | Accept old records without it, or rerun the General suites. |

    **Documents.** Questions 17 to 21 hold that branch's choices. One more:

    | ID | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | AGENTS.md `Co-Authored-By` | No longer asks that the trailer carry an address, since CONTRIBUTING.md and MAINTENANCE.md do not. | Require the address in CONTRIBUTING.md; restore the words in AGENTS.md. |

23. **The choices for a blocking question from an app-run builder.**

    | Choice | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | Assumption | Runner supplies an empty assumption (tool gave only a reason). | Fixed assumption that the contract still applies. |
    | Missing reason | Ask "What does the builder need to continue?". | Name the criterion in the fallback question. |
    | Rework after a rule check | One question covers all such rework under the same lease. | One question per rule that refuses a submit. |
    | Overturned answer | Use a replacement already on the question, or give back the task if the overturn is read first; overturn without replacement is allowed, opens no hold or Needs you item. | Owner answers later; runner keeps waiting on the same question. |
    | Allowance across handoff | Briefing carries the lease's recorded runner questions outside its hash; server finds targets in idempotency keys, so a runner continuing on another credential shares the allowance. | Dedicated question field for the target. |

24. **Task comments.**

    | Choice | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | Length | Max 4,000 characters per request, trimmed first. | Apply the limit after trimming. |
    | Briefing changes | Comments follow answers; hash unchanged. | Agents acknowledge a fresh hash after every comment. |
    | Command receipts | Return the new comment id; save ids from a claim briefing so a retry reads originals while content is present. | Store text in the receipt, scrub on content deletion. |
    | Thread order | Answers at their own timestamps, showing which question they answer. | Each answer directly below its question. |
    | Claim and timer ordering | Provisional Holder may comment; briefings still delivered after claim completes; due timers reconcile before Add comment; comment leaves work and timing alone. | Comments only on live leases; a comment triggers another Finishing pass. |
    | Runner prompts | Quote comments in build, review and rule-rework prompts. | Also in the prompt for an approved outward action. |
    | Client compatibility | Mac client treats an absent comment array from an older server as empty. | Require the field; update server and client together. |

25. **Automatic agent restarts and roster presence.** Recovery is answered: the
    owner chose completed work from the current run, or Start, to reset the
    budget ([FR-048](PRD.md#restarting-agents)). The server uses the existing
    run marker to identify a gate's run, and a job result that passes a question
    on counts as completed (alternative: count only jobs that settle it, with
    the helper's launch report as run boundary).

    | Choice | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | Concurrent handover | Recheck the token under the workspace lock on budget-resetting commands. | Check at request arrival. |
    | Failed launch | A failed automatic `start_seat` counts like an error stop (reaches Needs you). | Count only launched runs that reported an error; separate item for launch errors. |
    | Upgrade | Previously stopped errors get the first delay from the upgrade (no historic failure time). | Wait for the owner to start them once. |
    | Helper reconnect | Keep deadlines and open items; offer queued start to the new helper with the same request id. | Start at once on reconnect; new retry cycle if the run stops. |
    | Handoff decision | Open: should the fallback wording in [ADR 0008](adr/0008-how-a-run-moves-to-another-account.md) refer to FR-048? Placement timer still handles limits and sign-outs; error timer shares placement and helper request. | Supersede that wording in an ADR after owner review. |
    | Presence and navigation | Server returns presence with the existing cutoff; Open Agents is a navigation choice in the contract. | Duplicate cutoff in the app, or a separate UI link. |
    | Replay | Replay count and restart items from seat events; work-earned reset links to the recorded completion; run markers and restart deadline live with the seat. | Add process start/stop events and infer resets. |
    | Eligibility after queuing | Recheck before the helper gets the token; a pause or hold can fail the request pre-launch and it still uses its attempt; a closing hold can replace a mismatched queued start. | Retain the request until the helper can pick it up again. |
    | Lost start report | A completed automatic start request confirms launch. | Run stays unconfirmed until next reconnect. |
    | Mac timing and names | Presence refreshes with the roster (last seen vs older server); read current agent name for Needs you and notifications. | Separate Mac presence clock; copy the name into the item. |
    | End-to-end time | Wait the first delay, accelerate later deadlines in the isolated test database; API tests cover exact delays. | Wait the whole 21 minutes. |

    The handoff decision is answered, *chosen meanwhile, by an overnight ruling of the orchestrator under the owner's delegation (2026-12-07):*
    the fallback wording of
    [ADR 0008](adr/0008-how-a-run-moves-to-another-account.md) is read as
    pointing to [FR-048](PRD.md#restarting-agents) for an agent that stops
    with an error. ADR 0008 is Accepted, so its text is not edited; this
    entry is the pointer. Open: the owner confirms or reverses it, and
    whether ADR 0008 gains the line.

26. **Hosted workspace access.** Offline lease accounting is answered: the owner
    chose to let a valid lease resume offline after a Docker reboot or upgrade
    ([FR-053](PRD.md#hosted-workspace-access)). Known limits: an abrupt restart
    can lose about a minute of uncheckpointed time; time stopped with the clock
    held back is unmeasurable; rollback then slew can overcharge up to the total
    corrections (early expiry recovers online); time with no lease check during
    a sweep stall and VM reboot is outside the guarantee.

    | Choice | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | Native session maximum age | 90 days from sign-in, 30-day idle deadline. | 180 days. |
    | Recovery mail | Limits by client address; same-purpose mail for one account coalesced in the 15-minute window while its link is usable. | One message per eligible request. |
    | Account rejection | Recognize the native session and grant endpoints' current rejection replies. | Deploy a new machine-readable code first. |
    | Recovery checks | Retry online validation about once a minute after lease expiry while a native session is saved. | None recorded. |
    | Earlier-password waits | Per account: ten wrong comparisons give a 1-minute wait, doubling to a 15-minute cap (count cap 14). Ten primary slots per workspace, each kept 24 h after its last wrong proof; others share a comparison every 1/2/4/8/15 min (count cap 5). Counts drop one per quiet hour at next failure. Correct password links; a full pool can delay a new account; PostgreSQL clock steps can shorten or restart waits. | None recorded. |
    | Clients without a work deadline | Runner uses its 3-minute estimate until a heartbeat gives the deadline; MCP uses its activity window; helper commands use their report attempt ceiling. | Server deadlines in continuation and helper replies. |
    | Linking to the wrong hosted account | Open: proof-based transfer with fresh sign-in to both accounts, support-assisted recovery with verified ownership, or recovery from a pre-link backup into a separate installation. Binding stays after first link; no transfer flow exists. | (the three options are the question) |
    | Distributed password guessing | Open: account-level detection with a challenge or alerts that cannot lock the owner out. Branch keeps the per-address limit. | (open) |
    | Hosted proxy trust | Open: which proxies to trust and how to verify the client address at the edge (`request.remote_ip`, no explicit `trusted_proxies`). Branch keeps current configuration. | (open) |

    The three open rows are answered, *chosen meanwhile, by an overnight ruling of the orchestrator under the owner's delegation (2026-12-07):*
    there is no transfer flow for a workspace linked to the wrong hosted
    account. Two follow-ups are recorded and not built: a service-wide
    alarm on failed sign-ins in the account service, and its trusted
    proxies set to the VPC's address range, with a test. Until they are
    built the per-address limit and the current proxy configuration stay.
    Open: the owner confirms or reverses it.

27. **Task-claim rules (FR-055 through FR-058).**

    | Choice | Chosen meanwhile | Alternative |
    | --- | --- | --- |
    | Review give-back | Reviewer's explicit release counts as unable to continue; credential-report or app release keeps the reviewer eligible. | New required reason on the call. |
    | Refusal | Claim-next refusal stays `not_eligible`, recorded once per release, version and round. | New refusal, checked on every poll. |
    | Exclusion resets | Owner actions and a changed work reference in event history reset; switch off permits claims at once, switch on restores unreset exclusions. | Forget exclusions while off. |
    | Standard gate | Keep Only note it (logs, permits). | Fix the gate to block. |
    | Ready item | Refused for every agent without a hold, with Edit contract, Turn the rule off, Cancel; connected alternatives counted from 90-second poll window and app run status, busy included; review with no other reviewer uses No reviewer is eligible with the give-back switch. | Hold to lift before a new builder can claim; count every configured agent. |
    | Comments | Builder comment renews its claim in the same transaction (paused clock stays paused, full budget, like a heartbeat); reviewer comments leave the review lease alone. | Leave remaining time; renew reviews from comments. |
    | Reminder | Whole minutes 1 to 1,440; wait starts at effective expiry; current threshold applies to existing waits; uses Ready state incl. hold shown in Blocked; open item survives rule edits and provisional claims until actual claim or departure; elapsed time at read time with former agent's name ("An agent" if unavailable); Open task goes to task page. | Wider bounds; freeze threshold at expiry; restart wait when hold closes; retract on rule edits; provisional claim as pickup; frozen duration; open Edit contract. |
    | Connection length | Policy applies to builder and reviewer grants and renewals incl. Finishing; chosen length counts once per task, round, seat, rule version; bounds in API; Settings uses the existing integer editor labelled for two connection types. | Only in Working; one new check every heartbeat. |
    | Startup | Add every missing shipped rule, also to partial workspaces, keep installed rules and switches, run default update in same transition. | One-time special case for the four new rules. |

    *Chosen meanwhile, by an overnight ruling of the orchestrator under the owner's delegation (2026-12-07):* the nine choices are confirmed
    as built. Open: the owner confirms or reverses it.

28. **The open questions of the Imaginarium gallery, after the database
    catalog.** Answered 2026-12-03. The gallery reads its catalog from the
    local API ([#55](https://github.com/yuric/leverage/pull/55)). The
    [decided questions](imaginarium/PRD.md#decided-questions) answer question
    18's four open ones. The code changes are separate pull requests; until
    they merge, the build keeps the choices it made meanwhile.

    | Question | The owner's answer | The build today |
    | --- | --- | --- |
    | Where agents build | `~/Leverage/Imaginarium/<task>`: a new folder per task, set as the work reference when sent. | Built: Send to Ready makes `~/Leverage/Imaginarium/<task id>` and sends it as the work reference (FR-038). |
    | Picture prompts, no image tool | "Hold until one connects": the task waits in Blocked with a Needs you item. | Built: held with `no_image_tool` until an enabled agent declares `image_tool` (FR-038, question 35). |
    | Renaming or deleting the project | "Keep today's (Recommended)". | Server refuses to delete its content; gallery says unavailable if deleted; Done and Cancelled task content can be deleted. |
    | Specific-details check | "Skip unedited (Recommended)": it does not run on prompts the owner has not edited. | Built: the rule records not applicable while a gallery task's contract is its entry's, with any fill-ins (FR-038). |

    Building "Skip unedited", Claude chose what counts as unedited: the
    entry's title, its prompt with each Make it yours fill-in given text
    that is not blank, and its Done when checks in order followed by the
    review. Changing a fill-in is not an edit; Edit prompt, a changed title
    or check, or a blank fill-in is. The server decides it from the task's
    catalog entry and version, so a later Edit contract back to the
    entry's own text skips the check again. Alternative: only the
    defaults count as unedited, or the app says whether the owner edited.

    Building "Where agents build", Claude chose the folder's name and when
    it is made: `<task>` is the task id, and the app makes the folder on
    the owner's Mac just before Send to Ready's Complete contract, writing
    the reference from `~` so that no home folder path reaches the task or
    the log. Save to Ideas makes no folder and sets no reference, so an
    idea promoted and completed later uses the ordinary per-task folder.
    Alternative: a folder named from the title, or one made at Save to
    Ideas too.

29. **OpenRouter in the tokens' switch-on.** Answered 2026-12-01: OpenRouter
    counts as its own provider and carries out work through opencode
    (FR-075, [#108](https://github.com/yuric/leverage/pull/108)). The number
    is kept so that references to later questions stay valid.

30. **Admin v1** ([#105](https://github.com/yuric/leverage/pull/105)).
    - **Retrying a pending Stripe Customer email.** The web task retries it
      on the next admin save, on Retry, or through
      `accounts:sync_stripe_emails`. An automatic retry in the mail worker
      would give that worker Stripe secrets. Decided by the owner on
      2026-12-02: retries stay manual, so only the web task holds the Stripe
      key.
    - **The deletion notice.** Decided by the owner on 2026-12-02: an
      admin deletion's email says only "Your Leverage account was deleted
      by the Leverage team. It can't be recovered."
    - **`last_admin` on the Mac.** Decided by the owner on 2026-12-02:
      the Mac shows "You are the only admin. Make another account an admin
      before deleting yours.", as the web does.
    - **The billing runbook's restricted key** now names Subscriptions
      write access alongside Prices read access, because the plan and
      cancel calls update subscriptions. The operator verifies those
      permissions before rollout.

31. **Directing agents, checkpoints 1 through 6 ([#107](https://github.com/yuric/leverage/pull/107)).**
    Decided by Claude on 2026-12-01, waiting for the owner's review.

    - Q1. Align the Open decisions wording with FR-139. Recommendations
      queue when the item opens. Dispatch requires the capability.
    - Q2. Ask again re-arms the same mention with `mention.rearmed`.
      Its owner message, billing project and limit count stay fixed. Each
      attempt retains its own id for late cost reports.
    - Q3. Let any agent take it clears a delegate on any nonterminal task
      without a provisional or pending claim. It preserves the current
      lease. Setting a delegate retains FR-133's three-state guard.
    - Q4. Record `seat.capabilities_declared`, `access.response_saved`
      and `access.response_read`. On the first read of a saved response
      the app records it through the transition function with a key
      derived from the response id. Replay checks the complete declared
      capability set and each response's read state.
    - Q5. On a Ready task, “Offer it to {agent} again” has its own owner
      command and lifecycle row. Its `task.offered_again` event names the
      task and seats whose blocked-release exclusions it clears. The
      existing Offer task again action in Finishing keeps its own row.
    - Q6. Compare the complete set of open Blocked tag ids and revisions
      with the release snapshot. Any difference lifts the exclusion. New
      Warnings and already-resolved Blocked tags preserve it.
    - Q7. The C1 Release writer records a nonempty snapshot with a blocked
      release. With no open Blocked tag it refuses `invalid_state` and
      retains the lease. Claim and the floor use the exclusion in C4.
    - Q8. Through C2, existing Needs you writers offer executable choices.
      A single list records the C3 choices awaiting handlers. C3 removes
      that gate as its handlers become available.
    - Claude's C1 revision decision. A command that raises the task's
      minimum strength rank above its delegate's rank clears that
      delegate with `escalated`.
    - Q9. Admin v1 retains question 30. Directing agents uses question
      31 after merging the profile image ADR from main.
    - Q10. Decided by the owner on 2026-12-03: "Allow best-effort".
      App-run agents may reply in chat and give recommendations using each
      tool's own read-only flags, although no harness can prove its file
      and shell access fully off
      ([Directing PRD](directing/PRD.md#decided-questions)). The runner,
      the server, the five harness descriptors (`best_effort_isolation`),
      FR-131, FR-139 and the Risks rows now carry this out
      ([ADR 0033](adr/0033-best-effort-isolation-for-app-run-replies.md)).
      All five harnesses are best-effort (question 38) and none is
      verified. A harness moves to verified once the maintainer
      runs the isolated invocation check and records passing evidence in
      its harness descriptor. Self-connected agents can reply through MCP.
      In C5, test the runner with a capable stand-in and check every
      shipping declaration. Add the maintainer-only
      `scripts/real_mention_isolation_check.sh` and its stand-in self-test.
      The real check uses the account configuration in a new empty folder
      and verifies file writes, shell, MCP tools and seat-token isolation.
      The maintainer runs it separately from the milestone and CI.
    - Q11. The generic queue writer stores the recommendation's supplied
      item revision, and requeue keeps it. Its fixture uses a qualifying
      item, a declared orchestrator and the complete job input. Queueing
      when an item opens, dispatch and timeout handling are C3.
    - Q12. Directing agents retains question 31. Its mention protocol moved
      from ADR 0028 to ADR 0029 at C2 because main took 0028 for the
      hosted account service.
      Main's ADR 0027 records owner-initiated Mac updates. For a later
      ADR-number collision, take the next free number after merging main
      and record it in the report. Ask Claude about a collision in
      a requirement id, trace number or migration timestamp.
    - Q13. Decided by Claude on 2026-12-01, waiting for the owner's review.
      Search on the server covers persisted task, project, agent, label
      and saved view titles or names. The Mac matches screens and actions
      using their buttons’ copy and eligibility. It keeps server order
      when combining the groups and shows up to twenty results in all.
    - Q14. Decided by Claude on 2026-12-01, waiting for the owner's review.
      Floor, search and saved view reads leave workspace work untouched.
      They use the same owner-session last use, first-use receipt and
      hosted lease checkpoint as the other authenticated owner reads.
    - Q15. Decided by Claude on 2026-12-02, waiting for the owner's review.
      The access item includes its latest response for Saved or Read by.
      The owner's events page includes the note rows its events name.
      Deleted note text becomes null while its id and time remain available.

    - Q16. Decided by Claude on 2026-12-02, waiting for the owner's review.
      A recommendation reports spend with its result. For unusable output,
      the agent binds a cost report to the claimed job with `job_id`, using
      its report key. The workspace lock protects the job, task and seat
      match. Only the job's project is charged. After withdrawal or
      timeout, actual spend reported late is omitted, as for rule checks.
      [Claude's decision](https://github.com/yuric/leverage/pull/107#issuecomment-7333686267).

    - Q17. Decided by Claude on 2026-12-02, waiting for the owner's review.
      All five roles see Report cost over MCP and in their join instructions.
      The task holder, reviewer or job holder can report usage under the
      existing server checks. An explicit job id still requires the live
      claim on that task by that agent.

    - Q18. Decided by Claude on 2026-12-02, waiting for the owner's review.
      Deleting project content closes its open budget item with no choice
      and withdraws any live recommendation. The note keeps its id and time.
      Its text is erased and the item refuses further notes.
      [Claude's decision](https://github.com/yuric/leverage/pull/107#issuecomment-7333946708).

    - Q19. Decided by Claude on 2026-12-02, waiting for the owner's review.
      Analytics shows recommendation job spend as “Suggesting solutions”.
      Its interruption and Needs you lists include the new registry values.
      The Mac keeps a fallback for future work kinds. Analytics counts
      spend reported against a mention attempt as replying.
      [Claude's decision](https://github.com/yuric/leverage/pull/107#issuecomment-7338212705).

    - Q20. Decided by Claude on 2026-12-02, waiting for the owner's review.
      Add task and Edit contract accept up to 200 tag entries at the HTTP
      boundary. The command refuses a resulting set of more than 20 under
      the workspace lock with `invalid_state`, before changing anything.
      [Claude's decision](https://github.com/yuric/leverage/pull/107#issuecomment-7339486011).
    - Q21. Decided by Claude on 2026-12-02, waiting for the owner's review.
      Hosted apps keeps trace 29. Delegated claim moves to 37, and traces
      30 through 36 keep their numbers. A later collision uses the next
      free number after merging main.
      [Claude's decision](https://github.com/yuric/leverage/pull/107#issuecomment-7340580643).

    - Q22. Decided by Claude on 2026-12-02, waiting for the owner's review.
      The four Hosted apps failure items have numbered choices and Other
      adds a task comment. Deploy approval binds the displayed image digest
      and gets no recommendation. A valid receipt that finishes the task
      resolves its dependent Blocked tags.
      [Claude's decision](https://github.com/yuric/leverage/pull/107#issuecomment-7340938002).

    - Q23. Decided by Claude on 2026-12-02, waiting for the owner's review.
      A Cancelled task keeps its open Blocked tags as history. The cycle
      check excludes edges from that task. A live task's tag naming a
      Cancelled task still counts and stays open.
      [Claude's decision](https://github.com/yuric/leverage/pull/107#issuecomment-7342996043).
    - Q24. Decided by Claude on 2026-12-02, waiting for the owner's review.
      Start records the run credential on the attempt and in its event,
      or null for a Prompt agent. Replay rebuilds the credential. A late
      helper report can mark only the account and agent of that attempt.
      [Claude's decision](https://github.com/yuric/leverage/pull/107#issuecomment-7343956617).
    - Q25. Decided by Claude on 2026-12-02, waiting for the owner's review.
      Owner mention status identifies the latest attempt for Ask again.
      Only the recipient of the owner's chat mention may recover the task
      already created from its New task request. A new attempt can retry
      a creation that was definitively refused.
      [Claude's decision](https://github.com/yuric/leverage/pull/107#issuecomment-7344101767).
    - Q26. Decided by Claude on 2026-12-02, waiting for the owner's review.
      Chat posts and mention replies accept up to 8,000 raw characters
      over HTTP. The command trims surrounding whitespace and refuses
      blank text or more than 4,000 remaining characters with
      `invalid_state`. Retries compare the original request bytes.
      [Claude's decision](https://github.com/yuric/leverage/pull/107#issuecomment-7344420301).
    - Q27. Decided by Claude on 2026-12-02, waiting for the owner's review.
      Add task, Create task and Set labels accept up to 200 label entries
      over HTTP. Under the workspace lock, an eleventh label is refused
      with `invalid_state`. Output is limited to ten labels.
    - Q28. Decided by Claude on 2026-12-02, waiting for the owner's review.
      All three seeded views use List with no grouping. Waiting on you
      matches an open task-scoped Needs you item. Blocked matches an open
      Blocked tag. Both sort by priority. No change for a day matches
      nonterminal tasks at 24 hours in state and lists the oldest first.
    - Q29. Decided by Claude on 2026-12-02, waiting for the owner's review.
      Last change uses the most recent task event's database time, `at`,
      or the task's creation time when it has no event. The board returns
      `last_changed_at` and its database `as_of` in one read. Time in
      state still starts at the last state change.
    - Q30. Decided by Claude on 2026-12-02, waiting for the owner's review.
      A disabled or removed recipient in this workspace gives the named
      entry `invalid_state`. The reply posts and consumes no quota for
      that entry. Its retry returns the saved outcome. Unknown IDs and
      IDs from another workspace keep the same whole-reply refusal.
      A role without the right to name a seat still gets `forbidden`.
      [Claude's decisions on Q27 through Q30](https://github.com/yuric/leverage/pull/107#issuecomment-7346061351).
    - Q31. Decided by Claude on 2026-12-02, waiting for the owner's review.
      Each retained exported task includes its delegate's ID and name.
      When a terminal task keeps a removed agent as its delegate, the
      export uses that agent's recorded name. A missing name falls back
      to the ID. Any agent has neither. Erasing content preserves the
      delegate on the task record. FR-085 still omits erased tasks.
      [Claude's decision](https://github.com/yuric/leverage/pull/107#issuecomment-7346558072).
    - Q32. Decided by Claude on 2026-12-02, waiting for the owner's review.
      A Save view request accepts a nonempty, trimmed name of at most
      200 Unicode characters. Each UUID filter array accepts at most
      200 unique entries. States and priorities accept at most eight and
      three unique values, respectively. These transport bounds apply to
      writes. Older saved views and exports remain readable.
      [Claude's decision](https://github.com/yuric/leverage/pull/107#issuecomment-7348976899).
    - Q33. Decided by Claude on 2026-12-02, waiting for the owner's review.
      Only the asking seat while it holds the task gets an offer for an
      unread access response and marks the response read. A former holder
      can read it directly without a mark. Reclaiming the task restores
      the offer if the response is unread and the request is still open.
      [Claude's decision](https://github.com/yuric/leverage/pull/107#issuecomment-7349158684).
    - Q34. Decided by Claude on 2026-12-02, waiting for the owner's review.
      An agent with permission to name seats gets a per-entry
      `invalid_state` for its own ID. Other valid entries and its reply
      still post. A role without that permission gets a whole-reply
      `forbidden`. The orchestrator alias excludes the replying agent.
      [Claude's decision](https://github.com/yuric/leverage/pull/107#issuecomment-7349158684).
    - Final review. Decided by Claude on 2026-12-02, waiting for the owner's
      review. FR-121 counts Needs you items for a seat's task or review
      work. Writing a recommendation does not make its orchestrator wait
      on the owner for the same item. The 10,000-task Board measured about
      1.0–1.2 seconds p95. There is no FR for a Board ceiling, so choosing
      one remains a follow-up outside milestone 8.
      [Final review decision](https://github.com/yuric/leverage/pull/107#issuecomment-7348824096).
    - Final revision. Recorded by Claude on 2026-12-02, waiting for the
      owner's review. A Raise the cap pick needs an amount above both the
      task's cap and its spend, whether or not it is recommended. For job
      work, FR-121 now counts neither Needs you items nor holds, so an
      orchestrator holding a job shows Doing a job. That goes slightly
      beyond the final review's item 11, which named Needs you items only.
      `cost.reported` version 2 adds a required field, so the golden
      traces that write it (01 to 29, 33 and 36) moved to version 2.
      Separate test commits (C5 carry-forward 10) were not made for
      `12aa29b3`. History is not rewritten, and the failing-before
      evidence is in the C5 report.
32. **Plan features (FR-189 to FR-197).** On 2026-12-02 the owner asked
    for every plan, and No subscription, to turn each feature on or off
    and give it a count, editable live on the admin page and shown in the
    plan text, with defaults chosen for them. Claude chose these, each
    open to the owner's change:
    - The six features and their defaults in
      [plan-features.md](subscription/plan-features.md#defaults). No
      subscription gets 3 agents, enough to finish the Core loop, and 1
      hosted app, by the owner's decision of 2026-12-01 that everybody
      gets one free app.
    - The Mac's checks fail open: a build with no subscription service, a
      plan list never read, a plan missing from the list, a feature
      missing from the answer and a failed count read all limit nothing.
    - A lower count never removes, pauses or stops anything; it shows
      "Over your plan's N".
    - Only the hosted apps count is enforced by a service. The other
      checks run in the open-source app.
    - Paid recommendations in Needs you are not a plan feature: they queue
      on the local server, which has no plan, when an item opens.
    - An admin change is recorded as `feature_<feature>@<plan key or
      none>`, since admin changes record no value. `none` is therefore
      refused as a plan key.
    - Chat and delegation locks the Chat tab only. Setting a task's
      delegate on the task page or from the command menu, and mentions in
      a task's Comments, stay available when it is off.
33. **The TLS check of an app's database connection.** The spike found
    that node-postgres, the usual driver of the npm web apps, fails every
    connection with `sslmode=require`, because it then checks the
    certificate against Node's store, which lacks the RDS authority.
    Chosen, the smallest change: the hosting service now hands apps
    `sslmode=no-verify`, TLS without a certificate check, which is what
    libpq's `require` already meant in the design. The alternative, a
    full check, needs the RDS certificate bundle in the generated
    Dockerfile, `NODE_EXTRA_CA_CERTS` and `sslmode=verify-full`, a Mac
    change the spike did not test. Keep it, or ask for the full check.
34. **A job result from a turned-off seat.** The owner's answer of
    2026-12-03 to "A seat with Work on tasks off, or turned off" says the
    seat "may finish a job or review it holds". For Work on tasks off that
    is what the server does. For a seat the owner has turned off, UX-13b
    still refuses its job result `forbidden` and leaves the job to its run
    timeout; the question the owner answered asked only about the join
    call, `permissions.create` and a held review. Claude kept UX-13b
    unchanged, the smaller reading. The alternative is to accept a
    turned-off seat's result until the job's run timeout.
35. **Purchase gate: who may buy while production runs sandbox keys.**
    Decided by Claude in a delegated run on 2026-12-02, waiting for the
    owner. Production runs Stripe sandbox keys, and any verified account
    could open a Checkout. The account service now reads
    `BILLING_PURCHASE_ACCOUNTS` (stack parameter
    `BillingPurchaseAccounts`): empty lets every account start a purchase,
    `none` lets none, and a list of account UUIDs lets only those; any
    other value lets none. A purchase is opening or reopening a Checkout
    or a plan change from the app; the plan list, the state read,
    receipts, the portal, cancelling, the webhook and the admin page are
    not gated. A refusal is the service's 503, which the current Mac app
    shows as "Subscriptions aren't available yet." The default stays
    empty, so nothing changes until the operator sets it: the owner
    decides whether production should run with a list of test accounts
    until the live cutover, and whether `none` is the cutover's pause.
    See [Pausing purchases](../infra/accounts/README.md#pausing-purchases).

36. **How a picture prompt waits for an image tool** (question 28). The
    owner chose "Hold until one connects". No agent reported an image tool,
    so Claude chose the smallest design that uses the existing holds and
    Needs you items, each open to the owner's change:
    - A twentieth hold reason, `no_image_tool` (no lease, in Blocked,
      `wait_owner`), and its item "Needs an agent with an image tool", with
      Open Agents, Cancel and Other. A Blocked tag was not used: it neither
      puts the task in Blocked nor opens a Needs you item (FR-144).
    - A seat says it has an image tool by declaring `image_tool` with
      `POST /v1/seat/capabilities`, beside `mention` and
      `propose_solutions`. The HTTP join instructions say so. Only a seat
      that connects on its own by HTTP calls can declare it today: the
      reference runner declares only `mention` and `propose_solutions`,
      and the MCP server replaces the body of every declaration with its
      own fixed list, so agents the app runs and agents that connect
      through MCP never declare it. In a workspace with only those, a
      picture task waits until the owner connects an agent of their own
      by HTTP calls with an image tool, or cancels it; the item's words say
      so. No harness was given an image-tool capability. The question for
      the owner was whether a harness descriptor or the MCP server should
      declare it.
    - The owner answered on 2026-12-03: "Per harness, automatic". Whether
      an agent the app runs has an image tool is a fact of its harness,
      `has_image_tool` in the harness descriptor, and needs no owner
      action. The coordinator made one real run of each installed harness
      that day, with the runner's flags and one prompt asking for a
      picture in the work folder. Codex and Antigravity each wrote a PNG
      there. Grok Build's image tool was not run, because a headless run
      cannot ask for approval. Claude Code has no image tool. opencode was
      not installed on the test Mac and was never run. So `codex` and
      `agy` say true, with evidence `probe`; `grok` and `claude_code` say
      false, with evidence `probe`; `opencode` says false, `unverified`,
      until a run shows otherwise. These are one run each, not a
      guarantee.
    - Built: the reference runner declares `image_tool` when its run
      starts on a harness that says true, beside `mention` and
      `propose_solutions`, with the same `POST /v1/seat/capabilities`, so
      the hold closes by the release path above. The server derives
      nothing: a seat that connects on its own still declares for itself,
      and the MCP server's fixed list is unchanged. A run follows its
      credential: after Change moves an agent to another login, or a
      handoff moves its run, the next run declares for the new harness
      and replaces the list. Until the run starts, the seat keeps its
      previous declaration.
    - The hold opens when Complete contract moves a gallery task whose
      entry needs `image_tool` into Ready while no enabled seat that is
      not removed has declared it. It closes, for every such task of the
      workspace, when an enabled seat declares it, or when the owner turns
      on a seat whose declaration already includes it. Cancel closes it
      too. A declaration is kept after its seat disconnects, so a seat
      that declared once counts until it is turned off, removed or
      declares again without it.
    - After the hold closes, any eligible builder may claim the task, also
      one without an image tool: claims are not limited to image-tool
      seats.
    - Its item queues a recommendation like every other task item.
    Alternative: limit claims of picture tasks to image-tool seats, offer
    "Send anyway", or read image tools from the harness descriptors.

37. **Docker-free runtime, 2026-12-03.** The owner approved a separate Docker-free
    development milestone and shipping the six onboarding fixes as ready.
    Docker is allowed in the development and release build pipeline. The
    person who downloads Leverage must be able to run their workspace
    and build a live app without Docker on that Mac. Diagnose forced-stop
    durability, measure the beta and then evaluate the shared builder
    and pusher before comparing signed workspace candidates.
    Confirm the minimum macOS and RAM to qualify, whether workspace
    services should continue after app quit as the beta's do, and
    whether to offer guided Docker download meanwhile. Stop a
    candidate on unrecoverable writes, an unsafe cutover, a boundary
    leak, or an unsupported minimum Mac. Item 1 remains open.
    [ADR 0032](adr/0032-evaluate-an-app-managed-linux-runtime.md)
38. **Antigravity and Grok stay off; turn on? (question 31, Q10;
    [ADR 0033](adr/0033-best-effort-isolation-for-app-run-replies.md)).**
    Answered by the owner on 2026-12-03: "I want anti-gravity and grok to
    work." Review of the first version proposed keeping both off, because
    Antigravity's read-only `--mode plan` answers with a plan to approve
    and Grok's plan mode had not been run then. Both are best-effort now:
    - No flag turns off Antigravity's file and shell tools, and it runs
      with the owner's own Antigravity settings, so its reply or
      recommendation runs the check's invocation, with no mode and full
      tools, in an empty temporary folder.
    - Grok passes `--permission-mode plan`, which answered a plain prompt
      in one maintainer run on 2026-12-03, grok 1.0.100; whether it turns
      every tool off is not verified.
    - An isolated run that fails or answers nothing readable fails only
      its mention attempt or recommendation job, and no longer counts
      toward the three failed tool runs that stop a seat.
    - The maintainer runs the real isolation check for both; Antigravity
      may report failed rather than unverifiable. Either way both stay
      best-effort and not verified.
    - The owner sees that isolation is best-effort and not verified in the
      PRD, the ADR, the descriptors and the changelog, and in the app: a
      line under the mention field says that an app-run reply is
      best-effort and that one on a tool with no read-only mode replies
      with its tools on.
39. **The apps domain's cookie and safe-browsing risks.** Decided by the
    owner on 2026-12-03, who chose "Accept for launch" when the
    coordinating session asked whether apps may be served on the main
    domain without a Public Suffix List entry: apps live at `<name>.ageoflever.com` at launch, with no Public
    Suffix List entry, and the four risks of
    [ADR 0030's Domain](adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#domain)
    are accepted for launch. Buying a separate domain and the list entry
    stay deferred, not ruled out. Recorded in the hosted apps PRD's
    answer 4 and in ADR 0030's fourth amendment. The owner can correct the
    wording of this record.
40. **Two Add token pop-ups and the plan's last API token (FR-193).** The
    count read only added tokens, so a pop-up closed while its token was
    being checked, and a second Add, could both take the last slot.
    Chosen by the coordinating session, open to the owner's change: the
    app counts the token Adds it started whose checks have not ended, and
    counts and sends Add one token at a time, keeping answer 32 (the
    checks run in the app, and the local server has no plan). Only a
    refusal, or an `invalid` or `malformed` answer, frees a sent Add's
    slot; any other answer may follow an earlier attempt the server took,
    so the Add keeps its key and its slot. While the helper still keeps
    the pasted token (60 seconds), the next count sends the same Add again
    under that key: the server answers it from its record once any first
    attempt still in its transaction has ended, and carries out one that
    never arrived, as the owner's Add asked. After that the count reads
    the key's record instead, and frees the slot when the server has none.
    Left open: a token still being checked from before the app restarted
    is not counted, since the credential list holds only added tokens; a
    first attempt that reaches the server more than 60 seconds after it
    was sent can take a slot the count has freed, though its check then
    fails without the token; and a count whose reads fail limits nothing,
    as answer 32 says. The alternative: the app sends the plan's
    count with `add_credential` and the server refuses under the
    workspace lock, which needs a contract field and a refusal code.
41. **Hosted apps figures the spike did not meet.** Two of the PRD's
    figures disagree with the spike's measurements of 2026-12-02
    ([Timeouts](../infra/hosted-apps/README.md#timeouts)). HA-17 says a
    page visit the app has not answered within 5 seconds gets "Waking
    up"; the router waits 5 seconds, but the page reached the browser at
    6.1 to 6.5 seconds, after the router's cold start, CloudFront and TLS.
    And the cluster paused within 10 minutes of the last request in 4 of
    5 cycles, but after 10.2 minutes in one. *Chosen meanwhile:* nothing
    changes; the router keeps its 5-second wait and the PRD its figures.
    Shortening the wait would show "Waking up" for apps that answer in
    4 seconds, and no setting of ours sets when the cluster pauses.
    Decide whether HA-17's 5 seconds is the router's wait or what the
    visitor sees, and whether one pause past 10 minutes is acceptable.
    On the deployed service on 5 December 2026 "Waking up" reached the
    client 13.0 to 13.9 seconds after the request, and the cluster paused
    about 13 minutes after the last request with the database guard
    running
    ([results](../infra/hosted-apps/README.md#results-of-5-december-2026)).
    *Chosen meanwhile, by an overnight ruling of the orchestrator under the owner's delegation (2026-12-07):* HA-17's 5 seconds are the
    router's wait, which HA-17 now says; the pause of about 13 minutes is
    accepted, and the documented bound is 15 minutes (spike item 3 and
    the Hosted apps PRD's measurement 3). No setting changes. Open: the
    owner confirms or reverses it.

42. **The old live apps per account value.** Plan features replaced the
    one setting with the Plan features grid, and nothing reads the old
    `settings` row. *Chosen:* its value is not carried into the grid. The
    [defaults table](subscription/plan-features.md#defaults) gives Hosted
    apps 1 for No subscription, Starter and Plus, and 10 for Pro. A
    migration raising counts still at those defaults to a legacy value of,
    say, 3 would have given No subscription (every account without a
    subscription, free ones included), Starter and Plus three live apps
    each, and left Pro at 10; with a legacy value of 1 nothing changes. It
    would have done so ahead of your answer and with no admin change
    recorded, where the contract says every account gets one free hosted
    app (HA-18). FR-189 lets the counts be set. What you may want: check
    the old value in production (not verified here); if it is above 1 and
    you want it, set the Hosted apps count in the grid, where each change
    is logged.
43. **Update App failure and fallback wording.** The PRD fixes none of it.
    The failure phases named (feed, download, verification, install, macOS
    too old), their wording, and the three fallback reasons beyond a source
    build (not in an Applications folder, changed on disk since launch, a
    release installed from its download) are the implementer's. The
    download still opens at once on a source build (FR-001); the notice
    only says why. FR-001 names only "the verified Mac download". After a
    failed update, once the offer is confirmed again, Open Download opens
    the confirmed release's own tag-pinned disk image, the GitHub asset
    whose checksum the release channel checks, so a promotion that starts
    after the recheck cannot change the build opened. After Sparkle
    rejected that image's bytes, it opens `/download/mac` instead; that
    copy can already serve the next build while a promotion is pending, a
    window the app cannot close without a change to the release channel.
    A recheck that cannot read the release manifest, or reads an approved
    build whose update fields are unreadable, reuses the sentence for an
    unreachable feed instead of saying the update is gone, and a source
    build keeps Update App visible after a failed check. The owner can
    correct the wording.
44. **Does a working API token count toward "Add two logins"?**
    Resolved 2026-12-07 by the PRD as written, with no change to it (V95, V98, V100):
    [OB-1](onboarding/PRD.md#what-decides-which-part-shows) says "An API
    token is not a login", so only logins count toward the step, and the
    checklist's count, names, note and Add credential hint read logins
    only. A working token is still offered on the Agents screen (OB-15).
    The Agents step counts providers by vendor, as the provider rule does
    ([Shipped rules](PRD.md#shipped-rules)): a Claude login's agent and a
    Claude API token's agent are one provider, and OpenRouter counts as its
    own.
45. **A failed mention reply ends its attempt at once? (FR-128).** Asked
    "build the fix so a failed reply ends at once?" Answered 2026-12-04:
    yes, as built. [Pull request #203](https://github.com/yuric/leverage/pull/203)
    built it, and the proposed FR-128 sentence below is now in the PRD. In
    it, when the run
    for an open attempt fails, returns nothing the runner can post, cannot
    be prepared from its material, or its reply or task request is refused
    or not taken, the seat calls the new `POST /v1/mentions/{id}/fail`
    (`fail_mention`). The attempt ends `failed` at once in
    `mention.attempt_ended` version 2, and the mention waits for Ask again
    as after a timeout, so nothing retries on its own. When the runner
    cannot read the answer to its reply or task request, it reads the
    server's record of that command by its key before it sends a failure.
    The runner sends no call of an attempt after the attempt's deadline,
    which ends whatever the server has not taken by then. It measures that
    deadline on its monotonic clock from the attempt's start, so setting
    the Mac's clock does not move it. An answer that is not about the call
    itself, such as the API's `503` while its release permit has lapsed,
    sends the call again under the same key until the deadline. A failure
    whose answer cannot be read is settled by the server's record, and
    sent again under its key if the server never took it. The start of
    an attempt is sent again under its key for at most ten minutes from
    its first send, so a start whose answers are lost never holds the
    seat; the runner keeps that key and reads its record while it goes
    on polling, so an attempt the last send opened is answered at once.
    The attempt's deadline is read against the clocks taken before the
    first send, and is never more than ten minutes from the answer. A run stopped by a limit or a sign-out is left to the helper's
    report. A refused task request, such as `add_task_limit`, still posts
    its reply, and the join instructions say so. Cost stays a separate
    call, sent after the attempt's ending, and sent again later under its
    key if the server has not taken it, each in turn so that one the
    server keeps failing holds back no other. The report is written to a
    file of its own as soon as the run's usage is known, before the reply
    or failure is sent, in the seat's folder under the support folder
    (ids, key and usage, no secret), and removed once the server has
    answered it: the seat's next run sends what a runner that exited
    left, for instance when the account stopped during a cost outage or
    the seat's token was replaced. No run of another seat or workspace
    reads it.
    Decided in the pull request: a task request names its attempt
    (`attempt_id` in `CreateTaskRequest`, DB-59), and the API takes it
    only while that attempt is open, under the workspace lock, so a
    request the runner gave up on at the deadline that the API runs after
    Ask again started a new attempt is refused, never used for the new
    one. A request that names no attempt, from an older client or an
    agent that does not send it, is still checked against whichever
    attempt is open, so that window stays open for them. The owner
    accepted a sentence for FR-128, because FR-128 said the seat fails the
    attempt when its task request was refused, but the runner and the join
    instructions post the reply without the task: "A task request
    the API refuses, such as `add_task_limit`, does not end the attempt:
    the seat still posts its reply, without the task. A task request
    rejected as invalid or not taken ends it as failed." Released builds: beta.3 to
    beta.6 read `ending` as replied, timed_out or interrupted only. If one
    of them were given a `failed` ending, its whole owner chat read, or the
    whole task page read holding that mention, would fail to decode, not
    just one row. None of them can be given one: each public build runs
    only the API image bundled with it, and before starting it refuses a
    database that holds a migration it does not know, which this change's
    migration is, showing that the workspace needs a newer release. Their
    requests carry no client version, so the server could not tell them
    apart. Shipping it is one-way: once a database has this migration, an
    earlier beta does not open it, and going back means restoring the
    saved before-upgrade backup and losing what came after.
    *Alternative (not chosen):* keep the 10-minute timeout as the only end.

<!-- markdownlint-disable-next-line MD029 -->
46. **Hosted apps snapshot caps and clean-up.** Answered 2026-12-04:
    keep as built. A
    snapshot holds at most 100,000 entries and 1 GiB of files, the image
    caps the hosting service already applies, and one past them is
    reported as a failed copy, with no new cause or wording. The helper
    removes a task's snapshots and local images only once a removal leaves
    it with no app, keeping a note to try again when Docker is not
    running, since the server's answer to a receipt does not tell a valid
    one from one that failed its check, after which Retry deploy needs
    both; a live app's, and those of a deploy waived before its deploy
    request, stay until the owner deletes them. Docker's build cache is
    not pruned, as it is the owner's for every project. *Alternative:* a
    cause of its own for a folder that is too large, and a clean-up when
    the action ends, which needs the server to tell the helper (not
    chosen).

<!-- markdownlint-disable-next-line MD029 -->
47. **What a restore does to the bearer tokens in the dump.** A dump holds
    every owner session, agent token and helper token as they were, and
    cannot know which were ended after it: a restore brought back the token
    of an agent removed since (tracker O20) and a source build's owner
    session signed out since, and the app then started every agent that
    had been running (O23). Answered 2026-12-04: keep as built, so
    `bin/restore`
    ends them all in the restored database. Every owner session is deleted,
    as Sign out deletes one, so the owner signs in again; every agent's
    token is cleared, no agent is wanted running and no restart the dump
    had queued is kept, so an agent that connects on its own is removed
    and connected again, and an agent the app runs waits for the owner's
    Start; the helper's token is replaced,
    and the app issues it a new one at its start. No event is written and
    the log replays as before ([Restoring](DEPLOY.md#restoring)). The
    alternative, not chosen, was to keep what the dump holds and have the
    maintainer end the revoked ones by hand, as DEPLOY.md said before; no
    narrower rule is
    safe, because nothing in the dump tells which tokens were revoked later.

<!-- markdownlint-disable-next-line MD029 -->
49. **How long a Hosted apps deploy may take, and how soon a stopped one
    ends.** The PRD sets no limit. Answered 2026-12-04: keep as built in
    [#224](https://github.com/yuric/leverage/pull/224): no deploy step up to the switch begins 15 minutes
    after the deploy started, the helper follows a deploy or a removal for
    17 minutes, and a deploy whose step began 16 minutes ago is failed on
    its owner's read. When nobody calls, the hourly figures run is the
    automatic recovery: it fails such a deploy, and starts again a removal
    or a cleanup whose worker stopped, so these can take up to about an
    hour and a quarter to end. A grant for a digest whose image is being
    deleted is refused and retried until the deletion ends, or for at
    most 16 minutes when its worker stopped. Each app keeps the version
    a redeploy replaced, with its image and files, until the next
    redeploy, so a Waive after the Mac refused a receipt can put it back;
    a Waive that cannot put an earlier version back leaves the app live.
    Other limits, or a schedule of its own for the sweep, were not
    chosen.

<!-- markdownlint-disable-next-line MD029 -->
50. **What the Subscription page says in a build with no subscription
    service.** The PRD fixes no text; [the billing
    handoff](subscription/billing-handoff.md#what-the-mac-does) says only
    that such builds "say subscriptions are not available". The page no
    longer shows the failure line "The plans could not be read" with Try
    again, which reads as an error. It shows one sentence and no button:
    "This build of Leverage has no subscriptions." A service that is
    configured but cannot be reached keeps the failure line and Try again.
    Answered 2026-12-04: keep the sentence. It shows only in builds with
    no subscription service; the public build is unaffected. Two options:
    - **Keep the sentence** (chosen).
    - **Keep the failure message** for every build, as before this change
      (not chosen).

<!-- markdownlint-disable-next-line MD029 -->
52. **How long a Hosted apps grant is kept, and when a deploy's switch
    may still land.** The PRD sets neither. Answered 2026-12-04: keep as
    built in the hosting lifecycle follow-ups: a grant keeps no expiry
    from its issue, like the deploy record it may name, so a Waive finds it
    however late, also one whose push failed; a Waive naming a grant the
    app does not know is refused `404 grant_not_found`
    ([hosting-api.md](hosted-apps/hosting-api.md#remove-app)). The Mac
    helper treats it as any final refusal. A deploy's switch is not sent
    after minute 15, but a switch sent in time whose answer was lost may
    commit a little later and is read back, so minute 15 is a submission
    deadline, not a hard cutoff. An expiry for grants that started
    nothing, or a hard cutoff with a margin before minute 15, was not
    chosen.

<!-- markdownlint-disable-next-line MD029 -->
53. **Whether the hosting service refuses a new web app when the Lambda
    quota's places are all promised (tracker D110, F9).** Answered
    2026-12-04 (decided on the owner's behalf under his delegation of that
    date): the refusal, as built in
    [#268](https://github.com/yuric/leverage/pull/268), and the proposed
    requirement below is now in [HA-18](hosted-apps/PRD.md#requirements).
    HA-18 is the per-account limit: the live apps limit of one
    account, set on the admin page. It says nothing about the service's
    capacity across accounts. Refusing an account that is below its own
    limit, because other accounts hold the service's places, is new
    behaviour that no accepted requirement covered. The pull request that
    builds it (#268) was merged; it keeps the refusal because without it
    the service promises Lambda capacity it does not have, and the hosting
    service is not deployed. The proposed requirement, now accepted: "The
    hosting service counts a place for each web app from its first push grant until it is taken down,
    or until its first grant is found never to have completed, against the
    places the apps account's Lambda quota leaves, and refuses a push grant
    for a new web app with `web_app_places_full` when none is left." The
    alternative, not chosen: no service-wide refusal. A new web app past
    capacity is admitted, its deploy fails `function_failed` at its function step, as on
    `main`, and the operator relies on the places alarms
    (`leverage-hosting-app-places-near-cap` and
    `leverage-hosting-app-places-full`) to raise the quota in time. Built
    in that pull request: the refusal is `403`, like `app_limit_reached`, so
    the Mac helper stops without retrying and the Live app card says the
    hosting turned the upload down; the service stack's `ConcurrencyQuota`
    has no default, and a service without it makes no web app; admission
    stays closed until the count is initialized, which the service's
    provisioning does before it takes traffic ([infra
    README](../infra/hosted-apps/README.md#web-app-places)).

<!-- markdownlint-disable-next-line MD029 -->
55. **Build provenance for the Mac release.** Each beta release now
    carries its disk image's SBOM as an asset
    ([Deployment](DEPLOY.md#packaging-a-mac-release)), but no signed
    provenance. The app is built and Developer ID signed on the release Mac
    by `scripts/build_mac_release.sh --local-candidate`; the
    `stage-mac-installer.yml` job only notarizes and staples it. What the
    release calls attested today is CAIO's unsigned rehearsal receipt of
    the build ID, commit and digest, kept on the release Mac. `gh` can only
    download and verify GitHub artifact attestations, not create them, and
    each option below needs something AR-004 asks to declare:
    - **A GitHub attestation from the notarizing job** with
      `actions/attest-build-provenance`, `id-token: write` and
      `attestations: write`. It would attest the stapled disk image, but
      name the workflow as its builder, not the release Mac.
    - **A provenance statement signed on the release Mac** with a new key
      kept beside the signing identity, and its public key published. It
      would name the real builder, at the cost of one more key to guard.
    - **Leave it** while the Developer ID signature, notarization and the
      SBOM bound to the disk image's digest are what is published.

    Answered 2026-12-04 (decided on the owner's behalf under his delegation
    of that date): leave it, as built; nothing was added. The first two
    options were not chosen. Reusing the Sparkle update key was ruled out,
    as it would give that key a second purpose. *Recommendation, not taken
    up:* the first, as it needs no new key and the attestation is checked
    with `gh attestation verify`, stating in the release notes that it
    covers notarization and stapling, not the build.

<!-- markdownlint-disable-next-line MD029 -->
54. **Should a source build refuse a schema it does not know?** A public
    build runs `Leverage::Backup.prepare_public_upgrade!` before its API
    starts and refuses a database holding a migration it does not have
    ([When the new build opens](DEPLOY.md#when-the-new-build-opens)). A
    source build runs no such check, so an earlier source build starts
    its API on a database a later build migrated. The public-build
    refusal is required by
    [the first public release](first-public-release.md#updating-a-mac-that-already-has-leverage)
    ("Refuse an incompatible newer schema"); nothing requires it of a
    source build, and the app's only text for it says to install a
    compatible release from Finder, with the release help link, which
    does not fit a build made from source. The open decision is whether
    source builds get the same check, and with what text. Answered
    2026-12-04 (decided on the owner's behalf under his delegation of that
    date): leave source builds unchecked, as built. Each source build tags
    its API image anew
    ([Building the app](DEPLOY.md#building-the-app)), so no later build
    replaces the image an earlier one names, and a source build still
    checks no schema. Two options:
    - **Leave source builds unchecked** (chosen).
    - **Apply the public check to source builds too**, with a requirement
      and owner-facing text for a source build, such as "Build Leverage
      again from a newer checkout" (not chosen).

<!-- markdownlint-disable-next-line MD029 -->
56. **What the Mac does when the subscription service refuses the hosted
    session.** The PRD does not say. Before this change the Mac kept
    showing the saved plan, as for a network failure, and stayed signed
    in. Answered 2026-12-04 (decided on the owner's behalf under his
    delegation of that date): keep as built, so the
    subscription service's own 401 (`{"error":"Sign in to Leverage
    again."}`) is handled as the account service's own refusal of the
    session already is (`HostedAccountAccess.restore` and
    `deleteAccount`): the Keychain session is cleared, this Mac's offline
    access is revoked whatever time it had left, and Sign in shows "Sign in
    again to open this Mac's workspace." The device session is revoked
    from the lease in memory when its Keychain record cannot be read, and
    stays queued until the device API acknowledges it. The saved
    subscription is hidden, not deleted: `subscription-accounts.json`
    keeps each snapshot under the hosted account id it was read for, and
    the Mac shows one only to that signed-in account, so it is hidden while
    signed out, after any sign-out, and from every other account, and
    comes back with the owner's payment notes when the same account signs
    in. An earlier build's `subscription.json` holds no account id, so
    whose it was cannot be established: it is moved aside unchanged to
    `subscription-v1.json` and never deleted, nothing of it is shown to any
    account, and the subscription service supplies the state again; notes
    written in that build stay in the archived file and are not shown. A
    build rolled back to finds no `subscription.json` and reads the service
    again. A sign-out is also recorded outside the Keychain, as a marker in
    the support folder's `revoked-leases/` named by the SHA-256 of the
    local token, so a lease whose Keychain mark could not be written is
    still never reopened offline after a restart; a marker that cannot be
    looked for counts as one, and a sign-out neither could record is
    reported and keeps this process from reopening anything offline. A
    hosted session of another account than the lease's opens nothing and
    is signed out. Each billing action is
    bound to the session it starts in and sends nothing once that session
    ended, Add token's resends by the transport included; an answer that arrives after it ended is dropped; and a plan
    check that finds the session refused, or a session that ends before
    Start agents, Connect or Add token sends, stops the action. Any other
    401, as from a proxy, and a Keychain that cannot be read, are not
    sign-outs: like a network failure they keep the saved plan and the
    session. The
    alternative, not chosen: keep the saved plan and the session on a 401,
    as for a network failure, until the account service's own check refuses
    the session. No new copy. The proposed PRD sentence is now in
    [FR-023](PRD.md#the-subscription-service-functional-requirements): "A
    refusal of the hosted session by the subscription service ends the session on
    this Mac as a refusal by the account service does; the saved
    subscription is shown only to the hosted account it belongs to."

<!-- markdownlint-disable-next-line MD029 -->
57. **An edit that removes a deploy whose place may be reserved.** The
    hosting service takes the task's app place at the first push grant
    and binds it to that deploy's `action_id`. Return for rework keeps
    the deploy and its place. If Edit contract then drops the deploy, or
    changes it to another kind, its row is deleted
    (`task.contract_changed` names it removed). After that, no Waive,
    Cancel or Remove app can name the place, and a deploy added back is a
    new action that the hosting service refuses `binding_mismatch`.
    Editing a deploy's description or place keeps the action
    ([#286](https://github.com/yuric/leverage/pull/286)). Removing it did
    not. Answered 2026-12-04 (decided on the owner's behalf under his
    delegation of that date): refuse the edit, as built, and its proposed
    sentence is now in
    [FR-180](PRD.md#deploying-a-live-app-functional-requirements). Edit
    contract and Complete contract are refused `invalid_state`, with a `reason` that says to keep
    the deploy or cancel the task, when the new contract has no deploy
    while the task's deploy may hold a place or has a teardown still out.
    It needs no new event and no change to the PRD's command table, and
    Cancel still takes the place down. A waived deploy whose teardown is
    done may still be dropped; since the hosting service then refuses any
    other action of the task, an edit that adds a deploy after one whose
    teardown found an app on the hosting service (the helper's
    `app_found`) was dropped is refused too, with a `reason` that says
    to add a new task (third review round, fourth for the evidence). The
    other two options below were not chosen. The fix described here, not
    chosen, would keep the
    old row as revoked and queue the existing `remove_app` teardown, as
    Cancel does. It needs things the contract lacks:
    - `action.revoked` and the queued teardown among Edit contract's
      events in the PRD's command table.
    - A deploy row that is in no contract, while replay drops an action
      that `task.contract_changed` names removed.
    - A new place for a deploy added back. The hosting service never gives
      a removed app's name out again and refuses that task `409
      app_removed`.

    Three options:
    - **Leave it** (not chosen). The place stays reserved and counts
      against the account's live apps limit until an admin removes the app.
    - **Refuse the edit** `invalid_state` while the deploy may hold a
      place (chosen, as built). Proposed PRD sentence: "Edit contract cannot remove Deploy a
      live app once the helper has asked for its push grant; Waive or
      Cancel takes its app down."
    - **Tear the place down at the edit** (not chosen), as the fix above
      describes, with the PRD and contract changes listed. A deploy added
      back then cannot deploy, because the hosting service refuses it
      `app_removed`, unless the hosting service may also give a task a
      new place.

<!-- markdownlint-disable-next-line MD029 -->
58. **What plan features apply before the subscription service has
    answered.** FR-192 says what applies once the subscription is known,
    and that a public build that has not yet read the plans limits
    nothing; it does not say what applies while the plans are known but
    the subscription is not, as on the first launch after an upgrade with
    no subscription kept for the account, offline. Before this change that
    unknown subscription read as No subscription and locked Chat and
    Analytics for a paying owner. Answered 2026-12-04 (decided on the
    owner's behalf under his delegation of that date): keep as built, so a
    subscription this Mac has not
    heard of from the service is unknown, and an unknown subscription
    limits nothing, as a plan list never read does, until the service
    answers; a count check whose read fails already limits nothing
    (FR-193). The alternative, not chosen: apply No subscription until the
    service answers. No new copy; the account row still says "No
    subscription" until then. The proposed PRD sentence is now in
    [FR-192](PRD.md#plan-features-functional-requirements): "A public build
    that has not yet read the subscription limits nothing until it has."

<!-- markdownlint-disable-next-line MD029 -->
59. **Let it through once on a check that stopped Deploy a live app.**
    The PRD's Outward actions section says of a stopped action: "When a
    failed rule check stopped the action, the item also offers to
    override that check once, which is the owner approving the action."
    FR-176 says only the owner approves Deploy a live app, and that
    approving binds the image digest shown.
    [#298](https://github.com/yuric/leverage/pull/298) reads FR-176 as
    taking precedence for a deploy. Answered 2026-12-04 (decided on the
    owner's behalf under his delegation of that date): keep as built, so
    Let it through once clears only the gate. The deploy is requested again
    (`action.requested`, by `override_check`), the gates in force at that
    request run, and once they clear the task holds with
    `owner_approval`, so the owner still approves it with the digest
    shown. Restoring the one-step override, which would then need to show
    and bind the digest itself, was not chosen.

    The teardown timer gap noticed in that change is closed in the third
    review round: `hosted_request_timeout` now times out a `remove_app`
    request in every task state Remove app is accepted in.

<!-- markdownlint-disable-next-line MD029 -->
60. **What the card of a cancelled task's live app offers.** Cancel takes
    down only what a started deploy created, so an app a receipt recorded
    stays online, and a Share off or Remove app asked for before the
    Cancel can fail after it. FR-187 says the card offers a failed change
    again, but Set app share was accepted only in Finishing and Done and
    Remove app of a live app not in Cancelled, so the app could stay
    public with no control left. Chosen in
    [#302](https://github.com/yuric/leverage/pull/302), the smallest
    reversible option: on a cancelled task the card offers Share off, for
    a shared app, and Remove app, and Share on is refused, so a cancelled
    task's app is never made more public. FR-187 says so in one sentence.
    Not chosen: offering Share on there too, or having Cancel take the
    live app down. A Share on asked for before the Cancel that the helper
    still makes is recorded as before.

<!-- markdownlint-disable-next-line MD029 -->
61. **Make private on the owner's Live app card.** A Share on whose
    result is lost can leave an app public while the task page says
    private. Chosen in [#302](https://github.com/yuric/leverage/pull/302):
    while the last Share change has no confirmed result the card says so
    and offers Make private, which runs Set app share with Share off,
    also on a cancelled task. FR-187 says so. The label is the one the
    admin page uses for its own action (FR-093), which also keeps the
    owner from sharing; the owner's Make private does not. Not chosen:
    another label, or reading the hosting service from the API to settle
    the sharing.

<!-- markdownlint-disable-next-line MD029 -->
62. **Let a task wait for other tasks before it is offered (#59, item 7).**
    A task is offered as soon as it is Ready, and a Blocked tag that names
    a task is claimed as usual (FR-144), so a plan of several steps is
    released by hand. *Proposed in
    [#421](https://github.com/yuric/leverage/pull/421):* FR-222 to FR-224
    and [ADR 0047](adr/0047-waiting-for-other-tasks-as-a-tag-kind.md), a
    third tag kind, Wait, that keeps a task from being offered until the
    task it names is Done, with a Needs you item when that task is
    cancelled. It is behind an API switch that is off by default and that
    the app cannot set; turning it off releases no waiting task. Not
    chosen: making a Blocked tag stop the claim, which reverses the owner's
    decision of 2026-12-01, or a new Waiting state or hold. Open:
    1. A seat's Wait tag names only a task it added itself in the same
       project (FR-142's rule), the narrowest reading. Alternative: any
       task in the project.
    2. A Wait tag cannot be added to a task in Working, so a Wait tag and
       a holder never coexist. Alternative: allow it and end the lease.
    3. Whether time spent waiting counts as waiting in Analytics. Not
       decided.
    4. "A task that was taken back is still waiting" can stay open on a
       Ready task that then gets a Wait tag. Chosen: unchanged; it closes
       as today.
    5. Built behind `LEVERAGE_WAIT_TAGS_ENABLED`. Two schema choices
       beyond the PR: the choice list of a job's result, which a solution
       job returns, also gained `remove_wait` (the Needs you item it
       solves offers it), and the bundled MCP server's `create_task` tool
       never lists the Wait kind, because it cannot read the switch; an
       agent that calls the HTTP API directly may still name one while
       the switch is on.

<!-- markdownlint-disable-next-line MD029 -->
63. **Subagents on a task (FR-219 to FR-221, ADR 0046).** Tracker item N8
    of [#59](https://github.com/yuric/leverage/issues/59) asks whether a
    seat may run subagents on its task and how their cost and time are
    reported. Proposed in
    [#422](https://github.com/yuric/leverage/pull/422) by the orchestrator
    under the owner's delegation: a seat may run them in a build or review
    run, under its own lease and credential; their tokens and spend go
    through the run's existing `cost.reported` and their time through the
    holder's step. That permission sits behind the server-side switch
    `LEVERAGE_SUBAGENTS_ENABLED`, off by default and never set from the
    app, as the owner required on 2026-12-07. No child tasks. Not chosen:
    child tasks with a parent field, or letting the holder add a Blocked
    tag on its own task naming a task it added. Not built until the owner
    accepts it.

    **The question for the owner.** Subagents already run today without
    being counted: Claude Code builds, and opencode's `leverage-build`
    agent on a token's key, so a token run may already spend past its
    per-run ceiling (FR-077). FR-221 closes that gap whatever the switch
    says, and it takes something away. opencode is the only harness that
    runs API tokens, so once FR-221 is built:
    1. Token runs lose subagents. opencode's usage reading is not shown to
       include them, so every token run applies the `subagent` deny rule.
       A fact that is unknown, or was checked on another opencode version,
       still applies the named way and runs; a version mismatch alone
       refuses nothing.
    2. Token work could be refused. A token run is refused at start only
       when its harness names no way to turn subagents off and does not
       read their usage as it arrives. opencode names one, so no token run
       is refused today; a future harness that runs tokens with neither
       would be.

    opencode's deny rule is read from its documentation only: the spike
    did not check it in opencode's source, and no one has run it. FR-221 is
    not built for opencode until the maintainer's probe (below, under
    Waiting for the owner) shows the rule stops a subagent on opencode
    2.4.3, the version the descriptor's facts were read at; the runner
    today accepts any opencode of major version 2 or later
    (`OpenCodeTranslation.swift:167-177`). If the probe shows the rule does
    not stop subagents, opencode's `subagent_off` is recorded as none and
    token runs keep going as today. The spend meter counts subagents'
    usage only if it is read as it arrives; otherwise a reduced ceiling or
    a refusal waits for the owner to accept one. **No token run is refused
    before the owner accepts.** With the switch on, a login run on a
    harness with no way to turn subagents off goes ahead, its subagents
    possibly uncounted, and is not refused. *Recommended and chosen meanwhile:* the fix applies
    regardless of the switch, with the defaults above. Not chosen: putting
    the fix behind the switch too, which keeps token runs' subagents but
    leaves the ceiling open; or refusing a token run whenever a fact is
    unknown, which would refuse every token run until each fact is checked
    on the installed opencode version.

    **Built behind the switch** in [#457](https://github.com/yuric/leverage/pull/457), still a proposal: the
    API's `LEVERAGE_SUBAGENTS_ENABLED`, off unless exactly `true` and never
    set by the native runtime; the claim's and the review start's
    `subagents_enabled`, present only while it is on; the join
    instructions' and the runner's text, only while it is on; and the two
    facts in every harness descriptor. FR-221 is built but inert: the
    runner applies a way only once its `subagent_off` evidence is `probe`,
    and opencode's deny rule stays `documented`, so no run changes until
    the maintainer's probe passes. The refusal of a token run whose harness
    names no way is not built, as no token run may be refused before the
    owner accepts. No harness names any other way, so with the switch on a
    login run goes ahead as today and only its instructions change; a token
    run is not told it may start subagents, as its usage reading is not
    shown to include them. The runner reads the switch only from a claim or
    review start this runner made, and keeps it while the work stays held
    (a changed briefing, a pause and its resume). Any run without that
    result, including a rework after a failed review and any run after the
    runner restarts, runs as with the switch off.

<!-- markdownlint-disable-next-line MD029 -->
64. **What a build may run.** Item 5 of
    [#59](https://github.com/yuric/leverage/issues/59) (tracker item N7):
    app-run builders may be unable to run the project's checks or commit,
    and a Claude Code build ran no command in one run on 2026-12-05
    ([#376](https://github.com/yuric/leverage/issues/376)). *Proposed* in
    [#424](https://github.com/yuric/leverage/pull/424) by the
    orchestrator under the owner's delegation, 2026-12-07: FR-216 to
    FR-218 and [ADR 0045](adr/0045-what-a-build-may-run.md). The owner
    sets each project's build commands from an allow-list of characters,
    with shells, interpreters, program runners, network tools and git
    refused, and the runner passes them only to builds. The runner does
    not commit and runs no git program: after a build's run that ends
    with evidence it leaves the changes in the work folder and writes a
    ready to commit summary to the run record and the transcript, with
    the files changed (from two walks of the work folder it makes itself,
    with content hashes), the check results and a suggested commit
    message. All of it sits behind a server switch, off by default, that
    the app cannot set. A listed command can still push with the owner's
    credentials wherever the tool's sandbox does not stop the network, as
    on opencode, and on Claude Code until three checks of its untried
    Bash sandbox settings pass (no retry outside the sandbox, unlisted
    commands still refused, the refusal holds under the runner's
    permission mode). The summary's check results are the
    tool's report, with each exact command line, not a run by Leverage.
    Nothing is built until the owner accepts it. Not
    chosen: letting the build run `git commit`, a list from the task's
    criteria, a mode that skips permissions, and `can_run_commands:
    false` for Claude Code. *Open:* the "and commit" half of item 5. Five
    adversarial rounds of #424 reviewed a design in which the runner
    committed through git plumbing of its own, and each found a new way
    it diverged from the owner's git (filters and line endings, sparse
    checkout, lazy fetch, a dirty start, case-insensitive matching,
    `core.excludesFile`, nested repositories); its refusals already
    excluded ordinary repositories, and the remaining risk was exposure
    of data and secrets, so the orchestrator withdrew it on 2026-12-07.
    If commits come back, they go through the owner's own git, behind an
    explicit owner approval for each run, not through a raw-plumbing
    commit. Also open: whether a reviewer may run the same list, and
    whether a run that changed `.git` is reported or refused.

<!-- markdownlint-disable-next-line MD029 -->
65. **Let agents connect, land and remove other agents (#59, tracker item
    N3).** Proposed by the orchestrator under the owner's delegation on
    2026-12-07 in [#419](https://github.com/yuric/leverage/pull/419): FR-207 to FR-209 and
    [ADR 0042](adr/0042-agents-manage-agents-inside-the-owners-grant.md),
    accepted on the owner's behalf in the overnight ruling of 2026-12-07;
    the owner may reverse it. *Chosen as the narrowest safe reading:* all of it is behind the server setting
    `LEVERAGE_AGENT_MANAGEMENT_ENABLED`, off unless the operator sets it,
    as the owner's condition of 2026-12-07 requires, so nothing the owner
    sees changes until it is on; Manage agents is off for every seat until
    the owner turns it on with its limits, which name each role, Builder only
    (ADR 0042 item 2 says Builder or General; the overnight ruling
    narrowed it, and the ADR carries a dated amendment), and the providers an agent that connects on its own may
    name; an agent it adds never has Manage agents, a permission the seat
    lacks or a higher strength rank, and only builds: it never reviews,
    checks, answers, approves, suggests solutions or drafts a contract, so
    only seats the owner connected judge work; a seat acts only on agents it
    added; no seat reviews, checks, answers or approves work whose builder,
    past holders, task adder or contract drafter are in its lineage,
    checked at the claim and again at the result; an agent's Connect is
    refused until the app has sent the plan's agents count, which the
    server trusts as the owner's session wrote it. *Residual:* seats the
    owner connected can still collude with one another, as today.
    *Overnight ruling, by the orchestrator under the owner's delegation,
    2026-12-07:* agents add builders only and never a judging role; an
    orchestrator does not create another orchestrator, and that criterion
    of #59 item 1 is closed as not planned, because an orchestrator a seat
    added could not judge its adder's builders under the lineage rule, and
    the first orchestrated run needed a second orchestrator seat only
    because a job claim cost a seat Create tasks, which #157 fixed
    (`AgentTasks::CLAIMS` no longer counts `job.claimed`). A seat may grant
    only Work on tasks, Deliver tasks and Create tasks, and only those it
    has (FR-208). Removal does not cascade: removing a seat that added
    agents lists them and offers to remove them too, with none chosen by
    default, the narrowest reading consistent with removal that does not
    cascade. The most agents at
    once stays from 1 to 10, with no default. No new agent needs the
    owner's approval. Phase 2 may continue. Nothing sets
    `LEVERAGE_AGENT_MANAGEMENT_ENABLED`; turning it on stays the owner's.
    *Owner confirms:* item 10 hands an added agent's token to the seat
    that added it, which goes beyond ADR 0006 decision 6.
    *Built behind the switch* in
    [#476](https://github.com/yuric/leverage/pull/476), to that ruling.
    Decided under the delegation, from ADR 0042 item 4 (the owner keeps
    every power): a seat may not resume an agent it did not pause itself,
    or enable again an agent that is disabled; both are refused
    `forbidden`. Those are the only owner changes a seat cannot undo:
    within its limits it can still change an agent's Work on tasks or
    Deliver tasks, model or credential, or remove it and connect a
    replacement, so the owner's real lever is the seat's own grant (FR-208).
    Decided under the delegation, 2026-12-07: with the switch off, every
    agent management call answers as an unknown path, 404, before sign-in
    and after the release permit, rather than `forbidden`, so that a server
    with the switch off shows no trace of the calls; and the owner's
    `manage_agents` field, even as null, and the plan's agents count are
    refused `invalid` with the contract's message for an unknown field
    (FR-207). A consequence of ADR 0042 item 7 with the switch on: a
    General seat with Manage agents never reviews the work of the builders
    it added, so in a workspace whose only reviewing seat is that General
    seat, their tasks wait for another reviewer, as with no eligible
    reviewer.
    *Owner decision, 2026-12-08 (going live with v0.1.0-beta.13 in
    [#476](https://github.com/yuric/leverage/pull/476)):* Manage agents is
    **on by default**. `LEVERAGE_AGENT_MANAGEMENT_ENABLED` is a kill
    switch, on unless `"false"`. Every owner-connected seat (new and
    existing) gets Manage agents by default with default limits derived
    when read: Builder and General, the seat's own candidate credentials,
    any provider (`claude`, `codex`, `gemini` or `grok`), and at most 3
    agents at once. Turning Manage agents off stores `false`, which wins
    over the default. Orchestrators and Reviewers may add Builder and
    General too (ADR 0042 item 3 covers permissions and strength rank only).
    Added agents never get Manage agents by default, and a seat sees only
    its own agents (404). *Orchestrator ruling, 2026-12-08 (owner confirms):*
    ADR 0042 item 7 (lineage) is split so sole Orchestrator, Reviewer or
    General workspaces do not deadlock on tasks they created or drafted:
    builder/holder lineage excludes all judging (`review` and all judging
    jobs: `rule_check`, `question`, `approval`, `propose_solutions`), while
    creator/drafter lineage excludes `task.before_ready` `rule_check` jobs
    (widening `own_draft_check?` to lineage at both claim and
    `submit_job_result`), and `ReviewerEligibility` never blames
    `different_provider_review` when builder-lineage leaves no reviewer
    eligible. ADR 0042 is amended in place with these decisions, and item 10
    is confirmed with the switch-on.

<!-- markdownlint-disable-next-line MD029 -->
66. **Outward actions an agent adds (issue #59, item 2).** Proposed by the
    orchestrator under the owner's delegation, 2026-12-07, in
    [#423](https://github.com/yuric/leverage/pull/423): FR-210 to FR-212
    and [ADR 0043](adr/0043-outward-actions-an-agent-adds.md). All of it
    sits behind the API's `LEVERAGE_AGENT_ACTIONS_ENABLED` switch, off
    until the owner accepts and never set by the app. With it on, a seat
    the owner allows with a new permission, Add outward actions, off by
    default, may add a task that ends in Publish or Send actions, each
    with an optional, advisory condition such as "CI is green on the pull
    request", whose evidence the builder records at start. The review
    still passes first, and every such action waits for the owner's own
    approval, as Deploy a live app does. Open: whether an orchestrator may
    approve them instead, with the adder's lineage excluded; whether Pay
    and Delete may be added; whether a rule, not the builder, should check
    a condition. Nothing is built until the owner accepts.

    *Built behind the switch* on 2026-12-07 in
    [#470](https://github.com/yuric/leverage/pull/470), with ADR 0043 still
    Proposed and
    FR-210 to FR-212 still proposed; the switch stays off. Choices made
    there as the narrowest safe reading: the permission is the seat column
    `may_add_actions`, sent and read as `may_add_actions` beside
    `permissions` rather than in the registry's `seat_permissions` list,
    so that every seat read and request shape is unchanged while the switch
    is off; the builder's evidence of a condition is kept on the action
    (`start_evidence`), not in `action.started`, whose payload holds no
    free text and stays at version 1; actions are matched by identity only
    while the switch is on or the task has an agent's action or a
    condition, and by position, as before, otherwise; the contract form
    sends an action's id only when it has a condition or an agent's mark;
    the switch's state is read in the roster read
    (`agent_actions_enabled`); while the switch is off an agent's Add task
    that names actions is refused 422 `invalid`, as the request schema
    refused it before the field existed, so that the refusal agents
    already see does not change (FR-210 now says so); while it is
    off an action id or condition on a task that has neither is refused,
    `start_action` takes no body and needs no evidence, and the agents'
    MCP tools are generated and listed as they were before the switch,
    the bundled MCP server learning the switch from the join instructions
    the agent reads first; the generator leaves out of each tool's schema
    the parts `openapi.json` marks `x-leverage-switch`, which marks
    single fields with the switch they follow, beside question 67's
    `x-leverage-gated`, which marks a whole operation, and the bundled MCP
    server sends one notification when a join changes either; a seat
    without Create tasks that names actions is refused `invalid`, as
    before; a condition is stored trimmed; overriding the failed check of
    an agent's action requests it again and opens the owner's Approval item, as for
    Deploy a live app, and no recommendation names that override; an
    action sent with no id that matches no action by kind, description
    and condition takes an agent's action of the same kind and
    description, so the owner's changed condition keeps the mark also in a
    form filled in from a recommendation, which the Mac sends with the ids
    it finds; a recommended contract that would remove, re-create,
    re-describe or change the condition of an agent's action, or add a
    copy of its kind and description beside it, is refused,
    so only the owner's own form changes one; an action read without its
    mark column is refused rather than read as the owner's; the switch's state is read
    in the roster, rules and task page reads, so Add task and Edit
    contract make no read beyond those they made before, and Connect takes
    the flag from the roster read the Agents screen already holds; the
    contract form marks an action an agent added and says that changing its
    kind or description makes it the owner's, which the approval policy or
    an orchestrator may then approve; the bundled MCP
    server declares `tools.listChanged` in `initialize` whether the switch
    is on or off, since it answers before it can know; a database before
    this build's migration reads as the switch off. Export Workspace
    (format version 3) does not carry an action's mark, condition or
    evidence: its `ExportAction` takes no other field, and adding them
    needs a new format version, left for when the owner accepts. The
    Swift client can add actions to a task. In Finishing, the Mac builder
    inspects an approved action's condition before starting and sends its
    note with Start action when the server accepts evidence. If the check
    cannot confirm the condition it asks a blocking question. An answer
    prompts another check. Only a successful start permits the action.
    Claude Code uses restricted mode with file reads and searches.
    OpenCode uses its read-only agent. Neither checks live CI on a code
    host. Without current local evidence the builder must ask. Gemini
    cannot inspect in review mode and asks without invoking a tool.

<!-- markdownlint-disable-next-line MD029 -->
67. **A read-only board for a seat the owner allows (issue #59, item N6).**
    An orchestrating seat reads only the task its job names, so it cannot
    see the tasks it is asked to drive to Done. Proposed in
    [#420](https://github.com/yuric/leverage/pull/420), by the
    orchestrator under the owner's delegation of 2026-12-07, as
    [FR-213 to FR-215](PRD.md#reading-the-board-functional-requirements)
    and [ADR 0044](adr/0044-a-project-scoped-board-read-for-seats.md): a
    server setting, `LEVERAGE_BOARD_READ_ENABLED`, off by default and set
    only in the server's environment, under which a fourth permission, Read
    the board, can be set in Connect and Change with a list of named
    projects. It gates one read-only, paged and rate-limited call,
    `GET /v1/board`, that lists each task's state, holder and whether it is
    held, with one count per project of open Needs you items of three
    listed task kinds, and never why a task is held, a token, a
    credential, an account's state, a budget, the workspace's log
    position or another project's data. Nothing visible
    changes while the setting is off; no public build can turn it on.
    *Chosen meanwhile:* the narrowest reading; nothing is built until the
    owner accepts. Open: whether only Orchestrator and General seats may
    be given it, whether tasks without a project and the tasks' tags
    should be readable, and whether the seat should name the projects
    itself from those it already works in instead of the owner naming them,
    and whether Question passed on and Approval should be counted, which
    would show when an orchestrator missed a job twice. Open, too: a seat polling over time can see a held task lose its hold
    and holder together, which happens only when the lease of a limit,
    sign-out or seat-pause hold ends. It cannot tell which. Whether that
    is acceptable is the owner's call.

    *Built behind the switch* in
    [#472](https://github.com/yuric/leverage/pull/472), on
    2026-12-07: the read, the permission, Connect and Change, the join
    instructions and the tests the ADR plans, all behind
    `LEVERAGE_BOARD_READ_ENABLED`, which stays off. The ADR stays Proposed
    and the requirements proposed. Chosen as the narrowest reading where
    the ADR and the owner's condition of 2026-12-07 (nothing visible
    changes while the switch is off) disagree: `seat.connected` and
    `seat.changed` keep their empty version 1 payloads, so the log records
    that a seat changed but not its board permission or projects, since a
    version 2 would change every seat event and the owner's event reads
    while the switch is off; the roster omits `board_read_offered` and
    `board_read` while it is off instead of reporting false; a Connect or
    Change that names Read the board while it is off is refused
    `invalid_state`, also to turn it off; the operation is
    `get_project_board`, because `get_board` names the owner's board; the
    join instructions give the projects' ids, not their names; and task
    titles are filtered for token-shaped text as seat names are. The MCP
    server lists `get_project_board` for every role, as FR-215 says, only
    while `GET /v1/join` names it in `gated_operations`, which it does only
    while the switch is on, so the MCP tool catalog is unchanged while it
    is off. The MCP server reads `gated_operations` from the agent's own
    `get_join` result, makes no call of its own, and then sends
    `notifications/tools/list_changed`. It does not advertise
    `tools.listChanged` at `initialize`, which comes before the join
    instructions and so cannot depend on the switch: advertising it would
    change that answer in every build while the switch is off. The MCP join instructions tell an agent at the rate
    limit to wait 60 seconds, since the MCP tool result does not carry
    `Retry-After`. The count's rows are pruned by the seat's next read, at
    most 30 per seat, not by the sweep.

<!-- markdownlint-disable-next-line MD029 -->
68. **Writes beside the transition function (ADR 0048).** ADR 0011 and
    "Who writes" say that no controller or read writes, but two writes on
    a controller's path pass the static test that is meant to hold it: the
    wait between wrong earlier local passwords (`hosted_adoption_attempts`)
    and the hosted session's lease checkpoint in `sessions`. The
    architecture document already names three other such writes.
    [ADR 0048](adr/0048-named-writes-beside-the-transition-function.md)
    proposes naming every module allowed to write beside the transition
    function and holding the list with a runtime test. *Chosen meanwhile:*
    nothing changes in the code, and "Who writes" keeps its words. Open:
    the named list and a runtime test, or both writes moved into
    Transitions entries with events.

<!-- markdownlint-disable-next-line MD029 -->
69. **ADR 0006 against the PRD (ADR 0049).** ADR 0006 says an owner session
    has no expiry in version 1 and a seat's token is never in a file. FR-053
    and FR-054 make a hosted session expire, and the landing prompt and the
    join instructions tell a seat that connects on its own to keep its
    token in a file. The code follows the PRD.
    [ADR 0049](adr/0049-hosted-sessions-expire-and-a-seat-that-connects-on-its-own-keeps-its-token.md)
    proposes reading ADR 0006 with the PRD. *Chosen meanwhile:* nothing
    changes in the code or the PRD. Open: whether the PRD's reading holds,
    or ADR 0006's, which would change FR-053, FR-054 and the join
    instructions. Also open: the PRD's overview (PRD.md:11) says the
    server runs in Docker containers, and FR-053 counts a Docker VM
    reboot, while the public build runs natively.

<!-- markdownlint-disable-next-line MD029 -->
70. **The native workspace's first start and size.** Signed
    v0.1.0-beta.9 on the shared development Mac, 6 December 2026: a new
    workspace took 10.05 s against the beta's 9.67 s, and the app is
    637 MiB against the beta app's 208.6 MiB, with Docker Desktop's
    2.10 GiB gone
    ([runtime evaluation](beta-setup/runtime-evaluation.md#native-workspace-resources-against-the-beta-december-6-2026)).
    *Chosen meanwhile, by an overnight ruling of the orchestrator under
    the owner's delegation (2026-12-07):* accept both as shipped. Those
    figures are the budgets, and a release whose first start on that Mac
    (a new workspace to a healthy `GET /v1/health`) is over 12 seconds, or
    whose size is over 700 MiB, is flagged
    ([Native runtime budgets](DEPLOY.md#native-runtime-budgets)). No
    automated check is added. Option, not built: fetch the image builder
    on the first Deploy instead of bundling it, which would bring the app
    to about 247 MiB (an estimate from the ruling, not measured). Open:
    the owner confirms or reverses it.

<!-- markdownlint-disable-next-line MD029 -->
71. **Limiting sign-in guesses per account (ADR 0050).** The account
    service limits wrong passwords per client address only. A per-account
    limit was built and withdrawn in review, because it could keep an
    owner out of the account. Proposed by the orchestrator under the
    owner's delegation as
    [ADR 0050](adr/0050-limiting-sign-in-guesses-per-account.md): a
    per-account limit on wrong passwords, with a device token, issued at a
    successful sign-in or a completed password reset, that exempts the
    owner's devices from it. An emailed sign-in link and a rate limit at
    the network edge are its alternatives; the second can be added beside
    it. Answered 2026-12-08: the owner approved the ADR, and it is
    Accepted. The account service limits wrong passwords per account as
    well as per address, at sign-in and at account deletion, and exempts
    a client holding the account's device token; the Mac keeps the token
    in the Keychain and sends it (FR-051).

<!-- markdownlint-disable-next-line MD029 -->
72. **Tokens on standard input instead of the environment
    ([ADR 0051](adr/0051-tokens-reach-the-helper-and-runner-on-standard-input.md)).**
    Any process of the same user can read another process's startup
    environment, so a coding tool an app-run seat starts could read every
    running seat's token and the helper's token. *Chosen:* the app writes
    the helper's token as the first line of the helper's standard input,
    and the helper writes a seat's token as the first line of its runner's
    standard input, with a token run's API token on the second line;
    neither token is in a process environment. That amends item 3 of
    ADR 0004 and item 6 of ADR 0006, which stay Accepted, and the "one
    line" of ADR 0024 item 8. It was an overnight ruling by the
    orchestrator under the owner's delegation; the owner confirms. Once
    the owner accepts, the PRD's sentences that the seat token "reaches
    the run through the process environment" (Credentials, "Two kinds") and that
    the helper's token is passed "in the helper's process environment"
    (Open decisions, "How the helper signs in to the server") change to say
    standard input. Still open: an outside client's `LeverageMCP` takes
    its seat token from its environment, and a token run's provider key
    is in opencode's environment.

<!-- markdownlint-disable-next-line MD029 -->
73. **The hosting service's events carry a per-app token (ADR 0052).** A web
    app's events front cannot tell the hosting service's migrate and warm
    events from any other request on its port, so the handler has
    no check of its own. Proposed on 2026-12-07 in a delegated
    run as [ADR 0052](adr/0052-the-hosting-services-events-carry-a-per-app-token.md),
    and approved overnight by the orchestrator under the owner's
    delegation: each web app gets a random events token, kept on its
    record, which the deployer puts in the function's environment and in
    the migrate event's body, and the jobs function in the warm event's
    body. The generated front compares it in constant time and answers 400,
    forwarding nothing, when it is missing or wrong. It takes effect on each
    app's next deploy from an updated Mac build. *Chosen meanwhile:* a
    random stored token over one derived from a service key, since it
    needs no new secret and can be replaced per app. Open: whether to move
    the events path under `/.leverage/` as well, and when the deployer
    should start refusing images whose front lacks the check. Nothing is
    built until the owner confirms.

<!-- markdownlint-disable-next-line MD029 -->
74. **A new app's catalog short name and HA-28's prefix rule.** HA-28
    holds the prefix a person types to rename an app to a rule: no two
    hyphens together and no blocked word, read as a person reads it. A
    new app's name starts with its catalog entry's short name, which
    comes from Leverage's own catalog. Is that short name held to the
    same rule? *Chosen meanwhile, by an overnight ruling of the
    orchestrator under the owner's delegation (2026-12-07):* it is, so
    the blocked words, approved on 2026-12-05 for renames only, now apply
    to new apps too. The hosting service refuses a push grant for a new app whose short name
    fails the rule, an app that exists keeps deploying, the four drawn
    characters of a new app's name never complete a blocked word, and the
    server names the short name `app` when a catalog entry's id would fail
    the rule. Every entry of the launch catalog passes. The same ruling
    has HA-28 read more lookalike letters and digits, for a rename and a
    new app alike. Open: the owner confirms or reverses both
    ([HA-28](hosted-apps/PRD.md#requirements)).

<!-- markdownlint-disable-next-line MD029 -->
75. **The restore's swap (ADR 0038).** Proposed; overnight ruling by the
    orchestrator under the owner's delegation; owner confirms. The ruling
    accepts [ADR 0038](adr/0038-swap-the-restored-database-in-by-rename.md)
    with changes. When the reply to the swap's COMMIT was lost,
    `bin/restore` said the database was kept as it was, although the swap
    may have committed, and the next run then dropped the set-aside
    original. It now looks for the set-aside copy before it reports: if
    the copy is there, the swap committed and the restore finishes; if the
    server cannot be reached, it reports the outcome as unknown. A
    set-aside copy is marked once its swap is confirmed, and a later run
    drops only marked copies. The ADR now says that the compared copy's
    other tables are an older snapshot, not derived from events; that
    `--stage-runtime` skips the clean-up and the public app's start of its
    workspace runs only its earlier-copy part; that the Mac app never runs the full
    clean-up; and that rejecting it needs more than reverting #391,
    because of [#415](https://github.com/yuric/leverage/pull/415). Open:
    whether the owner confirms the ruling.
<!-- markdownlint-disable-next-line MD029 -->
77. **How each app's image store is bounded
    ([HA-29](hosted-apps/PRD.md#requirements)).** Neither the hosted-apps
    PRD nor the cost model stated a cap on an app's images. *Chosen
    meanwhile, proposed by the orchestrator under the owner's delegation
    (2026-12-07):* every hour the hosting service deletes any image
    nothing may still bring live, a failed deploy's among them, at most
    500 for an app each hour, always keeping the live image, every image
    a Waive or a pending repair could put back and the newest grant's
    while it may still go live. A deploy refuses an image over 1 GiB
    compressed. An operator alarm fires when the live and
    reserved apps' repositories hold over 300 GB for two hours. No ECR
    lifecycle policy is used, because a count rule could expire the live
    image. The push grant's registry token lasts 12 hours, and ADR 0030
    carries a dated correction. Open: the owner confirms the 1 GiB cap
    and the 300 GB threshold, or sets others.

<!-- markdownlint-disable-next-line MD029 -->
78. **Bounds on how a new hosted app's name is chosen (HA-30).** How
    far should the hosting service bound the names it gives new apps?
    *Chosen meanwhile, by an overnight ruling of the orchestrator under
    the owner's delegation (2026-12-07):* a new app's name starts with a
    short name from the hosting service's list of catalog short names,
    or `app`; each account makes at most 50 new app names a UTC day,
    refused over that with `403 name_limit_reached`; and a drawn name
    found taken is drawn again with one more character, up to 8 draws,
    so the suffix is 4 to 11 characters. Renames are outside both the
    daily limit and the longer suffix by design, while renaming stays
    off (`RENAMES_ENABLED`): a rename keeps four characters and is
    capped at 20 per app (HA-28). The owner confirms that before turning
    renames on. Open: the owner confirms or changes the limit of 50
    ([HA-30](hosted-apps/PRD.md#requirements)).

<!-- markdownlint-disable-next-line MD029 -->
79. **HA-28's name check by whole part (tracker item D51b).** The check
    refused a name holding a blocked word anywhere, read with its hyphens
    dropped, so `blog-index` (b-login-dex), `bankside-cafe` and
    `secured-notes` were refused. *Chosen meanwhile, by an overnight
    ruling of the orchestrator under the owner's delegation
    (2026-12-07):* Leverage's own names stay refused anywhere; a sign-in
    word is refused only as a whole part between hyphens; a brand is
    refused at the start of a part, and an admin's rename may allow one
    (AD-19, `allow_brand`). No override existed, so the smallest one was
    added: a box on the admin's Rename confirmation. The readings of
    question 74 are kept, applied to the whole name and to each part. The
    API, the hosting service and the Mac app share the word lists and
    test cases in `api/contract/app_names.json`. A word split by a hyphen,
    such as `sign-in` or `pay-pal`, now passes, as the whole-part rule
    intends. A part's leading digits are read as question 80 says, so a
    brand at the start of a part is found behind them. Renaming stays
    off. Open: the owner confirms or reverses it
    ([HA-28](hosted-apps/PRD.md#requirements)).

<!-- markdownlint-disable-next-line MD029 -->
80. **Which digits the name check reads as dropped
    ([HA-28](hosted-apps/PRD.md#requirements)).** Question 74 chose how
    the check reads each digit. *Chosen
    meanwhile, proposed by the orchestrator under the owner's delegation
    (2026-12-07):* each digit in a name is read as the letter it
    resembles (`0`, `1`, `3`, `4`, `5`, `7` and `8` as `o`, `l`, `e`,
    `a`, `s`, `t` and `b`) or dropped, each one either way whatever the
    others are read as, and a name refused under any such reading is
    refused; the other digits are dropped. `2`, `6` and `9` are only
    dropped, so the letters they are commonly read as are not read. The
    API, the hosting service and the Mac app read names the same way.
    Open: the owner confirms the rule or narrows it, and confirms that
    `2`, `6` and `9` are only dropped or asks to add their letter
    readings.

<!-- markdownlint-disable-next-line MD029 -->
76. **The two halves of ADR 0041.**
    [ADR 0041](adr/0041-one-hosted-account-per-workspace-and-kept-invoice-identity.md)
    designs the eight findings the first review of #312 left, in two halves
    that can be accepted separately. *Ruled overnight on 2026-12-07 by the
    orchestrator under the owner's delegation:* the hosted-access half
    (findings 1 to 3 and 8) is accepted on the owner's behalf, and the
    owner may reverse it. Its guard had shipped with the proposal; a deletion
    confirmed after the workspace locked now only sets a notice on Sign in,
    keeping the mode, the fields and a sign-in in progress. The
    invoice-identity half (findings 4 to 7) is not accepted: no code
    changes for it, and the ADR records each finding as a residual with its
    preconditions. Open: whether the owner confirms both parts of the
    ruling, and whether any of findings 4 to 7 should be closed after all.

<!-- markdownlint-disable-next-line MD029 -->
81. **Unlimited accounts per provider in Add credential
    ([Credentials](PRD.md#credentials)).** *Decided by the owner (2026-12-10):*
    remove the one-login-per-Mac restriction on Grok and Gemini so teams can add
    as many accounts of any provider as needed without graying out providers in
    Add credential. Grok isolates each account via `GROK_HOME` (`documented`,
    offline signed-out probes on `grok 1.0.106` confirmed `use_leader=false` on
    `grok -p` and `grok agent stdio`) plus a short per-account
    `GROK_LEADER_SOCKET` under `TMPDIR` (`probe`, avoiding macOS's 104-byte
    Unix socket `sun_path` limit). Gemini (`agy`) isolates each account via
    `HOME` plus account-scoped `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` (offline
    path-resolution probes on `agy 1.5.28`; omitted when no account folder is
    set so dev-login runs keep using macOS Keychain) and passes host-HOME-relative
    config/cache paths (`account_home_passthrough`) so child build commands keep
    the owner's `git`/`docker`/`gh`/`npm`/`cargo`/`rustup`/`go` settings and
    XDG caches. Signed-in round-trips (`grok login --oauth` -> `grok -p` ->
    `grok agent stdio`; `agy acp` -> `agy -p` -> `agy usage --json` and fresh-`HOME`
    `--mode accept-edits` folder trust) remain to be smoke-checked with real
    credentials on the owner's Mac. Existing Gemini and Grok logins must use
    **Sign in again** once after upgrading. Setup Assistant Screen 2 (OB-13)
    stays unchanged, while Add credential and Sign in again show browser
    account-switch reminders, Credentials warns on duplicate emails within a
    provider, and `LeverageHelper` serializes interactive sign-ins per provider
    within one shared timeout budget and adaptively throttles concurrent usage
    reads and verifications. A migration syncs existing
    `credentials.single_login` rows from the descriptors while keeping the
    FR-064 column and partial unique index intact.

## Waiting for the owner

The maintainer’s AI-assistance attestations remain open for the merged
[native signup](https://github.com/yuric/leverage/pull/167),
[unfinished login recovery](https://github.com/yuric/leverage/pull/169) and
[beta setup requirements](https://github.com/yuric/leverage/pull/172).

Merged pull requests keep both AI-assistance boxes unticked until the owner
reads each one and ticks the second box. Every ADR added in the delegated
run is also listed here until the owner has read it.

| Item | What is waiting |
| --- | --- |
| AI-assistance boxes on merged pull requests | Both boxes are unticked on every merged pull request until the owner reads it and ticks the second. Pull requests 3 to 7 were merged on the owner's instruction before the run started; 8 to 10 and 12 to 16 (the PRD gate, the skeleton and milestones 1 to 5) in the delegated run after an adversarial review, and pull request 9 lists the choices made for the owner in the PRD; 17 to 33 before Claude Code handed the run to Codex; 34 to 36 and 38 to 44 while Codex managed the run, whose descriptions record their review only in Codex's own words until the first independent review in [#45](https://github.com/yuric/leverage/pull/45). Pull request 37 is Dependabot's and has no AI-assistance section. |
| ADRs added in the delegated run | The owner has not read [ADR 0002](adr/0002-pinned-versions-test-tools-and-code-units.md) (pinned versions, test tools, code units), [ADR 0003](adr/0003-contract-format.md) (contract format, `structure.sql`, the two database roles, `json_schemer`), [ADR 0004](adr/0004-one-app-bundle-for-the-first-run.md) (one app bundle), [ADR 0005](adr/0005-code-units-of-the-core-loop.md) (the Core loop's code units and build lanes), [ADR 0006](adr/0006-owner-sign-in-and-tokens.md) (owner sign-in and tokens), [ADR 0007](adr/0007-sweep-service-and-database-login-role.md) (the sweep and the `leverage_api` role), [ADR 0008](adr/0008-how-a-run-moves-to-another-account.md) (how a run moves to another account), [ADR 0009](adr/0009-detectors-from-recorded-and-made-replies.md) (detectors and replies), [ADR 0010](adr/0010-daily-backup-and-restore.md) (backup and restore), [ADR 0011](adr/0011-gating-reads-and-the-transition-function-writes.md) (the gate and the writers), [ADR 0012](adr/0012-how-task-text-reaches-a-checker.md) (how task text reaches a checker) or [ADR 0013](adr/0013-eval-suites-for-rules-a-model-judges.md) (eval suites). Later ADRs have rows of their own below. [ADR 0024](adr/0024-tokens-through-opencode.md) was accepted by the owner himself on 2026-12-01; [ADR 0030](adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md) and [ADR 0031](adr/0031-the-account-service-roles-call-the-hosting-admin-api.md): overnight ruling; owner confirms. |
| Signed Mac update rehearsal | On a separate Mac, install a Developer ID release into Applications and update to a newer approved build of the same marketing version. Verify normal quit during download, extraction and the ready dialog. Check that Sparkle finishes cancellation before exit. Verify confirmed replacement and relaunch, helper shutdown and workspace migration. The disposable signing test verifies the two signatures and rejects altered bytes. |
| [ADR 0027](adr/0027-owner-initiated-mac-updates.md) | Read the implementation of the owner-selected Mac update strategy, including release signing and source ordering. |
| Hosted apps (milestone 9) | Everything of Hosted apps that waits for the owner is in the one list, [Hosted apps: what waits for the owner](#hosted-apps-what-waits-for-the-owner), below this table. |
| [Admin page v1 (#105)](https://github.com/yuric/leverage/pull/105), merged, and [ADR 0026](adr/0026-store-profile-images-on-s3-with-active-storage.md) | The owner reads the profile storage decision; question 30 was answered on 2026-12-02. |
| Beta go-live ([#126](https://github.com/yuric/leverage/issues/126)) | Turn on Stripe live mode (the [billing runbook](../infra/accounts/README.md#billing)). The Terms and Privacy pages name CRMountains LLC and `info@ageoflever.com`; the owner approved the [Terms](../marketing-page/terms.html) and [Privacy](../marketing-page/privacy.html) text on 2026-12-03 (UTC), effective 2 December 2026. Confirm the address is monitored. Confirm or roll back the sixteen decisions Claude made while the owner was away, and Claude's change to the payment rehearsal ([Go-live decisions](#go-live-decisions-awaiting-the-owner)). |
| [Marketing beta owner alerts (#102)](https://github.com/yuric/leverage/pull/102), merged, and [ADR 0025](adr/0025-route-marketing-beta-requests-to-owner-intake.md) | Read the beta intake change and the ADR. |
| [ADR 0029](adr/0029-bind-a-mention-reply-to-one-attempt.md) | Read the milestone 8 attempt protocol and the sourced harness isolation field. |
| [A failed mention reply ends at once (#203)](https://github.com/yuric/leverage/pull/203) | Merged; [question 45](#questions-for-the-owner) was answered yes on 2026-12-04. Merging it is one-way for any database that then writes a `failed` ending. |
| [ADR 0035](adr/0035-one-fenced-lease-per-app-database.md), Accepted | Claude proposed one fenced lease per app database for Hosted apps, after four rounds of ownership fixes (#269, #285, #291, #295), and revised it after three reviews of #299: each finding is closed by one of its numbered invariants, and the service's first deployment is this release or later, never rolled back below it (infra/hosted-apps/README.md). The owner delegated accepting it on 2026-12-04, and it was accepted on the owner's behalf that day; the owner may reverse it. After the fifth review of #299, the same day, its item 5 was rewritten in place and its item 9 extended, by the managing agent's decision under that delegation: once an app has been live a Waive never drops its database or login, and once two deploys have been live on it no removal of one takes the whole app, so what a failed deploy made on such an app stays until the app is removed (the removal of the only deploy an app was live through still takes the app, after the sixth review), and a rollback across a later change of the record format is an operator procedure. Both were confirmed with the other decisions of 2026-12-04 by an overnight ruling of the orchestrator under the owner's delegation on 2026-12-07, which the owner confirms; HA-11 now says what a Waive leaves on an app that has been live. Spike item 4 was accepted on the verification deployment's deploys, with its own checks not recorded ([results](../infra/hosted-apps/README.md#results-of-5-december-2026)), so the fence, the sealed databases and the change of owner stay unproven on Aurora until item 4's own checks run. |
| Questions 53 to 59, decided on the owner's behalf | On 2026-12-04 the owner delegated [questions 53 to 59](#questions-for-the-owner) and asked for them to be decided on the built or recommended option. Each was decided as built; the owner confirms or reverses each one. The sentences proposed in questions 53, 56, 57 and 58 are now in HA-18, FR-023, FR-180 and FR-192. |
| [ADR 0037](adr/0037-subscription-plans-in-an-admin-edited-table.md), Accepted | Claude, as the Master Orchestration Thread, recorded on 2026-12-05 under the owner's delegation the already built decision of #142 (the owner's decision of 2026-12-02): subscription plans live in an admin-edited `plans` table of the account service and the Mac reads `GET /subscription/plans`, not a shared fact file or Stripe as the source. The owner may reverse it and reads it. |
| [ADR 0038](adr/0038-swap-the-restored-database-in-by-rename.md), Proposed; overnight ruling by the orchestrator under the owner's delegation; owner confirms | Claude proposed it in [#391](https://github.com/yuric/leverage/pull/391), in a delegated run. `bin/restore --replace` now sets the database aside and gives the restored copy its name in one transaction, where decision 6 of [ADR 0010](adr/0010-daily-backup-and-restore.md) dropped it first. The Master Orchestration Thread let the code merge while the ADR waits. Decision 3 was amended with the fix for v0.1.0-beta.9's missing `dropdb`: an earlier build's `_restoring_` copy is now dropped once the live database is shown to hold every event it holds. The overnight ruling of 2026-12-07 accepts it with changes ([question 75](#questions-for-the-owner)): a swap whose COMMIT reply is lost is checked before it is reported, and the ADR's account of the clean-up and its limits is corrected. Accept it, and ADR 0010 is marked as superseded in that step; reject it, and reverting #391 alone is not enough, as [#415](https://github.com/yuric/leverage/pull/415) built on it. |
| Beta setup item 1: the native workspace's overruns; overnight ruling by the orchestrator under the owner's delegation; owner confirms | Ruled on 2026-12-07 ([question 70](#questions-for-the-owner)): both accepted as shipped, and the 6 December native figures are the [budgets](DEPLOY.md#native-runtime-budgets), flagged over 12 seconds or 700 MiB. Subtask 1.1 of the [beta setup brief](beta-setup/PRD.md) makes the beta's figures from the same Mac the budgets and has overruns recorded for the owner. The question was: accept the native workspace's 0.4 s longer first start (10.05 s against 9.67 s) and 428 MiB larger app (637 MiB against 208.6 MiB), against no Docker Desktop (2.10 GiB), or reject them. Measured on signed v0.1.0-beta.9 on a shared Mac on 2026-12-06 ([runtime evaluation](beta-setup/runtime-evaluation.md#native-workspace-resources-against-the-beta-december-6-2026)). Confirm it, and the budgets stand; reverse it, and the native runtime's size or first start is reworked before the next beta. |
| [ADR 0039](adr/0039-seed-the-plans-of-an-empty-accounts-database.md), Proposed; overnight ruling by the orchestrator under the owner's delegation: accept as written; owner confirms | Claude proposed it in [#400](https://github.com/yuric/leverage/pull/400), in a delegated run. A new account service database now gets the three default plans from `STRIPE_PRICE_*` through `db/seeds.rb` and the release job's `accounts:seed_plans`. Accept it, and ADR 0037's "The seed" bullet is marked as superseded in that step; reject it, and reverting #400 brings back a database with no plans until an admin creates them. |
| [ADR 0040](adr/0040-deletion-reads-every-subscription-from-stripe.md), Proposed; overnight ruling by the orchestrator under the owner's delegation: accept with changes; owner confirms | Claude proposed it in [#405](https://github.com/yuric/leverage/pull/405), in a delegated run, at the Master Orchestration Thread's request. The overnight ruling of 2026-12-07 accepted it with changes: an open Checkout whose session Stripe twice answers as missing is set aside and reads as expired, the Mac shows the service's running-subscription refusal with its billing portal route, the runbook's restricted key gets Accounts Read, and the ADR records two known limits (nothing reads Stripe again between the list and the delete; an unknown subscription status counts as not billed). The rule stays: refuse while billed, never cancel. Account deletion now lists the Customer's subscriptions in Stripe and refuses while any would still bill, settles each completed Checkout attempt on its own, and has a bounded way out for a session or Customer Stripe no longer finds. Accept it, and ADR 0023's sentence "That is the only Stripe call deletion makes" is marked as superseded in that step; reject it, and the deletion check goes back to the one subscription row, which can miss a second subscription that bills. |
| [ADR 0041](adr/0041-one-hosted-account-per-workspace-and-kept-invoice-identity.md), Accepted on the owner's behalf, the hosted-access half only; overnight ruling by the orchestrator under the owner's delegation; the owner may reverse it | Claude proposed it in [#411](https://github.com/yuric/leverage/pull/411), in a delegated run, at the Master Orchestration Thread's request (tracker item P65). A design for the eight findings the first review of #312 left. On 2026-12-07 the hosted-access half was accepted on the owner's behalf and the invoice-identity half was not ([question 76](#questions-for-the-owner)). Findings 1 to 3 are recorded as practically unreachable while there is one hosted account per workspace and per running process, an invariant guarded where a granted lease is saved by a check that shipped with the proposal and logs a mismatch, stopping only debug builds. Its known exception, a declined beta import, leaves a residual of finding 3, which is stated. A late deletion confirmation no longer resets the Sign in form (finding 8). Findings 4 to 7 change no code and are recorded as residuals, each with its preconditions. The owner confirms or reverses the ruling. |
| [ADR 0042](adr/0042-agents-manage-agents-inside-the-owners-grant.md), Accepted (owner decision, 2026-12-08; item 7 split ruled by orchestrator, owner confirms) | Proposed on 2026-12-07 in [#419](https://github.com/yuric/leverage/pull/419) with FR-207 to FR-209 (#59, tracker item N3) and built in [#476](https://github.com/yuric/leverage/pull/476). On 2026-12-08 the owner decided to turn Manage agents **on by default** for v0.1.0-beta.13: `LEVERAGE_AGENT_MANAGEMENT_ENABLED` is a kill switch (on unless `"false"`); every owner-connected seat gets default limits (Builder and General, its own candidate credentials, any provider, at most 3 agents at once); Orchestrators and Reviewers may add Builder and General too (item 3 covers permissions and strength rank only); added agents never get Manage agents by default and only build; a seat sees only its own agents (404); item 7 (lineage) is split between builder/holder lineage (all judging) and creator/drafter lineage (`task.before_ready` checks at claim and submit, orchestrator ruling, owner confirms); item 10 is confirmed with the switch-on ([question 65](#questions-for-the-owner)). |
| [ADR 0043](adr/0043-outward-actions-an-agent-adds.md), Proposed | Claude proposed it in [#423](https://github.com/yuric/leverage/pull/423), under the owner's delegation, for item 2 of issue #59, with FR-210 to FR-212 ([question 66](#questions-for-the-owner)). Accept it, and phase 2 builds the Add outward actions permission, advisory conditions the builder reports on and owner-only approval of every action an agent adds, all behind a server switch that stays off until the owner turns it on; reject it, and an agent's Add task keeps taking no outward actions. |
| [ADR 0044](adr/0044-a-project-scoped-board-read-for-seats.md), Proposed | Claude proposed it in [#420](https://github.com/yuric/leverage/pull/420), as the orchestrator under the owner's delegation of 2026-12-07, for issue #59 item N6, with FR-213 to FR-215 ([question 67](#questions-for-the-owner)). Behind the server setting `LEVERAGE_BOARD_READ_ENABLED`, off by default and with no app control, Read the board is a seat permission scoped to the projects the owner names, answered by a paged, rate-limited allowlist read. Accept it and phase 2 builds it; reject it and no seat reads the board. |
| [ADR 0045](adr/0045-what-a-build-may-run.md), Proposed | Claude proposed it in [#424](https://github.com/yuric/leverage/pull/424), as the orchestrator under the owner's delegation, for item 5 of [#59](https://github.com/yuric/leverage/issues/59), with FR-216 to FR-218 ([question 64](#questions-for-the-owner)). It lets the owner name each project's build commands, which the runner passes only to builds. The runner does not commit and runs no git program: it writes a ready to commit summary of the files changed, the check results and a suggested commit message, and the owner commits with the owner's own git; whether Leverage should commit stays open. It ships behind a server switch, off by default, that the app cannot set. A listed command runs code the project defines, so it is not a sandbox, and it can push with the owner's credentials wherever the tool's sandbox does not stop the network. Accept it, and FR-216 to FR-218 are built in their own pull requests; reject it, and builds keep today's flags ([#376](https://github.com/yuric/leverage/issues/376) stays open). |
| [ADR 0046](adr/0046-subagents-run-inside-the-seats-run.md), Proposed | Proposed in [#422](https://github.com/yuric/leverage/pull/422) by the orchestrator under the owner's delegation, with FR-219 to FR-221 ([question 63](#questions-for-the-owner)). Read the ADR and accept, change or decline the requirements. |
| [ADR 0047](adr/0047-waiting-for-other-tasks-as-a-tag-kind.md), Proposed | Claude proposed it in [#421](https://github.com/yuric/leverage/pull/421), in a delegated run, under the owner's delegation, for item 7 of [#59](https://github.com/yuric/leverage/issues/59), with FR-222 to FR-224. A Wait tag keeps a task from being offered until the task it names is Done, and a cancelled named task opens a Needs you item. It is built behind `LEVERAGE_WAIT_TAGS_ENABLED`; nothing sets it, and turning it on stays the owner's. The build adds `remove_wait` to a solution job's choices and keeps `wait` out of the MCP `create_task` tool ([question 62](#questions-for-the-owner)). Accept the ADR, and the switch may be turned on; reject it, and tasks are released by hand as today. |
| [ADR 0048](adr/0048-named-writes-beside-the-transition-function.md), Proposed; overnight ruling by the orchestrator under the owner's delegation; owner confirms | Claude proposed it on 2026-12-07, in a delegated run, from an architecture audit ([question 68](#questions-for-the-owner)). Two writes on a controller's path, the earlier local password wait and the hosted session's lease checkpoint, pass the static "no controller or read writes" test of [ADR 0011](adr/0011-gating-reads-and-the-transition-function-writes.md). Accept it, and the rule names the modules allowed to write beside the transition function and a runtime test holds it; reject it, and the two writes either move into Transitions entries with events or stay as they are, untested. |
| [ADR 0049](adr/0049-hosted-sessions-expire-and-a-seat-that-connects-on-its-own-keeps-its-token.md), Proposed; overnight ruling by the orchestrator under the owner's delegation; owner confirms | Claude proposed it on 2026-12-07, in a delegated run, from the same audit ([question 69](#questions-for-the-owner)). It brings two sentences of [ADR 0006](adr/0006-owner-sign-in-and-tokens.md) in line with FR-053 and the landing prompt: a hosted session expires, and a seat that connects on its own keeps its token in a file or its MCP settings. Accept it, and ADR 0006 is read with it; reject it, and ADR 0006 stays as written while the code differs from it. No code changes either way. |
| [ADR 0051](adr/0051-tokens-reach-the-helper-and-runner-on-standard-input.md), Proposed | Proposed; overnight ruling by the orchestrator under the owner's delegation; owner confirms ([question 72](#questions-for-the-owner)). Claude proposed it in a delegated run. The helper's token and a seat's token reach the helper and the runner as the first line of standard input, never in a process environment, amending item 3 of ADR 0004 and item 6 of ADR 0006. Accept it, and ADR 0004 and ADR 0006 note the amendment and the PRD's two sentences change; reject it, and reverting the change brings back the environment. |
| Owner items ruled overnight on 2026-12-07; overnight ruling by the orchestrator under the owner's delegation; owner confirms | Each was ruled under the owner's delegation and is recorded where it applies. U30: the account service's alert box in [the first public release](first-public-release.md#todo-before-inviting-a-first-public-user) is ticked (11 alarms OK, alert email confirmed, no test alert sent); the [first public release checklist](first-public-release.md#todo-before-inviting-a-first-public-user) records the subsequent Hosted apps email confirmation. P53: FR-010 says Cancel ends only the checkout its sheet opened, as [#195](https://github.com/yuric/leverage/pull/195) built it. D136: the Hosted apps decisions of 2026-12-04 recorded in the ADR 0035 row above are confirmed, and HA-11 says what a Waive leaves on an app that has been live, or that two deploys have been live on. D140: [spike](../infra/hosted-apps/README.md#the-spike-as-an-operator-checklist) items 5 to 7 are ticked with their results, item 4 is accepted on the verification deploys with its own checks not recorded, item 2 is accepted unpassed, and item 3 is accepted at about 13 minutes against a bound of 15 ([question 41](#questions-for-the-owner)). D109: see the Hosted apps list below. P59: the acceptance on 2026-12-04, which is not recorded in the repository, of the rewrites of FR-014, FR-015, FR-097 and FR-190 that [#206](https://github.com/yuric/leverage/pull/206) carried is confirmed; #206 also carried the redesigned plan cards of the admin Settings page. V43: the Stripe sandbox evidence of P18 and P29 is accepted and cited in item 4 of the [admin page's Done when](admin/PRD.md#done-when). Q13: questions 25 to 27 are answered ([questions](#questions-for-the-owner)); ADR 0008 stays as written, and question 25 records its pointer to FR-048. Confirm them, and they stand; reverse one, and its entry is reverted. |
| [ADR 0024](adr/0024-tokens-through-opencode.md) item 17, an amendment; overnight ruling by the orchestrator under the owner's delegation; owner confirms | The overnight ruling of 2026-12-07 (tracker item R6) confirms ADR 0024 and calls for an amendment of its item 17. ADR 0024 is Accepted, so its text is not edited here. Item 17 says the per-run ceiling is "required for a token and set at Add credential"; the contract and the server also accept a token with no ceiling, which is no candidate until the owner sets one, and a Set spend ceiling that does not change it writes no event (`openapi.json`, `AddCredential`, `SetSpendCeiling`). Whether that difference is the amendment the ruling meant is not stated in the ruling. The owner confirms the amendment's text, and ADR 0024 then gains it in its own step. |
| [ADR 0052](adr/0052-the-hosting-services-events-carry-a-per-app-token.md), Proposed; overnight ruling by the orchestrator under the owner's delegation; owner confirms | Proposed on 2026-12-07 in a delegated run ([question 73](#questions-for-the-owner)). Each web app gets its own random events token, kept on its record; the deployer puts it in the app function's environment and in the migrate event, the weekly warm job in the warm event, and the generated events front refuses an event without the right token with 400 and forwards nothing, a second layer beside the router's path rules. Hosting ships first and old fronts ignore the field; each app is protected from its next deploy from an updated Mac build. Confirm it, and the hosting and Mac changes are built in their own pull requests; reject it, and the front keeps no check of its own. |
| A real probe of opencode's `subagent` deny rule | A precondition of FR-221 for opencode ([question 63](#questions-for-the-owner)), run by the maintainer once the owner accepts it: on the pinned opencode version, run a token build with the rule in `leverage-build`'s inline configuration and a prompt that asks for a subagent, and record whether a subagent started. It runs on opencode 2.4.3, the descriptor's version; the runner today accepts any opencode 2 or later (`OpenCodeTranslation.swift:167-177`). If a subagent started, `subagent_off` is recorded as none and token runs keep going as today until the owner accepts a reduced ceiling or a refusal. The rule is read from opencode's documentation only, not its source; until the probe passes, the runner does not rely on it. |
| [ADR 0033](adr/0033-best-effort-isolation-for-app-run-replies.md) | Claude wrote down the owner's "Allow best-effort" decision of 2026-12-03 (question 31, Q10). Read the ADR and the per-harness flags in each descriptor's `best_effort_isolation` note: on for all five; no flag at all on Antigravity, which replies with full tools, and Grok's plan mode answered a plain prompt in one maintainer run on 2026-12-03, grok 1.0.100 (question 38, answered). No harness's isolation is verified. |
| A real opencode run on a real token | The maintainer's developer check: add a Claude API, OpenAI API, Gemini API, Grok API or OpenRouter token in the app with a small per-run ceiling (Add credential offers to install opencode when it is missing), connect an agent on it and take one task to Done. No script runs this check yet: a `scripts/real_opencode_run.sh` like `scripts/real_provider_run.sh` would need its own path for the token, and was left out of the switch-on. Record any limit or sign-out reply a real run meets (ADR 0009) |
| [ADR 0001](adr/0001-rails-api-postgresql-and-a-mac-client.md) | Records the owner's decisions; the owner has not read its text. Two points in it are the agent's: the directory names `api/` and `mac/`, and the helper written in Swift |
| The eval suite of "Every task needs specific details" | The 24 cases and their labels, the instruction's wording, the bar and the list of supported models (RV-2 to RV-5), all chosen by agents. On the case set of 2026-11-20 no supported model missed the bar: Claude Code, Codex and Antigravity each scored 24 of 24 at their default model. On the current case set, run on 2026-11-24 (Codex and Antigravity), 2026-12-04 (Claude Code) and 2026-12-08 (Grok Build), all four met the bar, each 24 of 24 as Orchestrator and as General ([Measurements](#measurements)) |
| The orchestrator's and the planner's role files | `api/config/role_files/orchestrator.md` and `planner.md`, written in the delegated run (RD-61) |
| A first run with the rules on | On real logins with an orchestrator connected: three agents on two providers, a task that waits for its check and goes on, and one the check sends back for details. No real builder, reviewer or planner has run through this milestone; real model checks ran only in the eval and in the real checks through the server |
| The first run on real logins | No agent can sign in, so the owner does it, in the app built by `scripts/build_app.sh`: (1) open `Leverage.app` and create the sign-in; (2) add two logins in Credentials, signing in in each provider's window (the first time a real installer or sign-in command runs from the pop-up; the provider table above says what is known of each); (3) connect a builder on one login, a reviewer on a login of another provider and an orchestrator, since the shipped rules are on; (4) add a task with Add task; (5) watch it reach Done on the board and its log on the task page. A failed review cannot be forced on a real tool |
| The developer check with real tools | `scripts/real_provider_run.sh` (plan PV-6, driver flags only) and `scripts/real_gemini_through_app.sh` exist. The managing agent's runs on the tools signed in on the owner's Mac are in pull request 13: Claude, Codex and Gemini passed; Grok is installed and not signed in, so its run waits for the owner |
| The three interrupted forms on real logins | A real limit cannot be caused on request, so the first one a real run meets is also the first test of a detector against a real reply. When it happens, the tool's reply is to be captured, scrubbed and committed as a recorded reply file. Until then PRD test 9 and the release line on recorded limit replies are not met as written, and a real limit will most likely stop the agent with no handoff |
| A sign-out on a real login | Sign one account out in its provider's own tool while an agent works on it, and follow the notification. The reply of a login that expires during a run is to be captured the same way; the recorded ones are of a tool that never held a login |
| The notification on the real bundle | That macOS asks once, that a notification shows while the app is in front and a click opens Needs you, and that a rebuilt, ad-hoc-signed app keeps its permission. No test touches the notification center |
| A handoff between two real logins of one provider | The release line on continuing on another login of the same provider, which the provider-terms record says Anthropic's policy and Google's documents do not clearly allow (question 11, HM-55) |
| A restore from inside the app, and a copy of the backups off the Mac | Neither is built. A restore is the maintainer's terminal command ([DEPLOY.md](DEPLOY.md#restoring)) |
| [ADR 0014](adr/0014-the-mcp-server-is-a-swift-program-over-standard-input-and-output.md), [ADR 0015](adr/0015-one-method-decides-what-a-finishing-task-does-next.md) and [ADR 0016](adr/0016-an-overturned-approval-that-changes-nothing-is-an-event.md) | The owner reads the MCP, Finishing and overturn records. |
| The owner's MCP run | Connect an agent through MCP from Agents and let the agent finish one task. |
| The approval rule and materials | Read `api/config/role_files/builder.md` and `orchestrator.md`, the approval instruction and the 40 cases with their labels. On the current cases Claude Code, Codex, Antigravity and Grok Build met the main bar in both modes (Claude Code on 2026-12-04, Grok Build on 2026-12-08). No held-out run was made. |
| Grok | Met both eval suites' main bars in Orchestrator and General mode on 2026-12-08 (`grok 1.0.100`, default model) and added to both registry lists and `bar.json` `supported_providers`. Still untried as an MCP client. `scripts/real_rule_check.sh` and `scripts/real_approval_check.sh` also take `grok`; neither has run on it. |
| [ADR 0017](adr/0017-api-tokens-the-keychain-and-the-local-channel.md) and [ADR 0018](adr/0018-usage-readers-and-their-tested-versions.md) | Read both Credentials records. |
| The four-login release line | Stand-ins prove Add and Verify, including the automatic first reading. Add and verify real Claude and Codex logins in helper-created folders, and add and verify the first real Grok login. Try the pop-up installers where offered. The earlier real Gemini check remains the evidence for Gemini Add. |
| Real account usage | Check Codex figures and resets against the tool, compare two accounts of one provider, and check that a read leaves a running account signed in. Claude figures also need a usable recording and an enabled reader. |
| Claude resets | Check whether the cache entry is in the named file and record the structure of a real grant. The build has never opened a real cache file. |
| Missing usage sources | Capture a usable Claude quota structure, the Gemini usage screen or another read-only source, and a Grok usage reply after sign-in. |
| Tool updates | Record each new Claude or Codex version before enabling a reader on that version. |
| Five real provider tokens | Add and verify each token, check its reading, and check the rebuilt app's Keychain prompt. |
| Native Handoff controls | Drag a row in the live app and verify keyboard and cancellation behavior. |
| General role and landing prompt | Read the choices in question 15, including the limits for a custom review-pass check, a task given back across providers and the orchestrator offline notice during General work. |
| App round 2 ([#35](https://github.com/yuric/leverage/pull/35)) | Read the choices in question 17, including the limits on tasks agents add and the two new Needs you items. |
| Imaginarium gallery ([#36](https://github.com/yuric/leverage/pull/36)) | Accept or change the wording of FR-030 to FR-041 (question 18). The owner answered the gallery's four open questions on 2026-12-03 (question 28); the code changes follow. |
| The review fixes of 2026-11-25 ([#45](https://github.com/yuric/leverage/pull/45), merged) | Read the choices in question 22, among them the PRD readings UX-13a, UX-13b, UX-13c, UX-11d, UX-17, DB-55 and DB-57. The most visible: with one General agent and the shipped specific-details rule on, a task that agent adds now ends its check in error instead of being checked by the agent itself. |
| ADR and decision text written in the review fixes | Consequences added to the accepted [ADR 0002](adr/0002-pinned-versions-test-tools-and-code-units.md) (Dependabot's coverage and the written-out Ruby tag), [ADR 0010](adr/0010-daily-backup-and-restore.md) (the migrate step, the refused later dump, restored events with transaction id 0) and [ADR 0013](adr/0013-eval-suites-for-rules-a-model-judges.md) (what CI binds eval results to), one sentence changed in [ADR 0007](adr/0007-sweep-service-and-database-login-role.md) (where `LEVERAGE_API_DB_PASSWORD` is kept), and the reworded decision UX-5. No decision is superseded. The owner reads and keeps, rewords or rejects them. |
| The stricter log audit against real data | The review fixes make `leverage:verify_log`, and so `bin/restore`, refuse some groups it passed. Nobody has run it against the owner's database or a kept backup. Run `leverage:verify_log` from these fixes against the live database and the newest backup before they are deployed. |
| Dependabot's first run | Whether Dependabot reads the Ruby image in `api/Dockerfile` and the PostgreSQL image in `compose.yaml`, and whether `library/ruby` and `postgres` are the names its ignore rules need, is unverified. Check the first `docker` and `docker-compose` runs, and whether the new "Subscription preview tests" check should be required. |

### Hosted apps: what waits for the owner

This is the one list for Hosted apps; the pull request's description
points here.

The owner decided these on 2 and 3 December 2026. The code and template
changes they need are separate pull requests.

- **The budget stop.** At the $800 bar the owner chose "Stop new apps
  only", and the decision is closed: new apps and new deploys are refused,
  a redeploy of a live app among them, existing apps keep serving, and
  spend can pass $800. Built as
  [Budget stop](../infra/hosted-apps/README.md#budget-stop) describes, with
  its incident response for spend past $800, not yet rehearsed. Open risk,
  not closed: nothing in the product caps what live apps cost, no alert
  fires beyond $800, and AWS Budgets data lags by hours. No figure in
  these documents is a maximum.
- **The alerts.** "You can start emailing me at 100 and then email me at
  every additional $40 after 100 ... until 800." One at $100, then one
  every $40 through $780, then one at $800: 19, and none beyond $800. They
  go to several recipients by email and, through the owner's forwarder, by
  SMS. The addresses, numbers and forwarder are set at deploy, not
  recorded here.
- **The apps domain.** "lets use ageoflever.com for now
  `<appname>.ageoflever.com`", for now, with renaming deferred ("Forget
  about renaming for now"; renaming by the user and in the admin page is
  wanted backlog) and the service's own hosts still reserved. The cookie
  and safe-browsing risks of sharing the domain are accepted for launch
  (question 39). Recorded in
  [ADR 0030's amendment of 2026-12-03](adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#amendment-2026-12-03-apps-live-under-ageoflevercom-owners-decision).
- **The spike.** "run the Hosted apps spike in the apps member account".
  The operator signs in as a "New operator IAM user (Recommended)" of that
  account.
- **The wake after a long sleep.** "accepted as built", 5 December 2026:
  the database's 113-second resume after about 30 hours paused was
  accepted for launch by the master orchestration thread under the
  owner's delegation. Checklist item 2, an app's wake after more than 24
  hours paused, was accepted unpassed (2026-12-07); its 30-second bar is
  not met
  ([results](../infra/hosted-apps/README.md#results-of-5-december-2026)).
- **The database guard.** On 5 December 2026 the guard fix,
  [#341](https://github.com/yuric/leverage/pull/341) and
  [#344](https://github.com/yuric/leverage/pull/344), was accepted as
  stopping the guard from holding the cluster awake; on a clean cycle the
  cluster paused about 13 minutes after the last request.
- **The verification apps.** The test apps and the two disposable test
  accounts of the 5 December 2026 runs were deleted that day at the
  owner's request.
- **The abuse address.** `info@ageoflever.com` (item 4).
- **IAM narrowing.** "Leave it for now."
- **The control API's address.** The Mac reaches the hosting service's
  control API at its Lambda function URL. This is accepted for invited
  users only, by an overnight ruling of the orchestrator under the
  owner's delegation (2026-12-07; the owner confirms it). A stable host
  name on CloudFront comes with the next change to the hosting
  service.
- **The hosting cost estimates.** The hosting cost estimates of the
  2026-12-05 review are accepted and recorded by the same ruling (owner
  confirms); they are not measured and are kept outside the repository.
- **Hosted apps alert subscriptions.** See the
  [first public release checklist](first-public-release.md#todo-before-inviting-a-first-public-user)
  for the confirmation check and its limits.
- **A new app's short name and HA-28's prefix rule.** Proposed;
  overnight ruling by the orchestrator under the owner's delegation;
  owner confirms. A new app's catalog short name follows a rename
  prefix's rule, and the rule reads more lookalike letters and digits
  ([question 74](#questions-for-the-owner)).
- **Bounds on a new app's name (HA-30).** Proposed; overnight ruling by
  the orchestrator under the owner's delegation; owner confirms. Catalog
  short names come from a list, each account makes at most 50 new app
  names a day, and a taken name is drawn again with a longer suffix
  ([question 78](#questions-for-the-owner)).
- **HA-28's name check by whole part.** Proposed; overnight ruling by the
  orchestrator under the owner's delegation; owner confirms. Sign-in
  words are refused only as a whole part and brands at the start of a
  part, with an admin's override ([question 79](#questions-for-the-owner)).
- **Which digits HA-28's name check reads as dropped.** Proposed by the
  orchestrator under the owner's delegation; owner confirms. Each digit is
  read as the letter it resembles or dropped
  ([question 80](#questions-for-the-owner)).

1. **The PRD and ADR 0030.** [Hosted apps](hosted-apps/PRD.md#proposed-answers)
   and [ADR 0030](adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md) were accepted on 2026-12-01 under the owner's
   delegation; marked by the overnight ruling of 2026-12-07; owner
   confirms. They were folded into
   the main PRD as FR-170 to FR-188; the owner has not read them. Keep or
   override the fifteen answers and the rulings marked "Decided by Claude
   for the owner, 2026-12-01" (names Leverage chooses, the 60-second
   request cap, Lambda functions over Web Functions; the owner has since
   decided the apps domain and the abuse address, items 4 and 5), and the gaps the contract step filled (the action
   kind `deploy`, the step kind `deploy`, the helper request kinds
   `deploy_app`, `set_share` and `remove_app`, the owner commands Retry
   snapshot, Retry build, Set app share and Remove app, the helper's
   failure reports, the 120-second helper request timer, and the Keychain
   requirement FR-188;
   [decisions.md](../api/contract/decisions.md#hosted-apps)).
2. **ADR 0030's amendment of 2026-12-02.** Read [the amendment](adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#amendment-2026-12-02-the-shared-account-is-the-management-account-owners-decision),
   which records the owner's decision to create the AWS Organization in
   the shared account as its management account and to
   deploy as root, and states the guard gap: service control policies
   never apply to the management account, so it runs no Hosted apps
   workload, and the account service and the other projects there stay
   outside the guards. The decision is the owner's; its wording is
   Claude's.
3. **ADR 0031 and ADR 0028's amendment line.** [ADR 0031](adr/0031-the-account-service-roles-call-the-hosting-admin-api.md) was
   accepted on 2026-12-02 under the owner's delegation; marked by the
   overnight ruling of 2026-12-07; owner confirms. It amends [ADR 0028](adr/0028-host-the-account-service-with-a-web-task-role.md)'s role scopes
   only, giving the account service's web and worker task roles the
   hosting admin API's function URL (FR-182 to FR-186); ADR 0028 stays
   Accepted and gains the line "Amended by ADR 0031 (role scopes for the
   hosting admin API)". Read both, and the choices made with them: the
   hosting service names accounts by the account service's UUID (the
   "Hosted account ID" term); a signed random nonce on each identity
   header, kept in a nonce cache; and the abuse address shown on the
   account service's gate refusal page.
4. **The abuse email address.** The owner chose `info@ageoflever.com` on
   2026-12-03. Until it is published, the marketing pages leave out the
   abuse sentence, and the account
   service's gate refusal page shows it only when `HOSTING_ABUSE_ADDRESS`
   is set; set it to that address at deploy (`accounts/app/views/hosting_gates/refused.html.erb`). The
   hosting service's own pages need it as the service stack's
   `AbuseAddress` at deploy
   ([provisioning step 11](../infra/hosted-apps/README.md#provisioning-order)).
5. **The apps domain.** Decided on 2026-12-03, for now: `ageoflever.com`,
   apps at `<name>.ageoflever.com`; nothing is bought and nothing is
   submitted to the Public Suffix List, which is deferred, not ruled out.
   The cookie and safe-browsing risks are accepted for launch
   (question 39). What waits is the DNS and certificate for
   `*.ageoflever.com` beside the records already there, at deploy.
6. **Where the spike runs.** Decided on 2026-12-03: in the apps member
   account, with a new operator IAM user (the Hosted apps list above).
   This item is the one status entry for the spike. The spike has run in
   the apps member account and found seven defects in `hosting/` and
   `infra/hosted-apps/`. [#153](https://github.com/yuric/leverage/pull/153)
   fixed them. For a migration, the hosting service now requires the body
   `{"leverage":"migrate","status":200}`. At #153 (`839e8712`), the events
   front that the Mac generates still answered a migration with no body,
   so a successful migration would have counted as `migration_failed`.
   [#162](https://github.com/yuric/leverage/pull/162) (`f21f6064`) made
   the front answer with that body.
   On 5 December 2026 the spike's wake and pause items were run on the
   deployed service with two disposable test accounts and four test apps,
   which were deleted that day at the owner's request; the results are in
   [Results of 5 December 2026](../infra/hosted-apps/README.md#results-of-5-december-2026).
   Item 1 passed (19.2 to 26.5 seconds), item 3 paused about 13 minutes
   after the last request, and item 2 was accepted unpassed (2026-12-07);
   its 30-second bar is not met. The measurements that
   the
   [gates before the first deploy](#gates-before-the-first-hosted-apps-deploy)
   still need are listed as
   [unverified](../infra/hosted-apps/README.md#unverified).
7. **The AWS sign-in.** The owner chose a new operator IAM user of the
   apps account (the Hosted apps list above). This repository does not
   record how the spike's operator signed in.
8. **The final review's contract decisions.** Read
   [The final review of Hosted apps](../api/contract/decisions.md#the-final-review-of-hosted-apps):
   no deploy without a receipt key, Share and Remove app recorded from the
   helper's result with the new Needs you item Live app change failed,
   Stop in place of Waive while a deploy waits for approval, and the
   teardowns that leave no app stranded.
