#!/usr/bin/env python3
"""Command-line interface for the Leverage local SQLite code and contract graph.

Usage:
  python3 -I mcp/code-graph/cli.py <command> [args...]

Standard library and git only.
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

import hashlib  # noqa: E402
import importlib.util  # noqa: E402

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


if __name__ == "__main__":
    sys.exit(_load_loader().load_engine(_PKG_DIR).main())
