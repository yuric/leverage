"""MCP tool definitions, annotations, validation, and dispatch for the Leverage code graph."""

import json

MAX_ARG_STR_LEN = 2048
MAX_IMPACT_TARGETS = 50


class InvalidToolParams(Exception):
    """Raised when a tool name or argument fails strict schema validation."""


def _ro_annotations(title):
    """Standard MCP 2025-06-18 annotations for local, read-only, idempotent tools."""
    return {
        "title": title,
        "readOnlyHint": True,
        "destructiveHint": False,
        "idempotentHint": True,
        "openWorldHint": False,
    }


TOOLS = [
    {
        "name": "graph_summary",
        "title": "Repository Graph Summary",
        "description": (
            "Return a compact map of Leverage: code units, declared AR-005 import rules, "
            "contract/domain totals, and highest-degree hub files."
        ),
        "annotations": _ro_annotations("Repository Graph Summary"),
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "properties": {
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
        "outputSchema": {
            "type": "object",
            "required": ["meta", "nodes_by_kind", "edges_by_kind", "units", "top_hub_files"],
            "properties": {
                "meta": {"type": "object"},
                "nodes_by_kind": {"type": "object"},
                "edges_by_kind": {"type": "object"},
                "units": {"type": "array"},
                "top_hub_files": {"type": "array"},
            },
        },
    },
    {
        "name": "graph_search",
        "title": "Search Code Graph",
        "description": (
            "Full-text and symbol search across Leverage files, Ruby/Swift/Python symbols, "
            "HTTP operations, commands, events, tables, PRD requirements, ADRs, and rules."
        ),
        "annotations": _ro_annotations("Search Code Graph"),
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "required": ["query"],
            "properties": {
                "query": {"type": "string"},
                "kind": {"type": "string"},
                "unit": {"type": "string"},
                "limit": {"type": "integer", "minimum": 1, "maximum": 100, "default": 20},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
        "outputSchema": {
            "type": "object",
            "required": ["matches", "count"],
            "properties": {
                "matches": {"type": "array"},
                "count": {"type": "integer"},
            },
        },
    },
    {
        "name": "graph_inspect",
        "title": "Inspect Graph Node",
        "description": (
            "Inspect any node (file path, symbol, operation, command, event, table, "
            "requirement, ADR) with grouped inbound and outbound edges."
        ),
        "annotations": _ro_annotations("Inspect Graph Node"),
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "required": ["target"],
            "properties": {
                "target": {"type": "string"},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
        "outputSchema": {
            "type": "object",
            "required": ["found"],
            "properties": {
                "found": {"type": "boolean"},
                "target": {"type": "string"},
                "node": {"type": "object"},
                "outbound": {"type": "object"},
                "inbound": {"type": "object"},
                "other_matches": {"type": "array"},
                "suggestions": {"type": "array"},
            },
        },
    },
    {
        "name": "graph_neighbors",
        "title": "Traverse Node Neighbors",
        "description": "Traverse inbound, outbound, or bidirectional neighbors of a node up to a given hop depth.",
        "annotations": _ro_annotations("Traverse Node Neighbors"),
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "required": ["target"],
            "properties": {
                "target": {"type": "string"},
                "depth": {"type": "integer", "minimum": 1, "maximum": 4, "default": 1},
                "direction": {"type": "string", "enum": ["both", "in", "out"], "default": "both"},
                "edge_kind": {"type": "string"},
                "limit": {"type": "integer", "minimum": 1, "maximum": 200, "default": 100},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
        "outputSchema": {
            "type": "object",
            "required": ["found"],
            "properties": {
                "found": {"type": "boolean"},
                "target": {"type": "string"},
                "root": {"type": "string"},
                "depth": {"type": "integer"},
                "direction": {"type": "string"},
                "nodes": {"type": "array"},
                "edges": {"type": "array"},
            },
        },
    },
    {
        "name": "graph_impact",
        "title": "Compute Change Blast Radius",
        "description": (
            "Compute cross-boundary blast radius (affected units, operations, commands, "
            "events, tables, files, and tests to run) for one or more targets."
        ),
        "annotations": _ro_annotations("Compute Change Blast Radius"),
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "required": ["targets"],
            "properties": {
                "targets": {
                    "type": "array",
                    "items": {"type": "string"},
                    "minItems": 1,
                    "maxItems": MAX_IMPACT_TARGETS,
                },
                "depth": {"type": "integer", "minimum": 1, "maximum": 4, "default": 2},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
        "outputSchema": {
            "type": "object",
            "required": ["found"],
            "properties": {
                "found": {"type": "boolean"},
                "targets": {"type": "array"},
                "seeds": {"type": "array"},
                "unresolved": {"type": "array"},
                "depth": {"type": "integer"},
                "units": {"type": "array"},
                "operations": {"type": "array"},
                "commands": {"type": "array"},
                "events": {"type": "array"},
                "tables": {"type": "array"},
                "requirements": {"type": "array"},
                "affected_files": {"type": "array"},
                "tests_to_run": {"type": "array"},
            },
        },
    },
    {
        "name": "graph_changed_impact",
        "title": "Compute Git Diff Impact",
        "description": (
            "Compute blast radius and tests to run for files modified relative to a git "
            "base ref (default: origin/main)."
        ),
        "annotations": _ro_annotations("Compute Git Diff Impact"),
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "properties": {
                "base": {"type": "string", "default": "origin/main"},
                "depth": {"type": "integer", "minimum": 1, "maximum": 4, "default": 2},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
        "outputSchema": {
            "type": "object",
            "required": ["base", "changed_files"],
            "properties": {
                "found": {"type": "boolean"},
                "base": {"type": "string"},
                "base_sha": {"type": ["string", "null"]},
                "changed_files": {"type": "array"},
                "deleted_files": {"type": "array"},
                "impact": {"type": ["object", "null"]},
                "error": {"type": "string"},
            },
        },
    },
    {
        "name": "graph_trace_operation",
        "title": "Trace HTTP Operation",
        "description": (
            "Trace an HTTP operation end to end across route, controller, command, "
            "transition entry, events, hooks, holds, tables, direct & nested OpenAPI schemas, "
            "Swift callers, downstream Swift users, requirements, and tests."
        ),
        "annotations": _ro_annotations("Trace HTTP Operation"),
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "required": ["target"],
            "properties": {
                "target": {"type": "string"},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
        "outputSchema": {
            "type": "object",
            "required": ["found"],
            "properties": {
                "found": {"type": "boolean"},
                "target": {"type": "string"},
                "operation": {"type": "object"},
                "routes": {"type": "array"},
                "controllers": {"type": "array"},
                "commands": {"type": "array"},
                "transition_entries": {"type": "array"},
                "events": {"type": "array"},
                "hooks": {"type": "array"},
                "holds": {"type": "array"},
                "tables": {"type": "array"},
                "schemas": {"type": "array"},
                "transitive_schemas": {"type": "array"},
                "swift_callers": {"type": "array"},
                "downstream_swift_callers": {"type": "array"},
                "requirements": {"type": "array"},
                "tests": {"type": "array"},
            },
        },
    },
    {
        "name": "graph_trace_requirement",
        "title": "Trace PRD Requirement",
        "description": (
            "Trace a PRD requirement (FR-xxx, NFR-xxx, HA-xx) across ADRs, explicitly cited "
            "source units, tests, and 1-hop untagged dependents."
        ),
        "annotations": _ro_annotations("Trace PRD Requirement"),
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "required": ["target"],
            "properties": {
                "target": {"type": "string"},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
        "outputSchema": {
            "type": "object",
            "required": ["found"],
            "properties": {
                "found": {"type": "boolean"},
                "target": {"type": "string"},
                "requirement": {"type": "object"},
                "adrs": {"type": "array"},
                "references_by_unit": {"type": "object"},
                "tests": {"type": "array"},
                "related_untagged_files": {"type": "array"},
                "related_untagged_tests": {"type": "array"},
            },
        },
    },
    {
        "name": "graph_trace_event",
        "title": "Trace Contract Event",
        "description": (
            "Trace a contract event type across payload schemas, emitting commands/entries, "
            "readers, golden contract traces, and tests."
        ),
        "annotations": _ro_annotations("Trace Contract Event"),
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "required": ["target"],
            "properties": {
                "target": {"type": "string"},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
        "outputSchema": {
            "type": "object",
            "required": ["found"],
            "properties": {
                "found": {"type": "boolean"},
                "target": {"type": "string"},
                "event": {"type": "object"},
                "payload_schemas": {"type": "array"},
                "emitters": {"type": "array"},
                "references": {"type": "array"},
                "golden_traces": {"type": "array"},
                "tests": {"type": "array"},
            },
        },
    },
    {
        "name": "graph_trace_table",
        "title": "Trace PostgreSQL Table",
        "description": (
            "Trace a PostgreSQL table across columns, inbound/outbound foreign keys, "
            "ActiveRecord models, and code references."
        ),
        "annotations": _ro_annotations("Trace PostgreSQL Table"),
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "required": ["target"],
            "properties": {
                "target": {"type": "string"},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
        "outputSchema": {
            "type": "object",
            "required": ["found"],
            "properties": {
                "found": {"type": "boolean"},
                "target": {"type": "string"},
                "tables": {"type": "array"},
            },
        },
    },
    {
        "name": "graph_path",
        "title": "Shortest Graph Path",
        "description": "Find the shortest path between any two nodes in the repository graph.",
        "annotations": _ro_annotations("Shortest Graph Path"),
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "required": ["source", "target"],
            "properties": {
                "source": {"type": "string"},
                "target": {"type": "string"},
                "max_depth": {"type": "integer", "minimum": 1, "maximum": 10, "default": 6},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
        "outputSchema": {
            "type": "object",
            "required": ["found"],
            "properties": {
                "found": {"type": "boolean"},
                "source": {"type": "string"},
                "target": {"type": "string"},
                "resolved_source": {"type": "array", "items": {"type": "string"}},
                "resolved_target": {"type": "array", "items": {"type": "string"}},
                "max_depth": {"type": "integer"},
                "length": {"type": "integer"},
                "path": {"type": "array"},
                "hops": {"type": "array"},
            },
        },
    },
    {
        "name": "graph_unit_deps",
        "title": "Check AR-005 Unit Dependencies",
        "description": (
            "Compare declared AR-005 code unit import directions against observed imports "
            "and API operation calls."
        ),
        "annotations": _ro_annotations("Check AR-005 Unit Dependencies"),
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "properties": {
                "unit": {"type": "string"},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
        "outputSchema": {
            "type": "object",
            "required": ["units"],
            "properties": {
                "units": {"type": "array"},
            },
        },
    },
]

TOOLS_BY_NAME = {tool["name"]: tool for tool in TOOLS}


def validate_tool_arguments(name, arguments, max_search_terms=32):
    """Strictly validate tool name and arguments against TOOLS schema before touching SQLite."""
    if not isinstance(name, str) or name not in TOOLS_BY_NAME:
        raise InvalidToolParams(f"Unknown tool: {name}")
    if arguments is None:
        raw_args = {}
    elif isinstance(arguments, dict):
        raw_args = arguments
    else:
        raise InvalidToolParams("Invalid arguments: expected JSON object")

    schema = TOOLS_BY_NAME[name]["inputSchema"]
    props = schema.get("properties", {})
    required = set(schema.get("required", []))

    unknown = sorted(k for k in raw_args if k not in props)
    if unknown:
        raise InvalidToolParams(f"Unexpected argument(s) for {name}: {', '.join(unknown)}")

    missing = sorted(k for k in required if k not in raw_args)
    if missing:
        raise InvalidToolParams(f"Missing required argument(s) for {name}: {', '.join(missing)}")

    clean = {}
    for key, prop in props.items():
        if key not in raw_args:
            if "default" in prop:
                clean[key] = prop["default"]
            continue
        val = raw_args[key]
        ptype = prop.get("type")
        if ptype == "string":
            if not isinstance(val, str):
                raise InvalidToolParams(f"Argument '{key}' must be a string")
            if len(val) > MAX_ARG_STR_LEN:
                raise InvalidToolParams(f"Argument '{key}' exceeds maximum length ({MAX_ARG_STR_LEN})")
            if key in required and not val.strip():
                raise InvalidToolParams(f"Argument '{key}' must be a non-empty string")
            if "enum" in prop and val not in prop["enum"]:
                raise InvalidToolParams(f"Argument '{key}' must be one of {prop['enum']}")
            clean[key] = val
        elif ptype == "integer":
            if isinstance(val, bool) or not isinstance(val, int):
                raise InvalidToolParams(f"Argument '{key}' must be an integer")
            if "minimum" in prop and val < prop["minimum"]:
                raise InvalidToolParams(f"Argument '{key}' must be >= {prop['minimum']}")
            if "maximum" in prop and val > prop["maximum"]:
                raise InvalidToolParams(f"Argument '{key}' must be <= {prop['maximum']}")
            clean[key] = val
        elif ptype == "array":
            if not isinstance(val, list):
                raise InvalidToolParams(f"Argument '{key}' must be an array")
            min_items = prop.get("minItems", 0)
            max_items = prop.get("maxItems")
            if len(val) < min_items:
                raise InvalidToolParams(f"Argument '{key}' must contain at least {min_items} item(s)")
            if max_items is not None and len(val) > max_items:
                raise InvalidToolParams(f"Argument '{key}' must contain at most {max_items} item(s)")
            items_out = []
            for idx, item in enumerate(val):
                if not isinstance(item, str) or not item.strip():
                    raise InvalidToolParams(f"Argument '{key}[{idx}]' must be a non-empty string")
                if len(item) > MAX_ARG_STR_LEN:
                    raise InvalidToolParams(f"Argument '{key}[{idx}]' exceeds maximum length ({MAX_ARG_STR_LEN})")
                items_out.append(item)
            clean[key] = items_out

    if name == "graph_changed_impact":
        base = clean.get("base", "origin/main")
        if not base or base != base.strip() or base.startswith("-") or any(c in base for c in ("\x00", "\n", "\r")):
            raise InvalidToolParams(f"Invalid git base revision: {base!r}")

    if name == "graph_search":
        distinct_terms = list(dict.fromkeys(tok for tok in clean["query"].split() if tok))
        if len(distinct_terms) > max_search_terms:
            raise InvalidToolParams(
                f"Argument 'query' exceeds maximum of {max_search_terms} distinct terms "
                f"(got {len(distinct_terms)})"
            )

    return clean


def dispatch_tool(cg, root, db_path, name, arguments, include_structured=True):
    args = validate_tool_arguments(name, arguments, max_search_terms=cg.MAX_SEARCH_TERMS)
    fmt = args.get("format", "text")
    with cg.CodeGraphQuery(root, db_path=db_path, refresh=True) as g:
        if name == "graph_summary":
            cmd, data = "summary", g.summary()
        elif name == "graph_search":
            cmd = "search"
            data = g.search(
                args["query"],
                kind=args.get("kind"),
                unit=args.get("unit"),
                limit=args["limit"],
            )
        elif name == "graph_inspect":
            cmd, data = "inspect", g.inspect(args["target"])
        elif name == "graph_neighbors":
            cmd = "neighbors"
            data = g.neighbors(
                args["target"],
                depth=args["depth"],
                direction=args["direction"],
                edge_kind=args.get("edge_kind"),
                limit=args["limit"],
            )
        elif name == "graph_impact":
            cmd = "impact"
            data = g.impact(args["targets"], depth=args["depth"])
        elif name == "graph_changed_impact":
            cmd = "changed-impact"
            data = g.changed_impact(base=args["base"], depth=args["depth"])
        elif name == "graph_trace_operation":
            cmd, data = "trace-op", g.trace_operation(args["target"])
        elif name == "graph_trace_requirement":
            cmd, data = "trace-req", g.trace_requirement(args["target"])
        elif name == "graph_trace_event":
            cmd, data = "trace-event", g.trace_event(args["target"])
        elif name == "graph_trace_table":
            cmd, data = "trace-table", g.trace_table(args["target"])
        elif name == "graph_path":
            cmd = "path"
            data = g.shortest_path(args["source"], args["target"], max_depth=args["max_depth"])
        elif name == "graph_unit_deps":
            cmd, data = "unit-deps", g.unit_deps(unit_filter=args.get("unit"))
        else:  # pragma: no cover - already validated
            raise InvalidToolParams(f"Unknown tool: {name}")

    is_err = bool(isinstance(data, dict) and data.get("found") is False and data.get("error"))
    structured = data if isinstance(data, dict) else {"matches": data, "count": len(data)}
    text = json.dumps(structured, indent=2) if fmt == "json" else cg.format_text(cmd, data)
    result = {"content": [{"type": "text", "text": text}], "isError": is_err}
    if include_structured and not is_err:
        result["structuredContent"] = structured
    return result
