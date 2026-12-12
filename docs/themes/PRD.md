# Leverage themes

Owners can change how Leverage looks in one click and keep working exactly
where they left off.

Product requirements · Phases 1 and 2 approved · 12 December 2026

This document extends [Appearance (FR-005)](../PRD.md#settings-and-the-rules-tab-functional-requirements)
on Mac. The three images are Phase 2 concepts using the same sample project.
The captions describe what to build. The review records all 15 findings
from the Opus 5.5 review and where to verify each change.

## What ships when

**Phase 1 — Six choices in Settings.** Keep Same as this Mac, Light and Dark.
Add Deep Blue, Orbit and Watercolor. Each new theme is a folder of local
assets and settings. All six use the current Leverage screens and commands.

**Phase 2 — Optional layouts.** Build four reusable interactions in the
app. Themes link to them by ID. An owner can enable the layout for
the selected theme or keep the artwork with the standard layout.

| Theme | Phase 1 appearance | Phase 2 interaction |
| --- | --- | --- |
| Deep Blue | Ocean photograph, cool glass, white type | Floating navigation above the board |
| Orbit | Dark glass, still globe, luminous agent colors | Navigation rail, agent globe and workspace Chat |
| Watercolor | Ivory paper, translucent sidebar, serif titles | Expandable details in the existing task list |

**Release decision.** Ship the six appearances together once they pass the
Phase 1 checks. Each Phase 2 interaction can then ship independently. A Mac
update keeps the standard layout unless the owner has opted in.

## Deep Blue

![Deep Blue task board with an underwater photograph, glass columns and floating navigation](screenshots/deep-blue.jpg)

**Phase 2 concept.** The bar is a shortcut. The image omits the required
left pane and account details. The three columns illustrate a filtered
view. Keep all six lanes, priority marks and access to cancelled tasks.

**Phase 1 check.** Keep the sidebar, toolbar and board. Place the whale’s
eye at the artwork’s focus point. Keep the eye and at least 80% of the
whale’s bounding box visible at 860 × 560 and full screen. Verify text
contrast at the brightest crop.

**Phase 2 check.** Float Task board, Agents, Chat and Needs you in that
fixed order. Use More for overflow and other destinations. Open Needs you
by keyboard and return to the same project, task and scroll position.
At minimum size the bar must yield before covering a card or a control.

## Orbit

![Orbit Agents screen with a connected roster, luminous globe and floating message field](screenshots/orbit.jpg)

**Phase 2 concept.** Replace the Earth and city arcs with an abstract
sphere. Markers show seat names and states. No project picker filters
the workspace totals. The compact illustration omits required details.

**Phase 1 check.** Use a still sphere behind the unchanged live floor.
Compare one seat in each FR-121 state with Dark. Match order, questions,
actions, state counts, Done count and reported workspace spend today.

**Phase 2 check.** Select Atlas. Above “Workspace chat”, always show
“Every connected agent can read this chat.” Send without an @mention
and verify zero mentions. Mentions never narrow the audience. Disconnect
an idle Nova. Within five seconds its card and marker show Not connected.
Disabling Nova removes both and keeps the disabled seat manageable.

## Watercolor

![Watercolor task list on cream paper with a goldfish illustration and a frosted sidebar](screenshots/watercolor.jpg)

**Phase 2 concept.** Keep the standard account row, system health, Views
and Projects. Settings stays in the account menu. The picture simplifies
the list. Criteria belong in the expanded detail, outside the columns.

**Phase 1 check.** Apply the paper, green accents and serif project title
to a saved Board view. Keep Board selected. Open List and verify the
priority mark, title, state, tags, project, labels, agent, time in state
and reported spend (FR-149 and FR-150). Use system type for reading.
Check a long title, an unassigned task and a Done row for contrast.

**Phase 2 check.** Expand a blocked task under one of its two labels.
Only that row expands. Open the task and return focus to the same row.
Switch themes. Grouping, sorting, filters, counts and layout stay intact.

## Phase 1 · Choosing a theme

### The owner's path

1. Open **Settings → Appearance** from the account menu or with Command-comma.
2. In the 460-point window, show Same as this Mac, Light and Dark first,
   then Deep Blue, Orbit and Watercolor. Additional local themes follow by
   name in a scrolling three-column grid. Scroll the selection into view.
   Keep the app version and eligible hosted account controls reachable.
3. Click to apply, or move focus with arrow keys and press Return or Space.
   Focus alone never applies a theme. A checkmark shows the selection.
   VoiceOver announces name, position, selection and any error. Each broken
   tile names the folder and explains the problem in full on focus.
4. The workspace, Settings and open sheets change together. No Save or
   restart is needed. Reopen Leverage to recover the choice on this Mac.

### What stays the same

**Structure.** Use the same sidebar, toolbar, account row, health line,
Views, Projects and menu in all six appearances (FR-001 to FR-005 and
FR-152). Preserve the same controls, order, labels and keyboard behavior.
Previews reflect the installed layout. Art cannot supply interactive
controls, replace labels or change the accessibility tree.

**Continuity.** Preserve all work, selections, drafts and scroll positions.
Changing themes never changes a saved view, writes a workspace event or
changes permissions. Test switching from Deep Blue to Orbit. Every surface
must refresh even though both use dark appearance. Watercolor uses light.
Native panels such as Choose folder follow the base appearance.

**Compatibility.** Keep the existing `appAppearance` values `system`,
`light` and `dark`. New installs follow the Mac. Leave old preferences
intact on upgrade. Save the selected theme ID separately and keep its
base in the old preference. Choosing a standard appearance clears the
theme ID. After selecting Orbit, the previous build must open in Dark.

## Phase 1 · The theme folder

Ship three folders in the signed app. Discover extra folders in `Themes/`
under the active support directory, normally
`~/Library/Application Support/leverage/Themes/`. An isolated directory
sees only its own additions. Updates preserve local files.

```text
Themes/
  DeepBlue/
    theme.json
    preview.jpg
    tide.png
  Orbit/
    theme.json
    preview.jpg
    sphere.png
  Watercolor/
    theme.json
    preview.jpg
    ink.png
```

**Discovery.** Scan direct children at startup and when Appearance opens.
Read manifests first. Load visible previews on demand and full artwork
only for the selected theme. A stable ID survives folder renames. Show
a Local label and distinguish identical names with their folder names.

**Contents.** A manifest declares a format version, ID, display name,
light or dark base, preview and artwork paths, crop focus, colors and
glass settings. Optional fonts, capability links and styling live in the
same folder. The app supplies the behavior. Never execute theme code or
fetch files over the network.

**Make a local theme.** Copy the
[Deep Blue folder](../../mac/Sources/LeverageApp/Themes/DeepBlue) into
your support folder’s `Themes/` directory. Give it a unique `id` and
`name` in `theme.json`. Use six hexadecimal digits without a leading
hash for each RGB color, a `light` or `dark` base, and coordinates from
0 to 1 for the artwork focus, measured from the upper left. The `glass`
value sets the minimum opacity from 0.6 to 1. Leverage raises it as
needed for contrast. Use `serif` for system serif headings or `font`
for a relative display font path. Reopen Settings to see the preview.

**Proof of separation.** Add a fourth folder offline without changing
Swift or rebuilding. Reopen Settings, select it, restart and rename
the folder. Verify selection and styling survive. Remove it, relaunch,
restore the folder and relaunch again. Verify automatic recovery.

## Phase 1 · Validation and recovery

### Keep the app usable with a bad folder

**File boundaries.** Accept only regular local files inside the selected
folder. Reject absolute paths, traversal, aliases and symbolic links,
including linked theme directories. Check the resolved location of each
file before reading it. Apply the same rules to capability assets.

**Proposed limits.** Allow 64 KiB per manifest, 2 MiB and 2 megapixels
per preview, 20 MiB and 16 megapixels per artwork file, and one display
font up to 5 MiB. Limit the selected folder to 48 MiB of referenced
files in total. Check dimensions before decoding. Validate and decode
off the main thread. After two seconds abandon a pending asset load and
ignore late results. Launch and Settings must remain interactive.

**Degraded assets.** A bad preview gets a generic thumbnail. A missing
or invalid font uses system type. Register fonts only for this process.
Skip an invalid optional capability asset and use that feature's standard
view. Explain each problem in Appearance. Never let a stale load replace
a more recent choice.

### Decide which appearance wins

| Condition | What the owner sees | What Leverage remembers |
| --- | --- | --- |
| A new choice fails validation | Previous appearance and a reason | No preference change |
| A local ID matches a built-in or bundled ID | Only the local copy is blocked | Reserved IDs always win |
| Two local IDs match | Both tiles disabled with folder names | No arbitrary winner |
| Active folder changes or disappears | Keep loaded artwork for this session and warn on rescan | Retain the chosen ID |
| Saved theme cannot load at launch | Same as this Mac and an unavailable notice | Retry the saved ID on next launch unless the owner chose another |

An invalid manifest, missing required art or unsupported format blocks
selection. For a newer format, show “Needs a newer Leverage”. A fallback
never overwrites the saved ID. Owners can always choose Same as this Mac
explicitly to clear it.

## Phase 2 · Linked capabilities

**Owner control.** Show **Use theme layout** below the previews for
themes with supported links. Default it off for each new or upgraded
selection without a recorded choice. Remember explicit choices per theme
on this Mac. Turning it off restores the standard layout and preserves
the artwork, current work and focus. A theme with no usable links keeps
the standard layout and explains why the option is unavailable.

**Reuse.** Each interaction lives in a separate folder under the app's
shared `Capabilities/` directory. A theme links to its ID and version
and supplies only local presentation options. Resolve against the
installed app. No other theme needs to be installed.

### Example from Orbit

```json
{
  "capabilities": [
    { "id": "floating-navigation", "version": 1, "style": "rail" },
    { "id": "agent-globe", "version": 1 },
    { "id": "floating-chat", "version": 1 }
  ]
}
```

This fragment lives in Orbit's `theme.json`. Deep Blue requests
the same floating navigation with the bar style. Removing Deep Blue leaves
Orbit's rail fully functional in a test build.

| Capability | What the theme chooses | What Leverage provides when unavailable |
| --- | --- | --- |
| Floating navigation | Bar or rail, theme palette | Current sidebar and toolbar |
| Agent globe | Theme artwork and palette | Standard Agents roster |
| Floating chat | Theme glass and palette | Chat with the same draft |
| Expandable task rows | Density and expanded surface | Standard list and task page |

**Resolution.** Version 1 accepts only the options shown for each link.
An unknown ID,
unsupported version, duplicate link, invalid option or inadequate space
restores that feature's standard view alone. Keep other links working.
Release old animations and listeners before activating the new view.
Changing themes can never send a message, change a job, grant access,
bypass a plan limit or approve a deploy.

## Phase 2 · Interaction requirements

### Floating navigation

Deep Blue’s bar and Orbit’s rail use the same commands. Keep the left
pane visible, with system health, email and plan status. Show Card declined
in the stop color and the separate Update App button above the account
row whenever applicable, without opening a menu. Preserve the update
highlight, progress and Reduce Motion behavior. Retain the FR-002 menu,
FR-003 focus return and VoiceOver label, and FR-004 sign-out behavior.

Give icons tooltips and accessible names. Keep all destinations, projects
and saved views reachable by pointer and keyboard. Use the standard
navigation alone where space runs out. Floating controls must never
obscure an alert or intercept clicks meant for underlying controls.

### Agent globe

Bind the globe to the [live floor](../directing/PRD.md#agents-the-live-floor-fr-121-to-fr-124).
Each enabled seat has one marker keyed by seat ID, including disconnected
seats. Mirror the floor’s state precedence, connection status and
five-second refresh (FR-121 to FR-124). Selection works in both directions
and never changes work. Keep the full cards, summary and Connect agent.
If labels collide, fall back to the floor. Reduced motion leaves a still,
selectable sphere. All actions remain possible without using the globe.

### Floating workspace chat

Share Chat’s draft, validation, send state and plan checks (FR-125,
FR-126 and FR-195). Preserve text, mention IDs, the attached task,
delegation, task creation and project choice. Selecting a marker never
adds a mention or changes the audience. If the audience line or any
draft action cannot fit, offer Open Chat with the draft intact instead
of a Send button. A locked Chat opens its existing See plans panel.

Changing themes during a send must produce one message. On failure,
show the same error and draft as Chat. Never transfer a draft between
accounts or workspaces.

### Expandable task rows

Watercolor links `expandable-task-rows` version 1 with `density` set to
`regular` and `surface` set to `solid`. Themes can also choose `compact`
density and a `glass` surface.

Keep the standard list columns and priority marks. Expand and collapse
by keyboard or pointer. Only an explicit owner command changes Board,
List or a saved view. The Watercolor example defines the return path.

## Release · Acceptance checks

### Phase 1

- In a signed Mac build, exercise all six appearances offline with local
  fixtures. Cover startup, sign-in, Settings, native panels, board, list,
  Agents, Chat and Needs you. Compare sidebar and toolbar accessibility
  trees with Light. Verify that only Same as this Mac follows OS changes.
- At 460 points, add nine local themes including two broken folders.
  Navigate by arrow keys and VoiceOver. Select the final valid tile and
  reach Delete Account when eligible. Run the folder recovery and downgrade
  checks. Rapidly select two themes and confirm the latest choice wins.
- With 200 folders include a linked file, a 400-megapixel preview, a bad
  font, duplicate IDs and an unsupported format. Check the fallback for
  each and verify that launch stays within budget.

### Both phases

- Reserve error, status and focus indicators for the app. Use text or
  icons in addition to color. At 860 × 560 and full screen, require 4.5:1
  contrast for normal text and 3:1 for large text, controls and focus
  rings over the actual background. Use opaque surfaces where necessary.
  Reject unreadable palettes with a reason. Test matching foreground and
  background colors, bright water, Increase Contrast and Reduce Transparency.
- **Proposed performance budgets.** Compare five matched runs against
  Light on the oldest supported test Mac with 50 seats and 10,000 tasks.
  Allow at most 200 ms extra median time to an interactive window, 128 MiB
  extra peak memory, one extra CPU percentage point over a minute idle
  and a 10% drop in median scrolling frame rate. Record hardware and OS.
  These are proposed targets awaiting measurement.

### Phase 2

- Upgrade with Deep Blue selected. Verify the standard layout until
  opt-in. Test a payment failure and pending update together at minimum
  size, with VoiceOver. Repeat in Orbit. Run each theme’s Phase 2 check.
  Switch themes on a saved Board view and verify zero workspace events.
- Reuse a capability in a fourth folder without the original theme.
  Break one link, then disable all. Check the standard views and drafts.
  Switch during a send, a failed send and a running task. Test locked Chat.
- Cap panel transitions at 200 ms. Keep backgrounds still unless enabled,
  with at least 30 seconds per cycle. Stop motion offscreen and with Reduce
  Motion. Keep text and input targets still.

## Review · Findings and changes

**Opus 5.5 reviewed the original draft and all three illustrations.**
It found no Critical issues. The 15 changes below are reflected in this
specification. The acceptance checks above guide each release.

| Priority and ID | Risk in the original draft | Change to verify |
| --- | --- | --- |
| High · H1 | Concept art replaces required structure | Compare Phase 1 sidebar and toolbar across all six choices. |
| High · H2 | Hidden payment and update notices | Show both at minimum size with either floating layout. |
| High · H3 | Orbit looks like private chat | Show the workspace audience and send with zero implied mentions. |
| High · H4 | Simplified roster drops seats and states | Match the live floor, including disconnected markers. |
| Medium · M1 | Updates rearrange the workspace | Verify layout opt-in and a return to the standard layout. |
| Medium · M2 | Glass obscures status or text | Measure contrast and reject unreadable palettes. |
| Medium · M3 | Local files can stall launch or escape the folder | Enforce file limits and exercise malformed assets. |
| Medium · M4 | A missing folder erases the preference | Preserve IDs, block duplicates and test restoration. |
| Medium · M5 | Extra previews crowd out account controls | Scroll the grid using keyboard and VoiceOver. |
| Medium · M6 | Watercolor changes saved views | Keep all columns and verify zero workspace events. |
| Medium · M7 | Animation and decoding cost go unchecked | Measure startup, memory, CPU and scrolling against Light. |
| Low · L1 | Decorative controls imply new features | Map every control to an existing command or an approved capability. |
| Low · L2 | Earth implies physical location | Use an abstract sphere with no city or location cues. |
| Low · L3 | Cropping, ordering and motion lack tests | Check the whale crop, fixed order and timing by phase. |
| Low · L4 | Older builds cannot read new theme IDs | Verify Dark on downgrade from Orbit. |

**Scope.** Keep existing shortcuts, search and Connect agent. Omit
unmapped controls such as “Handoff enabled”, decorative counters and
an unexplained plus button. Theme stores, cloud sync, an editor and
executable extensions remain out of scope. FR-005 in the main PRD governs layout
selection.
