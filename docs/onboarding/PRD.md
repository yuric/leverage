# Onboarding

This document defines how a new owner gets from a new installation of
Leverage to a first finished task: the setup assistant, and the setup
checklist that takes over when the assistant is left.

It adds to [docs/PRD.md](../PRD.md), which lists both screens under
[What the app shows in version 1](../PRD.md#what-the-app-shows-in-version-1).
The PRD's [terms](../PRD.md#terms) and its rule for owner-facing words apply
here. Requirement IDs in this document start `OB-`.

## Why

Before onboarding, a new owner landed on six empty lanes that each said
"Nothing here". Nothing can run until four things are true, and the app said
so only on each thing's own tab:

1. Two logins are added, from two providers. The rule "A different provider
   reviews every task" ships on, so with one provider a finished task waits
   with nobody to review it.
2. An agent is connected for each login.
3. A task is sent to the agents.
4. The task is built, reviewed and Done.

Onboarding walks the owner through these in order, and never lies about
them: every step is read from the workspace, so it is done when it is true,
whichever screen made it true.

## The two parts

| Part | When the owner sees it | Mockup |
| --- | --- | --- |
| Setup assistant | On a new installation, right after "Create your sign-in" | [setup-assistant.html](setup-assistant.html) |
| Setup checklist, with its spotlight | After the owner leaves the assistant before sending a first task | [checklist-spotlight.html](checklist-spotlight.html) |

The mockups are clickable pages that load nothing from the network. Each
has a grey bar across the top that is not part of the design; it jumps to
any point of setup and switches between light and dark. The pictures below
are of the mockups, in the dark appearance. Where a mockup and this
document differ, this document is right. Two differences are known: the
mockups' tasks, logins and names are sample data, and the mockup of the
assistant plays the one-provider case further than the assistant does.

## What decides which part shows

Each requirement's note names the tests that assert it, by display name. Bare file
names are in `mac/Tests/LeverageAppTests/`.

| ID | Requirement |
| --- | --- |
| OB-1 | The four steps are never stored. The app reads them from the logins, the agents and the tasks each time: two providers have a login, agents of two providers are connected, a task has left Ideas and Backlog, and a task is Done. An API token is not a login. A removed agent does not count. (Partly proven: `SetupModelTests.swift` "a workspace with nothing in it has no step done and starts at logins", "logins are done with two providers, not with two logins of one", "an API token is not a login an agent can run on", "one login and a working token of another provider leave Add two logins open (OB-1, V95)", "agents are done with agents of two providers, and a removed agent does not count", "a Claude login and a Claude API token are one provider, so two agents on them do not complete Agents (V98)", "a task counts as sent once it has left Ideas and Backlog, and as done once it is Done", "the current step is the first that is not done, whatever was done after it". Not asserted: that nothing but the choice is kept; `SetupChoice` has four cases, and no test reads the support folder for anything else.) |
| OB-2 | The app keeps one word on this Mac, in `setup-progress` in the support folder: nothing yet, the assistant was opened, the assistant was left, or setup is over. It holds no secret. (Proven: `mac/Tests/LeverageAppServicesTests/SetupProgressStoreTests.swift` "a choice written is read back by a new store on the same folder" and "the file is made in a folder that was not there, and only the owner can read it".) |
| OB-3 | The first read after sign-in decides what the window shows, once. A new installation, which has no login, no agent and no task, opens the setup assistant. (Proven: `SetupModelTests.swift` "the first read decides by the kept choice and what is true", "a new installation opens the assistant and keeps that it was opened", "a step turning true never moves the owner out of the assistant", "a workspace whose only credential is a working API token is new: it opens the assistant (OB-3, OB-6)"; `SetupOpeningTests.swift` "OB-8 a new installation's window shows neither the app nor the assistant until its first read answers, then the assistant".) |
| OB-4 | An assistant that was opened and neither finished nor left opens again at the next launch, at the first screen that still has something to do. (Proven: `SetupModelTests.swift` "the first read decides by the kept choice and what is true" for a kept `started` with no login, one login or two providers; `SetupAssistantModelTests.swift` "it opens on Welcome with no login, on the second login with one provider, on Agents with two, and on the first task with their agents". The relaunch is a new `SetupModel` over the kept choice; no test closes and reopens a mounted window on `started`.) |
| OB-5 | After the assistant was left, the app shows with the setup checklist until all four steps are done or the owner hides it. (Proven: `SetupModelTests.swift` "the first read decides by the kept choice and what is true", "Finish setup and Hide this end the checklist and are kept"; `SetupOpeningTests.swift` "OB-8 a workspace that already has setup shows the app with the checklist once the first read answers, never the assistant"; `SetupChecklistTests.swift` "Finish setup on the finished strip ends the checklist and is kept".) |
| OB-6 | A workspace that already holds a login, an agent or a task when the app first has onboarding never gets the assistant. It gets the checklist if a step is not done, and nothing if all four are. (Proven: `SetupModelTests.swift` "the first read decides by the kept choice and what is true", "an existing workspace that later holds nothing still never gets the assistant (OB-6)", "an upgraded workspace whose agent was removed under an earlier build gets the checklist (OB-6)", "what the log shows of a login, an agent or a task decides whether an empty workspace held one".) |
| OB-7 | A step turning true never moves the owner to another screen by itself. (Proven: `SetupOpeningTests.swift` "OB-7 on the checklist, steps turning true move the mounted shell's navigator nowhere and keep the checklist", "OB-7 in the assistant, steps turning true leave its screen and the shell's navigator where they were"; `SetupModelTests.swift` "a step turning true never moves the owner out of the assistant".) |
| OB-8 | While the first read has not answered, the signed-in window draws nothing, so the app never shows for a moment before the assistant. If that read fails, the app shows as it is, and a later read may bring the checklist but never opens the assistant over the app. (Proven: `SetupOpeningTests.swift` "OB-8 a new installation's window shows neither the app nor the assistant until its first read answers, then the assistant", "OB-8 a workspace that already has setup shows the app with the checklist once the first read answers, never the assistant", "OB-8 when the first read fails the same window shows the app as it is, and a later read brings the checklist, not the assistant" draw the held window against an empty one; `SetupModelTests.swift` "when the first read fails the app shows as it is, and a later read brings the checklist, not the assistant".) |
| OB-9 | Once setup is over, the app stops reading the logins, agents and tasks for it. (Proven: `SetupModelTests.swift` "a launch after setup is over reads no logins, agents or tasks for setup (OB-9)", "once setup is over, a later load on the same model reads nothing (OB-9)", "closing and reopening the window after setup is over reads nothing for setup (OB-9)", "a refresh in flight when the checklist is hidden sends no further read (OB-9)", "after setup is over the events tail still starts, from the side pane's read (OB-9)".) |

## Setup assistant

The assistant fills the window. There is no side pane until it ends. A
stepper across the top names the four parts: Welcome, Logins, Agents and
First task. Back and one raised button sit at the bottom, and "Set up
later" is at the top right of every screen.

| ID | Requirement |
| --- | --- |
| OB-10 | **Welcome.** One sentence says what Leverage does, and three small pictures say how: the owner adds a task, one agent builds and another reviews, and the owner is asked only when it matters. A line says setup takes about five minutes and needs two AI subscriptions the owner already pays for. (Partly proven: `SetupRequirementGapTests.swift` "OB-10 Welcome says what Leverage does, shows the three pictures and the five minutes and two subscriptions" reads the sentence, the three titles and lines, the five-minute line and Get started from the drawn screen. Not asserted: the three small pictures themselves, which are drawn art hidden from accessibility; `SetupAssistantRenderTests.swift` "every screen of the assistant draws, light and dark" shows only that they draw.) |
| OB-11 | **First login.** The owner picks one of the four login providers, names the login and chooses Sign in. The assistant runs the same three checks as Add credential, with the same sentences, the same offer to install a missing tool, and Retry after a failed check. Continue is available once the login is added. API tokens are not offered here. (Partly proven: `SetupAssistantModelTests.swift` "the first login screen offers the four logins and no API token, each with the tool it runs in", "signing in adds the login, reads setup again, shows it as added and enables Continue", "a failed check stays on the screen with its line and Retry, and Retry adds the login", "setup resumes a timed-out Add after installing and shows the login", "a working API token is not shown as a login: one token, or tokens of two providers, open on Welcome". Not asserted: the three check lines drawn on the assistant's screen, which share `AddCredentialModel` with Add credential but are only drawn in the render smoke test.) |
| OB-12 | Each provider's tile names the tool it runs in. Gemini's tile says "Builds, but does not review yet". (Proven: `SetupRequirementGapTests.swift` "OB-12 each login tile names the tool it runs in, and only Gemini's says it does not review yet"; `SetupAssistantModelTests.swift` "the first login screen offers the four logins and no API token, each with the tool it runs in"; `SetupAssistantRowsTests.swift` "OB-12 an added provider's rendered tile still names its tool, and an added Gemini still says it does not review".) |
| OB-13 | **Second login.** The same screen, asking for a different provider and saying why. A provider that already has a login is marked "Already added" and cannot be picked. (Proven: `SetupAssistantModelTests.swift` "on the second login a provider already added is disabled and says so, and cannot be picked", "a second login from another provider enables Continue to the agents"; `SetupAssistantRowsTests.swift` "OB-13 the rendered second-login screen asks for a different provider, says why, and marks the added provider", "OB-13 with a second provider added the rendered Continue is enabled and moves on to the agents".) |
| OB-14 | "I only have one subscription" says that finished work will wait in Needs you until a second provider is added or the review rule is turned off in Rules, and offers "Continue with one". (Proven: `SetupAssistantRowsTests.swift` "OB-14 'I only have one subscription' shows the explanation and a Continue with one button that works"; `SetupAssistantModelTests.swift` "I only have one subscription reveals Continue with one, which goes to the agents".) |
| OB-15 | **Agents.** One row for each login, and for each API token that carries out work, named after it, with the role General and a switch that is on. "Start agents" connects a General agent the app runs for each login that is switched on and has no agent yet. Connecting starts it. When an agent already has a login's name, the app names the new one "Claude, Personal 2", or the next number that is free, because this screen has no name field and two agents may share a name. A login that already has an agent is shown as connected. (Proven: `SetupAssistantModelTests.swift` "Start agents sends one General agent for each login without one, named after it, on that login", "a login switched off gets no agent", "an agent that already has a login's name makes the new one the next free copy", "every login already with an agent shows them started, with Continue on"; `SetupAssistantRowsTests.swift` "OB-15 an API token that carries out work has its own General row, switched on, named after it", "OB-15 an API token with no model carries out nothing and gets no row", "OB-15 Start agents connects the token's General agent on the app, with its model, and sends no separate start", "OB-15 a login with no agent is connected by the same request: the app runs it, which is what starts it".) |
| OB-16 | With one provider, the Agents screen says again that finished work will wait for a review. (Proven: `SetupRequirementGapTests.swift` "OB-16 with one provider the Agents screen says again that finished work will wait for a review" reads the drawn Agents screen with one provider and with two; `SetupAssistantModelTests.swift` "I only have one subscription reveals Continue with one, which goes to the agents" asserts the note; `SetupAssistantModelTests.swift` "a Claude login and a Claude API token on the Agents screen are one provider, so the note says so (OB-16)" asserts it counts by vendor.) |
| OB-17 | **First task.** Three built-in starter tasks, each with a category, a time, one sentence and the list it is done when: Pocket to-do, Glass portfolio and Downloads tidy-up. "Write my own" takes what should get done and how the owner will know it is done; both are needed, because a task without them stays in Backlog. As on every task, the independent review is added as the last criterion. (Proven: `SetupAssistantRowsTests.swift` "OB-17 the three starters each have a category, a time, one sentence and the list they are done when", "OB-17 sending the Downloads tidy-up starter adds it with its prompt and its list, and the review as the last criterion"; `SetupAssistantModelTests.swift` "sending a ready-made task adds it, completes its contract with the starter's words, and ends setup on the board", "a task of your own needs both what should get done and how you will know, and goes with its own words"; `SetupRequirementGapTests.swift` "OB-17 a task of the owner's own goes with one criterion for each line and the review as the last".) |
| OB-18 | "Send to agents" adds the task with its contract, exactly as Add task does. Setup is then over: the app shows the task board, and one line that the owner can close names the task and says that anything that needs them shows up in Needs you. (Proven: `SetupAssistantModelTests.swift` "sending a ready-made task adds it, completes its contract with the starter's words, and ends setup on the board" asserts Add task then Complete contract, the finished choice and the task board; `SetupChecklistTests.swift` "after the assistant sends a task, one line names it until it is closed" asserts the line's sentence and that closing it removes it.) |
| OB-19 | "Set up later" on any screen, and "Skip, take me to the task board" on the last, close the assistant and open the task board with the setup checklist. (Proven: `SetupRequirementGapTests.swift` "OB-19 Set up later is on every screen and closes the assistant onto the task board with the checklist", "OB-19 Skip, take me to the task board is on the last screen and does the same"; `SetupAssistantModelTests.swift` "Set up later and Skip, take me to the board both bring the checklist and keep the choice".) |

![Welcome](screenshots/assistant-1-welcome.png)

![First login](screenshots/assistant-2-first-login.png)

![Second login](screenshots/assistant-3-second-login.png)

![Agents](screenshots/assistant-4-agents.png)

![First task](screenshots/assistant-5-first-task.png)

![The task board after the assistant](screenshots/assistant-6-task-board.png)

## Setup checklist

The checklist is a card at the top of the task board, titled "Get your
first task done", with a meter and four steps. Setup progress also shows in
the side pane, above the health line, on every tab.

| ID | Requirement |
| --- | --- |
| OB-20 | The card's four steps are: Add two logins, Connect an agent for each login, Send your first task, and See it reach Done. A done step says what was done. The first step that is not done is outlined and has "Show me". Later steps are muted. (Partly proven: `SetupChecklistTests.swift` "a new installation: logins is current with Show me, the rest are later and say what they are", "two logins: logins is done and names them, agents is current", "agents connected: the step names them, and sending a task is current", "a step done out of order is done, and the current step is still the first that is not", "one login and a working token: the logins step still counts 1 of 2 and names no token (OB-1, V100)"; `SetupRequirementGapTests.swift` "OB-20 OB-22 the card offers Show me on the one current step, and Hide this ends setup at any point". Not asserted: that the current step is outlined and the later steps muted; only a person looking at the card can tell.) |
| OB-21 | While the last step is the current one, it shows what the task is doing instead of a button. (Proven: `SetupChecklistTests.swift` "the first task running: the step names it, and the last step shows the card's own line, not a button", "the live line follows the task's card as it moves, and says one plain sentence when the card is not known"; `SetupRequirementGapTests.swift` "OB-21 while the last step is current the card has no Show me, and shows what the task is doing".) |
| OB-22 | "Hide this" on the card ends setup at any point. When all four steps are done the card becomes one line with "Finish setup". Either is kept, and the card does not come back. (Proven: `SetupChecklistTests.swift` "Show me turns the spotlight on, and Hide this ends the checklist and is kept", "Finish setup on the finished strip ends the checklist and is kept", "all four done: the card is the finished strip"; `SetupRequirementGapTests.swift` "OB-20 OB-22 the card offers Show me on the one current step, and Hide this ends setup at any point", "OB-22 with all four steps done the card is one line with Finish setup, which ends setup"; `SetupModelTests.swift` "a launch after setup is over reads no logins, agents or tasks for setup (OB-9)" for the card that does not come back.) |
| OB-23 | The side pane shows "Setup" and how many of the four steps are done. Choosing it opens the task board. (Partly proven: `SetupChecklistTests.swift` "the side pane's progress says Setup and how many steps are done", "the task board and the side pane show setup only on the checklist" assert the title, the count and that choosing it opens the task board. Not asserted: that it sits above the health line on every tab.) |

![The checklist card while the first task runs](screenshots/checklist-6-card.png)

### The spotlight

The spotlight dims the window and leaves one control lit, with a ring, an
arrow and a note that says in one sentence why to press it.

| ID | Requirement |
| --- | --- |
| OB-30 | Only the lit control can be pressed. Every other click does nothing. (Partly proven: `SpotlightRenderTests.swift` "the shade takes clicks everywhere but the hole, by the rule SwiftUI tests clicks with", "the shade is drawn over the window except for the lit control's hole" assert the shade's shape and hit area. Not asserted: a real click on another control while the spotlight shows, or on the lit control through the hole; the suite says clicks through the shade need a window and a person.) |
| OB-31 | What is lit follows the current step and the tab the owner is on: the Credentials tab, then Add credential; the Agents tab, then Connect agent; then Add task. While the first task runs nothing is lit. When it is Done, its card on the task board is scrolled into view and lit, and the note has "Finish setup". A card that is not wholly in view is never lit. (Proven: `SetupGuideTests.swift` "each point of setup lights one control with its note", "a control is lit only while it is wholly in the window and, for a card, in the visible lanes"; `SetupSpotlightScrollTests.swift` "OB-31 when the first task reaches Done it is scrolled wholly into the board and the spotlight lights it", "OB-31 a List row taller than the lanes is scrolled so its title is in view and lit", "OB-31 a card partly behind a persistent scroll bar is not lit", "OB-31 a board refresh that fails leaves the task unlit while the board shows it unfinished".) |
| OB-32 | The note names the step, "Step 2 of 4", and uses the owner's own logins and agents by name. For the second login it asks for a different provider than the first and says why. (Proven: `SetupGuideTests.swift` "each point of setup lights one control with its note", "a second agent with no login left to fill in says so plainly" assert for every point of setup the "Step N of 4" line and the note's words, including the logins' names and the different provider and why, and the row "only a working token, on the task board: the first login is asked for, not a second (OB-32)" that a token is not a first login.) |
| OB-33 | "Not now" and the Escape key turn the spotlight off. "Show me" on the card turns it on again. It is on again at the next launch. (Proven: `SetupSpotlightKeysTests.swift` "OB-33 the Escape key presses the note's Not now, on every note the spotlight shows", "OB-33 Not now turns the spotlight off, Show me turns it on, and it is on again at the next launch"; `SetupGuideTests.swift` "Not now hides the spotlight and Show me brings it back".) |
| OB-34 | The spotlight steps aside while a sheet is open or a task's page is showing. (Proven: `SpotlightPresentationTests.swift` "OB-34 the spotlight steps aside while a presenter of each kind is shown and returns once it closes", "OB-34 no view in the app presents a sheet, popover, dialog or alert except through the shared modifier"; `SetupGuideTests.swift` "an open sheet hides the spotlight until it closes", "a task's page hides the spotlight"; `SetupSpotlightScrollTests.swift` "OB-34 while a board sheet is open the spotlight neither scrolls nor draws, and does once it closes".) |
| OB-35 | The shade fades in when it first appears and does not flash when it moves from one control to the next. With Reduce Motion the ring does not pulse and the arrow does not move. (Unproven, and only a person looking at the app can tell: no test asserts the shade's fade-in, that it does not flash between controls, or the ring and arrow under Reduce Motion; `SpotlightRenderTests.swift` "the spotlight draws each kind of note, light and dark" shows only that the overlay draws.) |

![The spotlight on a new installation](screenshots/checklist-1-start.png)

![Add your first login](screenshots/checklist-2-add-credential.png)

![One more login](screenshots/checklist-3-second-login.png)

![Connect an agent](screenshots/checklist-4-connect-agent.png)

![Give them something to do](screenshots/checklist-5-first-task.png)

![Done, and reviewed](screenshots/checklist-7-done.png)

### Two helps inside existing sheets

| ID | Requirement |
| --- | --- |
| OB-40 | While the checklist shows and exactly one provider has a login, Add credential's first step says to pick a different provider from that one, so that one agent can review the other's work. (Proven: `SetupChecklistTests.swift` "Add credential asks for a different provider when exactly one provider has a login, on the checklist only"; `SetupRequirementGapTests.swift` "OB-40 on the checklist with one provider added, Add credential's first step asks for a different provider" reads the hint from the drawn sheet, and its absence with two providers, no login and after setup.) |
| OB-41 | While the checklist shows, Connect agent opens with the next login that has no agent picked, and that login's name as the agent's name, numbered as in OB-15 when an agent already has it. (Proven: `SetupConnectAgentNameTests.swift` "OB-41 the Connect agent sheet opens on the next login with no agent, its name field filled with the login's name", "OB-41 the sheet's name is numbered as in OB-15 when an agent already has it", "OB-41 off the checklist Connect agent prefers no login and fills in no name".) |

## The Task board name

| ID | Requirement |
| --- | --- |
| OB-50 | The first tab, which the PRD calls Kanban, is labelled "Task board" in the side pane and as the screen's title, and the app's sentences say "task board". (Proven: `SetupConnectAgentNameTests.swift` "OB-50 the first tab and the screen's title are Task board, and the setup sentences say task board"; `TaskBoardNameSweepTests.swift` "the toolbar's title on the board with no saved view is Task board, and a saved view's name replaces it", "no copy catalog sentence uses the old name of the Task board".) |

## Not in this version

- Ready-made tasks from a gallery. The three starter tasks are built in.
  When a gallery is in the app, the assistant's last screen and the
  checklist's third step can point at it.
- Opening the assistant again once it was left. The checklist covers the
  same steps.
- A recommended pair of providers. The assistant says that Gemini does not
  review yet and asks for two different providers; it does not rank them.
- Videos.
