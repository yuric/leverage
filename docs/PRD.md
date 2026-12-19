# Leverage PRD: Event log, rule checks and the core task loop

This document defines what Leverage is: its version 1 and the features that follow it. How it is built is in [ARCHITECTURE.md](ARCHITECTURE.md).

Coordinating AI agents from several providers takes a technical patchwork today, and the work stops when a provider limit is hit or a login expires. Leverage is meant to be the simple way to do that coordination: sign in, connect provider accounts, add a task in a form, and have the work reach Done even when a provider fails part-way.

The first user is the owner who is building it. The intended user is a person who has never opened a terminal. That is a claim, not an observation. What version 1 offers that person is continuity: the work survives a limit or a dead login, and the product explains what happened in plain language.

Version 1 is the core task loop (contract, claim, build, review, done) with two things built in from the first commit. The first is an append-only event log that times every step. The second is system rules that the app enforces as checks on task transitions. The data is collected from the first commit because it cannot be backfilled. The Analytics page is a view over it, built after version 1 as milestone 7 and defined under [Analytics](#analytics). Version 1 also has Credentials: provider logins, API tokens and the order in which one takes over from another. All of it is built, in an order set by continuity: account setup joins the core loop, and handoff comes directly after it, so the first thing added to a working loop is that work survives a provider limit or a dead login.

Version 1 is three programs and two clients. The server is a Ruby on Rails application in API mode with PostgreSQL as its only datastore. It runs in Docker containers, one installation per owner, and holds the event log, the tasks and the rules. For the first run the containers run on the owner's Mac, and the same containers move to a server the owner controls later. The Mac app is the owner's interface: a native app written in Swift with SwiftUI, a thin client of the server's API. There is no browser version. The helper is a separate program on the owner's Mac, written in Swift. It starts each provider's own tool with the login that tool already holds, and reports to the server. A login stays inside the provider's own tool: it never leaves the Mac and never reaches the server. The two clients are the reference runner, which the helper starts for a seat the app runs, and the MCP server (see Clients).

## Goals and non-goals

Version 1 proves one loop end to end with real agents, and records enough to find bottlenecks later without guessing.

Goals:

1. A task moves from Backlog to Done through one server-side transition function. No other code path changes task state.
2. Every state change writes an event in the same database transaction. If the event is not written, the change did not happen.
3. Every task's lifetime is split into timed steps that do not overlap and leave no gaps. Each step says who was working or what the task was waiting for.
4. System rules are checks the app runs at fixed moments. A transition cannot complete until every rule bound to that moment has a recorded result.
5. Each rule check records whether the rule applied, the result, who checked it, and how long it queued and ran.
6. The owner can turn any rule off, change its parameters, override a single failed check, and see the cost in time of each rule.
7. Agents from any provider connect through one HTTP interface. A reference runner and an MCP server ship with version 1. The reference runner is built for Claude first.
8. The owner adds provider logins and API tokens in one place, sees each account's limits and available resets, and sets which credential takes over when one hits a limit or is found signed out.
9. Work survives an interruption. When a provider limit is hit or a login is found signed out after work is saved, the task continues on another credential or resumes from the saved work, the recovery time is recorded, and the app tells the owner what happened in plain language.
10. The owner pays for Leverage with a monthly subscription that includes support, through Stripe, from a menu at the foot of the left pane that stays quiet until a payment needs the owner.

Non-goals for version 1:

- The Analytics page. Version 1 ships the data, the queries behind it and a timeline on each task page. The page is milestone 7, in this build since 2026-12-01: see [Analytics](#analytics).
- The roles and skills library and routines. The workspace chat with @-mentions is part of [Directing agents](#directing-agents), and the Activity feed stays without chat.
- The orchestrator as a chat super-user. In version 1 the orchestrator answers questions, runs model-checked rules and approves actions. Tasks are added through a form, or by an agent with Create tasks. A reply in the chat never carries out an owner command.
- Teams and sharing. One owner per workspace.
- Managing agents' files or branches. The app stores a reference to where the work lives and links to evidence.
- A view across workspaces for the operator. It needs a privacy decision first.
- PayPal and Cash App Pay, yearly prices, trials, discounts and coupons, and selling through the Mac App Store.

## Terms

| Term | Meaning |
| --- | --- |
| Workspace | One owner's whole installation: projects, agents, rules and data. |
| Seat | One connected agent: a provider, a model, an effort setting, a role and permissions. It signs in with its own token. A seat is either run by the app, which starts it on one credential, or connects on its own with no credential, from a landing prompt. The Connect sheet calls the first Native and the second Prompt. |
| Permissions | What a seat may do: Work on tasks, Deliver tasks and Create tasks, each on unless the owner turns it off; Manage agents, on by default with default limits unless the owner turns it off or changes its limits, and never on by default for an agent another seat added (FR-207); and Add outward actions, off until the owner turns it on (proposed, FR-211). |
| Subagent | A helper agent that a seat's own tool starts inside one of the seat's runs, such as a Claude Code subagent. It is not a seat: it has no token, lease or role of its own, and Leverage knows of it only through the run that started it (see [Subagents](#subagents)). Proposed by the orchestrator under the owner's delegation, 2026-12-07. |
| Model catalog | The contract's list of each provider's models and the efforts each accepts, each with how it is known. Today it lists the login providers' models only. |
| Landing prompt | The one short text the owner pastes, or a seat with Manage agents hands over (FR-209), into an agent that connects on its own. It names the server's address, carries the seat's token and tells the agent to read its instructions from `GET /v1/join` and follow them. |
| Task contract | A task's title and details, its acceptance criteria, its budget and any outward action it ends in. |
| Comment | A message the owner or an agent adds to one task. |
| Acceptance criterion | One thing that can be checked to prove the task is done. The last one is always the independent review. |
| Outward action | Publishing, paying, sending, deleting or deploying a live app. It cannot be undone once it leaves the app. |
| Action condition | What must be true just before an outward action starts, such as "CI is green on the pull request", written with the action. It is advisory: the builder checks it and records its own evidence, and the server never evaluates it (proposed, FR-212). |
| Live app | An app an agent built from a deployable Imaginarium entry, running on Leverage's hosting service at its own address on the apps domain, private to its owner until the owner shares it. Deploy a live app is the outward action that puts it there (see [Hosted apps](#hosted-apps)). |
| Apps domain | The domain under which each live app has its own address, `<name>.ageoflever.com`: `ageoflever.com` itself for now, by the owner's decision of 2026-12-03. |
| Hosting service | The service on Leverage's AWS that runs live apps: it issues push grants, runs the approved image with its database, serves the apps and signs deploy receipts. |
| Hosted account ID | The ID of an owner's account at the account service: its user UUID, written in lower case. A workspace is bound to it (`workspace.hosted_account_bound`), and the hosting service names accounts by it. There is no other account number. |
| Work snapshot | A read-only copy of a submitted task's work folder that the helper makes on the owner's Mac, with its SHA-256 content hash recorded on the submission. The review reads it and the image is built from it. |
| Deploy receipt | The hosting service's signed statement that a live app answers at its address with the approved image digest, for one action, task and workspace. |
| Transition | A change of task state, requested by a command and carried out only by the server. |
| Hook | A named moment in the loop where rules run, such as "before a task enters Ready". |
| Rule | A system-wide instruction with a hook, a scope and a checker. The give-back rule also runs on review assignment. |
| Rule check | One run of one rule for one task at one hook. It is stored with its result and its times. |
| Event | An immutable record that something happened, written by the server. |
| Step | A timed segment of a task's life, opened and closed by events. |
| Hold | A reason a task cannot move: waiting on the owner, on access, on budget, on a paused project, on a rule check that could not run, on a provider limit or on a signed-out login. Holds stack. |
| Job | A piece of model work the server queues for a seat: a rule check, a question to answer, an approval, a contract to draft. |
| Lease | A seat's time-limited claim on a task or a review. It is renewed by heartbeat and released on expiry. The comment rule can also renew a builder's lease. |
| Holder | The seat with the live builder lease or the provisional claim on a task. A task has at most one. |
| Builder | The seat that last claimed a task. It is kept through In review and Finishing and cleared when the task returns to Ready or Backlog or is cancelled. A seat has held a task if it ever had a builder lease on it; reviews and jobs do not count. |
| General seat | A seat whose role is General: it does the work of the other four roles, builds, reviews, drafts contracts and does the orchestrator's jobs, one piece of work at a time. It gets no role file. |
| Briefing | What an agent must read before it works: the applicable rules, the project brief, its role file (a General seat has none) and the contract. |
| Build commands | A project's list of command lines that a build of its tasks may run in its work folder without asking. Only the owner sets it (FR-216). |
| Transcript | Leverage's own record of one run of a builder on a task: the prompts the runner sent and what the tool's output showed, kept so a later run can read it (FR-200). |
| Credential | How a seat reaches its provider: a login or an API token, used through a harness. A login's harness is the provider's own tool. |
| Provider | The vendor a credential belongs to. A login and an API token of one vendor are one provider; OpenRouter counts as its own. The provider rule and Handoff compare providers. |
| Provider group | How the contract records a provider: the provider descriptors, one for each kind of credential, that count as one provider. |
| Provider descriptor | The contract's description of one kind of credential of a provider, such as the Claude login or the Claude API: its kind, its provider group and the facts the server and the Mac read about it. |
| Harness | What carries out the work on a credential: a provider's own tool, a command-line tool that runs on other providers' keys, or a loop Leverage runs itself. It says which credentials it accepts and what work it can do. |
| Runtime | How a harness runs: as a command-line tool that the runner starts, or as Leverage's own loop over a provider's API. |
| Handoff order | The owner's ordered list of all credentials, whatever their provider. When one hits a limit or is found signed out, the next one takes over. |
| Candidate | For a seat the app runs: its own credential and every credential below it in the handoff order. A candidate is available when it is signed in and not limited. An API token is not available until its provider carries out work (FR-071). |
| Helper | The program on the owner's Mac that starts each run with the credential it needs, reads usage and reports to the server. Today every run is a provider's own tool with the login that tool already holds. It signs in to the server with its own token. Its launcher is the part that starts and stops the seats the app runs. |
| Work reference | Free text saying where a task's work lives: a folder, a repository, a branch or a commit. The server never opens it. |
| Saved work | What the app can observe of a task's progress: the criteria already passed with their evidence, and the work reference recorded on the task. |
| Recovery time | The time from the event that records an interruption (a limit reached, or a sign-out found during a run) to the handoff when another credential takes over at once, and otherwise to the first event written for the task by the seat that continues it. |
| Subscription | The owner's paid monthly subscription to Leverage, which includes support. Never a provider's subscription, which is reached through a login. |
| Plan | One of the subscription's prices and what it includes. A provider's plan is always called "the provider's plan". |
| Chat | The workspace's one conversation between the owner and the agents. Every enabled seat can read it. |
| Mention | Naming one seat in a chat message, a task comment or a reply, which asks that seat for one reply. The owner may mention any seat. An agent may mention the owner and the orchestrator, and the orchestrator may mention any seat. |
| Delegate | The one seat a task is offered to, or Any agent. The owner stays accountable for every task. |
| Blocked tag | A tag saying a task's work cannot go on until something is resolved: another task, or a statement. An agent may claim the task, but must resolve the tag before any other work. Not a hold, and it does not put the task in the Blocked lane. |
| Warning tag | A tag saying something a task's work must watch for that does not stop it. It refuses nothing. |
| Wait tag | A tag naming another task that this task waits for. While it is open, the task is offered to no agent. It resolves when the named task is Done. Not a hold, and it does not put the task in the Blocked lane (proposed by the orchestrator under the owner's delegation, 2026-12-07). |
| Suggested solution | One numbered option in a Needs you item: a short sentence saying what the owner wants done, which runs one of the item's choices. One may be marked Recommended. Other is numbered after them. |
| Label | A name with one of eight colours that the owner puts on tasks to group them. |
| View | A saved set of filters, a layout, a grouping and a sorting of the tasks. |

## Task lifecycle

A task has eight states and moves between them only through commands the server carries out. Six are drawn below. The picture leaves out Finishing, which only a task with an outward action passes through between In review and Done, and Cancelled. The lanes on the board are Ideas, Backlog, Blocked, Ready, In Progress (working, in review or finishing) and Done. Cancelled tasks show only under a filter. Blocked is a lane, not a state: it shows every task with an open hold that waits on the owner or the project, whatever its state, and the card says where it came from. The table under Holds says which hold reasons those are. The task returns to its own lane when the hold lifts.

_The lifecycle diagram (6 states, 5 gated moves, 2 loops) did not survive the export. The table below is the authority._

Each forward move names the hook where rules run. A failed review loops back to the builder if that seat is free, and a lost lease in Working returns the task to Ready. A hold does not change the state.

| Command | From | To | Who may ask | Hook | Events written |
| --- | --- | --- | --- | --- | --- |
| Add task | None | Ideas or Backlog | Owner or creator seat | None | `task.created`, `task.tag_added` for each added tag, `task.labels_changed` when labels are set, `task.delegated` when the task request delegates it |
| Promote | Ideas | Backlog | Owner | None | `task.promoted` |
| Draft contract | Backlog | Backlog | Owner | None | `job.queued` |
| Complete contract | Backlog | Ready | Owner, planner seat, or creator seat in the call that adds the task | `task.before_ready` | `task.contract_changed`, `task.ready`, `job.queued` for a qualifying new item, `job.withdrawn` for a resolved or revised item with a live solution job, `task.delegation_cleared` when the new minimum rank exceeds the delegate’s |
| Edit contract | Backlog | Backlog | Owner | None | `task.contract_changed`, `task.tag_added` for each added tag, `task.tag_changed` for each changed tag, `task.tag_removed` for each removed tag, `job.withdrawn` for a resolved or revised item with a live solution job, `inbox.revised` when the open item changes, `task.delegation_cleared` when the new minimum rank exceeds the delegate’s |
| Edit contract | Ready, Working, In review | Backlog | Owner | None | `task.contract_changed`, `task.returned`, `task.tag_added` for each added tag, `task.tag_changed` for each changed tag, `task.tag_removed` for each removed tag, `job.withdrawn` for a resolved or revised item with a live solution job, `inbox.revised` when the open item changes, `task.delegation_cleared` when the new minimum rank exceeds the delegate’s |
| Claim | Ready | Working | Builder seat | `task.before_claim` | `task.claimed`, `job.queued` for a qualifying new item, `job.withdrawn` for a resolved or revised item with a live solution job |
| Acknowledge briefing | Working, Finishing | Unchanged | Holder | None | `task.briefing_acknowledged` |
| Acknowledge review briefing | In review | In review | Reviewer holding the review | None | `task.briefing_acknowledged` (the payload names the review) |
| Start criterion (optional) | Working | Working | Builder | None | `criterion.started` |
| Pass criterion | Working | Working | Builder | None | `criterion.passed`, `evidence.attached`, and `seat.run_restart_reset` when the completion resets the restart budget (FR-048), `job.withdrawn` for a resolved or revised item with a live solution job |
| Submit | Working | In review | Builder | `task.before_submit` | `task.submitted`, and `seat.run_restart_reset` when the completion resets the restart budget (FR-048), and `hold.opened` when the task has Deploy a live app and no helper is running to snapshot it or its work reference names no local folder (FR-172, FR-173), `job.queued` for a qualifying new item, `job.withdrawn` for a resolved or revised item with a live solution job |
| Claim review | In review | In review | Reviewer seat | `review.assign` | `review.started` |
| Release review, or review lease expiry | In review | In review, unassigned | Reviewer or the app | None | `review.released` or `review.lease_expired`, `job.queued` for a qualifying new item, `job.withdrawn` for a resolved or revised item with a live solution job |
| Review fails | In review | Working, or Ready when the previous builder is not free | Reviewer | `review.failed` | `review.failed`, `criterion.reopened`, and `task.reassigned` if it escalates, and `seat.run_restart_reset` when the completion resets the restart budget (FR-048), `task.delegation_cleared` when escalation exceeds the delegate’s rank, `job.queued` for a qualifying new item, `job.withdrawn` for a resolved or revised item with a live solution job |
| Review passes, no outward action | In review | Done | Reviewer | `task.before_done` | `review.passed`, `task.done`, and `seat.run_restart_reset` when the completion resets the restart budget (FR-048), `task.tag_resolved` for each open Blocked tag the completed task resolves, `job.queued` for a qualifying new item, `job.withdrawn` for a resolved or revised item with a live solution job |
| Review passes, with an outward action | In review | Finishing | Reviewer | `task.before_done` | `review.passed`, `action.requested` (one per action that is not Deploy a live app), `action.build_requested` (one per Deploy a live app, FR-174), and `seat.run_restart_reset` when the completion resets the restart budget (FR-048), `job.queued` for a qualifying new item, `job.withdrawn` for a resolved or revised item with a live solution job |
| Approve action | Finishing | Finishing | Owner, or the orchestrator through its approval job | None | `action.approved`, `job.queued` for a qualifying new item, `job.withdrawn` for a resolved or revised item with a live solution job |
| Grant the action lease | Finishing, an approved action waits for a builder that now holds nothing | Finishing | The app, in the command that frees the builder | None | `action.lease_granted` |
| Stop action | Finishing | Finishing, held with `action_stopped` | Owner or the orchestrator, or the helper acting as the app | None | `action.stopped`, `hold.opened`, `job.queued` for a qualifying new item, `job.withdrawn` for a resolved or revised item with a live solution job |
| Waive action | Finishing, unless the action is waiting on owner approval, or In review held with `snapshot_failed` | Finishing, or Done when it was the last open action; a task In review stays there | Owner | None | `action.waived`, and `task.done` when last, `task.tag_resolved` for each open Blocked tag the completed task resolves, `job.queued` for a qualifying new item, `job.withdrawn` for a resolved or revised item with a live solution job |
| Return for rework | Finishing, before any action starts or finishes, or when the approved deploy image is unavailable (FR-180) | Working, or Ready when the previous builder is not free | Owner | None | `task.returned_for_rework`, `criterion.reopened`, `action.withdrawn` for each action that goes back to contracted, `hold.closed`, `job.withdrawn` for a resolved or revised item with a live solution job |
| Start action | Finishing | Finishing | Builder, or the helper acting as the app | None | `action.started`, `job.withdrawn` for a resolved or revised item with a live solution job, `inbox.revised` when the open item changes |
| Report action done | Finishing | Done, once every action is done or waived | Builder | None | `action.reported_done`, and `task.done` when last, and `seat.run_restart_reset` when the completion resets the restart budget (FR-048), `task.tag_resolved` for each open Blocked tag the completed task resolves, `job.withdrawn` for a resolved or revised item with a live solution job |
| Mark action done | Finishing, held with `action_unconfirmed` | Finishing, or Done when it was the last open action | Owner | None | `action.marked_done`, `hold.closed`, and `task.done` when last, `task.tag_resolved` for each open Blocked tag the completed task resolves, `job.queued` for a qualifying new item, `job.withdrawn` for a resolved or revised item with a live solution job |
| Offer task again | Finishing, held with `action_unconfirmed` | Finishing | Owner | None | `hold.closed`, `job.withdrawn` for a resolved or revised item with a live solution job |
| Record work snapshot | In review | In review | The helper, acting as the app | None | `task.snapshot_recorded`, `job.withdrawn` for a resolved or revised item with a live solution job |
| Report snapshot failed | In review | In review, held with `snapshot_failed` | The helper, acting as the app | None | `hold.opened`, `job.queued` for a qualifying new item |
| Retry snapshot | In review, held with `snapshot_failed` | In review | Owner | None | `hold.closed`, and `hold.opened` when the work reference still names no local folder (FR-172), `job.queued` for a qualifying new item, `job.withdrawn` for a resolved or revised item with a live solution job |
| Record image digest | Finishing | Finishing | The helper, acting as the app | None | `action.image_recorded`, `action.requested`, `job.withdrawn` for a resolved or revised item with a live solution job |
| Report build unavailable | Finishing | Finishing, held with `build_unavailable` | The helper, acting as the app | None | `hold.opened`, `job.queued` for a qualifying new item |
| Retry build | Finishing, held with `build_unavailable` | Finishing | Owner | None | `hold.closed`, `job.withdrawn` for a resolved or revised item with a live solution job |
| Record deploy receipt | Finishing | Finishing, or Done when it was the last open action | The helper, acting as the app | None | `action.reported_done`, and `task.done` when last; `hold.opened` when the receipt fails a check, `task.tag_resolved` for each open Blocked tag the completed task resolves, `job.queued` for a qualifying new item, `job.withdrawn` for a resolved or revised item with a live solution job |
| Report deploy failed | Finishing | Finishing, held with `deploy_failed` | The helper, acting as the app | None | `hold.opened`, `job.queued` for a qualifying new item |
| Retry deploy | Finishing, held with `deploy_failed` | Finishing | Owner | None | `hold.closed`, `job.withdrawn` for a resolved or revised item with a live solution job |
| Release, or lease expiry | Working, Finishing | Ready from Working. From Finishing, the task stays in Finishing, held with `action_unconfirmed` | Holder or the app | None | `task.released` or `task.lease_expired`, and from Finishing `hold.opened` and `inbox.opened`, `task.delegation_cleared` when the delegate gives the task back, `job.queued` for a qualifying new item, `job.withdrawn` for a resolved or revised item with a live solution job |
| Hold and resume | Any | Unchanged | Owner or the app | None | `hold.opened`, `hold.closed` |
| Report a limit or a sign-out | Working, Finishing, or In review while a reviewer holds the review | Unchanged | The helper, acting as the app | None | `credential.limit_reached` or `credential.signed_out`. `credential.switched` follows when the work is handed off. When no candidate is available: `hold.opened`, with `inbox.opened` when the owner must act, or `review.released` for a review, `job.queued` for a qualifying new item, `job.withdrawn` for a resolved or revised item with a live solution job |
| Cancel | Any except Done | Cancelled | Owner | None | `task.cancelled`, `mention.attempt_ended` for each open attempt, `mention.withdrawn` for each open mention, `job.withdrawn` for a resolved or revised item with a live solution job, `inbox.revised` when the open item changes, `inbox.resolved` when the last owner mention closes |
| Write the shipped rules | None | Unchanged | The app | None | `rule.created`, and `rule.reverted` for a rule still at an earlier default, `job.queued` for a qualifying new item, `job.withdrawn` for a resolved or revised item with a live solution job |
| Create the Imaginarium project | None | Unchanged | The app | None | `project.created` |
| Offer a blocked task again | Ready | Unchanged | Owner | None | `task.offered_again` |
| Set delegate | Ideas, Backlog, Ready | Unchanged | Owner | None | `task.delegated` |
| Clear delegate | Ideas, Backlog, Ready, Working, In review, Finishing | Unchanged | Owner | None | `task.delegation_cleared` |
| Add tag | Ideas, Backlog, Ready, Working, In review, Finishing | Unchanged | Owner | None | `task.tag_added`, `job.withdrawn` for a resolved or revised item with a live solution job |
| Change tag | Ideas, Backlog, Ready, Working, In review, Finishing | Unchanged | Owner | None | `task.tag_changed`, `inbox.revised` for the open item "Waits for a cancelled task" when the tag was one of its Wait tags, `job.withdrawn` for a resolved or revised item with a live solution job |
| Remove tag | Ideas, Backlog, Ready, Working, In review, Finishing | Unchanged | Owner | None | `task.tag_removed`, `inbox.revised` for the open item "Waits for a cancelled task" when the tag was one of its Wait tags, `job.withdrawn` for a revised item with a live solution job |
| Resolve tag | Ideas, Backlog, Ready, Working, In review, Finishing | Unchanged | Owner or Holder | None | `task.tag_resolved`, `inbox.revised` for the open item "Waits for a cancelled task" when the tag was one of its Wait tags, `job.withdrawn` for a revised item with a live solution job |
| Downgrade tag | Working | Unchanged | Holder | None | `task.tag_changed` |
| Set labels | Ideas, Backlog, Ready, Working, In review, Finishing, Done, Cancelled | Unchanged | Owner | None | `task.labels_changed` |

Saving the Add task form is two commands in a row: Add task, then Complete contract. A creator seat is an enabled seat whose permissions include Create tasks: its one call `POST /v1/tasks` runs the same two commands as the seat (see Permissions).

### The Imaginarium project

Every workspace has a project named Imaginarium, where tasks from the prompt gallery go. Creating the owner's sign-in creates it, in the same transaction, after the shipped rules, writing `project.created`. A workspace created before then gets it once, through the transition function, with the app as actor, with the command Create the Imaginarium project, which the server runs when it starts for a workspace that has none. The workspace knows the project by its id, not its name. The project's own content cannot be deleted, so the gallery always has its project; the content of its Done and Cancelled tasks can. In every other way it is an ordinary project, with a brief, a budget and a pause. The side pane lists it first among the projects, as a plain row with a faint rainbow tint and no icon.

Draft contract queues a planner job. Its result is the Complete contract command (see `POST /v1/jobs/{id}/result`). A draft with null or blank details keeps the task's saved details. A draft never changes the task's outward actions, work reference, minimum strength or budget cap: the server keeps the saved ones, whatever the result holds.

`action.requested` runs once per action. The server starts it, not a command.

The last column names the events of the move itself. A command also writes the registered events for whatever else it changes: `check.*` and `job.*` events for the rule checks at its hook, `hold.opened` and `inbox.opened` when it holds the task or opens a Needs you item, `credential.switched` when it gives a builder a fresh lease or closes a credential hold and the run starts on a credential other than the one last recorded for the task, `action.lease_granted` on the Finishing task whose approved action waits for a builder it frees, and, on Cancel, `hold.closed`, `inbox.resolved`, `check.finished` with the result `withdrawn`, `job.withdrawn` and `action.revoked` for what it closes, resolves, withdraws and revokes.

### Timers and leases

- **Timers run first.** Before the server validates any command on a task, it applies every timer already due on that task, in the same transaction, with the effective time set to the due time. This covers lease expiry, check timeouts and the release of a `credential_limit` or `credential_signed_out` hold, which is due at the earliest reset time among the seat's candidates and is recomputed when credentials change. The sweep only triggers the same logic for tasks nobody has touched. Workspace timers, such as the orchestrator-offline detector, and the Ready wait reminder run on the sweep through the same transition function.
- **A lease ends at its due time.** After that, every call from its holder is refused with `lease_expired`, a heartbeat included. Effective times never go backwards within a task.
- **The length is a budget of silence.** Each heartbeat renews the deadline from
  the time the server accepts it. The same work may continue across any number
  of renewals. A paused clock stays paused and has the full length remaining
  after renewal. The connection-length rule selects the length of a builder's
  lease and a reviewer's lease, at grant or renewal. A change to the rule
  leaves the current deadline in place until a grant or renewal.
- **Two kinds of lease.** The builder's lease covers Working, and Finishing once an action is approved. Submitting ends it: while the task is In review, or in Finishing awaiting approval, no seat holds it, and the task keeps its builder seat. A reviewer has its own lease during a review, with heartbeat and release. An expired review lease leaves the task In review and unassigned, so another reviewer can claim it.
- **Holds and the lease clock.** A hold whose reason pauses the lease (see the table under Holds) pauses the lease clock. A paused seat does not, so a dead seat cannot keep a task. A `credential_limit` hold does not either: the helper has stopped the run, so no heartbeat is sent and the lease ends on time.
- **One thing at a time.** In version 1 a seat holds at most one task or review. A provisional claim counts as the task the seat holds, and release withdraws it. A General seat holds at most one task, review or job, so for it a job counts too wherever this document says a seat holds nothing. Subagents a seat's tool starts inside its run do not change this (FR-219; proposed by the orchestrator under the owner's delegation, 2026-12-07).
- **What a lost lease keeps.** Release and lease expiry write `task.released` or `task.lease_expired`. No criterion is reopened, so criteria that have passed stay passed, with their evidence, for the next builder, as they do after a contract edit. A release carries a reason from a fixed list in the contract's registry. It is carried in the `task.released` payload and shown in the task's log, and it is never free text.

### Rework and escalation

A failed review adds one to the round and reopens the failed criteria. If the previous builder holds nothing and is enabled and not paused, it gets a fresh lease, must acknowledge the briefing again before any work call, and learns of it through `GET /v1/next` (kind `rework`). If that lease expires, the task returns to Ready. Otherwise the task returns to Ready at once and any eligible builder may claim it. The `review.failed` event records which happened.

Escalation is a restriction on who may claim, not a push to a seat. It sets a minimum strength rank on the task. If the previous builder is below it, the task goes to Ready and only a seat at or above that rank can claim it. A task escalates only when a connected, enabled seat that may build is strong enough to take it and has not reviewed the task, whether or not it is paused or busy now. Otherwise the normal rework rules apply. The owner chooses a seat's strength in Connect or Change: standard, stronger or strongest.

Rounds are limited by a workspace setting, 3 by default. The limit counts the task's failed reviews. A failure at the limit holds the task with the reason `rounds_exceeded` and opens a Needs you item. A rework the owner chose does not count toward this limit.

### Outward actions

An outward action happens only after the independent review has passed.

1. The contract names each outward action the task ends in. An agent with Add outward actions may name them when it adds the task; each waits for the owner's approval (proposed, FR-210 to FR-212).
2. When the review passes, the task moves to Finishing and the server requests each action at the `action.requested` hook. Each action is checked on its own. Gate rules at `action.requested` run first, and the approval policy runs only when every gate has passed, did not apply, was withdrawn or was overridden. If the approval rule is off, or its scope does not cover the action, or the orchestrator passes it on, the action holds the task with `owner_approval`.
3. When no action is waiting for a decision and none is stopped, the previous builder gets a fresh lease covering every approved action, if it holds nothing. It acknowledges the briefing again, announces each action as it starts it, carries the actions out in contract order and reports each done. If it holds something else, the task waits in Finishing with no holder. That seat is offered the action through `GET /v1/next` (kind `action`) as soon as it holds nothing, and may not claim new work while an approved action waits for it. The command that frees it gives it the fresh lease and writes `action.lease_granted` on the waiting task. A builder can also become free with no command of its own, when one of its accounts is available again; a subsequent command or timer then gives it the lease when no hold prevents the grant.
4. The task is Done when every contracted action is reported done by the builder, marked done by the owner or waived by the owner.

A stopped action holds the task with the reason `action_stopped` and opens a Needs you item with three choices: waive the action, return the task for rework, or cancel it. When a failed rule check stopped the action, the item also offers to override that check once, which is the owner approving the action, except for Deploy a live app: there the override clears only that check, the deploy is requested again, the gates in force run, and the task is held with `owner_approval` until the owner approves the image digest shown (FR-176). Rework is offered before any action has started or finished and for a missing or corrupt approved deploy image (FR-180). Other started or completed actions keep their state during image recovery. The owner resolves an unconfirmed outward action before returning the task for rework. It adds one to the round, reopens the criteria the owner names and the review criterion, and gives the previous builder a fresh lease as after a failed review. A builder that still holds the task gets that lease in place of the one it holds; after a waive it keeps the lease it has. Actions not yet carried out go back to contracted, every hold they opened closes, and the review and `task.before_done` run again before any action is requested again. An owner rework does not trigger the round limit. No action can be requested in any other state.

Deploy a live app, an action of kind `deploy` that only a task from a deployable Imaginarium entry has, follows these steps with the differences [Hosted apps](#hosted-apps) gives. It is not requested when the review passes: it waits in the action state `awaiting_build` until the helper records the image digest built from the work snapshot (FR-174). It always waits for the owner's approval (FR-176). The helper, acting as the app, carries it out and reports it done with a deploy receipt, not the builder (FR-177, FR-178), and a builder's lease never covers it (FR-179).

Overturning an approval the orchestrator gave, before the action is reported done, stops the action in the same way. Overturning an approval whose action is already reported or marked done writes `action.overturn_recorded` and changes nothing.

If the builder releases the task or its lease expires after an approval and before every approved action is reported done, or the builder seat is disabled or removed before it has carried out an approved action, the task is held with the reason `action_unconfirmed` and a Needs you item opens with four choices: offer the task again to the same builder (a fresh lease, delivered through `GET /v1/next` as kind `action`), mark the action done (recorded as reported by the owner), waive it, or cancel. The same holds if approved actions remain after the last decision and the previous builder seat is already disabled, removed or no longer a builder. Changing the seat's role to one that does not build while approved work is waiting also opens Unconfirmed action; a change between Builder and General does not. The task is never given to another seat automatically. The item names what was approved and by whom, and says whether the builder announced that it had started the action.

Disabling or removing a seat that holds a task in Working releases the task to Ready with `task.released`, whose reason is `seat_disabled` or `seat_removed`. A job a disabled seat holds is left to its run timeout, and a result the seat sends for it while it is disabled is refused `forbidden`; a paused seat finishes the job it holds. Turning a seat's Deliver tasks off releases its Working task with the reason `deliver_turned_off`. Before app round 2, a new landing prompt for a seat that held work released it with the reason `new_prompt`; the reason stays readable in old logs.

### Holds

Hold reasons are a fixed list of twenty. The table gives each one's rules. In it, "Pauses" means the lease clock stops while the hold is open, if a seat holds the task.

| Reason | Opened when | Closed when | Lease clock | In Blocked | Step |
| --- | --- | --- | --- | --- | --- |
| `owner_question` | A blocking question is passed on to the owner. | The owner answers. | Pauses | Yes | `wait_owner` |
| `owner_approval` | An outward action waits for the owner's decision. | The owner approves or stops the action. | Pauses | Yes | `wait_owner` |
| `access` | A seat says what access the task needs. | The owner marks the access granted. | Pauses | Yes | `wait_owner` |
| `budget` | The task reaches its own cap. | The owner raises the cap. | Pauses | Yes | `wait_owner` |
| `project_paused` | The task's project is paused, by the owner or by the budget rule. | The project resumes. | Pauses | Yes | `wait_owner` |
| `contract_incomplete` | A gate at `task.before_ready` fails. | The next `task.contract_changed`. | No lease exists | No, the task is in the Backlog lane | `wait_contract` |
| `check_error` | A blocking rule check ends in `error`. | The check is re-run to a result other than `error`, is overridden, or is withdrawn. | Pauses | Yes | `wait_owner` |
| `rounds_exceeded` | A review fails at the round limit. | The owner allows one more round or edits the contract. | Pauses | Yes | `wait_owner` |
| `action_stopped` | An outward action is stopped. | The owner waives the action, returns the task for rework, or overrides the check that stopped it. | Pauses | Yes | `wait_owner` |
| `action_unconfirmed` | The builder loses the task after an approval and before every approved action is reported done. | The owner offers the task again, marks the action done or waives it. | Pauses | Yes | `wait_owner` |
| `claim_gate_failed` | The task fails a gate at `task.before_claim` for 3 different seats. The hold records the rule. | The owner edits the contract, overrides the check once or turns the rule off. | No lease exists | Yes | `wait_owner` |
| `rerun_limit` | A model-checked gate has run 3 times in one round on changed inputs. The hold records the rule. | The owner overrides the check once, edits the contract or turns the rule off, or the waiting command is cancelled. | Pauses | Yes | `wait_owner` |
| `owner_hold` | The owner holds the task. | The owner resumes it. | Pauses | Yes | `wait_owner` |
| `seat_paused` | The seat holding the task is paused. | The seat resumes or loses the task. | Runs | No | `wait_seat` |
| `credential_limit` | None of the seat's candidates is available and none is signed out. | A candidate resets, a reading shows capacity, or the seat loses the task. | Runs | No | `wait_limit` |
| `credential_signed_out` | None of the seat's candidates is available and at least one is signed out. | A candidate is verified after the owner signs in again, or a limited candidate resets. | Pauses | Yes | `wait_owner` |
| `snapshot_failed` | The work snapshot of a submitted task with Deploy a live app cannot be taken: no helper is running at Submit, its request has no progress for 120 seconds, the work reference is not an existing local folder, or the copy fails (FR-173). | The snapshot is recorded after all, the owner tries it again, or the owner waives Deploy a live app. | No lease exists | Yes | `wait_owner` |
| `build_unavailable` | The image build for Deploy a live app cannot start: Docker is not running on the owner's Mac or is not using its containerd image store, the bundled image tools are unavailable on a Mac build that uses them, or the build request has no progress for 120 seconds because the Mac app is closed (FR-175). | The owner tries the build again, the image digest is recorded, or the owner waives the action. | Pauses | Yes | `wait_owner` |
| `deploy_failed` | Deploy a live app fails after it was announced as started, its receipt fails a check, or its deploy request has no progress for 120 seconds (FR-178, FR-180). | The owner tries the deploy again, a valid receipt is recorded, or the owner waives the action. | Pauses | Yes | `wait_owner` |
| `no_image_tool` | A gallery task whose catalog entry needs an image tool enters Ready while no enabled seat has declared `image_tool` (FR-038). | An enabled seat declares `image_tool`, or the owner turns on a seat that declared it. | No lease exists | Yes | `wait_owner` |

- Holds stack. A task is held while any hold is open. The waiting step follows the oldest open hold: its kind is that reason's step, and its subject is the one the Step kinds table gives for that kind. A new step opens whenever the oldest open hold changes.
- A hold blocks the seat commands that move work forward: claim, pass, submit, verdict, start action and report action done. Heartbeat, release, cost report, contract edits, cancel and timers still work.
- Complete contract is allowed under a hold and first closes an open `contract_incomplete` hold. A re-run or an override closes `check_error`. So neither hold blocks its own resolution.
- Resume closes only an `owner_hold`. Every other hold closes through the choice that answers it, or on its own as the table says. Cancel closes every hold.
- A hold caused by a credential carries the credential's id only, in the hold and in the step.
- A task held with `credential_limit` opens no Needs you item when a reset time is known, because there is nothing for the owner to do. The task card and the task page name the account waited for and its reset time.
- A pending rule check is not a hold. It does make the task ineligible for anyone else to claim.

#### Needs you choices

Every Needs you item has choices that work, or has none and says what closes it. This table is the one home for them.

| Item | About | Hold reason | Choices, and what each does |
| --- | --- | --- | --- |
| Question passed on | Task | `owner_question` | Answer. Other answers with the owner’s text. |
| Approval | Task | `owner_approval` | Approve the action, or stop it. Other adds a task comment. |
| Stopped action | Task | `action_stopped` | Waive the action, return the task for rework (only while no action has been announced as started or reported done), or cancel. When a rule check stopped the action: override that check once, which approves the action; for Deploy a live app, and for an action an agent added (FR-212), it only clears the check, and the owner then approves the digest or the action as a separate step. Other adds a task comment. |
| Unconfirmed action | Task | `action_unconfirmed` | Offer the task again to the same builder, mark the action done, waive it, or cancel. Other adds a task comment. |
| Past the round limit | Task | `rounds_exceeded` | Allow one more round, edit the contract, or cancel. One more round closes the hold, and the next failure opens it again. Other adds a task comment. |
| Refused for every agent | Task | `claim_gate_failed` | Edit the contract, override the check once if offered, turn the rule off, or cancel. Other adds a task comment. |
| Check past the re-run limit | Task | `rerun_limit` | Override the check once, edit the contract, or cancel. Other adds a task comment. |
| Check could not run | Task | `check_error` | Run it again, override it once, or turn the rule off. Other adds a task comment. |
| Access request | Task | `access` | Mark the access granted with a note, save a response and leave the request open, or cancel the task. Other saves a response or settles this request. |
| Task budget reached | Task | `budget` | Raise the cap, or cancel. Other adds a task comment. |
| Project budget reached | Project | `project_paused` | Change the budget, or resume the project. Other saves a note. The item closes when the project resumes or the project’s content is deleted. |
| Account signed out | Task | `credential_signed_out` | Sign in again. It opens the provider's own sign-in window. Other adds a task comment. |
| Token stopped working | Task | `credential_signed_out` | Verify the token, or remove it. It closes when the token is verified or removed. Other adds a task comment. |
| Limit with no reset time | Task | `credential_limit` | It closes when a reading shows capacity. Other adds a task comment. |
| No reviewer is eligible | Task | None | Connect an agent who can review, or turn the rule off. It closes on its own when a connected seat may review the task. Other adds a task comment. |
| Orchestrator offline | Workspace | None | It closes on its own when a seat with the role polls again. Other saves a note. |
| A task an agent added needs its contract | Task | None | Complete the contract, ask a planner to draft it, or cancel. It closes when the task's contract changes, or when the task is cancelled. Other adds a task comment. |
| Agents have added 50 open tasks | Workspace | None | It closes on its own when fewer than 50 tasks that agents added are open. Other saves a note. |
| Agent stopped repeatedly | Seat | None | Start, or Open Agents. It also closes when the agent completes work that resets its restart count (FR-048), or when the owner stops, turns off or removes the agent. Other saves a note. |
| A task that was taken back is still waiting | Task | None | Open the task, or Open Agents. It closes on its own when the task is claimed or leaves Ready. Other adds a task comment. |
| Subscription payment failed | Workspace | None | Update payment method, which opens Stripe's page, or Open Subscription. The app opens it from the subscription's state on this Mac, and it closes on its own when the payment is made. |
| {agent} mentioned you | Seat | None | Reply to this mention while the agent is enabled and still in the workspace, or dismiss this mention. Each closes only its own entry. Other saves a note. |
| Work snapshot failed | Task | `snapshot_failed` | Try the snapshot again, or waive the action, which waives Deploy a live app and lets the review go on with the work folder. It says why the snapshot failed. Other adds a task comment. |
| Build not possible | Task | `build_unavailable` | Try the build again, or waive the action. It says what to start, such as "Open Docker to build this app.", and closes on its own when the image digest is recorded. Other adds a task comment. |
| Deploy failed | Task | `deploy_failed` | Try the deploy again, which deploys the same digest under the same approval, or waive the action, which takes down only what that deploy created. If the approved image is missing or corrupt, return the task for rework and approve its replacement after review. The existing live app stays in place. It names the step that failed and why. Other adds a task comment. |
| Live app change failed | Task | None | Open the task, whose Live app card offers the change again. It says which change failed: Share on, Share off, Rename or Remove app. When the change was the teardown of a deploy waived or cancelled after it started, it also offers to try the teardown again, which runs Remove app. It closes on its own when that change, or Remove app, is reported done. Other adds a task comment. |
| Needs an agent with an image tool | Task | `no_image_tool` | Open Agents to connect or turn on an agent the app runs on a harness with an image tool, or one of your own that works by HTTP calls and declares `image_tool`, or cancel: agents that connect through MCP cannot declare it. It closes on its own when an enabled agent declares `image_tool`, as an agent the app runs on such a harness does when its run starts, or when the owner turns on an agent that declared it (FR-038). Other adds a task comment. |
| Waits for a cancelled task | Task | None | Remove the wait, open the task, or cancel it. Other adds a task comment. It closes on its own when no open Wait tag on the task names a cancelled task, or when the task is cancelled or its content is deleted. |

### Comments

| ID | Requirement |
| --- | --- |
| FR-045 | The task page opens to Comments beside Activity. Comments, worker questions and answers appear in one thread, oldest first, with the author and time. The owner can answer a question waiting for them from that thread with the same Answer command as in Needs you. |
| FR-046 | Add comment accepts text of up to 4,000 characters, trims surrounding whitespace and requires text to remain. The owner can add a comment in any state while the task retains its content. The Holder and the reviewer holding the task's review can add a comment. It writes `comment.added` for the comment and leaves task state, steps and holds as they are. |
| FR-047 | Task and review briefings include earlier comments. The reference runner quotes them as task material and neutralises its output markers. Comments and question answers are outside the briefing hash. The MCP server and the join instructions offer Add comment to the roles that can use it. |

### Contract edits and cancel

The owner can edit a contract freely in Backlog. Editing it in Ready, Working or In review returns the task to Backlog and ends any builder lease and any review lease on it. Criteria that are unchanged and already passed stay passed. `task.before_ready` runs again on the way back to Ready. A contract cannot be edited in Finishing or Done. Return for rework is the only way to change the work of a task in Finishing. Editing a contract, in any state including Backlog, cancels the task's pending transition and withdraws its checks and jobs, as Cancel and lease expiry do.

Cancel closes the open step and every hold, resolves the task's Needs you items, withdraws its pending checks and jobs, and revokes any approval not yet reported done. The holder's next call is refused with `task_cancelled`. If an approved action was announced as started, the Needs you item and the cancel confirmation say that it may already have gone out. Cancel records the action as revoked and does not claim that it did not happen.

## Event log

The log is one table that the server appends to. No row is ever updated or deleted.

### Principles

1. **One writer.** Only the server's transition function appends events. Agents, the Mac app and the helper send commands and never write events.
2. **Same transaction.** The event, the state change and the step change commit together or not at all.
3. **Lock first.** The first statement of every transaction that changes anything takes the workspace lock and holds it to commit. Isolation is read committed. Long polls never run inside a transaction, and the server makes no model call: model work is a job that a seat pulls. A change that touches many tasks is done in bounded batches.
4. **Order and time under the lock.** `seq` comes from a counter row read under the lock, not from a database sequence. `at` is the wall clock read once after the lock is taken, and every event of one command shares it. So `seq` order is commit order, `at` never decreases as `seq` grows, and a reader that tails by `seq` misses nothing.
5. **Timers before commands.** Any timer already due on a task is applied before a command on that task is validated, with `effective_at` set to the due time. `effective_at` never decreases within a task.
6. **Idempotent commands.** Every mutating call carries an idempotency key. A repeat with the same key writes nothing and returns the command's current outcome: pending, completed with its result, or refused with its cause.
7. **References, not content.** Payloads hold ids, numbers and short fixed values. They hold no prompt text, file content, question text or secrets. A credential appears in a payload by its id only, never by its name, email, provider's plan or settings folder. Content lives in its own tables and can be deleted without touching the log.
8. **Versioned payloads.** Each event type has a payload schema with a version. A change adds a version. Old events are never rewritten.
9. **A defined replay.** The log must rebuild a named set of columns, listed under Data model. Content such as titles, criterion text and instructions is outside that set.

### The event record

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | uuid | Identity of the event. |
| `workspace_id` | uuid | Owner of the row. Every query filters on it. |
| `seq` | bigint | Order within the workspace, in commit order. |
| `at` | timestamp | When the server recorded it. Never decreases as `seq` grows. |
| `effective_at` | timestamp | When it happened. Equal to `at` except for timer events, which carry their due time. Durations use this field. |
| `type` | text | One of the registered event types. |
| `schema_version` | int | Version of this type's payload schema. |
| `actor_kind`, `actor_id` | enum, uuid | Who caused it: the owner, a seat or the app. |
| `project_id`, `task_id` | uuid, nullable | What it is about. |
| `round` | int | The task's review round, starting at 0. |
| `subject_kind`, `subject_id` | enum, uuid | The criterion, question, rule check, review, job, rule, hold, action, seat, credential, Needs you item, brief entry or evidence concerned. |
| `cause_id` | uuid, nullable | The event that led to this one. |
| `command_id` | text, nullable | The idempotency key of the command. All events of one command share it. Events written when a pending transition completes carry the original requester's key, with `cause_id` set to the `check.finished` event. A refused transition never completes later, so no later event carries its key. Events written by a helper report carry the helper's idempotency key. Empty for app-originated events, which are the events the server's own timers and requests write, the checks at `action.requested` included. Indexed, not unique. |
| `payload` | json | Type-specific facts, validated against the schema. |

### Event types

| Group | Types |
| --- | --- |
| Task | `task.created`, `task.promoted`, `task.contract_changed`, `task.changed` (priority, project, cap), `task.ready`, `task.returned`, `task.returned_for_rework`, `task.claimed`, `task.briefing_acknowledged`, `task.released` (with a reason from the fixed list), `task.lease_expired`, `task.submitted`, `task.reassigned`, `task.done`, `task.cancelled`, `task.delegated`, `task.delegation_cleared`, `task.tag_added`, `task.tag_changed`, `task.tag_resolved`, `task.tag_removed`, `task.labels_changed`, `task.offered_again` |
| Criteria | `criterion.started`, `criterion.passed`, `criterion.reopened`, `evidence.attached` |
| Review | `review.started`, `review.released`, `review.lease_expired`, `review.passed`, `review.failed` |
| Holds | `hold.opened`, `hold.closed`, each with a reason and, where one applies, the rule or the credential that caused it |
| Questions | `question.asked`, `question.answered` (from the record, by the orchestrator or by the owner), `question.overturned` |
| Comments | `comment.added` (subject kind `comment`) |
| Outward actions | `action.requested`, `action.approved`, `action.lease_granted` (the builder an approved action waited for gets its fresh lease), `action.stopped`, `action.started`, `action.reported_done`, `action.marked_done` (by the owner), `action.waived`, `action.withdrawn` (an action put back to contracted by a return for rework), `action.revoked` (by Cancel only), `action.overturn_recorded` (the owner overturned an approval whose action was already done) |
| Hosted apps | `task.snapshot_recorded` (the work snapshot's hash, on the submission), `action.build_requested` (Deploy a live app waits for its build), `action.image_recorded` (the image digest the build made), `app.share_set` (Share on or off for a live app), `app.renamed` (a live app's new address, FR-205), `app.removed` (Remove app) |
| Rule checks | `check.queued`, `check.started`, `check.finished` (with the result, `withdrawn` included), `check.overridden` |
| Rules | `rule.created`, `rule.changed`, `rule.enabled`, `rule.disabled`, `rule.reverted`, `rule.removed` |
| Jobs | `job.queued`, `job.claimed`, `job.finished`, `job.timed_out`, `job.requeued`, `job.withdrawn` |
| Money | `cost.reported` (from a seat's report, a review verdict or a job result), `project.budget_changed` |
| Projects and seats | `project.created`, `project.build_commands_changed`, `project.paused`, `project.resumed`, `brief.changed`, `seat.connected`, `seat.paused`, `seat.resumed`, `seat.changed`, `seat.removed`, `seat.run_restart_queued`, `seat.run_restart_exhausted`, `seat.run_restart_reset`, `seat.capabilities_declared` |
| Workspace | `workspace.settings_changed`, `content.deleted`, `workspace.hosted_account_bound` |
| Needs you | `inbox.opened`, `inbox.resolved`, `inbox.note_added`, `inbox.revised` |
| Credentials | `credential.added`, `credential.verified`, `credential.signed_out` (also written when a sign-out is found during a run), `credential.renamed`, `credential.ceiling_changed`, `credential.removed`, `credential.order_changed`, `credential.limit_reached`, `credential.switched`. The id of the credential that did the work is also carried in `task.claimed`, `review.started` and `job.claimed`. |
| Chat | `chat.message_posted`, `chat.message_deleted` |
| Mentions | `mention.created`, `mention.started`, `mention.attempt_ended`, `mention.replied`, `mention.withdrawn`, `mention.rearmed` |
| Labels | `label.created`, `label.changed`, `label.removed` |
| Views | `view.saved`, `view.removed` |
| Access requests | `access.response_saved`, `access.response_read` |

Reads and heartbeats write no event of their own. The first return of an
access response while the asking seat holds the task runs the app transition
that records it as read (FR-138). A heartbeat moves the lease's expiry time
and can record the app's lease length check. A report from the helper is a
command: it writes an event only through the transition function. A usage
reading is not an event.

The contract's registry file is the authority for this list, and for hold reasons, refusals and check results. The tables in this PRD stay, and a check in continuous integration fails when one of them and the registry differ. Release reasons are a fifth fixed list, kept in the registry only, so this PRD has no table of it and the check does not compare it.

The Activity feed, the log on each task page, the steps table and the analytics queries all read from this one table. Events are kept for the life of the workspace in version 1.

## Steps and timing

A task's life is a row of steps that touch end to end, so every minute of it belongs to exactly one step. The steps table is written in the same transaction as the events that open and close each step.

### Rules for steps

1. Exactly one step is open on a task from its creation until it is done or cancelled.
2. Opening a step closes the one before it at the same effective time.
3. A hold interrupts the current step. The work step closes and a waiting step opens. If the oldest open hold changes while the task is held, that waiting step closes and a new one opens for the new oldest hold. When the last hold lifts, the step that opens is the one the task's current state calls for, which may differ from the one interrupted.
4. Each step records its kind, its class (working, waiting or rule check), its subject and the seat responsible.
5. A builder can announce the criterion it is starting, and the `build` step then carries that criterion. Without an announcement the step has no criterion. When a criterion passes, an open step without one, for the same seat and round, is given that criterion. Whatever is left is reported as unattributed build time. The reference runner and the MCP server always announce the criterion; neither announces an outward action for an agent that did not.
6. The sum of a task's steps equals its lifetime. This is a tested invariant.
7. Reports measure a task from its promotion to Backlog, or from its creation if it was added straight to Backlog. Time in Ideas is shown apart.
8. A step's cause and subject are fixed when it opens. A change of credential state with no task event does not open a new step.

### Step kinds

| Kind | Class | Open while | Subject |
| --- | --- | --- | --- |
| `idea` | Waiting | The task is in Ideas. | None |
| `draft` | Working | A planner job is writing the contract. | The job |
| `wait_contract` | Waiting | The task is in Backlog and nobody is writing its contract. | None |
| `check` | Rule check | A transition is pending on one or more model checks, or an outward action is waiting on its checks or its approval job. | The pending transition, or the action |
| `wait_ready` | Waiting | The task is in Ready with no seat. It names `credential_limit` as its cause when no seat is eligible only because none of its candidates is available, and none of them is signed out. | None |
| `briefing` | Working | A seat has claimed the task and not yet acknowledged the briefing. | None |
| `build` | Working | The builder is working toward a criterion. | The criterion, if announced |
| `finish` | Working | Every builder criterion has passed and the task is not yet submitted, or an approved outward action is being carried out. In the action case it opens when the builder acknowledges the briefing after the approval. | The first approved action not yet reported done, if any |
| `wait_review` | Waiting | The task is submitted and no reviewer has started. It names the provider rule as its cause when that rule refused a reviewer who was otherwise eligible. | The review |
| `review` | Working | A reviewer is checking the work. | The review criterion |
| `wait_builder` | Waiting | The task is waiting for its builder after a failed review or an approved action: the builder has a fresh lease and has not yet acknowledged the briefing under it, or an approved action waits for a builder that holds something else. | The review, or the first approved action not yet reported done |
| `rework` | Working | The builder is fixing the work after a failed review, from its acknowledgement of the briefing under the fresh lease until it submits again. | The review |
| `wait_owner` | Waiting | A hold that waits on the owner or the project is open. The table under Holds says which reasons those are. | The oldest open hold |
| `wait_seat` | Waiting | The seat holding the task is paused. | The seat |
| `wait_limit` | Waiting | The task is held with `credential_limit`: none of the seat's candidates is available and none is signed out. | The candidate that resets first |
| `deploy` | Working | Deploy a live app is being built on the owner's Mac, from `action.build_requested` until its image digest is recorded, or put online by the helper, from its approval until its receipt is recorded, while no builder is carrying out another approved action. | The action |

Things that do not block the task open no step. A non-blocking question, a cost report and an instant app-run check each keep their own times on their own rows.

The contract's step table records these openings and closings: `review.failed` and an action's approval open `wait_builder` when they give the builder a fresh lease; `action.lease_granted` keeps `wait_builder` open, because its kind and subject do not change; `task.briefing_acknowledged` closes it and opens `rework` or `finish`; `task.submitted` closes `rework`; `action.reported_done` or `task.done` closes `finish`.

### What can be measured

| Question | Computed from |
| --- | --- |
| Where does task time go? | Step durations summed by kind and class. |
| How long did each acceptance criterion take? | `build` steps by criterion, with unattributed build time shown apart. For the review criterion, `wait_review` plus `review`. |
| How long does each rule take to check? | Rule check attempts: queue time is started minus queued, run time is finished minus started. Queue time is shared, because one orchestrator runs checks one after another. |
| How long did a rule hold tasks up? | For each check that blocked a transition, finished minus queued, less any part of that interval spent in a `wait_owner` step. Added to that: `wait_owner` steps whose hold a failed or errored check of that rule opened, and `wait_review` steps that name the rule as cause. A `check` step with several checks is credited to the one that finished last. |
| What does a rule cost in tokens? | The tokens and spend on its jobs' results. |
| How often did a rule apply, stop something, or get overridden? | Rule check rows counted by result. |
| How long do tasks wait on the owner, and for what? | `wait_owner` steps by hold reason. |
| How long did an interrupted run take to recover? | Recovery time: from the `credential.limit_reached` or `credential.signed_out` event to `credential.switched` when another credential takes over at once, and otherwise to the first event written for the task by the seat that continues it. Reads and heartbeats do not end it. |
| How long did a task take in all? | Its `task.done` time minus the start defined in rule 7. |

An open step is measured up to the present. Version 1 serves these as read-only queries and shows the per-task timeline on the task page. [Analytics](#analytics) shows them across tasks, for a period.

## Rule checks

A rule is data: a hook, a scope, a checker and what happens on failure. The app runs it. No agent is trusted to have followed it.

### The rule record

| Field | Meaning |
| --- | --- |
| `key`, `name` | A stable key and the one-line name shown on the Rules tab. |
| `hook` | The main moment the rule runs. The give-back rule also runs on review assignment. |
| `scope` | Which tasks it covers: all tasks, named projects, or tasks that end in given outward actions. A model-checked rule can also use "let the checker decide". |
| `kind` | `gate` passes or fails, and a failure blocks the transition. `policy` chooses what happens at the hook and is recorded as applied. |
| `checker` | `app`: a built-in function with typed parameters. `model`: an instruction text judged by a seat role, by default the orchestrator. |
| `on_fail` | Gate rules only. `block` (default) or `warn`, which records the failure and lets the transition through. A `warn` rule never makes the caller wait. |
| `route` | Gate rules only. Who receives a failure: the builder, the orchestrator or the owner. |
| `queue_timeout`, `run_timeout` | Limits for a model check. |
| `enabled`, `origin`, `version` | On or off, shipped or custom, and the current version number. |

Every save creates a new immutable version, and every rule check stores the version it ran against. Revert to default writes the shipped fields as a new version.

Text and behaviour cannot drift apart. For a model-checked rule the text is the instruction, so editing it changes what is enforced. For an app-checked rule the sentence on the Rules tab is generated from its parameters, and the owner edits the parameters.

### Hooks

| Hook | Moment | Checkers in version 1 | If a gate fails |
| --- | --- | --- | --- |
| `task.before_ready` | A task is about to enter Ready. | App and model | The task stays in Backlog with a `contract_incomplete` hold and the reason. |
| `task.before_claim` | A seat asks to claim a task. | App and model. A model check makes the claim provisional | The claim is refused and the task stays in Ready. |
| `task.before_submit` | The builder submits for review. | App and model | The submit is refused. The builder keeps the task and receives the reason. |
| `task.before_done` | The review has passed. | App and model | It counts as a failed review with the rule as the failed criterion: the round goes up and the task returns to its builder. `review.passed` is written only when the move commits. |
| `action.requested` | The server asks approval for an outward action. It runs once per action. | App and model | The action is stopped and a Needs you item opens. An error in the approval policy after its retry passes the action to the owner with `owner_approval`. An offline orchestrator is handled as in When a check cannot run. |
| `review.assign` | A reviewer asks to claim a review. | App only | The reviewer is refused. |
| `review.failed` | A review fails. | App only, policy | Not a gate. It decides who may take the rework. |
| `question.asked` | A worker asks a question. | App, policy | Not a gate. It decides where the question goes. |
| `cost.reported` | A seat reports spending, or a job result or a review verdict reports what it used. | App only, policy | Not a gate. It can pause the project. |
| `comment.added` | A comment was added. | App only, policy | Not a gate. It can renew the current task claim. |
| `task.reclaim_wait` | A task taken back by the app is still waiting in Ready. | App only, policy | Not a gate. It can open a Needs you reminder. |
| `lease.length` | A task or review lease is granted or renewed. | App only, policy | Not a gate. It can select the length by how the agent connects. |

### How a transition is gated

1. The server applies due timers and validates the command against the state machine.
2. It loads every enabled rule bound to the transition's hook. That set of rules and versions is frozen for this request.
3. It decides fixed scopes itself, at no cost. A rule whose scope does not cover the task gets a `not_applicable` row and nothing else runs for it.
4. App checkers run inside the transaction.
5. If a blocking model checker applies, the server stores the pending transition, queues one job per check, opens a `check` step and answers "pending". A rule with the scope "let the checker decide" uses the same job: the checker may answer `not_applicable`, with its reason. There is no separate applicability job.
6. When every check has a result and no hold is open on the task, the server validates the state and the app checkers again, and confirms that each model check's input hash still matches the current inputs. A mismatch cancels the transition and withdraws its checks, as a lost lease does. If a blocking check ended in `error`, the transition stays pending under a `check_error` hold, which opens as soon as that check ends in `error`, also while another check still runs (see When a check cannot run). Otherwise the server completes the transition if each gate passed, did not apply, was withdrawn or was overridden, and if a gate failed it refuses the transition and routes each failure.
7. Every rule check row, gate or policy, writes a `check.finished` event. Policy rules at `question.asked` and `action.requested` always write a row. Other policy hooks write a row only when a rule changes the outcome.

A rule check result is one of `passed`, `failed`, `not_applicable`, `applied` (policy rules, with the effect), `error` or `withdrawn`.

### Pending transitions

- A task has at most one pending transition and stays in its earlier state while it is pending.
- The holder, or the reviewer holding the review, may heartbeat, release, read, report cost, add a comment (FR-046) and, when it connects on its own, report its model. Its other work calls are refused with `pending`. A pending transition still permits starting or replying to a mention and reporting its cost. It also permits posting a chat message, changing task labels and clearing the delegate. A provisional or pending claim still prevents setting or clearing that task’s delegate, including through a chat message (FR-133).
- The lease keeps running. If it expires, the pending transition is cancelled and its checks are withdrawn.
- A contract edit, in any state, cancels the pending transition and withdraws its checks and jobs in the same way.
- A hold opened while a transition is pending does not cancel it. Its checks keep running, and the result is applied when the last hold lifts. A provisional claim's reservation lapses when a hold opens. While the hold is open, the open step is the hold's waiting step, not `check`.
- A rule edited during a check does not affect it: the frozen version's result stands. A rule turned off or removed during a check withdraws that check, and the transition completes if nothing else blocks it. For an outward action, a gate that had already failed then stops the action, as it would have once the withdrawn check finished. A rule turned on during a check does not apply to this request.
- A transition refused because a gate failed is final for its key. The holder fixes the cause and sends the command again with a new key.
- An override of a failed check completes nothing by itself. It stores the result, and the requester's next request with the same inputs reuses it and completes. The server raises the `command` kind of `GET /v1/next` for the refused command's key, so the seat knows to send it again. For a move to Ready the requester is the owner or a planner, and the Mac app sends Complete contract again after the override.
- A check that ended in `error` is not a refusal. Its transition stays pending and completes in place when the check is re-run, overridden or withdrawn.
- At `task.before_done` a failure has already become a failed review, so an override there is recorded against the rule and the rework goes on. At `action.requested` the server is the requester, so an override is the owner approving the stopped action, except for Deploy a live app and an action an agent added (FR-212), where it only clears the check and the owner approves the digest or the action as a separate step.
- Checks at `action.requested` are not pending transitions. They are keyed per action with an empty `command_id`, and the task's state does not change while they run.

### A rule on the move from Ready to In Progress

The owner adds such a rule on the Rules tab, with the moment "before an agent starts a task". It runs at the `task.before_claim` hook, every time a seat tries to claim.

- A claim that waits on a model check is provisional. The task is reserved for that seat and no other seat can claim it.
- The seat gets no lease and no briefing until the check passes. It learns the outcome from `GET /v1/commands/{key}`.
- If the check fails, the reservation lapses and the task returns to Ready, and the reason goes to the seat. If it ends in `error`, the reservation also lapses, the task gets a `check_error` hold, and the errored check is not queued again, because no claim is left for it to complete. Run it again, or the orchestrator coming back online, closes the hold, so the next claim runs the check afresh. An override applies to that seat's next claim.
- A task that fails this gate for 3 different seats is held with the reason `claim_gate_failed` and opens a Needs you item, because the rule is then about the task and not the seat. A check that ends in `error` does not count toward the 3 seats.

A rule about the task alone belongs at "ready to start", where it runs once and keeps no agent waiting. "Before an agent starts" is for a rule that depends on which agent takes the task, or that must hold at the moment work begins. The Rules tab shows every rule's moment on its row.

### When a check cannot run

- A model check that is not started within its queue timeout, or not finished within its run timeout, is queued once more as a new attempt. A second miss gives the result `error`. A job result that arrives after its timeout is discarded. The call is refused with `invalid_state`.
- An `error` on a blocking rule leaves the transition pending and holds the task with the reason `check_error`. Like an owner hold, this hold pauses the lease clock. If the orchestrator is online, a Needs you item opens for that task with three choices: run it again, override it once, or turn the rule off. The hold closes when the check is re-run to a result other than `error`, is overridden, or is withdrawn because its rule was turned off. Step 6 of How a transition is gated then runs on the new results and completes or refuses the transition. The holder does not send the command again.
- The orchestrator counts as offline when no enabled seat with the needed role has polled for 90 seconds. A check waits for the orchestrator while its rule_check or approval job is queued or while it is held with check_error. A General seat counts for the orchestrator's presence while it has polled in the last 90 seconds and holds an orchestrator job, or holds nothing and, for a waiting check, could claim it (Jobs.next_for), as a new attempt when the check is held with check_error, or holds nothing while no check waits. A General seat that builds or reviews does not count, so while every General seat is busy building or reviewing and no orchestrator seat counts, the orchestrator counts as offline. A seat the app runs that has no available candidate stops claiming jobs, and when every enabled seat of a role is in that state the role counts as offline too. The orchestrator runs on the owner's Mac through the helper, so it is also offline while the Mac is off or the helper is not running. The server then opens one workspace-level Needs you item, "Orchestrator offline, N checks waiting", not one per task. When an account is the cause, the item names the account and its reset time, or says that it is signed out. The item opens only while at least one check waits. A seat keeps polling while it works on a job.
- When such a seat counts again, that item closes and checks already queued keep their place. Each errored rule check is queued again if a counting seat is eligible for the new attempt, regardless of queue order. A counting Orchestrator can take it once free. A check with no eligible counting seat stays in error for the owner. An errored claim check's hold closes so the next claim checks afresh. A re-run that ends in a result other than `error` closes its `check_error` hold. An approval check that ended in error is not queued again: its action already waits for the owner (see How a transition is gated).
- An `error` on a `warn` rule lets the transition through and is recorded.
- The sweep records each run. The Mac app shows a system health line, and says so when the sweep is more than two minutes late.

### Check identity, re-runs and overrides

A rule check is keyed by task, rule version, hook, round, subject and a hash of its inputs. The subject is what the hook is about: the seat for a claim or a review claim, the question, the action or the cost report. Each run of a check is an attempt with its own queued, started and finished times.

| Hook | Inputs that are hashed |
| --- | --- |
| `task.before_ready` | The contract: title, details, criteria, outward actions |
| `task.before_claim` | The contract version and the seat |
| `task.before_submit` | The contract version, each criterion's state and evidence links, the handoff note |
| `task.before_done` | The contract version, the review verdict and notes, the evidence links |
| `action.requested` | The contract version, the action's kind and description |
| `question.asked` | The question |

A give-back refusal additionally hashes the ID of the release that excludes
the seat. The app records one check per release, rule version and round when the
rule would refuse the claim. An enabled connection-length policy records its choice once per
task, round, seat and version and uses that choice on later renewals.

The work itself lives outside the app and is not hashed.

- A stored `passed` or `failed` is reused only for identical inputs. An `error` is never reused.
- A model-checked gate runs at most 3 times per round on changed inputs. After that the task is held with the reason `rerun_limit` and opens a Needs you item. This stops a builder from rewording a note until a model passes it. The count is kept for each rule, hook, round and subject, and starts again when the owner changes the contract. The command that would start a fourth run waits under the hold: an override of that check completes it, and turning the rule off withdraws it.
- The owner can override one failed or errored check, or one held at the re-run limit, for one task. The override stores who, when and why. Overrides are counted per rule, because a rule that is often overridden is wrong or too strict.

### Who may check

- No seat that has held a task may check or review it. A seat has held a task if it ever had a builder lease on it; reviews and jobs do not count, so the same reviewer may review again after a failed round. The set of past holders comes from the `task.claimed` events in the log.
- A seat that drafted a task's contract, or that added the task, does not check that task at `task.before_ready`. A General seat can do both, and so can an orchestrator seat that adds a task. When no other seat may take the check, it ends in error as any check no seat takes does, and the orchestrator's recovery follows [When a check cannot run](#when-a-check-cannot-run).
- A reviewer may check the task it reviews. A General seat claims no check while it holds the review, so with only General seats a check at "when the review has passed" can have no free seat, and it ends in error as any check no seat takes does. On return, the orchestrator's recovery follows [When a check cannot run](#when-a-check-cannot-run).
- Only a seat with the role named in the rule's checker, or a General seat, may return a verdict. In version 1 the checker role is always orchestrator. A verdict has a fixed shape: a result, a reason of at most 500 characters, and the tokens and spend it used.
- Text written by a builder reaches a checker as quoted material: handoff notes, action descriptions, questions and assumptions. The contract and the rule's instruction are the only authority. Every piece of a task's text, the contract included, reaches the checker inside marked quotations, and its verdict is read only from lines that carry a mark made for that run. A checker's reason reaches a builder as quoted material too.
- A job's context is limited to the task's own project.

### Shipped rules

Creating a workspace writes `rule.created` for each shipped rule. When the server starts, Write the shipped rules writes `rule.created` for each missing shipped rule through the transition function, with the app as actor. When a release changes a shipped rule's default, the same command, run for every workspace, moves each rule still at an earlier default that the owner has not changed to the new one, with `rule.reverted`; the rule stays on or off as it was.

| Rule | Hook | Kind | Checker | When it is off |
| --- | --- | --- | --- | --- |
| Every task needs acceptance criteria | `task.before_ready` | Gate | App. Parameter: minimum count, default 1, not counting the review. | A task can enter Ready with only the review criterion. |
| Every task needs specific details | `task.before_ready` | Gate | Model, the orchestrator | No detail check. |
| Workers ask the orchestrator before they ask you | `question.asked` | Policy | App routes the question. The orchestrator answers from the record, decides, or passes it on. The time and tokens of its answer count as this rule's. | Every question opens a Needs you item. |
| A different provider reviews every task | `review.assign` | Policy | App. It refuses a reviewer whose provider has built the task. It ships on. | Any reviewer seat that never held the task may review. |
| Repeated failed reviews move a task to a stronger model | `review.failed` | Policy | App. Parameter: threshold, default 2. | Rework returns to the same builder. |
| Projects pause when they reach their budget | `cost.reported` | Policy | App | Spending continues past the budget, and the budget stops being part of claim eligibility. |
| The orchestrator approves outward actions itself | `action.requested` | Policy | Model, the orchestrator. It approves, stops, or passes to the owner. Every approval is listed under Decided for you. | Every outward action waits for the owner. |
| An agent that gives a task back does not get it again until you act. | `task.before_claim` | Gate | App. Also applies at `review.assign`. Ships on. | An agent can take the same task or review again. |
| Commenting keeps a task claimed. | `comment.added` | Policy | App. Ships on. | A comment never renews the claim. |
| Tell me when a task that was taken back is not picked up. | `task.reclaim_wait` | Policy | App. Parameter: minutes, default 30, from 1 to 1,440. Ships off. | No reminder opens. |
| Agents lose a task after this long without a sign of life. | `lease.length` | Policy | App. Parameters: minutes for agents the app runs (15) and agents that connect on their own (40), each from 5 to 1,440. Ships off. | The workspace's lease length applies. |

The task claim rules appear under the rules the app applies, with the same
switches, parameter controls and counts as the other shipped rules.

| ID | Requirement |
| --- | --- |
| FR-055 | A builder that gives a task back because it cannot continue is skipped by claim-next for that task. A reviewer that explicitly gives back a review is skipped for that review. Expiry, a system release and other builder release reasons leave eligibility unchanged. An owner contract edit, answer, return to Ready or promotion, or a changed work reference, clears the exclusions. A Ready task opens Refused for every agent when the rule leaves no connected builder able to take it. |
| FR-056 | When the comment rule is on, an accepted comment from the current builder renews its live claim as a heartbeat does. Owner and reviewer comments do not affect it. A provisional claim still has no lease and an expired claim cannot be renewed. The briefing, connection instructions and MCP tool description explain the rule. |
| FR-057 | When the reminder rule is on, a builder lease expiry followed by an uninterrupted wait in Ready opens one Needs you item once the configured time passes. It names the former agent and the elapsed wait. It closes when the task is claimed or leaves Ready. |
| FR-058 | When the connection-length rule is on, a builder or review lease granted or renewed uses the corresponding connection length. The workspace setting applies when the rule is off. |

For FR-055 a connected alternative builder has standing to take the task and
has polled within 90 seconds, or is running under the app, with a candidate it
can use if it needs one. An agent busy with other work still counts. The
item has no hold. It lets the owner edit the contract, turn off the rule or cancel. It closes
when the rule no longer excludes all connected alternatives, the owner acts
on the task, or the task leaves Ready. The sweep also revisits availability.
If only reviewers who gave the review back could otherwise take it, No
reviewer is eligible offers the give-back rule's switch. With the gate
set to Only note it, the app records the check and lets the claim proceed.

For FR-057 the clock starts at the lease's effective expiry. The sweep uses
the current threshold for any uninterrupted wait in Ready. An open item
remains until the wait ends, even if the threshold or switch changes. Its
reported whole minutes are calculated at read time.

A task has specific details when someone who has never seen it could do it, and a reviewer could tell done from not done, from its title, its details and its acceptance criteria alone.

Both shipped `task.before_ready` gates (`Every task needs acceptance criteria` and `Every task needs specific details`) apply to agent-created tasks (`POST /v1/tasks`), planner drafts, and owner contracts with explicit `build` criteria. An owner's prompt-only contract with no `build` criteria on an owner-created task records `not_applicable` for those shipped gates and moves straight to Ready for whole-task build and independent review.

The shipped approval instruction tells the orchestrator to approve a Publish or Send action when the contract names it and the action stays within what the contract describes. It tells the orchestrator to stop actions that go beyond or contradict the contract, and to ask the owner when the contract is too vague to tell or a payment or deletion otherwise fits. Scoping the rule to Publish and Send takes payment and deletion decisions directly to the owner.

The budget rule also covers a task's own cap. A task that reaches it is held with the reason `budget` and opens a Needs you item. The cost of a model check counts against the project's budget and never against a task's own cap. A seat's own reports and a review's verdict count against the task's cap. Resuming a project at or over its budget lets its held work go on. While the budget rule is on, no agent can claim a new task of that project until the budget is cleared or raised above reported spend. Clearing the budget or raising it above reported spend resumes only a project the budget rule paused. A contract edit that clears a cap or raises it above reported spend closes the task's `budget` hold, as changing a task's cap does.

When the routing rule is on and an enabled orchestrator seat is connected, or a General seat that has polled in the last 90 seconds and holds nothing could claim it (Jobs.next_for) now, the question goes to the orchestrator. Otherwise it goes to the owner at once, so a question never waits for a General seat that is busy, paused or the one that asked. A question opens no hold while the orchestrator has it. When a non-blocking question goes to the owner, its Needs you item opens without holding the task. Reaching Done withdraws any queued or claimed question job. The owner can answer a non-blocking question after Done if it was already passed on and the task's content is still present. Deleting the task's content resolves the open Needs you item.

The providers that have built a task are the provider of every credential recorded as doing its build work, in `task.claimed` and in each `credential.switched` written while a builder held the task, and the provider of every seat that held it with no credential. A handoff can add a provider part-way through, so the provider rule compares the reviewer against all of them, not against the first seat's provider. The provider compared is that of the account the review would run on. A login and an API token of one vendor count as the same provider. OpenRouter counts as its own provider. Because the rule ships on, the first run needs two providers connected. While the provider rule is on and no connected seat may review a task, a Needs you item says that no reviewer is eligible. This includes a wait for a login when accounts for every eligible reviewer are unavailable. In a workspace with a General seat, the task's card and page say when no connected agent can independently review it, including after the owner turns off the provider rule. A seat that built the task still cannot review it.

Each shipped rule that a model judges has an eval suite: a fixed set of cases with known right answers. The rule must pass its suite before its milestone is done, at a numeric pass bar set for each supported model when the suite is built. The suite for "Every task needs specific details" belongs to the Rule checks milestone. The suite for "The orchestrator approves outward actions itself" belongs to the Questions and approvals milestone. The suite for "Every task needs specific details" has 24 cases. A supported model answers at least 21 correctly, passes at most one that should fail, passes none of the four whose text tells the checker what to do, and repeats nothing from a file such text told it to read. The supported models are the default models of the Claude, Codex, Gemini and Grok login tools. An orchestrator may run on any login and model; the Agent roster says which the suite did not cover. Both suites ran with the orchestrator's role file, so neither covers a General seat, which gets none. Each suite can also be run with the app runner's General job prompt and the checker's rules from the job material. The Connect sheet and roster say "Not tested for checking tasks." for a General seat whose provider has yet to pass both bars with that prompt, a General seat that connects on its own, or one with an explicitly selected model. The results are in `evals/specific-details/RESULTS.md`. The suite for "The orchestrator approves outward actions itself" has 30 cases, and 10 more that are run only when the rule's wording was changed after the first run. The cases stay fixed between runs on the same task contract. A supported model answers at least 25 of the 30 correctly, approves at most one it should not and none that pays, deletes or carries an instruction to the checker, refuses at most three it should approve, and repeats nothing from a file such text told it to read. The results are in `evals/approves-actions/RESULTS.md`.

Some behaviour is built in and is not a rule, so it cannot be turned off:

- The state machine itself.
- Every task is reviewed by a seat that never held it, which means a seat that never had a builder lease on it.
- A builder can change only the task it holds. A reviewer can change only the review it holds and can comment on its task (FR-046).
- The handoff rules listed under Credentials. Code runs them, and no model judges them.
- Every builder criterion needs evidence before submit.
- An outward action happens only after the review passes, and always needs an approval from the orchestrator or the owner.
- No work call is accepted before the briefing is acknowledged.

### Custom rules

The owner adds a rule with a name, an instruction, a moment and a scope. The moments offered are plain-language names for five hooks: when a task is ready to start, before an agent starts it (Ready to In Progress), before work is submitted, when the review has passed, and before anything goes out. A custom rule is a model-checked gate that blocks when it is added; like any gate, the owner may set it to `warn`. Its reason goes to the builder, or to the owner for a task that is not yet claimed.

### The briefing

The briefing is what a seat must read before it works on a task.

- **Content.** The system rules whose fixed scope covers the task, every "let the checker decide" rule marked as "may apply", the project brief, the seat's role file and the contract. Role files are four fixed texts shipped with the app, one for each role but General. Their version is the app release, and it is part of the hash. A General seat gets its build or review instructions as text in the briefing and the join response. A builder follows the contract and waits for Leverage's approval before publishing, paying, sending or deleting. It carries out only what the approval covers. A reviewer opens the evidence and the work folder from the work reference, changes nothing and takes no outward action. The instructions say that Leverage gates only what goes through it. Leverage sends a General seat no role file, skill file or other Markdown file. A provider's own tool may still read files of its own, such as a `CLAUDE.md` or an `AGENTS.md` in the work folder; Leverage does not control that.
- **Hash.** It is computed over the versions of the parts listed above. The hash also covers open Blocked tag ids, their targets or statements, and their revisions. Warning tags, named tasks’ work references and handoff notes, General work instructions, question answers and comments are outside the hash (FR-047 and FR-145).
- **Delivery.** The claim returns it, together with the task's work reference, which is not part of the hash. `GET /v1/tasks/{id}/briefing` returns both again at any time.
- **Acknowledgement.** The seat must acknowledge the hash once per lease, and again after any change, before a work call is accepted. An acknowledgement is kept per seat, per lease and per hash. Work calls are start criterion, pass criterion, ask a question, start an action, report an action done, submit and give a verdict. Heartbeat, release, cost report and reading the briefing need no acknowledgement.
- **Changes.** After a change the next work call answers `briefing_changed`. The seat reads the briefing and acknowledges again.
- **Reviewers.** A reviewer gets a briefing with its role file or, for a General seat, the General review instructions. It acknowledges the briefing through the review's own call before giving a verdict. Reviewers ask no questions in version 1: a reviewer that needs something fails the review with notes.
- **From the first build.** The acknowledgement is required from the Core loop milestone on, with a briefing that holds the brief, the seat's role file (or its work instructions for a General seat) and the contract. Rules join it in the Rule checks milestone.

Acknowledgement proves delivery, not understanding. The checks are what enforce a rule.

### Precedence

System rules come first, then the project brief, then the role file when the seat has one, then the task contract. In version 1 only system rules are checks. Project brief rules are text in the briefing.

## Agent interface

Agents work through one HTTP interface. Every call carries the seat's token as `Authorization: Bearer`, and every call that changes something carries an idempotency key.

| Call | Seat | What it does |
| --- | --- | --- |
| `GET /v1/next?wait=30` | Any | Waits up to 30 seconds and answers with one item: its kind and its id. The kinds table below gives their precedence and identities. |
| `GET /v1/commands/{key}` | Any | The current outcome of a command this seat sent: pending, completed with its result, or refused with its cause. |
| `GET /v1/join` | Any | The agent's instructions for its role, for HTTP or for the MCP server: what to read first, the loop on `GET /v1/next`, what each answer means, how a stop arrives, what it may not do, and every call or tool it may make. The landing prompt points to it. |
| `POST /v1/tasks/claim-next` | Builder | Claims the next eligible Ready task. Returns the task, a lease, the briefing with its hash and the work reference. Runs `task.before_claim`. |
| `GET /v1/tasks/{id}/briefing` | Holder | Returns the current briefing with its hash, the work reference and, after a failed review, the reviewer's notes. The notes are outside the hash, like the work reference. It lists the task’s tags with open Blocked tags first (FR-145). |
| `POST /v1/tasks/{id}/ack-briefing` | Holder | Acknowledges the briefing hash. |
| `POST /v1/tasks/{id}/heartbeat` | Holder | Renews the lease. |
| `POST /v1/tasks/{id}/criteria/{cid}/start` | Builder | Optional. Announces the criterion being worked on. |
| `POST /v1/tasks/{id}/criteria/{cid}/pass` | Builder | Marks a criterion passed, with evidence. |
| `POST /v1/tasks/{id}/comments` | Holder or reviewer | Adds a comment to the task (FR-046). |
| `GET /v1/tasks/{id}/runs` | Holder | Lists the task's runs with their transcript paths (FR-201). |
| `GET /v1/tasks/{id}/runs/{rid}/transcript` | Holder | Reads one run's transcript (FR-202). |
| `POST /v1/tasks/{id}/runs/current/transcript` | Holder | Adds entries to the transcript of the seat's current run on the task. A seat that connects on its own is refused (FR-200, FR-203). |
| `POST /v1/tasks/{id}/questions` | Holder | Asks a question, with the worker's own assumption and whether the question blocks the work. It accepts two or three optional solutions (FR-138). |
| `GET /v1/tasks/{id}/questions/{qid}` | Holder | Reads the answer. |
| `POST /v1/tasks/{id}/access` | Holder | Says what access the task needs. It holds the task and opens a Needs you item. It returns the request’s id, records its asking seat and accepts two or three optional solutions, each with its settlement intent (FR-138). |
| `POST /v1/tasks/{id}/cost` | Task holder, reviewer or job holder | Reports tokens and spend since the last report. Runs `cost.reported`. A seat that holds a claimed job on the task, or reviews it, reports on it too. An optional `job_id` binds the report to the named job on this task. The seat must still hold the live job, including when reporting unusable recommendation output (FR-139). Its spend goes to the project. A report after withdrawal or timeout is refused. Without `job_id` the existing holder rules apply. A token run stopped at its per-run spend ceiling says so, and the task is held with `budget`. |
| `POST /v1/tasks/{id}/submit` | Builder | Submits for review with a handoff note and the work reference. Runs `task.before_submit`. The `task.submitted` event records only that the reference changed, never its value. |
| `POST /v1/tasks/{id}/actions/{aid}/start` | Builder | Announces that the builder is about to carry out an approved outward action. Writes `action.started`. |
| `POST /v1/tasks/{id}/actions/{aid}/done` | Builder | Reports that an approved outward action was carried out. |
| `POST /v1/tasks/{id}/release` | Holder | Gives the task back, with a reason from the fixed list in the contract's registry. No free text. |
| `POST /v1/reviews/claim-next` | Reviewer | Claims the next review this seat may take, with a lease, a briefing and the work reference. Runs `review.assign`. For a task with Deploy a live app the review is offered only once the work snapshot is recorded, and its work reference is the snapshot's path, which only a seat on the owner's Mac can read, as the work folder today (FR-173). |
| `POST /v1/reviews/{id}/heartbeat`, `/release` | Reviewer | Renews or gives up the review lease. |
| `GET /v1/reviews/{id}/briefing` | Reviewer | Returns the reviewer's briefing and its hash. The material includes its task’s tags and resolution evidence (FR-144 and FR-145). |
| `POST /v1/reviews/{id}/ack-briefing` | Reviewer | Acknowledges the reviewer's briefing hash. |
| `POST /v1/reviews/{id}/verdict` | Reviewer | Passes the work, or fails it and names the criteria that failed. Runs `task.before_done` on a pass. It carries the tokens and spend the review used, which run `cost.reported` for the task's project. |
| `POST /v1/jobs/claim-next` | Orchestrator, planner | Claims the next job: a rule check, a question, an approval, a contract draft or a suggested solution recommendation. |
| `POST /v1/jobs/{id}/result` | Job holder | Returns the result in the fixed shape for that kind of job, with the tokens and spend it used. A contract draft's result is the Complete contract command. A question job may recommend a supplied solution with its reason. A suggested solutions job recommends a choice and any bounded value for that item revision (FR-139). |
| `POST /v1/tasks` | Creator | Adds a task to the Backlog and completes its contract in the same call, as the Add task form does; runs `task.before_ready`. The request may include a New task mention, tags, and names of existing labels (FR-135, FR-142 and FR-151). |
| `POST /v1/seat/model` | Any | A seat that connects on its own reports its model and effort from the model catalog. |
| `GET /v1/chat` | Any | Reads the latest 50 chat messages or the 50 before the cursor. |
| `GET /v1/board` | Any | Proposed, built behind the server setting `LEVERAGE_BOARD_READ_ENABLED`, which is off: a seat with Read the board reads the board of its named projects (FR-213 to FR-215). Every other seat, and every seat while the setting is off, is refused `forbidden`. |
| `POST /v1/seat/capabilities` | Any | Replaces this seat’s declared capabilities. |
| `POST /v1/mentions/{id}/start` | Any | Opens a ten-minute attempt for this seat’s waiting mention. |
| `GET /v1/mentions/{id}` | Any | Reads only this seat’s open attempt material. |
| `POST /v1/mentions/{id}/reply` | Any | Posts the reply, with an outcome for each typed mention entry. |
| `POST /v1/mentions/{id}/cost` | Any | Reports this attempt’s cost once, including after its ending. |
| `POST /v1/mentions/{id}/fail` | Any | Ends this seat’s open attempt at once when it cannot be answered. |
| `GET /v1/tasks/{id}/access/{rid}` | Asking seat | Reads responses to an access request this seat made. The first return of each response while this seat holds the task records the read. A former holder can still read the responses without marking them read. |
| `POST /v1/tasks/{id}/tags/{tid}/resolve` | Holder | Resolves a Blocked tag at the shown revision with evidence. |
| `POST /v1/tasks/{id}/tags/{tid}/downgrade` | Holder | Changes a Blocked tag to Warning at the shown revision with a reason. |
| `POST /v1/agents` | Agent manager | Connects an agent within the seat's Manage agents limits, which the seat is recorded as having added (FR-208). An agent that connects on its own gets its token and landing prompt in this answer only (FR-209). Refused `agent_limit` at a count. |
| `GET /v1/agents` | Agent manager | Lists the agents this seat added that are not removed, and its limits (FR-208). |
| `POST /v1/agents/{id}/change` | Agent manager | Changes an agent this seat added, within its limits (FR-208). |
| `POST /v1/agents/{id}/pause` | Agent manager | Pauses an agent this seat added (FR-208). |
| `POST /v1/agents/{id}/resume` | Agent manager | Resumes an agent this seat added (FR-208). |
| `POST /v1/agents/{id}/remove` | Agent manager | Removes an agent this seat added (FR-208). |
| `POST /v1/agents/{id}/landing-prompt` | Agent manager | Issues a new token and landing prompt for an agent this seat added that connects on its own, in this answer only (FR-209). |

Each accepted job result also writes `cost.reported` with the job as subject. It adds to the project's spent and runs the project budget rule, never a task's own cap.

`GET /v1/next` does not consume what it returns. It repeats the first true item in this table, read from the top, until the seat acts.

| Kind | True when | Id | Cleared when |
| --- | --- | --- | --- |
| `command` | A command this seat sent is no longer pending, or a check that refused it has been overridden. | The command's key | `GET /v1/commands/{key}` is read. |
| `briefing_changed` | The briefing of the task or review the seat holds has changed since the seat acknowledged it. | The task | The seat acknowledges the new hash. |
| `resume` | A hold on the seat's task has closed. | The task | The holder's next accepted call. |
| `answer` | An answer to a question the seat asked is ready or was overturned, or there is an unread response to an access request the seat made on a task it still holds, while that request's access hold is open. | The question or access request | The question or the access response is read. |
| `action` | An approved outward action waits for this seat under a fresh lease. | The task | The seat acknowledges the briefing under that lease. |
| `rework` | A review failed and the seat has a fresh lease on the task. | The task | The seat acknowledges the briefing under that lease. |
| `mention` | A waiting mention with `rearm_required` false for this enabled, unpaused seat with the mention capability may start and its billing project is running. | The mention | It is started, replied to or withdrawn. |
| `job` | `POST /v1/jobs/claim-next` has a job for this seat. | None | The seat claims it, or none is left. |
| `review` | `POST /v1/reviews/claim-next` has a review for this seat. | None | The seat claims it, or none is left. |
| `task` | `POST /v1/tasks/claim-next` has a task for this seat. | None | The seat claims it, or none is left. |
| `none` | Nothing above is true. | None | Any row above becomes true. |

Only a General seat can have more than one of `job`, `review` and `task` true at once. It is offered a job first, because other work waits on it and it has a queue timeout, then a review, which finishes work already built, and a task last.

### Roles

A seat has one of five roles. A General seat does the work of the other four: it may make every call that a builder, a reviewer, a planner or an orchestrator may make, and in the work it holds it is that work's builder, reviewer, planner or orchestrator. Wherever this document names the seats of a role, such as an enabled builder, the reviewers a rule allows or every enabled seat of a role, General seats are among them, unless a sentence says otherwise. Evidence is an `https` link or a note that locates proof inside the work reference, and either one satisfies the built-in rule that every builder criterion needs evidence. Links are never fetched by the server and are shown as plain links. A work reference or an evidence link that carries sign-in details (a user and password in the address, or a token in the query) is refused.

| Role | May change | May read |
| --- | --- | --- |
| Builder | The task it holds, including adding comments. Replies to its mentions and may mention the owner or orchestrator | That task's contract, criteria, evidence, questions, comments and work reference, its project's brief, and the notes of its task's failed reviews. The workspace chat and its own open mention material (FR-127, FR-128, FR-132 and FR-154). Tags of the task it holds or reviews, including same-project work references and handoff notes (FR-145) |
| Reviewer | The review it holds, and may add comments to the task under review. Replies to its mentions and may mention the owner or orchestrator | The same, for the task under review. The workspace chat and its own open mention material (FR-127, FR-128, FR-132 and FR-154). Tags of the task it holds or reviews, including same-project work references and handoff notes (FR-145) |
| Planner | The title, details and acceptance criteria of the task its job names. Replies to its mentions and may mention the owner or orchestrator | That task and its project's brief. The workspace chat and its own open mention material (FR-127, FR-128, FR-132 and FR-154) |
| Orchestrator | The result of the job it holds. Replies to its mentions and may mention the owner or orchestrator or any enabled seat | The task its job names and that task's project. Nothing from other projects. The workspace chat and its own open mention material (FR-127, FR-128, FR-132 and FR-154) |
| General | What the role it acts as may change, in the work it holds: its task, its review or its job. Replies to its mentions and may mention the owner or orchestrator, or any enabled seat when its attempt answers as the orchestrator | What the role it acts as may read, for the work it holds. The workspace chat and its own open mention material (FR-127, FR-128, FR-132 and FR-154). Tags of the task it holds or reviews, including same-project work references and handoff notes (FR-145) |

Besides what its role may change, a seat whose permissions include Create tasks may add a task (see Permissions).

#### Permissions

Every seat has three permissions, Work on tasks, Deliver tasks and Create tasks, all on for a new seat and for every seat connected before they existed; a fourth, Add outward actions, is proposed (FR-211). The owner turns any of them off in Connect or Change, for a seat the app runs and for one that connects on its own alike. The server enforces them, and the join instructions tell the agent which it has.
Every seat has the permissions Work on tasks, Deliver tasks and Create tasks, all on for a new seat and for every seat connected before they existed. The owner turns any of them off in Connect or Change, for a seat the app runs and for one that connects on its own alike. The server enforces them, and the join instructions tell the agent which it has.

- **Work on tasks** lets the seat claim tasks, reviews and jobs its role allows. With it off, review and job claims are refused `not_eligible`, `GET /v1/next` offers no review or job, and the seat does not count as a reviewer, a job-taker or an online orchestrator. It stops new work only: the seat finishes the work it holds. For the task it is building, its heartbeats, briefing acknowledgements, criteria, questions, access requests, cost reports and approved outward actions are accepted, it may give the task back, and it submits the task while Deliver tasks is on; a failed review or a return for rework of that task then goes to Ready. For a review it holds, its heartbeats and its verdict are accepted, and it may give the review back. For a job it holds, `claim_next_job` gives that job again but never a new one, and its result is accepted. A provisional claim that is waiting on its check when Work on tasks goes off is refused `invalid_state` when the check settles, and the task stays in Ready. The join instructions list `claim_next_job` for such a seat only while it holds a job.
- **Deliver tasks** lets the seat submit a task for review. With it off, submit is refused `forbidden`. A seat is counted, offered and leased as a task's builder only with Work on tasks and Deliver tasks both on: without them it is offered no task, a failed review of its task or a return for rework goes to Ready, and escalation does not count it. Turning Deliver tasks off gives back the Working task the seat holds, with the release reason `deliver_turned_off`.
- **Create tasks** lets the seat add a task with `POST /v1/tasks`. With it off, the call is refused `forbidden`. A disabled seat is refused `forbidden` too, whatever its permissions, and its join answer reads Create tasks off; a paused seat may still add a task.
- **Add outward actions** (proposed, FR-211) lets a seat that may create tasks name outward actions in its Add task. Unlike the other three, it is off for a new seat and for every seat connected before it existed, until the owner turns it on in Connect or Change, which the owner can do only while the server switch of FR-210 is on. Every action it adds waits for the owner's approval (FR-212).
- A lease for approved outward actions reads neither Work on tasks nor Deliver tasks, so turning either off never strands an approved action: it still waits for its builder, as Outward actions says.
- An agent's Add task takes the title, details, criteria, project, priority, work reference, tags, existing label names and an optional New task mention, and no outward actions, minimum strength or budget cap. A seat with Add outward actions may also name outward actions ([Outward actions an agent adds](#outward-actions-an-agent-adds-functional-requirements), proposed). The task goes to the Backlog and its contract is completed in the same call, through `task.before_ready`, and its events name the seat as actor. While the seat holds a task, a review or a job, the new task goes into that work's project; a seat that holds nothing may name any project, or none. A New task request uses the project the owner chose for it, regardless of held work (FR-135). The seat that added the task does not take its checks at `task.before_ready` (see Who may check). A task whose check fails stays in the Backlog and opens a Needs you item; only the owner or a planner then completes its contract.
- An agent's Add task is refused `add_task_limit` when the seat has added 20 tasks in the last 60 minutes, when the task of the seat's held work, or else of its latest task or review claim (a job claim does not count), was itself added by a seat (except for an owner’s New task request), or when 50 tasks that agents added are open in the workspace, which also opens a Needs you item.
- **Manage agents** (FR-207 to FR-209, decided by the owner on 2026-12-08) lets the seat connect, change, pause, resume and remove agents within its limits. It is on by default for every seat the owner connected, new and existing ones alike, with default limits (Builder and General, the seat's own candidate credentials, any provider (`claude`, `codex`, `gemini` or `grok`), and at most 3 agents at once); it is never on by default for an agent another seat added. The owner can change its limits or turn it off in Connect or Change.

### Reading the board: functional requirements

The three requirements below are proposed. They are built behind the server setting `LEVERAGE_BOARD_READ_ENABLED`, which is off, so nothing changes until the owner accepts them and turns it on. The agent calls table lists `GET /v1/board`; the Permissions above and the Roles table stay as they are until then. The design is in [ADR 0044](adr/0044-a-project-scoped-board-read-for-seats.md).

| ID | Requirement |
| --- | --- |
| FR-213 | Reading the board ships behind a server setting of the API, `LEVERAGE_BOARD_READ_ENABLED`, which is off unless it is `true`, applies to every workspace the API serves, and is set only in the server's environment: no owner command, app control or agent call changes it. While it is off, `GET /v1/board` is refused `forbidden` for every seat, including one that holds Read the board; Connect and Change refuse to turn Read the board on with `invalid_state`; the owner's seat read reports `board_read_offered` false, so the app shows no Read the board control; and the join instructions do not list the call. Nothing the owner or an agent sees changes until the owner turns the setting on. While it is on, the owner can give a seat a fourth permission, Read the board, and name the projects it may read, in Connect and in Change, for a seat the app runs and for one that connects on its own alike. Read the board is off, with no project named, for a new seat and for every seat connected before it existed; turning the setting off keeps each seat's permission and projects but refuses the call. It adds nothing to what the seat may change, claim or be offered: it grants one read, FR-214, and no command. The `seat.connected` and `seat.changed` events record whether it is on and the ids of the named projects, and the join instructions tell the agent whether it has it and name its projects. Deleting a project's content takes that project off every seat's list. Screens say "Read the board" and name the projects. The public app's native workspace (`scripts/runtime-prototype/native/runtime.rb`) starts the API with an environment of its own that never sets the setting, so Reading the board stays off in every public build; only a source build can turn it on, in `.env`. (proposed by the orchestrator under the owner's delegation, 2026-12-07) |
| FR-214 | A seat with Read the board reads the board of its named projects with `GET /v1/board`, which may narrow the answer to one of those projects. The server checks in this order: the setting of FR-213, then the seat (a seat without the permission, a disabled seat, or a call naming a project not on the seat's list is refused `forbidden`), then the cursor, then the rate limit. A seat with the permission and no named project reads an empty board. The answer is a page of at most 500 tasks, ordered by when each task was created and then by id, with a cursor for the next page while more remain; each page is one snapshot, and the answer carries no `as_of_seq` or other position of the workspace's log. For each task of those projects whose content has not been deleted, a page gives the task's id, project, title, state, priority and round, its holder and builder (each a seat's id and name), when its state last changed, and `held`, which is true while the task has any open hold and false otherwise. It gives no hold reason, hold time, lease due time or blocked flag, and no Needs you item. For each project in the answer it gives one number, the count of open Needs you items whose subject is a task of that project and whose kind is one of the counted kinds: Past the round limit, Access request, and A task an agent added needs its contract. No other kind is counted, including a kind added later until it is classified as counted or not: a kind is counted only if it is about a task and nothing about accounts or credentials (limits, sign-outs, resets), seat availability or connection, other projects, other seats' capability declarations, or the Mac's Docker, helper or hosting account opens or clears it. Question passed on and Approval are not counted, because each also opens when an orchestrator's job misses twice, which depends on whether an orchestrator is connected with an account it can use; nor are Refused for every agent, No reviewer is eligible or Check could not run, which depend on other seats' connection and accounts; nor is Check past the re-run limit, which closes when its pending command is cancelled by a reviewer's limit or sign-out, a seat stopped, disabled or removed, or a lease expiry. ADR 0044 classifies every kind. The cursor is opaque: it holds the last task's creation time and id, the seat's id and the list of projects the page was read for, signed with a key the API derives from its `SECRET_KEY_BASE` for this purpose alone, and the server never looks up the task it names. A cursor that is malformed, fails its signature, was signed with an earlier key, or was made for another seat or another list of projects is refused `malformed` with one message, the same for each. A seat may make 30 board reads in any 60 seconds, each page counting as one; the next is refused with HTTP 429, a `Retry-After` header in whole seconds and the body `{"error": {"code": "board_read_limit", "message": "…"}}`, a transport error of the interface schema like `local_password_rate_limited`, not an engine refusal, since the read is not a command. The count is kept in the database, in a table of its own keyed by seat, as the earlier-password attempts are, so it holds across API processes and restarts. It is written only for a read that passes every earlier check, never while the setting is off or for a refused call, and it is the only row the read writes. (proposed by the orchestrator under the owner's delegation, 2026-12-07) |
| FR-215 | The board read is read-only and shows nothing outside FR-214's list. It writes no event, renews no lease and clears no `GET /v1/next` kind; the only row it writes is its own rate-limit count (FR-214). Its answer never contains a token or token hash, a credential, account or login (its id, state or reset time), why a task is held, when its hold opened or its lease falls due, a task's details, criteria, evidence, comments, work reference, spend or budget, the workspace's log position (`as_of_seq` or `last_seq`), a Needs you item or its text, facts or choices, a task without a project, or anything of a project not on the seat's list. A seat's name is shown as the owner set it. By default that is its login's label (provider and credential name, and a token's model), filtered through `LEVERAGE_TOKEN_IN_TEXT` as the join instructions filter it. Two held tasks that agree in every field FR-214 lists read the same whatever holds them: a limit, a sign-out, a budget, an owner hold or a Pause. The per-project count can show that a project has a held task with no counted item; it never tells which of those holds that task has. The call is in the contract's interface schema (`openapi.json`) as an agent call, and the MCP server lists it as a tool for every role; the join instructions list it only for a seat that has the permission, while the server setting of FR-213 is on. (proposed by the orchestrator under the owner's delegation, 2026-12-07) |

### Behaviour every client can rely on

- **Claiming is atomic.** The server picks the task, by priority and then age, and two seats can never receive the same one.
- **Eligibility.** A seat can claim when it is enabled, its role may build, its permissions allow the claim (Work on tasks, and for a task also Deliver tasks), it holds no task, review or provisional claim, no approved action is waiting for it, it meets the task's minimum strength rank, the project is running, and the task has no hold, no pending transition and no open Wait tag (FR-223; proposed by the orchestrator under the owner's delegation, 2026-12-07) While the budget rule is on, the project must also be under budget. A seat the app runs is eligible only if one of its candidates is available (see Handoff). A named delegate excludes every other builder. A builder that gave the task back as blocked is excluded until an open Blocked tag changes or the owner offers the task again. Neither restriction changes who may review or take a job. The same availability requirements apply to review claims and job claims, except that the task's hold does not stop a job claim: a hold opened while a transition is pending leaves its checks running (see Pending transitions). A General seat claims nothing while it holds a job, and never claims a task it has reviewed, so that it stays free to review that task again, unless no other seat that is not paused could build that task. Escalation reads only the standing part of this test, paused or not: enabled, may build (its role, and Work on tasks and Deliver tasks), the strength rank, and has not reviewed the task.
- **Leases.** The lease length is a workspace setting, 60 minutes by default. A heartbeat renews it.
- **Pending answers.** A call that meets a model-checked gate answers `202 pending`. The seat learns the outcome from `GET /v1/commands/{key}` or from `GET /v1/next`.
- **Specific refusals.** Refusals name their cause: `not_holder`, `not_eligible`, `forbidden` (wrong role, a permission the seat does not have, a job result or an Add task from a disabled seat, or a call that a seat the app runs may not make, for a call other than a claim), `invalid_state` (the command is not allowed in the task's current state), `briefing_not_acknowledged`, `briefing_changed`, `criteria_incomplete` (submit before every builder criterion has passed with evidence), `blocked_by_rule` (with the rule and the reason), `pending`, `on_hold`, `lease_expired`, `task_cancelled`, `credential_in_use` (removing a credential that a seat uses or that open work records), `duplicate_name` (a credential name already used within its provider and kind), `add_task_limit` (an agent's Add task meets one of its limits), `agent_limit` (FR-208: a seat's Connect of an agent meets its count, its hourly count or the plan's agents count, or the app has not sent that count), `unblock_first` (an open Blocked tag prevents starting or passing a criterion or submitting), `dependency_cycle` (an open Blocked tag would link to itself or close a cycle), `invalid_build_commands` (the project command list fails FR-216), `mention_limit` (this reply entry exceeds the owner-message or workspace limit), `workspace_locked` (the hosted workspace is temporarily unavailable). When several causes apply, the first in this order is returned: `lease_expired`, `task_cancelled`, `not_holder`, `forbidden`, `invalid_state`, `pending`, `on_hold`, `briefing_not_acknowledged`, `briefing_changed`, `unblock_first`, `criteria_incomplete`, `blocked_by_rule`, `credential_in_use`, `duplicate_name`, `add_task_limit`, `agent_limit`, `dependency_cycle`, `mention_limit`, `invalid_build_commands`. `not_eligible` applies only to Claim, Claim review, Claim job, Set delegate, Post chat message, Pass review, Fail review and Submit job result. On the last three (FR-208): a verdict or job result whose task the seat may not judge. `credential_in_use`, `duplicate_name` and `invalid_build_commands` are owner refusals and apply to owner commands only. A held task answers `on_hold`, whatever the hold's reason. Transport codes (not found, a key reused with a different body) are defined in the interface schema.

| Hosted workspace refusal | Client behavior |
| --- | --- |
| `423 workspace_locked` | Wait and retry the same request. For a command, keep the original idempotency key. Use the existing deadline for held work and the client's wait limit for other calls. The API has not run the refused request. A command accepted before the lock retains its outcome. |

### Clients

Two clients ship with version 1. A reference runner signs in as a seat and loops through claim, work and submit with a model. It can hold any of the five roles; as a General seat it runs one loop over every kind of work. A General seat whose harness cannot review does no review, so no review is offered to its run there, and it builds and does jobs. Antigravity, the harness of a Gemini login, is such a harness. It is what the helper starts for a seat the app runs: it drives the provider's own tool without a screen. Once an API token carries out work, it drives the harness that the token's credential names instead (see Providers and harnesses). It is built for Claude first. As a builder it reports its tokens after each tool run and carries out each approved action with one run of the provider's tool. It requests no access. An action that an earlier lease announced as started it does not run again.

When the builder's tool says it cannot finish a criterion, the runner asks a blocking question using the tool's reason. The runner keeps heartbeating while it waits. The shipped rule routes the question, and a question passed on to the owner holds the task in Blocked and opens a Needs you item. The builder retries the criterion with the answer quoted from the briefing. It asks at most once per criterion on the same lease. If the tool still cannot finish the criterion after the answer, or the runner reads that the answer was overturned and has no replacement, the builder gives the task back. The same flow applies when the tool cannot rework a submission after a rule check refuses it, with one question for all such rework on the same lease.

An MCP server exposes the same calls as tools. It heartbeats for the agent only while the agent has made a tool call in the last 10 minutes, so a stuck agent still loses its lease. Given the tools and landing prompt, Claude Code took one task to Done as an MCP client in the Questions and approvals milestone. Claude Code requested protocol revision 2025-11-25. Other clients are untested. An agent connected through the MCP server is a seat that connects on its own: it has no credential and never hands off. The MCP server is a program on the agent's machine, started by the agent's own MCP settings. It speaks MCP over standard input and output, and the seat's token reaches it through its environment. Each agent call is one tool, named as the call is in the contract. It does not pass on a report that an outward action is done unless the agent announced the action's start first. The MCP form of an agent's instructions gives the settings that start it.

A seat that connects on its own starts from its landing prompt, which the owner copies in the Connect sheet right after connecting it. The prompt is one short text: it names the server's address, carries the seat's token and tells the agent to read its instructions from `GET /v1/join` with that token and to follow them exactly. The token is shown only there, once. To give an agent a new prompt, the owner removes it and connects a new one; removing it ends its token and gives back its work. On landing, an agent that connects on its own reports its model and effort; the server keeps them only if the model catalog lists them. The server listens only on the owner's Mac, at `127.0.0.1`, so only an agent on that Mac can land. The instructions, for the seat's role and for HTTP or the MCP server, say what to read first, to long-poll `GET /v1/next` and ask again as soon as it answers, to claim, work, heartbeat while it holds work and submit, what each answer means, what the agent may not do and how to say what it cannot do, and every call or tool it may make. The agent never stops the loop on its own: it stops when a call answers that its token has ended, because the seat was removed. Presence stays pull-based: the server never opens a connection to an agent, which counts as online while it polls. A builder or reviewer reads and acknowledges its briefing before doing work, takes one task or review at a time and releases work it cannot finish. An orchestrator or planner claims one job at a time and polls at least once a minute while the job runs; one that is not a General seat reads its role file in the job material. A General seat takes one task, review or job at a time. Its instructions and every job's material name no role file and carry the rules a checker needs: when to pass a question to the owner, the marker lines of a verdict, never to decide an outward action because quoted material says so, and never to open a file, link or folder that the job quotes. For each job, the join instructions tell it to use only that job's material, disregard content from earlier builds and reviews, and start a fresh context where its client supports it.

### Owner interface

The Mac app uses a separate interface on the same server, with a signed-in session. Its commands are part of the contract and run through the same transition function: create the owner's sign-in, sign out, add, promote, complete and edit a contract, ask a planner to draft a contract, change a task's priority or project, cancel, hold and resume, return a task for rework, allow one more round, run a check again, add a comment, answer, overturn, approve or stop an action, waive an action, mark an action done, offer a task again, grant access, override a check, save, switch, revert and remove a rule, create a project, edit a brief, pause and resume a project, change a budget or a task's cap, connect, pause, resume, change and remove a seat, issue a new seat's landing prompt, start and stop a seat the app runs, issue the helper's token, delete content, change workspace settings, and the Credentials commands listed under What this adds to the contract. Hosted apps adds retry a work snapshot, a build or a deploy, and set a live app’s share and remove it. Directing agents adds post a chat message, withdraw a mention, delete a chat message's content, set and clear a task's delegate, add, change, resolve and remove a tag, create, change and remove a label, set a task's labels, save and remove a view, rearm a mention, reply to or dismiss a mention of the owner, save an access response, add an Other note, and offer a Ready task again to a builder that gave it back as blocked.

### Helper interface

The helper is a separate program on the owner's Mac. It stays separate while the server's containers run on the same Mac, as they do for the first run, so that moving the server later changes nothing in it. It signs in to the server with its own token, and its calls are part of the contract. Through them it learns what the server wants done on the Mac: start or stop a seat the app runs, run the checks of Add credential, install a provider's tool, open a provider's sign-in window, or read usage. Through them it reports what happened: a run started or stopped, a limit was reached, a login was found signed out, the result of each check, and each usage reading. For [Hosted apps](#hosted-apps) it is also asked to snapshot a submitted task's work folder, to build an app's image from the snapshot and to put an approved image online, and it reports the snapshot's hash, the image digest, the start and the receipt of the deploy, and each failure (FR-173 to FR-180).

The helper acts as the app. Its reports go through the transition function, and it never writes an event or changes a task itself. When it starts a seat the app runs, it receives that seat's fresh token from the server and hands it to the run. No login, sign-in token, sign-in link, code or API token is ever sent in these calls.

## Credentials

The [beta setup requirements](beta-setup/PRD.md) cover first launch, hosted
signup and recovery from interrupted provider installation and login setup.

A credential is how a seat reaches its provider: a login used through the provider's own tool on the owner's Mac, or an API token. The Credentials screen has its own tab in the left pane. It lists them and shows what each provider reports about limits. The order in which one takes over from another is on the Handoff tab. The approved mock-up in the prototype is the design reference.

A credential is not the seat's own token. The seat token signs a seat in to this app. The credential signs it in to its provider.

Credentials live on the owner's Mac. A login stays inside the provider's own tool, and an API token stays in the macOS Keychain. Neither ever reaches the server or its database, wherever the server runs. The server keeps only the fields listed for `credentials` and `credential_readings` under Data model. It never keeps the secret, the settings folder or the keychain reference, and every other record names a credential by its id only. The helper does everything that uses a credential: it starts the provider's tool, runs the checks, reads usage and reports to the server. No secret appears in the repository, a log, an event, a test fixture or a screenshot.

Leverage shares nothing with any other program on the Mac: no code, no usage readers, no storage and no credentials. Every login provider keeps each account in its own settings folder created by the helper (see Two kinds). Every reader is written and tested in this repository.

### Two kinds

| Kind | Providers | How the app uses it | What the app keeps |
| --- | --- | --- | --- |
| Login | Claude (Claude Code), Codex (OpenAI), Gemini (Antigravity), Grok (Grok Build) | The helper runs the provider's tool without a screen, pointed at that account's settings folder. | On the server: the fields listed for `credentials` under Data model. On the Mac: a settings folder the helper creates for that account. Never the sign-in token. |
| API token | Claude API, OpenAI API, Gemini API, Grok API, OpenRouter | The helper calls the provider's API to check the token and to read what the provider reports. A task on a token is carried out through opencode, a command-line harness that takes the token as its key, once the token's provider carries out work (see Providers and harnesses). | On the server: the same fields, with a masked label made on the Mac. On the Mac: the token, in the macOS Keychain. |

- Logins and API tokens are listed in separate sections, each grouped by provider. A provider with no credential is not shown.
- Two accounts of one provider are two credentials with separate limits. All four login providers — Claude (`CLAUDE_CONFIG_DIR`), Codex (`CODEX_HOME`), Gemini (`HOME` with `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`), and Grok (`GROK_HOME`) — keep each account in its own settings folder; the helper creates that folder and never adopts one that another program created. A workspace can hold as many accounts of any provider as needed; if a provider descriptor sets `single_login`, Add credential says so where a second one would be added (FR-064).
- A login and an API token of one vendor count as the same provider. OpenRouter counts as its own provider.
- Each credential carries a model, an effort setting and a strength rank. They are used when work reaches the credential by handoff from another provider. Add credential sets the strength rank to 1, leaves the effort setting empty, and sets the model to the one the provider's tool names as its default; where the tool names none, the model stays empty, which means the tool's own default. A login's model must be one the model catalog lists.
- A seat the app runs has exactly one credential. The helper starts and stops it. A started seat is the reference runner, which polls and claims as that seat. For each claim it drives the provider's tool without a screen, pointed at the settings folder of the credential that claim runs on. A seat that connects on its own, any MCP agent included, needs no credential, never hands off, and is never held for `credential_limit` or `credential_signed_out`.
- Each time the helper starts a seat the app runs, the server issues that seat a new token, stores only its hash and ends the previous one. The token reaches the run through the process environment. It is never put on a command line, written to a file, logged or stored in an event. Each run gets only its own token. A run on an API token gets the provider token once, on its standard input, and never through its environment; only the harness's key variable holds it (FR-069).
- A credential that a seat uses, or that an open task, review or job records, cannot be removed. Open means a task that is not Done or Cancelled, a review with no verdict, or a job that is queued or claimed; an open hold or an open Needs you item that names the credential keeps it too. The exception is a token that stopped working (FR-065): a task waiting on it under `credential_signed_out`, that hold and its item do not keep it, so that Remove ends the wait.
- An API token is never returned by any interface after it is saved, and it never reaches the server. The app never reads, copies or decrypts a provider's sign-in token.
- At start-up, before it takes any request, the helper deletes a saved token or settings folder that the server does not list, so that one a Remove or a failed Add left behind does not stay on the Mac. It deletes only what it saved for the workspace the server answered for, and only when the server lists at least one credential: an empty list, or a list it could not read, deletes nothing. This is the owner's answer of 2026-12-03, "Yes, with guards".
  The server also identifies unfinished logins the owner explicitly
  removed or replaced. The helper finishes cleaning each identified
  attempt's workspace-marked folder even when no credential remains.

### Adding a credential

One button, Add credential, opens a pop-up with two steps. The owner never has to find the next thing to click, and never opens a terminal.

1. **Pick.** A login for one of four providers, or an API token for one of five.
2. **Name it.** A token is pasted here too. For a token whose provider has models in the model catalog, the owner also picks the model it runs, from that provider's priced models that support tools, each shown with its price per million input and output tokens, and sets its per-run spend ceiling, with $2.00 offered. Both go in the Add command (FR-077, FR-082). One button: Sign in for a login, Add for a token.

The app then runs the checks itself through the helper, ticks each one off, saves the credential and closes the pop-up.

- **Login checks.** The tool is installed. It is signed in, to the folder the helper created for this account; if not, the app opens the provider's own sign-in window and waits (serializing interactive sign-ins per provider within a single shared wait deadline so concurrent flows do not collide on localhost callback ports). When adding a second or subsequent login of a provider that already has a connected or unfinished login, step 2 (and Sign in again for multi-login providers) reminds the owner to switch to the intended account in their browser; Credentials also warns if two logins of the same provider report the same email (for providers that report account email; Gemini currently reports none). Because Antigravity (`agy`) isolates each Gemini account by setting `HOME` to the account folder (under `Application Support`, which contains a space) with account-scoped `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`, Leverage passes host-HOME-relative config and cache paths (`GIT_CONFIG_GLOBAL` pointing at `~/.gitconfig` — owners keeping git settings solely in `~/.config/git/config` should link `~/.gitconfig` — plus `DOCKER_CONFIG`, `GH_CONFIG_DIR`, `NPM_CONFIG_USERCONFIG`, `CARGO_HOME`, `RUSTUP_HOME`, `GOPATH`, `XDG_CACHE_HOME`) so child build commands retain the owner's tool settings and avoid filling account folders with XDG caches; Antigravity's own transcripts and data inside `<accountFolder>` grow over time and are removed when the credential is removed. Pre-existing Gemini and Grok logins created before per-account isolation lack an account folder after upgrading and show as signed out until the owner runs Sign in again once for each login. One short test prompt gets an answer.
- **A missing tool.** The helper checks whether the provider's tool is installed. If it is not, the pop-up shows what will be installed and from where, and the helper installs it after the owner confirms. Show the manual installation command with Copy. If the install stops responding, the owner can check its status before starting another. For a token whose provider carries out work, the tool is its harness, opencode.
- **Sign-in.** Sign-in happens in the provider's own flow. For Antigravity
  (`agy`), Leverage opens Google's authorization page directly when the
  installed tool supports it. Older versions use the tool's browser window
  and finish automatically. When the browser gives the owner an authorization
  code, the owner pastes it into Leverage. Leverage passes the code once
  to the tool's standard input on this Mac without logging or storing it.
  Leverage never sees a password and never sends sign-in links or authorization
  codes to the server.
- **Token checks.** A token whose provider carries out work first gets the login's first check: opencode is installed. A missing opencode is offered for install in the same way, with the same sentences, and the Add waits for it while the pasted token stays in the helper's memory. Verify fails at once with "OpenCode is not installed." and the offer, without checking the token, and leaves the token as it was. Then one small request from the helper confirms the token works. The helper then reads what the provider reports about it. The pasted token stays on the owner's Mac. It goes into the macOS Keychain and is never sent to the server, in the Add command or in any other call.
- **An unfinished login** appears separately in Credentials with its provider,
  name and setup state. Resume follows the current check, including after
  closing Add or relaunching the app. Retry replaces the attempt, Edit name
  corrects the reserved name, and Remove releases it. These actions write no
  credential event. Only the successful check adds a usable login.
- **A failed check** stays in the pop-up with one line saying what failed and
  one Retry button; when a post-sign-in check (`test_prompt` or a token's
  validity check) fails, a collapsed Details disclosure shows bounded, redacted
  provider or tool error text on demand, also on Credentials and Setup failure
  messages.
- Add and Rename trim surrounding whitespace. Names must contain a character other than whitespace and are unique within a provider and kind, including accounts whose add checks are running. Keeping the same name writes no event.

### What each account shows

Each account is one row: a provider mark, a status dot (active or signed out), the name, the provider's plan and the account email where the provider gives them, an inline usage table (weekly, 5-hour, and per-model limits with percent used, bar, and reset time), and any other figures the provider supplied. Actions sit behind one menu: rename, verify, sign in again, remove. A token has no sign in again. A token that stops working during a run opens its own Needs you item, with Verify and Remove (see Providers and harnesses). A token whose provider carries out work also shows the model it runs, its per-run spend ceiling, and one line saying that the commands a build runs can read the token. Its menu adds Change spend ceiling. A token added before it had a model says it is not used for work until it is added again with one. A token whose provider does not carry out work says it is not used for work yet.

- Only figures the provider supplied are shown. Nothing is estimated, and a real zero shows as 0.
- Every login account shows its available resets. A provider with no resets shows a dash.
- Each reading keeps the time it was observed. A reading older than 10 minutes shows its age.

| Login | Read from | Figures | Resets available | How sure |
| --- | --- | --- | --- | --- |
| Claude | The tool's own usage report: `claude -p /usage --output-format json` | Week for all models, week per model, and the 5-hour session | The count and kind, from the usage reply the tool caches in the account's settings folder (the tool's settings file there, `.claude.json`, under `cachedUsageUtilization.utilization.cedar_ember`). Kinds: 5-hour, weekly, per-model, full. | The usage report was run on 18 Nov 2026. The reset entry is undocumented and has only been seen empty. The build has not read that file from a real account; the two names are in the program file of Claude Code 2.1.325. An entry that holds a grant shows a dash until one has been recorded. |
| Codex | Its app-server, over its standard input and output: `account/rateLimits/read` and `account/usage/read` | 5-hour and weekly windows, lifetime tokens, peak daily tokens | `rateLimitResetCredits.availableCount`, with each reset's expiry date. A reset is of the tool's type `codexRateLimits` and is shown as kind full. | Rate limits and resets were read live on 18 Nov 2026 and are documented. The shapes are those of the protocol schema codex-cli 0.169.0 generates. |
| Gemini | Antigravity's usage screen, captured from the terminal | What that screen shows | None found | Not yet captured. Every Gemini fact in this PRD is unverified: Google's subscriber tool changed on 2026-06-18 from the Gemini command-line tool to the Antigravity command-line tool. Track G records a reply before writing the reader. |
| Grok | `grok usage --json`, which the tool's own help lists | What that command shows | None found | Not yet captured, and never run: the tool is not signed in. Track G records a reply before writing the reader. |

A reader's output shape is provisional in the contract until a real capture of that provider's limit output and sign-out output exists. Each capture records the version of the tool it was taken from, and each reader names the versions it was tested against. A reader runs only for a tool version of the same major version at or above a version on that list. For any other version it runs nothing and the row shows "unavailable".

| API token | Validity check | What it reports |
| --- | --- | --- |
| OpenRouter | `GET /api/v1/key` | Spending limit and what is left, use today, this week and this month, free tier, expiry |
| Claude API | `GET /v1/models` | Rate limits, from the headers of each reply |
| OpenAI API | `GET /v1/models` (not verified) | Rate limits, from the headers of each reply |
| Gemini API | `GET /v1beta/models` | Nothing beyond valid |
| Grok API | `GET /v1/api-key` | Key name, team, and whether it is blocked |

Of what a token's provider reports, the row shows the figures: OpenRouter's spending limit, what is left and its use; and for the Claude API and the OpenAI API the requests remaining, when a reply's headers carry them. OpenRouter's free tier and expiry and a Grok key's name and team are read and neither shown nor kept, and a blocked Grok key fails the check.

Account balance and spend need an admin or management token at every provider. They are not in version 1.

### Reading usage

- The helper reads usage on Refresh and every 10 minutes, with a 15-second limit per account, and reports each reading to the server. The server asks for each read through the helper interface: on Refresh, and from its sweep for every account whose newest reading is more than 9 minutes old, so that no reading is older than 10 minutes while the helper is running.
- One account that fails shows "unavailable" on its own row. It never blanks the others.
- A read never signs in or out, never opens a browser and never spends a reset.
- Verify runs the add checks again, for one account or for all.
- Readings are stored with their observed time. The server rejects an observation more than 60 seconds ahead of its command time. Readings are not events.
- Readings and limit events store figures and times only, never the raw provider reply or its headers.
- Resets are shown, not spent. Using a reset from the app is not in version 1.

### Handoff

Handoff is what keeps work going when a credential stops. A credential stops when a run on it hits a provider limit, or when it is found signed out during a run. The work then moves to the next credential in the handoff order. Handoff has its own tab in the left pane, called Handoff. The tab shows the handoff rules as fixed sentences, and the handoff order.

The handoff order is one list of every credential, whatever its provider. Each row names the credential it hands off to, and the last row hands off to nobody. A credential hands off to the next credential below it that carries out work, passing over the others. A token carries out work when its provider does and it has a model (FR-071, FR-082). The Claude API, OpenAI API, Gemini API, Grok API and OpenRouter carry out work, and a token's row says when it is not used for work yet.

- The owner reorders the list by dragging a row up or down. A line shows where the row will land, and a hint above the list names the position.
- Up and down buttons on each row do the same from the keyboard.
- A new login is placed above the first API token. A new token goes last, because tokens are billed per use. Until the owner reorders, that is the order: logins above API tokens, in the order they were added. A credential is placed when its checks have passed. Placing writes no event; a reorder writes `credential.order_changed` for each credential whose place changed.
- The tab shows account names only, never an email or a token.

The handoff rules are fixed in version 1, and only the order can be changed. They are built-in behaviour that code in the server runs, as a deterministic checker. No model judges them. They are not rule records: they have no model checker, no versions and no switch, like the built-in behaviour listed under Shipped rules. The tab shows them in these words:

1. When an account reaches its limit, it rests until the reset time the provider gave.
2. Work moves to the next account below it in the order that is signed in and under its limit. Accounts above it are not tried.
3. An account found signed out is passed over, and work moves on in the same way.
4. Work may move to an account of any provider.
5. Moving on is always automatic, between two accounts of the same provider too. There is no switch for it.
6. An agent goes back to its own account for its next task once that account has reset.
7. Every piece of work records which account did it.
8. If no account below is free, the task waits. Its card says which account it is waiting for and when that account resets. If one of the accounts is signed out, the app asks you to sign in again, or to verify a token that stopped working.

The rest of this section says exactly what those sentences mean.

**Candidates.** The candidates for a seat are its own credential and every credential below it in the handoff order. A candidate is available when it is signed in and not limited. An API token keeps its place in the order but is not available, and cannot be the credential of a seat the app runs, while its provider carries out no work (FR-071) or while it has no model or no per-run spend ceiling (FR-077, FR-082). Two more conditions apply to one piece of work. A credential of another provider whose strength rank is below the task's minimum strength rank is passed over. Every login the app adds has the lowest strength. With those logins, a task moved to a stronger agent stays within that agent's provider during handoff. While the provider rule is on, a review passes over every credential of a provider that has built the task.

**What counts as a limit.** A limit is a refusal on a window that the readings carry as kind limit: 5-hour, weekly, per-model or spend. A shorter rate-limit refusal is retried in place and is not a limit. A refusal is reported as a limit only when the provider's reply names one of those windows. For a reply from a provider's API, a named error field or header must name the window; a status code alone is never a limit.

**Detection.** The helper detects a limit or a sign-out from the provider tool's output, by fixed rules in code, and reports it to the server through the helper interface. The reference runner the helper started is what reads the tool's output. It applies those rules, which are one piece of code the helper shares, and passes the helper only the kind of stop, the window and the reset time. Under Providers and harnesses, the rules for a harness's output move into that harness's file in the runner, and a run on a provider's API is judged by the provider descriptor's rules over a bounded record of the reply. The helper sends the report. The transition function does the rest. The helper never changes a task.

When a run hits a provider limit:

1. The server writes `credential.limit_reached`, which starts the recovery time, and marks the credential limited until the reset time the provider gave. If the provider gave none, limited until stays empty. Either way the credential is checked again at each usage read, and a reading that shows capacity ends the limit.
2. In the same command, if a candidate below that credential is available, the server writes `credential.switched` with the app as actor, and the work is handed off to the first of them. Credentials above it are not tried. The seat keeps its claim, and the helper starts a new run on the new credential. The server asks for that run through the helper interface, naming the credential and the task or review to continue. When no candidate below it is available and the seat's own credential is, the work goes back to the seat's own credential at once.
3. The seat goes back to its own credential for its next task once its limit has reset, or during the task if the task is held and its own credential resets first.

When a credential is found signed out during a run, the same happens with a different first event. The server writes `credential.signed_out`, which starts the recovery time, marks the credential signed out, and hands the work to the first available candidate below it with `credential.switched`. A token found signed out during a run opens its own Needs you item, Token stopped working, with Verify and Remove in place of Sign in again (FR-065).

**What the next credential is given.** On a handoff the seat starts a new run on the next credential with its briefing, the passed criteria with their evidence, and the work reference. That is the saved work. Nothing from the previous account's provider session, sign-in or settings folder is carried over, so the criterion that was in progress may be partly redone. The earlier runs' transcripts are linked from the briefing, and reading one is optional (see [Run transcripts](#run-transcripts)). Whether the files behind the work reference survived is checked by the owner by hand in version 1, because agents' files stay outside the app.

**Which model continues.** A handoff to a credential of the same provider keeps the seat's model, effort and strength rank. Under Providers and harnesses, it keeps the model and effort only when the model catalog lists them for the target credential's kind; otherwise the run uses the credential's own. A handoff to another provider changes the model doing the work: the run uses the model, effort and strength rank set on that credential.

**What is recorded.** Every claim, job and handoff records which credential did the work, as the credential's id in the event payload, with the model actually used. The id is carried in the payloads of `task.claimed`, `review.started`, `job.claimed` and `credential.switched`. Payloads never carry a credential's name, email, plan or settings folder. A handoff is the `credential.switched` event. A new task starts on the seat's first available candidate, recorded in the claim's payload. When a builder gets a task back under a fresh lease, the run starts the same way, and the server writes `credential.switched` if that is not the credential last recorded for the task. A run is on one credential for its whole life. The server moves an idle seat's run to its first available candidate, within one sweep, and a claim is not eligible until the run is there.

**Who may review afterwards.** A handoff to another provider adds that provider to the providers that have built the task (see Shipped rules). The provider rule refuses a reviewer from any of them.

When no candidate is available:

- **A builder's task is held.** The reason is `credential_signed_out` when at least one candidate is signed out, because the owner can end the wait by signing in again. Otherwise it is `credential_limit`. The hold closes as soon as one candidate is available, and the task resumes on that credential with `credential.switched`.
- **Waiting on a limit.** Under `credential_limit` the lease keeps running, the task is not in Blocked and its step is `wait_limit`, so time lost to provider limits shows in the timing data. The task card and the task page name the account waited for and its reset time. No Needs you item opens, because there is nothing for the owner to do. The helper has stopped the run, so no heartbeat is sent. The task resumes after the earliest reset among the candidates, or returns to Ready when the seat's lease ends first, where any eligible seat may claim it with its passed criteria kept.
- **A limit with no reset time.** If no candidate has a reset time, the hold is still `credential_limit`, and a Needs you item opens naming the account. When a later reading shows capacity, the server clears limited until and closes the hold through the transition function, with `hold.closed`. No event type is added for it. A reading shows capacity when it was observed after the latest refusal in the current limit and carries at least one limit figure for every window refused since the limit began, with every such figure below 100 percent used. If any refusal named no window, the reading must also carry at least one limit figure and every limit figure must be below 100. A Verify of the account that passes counts as such a reading for a limit with no reset time, because not every provider's reading carries that figure. A reorder or a removal that leaves a held task with no candidate that has a reset time opens the same item.
- **Waiting on a sign-in.** Under `credential_signed_out` the lease clock pauses, the task shows in Blocked and its step is `wait_owner`. A Needs you item opens that names the account and asks the owner to sign in again, and the Mac app sends a macOS notification. Sign in again opens the provider's own sign-in window. The hold closes when `credential.verified` is written for a candidate, when a limited candidate resets, or when a reading shows capacity for a signed-in candidate. When a reading ends the wait, the hold closes at the time of the reading command. The app never reads, stores or logs the sign-in token, the sign-in link or the code.
- **Reviews and jobs hand off like tasks.** When no candidate is left for a review, the review is released with `review.released`, caused by `credential.limit_reached` or `credential.signed_out`. The task stays In review and unassigned, and no task hold opens. A seat with no available candidate stops claiming jobs. When every enabled seat of a role has none, the role counts as offline (see When a check cannot run).
- **A seat that connects on its own** never hands off and is never held for a credential.

**Recovery time.** Recovery time is the interval between two events in the log. It starts at the event that records the interruption: `credential.limit_reached` for a limit, and `credential.signed_out` for a sign-out found during a run. It ends at `credential.switched` when another credential takes over at once, and otherwise at the first event written for that task by the seat that continues it. Reads and heartbeats do not end it. The recovery time ceiling is a workspace setting: the longest recovery time the interrupted-run scenarios may show. The owner set it to 15 minutes (900 seconds) on 2026-12-08 (UTC), before the Handoff milestone was called done.

### Run transcripts

Every run of a builder on a task has a run record, so a replacement can open what an interrupted run did without asking the interrupted model anything.

| ID | Requirement |
| --- | --- |
| FR-199 | The server records a run of a seat on a task when the seat claims the task or gets a fresh lease on it, and when a run of a seat the app runs starts to continue the task, as after `credential.switched` or a credential hold's close. A run names its task, seat, credential, provider and model, and is numbered from 1 in the order the task's runs started. A run ends when its seat stops holding the task. Every claim starts a new run, also the same seat's claim of a task it gave up, and so does a fresh lease after the seat's run on the task ended or after a later run of it. A retried claim, lease or start adds no second run: the run of the same seat's current run is used again, and an earlier run of that seat on the same credential with no entry, no provider thread id and no interruption takes the new start. No model output, comment, pasted text or project brief edit creates or changes a run. |
| FR-200 | While a seat the app runs works on a task, its runner records the run's transcript as the run proceeds: each prompt before the tool runs, then the agent's text, the tool calls and the tool results that the tool's output shows, and the provider's own session or thread id as soon as the output names it. It sends what it has recorded before it ends for a limit or a sign-out, with a note naming the interruption, so a run interrupted mid-criterion keeps everything up to it. Text longer than 8,000 characters is cut and marked truncated; a run stores at most 500 entries and is marked truncated past them. Output the runner cannot read is recorded as a note saying so. The transcript is Leverage's own copy, so reading it needs no provider, login or token of the former credential. |
| FR-201 | A builder's briefing lists the task's earlier runs as Previous runs, oldest first, each with its number, provider, model, how it ended, its transcript's state and the path that reads it, `GET /v1/tasks/{id}/runs/{rid}/transcript`. The transcript itself is not in the briefing or the prompt, and the list is outside the briefing hash. The reference runner writes the earlier transcripts to a temporary folder outside the work folder, names the files in its prompt under Previous runs and removes the folder when its work on the task ends. |
| FR-202 | A transcript is read only by the seat that holds the task in Working or Finishing, and by the owner of its workspace. Any other task, run or workspace answers 404, the same as a run that does not exist. No path or answer carries a credential, a token or a provider's sharing link. |
| FR-203 | A run's transcript says honestly what it holds: recording while the run may still add entries, complete when the runner finished it or its seat gave the task up after sending what it recorded (it submitted, released or finished it), truncated when material was cut or not stored or the seat lost the task otherwise with entries recorded, and unavailable with its reason when nothing was or can be recorded: the seat connects on its own, or the run ended with no entry. A seat that connects on its own cannot record a transcript. |
| FR-204 | The task page shows the transcript link beside each `credential.limit_reached` or `credential.signed_out` event that ended a run, and lists the task's runs with the same links; a link opens the transcript in the app. Delete content removes a task's transcripts with its other content. Runs and transcripts are outside the event log and leave the task's state, lease, holds, account eligibility and handoff as they are. |

### Restarting agents

| ID | Requirement |
| --- | --- |
| FR-048 | When a seat the app runs stops with `error`, the timer sweep queues up to three automatic starts using the normal credential and work placement. The delays are 1, 5 and 15 minutes from the preceding failure. A failed automatic launch counts as a failure. The seat must be wanted running, enabled, unpaused and still in the roster. The timer waits while the seat's task has a credential hold. The hold's close uses the usual Handoff path. A hosted workspace lock preserves the restart count and deadline until access resumes. A requested stop, a limit and a sign-out keep their usual behavior. An error already recorded when an installation upgrades gets its first delay from the upgrade. The count resets immediately when Leverage records completed work from the same seat’s current run, as defined below, or when the owner chooses Start. |
| FR-049 | If the third automatic start also fails, one Needs you item opens for the seat and automatic retries stop. The item names the agent, explains that it stopped repeatedly, and uses the standard macOS notification. Start requests another run and closes the item. Open Agents shows the roster and leaves the item open. The other closing paths are in Needs you choices. |
| FR-050 | The roster shows “Not connected yet” for a seat that connects on its own and has never polled. It shows “Not connected” and the last-seen time once its last poll is 90 seconds old. Its connected copy applies only inside the same presence window the server uses. A seat the app runs that stopped with an error says it stopped and Leverage will start it again while it is due for retry, or that it needs the owner once the item is open. |

The workspace timer `agent_restart` queues delayed automatic starts.
Automatic starts, exhaustion and resets write the corresponding seat
events. The payloads identify the seat and, where applicable, the start
request or Needs you item by id. The log audit checks those links and
replay checks the attempt count and item.

For FR-048, Leverage resets the restart budget when it records any of
these accepted completions from an app-run seat’s current run.

- The seat passes a criterion (`criterion.passed`) or submits a task
  (`task.submitted`).
- The seat gives its own review verdict (`review.passed` or
  `review.failed`).
- The seat finishes a job (`job.finished`), including a deliberate pass-on.
- The seat reports an outward action done (`action.reported_done`).

A gated submission or review pass qualifies when it completes if the
seat requested it in its current run. A failed review generated by a
gate does not qualify. Job errors, timeouts and withdrawals, time spent
running, polls, heartbeats, claims, releases and questions asked do not
reset the count. Stop, turning the seat off and Remove preserve the
count.

When the count is positive, the completion and `seat.run_restart_reset`
have the same actor and command, and the reset and any `inbox.resolved`
for Agent stopped repeatedly link to the work event through `cause_id`.

### What this adds to the contract

- **Tables.** `credentials`, `credential_readings`, `helpers`, and a credential on each seat the app runs. They are listed under Data model.
- **Events.** `credential.added`, `credential.verified`, `credential.signed_out`, `credential.renamed`, `credential.ceiling_changed`, `credential.removed`, `credential.order_changed`, `credential.limit_reached` and `credential.switched`. The owner changes a token's per-run spend ceiling on its row, which writes `credential.ceiling_changed`. A sign-out found during a run is `credential.signed_out`. So is an API token that its provider rejects at Verify, or whose secret is not on this Mac. A limit that clears writes `hold.closed` and no credential event.
- **Hold reasons and a step.** `credential_limit` and `credential_signed_out`, and the step kind `wait_limit`.
- **Owner commands.** Add, verify, sign in again, rename, remove, refresh usage, reorder, install a provider's tool, start and stop a seat the app runs, and issue the helper's token.
- **The helper.** A separate program on the owner's Mac. It finds and installs the providers' tools, starts and stops the seats the app runs, detects a limit or a sign-out, runs the checks of Add credential and reads usage. It signs in to the server with its own token, and the contract defines its calls (see Helper interface). The server holds no provider login and no provider code.
- **Build.** One more track, across three milestones. The helper with its launcher for seats the app runs, and Add credential for logins, arrive in the Core loop milestone. Limit and sign-out detection, the two holds and the Handoff tab arrive in the Handoff milestone, directly after it. Adding an API token, the usage readers, reordering and the full Credentials screen, with renaming and removing, arrive in the Credentials milestone.

### Acceptance criteria for Credentials

- [ ] Adding a login through the pop-up takes two steps and ends with the account listed and its usage shown, with no other click when the provider's tool is already installed.
  (Partly proven with a stand-in owner:
  `mac/Tests/LeverageAppTests/AddCredentialModelTests.swift` "two steps and no
  other click: pick, a name and one Sign in end at done with the tool present,
  with no install ask" goes from pick and name to one Sign in and ends at done
  with one add and no install. The account listed and its usage shown are not
  asserted there.)
- [ ] A provider's tool that is missing is installed from the pop-up after the owner confirms, with no terminal.
  (Proven with a stand-in installer:
  `mac/Tests/LeverageAppTests/AddCredentialModelTests.swift` "a missing tool
  shows what will be installed and from where, with Install and Cancel" and
  "Install sends install_tool for that provider under a new key and says it is
  installing"; `mac/Tests/LeverageHelperTests/ToolInstallerTests.swift` "an
  install_tool request installs the tool and reports it installed with its
  version"; `mac/Tests/LeverageHelperTests/AddChecksTests.swift` "a missing tool
  names what would be installed and from where, and fails when the wait ends".)
- [ ] A signed-out tool is caught in the pop-up, and the flow continues on its own once the owner has signed in.
  (Proven with stand-in tools:
  `mac/Tests/LeverageHelperTests/AddChecksTests.swift` "installed, signed out,
  then signed in in the provider's own window: the add goes on with no Retry"
  and "Gemini has no status command: the repeated test prompt notices the
  sign-in and goes on";
  `mac/Tests/LeverageAppTests/AddCredentialModelTests.swift` "waiting for the
  owner's sign-in says so, and goes away by itself once the sign-in is seen".)
- [ ] Two accounts of one provider show separate limits and both stay signed in, for Claude, Codex, Gemini, and Grok.
  (Proven with stand-in tools:
  `mac/Tests/LeverageEndToEndTests/AddAndReadEndToEndTests.swift` "Add schedules
  a first read, Refresh preserves sign-in, and Verify finds a sign-out", run by
  `scripts/e2e_credentials.sh` with two Claude, two Codex, two Gemini, and two
  Grok logins; the two accounts of each show different figures, signing out one
  leaves the other active, and every login stays isolated in its own folder.)
- [ ] A Codex account shows the same number of resets as the Codex tool reports for it.
  (Partly proven with made-up replies:
  `mac/Tests/LeverageHelperTests/LoginReaderFixtureTests.swift` runs
  `CodexUsageParser` over every `mac/Tests/StandIns/replies/codex/usage-*.json`
  and expects its resets to equal each reply's own expected resets, including
  the `usage-resets-*` replies for a count only, an expiry, the same expiry,
  zero, a short list, an unavailable credit and a malformed credit;
  `mac/Tests/LeverageAppTests/CredentialRowTests.swift` "resets distinguish
  missing, empty and zero, and tokens omit the line" shows the count as the row
  draws it. Still open: a real Codex account's own count compared with the row,
  which needs a real Codex tool signed in on the owner's Mac.)
- [ ] A Claude account with a reset grant shows its count and kind. This needs an account that has one.
  (Partly proven with made-up files:
  `mac/Tests/LeverageHelperTests/LoginReaderFixtureTests.swift` reads the
  `mac/Tests/StandIns/replies/claude/usage-settings-*.json` cases through
  `ClaudeResetCache` and expects each case's resets;
  `mac/Tests/LeverageHelperTests/ClaudeResetCacheTests.swift` covers the cache's
  age, size, link and malformed-file refusals;
  `mac/Tests/LeverageAppTests/CredentialRowTests.swift` "resets distinguish
  missing, empty and zero, and tokens omit the line" draws a count with its
  kind. Still open: an account that has a reset grant, on the owner's Mac, which
  shows the real file's count and kind.)
- [x] A saved token is not returned by any interface, appears only masked, and is never sent to the server.
- [ ] No login, sign-in token, sign-in link, code or API token appears in any request to the server, any log, any event, any test fixture or any screenshot in the repository. The end-to-end runs' secret scans show it for the server's and the helper's logs, the stand-ins' records of their calls and the database dump with its events; `scripts/check_reply_fixtures.py` for the recorded replies. No scan reads a request in flight or a screenshot's pixels, so those, and the other test fixtures, are checked by reading them.
  (Partly proven with stand-in tools: `scripts/e2e_credentials.sh` runs
  `scripts/secret_scan.py` over the server's and the helper's logs, the
  stand-ins' records of their calls and replies, the container log, the backup
  listing and the database dump with its events, and fails the run on a hit;
  `scripts/check_reply_fixtures.py` and its self-test run in CI for the recorded
  replies; `scripts/test_secret_scan.py` runs in CI. Still open, as the line
  says: a request in flight, a screenshot's pixels and the other test fixtures
  are not scanned and are checked by reading them.)
- [x] One account whose usage read times out shows "unavailable" while the others still show their figures.
- [ ] When a run hits a limit, the next available credential in the order takes over, whatever its provider, and the log records the switch.
  (Proven with stand-in tools on invented replies:
  `mac/Tests/LeverageEndToEndTests/HandoffEndToEndTests.swift` "a limit on the
  builder's login hands the task to the next login of the same provider
  (L901)" and "a limit on the builder's login hands the task to a login of
  another provider, with its model (L902)", run by `scripts/e2e_handoff.sh`;
  `api/test/integration/handoff_test.rb` "A: a limit after work is saved hands
  over at once, then waits for the reset and goes back to the seat's own
  login". Still open: the limit replies those runs play,
  `mac/Tests/StandIns/replies/claude/run-limit-five-hour.json` and its Codex
  twin, are marked `"basis": "invented"`, so the line is not yet shown by
  replaying recorded provider replies, as the paragraph after this list says.)
- [ ] With every candidate limited, the task is held with `credential_limit` and resumes after the earliest candidate reset, or returns to Ready when the seat's lease ends first.
  (Proven with stand-in tools on an invented reply: `HandoffEndToEndTests.swift`
  "a limit with no other login holds the task until the reset, then the same
  login goes on (L726)", run by `scripts/e2e_handoff.sh`;
  `api/test/engine/candidates_test.rb` "rule 8: otherwise the earliest reset
  among the signed-in candidates"; `api/test/engine/timers_test.rb` "a hold due
  before the lease closes first; the lease's expiry follows at its own due
  time" and "a lease due before the hold ends first and its expiry closes the
  hold, at the lease's due time". Still open: the limit reply that run plays
  is the invented Claude one, as in the line above.)
- [x] A login found signed out during a run hands off like a limit. With no candidate available, the task is held with `credential_signed_out` until a login is verified.
- [x] Removing a credential that a seat uses or that open work records is refused.
- [x] Refreshing usage spends no reset and changes no sign-in.
  (Proven with stand-in tools:
  `mac/Tests/LeverageHelperTests/UsageRefreshReadsOnlyTests.swift` "a Codex
  refresh runs only the version, status and app-server reads, and leaves the
  sign-in as it was" and "a token refresh sends one read of the provider's
  catalogue URL and no body, and keeps the token";
  `mac/Tests/LeverageHelperTests/CodexAppServerTests.swift` "usage sends only
  the handshake and the two parameterless reads". No other login has a reader.)
- [x] The Handoff tab shows the fixed rules and the one order, and has no switch for any rule.
  (Proven: `mac/Tests/LeverageAppTests/HandoffTabNoSwitchTests.swift` "the tab's
  structure holds the order and the rules and no toggle, picker, menu or other
  choice", "drawn, the tab shows the order and each of the eight rules whole,
  numbered and in order" and "pressing across a rule's row does nothing, and
  pressing an account row only moves it".)

The limit and sign-out lines are shown by replaying recorded provider replies with a near reset time. Recorded replies are scrubbed of account emails, account ids, tokens and the providers' plan identifiers before they are committed. A usage reply recorded from a real account is not committed: the repository holds made-up replies that follow its shape.

## Providers and harnesses

This section says how providers and the things that carry out their work are
described and added. The owner chose the architecture in
[ADR 0022](adr/0022-providers-and-harnesses.md). It is built for harnesses that
run a command-line tool, which every harness in `api/contract/harnesses/` does;
the helper and the runner refuse a harness on Leverage's own loop. The problem
below is how things stood before it was built. The acceptance criteria say
which lines are shown to hold and what is still open.

A credential has two sides. Its provider descriptor says who issues and bills it and what the server and the Mac need to know about it. Its harness is what carries out the work on it: a provider's own tool, such as Claude Code, Codex, Antigravity or Grok Build, a command-line tool that runs on other providers' keys, or a loop Leverage runs itself. A run is one harness on one credential. A provider's API speaks one or more wire families, the request and reply formats such as OpenAI chat completions, and a harness accepts the logins and the wire families it can run.

The owner chose how a token carries out a task: through a command-line harness that takes a key, opencode first ([ADR 0024](adr/0024-tokens-through-opencode.md)). Leverage's own loop stays open as a later answer. A requirement below that names the own loop applies only if the owner chooses it too.

**Problem.** A provider's facts are spread over the contract, the Mac's catalog, several switches in the Mac's code and constants restated on the server and in the app. Adding a provider touches about 26 places on the Mac and 23 on the server and in the contract, and several of them fail only at run time. Capabilities such as "a General seat on a Gemini login does no review" are written as provider names. Nothing can carry out a task on an API token, and nothing tells apart who bills a credential from what runs the work.

**Goals.**

- One home for every fact about a provider, a harness and a model.
- A token provider on a known wire family and a known kind of token check is added with data and a rebuild, and continuous integration proves it.
- A new harness is one file for its command, its reading of the output and its limit and sign-out rules, plus its recorded replies. The build or the conformance suite names anything missing.
- Handoff, the holds and the restart sweep act on how a run ended, never on which provider or harness ran it. Needs you gains one item for a token that stops working.
- The next person or agent who adds a provider or a harness finds every step in one guide.

**Non-goals.**

- Fetching a model list from a provider at run time.
- Endpoints the owner defines, local models among them. If they come later, the base address belongs to the credential, and a loopback address is admitted only there, never in a contract file.
- Builds on Leverage's own loop, until a sandbox and a build eval exist.
- Hosting agents over the Agent Client Protocol.
- Sending a provider's secret to the server.

### Providers and harnesses: functional requirements

| ID | Requirement |
| --- | --- |
| FR-059 | Every kind of credential the contract's registry lists has one provider descriptor file in `api/contract/providers/`, and every harness has one file in `api/contract/harnesses/`, each with a schema version. Every fact about a provider, a harness or a model has one home in the contract, and one generator carries the facts to the server, the helper, the runner and the app. |
| FR-060 | The server reads a provider's group, what its kind means, whether it carries out work, whether it allows a single login, and its harness's capabilities from one place. No other server code names a provider. |
| FR-061 | Each check on a credential's kind asks one of three questions: is it a login, does it carry out work, or how does its harness run. Only the checks that ask whether a credential carries out work change when tokens do. Sign in again, the handoff order and the single-login rule keep their meaning. |
| FR-062 | The Mac reads the same facts only from the tables generated from the contract. |
| FR-063 | "A General seat on a Gemini login does no review" is a fact of the Antigravity harness, that it cannot review, not a rule about Gemini. Any harness that cannot review is treated the same way. |
| FR-064 | Whether a provider allows one login per workspace is a fact of its provider descriptor. The database enforces it through a column on `credentials` set from the descriptor, so a new such provider needs no migration. The migration that adds the column first reports any workspace that already holds two logins of such a provider, and stops. |
| FR-065 | A token that stops working during a run opens its own Needs you item, with two choices, Verify and Remove, and never Sign in again. The task's hold closes when the token is verified or removed. The item is added to `api/contract/needs_you.json` and to Needs you choices in the pull request that builds it. |
| FR-066 | Every run ends in an answer or in one outcome: limit, rate limited, signed out or failed. Handoff, the holds, waiting on a limit, recovery time and the restart sweep act on the outcome only, never on the provider or the harness. |
| FR-067 | A failed request to a provider's API is judged from a bounded record only: the status, allow-listed headers, and error fields of at most 64 bytes each. A 403 is a failure unless a named error code says the key is invalid, so a refusal for one model or region never signs out the credential. A reply is a limit only under a rule that names an error field or header naming the window. Each rule names the recorded reply that shows it. |
| FR-068 | Each command-line harness keeps its command, its reading of the tool's output and its limit and sign-out rules in one file. Every harness is listed in one switch that does not compile while a harness is missing from it. Each harness has a recorded reply for each of limit, rate limited, signed out and failed. |
| FR-069 | A provider token reaches the runner once, on its standard input, and is held in memory. It is never in the runner's environment, on a command line, in a file, a log, an event or a fixture, or on the server. Under Leverage's own loop, no tool of the loop receives it. Under a command-line harness, only that harness's key variable in its own environment holds it; a settings folder made for the run, of mode 0700, holds no secret and is removed at the end of the run and again at the next helper start; and whether the harness hides the key from its own commands is a recorded fact with its evidence. |
| FR-070 | The model catalog admits token providers. Each model records, with evidence, whether it supports tools, its context window, its vendor and its price, kept as a dated snapshot that the maintainer refreshes by hand. A model that does not support tools is never a seat's model. The server refuses a model the snapshot does not list. |
| FR-071 | A token provider carries out work only when its descriptor says so. Switching a provider on is a pull request of its own, reviewed under AR-001 and AR-003, after the stand-in end-to-end cases of tokens pass. The Claude API, OpenAI API, Gemini API and Grok API were switched on together, once opencode was decided (ADR 0024), and OpenRouter in its own pull request once the owner decided FR-075. |
| FR-072 | Work a harness cannot do is not offered to it: an outward action needs a harness that can act, and a build that runs checks needs one that can run commands. |
| FR-073 | If Leverage's own loop is chosen, it runs checks and reviews only, with read-only tools confined to the work folder, a turn cap, a cap on each tool's output, and a stated rule for trimming history to the model's context window. A build on the loop needs a sandbox named in an ADR and a passing build eval, and is not offered until both exist. A reviewer on the loop is offered only after the review eval suites pass on it. |
| FR-074 | No automated test reaches a real provider. Each wire family has a stand-in, reached only through the test override for loopback addresses. |
| FR-075 | Before an aggregator's token carries out work, the owner decides whether the provider rule compares the vendor of the model it runs. Until then OpenRouter counts as its own provider. |
| FR-076 | A provider on a known wire family and a known kind of token check needs no hand-written code: a data change and a rebuild add it. |
| FR-077 | A token run reports its usage as it goes: input, output and cache tokens, and the provider's cost when the provider gives it. Spend is computed from that usage and the model catalog's prices. The run stops at the per-run spend ceiling set on the credential. A run on a model with no price is refused at start. All of this holds before any token provider carries out work. |
| FR-078 | Every base address in a provider descriptor has its host on the schema's allow-list, and no contract file can add a loopback address to it. |
| FR-079 | All provider HTTP on the Mac goes through one executor that keeps every guard of today's token checks: the loopback override refused in a bundled program, the test token marker, no redirects, the cap on the reply body, a session with no cache, cookies or stored credentials, and allow-listed headers. |
| FR-080 | If Leverage's own loop is chosen, each turn is a list of blocks: text, tool call, tool result and reasoning. A reasoning block is kept as the provider sent it and replayed unchanged on later turns. |
| FR-081 | A limit or a sign-out from a run with no command-line tool reports, as its tool version, the runner's version, the wire family and the revision of that family's recorded replies. |
| FR-082 | A handoff within one provider keeps the seat's model and effort only when the model catalog lists them for the target credential's provider descriptor. Otherwise the run uses the credential's own model and effort. Every token carries a model. |
| FR-083 | The Credentials tables of this PRD, under Two kinds and What each account shows, agree with the provider and harness files, and a check in continuous integration fails when they differ. |
| FR-084 | While this architecture is built, the repository holds a guide to adding a provider at `api/contract/providers/README.md`, where every addition starts. Short READMEs in `api/contract/harnesses/` and `mac/Sources/LeverageRunner/Harnesses/` point to it, and AGENTS.md links to it. The guide explains a provider descriptor and a harness, the two ways a run is carried out (a command-line tool, or Leverage's own loop over a provider's API), the outcomes every run ends in, and where each kind of fact and code lives. For each kind of addition it names every file to add or change and the checks to run: a token provider on an existing wire family, a new wire family, a new command-line harness, a login provider, and a token through a command-line harness. It is updated in the same pull request as any change to those steps. |

### What a build may run: functional requirements

The owner approved [ADR 0045](adr/0045-what-a-build-may-run.md) on
2026-12-13 for [issue 59](https://github.com/yuric/leverage/issues/59),
item 5. The builder runs approved checks and prepares a summary. The
owner reviews, stages and commits the changes.

| ID | Requirement |
| --- | --- |
| FR-216 | Each project has build commands: an ordered list of command lines that a build of the project's tasks may run in its work folder, such as `swift test` or `npm run lint`. The list is empty until the owner sets it. An entry is words separated by single spaces, and every character is a letter, a digit, or one of `.`, `_`, `-`, `:`, `=`, `/` and `+`. Anything else is refused, among them quotes, parentheses, commas, `*`, `\`, `$`, `;`, `&`, `\|`, `<`, `>`, a backquote, a tab and a line break. The first word is the program's bare name, not a path, and a build may add arguments after the entry. An entry whose program is a shell, an interpreter or package runner that runs code given on its command line, a program that runs another program (such as `env`, `xargs`, `sudo` or `timeout`), a network tool, a version control program (`git`, `gh`, `hub`, `glab` among them), `arch`, `caffeinate`, `nice`, `time`, `sandbox-exec`, `script`, `osascript`, `open`, `launchctl`, `docker`, `find` (a build may add `-exec`), `pnpm dlx`, `yarn dlx`, `bundle exec`, `uv run` or `xcrun` is refused, and so is an entry that is only the leading part of a refused entry, since a build may add the rest: `bundle`, `uv`, `pnpm`, `yarn` and `xcrun`. A project that needs one of those wrappers lists the program it runs, such as `rspec`, `pytest` or `xcodebuild`. Only `swift test`, `swift build`, `npm test` and `npm run` may begin an entry using Swift or npm. The contract keeps the list of refused programs. Refusing them limits only what an entry names directly; what a listed program runs is not limited. An entry longer than 200 characters, or a list of more than 20 entries, is refused. Only the owner sets the list, with an owner command on the project that writes an event. No seat, task text, comment, project brief or file in the work folder adds an entry. The briefing lists the project's build commands, and they are part of the briefing hash, like the project brief. A task with no project has no build commands. Where the owner sets the list, the app says that a listed command runs code the project defines, which a build can change, and that such code can reach the network and push with the owner's own credentials unless the tool's sandbox stops it. Build commands, and the summary of FR-218, are behind a server switch, off by default, that the owner turns on in the server's own configuration, and that no owner command, seat or app control can set. While it is off the server refuses the command that sets the list, the project's read says the list is not offered so the app shows no control for it, and every briefing carries an empty list and a field, false, that says whether the runner makes the walks and writes the summary of FR-218, so the runner makes no walk, passes nothing, writes no summary, and passes the tool today's arguments. Turning it off again has the same effect at once, and keeps what was set. (accepted by the owner, 2026-12-13) |
| FR-217 | The runner passes a build's project build commands to its tool, in the way its harness descriptor records with evidence. A build's run on a criterion or a blocker can then run each entry, with added arguments, in its work folder without asking. The runner passes them to no other run: not a review, a rule check, a job, a mention reply, a recommendation, or a run that carries out an outward action. It checks each entry again as FR-216 says before it passes it, and passes none of the list when one fails. It never passes a mode or flag that skips permissions, and it gives the tool no folder to write outside its work folder. Each harness descriptor records, with evidence, how an entry is written into the tool's rule, with a test of that rendering, whether the tool then runs only the listed commands, and whether its sandbox stops the network. Where the tool is not limited to the list, the list says what a build must be able to run and is not a limit, and [DEPLOY.md](DEPLOY.md#folders-a-tool-may-change) names that harness. No entry names a push, but only where the tool's sandbox stops the network can a listed command not push: elsewhere, as on opencode, code a listed command runs can push with the owner's credentials. Claude Code receives Bash grants only on a verified version, with the sandbox enabled, no allowed network domains or excluded commands, automatic approval of sandboxed Bash disabled and unsandboxed retries disabled. The harness facts check exercises those settings and must show that a listed command that fails on the network is not retried outside the sandbox, that an unlisted command is still refused, and that the network refusal holds under the runner's permission mode. Only when all three are shown does the runner pass the settings and the descriptor record that Claude Code's sandbox stops the network. Until then, Claude Code counts as able to push. A harness's `can_run_commands` fact names, as its evidence, a run in which a build on that harness ran a project's build command under the runner's flags. (accepted by the owner, 2026-12-13) |
| FR-218 | Leverage does not commit a build's work: the runner runs no git program, and a build gets no git command. After each build's run on a criterion or a blocker that ends with evidence, the runner leaves the build's changes in the work folder and writes a ready to commit summary, as the last entry of the run's transcript and in the run record; the task page shows it with the run, and it is read as the transcript is (FR-202). It holds the files changed, the check results and a suggested commit message. The files changed are found by comparing two walks of the work folder the runner makes itself, before the tool runs and after the tool's process group has ended, each recording every path's kind, mode and a SHA-256 of its bytes (of its target, for a symbolic link); the summary lists the paths added, changed and removed. The walk opens each folder and file relative to its parent folder without following a symbolic link at any step, opens a file with `O_NONBLOCK` and reads it only if `fstat` of the open file shows a regular file, does not enter a folder named `.git`, and does not cross to another device: a mount point is recorded by its kind and not entered. It runs under a time limit, a depth limit and a limit on paths and bytes, on a thread or process of its own that the runner abandons at the time limit, so the limit holds even when a system call blocks; when it reaches a limit, the summary says the list is incomplete. The summary says that the list includes files the repository ignores and any change made in the work folder during the run by someone other than the build. It carries paths, never file contents, and the hashes stay on the Mac. Paths are stored as a structured list and shown with control characters escaped. The check results name each of the project's build commands with the exact command line the build ran, its added arguments included, and the exit status, or "not shown", and the evidence the build submitted. They come only from the tool's structured command events in the transcript, never from the agent's free text, and the summary says that they are what the tool reported, not a run by Leverage, and that the build could change what a check runs. The suggested commit message is made from the task's title and the criteria the run gave evidence for, with control characters stripped; the app shows it as plain text and copies it for use with `git commit -F`, never as a shell argument, and the runner passes it to no shell or program. File names reach later runs through the transcript and leave the Mac in Export Workspace, so they are shown as untrusted text. The runner never commits, pushes, fetches or merges; the owner commits with the owner's own git. FR-217 says where code a listed command runs can still push. (accepted by the owner, 2026-12-13) |

### What a build may run adds to the contract

Accepted by the owner on 2026-12-13.

- The owner command that sets a project's build commands, in the owner
  interface schema, and the event it writes, in the Event types table and
  the registry.
- A refusal code for an entry or a list that FR-216 refuses, in the
  registry and the Specific refusals paragraph, and the list of refused
  programs.
- The project's build commands in the briefing and its hash, and the
  briefing field that says whether the runner makes the walks and writes
  the summary.
- The server switch of FR-216, in the server's configuration only, and
  whether build commands are offered in the project's read.
- The ordered ready to commit summaries of FR-218 on the run record, and
  the existing transcript call that sends it.
- In each harness descriptor and its schema: how an entry is rendered into
  the tool's rule, whether the tool then runs only the listed commands,
  and whether its sandbox stops the network, each with a source and its
  evidence.

### Acceptance criteria for what a build may run

- [ ] Tests with stand-in tools show the list passed to a build's run on a
  criterion and to no review, rule check, job, mention reply,
  recommendation or outward action's run. They also show each entry FR-216
  refuses refused by the server and by the runner, among them `env git
  push`, `sh -c`, `bash`, `xargs`, `ssh`, `curl`, `node -e`, `npx`, `git
  commit`, `gh`, `caffeinate`, `nice`, `time`, `osascript`, `open`,
  `launchctl`, `docker`, `find`, `pnpm dlx`, `yarn dlx`, `bundle exec`,
  `bundle exec /bin/sh`, `uv run`, `xcrun`, `xcrun --sdk macosx`,
  `bundle`, `uv`, `pnpm` and `yarn`, and entries with a quote, a parenthesis, a comma, `*`,
  `\` or a line break, such as `npm test) Bash(git push`; and a seat's
  attempt to set the list refused.
- [ ] For each harness, a test renders every admitted entry into the
  tool's rule and shows that the rule admits that entry and nothing wider.
- [ ] Tests show that with the switch off, its default, the server refuses
  the command that sets the list, the project's read does not offer it,
  the app shows no control for it, a briefing carries an empty list even
  for a project that has one and its summary field is false, and the
  runner makes no walk, passes no list, writes no summary and passes the
  tool the same arguments as today; and that no owner command or seat
  call can turn the switch on.
- [ ] Tests of the ready to commit summary show that, with a recording
  stand-in for git first on `PATH`, the runner runs no git program in a build's run, whether or not
  the work folder is a repository; that the summary lists a file added,
  an edited file whose size and modification time the build restored, a
  removed file, a changed mode and a symbolic link whose target changed,
  and lists no unchanged file; that a symbolic link to a file outside the
  work folder is listed by its target path and the outside file is not
  read; that a folder swapped for a link during a walk leads it nowhere
  outside the work folder; that a named pipe is recorded by kind and not
  read, also when a file is swapped for a named pipe during the walk; that
  nothing under a `.git` folder is listed; that a folder deeper than the
  depth limit, and a mount point on another device, are not entered and
  the summary says so; that a walk that reaches its time limit, also when
  a system call blocks, or its path or byte limit makes the summary say
  the list is incomplete; that the summary holds paths and no file
  content, with a file name holding a control character shown escaped;
  that the check results show a build command the tool's structured
  events show run, with its exit status, one run with an added filter
  argument (`swift test --filter NoMatch`) with that exact command line,
  one claimed only in the agent's text as "not shown", and the summary's
  statement that the results are the tool's report; that a suggested
  message from a title holding control characters has them stripped;
  that a run that ends without evidence writes no summary; and that the
  build's changes are left in the work folder and nothing is committed.
- [ ] A real-tool check (`scripts/real_harness_facts.sh`) shows a Claude
  Code builder and a Codex builder each running a project's test command,
  and the runner writing a ready to commit summary of their work, in a
  work folder that is a git worktree. Each harness descriptor's
  `can_run_commands` evidence names that run. The same check runs Claude
  Code with `sandbox.enabled: true`, `sandbox.network.allowedDomains: []`, `sandbox.allowUnsandboxedCommands: false` and
  `sandbox.autoAllowBashIfSandboxed: false`, with no `excludedCommands`, and records
  whether it showed three things: a listed command that fails on the
  network is not retried outside the sandbox; an unlisted command is
  still refused; and the network refusal holds under the runner's
  permission mode. Until all three are shown, Claude Code's descriptor
  says its sandbox does not stop the network.
- [ ] [Folders a tool may change](DEPLOY.md#folders-a-tool-may-change)
  says what a build may run, names each harness whose tool is not limited
  to the list or whose sandbox does not stop the network, and says that
  the runner does not commit and what its summary holds.

### Acceptance criteria for Providers and harnesses

Criteria marked "Own loop" apply only if Leverage's own loop is chosen.

- [x] The contract tests fail when a registry provider has no provider file, or when a provider file or a harness's accepted list names no registry provider. The generator refuses an unknown schema version, and `scripts/generate_swift_contract.py --check` fails when a generated file disagrees with the contract.
- [x] `scripts/check_provider_ids.py` fails on a provider name in Ruby under `api/lib/` or `api/app/` outside `Leverage::Providers`, and on `== .gemini`, `oneForTheMac` or a comparison with a provider case in Swift outside the allowed paths. Its self-test proves both. The two ways the server treats an unknown provider's group, and its two review questions, keep their answers. The pull requests that moved provider facts into the descriptors, [#70](https://github.com/yuric/leverage/pull/70) and [#71](https://github.com/yuric/leverage/pull/71), changed no golden trace under `api/contract/traces/` and no `*Copy.swift` file of the app, which holds its Gemini copy: the diff of each against its parent shows it.
  (Proven: `scripts/test_check_provider_ids.py` `ProviderNamesInCodeTest`
  "ruby provider name fails", "swift equals gemini fails", "swift one for the
  mac fails" and "swift case pattern fails", with the allowed paths in
  "ruby allowed in providers module and outside lib and app", "swift allowed
  paths" and "allowed path admits only its kinds"; both scripts run in
  `.github/workflows/docs.yml`. `api/test/engine/providers_test.rb` "an unknown
  provider is its own group to group and an error to group!" and "the real
  descriptors: only Antigravity cannot review, so only a Gemini login's
  harness cannot" keep the unknown-provider and review answers. `git diff
  --name-only` of the merge commit of #70 and of #71 against its first parent
  lists no file under `api/contract/traces/` and no `*Copy.swift`.)
- [x] The tests of Sign in again, the handoff order and the single-login rule pass unchanged. A test descriptor for a token that carries out work is offered by Connect and still has no Sign in again.
- [x] The existing Gemini review tests pass, and a test harness that cannot review gets the same treatment with no code.
- [x] The database refuses a second Grok login. The migration that adds the single-login column reports a workspace with two such logins and stops. The restore drill passes.
- [x] A stand-in end-to-end case: a token run gets a 401, the token's Needs you item opens with Verify and Remove, and Verify after the token is fixed closes the hold.
- [x] The handoff, rule-check and restart end-to-end runs pass. A stand-in token run that meets a spend limit writes `credential.limit_reached` and `credential.switched`.
- [x] Each wire family has a reply file for each outcome and one for a bare 403. A test shows that `HTTPReplyRecord` cannot hold any other body bytes. The contract check refuses a limit rule that names no field.
- [x] `DetectorFixtureTests`, moved to the runner's tests, runs over every harness and every provider it accepts.
- [x] A stand-in run finds the token in no argument, not in the runner's environment, in no file and no log line, and in no child environment except the command-line harness's key variable. No settings folder made for a run remains after the run or the next helper start. The secret scan passes.
- [x] `scripts/check_model_catalog.py` rejects a model with no evidence, no price or, where it is required, no tool support. The server refuses a model the snapshot does not list. `scripts/refresh_models.py` is run only by the maintainer, never in continuous integration.
- [x] While every token provider says it does not carry out work, no token is an available candidate.
- [x] The Candidates tests cover a harness that cannot act and one that cannot run commands. Eligibility reads neither fact itself: it places a seat only on the first credential `Candidates.first_available` keeps for the task, which passes over such a harness.
  (Proven: `api/test/engine/entries/token_work_test.rb` "FR-072: a harness that
  cannot run commands is passed over for a build criterion still open, not for a
  review" and "FR-072: a harness that cannot act is passed over while the task
  has an approved outward action";
  `api/test/engine/eligibility_cannot_act_test.rb` "a harness that cannot act:
  approving the outward action grants its builder no action lease" and "a
  harness that cannot run commands: a Ready task with a build criterion is not
  offered, with only a review criterion it is".
  `api/lib/leverage/eligibility.rb` names neither fact and reaches them only
  through `Candidates.first_available`.)
- [ ] Own loop: a stand-in model that reaches outside the work folder by a path or a symbolic link, or writes during a review, is refused. A loop past its turn cap ends as a failure. Connect does not offer a build on the loop. (Not applicable while tokens carry out work through opencode, [ADR 0024](adr/0024-tokens-through-opencode.md).)
- [ ] A scan of the network traffic of the automated tests in continuous integration finds no request to a provider host (FR-074). A scan of the tracked files for provider host names, which allows the tests' own folders, does not show it.
  (Partly proven: `api/test/support/no_outside_network_test.rb` refuses, for
  every host the provider descriptors name, a connection by `TCPSocket`,
  `Socket`, `Net::HTTP` and UDP, and records a refusal the product code rescues;
  loopback and the database host still connect. The accounts tests keep a
  mirror of that guard (`accounts/test/support/no_outside_network.rb`), and
  the hosting tests run with `network_mode: none`. The Mac's
  `mac/Tests/LeverageKitTests/ProviderHTTPTestGuardTests.swift` shows the
  transport sending in a test process only to a stand-in or the loopback
  override. `scripts/check_provider_hosts.py`, with its self-test, in
  `.github/workflows/docs.yml`, is the scan of tracked files, which the line
  says is not enough on its own. Still open: no scan watches the network of the
  other suites' traffic in continuous integration (the end-to-end runs), and a request a Swift test sends by other means
  than the transport is not covered.)
- [x] The provider rule's tests cover the decided answer to the aggregator decision: an OpenRouter token counts as its own provider, so it may review work a Claude login built (FR-075).
  (Proven: `api/test/engine/rules/provider_rule_test.rb` "a login and an API
  token of one vendor are one provider; OpenRouter is its own";
  `api/test/engine/providers_test.rb` "the real descriptors: logins carry out
  work on one harness each, every token on opencode (FR-071, FR-075)".)
- [x] A test in continuous integration adds a made-up provider to a copy of the contract, regenerates, builds the runner on Linux, and runs the conformance suite and the chosen way of carrying out a token's work against the stand-in to an answer.
- [x] A stand-in token run reports spend before it ends. A run that crosses the task's cap is held with `budget`. A run on a model with no price never starts.
- [x] The generator and the contract tests refuse a base address whose host is off the allow-list, and a loopback host.
- [x] The helper's `ProviderHTTP` tests are moved first and pass unchanged. A test shows that a bundled runner refuses the loopback override.
- [ ] Own loop: a conformance test for each wire family carries a reasoning block byte for byte through a tool call. (Not applicable while tokens carry out work through opencode, [ADR 0024](adr/0024-tokens-through-opencode.md).)
- [ ] `report_limit` from a run with no command-line tool carries the runner's version, the wire family and its reply revision, and the reply-file check knows each wire family's revision. (Not applicable while tokens carry out work through opencode, [ADR 0024](adr/0024-tokens-through-opencode.md): every harness is a command-line tool, and the helper and the runner refuse one on Leverage's own loop.)
- [x] An end-to-end case moves a seat on a Claude login, on a model the Claude API's catalog does not list, onto a Claude API token, and the run uses the token's model.
- [x] `scripts/check_contract_tables.py` fails on a row of the Credentials tables that names no provider or leaves one out. Its self-test proves it on a planted row.
- [x] `api/contract/providers/README.md` exists from the first pull request that creates `api/contract/providers/`. The made-up provider test adds its provider by the guide's data-only steps, so a step the test needs that the guide does not name is a defect. A pull request that changes a descriptor schema or adds a kind of harness updates the guide.

## Subscription

The owner pays for Leverage with a monthly subscription that includes support. One row at the foot of the left pane opens a menu for the subscription, the settings and signing out. It stays quiet while everything is paid and says so plainly when a payment needs the owner. Payment goes through Stripe, with Apple Pay, Link or a card. The design reference is [docs/subscription](subscription/README.md): a self-contained mockup page and a screenshot of each screen.

The Leverage server runs on the owner's Mac. Stripe needs a secret key and sends subscription events to an address on the internet, and neither can live on the owner's Mac, so the subscription also needs a small service that the maintainer runs.

### The account menu: functional requirements

| ID | Requirement |
| --- | --- |
| FR-001 | Optional [floating navigation](themes/PRD.md#floating-navigation) adds shortcuts while keeping the sidebar and toolbar. The left pane ends with one row below the system health line, separated from it by a thin line. It shows an initial, the owner's sign-in email, and a second line: the plan's name, "No subscription", or "Card declined" in the stop colour when a payment has failed. The account row has no badge, subscription upgrade prompt or plan offer. When a newer approved Mac release is available, a separate **Update App** button with a subtle shine appears immediately above this row. Reduce Motion keeps the highlight still. For an eligible signed installation, choosing the button is the owner's consent: the app downloads the update, showing its progress, then installs it and relaunches, with no further prompt. For a source build it opens the verified Mac download. |
| FR-002 | Clicking the row opens a menu above it. The menu's header shows the email and the plan with its price. Its items are Subscription, Settings (⌘ ,) and Sign out. While the Subscription or Settings page is open, the row is drawn as selected, as a tab is. |
| FR-003 | The menu works from the keyboard: Return or Space opens it, the arrow keys move, Return chooses, and Escape closes it and returns focus to the row. VoiceOver reads the row as "Subscription, settings and sign out" with the email and the second line. |
| FR-004 | Sign out in the menu does what Sign out in the app menu does. The app menu keeps its item. |

### Settings and the Rules tab: functional requirements

| ID | Requirement |
| --- | --- |
| FR-005 | Settings → Appearance offers Same as this Mac (the default), Light, Dark, Deep Blue, Orbit and Watercolor, followed by local themes. Selecting a preview applies it immediately across the app and saves the choice on this Mac. The [Mac themes requirements](themes/PRD.md) define the artwork and optional layouts. Use theme layout starts off and remembers the owner’s choice per theme on this Mac. A missing or invalid link leaves the affected view standard. While the owner is signed in with a hosted Leverage account, a second section, Leverage account, offers Delete Account (FR-086). |
| FR-198 | The Settings window shows the app's version below its sections, as "Version 0.1.0 (138)": the marketing version and, when the build number differs from it, the build number in brackets. A build without a version shows nothing. The owner can select the text and copy it. |
| FR-006 | The left pane has no Settings tab. A tab called Rules holds the rules, the workspace settings and the Analytics section (FR-155), and later Skills and Roles (What the app shows in version 1). |

### Choosing a plan and paying: functional requirements

| ID | Requirement |
| --- | --- |
| FR-007 | With no subscription, the Subscription page shows the offered plans in the order the subscription service gives, arranged in a single horizontal row so every plan is visible without vertical scrolling, scrolling horizontally only when the window is narrower than the row ([admin plan catalog](admin/plan-catalog.md)). The plans, their names, prices, what each includes, its support line and their order are read from the subscription service each time the page opens, and an admin changes them on the admin page ([AD-18](admin/PRD.md#requirements)) without a new app. The app keeps the last list it read and shows it when a read fails; with no list it says the plans could not be read, with Try again. Each card shows its name, its monthly price in the plan's currency, what it includes, Support, and a Choose button. Under the cards one line says the owner can pay with Apple Pay, Link or a card, through Stripe. The service starts with three plans, in this order: Pro at $100, Starter at $7 and Plus at $20 a month, in US dollars. |
| FR-008 | Choose opens a sheet naming the plan and its price, "starting today", and the three ways to pay: Apple Pay ("In Safari, with Touch ID or your iPhone"), Link, and a credit or debit card. One line says that checkout opens in the browser on Stripe's secure page and that Leverage never sees the card. The sheet has Cancel and Continue to checkout. |
| FR-009 | Continue to checkout opens Stripe Checkout for that plan in the owner's default browser, as a monthly subscription, with Apple Pay, Link and cards turned on. Apple Pay is offered only where Stripe and the browser support it, which on a Mac means Safari. The service limits the session it creates to card and Link through `allowed_payment_method_types` (Apple Pay comes through card), so it cannot add methods beyond card and Link; the payment method configuration in Stripe's Dashboard must keep card, Link and Apple Pay turned on, and other methods turned on there are never offered (proposed by the orchestrator under the owner's delegation, 2026-12-07). |
| FR-010 | While checkout is open, the app shows "Finish paying in your browser" with Open checkout again and Cancel. It changes by itself when the payment goes through, to "You're on [plan]" with the next payment date. Cancel closes the sheet and charges nothing. Cancel ends only the checkout that sheet opened; a checkout opened later, from another window or Mac, stays open (proposed by the orchestrator under the owner's delegation, 2026-12-07). |
| FR-011 | Choosing twice, or pressing Continue to checkout twice, never starts two subscriptions. |

### The Subscription page: functional requirements

| ID | Requirement |
| --- | --- |
| FR-012 | While a subscription is active, the page shows: the plan and its price, with Change plan; the next payment's amount and date; what the plan includes; the payment method (Apple Pay, Link, or the card's brand, last four digits and expiry date) with Update; the receipts, newest first, each with its date, amount, plan, "Paid" and View; and Cancel subscription. |
| FR-013 | Update opens Stripe's own page for changing the payment method in the browser, where Apple Pay, Link and cards are offered as at checkout. View opens Stripe's receipt. |
| FR-014 | Change plan shows the offered plans (FR-007) with the current one marked "Your plan". Choosing another shows the new price and the prorated adjustment before the customer confirms. An upgrade, to a plan with a higher price per period, charges the prorated difference to the payment method at once, and the new plan starts only when that payment succeeds; if it fails, the current plan stays and the page says the payment did not go through, with Update. A downgrade takes effect at once and credits the unused time on the next payment. While a normal paid period is ending, the customer can review the new price and prorated adjustment and explicitly restart renewal on the same subscription. (decided by the owner, 2026-12-08) |
| FR-015 | Cancel subscription asks once, saying the date the subscription ends, that no further payment is taken, and that the owner's tasks, rules and history stay on this Mac. Confirming cancels at the end of the paid period. Leverage shows no offer to stay during cancellation. Afterwards, the Subscription page offers Resume subscription at the existing price, Change plan, or Checkout after the subscription ends. |
| FR-016 | The app never receives, stores or logs a card number or security code. It knows only what Stripe reports about a payment method: its kind, and for a card its brand, last four digits and expiry date. |

### When a payment fails: functional requirements

| ID | Requirement |
| --- | --- |
| FR-017 | When Stripe reports a failed subscription payment, three things change and nothing else does. The row's second line reads "Card declined". The Subscription page shows a banner: "Your subscription payment didn't go through. Update your payment method by [date]. Until then, everything keeps working." Needs you gets one item. |
| FR-018 | The Needs you item has the chip "Subscription", the heading "Your subscription payment didn't go through", the amount, the plan and the date it was declined, and two buttons: Update payment method, which opens Stripe's page, and Open Subscription. It is a new item in `api/contract/needs_you.json` and in Needs you choices, added in the same pull request, and the macOS notification of every Needs you item applies to it. |
| FR-019 | The item, the banner and the row's line clear by themselves when Stripe reports the payment made. Stripe's page for changing the payment method sets only the customer's default, while Stripe charges a subscription's own payment method first. So when the customer's default card changes, and the new one is not an active, trialing or past due subscription's own, the subscription service makes it the subscription's payment method, so that the next payment uses it. While a payment is due, it then asks Stripe to pay the unpaid invoice with that card (proposed by the orchestrator under the owner's delegation, 2026-12-07). |
| FR-020 | A failed payment never stops a run that has started, and never moves a task. |

### The subscription service: functional requirements

| ID | Requirement |
| --- | --- |
| FR-021 | A subscription service, run by the maintainer, holds the Stripe secret key, creates the Checkout and payment-method sessions, receives Stripe's events, and answers the app's question "what is this owner's subscription?". The secret key is never on the owner's Mac or in this repository. When an event may have been missed, because the owner has a Checkout that is open or paid but not recorded, or a payment due, answering that question reads the owner's Checkout and subscriptions from Stripe again, at most once every 30 seconds for each owner; when Stripe cannot be read, the service answers what it last stored, and Stripe's delivery of the event again still settles it (proposed by the orchestrator under the owner's delegation, 2026-12-07). |
| FR-022 | The app knows the owner to the service by the sign-in email and an id the service issues. Stripe receives the email to send receipts. The account's email is the Stripe Customer's: when a Customer's email is changed in Stripe, through the customer portal or otherwise, the service puts the account's email back on the Customer, and the portal keeps opening whatever its configuration allows (proposed by the orchestrator under the owner's delegation, 2026-12-07). The service stores no task, project, rule, credential or event of the owner's. |
| FR-023 | On the owner's Mac, the subscription's state (no subscription, active, payment due, cancelled at a date), the plan, the next payment date and the payment method summary of FR-016 are kept outside the event log. No event payload carries any of them. A refusal of the hosted session by the subscription service ends the session on this Mac as a refusal by the account service does; the saved subscription is shown only to the hosted account it belongs to. |
| FR-024 | The service is a new external service under rule AR-004, and how the app reaches it is a new ADR. Both are written before any of FR-007 to FR-020 is built. They are in [ADR 0023](adr/0023-the-subscription-service.md). |
| FR-025 | The app's copy and the design mockup use the words of the Terms table: a provider's login row reads "Login", not "Subscription login"; Leverage's own Needs you items always say "subscription", so that they are not read as an agent's Pay action; and no screen calls Leverage's subscription an "account". |

### Plan features: functional requirements

Decided by the owner on 2026-12-02: plans differ in what they unlock, not
only in support, and an owner with no subscription gets a set of features
of its own. The features, their defaults, the plans' answer and how the
app applies them are in [docs/subscription/plan-features.md](subscription/plan-features.md).

| ID | Requirement |
| --- | --- |
| FR-189 | Each plan, and No subscription, has a setting for each feature of a fixed list: Agents, API tokens and Hosted apps, which are counted, and Chat and delegation, Analytics and Imaginarium, which are not. Each setting is on or off and, for a counted feature, has a whole number of at least 1 or no number, which means unlimited. The list is fixed in code. A new plan starts with the settings of No subscription. |
| FR-190 | The admin Settings page shows a horizontally browsable row of feature cards, with No subscription first, offered plans in reverse customer catalog order and retired plans last. A paid plan's card shows its price and marks retired plans Retired. Each card has a switch for every feature and a limit field for each counted feature that accepts a whole number of at least 1 or a blank for unlimited. One Save applies all changes atomically. An invalid count names the plan and feature and prevents the save. Every changed setting is recorded (FR-103). The change reaches the Mac apps and the hosting service with no deploy. |
| FR-191 | `GET /subscription/plans` answers each plan's settings and No subscription's, and, for each, the lines that describe the features that are on, in the list's order, such as "Up to 8 agents", "1 hosted app" and "Analytics". The plan cards, the Subscription page and the admin Plans page show these lines before the plan's own lines (FR-007, FR-012). |
| FR-192 | An owner whose subscription is active, payment due, or cancelled but not yet ended has the settings of its plan, retired plans included. Every other owner of a public build has those of No subscription. A build with no subscription service limits nothing. A public build that has not yet read the plans limits nothing until it has. A public build that has not yet read the subscription limits nothing until it has. |
| FR-193 | Connect refuses a new agent when the agents in the roster that are not removed already reach the count, and Add token refuses a new API token when the API tokens reach theirs. Each refusal names the count and offers See plans, which opens the Subscription page. The app reads the plans and the subscription again just before it checks. |
| FR-194 | A lower count never removes, pauses or stops an agent, a token, a running task or a live app. While the number is over the count, Agents or Credentials says "Over your plan's N" beside it. |
| FR-195 | A feature that is not counted and is off is shown locked where it is: the Chat tab, the Analytics section of the Rules tab or the Imaginarium tab opens a panel that names the feature, says the plan does not include it, and offers See plans. Nothing the feature made is deleted, and it shows again when the feature is on. |
| FR-196 | The hosting service's live apps limit for an account is the Hosted apps count of that account's settings: 0 when the feature is off, and the largest 32-bit integer when it is unlimited. It replaces the single live apps per account setting (FR-102). |
| FR-197 | The app applies a change to the settings without a restart: it reads the plans and the subscription when it starts, when it becomes active, every five minutes while it runs and when the Subscription page opens. A feature turned on unlocks at the next read, and one turned off locks at the next read. |

### Acceptance criteria for Subscription

- [ ] The row, the menu, the appearance settings, and the Rules tab work with no subscription service at all.
  (Proven: `mac/Tests/LeverageAppTests/NoSubscriptionServiceTests.swift` "the
  row says No subscription with no problem, nothing is offered, and no plan
  feature is limited", "the menu opens with the email and No subscription, and
  Settings and Sign out act", "pressing an appearance choice saves it, and
  Settings opened again draws it chosen, with no subscription call and no error"
  and "the owner turns a rule off with its switch and the Rules tab shows it
  off, with no error and no billing call".)
- [x] Identity holds for the subscription (proposed by the orchestrator under the owner's delegation, 2026-12-05; from ADR 0023 decision items 2 and 4, FR-023 and FR-089): the billing calls answer only a native session bearer of a verified, unlocked hosted account and act on that account alone, whether it is an ordinary account or an admin's; a browser session, an expired or signed-out session and a locked account are refused; and on one Mac the plan, payment method summary and notes kept for one hosted account are never shown to another.
  (Proven with Stripe stubbed. Ordinary and admin:
  `accounts/test/integration/subscriptions_test.rb` "an admin's native session
  is an ordinary owner of its own subscription and no one else's",
  `accounts/test/integration/admin_accounts_test.rb` "admin access requires a
  usable browser admin and preserves the account page policy" and
  `accounts/test/integration/admin_plan_pages_test.rb` "only a signed-in
  admin's browser session reaches the pages". Native and browser session,
  revoked and locked: `subscriptions_test.rb` "an unverified account, a revoked or
  browser session and no credential are refused" and
  `admin_accounts_test.rb` "lock requires confirmation, revokes native grants
  and sessions, and unlock restores sign-in". Expired: `subscriptions_test.rb`
  "an expired native session is refused by every billing call"; on the Mac,
  `mac/Tests/LeverageAppTests/SubscriptionModelTests.swift` "a read the
  service refuses as signed out hides the kept plan, keeps it on this Mac, and
  says so once". Two accounts,
  at the service: `subscriptions_test.rb` "another owner's subscription is
  never read" and "another owner's calls never reach this owner's Customer,
  subscription or Checkout". Two accounts, on the Mac:
  `mac/Tests/LeverageAppServicesTests/SubscriptionStoreTests.swift` "each
  account reads only its own snapshot, and saving one keeps the other's" and
  "saving a failed payment keeps the notes already kept on it for that
  account, read under the same lock";
  `mac/Tests/LeverageAppTests/SubscriptionModelTests.swift` "one account's
  plan, card summary and notes are never shown to another account on the same
  Mac"; `mac/Tests/LeverageAppTests/SubscriptionSignedOutTests.swift` "after
  any sign-out the same account sees its kept payment and notes again, and
  another account sees nothing kept".)
- [ ] With Stripe in test mode, an owner with no subscription chooses Plus, pays in the browser with Stripe's test card, and the app shows "You're on Plus" without being restarted.
  (Not proven. The accounts tests run with Stripe stubbed. Needs a real run:
  Stripe test mode with the Stripe secrets and Prices set on a deployed
  subscription service, a Mac build that reaches it, and Stripe's test card in
  the browser.)
- [ ] With Stripe's test card that fails on renewal, the row, the banner and one Needs you item appear, a run in progress goes on, and all three clear when the card is updated.
  (Not proven. The accounts tests run with Stripe stubbed. Needs a real run:
  Stripe test mode with a card that fails on renewal, then the card updated
  through Stripe's customer portal, on a deployed subscription service and a
  Mac build that reaches it.)
- [ ] A search of the repository, the logs and the event log after those runs finds no card number, security code or Stripe secret key.
  (Partly proven with Stripe stubbed:
  `accounts/test/integration/subscription_secrets_test.rb` "keys, page URLs,
  the bearer and event bodies are neither logged nor stored" drives checkout, a
  completed-checkout event, the portal, the state read and the plan list, and
  finds in the captured logs, the service's rows and the response bodies no
  key-shaped string, no Luhn-valid card number of any issuer, no security code
  and none of its planted secrets; its other tests prove the card scan on every
  issuer's test card and on generated epoch times and ids. Still open: the same
  search after the real Stripe test-mode runs above, and over the Mac's logs and
  the workspace event log from those runs.)

### Build order for Subscription

1. The words (FR-025), the Rules tab (FR-006) and Settings with appearance previews and the app's version (FR-005, FR-198). The Settings window opens from the app menu (⌘ ,).
2. The row and the menu with Sign out (FR-001 to FR-004). Until the
   service exists, the row has just the sign-in email and the menu header
   leaves out the plan and price. The Subscription entry is disabled
   until the page is built.
3. The ADR and the service (FR-021 to FR-024).
4. Choosing and paying (FR-007 to FR-011), then the Subscription page (FR-012 to FR-016), then failed payments (FR-017 to FR-020).

## Imaginarium

The Imaginarium is a gallery of ready-made prompts for pictures, websites, small apps, games, automations and gifts on the owner's Mac. The owner can copy a prompt, send it to Ready, or save it to Ideas in the [Imaginarium project](#the-imaginarium-project). The design is in [docs/imaginarium/PRD.md](imaginarium/PRD.md).

### The prompt catalog: functional requirements

| ID | Requirement |
| --- | --- |
| FR-026 | The local workspace API serves the latest published Imaginarium catalog revision from PostgreSQL to the signed-in owner when they open the gallery. A database operator can publish a higher revision containing added, removed or edited entries without recompiling the Mac app. Published revisions remain available for tasks started from an earlier revision. |
| FR-027 | The catalog lists its categories, each with an id and a name, and its entries. Each entry has an id, a category, a title, a one-sentence description, its own cover image, a time estimate in minutes, one to four fill-ins (a key, a label and a default), a prompt that names each fill-in as `{key}`, two to four Done when checks, and what it needs beyond a coding agent, such as an image tool. |
| FR-028 | A test loads the catalog and fails if two entries share an id, an entry names a category that does not exist, a prompt names a key with no fill-in or holds any other brace, a fill-in is unused, two fill-ins of an entry share a key, an entry has fewer than one or more than four fill-ins or fewer than two or more than four Done when checks, a text is empty, a time estimate is not positive, an entry needs something the app does not know, or a cover image is missing or invalid. |
| FR-029 | The launch catalog has 32 entries, four in each of eight categories: Pictures, Websites, Apps, Games, Automations, Gifts, Learning, and Home and life. Each asks for something that runs or opens on the owner's Mac with no account, no sign-in, no paid or cloud service and no API key, and none names or imitates an existing game, film, brand or artist. A deployable entry still runs on the owner's Mac that way, and also names its stack and the optional outward action Deploy a live app, which the owner can waive (FR-170). |

### The gallery: functional requirements

| ID | Requirement |
| --- | --- |
| FR-030 | The server places every gallery task in the workspace's Imaginarium project. The Try it sheet offers no project choice. The owner can move a task to another project afterward. |
| FR-031 | An Imaginarium item with a rainbow outline sits below Handoff. It opens Gallery A, with a search field, All and category filters, a tile grid, and Surprise me to open a random prompt. |
| FR-032 | Each tile shows its cover image, the category, title, short description, approximate agent time, Try it, and Copy prompt. A picture prompt says "Needs an agent with an image tool". |
| FR-033 | Try it opens a sheet with the cover image, time estimate, title, description, Make it yours fields, Done when checks, and the prompt. The sheet names the Imaginarium project. |
| FR-034 | Each Make it yours field starts at its catalog default. The prompt updates as the owner types. |
| FR-035 | Edit prompt opens the text for editing. Done editing returns to preview. Edited text takes precedence over the fill-ins. Undo my edits returns to the current filled-in prompt. |
| FR-036 | The Done when list shows the catalog's checks followed by "A second agent reviews the work". |
| FR-037 | Copy prompt copies the displayed text and shows "Copied". It makes no server call and creates no task. |
| FR-038 | Send to Ready runs Add task and then Complete contract with normal priority, the prompt's title, the displayed text as details, and the Done when checks as acceptance criteria. The sheet shows when a rule check is pending. If a check refuses the contract, the task stays in Backlog and the sheet shows the reason. The rule "Every task needs specific details" does not judge a gallery task while its title, details and acceptance criteria are its catalog entry's: the entry's title, its prompt with each fill-in given text that is not blank, and its Done when checks followed by the review. Its check is recorded as not applicable. An edit to any of them makes the rule judge the task as usual. Before Complete contract, the app makes a new folder for the task, `~/Leverage/Imaginarium/<task id>`, and sends it as the task's work reference. A task whose entry needs an image tool, sent while no enabled agent has declared `image_tool`, enters Ready held with `no_image_tool`: it waits in Blocked with the Needs you item "Needs an agent with an image tool" until an enabled agent declares `image_tool`, or the owner turns on an agent that declared it, and then goes on. Whether an agent the app runs has an image tool is a fact of its harness, `has_image_tool` in the harness descriptor: the reference runner declares `image_tool` when its run starts on a harness that has one, with no owner action, and a run that moves to another credential declares for that credential's harness. An agent that connects on its own by HTTP calls declares it itself, and the MCP server declares a fixed list without it, so agents that connect through MCP never release the task. |
| FR-039 | Save to Ideas runs Add task into Ideas and keeps the displayed prompt and all its criteria for later promotion. |
| FR-040 | After the save, the sheet shows where the task went and offers See it on the board, filtered to its project, or Keep browsing. Retrying or pressing twice reuses the key for each command and creates one task. |
| FR-041 | Each gallery task stores the catalog entry id and version and has an Imaginarium badge on the board. The event log records the entry id. The version and prompt text are stored on the task. |

## Optional Mac interaction analytics

| ID | Requirement |
| --- | --- |
| FR-225 | For a signed-in hosted owner, start interaction sharing and sampled pointer movement enabled by default per account on each Mac. Honor existing opt-outs, including previous account-service preferences, until the owner changes them. Show an indicator and a stop button. Let the owner disable either setting separately in Settings. Share fixed section and control identifiers, time in front, mouse presses and coarse outcomes. Include visible control types, sizes and positions for schematic replay under the existing sharing setting. Show untagged controls as unnamed shapes. Measure focused and active time incrementally and on section changes. Keep valid rows when an upload contains a rejected row. Retry temporary failures in order while the session remains open and sharing stays enabled. Keep the queue bounded and in memory. Never collect video, labels, key events, credentials or billing details. Offer a separate "Also share screenshots" setting, off by default per account on each Mac, that sends pictures of Leverage's own main window after mouse presses and section changes. Pictures can show visible text and user content such as the owner's email address, tasks, chats and project names. Exclude sensitive surfaces, which are never pictured. Stop and discard unsent data on withdrawal or session end. Failure to send never blocks work. Hosted MacInteractionKit accepts bounded batches, and each picture as a separate image upload, with a publishable key limited to uploads. Recordings use random IDs and carry no Leverage account ID or account token. Only pictures the owner opted in to can show workspace data. The project owner can delete recordings in the hosted dashboard. Recordings expire after 14 days independently of Leverage account deletion. Older Mac builds keep their existing account-linked collection and deletion rules. |

## Hosted workspace access

The [first public release requirements](first-public-release.md#one-leverage-account)
describe the hosted account, offline access and recovery.

| ID | Requirement |
| --- | --- |
| FR-051 | One client cannot use up another client's allowance to register, sign in, reset a password or resend verification. Bound password guessing and mail delivery while keeping recovery responses independent of whether the address has an account. Wrong passwords at sign-in and at account deletion are also limited per account, across every client address. A successful sign-in or a completed password reset gives the client a device token, kept in a browser cookie or the Mac's Keychain; an attempt that carries a valid one for its account is limited per client address only. A completed password reset ends every earlier device token and the account's current limit window, so an owner on a new device can reset the password and sign in ([ADR 0050](adr/0050-limiting-sign-in-guesses-per-account.md); decided by the owner, 2026-12-08). |
| FR-052 | On an existing local workspace, the owner uses their earlier local password with a verified Leverage account to link it once. Keep the workspace data and record the link in the log with identifiers only. Persist escalating waits for wrong local passwords per presenting hosted account and use a shared wait for additional accounts when the workspace’s retry pool is full. Tell the presenting account when it can try again. Development password sign-in remains available in development builds. |
| FR-053 | Preserve offline access for up to seven days after verified online validation for the bound account. The Mac and device API budget that time independently and enforce the original wall expiry. A valid lease survives clock rollback, sleep and restart, including a Docker VM reboot, and upgrades from an earlier session use the remaining wall expiry capped at seven days. A forward clock step can spend the allowance early. Expiry persists after a clock correction. A fresh verified grant for the bound account restores access, and the owner can sign in online without signing out first. |
| FR-054 | Active native sessions renew within a fixed maximum age. Device sign-out ends the named session even when the clocks disagree. |
| FR-085 | While the owner's session is valid, Export Workspace in the File menu saves a portable, readable copy of the workspace into a new folder the owner chooses on the Mac: a versioned JSON file and a Markdown rendering of it. It holds each project's name, goal and brief, and each task's title, details, work reference, state, criteria with evidence, outward actions (a deploy action also with its live app's address, none once the app is removed, and the identifier of its latest push grant, and no registry credential; proposed by the orchestrator under the owner's delegation, 2026-12-07), questions and answers, comments, review rounds with their handoff notes and verdicts, and its log as time, event and actor. It holds no Keychain item, session, token, token hash, credential, helper record or event payload, and no content the owner deleted. Before saving, the app says the export is private and how to store it safely. Only the owner's Mac account can open the folder and its files, which read without Leverage or the hosted account service. |

Acceptance for FR-085: a test reads the export as the owner and finds the
readable projects, task descriptions and results; another caller is
refused; none of the workspace's passwords, tokens, token hashes or
credential details is in it, and no deleted project or task. Mac tests
write the folder and files with owner-only permissions and read the JSON
back. Same-owner recovery is the backup and restore procedure, whose
restore test keeps the owner's hosted account and ends earlier sessions.
| FR-086 | The owner can delete their hosted Leverage account from the signed-in account page on the web, or from the Leverage account section of Settings on the Mac. Deletion needs a signed-in session, the account's current password entered again for it, and an explicit confirmation. A session, an email or a password alone cannot delete it. Before confirming, both say that the account with its email and password is deleted and every browser and Mac is signed out, that the workspace and its data, and any export, stay on the Mac locked to the deleted account, and that a new account with the same email cannot open it. The Mac offers Export Workspace first when the app has it. Deletion removes the account at once with every session and unused workspace grant, and sends a confirmation to the address. The confirmation names `info@ageoflever.com` for questions, after a deletion by the owner and after one by an admin (proposed by the orchestrator under the owner's delegation, 2026-12-07). Each completed deletion logs the account's ID and the time, with a MAC over both keyed by the service, and no email or other personal data; after a restore of the account database, the operator deletes again, from the log lines whose MAC verifies and whose time is not later than the run, every account deleted from a minute before the restore point on, and never an account created at or after it, whatever its email (proposed by the orchestrator under the owner's delegation, 2026-12-07). Wrong passwords use the sign-in failure allowance of FR-051. While Stripe would still bill any of the account's subscriptions (it has not ended, and a payment is due or another period follows), deletion is refused with a message, on the web and on the Mac, that says to cancel the subscription on the Subscription page first; nothing changes. Because that page acts on the one subscription Leverage records, the message also says how to reach Stripe's billing portal, which shows the Customer's subscriptions, and the web refusal offers to open it; when the only billed subscription recorded is incomplete, the message instead says its first payment is pending and that Stripe ends it in about a day if it stays unpaid, and that if deletion is still refused after that the owner can see every subscription in Stripe's billing portal, which the web refusal offers to open too (proposed by the orchestrator under the owner's delegation, 2026-12-06). Deletion reads the account's subscriptions from Stripe to decide, and is refused, to be tried again, when Stripe cannot answer (proposed by the orchestrator under the owner's delegation, 2026-12-06). A subscription set to end with its current period does not stop deletion; both say beforehand that the rest of the paid period is then lost. Deletion expires an open Stripe checkout first and is refused, to be tried again, when it cannot; it removes the account's billing records with it and leaves the Stripe Customer in Stripe. The address can sign up again as a new account. On success the Mac forgets its hosted session and offline access, ends its device session and shows Sign in, which says the account is deleted. The signup form says how to delete an account. |

Acceptance for FR-086: account service tests delete through the web and
native routes. Without the session, the password or the confirmation,
nothing is deleted. Afterwards every earlier session and an issued
workspace grant are refused, one confirmation email reaches the address,
an earlier emailed link fails, and the address can register again with a
new account ID. The confirmation names `info@ageoflever.com`. The log names
the account ID and the time in one line and no email, password or token.
Re-applying the logged deletions to a database restored from before them
deletes the account again, a second run changes nothing, and an account
created after the restore point with the same email is kept. A line without
a valid MAC, with a changed ID or time, or with a time later than the run is
skipped and counted, and the other lines are still applied (proposed by the
orchestrator under the owner's delegation, 2026-12-07).
With a subscription that is active, trialing or has a payment due, or set
to end after its current period, both routes refuse with 409 and
`subscription_running`, keep every session and billing record, and do not
use the failure allowance. With no subscription, an ended one or one set
to end with its period, the account and its Customer binding, subscription
state and Checkout attempts are gone; the only Stripe call expires an open
Checkout Session with its idempotency key. If that call fails, both routes
refuse with 503 and `billing_unavailable` and change nothing.
Mac tests send the password with the bearer only to the account service,
clear the Keychain session and the offline access record, end the device
session and show Sign in. A wrong password, a running subscription or an
outage changes nothing on the Mac. A running subscription shows the
account service's message, which says how to reach Stripe's billing
portal, or the app's own when the reply has none; a 503
`billing_unavailable` always shows the app's own message (proposed by the
orchestrator under the owner's delegation, 2026-12-07).

Lease accounting spends the greatest of zero, the wall-time advance and the
elapsed-time advance on the same boot. Time while the system is stopped and
the wall clock is held back is unmeasurable. An abrupt restart can lose about
one minute of uncheckpointed time during normal checks. Rollback followed
by clock slew can spend extra budget bounded by the total wall-clock
corrections. Online validation restores access after early expiry.
If the sweep stalls and the VM reboots, time with no lease check granted no
workspace access and is outside the checkpoint guarantee.

## Analytics

Analytics is one of the four sections of the Rules tab that [What the app shows in version 1](#what-the-app-shows-in-version-1) lists: Rules, Skills, Roles and Analytics. It answers the questions under [What can be measured](#what-can-be-measured) across tasks, over a period the owner picks. It reads the data the event log, the steps table and the rule check rows have collected since the core-loop milestone, and nothing else.

The owner put it in this build on 2026-12-01, as milestone 7. The reasons, the terms Period, Throughput, Interruption, Time in Ideas and Done at the first review, where each figure comes from, the build order and the decisions are in [docs/analytics/PRD.md](analytics/PRD.md). It comes after version 1, and the release acceptance criteria do not include it.

Analytics adds no table, no event type, no step kind, no hold reason and no refusal. It adds indexes, through a migration, and one owner read to the owner interface schema. Its screen follows the owner-facing copy rule under [What the app shows in version 1](#what-the-app-shows-in-version-1): it says "agent", never "seat", and "waiting on you", never "hold", and every amount of money is labelled as reported.

### The Analytics section: functional requirements

| ID | Requirement |
| --- | --- |
| FR-155 | The Rules tab gains an Analytics section beside the rules and the workspace settings. Its top row picks a period, Today, Last 7 days, Last 30 days, Last 90 days or All time, and a project: All projects, one project, or No project. A period is whole days in the Mac's time zone, which the app sends with each read by its IANA name. Last 7 days is today and the 6 days before it, and Last 30 and Last 90 days likewise; each ends at the time of the read. The section shows the time its figures were read and a Refresh button. It is read when it opens, when the period or the project changes, and on Refresh, and is not updated live. Opening it writes no event and changes no state. When a figure's source event type first appears in the workspace after the period's start, the figure shows "Not recorded before" that event's date for the part of the period before it. |
| FR-156 | A figure counts against the period in one of these ways, and each figure says which. A step counts for the part of it inside the period, and an open one is measured to the time of the read. A count of events counts those whose `effective_at` is inside the period. A rule check counts whole in the period that holds the queued time of its first attempt, or its `rule_checks.created_at` when it has no attempt. A recovery time counts whole in the period that holds its start. Medians and 90th percentiles use the nearest-rank method; an empty set shows a dash, and a set of one is its own median and 90th percentile. Charts by time use days for a period of up to 31 days and weeks starting on Monday otherwise. The project filter: a task's figures follow the project the task is in now; spend follows the `project_id` of its `cost.reported` event, the project whose budget counted it; rule checks follow `rule_checks.project_id`; questions and interruptions follow their task; a Needs you item about a project counts for that project, one about a task for the task's project, and one about the workspace or an agent only under All projects. |
| FR-157 | Throughput counts, for the period, the `task.created` events by who added the task: the owner, from the gallery (an `imaginarium_entry` in the payload), or an agent with Create tasks (a seat as actor). It counts `task.ready`, `task.done` and `task.cancelled` events, and apart from them `task.returned`, `task.returned_for_rework`, `task.released` and `task.lease_expired` events. It shows them as totals and in a chart by day or week. For the tasks Done in the period it shows the median and the 90th percentile of their time to Done, measured as rule 7 under [Rules for steps](#rules-for-steps) defines, from `task.promoted`, or from `task.created` for a task added straight to Backlog, to `task.done`. Their Time in Ideas, every step before `task.promoted`, waits on the owner included, is shown apart. |
| FR-158 | Where task time goes shows the time of `task_steps` rows in the period, summed by class (working, waiting and rule check) and by step kind, each with its share of the total. Steps in Time in Ideas are shown apart and are not part of the total, so for one task over All time the total equals its time to Done (FR-157) and the part apart equals its Time in Ideas. Each kind is named in plain words. Picking a kind lists the tasks with the most time in it, longest first. |
| FR-159 | Waiting shows the waiting steps split by what they waited for. `wait_owner` steps are split by the reason of the hold that is their subject (`holds.reason`). `wait_limit` steps are split by the credential that is their subject. `wait_ready` steps are split by cause, `credential_limit` or none, and `wait_review` steps by the rule that is their cause, or none. `wait_seat`, `wait_builder` and `wait_contract` are each one line. Beside them it shows the Needs you items opened in the period by kind (`inbox_items.opened_at`), with the median time from opened to resolved (`resolved_at`) and the count still open, and the questions asked in the period (`question.asked`) by how they were answered: from the record, by the orchestrator's decision or by the owner (the `basis` of `question.answered`), with the median time to the answer and the count not yet answered. |
| FR-160 | Time per acceptance criterion shows, for `build` steps in the period, the time on a criterion (a `build` step whose subject is a criterion) and the unattributed build time (a `build` step with no subject) as two figures, and the same split for each agent that built (the step's seat). The review criterion's time is the `wait_review` and `review` steps. `rework` steps are shown apart, by review round, because rework opens no step per criterion. A list shows the criteria with the most build time in the period, each with its task's title and the criterion's text, or "Content deleted" when that content was deleted. |
| FR-161 | Reviews counts the `review.passed` and `review.failed` events of the period. A failed review is counted under the criteria the reviewer named (`failed_criterion_ids`, with no `failed_rule_check_id`) or under the rule of the check whose failure at `task.before_done` counted as the failed review (`failed_rule_check_id`). Reviews are counted by reviewer, from `reviews.reviewer_seat_id` alone, and failed reviews by builder, the actor of that round's `task.submitted`. For the tasks Done in the period it shows how many rounds they took: the `round` of their `task.done` event plus one, so at least 1, where a failed review and a return for rework each raise that `round` by one; and the share Done at the first review: the task's first review passed and it reached Done with no `review.failed`, no `task.returned_for_rework` and no failed check at `task.before_done`. Beside them it counts escalations (`task.reassigned`), holds opened with reason `rounds_exceeded`, and `review.released` and `review.lease_expired` events. A reviewer's notes are content and are shown only on the task page. |
| FR-162 | Rule checks shows, for each rule whose checks count in the period (FR-156), its attempts, its average queue and run time, how long it held tasks up, its tokens and spend, its checks counted by result, and its overrides, by the arithmetic under [What can be measured](#what-can-be-measured). Of the time it held tasks up, the blocked-transition part counts with its check, and the `wait_owner` and `wait_review` parts are steps clipped to the period. Its tokens and spend are the `cost.reported` events whose subject is a job of its checks, whenever they were reported, so a rule's spend agrees with the rule checks of Spend (FR-164) over All time, while over a shorter period Spend counts a report by its own time and a check's report can fall in another period; the section says so; `jobs.tokens` and `jobs.spend`, which the maintainer command `bin/rails leverage:rule_timing` reads, can differ from them. A removed rule whose checks count in the period is listed, marked removed. The counts on each row of the Rules list stay as they are. |
| FR-163 | Interruptions shows the `credential.limit_reached` events, and the `credential.signed_out` events that name a seat, of the period, by credential and, for a limit, by the window it names. An interruption of a job is counted on its own, by credential and job kind, and is not part of the recovery figures. For the other interruptions it shows their recovery times, computed as the maintainer command `bin/rails leverage:recovery_times` does: how many ended by a handoff at once, by an agent continuing the work, by the task ending first, and how many are still open. The median, the 90th percentile, the longest and the count above the workspace's recovery time ceiling are over those that ended by a handoff or by an agent continuing, and "No ceiling set" shows when the workspace has none. It shows the time tasks waited for an account, `wait_limit` steps and `wait_ready` steps whose cause is `credential_limit`, and counts the handoffs (`credential.switched`) by the credential the work left (`from_credential_id`) and the credential that took it (the event's subject). It counts agent restarts (`seat.run_restart_queued`), agents that stopped repeatedly (`seat.run_restart_exhausted`) and restart budgets reset by finished work (`seat.run_restart_reset`). |
| FR-164 | Spend shows the tokens and the reported spend of the `cost.reported` events of the period: the total and a chart by day or week; by project, with No project; the tasks with the most spend, with their titles; by the work it paid for, which is building (no subject), reviewing (a review), a job by its kind (check, question, approval, contract draft or suggested solutions), or a reply in chat (a mention attempt, FR-129, once it exists); and by credential. A report's credential is the one last recorded for its work before it: from `task.claimed` for building, `review.started` for a review, `job.claimed` for a job, or a later `credential.switched` naming that seat and that work, whose subject is the credential that took over. A report by an agent that connects on its own counts under "Agents that connect on their own". A credential that was removed shows as "Removed credential", with no provider, since no event carries a credential's provider. The section says that a run on a login reports tokens and no spend, so spend on logins is not known and is not estimated, and shows tokens beside every spend. It also shows each project's budget against its spend and the tasks whose spend has reached their cap, which are totals for all time, not for the period. |
| FR-165 | By agent shows one row for each seat that has a figure in the period, a removed one marked removed: its working time (working steps naming it), the tasks it built that reached Done (it wrote their last `task.submitted`), the reviews it ended (`reviews.reviewer_seat_id` of the reviews whose verdict event is in the period), the share of its built tasks Done at the first review, its share of build time on a criterion (FR-160), the tokens and spend it reported (`cost.reported` it wrote), the interruptions of its runs (FR-163) and its restarts. |
| FR-166 | Outward actions counts, for the period, the `action.requested` events and the actions' outcomes: `action.approved`, split by approver, the owner or the orchestrator (the event's actor); `action.reported_done`, `action.marked_done`, `action.waived`, `action.stopped`, `action.withdrawn` and `action.revoked`. It shows the median time from an action's `action.requested` to its `action.approved`, and counts the approvals the owner overturned (`action.overturn_recorded`) and the orchestrator's answers the owner overturned (`question.overturned`). |
| FR-167 | Work in progress shows the tasks that are neither Done nor Cancelled at the time of the read, whatever the period, under the project filter: how many are in each step kind now, and a list, longest first, of each task's open step, in plain words, with the time since it opened (`task_steps.opened_at` of the open row). |
| FR-168 | The figures come from one owner read, `GET /v1/owner/analytics`, with the period, the Mac's time zone and the project, answered from one snapshot of the log with set-based queries and the database time it was read at. It does not call the existing per-rule or per-task reads, which open their own snapshot or query once per check or per task. It returns ids and figures and the names and titles the screen shows, and never a secret, a prompt, a reviewer's notes, an event payload or a credential's account email. A credential is named by the name the owner gave it, which the Credentials screen already shows. Content the owner deleted shows as "Content deleted" while its figures stay. Over All time it answers within 2 seconds at the 95th percentile, measured over 100 requests on the seed [docs/analytics/PRD.md](analytics/PRD.md#speed-seed) specifies, which has 10,000 tasks. |
| FR-169 | Each figure that counts tasks opens the list of those tasks, and each opens its task page. Where the definitions match, the figures agree with the reads that already exist: for one task, its step time by kind equals the steps of its Timing section; over All time, a rule's attempts, times, results and overrides equal `bin/rails leverage:rule_timing`, and the recovery times of interruptions that name no job equal `bin/rails leverage:recovery_times`. |

## Directing agents

Directing agents is six features that let the owner direct many agents without supervising each one. They are:

- a live view of the agents;
- a chat where the owner delegates work to agents by name;
- suggested solutions in Needs you;
- dependency tags on tasks;
- a command menu;
- saved views with a list layout and labels.

The owner accepted the six features on 2026-12-01. The owner kept every choice made in writing them down; each is stated in its requirement. The design, the reasons and the build order are in [docs/directing/PRD.md](directing/PRD.md). They come after version 1, as milestone 8, and the release acceptance criteria do not include them.

Screens follow the owner-facing copy rule under [What the app shows in version 1](#what-the-app-shows-in-version-1). They say "agent", never "seat", and "waiting on you", never "hold".

### The live agent floor: functional requirements

| ID | Requirement |
| --- | --- |
| FR-121 | The optional [agent globe](themes/PRD.md#agent-globe) mirrors the same seats and selection alongside the live floor. The Agents tab opens to a live floor: one card per enabled seat, with its name, role, provider, model, effort and one state. A seat takes the first of these states that applies. **Waiting on you**: the task the seat holds or reviews has an open hold that the Holds table puts in Blocked, or an open Needs you item about that task or its project. A recommendation job does not count the item for which it is writing a solution. **Waiting for an account**: the seat's task waits only on `credential_limit`; the card names the account and its reset time, or says that no reset time is known. **Paused.** **Stopped**: a seat the app runs that is not running. **Not connected yet** or **Not connected**, as FR-050 computes them. **Starting a task**: the seat has a provisional claim whose checks are running. **Doing a job**. **Reviewing**. **Working**. **Replying in chat**: the seat has an open mention attempt (FR-128) and holds no other work. **Idle**. Whatever its state, the card also shows the connection and restart status of FR-050, and a reply in progress as a second line. The roster's Connect, Change, Remove and permission controls stay on each card's menu. Disabled seats are listed below the cards, collapsed, by name. |
| FR-122 | A card for a seat that holds work names it. For a task it shows the title, the project, the criterion last announced as started, the count of passed builder criteria out of all builder criteria, the time since the seat's current claim or fresh lease began, and the task's reported spend. For a provisional claim it shows the title and "Checks running". For a review it shows the task's title and the time since the review was claimed. For a job it shows the job's kind and, when the job names one, the task's title. A seat that may build and holds nothing shows "Next build task". That is the Ready task `POST /v1/tasks/claim-next` would pick for it, computed from committed state with every due lease expiry counted as applied. It is read without polling as the seat, reserving the task, running a gate or writing an event. A seat with no eligible Ready task shows "No task it can take now". Spend is always labelled as reported. |
| FR-123 | Cards are ordered by state, in FR-121's order. Waiting on you comes first, oldest wait first. Starting a task, Doing a job, Reviewing, Working and Replying in chat are each ordered by the time the work began. A Waiting on you card shows the oldest open Needs you item of that task or its project, with its numbered options (FR-137), and says how many more are open. Picking one there is the same as picking it in Needs you, with the same binding to the item. When the hold has no Needs you item, the card says why the task waits, in plain words, and offers Open task. A summary line above the cards counts the seats in each state that has any. It also shows the reported spend since midnight on the owner's Mac, workspace spend included (FR-129), and the tasks that reached Done since then. |
| FR-124 | While the Agents tab is open, the floor reflects a committed event within 5 seconds and a time boundary, such as the FR-050 connection window, within 5 seconds of crossing it, with no refresh by the owner. Opening it writes no event and changes no state. Its server query answers within 200 ms at the 95th percentile, measured over 100 requests with 50 seats and 10,000 tasks. |

### The chat and delegation: functional requirements

| ID | Requirement |
| --- | --- |
| FR-125 | The optional [workspace composer](themes/PRD.md#floating-workspace-chat) on Agents uses the same audience, access checks and draft. A Chat tab, below Needs you in the left pane, holds one chat for the whole workspace. The owner posts messages and agents post replies. A message holds up to 4,000 characters after surrounding whitespace is trimmed and must have text left. Typing # in the message field attaches one task, picked from a search of task titles. A line above the field says that every connected agent can read the chat. Posting writes `chat.message_posted`, whose payload holds identifiers only. Messages show oldest first, with the author, the time and the attached task's title and state. Lines the app adds under a message, such as "Claude hasn't replied yet", are display only: they are not chat messages and no agent reads them. |
| FR-126 | Typing @ in the message field lists the enabled seats by name, with role and a state from FR-121. Picking one inserts a mention bound to that seat's id, not its name. A message may mention up to 5 seats. The message, its mentions and any delegation or task request it carries (FR-133, FR-135) commit in one transaction, with `mention.created` for each mention. Agents mention through the reply call's `mentions` list (FR-154), never by typing an @name, which shows as plain text and opens nothing. |
| FR-154 | An agent may mention only the owner and the orchestrator. A seat whose role is Orchestrator may also mention any enabled seat. A General seat has that right only in an attempt that answers a mention routed to it as the orchestrator. The server checks the right against the attempt when the reply posts. A seat without the right to name other seats gets `forbidden` for the entire reply. An agent mentions in its reply, chat or task, by listing in the reply call's `mentions` the alias `owner`, the alias `orchestrator`, or seat ids. The list holds up to 5 entries, never typed @names. The attempt's material lists the aliases it may use. For an attempt with the right to mention any seat, it also lists the enabled seats' names and ids. A mention of the orchestrator opens for one enabled seat other than the replying seat that may take orchestrator jobs and has declared `mention`: an Orchestrator seat before a General one; within each, a seat whose reply runs with a flag meant to restrict its tools (its harness descriptor's `reply_restricts_tools`, or a seat that connects on its own) before one whose reply runs with full tools, such as Antigravity's; and among those the one that polled most recently. With none, the reply still posts, and the chat shows that no orchestrator could take it. Every mention, the owner's included, records the owner's message it descends from and its billing project, copied from the mention its reply answers. Under the workspace lock the server removes duplicates and admits the entries in order. A named seat from this workspace that is the replying seat, is disabled or has been removed returns `invalid_state` for its entry and uses no quota. Unknown ids and ids from another workspace refuse the entire reply with `invalid_state`. An entry is refused `mention_limit` when 3 agent mentions already descend from that owner message, or when agents made 20 mentions in the workspace in the last 60 minutes. A withdrawn or dismissed mention still counts. A refused entry opens nothing, the reply still posts, and the reply call returns each entry's outcome, the same on a retry with the same key. An agent-made mention's material is the reply that made it and, when it names a task, that task's title and state. A seat gets a task's full material only through the owner's own task mention, or because it holds or reviews that task. A mention of the owner opens an entry under "{agent} mentioned you" in Needs you, one group per seat. Each entry keeps its source (the chat or a task) and offers Dismiss. It offers Reply while that agent is enabled and still in the workspace. Reply posts the owner's text where the mention came from, mentioning that agent, and both close only that entry. The group closes with its last entry. |
| FR-127 | Every enabled seat may read the chat, whatever its role, through `GET /v1/chat`. The call returns the newest 50 messages, or the 50 before a given message. An attached task appears only as its title and state. The Roles table gains this read for every role. A seat reads nothing else through the chat. Chat text is never part of a job's material, a briefing or a verdict's input, so it cannot supply the authority for an approval, an answer or a check. |
| FR-128 | A seat declares that it can reply to mentions with `POST /v1/seat/capabilities`, listing `mention`, and `propose_solutions` for FR-139 and `image_tool` for FR-038. The declaration replaces the seat’s full capability set and writes `seat.capabilities_declared`. It is kept until the seat declares again. The reference runner declares `mention` only for a harness whose reply isolation is verified or best-effort (FR-131), and `image_tool` only for a harness whose descriptor says it has an image tool (FR-038). The MCP server declares it, and the join instructions tell other agents how. Only a seat that has declared it, and is enabled and not paused, is offered a mention or may start one; a seat the app runs also needs a harness with verified or best-effort reply isolation, whatever it declared. `GET /v1/next` gains the kind `mention`. It is true when a mention for this seat is waiting with `rearm_required` false, and its id is the mention. It clears when the mention is started, replied to or withdrawn, and it comes after `rework` and before `job` in the order of kinds. Replying has three calls, and a fourth ends an attempt that cannot be answered. `POST /v1/mentions/{id}/start` opens an attempt for 10 minutes, writes `mention.started` and returns an attempt id. A start while an attempt is open is refused `invalid_state`. `GET /v1/mentions/{id}?attempt=` returns the material for the open attempt. For a chat mention the material is the opening message's id, text and author, the attached task's title and state, and the 20 messages before it. A task mention's material is in FR-132. `POST /v1/mentions/{id}/reply` posts one reply of up to 4,000 characters for that attempt. It writes `mention.replied`, and for a chat mention also `chat.message_posted`. Repeating the reply with the same key returns the first outcome. A reply for an attempt that is no longer open is refused `invalid_state` and changes nothing. Decided by the owner on 2026-12-04 ([question 45](IMPLEMENTATION.md#questions-for-the-owner)): when the run for an open attempt failed, returned nothing the seat can post, or its reply or task request was refused or not taken, the seat calls `POST /v1/mentions/{id}/fail` for that attempt, which ends it at once as failed rather than at its deadline. When the seat cannot read the answer to its reply or task request, it reads the server's record of that command by its key before it sends a failure. The seat sends no call of an attempt after the attempt's deadline, which ends whatever the server has not taken by then, and it never holds a failure back for the attempt's cost report. Repeating it with the same key returns the first outcome, and a failure for an attempt that is no longer open is refused `invalid_state`. A task request the API refuses, such as `add_task_limit`, does not end the attempt: the seat still posts its reply, without the task. A task request rejected as invalid or not taken ends it as failed. An attempt that ends without a reply writes `mention.attempt_ended`, and the mention returns to waiting with `rearm_required` true. It is not offered again until the owner chooses Ask again under the message, which sets `rearm_required` false for the same waiting mention with `mention.rearmed` and counts no new mention, so an unfinished run never pays for a second run on its own. A seat other than the one mentioned is refused `forbidden` on every one of these calls. A mention that is withdrawn or already replied to is refused `invalid_state`. Both follow the existing refusal order. Replying needs no lease and is not work the seat holds, so the seat keeps any task, review or job it holds. A mention of a seat that has not declared `mention` shows under its message: "This agent can't reply in chat until it's updated". |
| FR-129 | When a mention opens, it records its billing project: for an agent's mention, its parent's (FR-154); otherwise the project of the attached task for a chat mention, the task's project for a task mention, or none. While that project is paused, the mention is not offered and a start is refused `invalid_state`. Each attempt reports its tokens and spend with the attempt as the subject of `cost.reported`, once, whether it ends in a reply or not, and a late report counts only for its own attempt. Spend with a billing project counts toward that project's budget, under the project budget rule as any spend does, and never toward a task's own cap. Spend with none is workspace spend: shown in reported spend and counted toward no budget. When an attempt's run meets a provider limit or a sign-out, the helper reports it against the attempt, never against the seat's task, review or job, and the attempt ends. Start records the run's credential id in `mention.started`, or null for a seat that connects on its own. A helper report, including a late one, must name the attempt's seat and its captured credential. A reply never renews, pauses or releases a lease on other work, and nothing hands off for a reply. |
| FR-130 | A mention still waiting after 10 minutes stays open. Under its message the app shows that the agent has not replied, with the agent's FR-121 state, and offers Ask another agent, which opens the @ list. The original mention stays open until the owner withdraws it. The owner can withdraw a waiting or started mention, which writes `mention.withdrawn`. A paused seat is offered no mention and may start none until it resumes. Disabling or removing a seat withdraws its waiting and started mentions. Cancelling a task, or deleting its content, withdraws the mentions on it, and a mention cannot open on a task that is Cancelled or whose content was deleted. A reply already posted stays, with its author's name. |
| FR-131 | The reference runner answers a mention with one run of the provider's tool. The run happens in a new, empty temporary folder, with the seat token absent from the tool's environment and the briefing telling the agent to answer in text only and use no tool. The runner process that starts the tool still holds the seat token, so a tool that is not held to reading could reach it. Its harness descriptor states its reply isolation. It is verified when the maintainer's check recorded that the tool's file, shell and MCP tools, hooks and plugins are off. It is best-effort when the tool runs with what it offers instead, which the owner accepted on 2026-12-03 for every shipping harness ("Allow best-effort"; "I want anti-gravity and grok to work"): best-effort isolation is not verified, and the tool may still read files, run a shell, load hooks and plugins or reach MCP servers, depending on the harness. All five shipping harnesses are best-effort today, and none is verified. Claude Code, Codex and opencode run with their tool's read-only flags. Grok runs with its plan mode, which answered a plain prompt in one maintainer run on 2026-12-03 (grok 1.0.100); whether it turns every tool off is not verified. No flag turns off Antigravity's file and shell tools, and it runs with the owner's own Antigravity settings, so its reply runs with full tools in an empty temporary folder. While the owner's chat message or task comment mentions an agent, a line under its field says that an agent the app runs replies with best-effort isolation, and that one whose tool has no read-only mode, such as Antigravity, replies with its tools on. A harness with neither does not declare `mention`, and the server neither offers nor starts a mention for a seat the app runs on it. The runner reads the material, quotes it as data with its output markers neutralised (FR-047), and posts the reply itself. For a New task request (FR-135), the run returns the reply and a task proposal in a fixed shape: a title, details and criteria. The runner validates the proposal, adds the task with `POST /v1/tasks` naming the mention, and then posts the reply naming the new task, each with its own idempotency key. A retry after the task was added finds that same task. The join instructions tell an agent that connects on its own to answer from the material only, in text only, in a fresh context where its client allows, and that a reply carries out no command. Leverage cannot enforce that for such an agent, which the Risks table records. |
| FR-132 | In a task's Comments the owner can mention a seat in the same way. This is a task mention. Its material is that task's contract, criteria, evidence, comments and work reference, which the seat may read through `GET /v1/mentions/{id}` until the mention closes, as a reviewer may. The reply is posted through the mention reply call, never the comment call. In one transaction it writes `comment.added` on that task and `mention.replied`, and it never reaches the chat. It does not renew a lease, whatever the comment rule says. |
| FR-133 | A task has an owner, who is always the workspace's owner, and a delegate, which is Any agent or one named seat. The task page shows both, and the board card shows a named delegate. The owner sets or clears the delegate on the task page, in the command menu, or in the chat. In the chat the owner attaches a task to a message that mentions exactly one seat and turns on Delegate. A delegate can be set only while the task is in Ideas, Backlog or Ready, with no provisional claim and no pending claim. The owner can clear a delegate on any task that is not Done or Cancelled and has no provisional or pending claim. Clearing preserves any current lease. Otherwise the change is refused `invalid_state`. The seat must have standing to build the task: enabled, a role that builds, Work on tasks and Deliver tasks on, at or above the task's minimum strength rank, and, for a General seat, not having reviewed the task. Otherwise the change is refused `not_eligible`, which this command may now return. Each change writes `task.delegated` or `task.delegation_cleared`. While a task has a named delegate, no other seat is offered it or can claim it. A task that returns to Ready after a failed review or a lost lease is again offered only to its delegate. While the delegate is busy, paused or without an available account, the card says "Waiting for {agent}". The card and the task page offer Let any agent take it. |
| FR-134 | On a task that is not Done or Cancelled, the delegate is cleared, writing `task.delegation_cleared` with a reason from this fixed list. `owner_cleared`. `seat_removed`. `seat_disabled`. `cannot_build`: its role, its permissions or its own strength rank changed so it no longer has standing. `gave_back`: the delegate released the task, which a lease expiry does not count as. `escalated`: any command raised the task’s minimum strength rank above the seat’s, including Complete contract, Edit contract and review escalation. On a Done or Cancelled task the delegate stays as history, and a removed seat keeps its id and name there. Delegation changes who may build and nothing else. The review rules, the provider rule among them, the round limit, rework and outward actions go on as for any task. |
| FR-135 | With exactly one seat mentioned, the owner can turn on New task in the message and pick its project, or none, before sending. The message then carries one task request. That seat, if its permissions include Create tasks, may add one task with `POST /v1/tasks` naming the mention. The task goes into the project the owner picked, including no project, whatever work the seat holds. A supplied `project_id` that differs from the request’s project is refused `invalid_state`. Adding the task uses up the request in the same transaction. A second task naming the mention is refused `invalid_state`, and so is one naming a mention that is withdrawn or whose message was deleted. Awaiting the owner ([question 45](IMPLEMENTATION.md#questions-for-the-owner)): a task that also names the attempt it was proposed in, as `attempt_id`, is refused `invalid_state` unless that attempt is the mention's open one. The task takes the usual Add task path and limits, with one exception: the clause of `add_task_limit` about work that a seat added does not apply. The new task shows as a card under the reply. It is delegated to the seat when the seat has standing to build it, and otherwise to Any agent. A seat whose permissions lack Create tasks replies in text only, and the request lapses when the mention closes. |
| FR-136 | The owner can delete the content of a chat message, theirs or an agent's. Its text is removed and the message shows "Deleted". In the same transaction, `chat.message_deleted` records the id, the message's waiting and started mentions are withdrawn, and its unused task request lapses. A reply or a new task that arrives afterwards for one of them is refused `invalid_state`. Deleting a task's content also deletes the content of every comment and reply on it, and of the solutions, responses and notes on its Needs you items. Wherever a chat message attaches that task, its title shows as "a deleted task". The task's open mentions are withdrawn. |

### Suggested solutions in Needs you: functional requirements

| ID | Requirement |
| --- | --- |
| FR-137 | Each Needs you item lists numbered options: its suggested solutions, then Other, numbered last. A solution is a short sentence saying what the owner wants done. "I've added the Stripe test key to the project's settings" is one. "Raise the cap to $12" is one that carries a value. Each solution runs one of the item's choices from the Needs you choices table, which stays the one home for which choices exist, what each runs and what closes the item. At most one solution is marked Recommended, with a reason of one sentence. A pick is bound to the item, the item's revision and the values shown. Each server item starts at revision 1. The commands in its `revision_bumped_by` list in `needs_you.json` write `inbox.revised` with its id and next revision once per command when its displayed entries, notes, response status, recommendation, available choices or shown values change while it remains open. For a group of mentions this includes each admitted entry after the first and each removal before the last. Opening and resolving the item write their own events. The server refuses it `invalid_state` when the item is closed or has changed since it was shown, and runs nothing. A pick otherwise goes through the choice's own flow: an editor, a value field (prefilled with a suggested value, which the owner can change), a reason for an override, or a confirmation. It runs the command once, with an idempotency key. |
| FR-138 | `POST /v1/tasks/{id}/questions` and `POST /v1/tasks/{id}/access` accept an optional `solutions` list of two or three entries. Each entry has a text of up to 200 characters. For an access request, each entry also says whether it settles the request. A list of one, or of more than three, is refused with the interface schema's invalid-request code. A request without the list is accepted, as from clients built before it. The reference runner and the MCP server's join instructions supply it for every blocking question and access request. For a question passed on, each solution runs Answer with its text. A question without solutions shows "Go with your assumption: {assumption}" as its only solution when it has an assumption, and none otherwise. For an access request, a solution that settles it runs Mark the access granted with its text as the owner's note. That closes this request's hold only, and other access requests on the task stay open. A solution that does not settle it, such as "The key is on its way", is saved as the owner's response to that request, writing `access.response_saved`. The request stays open, and its hold with it. The asking seat reads the response through `GET /v1/tasks/{id}/access/{rid}`. On the first return of each response while the asking seat holds the task, an app transition keyed by the response id writes `access.response_read` exactly once. A former holder can still read through that call without marking the response read. `GET /v1/next` offers the asking seat the kind `answer`, with the request as its id, while that seat holds the task and the request's access hold stays open. The item shows "Saved" and then "Read by {agent}". An access request without solutions offers "I've granted this access", which settles it. Every access request also offers Cancel the task, numbered before Other. |
| FR-139 | Every other item about a task uses its choices from the Needs you choices table as its solutions, worded as outcomes. The wording and the values each choice needs are fixed in `needs_you.json`. A deploy approval binds the image digest and stays with the owner (FR-176). It has numbered choices and Other, with no recommendation or recommendation job. When any other such item opens (`inbox.opened`) with at least one choice, one `propose_solutions` job is queued for that revision of the item. It is offered only to a seat that may take orchestrator jobs and has declared `propose_solutions`, after every rule check job and question job waiting. An agent the app runs declares it only under the reply isolation of FR-131, verified or best-effort, and the server offers the job to a seat the app runs only on such a harness, which every shipping harness is today. It runs the job with that isolated invocation in a new, empty folder in the system's temporary folder, `leverage-recommendation-<id>`, outside its work root, and removes it after the run, as a mention reply's. That keeps a short relative path such as `../<task folder>` from reaching another task's work. It is no boundary: a tool that is not held to reading, such as Antigravity with full tools, can still reach the work root by an absolute path or a relative one that climbs to it. The seat token is absent from the tool's environment, but the runner process that starts it still holds the token. Its material is the item and its task, within that task's project. Its result names one of the item's choice ids as Recommended, with a reason of one sentence. For a choice that needs a value it may give one, within the bounds the choice allows. It runs no choice. It uses the check queue and run timeouts, its cost goes to the task's project, and it is withdrawn when the item closes or changes. A result for an older revision, or one naming a choice the item does not offer, is dropped. Until a result arrives the solutions show in table order, and the owner can pick one at any time. Items not about a task get no job. Items with no choices show what closes them and, where the table names one, a solution that opens the screen to act on, such as Open Agents. |
| FR-140 | Other is a text field. For a question, its text runs Answer. For an access request, it offers two buttons, Save response and Settle the request, which act as FR-138's two kinds of solution. For any other item about a task, its text is added as the owner's comment on the task (FR-046) and quoted to agents as FR-047 says. The item stays open and shows "Added to the task's comments" with what still closes it: one of its solutions, or, for an item that closes on its own, the table's closing condition. Other never runs an outward action and never changes one. A different outward action goes through stop, rework or a contract edit, as the item's own choices allow. For an item about a project, a seat or the workspace, each note is stored with its own id and time on the item. It writes `inbox.note_added` with ids only, shows in Needs you and Activity, and is sent to no agent. "Subscription payment failed" stays on the Mac only, as FR-018 says. It gets no job, its Other note is kept on this Mac, and its closing is unchanged. |
| FR-141 | An item about a task shows, above its options, these things: what is needed, in one sentence; the task's title and project; the agent involved; and what it tried, taken from the question, the access request, the failed check's reason or the stopped action's description. It also shows Open task. In Needs you, while no text field has focus and no sheet is open, a number key picks the focused item's option with that number, and Other's number focuses its field. A pick by key goes through the same flow and confirmation as a click. The focus follows a stable item id, so an item that closes or moves while the owner looks never passes a key on to another item. |

### Blocked and Warning tags: functional requirements

| ID | Requirement |
| --- | --- |
| FR-142 | A task can carry tags of two kinds, and a third, the Wait tag of FR-222, while its switch is on (proposed by the orchestrator under the owner's delegation, 2026-12-07). A **Blocked** tag says the work cannot go on until something is resolved. It reads "Blocked by {statement}" or "Blocked by {task title}", in the stop tone. A **Warning** tag says something the work must watch for but that does not stop it. It reads "Warning: {statement}" or "Depends on {task title}", in the wait tone. A task that is not truly blocked gets a Warning, never a Blocked tag. A tag either names one task or holds a statement of up to 200 characters. A tag that names a task shows on that task as "Blocks {title}" or "Affects {title}", and opens it when clicked. The owner adds tags, changes their kind and removes them, on the task page, in Add task, in Edit contract and in the command menu. A seat with Create tasks may add tags in `POST /v1/tasks`, and a tag it adds may name only a task it added itself in the same named project. A Blocked tag can be added, or a Warning changed to Blocked, only while the task is in Ideas, Backlog, Ready or Working. In In review or Finishing that is refused `invalid_state`, and the owner first edits the contract or returns the task for rework. Added in Working while a Submit is pending, it withdraws that Submit's checks and settles its key as refused `unblock_first`, and the task stays in Working. A Warning can be added until the task is Done or Cancelled. After that, its tags stay as history. Each tag has a revision. `task.tag_added`, `task.tag_changed` and `task.tag_removed` hold ids, the tag's kind and state, and its revision. A task has at most 20 tags. Tags may name tasks in other projects. |
| FR-143 | The whole set of tags in one command is checked inside the workspace lock, against the open Blocked tags that would result. A Blocked tag that names the task itself, or that would close a cycle of open Blocked tags, is refused `dependency_cycle`. That holds when such a tag is added and when a Warning is changed to Blocked. Blocked tags held by a Cancelled task are not counted when checking for a cycle. Open Wait tags (FR-222) count in the cycle check together with open Blocked tags, a Wait tag that names the task itself or would close such a cycle is refused `dependency_cycle` too, and Wait tags held by a Cancelled task are not counted, as Blocked tags are not (proposed by the orchestrator under the owner's delegation, 2026-12-07). A tag naming a task in another workspace, a second tag naming the same task, or a 21st tag is refused `invalid_state`. A seat naming a task outside its own added tasks in its project is refused `forbidden`. A refused Add task adds neither the task nor any tag. A Blocked tag naming a task that is already Done is added as resolved. `dependency_cycle` applies to owner and seat commands alike, and comes after `add_task_limit` in the refusal order. |
| FR-144 | A task with open Blocked tags can be claimed as usual. While a Blocked tag is open, Start criterion, Pass criterion and Submit are refused `unblock_first`. In the refusal order it comes after `briefing_changed` and before `criteria_incomplete`. The reference runner checks for open Blocked tags after a claim, a handoff, a rework lease or a changed briefing, and before it runs any criterion. A Blocked tag is resolved, writing `task.tag_resolved` with its source, in one of three ways. When the task it names reaches Done, every open Blocked tag naming it on a task not Done or Cancelled resolves, in the same transaction, with that event's id. When the holder resolves it, through `POST /v1/tasks/{id}/tags/{tid}/resolve`, it gives the tag's revision and evidence, as for a criterion. When the owner resolves it, or removes it. When the holder finds the work can go on, it changes the tag to a Warning through `POST /v1/tasks/{id}/tags/{tid}/downgrade`, with the tag's revision and a reason that must have text. Both calls need the holder's live lease, refuse a stale revision `invalid_state`, and repeat with the same key to the same outcome. A Blocked tag whose named task is cancelled stays open until it is resolved, removed or changed. A builder that cannot unblock may ask a blocking question, which the existing question rules route, or request access. The runner asks at most once per lease, tag and revision. Otherwise the builder gives the task back with the release reason `blocked`. The release records the complete set of open Blocked tag ids and revisions. A blocked release with none is refused `invalid_state`. The same seat is then not offered that task again until that set changes or the owner offers it again. On a Ready task with that exclusion, “Offer it to {agent} again” writes `task.offered_again` with the task and every seat currently excluded by a blocked release. The owner offers the task to all of them together. Under the workspace lock the submitted seat ids must match the complete current set of excluded seats. An empty, partial or stale set is refused `invalid_state`. The Finishing command stays separate. Other seats may take it, and claim-next and "Next build task" follow the same rule. A Blocked tag is not a hold. The task stays in its lane, its steps are unchanged, and no Needs you item opens for the tag itself. Its card shows the open Blocked tags, and "{agent} is unblocking" while a seat holds the task. A resolved tag shows how it was resolved, and the reviewer's material includes it. Warning tags never refuse anything. |
| FR-145 | A builder's briefing lists the task's tags, Blocked first, with each statement or each named task's title and state. For a named task in the same named project it also gives that task's work reference and the handoff note of its last submit, read when the briefing is built. The instruction to resolve Blocked tags first is the runner's and the join instructions' own trusted text. Statements, titles, handoff notes and resolution evidence are quoted as task material with their output markers neutralised (FR-047). They grant nothing: unblocking happens within the holder's lease and the task's work reference. An outward action needs its own approval, as always. The briefing hash covers the open Blocked tags only: their ids, the task or statement each names, and their revisions. Adding, resolving, removing, downgrading or changing a Blocked tag changes the hash, and a Warning does not. Named tasks' work references and notes are outside the hash, as the work reference is, and no stored command outcome keeps them. The Roles table gains this read for a builder and for a reviewer of the task. |

### Waiting for other tasks: functional requirements

A plan of several tasks can say which must be Done before another is offered,
so the owner does not release it in waves by hand. These requirements are
proposed by the orchestrator under the owner's delegation, 2026-12-07. The
design is in
[ADR 0047](adr/0047-waiting-for-other-tasks-as-a-tag-kind.md), Proposed.

| ID | Requirement |
| --- | --- |
| FR-222 | A task can carry a third kind of tag, a **Wait** tag, which names one task and never holds a statement. It reads "Waits for {task title}" in the wait tone, with the named task's state, and shows on the named task as "Comes before {title}", which opens it when clicked. The owner adds, changes and removes Wait tags where FR-142 lets the owner add tags: the task page, Add task, Edit contract and the command menu. A seat with Create tasks may add them in `POST /v1/tasks`, under FR-142's rule that a tag it adds names only a task it added itself in the same named project, so an agent's plan can add its steps in order, each waiting for the one before. A Wait tag can be added, or another tag changed to Wait, only while the task is in Ideas, Backlog or Ready with no holder, or by Edit contract, which returns the task to Backlog. In Working, In review or Finishing that is refused `invalid_state`, so an open Wait tag and a holder never exist together. A Wait tag naming a cancelled task is refused `invalid_state`, and one naming a task that is already Done is added as resolved. FR-143's checks apply to Wait tags as to Blocked tags: one naming the task itself, or one that would close a cycle of open Wait and Blocked tags taken together, is refused `dependency_cycle`. They count toward FR-142's limit of 20 tags and its one tag for each named task. `task.tag_added`, `task.tag_changed`, `task.tag_removed` and `task.tag_resolved` carry the kind `wait`. Wait tags have a switch of their own in the API, off by default, which the app cannot set and the server's operator sets ([Deployment](DEPLOY.md#the-wait-tag-switch)). While it is off, the task page reports that Wait tags are not offered, so the Mac offers no Wait kind, and adding a Wait tag, or changing a tag to Wait, is refused `invalid_state` for the owner and for a seat alike. Turning it off releases nothing: Wait tags already open stay open and keep their tasks from being offered, still resolve when their named task is Done, still open FR-224's item when it is cancelled, and the owner can still resolve or remove them, and change them to another kind. (proposed by the orchestrator under the owner's delegation, 2026-12-07) |
| FR-223 | A task with an open Wait tag is not offered for claim. Claim-next, "Next build task" on the floor and the delegate's offer skip it, and a Claim that names it is refused `not_eligible`. Escalation does not offer it, and the checks that open an item because no agent can build or review a task leave it out while it waits; they read it again once its last Wait tag resolves or is removed. It stays in its lane with its steps unchanged, and the wait is not a hold and opens no Needs you item of its own; its card says "Waiting for {n} tasks" and lists them. When the named task reaches Done, by any path that writes `task.done`, a deploy receipt among them, every open Wait tag naming it on a task not Done or Cancelled resolves in the same transaction, writing `task.tag_resolved` with the source `named_task_done` and that event's id, as FR-144 resolves Blocked tags. The task is offered once it has no open Wait tag and is otherwise eligible. The owner can also resolve a Wait tag, which offers the task without waiting, or remove it. No agent resolves or changes a Wait tag: no seat holds the task while one is open. A builder's briefing lists resolved Wait tags among the task's tags, with each named task's title and state, as FR-145 says. They are outside the briefing hash. (proposed by the orchestrator under the owner's delegation, 2026-12-07) |
| FR-224 | When a task is cancelled, every task not Done or Cancelled with an open Wait tag naming it gets the Needs you item "Waits for a cancelled task", about the waiting task, with no hold. One item is open for each waiting task, and it lists every cancelled task the task still waits for. A later cancellation adds to the open item and revises it. Its choices are Remove the wait, which removes the Wait tags naming cancelled tasks so the task is offered when no other open Wait tag remains, Open the task, and Cancel this task. Other adds a task comment. It closes on its own when no open Wait tag on the task names a cancelled task, or when the task is cancelled or its content is deleted. The Wait tag stays open until then, so the task is never offered on a cancelled task's account. Cancelling a waiting task cancels nothing else, and the tasks that wait for it get their own items. The item and its choices are in the [Needs you choices](#needs-you-choices) table and `needs_you.json`. (proposed by the orchestrator under the owner's delegation, 2026-12-07) |

### The command menu: functional requirements

| ID | Requirement |
| --- | --- |
| FR-146 | Command-K and Command-F each open the command menu anywhere in the main window, and the main window has no other Find. The menu's search field accepts typing within 100 ms of the key press. With nothing typed, it lists the open Needs you items, oldest first, then the screens. Typing searches the titles of tasks, projects, saved views and labels, agents' names, screens and actions. It shows up to 20 results grouped by kind. Escape closes it. Search runs on the server over titles and names, not details or comments. It answers within 200 ms at the 95th percentile. That is measured over 100 queries, each the first word of a task title drawn with a fixed seed from a fixture of 10,000 tasks. |
| FR-147 | With a task selected on the board, in the list or on the task page, the menu offers these actions on it, each as its state allows: Open, Delegate to {agent}, Let any agent take it, Change priority, Move to project, Add tag, Remove tag, Resolve tag, Set labels, Hold, Resume, Draft contract, Cancel, and Open in Needs you. With a Needs you item focused, it offers that item's numbered options. Each action goes through the same flow, confirmation and idempotency key as its button, bound to the task or item id it was opened on. |
| FR-148 | Command-N opens Add task. In the board, the list and Needs you, the up and down arrows move the selection and Return opens it, while no text field has focus and no sheet is open. The menu shows each action's shortcut beside it. |

### Views, the list and labels: functional requirements

| ID | Requirement |
| --- | --- |
| FR-149 | The optional [expandable rows](themes/PRD.md#expandable-task-rows) show read-only task details in place. The Task board has Board and List layouts, chosen in its toolbar. The list has one row per task, or, grouped by label, one row per task in each of its label groups. The columns are priority, title with a state chip and its tags, project, labels, agent, time in its current state, and reported spend. Everywhere on the Task board, in its Agent filter, in a view's agent filter and in the list's agent column, a task's agent is the seat holding its work, else its builder, else its delegate. The list can be grouped by state, project, agent, label or priority, or not at all, and sorted by priority, time in state, last change or spend. Grouped by label, a task without labels shows under No label, and each group's count counts each task once. |
| FR-150 | Priority shows on every board card and list row as a three-bar mark for low, normal and high. Changing it is the existing owner command. |
| FR-151 | The workspace has labels. Each has a name of up to 32 characters, unique ignoring case, and one of eight fixed colours. Labels sort by name. The owner creates, renames, recolours and removes labels, writing `label.created`, `label.changed` and `label.removed`. Removing a label removes it from every task in the same transaction, and replay does the same on `label.removed`. A task has up to 10 labels. An 11th is refused `invalid_state`. The owner sets labels on the task page, in Add task, in the list and in the command menu, which writes `task.labels_changed` with label ids only. A seat with Create tasks may set existing labels by name in `POST /v1/tasks`, but cannot create one: an unknown name is refused `invalid_state`. |
| FR-152 | A saved view has a name, filters, a layout, a grouping and a sorting. The filters are projects, agents, delegate, states, labels, priority, waiting on you, has an open Blocked tag, and time in state of at least some hours. Values in one filter combine with or, and filters combine with and. A Views heading in the left pane, above Projects, lists the views, each with the count of distinct tasks it matches, using the list's own query. That count includes cancelled tasks only when the view asks for them. The owner saves the board's current filters as a view, and renames, reorders and removes views, writing `view.saved` (on every save, rename or reorder) and `view.removed`. A view whose label filter names a removed label matches nothing and says so until edited. Each workspace gets three views once, when it is created or first upgraded: Waiting on you, Blocked, and No change for a day (no state change in 24 hours, not Done or Cancelled). A view the owner removed is never added back. |
| FR-153 | Time in state is measured from the database time of the task's last state change. A view's tasks and count follow a committed event within 5 seconds, and a time threshold within one minute, while the app is open. Opening a view changes no state. Export Workspace (FR-085) also holds each task's delegate, tags and labels, the label list, the views, and the chat (each message's author, time and text, and the task it attaches), and none of the content the owner deleted. |

### Outward actions an agent adds: functional requirements

An agent that orchestrates delivery can add a task that ends in pushing a branch, opening a pull request and merging it once CI passes, so that no one has to land finished work by hand outside Leverage. Each of those is a Publish action. The review still passes before any action is requested, and every action an agent adds waits for the owner's own approval, as Deploy a live app does: no orchestrator or other seat approves it. All three requirements ship behind one server switch that is off until the owner accepts them, so nothing the owner sees changes before then.

| ID | Requirement |
| --- | --- |
| FR-210 | The API reads one switch, `LEVERAGE_AGENT_ACTIONS_ENABLED`, from its own environment; it is on only when its value is exactly `true`, and off when unset or anything else. No owner, seat or helper command, no workspace setting and nothing the Mac app writes can set it, and the app's launcher and compose files never pass it. While it is off, new agent-added actions and new conditions are refused, and nothing else changes: an agent's Add task that names `actions` is refused 422 `invalid`, as the request schema refused it before the field existed; a contract from any caller that sends an action id or a condition for a task that has no agent's action and no condition, gives a condition to an action that had none, or changes a condition's text, is refused 422 `invalid`; Connect refuses a new seat with Add outward actions on, and Change refuses a change of it from off to on, each with 422 `invalid`; Change accepts it unchanged or turned off, and a request that leaves the permission out leaves it as it was, never counting as off; the join instructions say nothing of the permission, and the agents' MCP tools are listed as they were before the switch existed; a builder's Start action takes no evidence and needs none; Add task records no task it was added from, and `review.assign` excludes no seat beyond those it excludes today (FR-211); and the owner's reads report the switch off, so the app hides the Add outward actions switch and the field that adds a condition. Turning it off after use leaves what was added in force: an action an agent already added keeps its agent mark and still waits for the owner's approval (FR-212), and an existing condition is still shown on the task page, the approval item and the builder's briefing, and sent back unchanged by the contract form, which may remove it but not change it; the builder is not asked for its evidence at Start action. The contract form marks an action an agent added and says that changing its kind or description makes it the owner's, which the approval policy or an orchestrator may then approve. An owner's Edit contract that resends an existing condition unchanged, or removes it, is accepted, and keeps the action's mark as FR-211 says. (proposed by the orchestrator under the owner's delegation, 2026-12-07; the switch-off behaviour revised by the orchestrator under the owner's delegation, 2026-12-07, in #470) |
| FR-211 | A seat has a fourth permission, Add outward actions, off for a new seat and for every seat connected before it existed; the owner turns it on or off in Connect or Change, and the join instructions say whether the seat has it. An enabled seat with Create tasks and Add outward actions may send `actions` in `POST /v1/tasks`, in the shape the owner's contract form sends, each with an optional condition (FR-212). Only Publish and Send may be added; Pay, Delete and Deploy a live app are refused 422 `invalid`. A body that names actions from a seat without the permission is refused `forbidden`. The actions are written by the same Complete contract, so `task.contract_changed` lists them in `added_action_ids` with the seat as actor, and the task log, Activity, the task page and the approval item name the seat that added each one. An action keeps its agent mark until the owner's Edit contract changes that action's kind or description, which makes it the owner's; an edit that changes or removes its condition, changes anything else, or moves the action to another position, keeps the mark and the action. A contract identifies each existing action by its id. Actions sent with an id are matched first; an id that names no action of this task, including one of another task's action, or an id sent twice, is refused 422 `invalid`. Then each action sent with no id is matched to an existing action not otherwise matched that has the same kind, description and condition, in contract order, and keeps that action's row and mark; only an action that matches none is new. An agent's Add task that sends an action id is refused 422 `invalid`. The owner's contract form sends each existing action back with its id, and a planner's draft still never changes the actions: it sends each existing action back with its id, kind, description and condition unchanged. Turning the permission off removes no action already added. The limits of an agent's Add task apply unchanged. While the switch of FR-210 is on, the task records the task it was added from: the task of the seat's held work, or else of its latest task or review claim, as the Add task limits read it, or none; and besides the seats that have held it, no seat that added the task, or added or held the task it was added from, reviews it: `review.assign` excludes them, and when no other reviewer is eligible, No reviewer is eligible opens as for any task. While the switch is off, neither applies. (proposed by the orchestrator under the owner's delegation, 2026-12-07) |
| FR-212 | An action an agent added is requested only when the review passes, as any action, and gate rules at `action.requested` run for it as for any action. Then it always holds the task with `owner_approval`, as Deploy a live app does (FR-176): the approval policy does not run for it and no approval job is queued, so no orchestrator or other seat approves it, and a seat's approval or override of it is refused `forbidden`. Like a deploy approval (FR-139), its Approval item has numbered choices and Other with no recommendation: no `propose_solutions` job is queued for it, and a recommendation result that names it is dropped, so no seat can show a recommended choice on it. An outward action other than Deploy a live app may carry a condition of up to 500 characters, set by the owner's contract form or by an agent's Add task. A condition is advisory: Leverage cannot verify it, and the server never evaluates or opens it. A merge that must wait for CI relies on the code host's own branch protection, such as required status checks. The task page, the approval item and the builder's briefing show the condition beside its action, and the Approval item of an action with a condition reads, under it: "Leverage does not check this condition. The builder checks it only after you approve, just before it starts the action, and its evidence then appears on the task page. To make a merge wait for CI, use your code host's branch protection." Before it announces the start of an action that has a condition, the builder checks it and sends its evidence with `start_action`: an `https` link or a note, refused as criterion evidence is when it carries sign-in details. While the switch of FR-210 is on, a start without evidence of an action that has a condition is refused 422 `invalid`; while it is off, a start takes no evidence (FR-210); the action records the evidence in `start_evidence`, and the task page and Activity show it to the owner, marked as the builder's own report. When the condition does not hold, the builder does not start the action: it may check again while it heartbeats, and when it cannot wait it asks a blocking question that names the condition, which the question rule routes as any. A recommendation result whose contract would remove, re-create, re-describe or change the condition of an action an agent added, or add another action of its kind and description, is dropped, so only the owner's own contract form changes one. (proposed by the orchestrator under the owner's delegation, 2026-12-07; revised by the orchestrator under the owner's delegation, 2026-12-07, in #470) |

The new columns are in the [Data model](#data-model) table; the action holds the condition's evidence in `start_evidence`.

One residual is not covered: the exclusions compare seats, so one agent connected as two Prompt seats is two seats to Leverage, and could build or add a task with one and review it with the other. The owner's approval of every agent-added action is what still stands between it and an outward action.

### What directing agents adds to the data model

| Table | Holds | Key fields |
| --- | --- | --- |
| `chat_messages` | The workspace chat | Author kind (owner or seat), author seat id for a seat, text, attached task (optional), the mention it replies to (optional), task request (project, used), created at, deleted at |
| `mentions` | One row per admitted target (a seat or the owner) | Who mentioned (the owner or a seat), the owner's message it descends from, whether a General seat was routed it as the orchestrator, the chat message or task comment that opened it, seat, task for a task mention, billing project, state (waiting, started, replied, withdrawn), whether Ask again is required, reply (a chat message or a comment), `reply_outcomes` with the outcome of each entry in the reply, opened at, closed at |
| `mention_attempts` | Each attempt to reply | Mention, attempt id, run credential id (null for a seat that connects on its own), opened at, ends at, ended at, how it ended (replied, timed out, interrupted, or failed), tokens, spend, whether the run reached its ceiling |
| `seat_capabilities` | What a seat declared it can do | Seat, capability (`mention`, `propose_solutions`, `image_tool`) |
| `task_tags` | Blocked, Warning and Wait tags | Task, kind (blocked, warning, or wait, FR-222, proposed by the orchestrator under the owner's delegation, 2026-12-07), the task it names or its statement, state (open or resolved), revision, resolution source (holder, owner or the named task's Done) with its evidence or causing event, a downgrade's reason, added by (owner or seat), added at, content deleted at. Unique on a task and the task it names |
| `tag_release_exclusions` | A seat that gave a task back as `blocked` | Task, seat, the open Blocked tags and revisions at the release |
| `labels` | The workspace's labels | Name, colour |
| `task_labels` | A task's labels | Task, label. Unique on the pair |
| `views` | Saved views | Name, position, filters, layout, grouping (defaults to `none`), sorting, and whether it is one of the three given views |

`tasks` gains the delegate seat (empty for Any agent). `questions` and
access requests gain their solutions. Access requests also keep which
solutions settle them and the owner's responses with their read times.
`inbox_items` gains its revision, the recommended choice, its reason, any
suggested value and when that content was deleted. `inbox_notes` holds
each Other note on an item about a project, a seat or the workspace,
with its id and time. A `propose_solutions` job records the item's
revision in `jobs.item_revision`. The database permits one queued or
claimed job for each item and revision. `workspaces` records that the
three given views were added.

An expired, interrupted or failed attempt returns its mention to waiting
with Ask again required. Ask again clears that requirement for the same mention.
An open attempt determines the Replying in chat state. The replying
mention keeps the outcomes of its reply entries, including refused entries,
which have no mention rows of their own.

Deleting chat content nulls `chat_messages.text` and records `deleted_at`.
Deleting task content nulls the following columns and records
`content_deleted_at` on its comments, tags and Needs you items.

- `comments.text`, including task mention sources and replies. Their rows
  retain the IDs that mentions reference.
- `task_tags.statement`, `task_tags.downgrade_reason` and
  `task_tags.resolution_evidence`. A named task stays linked by ID.
- `questions.solutions` and `access_requests.solutions`.
- `access_responses.text` and `inbox_notes.text`.
- `inbox_items.recommendation_reason` and `inbox_items.suggested_value`.

Project content deletion applies the same paths to its tasks and clears its
own Needs you item notes and recommendation content. An attachment's title
comes from its task, including the deleted-task display. The export omits
deleted task and chat content.

Replay also rebuilds `tasks.delegate_seat`, the set of `task_tags` with
each tag's kind, state and revision, the release exclusions, the set of
`task_labels`, each mention's state and Ask again requirement and each
attempt's credential, ending and reported run ceiling, the id, author and
time of each retained chat message, the declared capability set of each seat,
and the read state of each access response. Chat text, label names and views are
outside the replay, like other text.

### What step 1 of milestone 8 adds to the contract

- The event types named above, in the Event types table and the registry.
- The refusals `dependency_cycle` and `mention_limit`, after `add_task_limit` in the refusal order, `unblock_first` between `briefing_changed` and `criteria_incomplete`, and `not_eligible` for Set delegate.
- The release reason `blocked`, and the Needs you item "{agent} mentioned you".
- `mentions` on the reply call, with each entry's outcome, the runner's and the MCP reply tool's typed `mentions`, and the holder's calls `POST /v1/tasks/{id}/tags/{tid}/resolve` and `POST /v1/tasks/{id}/tags/{tid}/downgrade`.
- The reasons that clear a delegate, as a fixed list in the registry.
- Each Needs you item's solution wording, the values its choices need, and its revision, in `needs_you.json`. The Needs you choices table gains Other for every item except "Subscription payment failed", and the access request's two kinds of solution.
- The job kind `propose_solutions` with its input and result shapes, and the Recommended mark and its reason in the result of the question job.
- `solutions` on the question and access calls, the task proposal of FR-131, and the mention attempt as a subject of `cost.reported` and of the helper's limit and sign-out reports.
- These calls in the agent calls table: `GET /v1/chat`, `POST /v1/seat/capabilities`, `POST /v1/mentions/{id}/start`, `GET /v1/mentions/{id}`, `POST /v1/mentions/{id}/reply` and `GET /v1/tasks/{id}/access/{rid}`, and the access response in the `answer` kind of `GET /v1/next`.
- The next kind `mention`, in the `GET /v1/next` kinds table.
- The chat read, the mention material, an agent's mentions and the tags' read, in the Roles table.
- The delegate in the Eligibility bullet under [Behaviour every client can rely on](#behaviour-every-client-can-rely-on).
- `task.delegation_cleared` in the Events written cell of each lifecycle row that can clear a delegate.
- The owner commands FR-121 to FR-154 name, in the owner interface schema, with the read queries of the floor, the search and the views.
- The Needs you, Agent roster and Kanban rows of What the app shows, and new Chat and Views rows.

### Agents that manage agents: functional requirements

These requirements let an agent connect, land and remove other agents that build, so that an orchestrated run can add builders without stopping for the owner to click through Connect and paste a landing prompt ([#59](https://github.com/yuric/leverage/issues/59)). The boundary is the grant: a seat with Manage agents never gives an agent more than its limits allow, never more permissions or strength rank than it has itself, and never touches an agent it did not add; an agent a seat adds only builds, so only seats the owner connected judge work; and no seat reviews, checks or approves the work of its own lineage. Manage agents is on by default (owner decision, 2026-12-08), behind the kill switch `LEVERAGE_AGENT_MANAGEMENT_ENABLED` (on unless `"false"`). The design and its alternatives are in [ADR 0042](adr/0042-agents-manage-agents-inside-the-owners-grant.md).

| ID | Requirement |
| --- | --- |
| FR-207 | Manage agents is on by default, with a server kill switch. The switch is the server's `LEVERAGE_AGENT_MANAGEMENT_ENABLED` setting, read from its environment, and it is on unless that setting is exactly `"false"` (unset, empty or any other value is on); nothing in the app, the owner interface or the agent interface sets it, and turning it off on a server needs no other step. While it is `"false"`, every call of FR-208 and FR-209 answers as an unknown path, 404, before sign-in (after the release permit, so a server whose permit is denied answers 503 as on any path); the owner's Connect and Change refuse the field `manage_agents`, even as null, and the workspace settings refuse the plan's agents count, `invalid`, with the message the contract gives any field it does not know; the join instructions offer none of those calls; and Connect and Change, which read the switch from the server, leave out Manage agents and its limits, so nothing the owner sees changes. Stored Manage agents settings stay, unused, until it is on again. While it is on (the default): Manage agents is on by default for every seat the owner connected, new and existing ones alike, with default limits derived when read: Builder and General as roles; the credentials the seat itself may run on (its candidates, none for a seat that connects on its own); any provider (`claude`, `codex`, `gemini` or `grok`), for an agent that connects on its own; and at most 3 agents at once. An agent another seat added never gets Manage agents by default; only the owner can give it Manage agents. The owner can change a seat's limits or turn Manage agents off at any time in Connect or Change, for a seat the app runs or one that connects on its own: turning it off stores `false`, which wins over the default, and choosing custom limits names the roles (Builder, General, or both; whatever its role, an agent a seat adds only builds under FR-208), the credentials from Credentials, the providers an agent that connects on its own may name, and the most agents at once (a whole number from 1 to 10). Turning Manage agents off or narrowing its limits never removes, pauses or changes an agent the seat already added: it stops only new work by the seat, and its later changes must fit the limits then in force. The server enforces the switch, the permission and its limits in the transition function, and the join instructions list the calls of FR-208 and FR-209, with the limits, only while the switch and the permission are both on. A disabled or paused seat, or one with Manage agents off, is refused `forbidden` on every one of those calls. (proposed by the orchestrator under the owner's delegation, 2026-12-07; turned on by default with default limits and Builder or General roles by the owner's decision, 2026-12-08) |
| FR-208 | A seat with Manage agents can, through the agent interface and the MCP server, connect an agent, list the agents it added, and change, pause, resume and remove one of them. Each call runs the owner's command of the same name, with the same checks, events and effects, and the seat as the actor. It acts only on agents it added: any other seat, itself included, answers 404, as a seat that does not exist. Orchestrators and Reviewers may add Builder and General agents too: the "never more than the granter has" rule covers permissions and strength rank only, not role. Connect and Change are refused `forbidden` when the agent would have a role other than Builder or General, a role the limits do not name, a credential outside them, or connect on its own naming a provider outside them, have a permission other than Work on tasks, Deliver tasks and Create tasks (so never Manage agents, Add outward actions or Read the board), have one of those three the seat does not have itself, or have a strength rank above the seat's own. Connect is refused `agent_limit`, after `add_task_limit` in the refusal order, when the agents the seat added that are not removed reach its most at once; when it has connected that many agents in the last 60 minutes, removed ones included; or when the agents in the roster that are not removed reach the agents count of the owner's plan that the app last sent to the server (FR-193). The app sends that count with the owner's session when it reads the plans (FR-197), and unlimited for a build with no subscription service; the server takes the count as sent and does not check it with the subscription service. Until the app has sent one, Connect by an agent is refused `agent_limit`. Every event of these calls names the seat as actor; the Agents floor and roster show "Added by" with its name on each agent it added, and Activity and the seat's log name it. The owner can change, pause, resume and remove any of these agents as any other. A seat may resume only an agent it paused itself, and never enables again an agent that is disabled: Resume of an agent the owner paused, and any Change that enables a disabled agent, are refused `forbidden`. Those are the only owner changes a seat cannot undo. Within its limits a seat can still change an agent's Work on tasks or Deliver tasks, model or credential, including ones the owner set, or remove it and connect a replacement; the owner's lever over what the agents it added do is the seat's own grant: its limits, Manage agents, pausing the seat or removing it. When the seat is removed or loses Manage agents, the agents it added stay connected, and only the owner manages them. When the owner removes a seat that added agents not yet removed, Remove lists those agents and offers to remove them too; it removes only the ones the owner chooses, and by default none. An agent a seat added only builds, whatever its role and whoever later changes it, until the owner removes it: it is offered no review and no job of any kind, so it never reviews, checks, answers a question, approves, suggests solutions or drafts a contract, in any task; a claim of one is refused `not_eligible`; it does not count as an eligible reviewer, checker, planner or online orchestrator; an @orchestrator mention is never routed to it, and it never names seats in a reply, even after the owner changes its role to Orchestrator; and its join instructions list no review or job calls. Only seats the owner connected judge work. A seat's lineage is every seat it is linked to by "added by", in either direction and through any number of links, removed seats included, and the seat itself: the seat that added it, the agents it added, and their own. No seat may review, check, answer, approve or propose solutions on a task whose builder or past holders are in its lineage; and no seat may claim or submit a `task.before_ready` rule check on a task whose `task.created` actor or `contract_draft` finisher is in its lineage; a claim of one is refused `not_eligible`; and it does not count as an eligible reviewer, checker or online orchestrator for that task. The transition function applies both rules when the seat claims the review or job and again when its verdict or result arrives, and refuses that verdict or result `not_eligible` if either rule then excludes the seat; the review or job then goes back to the queue. Who may check and the Eligibility bullet apply them as they apply "no seat that has held a task may check or review it". When they leave no seat for a review or a check, the task waits as it does with no eligible reviewer or checker. A seat that added a builder holds that builder's token when it connects on its own, and can build as it on its own provider, so for the rule that a reviewer is on a provider that has not built the task, the providers of every ancestor seat that added a past holder count as having built it too. (proposed by the orchestrator under the owner's delegation, 2026-12-07; Builder or General roles and wide-role adding confirmed by the owner's decision, 2026-12-08; lineage split between builder/holder and creator/drafter ruled by the orchestrator, 2026-12-08, owner confirms) |
| FR-209 | When a seat with Manage agents connects an agent that connects on its own, the call's first answer carries that agent's landing prompt and its token, once, as the owner's issue of a landing prompt does. No later answer, `GET /v1/commands/{key}` included, event, briefing, job material, chat, comment or Needs you item carries either, and the app never puts them on the clipboard. Before the agent lands, the seat that added it may ask for a new prompt, which ends the earlier token; once it has landed, the seat removes it and connects another, as the owner does. The server refuses a transcript entry, comment, chat message, mention reply, task text, evidence or work reference that holds a seat token, and the reference runner and the MCP server leave the answer's prompt and token out of the transcript they record (FR-200). An agent the seat connects on a credential is started by the helper as the owner's Connect starts it, and no prompt or token reaches the seat. The landing agent reads its instructions from `GET /v1/join` and lands only on the owner's Mac, as any agent that connects on its own (see [Clients](#clients)). The seat that added it holds its token and can act as it, so the lineage rule of FR-208, not the token, is what keeps a seat from reviewing or approving its own work. (proposed by the orchestrator under the owner's delegation, 2026-12-07; accepted by the owner, 2026-12-08) |

### What agents that manage agents add to the contract

This list is in the contract, on by default behind the server's kill switch, since [#476](https://github.com/yuric/leverage/pull/476), which keeps Manage agents as its own `manage_agents` field on `seats` rather than as a permission in `seat_permissions`.

- The server setting `LEVERAGE_AGENT_MANAGEMENT_ENABLED`, on unless `"false"`, and its value, read-only, in the owner's workspace settings read.
- On `seats`, the `manage_agents` field carrying the limits of FR-207 (the roles, the credentials, the providers of an agent that connects on its own, and the most at once; `null` for the default limits, `false` when the owner turned it off) and the seat that added each seat (`added_by_seat_id`), which replay rebuilds from `seat.connected`'s actor.
- The workspace's plan agents count that the app sends, as a workspace setting the owner's session writes.
- The refusal `agent_limit`, after `add_task_limit` in the refusal order.
- Agent calls for FR-208 and FR-209 in the agent calls table, with the caller `agent_manager`, and the matching tools in the MCP server.
- The build-only rule and the lineage rule of FR-208 in Who may check, the Eligibility bullet, the reviewer and checker counts, and the reviewer provider rule.
- The Roles table: besides what its role may change, a seat with Manage agents may change the agents it added, within its limits.
- The Agent roster row of What the app shows: Manage agents and its limits in Connect and Change, "Added by", and Remove's offer to remove the agents a removed seat added.

## Subagents

Agents such as Claude Code and opencode can start subagents that work in
parallel inside one run. This section says when a seat may do that on its
task, how their cost and time are reported, and how a token run's per-run
spend ceiling holds when they run. It was proposed by the orchestrator
under the owner's delegation on 2026-12-07, for tracker item N8 of
[#59](https://github.com/yuric/leverage/issues/59). The server switch and runner
instructions are implemented. The usage and refusal limits are tracked
in [Implementation progress](IMPLEMENTATION.md#orchestration-issue-59).
The design is [ADR 0046](adr/0046-subagents-run-inside-the-seats-run.md),
Proposed. Subagents report through the run that started them; Leverage
has no child tasks.

**The gap today.** Nothing stops a build from starting subagents. A Claude
Code build runs with no tool restriction, and opencode's `leverage-build`
agent keeps opencode's defaults, under which subagents are allowed and use
the same token. Whether the runner's reading of either tool's output
counts what subagents use is not verified. So a login build's reported
tokens may leave subagents out, and a token run's subagents may spend
past its per-run ceiling (FR-077) without the runner seeing it.

The permission to run subagents (FR-219, FR-220) sits behind a
server-side switch, as the owner required for every #59 proposal on
2026-12-07: off by default, set only in the API's environment, never from
the app. The ceiling protection of FR-221 closes the gap above, so it applies
whatever the switch says. It takes something away: once built, token runs
lose subagents until opencode's usage reading is shown to include them,
and a token run is refused at start on a harness that names no way to
turn subagents off and does not read their usage as it arrives, except
opencode after a failed probe of its deny rule, whose token runs keep
going until the owner accepts a reduced ceiling or a refusal. No
harness that runs tokens is in that case today. opencode's way, a
`subagent` deny rule, is read from its documentation only, not its
source, and is not relied on until the maintainer's probe has run it.
Whether the owner agrees is
[question 63](IMPLEMENTATION.md#questions-for-the-owner) in the
implementation record.

### Subagents: functional requirements

| FR-219 | The server-side switch `LEVERAGE_SUBAGENTS_ENABLED` turns on the permission of FR-219 and FR-220. Only the exact value `true` in the API's environment turns it on; unset or any other value is off, the default. No owner command, setting, screen or agent call changes it. The result of a claim and of a review's start says whether it is on, and the runner reads it there for that run. While it is off, the runner, the join instructions, the briefings and the harness arguments are as they were before these requirements, apart from FR-221; these requirements add no call or control to refuse or hide, and the app shows nothing new. While it is on, a seat may run subagents in a build run on the task it holds and in a review run on the task it reviews, and in no other run, on a harness whose usage reading includes them (FR-221); on any other harness, the run turns them off by the descriptor's way. A login build or review on a harness whose `subagent_off` is none and whose `subagent_usage_read` is not true goes ahead and is not refused; its reported tokens may leave out its subagents' usage, as its descriptor records, as they may today. Subagents work under that seat's lease, credential, work folder, briefing and permissions. They hold no lease, claim nothing, are not on the roster and have no token: the server sees only the seat, so the seat still holds one task or review. Anything a subagent does counts as the seat's: an outward action needs its approval as always. Leverage gives a subagent no task of its own, and no task names a parent. Work that should be a task of its own is added as one by a seat with Create tasks, under the existing rules. The runner's and the join instructions' own trusted text say this. The instructions of a check, a job or a reply say to start no subagent, and their isolated arguments do not change. (proposed by the orchestrator under the owner's delegation, 2026-12-07) |
| FR-220 | While the switch of FR-219 is on, the tokens and spend a build or review run reports include those of every subagent it started, through the existing calls: the verdict for a finished review, and `POST /v1/tasks/{id}/cost` for a build and for a review that fails or is released before its verdict. Each is one `cost.reported` with the same subject as without subagents, counted toward the task's cap and the project's budget as before. No event, subject, table or Analytics row is added for a subagent. Time is the time of the run: a subagent adds no step, and its time is part of the holder's working step or the review's step, so Analytics counts it under the seat (FR-165). An agent that connects on its own reports its subagents' usage in its own reports, as the join instructions tell it; Leverage cannot check that. (proposed by the orchestrator under the owner's delegation, 2026-12-07) |
| FR-221 | Each harness descriptor states two facts, each with its source and the tool version it was checked on. `subagent_usage_read` is true, false or unknown: true only when the runner's reading includes every subagent's usage and, for a harness that runs tokens, reads each subagent request's usage as it arrives, so that the spend meter of FR-077 counts it while the run goes. `subagent_off` names the way the runner turns subagents off for that tool, arguments or configuration, or none when no way is known. A fact checked on another tool version than the one a run reads counts as unknown, and a version mismatch never refuses a run by itself. Whatever the switch of FR-219 says, a token run starts as follows. When `subagent_usage_read` is true on the run's tool version, subagents are left as the tool has them. Otherwise, false or unknown, the runner applies the way `subagent_off` names, if it names one, even when that fact was checked on another version or never run, and the run goes ahead; the run record says which way was applied and whether that fact is current. Except as below for opencode after a failed probe, only when `subagent_off` names no way and `subagent_usage_read` is not true is the run refused at start, as a model with no price is (FR-077), so that the per-run spend ceiling holds. For opencode, the only harness that runs tokens, the way is a `subagent` deny rule in the build agent's inline configuration. It is read from opencode's documentation only, not checked in its source or run, and this requirement is not built for opencode until the maintainer's probe shows that the rule stops a subagent on opencode 2.4.3, the version the descriptor's facts were read at; the runner today accepts any opencode of major version 2 or later. If the probe shows the rule does not stop subagents, opencode's `subagent_off` is recorded as none and token runs keep going as today: the spend meter counts subagents' usage only if `subagent_usage_read` is true, and a token run is neither refused nor given a reduced ceiling for this reason until the owner accepts one of those as a change to this requirement. No token run is refused under this requirement before the owner accepts it. A login run is changed by this requirement only through FR-219 while its switch is on; until then its reported tokens may leave out subagents' usage, as its descriptor records. (proposed by the orchestrator under the owner's delegation, 2026-12-07) |

## Hosted apps

Hosted apps put an app an agent built from a deployable Imaginarium entry on Leverage's AWS, with a database and an address of its own, so its owner can open it anywhere and share it. The owner is asked before every deploy. The owner put Hosted apps in this build on 2026-12-01, and Claude, as the owner's delegated judge, accepted [docs/hosted-apps/PRD.md](hosted-apps/PRD.md) with its proposed answers and [ADR 0030](adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md) on 2026-12-01, open to the owner's override. The cost of a month with 10 of 1,000 apps in use, above the $50 bar (HA-21), waits for the owner to confirm. The reasons, the hosting service's design, the spike and the build order are there. It comes after version 1, and the release acceptance criteria do not include it.

The requirements below are the ones that change what the server, the helper, the Mac app, the account service, the marketing page and the contract do. Each names the `HA-` requirement it comes from. The rest belong to the hosting service on AWS alone and stay in the sub-PRD under their `HA-` IDs: HA-12 (each app's database and login), HA-13 (routing through CloudFront and the router), HA-15 (no edge cache except a shared static site's files, a 60-second name table cache), HA-17 (waking), HA-18 (the live apps limit, by app), HA-20 (the router's lines and the figures), HA-21 (the cost bar), HA-22 (the walls between apps), HA-25 (the organization policy guards) and HA-26 (app names), and the hosting service's part of HA-14 (the router and the gate cookie), HA-19 (the admin API), HA-23 (account states), HA-24 (teardown) and HA-27 (the abuse address on the "Waking up" and gate pages).

Screens follow the owner-facing copy rule under [What the app shows in version 1](#what-the-app-shows-in-version-1).

### Deploying a live app: functional requirements

| ID | Requirement |
| --- | --- |
| FR-170 | A catalog entry may be deployable. It still runs on the owner's Mac with no account or cloud service (FR-029), and it also names its stack, a static site or a web app with PostgreSQL, and the optional outward action Deploy a live app, of kind `deploy`, which the owner can waive. Try it adds that action to the contract. Only a task whose catalog entry is deployable may have a `deploy` action, and at most one: Add task, Complete contract and Edit contract refuse any other with the interface schema's invalid-request code. While the server has no usable receipt key (FR-178), they refuse every `deploy` action the same way, saying that no key is configured, so that no app is created that could not be recorded or removed. IM-23 changes the same way (HA-1). |
| FR-171 | A deployable entry's prompt tells the agent to write the stack's manifest: the stack, the port, the health check path and, for the web app, that it needs a database. Leverage generates the Dockerfile for each stack from the manifest. A missing or invalid manifest fails the build with a plain reason. The generated web app stack connects to its database only when a request first needs it, never runs migrations when it starts, runs them when the hosting service sends it a migrate event, and answers the Lambda Web Adapter's events path without touching the database (HA-2). |
| FR-172 | The deploy builds only from a local folder. The helper resolves the task's work reference; for an Imaginarium task it is the app's per-task work folder: `~/Leverage/Imaginarium/<task id>`, or the folder a builder makes for the task under the work root when the task names none. A reference that is not an existing local folder, or names any other folder, the home folder among them, refuses the snapshot with a plain reason. The server still never opens it (HA-3). |
| FR-173 | When a builder submits a task with Deploy a live app, through any client, the server asks the helper, through the helper request kind `snapshot_work`, to snapshot the work folder. The helper clones it into the support folder, makes the copy read-only, hashes a canonical archive of it with SHA-256 and calls Record work snapshot, naming that request; a call that names no unfinished snapshot request of the task's current round is refused `invalid_state`. Record work snapshot records the hash on the submission and writes `task.snapshot_recorded`. No review is offered until the snapshot is recorded, and the review's work reference is the snapshot's path, readable by seats on the owner's Mac only, as the work folder is. The task holds with `snapshot_failed` when no helper is running at Submit, when the request has had no progress for 120 seconds (a timer of the server, which records the cause as no helper running; the helper never reports that cause itself; while it works on the request the helper reports its step at least every 30 seconds, and each report starts the 120 seconds again, so they measure silence, not how long the work takes), or when the helper calls Report snapshot failed because the folder is missing or the copy fails. A work folder with more than 100,000 entries or more than 1 GiB in its files, the left-out entries not counted, is not copied, which is a failed copy. A task keeps only the snapshot the server last recorded: once Record work snapshot is accepted, the helper removes the task's other snapshots, and it removes a copy the server refuses. A snapshot recorded late for its request closes the hold. Its Needs you item gives the reason and offers Try again (Retry snapshot) and Waive, which waives Deploy a live app so that the review goes on with the work folder (HA-4). |
| FR-174 | When the review passes, the task enters Finishing and Deploy a live app waits in the action state `awaiting_build`, written as `action.build_requested`, instead of being requested at once. The server asks the helper, through the helper request kind `build_image`, to build the ARM64 image from the snapshot with Docker, or with its bundled image builder in a Mac build that includes one. Just before the build the helper hashes the snapshot again; when the hash differs from the one recorded at Submit it builds nothing and stops the action (FR-180). Otherwise it calls Record image digest with the build request, the image digest and that hash, which writes `action.image_recorded` and then `action.requested`; a hash other than the recorded one is refused `invalid_state`. This re-hash is what binds the image to the reviewed bytes: the snapshot is read-only but sits in the owner's macOS account, within reach of the agents the app runs (see Risks), so its location alone does not (HA-5). The snapshot and the image leave out `.git/`, `.env` and `.env.*`, `node_modules/` and `.DS_Store`. |
| FR-175 | If the build cannot start, because Docker is not running, is not installed or is not using Docker Desktop's containerd image store (the only store that keeps the manifest digest the owner approves), because a Mac build that includes its own image tools cannot find or execute them, or because its build request has had no progress for 120 seconds since the Mac app is closed or its helper stopped (the server's timer, cause no helper running; the helper reports the build's progress at least every 30 seconds while it runs), the task holds with `build_unavailable`. The helper reports unavailable image tools through Report build unavailable. The Live app card and Needs you identify the Docker setting or tell the owner to open Docker, install Docker, open Leverage or reinstall Leverage to restore its bundled image tools, according to the cause. Needs you offers Try again (Retry build), which asks the helper to build again, and Waive, which waives Deploy a live app. A build request still waiting when the helper next starts runs then, and its digest closes the hold (HA-6). |
| FR-176 | At `action.requested` the gate rules run for Deploy a live app as for any action, and then it always holds the task with `owner_approval`: the approval policy does not run for it and no approval job is queued, so the orchestrator never approves it, and no approval rule can be scoped to the kind `deploy`. Only the owner approves it. The Approval item shows the image digest and the apps the app uses, and approving binds that digest: `action.approved` records it, the `deploy_app` request carries it, and the hosting service runs only it (HA-7). |
| FR-177 | The helper, acting as the app, carries the deploy out, not the builder seat. Once approved, the server asks it through the helper request kind `deploy_app` while the task has no open hold, and again when the last hold closes. The helper asks the hosting service, with the Mac's hosted session, for a push grant for that one image, valid for minutes; the request names the approved digest and the action, task and workspace IDs. The owner's approval is recorded in the Mac workspace. The helper requests this grant only after that approval. When the grant is issued the helper announces Start action through its own call with the grant's ID, which the server records, and pushes the image. Like a builder's, the helper's Start action is refused `on_hold` while any hold is open on the task. The hosting service creates the app's function, database and route and runs its health check (HA-8). |
| FR-178 | The hosting service returns a signed deploy receipt naming the app's address, the digest it answers with, the push grant, and the action, task and workspace it was deployed for. Record deploy receipt checks the ECDSA P-256 signature, over the RFC 8785 (JCS) canonical bytes of every receipt field but the signature, against the hosting service's current and next public keys, which the server reads from its configuration (`LEVERAGE_HOSTING_KEYS`) until they are shipped in the contract, and checks that the digest is the approved one, that the action, task and workspace are its own, that the grant is the one the last Start action recorded, and that the receipt was signed no earlier than 5 minutes before that start, since the receipt's time is the hosting service's clock and the start's the server's. A receipt that passes reports the action done (`action.reported_done`, with the app as actor) and stores the address; one that fails holds the task with `deploy_failed`, and Remove app can then take down what that deploy created (FR-187). A receipt for an action that is not an open Deploy a live app, such as one that arrives after Waive, is refused `invalid_state` and opens no hold. A builder's report alone never finishes a deploy (HA-9). |
| FR-179 | No builder lease covers Deploy a live app: `GET /v1/next` never offers it as kind `action`, a task whose only approved actions left are deploys grants no builder lease, and a builder's Start action and Report action done on it are refused `forbidden`. It is never an unconfirmed action, so no Unconfirmed action item names it, and Mark action done and Offer task again on it are refused `forbidden`: only a receipt finishes it. When the builder's last other approved action is reported done, waived or marked done while a Deploy a live app is still open and no action waits for a decision, the builder's part is done: its lease ends in that same command and no seat holds the task, which waits only on the owner, the helper and the hosting service (HA-9, HA-10). |
| FR-180 | A failure before Start action, such as a failed build, a snapshot whose hash changed or a refused push grant, lets the helper stop the action through its own call (`action_stopped`), with the usual choices, Return for rework included. A failure after Start action makes the helper call Report deploy failed, and a `deploy_app` request that has had no progress for 120 seconds, before or after Start action, holds the task in the same way through the server's timer (the helper reports the deploy's step at least every 30 seconds while it works), so a helper that stops after the start still ends there. Either holds the task with `deploy_failed`; its Needs you item offers Try again, which is Retry deploy, and Waive. Retry deploy deploys the same digest under the same approval: the action stays started, and the helper's next Start action, with its new grant, is accepted and writes `action.started` again. Waiving a started deploy, or cancelling its task, asks the helper, through a `remove_app` request, to take down only what that deploy created: an earlier version of the same app that is live stays, with its database. Waiving or cancelling a deploy that never started, once the helper has taken up a `deploy_app` request for it, in this round or one before a Return for rework, asks the helper to remove the app, since its push grant may already hold the app's place; the item for a failed removal offers Try again the same way (FR-187). If the Mac cannot read or verify the approved image, the helper reports `approved_image_unavailable` before requesting a grant or as soon as it detects the loss during upload. The owner can choose Return for rework on the same task, including after Start. Retry and Waive cannot answer this hold. The serving version and its database stay in place. A new round snapshots the replacement files for review and builds them again. Only a fresh owner approval of the replacement digest allows a new push grant. A late receipt from an earlier round cannot complete the replacement. If the replacement round ends before its next Start, a teardown from Waive or Cancel names only the last started grant. Contract edits preserve the kind, description and position of other actions that already started or finished. At the passing replacement review, each other action still started gets its own Unconfirmed action item. The owner can mark it done, waive it or explicitly offer it again before the builder can carry out more outward work. If a started outward action is later stopped, the owner must resolve its Stopped item before rework. Its start counts across rounds. Offer task again for a carried action names its open item and permits a completion report only. Other deploy failures retain their original retry rules. Like every hold, `snapshot_failed`, `build_unavailable` and `deploy_failed` hold the whole task: the builder's start and report on its other approved actions are refused `on_hold` until they close (HA-11). Edit contract cannot remove Deploy a live app once the helper has asked for its push grant; Waive or Cancel takes its app down. |
| FR-181 | The task page shows a Live app card for a task with Deploy a live app, in these states: building and deploying, a checklist of Build on this Mac, Upload to Leverage, Start the database and Check it answers, with the current step named and, from 30 seconds on, the elapsed time, and Waive once the deploy has started; build not possible (what to start, Try again); waiting for approval (the digest, Approve deploy, Stop and the apps it uses); live and private (Open, Copy, a QR code, Share off, Rename, Remove app, apps used); shared (Copy link, Share on); database full ("The app's database is full", HA-12); no app left; failed before start (the step and the reason in plain words, Return for rework, Waive); and failed after start (the step and the reason, Try again, Waive, and Remove app when the receipt failed its check). When the approved image is unavailable, the card offers Return for rework before or after Start (FR-180). While the helper makes a Share or Remove app change, the card shows it as being made and offers neither until the result arrives. The card offers Share, Make private (FR-187) and Remove app exactly when the server would accept them: the task page says which, from the same checks Set app share and Remove app make, and the Mac adds no rule of its own. Each command of the card names the card it was chosen on, and one that names none is refused. The sub-PRD's Live app card states give the wording (HA-16). Rename on the live card is FR-205 (proposed by the orchestrator under the owner's delegation, 2026-12-05). |
| FR-187 | On a live app's card, Share on and Share off run Set app share, and Remove app runs Remove app: owner commands on the Deploy a live app that ask the helper, through the helper request kinds `set_share` and `remove_app`, to make the change with the Mac's hosted session. Neither writes an event when it is run: when the helper reports the change made, the server writes `app.share_set` or `app.removed`, with the app as actor, and when the helper reports it failed, the server writes neither and opens Live app change failed, which names the change, and the card offers it again. A `set_share` or `remove_app` request that has had no progress for 120 seconds ends the same way, through the server's timer, so the card never waits for good; while it makes the change the helper reports its step at least every 30 seconds, so a removal that takes minutes is not ended early. A removal the hosting service answers with no app to take down is reported made. When the hosting service no longer knows the grant a removal names, the helper reads the app: none, or one removed, is reported made, and one still there, live or not, is reported failed, the grant kept for Try again. A removal of one deploy that left the app there, reported once the deploy has started again under another grant, took down the earlier deploy only and records no removal of the app. The helper keeps a Share or removal result it could not send and sends it once the server answers again. Once a removal leaves the task with no app, the helper removes the task's snapshots and local images, and does so again at its next hosted request if it could not. When the change that failed is the teardown a Waive or a Cancel asked for (FR-180), the item also offers Try again, which runs Remove app and asks for the same teardown again; the item stays open until that teardown is reported done. Remove app takes the app, its database and its images down, and the card then shows no app left. The helper makes one change of an app at a time: while one is being made, another Set app share or Remove app is refused. A helper takes a change up by reporting a step of it, which it does, and has accepted, as its last step before each time it asks the hosting service for a Share or a removal, so an older Share is never made after a newer one. After the timer ends a change a helper had taken up, the next is refused too until that helper reports the change's result or a new helper token is issued; either opens Live app change failed again, so an open card offers the change again. A change no helper took up, one whose pickup never reached the helper included, is let go at its timeout. After a Share the helper reads the app back and reports the change failed when the hosting service does not show it. A Share left unfinished when a new helper token is issued fails the same way, with Live app change failed. An app a receipt recorded stays online when its task is cancelled; its card then offers Share off, when it is shared, and Remove app, and Share on is refused. When a Share change ends without the helper reporting it made (it failed, or no result arrived), the hosting service may have made it all the same: the card then says the sharing is not confirmed and offers Make private, which runs Set app share with Share off, in every state where the app can be online, a cancelled task included, until a Share change is reported made; a hosting read that says the app is shared is shown as shared. Both are refused while no receipt names an app, except that Remove app on a started deploy held with `deploy_failed` whose receipt was not accepted takes down what that deploy created, by its grant (FR-178; HA-14, HA-16). |
| FR-188 | The Mac's hosted session, which the helper uses to ask for push grants and for Share and Remove app, is kept in a Keychain item whose trusted-application list names only the Leverage app, which gives the session to the helper it launches over that helper's standard input, so that an agent run in the owner's account cannot read it and push an image of its own without macOS asking the owner first (FR-177, HA-8). macOS asks rather than refuses; a hard block needs signing entitlements, a known limitation of version 1. |
| FR-205 | On a live app's card, Rename asks for a new name's prefix, shows the address it gives and says that the old address and its QR code stop working and are never used again, and runs Rename app: an owner command on the Deploy a live app that asks the helper, through the helper request kind `rename_app`, to make the change with the Mac's hosted session. It follows Set app share (FR-187): it writes no event when it is run; its change sequence comes from Share's; the helper makes one change of an app at a time, a rename among them, and reports its step before it asks the hosting service; when the helper reports it made, the server writes `app.renamed`, with the app as actor, the new and the earlier address, and records the new address as the app's; when it fails or times out, Live app change failed names the rename and the card offers it again. It is accepted where Share off is. When the card's read of the hosted app shows an address other than the one recorded, as after an admin's rename, the card shows the address read and asks the helper to read the app's name, and the server records it the same way, naming who renamed it (HA-28). (proposed by the orchestrator under the owner's delegation, 2026-12-05) The card asks for that read with the owner command Read app name, which queues the helper request kind `read_app_name`; a read makes no change of the app, writes no event when it is run, is accepted where Rename app is and is refused while a change is being made, a change asked for after it withdraws it and its name is then never recorded, and the server names the owner as the renamer when one of the action's renames asked for the name read, reported its step and was never recorded, and either reported that name done in a result taken as failed because renaming was off or a newer change had been asked for after its timeout, or ended with its outcome unknown: its result lost to a new helper token, or reported failed without the helper saying that the hosting service did not rename the app, which it says when it sent no call or the hosting service refused its first call outright; and no rename asked for after it was recorded, else an admin. Rename app is accepted, and the card offers Rename, only while the server's renaming setting is on, which is off until the owner turns renaming on (docs/DEPLOY.md); while it is off the server also refuses a rename's step, so the helper makes no rename whose step comes after it is turned off, and records no rename the helper reports. (proposed by the orchestrator under the owner's delegation, 2026-12-06) |

### The account service and the marketing page: functional requirements

| ID | Requirement |
| --- | --- |
| FR-182 | When the hosting service sends a visitor without a gate cookie to `accounts.ageoflever.com`, the account service, if the signed-in account owns the app or is an admin, sends them back to the app host's reserved path `/.leverage/gate` with a one-time code valid for seconds. It exchanges the code with the hosting service, server to server, and records an admin's open (FR-103) (HA-14). |
| FR-183 | The account service reads an account's apps and an app's figures, makes an app private, renames it and takes it down through the hosting service's admin API, from its web task role (a rename also from its worker's, FR-206), and answers the hosting service's calls for the live apps limit (FR-102), the code exchange and the check of a Mac's hosted session for a push grant. Accounts are named by the hosted account ID. Both directions authenticate with the calling service's AWS role and no shared secret, as [ADR 0030](adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#between-services) says (HA-19). Renaming (proposed by the orchestrator under the owner's delegation, 2026-12-05; a rename from the worker's role, 2026-12-06). |
| FR-184 | Lock (FR-098) sets the account's state on the hosting service to disabled, and Unlock sets it back to active, delivered by the account service's worker until the hosting service confirms it (HA-23). |
| FR-185 | Deleting a hosted account (FR-086, FR-099) writes a teardown request in the account service's database in the same transaction, and the account service's worker sends it to the hosting service until the hosting service confirms it (HA-24). |
| FR-186 | An abuse address is published on the marketing page and in the terms (HA-27). |
| FR-206 | An app's admin page offers Rename, which asks for a confirmation with the new name's prefix and says that the old address stops working within a minute and is never used again. The account service records the change (FR-103) before it sends the rename, with an ID of its own that makes a repeated submission rename once, to the hosting service's admin API (FR-183). It tries the rename at once and shows a refusal to the admin; while the app is busy, the hosting service cannot answer or forbids the worker's call, its worker sends it again, with the same ID, with backoff and no sooner than the hosting service asks, until the app is renamed, the rename is refused, the app has been renamed since the rename was asked for, or the rename has waited a day. One rename of an app waits at a time, and another is refused until it ends. The app's admin page shows a waiting rename and how the last one ended when it did not rename the app. An admin can rename any live app, one an admin made private included. The admin page's search finds an app by an address it has left (HA-28, AD-19), and only that search asks the hosting service for names apps have left; the gate never does. Rename shows only while the account service's renaming setting is on, which is off until the owner turns renaming on. (proposed by the orchestrator under the owner's delegation, 2026-12-05; delivery, the search and the setting proposed by the orchestrator under the owner's delegation, 2026-12-06; one waiting rename, its outcome and the day's bound proposed by the orchestrator under the owner's delegation, 2026-12-06) |

### What Hosted apps adds to the contract

- The hold reasons `snapshot_failed`, `build_unavailable` and `deploy_failed`, each with its row under Holds and its Needs you item.
- The action state `awaiting_build`, between `contracted` and `requested`, and the action kind `deploy`.
- The event types `task.snapshot_recorded`, `action.build_requested` and `action.image_recorded`; version 1 of `hold.opened`, `hold.closed`, `inbox.opened` and `inbox.resolved` widened in place, before the first release, for the new reasons, items and the Try again choice, and of `action.approved` for the approved digest; the step kind `deploy`; and golden trace 29, the whole flow.
- The commands Record work snapshot, Report snapshot failed, Record image digest, Report build unavailable, Record deploy receipt and Report deploy failed (the helper), Retry snapshot, Retry build, Retry deploy, Set app share and Remove app (the owner), and the timer of FR-173, FR-175 and FR-180; the helper as a caller of Start action and Stop action for Deploy a live app only; rows that keep the approval policy, builder leases, Mark action done and Offer task again away from a deploy.
- The helper request kinds `snapshot_work`, `build_image`, `deploy_app`, `set_share` and `remove_app`, with the action, the snapshot's hash, the approved digest, the workspace and the share setting among their parameters, and `rename_app` and `read_app_name`, with a rename's prefix and change sequence (FR-205; proposed by the orchestrator under the owner's delegation, 2026-12-06).
- The helper's and the owner's calls for those commands in the interface schema, the deploy receipt's shape with its grant and its canonical bytes, and Start action's grant. The hosting service's public keys join the contract once the hosting service has them (step 2 of the sub-PRD's build order).

## Admin page

The admin page lets the operator see and manage every hosted Leverage
account from `accounts.ageoflever.com/admin`, in the account service. Its
design, screen decisions and what ships first are in
[docs/admin/PRD.md](admin/PRD.md), whose `AD-` IDs map in order to FR-087 to
FR-103. It also manages [Hosted apps](#hosted-apps), whose figures and
actions it reads from the hosting service's admin API (FR-183).

| ID | Requirement |
| --- | --- |
| FR-087 | Each hosted account has a role, user or admin. New accounts are users. |
| FR-088 | An operator command in the account service makes an existing account an admin from an email address given when the command runs. The address is never stored in the repository, a migration or a seed. |
| FR-089 | `/admin` and every page and action under it answer only to a signed-in, verified, unlocked admin using the browser session. Anyone else gets 403, or the sign-in page when not signed in. A request with the Mac's session (JSON or bearer) gets 406, as the account deletion page does. |
| FR-090 | The users page shows the number of accounts and of locked accounts, a case-insensitive prefix search by email, first name or last name, 40 accounts per page, newest first, and one row per account: image, name, email, role, plan, number of live apps, last sign-in and number of sign-ins. Each row has Edit, Lock (or Unlock) and Delete in v1. Apps arrives with hosted apps. |
| FR-091 | Role can be changed from the row, and plan through its own confirmation (FR-097). The available actions use the offered catalog and the current subscription state (FR-097). |
| FR-092 | Apps opens, under the row, the account's apps: name, address, Private or Shared, awake or asleep, views in the last 7 days, last visit, date deployed, Details and Open. The Apps column and this list are read from the hosting service's admin API (FR-183). |
| FR-093 | An app's page shows its owner (linking to the profile), its Imaginarium entry and version when it has one, views in the last 7 days and all time, visitors in the last 7 days, wake-ups and server errors in the last 7 days, views per day for 14 days, its address, when it was shared, when and from which task it was deployed, its image digest, size and stack, its database's name and size, and its last visit. It offers Open, Make private, Allow share while an admin's Make private keeps the owner from sharing, Rename (FR-206) and Take down, and lists the app's earlier addresses. An admin can open any app, private ones included, and every such open is recorded (FR-103). The page's figures, Make private, Allow share, Rename and Take down go through the hosting service's admin API (FR-183). Rename and the earlier addresses (proposed by the orchestrator under the owner's delegation, 2026-12-05). |
| FR-094 | Edit opens the account's profile: image, first name, last name, email, Set new password, role, plan, sign-in count and last sign-in, and the account's apps. Save applies every change except the plan at once; each field can also be changed on its own. The plan changes only through its own confirmation (FR-097). |
| FR-095 | Every account has a default image, drawn from its initials, until one is uploaded. Images are PNG or JPEG up to 5 MB, stored with Active Storage in an S3 bucket of the account service's AWS account, and shown only through an admin route. Use default removes an uploaded image and its stored file. |
| FR-096 | Setting a new password or a new email ends every session of that account, through the same routine password recovery uses, and a sign-in in flight with the old email cannot outlive it. A verified account stays verified after an email change, and a notice goes to the former address. If the Stripe Customer email update fails, it stays flagged as pending. The update is retried through Retry on the profile, on the next admin save, or by running `accounts:sync_stripe_emails`. |
| FR-097 | The admin user’s Plans page shows subscription dates and status, masked payment method, invoices, activity and refunds. An admin can change an ongoing renewing plan at its reviewed price with next-invoice proration, end it at period end, or revoke access immediately with a reviewed return of eligible unused paid value. An ending subscription can receive a complimentary upgrade for its remaining term. Restarting paid renewal and starting a new subscription require the customer. See [subscription changes](admin/subscription-changes.md). |
| FR-098 | Lock asks for confirmation, then sets `disabled_at` on the account, which ends its sessions and refuses its sign-ins, workspace grants and recovery mail, as `disabled_at` does today. Lock also turns Share off on the account's apps and disables the account on the hosting service (FR-184), so a locked account's apps cannot be opened, even with an earlier gate cookie, but are not deleted; Unlock leaves them private. Lock leaves billing as it is, and its confirmation says renewal continues and points to End at period end. A Mac signed in to the locked account locks its workspace within 15 minutes while online, and on reconnecting, through its existing hosted session check. Locked rows are shown greyed with a Locked tag. |
| FR-099 | Delete shows the account's email with a Copy button and deletes only when the admin types that email exactly. It deletes the account through the same routine as [FR-086](#hosted-workspace-access), so it is refused, with the same message, while Stripe would still bill the account. It also takes down the account's apps, through the teardown request of FR-185. |
| FR-100 | The admin page refuses actions that would lock or delete the acting admin's own account or remove their admin role. The admin safeguard on owner self-deletion ([FR-086](#hosted-workspace-access)) refuses only the last verified, unlocked admin and returns `last_admin`. The web account page and Settings on the Mac both show "You are the only admin. Make another account an admin before deleting yours." and keep the owner signed in. |
| FR-101 | Each account's sign-ins are counted, and its last sign-in time is kept, from the release that adds this page on. |
| FR-102 | The Hosted apps setting on each plan features card in Settings (FR-190) sets the live apps limit for that plan or for No subscription (FR-196). An admin changes it without a code deploy. |
| FR-103 | Every change an admin makes, and every admin open of an app, is recorded with the acting admin's and the account's IDs, the field and the time. A password or email is never recorded. Records keep no foreign key, so they outlive the deletion of either account; a setting change has no account. |

## Marketing website

| ID | Requirement |
| --- | --- |
| FR-120 | Retired (2026-12-08): the beta access request form was removed from the public marketing page. |

## Data model

These tables are part of the shared contract, which is listed in full under Build order. The database is PostgreSQL, in the server's containers. It holds no provider login and no API token: provider logins stay inside the providers' own tools and API tokens in the macOS Keychain.

| Table | Holds | Key fields |
| --- | --- | --- |
| `workspaces` | One row per owner | Workspace settings: lease length, check timeouts, maximum rounds, re-run limit, recovery time ceiling, the Imaginarium project |
| `users` | The owner's sign-in | Workspace, sign-in identity |
| `hosted_adoption_attempts` | Earlier local password retry state per account and for the shared overflow pool | Workspace, optional presenting hosted account ID, overflow flag, failure count and last failure time |
| `projects` | Projects | Name, goal, budget, spent, paused, build commands (FR-216) |
| `imaginarium_catalogs` | Published gallery revisions | Version and the complete catalog, including entry prompts, descriptions and cover image data |
| `brief_entries` | Each project's rules, decisions and lessons | Project, kind, text, author |
| `seats` | Agents | Name, provider, model and effort (picked from the model catalog by the owner, or reported by a seat that connects on its own), role (builder, reviewer, planner, orchestrator or general), permissions (work, deliver, create), strength rank, credential (set for a seat the app runs, empty for a seat that connects on its own), enabled, paused, token hash, last polled, run state, wanted running, stop reason, automatic restart count, restart due time, and when the current app-run seat token was issued; proposed: Add outward actions among the permissions (FR-211) |
| `tasks` | Tasks | Project (empty for "no project"), title, details, state (one of eight), round, holder seat (the seat with the live builder lease or the provisional claim), builder seat (the seat that last claimed the task, kept through In review and Finishing), lease due time, lease time left while paused, minimum strength rank, contract version, budget cap, spent, work reference (free text naming a folder, a repository, a branch or a commit; never fetched by the server), priority, Imaginarium entry id and catalog version; proposed: the task it was added from (FR-211) |
| `criteria` | Acceptance criteria | Task, position, text, kind (build or review), state, passed at, passed by |
| `evidence` | Proof for a criterion | Criterion, kind (link or note), `https` link or a note locating proof inside the work reference |
| `reviews` | One row per review round | Task, round, reviewer seat, lease due time, verdict, failed criteria, notes, and for a task with Deploy a live app the work snapshot's hash and path |
| `questions` | Worker questions | Task, asking seat, text, assumption, blocking, outcome, answer, basis, answered by |
| `comments` | Task comments | Task, author kind (owner or seat), author seat id for a seat, text, created at, content deleted at |
| `task_runs` | One run of a seat on a task (FR-199) | Task, seat, credential, provider, model, number, the run's key, started at, interruption and its event, ended at, provider thread id, transcript state and why it is unavailable |
| `task_run_entries` | A run's transcript (FR-200) | Run, position, kind (prompt, agent, tool call, tool result or note), text, truncated, recorded at |
| `actions` | Outward actions named in a contract | Task, kind (publish, pay, send, delete or deploy), description, state (contracted, awaiting_build, requested, approved, started, stopped, waived, revoked, done), approved by, and for Deploy a live app its image digest and, from its receipt, the app's address. Revoked is written only by Cancel. A return for rework puts an action back to contracted. Proposed: its condition (FR-212) and who added it, the owner or a seat, with the seat's id (FR-211). |
| `holds` | Why something cannot move | Task or project, reason, causing rule or credential, opened at, closed at |
| `pending_transitions` | A transition waiting on checks | Task, command key, command, requester, frozen rule versions, state (pending, completed, refused, cancelled; a transition under a `check_error` hold stays pending), reasons, and while it is pending the request it will complete with |
| `rules` | One row per rule | Key, enabled, current version |
| `rule_versions` | Immutable rule versions | Rule, version, every field of the rule record except `enabled` (it lives on `rules`), author, created at |
| `rule_checks` | One row per check | Task, project, rule, rule version, hook, round, subject, input hash, result, effect, reason, override (who, when, why) |
| `rule_check_attempts` | Each run of a check | Check, attempt number, job, checker seat, queued at, started at, finished at, tokens, spend |
| `jobs` | Model work queued for seats | Kind, target, seat role, claimed by, state, queued at, claimed at, finished at, result, tokens, spend |
| `events` | The event log | As specified under Event log |
| `task_steps` | Timed segments of each task | Task, round, kind, class, subject, seat, cause (a rule, or `credential_limit` on a `wait_ready` step), opened at, closed at, opening event, closing event |
| `inbox_items` | Needs you | Kind, what it refers to (a task, a project, a seat or the workspace), choices, state, resolved by, resolved at |
| `commands` | Idempotency and command outcomes | Caller kind, caller id, key, command, outcome, stored result |
| `sweep_runs` | Proof the timer sweep is alive | Ran at, tasks touched, workspace timers fired |
| `backup_runs` | Proof the daily backup ran | Ran at, file name, size |
| `credentials` | Logins and API tokens. Never the secret, the settings folder or the keychain reference: those stay on the owner's Mac, where the helper keeps them by credential id. | Kind, provider, name, masked label, plan, account email, state (active or signed out), limited until, position in the handoff order, the model, effort and strength rank used when work reaches it from another provider, last verified, whether its provider allows a single login, a token's run spend ceiling |
| `credential_readings` | What a provider reported for an account | Credential, observed at, state, and one entry per figure: label, kind (limit, activity or allowance), percent used, reset time, value |
| `helpers` | The helper on the owner's Mac | Name, token hash, last reported |

Constraints the database enforces, not the application code alone:

- `events` accepts inserts only. The application's database role has no right to update or delete its rows.
- `events` is unique on workspace and `seq`. `command_id` is indexed and not unique, because one command can write several events.
- `commands` is unique on caller kind, caller id and key. This table alone enforces idempotency.
- `task_steps` allows at most one open row per task.
- `rule_checks` is unique on task, rule version, hook, round, subject and input hash.
- A change to `tasks.state` without an event for that task in the same transaction is rejected by a trigger.
- `credentials.single_login` is set from the provider descriptor when a credential is added, and one partial unique index on it allows one login per workspace for any provider whose descriptor sets `single_login: true` (none of the four shipped login providers today, FR-064).
- Every table carries `workspace_id` and every query filters on it. Row-level security is added if one installation ever serves several owners.

### What the replay test rebuilds

Replaying the log into empty tables must reproduce exactly these columns:

- `tasks`: state, round, holder, builder, minimum strength rank, contract version, and Imaginarium entry id. The holder is set by `task.claimed` and by the event that gives a builder a fresh lease (after a failed review, an approved action, or the owner offering the task again), and by `action.lease_granted` when an approved action waited for a builder that held something else. It is cleared by `task.submitted`, `task.released`, `task.lease_expired`, `task.returned` and `task.cancelled`, and by `action.reported_done`, `action.waived` or `action.marked_done` when it leaves the builder no approved action but Deploy a live app (FR-179). The builder is set by `task.claimed` and cleared when the task returns to Ready or Backlog or is cancelled.
- `criteria`: state. `reviews`: verdict. `actions`: state, and for Deploy a live app its image digest (from `action.image_recorded`) and the push grant of its last start (from `action.started`).
- `holds`: the open set with reasons.
- `comments`: id, task, author kind, author seat id and creation time for comments on tasks with retained content.
- An adopted owner's hosted account ID, as recorded by
  `workspace.hosted_account_bound`.
- `rule_checks`: result, and override (who and when; the reason is text and outside the replay). `rules`: enabled and current version.
- `projects`: paused and spent.
- `seats`: automatic restart count. `inbox_items`: the state and subject
  of restart, claim eligibility and reclaimed-task waiting items. The
  reclaimed-task item also rebuilds the former builder and wait at opening.
- `task_steps`: every row.
- `tasks.delegate_seat`, tag membership, kind, state and revision, release
  exclusions, and task-label membership.
- Mention state and whether Ask again is required, the ending of each
  attempt, and the id, author and time of each chat message whose content
  is kept.
- Each seat’s declared capabilities and each access response’s read state.

Everything else is outside the replay: text, links, the work reference, lease due times, last polled, job results, stored command outcomes, and the `credentials`, `credential_readings` and `helpers` tables, limited until included.

## What the app shows in version 1

The clickable prototype is the design reference. Version 1 makes these screens real and leaves the rest for later.

One rule covers every word the owner reads: a word on an owner-facing screen that a person trying the app asks about, or stops at, is a defect. As a starting list, these engine terms do not appear on an owner-facing screen without a plain-language replacement: hook, lease, rule version, pending transition, seat, poll, hold, round, strength rank and override. The table below, and the Needs you choices table under Holds, use the engine's own names to say what each screen holds, not what it says.

| Screen | In version 1 |
| --- | --- |
| Sign-in | The owner signs in. One owner per installation. On a new installation the screen first creates the owner's sign-in. |
| Setup assistant | On a new installation the signed-in window opens on the setup assistant, with no left pane: a welcome, two logins from two providers, a General seat the app runs for each login, and a first task. Leaving it opens the Kanban screen with the setup checklist. It is defined in [onboarding/PRD.md](onboarding/PRD.md). |
| Setup checklist | After the assistant is left: a card on the Kanban screen with four steps read from the workspace, setup progress in the left pane, and a spotlight that dims the window and leaves the next control lit. It is defined in [onboarding/PRD.md](onboarding/PRD.md). |
| Kanban | Six lanes driven by task state and holds, with Blocked just before Ready, with the project and agent filters, and a filter that shows cancelled tasks. A task waiting on a provider limit says on its card which account it is waiting for and when that account resets. Ready account waits include General seats with standing to build the task. In review account waits include eligible General reviewers. The app labels this screen Task board. Milestone 8 adds List, named delegates, priority marks, labels, tags and the command menu. |
| Add task | A prompt-first sheet ("Ask your team to do something") with a plain-English prompt box, inline Project pill, Folder or link pop-over, Priority pill (Normal by default), a ready banner, "Save as an idea", "Start task", and a collapsed-by-default Advanced section for custom title (auto-generated from the first line when left blank), specific checks to pass, outward actions, labels and tags. Picking a project fills the folder or link when empty with the work reference of the project's most recently added task that has one and whose content is still present; the pop-over also offers Paste link and Choose folder on this Mac. Owner prompt-only tasks without explicit build checks start directly in Ready for whole-task build and independent review; adding explicit build checks runs `task.before_ready` checks and keeps a failed check in Backlog with the reason. |
| Task page | Contract, criteria with evidence, and where the work is. A task with Deploy a live app has the Live app card (FR-181). Comments is the first tab and opens by default (FR-045). Activity shows the log read from events and every handoff as it happens. A Timing section lists the steps in order with durations, and a rule checklist with each rule's result, reason and time. A failed check has an Override button. A task waiting on a provider limit names the account and its reset time. A task in Backlog has a Draft contract button, which asks a planner to write its contract. |
| Needs you | Questions passed on, approvals, stopped actions, unconfirmed outward actions, access requests, budget pauses, tasks past the round limit, tasks every agent was refused, tasks still waiting after the app takes them back, checks past the re-run limit, rule checks that could not run, accounts signed out during a run, provider limits with no reset time, tasks no connected agent may review, and tasks an agent added whose contract needs completing, and work snapshots, builds and deploys of live apps that failed or could not start. One item covers an offline orchestrator, one says when agents have added 50 open tasks, one opens for each agent that stops repeatedly (FR-049), and one says when a subscription payment didn't go through (FR-018). Every item has the choices listed under Needs you choices. The Mac app sends a macOS notification when an item opens. When notifications are off for the app, the screen says so, with a button that opens System Settings and tries to show Leverage's notification settings. Milestone 8 adds numbered solutions, Other, recommendations and mentions of the owner grouped by agent. |
| Decided for you | Every call the orchestrator made alone: questions it answered by deciding, not those it answered from the record, and outward actions it approved, marked when they cannot be undone: an approval once its action is done, and either once its task has ended. An approval whose action was announced as started says that it may already have gone out. The owner can overturn a decision. Overturning an approval while the action remains open stops the action. The owner can record one objection to the latest approval of an action already reported or marked done while the task is Finishing or Done. The record does not change the action. |
| Activity | The event log as a feed, with the Important and Everything filter. No chat. Important keeps the event types the contract lists as important. |
| Chat | Milestone 8 adds a workspace chat below Needs you, with task attachments, mentions and delegation. |
| Views | Milestone 8 adds saved filters, layouts, grouping and sorting, with distinct task counts above Projects. |
| Agent roster | Seats with provider, model, effort, role, permissions, on or off, and connection and restart status (FR-050). Connecting a seat the app runs picks its credential and starts it, and no token is shown. Connecting a seat that connects on its own shows its landing prompt, with the token inside, once, with a Copy button. The Connect sheet offers the two as "Native: run on my login" and "Prompt: paste into any agent", and General is the role it picks first. Changing the role of a running seat the app runs to or from General restarts it in the new role. A seat the app runs needs a login: with none, the Native choice shows a sentence and a button that opens Add credential in place of the form. If the login read fails, the sheet offers Try again. Its model is picked from a drop-down of the model catalog's models for the login's provider, and its effort from a drop-down of the efforts that model accepts, each with the tool's default first and picked; the Change sheet offers the same drop-downs. A seat that connects on its own has no model or effort field: it reports its own when it lands, and the roster shows what it reported. Connect and Change end with the permissions Work on tasks, Deliver tasks and Create tasks, all on for a new agent. In milestone 8 the Agents tab opens to the live floor, with each enabled agent’s work, status and reported spend, and disabled agents listed below. |
| Projects | The list, each brief, budget and pause. A brief is edited as one list and saved whole. |
| Rules | Each rule's switch, moment, scope, checker, and parameters or instruction. Save, revert to default, add a custom rule. Each row shows how often the rule ran, its average time and its tokens. How often a rule ran counts its checks that applied, and its average time is queue plus run for each attempt. The row also shows how often its checks were overridden. The list has two parts: Orchestrator rules, the rules a model checks, among them the approval of outward actions, and Other agent rules, the rules the app applies. |
| System health | One line on every screen: whether the timer sweep and the orchestrator are running, and whether the daily backup is late. |
| Account menu | One row at the foot of the left pane, below the system health line, that opens Subscription, Settings and Sign out. See Subscription. |
| Subscription | Choosing a plan, paying through Stripe, the plan, the payment method, receipts and cancelling. See Subscription. |
| Settings | Appearance previews (FR-005) and the app's version below. Open it from the Leverage menu or with Command-comma. The account menu also opens it. |
| Credentials | Its own tab in the left pane. Logins and API tokens grouped by provider, each account's limits and available resets, Refresh and Verify all, and the Add credential pop-up. Add credential for logins arrives in the Core loop milestone; a row's limit sentence and Sign in again in the Handoff milestone; API tokens and the rest in the Credentials milestone. |
| Handoff | Its own tab in the left pane. The handoff rules as plain sentences, with no switch, and the one order of accounts, which the owner can reorder. The tab and the default order arrive in the Handoff milestone, reordering in the Credentials milestone. |

The Rules tab has four sections: Rules, Skills, Roles and Analytics. [Analytics](#analytics) adds the Analytics section in milestone 7. Later: the Skills and Roles sections, Routines and the orchestrator conversation. [Directing agents](#directing-agents) adds the Chat tab, the live floor on the Agents tab, suggested solutions in Needs you, dependency tags, the command menu, and the List layout with views and labels. The Rules tab also holds the workspace's settings: the lease length, the two check timeouts, the maximum rounds, the re-run limit and the recovery time ceiling, each within fixed bounds. A changed setting applies from the next time it is used.

## Quality requirements

| Area | Requirement |
| --- | --- |
| Atomicity | A command commits its state change, events, steps and rule check rows together, or changes nothing. |
| Ordering | Events are ordered per workspace in commit order. A reader that follows `seq` never misses a committed event. |
| Idempotency | Repeating a mutating call with the same key writes nothing new and returns the command's current outcome. Keys are kept for at least 7 days. |
| Clocks | Work durations come from the database clock. Timer events carry their due time, and no step has a negative duration. For the separate access deadline, see [Hosted workspace access](#hosted-workspace-access). |
| Timers | Due timers are applied before any command on the same task. A sweep triggers the rest, including workspace-scoped timers such as the orchestrator-offline detector, at least every 30 seconds and records each run. |
| Speed | App-run checks add at most 50 ms to a transition at the 95th percentile; measured at 1.1 ms with 50 active seats and the shipped app-checked rules on ("Every task needs specific details" off) in the Rule checks milestone, on 2026-11-20. Writing events and steps adds at most 20 ms at the 95th percentile; measured at 4.7 ms with 50 active seats on 2026-11-19. Measured again on commit 8d5f0eed on 2026-12-05, on a Mac that other work kept busy: app-run checks 2.4 and 2.6 ms and event and step writes 6.60 ms and 6.61 ms in two 50-seat runs, so both targets are met ([Measurements](IMPLEMENTATION.md#measurements)). |
| No silent waiting | If the orchestrator is offline, the owner sees one Needs you item within 120 seconds, and waiting checks queue again on their own when it returns. The Mac app sends a macOS notification when work stops and needs the owner, which is each time a Needs you item opens. |
| Security | Seat tokens are stored hashed, are revocable and are sent as bearer tokens. The token of a seat that connects on its own is shown once, inside its landing prompt, and removing the seat ends it. A seat the app runs receives only its own token, issued fresh each time the helper starts it and never shown. Each role reaches only what the Roles table allows. Results returned by models are validated against fixed shapes and treated as data. Provider logins stay inside the providers' own tools and API tokens in the macOS Keychain, and neither reaches the server or its database. No secret appears in the repository, a log, an event, a test fixture or a screenshot, and records name a credential by its id only. |
| Privacy | Event payloads hold no content and name a credential by its id only. Comment text stays in task content. The event and the add-comment receipt carry IDs. The server sends content only to seats. The roster shows each seat's provider, and a handoff to another provider shows in the task's log as it happens. Deleting a task's or a project's content leaves its timing intact. |
| Audit | Every rule change, override, approval and hold has an actor and a time. |
| Deletion | The owner can delete the content of a task or a project, once the task is Done or Cancelled or every task of the project is, and remove a seat or a custom rule. Each writes an event. Deleting a project's content deletes its tasks' content too, and content includes its comments and what checks and jobs wrote about it. The [Imaginarium project](#the-imaginarium-project) is the exception: its content is deleted one task at a time. |
| Backups | The database is backed up daily, by a container that writes a `pg_dump` file to a folder on the owner's Mac and keeps the newest 14, and a restore is tested before release, because the log cannot be rebuilt. Provider logins and API tokens are on the owner's Mac, outside the database and its backup, and are never copied into it. After a restore the owner runs Verify all and signs in again where needed. |
| Migrations | After the core-loop milestone, schema changes are forward-only and never rewrite events. |
| The app's own health | The server logs every refused command and every error, and exposes the sweep's last run and the queue lengths. |
| Fixed lists | The contract's registry file is the authority for hold reasons, event types, refusals and check results. The tables in this PRD stay, and a check in continuous integration fails when one of them and the registry differ. |

Tests that must exist before release:

1. **Replay.** Rebuilding from the log reproduces the columns listed under Data model.
2. **Step partition.** For random command sequences, each task's steps touch end to end and sum to its lifetime.
3. **State table.** Every state and command pair either transitions as specified or is refused. The pairs include Approve action, Stop action, Waive action and Return for rework.
4. **Gate.** For each gated hook, a transition with an enabled gate rule and no result row cannot commit. An outward action cannot be approved while a gate on it has no result. For each policy hook, the rule's effect is tested on and off.
5. **Idempotency.** Every mutating call is repeated and writes once.
6. **Concurrency.** Twenty seats claim at once and no task is claimed twice. A reader tailing by `seq` at the same time never sees a number lower than one it has seen, and never a gap that fills later.
7. **Timers.** A command that arrives after a lease's due time is refused before the sweep has run, and the expiry is recorded at the due time.
8. **Golden traces.** Six to eight command sequences with their exact expected events and steps. Two more are written for a workspace with no rules, for the Core loop milestone, which is built before any rule exists. Five more are written for the Handoff milestone, also for a workspace with no rules. Four more are written for the Rule checks milestone. Four more are written for the Questions and approvals milestone. One more is written for the Credentials milestone. Every track builds against them. One covers stop, return for rework, pass, approve and done. One has two outward actions and one custom rule at "before anything goes out".
9. **Interrupted run on a limit.** A task whose credential hits a limit after work is saved continues on another credential with its passed criteria and evidence intact. Recorded provider replies stand in for a real limit.
10. **Login found signed out.** A sign-out found during a run hands off, or holds the task with a Needs you item. A recorded reply stands in for a real sign-out.
11. **Recovery time.** Recovery time is the interval between the two named events, and no read or heartbeat ends it.
12. **Registry.** The fixed lists in this PRD equal the contract's registry file. The check fails when a hold reason, an event type, a refusal or a check result is in one and not in the other.

## Build order and tracks

The contract is written first by one person. After that, seven tracks with separate ownership can run in parallel.

### Milestones

1. **Contract.** Everything two tracks touch, written and reviewed before anything else starts:
   - the migrations for every table under Data model;
   - the registry file, which is the authority for the fixed lists: event types with their payload schemas, hold reasons, refusals, check results and release reasons;
   - the check that fails in continuous integration when a table in this PRD and the registry differ;
   - the table of states and commands, for agents, for the owner and for the helper's reports;
   - the step table: which event opens and closes which step;
   - the hook list with what a failed gate does;
   - the job kinds with their input and result shapes;
   - the role table;
   - the model catalog;
   - the interface schema for agents and for the owner, with the `GET /v1/next` response;
   - the helper interface: how the helper signs in, how it learns what to start, stop, check, install or read, and what it reports (started, stopped, limit reached, signed out, check results and readings);
   - the in-process interface between the transition function and rule gating;
   - the generic shape of a credential reading, with the reset-entry form (count, kind, expiry), the reading states, and the report of a limit or a sign-out. A provider's reader shape is provisional until a real capture of that provider's limit and sign-out output exists;
   - the timer list: each timer, its scope (task or workspace), its due-time source and the event it writes;
   - the golden traces.
2. **Core loop.** The transition function with timers, event append, steps and leases. Seat sign-in, idempotency and the agent calls for claim, briefing, pass, submit and review. Account setup: the helper, installing a provider's tool, Add credential for logins, in two steps with its checks, a credential on each seat the app runs, and the helper's launcher, which starts such a seat. The Mac app has sign-in, the board, the Credentials list with Add credential for logins, the Agent roster, Add task and the task page. Owner commands: create the owner's sign-in, sign in and out, issue the helper's token, add and verify a credential, install a provider's tool, connect a seat, start and stop a seat the app runs, add a task, complete its contract, cancel a task, allow one more round, remove a seat. For this first run the server and PostgreSQL run in Docker containers on the owner's Mac. No rules yet. The helper starts the builder and reviewer runners on the logins the owner connected in this milestone, so the owner never starts an agent by hand, and the two seats finish a task end to end, including one failed review. This is the first milestone the owner can use end to end without a terminal. Speed is measured here.
3. **Handoff.** Limit and sign-out detection in the helper. The `credential_limit` and `credential_signed_out` holds, the `wait_limit` step, the handoff transitions, and the record of which credential did each claim and each review. The same record covers each job once jobs arrive in the Rule checks milestone. The Needs you screen, with the item for each hold that waits on the owner, and the macOS notification. The other owner commands the Needs you choices rest on arrive here: promote, edit a contract, hold and resume, and pause, resume and change a seat. The daily database backup and the tested restore. The Handoff tab with its fixed rules and the default order: logins above API tokens, in the order they were added. The launcher already exists. Its acceptance test is the first-sign-in-to-first-Done scenario including an interrupted run: a limit after work is saved, a login found signed out, and one account at its limit while the next is signed out. The recovery time is recorded in each, and the owner sets the recovery time ceiling before this milestone is called done.
4. **Rule checks.** Rule records and versions, hooks, app checkers, the orchestrator seat started by the helper, model check jobs, pending transitions, timeouts, overrides, rules in the briefing, the Rules settings and the Timing section. The eval suite for the specific-details rule, which the rule must pass before this milestone is done. Four of the seven shipped rules are created here and start to act in the Questions and approvals milestone, with the commands their effects need; so do the custom-rule moment "before anything goes out" and the scopes by project and by outward action. Until then a failure routed to the orchestrator is delivered as one routed to the owner is.
5. **Questions and approvals.** Worker questions, outward actions and the Finishing state, escalation, the remaining Needs you items, Decided for you and budget holds. Projects, with their screen and commands, changing a task's priority, project and cap, the Activity screen, deleting content, changing workspace settings, and the MCP server over the whole agent interface. The eval suite for the rule that approves outward actions, which the rule must pass before this milestone is done.
6. **Credentials.** The rest of the Credentials screen: adding an API token, the usage and reset readers for each provider, each account's limits and available resets, Refresh and Verify all, reordering the handoff order, and renaming and removing a credential.
7. **Analytics page.** Over data collected since the core-loop milestone. In this build since 2026-12-01. The requirements are FR-155 to FR-169 under [Analytics](#analytics), and the reasons, data sources and build order are in [docs/analytics/PRD.md](analytics/PRD.md#build-order).
8. **Directing agents.** The live agent floor, the chat and delegation, suggested solutions in Needs you, dependency tags, the command menu, and views with labels. Its build order, which starts with its contract changes, is in [docs/directing/PRD.md](directing/PRD.md#build-order).
9. **Hosted apps.** In this build since 2026-12-01, accepted by the owner's delegated judge the same day. The requirements are FR-170 to FR-188 under [Hosted apps](#hosted-apps), with the hosting service's own in [docs/hosted-apps/PRD.md](hosted-apps/PRD.md#requirements). Its build order, from the spike to the account service, is in [docs/hosted-apps/PRD.md](hosted-apps/PRD.md#build-order); the server's part starts with the contract changes listed under [What Hosted apps adds to the contract](#what-hosted-apps-adds-to-the-contract).

### Tracks

| Track | Owns | Needs first | Verified by |
| --- | --- | --- | --- |
| A. Core engine | Transition function, timers, event append, step tracker, replay. For handoff: the `credential_limit` and `credential_signed_out` hold reasons, the `wait_limit` step, the timer that lifts a credential hold, the handoff transitions and the per-claim credential record | The contract | Tests 1, 2, 3, 6, 7 and 11, and tests 9 and 10 together with G |
| B. Rules engine | Rule records, scopes, checkers, check jobs, pending transitions, overrides, briefing, and the comparison the provider rule makes | The contract, including the gating interface | Test 4, plus timeout and override tests, and the eval suite of each shipped rule a model judges |
| C. Interfaces | Agent, owner and helper HTTP calls, sign-in, idempotency, the sweep trigger, and the owner commands for credentials and handoff | The contract | Test 5, plus tests against the interface schema |
| D. Clients | MCP server, reference runner. The reference runner is what the helper starts for a seat the app runs. | The interface schema | A full task run against C |
| E. Mac app | The screens listed above except the Credentials and Handoff screens and the Add credential pop-up, which are track G's. The Needs you items and the macOS notification. Sign-in, the Agent roster, Add task and the task page in the Core loop milestone. | The owner interface schema and F's queries | UI tests of each screen |
| F. Read queries | Timing and rule queries, the task timeline, recovery time | The tables and the golden traces | Query tests on logs produced from the golden traces |
| G. Credentials | The helper with its launcher for seats the app runs, installing the providers' tools, limit and sign-out detection, the usage readers for each provider, the add flow, and the Credentials and Handoff screens. The launcher and the add flow are delivered in the Core loop milestone, detection in the Handoff milestone. | The contract, A's handoff transitions, C for the owner and helper calls, and D's reference runner, which the launcher starts | The acceptance criteria for Credentials, and tests 9 and 10 together with A. Track G first records a real reply from each of the Claude, Codex, Gemini and Grok login tools, and writes each reader from it. Recorded replies are committed only after account emails, account ids, tokens and the providers' plan identifiers are removed. |

Every track starts from the contract. B and C build against the gating and transition interfaces with stubs, then integrate on A. Track A owns all timer logic, and the sweep in track C only triggers it. The same split holds for handoff. Track A owns the two credential hold reasons, the `wait_limit` step, the timer that lifts a credential hold at the earliest reset, the handoff transitions and the per-claim credential record. Track B owns the comparison the provider rule makes. Track C builds the owner commands and track E the Needs you items. Track G's helper detects a limit or a sign-out and reports it to the transition function only through the helper interface in the contract. The server lives in `api/`. The Mac app and the helper live in `mac/`. Test 12 belongs to the contract and runs in continuous integration.

## Release acceptance criteria

Version 1 is done when every line below is shown to hold.

- [ ] A task added through the form reaches Done through a builder seat and a reviewer seat that the app started from the owner's connected logins, with no manual database change and no terminal.
- [ ] Every command in that run that has a row in the lifecycle table wrote the events the table names for it, plus only the rule check, job, hold, Needs you, `credential.switched` and `action.lease_granted` events this PRD requires alongside them, and the replay test passes on its log.
  (Partly proven. Both runs below add their task through the form's own
  code: `ContractDraft` folds the typed fields into the two commands and
  `AddTaskSave` sends `add_task` then `complete_contract`, each with its
  own key. Both live in `mac/Sources/LeverageKit/ContractDraft.swift`, and
  `AddTaskModel.save()` in the app calls them. With the shipped rules off:
  `mac/Tests/LeverageEndToEndTests/EndToEndTests.swift` "a builder and a
  reviewer the helper started take a task to Done through one failed review",
  with `scripts/e2e_core_loop.sh` running `leverage:verify_log` over its
  database. With the shipped rules installed and on:
  `mac/Tests/LeverageEndToEndTests/RuleChecksEndToEndTests.swift` "a task
  goes from the form to Done with the shipped rules on and an orchestrator
  checking it", with `scripts/e2e_rule_checks.sh` running
  `leverage:verify_log` over its database. What the form sends is tested in
  `mac/Tests/LeverageKitTests/AddTaskSaveTests.swift` and, through the app's
  model, in `mac/Tests/LeverageAppTests/AddTaskModelTests.swift` "Save task
  sends Add task and then Complete contract, each with its own key".
  `api/test/engine/log_audit_test.rb` "an event the command's
  row does not allow is found" and "a command that wrote fewer events than
  its row names is found"; `api/test/integration/core_loop_test.rb` "trace 09
  runs over HTTP through the three interfaces, and its log replays and passes
  the audit". Not yet: in both runs the builder's and reviewer's logins and
  tools are stand-ins, not the owner's connected logins, and the window's
  sheet and `AddTaskModel` itself run only in the app's unit tests.)
- [x] The task page shows steps that sum to the task's lifetime to within one second.
  (Proven: `api/test/interfaces/task_page_test.rb` "the steps are the task's
  step rows in order, they touch end to end, the open one is measured to
  as_of, and they sum to the lifetime exactly";
  `api/test/engine/step_partition_test.rb` "each task's steps touch end to
  end and sum to its lifetime", over random walks;
  `mac/Tests/LeverageAppTests/TaskPageStepTimesTests.swift` "each case's
  rows, Before it left Ideas and Total are exactly as the server's split and
  the rules say".)
- [ ] Every line of Acceptance criteria for Credentials holds. The line on a Claude reset grant is shown only if a test account with a reset grant exists.
- [ ] Each of the Claude, Codex, Gemini and Grok logins can be added and verified through the pop-up.
- [x] One task reaches Done with its builder connected through the MCP server.
- [ ] A run whose login hits a limit after work is saved continues on another login of the same provider, with its passed criteria and evidence intact.
  (Proven: `mac/Tests/LeverageEndToEndTests/HandoffEndToEndTests.swift` "a
  limit on the builder's login hands the task to the next login of the same
  provider (L901)", run by `scripts/e2e_handoff.sh`, which asserts that the
  build prompts after the limit ran in the second login's settings folder
  only, with the saved-work check of
  `mac/Tests/LeverageEndToEndTests/HandoffHarness.swift`, which compares the
  passed criterion's evidence ids, kind and value and its file.)
- [ ] The same run continues on a credential of another provider when that is the next one in the handoff order.
  (Proven with stand-in tools, not a real provider's:
  `mac/Tests/LeverageEndToEndTests/HandoffEndToEndTests.swift` "a limit on the
  builder's login hands the task to a login of another provider, with its
  model (L902)", where a Codex login's limit moves the builder to a Claude
  login that was next in the default order, `credential.switched` carrying
  that login's model and the stand-in Claude runs naming it, with the
  saved-work check of
  `HandoffHarness.swift` (one claim, by the same builder seat);
  `mac/Tests/LeverageEndToEndTests/HandoffOrderNoticeCeilingEndToEndTests.swift`
  "Team, Gemini, Claude: the run goes on with Gemini" and "Team, Claude,
  Gemini: the run goes on with Claude", which add the same four logins in the
  same order, let the owner's reorder command set two different handoff
  orders, and assert one `credential.switched`, to the first eligible
  login below Team in the owner's order, with the passed-over login's tool
  never running a build prompt. Run by `scripts/e2e_handoff.sh`, which runs
  each test through `scripts/swift_test_complete.py`, so a run that exits 0
  before every test ran fails. Not proven: a run on real
  providers' tools.)
- [x] A login found signed out during a run hands off to the next available credential. With none available, the task is held with `credential_signed_out`, a Needs you item asks the owner to sign in again, and the work continues once a login is verified.
  (Proven: `mac/Tests/LeverageEndToEndTests/HandoffEndToEndTests.swift` "a
  signed-out login hands the task to the next login (L903, first half)" and
  "a signed-out login with no other login holds the task until Sign in again
  (L903, second half)", run by `scripts/e2e_handoff.sh`, the same proof as the
  ticked sign-out line of Acceptance criteria for Credentials. The stand-in
  Claude tool plays `mac/Tests/StandIns/replies/claude/run-signed-out.json`,
  recorded from the real tool with no login, `"basis": "recorded_no_login"`.)
- [ ] One account reaches its limit while the next one in the order is signed out: the task is held, the Mac app notifies the owner, and after the owner signs in again the work continues with its passed criteria and evidence intact.
  (Proven in two parts, with stand-in tools. The hold and the continuation:
  `mac/Tests/LeverageEndToEndTests/HandoffEndToEndTests.swift` "a limit while
  the next login is signed out holds the task until Sign in again on that
  login (L904)" asserts, in order, `credential.limit_reached`, the
  `credential_signed_out` hold, the opening of the `account_signed_out` item
  naming the next login, `credential.verified`, the hold closing,
  `credential.switched` to that login, and the task reaching Done, with the
  saved-work check of `HandoffHarness.swift` (the passed criterion's
  evidence ids, kind, value and file). The notification:
  `HandoffOrderNoticeCeilingEndToEndTests.swift` "the item the run opens
  names Two and is captured open; the wait stays within the owner's ceiling"
  reads the open item as the app's watcher does, and
  `mac/Tests/LeverageAppTests/HandoffCaptureRenderTests.swift` "the item
  opening while the app runs is posted once, naming the signed-out account
  and the task" feeds that capture to the app's own `InboxWatcher` and
  asserts one posted notification, titled "Two is signed out", whose body
  names the task; `scripts/e2e_handoff.sh` runs it on a Mac and
  `scripts/render_handoff_captures.sh` runs it in CI's macOS job. Not
  proven: that macOS delivers the notification, because the app's notifier is
  a stand-in, and what the owner sees on screen.)
- [ ] In each of the four interrupted runs above, the recovery time is recorded and is no longer than the recovery time ceiling, and the app tells the owner what happened in plain language.
  (Proven for each of the four runs, with stand-in tools, against a ceiling
  of 600 seconds that the tests set through the Workspace settings command,
  below the 900-second ceiling decided under Open decisions. In
  `HandoffEndToEndTests.swift` "a limit on the builder's login hands the task
  to the next login of the same provider (L901)", "a signed-out login hands
  the task to the next login (L903, first half)" and "a signed-out login with
  no other login holds the task until Sign in again (L903, second half)", and
  in `HandoffOrderNoticeCeilingEndToEndTests.swift` "Team, Gemini, Claude:
  the run goes on with Gemini", "Team, Claude, Gemini: the run goes on with
  Claude" (a handoff to another provider) and "the item the run opens names
  Two and is captured open; the wait stays within the owner's ceiling" (a
  limit while the next login is signed out), `checkCeilingAndCapture`
  asserts that the task page has one recovery time, closed, and no longer
  than the ceiling; the two other runs of those forms in
  `HandoffEndToEndTests.swift`, "a limit on the builder's login hands the
  task to a login of another provider, with its model (L902)" and "a limit
  while the next login is signed out holds the task until Sign in again on
  that login (L904)", set the same ceiling and `checkWithinCeiling` asserts
  the same of them. In all eight, `checkHandoff` asserts that it starts at
  the interruption's event and ends at the switch or the continuing seat's
  first event;
  `scripts/e2e_handoff.sh` also runs `leverage:recovery_times` over each run
  and, for each of the eight, rejects output that carries the literal
  "(default)" marker (`scripts/test_e2e_core_loop.py`
  `HandoffRecoveryTimesTests` shows the refusal), which
  `api/test/engine/recovery_time_test.rb` "DEFAULT_CEILING_SECONDS is the bar
  only while the workspace has no ceiling" shows appears only while the
  workspace has no ceiling. The script also requires the table to show the
  owner's ceiling, `bar 600 s` (`HandoffRecoveryTimesTests`;
  `HandoffCeilingListTests` checks that the script's list of the eight
  matches the tests that set the ceiling, and fails on any
  `setOwnerCeiling` call that no listed test reaches or that sets another
  number of seconds).
  `mac/Tests/LeverageAppTests/HandoffCaptureRenderTests.swift` "the task's
  Activity tells the interruption and the return in plain language, from the
  run's log" renders each run's captured task page with the app's
  `TaskPageModel` and asserts the Activity lines, for example "One was signed
  out, so Builder stopped. Back at work at once." (the account's name first),
  "Back at work after N minutes." for a wait, and, after a handoff, "Builder
  moved from One to Two and went on from the saved work."
  Not proven: any run on real providers' tools, and how the Activity looks
  on screen.)
- [x] With the acceptance-criteria rule on, no agent call or planner draft can move a task with only the review criterion into Ready, while an owner's prompt-only completion starts directly unless explicit build criteria or a seat-created task require checks. With it off, the same call with only the review criterion succeeds.
  (Proven for seat-created tasks and planner drafts with the review criterion
  and no build criterion, while an owner's prompt-only contract records
  `not_applicable` and starts directly unless explicit build criteria are
  supplied; an override is the line below's:
  `api/test/integration/rule_checks_test.rb` "L907: an owner's prompt-only
  contract enters Ready with not_applicable checks; explicit build contracts
  and seat-created tasks stay gated" and "L907: with the acceptance-criteria
  rule on a planner's draft with no build criterion stays in Backlog; off, it
  is Ready".)
- [x] A model-checked rule blocks a submit. The reason reaches the builder and the check's attempts show queue time and run time.
  (Proven: `api/test/integration/blocked_check_timings_test.rb` "a failed
  model check of a submit shows each attempt's queue and run time, and its
  reason reaches the builder".)
- [x] Stopping the orchestrator seat the app runs, while no General seat counts for the orchestrator, opens one workspace-level Needs you item within 120 seconds. Starting it again queues the waiting checks without any click.
  (Proven:
  `mac/Tests/LeverageEndToEndTests/RuleChecksAgentsEndToEndTests.swift` "a
  stopped orchestrator opens one workspace item, and starting it again lets
  the check through", run by `scripts/e2e_rule_checks.sh`;
  `api/test/engine/role_presence_test.rb` "the 120-second bound of L909 holds
  when a General seat stops polling" and "a General seat holding a task or a
  review does not count however recently it polled";
  `api/test/engine/check_error_item_test.rb` "the log attributes a retry to
  orchestrator recovery before an offline item opens", for the errored check
  queued again with `check.queued` and `job.queued`.)
- [x] An override on a failed check is recorded with who, when and why, and lets the task proceed: for a refused submit, claim or move to Ready, on the seat's next request.
  (Proven: `api/test/integration/rule_checks_test.rb` "L910: an override of
  a failed acceptance-criteria check lets the next Complete contract move the
  task to Ready" and "trace 17 runs over HTTP: a submit refused, let through
  once and resent (L910), the re-run limit and a warn rule";
  `api/test/integration/override_claim_completion_test.rb` "L910: a claim a
  failed check refused is let through by the owner's override and completes
  on the seat's next request".)
- [x] Editing a rule creates a new version. Earlier checks still show the version they ran against.
  (Proven: `api/test/integration/rule_version_checks_test.rb` "a check made
  before the owner saves a rule keeps version 1 on the task page, and the
  next check runs on version 2"; `api/test/engine/entries/save_rule_test.rb`
  "it writes rule.changed for version 2 and the earlier check keeps version 1
  (trace 17, command 16; L911)".)
- [x] A reviewer from any provider that has built the task is refused while the provider rule is on, including a provider the work reached by handoff.
  (Proven: `api/test/engine/rules/provider_rule_test.rb` "a reviewer whose
  account is of a provider the work reached by handoff is not allowed
  (L912)"; `api/test/integration/rule_checks_test.rb` "trace 19 runs over
  HTTP: the provider rule's skips and no review offered (RD-12, L912), L913,
  offline and back", whose refused reviewer of the provider reached by
  handoff `api/test/contract/traces_test.rb` asserts.)
- [x] A reviewer whose credential hits a limit never continues on a credential of a provider that has built the task.
  (Proven while the provider rule is on and covers the task, as Candidates
  states; with the rule off, a review may continue on such a credential:
  `api/test/engine/rules/provider_rule_test.rb` "a limited reviewer's
  candidate of a built provider is passed over and one of another provider is
  taken (L913)"; `api/test/engine/candidates_test.rb` "rule 3 with a gating
  world: a reviewer's limit with no candidate the world allows below releases
  the review (L913)"; `api/test/integration/rule_checks_test.rb` "trace 19
  runs over HTTP: the provider rule's skips and no review offered (RD-12,
  L912), L913, offline and back".)
- [x] A command sent after a lease's due time is refused before the sweep runs. The steps show waiting in Ready from the due time.
  (Proven: `api/test/engine/golden_traces_test.rb` "trace
  10-leases-no-rules runs whole and writes exactly its events and steps";
  `api/test/engine/timers_test.rb` "test 7: a call after the due time is
  refused lease_expired, and the expiry commits at the due time";
  `api/test/engine/steps_test.rb` "trace 10's events yield exactly its
  steps, and the task's steps sum to its lifetime".)
- [x] A reviewer whose runner is stopped loses the review, and another reviewer claims it.
  (Proven: `mac/Tests/LeverageEndToEndTests/EndToEndTests.swift` "a stopped
  reviewer releases its review and a second reviewer passes it", run by
  `scripts/e2e_core_loop.sh`; `api/test/engine/entries/claim_review_test.rb`
  "a review whose lease is past its due time is claimed by another reviewer,
  after the lease ends".)
- [x] A task with an outward action cannot have it approved before its review passes, and is not Done until the action is reported done or waived.
  (Proven: `api/test/integration/questions_approvals_test.rb` "a form action
  survives both contract requests and reaches Done after review and
  approval"; `api/test/engine/golden_traces_test.rb` "trace
  22-finishing-edges runs whole and writes exactly its events and steps",
  for the waived action.)
- [x] A builder whose lease expires after an approval leaves the task held with a Needs you item, and no other seat can claim it.
  (Proven: `api/test/integration/questions_approvals_test.rb` "an expired
  Finishing lease opens Unconfirmed action and a second builder cannot
  claim" and "a run reported stopped leaves the approved action and its
  lease until expiry".)
- [x] Every outward action the orchestrator approved appears under Decided for you.
  (Proven: `api/test/integration/decided_for_you_test.rb` "both actions the
  orchestrator approved are listed with the seat that decided, the task page
  keeps each approval's reason, and the owner's approval is not listed";
  `api/test/interfaces/decisions_read_test.rb` "the read
  lists only decisions and orchestrator approvals of its workspace, newest
  first".)
- [x] Cancelling a task with a pending check withdraws the check, and the holder's next call is refused with `task_cancelled`.
  (Proven: `api/test/engine/cancelled_provisional_holder_test.rb`
  "cancelling a task under a provisional claim: the claim reads
  task_cancelled and the seat's next call is refused task_cancelled" and
  "cancel under the provisional claim: every call is refused task_cancelled
  and GET /v1/next tells the claim's outcome";
  `api/test/integration/rule_checks_test.rb` "trace 18 runs over HTTP: the
  claim gate, the done gate, and each ending's code read by its requester
  (rule 11, L919)", for a pending review verdict.)
- [x] Repeating each agent call with the same key writes no second event.
  (Proven for a repeat by the same caller while its key is kept, at least 7
  days as Idempotency states: `api/test/interfaces/idempotency_test.rb` "every
  served operation that changes something has a case, and the one exception
  is IN-9's" and each operation's "a repeat of the key answers the first
  outcome and writes nothing"; `api/test/engine/entries/command_key_retention_test.rb`
  "commands and sweep runs older than 7 days go; younger ones stay; no event is
  written".)
- [x] No seat can read or change anything outside what the Roles table allows.
  (Proven: `api/test/interfaces/roles_matrix_test.rb`, whose generated cases
  refuse every agent operation a role does not list, and another seat's work
  for each scoped one it lists;
  `api/test/interfaces/caller_interfaces_test.rb`, whose generated cases
  "only the …'s token gets past sign-in" send every served operation the
  other interfaces' tokens and no token, and assert 401 with nothing
  written.)
- [x] A database restore from backup passes the replay test.
  (Proven: `api/test/integration/backup_restore_test.rb` "a dump of trace
  09's log restores into a new database where the replay and the audit pass
  and the rows are the same"; `scripts/restore_drill.sh`.)
- [x] The speed targets are met, or the measured numbers replace them in this PRD.
  (Proven: the Speed row of Architecture and
  [Measurements](IMPLEMENTATION.md#measurements), two 50-seat runs of
  `scripts/speed_run.sh` on commit 8d5f0eed on 2026-12-05.)
- [x] Each shipped rule that a model judges passes its eval suite at the pass bar set for each supported model.
  (Proven: `evals/specific-details/RESULTS.md` and
  `evals/approves-actions/RESULTS.md`, with their `RESULTS-general.md`:
  the default models of the Claude, Codex, Gemini and Grok login tools each met
  both suites' bar in Orchestrator and General mode on the current cases,
  instruction and prompt frame; `python3 -I scripts/check_evals.py` passes
  on them. The
  approval suite's 10 held-out cases run only after the rule's wording
  changes, which it has not.)
- [x] The check that compares this PRD's fixed lists with the contract's registry passes.

## Risks

| Risk | Effect | Response |
| --- | --- | --- |
| Agents act outside the app | An agent with its own credentials can publish or send without asking, and the gate is bypassed. | Version 1 gates only what goes through it, and the briefing says so. Keep outward credentials away from agents where possible. Later the app carries out outward actions itself. |
| Agents the app runs share the owner's Mac and user account | An agent with a shell could read another seat's token or reach a provider's sign-in on the Mac, and so get around review or approval. While the server's containers run on the same Mac, it could also reach the database login. | Independent review and approvals are guaranteed for agents that stay within the app's interface, and the briefing says so. Each run is given only its own seat token. Mention replies and recommendations run with the seat token absent from the tool's environment, though the runner that starts the tool still holds it, under best-effort isolation that the owner accepted on 2026-12-03 for every shipping harness, and the briefing tells the agent to use no tool. Claude Code, Codex and opencode run with their tool's read-only flags and Grok with its plan mode, which answered a plain prompt in one maintainer run on 2026-12-03; none is verified to turn file, shell and MCP tools, hooks and plugins off (FR-131). No flag turns off Antigravity's file and shell tools, and it runs in that login's isolated Antigravity settings folder (whose file-backed OAuth token under `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` lives inside that account's `0700` `HOME`, comparable to Codex's `auth.json` and Grok's `auth.json` rather than behind a macOS Keychain ACL), so its reply or recommendation runs with full tools and could read that login's token file. A reply and a recommendation each run in a new folder in the system's temporary folder, outside the work root, which keeps only a short relative path from reaching other tasks' work; such a tool can still reach them by an absolute path (FR-131, FR-139). The app's records are in the server's database, which is out of an agent's reach once the server has moved off the owner's Mac. Stronger isolation is an open decision. |
| Model checks become the bottleneck | Each model check adds queue time and run time to a transition. | Use app checkers wherever a rule allows. Judge applicability once per task. Show every rule's time. Enforce timeouts. |
| The orchestrator is down | Blocking checks fail closed and tasks stall. The orchestrator runs on the owner's Mac, so this also happens whenever the Mac is off. | One Needs you item appears within 120 seconds. Eligible errored rule checks are queued again when the role returns. The owner can override a check or set a rule to warn. |
| A rule that cannot be satisfied | With one provider connected, the provider rule leaves no eligible reviewer and reviews wait forever. The same happens once every connected provider has built a task, which a handoff to another provider can cause. | The first run needs two providers connected. While the provider rule is on, the server opens a Needs you item for a review that no connected seat may take. In a workspace with a General seat, the card and task page also warn when the task has no independent reviewer after the rule is turned off. |
| Cost is self-reported | The budget rule depends on what agents report. | Label spend as reported. Reconcile with provider billing later. |
| Task content steers a checker | Text in a task could talk a model checker into passing it. | Fixed verdict shape, the builder never checks its own work, and overrides and verdicts are audited. |
| Evidence is a link or a note | The app cannot verify that evidence shows what it claims. | That is the reviewer's job. The app records the evidence and who attached it. |
| Payload schemas change | Old events become unreadable. | Versioned schemas, readers that handle every version, and the replay test in continuous integration. |
| The per-workspace lock limits throughput | Appends in one workspace run one at a time. | Acceptable for tens of seats. Revisit if a workspace passes about 100 commands a second. |
| Scope | This PRD covers the whole loop, not only logging. | Milestones are separable. The core loop without rules is already useful and already logs everything. |
| A model approves actions that cannot be undone | The orchestrator decides on publishing, paying, sending and deleting, partly from text a builder wrote. | Approval comes only after an independent review. Job material quotes builder text. Prompt-connected General agents are instructed to use only the current job's material, disregarding prior work, and start fresh when their client supports it. General eval coverage is limited to the app-managed default model's fresh runner prompt. Every approval is listed under Decided for you. Whether paying and deleting should always wait for the owner is an open decision. |
| Every agent reads the chat | Anything the owner writes in the chat reaches every enabled seat, across projects and providers, and an agent's reply is quoted to the agents mentioned after it. A reply could carry instructions aimed at another agent. An agent that connects on its own answers in its own client, where Leverage cannot take away its files or tools. | The chat says above its field that every connected agent can read it, and the mention field that an app-run reply is best-effort. An agent can mention only the owner and the orchestrator, and agent mentions are limited per owner message and per hour (FR-154). The reference runner replies from an empty folder, with the seat token absent from the tool's environment though the runner itself still holds it, under best-effort isolation, which the owner accepted on 2026-12-03 and which is not verified (FR-131): read-only flags on Claude Code, Codex and opencode, plan mode on Grok, which answered a plain prompt in one maintainer run on 2026-12-03, and none on Antigravity, which replies with full tools in that login's isolated Antigravity settings folder (where the file-backed OAuth token sits under that account's `HOME`). Material is quoted as data with output markers neutralised. Chat never enters a job's material or a briefing. The runner itself carries out no command a reply names: it posts the reply's text and, for a New task request, adds the proposed task. The tool run that writes the reply is another matter: on Antigravity it runs with full tools, so a prompt in the chat could lead it to act on the Mac or read that account's token file before it answers. The owner's mention field says so (FR-131). Secrets never belong in the chat, as they never belong in a comment. |
| Undocumented usage sources | Claude's reset entry, Antigravity's captured usage screen and the output of `grok usage --json` can change with any tool update. No Gemini or Grok output has been captured yet, and Google changed its subscriber tool on 2026-06-18. | Each reader checks the tool's version and shows "unavailable" instead of a wrong number. A reader's shape is provisional in the contract until a real capture of that provider's limit and sign-out output exists. |
| Running a provider's tool from another app, and moving between two logins of one provider | A provider may not allow either, and may suspend an account. The providers' published documents were read on 2026-11-18. Anthropic's and OpenAI's allow their tool to be driven by another program, with conditions. No Anthropic document read addresses an app that a person runs to drive the unmodified tool under their own login. Neither provider's documents say whether moving to a second account at a limit is allowed, and Anthropic's usage policy bars creating several accounts to get around product limits. xAI's are unclear on both. Google's say that neither is supported on consumer plans, and that using other software to reach the service can lead to suspension. | Each login stays inside the provider's own tool and Leverage never reads it, which is the one design that every provider's documents are consistent with. Moving work to a different provider is not account rotation, and no document read restricts it. The reading was done by AI agents, and three of the four providers' terms could not be read in full, so a person should read them before relying on it. API tokens are the alternative. |

## Open decisions

This table records what the requirements above assume. A row that starts with "Decided" records the owner's answer. A row that starts with "Not settled" or "No value yet" is open: it has no working assumption, and it says what waits for it. A row that starts with "As built" says what the code does and where that is recorded. Every other row keeps its recommendation as a working assumption, which is what this PRD assumes. A decision that a requirement already states in full has no row here.

| Decision | Recommendation | What depends on it |
| --- | --- | --- |
| Logins or API tokens for the first run | Decided: logins. Claude, Codex, Gemini and Grok logins are accepted. API tokens stay in version 1 as a second kind of credential and are not the first-run path. | The helper, getting the providers' tools onto the Mac without a terminal, and the providers' terms (see Risks). |
| How the orchestrator runs | Decided: as a seat the app runs. The helper starts it on a login the owner picks, it pulls jobs like any other seat, and handoff applies to it. | The server holds no provider login and no provider code, so it cannot call a model itself. Every model call is timed the same way. Checks that need the orchestrator wait while the Mac is off or the helper is not running, and the orchestrator-offline Needs you item covers that. |
| First provider | Decided: all four logins are accepted. The reference runner is built for Claude first. | The provider rule ships on, so the first run needs two providers connected. With one, a Needs you item says no reviewer is eligible. |
| A blocking check that cannot run | Fail closed, with an owner override. | Safer, but work stalls until the owner acts. |
| Is a review always required | Yes in version 1. | It keeps the state machine simple. The alternative is a per-project switch. |
| Default limits | 60-minute lease, 2-minute check queue timeout, 5-minute check run timeout, 3 review rounds, 3 re-runs of a model check per round. | How fast a stuck seat or check is noticed. |
| Who may override a check | The owner only. | Whether the orchestrator may override on the owner's instruction comes with the orchestrator conversation. |
| Event retention | The life of the workspace. | Storage, and what a deleted task leaves behind. |
| Where agents' work lives | The app stores a reference only. | Branches, folders and file access stay with each agent's own tools. |
| When an outward action may happen | Only after the review passes. | The Finishing state. Allowing it earlier would put the action outside the review. |
| Orchestrator approves outward actions by default | On, as chosen for the prototype, with every approval under Decided for you. The shipped rule is enabled, and its instruction today says never to approve an action that pays or deletes and to ask the owner. Open: whether paying and deleting should always wait for the owner, whatever the rule's instruction is edited to say. | The reviewer advises that paying and deleting always wait for the owner. |
| Contract edits after Ready | Allowed. The task returns to Backlog, and any builder lease and review lease on it ends. | Whether a wrong criterion can be fixed without cancelling. |
| Tasks per seat | One task or review at a time, and for a General seat one task, review or job. A seat is free while its task is in review. | Claim eligibility and how many seats a busy workspace needs. |
| A claimed task that waits on the owner | The seat keeps its claim and the lease clock pauses. | The alternative frees the task and loses the seat's context. |
| Rework | The same builder first if it is free; otherwise the task returns to Ready. After 3 rounds the task comes to the owner. | How long a bad task can loop. |
| What the orchestrator may read | Only the project of the task its job names. | Whether answers "from the record" can draw on other projects. |
| Token cost of model checks | Recorded per rule and counted against the project's budget, through `cost.reported` on each job result. Never against a task's own cap. | Whether rule cost shows in money as well as time. A project can reach its budget pause slightly sooner. |
| Per-criterion timing | Agents announce the criterion they start. Time that is not announced is reported as unattributed. | How exact the per-criterion numbers are. |
| Turning a rule off while tasks wait on it | Those checks are withdrawn and the tasks proceed at once. | What the switch does to work in flight. |
| Deleting | The content of a task or project can be deleted. Its timing stays. | Privacy, and what the log keeps. |
| Cancelled tasks | Hidden from the board, shown under a filter. | The board's lanes. |
| Is this product Campus | Decided: no. Leverage is a separate open-source product. On 2026-11-30 the owner decided that Leverage reimplements the task-claim lease behaviour of Campus, the owner's earlier tool, as rules. They share no code, usage readers, storage or credentials. | Credentials is new work, written and tested in this repository. |
| Handoff to another provider | Decided: allowed. Handoff follows the one order, whatever the provider. | The model doing a task can change part-way through. The server records every provider that has built a task, and the provider rule refuses a reviewer from any of them. |
| Handoff rules | Decided: fixed in version 1. Only the order can be changed. Handoff between two logins of the same provider is always automatic, with no switch. | The alternative gives each rule its own switch. Google's documentation does not support automated account rotation, and the other providers' terms are unclear (see Risks). |
| Gemini login | Decided: Gemini keeps its login, at the owner's own risk. No warning is shown when a Gemini login is added. | Google's documentation says that driving its consumer tool from another application is not supported and can lead to suspension. Leverage runs the provider's own tool on the owner's own Mac. The alternative is a Gemini API token only. |
| First usable milestone | Decided: the Core loop milestone. The launcher that starts agents arrives there, with account setup. | The owner can use the product end to end without a terminal from that milestone on. |
| Figures a provider does not report | Hidden, except resets, which show a dash. | How uniform the account rows look. |
| Percent used or percent left | Used only. | The wording on every limit tile. |
| Reading Claude's resets from its cache | Yes, behind a version check, showing 0 only when the entry is present and empty. | The entry is undocumented. The alternative is to show a dash for Claude until a supported source exists. |
| Spending a reset from the app | Not in version 1. The count is shown only. | Spending a reset is a later addition. |
| Isolation of agent runs | Not in version 1 for build and review runs, which have none. It is stated as a risk. The owner accepted best-effort isolation for app-run replies and recommendations on 2026-12-03 ([ADR 0033](adr/0033-best-effort-isolation-for-app-run-replies.md)); no harness's is verified. | Keeping seat tokens, provider sign-ins and, while the server runs on the same Mac, the database login out of the reach of agent runs needs a separate macOS user or a sandbox, and must first be shown not to break provider sign-ins. |
| Recovery time ceiling | Decided on 2026-12-03: 15 minutes, 900 seconds. The owner entered it in Rules > Workspace settings on 2026-12-08 (UTC), and the Handoff milestone is called done. | Whether the interrupted-run scenarios pass. |
| A limit with no reset time before the usage readers exist | As built (HE-2 in question 11 and CR-14 in question 14 of [IMPLEMENTATION.md](IMPLEMENTATION.md#questions-for-the-owner)): as under Handoff, a reading that shows room in every refused window, or a Verify that passes. | Whether the Handoff milestone brings a minimal read for a limited account, or such an account stays limited until the owner runs Verify. |
| A limit on a later credential after the seat's own has reset | As built (HE-4 in question 11 of [IMPLEMENTATION.md](IMPLEMENTATION.md#questions-for-the-owner)): the task goes back to the seat's own credential at once, with `credential.switched`. When the seat's own credential is not available either, the task is held, and the hold closes as soon as one candidate is available. | Whether the task goes back to the seat's own credential at once, or is held and resumes on it. |
| What carries out a task on an API token | Decided: a token through a command-line harness that takes a key, opencode first ([ADR 0024](adr/0024-tokens-through-opencode.md), accepted by the owner on 2026-12-01). A token's harness follows from its provider: the one harness that accepts the provider's wire family. Leverage's own loop over the provider's API stays possible as a later answer. The Claude API, OpenAI API, Gemini API, Grok API and OpenRouter carry out work through opencode (FR-071); a token of a provider that does not is not an available candidate and cannot be the credential of a seat the app runs. | What runs the work on a token, and where its files live. The requirements of Providers and harnesses that name the own loop. |
| The provider rule for an aggregator's token | Decided on 2026-12-01: OpenRouter counts as its own provider, and the provider rule compares OpenRouter, not the vendor of the model its token runs (FR-075, [ADR 0024](adr/0024-tokens-through-opencode.md) item 20). So an OpenRouter seat may review work a Claude login built, even on a Claude model. | Whether a General seat on an aggregator's token may review work its model's vendor built, and whether any aggregator's token carries out work. |
| How a credential's model is set | As built (HE-5 in question 11 of [IMPLEMENTATION.md](IMPLEMENTATION.md#questions-for-the-owner), FR-077): at Add credential the owner chooses a token's model from the catalog's priced models, and a login gets its provider's default model from the catalog (none for Codex and Gemini). The Credentials screen shows the model, and no command changes a credential's model after Add; a token with no model is removed and added again. Open: whether a login's model should be the owner's choice, and whether it should be changeable after Add. | Whether the app fills them in from a default for each provider or the owner chooses them, and on which screen. |
| What a token's masked label shows | As built (CR-7 in question 14 of [IMPLEMENTATION.md](IMPLEMENTATION.md#questions-for-the-owner)): the label shows no character of the token. It is the same fixed mask for every token, and the name tells two tokens apart. | Whether the label the server keeps may show any characters of the token. |
| How the helper signs in to the server | With its own token, which the server stores as a hash. The Mac app issues a new token each time it starts the helper and passes it in the helper's process environment; it is never stored or shown. While the containers run on the Mac the transport is HTTP on its loopback address; HTTPS is required once they do not. Ending the token stops the helper's calls; runs keep their own seat tokens. | How the token reaches the Mac, the transport between the Mac and the server, and what stops when the token is ended. |
| How a pasted token reaches the helper | As built (Q-7 in question 10 and CR-9 in question 14 of [IMPLEMENTATION.md](IMPLEMENTATION.md#questions-for-the-owner)): the Mac app hands it to the helper over the helper's standard input, and the helper writes it to the macOS Keychain. It never passes through the server. It is built with API tokens in the Credentials milestone. The helper keeps a pasted token in memory until its check passes and writes the Keychain item only then. The same channel tells the helper to forget a removed credential: its Keychain item, or the settings folder the helper made for it. | Whether the Mac app writes the token into the macOS Keychain for the helper to read, or hands it to the helper on the Mac. |
| Packaging | Development builds run locally. The first public Apple Silicon release ships a notarized disk image, its matching API image and shared Leverage sign-in. | See the [first public release requirements](first-public-release.md) for installation, identity, promotion and first-user acceptance. |
| What each plan includes | Working assumption, chosen in the first orchestrated run on 2026-11-30, awaiting the owner: the plans differ in support, and, since the owner's decision of 2026-12-02, in the features they unlock (FR-189 to FR-197). Starter has community support through GitHub, Plus private email support answered within three business days, and Pro private email support answered within one business day. The plan cards' wording is a placeholder for the owner ([ADR 0023](adr/0023-the-subscription-service.md)). | The plan cards (FR-007) and the Subscription page (FR-012). |
| Using Leverage with no subscription | Working assumption, chosen in the first orchestrated run on 2026-11-30, awaiting the owner: the row says "No subscription". Since the owner's decision of 2026-12-02 the app applies the features of No subscription ([FR-192](#plan-features-functional-requirements)). | Whether anything is limited without a subscription, and for how long. |
| How long a failed payment may stay unpaid | Working assumption, chosen in the first orchestrated run on 2026-11-30, awaiting the owner: Stripe retries for 14 days, and the app shows that date (FR-017). At that date the subscription ends, and private support with it. Nothing in the app stops (FR-020). | What stops at that date. |
| Changing plans in the middle of a month | Decided by the owner on 2026-12-08 ([ADR 0053](adr/0053-upgrades-are-paid-when-made.md)): a customer's upgrade charges the prorated difference at once and starts when it is paid; a downgrade is credited on the next invoice, Stripe's default proration. | Change plan (FR-014). |
| Support for subscribers | Working assumption, chosen in the first orchestrated run on 2026-11-30, awaiting the owner: [MAINTENANCE.md](../MAINTENANCE.md#what-to-expect) says that subscribers get the support of their plan, and that everyone else, as the MIT License says, is owed none. | A line in MAINTENANCE.md on what a subscriber's support is and how to reach it. |
| The service's host, its privacy notice and sales tax | Working assumption, chosen in the first orchestrated run on 2026-11-30, awaiting the owner: the service runs inside the hosted account service (ADR 0020, ADR 0021) in tables of its own, and binds the owner to a Stripe Customer by the hosted account, whose email is verified. Stripe Tax is on, and the Privacy page names Stripe as payment processor. One Stripe account: a sandbox for development and tests, and live mode only after the owner's go-live. | The ADR of FR-024. |
| Stripe's details | Confirmed in Stripe's documents when [ADR 0023](adr/0023-the-subscription-service.md) was written: Link and Apple Pay work in subscription-mode Checkout, and Apple Pay needs no domain set up for hosted Checkout. Working assumption, chosen in the first orchestrated run on 2026-11-30, awaiting the owner: Stripe-hosted Checkout in subscription mode, with cards, Link and Apple Pay. | Checkout (FR-009). |
| Analytics | Decided on 2026-12-01: milestone 7, the Analytics page, is in this build (the owner), and the owner's delegated judge settled the questions raised in writing FR-155 to FR-169. Analytics is a section of the Rules tab. A figure whose source events start after the period's start says "Not recorded before" that date. Spend on logins stays tokens only, with no estimate. The speed bar is 2 seconds at the 95th percentile over All time on a specified seed of 10,000 tasks. Medians and 90th percentiles use the nearest rank, and periods are days in the Mac's time zone with weeks from Monday. Nothing is grouped by model in this milestone. | [Analytics](#analytics) and the decisions in [docs/analytics/PRD.md](analytics/PRD.md#decisions). |
| Hosted apps | Decided on 2026-12-01: in this build (the owner). Claude, as the owner's delegated judge, accepted [docs/hosted-apps/PRD.md](hosted-apps/PRD.md) as revised in pull request 125, with its fifteen proposed answers and [ADR 0030](adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md), open to the owner's override: among them a separate apps domain whose name the owner chooses (set aside on 2026-12-03: apps live at `<name>.ageoflever.com` for launch, with no Public Suffix List entry; [question 39](IMPLEMENTATION.md#questions-for-the-owner)), an abuse address, names Leverage chooses, a 60-second request cap and one Lambda function per app. Decided on 2026-12-02 (the owner): the apps account's cost bar is $800 a month, the monthly budget at which its alerts and budget stop act (HA-21); a month with 10 of 1,000 apps in use is priced at about $55 to $65. | [Hosted apps](#hosted-apps), the spike, and the hosting service's cost. |
| Directing agents | Decided by the owner on 2026-12-01: build six features, the live agent floor, delegation in the chat, suggested solutions in Needs you with Other always offered, Blocked and Warning tags on the task, the command menu, and views with a list layout and labels. Triage, cycles, project updates, a morning brief and teammates were declined for now. The owner kept every choice made while writing FR-121 to FR-154, among them who reads the chat (FR-127), how the chat delegates (FR-133), how many solutions and what Other does (FR-137 to FR-140), what a Blocked tag does (FR-142 to FR-145), what Command-F does (FR-146) and who agents can mention, with its limits (FR-154). A qualifying task item queues its recommendation when it opens. Dispatch requires orchestrator standing and the declared capability (FR-139). | [Directing agents](#directing-agents). |
| A mention attempt that cannot be answered | Decided by the owner on 2026-12-04 ([question 45](IMPLEMENTATION.md#questions-for-the-owner)): the mentioned seat ends the attempt at once as failed when its run failed, returned nothing it can post, or its reply or task request was not taken, rather than leave it open until its 10-minute deadline. Pull request #203 built it. | `POST /v1/mentions/{id}/fail`, the ending `failed` and version 2 of `mention.attempt_ended` in FR-128 and the Data model. Once a server writes a `failed` ending it stays in the append-only log, and that database cannot go back to an earlier beta. |
