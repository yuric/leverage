#!/usr/bin/env python3
"""Read-only Model Context Protocol (MCP) stdio server for the Leverage code graph.

Exposes the local SQLite code and contract graph from `scripts/code_graph.py`
to MCP-capable coding agents (Claude Code, Codex, Antigravity, Cursor, etc.).

Usage:
  python3 -I scripts/code_graph_mcp.py [--root DIR] [--db PATH]

Standard library and git only. Speaks JSON-RPC 2.0 over stdin/stdout (newline-
delimited JSON per MCP stdio transport, with Content-Length framing fallback).
"""

import sys

sys.dont_write_bytecode = True
import os  # noqa: E402

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:] = [
    p for p in sys.path if os.path.realpath(p or os.curdir) != os.path.realpath(_HERE)
]

import argparse  # noqa: E402
import importlib.util  # noqa: E402
import json  # noqa: E402
from pathlib import Path  # noqa: E402


def _load_code_graph():
    spec = importlib.util.spec_from_file_location("code_graph", os.path.join(_HERE, "code_graph.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


CG = _load_code_graph()

SERVER_INFO = {"name": "leverage-code-graph", "version": "1.0.0"}
DEFAULT_PROTOCOL_VERSION = "2025-03-26"

TOOLS = [
    {
        "name": "graph_summary",
        "description": (
            "Return a compact map of Leverage: code units, declared AR-005 import rules, "
            "contract/domain totals, and highest-degree hub files."
        ),
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "properties": {
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
    },
    {
        "name": "graph_search",
        "description": (
            "Full-text and symbol search across Leverage files, Ruby/Swift/Python symbols, "
            "HTTP operations, commands, events, tables, PRD requirements, ADRs, and rules."
        ),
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
    },
    {
        "name": "graph_inspect",
        "description": "Inspect any node (file path, symbol, operation, command, event, table, requirement, ADR) with grouped inbound and outbound edges.",
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "required": ["target"],
            "properties": {
                "target": {"type": "string"},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
    },
    {
        "name": "graph_neighbors",
        "description": "Traverse inbound, outbound, or bidirectional neighbors of a node up to a given hop depth.",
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
    },
    {
        "name": "graph_impact",
        "description": "Compute cross-boundary blast radius (affected units, operations, commands, events, files, and tests to run) for one or more targets.",
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "required": ["targets"],
            "properties": {
                "targets": {"type": "array", "items": {"type": "string"}, "minItems": 1},
                "depth": {"type": "integer", "minimum": 1, "maximum": 4, "default": 2},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
    },
    {
        "name": "graph_changed_impact",
        "description": "Compute blast radius and tests to run for files modified relative to a git base ref (default: origin/main).",
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "properties": {
                "base": {"type": "string", "default": "origin/main"},
                "depth": {"type": "integer", "minimum": 1, "maximum": 4, "default": 2},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
    },
    {
        "name": "graph_trace_operation",
        "description": "Trace an HTTP operation end to end across route, controller, command, transition entry, events, hooks, holds, tables, OpenAPI schemas, Swift clients, requirements, and tests.",
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "required": ["target"],
            "properties": {
                "target": {"type": "string"},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
    },
    {
        "name": "graph_trace_requirement",
        "description": "Trace a PRD requirement (FR-xxx, NFR-xxx, HA-xx) across ADRs, source units, and tests.",
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "required": ["target"],
            "properties": {
                "target": {"type": "string"},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
    },
    {
        "name": "graph_trace_event",
        "description": "Trace a contract event type across payload schemas, emitting commands/entries, readers, and tests.",
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "required": ["target"],
            "properties": {
                "target": {"type": "string"},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
    },
    {
        "name": "graph_trace_table",
        "description": "Trace a PostgreSQL table across columns, inbound/outbound foreign keys, ActiveRecord models, and code references.",
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "required": ["target"],
            "properties": {
                "target": {"type": "string"},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
    },
    {
        "name": "graph_path",
        "description": "Find the shortest path between any two nodes in the repository graph.",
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
    },
    {
        "name": "graph_unit_deps",
        "description": "Compare declared AR-005 code unit import directions against observed imports and API operation calls.",
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "properties": {
                "unit": {"type": "string"},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
    },
]


def dispatch_tool(root, db_path, name, arguments):
    args = arguments or {}
    fmt = args.get("format", "text")
    with CG.CodeGraphQuery(root, db_path=db_path, refresh=True) as g:
        if name == "graph_summary":
            cmd, data = "summary", g.summary()
        elif name == "graph_search":
            cmd = "search"
            data = g.search(
                args["query"],
                kind=args.get("kind"),
                unit=args.get("unit"),
                limit=int(args.get("limit", 20)),
            )
        elif name == "graph_inspect":
            cmd, data = "inspect", g.inspect(args["target"])
        elif name == "graph_neighbors":
            cmd = "neighbors"
            data = g.neighbors(
                args["target"],
                depth=int(args.get("depth", 1)),
                direction=args.get("direction", "both"),
                edge_kind=args.get("edge_kind"),
                limit=int(args.get("limit", 100)),
            )
        elif name == "graph_impact":
            cmd = "impact"
            data = g.impact(args["targets"], depth=int(args.get("depth", 2)))
        elif name == "graph_changed_impact":
            cmd = "changed-impact"
            data = g.changed_impact(base=args.get("base", "origin/main"), depth=int(args.get("depth", 2)))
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
            data = g.shortest_path(args["source"], args["target"], max_depth=int(args.get("max_depth", 6)))
        elif name == "graph_unit_deps":
            cmd, data = "unit-deps", g.unit_deps(unit_filter=args.get("unit"))
        else:
            raise KeyError(f"Unknown tool: {name}")

    text = json.dumps(data, indent=2) if fmt == "json" else CG.format_text(cmd, data)
    return {"content": [{"type": "text", "text": text}], "isError": False}


def handle_request(root, db_path, msg):
    req_id = msg.get("id")
    method = msg.get("method")
    params = msg.get("params") or {}

    # Notifications have no id and expect no reply
    if req_id is None:
        return None

    if method == "initialize":
        proto = params.get("protocolVersion") or DEFAULT_PROTOCOL_VERSION
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "protocolVersion": proto,
                "capabilities": {"tools": {"listChanged": False}},
                "serverInfo": SERVER_INFO,
            },
        }
    if method == "ping":
        return {"jsonrpc": "2.0", "id": req_id, "result": {}}
    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": req_id, "result": {"tools": TOOLS}}
    if method == "tools/call":
        tool_name = params.get("name")
        arguments = params.get("arguments") or {}
        try:
            result = dispatch_tool(root, db_path, tool_name, arguments)
            return {"jsonrpc": "2.0", "id": req_id, "result": result}
        except KeyError as exc:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32602, "message": str(exc)},
            }
        except Exception as exc:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "content": [{"type": "text", "text": f"Error: {exc}"}],
                    "isError": True,
                },
            }

    return {
        "jsonrpc": "2.0",
        "id": req_id,
        "error": {"code": -32601, "message": f"Method not found: {method}"},
    }


def read_message(stream):
    """Read one JSON-RPC message (newline-delimited JSON or Content-Length framed)."""
    while True:
        line = stream.readline()
        if not line:
            return None, "jsonl"
        stripped = line.strip()
        if not stripped:
            continue
        if stripped.lower().startswith(b"content-length:"):
            length = int(stripped.split(b":", 1)[1].strip())
            while True:
                hdr = stream.readline()
                if not hdr or hdr in (b"\r\n", b"\n"):
                    break
            body = stream.read(length)
            return json.loads(body.decode("utf-8")), "lsp"
        return json.loads(stripped.decode("utf-8")), "jsonl"


def write_message(stream, payload, framing="jsonl"):
    encoded = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    if framing == "lsp":
        header = f"Content-Length: {len(encoded)}\r\n\r\n".encode("ascii")
        stream.write(header + encoded)
    else:
        stream.write(encoded + b"\n")
    stream.flush()


def serve(root, db_path, stdin=None, stdout=None):
    in_stream = stdin or sys.stdin.buffer
    out_stream = stdout or sys.stdout.buffer
    while True:
        try:
            msg, framing = read_message(in_stream)
        except json.JSONDecodeError as exc:
            write_message(
                out_stream,
                {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": f"Parse error: {exc}"}},
            )
            continue
        if msg is None:
            break
        reply = handle_request(root, db_path, msg)
        if reply is not None:
            write_message(out_stream, reply, framing=framing)


def main(argv=None):
    default_root = str(Path(__file__).resolve().parent.parent)
    parser = argparse.ArgumentParser(description="MCP stdio server for the Leverage code graph")
    parser.add_argument("--root", default=default_root, help="Repository root directory")
    parser.add_argument("--db", default=None, help="Path to SQLite graph file")
    args = parser.parse_args(argv)
    root = Path(args.root).resolve()
    db_path = Path(args.db) if args.db else (root / CG.DEFAULT_DB_REL)
    serve(root, db_path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
