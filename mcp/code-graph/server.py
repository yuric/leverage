#!/usr/bin/env python3
"""Read-only Model Context Protocol (MCP) stdio server for the Leverage code graph.

Exposes the local SQLite code and contract graph from `mcp/code-graph/` to
MCP-capable coding agents (Claude Code, OpenCode, Cursor, VS Code, Codex,
Antigravity, Gemini CLI).

Usage:
  python3 -I mcp/code-graph/server.py [--root DIR] [--db PATH]

Standard library and git only. Speaks MCP 2025-06-18 (with 2025-03-26 /
2024-11-05 fallback) JSON-RPC 2.0 over stdin/stdout (newline-delimited JSON
with Content-Length framing fallback).
"""

import sys

sys.dont_write_bytecode = True
import os  # noqa: E402

_RAW_HERE = os.path.dirname(os.path.abspath(__file__))
_HERE = os.path.dirname(os.path.realpath(__file__))
_STRIP_DIRS = {os.path.realpath(_RAW_HERE), os.path.realpath(_HERE)}
sys.path[:] = [
    p for p in sys.path if os.path.realpath(p or os.curdir) not in _STRIP_DIRS
]

import argparse  # noqa: E402
import hashlib  # noqa: E402
import importlib.util  # noqa: E402
from pathlib import Path  # noqa: E402

_PKG_DIR = os.path.join(_HERE, "code_graph")


def _load_loader():
    target_real = os.path.realpath(os.path.join(_PKG_DIR, "loader.py"))
    digest = hashlib.sha256(
        target_real.encode("utf-8", errors="surrogateescape")
    ).hexdigest()[:16]
    mod_name = f"_leverage_code_graph_loader_{digest}"
    existing = sys.modules.get(mod_name)
    if existing is not None:
        return existing
    spec = importlib.util.spec_from_file_location(mod_name, target_real)
    if spec is None or spec.loader is None:
        raise ImportError(f"Unable to load loader spec from {target_real}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return sys.modules.setdefault(mod_name, mod)


_LOADER = _load_loader()


def _private_cg_module_name(target_real):
    return _LOADER.private_cg_module_name(target_real)


def _load_code_graph():
    return _LOADER.load_engine(_PKG_DIR)


CG = _load_code_graph()
_TRANSPORT = _LOADER.load_mcp_module("transport", _PKG_DIR)
_TOOLS = _LOADER.load_mcp_module("tools", _PKG_DIR)
_RESOURCES = _LOADER.load_mcp_module("resources", _PKG_DIR)
_PROMPTS = _LOADER.load_mcp_module("prompts", _PKG_DIR)
_SERVER = _LOADER.load_mcp_module("server", _PKG_DIR)

# Re-export public protocol surface for tests and library callers
SERVER_INFO = _SERVER.SERVER_INFO
SUPPORTED_PROTOCOL_VERSIONS = _SERVER.SUPPORTED_PROTOCOL_VERSIONS
DEFAULT_PROTOCOL_VERSION = _SERVER.DEFAULT_PROTOCOL_VERSION
SERVER_INSTRUCTIONS = _SERVER.SERVER_INSTRUCTIONS

MAX_FRAME_BYTES = _TRANSPORT.MAX_FRAME_BYTES
MAX_HEADER_LINE_BYTES = _TRANSPORT.MAX_HEADER_LINE_BYTES
MAX_HEADER_LINES = _TRANSPORT.MAX_HEADER_LINES
MAX_JSON_DEPTH = _TRANSPORT.MAX_JSON_DEPTH
FrameError = _TRANSPORT.FrameError
_EOF = _TRANSPORT._EOF
read_message = _TRANSPORT.read_message
write_message = _TRANSPORT.write_message

MAX_ARG_STR_LEN = _TOOLS.MAX_ARG_STR_LEN
MAX_IMPACT_TARGETS = _TOOLS.MAX_IMPACT_TARGETS
InvalidToolParams = _TOOLS.InvalidToolParams
TOOLS = _TOOLS.TOOLS
TOOLS_BY_NAME = _TOOLS.TOOLS_BY_NAME

RESOURCES = _RESOURCES.RESOURCES
RESOURCE_TEMPLATES = _RESOURCES.RESOURCE_TEMPLATES
ResourceNotFoundError = _RESOURCES.ResourceNotFoundError
InvalidResourceParams = _RESOURCES.InvalidResourceParams

PROMPTS = _PROMPTS.PROMPTS
PROMPTS_BY_NAME = _PROMPTS.PROMPTS_BY_NAME
InvalidPromptParams = _PROMPTS.InvalidPromptParams


def validate_tool_arguments(name, arguments):
    return _TOOLS.validate_tool_arguments(name, arguments, max_search_terms=CG.MAX_SEARCH_TERMS)


def dispatch_tool(root, db_path, name, arguments, include_structured=True):
    return _TOOLS.dispatch_tool(
        CG, root, db_path, name, arguments, include_structured=include_structured
    )


def read_resource(root, db_path, uri):
    return _RESOURCES.read_resource(CG, root, db_path, uri)


def get_prompt(name, arguments=None):
    return _PROMPTS.get_prompt(name, arguments)


def handle_request(root, db_path, msg, protocol_version=None, session_state=None):
    return _SERVER.handle_request(
        CG,
        _TOOLS,
        _RESOURCES,
        _PROMPTS,
        root,
        db_path,
        msg,
        protocol_version=protocol_version,
        session_state=session_state,
    )


def serve(root, db_path, stdin=None, stdout=None, max_frame_bytes=MAX_FRAME_BYTES):
    session_state = {"protocol_version": DEFAULT_PROTOCOL_VERSION}
    _TRANSPORT.serve_loop(
        lambda msg: handle_request(root, db_path, msg, session_state=session_state),
        stdin=stdin,
        stdout=stdout,
        max_frame_bytes=max_frame_bytes,
    )


def main(argv=None):
    default_root = str(Path(__file__).resolve().parents[2])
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
