"""MCP Resources and Resource Templates for the Leverage code graph."""

import json
import urllib.parse

MAX_URI_LEN = 2048
URI_SCHEME = "leverage-graph://"
_STATIC_NAMES = frozenset({"summary", "unit-deps", "status"})
_TEMPLATE_PREFIXES = frozenset({"op", "req", "event", "table", "node"})


class ResourceNotFoundError(Exception):
    """Raised when a requested MCP resource URI does not exist (JSON-RPC -32002)."""

    def __init__(self, uri, message=None):
        self.uri = uri
        super().__init__(message or f"Resource not found: {uri}")


class InvalidResourceParams(Exception):
    """Raised when a resources/read request has malformed parameters (JSON-RPC -32602)."""


RESOURCES = [
    {
        "uri": f"{URI_SCHEME}summary",
        "name": "summary",
        "title": "Repository Graph Summary",
        "description": "High-level map of Leverage code units, AR-005 dependency rules, contract totals, and hub files.",
        "mimeType": "text/markdown",
    },
    {
        "uri": f"{URI_SCHEME}unit-deps",
        "name": "unit-deps",
        "title": "AR-005 Unit Dependency Matrix",
        "description": "Declared AR-005 code unit import directions compared against observed imports and API operation calls.",
        "mimeType": "text/markdown",
    },
    {
        "uri": f"{URI_SCHEME}status",
        "name": "status",
        "title": "Graph Cache Status",
        "description": "Current SQLite graph cache metadata, HEAD SHA, node counts, and edge counts.",
        "mimeType": "application/json",
    },
]

RESOURCE_TEMPLATES = [
    {
        "uriTemplate": f"{URI_SCHEME}op/{{operation_id}}",
        "name": "operation-trace",
        "title": "HTTP Operation Vertical Trace",
        "description": "End-to-end JSON trace for an HTTP operation (route, controller, command, entry, events, tables, schemas, Swift, tests).",
        "mimeType": "application/json",
    },
    {
        "uriTemplate": f"{URI_SCHEME}req/{{requirement_id}}",
        "name": "requirement-trace",
        "title": "PRD Requirement Compliance Trace",
        "description": "JSON compliance trace for a PRD requirement (FR-xxx, NFR-xxx, HA-xx) across ADRs, source units, and tests.",
        "mimeType": "application/json",
    },
    {
        "uriTemplate": f"{URI_SCHEME}event/{{event_type}}",
        "name": "event-trace",
        "title": "Contract Event Trace",
        "description": "JSON trace for a contract event type across payload schemas, emitters, readers, golden traces, and tests.",
        "mimeType": "application/json",
    },
    {
        "uriTemplate": f"{URI_SCHEME}table/{{table_name}}",
        "name": "table-trace",
        "title": "PostgreSQL Table Trace",
        "description": "JSON trace for a PostgreSQL table across columns, foreign keys, ActiveRecord models, and code references.",
        "mimeType": "application/json",
    },
    {
        "uriTemplate": f"{URI_SCHEME}node/{{target}}",
        "name": "node-inspect",
        "title": "Graph Node Inspection",
        "description": "JSON inspection of any node (file path, symbol, ADR, rule, etc.) with grouped inbound and outbound edges.",
        "mimeType": "application/json",
    },
]


def _has_control_chars(value):
    return any(ord(c) < 0x20 or ord(c) == 0x7F for c in value)


def _parse_resource_uri(uri):
    """Validate and parse a resource URI strictly before touching SQLite."""
    if not isinstance(uri, str) or not uri.strip():
        raise InvalidResourceParams("Argument 'uri' must be a non-empty string")
    if len(uri) > MAX_URI_LEN:
        raise InvalidResourceParams(f"Argument 'uri' exceeds maximum length ({MAX_URI_LEN})")
    if _has_control_chars(uri):
        raise InvalidResourceParams("Argument 'uri' contains control characters")
    if not uri.startswith(URI_SCHEME):
        raise ResourceNotFoundError(uri, f"Unsupported resource URI scheme: {uri}")

    remainder = uri[len(URI_SCHEME):]
    if not remainder:
        raise ResourceNotFoundError(uri)

    if remainder in _STATIC_NAMES:
        return ("static", remainder, None)

    if "/" not in remainder:
        raise ResourceNotFoundError(uri)
    prefix, raw_target = remainder.split("/", 1)
    if prefix not in _TEMPLATE_PREFIXES:
        raise ResourceNotFoundError(uri)

    decoded_target = urllib.parse.unquote(raw_target)
    if _has_control_chars(decoded_target):
        raise InvalidResourceParams("Decoded resource target contains control characters")
    target = decoded_target.strip()
    if not target:
        raise ResourceNotFoundError(uri)
    return ("template", prefix, target)


def read_resource(cg, root, db_path, uri):
    """Resolve and read a `leverage-graph://` resource URI."""
    kind, key, target = _parse_resource_uri(uri)

    with cg.CodeGraphQuery(root, db_path=db_path, refresh=True) as g:
        if kind == "static":
            if key == "summary":
                text = cg.format_text("summary", g.summary())
                return {"contents": [{"uri": uri, "mimeType": "text/markdown", "text": text}]}
            if key == "unit-deps":
                text = cg.format_text("unit-deps", g.unit_deps())
                return {"contents": [{"uri": uri, "mimeType": "text/markdown", "text": text}]}
            text = json.dumps(g.status(), indent=2)
            return {"contents": [{"uri": uri, "mimeType": "application/json", "text": text}]}

        if key == "op":
            data = g.trace_operation(target, allow_fuzzy=False)
        elif key == "req":
            data = g.trace_requirement(target, allow_fuzzy=False)
        elif key == "event":
            data = g.trace_event(target, allow_fuzzy=False)
        elif key == "table":
            data = g.trace_table(target, allow_fuzzy=False)
        else:
            data = g.inspect(target, allow_fuzzy=False)

    if not isinstance(data, dict) or not data.get("found"):
        raise ResourceNotFoundError(uri, f"Graph target not found for resource {uri}")

    return {
        "contents": [
            {
                "uri": uri,
                "mimeType": "application/json",
                "text": json.dumps(data, indent=2),
            }
        ]
    }
