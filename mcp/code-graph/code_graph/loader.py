"""Isolated-mode (`python3 -I`) safe loader for `mcp/code-graph/` internal modules.

Loads sibling modules strictly by absolute real path under private hashed keys in
`sys.modules` so:
  - untrusted directories are never added to `sys.path`,
  - concurrent/unrelated `sys.modules['code_graph']` entries are never clobbered,
  - distinct git worktrees get distinct module instances while sharing one
    process-wide SQLite lock registry.
"""

import hashlib
import importlib.util
import os
import sys

sys.dont_write_bytecode = True

_PKG_DIR = os.path.dirname(os.path.abspath(__file__))


def private_module_name(prefix, target_real):
    digest = hashlib.sha256(
        target_real.encode("utf-8", errors="surrogateescape")
    ).hexdigest()[:16]
    return f"_{prefix}_{digest}"


def private_cg_module_name(target_real):
    return private_module_name("leverage_code_graph_core", target_real)


def load_module_by_path(prefix, target_path):
    target_real = os.path.realpath(target_path)
    mod_name = private_module_name(prefix, target_real)
    existing = sys.modules.get(mod_name)
    if existing is not None:
        return existing
    spec = importlib.util.spec_from_file_location(mod_name, target_real)
    if spec is None or spec.loader is None:
        raise ImportError(f"Unable to load module spec from {target_real}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return sys.modules.setdefault(mod_name, mod)


def load_engine(pkg_dir=None):
    base = pkg_dir or _PKG_DIR
    return load_module_by_path("leverage_code_graph_core", os.path.join(base, "engine.py"))


def load_mcp_module(name, pkg_dir=None):
    base = pkg_dir or _PKG_DIR
    return load_module_by_path(
        f"leverage_code_graph_mcp_{name}",
        os.path.join(base, "mcp", f"{name}.py"),
    )
