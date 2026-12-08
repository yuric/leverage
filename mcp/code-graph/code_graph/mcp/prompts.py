"""Curated MCP Prompt templates for common Leverage engineering workflows."""

import json

MAX_PROMPT_ARG_LEN = 512


class InvalidPromptParams(Exception):
    """Raised when a prompts/get request has an unknown name or invalid arguments."""


PROMPTS = [
    {
        "name": "trace-operation",
        "title": "Trace HTTP Operation",
        "description": (
            "Produce a vertical implementation brief for a Leverage HTTP operation "
            "across OpenAPI, RouteTable, Rails controller, state machine, PostgreSQL, Swift, and tests."
        ),
        "arguments": [
            {
                "name": "operation",
                "description": "HTTP operation ID or route path (e.g. claim_next_task, heartbeat_task).",
                "required": True,
            }
        ],
    },
    {
        "name": "blast-radius",
        "title": "Compute Refactor Blast Radius",
        "description": (
            "Analyze the cross-layer blast radius and prioritized test checklist before "
            "changing a file, symbol, contract event, or PostgreSQL table."
        ),
        "arguments": [
            {
                "name": "target",
                "description": "File path, Ruby/Swift symbol, event type, or table name to analyze.",
                "required": True,
            },
            {
                "name": "depth",
                "description": "Traversal depth from 1 to 4 (default: 2).",
                "required": False,
            },
        ],
    },
    {
        "name": "audit-requirement",
        "title": "Audit PRD Requirement Compliance",
        "description": (
            "Audit how a PRD requirement (FR-xxx, NFR-xxx, HA-xx) is specified and "
            "implemented across docs/PRD.md, ADRs, API, Mac, and tests."
        ),
        "arguments": [
            {
                "name": "requirement",
                "description": "PRD requirement ID (e.g. FR-207, NFR-012).",
                "required": True,
            }
        ],
    },
    {
        "name": "pr-review-impact",
        "title": "Review Branch Impact & Tests",
        "description": (
            "Compute changed-file blast radius, AR-005 import compliance, and the exact "
            "Ruby and Swift test suites to run for the current branch."
        ),
        "arguments": [
            {
                "name": "base",
                "description": "Git base revision to diff against (default: origin/main).",
                "required": False,
            }
        ],
    },
]

PROMPTS_BY_NAME = {p["name"]: p for p in PROMPTS}


_FORBIDDEN_UNICODE_LINE_BREAKS = frozenset({"\u0085", "\u2028", "\u2029"})


def _has_forbidden_prompt_chars(val):
    return any(
        ord(c) < 0x20 or ord(c) == 0x7F or c == "`" or c in _FORBIDDEN_UNICODE_LINE_BREAKS
        for c in val
    )


def get_prompt(name, arguments=None):
    """Validate and render an MCP prompt template."""
    if not isinstance(name, str) or name not in PROMPTS_BY_NAME:
        raise InvalidPromptParams(f"Unknown prompt: {name}")
    if arguments is None:
        raw_args = {}
    elif isinstance(arguments, dict):
        raw_args = arguments
    else:
        raise InvalidPromptParams("Invalid prompt arguments: expected JSON object")

    prompt = PROMPTS_BY_NAME[name]
    arg_defs = {a["name"]: a for a in prompt.get("arguments", [])}
    unknown = sorted(k for k in raw_args if k not in arg_defs)
    if unknown:
        raise InvalidPromptParams(f"Unexpected argument(s) for prompt '{name}': {', '.join(unknown)}")

    clean = {}
    for arg_name, arg_def in arg_defs.items():
        if arg_name not in raw_args:
            if arg_def.get("required"):
                raise InvalidPromptParams(f"Missing required argument '{arg_name}' for prompt '{name}'")
            continue
        val = raw_args[arg_name]
        if not isinstance(val, str):
            raise InvalidPromptParams(f"Prompt argument '{arg_name}' must be a string")
        if _has_forbidden_prompt_chars(val):
            raise InvalidPromptParams(
                f"Prompt argument '{arg_name}' contains control characters or backticks"
            )
        val = val.strip()
        if not val:
            raise InvalidPromptParams(f"Prompt argument '{arg_name}' must be non-empty")
        if len(val) > MAX_PROMPT_ARG_LEN:
            raise InvalidPromptParams(f"Prompt argument '{arg_name}' exceeds maximum length ({MAX_PROMPT_ARG_LEN})")
        clean[arg_name] = val

    if name == "trace-operation":
        op = clean["operation"]
        arg_json = json.dumps({"target": op})
        text = (
            f"Produce a vertical implementation brief for Leverage HTTP operation `{op}`.\n"
            f"1. Call `graph_trace_operation` with `{arg_json}` first.\n"
            "2. Verify exact behavior in the controller, transition entry, OpenAPI schemas, "
            "Swift client/downstream callers, and primary Ruby/Swift tests.\n"
            "3. Report exact repo-relative paths for every layer without modifying files."
        )
    elif name == "blast-radius":
        target = clean["target"]
        depth_raw = clean.get("depth", "2")
        if depth_raw not in ("1", "2", "3", "4"):
            raise InvalidPromptParams("Prompt argument 'depth' must be an ASCII integer string from 1 to 4")
        depth_int = int(depth_raw)
        arg_json = json.dumps({"targets": [target], "depth": depth_int})
        text = (
            f"Produce a cross-layer refactor blast-radius checklist for `{target}`.\n"
            f"1. Call `graph_impact` with `{arg_json}` "
            "(and `graph_trace_event` or `graph_trace_table` if it is a contract event or DB table).\n"
            "2. Check `graph_unit_deps` if cross-unit Swift or Ruby boundaries are affected.\n"
            "3. Verify impacted contract specs, golden traces, generated Swift files, and "
            "prioritized Ruby (`api/test/`) and Swift (`mac/Tests/`) test files."
        )
    elif name == "audit-requirement":
        req = clean["requirement"]
        arg_json = json.dumps({"target": req})
        text = (
            f"Audit how PRD requirement `{req}` is specified and implemented across Leverage.\n"
            f"1. Call `graph_trace_requirement` with `{arg_json}` first.\n"
            "2. Read the requirement definition in `docs/PRD.md`, governing ADRs, explicitly cited files, "
            "and the 1-hop untagged dependents surfaced by the graph.\n"
            "3. Report exact repo-relative paths across docs, `api/`, `mac/`, and Ruby/Swift tests."
        )
    elif name == "pr-review-impact":
        base = clean.get("base", "origin/main")
        if base.startswith("-") or any(c.isspace() or c in ('"', "'") for c in base):
            raise InvalidPromptParams(f"Invalid git base revision: {base!r}")
        arg_json = json.dumps({"base": base})
        text = (
            f"Review the current branch's cross-layer impact relative to `{base}`.\n"
            f"1. Call `graph_changed_impact` with `{arg_json}`.\n"
            "2. Call `graph_unit_deps` to confirm zero AR-005 dependency violations.\n"
            "3. Summarize affected units, operations/events/tables, generated contract files, "
            "and the prioritized Ruby/Swift test suites to run."
        )
    else:  # pragma: no cover
        raise InvalidPromptParams(f"Unknown prompt: {name}")

    return {
        "description": prompt["description"],
        "messages": [
            {
                "role": "user",
                "content": {"type": "text", "text": text},
            }
        ],
    }
