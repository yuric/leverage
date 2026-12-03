# The Imaginarium

Status: Built in [#36](https://github.com/yuric/leverage/pull/36). The
maintainer approved starting Part 3, the gallery tab, on 24 November 2026.
The managing agent asked "Which paused Leverage items should I start? You
can answer in one reply: (1) Imaginarium Part 3, start or hold? (2)
Payments step 1, start or hold?", with the approval field as item 3 and a
test fix as item 4, and he answered "1", picking the first item (the
managing agent's Codex session, 00:22 UTC on 25 November). The wording of FR-030 to FR-041 in the main PRD
is the managing agent's and waits for the maintainer (question 18 in
[IMPLEMENTATION.md](../IMPLEMENTATION.md#questions-for-the-owner)). The
owner answered the four [questions](#decided-questions) on 2026-12-03.

The Imaginarium is a tab in the Mac app where the owner browses ready-made
prompts that make something fun: a picture in a style, a website in a style,
or a small app that runs on their Mac. For any prompt, the owner can copy it,
edit it, or send it to Ready so that a free agent builds it. Every prompt sent
from the Imaginarium lands in one project, also called Imaginarium, which every
workspace has from the start.

The [main PRD](../PRD.md) defines the accepted requirements. This page
keeps the design reference, the original build order, and the product
questions raised during design. The `IM-` IDs refer to the original proposal.

## Design reference

Gallery mockup A is the design to build. [`gallery.html`](gallery.html) is a
self-contained, clickable version of it that loads nothing from the network.
The address fragment opens a state directly, for example `#open=todo`,
`#open=todo&edit=1` or `#open=todo&sent=ready`. As with
[the main mockup](../design/README.md), the tokens and layout carry over to
the SwiftUI app; the HTML, CSS and JavaScript do not. The prompts in it are
sample entries.

The gallery, with the Imaginarium item selected in the side pane and the
Imaginarium project, tinted faintly, in the project list:

![The Imaginarium gallery: a header with search and Surprise me, category filters, and a grid of prompt tiles](gallery.png)

Try it, with the fill-ins, the Done when list, the prompt and the two actions:

![The Try it sheet for Pocket to-do, with fill-ins on the left and the prompt, Copy prompt and Send to Ready on the right](try-it.png)

Edit prompt, after the owner has changed the wording:

![The Try it sheet with the prompt open for editing and a note that the fill-ins no longer rewrite it](edit-prompt.png)

After Send to Ready:

![The confirmation that Pocket to-do is in Ready in the Imaginarium project](sent.png)

## Why

A new owner connects agents and then faces an empty board. The Imaginarium
gives them something worth building in one click. It shows what a good task
looks like, a clear goal with Done when checks, and gets a first task to Done
without the owner having to write one.

## Out of scope for version 1

- Prompts that owners write and share, a marketplace, ratings or payments.
- Choosing a project when sending. Imaginarium tasks always go to the
  Imaginarium project.
- Downloading new prompts from the internet. The gallery uses the workspace's local API.
- Adding an image-generation tool to Leverage. Picture prompts rely on an
  agent that already has one.

## Part 1: rename the board's first lane to Ideas

Do this first. Today `imaginarium` is the engine's name for a task state:
the first lane of the board, which the app already labels "Ideas". Keeping
both meanings would confuse everyone who reads the code or the PRD. The name
appears about 140 times across `api/contract`, the engine's transition
entries, the generated Swift in `LeverageKit`, the board, tests and docs.

| ID | Requirement |
| --- | --- |
| IM-1 | The task state `imaginarium` becomes `ideas` everywhere: `task_states` in `api/contract/registry.json`, the effect `adds_to_imaginarium` (now `adds_to_ideas`), payload schemas, traces, the engine's transition entries, the generated Swift, the board, the Add task form, tests and fixtures. The lane label stays "Ideas". |
| IM-2 | Tasks already stored in the old state move to `ideas` in a database migration. The event log is append-only and is not rewritten: whatever reads events accepts the old spelling as `ideas`, and a test replays an old log to prove it. |
| IM-3 | [docs/PRD.md](../PRD.md) says "Ideas" for the lane and the state, and takes "Imaginarium" off its list of engine terms that must not reach an owner-facing screen. From then on, "Imaginarium" means only this feature and its project. |
| IM-4 | A case-insensitive search for `imaginarium` in `api/` and `mac/` finds only code for this feature and the old-spelling reader of IM-2, and every server and Mac test passes. The rename ships as its own pull request, before anything else here. |

## Part 2: every workspace has an Imaginarium project

Part 2 is built, and IM-5 to IM-7 are now in [docs/PRD.md](../PRD.md#the-imaginarium-project), which is their home.

| ID | Requirement |
| --- | --- |
| IM-5 | Creating the owner's sign-in on a new installation, the setup command in [`setup_controller.rb`](../../api/app/controllers/v1/owner/setup_controller.rb), also creates a project named "Imaginarium" in the same transaction, writing `project.created`. Setup cannot finish without it. |
| IM-6 | An existing installation gets the project once, when an update of the app starts its server, through a command that skips a workspace that already has it. Running it twice creates nothing new. No payment or plan change is involved. |
| IM-7 | The workspace records which project is the Imaginarium project by its id, not by its name. In every other way it is an ordinary project, with a brief, a budget and a pause. It is listed first among the projects in the side pane, as a plain project row with a faint rainbow tint and no icon, so that it reads as related to the Imaginarium tab. |

## Part 3: the Imaginarium tab

FR-030 to FR-041 in [the main PRD](../PRD.md#the-gallery-functional-requirements)
are the accepted gallery requirements. This page retains the design
reference and product questions.

## Part 4: the catalog

Part 4 is built, and IM-20 to IM-23 are now FR-026 to FR-029 in
[docs/PRD.md](../PRD.md#the-prompt-catalog-functional-requirements),
which is their home. For the database-backed gallery, see the current
requirements and the [catalog publishing procedure](../DEPLOY.md#publishing-an-imaginarium-catalog). The table below preserves the original proposal.

| ID | Requirement |
| --- | --- |
| IM-20 | The catalog is a versioned JSON file shipped inside the app. In version 1 the app never fetches prompts from the network. |
| IM-21 | Each entry has an id, a category, a title, a one-line description, a time estimate, one to four fill-ins (key, label and default), a prompt template that names each fill-in as `{key}`, one to four Done when checks, and an optional list of what it needs, such as an image tool. |
| IM-22 | A test loads the catalog and fails if a template names a key with no fill-in, a fill-in is unused, an entry has no Done when check, or two entries share an id. |
| IM-23 | The launch catalog has 32 prompts in 8 categories: Pictures, Websites, Apps, Games, Automations, Gifts, Learning, and Home and life. Each asks for something that runs or opens on the owner's Mac with no account and no cloud service. |

## Done when

1. No task state, effect or label named `imaginarium` is left, an old event
   log still replays, and every test passes (IM-1 to IM-4).
   (Proven: `api/test/contract/state_machine_test.rb`
   `test_the_retired_imaginarium_state_and_guard_are_gone`;
   `mac/Tests/LeverageAppTests/BoardLaneTests.swift` "each lane has the
   heading the mockup gives it"; `api/test/engine/stored_events_test.rb` "a
   log with a stored imaginarium task.created replays with the task in ideas";
   `api/test/db/rename_ideas_migration_test.rb` "up moves imaginarium tasks to
   ideas and leaves the others".)
2. A new installation has the Imaginarium project right after setup, and an
   updated one gets it exactly once (IM-5, IM-6).
   (Proven: `api/test/engine/entries/create_owner_test.rb` "it creates the
   workspace's one project, the Imaginarium, and records its id (DB-53)";
   `api/test/engine/install_imaginarium_project_task_test.rb` "a workspace
   with no Imaginarium project gets one; one that has it gets none" and "a
   second run writes nothing".)
3. From the tab, Send to Ready puts a task in Ready in the Imaginarium
   project, with the catalog's checks as its criteria and the text shown,
   edited or not, as its details.
   (Proven: `api/test/integration/imaginarium_tasks_test.rb` "sending to Ready
   uses ordinary Add task followed by Complete contract";
   `mac/Tests/LeverageAppTests/ImaginariumTryModelTests.swift`
   `readyCompletesTheStoredTaskAndKeepsItsKeysOnRetry` and "Send to Ready
   sends the catalog's checks as criteria and the prompt shown, unedited or
   edited, as details".)
4. Copy prompt puts the text shown on the clipboard and changes nothing on
   the board. Save it to Ideas puts the task in Ideas.
   (Proven: `mac/Tests/LeverageAppTests/ImaginariumTryModelTests.swift` "Copy
   prompt copies the prompt as shown, sends nothing, and says Copied until the
   prompt changes (FR-037)" and `ideasSavesThePromptAndCriteriaOnce`.)
5. The catalog test passes on all 32 entries.
   (Proven: `api/test/models/imaginarium_catalog_test.rb` "the initialized
   test database has the complete launch catalog and different images";
   `api/test/integration/imaginarium_catalog_test.rb` "the first release
   serves every seeded option with cover artwork".)

## Build order

1. The rename (Part 1), as its own pull request.
2. The Imaginarium project at setup and on an app update (Part 2).
3. The catalog file and its test (Part 4).
4. The tab, the Try it sheet, and the Copy, Edit, Send to Ready and Save to
   Ideas actions (Part 3).

## Decided questions

The owner answered these on 2026-12-03. The code changes are separate pull
requests, and the main PRD's FR-030 to FR-041 change with them. Until then
the build keeps the answers it made meanwhile, listed after each question.

- **Where agents build.** An Imaginarium task needs a folder to work in.
  Decided: a new folder per task, `~/Leverage/Imaginarium/<task>`, set as
  the task's work reference when it is sent. Built: Send to Ready makes
  `~/Leverage/Imaginarium/<task id>` and sends it as the work reference
  (FR-038).
- **Picture prompts with no image tool.** Decided: "Hold until one
  connects". The task waits in Blocked with a Needs you item until an
  agent with an image tool connects. Built: the task enters Ready held
  with `no_image_tool` until an enabled agent declares `image_tool`, or
  the owner turns on one that declared it (FR-038); the tile and sheet
  still say it needs such an agent. An agent the app runs declares it on
  its own when its run starts on a harness whose descriptor says it has an
  image tool (`has_image_tool`: Codex and Antigravity today, from one real
  run each on 2026-12-03); an agent that connects by HTTP calls declares
  it itself; agents that connect through MCP cannot, so with only those,
  or only agents the app runs on other harnesses, the task waits until
  the owner connects one or cancels it.
- **Renaming or deleting the project.** Decided: "Keep today's
  (Recommended)". The server refuses to delete the Imaginarium project's
  content, because nothing creates another one and the gallery could then
  send no task; the content of its Done and Cancelled tasks can still be
  deleted. The gallery adds tasks to the workspace's recorded Imaginarium
  project and says the project is unavailable after its content is
  deleted.
- **The specific-details check.** Decided: "Skip unedited (Recommended)".
  Catalog prompts are written to pass it, so it does not run on a prompt
  the owner has not edited. Built: the rule records not applicable while a
  gallery task's title, details and criteria are its entry's, with any
  fill-ins (FR-038).
