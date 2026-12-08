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
import hashlib  # noqa: E402
import importlib.util  # noqa: E402
import json  # noqa: E402
import re  # noqa: E402
from pathlib import Path  # noqa: E402


def _private_cg_module_name(target_real):
    digest = hashlib.sha256(target_real.encode("utf-8", errors="surrogateescape")).hexdigest()[:16]
    return f"_leverage_code_graph_core_{digest}"


def _load_code_graph():
    target = os.path.join(_HERE, "code_graph.py")
    target_real = os.path.realpath(target)
    mod_name = _private_cg_module_name(target_real)
    existing = sys.modules.get(mod_name)
    if existing is not None:
        return existing
    spec = importlib.util.spec_from_file_location(mod_name, target)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return sys.modules.setdefault(mod_name, mod)


CG = _load_code_graph()

SERVER_INFO = {"name": "leverage-code-graph", "version": "1.0.0"}
DEFAULT_PROTOCOL_VERSION = "2025-03-26"

MAX_FRAME_BYTES = 1024 * 1024  # 1 MiB
MAX_HEADER_LINE_BYTES = 8192
MAX_HEADER_LINES = 64
MAX_JSON_DEPTH = 64
MAX_ARG_STR_LEN = 2048
MAX_IMPACT_TARGETS = 50
_EOF = object()
_DIGITS_RE = re.compile(rb"^[0-9]+$")
# RFC 9110 Section 5.6.2 field-name token grammar (1*tchar immediately followed by ':'; no whitespace before ':').
_LSP_HEADER_RE = re.compile(rb"^([!#$%&'*+\-.^_`|~0-9A-Za-z]+):")
# Detect malformed LSP header lines that place whitespace before ':' or omit ':'
# on the known `Content-Length` framing header so they fail fatally as LSP frames
# instead of falling through to recoverable JSONL parsing.
_MALFORMED_LSP_HEADER_RE = re.compile(rb"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+\s+:")
_MALFORMED_CL_NO_COLON_RE = re.compile(rb"^content-length(?![:A-Za-z-])", re.IGNORECASE)


class FrameError(Exception):
    def __init__(self, message, code=-32700, framing="jsonl", fatal=False):
        super().__init__(message)
        self.code = code
        self.framing = framing
        self.fatal = fatal


class InvalidToolParams(Exception):
    pass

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


TOOLS_BY_NAME = {tool["name"]: tool for tool in TOOLS}


def validate_tool_arguments(name, arguments):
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
        if len(distinct_terms) > CG.MAX_SEARCH_TERMS:
            raise InvalidToolParams(
                f"Argument 'query' exceeds maximum of {CG.MAX_SEARCH_TERMS} distinct terms "
                f"(got {len(distinct_terms)})"
            )

    return clean


def dispatch_tool(root, db_path, name, arguments):
    args = validate_tool_arguments(name, arguments)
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

    text = json.dumps(data, indent=2) if fmt == "json" else CG.format_text(cmd, data)
    is_err = bool(isinstance(data, dict) and data.get("found") is False and data.get("error"))
    return {"content": [{"type": "text", "text": text}], "isError": is_err}


def handle_request(root, db_path, msg):
    if not isinstance(msg, dict):
        return {
            "jsonrpc": "2.0",
            "id": None,
            "error": {"code": -32600, "message": "Invalid Request: expected JSON object"},
        }

    has_id = "id" in msg
    req_id = msg.get("id")
    if has_id and not (
        req_id is None
        or isinstance(req_id, str)
        or (isinstance(req_id, int) and not isinstance(req_id, bool))
    ):
        return {
            "jsonrpc": "2.0",
            "id": None,
            "error": {"code": -32600, "message": "Invalid Request: invalid id"},
        }

    if msg.get("jsonrpc") != "2.0":
        return {
            "jsonrpc": "2.0",
            "id": req_id if has_id else None,
            "error": {"code": -32600, "message": "Invalid Request: jsonrpc must be '2.0'"},
        }

    if has_id and req_id is None:
        return {
            "jsonrpc": "2.0",
            "id": None,
            "error": {"code": -32600, "message": "Invalid Request: id must not be null"},
        }

    method = msg.get("method")
    if not isinstance(method, str) or not method:
        return {
            "jsonrpc": "2.0",
            "id": req_id if has_id else None,
            "error": {"code": -32600, "message": "Invalid Request: method must be a non-empty string"},
        }

    # Notifications omit "id" and expect no reply.
    if not has_id:
        return None

    raw_params = msg.get("params")
    if raw_params is None:
        params = {}
    elif isinstance(raw_params, dict):
        params = raw_params
    else:
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32602, "message": "Invalid params: expected JSON object"},
        }

    if method == "initialize":
        proto = params.get("protocolVersion")
        if proto is not None:
            if not isinstance(proto, str) or not proto.strip() or len(proto) > 64:
                return {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "error": {
                        "code": -32602,
                        "message": "Invalid params: protocolVersion must be a non-empty string (<= 64 chars)",
                    },
                }
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "protocolVersion": proto or DEFAULT_PROTOCOL_VERSION,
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
        arguments = params.get("arguments")
        if arguments is not None and not isinstance(arguments, dict):
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32602, "message": "Invalid params: arguments must be a JSON object"},
            }
        try:
            result = dispatch_tool(root, db_path, tool_name, arguments)
            return {"jsonrpc": "2.0", "id": req_id, "result": result}
        except InvalidToolParams as exc:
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


def _check_json_depth(text, max_depth=MAX_JSON_DEPTH):
    depth = 0
    in_str = False
    escaped = False
    for ch in text:
        if in_str:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_str = False
            continue
        if ch == '"':
            in_str = True
        elif ch in "{[":
            depth += 1
            if depth > max_depth:
                raise RecursionError(f"JSON nesting depth exceeds {max_depth}")
        elif ch in "}]":
            if depth > 0:
                depth -= 1


def _loads_bounded(decoded, framing):
    try:
        _check_json_depth(decoded)
        return json.loads(decoded)
    except (ValueError, RecursionError) as exc:
        raise FrameError(f"Parse error: {exc}", code=-32700, framing=framing) from exc


def _read_exact(stream, length):
    buf = bytearray()
    while len(buf) < length:
        chunk = stream.read(length - len(buf))
        if not chunk:
            raise FrameError("Unexpected EOF reading Content-Length body", code=-32700, framing="lsp", fatal=True)
        buf.extend(chunk)
    return bytes(buf)


_CTRL_AND_SPACE = bytes(range(0x21)) + b"\x7f"


def _strip_single_eol(raw):
    if raw.endswith(b"\r\n"):
        return raw[:-2]
    if raw.endswith(b"\n"):
        return raw[:-1]
    return raw


def _parse_header_value(raw_val):
    """Trim HTTP OWS (SP/HTAB) only and reject invalid control bytes (RFC 9110 §5.5)."""
    val = raw_val.strip(b" \t")
    if any((b < 0x20 and b != 0x09) or b == 0x7F for b in val):
        raise FrameError("Malformed header line in frame", code=-32700, framing="lsp", fatal=True)
    return val


def _is_lsp_header_like(raw):
    return bool(
        _LSP_HEADER_RE.match(raw)
        or _MALFORMED_LSP_HEADER_RE.match(raw)
        or _MALFORMED_CL_NO_COLON_RE.match(raw)
    )


def read_message(stream, max_frame_bytes=MAX_FRAME_BYTES):
    """Read one JSON-RPC message (newline-delimited JSON or Content-Length framed)."""
    while True:
        line = stream.readline(max_frame_bytes + 1)
        if not line:
            return _EOF, "jsonl"
        if len(line) > max_frame_bytes:
            lead = line.lstrip(_CTRL_AND_SPACE)
            is_lsp_hdr = _is_lsp_header_like(lead)
            raise FrameError(
                f"Frame exceeds maximum size ({max_frame_bytes} bytes)",
                code=-32700,
                framing="lsp" if is_lsp_hdr else "jsonl",
                fatal=True,
            )
        line_no_eol = _strip_single_eol(line)
        stripped = line.strip()
        if not stripped:
            continue

        first_hdr = _LSP_HEADER_RE.match(line_no_eol)
        if not first_hdr:
            if _MALFORMED_LSP_HEADER_RE.match(line_no_eol) or _MALFORMED_CL_NO_COLON_RE.match(line_no_eol):
                raise FrameError("Malformed header line in frame", code=-32700, framing="lsp", fatal=True)
            lead_stripped = line_no_eol.lstrip(_CTRL_AND_SPACE)
            if line_no_eol and (line_no_eol[0] <= 0x20 or line_no_eol[0] == 0x7F) and _is_lsp_header_like(lead_stripped):
                raise FrameError("Malformed header line in frame", code=-32700, framing="lsp", fatal=True)

        if first_hdr:
            if len(line) > MAX_HEADER_LINE_BYTES:
                raise FrameError("Header line exceeds maximum size", code=-32700, framing="lsp", fatal=True)
            headers = [(first_hdr.group(1).lower(), _parse_header_value(line_no_eol[first_hdr.end():]))]
            for _ in range(MAX_HEADER_LINES):
                hdr = stream.readline(MAX_HEADER_LINE_BYTES + 1)
                if not hdr:
                    raise FrameError("Unexpected EOF in frame headers", code=-32700, framing="lsp", fatal=True)
                if len(hdr) > MAX_HEADER_LINE_BYTES:
                    raise FrameError("Header line exceeds maximum size", code=-32700, framing="lsp", fatal=True)
                if hdr in (b"\r\n", b"\n"):
                    break
                hdr_stripped = _strip_single_eol(hdr)
                hdr_match = _LSP_HEADER_RE.match(hdr_stripped)
                if not hdr_match:
                    raise FrameError("Malformed header line in frame", code=-32700, framing="lsp", fatal=True)
                headers.append((hdr_match.group(1).lower(), _parse_header_value(hdr_stripped[hdr_match.end():])))
            else:
                raise FrameError("Too many headers in frame", code=-32600, framing="lsp", fatal=True)

            length = None
            for field_name, field_value in headers:
                if field_name == b"content-length":
                    if not _DIGITS_RE.fullmatch(field_value):
                        raise FrameError("Invalid Content-Length header", code=-32700, framing="lsp", fatal=True)
                    trimmed_digits = field_value.lstrip(b"0") or b"0"
                    if len(trimmed_digits) > 20:
                        raise FrameError("Invalid Content-Length header", code=-32700, framing="lsp", fatal=True)
                    try:
                        parsed_len = int(trimmed_digits.decode("ascii"))
                    except ValueError as exc:
                        raise FrameError("Invalid Content-Length header", code=-32700, framing="lsp", fatal=True) from exc
                    if length is not None and length != parsed_len:
                        raise FrameError("Conflicting Content-Length headers", code=-32600, framing="lsp", fatal=True)
                    length = parsed_len

            if length is None:
                raise FrameError("Missing Content-Length header", code=-32700, framing="lsp", fatal=True)
            if length > max_frame_bytes:
                raise FrameError(
                    f"Content-Length {length} exceeds maximum frame size ({max_frame_bytes} bytes)",
                    code=-32600,
                    framing="lsp",
                    fatal=True,
                )

            body = _read_exact(stream, length)
            try:
                decoded = body.decode("utf-8")
            except UnicodeDecodeError as exc:
                raise FrameError(f"Invalid UTF-8 in frame body: {exc}", code=-32700, framing="lsp") from exc
            return _loads_bounded(decoded, "lsp"), "lsp"

        try:
            decoded = stripped.decode("utf-8")
        except UnicodeDecodeError as exc:
            raise FrameError(f"Invalid UTF-8 in frame: {exc}", code=-32700, framing="jsonl") from exc
        return _loads_bounded(decoded, "jsonl"), "jsonl"


def write_message(stream, payload, framing="jsonl"):
    encoded = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    if framing == "lsp":
        header = f"Content-Length: {len(encoded)}\r\n\r\n".encode("ascii")
        stream.write(header + encoded)
    else:
        stream.write(encoded + b"\n")
    stream.flush()


def serve(root, db_path, stdin=None, stdout=None, max_frame_bytes=MAX_FRAME_BYTES):
    in_stream = stdin or sys.stdin.buffer
    out_stream = stdout or sys.stdout.buffer
    while True:
        try:
            msg, framing = read_message(in_stream, max_frame_bytes=max_frame_bytes)
        except FrameError as exc:
            write_message(
                out_stream,
                {"jsonrpc": "2.0", "id": None, "error": {"code": exc.code, "message": str(exc)}},
                framing=exc.framing,
            )
            if exc.fatal:
                break
            continue
        if msg is _EOF:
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
    root = Path(args.root)
    db_path = Path(args.db) if args.db else (root / CG.DEFAULT_DB_REL)
    try:
        CG._check_raw_path_no_symlinks(root)
        CG._check_raw_path_no_symlinks(db_path)
    except ValueError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 2
    serve(root, db_path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
