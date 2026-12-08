#!/usr/bin/env python3
"""Check that the PRD's tables equal the contract files that copy them.

The Docker image holds api/ only, so the Ruby tests cannot read docs/PRD.md.
This script compares, by heading and table header, every PRD table that a
contract file in api/contract/ copies, and fails on any difference:

  * the lifecycle table (under "## Task lifecycle") with the `source: prd`
    groups of state_machine.json: one group per row with its six cells
    verbatim in prd_cells; the event types of the Events written cell equal
    the events and conditional events of the group's rows (side events are
    not counted); the Hook cell is every row's hook; the From cell names the
    rows' from-states; the To cell names the to-states of the rows that are
    not refused ("Unchanged": each such row ends where it starts); the Who
    may ask cell names the callers of the rows, plus any caller the group
    lists in who_in_other_rows.
  * "### Step kinds" with steps.json: kind; the class, normalised
    ("Rule check" is rule_check) and verbatim; the Open while and Subject
    cells verbatim; a Subject of None means no subject kind.
  * "### Hooks" with hooks.json: hook; the Moment, Checkers and If a gate
    fails cells verbatim; the checkers the Checkers cell names; a hook whose
    Checkers cell says policy has no failed-gate effect, any other has one.
    The table under "### Check identity, re-runs and overrides" gives each
    hook's hashed inputs, verbatim, or none.
  * "#### Needs you choices" with needs_you.json: item name, about, hold
    reason, the choices cell verbatim, and the operations and navigation
    it offers equal the structured choices list.
  * "### Roles" with roles.json: role, May change and May read verbatim.
  * the agent calls table (under "## Agent interface") with the registry's
    operations tagged agent: method, path and the Seat cell's caller.
  * the `GET /v1/next` kinds table (under "## Agent interface") with the
    registry's next_kinds: the same kinds in the same order.
  * "### Shipped rules" with shipped_rules.json: the same rules in the same
    order, each with its hook, kind and checker, and the Checker and When it
    is off cells verbatim.
  * "### Two kinds" and "### What each account shows" with the registry and
    the provider and harness descriptors: provider names, kinds, groups,
    work, login harnesses and settings folders, the tools named as usage
    sources, and token validity requests and rate-limit response headers.
  * the commands a hold blocks: the list in the "A hold blocks" bullet under
    "### Holds", with review claims and job claims from the Eligibility
    bullet, against the commands state_machine.json marks blocked_by_hold.
    A job claim may stay unblocked only with a note that cites L378.

A missing section or table is reported as "section missing", and a cell that
cannot be read as what it should hold as "unparsable cell", so a rewording
fails loudly. The Markdown helpers are check_registry.py's.

Usage: python3 scripts/check_contract_tables.py [--prd PATH] [--contract DIR]
Standard library only; exits 0 when every table agrees, 1 otherwise.
"""

import argparse
import importlib.util
import json
import re
import sys
from pathlib import Path
from urllib.parse import urlsplit

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
DEFAULT_PRD = ROOT / "docs" / "PRD.md"
DEFAULT_CONTRACT = ROOT / "api" / "contract"
FILES = ("state_machine.json", "steps.json", "hooks.json", "needs_you.json",
         "roles.json", "registry.json", "shipped_rules.json")


def _markdown_helpers():
    """check_registry.py, loaded by path: -I keeps this folder off sys.path."""
    spec = importlib.util.spec_from_file_location("check_registry", HERE / "check_registry.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


_md = _markdown_helpers()
prose_lines, section, tables, code_spans = _md.prose_lines, _md.section, _md.tables, _md.code_spans
Found = _md.Found

EVENT_TYPE = _md.EVENT_TYPE
NAME = _md.NAME
HOOK = EVENT_TYPE
CALL = re.compile(r"^(GET|POST) (/v1/[a-z0-9{}/-]+)(\?[a-z0-9=&]+)?$")
SIBLING = re.compile(r"^/[a-z0-9{}-]+$")

LIFECYCLE_HEADER = ["Command", "From", "To", "Who may ask", "Hook", "Events written"]
STEPS_HEADER = ["Kind", "Class", "Open while", "Subject"]
HOOKS_HEADER = ["Hook", "Moment", "Checkers in version 1", "If a gate fails"]
HASHED_HEADER = ["Hook", "Inputs that are hashed"]
NEEDS_YOU_HEADER = ["Item", "About", "Hold reason", "Choices, and what each does"]
ROLES_HEADER = ["Role", "May change", "May read"]
CALLS_HEADER = ["Call", "Seat", "What it does"]
NEXT_KINDS_HEADER = ["Kind", "True when", "Id", "Cleared when"]
SHIPPED_HEADER = ["Rule", "Hook", "Kind", "Checker", "When it is off"]
CREDENTIAL_KINDS_HEADER = ["Kind", "Providers", "How the app uses it", "What the app keeps"]
LOGIN_ACCOUNTS_HEADER = ["Login", "Read from", "Figures", "Resets available", "How sure"]
TOKEN_ACCOUNTS_HEADER = ["API token", "Validity check", "What it reports"]
CREDENTIAL_KINDS = {"Login": "login", "API token": "api_token"}

# Product names in the Credentials tables whose vendor uses a different
# name in registry.json. The Codex parenthetical also names its vendor.
CREDENTIAL_VENDORS = {"Claude": "Anthropic", "Codex": "OpenAI", "Gemini": "Google", "Grok": "xAI"}
CREDENTIAL_LABEL = re.compile(r"([^()]+?)(?: \(([^()]+)\))?")
VALIDITY_REQUEST = re.compile(r"[A-Z]+ /[A-Za-z0-9._~/-]+$")

# "Any" in a From cell means every state a task can still leave: Done and
# Cancelled are where a task ends (Cancel is "Any except Done"; nothing moves
# a Cancelled task).
TERMINAL_STATES = ("done", "cancelled")

# The agent calls table's Seat cell, as the registry's operation caller
# (api/contract/README.md, "An operation's caller").
SEAT_CALLERS = {
    "Any": "any",
    "Asking seat": "asking_seat",
    "Builder": "builder",
    "Holder": "holder",
    "Reviewer": "reviewer",
    "Holder or reviewer": "worker",
    "Orchestrator, planner": "job_claimer",
    "Job holder": "job_holder",
    "Task holder, reviewer or job holder": "cost_reporter",
    "Creator": "creator",
    "Agent manager": "agent_manager",
}


# The Who may ask cell: the callers it names, as state_machine.json's who
# values. A qualifier says how a caller asks and names no other caller.
WHO_QUALIFIERS = (" acting as the app", " in the command that frees the builder", " through its approval job",
                  " holding the review", " in the call that adds the task")
WHO_ROLES = ("owner", "planner", "builder", "holder", "reviewer", "orchestrator", "helper", "app", "creator")
WHO_FILLER = ("or", "the", "seat")

# The Choices cell of the Needs you table: each phrase that offers a choice,
# and the operation that choice runs.
CHOICE_PHRASES = (
    (r"\banswer\b", "answer_question"),
    (r"\bother answers with the owner’s text\b", "answer_question"),
    (r"\bother adds a task comment\b", "add_task_comment"),
    (r"\bother saves a note\b", "add_inbox_note"),
    (r"\b(?:save|other saves) a response\b", "save_access_response"),
    (r"\bsettles this request\b", "grant_access"),
    (r"\breply to this mention\b", "reply_to_agent_mention"),
    (r"\bdismiss this mention\b", "dismiss_agent_mention"),
    (r"\bapprove the action\b", "approve_action"),
    (r"\bstop it\b", "stop_action"),
    (r"\bwaive (the action|it)\b", "waive_action"),
    (r"\breturn the task for rework\b", "return_for_rework"),
    (r"\bcancel\b", "cancel_task"),
    (r"\boverride (that check|the check|it) once\b", "override_check"),
    (r"\boffer the task again\b", "offer_task_again"),
    (r"\bmark the action done\b", "mark_action_done"),
    (r"\ballow one more round\b", "allow_another_round"),
    (r"\bedit the contract\b", "edit_contract"),
    (r"\bturn the (provider )?rule off\b", "disable_rule"),
    (r"\brun it again\b", "rerun_check"),
    (r"\bmark the access granted\b", "grant_access"),
    (r"\braise the cap\b", "change_task_cap"),
    (r"\bchange the budget\b", "change_budget"),
    (r"\bresume the project\b", "resume_project"),
    (r"\bsign in again\b", "sign_in_again"),
    (r"\bverify the token\b", "verify_credential"),
    (r"\bremove (it|the token)\b", "remove_credential"),
    (r"\bconnect an agent\b", "connect_seat"),
    (r"\bcomplete the contract\b", "complete_contract"),
    (r"\bask a planner to draft it\b", "draft_contract"),
    (r"^start(?=,|\.| or\b)", "start_seat"),
    (r"\btry the snapshot again\b", "retry_snapshot"),
    (r"\btry the build again\b", "retry_build"),
    (r"\btry the deploy again\b", "retry_deploy"),
    (r"\btry the teardown again\b", "remove_app"),
    (r"\bremove the wait\b", "remove_wait"),
)
NAVIGATION_PHRASES = (
    (r"\bopen agents\b", "open_agents"),
    (r"\bopen the task\b", "open_task"),
    (r"\bupdate payment method\b", "update_payment_method"),
    (r"\bopen subscription\b", "open_subscription"),
)

# The "A hold blocks" bullet under Holds: each word it lists, as commands.
HOLD_BLOCKS_BULLET = "- A hold blocks the seat commands that move work forward: "
HOLD_BLOCKS = {
    "claim": ["claim"],
    "pass": ["pass_criterion"],
    "submit": ["submit"],
    "verdict": ["fail_review", "pass_review"],
    "start action": ["start_action"],
    "report action done": ["report_action_done"],
}
ELIGIBILITY_BULLET = "- **Eligibility.**"


def q(value):
    """A value as the messages show it: a name in backticks, null as null."""
    return "null" if value is None else f"`{value}`"


def names(values):
    return ", ".join(q(value) for value in sorted(values, key=str)) or "nothing"


def table_under(text, title, header, label):
    """(rows, problems) of the table with this header under the heading."""
    body = section(prose_lines(text), title)
    if body is None:
        return None, [f"section missing: no \"{title}\" heading for the {label}"]
    found = [t for t in tables(body) if t[0] == header]
    if len(found) != 1:
        return None, [f"section missing: expected one table \"| {' | '.join(header)} |\""
                      f" under \"{title}\" for the {label}, found {len(found)}"]
    rows, problems = [], []
    for cells in found[0][1]:
        if len(cells) != len(header):
            problems.append(f"unparsable cell: {label} row {cells!r}: expected {len(header)} cells")
        else:
            rows.append(cells)
    return rows, problems


def read_table(text, title, header, label):
    found = Found()
    rows, problems = table_under(text, title, header, label)
    found.problems += problems
    found.values = rows or []
    return found


def one_code_span(cell, pattern):
    """The cell's value when it is exactly one well-formed code span."""
    spans = code_spans(cell)
    if len(spans) == 1 and cell.strip() == f"`{spans[0]}`" and pattern.match(spans[0]):
        return spans[0]
    return None


def verbatim(messages, where, column, prd_value, file, contract_value):
    if prd_value != contract_value:
        messages.append(f"{where}: {column} cell differs: PRD {json.dumps(prd_value)},"
                        f" {file} {json.dumps(contract_value)}")


def one_side(messages, label, prd_keys, contract_keys, file):
    for key in prd_keys:
        if key not in contract_keys:
            messages.append(f"{label} {key}: in the PRD only")
    for key in contract_keys:
        if key not in prd_keys:
            messages.append(f"{label} {key}: in {file} only")
    for key in sorted({k for k in prd_keys if prd_keys.count(k) > 1}):
        messages.append(f"{label} {key}: appears more than once in the PRD")


# --- Lifecycle table ----------------------------------------------------------


def lifecycle_from_prd(text):
    return read_table(text, "Task lifecycle", LIFECYCLE_HEADER, "lifecycle table")


def event_spans(cell):
    """(event types, problems) from an Events written cell: every code span."""
    spans = code_spans(cell)
    bad = [span for span in spans if not EVENT_TYPE.match(span)]
    problems = []
    if bad:
        problems.append(f"code span(s) {', '.join(f'`{span}`' for span in bad)} are not event types")
    if not spans:
        problems.append("no event type found")
    return [span for span in spans if EVENT_TYPE.match(span)], problems


def from_states(cell, states):
    """The states a From cell names: None for "None", every state a task can
    leave for "Any", less those after "except"; None as the set when the cell
    names no state."""
    if cell == "None":
        return {None}
    shown = {state: state.replace("_", " ").capitalize() for state in states}

    def named(part):
        return {state for state, label in shown.items() if re.search(rf"\b{re.escape(label)}\b", part)}

    if cell.startswith("Any"):
        _, _, excepted = cell.partition(" except ")
        return {s for s in states if s not in TERMINAL_STATES} - named(excepted)
    found = named(cell)
    return found or None


def state_labels(states):
    return {state: state.replace("_", " ").capitalize() for state in states}


def to_states(cell, states, starts):
    """The states a To cell names, "unchanged" for "Unchanged", or None when
    it names none. A state after "from" says where the move starts, not where
    it ends. "X, once <condition>" ends in X once the condition holds and
    leaves the task where it started until then, so it also names starts."""
    if cell == "Unchanged":
        return "unchanged"
    shown = state_labels(states)
    ends = cell
    for label in shown.values():
        ends = re.sub(rf"\b[Ff]rom {re.escape(label)}\b", "", ends)
    found = {state for state, label in shown.items() if re.search(rf"\b{re.escape(label)}\b", ends)}
    if found and re.match(r"^[A-Z][a-z ]*, once ", cell):
        found |= {state for state in starts if state is not None}
    return found or None


def who_roles(cell):
    """The callers a Who may ask cell names, or None when it holds a word that
    is neither a caller nor a joining word."""
    text = cell
    for qualifier in WHO_QUALIFIERS:
        text = text.replace(qualifier, "")
    words = re.findall(r"[a-z]+", text.lower())
    if not words or any(word not in WHO_ROLES + WHO_FILLER for word in words):
        return None
    roles = {word for word in words if word in WHO_ROLES}
    return roles or None


def lifecycle_label(cells):
    return f"row \"{cells[0]}\" (from \"{cells[1]}\")"


def pair_groups(prd_rows, groups):
    """[(cells, group or None)] and the groups no PRD row took. A row takes the
    one group whose Command cell it shares; when several share it, the one
    whose From cell it shares."""
    free = list(groups)
    pairs = []
    for cells in prd_rows:
        same = [g for g in free if (g.get("prd_cells") or [None])[0] == cells[0]]
        if len(same) > 1:
            same = [g for g in same if g["prd_cells"][1:2] == cells[1:2]]
        chosen = same[0] if len(same) == 1 else None
        if chosen is not None:
            free.remove(chosen)
        pairs.append((cells, chosen))
    return pairs, free


def compare_lifecycle(text, contract):
    found = lifecycle_from_prd(text)
    messages = [f"lifecycle table: {problem}" for problem in found.problems]
    if found.problems and not found.values:
        return messages
    states = contract["registry.json"].get("lists", {}).get("task_states", [])
    groups = [g for g in contract["state_machine.json"].get("groups", []) if g.get("source") == "prd"]
    pairs, unpaired = pair_groups(found.values, groups)

    for cells, group in pairs:
        where = f"lifecycle table, {lifecycle_label(cells)}"
        if group is None:
            messages.append(f"{where}: in the PRD only; no `source: prd` group in state_machine.json has these cells")
            continue
        where += f", group `{group.get('id')}`"
        copied = group.get("prd_cells") or []
        if len(copied) != len(LIFECYCLE_HEADER):
            messages.append(f"{where}: prd_cells has {len(copied)} cells, the table {len(LIFECYCLE_HEADER)}")
        for index, column in enumerate(LIFECYCLE_HEADER):
            verbatim(messages, where, column, cells[index], "state_machine.json",
                     copied[index] if index < len(copied) else None)
        rows = group.get("rows", [])

        events, problems = event_spans(cells[5])
        for problem in problems:
            messages.append(f"unparsable cell: {where}: Events written: {problem}")
        written = set()
        for r in rows:
            written |= set(r.get("events", []))
            written |= {c.get("event") for c in r.get("conditional_events", [])}
        if not problems:
            only_prd = set(events) - written
            only_contract = written - set(events)
            if only_prd:
                messages.append(f"{where}: Events written names {names(only_prd)}, which no row of the group"
                                " writes as an event or a conditional event")
            if only_contract:
                messages.append(f"{where}: the group's rows write {names(only_contract)} as events or conditional"
                                " events, which the Events written cell does not name")

        hook_cell = cells[4]
        hook = None if hook_cell == "None" else one_code_span(hook_cell, HOOK)
        if hook_cell != "None" and hook is None:
            messages.append(f"unparsable cell: {where}: Hook {hook_cell!r} is neither None nor one hook")
        else:
            wrong = {r.get("hook") for r in rows
                     if r.get("hook") != hook and not (r.get("refusal") and r.get("hook") is None)}
            if wrong:
                messages.append(f"{where}: the Hook cell is {hook_cell}, but rows of the group have hook {names(wrong)}")

        named = from_states(cells[1], states)
        if named is None:
            messages.append(f"unparsable cell: {where}: From {cells[1]!r} names no state")
        else:
            starts = {r.get("from") for r in rows}
            if starts != named:
                messages.append(f"{where}: the From cell names {names(named)}, but the group's rows start"
                                f" from {names(starts)}")

        moves = [r for r in rows if not r.get("refusal")]
        ends = to_states(cells[2], states, named or set())
        if ends is None:
            messages.append(f"unparsable cell: {where}: To {cells[2]!r} names no state")
        elif ends == "unchanged":
            for r in moves:
                if r.get("to") != r.get("from"):
                    messages.append(f"{where}: the To cell is Unchanged, but the row from {q(r.get('from'))}"
                                    f" goes to {q(r.get('to'))}")
        else:
            reached = {r.get("to") for r in moves}
            if reached != ends:
                messages.append(f"{where}: the To cell names {names(ends)}, but the group's rows go to"
                                f" {names(reached)}")

        callers = who_roles(cells[3])
        if callers is None:
            messages.append(f"unparsable cell: {where}: Who may ask {cells[3]!r} names no caller")
        else:
            asked = set()
            for r in rows:
                asked |= set(r.get("who", []))
            elsewhere = set(group.get("who_in_other_rows", []))
            if asked | elsewhere != callers or not elsewhere <= callers:
                messages.append(f"{where}: the Who may ask cell names {names(callers)}, but the group's rows are"
                                f" asked by {names(asked)}"
                                + (f" and who_in_other_rows names {names(elsewhere)}" if elsewhere else ""))

    for group in unpaired:
        cells = group.get("prd_cells") or ["?", "?"]
        messages.append(f"lifecycle table, {lifecycle_label(cells)}, group `{group.get('id')}`:"
                        " in state_machine.json only; no PRD row has this Command cell")
    return messages


# --- Step kinds -------------------------------------------------------------


def compare_steps(text, contract):
    found = read_table(text, "Step kinds", STEPS_HEADER, "step kinds table")
    messages = [f"step kinds: {problem}" for problem in found.problems]
    entries = {s.get("kind"): s for s in contract["steps.json"].get("steps", [])}
    kinds = []
    for kind_cell, class_cell, open_while, subject in found.values:
        kind = one_code_span(kind_cell, NAME)
        if kind is None:
            messages.append(f"unparsable cell: step kinds, Kind {kind_cell!r}")
            continue
        kinds.append(f"`{kind}`")
        entry = entries.get(kind)
        if entry is None:
            continue
        where = f"step kinds, `{kind}`"
        step_class = class_cell.lower().replace(" ", "_")
        if entry.get("class") != step_class:
            messages.append(f"{where}: class differs: PRD {json.dumps(class_cell)} ({q(step_class)}),"
                            f" steps.json {q(entry.get('class'))}")
        verbatim(messages, where, "Class", class_cell, "steps.json", entry.get("prd_class"))
        verbatim(messages, where, "Open while", open_while, "steps.json", entry.get("prd_open_while"))
        verbatim(messages, where, "Subject", subject, "steps.json", entry.get("prd_subject"))
        none_subject = entry.get("subject_kinds") == [None]
        if (subject == "None") != none_subject:
            messages.append(f"{where}: Subject cell is {json.dumps(subject)}, but steps.json subject_kinds is"
                            f" {json.dumps(entry.get('subject_kinds'))}: a Subject of None means [null] and only that")
    one_side(messages, "step kinds,", kinds, [f"`{k}`" for k in entries], "steps.json")
    return messages


# --- Hooks ------------------------------------------------------------------


def checkers_from_cell(cell):
    """(checkers, says policy) from a Checkers cell's first sentence, or
    (None, None) when it does not read as a list of checkers."""
    first = cell.split(". ", 1)[0].rstrip(".")
    parts = [part.strip() for part in first.split(",")]
    policy = "policy" in parts
    parts = [part for part in parts if part != "policy"]
    if len(parts) != 1:
        return None, None
    phrase = re.sub(r" only$", "", parts[0])
    checkers = [word.strip().lower() for word in phrase.split(" and ")]
    if not all(NAME.match(checker) for checker in checkers):
        return None, None
    return checkers, policy


def compare_hooks(text, contract):
    found = read_table(text, "Hooks", HOOKS_HEADER, "hooks table")
    hashed = read_table(text, "Check identity, re-runs and overrides", HASHED_HEADER, "hashed inputs table")
    messages = [f"hooks: {problem}" for problem in found.problems + hashed.problems]
    entries = {h.get("hook"): h for h in contract["hooks.json"].get("hooks", [])}
    known_checkers = contract["registry.json"].get("lists", {}).get("checkers", [])

    hashed_inputs = {}
    for hook_cell, inputs in hashed.values:
        hook = one_code_span(hook_cell, HOOK)
        if hook is None:
            messages.append(f"unparsable cell: hooks, hashed inputs table, Hook {hook_cell!r}")
        elif hook in hashed_inputs:
            messages.append(f"hooks, `{hook}`: appears more than once in the hashed inputs table")
        else:
            hashed_inputs[hook] = inputs
    for hook in hashed_inputs:
        if hook not in entries:
            messages.append(f"hooks, `{hook}`: in the PRD's hashed inputs table only")

    hooks = []
    for hook_cell, moment, checkers_cell, failed_cell in found.values:
        hook = one_code_span(hook_cell, HOOK)
        if hook is None:
            messages.append(f"unparsable cell: hooks, Hook {hook_cell!r}")
            continue
        hooks.append(f"`{hook}`")
        entry = entries.get(hook)
        if entry is None:
            continue
        where = f"hooks, `{hook}`"
        verbatim(messages, where, "Moment", moment, "hooks.json", entry.get("prd_moment"))
        verbatim(messages, where, "Checkers in version 1", checkers_cell, "hooks.json", entry.get("prd_checkers"))
        verbatim(messages, where, "If a gate fails", failed_cell, "hooks.json", entry.get("prd_failed_gate"))
        verbatim(messages, where, "Inputs that are hashed", hashed_inputs.get(hook), "hooks.json",
                 entry.get("prd_hashed_inputs"))

        checkers, policy = checkers_from_cell(checkers_cell)
        if checkers is None or not set(checkers) <= set(known_checkers):
            messages.append(f"unparsable cell: {where}: Checkers {checkers_cell!r} does not name checkers"
                            f" from {names(known_checkers)}")
            continue
        if sorted(checkers) != sorted(entry.get("checkers", [])):
            messages.append(f"{where}: the Checkers cell names {names(checkers)}, hooks.json checkers"
                            f" {names(entry.get('checkers', []))}")
        kinds, effect = entry.get("rule_kinds", []), entry.get("failed_gate")
        if policy:
            if kinds != ["policy"] or effect is not None:
                messages.append(f"{where}: the Checkers cell says policy, so the hook is not a gate, but hooks.json"
                                f" has rule_kinds {json.dumps(kinds)} and failed_gate {json.dumps(effect)}")
        elif "gate" not in kinds or effect is None:
            messages.append(f"{where}: the Checkers cell names no policy, so the hook is a gate, but hooks.json"
                            f" has rule_kinds {json.dumps(kinds)} and failed_gate {json.dumps(effect)}")
        if failed_cell.startswith("Not a gate") and effect is not None:
            messages.append(f"{where}: If a gate fails says \"Not a gate\", but hooks.json failed_gate is"
                            f" {json.dumps(effect)}")
    one_side(messages, "hooks,", hooks, [f"`{h}`" for h in entries], "hooks.json")
    return messages


# --- Needs you choices ------------------------------------------------------


def choice_operations(cell):
    """The operations a Choices cell offers, sorted; [] for "None. ..."; None
    when a cell that is not None offers none."""
    if cell == "None." or cell.startswith("None. "):
        return []
    lower = cell.lower()
    found = []
    for pattern, operation in CHOICE_PHRASES:
        found += [operation] * len(re.findall(pattern, lower))
    return sorted(found) or None


def compare_needs_you(text, contract):
    found = read_table(text, "Needs you choices", NEEDS_YOU_HEADER, "Needs you choices table")
    messages = [f"Needs you choices: {problem}" for problem in found.problems]
    entries = {item.get("prd_item"): item for item in contract["needs_you.json"].get("items", [])}
    items = []
    for item, about_cell, reason_cell, choices in found.values:
        items.append(f"\"{item}\"")
        entry = entries.get(item)
        if entry is None:
            continue
        where = f"Needs you choices, \"{item}\""
        about = about_cell.lower()
        if not NAME.match(about):
            messages.append(f"unparsable cell: {where}: About {about_cell!r}")
        elif entry.get("about") != about:
            messages.append(f"{where}: About differs: PRD {q(about)}, needs_you.json {q(entry.get('about'))}")
        reason = None if reason_cell == "None" else one_code_span(reason_cell, NAME)
        if reason_cell != "None" and reason is None:
            messages.append(f"unparsable cell: {where}: Hold reason {reason_cell!r} is neither None nor one reason")
        elif entry.get("hold_reason") != reason:
            messages.append(f"{where}: hold reason differs: PRD {q(reason)},"
                            f" needs_you.json {q(entry.get('hold_reason'))}")
        verbatim(messages, where, "Choices", choices, "needs_you.json", entry.get("prd_choices"))
        offered = choice_operations(choices)
        navigation = [choice for pattern, choice in NAVIGATION_PHRASES
                      for _ in re.finditer(pattern, choices.lower())]
        if offered is None and not navigation:
            messages.append(f"unparsable cell: {where}: Choices {choices!r} offers no choice and does not say None")
        else:
            structured = entry.get("choices", [])
            runs = sorted(op for choice in structured for op in
                          (choice.get("operation_id"), choice.get("settle_operation_id")) if op is not None)
            links = sorted(c["choice"] for c in structured if c.get("operation_id") is None)
            if (offered or []) != runs:
                messages.append(f"{where}: the Choices cell offers {names(offered or [])},"
                                f" but the structured choices run {names(runs)}")
            if sorted(navigation) != links:
                messages.append(f"{where}: the Choices cell offers navigation to {names(navigation)},"
                                f" but the structured choices link to {names(links)}")
    one_side(messages, "Needs you choices,", items, [f"\"{k}\"" for k in entries], "needs_you.json")
    return messages


# --- Roles ------------------------------------------------------------------


def compare_roles(text, contract):
    found = read_table(text, "Roles", ROLES_HEADER, "roles table")
    messages = [f"roles: {problem}" for problem in found.problems]
    entries = {r.get("role"): r for r in contract["roles.json"].get("roles", [])}
    roles = []
    for role_cell, may_change, may_read in found.values:
        role = role_cell.lower()
        if not NAME.match(role):
            messages.append(f"unparsable cell: roles, Role {role_cell!r}")
            continue
        roles.append(role)
        entry = entries.get(role)
        if entry is None:
            continue
        verbatim(messages, f"roles, {role}", "May change", may_change, "roles.json", entry.get("prd_may_change"))
        verbatim(messages, f"roles, {role}", "May read", may_read, "roles.json", entry.get("prd_may_read"))
    one_side(messages, "roles,", roles, list(entries), "roles.json")
    return messages


# --- Agent calls ------------------------------------------------------------


def agent_calls_from_prd(text):
    """{values: [(method, path, caller)]} from the agent calls table. A later
    code span that is a bare path segment (`/release`) is a sibling of the
    first call: the same path with its last segment replaced."""
    found = read_table(text, "Agent interface", CALLS_HEADER, "agent calls table")
    rows, found.values = found.values, []
    for call_cell, seat, _ in rows:
        spans = code_spans(call_cell)
        first = CALL.match(spans[0]) if spans else None
        if first is None or not all(SIBLING.match(span) for span in spans[1:]):
            found.problems.append(f"unparsable cell: agent calls, Call {call_cell!r}")
            continue
        caller = SEAT_CALLERS.get(seat)
        if caller is None:
            found.problems.append(f"unparsable cell: agent calls, {spans[0]}: Seat {seat!r} is not one of"
                                  f" {', '.join(SEAT_CALLERS)}")
            continue
        method, path = first.group(1), first.group(2)
        found.values.append((method, path, caller))
        for sibling in spans[1:]:
            found.values.append((method, path.rsplit("/", 1)[0] + sibling, caller))
    return found


def compare_agent_calls(text, contract):
    found = agent_calls_from_prd(text)
    messages = [problem if problem.startswith("unparsable") else f"agent calls: {problem}"
                for problem in found.problems]
    operations = {f"{o.get('method')} {o.get('path')}": o
                  for o in contract["registry.json"].get("operations", []) if o.get("tag") == "agent"}
    calls = []
    for method, path, caller in found.values:
        key = f"{method} {path}"
        calls.append(key)
        operation = operations.get(key)
        if operation is not None and operation.get("caller") != caller:
            seat = next(cell for cell, value in SEAT_CALLERS.items() if value == caller)
            messages.append(f"agent calls, {key}: seat differs: PRD \"{seat}\" ({q(caller)}),"
                            f" registry {q(operation.get('caller'))} (operation `{operation.get('operation_id')}`)")
    for key in calls:
        if key not in operations:
            messages.append(f"agent calls, {key}: in the PRD only")
    for key in operations:
        if key not in calls:
            messages.append(f"agent calls, {key}: in the registry only (operation"
                            f" `{operations[key].get('operation_id')}`)")
    for key in sorted({k for k in calls if calls.count(k) > 1}):
        messages.append(f"agent calls, {key}: appears more than once in the PRD")
    return messages


# --- GET /v1/next kinds ------------------------------------------------------


def compare_next_kinds(text, contract):
    found = read_table(text, "Agent interface", NEXT_KINDS_HEADER, "next kinds table")
    messages = [f"next kinds: {problem}" for problem in found.problems]
    kinds = []
    for cells in found.values:
        kind = one_code_span(cells[0], NAME)
        if kind is None:
            messages.append(f"unparsable cell: next kinds, Kind {cells[0]!r}")
        else:
            kinds.append(kind)
    registered = contract["registry.json"].get("next_kinds", [])
    if found.problems:
        return messages
    one_side(messages, "next kinds,", [f"`{k}`" for k in kinds], [f"`{k}`" for k in registered], "registry.json")
    if sorted(kinds) == sorted(registered) and kinds != registered:
        messages.append(f"next kinds: order differs: PRD {', '.join(q(k) for k in kinds)},"
                        f" registry.json {', '.join(q(k) for k in registered)}")
    return messages


# --- Shipped rules ----------------------------------------------------------


def compare_shipped_rules(text, contract):
    found = read_table(text, "Shipped rules", SHIPPED_HEADER, "shipped rules table")
    messages = [f"shipped rules: {problem}" for problem in found.problems]
    rules = contract["shipped_rules.json"].get("rules", [])
    entries = {r.get("name"): r for r in rules}
    order = []
    for name, hook_cell, kind_cell, checker_cell, off_cell in found.values:
        order.append(name)
        entry = entries.get(name)
        if entry is None:
            continue
        where = f"shipped rules, \"{name}\""
        hook = one_code_span(hook_cell, HOOK)
        if hook is None:
            messages.append(f"unparsable cell: {where}: Hook {hook_cell!r} is not one hook")
        elif entry.get("hook") != hook:
            messages.append(f"{where}: Hook differs: PRD {q(hook)}, shipped_rules.json {q(entry.get('hook'))}")
        kind = kind_cell.lower()
        if not NAME.match(kind):
            messages.append(f"unparsable cell: {where}: Kind {kind_cell!r}")
        elif entry.get("kind") != kind:
            messages.append(f"{where}: Kind differs: PRD {q(kind)}, shipped_rules.json {q(entry.get('kind'))}")
        checker = re.match(r"(App|Model)\b", checker_cell)
        if checker is None:
            messages.append(f"unparsable cell: {where}: Checker {checker_cell!r} names neither App nor Model")
        elif entry.get("checker") != checker.group(1).lower():
            messages.append(f"{where}: Checker names {q(checker.group(1).lower())},"
                            f" shipped_rules.json checker {q(entry.get('checker'))}")
        verbatim(messages, where, "Checker", checker_cell, "shipped_rules.json", entry.get("prd_checker"))
        verbatim(messages, where, "When it is off", off_cell, "shipped_rules.json", entry.get("prd_when_off"))
    listed = [r.get("name") for r in rules]
    one_side(messages, "shipped rules,", [f"\"{n}\"" for n in order], [f"\"{n}\"" for n in listed],
             "shipped_rules.json")
    if sorted(order) == sorted(listed) and order != listed:
        messages.append("shipped rules: order differs: the PRD lists " + ", ".join(f"\"{n}\"" for n in order)
                        + "; shipped_rules.json lists " + ", ".join(f"\"{n}\"" for n in listed))
    return messages


# --- Credentials tables ----------------------------------------------------


def credential_kind(provider):
    return "api_token" if provider.get("api") is not None else "login"


def account_folders(cell):
    """Login names the storage cell excepts from per-account settings folders."""
    sentence = re.search(r"On the Mac: a settings folder the helper creates for that account([^.]*)\.", cell)
    if not sentence:
        return None
    if not sentence[1]:
        return set()
    matched = re.fullmatch(r", (?:except for|apart from) (.+?)(?:, whose tool has one sign-in for the whole Mac"
                           r"|, which use no account settings folder)?", sentence[1])
    if not matched or re.search(r"\b(?:which|whose)\b", matched[1]):
        return None
    return set(re.split(r", (?:and )?| and ", matched[1]))


def compare_credential_kinds(text, providers, registry, harnesses):
    found = read_table(text, "Two kinds", CREDENTIAL_KINDS_HEADER, "Credentials kinds table")
    messages = [f"Two kinds: {problem}" for problem in found.problems]
    body = section(prose_lines(text), "Two kinds") or []
    single_logins = set(re.findall(r"\ba Mac holds one (.+?) login\b", " ".join(body)))
    rows = []
    for label, providers_cell, use_cell, storage_cell in found.values:
        rows.append(label)
        kind = CREDENTIAL_KINDS.get(label)
        if kind is None:
            continue
        login = kind == "login"
        listed = []
        if login:
            no_folder = account_folders(storage_cell)
            if no_folder is None:
                messages.append("unparsable cell: Two kinds, Login: What the app keeps does not name"
                                " the account settings folder and its exceptions")
            known_logins = {name for name, (_, provider) in providers.items() if credential_kind(provider) == kind}
            for name in sorted((no_folder or set()) - known_logins):
                messages.append(f"Two kinds: account settings folder exception {q(name)} names no login")
            for name in sorted(single_logins - known_logins):
                messages.append(f"Two kinds: single login exception {q(name)} names no login")
        use_phrase = ("runs the provider's tool without a screen" if login
                      else "A task on a token is carried out through opencode")
        if use_phrase not in use_cell:
            messages.append(f"unparsable cell: Two kinds, {label}: How the app uses it no longer says {use_phrase!r}")

        for cell in providers_cell.split(", "):
            match = CREDENTIAL_LABEL.fullmatch(cell)
            if not match:
                messages.append(f"unparsable cell: Two kinds, {label}: Providers entry {cell!r}")
                continue
            name, harness_name = match.groups()
            listed.append(name)
            if name not in providers:
                continue
            file, provider = providers[name]
            entry = registry.get(provider.get("provider"), {})
            where = f"Two kinds, {name}"
            verbatim(messages, where, "Kind", kind, "registry.json", entry.get("kind"))
            verbatim(messages, where, "Kind", kind, file, credential_kind(provider))
            base_name = name.removesuffix(" API")
            vendor = CREDENTIAL_VENDORS.get(base_name, base_name)
            group = re.sub(r"[^a-z0-9]+", "_", vendor.lower()).strip("_")
            verbatim(messages, where, "provider group", group, "registry.json", entry.get("provider_group"))
            # Every login carries out work. A token's provider carries out
            # work as its descriptor says (FR-071), which the cell does not
            # restate, so only a login's is compared here.
            if login and use_phrase in use_cell:
                verbatim(messages, where, "runs work", True, file, provider.get("runs_work"))
            if not login:
                if harness_name is not None:
                    messages.append(f"unparsable cell: {where}: the API token entry names a harness")
                continue
            verbatim(messages, where, "single login", name in single_logins, file, provider.get("single_login"))
            choices = harnesses.get(provider.get("provider"), [])
            if len(choices) != 1:
                messages.append(f"{where}: expected one harness whose accepts.logins names {q(provider.get('provider'))},"
                                f" found {len(choices)} in harnesses/")
                continue
            harness_file, harness = choices[0]
            if name == "Codex" and harness_name == vendor:
                harness_name = name
            verbatim(messages, where, "Harness", harness_name, harness_file, harness.get("display_name"))
            if use_phrase in use_cell:
                verbatim(messages, where, "runtime", "cli_tool", harness_file, harness.get("runtime"))
            if no_folder is not None:
                has_folder = bool(harness.get("tool", {}).get("account_folder_variable"))
                verbatim(messages, where, "uses an account settings folder", name not in no_folder,
                         harness_file, has_folder)
        one_side(messages, f"Two kinds, {label},", listed,
                 [name for name, (_, provider) in providers.items() if credential_kind(provider) == kind],
                 "the provider descriptors")
    one_side(messages, "Two kinds,", rows, CREDENTIAL_KINDS, "the contract")
    return messages


def compare_credential_accounts(text, providers, harnesses):
    messages = []
    title = "What each account shows"
    for label, header in (("Login", LOGIN_ACCOUNTS_HEADER), ("API token", TOKEN_ACCOUNTS_HEADER)):
        found = read_table(text, title, header, f"{label} accounts table")
        messages += [f"{title}: {problem}" for problem in found.problems]
        expected = {name: entry for name, entry in providers.items()
                    if credential_kind(entry[1]) == CREDENTIAL_KINDS[label]}
        one_side(messages, f"{title}, {label},", [row[0] for row in found.values], expected,
                 "the provider descriptors")
        for name, reading, reports, *_ in found.values:
            if name not in expected:
                continue
            file, provider = expected[name]
            where = f"{title}, {name}"
            if label == "Login":
                choices = harnesses.get(provider.get("provider"), [])
                if len(choices) != 1:
                    continue  # The kinds table reports a missing or ambiguous harness.
                file, harness = choices[0]
                spans = code_spans(reading)
                command = re.match(r"([a-zA-Z0-9_-]+)\s", spans[0]) if spans else None
                named_tool = re.match(r"(.+)'s (?:usage screen|app-server)\b", reading)
                if command:
                    verbatim(messages, where, "Read from program", command[1], file, harness.get("tool", {}).get("name"))
                elif named_tool:
                    verbatim(messages, where, "Read from harness", named_tool[1], file, harness.get("display_name"))
                # The app-server methods, usage arguments, figures, resets and
                # capture evidence are reader facts, outside the descriptors.
                continue

            api = provider["api"]
            request_cell = reading.removesuffix(" (not verified)")
            request = one_code_span(request_cell, VALIDITY_REQUEST)
            if request is None:
                messages.append(f"unparsable cell: {where}: Validity check {reading!r} is not one method and path")
            else:
                path = urlsplit(api.get("base_url", "")).path + api.get("validity_path", "")
                verbatim(messages, where, "Validity check", request, file, f"{api.get('validity_method')} {path}")
            has_rate_limit_headers = any(re.search(r"rate-?limit", header) for header in api.get("response_headers", []))
            verbatim(messages, where, "What it reports (rate limits from headers)",
                     "rate limits, from the headers" in reports.lower(), file, has_rate_limit_headers)
    return messages


def compare_credentials(text, contract):
    registry = {entry.get("provider"): entry for entry in contract["registry.json"].get("credential_providers", [])}
    providers, harnesses, messages = {}, {}, []
    for file, data in contract.items():
        if file.startswith("providers/"):
            name = data.get("display_name")
            if name in providers:
                messages.append(f"Credentials: {file} and {providers[name][0]} use the same display name {q(name)}")
            providers[name] = (file, data)
        elif file.startswith("harnesses/"):
            for login in data.get("accepts", {}).get("logins", []):
                harnesses.setdefault(login, []).append((file, data))
    return (messages + compare_credential_kinds(text, providers, registry, harnesses)
            + compare_credential_accounts(text, providers, harnesses))


# --- Commands a hold blocks -------------------------------------------------


def bullet(body, start):
    """The text of the one bullet in body that starts with start, joined
    across its wrapped lines; None when there is not exactly one."""
    found = []
    for index, line in enumerate(body):
        if line.startswith(start):
            text = [line]
            for following in body[index + 1:]:
                if not following.strip() or following.lstrip().startswith(("- ", "|", "#")):
                    break
                text.append(following.strip())
            found.append(" ".join(text))
    return found[0] if len(found) == 1 else None


def compare_blocked_by_hold(text, contract):
    messages = []
    holds = section(prose_lines(text), "Holds")
    behaviour = section(prose_lines(text), "Behaviour every client can rely on")
    blocks = bullet(holds or [], HOLD_BLOCKS_BULLET)
    eligibility = bullet(behaviour or [], ELIGIBILITY_BULLET)
    if blocks is None:
        return [f"blocked by a hold: section missing: no \"{HOLD_BLOCKS_BULLET.strip()}\" bullet under \"Holds\""]
    if eligibility is None:
        return [f"blocked by a hold: section missing: no \"{ELIGIBILITY_BULLET}\" bullet under"
                " \"Behaviour every client can rely on\""]
    listed = blocks[len(HOLD_BLOCKS_BULLET):].split(".", 1)[0]
    words = [w.strip() for w in re.split(r",| and ", listed) if w.strip()]
    expected = set()
    for word in words:
        if word not in HOLD_BLOCKS:
            messages.append(f"unparsable cell: blocked by a hold: {word!r} in the \"A hold blocks\" bullet"
                            f" is not one of {', '.join(HOLD_BLOCKS)}")
            continue
        expected |= set(HOLD_BLOCKS[word])
    if "no hold" not in eligibility:
        messages.append("unparsable cell: blocked by a hold: the Eligibility bullet no longer says \"no hold\"")
    commands = {c.get("command"): c for c in contract["state_machine.json"].get("commands", [])}
    if "review claims" in eligibility:
        expected.add("claim_review")
    if "job claims" in eligibility:
        job = commands.get("claim_job", {})
        if not job.get("blocked_by_hold") and "L378" not in job.get("note", ""):
            messages.append("blocked by a hold: the Eligibility bullet names job claims, but `claim_job` is not"
                            " blocked_by_hold and has no note citing L378 (checks keep running under a hold)")
    marked = {name for name, c in commands.items() if c.get("blocked_by_hold")} - {"claim_job"}
    for name in sorted(expected - marked):
        messages.append(f"blocked by a hold: the PRD names {q(name)}, but state_machine.json does not mark it"
                        " blocked_by_hold")
    for name in sorted(marked - expected):
        messages.append(f"blocked by a hold: state_machine.json marks {q(name)} blocked_by_hold, but the PRD"
                        " does not name it")
    return messages


# --- Main -------------------------------------------------------------------


def check(prd_text, contract):
    """Every difference between the PRD's tables and the contract files."""
    return (compare_lifecycle(prd_text, contract)
            + compare_steps(prd_text, contract)
            + compare_hooks(prd_text, contract)
            + compare_needs_you(prd_text, contract)
            + compare_roles(prd_text, contract)
            + compare_agent_calls(prd_text, contract)
            + compare_next_kinds(prd_text, contract)
            + compare_shipped_rules(prd_text, contract)
            + compare_credentials(prd_text, contract)
            + compare_blocked_by_hold(prd_text, contract))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--prd", type=Path, default=DEFAULT_PRD)
    parser.add_argument("--contract", type=Path, default=DEFAULT_CONTRACT)
    args = parser.parse_args(argv)
    try:
        prd_text = args.prd.read_text(encoding="utf-8")
        paths = [args.contract / name for name in FILES]
        paths += sorted(args.contract.glob("providers/*.json"))
        paths += sorted(args.contract.glob("harnesses/*.json"))
        contract = {path.relative_to(args.contract).as_posix(): json.loads(path.read_text(encoding="utf-8"))
                    for path in paths}
    except (OSError, json.JSONDecodeError) as error:
        print(f"ERROR: {error}")
        return 1
    for name, data in contract.items():
        if not isinstance(data, dict):
            print(f"ERROR: {args.contract / name} is not a JSON object")
            return 1

    messages = check(prd_text, contract)
    if messages:
        print(f"The PRD's tables and the contract differ ({args.prd}, {args.contract}):")
        for message in messages:
            print(f"  - {message}")
        return 1
    counts = (
        len(lifecycle_from_prd(prd_text).values),
        len(contract["steps.json"].get("steps", [])),
        len(contract["hooks.json"].get("hooks", [])),
        len(contract["needs_you.json"].get("items", [])),
        len(contract["roles.json"].get("roles", [])),
        len(agent_calls_from_prd(prd_text).values),
        len(contract["registry.json"].get("next_kinds", [])),
        len(contract["shipped_rules.json"].get("rules", [])),
        sum(name.startswith("providers/") for name in contract),
        sum(1 for c in contract["state_machine.json"].get("commands", []) if c.get("blocked_by_hold")),
    )
    print("OK: the PRD's tables and the contract agree on %d lifecycle rows, %d step kinds, %d hooks,"
          " %d Needs you items, %d roles, %d agent calls, %d next kinds, %d shipped rules, %d credential providers and"
          " %d commands a hold blocks." % counts)
    return 0


if __name__ == "__main__":
    sys.exit(main())
