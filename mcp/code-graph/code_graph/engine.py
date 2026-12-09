#!/usr/bin/env python3
"""Build and query a local SQLite code and contract graph of Leverage.

Maps files, code units, allowed dependency directions, Ruby/Swift/Python/Shell/JS
symbols, PostgreSQL tables and foreign keys, API contract operations/commands/
events/hooks/holds/jobs/providers/harnesses, HTTP routes, transition entries,
PRD requirements (FR-/NFR-/HA-), architecture rules (AR-), ADRs, and test links.

Derived index lives in gitignored `.code-graph/graph.sqlite` and refreshes
automatically when tracked files change.

Usage:
  python3 -I mcp/code-graph/cli.py build [--force]
  python3 -I mcp/code-graph/cli.py status [--json]
  python3 -I mcp/code-graph/cli.py summary [--json]
  python3 -I mcp/code-graph/cli.py search <query> [--kind KIND] [--unit UNIT] [--limit N] [--json]
  python3 -I mcp/code-graph/cli.py inspect <target> [--json]
  python3 -I mcp/code-graph/cli.py neighbors <target> [--depth N] [--direction both|in|out] [--edge-kind KIND] [--json]
  python3 -I mcp/code-graph/cli.py impact <target> [--depth N] [--json]
  python3 -I mcp/code-graph/cli.py changed-impact [--base REV] [--depth N] [--json]
  python3 -I mcp/code-graph/cli.py trace-op <operation_id_or_path> [--json]
  python3 -I mcp/code-graph/cli.py trace-req <FR-xxx|NFR-xxx|HA-xx> [--json]
  python3 -I mcp/code-graph/cli.py trace-event <event.type> [--json]
  python3 -I mcp/code-graph/cli.py trace-table <table_name> [--json]
  python3 -I mcp/code-graph/cli.py path <source> <target> [--max-depth N] [--json]
  python3 -I mcp/code-graph/cli.py unit-deps [--unit UNIT] [--json]

Standard library and git only.
"""

import sys

sys.dont_write_bytecode = True
import os  # noqa: E402

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:] = [
    p for p in sys.path if os.path.realpath(p or os.curdir) != os.path.realpath(_HERE)
]

import argparse  # noqa: E402
import ast  # noqa: E402
import atexit  # noqa: E402
import collections  # noqa: E402
import contextlib  # noqa: E402
import datetime  # noqa: E402
import errno  # noqa: E402
import gc  # noqa: E402
import hashlib  # noqa: E402
import json  # noqa: E402
import posixpath  # noqa: E402
import re  # noqa: E402
import secrets  # noqa: E402
import shutil  # noqa: E402
import sqlite3  # noqa: E402
import stat  # noqa: E402
import subprocess  # noqa: E402
import tempfile  # noqa: E402
import threading  # noqa: E402
import types  # noqa: E402
import urllib.parse  # noqa: E402
import weakref  # noqa: E402
from pathlib import Path, PurePosixPath  # noqa: E402

try:
    import fcntl  # noqa: E402
except ImportError:  # pragma: no cover
    fcntl = None

SCHEMA_VERSION = "4"
GRAPH_MAGIC = "leverage-code-graph"
GRAPH_APP_ID = 0x4C564347  # ASCII "LVCG" stored in SQLite header bytes [68:72]
GRAPH_APP_ID_BYTES = b"LVCG"
KNOWN_GRAPH_TABLES = frozenset({"meta", "files", "nodes", "edges", "nodes_fts"})
REQUIRED_TABLE_COLUMNS = {
    "meta": frozenset({"key", "value"}),
    "files": frozenset({"path", "language", "unit", "role", "mtime_ns", "size", "line_count"}),
    "nodes": frozenset({
        "id", "kind", "name", "qualified_name", "file",
        "line", "end_line", "unit", "summary", "metadata_json",
    }),
    "edges": frozenset({
        "src", "dst", "kind", "discriminator", "file", "line", "metadata_json",
    }),
}
REQUIRED_FTS_COLUMNS = frozenset({
    "id", "name", "qualified_name", "summary", "file", "kind", "unit",
})
NON_UTF8_PATH_PREFIX = "non-utf8://"
MAX_TEXT_FILE_BYTES = 2_500_000
MAX_OPEN_DIR_FDS = 64
MAX_SEARCH_TERMS = 32
SQLITE_TIMEOUT_SEC = 30.0
SQLITE_BUSY_TIMEOUT_MS = 30000
DEFAULT_DB_REL = ".code-graph/graph.sqlite"

_FD_EXHAUSTION_ERRNOS = frozenset({errno.EMFILE, errno.ENFILE})
_BENIGN_READ_ERRNOS = frozenset({errno.ENOENT, errno.ELOOP, errno.EISDIR, errno.ENOTDIR})
_BENIGN_OPEN_ERRNOS = frozenset(
    {
        errno.ENOENT,
        errno.ELOOP,
        errno.EISDIR,
        errno.ENOTDIR,
        getattr(errno, "ENXIO", errno.ENOENT),
        getattr(errno, "EOPNOTSUPP", errno.ENOENT),
    }
)
_SQLITE_LOCK_CODES = frozenset({5, 6})  # SQLITE_BUSY, SQLITE_LOCKED
_SQLITE_CORRUPT_CODES = frozenset({11, 26})  # SQLITE_CORRUPT, SQLITE_NOTADB

DbInspection = collections.namedtuple(
    "DbInspection", ("status", "meta", "schema_ok", "journal_mode", "error", "inode"), defaults=(None,)
)


class ForeignDatabaseError(ValueError):
    """Existing SQLite file is empty, non-code-graph, or schema-incompatible."""


class LockedDatabaseError(ValueError):
    """Existing SQLite file is busy or locked by another connection."""


class CorruptDatabaseError(ValueError):
    """Existing SQLite file triggered an explicit SQLite corruption error."""


class SearchTermLimitError(ValueError):
    """Search query exceeded MAX_SEARCH_TERMS distinct terms."""


# Process-wide singleton registry stored in sys.modules via atomic setdefault so
# concurrent or repeated module loads (embedded MCP + direct callers) always share
# one lock/inode/deferred-close table.
_SQLITE_REGISTRY_MODULE_NAME = "_leverage_code_graph_sqlite_registry"


def _get_or_create_sqlite_registry():
    existing = sys.modules.get(_SQLITE_REGISTRY_MODULE_NAME)
    if existing is not None:
        return existing
    candidate = types.ModuleType(_SQLITE_REGISTRY_MODULE_NAME)
    candidate.lock = threading.Lock()
    candidate.active_db_path_counts = collections.Counter()
    candidate.active_db_inode_counts = collections.Counter()
    candidate.active_states = {}
    candidate.deferred_close_fds = collections.defaultdict(list)
    candidate.pending_gc_releases = collections.deque()
    candidate.gc_in_progress = 0
    winner = sys.modules.setdefault(_SQLITE_REGISTRY_MODULE_NAME, candidate)
    if winner is candidate:
        def _on_gc_event(phase, _info):
            if phase == "start":
                winner.gc_in_progress += 1
            elif phase == "stop" and winner.gc_in_progress > 0:
                winner.gc_in_progress -= 1

        gc.callbacks.append(_on_gc_event)

        def _flush_deferred_close_fds_all():
            with winner.lock:
                fds = [fd for fd_list in winner.deferred_close_fds.values() for fd in fd_list]
                winner.deferred_close_fds.clear()
                for fd in fds:
                    try:
                        os.close(fd)
                    except OSError:
                        pass

        atexit.register(_flush_deferred_close_fds_all)
    return winner


_SQLITE_REGISTRY = _get_or_create_sqlite_registry()
_SQLITE_REGISTRY_LOCK = _SQLITE_REGISTRY.lock
_ACTIVE_DB_PATH_COUNTS = _SQLITE_REGISTRY.active_db_path_counts
_ACTIVE_DB_INODE_COUNTS = _SQLITE_REGISTRY.active_db_inode_counts
_ACTIVE_TRACKING_STATES = _SQLITE_REGISTRY.active_states
_DEFERRED_CLOSE_FDS = _SQLITE_REGISTRY.deferred_close_fds
_PENDING_GC_RELEASES = _SQLITE_REGISTRY.pending_gc_releases

A = re.ASCII
CODE_SPAN = re.compile(r"`([^`]+)`")
UNIT_NAME = re.compile(r"^[A-Za-z_]\w*$", A)
REQ_ID_RE = re.compile(r"\b(?:FR|NFR)-\d{3}\b|\bHA-\d{2,3}\b")
AR_ID_RE = re.compile(r"\bAR-\d{3}\b")
ADR_REF_RE = re.compile(r"\bADR[\s_-]?0*(\d{1,4})\b", re.IGNORECASE)
ADR_FILE_RE = re.compile(r"^docs/adr/(\d{4})-([a-z0-9-]+)\.md$")
MD_LINK_RE = re.compile(r"\[[^\]]*\]\(([^)\s#]+)(?:#[^)]*)?\)")
REPO_PATH_RE = re.compile(
    r"(?:api|accounts|hosting|infra|mac|scripts|docs|evals|marketing-page)/[A-Za-z0-9._/-]+\.[A-Za-z0-9]+"
)

# Ruby patterns
RUBY_MODULE_RE = re.compile(r"^(\s*)module\s+([A-Z][A-Za-z0-9_:]*)\b")
RUBY_CLASS_RE = re.compile(
    r"^(\s*)class\s+([A-Z][A-Za-z0-9_:]*)(?:\s*<\s*([A-Z][A-Za-z0-9_:]*))?\b"
)
RUBY_SINGLETON_CLASS_RE = re.compile(r"^(\s*)class\s*<<\s*self\b")
RUBY_ONELINE_END_RE = re.compile(r";\s*end(?:\s*(?:#.*)?)?$")
RUBY_DEF_RE = re.compile(r"^(\s*)def\s+(self\.)?([A-Za-z_][A-Za-z0-9_]*[!?=]?)(?=\s|\(|;|#|$)")
RUBY_MIXIN_RE = re.compile(r"^\s*(include|extend|prepend)\s+([A-Z][A-Za-z0-9_:]*)\b")
RUBY_LOAD_RE = re.compile(
    r"""(?:^|;)\s*(require_relative|require|load|autoload\s*\(?\s*:\w+\s*,)"""
    r"""\s*\(?\s*(["'])([^"']+)\2""",
    A,
)
RUBY_TABLE_NAME_RE = re.compile(r"""^\s*self\.table_name\s*=\s*["']([a-z_][a-z0-9_]*)["']""")
RUBY_ASSOC_RE = re.compile(r"""^\s*(belongs_to|has_many|has_one)\s+:([a-z_][a-z0-9_]*)""")
RUBY_RUN_OP_RE = re.compile(r"""\brun\(\s*["']([a-z0-9_]+)["']\s*,\s*["']([a-z0-9_]+)["']""")
RUBY_QUALIFIED_CONST_RE = re.compile(r"\b((?:Leverage|Hosting|V1)(?:::[A-Z][A-Za-z0-9_]*)+)\b")
RUBY_EVENT_STR_RE = re.compile(r"""["']([a-z][a-z0-9_]*\.[a-z][a-z0-9_]*)["']""")
RUBY_WORD_ARRAY_RE = re.compile(
    r"%[wW](?:\[([^\]]*)\]|\(([^)]*)\)|\{([^}]*)\}|<([^>]*)>|\|([^|]*)\||/([^/]*)/)",
    re.DOTALL,
)

# Swift patterns
SWIFT_STRING_RE = re.compile(r'(#*)("""|")')
SWIFT_ENUM_CASE_RE = re.compile(r"(?<![A-Za-z0-9_)\]])\.([a-z][A-Za-z0-9]{2,})\b")
SWIFT_IMPORT_RE = re.compile(
    r"^\s*(?:@\w+(?:\([^)]*\))?\s*)*"
    r"(?:(?:public|package|internal|fileprivate|private|open)\s+)?"
    r"import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?"
    r"([A-Za-z_]\w*)",
    A,
)
SWIFT_TYPE_RE = re.compile(
    r"^\s*(?:@\w+(?:\([^)]*\))?\s*)*"
    r"(?:(?:public|package|internal|fileprivate|private|open|final|indirect|nonisolated)\s+)*"
    r"(struct|class|actor|enum|protocol|extension)\s+"
    r"([A-Za-z_][A-Za-z0-9_.]*)"
    r"(?:<[^>{]+>)?"
    r"(?:\s*:\s*((?:(?!\bwhere\b)[^{])+))?"
)
SWIFT_FUNC_RE = re.compile(
    r"^\s*(?:@\w+(?:\([^)]*\))?\s*)*"
    r"(?:(?:public|package|internal|fileprivate|private|open|static|class|mutating|nonmutating|override|final|nonisolated)\s+)*"
    r"func\s+([A-Za-z_][A-Za-z0-9_]*)"
)
SWIFT_TRANSPORT_OP_RE = re.compile(
    r"\b(?:command|read|request|operation)\s*\(\s*\.([a-z][A-Za-z0-9]*)\b"
)
SWIFT_DOT_OP_RE = re.compile(r"\.([a-z][A-Za-z0-9]{2,})\b")

# Shell / JS patterns
SH_FUNC_RE = re.compile(r"^\s*(?:function\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*\)\s*\{")
JS_FUNC_RE = re.compile(r"^\s*(?:export\s+)?(?:async\s+)?function\s+([A-Za-z_$][A-Za-z0-9_$]*)")
JS_CLASS_RE = re.compile(r"^\s*(?:export\s+)?class\s+([A-Za-z_$][A-Za-z0-9_$]*)")
JS_IMPORT_RE = re.compile(r"""(?:(?:^|;)\s*import|from|(?:require|import)\s*\()\s*["']([^"']+)["']""")

# SQL patterns
SQL_CREATE_TABLE_RE = re.compile(r"^CREATE TABLE\s+(?:public\.)?([a-z_][a-z0-9_]*)\s*\(", re.IGNORECASE)
SQL_ALTER_TABLE_RE = re.compile(r"^ALTER TABLE(?:\s+ONLY)?\s+(?:public\.)?([a-z_][a-z0-9_]*)\s*$", re.IGNORECASE)
SQL_FK_RE = re.compile(
    r"FOREIGN KEY\s*\(([^)]+)\)\s+REFERENCES\s+(?:public\.)?([a-z_][a-z0-9_]*)\s*\(([^)]+)\)",
    re.IGNORECASE,
)
SCHEMA_RB_TABLE_RE = re.compile(r"""^\s*create_table\s+["']([a-z_][a-z0-9_]*)["']""")
SCHEMA_RB_FK_RE = re.compile(r"""^\s*add_foreign_key\s+["']([a-z_][a-z0-9_]*)["']\s*,\s*["']([a-z_][a-z0-9_]*)["']""")

DB_SCHEMA_STATEMENTS = (
    """CREATE TABLE meta (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
    )""",
    """CREATE TABLE files (
        path TEXT PRIMARY KEY,
        language TEXT NOT NULL,
        unit TEXT NOT NULL,
        role TEXT NOT NULL,
        mtime_ns INTEGER NOT NULL,
        size INTEGER NOT NULL,
        line_count INTEGER NOT NULL
    )""",
    """CREATE TABLE nodes (
        id TEXT PRIMARY KEY,
        kind TEXT NOT NULL,
        name TEXT NOT NULL,
        qualified_name TEXT NOT NULL,
        file TEXT,
        line INTEGER,
        end_line INTEGER,
        unit TEXT,
        summary TEXT,
        metadata_json TEXT NOT NULL DEFAULT '{}'
    )""",
    """CREATE TABLE edges (
        src TEXT NOT NULL,
        dst TEXT NOT NULL,
        kind TEXT NOT NULL,
        discriminator TEXT NOT NULL DEFAULT '',
        file TEXT,
        line INTEGER,
        metadata_json TEXT NOT NULL DEFAULT '{}',
        PRIMARY KEY (src, dst, kind, discriminator)
    )""",
    "CREATE INDEX idx_nodes_kind ON nodes(kind)",
    "CREATE INDEX idx_nodes_name ON nodes(name)",
    "CREATE INDEX idx_nodes_qname ON nodes(qualified_name)",
    "CREATE INDEX idx_nodes_file ON nodes(file)",
    "CREATE INDEX idx_nodes_unit ON nodes(unit)",
    "CREATE INDEX idx_edges_src ON edges(src)",
    "CREATE INDEX idx_edges_dst ON edges(dst)",
    "CREATE INDEX idx_edges_kind ON edges(kind)",
    "CREATE INDEX idx_edges_file ON edges(file)",
)

DB_SCHEMA_SQL = ";\n".join(DB_SCHEMA_STATEMENTS) + ";"

FTS_SCHEMA_SQL = """CREATE VIRTUAL TABLE nodes_fts USING fts5(
    id UNINDEXED,
    name,
    qualified_name,
    summary,
    file,
    kind UNINDEXED,
    unit UNINDEXED
)"""


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def snake_to_camel(value):
    parts = [p for p in value.split("_") if p]
    if not parts:
        return value
    return parts[0] + "".join(p[:1].upper() + p[1:] for p in parts[1:])


def snake_to_pascal(value):
    return "".join(p[:1].upper() + p[1:] for p in value.split("_") if p)


IRREGULAR_SINGULARS = {
    "criteria": "criterion",
    "evidence": "evidence",
}
IRREGULAR_PLURALS = {v: k for k, v in IRREGULAR_SINGULARS.items()}


def singularize_simple(table):
    if table in IRREGULAR_SINGULARS:
        return IRREGULAR_SINGULARS[table]
    if table.endswith("ies") and len(table) > 3:
        return table[:-3] + "y"
    if table.endswith("ses") and len(table) > 3:
        return table[:-2]
    if table.endswith("s") and not table.endswith("ss") and len(table) > 1:
        return table[:-1]
    return table


def pluralize_simple(word):
    if word in IRREGULAR_PLURALS:
        return IRREGULAR_PLURALS[word]
    if word.endswith("y") and len(word) > 1 and word[-2] not in "aeiou":
        return word[:-1] + "ies"
    if word.endswith(("s", "x", "z", "ch", "sh")):
        return word + "es"
    return word + "s"


def event_to_swift_case(event_type):
    return snake_to_camel(event_type.replace(".", "_"))


def _strip_non_utf8_prefix(rel_path):
    if isinstance(rel_path, str) and rel_path.startswith(NON_UTF8_PATH_PREFIX):
        return rel_path[len(NON_UTF8_PATH_PREFIX):]
    return rel_path


def detect_language(rel_path):
    p = PurePosixPath(_strip_non_utf8_prefix(rel_path))
    ext = p.suffix.lower()
    if ext in (".rb", ".rake", ".ru", ".gemspec") or p.name in ("Gemfile", "Rakefile"):
        return "ruby"
    if ext == ".swift":
        return "swift"
    if ext == ".py":
        return "python"
    if ext == ".sh":
        return "shell"
    if ext in (".js", ".mjs", ".cjs"):
        return "javascript"
    if ext in (".json", ".jsonl"):
        return "json"
    if ext in (".md", ".markdown"):
        return "markdown"
    if ext in (".yml", ".yaml"):
        return "yaml"
    if ext == ".sql":
        return "sql"
    if ext in (".erb", ".html", ".css"):
        return ext.lstrip(".")
    return ext.lstrip(".") or "other"


def detect_role(rel_path):
    norm_path = _strip_non_utf8_prefix(rel_path)
    if norm_path.startswith("api/contract/"):
        return "contract"
    if norm_path.startswith("docs/adr/"):
        return "adr"
    if norm_path.startswith("docs/"):
        return "doc"
    if norm_path.startswith("infra/"):
        return "test" if "test_" in PurePosixPath(norm_path).name else "infra"
    if norm_path.startswith("evals/"):
        return "eval"
    if norm_path.startswith(".github/"):
        return "ci"
    if (
        norm_path.startswith((".agents/", ".cursor/", ".vscode/"))
        or norm_path in ("AGENTS.md", "CLAUDE.md", ".mcp.json", "opencode.json")
    ):
        return "agent"
    if norm_path in ("api/db/structure.sql", "accounts/db/schema.rb") or "/db/migrate/" in norm_path:
        return "schema"
    name = PurePosixPath(norm_path).name
    if (
        "/test/" in norm_path
        or "/tests/" in norm_path
        or "/Tests/" in norm_path
        or name.endswith("_test.rb")
        or name.endswith("Tests.swift")
        or name.startswith("test_")
        or ".test." in name
    ):
        return "test"
    if norm_path.startswith("mcp/"):
        return "doc" if name.endswith(".md") else "mcp"
    if norm_path.startswith("scripts/"):
        return "script"
    if norm_path.startswith("marketing-page/"):
        return "web"
    return "source"


def is_text_indexable(language):
    return language in {
        "ruby", "swift", "python", "shell", "javascript",
        "json", "markdown", "yaml", "sql", "erb", "html", "css",
    }


def _format_non_utf8_path(raw_bytes):
    """Losslessly represent a non-UTF-8 byte path as an injective canonical key.

    Prefixing with `non-utf8://` guarantees zero collisions against valid UTF-8
    Git tracked paths (which never contain empty `//` segments), while
    `quote_from_bytes` guarantees bijective round-tripping via `_decode_repo_rel_path`.
    """
    return NON_UTF8_PATH_PREFIX + urllib.parse.quote_from_bytes(raw_bytes, safe="/._-")


def _encode_git_path(raw_bytes):
    """Encode raw Git NUL-delimited path bytes into a lossless, injective UTF-8 key."""
    try:
        return raw_bytes.decode("utf-8")
    except UnicodeDecodeError:
        return _format_non_utf8_path(raw_bytes)


def _decode_repo_rel_path(rel_path):
    """Decode a canonical graph relative path key back to exact POSIX path bytes."""
    if not isinstance(rel_path, str) or not rel_path:
        return None
    if rel_path.startswith(NON_UTF8_PATH_PREFIX):
        return urllib.parse.unquote_to_bytes(rel_path[len(NON_UTF8_PATH_PREFIX):])
    try:
        return rel_path.encode("utf-8")
    except UnicodeEncodeError:
        return None


def _resolve_rel_graph_path(base_rel_key, target_rel):
    """Resolve a POSIX relative target against a canonical graph path key using raw bytes."""
    raw_base = _decode_repo_rel_path(base_rel_key)
    if not raw_base:
        return None
    if isinstance(target_rel, bytes):
        target_bytes = target_rel
    elif isinstance(target_rel, str):
        try:
            target_bytes = target_rel.encode("utf-8")
        except UnicodeEncodeError:
            return None
    else:
        return None
    if not target_bytes or b"\x00" in target_bytes:
        return None
    parent_bytes = posixpath.dirname(raw_base)
    joined = posixpath.join(parent_bytes, target_bytes) if parent_bytes else target_bytes
    normed = posixpath.normpath(joined)
    if not normed or normed in (b".", b"..") or normed.startswith((b"/", b"../")):
        return None
    return _encode_git_path(normed)


def _sibling_graph_path(rel_key, transform_name_bytes):
    """Transform the basename bytes of a canonical graph path key and encode once."""
    raw = _decode_repo_rel_path(rel_key)
    if not raw:
        return None
    parent_bytes, name_bytes = posixpath.split(raw)
    new_name = transform_name_bytes(name_bytes)
    if not new_name or b"/" in new_name or b"\x00" in new_name:
        return None
    new_raw = posixpath.join(parent_bytes, new_name) if parent_bytes else new_name
    return _encode_git_path(new_raw)


def _parse_git_z_paths(stdout_bytes):
    """Split NUL-delimited Git path bytes into lossless injective UTF-8 path keys."""
    paths = []
    for raw in stdout_bytes.split(b"\x00"):
        if not raw:
            continue
        paths.append(_encode_git_path(raw))
    return paths


def _parse_git_z_name_status(stdout_bytes):
    """Parse `git diff --name-status -z` output into `(changed, deleted, typechanged, added)`."""
    tokens = stdout_bytes.split(b"\x00")
    changed = set()
    deleted = set()
    typechanged = set()
    added = set()
    idx = 0
    n = len(tokens)
    while idx < n:
        status_raw = tokens[idx]
        idx += 1
        if not status_raw:
            continue
        code = status_raw[:1]
        if code in (b"R", b"C"):
            if idx + 1 >= n:
                break
            old_raw = tokens[idx]
            new_raw = tokens[idx + 1]
            idx += 2
            if new_raw:
                new_key = _encode_git_path(new_raw)
                changed.add(new_key)
                added.add(new_key)
            if code == b"R" and old_raw:
                old_key = _encode_git_path(old_raw)
                changed.add(old_key)
                deleted.add(old_key)
        else:
            if idx >= n:
                break
            path_raw = tokens[idx]
            idx += 1
            if not path_raw:
                continue
            path_key = _encode_git_path(path_raw)
            changed.add(path_key)
            if code == b"D":
                deleted.add(path_key)
            elif code == b"T":
                typechanged.add(path_key)
            elif code == b"A":
                added.add(path_key)
    return changed, deleted, typechanged, added


_FCHDIR_GIT_STUB = (
    "import os, sys\n"
    "fd = int(sys.argv[1])\n"
    "git_exe = sys.argv[2]\n"
    "os.fchdir(fd)\n"
    "os.close(fd)\n"
    "os.execv(git_exe, [git_exe, *sys.argv[3:]])\n"
)


_GIT_ENV_STRIP_EXACT = frozenset({
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_COMMON_DIR",
    "GIT_NAMESPACE",
    "GIT_SUPER_PREFIX",
    "GIT_PREFIX",
    "GIT_GRAFT_FILE",
    "GIT_REPLACE_REF_BASE",
    "GIT_NO_REPLACE_OBJECTS",
    "GIT_SHALLOW_FILE",
    "GIT_CONFIG_GLOBAL",
    "GIT_CONFIG_SYSTEM",
    "GIT_CONFIG_NOSYSTEM",
    "GIT_CONFIG_PARAMETERS",
    "GIT_CONFIG_COUNT",
})


def _sanitized_git_env():
    """Return a copy of the environment with Git repo-selection overrides stripped."""
    return {
        k: v
        for k, v in os.environ.items()
        if k not in _GIT_ENV_STRIP_EXACT
        and not k.startswith(("GIT_CONFIG_KEY_", "GIT_CONFIG_VALUE_"))
    }


def _resolve_git_executable(git_env):
    """Resolve `git` to an absolute executable path from absolute PATH entries only."""
    raw_path = git_env.get("PATH")
    if raw_path is None:
        raw_path = os.defpath
    abs_entries = [p for p in raw_path.split(os.pathsep) if p and os.path.isabs(p)]
    git_path = shutil.which("git", path=os.pathsep.join(abs_entries)) if abs_entries else None
    if not git_path:
        raise FileNotFoundError("git executable not found in absolute PATH directories")
    return os.path.abspath(git_path)


def _run_git(root, git_args, root_fd=None, check=False):
    """Run git anchored directly to a pinned root directory descriptor."""
    git_env = _sanitized_git_env()
    git_exe = _resolve_git_executable(git_env)
    if not hasattr(os, "fchdir"):
        return subprocess.run(
            [git_exe, "-C", str(root), *git_args],
            capture_output=True,
            check=check,
            env=git_env,
        )
    owns_fd = root_fd is None
    if owns_fd:
        try:
            root_fd = _open_root_dir_fd(root)
        except OSError as exc:
            raise ValueError(f"Unable to open repository root directory {root}: {exc}") from exc
    try:
        return subprocess.run(
            [sys.executable, "-I", "-c", _FCHDIR_GIT_STUB, str(root_fd), git_exe, *git_args],
            pass_fds=(root_fd,),
            capture_output=True,
            check=check,
            env=git_env,
        )
    finally:
        if owns_fd:
            try:
                os.close(root_fd)
            except OSError:
                pass


def _parse_git_z_regular_entries(stdout_bytes):
    """Parse NUL-delimited `git ls-files -s -z` or `git ls-tree -r -z` output into regular
    blob (`100644`/`100755`) canonical repo paths, excluding symlinks (`120000`) and gitlinks."""
    regular = set()
    for entry in stdout_bytes.split(b"\x00"):
        if not entry or b"\t" not in entry:
            continue
        header, raw_path = entry.split(b"\t", 1)
        parts = header.split(b" ")
        if parts and parts[0] in (b"100644", b"100755") and raw_path:
            regular.add(_encode_git_path(raw_path))
    return regular


def git_tracked_files(root, root_fd=None):
    proc = _run_git(root, ["ls-files", "-s", "-z"], root_fd=root_fd, check=True)
    return sorted(_parse_git_z_regular_entries(proc.stdout))


def git_head_sha(root, root_fd=None):
    proc = _run_git(root, ["rev-parse", "HEAD"], root_fd=root_fd, check=False)
    if proc.returncode != 0:
        return "unknown"
    return proc.stdout.decode("utf-8").strip()


if hasattr(os, "O_SEARCH"):
    _TRAVERSE_DIR_FLAGS = os.O_SEARCH | getattr(os, "O_DIRECTORY", 0)
elif hasattr(os, "O_PATH"):
    _TRAVERSE_DIR_FLAGS = os.O_PATH | getattr(os, "O_DIRECTORY", 0)
elif sys.platform == "darwin":
    _TRAVERSE_DIR_FLAGS = 0x40000000 | getattr(os, "O_DIRECTORY", 0)
else:
    _TRAVERSE_DIR_FLAGS = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0)


def _open_root_dir_fd(repo_root):
    """Open the repository root directory by walking each component with O_NOFOLLOW.

    Walks from `/` (prepending cwd parts for relative paths) segment-by-segment
    via `os.open(..., dir_fd=cur_fd)` using search-only descriptors (`O_SEARCH` /
    `O_PATH` where supported) for intermediate ancestors and `O_RDONLY | O_DIRECTORY`
    for the final repository root, with `O_NOFOLLOW` on every non-root-alias segment
    (allowing only macOS OS root aliases `/tmp`, `/var`, `/etc`), closing any
    TOCTOU window where an ancestor directory is swapped to a symlink.
    """
    p = Path(os.fspath(repo_root))
    raw_parts = p.parts if p.is_absolute() else (Path.cwd().parts + p.parts)
    if not raw_parts:
        raise OSError(errno.ENOENT, f"Empty repository root path: {repo_root!r}")
    final_base_flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0)
    traverse_base_flags = _TRAVERSE_DIR_FLAGS
    nofollow = getattr(os, "O_NOFOLLOW", 0)
    steps = [seg for seg in raw_parts[1:] if seg != "."]
    cur_fd = os.open(raw_parts[0], traverse_base_flags if steps else final_base_flags)
    try:
        fs_root_st = os.fstat(cur_fd)
        fs_root_id = (fs_root_st.st_dev, fs_root_st.st_ino)
        for idx, seg in enumerate(steps):
            is_last = idx == len(steps) - 1
            cur_base = final_base_flags if is_last else traverse_base_flags
            if seg == "..":
                # Every prior segment was opened with O_NOFOLLOW, so `..` never crosses a symlink.
                next_fd = os.open("..", cur_base, dir_fd=cur_fd)
            else:
                cur_st = os.fstat(cur_fd)
                is_darwin_root_alias = (
                    bool(_DARWIN_OS_ROOT_SYMLINKS)
                    and (cur_st.st_dev, cur_st.st_ino) == fs_root_id
                    and (Path(raw_parts[0]) / seg) in _DARWIN_OS_ROOT_SYMLINKS
                )
                flags = cur_base if is_darwin_root_alias else (cur_base | nofollow)
                next_fd = os.open(seg, flags, dir_fd=cur_fd)
            try:
                os.close(cur_fd)
            except OSError:
                pass
            cur_fd = next_fd
        fst = os.fstat(cur_fd)
        if not stat.S_ISDIR(fst.st_mode):
            raise NotADirectoryError(f"Repository root is not a directory: {repo_root}")
        return cur_fd
    except Exception:
        try:
            os.close(cur_fd)
        except OSError:
            pass
        raise


def _canonical_db_path(db_path):
    """Resolve db_path parent via the OS (realpath) without lexically collapsing `symlink/..`."""
    p = Path(db_path)
    parent_real = os.path.realpath(os.fspath(p.parent))
    return os.path.join(parent_real, p.name)


def _db_and_sidecar_inodes(db_path):
    """Return {(st_dev, st_ino)} for an existing SQLite DB and its SQLite sidecars via lstat only."""
    inodes = set()
    if db_path is None:
        return inodes
    base = str(db_path)
    for candidate in (base, base + "-wal", base + "-shm", base + "-journal"):
        try:
            st = os.lstat(candidate)
        except OSError:
            continue
        inodes.add((st.st_dev, st.st_ino))
    return inodes


def _apply_release_state_locked(state):
    """Decrement active counts for `state`. Caller MUST hold `_SQLITE_REGISTRY_LOCK`."""
    if state["released"] or state["abs_path"] is None:
        return False
    state["released"] = True
    _ACTIVE_TRACKING_STATES.pop(id(state), None)
    abs_path = state["abs_path"]
    tracked_inodes = state["inodes"]
    if _ACTIVE_DB_PATH_COUNTS.get(abs_path, 0) > 1:
        _ACTIVE_DB_PATH_COUNTS[abs_path] -= 1
    else:
        _ACTIVE_DB_PATH_COUNTS.pop(abs_path, None)
    for ino in tracked_inodes:
        if _ACTIVE_DB_INODE_COUNTS.get(ino, 0) > 1:
            _ACTIVE_DB_INODE_COUNTS[ino] -= 1
        else:
            _ACTIVE_DB_INODE_COUNTS.pop(ino, None)
    # Backwards-compat cleanup if another loaded module version attached a shared counter
    # (legacy states record inodes under `verified_inodes`; current states use `verified_graph_inodes`).
    verified_counts = getattr(_SQLITE_REGISTRY, "verified_db_inode_counts", None)
    if isinstance(verified_counts, dict) and state.get("verified_counter_tracked", True):
        for vino in state.get("verified_inodes", ()):
            if verified_counts.get(vino, 0) > 1:
                verified_counts[vino] -= 1
            else:
                verified_counts.pop(vino, None)
    return True


def _drain_pending_gc_releases_locked():
    """Apply any GC-queued connection releases and drain unreferenced parked fds.

    Caller MUST hold `_SQLITE_REGISTRY_LOCK`. Skips draining while any cyclic GC
    cycle is still executing (`gc_in_progress > 0`) so another finalizer in the
    same GC pass can never drain parked descriptors before CPython's `tp_dealloc`
    closes the native SQLite handle.
    """
    if _SQLITE_REGISTRY.gc_in_progress > 0:
        return
    released_any = False
    while True:
        try:
            state = _PENDING_GC_RELEASES.popleft()
        except IndexError:
            break
        if _apply_release_state_locked(state):
            released_any = True
    if released_any:
        _drain_deferred_fds_locked()


def _db_main_inode(path):
    """Return {(st_dev, st_ino)} for the main SQLite database file if it exists."""
    try:
        st = os.lstat(path)
    except OSError:
        return set()
    return {(st.st_dev, st.st_ino)}


def _active_sqlite_inodes_locked():
    """Return all currently active in-process SQLite DB/sidecar inodes.

    `_ACTIVE_DB_INODE_COUNTS` pins only open main database inodes (whose kernel
    inodes cannot be reused while the connection holds an open file description).
    Transient sidecar inodes (`-wal`, `-shm`, `-journal`) are inspected live on
    disk so unlinked sidecar inodes reused by Linux tmpfs/ext4 (e.g. for `.lock`)
    never linger and never park descriptors on release.

    Caller holds `_SQLITE_REGISTRY_LOCK`.
    """
    _drain_pending_gc_releases_locked()
    inodes = set(_ACTIVE_DB_INODE_COUNTS.keys())
    for p in _ACTIVE_DB_PATH_COUNTS:
        inodes |= _db_and_sidecar_inodes(p)
    return inodes


def _active_sqlite_inodes(extra_db_path=None):
    """Return all {(st_dev, st_ino)} for active in-process SQLite DBs plus optional `extra_db_path`."""
    with _SQLITE_REGISTRY_LOCK:
        inodes = _active_sqlite_inodes_locked()
    if extra_db_path is not None:
        inodes |= _db_and_sidecar_inodes(_canonical_db_path(extra_db_path))
    return inodes


def _live_sqlite_inodes(dst_fd=None, db_name=None):
    """Return {(st_dev, st_ino)} for currently existing on-disk SQLite DBs and sidecars.

    Unlike `_active_sqlite_inodes()` (which also retains historical inodes of unlinked
    `-wal`/`-shm` files for conservative fd-close deferral), this inspects live on-disk
    paths so inode reuse on Linux tmpfs/ext4 after `PRAGMA journal_mode = DELETE` never
    triggers false hard-link rejections on a newly created `.lock` file.
    """
    with _SQLITE_REGISTRY_LOCK:
        _drain_pending_gc_releases_locked()
        active_paths = list(_ACTIVE_DB_PATH_COUNTS.keys())
    inodes = set()
    for p in active_paths:
        inodes |= _db_and_sidecar_inodes(p)
    if dst_fd is not None and db_name is not None:
        inodes |= _dir_sqlite_inodes(dst_fd, db_name)
    return inodes


def _safe_close_repo_fd(fd, inode):
    """Atomically check active SQLite inodes and either park or close `fd` under `_SQLITE_REGISTRY_LOCK`.

    On POSIX, closing any fd for an inode cancels fcntl advisory locks held by
    other SQLite connections in the same process. Holding `_SQLITE_REGISTRY_LOCK`
    across the active-inode check and `os.close(fd)` prevents a concurrent thread
    from registering a connection and acquiring locks between check and close.
    """
    with _SQLITE_REGISTRY_LOCK:
        if inode is None:
            _drain_pending_gc_releases_locked()
            if _ACTIVE_DB_PATH_COUNTS or _ACTIVE_DB_INODE_COUNTS:
                _DEFERRED_CLOSE_FDS[None].append(fd)
                return False
        elif inode in _active_sqlite_inodes_locked():
            _DEFERRED_CLOSE_FDS[inode].append(fd)
            return False
        try:
            os.close(fd)
        except OSError:
            pass
        return True


def _drain_deferred_fds_locked():
    """Close any parked fds for inodes no longer referenced by any active connection.

    Inspects every parked inode bucket in `_DEFERRED_CLOSE_FDS` (including
    transient WAL/SHM inodes that disappeared on close and the sentinel `None`
    bucket once no active connections remain). Caller MUST hold `_SQLITE_REGISTRY_LOCK`.
    """
    if not _DEFERRED_CLOSE_FDS:
        return
    still_referenced = set(_ACTIVE_DB_INODE_COUNTS.keys())
    for p in _ACTIVE_DB_PATH_COUNTS:
        still_referenced |= _db_and_sidecar_inodes(p)
    no_active_conns = not _ACTIVE_DB_PATH_COUNTS and not _ACTIVE_DB_INODE_COUNTS
    for ino in list(_DEFERRED_CLOSE_FDS.keys()):
        if ino is None:
            if no_active_conns:
                for fd in _DEFERRED_CLOSE_FDS.pop(None, ()):
                    try:
                        os.close(fd)
                    except OSError:
                        pass
        elif ino not in still_referenced:
            for fd in _DEFERRED_CLOSE_FDS.pop(ino, ()):
                try:
                    os.close(fd)
                except OSError:
                    pass


def _gc_release_tracking_state(state):
    """Lock-free GC finalizer callback: defers cleanup until after GC teardown."""
    _PENDING_GC_RELEASES.append(state)


def _release_tracking_state(state):
    """Release tracked path/inode refcounts and drain deferred closes atomically."""
    with _SQLITE_REGISTRY_LOCK:
        _drain_pending_gc_releases_locked()
        if _apply_release_state_locked(state):
            _drain_deferred_fds_locked()


class _TrackedSQLiteCursor(sqlite3.Cursor):
    """Weak-referenceable SQLite cursor subclass so connection close finalizes all statements."""


class _TrackedSQLiteConnection(sqlite3.Connection):
    """SQLite connection subclass that tracks active DB/sidecar inodes in this process."""

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self._owner_thread_id = threading.get_ident()
        self._live_cursors = weakref.WeakSet()
        self._tracking_state = {
            "abs_path": None,
            "inodes": set(),
            "verified_graph_inodes": set(),
            "released": False,
        }
        self._tracking_finalizer = None

    def cursor(self, factory=_TrackedSQLiteCursor):
        cur = super().cursor(factory)
        try:
            self._live_cursors.add(cur)
        except TypeError:
            pass
        return cur

    def execute(self, sql, parameters=()):
        cur = self.cursor()
        return cur.execute(sql, parameters)

    def executemany(self, sql, seq_of_parameters):
        cur = self.cursor()
        return cur.executemany(sql, seq_of_parameters)

    def executescript(self, sql_script):
        cur = self.cursor()
        return cur.executescript(sql_script)

    def _register_tracking(self, canonical_path, initial_inodes):
        with _SQLITE_REGISTRY_LOCK:
            _drain_pending_gc_releases_locked()
            post_inodes = _db_main_inode(canonical_path)
            all_inodes = set(initial_inodes) | post_inodes
            self._tracking_state["abs_path"] = canonical_path
            self._tracking_state["inodes"] = all_inodes
            _ACTIVE_TRACKING_STATES[id(self._tracking_state)] = self._tracking_state
            for ino in post_inodes - set(initial_inodes):
                _ACTIVE_DB_INODE_COUNTS[ino] += 1
        # Allocate finalizer OUTSIDE _SQLITE_REGISTRY_LOCK so GC triggered during
        # allocation cannot re-enter the lock; callback only queues into a deque.
        self._tracking_finalizer = weakref.finalize(
            self, _gc_release_tracking_state, self._tracking_state
        )

    def _mark_verified_graph_inode(self, inode):
        if inode is None:
            return
        with _SQLITE_REGISTRY_LOCK:
            if self._tracking_state["released"]:
                return
            self._tracking_state["verified_graph_inodes"].add(inode)

    def _release_tracking(self):
        fin = self._tracking_finalizer
        if fin is not None:
            fin.detach()
            self._tracking_finalizer = None
        _release_tracking_state(self._tracking_state)

    def close(self):
        # If called from the wrong thread, let SQLite raise ProgrammingError before
        # touching any cursor or releasing tracking so the live connection stays protected.
        if threading.get_ident() != self._owner_thread_id:
            super().close()
            self._release_tracking()
            return
        # Close all tracked cursors first so sqlite3_close_v2 releases the native handle
        # immediately rather than deferring close while a live statement holds locks.
        for cur in list(self._live_cursors):
            try:
                cur.close()
            except Exception:
                pass
        super().close()
        self._release_tracking()


def _connect_sqlite(db_path, mode, timeout=None, immutable=False):
    """Open a tracked SQLite connection via URI and register its inodes in-process."""
    canonical_path = _canonical_db_path(db_path)
    with _SQLITE_REGISTRY_LOCK:
        _drain_pending_gc_releases_locked()
        initial_inodes = _db_main_inode(canonical_path)
        _ACTIVE_DB_PATH_COUNTS[canonical_path] += 1
        for ino in initial_inodes:
            _ACTIVE_DB_INODE_COUNTS[ino] += 1
    try:
        conn = sqlite3.connect(
            _sqlite_uri(canonical_path, mode, immutable=immutable),
            uri=True,
            timeout=SQLITE_TIMEOUT_SEC if timeout is None else timeout,
            isolation_level=None,
            factory=_TrackedSQLiteConnection,
        )
    except Exception:
        with _SQLITE_REGISTRY_LOCK:
            if _ACTIVE_DB_PATH_COUNTS.get(canonical_path, 0) > 1:
                _ACTIVE_DB_PATH_COUNTS[canonical_path] -= 1
            else:
                _ACTIVE_DB_PATH_COUNTS.pop(canonical_path, None)
            for ino in initial_inodes:
                if _ACTIVE_DB_INODE_COUNTS.get(ino, 0) > 1:
                    _ACTIVE_DB_INODE_COUNTS[ino] -= 1
                else:
                    _ACTIVE_DB_INODE_COUNTS.pop(ino, None)
            _drain_deferred_fds_locked()
        raise
    conn._register_tracking(canonical_path, initial_inodes)
    return conn


class _BoundedDirFdCache:
    """Bounded LRU cache of open directory file descriptors for repository scanning."""

    def __init__(self, max_open=MAX_OPEN_DIR_FDS):
        self.max_open = max(1, int(max_open))
        self._fds = collections.OrderedDict()
        self._failed = set()

    def __len__(self):
        return len(self._fds)

    def get(self, key):
        if key in self._failed:
            return False
        fd = self._fds.get(key)
        if fd is not None:
            self._fds.move_to_end(key)
        return fd

    def mark_failed(self, key):
        self._failed.add(key)

    def put(self, key, fd, keep_fd=None):
        """Insert `fd` under `key` without ever exceeding `self.max_open`.

        Returns True if cached (cache now owns `fd`), or False if eviction could
        not free a slot without closing `keep_fd` (caller retains ownership of `fd`).
        """
        if key in self._fds:
            old = self._fds.pop(key)
            if old != fd:
                try:
                    os.close(old)
                except OSError:
                    pass
        while len(self._fds) >= self.max_open:
            evict_key = None
            for cand_key, cand_fd in self._fds.items():
                if cand_fd != keep_fd:
                    evict_key = cand_key
                    break
            if evict_key is None:
                return False
            evicted_fd = self._fds.pop(evict_key)
            try:
                os.close(evicted_fd)
            except OSError:
                pass
        self._fds[key] = fd
        return True

    def close_all(self):
        for fd in self._fds.values():
            try:
                os.close(fd)
            except OSError:
                pass
        self._fds.clear()
        self._failed.clear()


def _validate_rel_path_parts(rel_path):
    """Decode and validate a canonical graph relative path into safe POSIX segments."""
    raw_rel = _decode_repo_rel_path(rel_path)
    if not raw_rel:
        return None
    if raw_rel.startswith(b"/") or b"\x00" in raw_rel:
        return None
    if os.sep == "\\" and b"\\" in raw_rel:
        return None
    parts = raw_rel.split(b"/")
    if not parts or any(p in (b"", b".", b"..") for p in parts):
        return None
    return parts


def _lstat_repo_path(root_fd, rel_path):
    """Inspect a repository-relative path via pinned `root_fd` without following symlinks.

    Returns `("regular", st)`, `("excluded", st_or_none)` (symlink or non-regular),
    or `("missing", None)`. Propagates `EMFILE`/`ENFILE`.
    """
    parts = _validate_rel_path_parts(rel_path)
    if not parts:
        return "excluded", None
    step_dir_flags = _TRAVERSE_DIR_FLAGS | getattr(os, "O_NOFOLLOW", 0)
    cur_fd = root_fd
    owns_cur = False
    try:
        for seg in parts[:-1]:
            try:
                next_fd = os.open(seg, step_dir_flags, dir_fd=cur_fd)
            except OSError as exc:
                if exc.errno in (errno.ENOENT, errno.ENOTDIR):
                    return "missing", None
                if exc.errno in _BENIGN_OPEN_ERRNOS:
                    return "excluded", None
                raise
            if owns_cur:
                try:
                    os.close(cur_fd)
                except OSError:
                    pass
            cur_fd = next_fd
            owns_cur = True
        try:
            st = os.stat(parts[-1], dir_fd=cur_fd, follow_symlinks=False)
        except OSError as exc:
            if exc.errno in (errno.ENOENT, errno.ENOTDIR):
                return "missing", None
            if exc.errno in _BENIGN_OPEN_ERRNOS:
                return "excluded", None
            raise
        if stat.S_ISREG(st.st_mode):
            return "regular", st
        return "excluded", st
    finally:
        if owns_cur:
            try:
                os.close(cur_fd)
            except OSError:
                pass


def _open_repo_file_fd(repo_root, rel_path, root_fd=None, dir_fd_cache=None, skip_inodes=None):
    """Open a repository-relative POSIX regular file via descriptor-relative traversal.

    Walks every directory segment using `os.open(..., dir_fd=fd)` with
    `O_RDONLY | O_DIRECTORY | O_NOFOLLOW` and opens the final leaf with
    `O_RDONLY | O_NOFOLLOW`, verifying `S_ISREG` via `os.fstat`. Supports exact
    raw byte segments (including non-UTF-8 and raw backslash POSIX filenames),
    uses a bounded LRU directory fd cache when provided, propagates
    `EMFILE`/`ENFILE`, and never opens or closes any active SQLite DB inode.
    Returns `(fd, stat_result)` on success, or `(None, None)` otherwise.
    """
    parts = _validate_rel_path_parts(rel_path)
    if not parts:
        return None, None

    step_dir_flags = _TRAVERSE_DIR_FLAGS | getattr(os, "O_NOFOLLOW", 0)
    leaf_flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)

    if root_fd is None:
        try:
            cur_fd = _open_root_dir_fd(repo_root)
        except OSError as exc:
            if exc.errno in _BENIGN_OPEN_ERRNOS:
                return None, None
            raise
        owns_cur = True
    else:
        cur_fd = root_fd
        owns_cur = False

    try:
        dir_parts = parts[:-1]
        if dir_fd_cache is not None and dir_parts:
            dir_key = b"/".join(dir_parts)
            cached = dir_fd_cache.get(dir_key)
            if cached is False:
                return None, None
            if cached is not None:
                if owns_cur:
                    try:
                        os.close(cur_fd)
                    except OSError:
                        pass
                cur_fd = cached
                owns_cur = False
            else:
                prefix_parts = []
                for seg in dir_parts:
                    prefix_parts.append(seg)
                    pkey = b"/".join(prefix_parts)
                    existing = dir_fd_cache.get(pkey)
                    if existing is False:
                        return None, None
                    if existing is not None:
                        if owns_cur:
                            try:
                                os.close(cur_fd)
                            except OSError:
                                pass
                        cur_fd = existing
                        owns_cur = False
                        continue
                    try:
                        next_fd = os.open(seg, step_dir_flags, dir_fd=cur_fd)
                    except OSError as exc:
                        if exc.errno not in _BENIGN_OPEN_ERRNOS:
                            raise
                        dir_fd_cache.mark_failed(pkey)
                        return None, None
                    try:
                        if not stat.S_ISDIR(os.fstat(next_fd).st_mode):
                            os.close(next_fd)
                            dir_fd_cache.mark_failed(pkey)
                            return None, None
                    except OSError as exc:
                        try:
                            os.close(next_fd)
                        except OSError:
                            pass
                        if exc.errno not in _BENIGN_OPEN_ERRNOS:
                            raise
                        dir_fd_cache.mark_failed(pkey)
                        return None, None
                    if owns_cur:
                        try:
                            os.close(cur_fd)
                        except OSError:
                            pass
                    # `cur_fd` is immediately replaced by `next_fd`, so no entry needs pinning.
                    dir_fd_cache.put(pkey, next_fd, keep_fd=None)
                    cur_fd = next_fd
                    owns_cur = dir_fd_cache.get(pkey) != next_fd
        else:
            for seg in dir_parts:
                try:
                    next_fd = os.open(seg, step_dir_flags, dir_fd=cur_fd)
                except OSError as exc:
                    if exc.errno not in _BENIGN_OPEN_ERRNOS:
                        raise
                    return None, None
                if owns_cur:
                    try:
                        os.close(cur_fd)
                    except OSError:
                        pass
                cur_fd = next_fd
                owns_cur = True
                try:
                    if not stat.S_ISDIR(os.fstat(cur_fd).st_mode):
                        return None, None
                except OSError as exc:
                    if exc.errno not in _BENIGN_OPEN_ERRNOS:
                        raise
                    return None, None

        leaf = parts[-1]
        protected = _active_sqlite_inodes()
        if skip_inodes:
            protected |= skip_inodes
        if protected:
            try:
                lst = os.stat(leaf, dir_fd=cur_fd, follow_symlinks=False)
            except OSError as exc:
                if exc.errno not in _BENIGN_OPEN_ERRNOS:
                    raise
                return None, None
            if not stat.S_ISREG(lst.st_mode) or (lst.st_dev, lst.st_ino) in protected:
                return None, None

        try:
            leaf_fd = os.open(leaf, leaf_flags, dir_fd=cur_fd)
        except OSError as exc:
            if exc.errno not in _BENIGN_OPEN_ERRNOS:
                raise
            return None, None
    finally:
        if owns_cur:
            try:
                os.close(cur_fd)
            except OSError:
                pass

    try:
        fst = os.fstat(leaf_fd)
    except OSError as exc:
        with _SQLITE_REGISTRY_LOCK:
            if _ACTIVE_DB_PATH_COUNTS or _ACTIVE_DB_INODE_COUNTS:
                # Inode is unknown; never risk canceling an active SQLite lock with os.close.
                _DEFERRED_CLOSE_FDS[None].append(leaf_fd)
            else:
                try:
                    os.close(leaf_fd)
                except OSError:
                    pass
        if exc.errno not in _BENIGN_READ_ERRNOS:
            raise
        return None, None

    leaf_inode = (fst.st_dev, fst.st_ino)
    with _SQLITE_REGISTRY_LOCK:
        active_now = _active_sqlite_inodes_locked()
        if leaf_inode in active_now:
            # Never call os.close(leaf_fd) while an active SQLite connection may hold
            # POSIX fcntl locks on this inode; defer closing and abort the raced scan.
            _DEFERRED_CLOSE_FDS[leaf_inode].append(leaf_fd)
            raise ValueError(
                f"Refusing scan: tracked path {rel_path!r} concurrently resolved to an active SQLite database inode"
            )
        if skip_inodes and leaf_inode in skip_inodes:
            # Not in active_now under _SQLITE_REGISTRY_LOCK, so closing here is lock-safe.
            try:
                os.close(leaf_fd)
            except OSError:
                pass
            raise ValueError(
                f"Refusing scan: tracked path {rel_path!r} concurrently resolved to an active SQLite database inode"
            )
        if not stat.S_ISREG(fst.st_mode):
            try:
                os.close(leaf_fd)
            except OSError:
                pass
            return None, None
    return leaf_fd, fst


def _read_fd_bounded(fd, max_bytes):
    chunks = []
    remaining = max_bytes + 1
    while remaining > 0:
        chunk = os.read(fd, min(65536, remaining))
        if not chunk:
            break
        chunks.append(chunk)
        remaining -= len(chunk)
    data = b"".join(chunks)
    if len(data) > max_bytes:
        return None
    return data


def _read_repo_file_and_stat(
    repo_root,
    rel_path,
    max_bytes=MAX_TEXT_FILE_BYTES,
    root_fd=None,
    dir_fd_cache=None,
    skip_inodes=None,
):
    """Open a confined repo file once and return `(stat_result, raw_bytes_or_none)`.

    Returns `(None, None)` if the path is invalid, missing, symlinked, skipped, or non-regular.
    Returns `(fst, None)` if the regular file exceeds `max_bytes`.
    Returns `(fst, data)` if the regular file was read within `max_bytes`.
    Propagates unexpected I/O errors such as `EIO`, `ENOMEM`, `EMFILE`, and `ENFILE`.
    """
    fd, fst = _open_repo_file_fd(
        repo_root, rel_path, root_fd=root_fd, dir_fd_cache=dir_fd_cache, skip_inodes=skip_inodes
    )
    if fd is None:
        return None, None
    try:
        if fst.st_size > max_bytes:
            return fst, None
        data = _read_fd_bounded(fd, max_bytes)
        if data is None:
            try:
                fst = os.fstat(fd)
            except OSError as exc:
                if exc.errno not in _BENIGN_READ_ERRNOS:
                    raise
            return fst, None
        return fst, data
    except OSError as exc:
        if exc.errno in _BENIGN_READ_ERRNOS:
            return None, None
        raise
    finally:
        _safe_close_repo_fd(fd, (fst.st_dev, fst.st_ino))


def read_repo_bytes(repo_root, rel_path, max_bytes=MAX_TEXT_FILE_BYTES, tracked_set=None, root_fd=None):
    """Read raw bytes of a tracked, root-confined, non-symlink regular file."""
    if tracked_set is not None and rel_path not in tracked_set:
        return None
    fst, data = _read_repo_file_and_stat(repo_root, rel_path, max_bytes=max_bytes, root_fd=root_fd)
    if fst is None:
        return None
    return data


def read_repo_file(repo_root, rel_path, max_bytes=MAX_TEXT_FILE_BYTES, tracked_set=None, root_fd=None):
    """Read UTF-8 text of a tracked, root-confined, non-symlink regular file."""
    raw = read_repo_bytes(repo_root, rel_path, max_bytes=max_bytes, tracked_set=tracked_set, root_fd=root_fd)
    if raw is None:
        return None
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError:
        return None


def is_repo_file(repo_root, rel_path, tracked_set=None, root_fd=None):
    if tracked_set is not None and rel_path not in tracked_set:
        return False
    fd, fst = _open_repo_file_fd(repo_root, rel_path, root_fd=root_fd)
    if fd is None:
        return False
    _safe_close_repo_fd(fd, (fst.st_dev, fst.st_ino))
    return True


def scan_repo_files(
    root,
    tracked,
    git_head=None,
    collect_bytes=False,
    root_fd=None,
    skip_inodes=None,
    max_open_dir_fds=MAX_OPEN_DIR_FDS,
):
    """Read and hash valid tracked repo files once via a single pinned root descriptor.

    Fails cleanly if the repository root cannot be opened or if descriptor
    exhaustion (`EMFILE`/`ENFILE`) occurs (never silently publishing a partial
    graph). Uses a bounded LRU directory descriptor cache (`max_open_dir_fds`).
    When `collect_bytes=True`, returns `(stats, files_fp, full_fp, file_bytes)`
    so extraction uses the exact same bytes that produced `files_fingerprint`.
    """
    stats = {}
    file_bytes = {} if collect_bytes else None
    h = hashlib.sha256()
    owns_root_fd = root_fd is None
    if owns_root_fd:
        try:
            root_fd = _open_root_dir_fd(root)
        except OSError as exc:
            if exc.errno in _FD_EXHAUSTION_ERRNOS:
                raise
            raise ValueError(f"Unable to open repository root directory {root}: {exc}") from exc
    dir_fd_cache = _BoundedDirFdCache(max_open=max_open_dir_fds)
    try:
        for rel in tracked:
            fst, raw = _read_repo_file_and_stat(
                root,
                rel,
                max_bytes=MAX_TEXT_FILE_BYTES,
                root_fd=root_fd,
                dir_fd_cache=dir_fd_cache,
                skip_inodes=skip_inodes,
            )
            if fst is None:
                continue
            if raw is not None:
                size = len(raw)
                stats[rel] = (fst.st_mtime_ns, size)
                digest = hashlib.sha256(raw).hexdigest()
                h.update(f"{rel}\t{size}\t{digest}\n".encode("utf-8"))
                if collect_bytes:
                    file_bytes[rel] = raw
            else:
                stats[rel] = (fst.st_mtime_ns, fst.st_size)
                h.update(f"{rel}\t{fst.st_size}\t{fst.st_mtime_ns}\n".encode("utf-8"))
        head = git_head if git_head is not None else git_head_sha(root, root_fd=root_fd)
    finally:
        dir_fd_cache.close_all()
        if owns_root_fd:
            try:
                os.close(root_fd)
            except OSError:
                pass
    files_fp = h.hexdigest()
    full_fp = hashlib.sha256(f"{head}\n{files_fp}".encode("utf-8")).hexdigest()
    if collect_bytes:
        return stats, files_fp, full_fp, file_bytes
    return stats, files_fp, full_fp


def compute_file_stats(root, tracked, git_head=None, root_fd=None, skip_inodes=None):
    """Compute bounded content hashes and stats for valid tracked repo files.

    Returns (stats, files_fingerprint, full_fingerprint) where `full_fingerprint`
    binds both `git_head` and `files_fingerprint`.
    """
    return scan_repo_files(
        root, tracked, git_head=git_head, collect_bytes=False, root_fd=root_fd, skip_inodes=skip_inodes
    )


def swift_blanked_lines(text):
    """Return Swift lines with comments and string literals replaced by spaces."""
    out = []
    at, end = 0, len(text)
    depth = 0
    string = None
    while at < end:
        ch = text[at]
        if depth:
            if text.startswith("/*", at) or text.startswith("*/", at):
                depth += 1 if ch == "/" else -1
                out.append("  ")
                at += 2
            else:
                out.append("\n" if ch == "\n" else " ")
                at += 1
        elif string:
            close, raw, multi = string
            if ch == "\n" and not multi:
                string = None
                out.append("\n")
                at += 1
            elif ch == "\\" and not raw and at + 1 < end:
                out.append(" " + ("\n" if text[at + 1] == "\n" else " "))
                at += 2
            elif text.startswith(close, at):
                string = None
                out.append(" " * len(close))
                at += len(close)
            else:
                out.append("\n" if ch == "\n" else " ")
                at += 1
        elif text.startswith("//", at):
            stop = text.find("\n", at)
            stop = end if stop < 0 else stop
            out.append(" " * (stop - at))
            at = stop
        elif text.startswith("/*", at):
            depth = 1
            out.append("  ")
            at += 2
        else:
            opening = SWIFT_STRING_RE.match(text, at) if ch in '#"' else None
            if opening:
                hashes, quote = opening.groups()
                string = (quote + hashes, bool(hashes), quote == '"""')
                out.append(" " * (opening.end() - at))
                at = opening.end()
            else:
                out.append(ch)
                at += 1
    return "".join(out).split("\n")


def _ruby_non_rescue_code(text):
    """Strip Ruby `#` comments, string literals, and `rescue` lines for safe `Model =>` matching."""
    out_lines = []
    for raw_line in text.splitlines():
        if re.match(r"^\s*rescue\b", raw_line):
            continue
        buf = []
        i = 0
        n = len(raw_line)
        while i < n:
            ch = raw_line[i]
            if ch == "#":
                break
            if ch in ("'", '"'):
                quote = ch
                i += 1
                while i < n:
                    if raw_line[i] == "\\" and i + 1 < n:
                        i += 2
                        continue
                    if raw_line[i] == quote:
                        i += 1
                        break
                    i += 1
                buf.append(" ")
                continue
            buf.append(ch)
            i += 1
        out_lines.append("".join(buf))
    return "\n".join(out_lines)


def _allowed_op_tags_for_swift(unit, norm_rel):
    """Return registry operation tags compatible with a Swift file for indirect op inference."""
    base = PurePosixPath(norm_rel).name
    if base.startswith("HostingClient"):
        return set()
    if base in ("OwnerClient.swift", "OwnerAPI.swift", "BoardWorkspaceClient.swift", "FakeOwnerAPI.swift"):
        return {"owner", "infrastructure"}
    if base in ("AgentClient.swift", "AgentAPI.swift", "FakeAgentAPI.swift"):
        return {"agent", "infrastructure"}
    if base in ("HelperClient.swift", "HelperAPI.swift"):
        return {"helper", "infrastructure"}
    if unit in ("LeverageApp", "LeverageAppServices", "LeverageAppTests"):
        return {"owner", "infrastructure"}
    if unit in ("LeverageRunner", "LeverageMCP", "LeverageRunnerTests", "LeverageMCPTests"):
        return {"agent", "infrastructure"}
    if unit in ("LeverageHelper", "LeverageHelperTests"):
        return {"helper", "infrastructure"}
    return {"owner", "agent", "helper", "infrastructure"}


def markdown_section(text, heading, level=2):
    prefix = "#" * level + " "
    lines = text.splitlines()
    start = None
    for idx, line in enumerate(lines):
        if line.strip() == prefix + heading:
            start = idx + 1
            break
    if start is None:
        return ""
    out = []
    for line in lines[start:]:
        stripped = line.lstrip()
        if stripped.startswith("#"):
            hashes = len(stripped) - len(stripped.lstrip("#"))
            if hashes <= level and stripped[hashes:hashes + 1] == " ":
                break
        out.append(line)
    return "\n".join(out)


# ---------------------------------------------------------------------------
# Graph Accumulator
# ---------------------------------------------------------------------------

class GraphBuilder:
    def __init__(self, root):
        p = Path(os.fspath(root))
        # Anchor relative roots to the construction-time cwd without collapsing `..`
        # segments so symlink-component validation remains intact across later os.chdir().
        self.root = p if p.is_absolute() else (Path.cwd() / p)
        self.tracked_set = set()
        self.file_bytes = None  # build-scoped snapshot: rel_path -> raw bytes
        self.nodes = {}
        self.edges = {}
        self.units = {}  # unit_name -> (folder, set(allowed))
        self.known_events = set()
        self.camel_to_event = {}  # swift enum case -> event_type
        self.known_operations = {}  # op_id -> op dict
        self.camel_to_op = {}  # camelCase -> op_id
        self.known_commands = set()
        self.known_tables = {}  # (service, table_name) -> node_id
        self.table_by_name = collections.defaultdict(list)  # table_name -> [node_id]
        self.known_reqs = set()
        self.known_adrs = set()
        self.known_rules = set()
        self.file_symbols = collections.defaultdict(list)  # file -> [symbol_node_id]
        self.symbol_by_qname = {}  # qualified_name -> node_id
        self.swift_type_by_name = collections.defaultdict(list)  # TypeName -> [(node_id, file, unit)]
        self.ruby_const_by_qname = {}  # Leverage::Foo -> node_id

    def add_node(
        self,
        node_id,
        kind,
        name,
        qualified_name=None,
        file=None,
        line=None,
        end_line=None,
        unit=None,
        summary="",
        metadata=None,
    ):
        existing = self.nodes.get(node_id)
        meta_dict = dict(metadata or {})
        if existing:
            # Merge richer data without losing earlier metadata.
            merged_meta = dict(existing["metadata"])
            merged_meta.update(meta_dict)
            existing["metadata"] = merged_meta
            if file and not existing["file"]:
                existing["file"] = file
            if line is not None and existing["line"] is None:
                existing["line"] = line
            if end_line is not None and existing["end_line"] is None:
                existing["end_line"] = end_line
            if unit and not existing["unit"]:
                existing["unit"] = unit
            if summary and not existing["summary"]:
                existing["summary"] = summary
            return
        self.nodes[node_id] = {
            "id": node_id,
            "kind": kind,
            "name": name,
            "qualified_name": qualified_name or name,
            "file": file,
            "line": line,
            "end_line": end_line,
            "unit": unit,
            "summary": summary or "",
            "metadata": meta_dict,
        }

    def _read_repo_file(self, rel, max_bytes=MAX_TEXT_FILE_BYTES):
        if self.file_bytes is not None:
            raw = self.file_bytes.get(rel)
            if raw is None or len(raw) > max_bytes:
                return None
            try:
                return raw.decode("utf-8")
            except UnicodeDecodeError:
                return None
        return read_repo_file(self.root, rel, max_bytes=max_bytes, tracked_set=self.tracked_set)

    def _is_repo_file(self, rel):
        if self.file_bytes is not None:
            return rel in self.tracked_set
        return is_repo_file(self.root, rel, tracked_set=self.tracked_set)

    def add_edge(self, src, dst, kind, file=None, line=None, metadata=None, discriminator="", allow_self=False):
        if src == dst and not allow_self:
            return
        disc = discriminator or ""
        key = (src, dst, kind, disc)
        if key not in self.edges:
            self.edges[key] = {
                "src": src,
                "dst": dst,
                "kind": kind,
                "discriminator": disc,
                "file": file,
                "line": line,
                "metadata": dict(metadata or {}),
            }

    def unit_for_path(self, rel_path):
        norm_path = _strip_non_utf8_prefix(rel_path)
        found = None
        for unit, (folder, _) in self.units.items():
            if norm_path.startswith(folder) and (
                found is None or len(folder) > len(self.units[found][0])
            ):
                found = unit
        if found:
            return found
        if norm_path.startswith("mac/Tests/StandIns/"):
            return "stand-ins"
        if norm_path.startswith("mcp/code-graph/"):
            return "mcp-code-graph"
        if norm_path.startswith("changelog.d/"):
            return "changelog"
        first = norm_path.split("/", 1)[0]
        if first in ("scripts", "docs", "infra", "evals", "marketing-page", "mcp"):
            return first
        if first in (".github", ".agents", ".claude", ".cursor", ".vscode") or norm_path in (
            ".mcp.json",
            "opencode.json",
        ):
            return "repo-tooling"
        return "root"

    # --- Structural authorities --------------------------------------------

    def extract_architecture(self):
        arch_rel = "docs/ARCHITECTURE.md"
        text = self._read_repo_file(arch_rel)
        if not text:
            return
        # 1. Allowed dependency directions
        components = markdown_section(text, "Components", level=2)
        table = markdown_section(components, "Allowed dependency directions", level=3)
        for idx, line in enumerate(table.splitlines(), start=1):
            stripped = line.strip()
            if not stripped.startswith("|"):
                continue
            cells = [c.strip() for c in stripped.strip("|").split("|")]
            if len(cells) != 3 or set("".join(cells)) <= set("-: ") or "`" not in "".join(cells):
                continue
            m_name = CODE_SPAN.fullmatch(cells[0])
            m_folder = CODE_SPAN.fullmatch(cells[1])
            if not m_name or not m_folder:
                continue
            unit = m_name.group(1)
            folder = m_folder.group(1)
            allowed = set(CODE_SPAN.findall(cells[2]))
            if UNIT_NAME.match(unit) and folder.endswith("/"):
                self.units[unit] = (folder, allowed)

        for unit, (folder, allowed) in sorted(self.units.items()):
            self.add_node(
                f"unit:{unit}",
                "unit",
                unit,
                unit,
                file=arch_rel,
                unit=unit,
                summary=f"Declared code unit ({folder})",
                metadata={"folder": folder, "allowed_imports": sorted(allowed), "declared": True},
            )
            for target in sorted(allowed):
                if target in self.units:
                    self.add_edge(f"unit:{unit}", f"unit:{target}", "may_import", file=arch_rel)

        # Repo areas outside the declared Swift/Ruby units
        for area in (
            "contract",
            "scripts",
            "mcp",
            "mcp-code-graph",
            "docs",
            "infra",
            "evals",
            "marketing-page",
            "stand-ins",
            "changelog",
            "repo-tooling",
            "root",
        ):
            self.add_node(
                f"unit:{area}",
                "unit",
                area,
                area,
                unit=area,
                summary=f"Repository area ({area})",
                metadata={"declared": False},
            )

        # 2. Architecture rules (AR-xxx)
        rules_sec = markdown_section(text, "Rules", level=2)
        for line in rules_sec.splitlines():
            stripped = line.strip()
            if not stripped.startswith("|"):
                continue
            cells = [c.strip() for c in stripped.strip("|").split("|")]
            if len(cells) >= 3 and re.fullmatch(r"AR-\d{3}", cells[0]):
                rule_id = cells[0]
                title = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", cells[1]).strip()
                status = cells[2].strip()
                self.known_rules.add(rule_id)
                self.add_node(
                    f"rule:{rule_id}",
                    "rule",
                    rule_id,
                    f"{rule_id}: {title}",
                    file=arch_rel,
                    unit="docs",
                    summary=f"{title} ({status})",
                    metadata={"status": status, "title": title},
                )

    def extract_requirements(self, tracked):
        prd_files = []
        for p in tracked:
            raw = _decode_repo_rel_path(p)
            if raw == b"docs/PRD.md" or (raw.startswith(b"docs/") and raw.endswith(b"/PRD.md")):
                prd_files.append(p)
        for rel in prd_files:
            text = self._read_repo_file(rel)
            if not text:
                continue
            in_fence = False
            for lineno, line in enumerate(text.splitlines(), start=1):
                stripped = line.strip()
                if stripped.startswith("```") or stripped.startswith("~~~"):
                    in_fence = not in_fence
                    continue
                if in_fence or not stripped.startswith("|"):
                    continue
                cells = [c.strip() for c in stripped.strip("|").split("|")]
                if len(cells) < 2:
                    continue
                first = cells[0].strip("`* ")
                if re.fullmatch(r"(?:FR|NFR)-\d{3}|HA-\d{2,3}", first):
                    summary = re.sub(r"\s+", " ", cells[1])[:220]
                    self.known_reqs.add(first)
                    self.add_node(
                        f"req:{first}",
                        "requirement",
                        first,
                        first,
                        file=rel,
                        line=lineno,
                        unit="docs",
                        summary=summary,
                        metadata={"source_prd": rel},
                    )

    def extract_adrs(self, tracked):
        for rel in tracked:
            m = ADR_FILE_RE.match(rel)
            if not m:
                continue
            text = self._read_repo_file(rel)
            if text is None:
                continue
            num, slug = m.group(1), m.group(2)
            adr_id = f"ADR-{num}"
            self.known_adrs.add(adr_id)
            title = slug.replace("-", " ")
            status = "unknown"
            supersedes = []
            for lineno, line in enumerate(text.splitlines()[:60], start=1):
                if line.startswith("# "):
                    title = line[2:].strip()
                sm = re.search(r"\*\*Status\*\*\s*\|\s*([^|]+)", line)
                if sm:
                    status = sm.group(1).strip()
                elif line.lower().startswith("status:"):
                    status = line.split(":", 1)[1].strip()
                if "supersedes" in line.lower():
                    for ref in ADR_REF_RE.findall(line):
                        target_id = f"ADR-{int(ref):04d}"
                        if target_id != adr_id:
                            supersedes.append(target_id)
            self.add_node(
                f"adr:{adr_id}",
                "adr",
                adr_id,
                title,
                file=rel,
                line=1,
                unit="docs",
                summary=f"{title} [{status}]",
                metadata={"number": num, "slug": slug, "status": status},
            )
            self.add_edge(f"adr:{adr_id}", f"file:{rel}", "defined_in", file=rel, line=1)
            for sup in supersedes:
                self.add_edge(f"adr:{adr_id}", f"adr:{sup}", "supersedes", file=rel)

    def extract_contract(self, tracked):
        reg_rel = "api/contract/registry.json"
        reg_text = self._read_repo_file(reg_rel)
        if not reg_text:
            return
        try:
            reg = json.loads(reg_text)
        except json.JSONDecodeError:
            return

        # Event types
        for ev in reg.get("event_types", []):
            ev_type = ev.get("type")
            if not ev_type:
                continue
            self.known_events.add(ev_type)
            self.camel_to_event[event_to_swift_case(ev_type)] = ev_type
            self.add_node(
                f"event:{ev_type}",
                "event",
                ev_type,
                ev_type,
                file=reg_rel,
                unit="contract",
                summary=f"Event ({ev.get('group', '')}); versions {ev.get('schema_versions', [])}",
                metadata={
                    "group": ev.get("group"),
                    "subject_kinds": ev.get("subject_kinds", []),
                    "schema_versions": ev.get("schema_versions", []),
                    "written_as_side_event": ev.get("written_as_side_event", False),
                },
            )
            for ver in ev.get("schema_versions", []):
                payload_rel = f"api/contract/payloads/{ev_type}.v{ver}.json"
                if self._is_repo_file(payload_rel):
                    self.add_edge(f"event:{ev_type}", f"file:{payload_rel}", "schema_file", file=reg_rel)

        # Hooks
        hooks_rel = "api/contract/hooks.json"
        hooks_data = {}
        hooks_text = self._read_repo_file(hooks_rel)
        if hooks_text:
            try:
                parsed = json.loads(hooks_text)
                if isinstance(parsed, dict) and isinstance(parsed.get("hooks"), list):
                    for item in parsed["hooks"]:
                        if isinstance(item, dict) and item.get("hook"):
                            hooks_data[item["hook"]] = item
                elif isinstance(parsed, dict):
                    hooks_data = parsed
            except json.JSONDecodeError:
                pass
        for hook in reg.get("hooks", []):
            hook_name = hook if isinstance(hook, str) else hook.get("hook")
            if not hook_name:
                continue
            info = hooks_data.get(hook_name, {}) if isinstance(hooks_data.get(hook_name), dict) else {}
            self.add_node(
                f"hook:{hook_name}",
                "hook",
                hook_name,
                hook_name,
                file=hooks_rel if self._is_repo_file(hooks_rel) else reg_rel,
                unit="contract",
                summary=info.get("moment_name") or info.get("description") or f"Hook {hook_name}",
                metadata=info,
            )

        # Needs-you items
        ny_rel = "api/contract/needs_you.json"
        for item in reg.get("needs_you_items", []):
            ny_name = item if isinstance(item, str) else item.get("item")
            if not ny_name:
                continue
            self.add_node(
                f"needs_you:{ny_name}",
                "needs_you",
                ny_name,
                ny_name,
                file=ny_rel if self._is_repo_file(ny_rel) else reg_rel,
                unit="contract",
                summary=f"Needs-you item {ny_name}",
            )

        # Hold reasons
        for hr in reg.get("hold_reasons", []):
            reason = hr.get("reason") if isinstance(hr, dict) else hr
            if not reason:
                continue
            self.add_node(
                f"hold:{reason}",
                "hold_reason",
                reason,
                reason,
                file=reg_rel,
                unit="contract",
                summary=f"Hold reason ({hr.get('lease_clock', '')})" if isinstance(hr, dict) else f"Hold reason {reason}",
                metadata=hr if isinstance(hr, dict) else {},
            )
            if isinstance(hr, dict) and hr.get("needs_you_item"):
                self.add_edge(f"hold:{reason}", f"needs_you:{hr['needs_you_item']}", "opens_needs_you", file=reg_rel)

        # Job kinds
        jobs_rel = "api/contract/jobs.json"
        for jk in reg.get("job_kinds", []):
            jk_name = jk.get("kind") if isinstance(jk, dict) else jk
            if not jk_name:
                continue
            self.add_node(
                f"job:{jk_name}",
                "job_kind",
                jk_name,
                jk_name,
                file=jobs_rel if self._is_repo_file(jobs_rel) else reg_rel,
                unit="contract",
                summary=f"Job kind {jk_name}",
                metadata=jk if isinstance(jk, dict) else {},
            )

        # Commands
        for cmd in reg.get("commands", []):
            cmd_name = cmd if isinstance(cmd, str) else cmd.get("command")
            if not cmd_name:
                continue
            self.known_commands.add(cmd_name)
            self.add_node(
                f"command:{cmd_name}",
                "command",
                cmd_name,
                cmd_name,
                file=reg_rel,
                unit="contract",
                summary=f"State-machine command {cmd_name}",
            )

        # Operations
        for op in reg.get("operations", []):
            op_id = op.get("operation_id")
            if not op_id:
                continue
            self.known_operations[op_id] = op
            self.camel_to_op[snake_to_camel(op_id)] = op_id
            method = op.get("method", "")
            path = op.get("path", "")
            caller = op.get("caller", "")
            tag = op.get("tag", "")
            self.add_node(
                f"op:{op_id}",
                "operation",
                op_id,
                f"{method} {path} ({op_id})",
                file=reg_rel,
                unit="contract",
                summary=f"{method} {path} [caller={caller}, tag={tag}]",
                metadata=op,
            )
            for cmd in op.get("commands", []):
                if cmd and cmd != "read":
                    if cmd not in self.known_commands:
                        self.known_commands.add(cmd)
                        self.add_node(f"command:{cmd}", "command", cmd, cmd, file=reg_rel, unit="contract")
                    self.add_edge(f"op:{op_id}", f"command:{cmd}", "executes_command", file=reg_rel)

        # State machine transitions: command -> events / hooks / holds
        sm_rel = "api/contract/state_machine.json"
        sm_text = self._read_repo_file(sm_rel)
        if sm_text:
            try:
                sm = json.loads(sm_text)
                for grp in sm.get("groups", []):
                    for row in grp.get("rows", []):
                        cmd = row.get("command")
                        if not cmd:
                            continue
                        cmd_node = f"command:{cmd}"
                        if cmd not in self.known_commands:
                            self.known_commands.add(cmd)
                            self.add_node(cmd_node, "command", cmd, cmd, file=sm_rel, unit="contract")
                        if row.get("hook"):
                            self.add_edge(cmd_node, f"hook:{row['hook']}", "triggers_hook", file=sm_rel)
                        for field in ("events", "conditional_events", "side_events"):
                            for entry in row.get(field, []):
                                ev_name = entry if isinstance(entry, str) else (entry.get("event") if isinstance(entry, dict) else None)
                                if isinstance(ev_name, str) and ev_name:
                                    self.add_edge(cmd_node, f"event:{ev_name}", "emits_event", file=sm_rel)
                        for hold in row.get("holds_opened", []):
                            if isinstance(hold, str) and hold:
                                self.add_edge(cmd_node, f"hold:{hold}", "opens_hold", file=sm_rel)
                        for hold in row.get("holds_closed", []):
                            if isinstance(hold, str) and hold:
                                self.add_edge(cmd_node, f"hold:{hold}", "closes_hold", file=sm_rel)
            except json.JSONDecodeError:
                pass

        # OpenAPI schemas & operation -> schema edges
        oa_rel = "api/contract/openapi.json"
        oa_text = self._read_repo_file(oa_rel)
        if oa_text:
            try:
                oa = json.loads(oa_text)
                if not isinstance(oa, dict):
                    oa = {}
                components = oa.get("components")
                if not isinstance(components, dict):
                    components = {}
                raw_schemas = components.get("schemas")
                schemas = raw_schemas if isinstance(raw_schemas, dict) else {}
                raw_responses = components.get("responses")
                responses = raw_responses if isinstance(raw_responses, dict) else {}
                response_schemas = {}
                for resp_name, resp_obj in responses.items():
                    if isinstance(resp_obj, dict):
                        response_schemas[resp_name] = {
                            ref for ref in self._find_json_refs(resp_obj) if ref in schemas
                        }
                for schema_name, schema_obj in schemas.items():
                    self.add_node(
                        f"schema:{schema_name}",
                        "schema",
                        schema_name,
                        schema_name,
                        file=oa_rel,
                        unit="contract",
                        summary=(schema_obj.get("description") or "")[:180] if isinstance(schema_obj, dict) else "",
                    )
                    for ref in self._find_json_refs(schema_obj):
                        if ref in schemas:
                            self.add_edge(f"schema:{schema_name}", f"schema:{ref}", "references_schema", file=oa_rel)
                raw_paths = oa.get("paths")
                paths = raw_paths if isinstance(raw_paths, dict) else {}
                for path_str, methods in paths.items():
                    if not isinstance(methods, dict):
                        continue
                    for http_method, op_obj in methods.items():
                        if not isinstance(op_obj, dict):
                            continue
                        op_id = op_obj.get("operationId")
                        if not isinstance(op_id, str) or not op_id:
                            continue
                        op_node = f"op:{op_id}"
                        summary = (op_obj.get("summary") or op_obj.get("description") or "").strip().splitlines()
                        if summary and op_node in self.nodes:
                            self.nodes[op_node]["metadata"]["openapi_summary"] = summary[0][:200]
                        direct_refs = {ref for ref in self._find_json_refs(op_obj) if ref in schemas}
                        for ref in direct_refs:
                            self.add_edge(op_node, f"schema:{ref}", "uses_schema", file=oa_rel)
                        resp_by_schema = collections.defaultdict(set)
                        for resp_ref in self._find_json_refs(op_obj, prefix="#/components/responses/"):
                            for ref in response_schemas.get(resp_ref, ()):
                                if ref not in direct_refs:
                                    resp_by_schema[ref].add(resp_ref)
                        for ref, resp_names in sorted(resp_by_schema.items()):
                            self.add_edge(
                                op_node,
                                f"schema:{ref}",
                                "uses_schema",
                                file=oa_rel,
                                discriminator="response_component",
                                metadata={"via": "response_component", "responses": sorted(resp_names)},
                            )
            except json.JSONDecodeError:
                pass

        # Providers first, then harnesses (so wire-family lookups see all providers)
        providers_by_wire_family = collections.defaultdict(list)
        for rel in tracked:
            if rel.startswith("api/contract/providers/") and rel.endswith(".json"):
                text = self._read_repo_file(rel)
                if not text:
                    continue
                try:
                    data = json.loads(text)
                except json.JSONDecodeError:
                    continue
                if not isinstance(data, dict):
                    continue
                pid = data.get("provider") or data.get("id") or PurePosixPath(rel).stem
                api_cfg = data.get("api") if isinstance(data.get("api"), dict) else {}
                wire_families = [wf for wf in api_cfg.get("wire_families", []) if isinstance(wf, str)]
                for wf in wire_families:
                    providers_by_wire_family[wf].append(pid)
                pkind = data.get("kind") or ("api_token" if api_cfg else "login")
                self.add_node(
                    f"provider:{pid}",
                    "provider",
                    pid,
                    data.get("display_name") or pid,
                    file=rel,
                    unit="contract",
                    summary=f"Provider {data.get('display_name', pid)} ({pkind})",
                    metadata={
                        "kind": pkind,
                        "provider_group": data.get("provider_group"),
                        "wire_families": wire_families,
                    },
                )

        for rel in tracked:
            if rel.startswith("api/contract/harnesses/") and rel.endswith(".json"):
                text = self._read_repo_file(rel)
                if not text:
                    continue
                try:
                    data = json.loads(text)
                except json.JSONDecodeError:
                    continue
                if not isinstance(data, dict):
                    continue
                hid = data.get("harness") or data.get("id") or PurePosixPath(rel).stem
                accepts = data.get("accepts") if isinstance(data.get("accepts"), dict) else {}
                logins = accepts.get("logins") if isinstance(accepts.get("logins"), list) else (
                    data.get("accepts_logins") if isinstance(data.get("accepts_logins"), list) else []
                )
                tokens = accepts.get("tokens") if isinstance(accepts.get("tokens"), list) else (
                    data.get("accepts_tokens") if isinstance(data.get("accepts_tokens"), list) else []
                )
                wire_families = (
                    accepts.get("api_token_wire_families")
                    if isinstance(accepts.get("api_token_wire_families"), list)
                    else []
                )
                self.add_node(
                    f"harness:{hid}",
                    "harness",
                    hid,
                    data.get("display_name") or hid,
                    file=rel,
                    unit="contract",
                    summary=f"Harness {data.get('display_name', hid)}",
                    metadata={
                        "runtime": data.get("runtime"),
                        "accepts_logins": [p for p in logins if isinstance(p, str)],
                        "accepts_tokens": [p for p in tokens if isinstance(p, str)],
                        "accepts_wire_families": [wf for wf in wire_families if isinstance(wf, str)],
                    },
                )
                for prov in logins:
                    if isinstance(prov, str) and prov:
                        self.add_edge(f"harness:{hid}", f"provider:{prov}", "accepts_provider", file=rel)
                for prov in tokens:
                    if isinstance(prov, str) and prov:
                        self.add_edge(f"harness:{hid}", f"provider:{prov}", "accepts_provider", file=rel)
                for wf in wire_families:
                    if isinstance(wf, str):
                        for prov in providers_by_wire_family.get(wf, []):
                            self.add_edge(f"harness:{hid}", f"provider:{prov}", "accepts_provider", file=rel)

        # Golden contract traces (api/contract/traces/*.json)
        for rel in tracked:
            if rel.startswith("api/contract/traces/") and rel.endswith(".json"):
                text = self._read_repo_file(rel)
                if not text:
                    continue
                try:
                    trace = json.loads(text)
                except json.JSONDecodeError:
                    continue
                if not isinstance(trace, dict):
                    continue
                trace_node = f"file:{rel}"
                raw_cmds = trace.get("commands")
                if not isinstance(raw_cmds, list):
                    raw_cmds = []
                for step in raw_cmds:
                    if not isinstance(step, dict):
                        continue
                    cmd_name = step.get("command")
                    if isinstance(cmd_name, str) and cmd_name in self.known_commands:
                        self.add_edge(trace_node, f"command:{cmd_name}", "references_command", file=rel)
                    op_name = step.get("operation_id")
                    if isinstance(op_name, str) and op_name in self.known_operations:
                        self.add_edge(trace_node, f"op:{op_name}", "references_operation", file=rel)
                    expect = step.get("expect")
                    if isinstance(expect, dict):
                        raw_events = expect.get("events")
                        if isinstance(raw_events, list):
                            for ev in raw_events:
                                if isinstance(ev, dict):
                                    ev_type = ev.get("type")
                                    if isinstance(ev_type, str) and ev_type in self.known_events:
                                        self.add_edge(trace_node, f"event:{ev_type}", "references_event", file=rel)

        # Generated Swift contract files & their exact contract spec inputs
        gen_script = "scripts/generate_swift_contract.py"
        if self._is_repo_file(gen_script):
            prov_and_harness = [
                rel for rel in tracked
                if (rel.startswith("api/contract/providers/") or rel.startswith("api/contract/harnesses/"))
                and rel.endswith(".json")
            ]
            gen_inputs = {
                "mac/Sources/LeverageKit/Generated/Contract.swift": [
                    reg_rel, oa_rel, "api/contract/hooks.json", "api/contract/readers.json", *prov_and_harness
                ],
                "mac/Sources/LeverageKit/Generated/AgentTools.swift": [
                    reg_rel, oa_rel, "api/contract/roles.json"
                ],
                "mac/Sources/LeverageKit/Generated/GatedAgentTools.swift": [
                    reg_rel, oa_rel, "api/contract/roles.json"
                ],
                "mac/Sources/LeverageKit/Generated/ModelCatalog.swift": [
                    "api/contract/models.json", reg_rel, *prov_and_harness
                ],
                "mac/Tests/StandIns/providers.json": [reg_rel, *prov_and_harness],
            }
            for rel in tracked:
                if rel.startswith("mac/Sources/LeverageKit/Generated/") or rel == "mac/Tests/StandIns/providers.json":
                    self.add_edge(f"file:{gen_script}", f"file:{rel}", "generates", file=gen_script)
                    inputs = gen_inputs.get(rel, [reg_rel])
                    for src_rel in inputs:
                        if self._is_repo_file(src_rel):
                            self.add_edge(f"file:{src_rel}", f"file:{rel}", "generates", file=gen_script)

    def _find_json_refs(self, obj, prefix="#/components/schemas/"):
        refs = set()
        stack = [obj]
        while stack:
            cur = stack.pop()
            if isinstance(cur, dict):
                ref = cur.get("$ref")
                if isinstance(ref, str) and ref.startswith(prefix):
                    refs.add(ref.rsplit("/", 1)[-1])
                stack.extend(cur.values())
            elif isinstance(cur, list):
                stack.extend(cur)
        return refs

    def extract_schemas(self):
        # 1. api/db/structure.sql
        api_sql = "api/db/structure.sql"
        text = self._read_repo_file(api_sql)
        if text:
            current_table = None
            current_cols = []
            current_start = None
            alter_table = None
            for lineno, line in enumerate(text.splitlines(), start=1):
                if current_table is not None:
                    if line.startswith(");"):
                        tid = f"table:api:{current_table}"
                        self.known_tables[("api", current_table)] = tid
                        self.table_by_name[current_table].append(tid)
                        self.add_node(
                            tid,
                            "table",
                            current_table,
                            f"api.{current_table}",
                            file=api_sql,
                            line=current_start,
                            end_line=lineno,
                            unit="api",
                            summary=f"PostgreSQL table api.{current_table} ({len(current_cols)} columns)",
                            metadata={"service": "api", "columns": current_cols},
                        )
                        current_table = None
                        current_cols = []
                    else:
                        col_m = re.match(r"^\s+([a-z_][a-z0-9_]*)\s+", line)
                        if col_m and col_m.group(1).upper() not in ("CONSTRAINT", "PRIMARY", "UNIQUE", "CHECK"):
                            current_cols.append(col_m.group(1))
                    continue

                m_ct = SQL_CREATE_TABLE_RE.match(line)
                if m_ct:
                    current_table = m_ct.group(1)
                    current_cols = []
                    current_start = lineno
                    continue

                m_at = SQL_ALTER_TABLE_RE.match(line)
                if m_at:
                    alter_table = m_at.group(1)
                    continue

                if alter_table:
                    m_fk = SQL_FK_RE.search(line)
                    if m_fk:
                        col, ref_table, ref_col = m_fk.group(1).strip(), m_fk.group(2), m_fk.group(3).strip()
                        self.add_edge(
                            f"table:api:{alter_table}",
                            f"table:api:{ref_table}",
                            "foreign_key",
                            file=api_sql,
                            line=lineno,
                            metadata={"column": col, "ref_column": ref_col},
                            discriminator=f"{col}->{ref_col}",
                            allow_self=True,
                        )
                    if ";" in line:
                        alter_table = None

        # 2. accounts/db/schema.rb
        acc_schema = "accounts/db/schema.rb"
        text = self._read_repo_file(acc_schema)
        if text:
            current_table = None
            current_cols = []
            current_start = None
            for lineno, line in enumerate(text.splitlines(), start=1):
                if current_table is not None:
                    if re.match(r"^\s*end\s*$", line):
                        tid = f"table:accounts:{current_table}"
                        self.known_tables[("accounts", current_table)] = tid
                        self.table_by_name[current_table].append(tid)
                        self.add_node(
                            tid,
                            "table",
                            current_table,
                            f"accounts.{current_table}",
                            file=acc_schema,
                            line=current_start,
                            end_line=lineno,
                            unit="accounts",
                            summary=f"PostgreSQL table accounts.{current_table} ({len(current_cols)} columns)",
                            metadata={"service": "accounts", "columns": current_cols},
                        )
                        current_table = None
                        current_cols = []
                    else:
                        cm = re.search(r"""t\.\w+\s+["']([a-z_][a-z0-9_]*)["']""", line)
                        if cm:
                            current_cols.append(cm.group(1))
                    continue
                m_ct = SCHEMA_RB_TABLE_RE.match(line)
                if m_ct:
                    current_table = m_ct.group(1)
                    current_cols = []
                    current_start = lineno
                    continue
                m_fk = SCHEMA_RB_FK_RE.match(line)
                if m_fk:
                    src_t, dst_t = m_fk.group(1), m_fk.group(2)
                    col_m = re.search(r"""column:\s*["']([a-z_][a-z0-9_]*)["']""", line)
                    pk_m = re.search(r"""primary_key:\s*["']([a-z_][a-z0-9_]*)["']""", line)
                    col = col_m.group(1) if col_m else f"{singularize_simple(dst_t)}_id"
                    ref_col = pk_m.group(1) if pk_m else "id"
                    self.add_edge(
                        f"table:accounts:{src_t}",
                        f"table:accounts:{dst_t}",
                        "foreign_key",
                        file=acc_schema,
                        line=lineno,
                        metadata={"column": col, "ref_column": ref_col},
                        discriminator=f"{col}->{ref_col}",
                        allow_self=True,
                    )

    def extract_routes_and_transitions(self):
        # 1. api/lib/leverage/http/route_table.rb
        rt_rel = "api/lib/leverage/http/route_table.rb"
        text = self._read_repo_file(rt_rel)
        if text:
            route_re = re.compile(r"""["']([a-z0-9_]+)["']\s*=>\s*["']([a-z0-9_/]+)#([a-z0-9_]+)["']""")
            for lineno, line in enumerate(text.splitlines(), start=1):
                m = route_re.search(line)
                if not m:
                    continue
                op_id, ctrl_path, action = m.group(1), m.group(2), m.group(3)
                ctrl_file = f"api/app/controllers/{ctrl_path}_controller.rb"
                route_id = f"route:api:{op_id}"
                self.add_node(
                    route_id,
                    "route",
                    f"{ctrl_path}#{action}",
                    f"api:{op_id} -> {ctrl_path}#{action}",
                    file=rt_rel,
                    line=lineno,
                    unit="api",
                    summary=f"Route for {op_id}: {ctrl_path}_controller.rb#{action}",
                    metadata={"operation_id": op_id, "controller": ctrl_path, "action": action},
                )
                self.add_edge(f"op:{op_id}", route_id, "routed_to", file=rt_rel, line=lineno)
                if self._is_repo_file(ctrl_file):
                    self.add_edge(route_id, f"file:{ctrl_file}", "handled_by", file=rt_rel, line=lineno)
                    self.add_edge(f"op:{op_id}", f"file:{ctrl_file}", "handled_by", file=rt_rel, line=lineno)

        # 2. api/lib/leverage/transitions/table.rb -> entries/<command>.rb
        tt_rel = "api/lib/leverage/transitions/table.rb"
        text = self._read_repo_file(tt_rel)
        if text:
            for cmd in sorted(self.known_commands):
                entry_rel = f"api/lib/leverage/transitions/entries/{cmd}.rb"
                if self._is_repo_file(entry_rel):
                    self.add_edge(f"command:{cmd}", f"file:{entry_rel}", "handled_by", file=tt_rel)

        # 3. accounts/config/routes.rb (basic controller references)
        acc_routes = "accounts/config/routes.rb"
        text = self._read_repo_file(acc_routes)
        if text:
            to_re = re.compile(r"""(?:get|post|put|patch|delete|root)\s+["']([^"']+)["'](?:\s*,\s*to:\s*["']([a-z0-9_/]+)#([a-z0-9_]+)["'])?""")
            for lineno, line in enumerate(text.splitlines(), start=1):
                m = to_re.search(line)
                if m and m.group(2):
                    path_str, ctrl, act = m.group(1), m.group(2), m.group(3)
                    route_id = f"route:accounts:{ctrl}#{act}"
                    self.add_node(
                        route_id,
                        "route",
                        f"{ctrl}#{act}",
                        f"accounts:{path_str} -> {ctrl}#{act}",
                        file=acc_routes,
                        line=lineno,
                        unit="accounts",
                        summary=f"Accounts route {path_str} -> {ctrl}#{act}",
                    )
                    ctrl_file = f"accounts/app/controllers/{ctrl}_controller.rb"
                    if self._is_repo_file(ctrl_file):
                        self.add_edge(route_id, f"file:{ctrl_file}", "handled_by", file=acc_routes, line=lineno)

    # --- Per-file extraction -----------------------------------------------

    def extract_file(self, rel, text, unit, language, role):
        file_node = f"file:{rel}"
        lines = text.splitlines()
        summary = self._file_summary(rel, lines, language, role)
        self.add_node(
            file_node,
            "file",
            PurePosixPath(rel).name,
            rel,
            file=rel,
            line=1,
            end_line=len(lines),
            unit=unit,
            summary=summary,
            metadata={"language": language, "role": role, "lines": len(lines)},
        )
        self.add_edge(file_node, f"unit:{unit}", "belongs_to", file=rel)

        # Cross-cutting citations (requirements, ADRs, architecture rules)
        self._extract_citations(file_node, rel, text, role)

        if language == "ruby":
            self._extract_ruby(file_node, rel, text, unit, role)
        elif language == "swift":
            self._extract_swift(file_node, rel, text, unit, role)
        elif language == "python":
            self._extract_python(file_node, rel, text, unit, role)
        elif language == "shell":
            self._extract_shell(file_node, rel, text, unit, role)
        elif language == "javascript":
            self._extract_js(file_node, rel, text, unit, role)
        elif language == "markdown":
            self._extract_markdown(file_node, rel, text, unit, role)

    def _file_summary(self, rel, lines, language, role):
        for line in lines[:12]:
            s = line.strip()
            if not s or s.startswith("#!") or s.startswith("frozen_string_literal"):
                continue
            if language == "markdown" and s.startswith("# "):
                return s[2:].strip()[:160]
            if language in ("ruby", "python", "shell") and s.startswith("#"):
                txt = s.lstrip("#").strip()
                if txt and not txt.startswith("rubocop:") and not txt.startswith("noqa"):
                    return txt[:160]
            if language == "swift" and (s.startswith("///") or s.startswith("//")):
                txt = s.lstrip("/").strip()
                if txt:
                    return txt[:160]
            if language == "python" and s.startswith('"""'):
                txt = s.strip('"').strip()
                if txt:
                    return txt[:160]
        return f"{role} ({language})"

    def _extract_citations(self, file_node, rel, text, role):
        # Skip massive changelog or golden trace payloads for citation noise
        if rel == "CHANGELOG.md" or rel.startswith("api/contract/traces/"):
            return
        for req in set(REQ_ID_RE.findall(text)):
            if req in self.known_reqs:
                self.add_edge(file_node, f"req:{req}", "cites_requirement", file=rel)
        for ar in set(AR_ID_RE.findall(text)):
            if ar in self.known_rules:
                self.add_edge(file_node, f"rule:{ar}", "cites_rule", file=rel)
        for num in set(ADR_REF_RE.findall(text)):
            adr_id = f"ADR-{int(num):04d}"
            if adr_id in self.known_adrs and rel != f"docs/adr/{int(num):04d}-":
                if not rel.startswith(f"docs/adr/{int(num):04d}-"):
                    self.add_edge(file_node, f"adr:{adr_id}", "cites_adr", file=rel)

    def _extract_ruby(self, file_node, rel, text, unit, role):
        # Track nested module/class scope using indentation heuristic
        scope_stack = []  # [(indent, name, kind)]
        singleton_indents = []  # [indent] for active `class << self` blocks
        norm_rel = _strip_non_utf8_prefix(rel)
        service = "accounts" if norm_rel.startswith("accounts/") else ("hosting" if norm_rel.startswith("hosting/") else "api")
        in_doc = False
        is_model = norm_rel.startswith(("api/app/models/", "accounts/app/models/"))
        is_controller = norm_rel.startswith(("api/app/controllers/", "accounts/app/controllers/"))
        is_entry = norm_rel.startswith("api/lib/leverage/transitions/entries/")
        current_class_node = None

        for lineno, line in enumerate(text.splitlines(), start=1):
            if in_doc:
                if line.startswith("=end"):
                    in_doc = False
                continue
            if line.startswith("=begin"):
                in_doc = True
                continue
            stripped = line.strip()
            if not stripped or stripped.startswith("#"):
                continue

            indent = len(line) - len(line.lstrip(" "))
            if stripped == "end" or stripped.startswith("end "):
                while singleton_indents and singleton_indents[-1] >= indent:
                    singleton_indents.pop()
                while scope_stack and scope_stack[-1][0] >= indent:
                    scope_stack.pop()
                continue

            # class << self
            if RUBY_SINGLETON_CLASS_RE.match(line):
                if not RUBY_ONELINE_END_RE.search(line):
                    singleton_indents.append(indent)
                continue

            # require / require_relative
            for m in RUBY_LOAD_RE.finditer(line):
                method = m.group(1).split()[0].split("(")[0]
                target = m.group(3)
                if method == "require_relative":
                    resolved = _resolve_rel_graph_path(rel, target)
                    if resolved:
                        resolved_rb = resolved if resolved.endswith(".rb") else (resolved + ".rb")
                        if self._is_repo_file(resolved_rb):
                            self.add_edge(file_node, f"file:{resolved_rb}", "imports", file=rel, line=lineno)

            # module
            m_mod = RUBY_MODULE_RE.match(line)
            if m_mod:
                while singleton_indents and singleton_indents[-1] >= indent:
                    singleton_indents.pop()
                while scope_stack and scope_stack[-1][0] >= indent:
                    scope_stack.pop()
                name = m_mod.group(2)
                qname = "::".join([s[1] for s in scope_stack] + [name])
                sym_id = f"sym:{rel}:{qname}"
                self.add_node(sym_id, "symbol", name, qname, file=rel, line=lineno, unit=unit, summary=f"Ruby module {qname}", metadata={"symbol_kind": "module", "language": "ruby"})
                self.add_edge(sym_id, file_node, "defined_in", file=rel, line=lineno)
                self.file_symbols[rel].append(sym_id)
                self.symbol_by_qname[qname] = sym_id
                self.ruby_const_by_qname[qname] = sym_id
                if not RUBY_ONELINE_END_RE.search(line):
                    scope_stack.append((indent, name, "module"))
                continue

            # class
            m_cls = RUBY_CLASS_RE.match(line)
            if m_cls:
                while singleton_indents and singleton_indents[-1] >= indent:
                    singleton_indents.pop()
                while scope_stack and scope_stack[-1][0] >= indent:
                    scope_stack.pop()
                name = m_cls.group(2)
                super_name = m_cls.group(3)
                qname = "::".join([s[1] for s in scope_stack] + [name])
                sym_id = f"sym:{rel}:{qname}"
                self.add_node(
                    sym_id,
                    "symbol",
                    name,
                    qname,
                    file=rel,
                    line=lineno,
                    unit=unit,
                    summary=f"Ruby class {qname}" + (f" < {super_name}" if super_name else ""),
                    metadata={"symbol_kind": "class", "language": "ruby", "superclass": super_name},
                )
                self.add_edge(sym_id, file_node, "defined_in", file=rel, line=lineno)
                self.file_symbols[rel].append(sym_id)
                self.symbol_by_qname[qname] = sym_id
                self.ruby_const_by_qname[qname] = sym_id
                current_class_node = sym_id
                if not RUBY_ONELINE_END_RE.search(line):
                    scope_stack.append((indent, name, "class"))
                # ActiveRecord model -> table
                if is_model and super_name in ("ApplicationRecord", "ActiveRecord::Base"):
                    inferred = pluralize_simple(re.sub(r"(?<!^)(?=[A-Z])", "_", name).lower())
                    tid = self.known_tables.get((service, inferred))
                    if tid:
                        self.add_edge(file_node, tid, "maps_table", file=rel, line=lineno)
                        self.add_edge(sym_id, tid, "maps_table", file=rel, line=lineno)
                # Transition entry class -> command
                if is_entry:
                    cmd_name = PurePosixPath(rel).stem
                    if cmd_name in self.known_commands:
                        self.add_edge(f"command:{cmd_name}", sym_id, "handled_by", file=rel, line=lineno)
                continue

            # def
            m_def = RUBY_DEF_RE.match(line)
            if m_def:
                is_self = bool(m_def.group(2)) or bool(singleton_indents)
                name = m_def.group(3)
                sep = "." if is_self else "#"
                prefix = "::".join(s[1] for s in scope_stack)
                qname = f"{prefix}{sep}{name}" if prefix else name
                sym_id = f"sym:{rel}:{qname}:{lineno}"
                # Keep top-level/class methods; skip overly generic boilerplate only if needed
                if role != "test" or name.startswith("test_"):
                    self.add_node(
                        sym_id,
                        "symbol",
                        name,
                        qname,
                        file=rel,
                        line=lineno,
                        unit=unit,
                        summary=f"Ruby method {qname}",
                        metadata={"symbol_kind": "method", "language": "ruby", "class_method": is_self},
                    )
                    self.add_edge(sym_id, file_node, "defined_in", file=rel, line=lineno)
                    self.file_symbols[rel].append(sym_id)
                # Controller run("op", "cmd") on same line
                if is_controller:
                    m_run = RUBY_RUN_OP_RE.search(line)
                    if m_run:
                        op_id, cmd = m_run.group(1), m_run.group(2)
                        if op_id in self.known_operations:
                            self.add_edge(f"op:{op_id}", sym_id, "handled_by", file=rel, line=lineno)
                        if cmd in self.known_commands:
                            self.add_edge(file_node, f"command:{cmd}", "dispatches_command", file=rel, line=lineno)
                continue

            # Explicit self.table_name
            if is_model:
                m_tn = RUBY_TABLE_NAME_RE.match(line)
                if m_tn:
                    tid = self.known_tables.get((service, m_tn.group(1)))
                    if tid:
                        self.add_edge(file_node, tid, "maps_table", file=rel, line=lineno)
                        if current_class_node:
                            self.add_edge(current_class_node, tid, "maps_table", file=rel, line=lineno)
                m_assoc = RUBY_ASSOC_RE.match(line)
                if m_assoc:
                    assoc_name = m_assoc.group(2)
                    cand = pluralize_simple(assoc_name) if m_assoc.group(1) in ("belongs_to", "has_one") else assoc_name
                    tid = self.known_tables.get((service, cand))
                    if tid:
                        self.add_edge(file_node, tid, "references_table", file=rel, line=lineno)

            # Controller run("op", "cmd") multi-line
            if is_controller:
                m_run = RUBY_RUN_OP_RE.search(line)
                if m_run:
                    op_id, cmd = m_run.group(1), m_run.group(2)
                    if op_id in self.known_operations:
                        self.add_edge(f"op:{op_id}", file_node, "handled_by", file=rel, line=lineno)
                    if cmd in self.known_commands:
                        self.add_edge(file_node, f"command:{cmd}", "dispatches_command", file=rel, line=lineno)

            # Mixins (recorded for later resolution)
            m_mix = RUBY_MIXIN_RE.match(line)
            if m_mix and current_class_node:
                self.nodes[current_class_node]["metadata"].setdefault("mixins", []).append(m_mix.group(2))

            # Event string references (e.g. emit("task.claimed", ...))
            for ev in RUBY_EVENT_STR_RE.findall(line):
                if ev in self.known_events:
                    edge_kind = "emits_event" if (is_entry or "emit" in line) else "references_event"
                    self.add_edge(file_node, f"event:{ev}", edge_kind, file=rel, line=lineno)

        # Event names inside Ruby %w[...] / %W[...] word arrays (paired delimiters)
        for m_wa in RUBY_WORD_ARRAY_RE.finditer(text):
            body = next((g for g in m_wa.groups() if g is not None), "")
            for tok in body.split():
                if tok in self.known_events:
                    self.add_edge(file_node, f"event:{tok}", "references_event", file=rel)

        # Qualified Ruby constant references (e.g. Leverage::Holds, Leverage::Reads::Board)
        refs = set(RUBY_QUALIFIED_CONST_RE.findall(text))
        if refs:
            self.nodes[file_node]["metadata"]["ruby_refs"] = sorted(refs)

        # Table references via ActiveRecord model names in transitions/reads/lib
        if role == "source" and not is_model:
            non_rescue_code = _ruby_non_rescue_code(text)
            for (svc, tname), tid in self.known_tables.items():
                if svc != service:
                    continue
                model_cls = snake_to_pascal(singularize_simple(tname))
                if len(model_cls) < 3:
                    continue
                esc = re.escape(model_cls)
                if re.search(
                    rf"\b{esc}\.(?:(?:where|find|find_by|create|insert|update|delete|destroy|lock|joins|select|count|order|first|last|all|pluck|upsert|includes|new)\b|exists\?(?!\w))",
                    text,
                ) or re.search(rf"(?<!\w::)\b{esc}\s*=>", non_rescue_code):
                    self.add_edge(file_node, tid, "references_table", file=rel)

    def _extract_swift(self, file_node, rel, text, unit, role):
        blanked = swift_blanked_lines(text)
        brace_depth = 0
        type_stack = []  # [(open_depth, name)]
        imported_units = set()
        prev_test_attr = False

        for lineno, line in enumerate(blanked, start=1):
            stripped = line.strip()
            if not stripped:
                continue

            # Imports
            for stmt in line.split(";"):
                m_imp = SWIFT_IMPORT_RE.match(stmt)
                if m_imp:
                    mod = m_imp.group(1)
                    if mod in self.units:
                        imported_units.add(mod)
                        self.add_edge(file_node, f"unit:{mod}", "imports", file=rel, line=lineno)

            line_has_test_attr = bool(re.search(r"@Test\b", line))

            # Type declarations
            m_type = SWIFT_TYPE_RE.match(line)
            if m_type:
                kind_kw, name, conform = m_type.group(1), m_type.group(2), m_type.group(3)
                parent_prefix = ".".join(t[1] for t in type_stack)
                qname = f"{parent_prefix}.{name}" if (parent_prefix and kind_kw != "extension") else name
                sym_id = f"sym:{rel}:{kind_kw}:{qname}:{lineno}"
                conformances = []
                if conform:
                    for part in conform.split(","):
                        cname = part.strip().split("<", 1)[0].strip()
                        if cname and re.match(r"^[A-Z][A-Za-z0-9_.]*$", cname):
                            conformances.append(cname)
                self.add_node(
                    sym_id,
                    "symbol",
                    name,
                    f"{unit}.{qname}",
                    file=rel,
                    line=lineno,
                    unit=unit,
                    summary=f"Swift {kind_kw} {qname}" + (f": {', '.join(conformances[:4])}" if conformances else ""),
                    metadata={
                        "symbol_kind": kind_kw,
                        "language": "swift",
                        "conformances": conformances,
                    },
                )
                self.add_edge(sym_id, file_node, "defined_in", file=rel, line=lineno)
                self.file_symbols[rel].append(sym_id)
                if kind_kw != "extension":
                    self.swift_type_by_name[name].append((sym_id, rel, unit))
                if line.count("{") > line.count("}"):
                    type_stack.append((brace_depth + line.count("{") - line.count("}"), name))
                prev_test_attr = False
            else:
                m_fn = SWIFT_FUNC_RE.match(line)
                if m_fn and (role != "test" or m_fn.group(1).startswith("test") or line_has_test_attr or prev_test_attr):
                    fn_name = m_fn.group(1)
                    parent_prefix = ".".join(t[1] for t in type_stack)
                    qname = f"{parent_prefix}.{fn_name}" if parent_prefix else fn_name
                    sym_id = f"sym:{rel}:func:{qname}:{lineno}"
                    self.add_node(
                        sym_id,
                        "symbol",
                        fn_name,
                        f"{unit}.{qname}",
                        file=rel,
                        line=lineno,
                        unit=unit,
                        summary=f"Swift func {qname}",
                        metadata={"symbol_kind": "func", "language": "swift"},
                    )
                    self.add_edge(sym_id, file_node, "defined_in", file=rel, line=lineno)
                    self.file_symbols[rel].append(sym_id)
                    prev_test_attr = False
                elif line_has_test_attr:
                    prev_test_attr = True
                elif not stripped.startswith("@"):
                    prev_test_attr = False

            # Operation invocations (.claimNextTask etc.)
            for m_op in SWIFT_TRANSPORT_OP_RE.finditer(line):
                op_id = self.camel_to_op.get(m_op.group(1))
                if op_id:
                    self.add_edge(file_node, f"op:{op_id}", "calls_operation", file=rel, line=lineno)

            # Brace tracking
            brace_depth += line.count("{") - line.count("}")
            if brace_depth < 0:
                brace_depth = 0
            while type_stack and brace_depth < type_stack[-1][0]:
                type_stack.pop()

        # Also catch explicit Operation.<case>, ToolRequest(operation: .<case>), multi-line
        # transport calls, and caller-scoped downstream Swift client calls (api.heartbeatTask(...))
        norm_rel = _strip_non_utf8_prefix(rel)
        if not norm_rel.startswith("mac/Sources/LeverageKit/Generated/"):
            joined_blanked = "\n".join(blanked)
            direct_ops = set()
            for m_op in re.finditer(
                r"(?:Operation|command|read)\s*\(\s*\.([a-z][A-Za-z0-9]*)\b|\boperation\s*:\s*\.([a-z][A-Za-z0-9]*)\b",
                joined_blanked,
            ):
                tok = m_op.group(1) or m_op.group(2)
                op_id = self.camel_to_op.get(tok)
                if op_id:
                    direct_ops.add(op_id)
                    self.add_edge(file_node, f"op:{op_id}", "calls_operation", file=rel)

            allowed_tags = _allowed_op_tags_for_swift(unit, norm_rel)

            def _op_tag_allowed(op_id):
                if not allowed_tags:
                    return False
                op_meta = self.known_operations.get(op_id) or {}
                tag = op_meta.get("tag")
                return (tag is None) or (tag in allowed_tags)

            # In MCP/Kit files and test files referencing HTTP/MCP contract types, bare
            # enum-case checks (e.g. case .heartbeatTask, == .heartbeatTask) directly
            # reference ContractOperation cases when compatible with the unit's caller tag.
            has_contract_op_context = bool(
                re.search(
                    r"\b(?:ContractOperation|HTTPTransport|AgentClient|OwnerClient|ToolRequest|ToolCatalog|HeldWork|AgentTools|FakeAgentAPI|FakeOwnerAPI|RunnerTestHarness|BuilderFlow)\b",
                    joined_blanked,
                )
            )
            if unit in ("LeverageMCP", "LeverageKit") or (role == "test" and has_contract_op_context):
                for m_ev in SWIFT_ENUM_CASE_RE.finditer(joined_blanked):
                    op_id = self.camel_to_op.get(m_ev.group(1))
                    if op_id and op_id not in direct_ops and _op_tag_allowed(op_id):
                        edge_kind = "calls_operation" if unit == "LeverageMCP" else "uses_operation"
                        self.add_edge(file_node, f"op:{op_id}", edge_kind, file=rel)

            # Downstream Swift client method calls & protocol declarations (e.g. api.heartbeatTask(...)).
            # Concrete LeverageKit transport clients (which call transport.command/read directly)
            # already emit exact calls_operation edges, so skip heuristic method-name matching on them
            # (prevents e.g. OwnerClient.addComment -> add_task_comment from matching agent op add_comment).
            is_concrete_transport_client = (unit == "LeverageKit" and bool(direct_ops))
            if allowed_tags and not is_concrete_transport_client:
                for m_call in re.finditer(r"(?:(?<=\.)|\bfunc\s+)([a-z][A-Za-z0-9]*)\s*\(", joined_blanked):
                    op_id = self.camel_to_op.get(m_call.group(1))
                    if op_id and op_id not in direct_ops and _op_tag_allowed(op_id):
                        self.add_edge(file_node, f"op:{op_id}", "uses_operation", file=rel)
            # Detect event string literals in Swift (e.g. "task.claimed")
            for ev in RUBY_EVENT_STR_RE.findall(text):
                if ev in self.known_events:
                    self.add_edge(file_node, f"event:{ev}", "references_event", file=rel)
            # Detect generated Swift EventType enum cases (e.g. .reviewFailed, .taskSubmitted)
            for m_ev in SWIFT_ENUM_CASE_RE.finditer(joined_blanked):
                ev_type = self.camel_to_event.get(m_ev.group(1))
                if ev_type:
                    self.add_edge(file_node, f"event:{ev_type}", "references_event", file=rel)

        # Store candidate Swift type tokens for Pass-2 cross-file type resolution
        if not norm_rel.startswith("mac/Sources/LeverageKit/Generated/"):
            # UpperCamelCase tokens with >= 5 chars to avoid noise like UUID/Date/View/Text
            tokens = set(re.findall(r"\b([A-Z][A-Za-z0-9]{4,})\b", "\n".join(blanked)))
            if tokens:
                self.nodes[file_node]["metadata"]["_swift_tokens"] = sorted(tokens)

    def _extract_python(self, file_node, rel, text, unit, role):
        try:
            tree = ast.parse(text, filename=rel)
        except SyntaxError:
            return
        for node in ast.walk(tree):
            if isinstance(node, ast.ClassDef):
                sym_id = f"sym:{rel}:{node.name}"
                self.add_node(
                    sym_id,
                    "symbol",
                    node.name,
                    f"{rel}:{node.name}",
                    file=rel,
                    line=node.lineno,
                    end_line=getattr(node, "end_lineno", node.lineno),
                    unit=unit,
                    summary=f"Python class {node.name}",
                    metadata={"symbol_kind": "class", "language": "python"},
                )
                self.add_edge(sym_id, file_node, "defined_in", file=rel, line=node.lineno)
                self.file_symbols[rel].append(sym_id)
            elif isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
                # Only top-level functions (or test methods) to keep graph crisp
                if node.col_offset == 0 or (role == "test" and node.name.startswith("test_")):
                    sym_id = f"sym:{rel}:{node.name}:{node.lineno}"
                    self.add_node(
                        sym_id,
                        "symbol",
                        node.name,
                        f"{rel}:{node.name}",
                        file=rel,
                        line=node.lineno,
                        end_line=getattr(node, "end_lineno", node.lineno),
                        unit=unit,
                        summary=f"Python def {node.name}",
                        metadata={"symbol_kind": "function", "language": "python"},
                    )
                    self.add_edge(sym_id, file_node, "defined_in", file=rel, line=node.lineno)
                    self.file_symbols[rel].append(sym_id)
            elif isinstance(node, ast.Call):
                # Leverage sibling loader pattern: _load_sibling("check_rules")
                if isinstance(node.func, ast.Name) and node.func.id == "_load_sibling" and node.args:
                    arg0 = node.args[0]
                    if isinstance(arg0, ast.Constant) and isinstance(arg0.value, str):
                        sib = _resolve_rel_graph_path(rel, arg0.value + ".py")
                        if sib and self._is_repo_file(sib):
                            self.add_edge(file_node, f"file:{sib}", "imports", file=rel, line=node.lineno)
            elif isinstance(node, (ast.Import, ast.ImportFrom)):
                mod_names = []
                if isinstance(node, ast.Import):
                    mod_names = [a.name for a in node.names]
                elif node.module:
                    mod_names = [node.module]
                for mod in mod_names:
                    cand = _resolve_rel_graph_path(rel, mod.replace(".", "/") + ".py")
                    if cand and self._is_repo_file(cand):
                        self.add_edge(file_node, f"file:{cand}", "imports", file=rel, line=node.lineno)

        # Repo file path references in scripts (e.g. api/contract/registry.json, docs/PRD.md)
        for ref_path in set(REPO_PATH_RE.findall(text)):
            if ref_path != rel and self._is_repo_file(ref_path):
                self.add_edge(file_node, f"file:{ref_path}", "references_file", file=rel)

    def _extract_shell(self, file_node, rel, text, unit, role):
        for lineno, line in enumerate(text.splitlines(), start=1):
            m = SH_FUNC_RE.match(line)
            if m:
                fn = m.group(1)
                sym_id = f"sym:{rel}:{fn}:{lineno}"
                self.add_node(sym_id, "symbol", fn, f"{rel}:{fn}", file=rel, line=lineno, unit=unit, summary=f"Shell function {fn}", metadata={"symbol_kind": "function", "language": "shell"})
                self.add_edge(sym_id, file_node, "defined_in", file=rel, line=lineno)
        for ref_path in set(REPO_PATH_RE.findall(text)):
            if ref_path != rel and self._is_repo_file(ref_path):
                self.add_edge(file_node, f"file:{ref_path}", "references_file", file=rel)

    def _extract_js(self, file_node, rel, text, unit, role):
        for lineno, line in enumerate(text.splitlines(), start=1):
            if line.strip().startswith("//"):
                continue
            for rx, sk in ((JS_CLASS_RE, "class"), (JS_FUNC_RE, "function")):
                m = rx.match(line)
                if m:
                    name = m.group(1)
                    sym_id = f"sym:{rel}:{name}:{lineno}"
                    self.add_node(sym_id, "symbol", name, f"{rel}:{name}", file=rel, line=lineno, unit=unit, summary=f"JS {sk} {name}", metadata={"symbol_kind": sk, "language": "javascript"})
                    self.add_edge(sym_id, file_node, "defined_in", file=rel, line=lineno)
            for m in JS_IMPORT_RE.finditer(line):
                target = m.group(1)
                if target.startswith("."):
                    for ext in ("", ".js", ".mjs", ".cjs"):
                        cand = _resolve_rel_graph_path(rel, target + ext)
                        if cand and self._is_repo_file(cand):
                            self.add_edge(file_node, f"file:{cand}", "imports", file=rel, line=lineno)
                            break

    def _extract_markdown(self, file_node, rel, text, unit, role):
        if rel == "CHANGELOG.md":
            return
        for target in set(MD_LINK_RE.findall(text)):
            if "://" in target or target.startswith(("mailto:", "#")):
                continue
            decoded_bytes = urllib.parse.unquote_to_bytes(target)
            resolved = _resolve_rel_graph_path(rel, decoded_bytes)
            if resolved and self._is_repo_file(resolved):
                if resolved != rel:
                    self.add_edge(file_node, f"file:{resolved}", "links_to", file=rel)
                continue
            lit_resolved = _resolve_rel_graph_path(rel, target)
            if lit_resolved and lit_resolved != resolved and lit_resolved != rel and self._is_repo_file(lit_resolved):
                self.add_edge(file_node, f"file:{lit_resolved}", "links_to", file=rel)

    # --- Pass 2: cross-file symbol, inheritance, and test resolution -------

    def resolve_cross_links(self, tracked):
        tracked_set = set(tracked)

        # 1. Ruby qualified constant references & superclass/mixins
        for nid, node in list(self.nodes.items()):
            meta = node["metadata"]
            if node["kind"] == "file" and "ruby_refs" in meta:
                for qref in meta.pop("ruby_refs"):
                    target = self.ruby_const_by_qname.get(qref)
                    if target and self.nodes[target]["file"] != node["file"]:
                        self.add_edge(nid, target, "references_symbol", file=node["file"])
                        self.add_edge(nid, f"file:{self.nodes[target]['file']}", "references_file", file=node["file"])
            elif node["kind"] == "symbol" and meta.get("language") == "ruby":
                sup = meta.get("superclass")
                if sup and sup in self.ruby_const_by_qname:
                    self.add_edge(nid, self.ruby_const_by_qname[sup], "inherits", file=node["file"], line=node["line"])
                for mix in meta.get("mixins", []):
                    if mix in self.ruby_const_by_qname:
                        self.add_edge(nid, self.ruby_const_by_qname[mix], "includes", file=node["file"], line=node["line"])

        # 2. Swift cross-file type references & protocol conformances
        # Only resolve unambiguously-named Swift types defined in Leverage product units
        unique_swift_types = {}
        for tname, entries in self.swift_type_by_name.items():
            # Keep product-unit definitions; allow up to 2 defs if distinct units
            prod_entries = [
                e for e in entries
                if not (_decode_repo_rel_path(e[1]) or b"").startswith(b"mac/Tests/")
            ]
            if len(prod_entries) == 1:
                unique_swift_types[tname] = prod_entries[0]  # (sym_id, rel, unit)

        for nid, node in list(self.nodes.items()):
            meta = node["metadata"]
            if node["kind"] == "symbol" and meta.get("language") == "swift":
                for conf in meta.get("conformances", []):
                    short = conf.rsplit(".", 1)[-1]
                    if short in unique_swift_types:
                        t_sym, t_rel, _ = unique_swift_types[short]
                        if t_sym != nid:
                            self.add_edge(nid, t_sym, "conforms_to", file=node["file"], line=node["line"])
            elif node["kind"] == "file" and "_swift_tokens" in meta:
                tokens = meta.pop("_swift_tokens")
                src_unit = node["unit"]
                allowed_units = {src_unit}
                if src_unit in self.units:
                    allowed_units |= self.units[src_unit][1]
                for tok in tokens:
                    if tok in unique_swift_types:
                        t_sym, t_rel, t_unit = unique_swift_types[tok]
                        if t_rel != node["file"] and t_unit in allowed_units:
                            edge_kind = "tests" if meta.get("role") == "test" else "references_symbol"
                            self.add_edge(nid, t_sym, edge_kind, file=node["file"])
                            if meta.get("role") == "test":
                                self.add_edge(nid, f"file:{t_rel}", "tests", file=node["file"])
                            else:
                                self.add_edge(nid, f"file:{t_rel}", "references_file", file=node["file"])

        # 3. Convention-based test -> source file links
        for rel in tracked:
            fnode = self.nodes.get(f"file:{rel}")
            if not fnode or fnode["metadata"].get("role") != "test":
                continue
            raw_rel = _decode_repo_rel_path(rel)
            if not raw_rel:
                continue
            name_bytes = posixpath.basename(raw_rel)
            name = PurePosixPath(_strip_non_utf8_prefix(rel)).name
            candidates = []
            # Python: scripts/test_foo.py -> scripts/foo.py (byte-safe for non-UTF-8 keys)
            if name_bytes.startswith(b"test_") and name_bytes.endswith(b".py"):
                base = _sibling_graph_path(rel, lambda nb: nb[len(b"test_"):])
                if base:
                    candidates.append(base)
                # Package-scoped tests under mcp/<pkg>/tests/test_*.py -> mcp/<pkg>/**/*.py
                if raw_rel.startswith(b"mcp/") and b"/tests/" in raw_rel:
                    pkg_prefix_b = raw_rel.split(b"/tests/", 1)[0] + b"/"
                    for other_rel in tracked:
                        other_raw = _decode_repo_rel_path(other_rel)
                        if (
                            other_raw
                            and other_raw.startswith(pkg_prefix_b)
                            and other_raw.endswith(b".py")
                            and b"/tests/" not in other_raw
                        ):
                            candidates.append(other_rel)
            # Shell: scripts/test_foo.sh -> scripts/foo.sh or scripts/foo.py
            if name_bytes.startswith(b"test_") and name_bytes.endswith(b".sh"):
                cand_sh = _sibling_graph_path(rel, lambda nb: nb[len(b"test_"):-3] + b".sh")
                cand_py = _sibling_graph_path(rel, lambda nb: nb[len(b"test_"):-3] + b".py")
                if cand_sh:
                    candidates.append(cand_sh)
                if cand_py:
                    candidates.append(cand_py)
            # Ruby: <unit>/test/<subpath>/<name>_test.rb -> lib/ or app/ (byte-safe)
            if name_bytes.endswith(b"_test.rb") and b"/test/" in raw_rel:
                prefix_b, rest_b = raw_rel.split(b"/test/", 1)
                stem_path_b = rest_b[:-len(b"_test.rb")] + b".rb"
                ruby_raw_cands = [
                    prefix_b + b"/lib/" + stem_path_b,
                    prefix_b + b"/lib/leverage/" + stem_path_b,
                    prefix_b + b"/lib/hosting/" + stem_path_b,
                    prefix_b + b"/app/" + stem_path_b,
                    prefix_b + b"/app/models/" + stem_path_b,
                    prefix_b + b"/app/controllers/" + stem_path_b,
                ]
                if rest_b.startswith(b"engine/entries/"):
                    entry_stem_b = rest_b[len(b"engine/entries/"):-len(b"_test.rb")] + b".rb"
                    ruby_raw_cands.append(prefix_b + b"/lib/leverage/transitions/entries/" + entry_stem_b)
                elif rest_b.startswith(b"engine/"):
                    eng_stem_b = rest_b[len(b"engine/"):-len(b"_test.rb")] + b".rb"
                    ruby_raw_cands.extend([
                        prefix_b + b"/lib/leverage/" + eng_stem_b,
                        prefix_b + b"/lib/leverage/transitions/" + eng_stem_b,
                        prefix_b + b"/lib/leverage/rules/" + eng_stem_b,
                        prefix_b + b"/lib/leverage/reads/" + eng_stem_b,
                    ])
                elif rest_b.startswith(b"interfaces/"):
                    iface_stem_b = rest_b[len(b"interfaces/"):-len(b"_test.rb")] + b".rb"
                    ruby_raw_cands.extend([
                        prefix_b + b"/lib/leverage/http/" + iface_stem_b,
                        prefix_b + b"/lib/leverage/reads/" + iface_stem_b,
                        prefix_b + b"/app/controllers/v1/agent/" + iface_stem_b,
                        prefix_b + b"/app/controllers/v1/owner/" + iface_stem_b,
                    ])
                for cb in ruby_raw_cands:
                    candidates.append(_encode_git_path(cb))
            # Swift: mac/Tests/<Target>Tests/<Name>Tests.swift -> mac/Sources/<Target>/<Name>.swift (byte-safe)
            if raw_rel.startswith(b"mac/Tests/") and name_bytes.endswith(b"Tests.swift"):
                raw_parts = raw_rel.split(b"/")
                if len(raw_parts) >= 4 and raw_parts[2].endswith(b"Tests"):
                    target_b = raw_parts[2][:-len(b"Tests")]
                    src_name_b = name_bytes[:-len(b"Tests.swift")] + b".swift"
                    candidates.append(_encode_git_path(b"mac/Sources/" + target_b + b"/" + src_name_b))
            for cand in candidates:
                if cand in tracked_set:
                    self.add_edge(f"file:{rel}", f"file:{cand}", "tests", file=rel)

    # --- Build & Persist ---------------------------------------------------

    def build_full(
        self,
        tracked=None,
        file_stats=None,
        files_fp=None,
        full_fp=None,
        head_sha=None,
        file_bytes=None,
    ):
        if tracked is None or file_stats is None or files_fp is None or full_fp is None or file_bytes is None:
            try:
                root_fd = _open_root_dir_fd(self.root)
            except OSError as exc:
                if exc.errno in _FD_EXHAUSTION_ERRNOS:
                    raise
                raise ValueError(f"Unable to open repository root directory {self.root}: {exc}") from exc
            try:
                if tracked is None:
                    tracked = git_tracked_files(self.root, root_fd=root_fd)
                if head_sha is None:
                    head_sha = git_head_sha(self.root, root_fd=root_fd)
                if file_stats is None or files_fp is None or full_fp is None or file_bytes is None:
                    file_stats, files_fp, full_fp, file_bytes = scan_repo_files(
                        self.root, tracked, git_head=head_sha, collect_bytes=True, root_fd=root_fd
                    )
            finally:
                os.close(root_fd)
        elif head_sha is None:
            head_sha = git_head_sha(self.root)

        valid_tracked = sorted(file_stats.keys())
        self.tracked_set = set(valid_tracked)
        self.file_bytes = file_bytes

        self.extract_architecture()
        self.extract_requirements(valid_tracked)
        self.extract_adrs(valid_tracked)
        self.extract_contract(valid_tracked)
        self.extract_schemas()
        self.extract_routes_and_transitions()

        file_rows = []
        for rel in valid_tracked:
            mtime_ns, size = file_stats[rel]
            lang = detect_language(rel)
            unit = self.unit_for_path(rel)
            role = detect_role(rel)
            line_count = 0
            if is_text_indexable(lang) and size <= MAX_TEXT_FILE_BYTES:
                text = self._read_repo_file(rel, max_bytes=MAX_TEXT_FILE_BYTES)
                if text is not None:
                    line_count = text.count("\n") + (1 if text and not text.endswith("\n") else 0)
                    self.extract_file(rel, text, unit, lang, role)
                else:
                    self.add_node(
                        f"file:{rel}",
                        "file",
                        PurePosixPath(rel).name,
                        rel,
                        file=rel,
                        unit=unit,
                        summary=f"{role} ({lang}, unreadable)",
                        metadata={"language": lang, "role": role, "size": size},
                    )
                    self.add_edge(f"file:{rel}", f"unit:{unit}", "belongs_to", file=rel)
            else:
                self.add_node(
                    f"file:{rel}",
                    "file",
                    PurePosixPath(rel).name,
                    rel,
                    file=rel,
                    unit=unit,
                    summary=f"{role} ({lang}, binary/large)",
                    metadata={"language": lang, "role": role, "size": size},
                )
                self.add_edge(f"file:{rel}", f"unit:{unit}", "belongs_to", file=rel)
            file_rows.append((rel, lang, unit, role, mtime_ns, size, line_count))

        self.resolve_cross_links(valid_tracked)

        # Drop any dangling edges whose endpoints were never created as nodes
        valid_edges = [
            e for e in self.edges.values()
            if e["src"] in self.nodes and e["dst"] in self.nodes
        ]
        meta = {
            "graph_magic": GRAPH_MAGIC,
            "schema_version": SCHEMA_VERSION,
            "git_head": head_sha,
            "files_fingerprint": files_fp,
            "fingerprint": full_fp,
            "built_at": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
            "file_count": str(len(file_rows)),
            "node_count": str(len(self.nodes)),
            "edge_count": str(len(valid_edges)),
        }
        return meta, file_rows, list(self.nodes.values()), valid_edges


def _sqlite_uri(db_path, mode, immutable=False):
    canonical = _canonical_db_path(db_path)
    extra = "&immutable=1" if immutable else ""
    return f"file:{urllib.parse.quote_from_bytes(os.fsencode(canonical), safe='/:')}?mode={mode}{extra}"


_DARWIN_OS_ROOT_SYMLINKS = (
    {Path("/tmp"), Path("/var"), Path("/etc")} if sys.platform == "darwin" else set()
)


def _is_default_cache_path(root, db_path):
    db_path = Path(db_path)
    default_path = Path(root) / DEFAULT_DB_REL
    if db_path.name != default_path.name:
        return False
    try:
        return os.path.realpath(os.fspath(db_path.parent)) == os.path.realpath(os.fspath(default_path.parent))
    except OSError:
        return False


def _open_parent_dir_fd(parent):
    abs_parent = Path(os.path.abspath(str(parent)))
    dir_flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0)
    flags = dir_flags if abs_parent in _DARWIN_OS_ROOT_SYMLINKS else (dir_flags | getattr(os, "O_NOFOLLOW", 0))
    return os.open(str(parent), flags)


def _open_pinned_db_parent(db_path):
    """Open `db_path.parent` as a pinned directory fd and verify its realpath matches the same inode."""
    db_path = Path(db_path)
    dst_fd = _open_parent_dir_fd(db_path.parent)
    try:
        dst_st = os.fstat(dst_fd)
        if not stat.S_ISDIR(dst_st.st_mode):
            raise NotADirectoryError(f"Graph database parent is not a directory: {db_path.parent}")
        parent_real = os.path.realpath(os.fspath(db_path.parent))
        real_st = os.stat(parent_real)
        if (real_st.st_dev, real_st.st_ino) != (dst_st.st_dev, dst_st.st_ino):
            raise ValueError(f"Graph database parent directory changed concurrently: {db_path.parent}")
        return dst_fd, parent_real, db_path.name
    except Exception:
        try:
            os.close(dst_fd)
        except OSError:
            pass
        raise


def _verify_pinned_parent_realpath(dst_fd, parent):
    """Resolve `parent` via realpath and verify it identifies the exact open `dst_fd` directory inode."""
    dst_st = os.fstat(dst_fd)
    parent_real = os.path.realpath(os.fspath(parent))
    real_st = os.stat(parent_real)
    if (real_st.st_dev, real_st.st_ino) != (dst_st.st_dev, dst_st.st_ino):
        raise ValueError(f"Graph database parent directory changed concurrently: {parent}")
    return parent_real


_RESERVED_DB_SUFFIXES = ("-wal", "-shm", "-journal", ".lock", ".publishing")
_MAX_FS_NAME_BYTES = 255


def _validate_leaf_name(name, label="filename"):
    """Validate a single-component leaf filename using host-platform path separators."""
    seps = [os.sep]
    if os.altsep:
        seps.append(os.altsep)
    if (
        not isinstance(name, str)
        or not name
        or name in (".", "..")
        or "\x00" in name
        or any(sep in name for sep in seps)
    ):
        raise ValueError(f"Invalid {label}: {name!r}")


def _validate_db_leaf_name(name, db_path_display):
    """Validate a database basename, rejecting reserved suffixes and overlong names."""
    _validate_leaf_name(name, "graph database filename")
    lower_name = name.lower()
    if lower_name.endswith(_RESERVED_DB_SUFFIXES) or lower_name.startswith(".cg-stage-"):
        raise ValueError(f"Refusing reserved SQLite or internal database filename: {db_path_display}")
    if len(os.fsencode(f".{name}.publishing")) > _MAX_FS_NAME_BYTES:
        raise ValueError(
            f"Refusing database filename exceeding maximum supported length for internal "
            f"marker/lock names: {db_path_display}"
        )


def _pending_publication_name(db_name):
    return f".{db_name}.publishing"


def _lock_file_name(db_name):
    return db_name + ".lock"


def _check_no_pending_publication_pinned(dst_fd, db_name, db_path_display):
    """Refuse to open or overwrite a database while an interrupted publication marker exists.

    Reports the exact marker path, database path (if present), and any sidecars so an
    ambiguous publication state is never silently opened.
    """
    pending_name = _pending_publication_name(db_name)
    parent_dir = Path(db_path_display).parent
    pending_full = str(parent_dir / pending_name)
    try:
        os.stat(pending_name, dir_fd=dst_fd, follow_symlinks=False)
    except FileNotFoundError:
        return
    except OSError as exc:
        raise OSError(
            exc.errno,
            f"Failed to check pending publication marker {pending_full}: {exc.strerror}",
            pending_full,
        ) from exc

    present = [f"marker={pending_full}"]
    pdir_fd = None
    try:
        pdir_fd = os.open(
            pending_name,
            os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0),
            dir_fd=dst_fd,
        )
        sfd = os.open(
            "state.json",
            os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0),
            dir_fd=pdir_fd,
        )
        try:
            sst = os.fstat(sfd)
            if stat.S_ISREG(sst.st_mode) and 0 < sst.st_size <= 8192:
                state_obj = json.loads(os.read(sfd, 8192).decode("utf-8", errors="replace"))
                stage_rel = state_obj.get("stage_rel") if isinstance(state_obj, dict) else None
                if isinstance(stage_rel, str) and "/" in stage_rel and "\x00" not in stage_rel:
                    s_dir, s_leaf = stage_rel.split("/", 1)
                    if (
                        s_dir.startswith(".cg-stage-")
                        and "/" not in s_leaf
                        and "\\" not in s_dir
                        and "\\" not in s_leaf
                        and s_dir not in (".", "..")
                        and s_leaf not in (".", "..")
                    ):
                        sdir_fd = None
                        try:
                            sdir_fd = os.open(
                                s_dir,
                                _TRAVERSE_DIR_FLAGS | getattr(os, "O_NOFOLLOW", 0),
                                dir_fd=dst_fd,
                            )
                            try:
                                os.stat(s_leaf, dir_fd=sdir_fd, follow_symlinks=False)
                            except FileNotFoundError:
                                present.append(f"stage_dir={parent_dir / s_dir}")
                            else:
                                present.append(f"stage={parent_dir / s_dir / s_leaf}")
                        except OSError:
                            pass
                        finally:
                            if sdir_fd is not None:
                                try:
                                    os.close(sdir_fd)
                                except OSError:
                                    pass
        finally:
            os.close(sfd)
    except (OSError, ValueError):
        pass
    finally:
        if pdir_fd is not None:
            try:
                os.close(pdir_fd)
            except OSError:
                pass
    for suf in ("", "-wal", "-shm", "-journal"):
        cand = db_name + suf
        cand_full = str(parent_dir / cand)
        try:
            os.stat(cand, dir_fd=dst_fd, follow_symlinks=False)
        except FileNotFoundError:
            continue
        except OSError as st_exc:
            present.append(f"{cand_full} (status unverified: {st_exc.strerror})")
        else:
            present.append(cand_full)
    raise CorruptDatabaseError(
        f"Refusing to open or overwrite {db_path_display}: interrupted or conflicted publication "
        f"marker present ({', '.join(present)}); inspect and remove the conflicting files "
        f"manually before re-running `build`."
    )


def _check_raw_path_no_symlinks(path):
    """Reject any symlink component in `path` BEFORE `..` segments are lexically collapsed."""
    p = Path(path)
    raw_parts = p.parts if p.is_absolute() else (Path.cwd().parts + p.parts)
    if not raw_parts:
        return
    fs_root = Path(raw_parts[0])
    try:
        fs_root_st = os.stat(fs_root)
        fs_root_id = (fs_root_st.st_dev, fs_root_st.st_ino)
    except OSError:
        fs_root_id = None
    cur = fs_root
    for part in raw_parts[1:]:
        parent_before = cur
        cur = cur / part
        if part in (".", ".."):
            continue
        if os.path.islink(cur):
            allowed_darwin_alias = False
            if _DARWIN_OS_ROOT_SYMLINKS and fs_root_id is not None and (fs_root / part) in _DARWIN_OS_ROOT_SYMLINKS:
                try:
                    pst = os.stat(parent_before)
                    allowed_darwin_alias = (pst.st_dev, pst.st_ino) == fs_root_id
                except OSError:
                    allowed_darwin_alias = False
            if not allowed_darwin_alias:
                raise ValueError(f"Refusing symlinked component in graph database path: {cur}")


def _validate_db_path(root, db_path, check_orphan_sidecars=True):
    """Reject symlinked DB paths, symlinked cache directories/ancestors, symlinked sidecars,
    and orphan SQLite sidecars when creating a new database.

    When `check_orphan_sidecars=False` (pre-lock check), only rejects an orphan
    sidecar if neither `db_path` nor its lock file exists after observing the
    sidecar, avoiding false orphan rejections between concurrent first-build callers.
    Authoritative orphan validation runs with `check_orphan_sidecars=True` inside
    `_acquire_db_lock`.
    """
    root = Path(root)
    db_path = Path(db_path)
    _validate_db_leaf_name(db_path.name, db_path)
    lock_path = db_path.parent / _lock_file_name(db_path.name)

    # 0. Inspect raw path components before any lexical normalization so `symlink/..`
    # cannot hide a symlinked ancestor component in either `root` or `db_path`.
    _check_raw_path_no_symlinks(root)
    _check_raw_path_no_symlinks(db_path)

    # 1. Never allow a symlinked DB file, non-regular DB file, symlinked parent/ancestors, or bad sidecars.
    db_exists = False
    try:
        st = os.lstat(db_path)
    except FileNotFoundError:
        st = None
    if st is not None:
        if stat.S_ISLNK(st.st_mode):
            raise ValueError(f"Refusing symlinked graph database path: {db_path}")
        if not stat.S_ISREG(st.st_mode):
            raise ValueError(f"Refusing non-regular file at graph database path: {db_path}")
        if st.st_nlink > 1 and (check_orphan_sidecars or not _lock_file_exists(lock_path)):
            raise ValueError(f"Refusing hard-linked SQLite database (st_nlink={st.st_nlink}): {db_path}")
        db_exists = True

    parent = db_path.parent
    abs_parent = Path(os.path.abspath(str(parent)))
    if os.path.islink(abs_parent) and abs_parent not in _DARWIN_OS_ROOT_SYMLINKS:
        raise ValueError(f"Refusing symlinked directory for graph database: {parent}")
    if os.path.lexists(parent):
        pst = os.stat(parent) if abs_parent in _DARWIN_OS_ROOT_SYMLINKS else os.lstat(parent)
        if not stat.S_ISDIR(pst.st_mode):
            raise ValueError(f"Graph database parent is not a directory: {parent}")

    # Walk ALL ancestors up to filesystem root (not just the nearest existing one)
    # so a symlinked grandparent cannot be traversed when creating or writing a DB.
    # On macOS, allow the OS root aliases (/tmp -> private/tmp, /var -> private/var).
    anc = abs_parent
    while True:
        next_anc = anc.parent
        if next_anc == anc:
            break
        anc = next_anc
        if os.path.islink(anc) and anc not in _DARWIN_OS_ROOT_SYMLINKS:
            raise ValueError(f"Refusing symlinked ancestor directory for graph database: {anc}")

    for suffix in ("-wal", "-shm", "-journal"):
        sidecar = Path(str(db_path) + suffix)
        try:
            sst = os.lstat(sidecar)
        except FileNotFoundError:
            continue
        if stat.S_ISLNK(sst.st_mode):
            raise ValueError(f"Refusing symlinked database sidecar: {sidecar}")
        if not stat.S_ISREG(sst.st_mode):
            raise ValueError(f"Refusing non-regular SQLite sidecar: {sidecar}")
        if sst.st_nlink > 1:
            raise ValueError(f"Refusing hard-linked SQLite sidecar (st_nlink={sst.st_nlink}): {sidecar}")
        if not db_exists:
            if check_orphan_sidecars:
                raise ValueError(f"Refusing to create database: orphan SQLite sidecar exists at {sidecar}")
            if not os.path.lexists(db_path) and not _lock_file_exists(lock_path):
                raise ValueError(f"Refusing to create database: orphan SQLite sidecar exists at {sidecar}")
    try:
        lst = os.lstat(lock_path)
    except FileNotFoundError:
        lst = None
    if lst is not None:
        if stat.S_ISLNK(lst.st_mode):
            raise ValueError(f"Refusing symlinked database sidecar: {lock_path}")
        if not stat.S_ISREG(lst.st_mode):
            raise ValueError(f"Refusing non-regular lock file: {lock_path}")

    # 2. If db_path sits under root (including the default .code-graph cache),
    # verify no intermediate component under root is a symlink and that parent
    # stays confined inside root.
    abs_db = Path(os.path.abspath(str(db_path)))
    root_resolved = root.resolve()
    checked_roots = [Path(os.path.abspath(str(root))), root_resolved]
    for base in checked_roots:
        try:
            rel_parts = abs_db.relative_to(base).parts
        except ValueError:
            continue
        cur = base
        for part in rel_parts:
            cur = cur / part
            if os.path.islink(cur):
                raise ValueError(f"Refusing symlinked component in graph database path: {cur}")
        if os.path.lexists(parent):
            if not parent.resolve().is_relative_to(root_resolved):
                raise ValueError(f"Graph database directory escapes repository root: {parent}")
        break


def _ensure_db_parent_dir(root, db_path):
    """Create db_path.parent safely after checking no symlinked components exist."""
    db_path = Path(db_path)
    _validate_db_path(root, db_path, check_orphan_sidecars=False)
    if not os.path.lexists(db_path.parent):
        db_path.parent.mkdir(parents=True, exist_ok=True)
    _validate_db_path(root, db_path, check_orphan_sidecars=False)


def _is_sqlite_lock_error(exc):
    code = getattr(exc, "sqlite_errorcode", None)
    if code is not None:
        return (code & 0xFF) in _SQLITE_LOCK_CODES
    msg = str(exc).lower()
    return "locked" in msg or "busy" in msg


def _is_sqlite_corruption_error(exc):
    if _is_sqlite_lock_error(exc):
        return False
    code = getattr(exc, "sqlite_errorcode", None)
    if code is not None:
        return isinstance(code, int) and (code & 0xFF) in _SQLITE_CORRUPT_CODES
    if type(exc) is not sqlite3.DatabaseError:
        return False
    msg = str(exc).strip().lower()
    return msg in (
        "file is not a database",
        "file is encrypted or is not a database",
        "database disk image is malformed",
    )


def _is_sqlite_notadb_error(exc):
    """Return True if `exc` reports `SQLITE_NOTADB` (26) rather than internal page corruption."""
    code = getattr(exc, "sqlite_errorcode", None)
    if code is not None:
        return isinstance(code, int) and (code & 0xFF) == 26
    if type(exc) is not sqlite3.DatabaseError:
        return False
    msg = str(exc).strip().lower()
    return msg in ("file is not a database", "file is encrypted or is not a database")


def _is_verified_open_db_inode(inode):
    """Return True iff an active, unreleased connection state in `_ACTIVE_TRACKING_STATES`
    has explicitly verified `inode`."""
    if inode is None:
        return False
    with _SQLITE_REGISTRY_LOCK:
        _drain_pending_gc_releases_locked()
        return any(
            not st["released"]
            and (
                inode in st.get("verified_graph_inodes", ())
                or inode in st.get("verified_inodes", ())
            )
            for st in _ACTIVE_TRACKING_STATES.values()
        )


def _has_sqlite_magic_header_pinned(dst_fd, db_name, expected_inode):
    """Return True if `(dst_fd, db_name)` matches `expected_inode` and starts with SQLite 3 magic."""
    if expected_inode is None:
        return False
    # Fast-path: if this main DB inode is already open as a verified code-graph DB in
    # this process, avoid opening a fresh fd that `_safe_close_repo_fd` would have to park.
    if _is_verified_open_db_inode(expected_inode):
        return True
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(db_name, flags, dir_fd=dst_fd)
    except OSError:
        return False
    inode = None
    try:
        fst = os.fstat(fd)
        inode = (fst.st_dev, fst.st_ino)
        if not stat.S_ISREG(fst.st_mode) or inode != expected_inode or fst.st_size < 16:
            return False
        return os.pread(fd, 16, 0) == b"SQLite format 3\x00"
    except OSError:
        return False
    finally:
        _safe_close_repo_fd(fd, inode)


def _format_corrupt_db_message(db_path, detail):
    if "manually" in detail and "re-run `build`" in detail:
        return detail
    return (
        f"{detail}; verify the `--db` path points to a disposable code-graph cache, "
        f"then remove {db_path} (and any -wal/-shm/-journal sidecars) manually and re-run `build`."
    )


def _raise_typed_sqlite_error(db_path, exc, preserve_operational=False):
    if _is_sqlite_lock_error(exc):
        raise LockedDatabaseError(f"Database is locked or busy at {db_path}: {exc}") from exc
    if _is_sqlite_corruption_error(exc):
        raise CorruptDatabaseError(
            _format_corrupt_db_message(db_path, f"Corrupted SQLite database at {db_path}: {exc}")
        ) from exc
    if preserve_operational:
        err = type(exc)(f"SQLite error on {db_path}: {exc}")
        for attr in ("sqlite_errorcode", "sqlite_errorname"):
            if hasattr(exc, attr):
                try:
                    setattr(err, attr, getattr(exc, attr))
                except Exception:
                    pass
        raise err from exc
    raise ForeignDatabaseError(
        f"Refusing to overwrite unrecognized database at {db_path}: {exc}"
    ) from exc


def _verify_open_db_is_code_graph(conn, db_path, preserve_operational=False):
    """Verify an already-open SQLite connection points to a Leverage code-graph database.

    Inspects `sqlite_master`, `PRAGMA table_info(meta)`, and `meta` strictly via
    SQLite on the same connection used for reading or mutating. Raises typed
    subclasses of `ValueError` (`ForeignDatabaseError`, `LockedDatabaseError`,
    or `CorruptDatabaseError`) so schema mismatches and lock errors are NEVER
    misclassified as corruption. Returns `meta_dict`.
    """
    try:
        objects = conn.execute("SELECT type, name FROM sqlite_master").fetchall()
        if not objects:
            raise ForeignDatabaseError(
                f"Refusing to overwrite existing SQLite database without code-graph schema: {db_path}"
            )
        tables = {row[1] for row in objects if row[0] == "table"}
        if not {"meta", "files", "nodes", "edges"}.issubset(tables):
            raise ForeignDatabaseError(
                f"Refusing to overwrite existing SQLite database without code-graph schema: {db_path}"
            )
        unexpected = {
            t for t in tables
            if t not in KNOWN_GRAPH_TABLES and not t.startswith(("sqlite_", "nodes_fts_"))
        }
        if unexpected:
            raise ForeignDatabaseError(
                f"Refusing to overwrite SQLite database with unexpected tables ({', '.join(sorted(unexpected))}): {db_path}"
            )
        meta_cols = {row[1] for row in conn.execute("PRAGMA table_info(meta)").fetchall()}
        if not {"key", "value"}.issubset(meta_cols):
            raise ForeignDatabaseError(
                f"Refusing to overwrite existing SQLite database with incompatible meta schema: {db_path}"
            )
        meta = dict(conn.execute("SELECT key, value FROM meta").fetchall())
        if meta.get("graph_magic") == GRAPH_MAGIC:
            return meta
        # Recognize prior schema v1 code-graph caches created before graph_magic was added
        if (
            meta.get("schema_version") == "1"
            and "fingerprint" in meta
            and "built_at" in meta
            and "file_count" in meta
            and "node_count" in meta
            and "edge_count" in meta
        ):
            return meta
        raise ForeignDatabaseError(
            f"Refusing to overwrite existing SQLite database that is not a Leverage code-graph cache: {db_path}"
        )
    except (ForeignDatabaseError, LockedDatabaseError, CorruptDatabaseError):
        raise
    except sqlite3.DatabaseError as exc:
        _raise_typed_sqlite_error(db_path, exc, preserve_operational=preserve_operational)


def _is_sqlite_readonly_recovery_error(exc):
    """Return True if a read-only open failed because SQLite requires writable recovery
    (e.g., WAL without `-shm` or a legacy hot rollback journal returning `SQLITE_READONLY_ROLLBACK`)."""
    if _is_sqlite_lock_error(exc) or _is_sqlite_corruption_error(exc):
        return False
    code = getattr(exc, "sqlite_errorcode", None)
    if isinstance(code, int) and (code & 0xFF) == 8:
        return True
    msg = str(exc).lower()
    return (
        "unable to open" in msg
        or "readonly database" in msg
        or "hot journal" in msg
    )


def _validate_sidecars_pinned(dst_fd, db_name, db_path_display):
    """Reject symlinked, non-regular, or multiply hard-linked SQLite sidecars via `dst_fd`."""
    for suffix in ("-wal", "-shm", "-journal"):
        cand = db_name + suffix
        cand_display = str(db_path_display) + suffix
        try:
            sst = os.stat(cand, dir_fd=dst_fd, follow_symlinks=False)
        except FileNotFoundError:
            continue
        if stat.S_ISLNK(sst.st_mode):
            raise ValueError(f"Refusing symlinked database sidecar: {cand_display}")
        if not stat.S_ISREG(sst.st_mode):
            raise ValueError(f"Refusing non-regular SQLite sidecar: {cand_display}")
        if sst.st_nlink > 1:
            raise ValueError(
                f"Refusing hard-linked SQLite sidecar (st_nlink={sst.st_nlink}): {cand_display}"
            )


def _has_graph_app_id_pinned(dst_fd, db_name, expected_inode):
    """Return True if `(dst_fd, db_name)` matches `expected_inode` and carries SQLite app_id `LVCG`."""
    if expected_inode is None:
        return False
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(db_name, flags, dir_fd=dst_fd)
    except OSError:
        return False
    inode = None
    try:
        fst = os.fstat(fd)
        inode = (fst.st_dev, fst.st_ino)
        if not stat.S_ISREG(fst.st_mode) or inode != expected_inode or fst.st_size < 72:
            return False
        hdr = os.pread(fd, 72, 0)
        return len(hdr) >= 72 and hdr[:16] == b"SQLite format 3\x00" and hdr[68:72] == GRAPH_APP_ID_BYTES
    except OSError:
        return False
    finally:
        _safe_close_repo_fd(fd, inode)


def _stream_pinned_file_to_path(dst_fd, name, dest_path, expected_inode=None):
    """Stream `(dst_fd, name)` into `dest_path` using a fixed 64 KiB buffer (never buffering whole file)."""
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    fd = os.open(name, flags, dir_fd=dst_fd)
    inode = None
    try:
        fst = os.fstat(fd)
        inode = (fst.st_dev, fst.st_ino)
        if not stat.S_ISREG(fst.st_mode):
            raise ValueError(f"Refusing non-regular file during recovery check: {name}")
        if expected_inode is not None and inode != expected_inode:
            raise ValueError(f"Database identity changed during recovery check: {name}")
        dst_flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
        out_fd = os.open(dest_path, dst_flags, 0o600)
        try:
            while True:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                view = memoryview(chunk)
                written = 0
                while written < len(view):
                    n = os.write(out_fd, view[written:])
                    if n <= 0:
                        raise OSError(errno.EIO, f"Short write while copying {name}")
                    written += n
        finally:
            os.close(out_fd)
    finally:
        _safe_close_repo_fd(fd, inode)


def _verify_sidecar_recovery_on_copy(dst_fd, db_name, expected_inode, db_path_display, sidecar_suffix):
    """Stream pinned DB and sidecar (`-journal` or `-wal`) into a private `0o700` dir and verify
    code-graph ownership + `PRAGMA integrity_check(1)` before ever touching live files on disk."""
    label = "hot-journal" if sidecar_suffix == "-journal" else "WAL"
    with tempfile.TemporaryDirectory(prefix="leverage-cg-rec-") as tmp_dir:
        os.chmod(tmp_dir, 0o700)
        copy_db = os.path.join(tmp_dir, "copy.sqlite")
        copy_sidecar = copy_db + sidecar_suffix
        _stream_pinned_file_to_path(dst_fd, db_name, copy_db, expected_inode=expected_inode)
        try:
            _stream_pinned_file_to_path(dst_fd, db_name + sidecar_suffix, copy_sidecar)
        except FileNotFoundError:
            if sidecar_suffix == "-wal":
                return "sidecar_vanished"
            raise
        copy_conn = sqlite3.connect(_sqlite_uri(copy_db, "rw"), uri=True, isolation_level=None)
        try:
            copy_conn.execute("SELECT 1 FROM sqlite_master LIMIT 1").fetchall()
            _verify_open_db_is_code_graph(copy_conn, db_path_display)
            ic_rows = copy_conn.execute("PRAGMA integrity_check(1)").fetchall()
            if not ic_rows or str(ic_rows[0][0]).lower() != "ok":
                detail = str(ic_rows[0][0]) if ic_rows else "empty integrity_check result"
                raise CorruptDatabaseError(
                    _format_corrupt_db_message(
                        db_path_display,
                        f"Corrupted SQLite database at {db_path_display}: "
                        f"{label} recovery integrity_check failed ({detail})",
                    )
                )
        finally:
            copy_conn.close()


def _verify_hot_journal_recovery_on_copy(dst_fd, db_name, expected_inode, db_path_display):
    """Stream pinned DB and `-journal` into a private `0o700` dir and verify recovery + `integrity_check(1)`."""
    _verify_sidecar_recovery_on_copy(dst_fd, db_name, expected_inode, db_path_display, "-journal")


def _has_readonly_nonempty_shm(dst_fd, db_name):
    """Return True iff `db_name + '-shm'` is a non-empty regular non-hardlinked file that cannot be opened for write."""
    shm_name = db_name + "-shm"
    try:
        shm_st = os.stat(shm_name, dir_fd=dst_fd, follow_symlinks=False)
    except OSError:
        return False
    if not stat.S_ISREG(shm_st.st_mode) or shm_st.st_size <= 0 or shm_st.st_nlink > 1:
        return False
    if os.access(shm_name, os.W_OK, dir_fd=dst_fd, follow_symlinks=False):
        return False
    flags = os.O_WRONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(shm_name, flags, dir_fd=dst_fd)
    except OSError as exc:
        return exc.errno in (errno.EACCES, errno.EROFS, errno.EPERM)
    try:
        fst = os.fstat(fd)
        shm_inode = (fst.st_dev, fst.st_ino)
    except OSError:
        shm_inode = (shm_st.st_dev, shm_st.st_ino)
    _safe_close_repo_fd(fd, shm_inode)
    return False


def _inspect_existing_db_readonly(db_path, allow_rw_fallback=True, dst_fd=None, allow_readonly_media_wal=False):
    """Inspect an existing DB pinned to its parent directory fd and exact `(st_dev, st_ino)`.

    Returns a typed `DbInspection(status, meta, schema_ok, journal_mode, error, inode)`
    where `status` is one of:
      - `"ok"`: verified Leverage code-graph cache
      - `"missing"`: leaf entry does not exist in `dst_fd`
      - `"foreign"`: empty, non-code-graph, schema-incompatible, or inaccessible DB
      - `"locked"`: database is busy/locked by another connection
      - `"corrupt"`: SQLite explicitly reported corruption (`SQLITE_CORRUPT`/`SQLITE_NOTADB`)
      - `"retry_under_lock"`: cleanly-closed WAL DB without `-shm` when `allow_rw_fallback=False`
    """
    db_path = Path(db_path)
    owns_dst_fd = dst_fd is None
    try:
        if owns_dst_fd:
            dst_fd, parent_real, db_name = _open_pinned_db_parent(db_path)
        else:
            parent_real = _verify_pinned_parent_realpath(dst_fd, db_path.parent)
            db_name = db_path.name
    except FileNotFoundError:
        return DbInspection("missing", None, False, "", f"Database parent not found: {db_path.parent}", None)
    except (OSError, ValueError) as exc:
        return DbInspection("foreign", None, False, "", str(exc), None)

    try:
        try:
            _check_no_pending_publication_pinned(dst_fd, db_name, db_path)
            _validate_sidecars_pinned(dst_fd, db_name, db_path)
        except (OSError, ValueError) as exc:
            return DbInspection("foreign", None, False, "", str(exc), None)
        try:
            leaf_st = os.stat(db_name, dir_fd=dst_fd, follow_symlinks=False)
        except FileNotFoundError:
            return DbInspection("missing", None, False, "", f"Database not found: {db_path}", None)
        except OSError as exc:
            return DbInspection("foreign", None, False, "", str(exc), None)
        if not stat.S_ISREG(leaf_st.st_mode):
            return DbInspection("foreign", None, False, "", f"Refusing non-regular file at {db_path}", None)
        if leaf_st.st_nlink > 1:
            return DbInspection(
                "foreign",
                None,
                False,
                "",
                f"Refusing hard-linked SQLite database (st_nlink={leaf_st.st_nlink}): {db_path}",
                None,
            )
        leaf_inode = (leaf_st.st_dev, leaf_st.st_ino)
        pinned_path = os.path.join(parent_real, db_name)
        try:
            path_st = os.lstat(pinned_path)
        except OSError as exc:
            return DbInspection("foreign", None, False, "", str(exc), None)
        if not stat.S_ISREG(path_st.st_mode) or (path_st.st_dev, path_st.st_ino) != leaf_inode:
            return DbInspection("foreign", None, False, "", f"Database identity changed during inspection: {db_path}", None)

        def _verify_still_same_inode():
            try:
                cur_st = os.stat(db_name, dir_fd=dst_fd, follow_symlinks=False)
                cur_path_st = os.lstat(pinned_path)
            except OSError:
                return False
            return (
                stat.S_ISREG(cur_st.st_mode)
                and (cur_st.st_dev, cur_st.st_ino) == leaf_inode
                and (cur_path_st.st_dev, cur_path_st.st_ino) == leaf_inode
            )

        def _run_inspection(conn):
            conn.execute(f"PRAGMA busy_timeout = {SQLITE_BUSY_TIMEOUT_MS}")
            conn.execute("SELECT 1 FROM sqlite_master LIMIT 1").fetchall()
            meta = _verify_open_db_is_code_graph(conn, db_path)
            schema_ok = _db_has_current_schema(conn, allow_missing_fts_module=True)
            jm_row = conn.execute("PRAGMA journal_mode").fetchone()
            journal_mode = str(jm_row[0]).lower() if jm_row else ""
            qc_rows = conn.execute("PRAGMA quick_check(1)").fetchall()
            if not qc_rows or str(qc_rows[0][0]).lower() != "ok":
                detail = str(qc_rows[0][0]) if qc_rows else "empty quick_check result"
                raise CorruptDatabaseError(
                    f"Corrupted SQLite database at {db_path}: PRAGMA quick_check failed ({detail})"
                )
            if not _verify_still_same_inode():
                raise ForeignDatabaseError(f"Database identity changed during inspection: {db_path}")
            return DbInspection("ok", meta, schema_ok, journal_mode, None, leaf_inode)

        def _classify_exc(exc):
            same = _verify_still_same_inode()
            inode_out = leaf_inode if same else None
            if isinstance(exc, ForeignDatabaseError):
                return DbInspection("foreign", None, False, "", str(exc), inode_out)
            if isinstance(exc, LockedDatabaseError):
                return DbInspection("locked", None, False, "", str(exc), inode_out)
            if isinstance(exc, CorruptDatabaseError):
                if not same:
                    return DbInspection("foreign", None, False, "", f"Database identity changed during inspection: {db_path}", None)
                return DbInspection("corrupt", None, False, "", str(exc), leaf_inode)
            if isinstance(exc, sqlite3.DatabaseError):
                if _is_sqlite_lock_error(exc):
                    return DbInspection("locked", None, False, "", f"Database is locked or busy at {db_path}: {exc}", inode_out)
                if _is_sqlite_corruption_error(exc):
                    if not same:
                        return DbInspection("foreign", None, False, "", f"Database identity changed during inspection: {db_path}", None)
                    if _is_sqlite_notadb_error(exc) and not _has_sqlite_magic_header_pinned(
                        dst_fd, db_name, leaf_inode
                    ):
                        return DbInspection(
                            "foreign",
                            None,
                            False,
                            "",
                            f"Refusing non-SQLite file at {db_path}: {exc}. "
                            f"Verify the `--db` path and preserve the file unless you confirm it is a disposable cache.",
                            leaf_inode,
                        )
                    return DbInspection("corrupt", None, False, "", f"Corrupted SQLite database at {db_path}: {exc}", leaf_inode)
                return DbInspection("foreign", None, False, "", f"Refusing to overwrite unrecognized database at {db_path}: {exc}", inode_out)
            return DbInspection("foreign", None, False, "", str(exc), inode_out)

        def _probe_immutable_code_graph():
            imm_conn = None
            try:
                imm_conn = _connect_sqlite(pinned_path, "ro", immutable=True)
                imm_conn.execute("SELECT 1 FROM sqlite_master LIMIT 1").fetchall()
                _verify_open_db_is_code_graph(imm_conn, db_path)
                imm_qc = imm_conn.execute("PRAGMA quick_check(1)").fetchall()
                if not imm_qc or str(imm_qc[0][0]).lower() != "ok":
                    detail = str(imm_qc[0][0]) if imm_qc else "empty quick_check result"
                    raise CorruptDatabaseError(
                        f"Corrupted SQLite database at {db_path}: PRAGMA quick_check failed ({detail})"
                    )
            except (
                ForeignDatabaseError,
                LockedDatabaseError,
                CorruptDatabaseError,
                sqlite3.DatabaseError,
            ) as imm_exc:
                return _classify_exc(imm_exc)
            finally:
                if imm_conn is not None:
                    imm_conn.close()
            return None

        def _check_no_unexpected_tables_immutable():
            if _has_graph_app_id_pinned(dst_fd, db_name, leaf_inode):
                return None
            imm_conn = None
            try:
                imm_conn = _connect_sqlite(pinned_path, "ro", immutable=True)
                objs = imm_conn.execute("SELECT type, name FROM sqlite_master").fetchall()
                tbls = {r[1] for r in objs if r[0] == "table"}
                unexpected = {
                    t for t in tbls
                    if t not in KNOWN_GRAPH_TABLES and not t.startswith(("sqlite_", "nodes_fts_"))
                }
                if unexpected:
                    return DbInspection(
                        "foreign",
                        None,
                        False,
                        "",
                        f"Refusing to overwrite SQLite database with unexpected tables ({', '.join(sorted(unexpected))}): {db_path}",
                        leaf_inode,
                    )
            except sqlite3.DatabaseError:
                # Unrecovered catalog pages may fail immutable reads until recovered; defer.
                pass
            finally:
                if imm_conn is not None:
                    imm_conn.close()
            return None

        def _has_nonempty_wal():
            try:
                w_st = os.stat(db_name + "-wal", dir_fd=dst_fd, follow_symlinks=False)
                return stat.S_ISREG(w_st.st_mode) and w_st.st_size > 0
            except FileNotFoundError:
                return False

        conn = None
        try:
            # Handle any non-empty `-wal` before touching live SQLite files:
            # - Under LOCK_SH, verify SQLite header magic only and defer to LOCK_EX so
            #   stale `-shm` files never trigger recovery under LOCK_SH and interrupted
            #   checkpoints are never falsely rejected by main-file-only `quick_check(1)`.
            # - Under LOCK_EX, validate DB + `-wal` together on a streamed private copy
            #   (unless this inode is already open and verified in-process) BEFORE opening
            #   the real DB so a foreign WAL-only DB or corrupt WAL is never modified or
            #   checkpointed on close.
            try:
                has_wal_data = _has_nonempty_wal()
            except OSError as wal_exc:
                return DbInspection("foreign", None, False, "", str(wal_exc), None)
            if has_wal_data:
                if not _has_sqlite_magic_header_pinned(dst_fd, db_name, leaf_inode):
                    return DbInspection(
                        "foreign",
                        None,
                        False,
                        "",
                        f"Refusing non-SQLite file at {db_path}. "
                        f"Verify the `--db` path and preserve the file unless you confirm it is a disposable cache.",
                        leaf_inode,
                    )
                if not allow_rw_fallback:
                    if not (allow_readonly_media_wal and _has_readonly_nonempty_shm(dst_fd, db_name)):
                        return DbInspection(
                            "retry_under_lock",
                            None,
                            False,
                            "wal_recovery",
                            f"Unrecovered WAL sidecar {db_name}-wal requires exclusive recovery",
                            leaf_inode,
                        )
                elif not _is_verified_open_db_inode(leaf_inode):
                    try:
                        copy_res = _verify_sidecar_recovery_on_copy(dst_fd, db_name, leaf_inode, db_path, "-wal")
                    except (
                        ForeignDatabaseError,
                        LockedDatabaseError,
                        CorruptDatabaseError,
                        sqlite3.DatabaseError,
                        ValueError,
                        OSError,
                    ) as copy_exc:
                        return _classify_exc(copy_exc)
                    if copy_res == "sidecar_vanished":
                        # Another cooperative reader checkpointed and unlinked `-wal` between
                        # copying the main DB and opening `-wal`; re-check under LOCK_EX and
                        # retry once only if a non-empty `-wal` reappeared.
                        try:
                            still_wal = _has_nonempty_wal()
                        except OSError as wal_exc:
                            return DbInspection("foreign", None, False, "", str(wal_exc), None)
                        if still_wal:
                            try:
                                _verify_sidecar_recovery_on_copy(dst_fd, db_name, leaf_inode, db_path, "-wal")
                            except (
                                ForeignDatabaseError,
                                LockedDatabaseError,
                                CorruptDatabaseError,
                                sqlite3.DatabaseError,
                                ValueError,
                                OSError,
                            ) as copy_exc2:
                                return _classify_exc(copy_exc2)
            try:
                conn = _connect_sqlite(pinned_path, "ro")
                return _run_inspection(conn)
            except sqlite3.OperationalError as exc:
                if _is_sqlite_readonly_recovery_error(exc):
                    if conn is not None:
                        conn.close()
                        conn = None
                    # Check whether a hot `-journal` sidecar is present.
                    try:
                        j_st = os.stat(db_name + "-journal", dir_fd=dst_fd, follow_symlinks=False)
                        has_journal = stat.S_ISREG(j_st.st_mode)
                    except FileNotFoundError:
                        has_journal = False
                    except OSError as j_exc:
                        return DbInspection("foreign", None, False, "", str(j_exc), None)

                    if has_journal:
                        # Any hot rollback journal (including legacy caches without `LVCG`
                        # whose interrupted rebuild spilled `DELETE FROM meta`) must be
                        # verified via non-mutating private-copy recovery under `LOCK_EX`
                        # before ever touching live files on disk.
                        if not _has_sqlite_magic_header_pinned(dst_fd, db_name, leaf_inode):
                            return DbInspection(
                                "foreign",
                                None,
                                False,
                                "",
                                f"Refusing non-SQLite file at {db_path}: {exc}. "
                                f"Verify the `--db` path and preserve the file unless you confirm it is a disposable cache.",
                                leaf_inode,
                            )
                        if not allow_rw_fallback:
                            # Under LOCK_SH: quickly reject obvious foreign DBs (no `LVCG`
                            # and unexpected non-graph tables), otherwise defer to LOCK_EX
                            # exclusive private-copy recovery so interrupted legacy schema
                            # migrations (e.g. spilled DROP TABLE) can recover cleanly.
                            foreign_err = _check_no_unexpected_tables_immutable()
                            if foreign_err is not None:
                                return foreign_err
                            return DbInspection("retry_under_lock", None, False, "hot_journal", str(exc), leaf_inode)
                        # Under LOCK_EX: verify ownership + full integrity_check(1) on a
                        # streamed private copy BEFORE opening the live DB read-write.
                        try:
                            _verify_hot_journal_recovery_on_copy(dst_fd, db_name, leaf_inode, db_path)
                        except (
                            ForeignDatabaseError,
                            LockedDatabaseError,
                            CorruptDatabaseError,
                            sqlite3.DatabaseError,
                            ValueError,
                            OSError,
                        ) as copy_exc:
                            return _classify_exc(copy_exc)
                    else:
                        # No hot journal: distinguish SQLITE_READONLY_RECOVERY / non-empty `-wal`
                        # (which must defer integrity checks until DB + WAL are validated together
                        # under LOCK_EX) from a cleanly-closed WAL DB without `-shm` or `-wal`.
                        exc_code = getattr(exc, "sqlite_errorcode", None)
                        is_ro_recovery = (
                            (isinstance(exc_code, int) and (exc_code & 0xFF) == 8)
                            or "readonly" in str(exc).lower()
                        )
                        try:
                            has_wal_data = _has_nonempty_wal()
                        except OSError as wal_exc:
                            return DbInspection("foreign", None, False, "", str(wal_exc), None)
                        if is_ro_recovery or has_wal_data:
                            if not _has_sqlite_magic_header_pinned(dst_fd, db_name, leaf_inode):
                                return DbInspection(
                                    "foreign",
                                    None,
                                    False,
                                    "",
                                    f"Refusing non-SQLite file at {db_path}: {exc}. "
                                    f"Verify the `--db` path and preserve the file unless you confirm it is a disposable cache.",
                                    leaf_inode,
                                )
                            foreign_err = _check_no_unexpected_tables_immutable()
                            if foreign_err is not None:
                                return foreign_err
                            if not allow_rw_fallback:
                                return DbInspection("retry_under_lock", None, False, "wal_recovery", str(exc), leaf_inode)
                        else:
                            probe_err = _probe_immutable_code_graph()
                            if probe_err is not None:
                                return probe_err
                            if not allow_rw_fallback:
                                return DbInspection("retry_under_lock", None, False, "wal_no_shm", str(exc), leaf_inode)

                    # Ownership and copy-recovery verified under LOCK_EX: retry `?mode=rw`.
                    try:
                        conn = _connect_sqlite(pinned_path, "rw")
                        return _run_inspection(conn)
                    except sqlite3.OperationalError as rw_exc:
                        if _is_sqlite_readonly_recovery_error(rw_exc):
                            return DbInspection(
                                "foreign",
                                None,
                                False,
                                "",
                                f"SQLite database at {db_path} requires writable recovery "
                                f"(hot journal or WAL shm) but could not be opened read-write: {rw_exc}",
                                leaf_inode if _verify_still_same_inode() else None,
                            )
                        return _classify_exc(rw_exc)
                    except (ForeignDatabaseError, LockedDatabaseError, CorruptDatabaseError, sqlite3.DatabaseError) as rw_exc:
                        return _classify_exc(rw_exc)
                return _classify_exc(exc)
            except (ForeignDatabaseError, LockedDatabaseError, CorruptDatabaseError, sqlite3.DatabaseError) as exc:
                return _classify_exc(exc)
        finally:
            if conn is not None:
                conn.close()
    finally:
        if owns_dst_fd:
            try:
                os.close(dst_fd)
            except OSError:
                pass


def _check_schema_compatible_for_query(db_path, meta, schema_ok):
    found_ver = meta.get("schema_version", "unknown")
    if found_ver != SCHEMA_VERSION:
        raise ValueError(
            f"Code graph cache at {db_path} uses schema v{found_ver} "
            f"(expected v{SCHEMA_VERSION}); rebuild without --no-refresh"
        )
    if not schema_ok:
        raise ValueError(
            f"Code graph cache at {db_path} has an incomplete or damaged schema v{found_ver} "
            f"(expected v{SCHEMA_VERSION}); rebuild without --no-refresh"
        )


def _lock_file_exists(lock_path):
    try:
        lst = os.lstat(lock_path)
    except FileNotFoundError:
        return False
    return stat.S_ISREG(lst.st_mode)


def _dir_sqlite_inodes(dst_fd, db_name):
    """Return {(st_dev, st_ino)} for `db_name` and its SQLite sidecars inside `dst_fd`."""
    inodes = set()
    for suf in ("", "-wal", "-shm", "-journal"):
        try:
            st = os.stat(db_name + suf, dir_fd=dst_fd, follow_symlinks=False)
        except OSError:
            continue
        inodes.add((st.st_dev, st.st_ino))
    return inodes


@contextlib.contextmanager
def _acquire_db_shared_lock_if_present(db_path, require_db_exists=True):
    """Acquire a shared `LOCK_SH` on `<db_path>.lock` if it exists, yielding `(dst_fd, parent_real, locked, db_exists)`.

    Checks `db_name` existence BEFORE opening `.lock` so a direct reader cannot
    miss a lock created by a concurrent first-build publisher. Opens `.lock` with
    `O_NOFOLLOW | O_NONBLOCK` (so a FIFO never hangs), refuses any `.lock`
    hard-linked to an active SQLite DB/sidecar inode, closes `lock_fd` via
    `_safe_close_repo_fd` so closing can never cancel an in-process SQLite POSIX
    lock, and propagates `EACCES`/`EPERM` instead of treating unreadable locks as
    absent.
    """
    db_path = Path(db_path)
    try:
        dst_fd, parent_real, db_name = _open_pinned_db_parent(db_path)
    except FileNotFoundError:
        yield None, None, False, False
        return
    lock_name = _lock_file_name(db_name)
    pending_name = _pending_publication_name(db_name)
    lock_display = str(db_path.parent / lock_name)
    lock_fd = None
    lock_inode = None
    locked = False
    try:
        if require_db_exists:
            try:
                os.stat(db_name, dir_fd=dst_fd, follow_symlinks=False)
            except FileNotFoundError:
                yield dst_fd, parent_real, False, False
                return

        def _try_acquire_lock_sh():
            nonlocal lock_fd, lock_inode, locked
            # Pre-check lock entry before opening so a hard-linked DB inode or non-regular file
            # is rejected without ever opening/closing an active SQLite inode.
            try:
                pre_lst = os.stat(lock_name, dir_fd=dst_fd, follow_symlinks=False)
            except FileNotFoundError:
                return False
            if stat.S_ISLNK(pre_lst.st_mode):
                raise ValueError(f"Refusing symlinked lock file: {lock_display}")
            if not stat.S_ISREG(pre_lst.st_mode):
                raise ValueError(f"Refusing non-regular lock file: {lock_display}")
            pre_ino = (pre_lst.st_dev, pre_lst.st_ino)
            if pre_ino in _live_sqlite_inodes(dst_fd, db_name):
                raise ValueError(f"Refusing lock file hard-linked to a SQLite database inode: {lock_display}")
            open_flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
            try:
                lock_fd = os.open(lock_name, open_flags, dir_fd=dst_fd)
            except FileNotFoundError:
                lock_fd = None
                return False
            except OSError as exc:
                if exc.errno == errno.ELOOP:
                    raise ValueError(f"Refusing symlinked lock file: {lock_display}") from exc
                raise
            fst = os.fstat(lock_fd)
            lock_inode = (fst.st_dev, fst.st_ino)
            if not stat.S_ISREG(fst.st_mode):
                raise ValueError(f"Refusing non-regular lock file: {lock_display}")
            if lock_inode in _live_sqlite_inodes(dst_fd, db_name):
                raise ValueError(f"Refusing lock file hard-linked to a SQLite database inode: {lock_display}")
            if fcntl is not None:
                fcntl.flock(lock_fd, fcntl.LOCK_SH)
            locked = True
            return True

        _try_acquire_lock_sh()
        # If `.lock` was initially absent but a concurrent first-build publisher created
        # `.lock`, `.publishing`, or `db_name` right afterward, re-check and wait on
        # `LOCK_SH` so we never mistake an in-progress first build for a crashed marker.
        if not locked:
            saw_pub_or_db = False
            for cand in (pending_name, db_name, lock_name):
                try:
                    os.stat(cand, dir_fd=dst_fd, follow_symlinks=False)
                    saw_pub_or_db = True
                    break
                except FileNotFoundError:
                    continue
            if saw_pub_or_db:
                _try_acquire_lock_sh()
        try:
            try:
                os.stat(db_name, dir_fd=dst_fd, follow_symlinks=False)
                db_exists = True
            except FileNotFoundError:
                db_exists = False
            yield dst_fd, parent_real, locked, db_exists
        finally:
            if locked and lock_fd is not None and fcntl is not None:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
    finally:
        if lock_fd is not None:
            _safe_close_repo_fd(lock_fd, lock_inode)
        try:
            os.close(dst_fd)
        except OSError:
            pass


@contextlib.contextmanager
def _acquire_db_exclusive_lock_pinned(db_path):
    """Acquire `LOCK_EX` on a pinned `.lock` fd in `db_path.parent`, yielding `(dst_fd, parent_real)`."""
    db_path = Path(db_path)
    dst_fd, parent_real, db_name = _open_pinned_db_parent(db_path)
    lock_name = _lock_file_name(db_name)
    lock_display = str(db_path.parent / lock_name)
    lock_fd = None
    lock_inode = None
    try:
        try:
            pre_lst = os.stat(lock_name, dir_fd=dst_fd, follow_symlinks=False)
        except FileNotFoundError:
            pre_lst = None
        if pre_lst is not None:
            if stat.S_ISLNK(pre_lst.st_mode):
                raise ValueError(f"Refusing symlinked lock file: {lock_display}")
            if not stat.S_ISREG(pre_lst.st_mode):
                raise ValueError(f"Refusing non-regular lock file: {lock_display}")
            pre_ino = (pre_lst.st_dev, pre_lst.st_ino)
            if pre_ino in _live_sqlite_inodes(dst_fd, db_name):
                raise ValueError(f"Refusing lock file hard-linked to a SQLite database inode: {lock_display}")
        created_new_lock = False
        base_flags = os.O_RDWR | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
        if pre_lst is None:
            try:
                lock_fd = os.open(lock_name, base_flags | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=dst_fd)
                created_new_lock = True
            except FileExistsError:
                lock_fd = None
            except OSError as exc:
                if exc.errno == errno.ELOOP:
                    raise ValueError(f"Refusing symlinked lock file: {lock_display}") from exc
                raise
        if lock_fd is None:
            try:
                lock_fd = os.open(lock_name, base_flags | os.O_CREAT, 0o600, dir_fd=dst_fd)
            except OSError as exc:
                if exc.errno == errno.ELOOP:
                    raise ValueError(f"Refusing symlinked lock file: {lock_display}") from exc
                raise
        fst = os.fstat(lock_fd)
        lock_inode = (fst.st_dev, fst.st_ino)
        if not stat.S_ISREG(fst.st_mode):
            raise ValueError(f"Refusing non-regular lock file: {lock_display}")
        if not created_new_lock and lock_inode in _live_sqlite_inodes(dst_fd, db_name):
            raise ValueError(f"Refusing lock file hard-linked to a SQLite database inode: {lock_display}")
        if fcntl is not None:
            fcntl.flock(lock_fd, fcntl.LOCK_EX)
        try:
            yield dst_fd, parent_real
        finally:
            if fcntl is not None:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
    finally:
        if lock_fd is not None:
            _safe_close_repo_fd(lock_fd, lock_inode)
        try:
            os.close(dst_fd)
        except OSError:
            pass


@contextlib.contextmanager
def _acquire_db_lock(root, db_path):
    """Serialize graph builds, publication, and recovery via `LOCK_EX` on a pinned `.lock` fd."""
    _ensure_db_parent_dir(root, db_path)
    with _acquire_db_exclusive_lock_pinned(db_path) as (dst_fd, _parent_real):
        yield dst_fd


def _db_has_current_schema(conn, allow_missing_fts_module=False):
    """Verify all required tables and columns exist for the current schema version.

    Returns False ONLY when the schema is cleanly inspected and missing required
    tables or columns; lets `sqlite3.DatabaseError` propagate so corruption or I/O
    errors are never mistaken for a missing schema and dropped. When
    `allow_missing_fts_module=True` (read-only inspection), treats a missing SQLite
    FTS5 module as compatible so queries fall back cleanly to `LIKE`.
    """
    tables = {
        row[0]
        for row in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")
    }
    for tbl, required_cols in REQUIRED_TABLE_COLUMNS.items():
        if tbl not in tables:
            return False
        cols = {row[1] for row in conn.execute(f"PRAGMA table_info({tbl})")}
        if not required_cols.issubset(cols):
            return False
    has_fts_row = conn.execute("SELECT value FROM meta WHERE key = 'has_fts'").fetchone()
    if has_fts_row and has_fts_row[0] == "1":
        if "nodes_fts" not in tables:
            return False
        try:
            fts_cols = {row[1] for row in conn.execute("PRAGMA table_info(nodes_fts)")}
        except sqlite3.OperationalError as exc:
            if "no such module: fts5" in str(exc).lower():
                return bool(allow_missing_fts_module)
            raise
        if not REQUIRED_FTS_COLUMNS.issubset(fts_cols):
            return False
    return True


def _db_has_fts_table(conn):
    row = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='nodes_fts'"
    ).fetchone()
    return row is not None


def _write_graph_in_transaction(conn, meta, file_rows, nodes, edges):
    """Populate the graph on an already-verified connection inside an active BEGIN IMMEDIATE."""
    if not _db_has_current_schema(conn):
        for tbl in ("nodes_fts", "edges", "nodes", "files", "meta"):
            conn.execute(f"DROP TABLE IF EXISTS {tbl}")
        for stmt in DB_SCHEMA_STATEMENTS:
            conn.execute(stmt)
        has_fts = True
        try:
            conn.execute(FTS_SCHEMA_SQL)
        except sqlite3.OperationalError as exc:
            if "no such module: fts5" not in str(exc).lower():
                raise
            has_fts = False
    else:
        has_fts = _db_has_fts_table(conn)
        if not has_fts:
            try:
                conn.execute(FTS_SCHEMA_SQL)
                has_fts = True
            except sqlite3.OperationalError as exc:
                if "no such module: fts5" not in str(exc).lower():
                    raise
                has_fts = False
        conn.execute("DELETE FROM edges")
        conn.execute("DELETE FROM nodes")
        conn.execute("DELETE FROM files")
        conn.execute("DELETE FROM meta")
        if has_fts:
            conn.execute("DELETE FROM nodes_fts")

    meta["has_fts"] = "1" if has_fts else "0"
    meta["graph_magic"] = GRAPH_MAGIC
    conn.execute(f"PRAGMA application_id = {GRAPH_APP_ID}")

    conn.executemany(
        "INSERT INTO meta (key, value) VALUES (?, ?)",
        list(meta.items()),
    )
    conn.executemany(
        "INSERT INTO files (path, language, unit, role, mtime_ns, size, line_count) VALUES (?, ?, ?, ?, ?, ?, ?)",
        file_rows,
    )
    conn.executemany(
        "INSERT INTO nodes (id, kind, name, qualified_name, file, line, end_line, unit, summary, metadata_json) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        [
            (
                n["id"], n["kind"], n["name"], n["qualified_name"],
                n["file"], n["line"], n["end_line"], n["unit"],
                n["summary"], json.dumps(n["metadata"], sort_keys=True),
            )
            for n in nodes
        ],
    )
    if has_fts:
        conn.executemany(
            "INSERT INTO nodes_fts (id, name, qualified_name, summary, file, kind, unit) VALUES (?, ?, ?, ?, ?, ?, ?)",
            [
                (
                    n["id"], n["name"], n["qualified_name"], n["summary"],
                    n["file"] or "", n["kind"], n["unit"] or "",
                )
                for n in nodes
            ],
        )
    conn.executemany(
        "INSERT INTO edges (src, dst, kind, discriminator, file, line, metadata_json) VALUES (?, ?, ?, ?, ?, ?, ?)",
        [
            (
                e["src"], e["dst"], e["kind"], e.get("discriminator", ""),
                e["file"], e["line"], json.dumps(e["metadata"], sort_keys=True),
            )
            for e in edges
        ],
    )
    conn.execute("COMMIT")


def _ensure_wal_mode(conn):
    """Enable WAL mode on an already-committed, ownership-verified connection and checkpoint."""
    row = conn.execute("PRAGMA journal_mode").fetchone()
    if not row or str(row[0]).lower() != "wal":
        res = conn.execute("PRAGMA journal_mode = WAL").fetchone()
        actual = str(res[0]).lower() if res else ""
        if actual != "wal":
            raise RuntimeError(f"Failed to enable WAL journal mode (SQLite returned {actual!r})")
    conn.execute("PRAGMA synchronous = NORMAL")
    # Non-blocking truncate checkpoint: set busy_timeout=0 so concurrent readers are
    # never delayed, while idle rebuilds truncate -wal back to 0 bytes immediately.
    try:
        conn.execute("PRAGMA busy_timeout = 0")
        conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    except sqlite3.OperationalError as exc:
        if not _is_sqlite_lock_error(exc):
            err = type(exc)(f"WAL checkpoint failed after graph transaction committed: {exc}")
            for attr in ("sqlite_errorcode", "sqlite_errorname"):
                if hasattr(exc, attr):
                    try:
                        setattr(err, attr, getattr(exc, attr))
                    except Exception:
                        pass
            raise err from exc
    finally:
        try:
            conn.execute(f"PRAGMA busy_timeout = {SQLITE_BUSY_TIMEOUT_MS}")
        except sqlite3.OperationalError:
            pass


def _serialize_graph_to_wal_bytes(meta, file_rows, nodes, edges):
    """Build a complete SQLite graph in `:memory:` and serialize it with WAL format header bytes.

    Uses `Connection.serialize()` on Python 3.11+ and falls back to `Connection.backup()`
    inside a private system temporary directory on Python 3.9/3.10 so fresh builds work on
    macOS system Python without ever touching destination-directory pathnames.
    """
    mem_conn = sqlite3.connect(":memory:", isolation_level=None)
    try:
        mem_conn.execute("BEGIN IMMEDIATE")
        try:
            _write_graph_in_transaction(mem_conn, meta, file_rows, nodes, edges)
        except Exception:
            if mem_conn.in_transaction:
                try:
                    mem_conn.execute("ROLLBACK")
                except sqlite3.DatabaseError:
                    pass
            raise
        if hasattr(mem_conn, "serialize"):
            raw_bytes = bytearray(mem_conn.serialize())
        else:
            with tempfile.TemporaryDirectory(prefix="leverage-cg-") as tmp_dir:
                tmp_sqlite = os.path.join(tmp_dir, "build.sqlite")
                dst_conn = sqlite3.connect(tmp_sqlite, isolation_level=None)
                try:
                    mem_conn.backup(dst_conn)
                finally:
                    dst_conn.close()
                raw_bytes = bytearray(Path(tmp_sqlite).read_bytes())
    finally:
        mem_conn.close()
    if len(raw_bytes) < 100 or raw_bytes[:16] != b"SQLite format 3\x00":
        raise RuntimeError("Serialized SQLite database header is invalid")
    # SQLite WAL file-format version bytes (write version = 2, read version = 2).
    raw_bytes[18] = 2
    raw_bytes[19] = 2
    return raw_bytes


def _publish_serialized_sqlite_pinned(dst_fd, db_name, db_path_display, raw_bytes):
    """Publish serialized WAL SQLite bytes into `(dst_fd, db_name)` atomically:

    - Stages the new database inside a private `0o700` pinned directory (`stage_fd`)
      so staging files are never created or unlinked in the shared parent `dst_fd`.
    - Persists a pending-publication marker inside a private `0o700` pinned directory
      (`.{db_name}.publishing`) BEFORE `os.link`, and clears it via `unlink` inside
      the private marker dir + `rmdir` ONLY after post-link verification succeeds.
    - Never renames or unlinks any public file in `dst_fd`: if an unexpected sidecar
      appears after `os.link`, leaves the pending-publication marker in place (so all
      subsequent opens refuse the ambiguous DB+sidecar) and reports all conflicting paths.
    """
    _validate_db_leaf_name(db_name, db_path_display)
    parent_dir = Path(db_path_display).parent
    _check_no_pending_publication_pinned(dst_fd, db_name, db_path_display)

    chosen_stage = f".cg-stage-{secrets.token_hex(8)}"
    pending_name = _pending_publication_name(db_name)
    pending_full = str(parent_dir / pending_name)

    stage_fd = None
    stage_inode = None
    stage_created = False
    tmp_fd = None
    tmp_inode = None
    tmp_unlinked = False
    pdir_fd = None
    pdir_inode = None
    pstate_inode = None
    pending_cleared = False
    link_attempted = False
    stage_leaf = "stage.sqlite"
    pending_state_leaf = "state.json"

    def _clear_pending_marker():
        nonlocal pending_cleared, pdir_fd
        if pdir_fd is None or pending_cleared:
            return
        try:
            if pstate_inode is not None:
                try:
                    pst = os.stat(pending_state_leaf, dir_fd=pdir_fd, follow_symlinks=False)
                    if stat.S_ISREG(pst.st_mode) and (pst.st_dev, pst.st_ino) == pstate_inode:
                        os.unlink(pending_state_leaf, dir_fd=pdir_fd)
                except FileNotFoundError:
                    pass
        finally:
            fd_to_close = pdir_fd
            pdir_fd = None
            try:
                os.close(fd_to_close)
            except OSError:
                pass
        try:
            cur_pd = os.stat(pending_name, dir_fd=dst_fd, follow_symlinks=False)
            if stat.S_ISDIR(cur_pd.st_mode) and (cur_pd.st_dev, cur_pd.st_ino) == pdir_inode:
                os.rmdir(pending_name, dir_fd=dst_fd)
        except FileNotFoundError:
            pass
        pending_cleared = True

    try:
        try:
            os.stat(db_name, dir_fd=dst_fd, follow_symlinks=False)
        except FileNotFoundError:
            pass
        else:
            raise ValueError(f"Refusing to overwrite unexpected file at {db_path_display}")

        for suffix in ("-wal", "-shm", "-journal"):
            try:
                os.stat(db_name + suffix, dir_fd=dst_fd, follow_symlinks=False)
            except FileNotFoundError:
                continue
            raise ValueError(
                f"Refusing to create database: orphan SQLite sidecar exists at {str(db_path_display) + suffix}"
            )

        os.mkdir(chosen_stage, 0o700, dir_fd=dst_fd)
        stage_created = True
        try:
            stage_pre_st = os.stat(chosen_stage, dir_fd=dst_fd, follow_symlinks=False)
            if stat.S_ISDIR(stage_pre_st.st_mode) and stage_pre_st.st_uid == os.geteuid():
                stage_inode = (stage_pre_st.st_dev, stage_pre_st.st_ino)
            stage_fd = os.open(
                chosen_stage,
                os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0),
                dir_fd=dst_fd,
            )
        except Exception:
            if stage_fd is None and stage_inode is not None:
                try:
                    cur_sd = os.stat(chosen_stage, dir_fd=dst_fd, follow_symlinks=False)
                    if stat.S_ISDIR(cur_sd.st_mode) and (cur_sd.st_dev, cur_sd.st_ino) == stage_inode:
                        os.rmdir(chosen_stage, dir_fd=dst_fd)
                except OSError:
                    pass
                stage_created = False
            raise
        stage_st = os.fstat(stage_fd)
        if not stat.S_ISDIR(stage_st.st_mode) or stage_st.st_uid != os.geteuid():
            raise ValueError(f"Private staging directory verification failed for {db_path_display}")
        stage_inode = (stage_st.st_dev, stage_st.st_ino)

        tmp_flags = os.O_RDWR | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
        tmp_fd = os.open(stage_leaf, tmp_flags, 0o600, dir_fd=stage_fd)
        tmp_st = os.fstat(tmp_fd)
        tmp_inode = (tmp_st.st_dev, tmp_st.st_ino)

        view = memoryview(raw_bytes)
        written = 0
        while written < len(view):
            n = os.write(tmp_fd, view[written:])
            if n <= 0:
                raise OSError(errno.EIO, "Short write while writing serialized SQLite database")
            written += n
        os.fsync(tmp_fd)

        pre_tmp_st = os.stat(stage_leaf, dir_fd=stage_fd, follow_symlinks=False)
        if (
            not stat.S_ISREG(pre_tmp_st.st_mode)
            or (pre_tmp_st.st_dev, pre_tmp_st.st_ino) != tmp_inode
            or pre_tmp_st.st_size != len(raw_bytes)
        ):
            raise ValueError("Temporary graph database inode or content verification failed before publication")

        for suffix in ("-wal", "-shm", "-journal"):
            try:
                os.stat(db_name + suffix, dir_fd=dst_fd, follow_symlinks=False)
            except FileNotFoundError:
                continue
            raise ValueError(
                f"Refusing to create database: orphan SQLite sidecar exists at {str(db_path_display) + suffix}"
            )

        # Persist durable pending-publication marker inside a private pinned `0o700`
        # directory BEFORE linking `db_name` (cleared via `unlink` inside `pdir_fd` +
        # `rmdir`, never calling `os.unlink` on any file in shared `dst_fd`).
        marker_payload = json.dumps(
            {
                "db": str(db_path_display),
                "tmp_dev": tmp_inode[0],
                "tmp_ino": tmp_inode[1],
                "stage_rel": f"{chosen_stage}/{stage_leaf}",
            }
        ).encode("utf-8", errors="backslashreplace")
        os.mkdir(pending_name, 0o700, dir_fd=dst_fd)
        try:
            pdir_pre_st = os.stat(pending_name, dir_fd=dst_fd, follow_symlinks=False)
            if stat.S_ISDIR(pdir_pre_st.st_mode) and pdir_pre_st.st_uid == os.geteuid():
                pdir_inode = (pdir_pre_st.st_dev, pdir_pre_st.st_ino)
            pdir_fd = os.open(
                pending_name,
                os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0),
                dir_fd=dst_fd,
            )
        except Exception:
            if pdir_fd is None and pdir_inode is not None:
                try:
                    cur_pd = os.stat(pending_name, dir_fd=dst_fd, follow_symlinks=False)
                    if stat.S_ISDIR(cur_pd.st_mode) and (cur_pd.st_dev, cur_pd.st_ino) == pdir_inode:
                        os.rmdir(pending_name, dir_fd=dst_fd)
                except OSError:
                    pass
            raise
        pdir_st = os.fstat(pdir_fd)
        if not stat.S_ISDIR(pdir_st.st_mode) or pdir_st.st_uid != os.geteuid():
            raise ValueError(f"Pending publication marker directory verification failed for {db_path_display}")
        pdir_inode = (pdir_st.st_dev, pdir_st.st_ino)
        p_flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
        p_fd = os.open(pending_state_leaf, p_flags, 0o600, dir_fd=pdir_fd)
        try:
            p_st = os.fstat(p_fd)
            pstate_inode = (p_st.st_dev, p_st.st_ino)
            mview = memoryview(marker_payload)
            mw = 0
            while mw < len(mview):
                n = os.write(p_fd, mview[mw:])
                if n <= 0:
                    raise OSError(errno.EIO, "Short write on pending publication marker")
                mw += n
            os.fsync(p_fd)
        finally:
            os.close(p_fd)
        for dir_to_sync in (pdir_fd, dst_fd):
            os.fsync(dir_to_sync)

        link_attempted = True
        try:
            os.link(stage_leaf, db_name, src_dir_fd=stage_fd, dst_dir_fd=dst_fd, follow_symlinks=False)
        except FileExistsError as exc:
            _clear_pending_marker()
            raise ValueError(
                f"Refusing to overwrite unexpected file created concurrently at {db_path_display}"
            ) from exc
        except OSError:
            all_absent = True
            for suf in ("", "-wal", "-shm", "-journal"):
                try:
                    os.stat(db_name + suf, dir_fd=dst_fd, follow_symlinks=False)
                except FileNotFoundError:
                    continue
                except OSError:
                    all_absent = False
                    break
                else:
                    all_absent = False
                    break
            if all_absent:
                _clear_pending_marker()
            raise

        pub_st = os.stat(db_name, dir_fd=dst_fd, follow_symlinks=False)
        if not stat.S_ISREG(pub_st.st_mode) or (pub_st.st_dev, pub_st.st_ino) != tmp_inode:
            raise ValueError(
                f"Published graph database inode verification failed at {db_path_display} "
                f"(pending marker retained at {pending_full})"
            )

        # Post-link sidecar verification: if any unexpected sidecars appeared concurrently,
        # NEVER rename or unlink the public database; keep the pending-publication marker
        # in place so subsequent opens refuse the ambiguous DB+sidecar and report all paths.
        conflicting_sidecars = []
        for suffix in ("-wal", "-shm", "-journal"):
            sidecar_full = str(db_path_display) + suffix
            try:
                os.stat(db_name + suffix, dir_fd=dst_fd, follow_symlinks=False)
            except FileNotFoundError:
                continue
            except OSError as st_exc:
                conflicting_sidecars.append(f"{sidecar_full} (status unverified: {st_exc.strerror})")
            else:
                conflicting_sidecars.append(sidecar_full)
        if conflicting_sidecars:
            raise ValueError(
                f"Refusing to open newly published database {db_path_display}: unexpected SQLite "
                f"sidecar(s) appeared ({', '.join(conflicting_sidecars)}; "
                f"pending marker retained at {pending_full}; "
                f"inspect and remove the conflicting files manually before re-running `build`)."
            )

        # Publication verified clean: unlink the private staging entry, sync its
        # directory, remove the empty staging directory, and verify the public
        # database inode has st_nlink == 1 BEFORE clearing the pending marker.
        try:
            cur_tmp = os.stat(stage_leaf, dir_fd=stage_fd, follow_symlinks=False)
            if stat.S_ISREG(cur_tmp.st_mode) and (cur_tmp.st_dev, cur_tmp.st_ino) == tmp_inode:
                os.unlink(stage_leaf, dir_fd=stage_fd)
                tmp_unlinked = True
        except FileNotFoundError:
            tmp_unlinked = True
        os.fsync(stage_fd)
        sfd, stage_fd = stage_fd, None
        os.close(sfd)
        if stage_created and stage_inode is not None:
            try:
                cur_sd = os.stat(chosen_stage, dir_fd=dst_fd, follow_symlinks=False)
                if stat.S_ISDIR(cur_sd.st_mode) and (cur_sd.st_dev, cur_sd.st_ino) == stage_inode:
                    os.rmdir(chosen_stage, dir_fd=dst_fd)
                    stage_created = False
            except FileNotFoundError:
                stage_created = False
        os.fsync(dst_fd)
        final_pub_st = os.stat(db_name, dir_fd=dst_fd, follow_symlinks=False)
        if (
            not stat.S_ISREG(final_pub_st.st_mode)
            or (final_pub_st.st_dev, final_pub_st.st_ino) != tmp_inode
            or final_pub_st.st_nlink != 1
        ):
            raise ValueError(
                f"Published graph database link-count verification failed at {db_path_display} "
                f"(st_nlink={final_pub_st.st_nlink}; pending marker retained at {pending_full})"
            )

        _clear_pending_marker()
        os.fsync(dst_fd)
    finally:
        if not link_attempted and pdir_fd is not None and not pending_cleared:
            try:
                _clear_pending_marker()
            except OSError:
                pass
        if stage_fd is not None and tmp_inode is not None and not tmp_unlinked:
            try:
                cur_tmp = os.stat(stage_leaf, dir_fd=stage_fd, follow_symlinks=False)
                if stat.S_ISREG(cur_tmp.st_mode) and (cur_tmp.st_dev, cur_tmp.st_ino) == tmp_inode:
                    os.unlink(stage_leaf, dir_fd=stage_fd)
            except OSError:
                pass
        if tmp_fd is not None:
            _safe_close_repo_fd(tmp_fd, tmp_inode)
        if pdir_fd is not None:
            try:
                os.close(pdir_fd)
            except OSError:
                pass
        if stage_fd is not None:
            try:
                os.close(stage_fd)
            except OSError:
                pass
        if stage_created and stage_inode is not None:
            try:
                cur_sd = os.stat(chosen_stage, dir_fd=dst_fd, follow_symlinks=False)
                if stat.S_ISDIR(cur_sd.st_mode) and (cur_sd.st_dev, cur_sd.st_ino) == stage_inode:
                    os.rmdir(chosen_stage, dir_fd=dst_fd)
            except OSError:
                pass


def _write_new_sqlite_atomic(root, db_path, meta, file_rows, nodes, edges, dst_fd=None):
    """Build a brand-new WAL-mode SQLite database in memory and publish it atomically
    from a private pinned staging directory via `os.link`."""
    db_path = Path(db_path)
    persisted_meta = dict(meta)
    raw_bytes = _serialize_graph_to_wal_bytes(persisted_meta, file_rows, nodes, edges)
    _validate_db_path(root, db_path, check_orphan_sidecars=True)

    owns_dst_fd = dst_fd is None
    if owns_dst_fd:
        dst_fd, _, db_name = _open_pinned_db_parent(db_path)
    else:
        _verify_pinned_parent_realpath(dst_fd, db_path.parent)
        db_name = db_path.name
    try:
        _publish_serialized_sqlite_pinned(dst_fd, db_name, db_path, raw_bytes)
    finally:
        if owns_dst_fd:
            try:
                os.close(dst_fd)
            except OSError:
                pass
    return persisted_meta


def _open_pinned_existing_rw(db_path, dst_fd=None, expected_inode=None):
    """Open an existing DB in `rw` mode pinned to `(dst_fd, expected_inode)` and verify identity."""
    db_path = Path(db_path)
    owns_dst_fd = dst_fd is None
    if owns_dst_fd:
        dst_fd, parent_real, db_name = _open_pinned_db_parent(db_path)
    else:
        parent_real = _verify_pinned_parent_realpath(dst_fd, db_path.parent)
        db_name = db_path.name
    try:
        _check_no_pending_publication_pinned(dst_fd, db_name, db_path)
        _validate_sidecars_pinned(dst_fd, db_name, db_path)
        st = os.stat(db_name, dir_fd=dst_fd, follow_symlinks=False)
        if not stat.S_ISREG(st.st_mode):
            raise ValueError(f"Refusing non-regular file at graph database path: {db_path}")
        if st.st_nlink > 1:
            raise ValueError(f"Refusing hard-linked SQLite database (st_nlink={st.st_nlink}): {db_path}")
        cur_inode = (st.st_dev, st.st_ino)
        if expected_inode is not None and cur_inode != expected_inode:
            raise ValueError(f"Graph database changed identity before write: {db_path}")
        target_inode = expected_inode if expected_inode is not None else cur_inode
        pinned_path = os.path.join(parent_real, db_name)
        conn = _connect_sqlite(pinned_path, "rw")
        try:
            conn.execute(f"PRAGMA busy_timeout = {SQLITE_BUSY_TIMEOUT_MS}")
            conn.execute("BEGIN IMMEDIATE")
        except sqlite3.DatabaseError as exc:
            conn.close()
            _raise_typed_sqlite_error(db_path, exc, preserve_operational=True)
        try:
            post_dir = os.stat(db_name, dir_fd=dst_fd, follow_symlinks=False)
            post_path = os.lstat(pinned_path)
            if (
                not stat.S_ISREG(post_dir.st_mode)
                or (post_dir.st_dev, post_dir.st_ino) != target_inode
                or (post_path.st_dev, post_path.st_ino) != target_inode
            ):
                raise ValueError(f"Graph database changed identity during write open: {db_path}")
        except Exception:
            if conn.in_transaction:
                try:
                    conn.execute("ROLLBACK")
                except sqlite3.DatabaseError:
                    pass
            conn.close()
            raise
        return conn
    finally:
        if owns_dst_fd:
            try:
                os.close(dst_fd)
            except OSError:
                pass


def _verify_write_db_integrity(conn, db_path):
    """Run full B-tree and index integrity check before mutating an existing cache."""
    ic_rows = conn.execute("PRAGMA integrity_check(1)").fetchall()
    if not ic_rows or str(ic_rows[0][0]).lower() != "ok":
        detail = str(ic_rows[0][0]) if ic_rows else "empty integrity_check result"
        raise CorruptDatabaseError(
            _format_corrupt_db_message(
                db_path,
                f"Corrupted SQLite database at {db_path}: PRAGMA integrity_check failed ({detail})",
            )
        )


def _write_existing_sqlite_live(root, db_path, meta, file_rows, nodes, edges, dst_fd=None, expected_inode=None):
    """Atomically verify ownership and rebuild an existing DB on a single pinned connection."""
    db_path = Path(db_path)
    _validate_db_path(root, db_path, check_orphan_sidecars=True)
    conn = _open_pinned_existing_rw(db_path, dst_fd=dst_fd, expected_inode=expected_inode)
    persisted_meta = dict(meta)
    try:
        try:
            _verify_open_db_is_code_graph(conn, db_path, preserve_operational=True)
            _verify_write_db_integrity(conn, db_path)
            _write_graph_in_transaction(conn, persisted_meta, file_rows, nodes, edges)
            _ensure_wal_mode(conn)
        except (ForeignDatabaseError, LockedDatabaseError, CorruptDatabaseError):
            if conn.in_transaction:
                try:
                    conn.execute("ROLLBACK")
                except sqlite3.DatabaseError:
                    pass
            raise
        except sqlite3.DatabaseError as exc:
            if conn.in_transaction:
                try:
                    conn.execute("ROLLBACK")
                except sqlite3.DatabaseError:
                    pass
            if "no such module: fts5" in str(exc).lower():
                raise RuntimeError(
                    f"Cannot rebuild FTS5-enabled code-graph cache at {db_path} with an SQLite "
                    f"build lacking FTS5 support; remove {db_path} manually and re-run `build`, "
                    f"or use an FTS5-enabled Python/SQLite."
                ) from exc
            _raise_typed_sqlite_error(db_path, exc, preserve_operational=True)
        except Exception:
            if conn.in_transaction:
                try:
                    conn.execute("ROLLBACK")
                except sqlite3.DatabaseError:
                    pass
            raise
    finally:
        conn.close()
    return persisted_meta


def write_sqlite_live(root, db_path, meta, file_rows, nodes, edges):
    """Create a new DB atomically or rebuild an existing DB in-place under `_acquire_db_lock`."""
    db_path = Path(db_path)
    with _acquire_db_lock(root, db_path) as dst_fd:
        _validate_db_path(root, db_path, check_orphan_sidecars=True)
        _check_no_pending_publication_pinned(dst_fd, db_path.name, db_path)
        insp = _inspect_existing_db_readonly(db_path, allow_rw_fallback=True, dst_fd=dst_fd)
        if insp.status == "missing":
            return _write_new_sqlite_atomic(root, db_path, meta, file_rows, nodes, edges, dst_fd=dst_fd)
        elif insp.status == "ok":
            return _write_existing_sqlite_live(
                root, db_path, meta, file_rows, nodes, edges, dst_fd=dst_fd, expected_inode=insp.inode
            )
        elif insp.status == "locked":
            raise LockedDatabaseError(insp.error)
        elif insp.status == "corrupt":
            raise CorruptDatabaseError(_format_corrupt_db_message(db_path, insp.error))
        else:
            raise ForeignDatabaseError(insp.error)


def _register_search_udfs(conn):
    """Register deterministic Unicode case-folding search UDFs once per SQLite connection."""
    conn.create_function(
        "cg_contains_ci",
        2,
        lambda hay, needle: needle in (hay or "").casefold(),
        deterministic=True,
    )
    conn.create_function(
        "cg_startswith_ci",
        2,
        lambda hay, pref: (hay or "").casefold().startswith(pref),
        deterministic=True,
    )


def _open_verified_conn_under_lock(
    db_path, dst_fd, parent_real, allow_rw_fallback, allow_readonly_media_wal=False
):
    """Validate and open `db_path` while holding `LOCK_SH` or `LOCK_EX` on `dst_fd`.

    Returns `(conn, None)` on success or `(None, "wal_recovery")` when `allow_rw_fallback=False`
    encounters a non-empty `-wal` / `SQLITE_READONLY_RECOVERY` that must upgrade to `LOCK_EX`.
    """
    db_name = db_path.name
    _check_no_pending_publication_pinned(dst_fd, db_name, db_path)
    _validate_sidecars_pinned(dst_fd, db_name, db_path)
    try:
        leaf_st = os.stat(db_name, dir_fd=dst_fd, follow_symlinks=False)
    except OSError as exc:
        raise sqlite3.OperationalError(f"unable to open database file: {db_path}") from exc
    if not stat.S_ISREG(leaf_st.st_mode):
        raise ValueError(f"Refusing non-regular file at graph database path: {db_path}")
    if leaf_st.st_nlink > 1:
        raise ValueError(f"Refusing hard-linked SQLite database (st_nlink={leaf_st.st_nlink}): {db_path}")
    leaf_inode = (leaf_st.st_dev, leaf_st.st_ino)
    # Verify parent_real still identifies the exact locked dst_fd before opening SQLite.
    dst_st = os.fstat(dst_fd)
    real_st = os.stat(parent_real)
    if (real_st.st_dev, real_st.st_ino) != (dst_st.st_dev, dst_st.st_ino):
        raise ValueError(f"Graph database parent directory changed concurrently: {db_path.parent}")
    pinned_path = os.path.join(parent_real, db_name)
    # Direct open_db() never runs hot rollback-journal recovery automatically even on LOCK_EX upgrade.
    if allow_rw_fallback:
        try:
            j_st = os.stat(db_name + "-journal", dir_fd=dst_fd, follow_symlinks=False)
            if stat.S_ISREG(j_st.st_mode):
                raise ValueError(
                    f"Database at {db_path} has an unrecovered hot rollback journal; "
                    f"run `build` or `ensure_fresh` to recover under exclusive lock before calling open_db()."
                )
        except FileNotFoundError:
            pass
    insp = _inspect_existing_db_readonly(
        db_path,
        allow_rw_fallback=allow_rw_fallback,
        dst_fd=dst_fd,
        allow_readonly_media_wal=allow_readonly_media_wal,
    )
    if insp.status == "missing":
        raise sqlite3.OperationalError(f"unable to open database file: {db_path}")
    if insp.status == "locked":
        raise LockedDatabaseError(insp.error)
    if insp.status == "corrupt":
        raise CorruptDatabaseError(_format_corrupt_db_message(db_path, insp.error))
    if insp.status == "foreign":
        raise ForeignDatabaseError(insp.error)
    if insp.status == "retry_under_lock" and insp.journal_mode != "wal_no_shm":
        if insp.journal_mode == "hot_journal":
            raise ValueError(
                f"Database at {db_path} has an unrecovered hot rollback journal; "
                f"run `build` or `ensure_fresh` to recover under exclusive lock before calling open_db()."
            )
        return None, "wal_recovery"
    conn = None
    if allow_readonly_media_wal:
        conn = _connect_sqlite(pinned_path, "ro")
        try:
            conn.execute(f"PRAGMA busy_timeout = {SQLITE_BUSY_TIMEOUT_MS}")
            conn.execute("SELECT 1 FROM sqlite_master LIMIT 1").fetchall()
        except Exception:
            conn.close()
            raise
    else:
        try:
            conn = _connect_sqlite(pinned_path, "rw")
            conn.execute(f"PRAGMA busy_timeout = {SQLITE_BUSY_TIMEOUT_MS}")
            conn.execute("SELECT 1 FROM sqlite_master LIMIT 1").fetchall()
        except sqlite3.OperationalError:
            if conn is not None:
                conn.close()
                conn = None
            conn = _connect_sqlite(pinned_path, "ro")
            try:
                conn.execute(f"PRAGMA busy_timeout = {SQLITE_BUSY_TIMEOUT_MS}")
                conn.execute("SELECT 1 FROM sqlite_master LIMIT 1").fetchall()
            except Exception:
                conn.close()
                raise
        except Exception:
            if conn is not None:
                conn.close()
            raise
    try:
        post_dir_st = os.stat(db_name, dir_fd=dst_fd, follow_symlinks=False)
        post_path_st = os.lstat(pinned_path)
        if (
            (post_dir_st.st_dev, post_dir_st.st_ino) != leaf_inode
            or (post_path_st.st_dev, post_path_st.st_ino) != leaf_inode
        ):
            raise ValueError(f"Graph database identity changed during open: {db_path}")
    except Exception:
        conn.close()
        raise
    conn.row_factory = sqlite3.Row
    _register_search_udfs(conn)
    if hasattr(conn, "_mark_verified_graph_inode"):
        conn._mark_verified_graph_inode(leaf_inode)
    return conn, None


def open_db(db_path):
    db_path = Path(db_path)
    _check_raw_path_no_symlinks(db_path)
    _validate_db_leaf_name(db_path.name, db_path)
    need_exclusive_wal = False
    for _attempt in range(2):
        retry_unlocked_pub = False
        with _acquire_db_shared_lock_if_present(db_path, require_db_exists=False) as (
            dst_fd,
            parent_real,
            has_lock,
            db_exists,
        ):
            if dst_fd is not None:
                try:
                    _check_no_pending_publication_pinned(dst_fd, db_path.name, db_path)
                except ValueError:
                    if not has_lock and _attempt == 0:
                        retry_unlocked_pub = True
                    else:
                        raise
            if not retry_unlocked_pub:
                if dst_fd is None or parent_real is None or not db_exists:
                    raise sqlite3.OperationalError(f"unable to open database file: {db_path}")
                conn, retry_reason = _open_verified_conn_under_lock(
                    db_path, dst_fd, parent_real, allow_rw_fallback=False
                )
                if conn is not None:
                    return conn
                need_exclusive_wal = retry_reason == "wal_recovery"
                break

    if need_exclusive_wal:
        with contextlib.ExitStack() as lock_stack:
            try:
                ex_dst_fd, ex_parent_real = lock_stack.enter_context(_acquire_db_exclusive_lock_pinned(db_path))
            except OSError as exc:
                if exc.errno in (errno.EACCES, errno.EROFS, errno.EPERM):
                    with _acquire_db_shared_lock_if_present(db_path, require_db_exists=True) as (
                        ro_dst_fd,
                        ro_parent_real,
                        _ro_has_lock,
                        ro_db_exists,
                    ):
                        if ro_dst_fd is not None and ro_parent_real is not None and ro_db_exists:
                            conn, _ = _open_verified_conn_under_lock(
                                db_path,
                                ro_dst_fd,
                                ro_parent_real,
                                allow_rw_fallback=False,
                                allow_readonly_media_wal=True,
                            )
                            if conn is not None:
                                return conn
                    raise ValueError(
                        f"Database at {db_path} requires exclusive WAL recovery, which cannot run in a "
                        f"read-only directory ({exc.strerror or exc})."
                    ) from exc
                raise
            conn, _ = _open_verified_conn_under_lock(
                db_path, ex_dst_fd, ex_parent_real, allow_rw_fallback=True
            )
            return conn
    raise ValueError(f"Unable to open graph database at {db_path}")


def _promote_existing_db_to_wal(db_path, dst_fd=None, expected_inode=None):
    """Verify ownership on a pinned connection and promote an existing non-WAL DB to WAL."""
    conn = _open_pinned_existing_rw(db_path, dst_fd=dst_fd, expected_inode=expected_inode)
    try:
        try:
            try:
                _verify_open_db_is_code_graph(conn, db_path, preserve_operational=True)
                _verify_write_db_integrity(conn, db_path)
            finally:
                if conn.in_transaction:
                    try:
                        conn.execute("ROLLBACK")
                    except sqlite3.DatabaseError:
                        pass
            _ensure_wal_mode(conn)
        except sqlite3.DatabaseError as exc:
            _raise_typed_sqlite_error(db_path, exc, preserve_operational=True)
    finally:
        conn.close()


def _update_existing_db_head(db_path, head_sha, full_fp, dst_fd=None, expected_inode=None):
    """Update only git_head and fingerprint on an ownership-verified existing DB."""
    conn = _open_pinned_existing_rw(db_path, dst_fd=dst_fd, expected_inode=expected_inode)
    try:
        try:
            _verify_open_db_is_code_graph(conn, db_path, preserve_operational=True)
            _verify_write_db_integrity(conn, db_path)
            conn.execute("INSERT OR REPLACE INTO meta (key, value) VALUES ('git_head', ?)", (head_sha,))
            conn.execute("INSERT OR REPLACE INTO meta (key, value) VALUES ('fingerprint', ?)", (full_fp,))
            conn.execute("COMMIT")
            _ensure_wal_mode(conn)
            return dict(conn.execute("SELECT key, value FROM meta").fetchall())
        except (ForeignDatabaseError, LockedDatabaseError, CorruptDatabaseError):
            if conn.in_transaction:
                try:
                    conn.execute("ROLLBACK")
                except sqlite3.DatabaseError:
                    pass
            raise
        except sqlite3.DatabaseError as exc:
            if conn.in_transaction:
                try:
                    conn.execute("ROLLBACK")
                except sqlite3.DatabaseError:
                    pass
            _raise_typed_sqlite_error(db_path, exc, preserve_operational=True)
        except Exception:
            if conn.in_transaction:
                try:
                    conn.execute("ROLLBACK")
                except sqlite3.DatabaseError:
                    pass
            raise
    finally:
        conn.close()


def ensure_fresh(root, db_path, force=False, refresh=True):
    """Ensure the SQLite graph exists and matches current tracked files and HEAD."""
    root = Path(root)
    db_path = Path(db_path)

    _validate_db_path(root, db_path, check_orphan_sidecars=False)

    # Fast read-only check under LOCK_SH (when `.lock` exists) so readers never
    # observe a first-build publication before the publisher completes post-link
    # verification, and never create sidecars during publication.
    fast_meta = None
    fast_schema_ok = False
    fast_journal_mode = ""
    need_wal_recovery = False
    def _is_meta_up_to_date(meta, schema_ok_flag, jmode):
        if not (
            meta is not None
            and not force
            and meta.get("graph_magic") == GRAPH_MAGIC
            and meta.get("schema_version") == SCHEMA_VERSION
            and schema_ok_flag
            and jmode == "wal"
        ):
            return False
        skip_inodes = _active_sqlite_inodes(db_path)
        try:
            rfd = _open_root_dir_fd(root)
        except OSError as r_exc:
            if r_exc.errno in _FD_EXHAUSTION_ERRNOS:
                raise
            raise ValueError(f"Unable to open repository root directory {root}: {r_exc}") from r_exc
        try:
            tracked_files = git_tracked_files(root, root_fd=rfd)
            head = git_head_sha(root, root_fd=rfd)
            _, f_fp, tot_fp = compute_file_stats(
                root, tracked_files, git_head=head, root_fd=rfd, skip_inodes=skip_inodes
            )
        finally:
            os.close(rfd)
        return (
            meta.get("files_fingerprint") == f_fp
            and meta.get("git_head") == head
            and meta.get("fingerprint") == tot_fp
        )

    if os.path.lexists(db_path) or os.path.lexists(db_path.parent / _pending_publication_name(db_path.name)):
        for _attempt in range(2):
            retry_unlocked_pub = False
            with _acquire_db_shared_lock_if_present(db_path, require_db_exists=False) as (
                shared_dst_fd,
                _shared_parent_real,
                has_shared_lock,
                shared_db_exists,
            ):
                if shared_dst_fd is not None:
                    try:
                        _check_no_pending_publication_pinned(shared_dst_fd, db_path.name, db_path)
                    except ValueError:
                        if not has_shared_lock and _attempt == 0:
                            retry_unlocked_pub = True
                        else:
                            raise
                if not retry_unlocked_pub:
                    if shared_dst_fd is not None and shared_db_exists:
                        insp = _inspect_existing_db_readonly(
                            db_path, allow_rw_fallback=False, dst_fd=shared_dst_fd
                        )
                        if insp.status == "ok":
                            fast_meta, fast_schema_ok, fast_journal_mode = (
                                insp.meta,
                                insp.schema_ok,
                                insp.journal_mode,
                            )
                            if not force and not refresh:
                                _check_schema_compatible_for_query(db_path, fast_meta, fast_schema_ok)
                                return {"action": "skipped", "db": str(db_path)}
                        elif insp.status == "corrupt":
                            raise CorruptDatabaseError(_format_corrupt_db_message(db_path, insp.error))
                        elif insp.status == "locked":
                            raise LockedDatabaseError(insp.error)
                        elif insp.status == "foreign":
                            raise ForeignDatabaseError(insp.error)
                        elif insp.status == "retry_under_lock" and insp.journal_mode == "hot_journal" and not refresh and not force:
                            raise ValueError(
                                f"Database at {db_path} has an unrecovered hot rollback journal; "
                                f"re-run without --no-refresh to recover under exclusive lock."
                            )
                        elif insp.status == "retry_under_lock" and insp.journal_mode == "wal_recovery":
                            need_wal_recovery = True
                        # insp.status in ("missing", "retry_under_lock") falls through to LOCK_EX
                    break

        if _is_meta_up_to_date(fast_meta, fast_schema_ok, fast_journal_mode):
            return {"action": "up_to_date", "db": str(db_path), "meta": fast_meta}

    with contextlib.ExitStack() as lock_stack:
        try:
            dst_fd = lock_stack.enter_context(_acquire_db_lock(root, db_path))
        except OSError as exc:
            if need_wal_recovery and not force and exc.errno in (errno.EACCES, errno.EROFS, errno.EPERM):
                ro_meta = None
                ro_schema_ok = False
                ro_journal_mode = ""
                with _acquire_db_shared_lock_if_present(db_path, require_db_exists=True) as (
                    ro_dst_fd,
                    _ro_parent_real,
                    _ro_has_lock,
                    ro_db_exists,
                ):
                    if ro_dst_fd is not None and ro_db_exists:
                        _check_no_pending_publication_pinned(ro_dst_fd, db_path.name, db_path)
                        ro_insp = _inspect_existing_db_readonly(
                            db_path,
                            allow_rw_fallback=False,
                            dst_fd=ro_dst_fd,
                            allow_readonly_media_wal=True,
                        )
                        if ro_insp.status == "ok":
                            if not refresh:
                                _check_schema_compatible_for_query(db_path, ro_insp.meta, ro_insp.schema_ok)
                                return {"action": "skipped", "db": str(db_path)}
                            ro_meta, ro_schema_ok, ro_journal_mode = (
                                ro_insp.meta,
                                ro_insp.schema_ok,
                                ro_insp.journal_mode,
                            )
                        elif ro_insp.status == "corrupt":
                            raise CorruptDatabaseError(_format_corrupt_db_message(db_path, ro_insp.error))
                        elif ro_insp.status == "locked":
                            raise LockedDatabaseError(ro_insp.error)
                        elif ro_insp.status == "foreign":
                            raise ForeignDatabaseError(ro_insp.error)
                if ro_meta is not None:
                    if _is_meta_up_to_date(ro_meta, ro_schema_ok, ro_journal_mode):
                        return {"action": "up_to_date", "db": str(db_path), "meta": ro_meta}
                    raise
                if not refresh:
                    raise ValueError(
                        f"Database at {db_path} requires exclusive WAL recovery, which cannot run in a "
                        f"read-only directory ({exc.strerror or exc})."
                    ) from exc
            raise
        _validate_db_path(root, db_path, check_orphan_sidecars=True)
        db_name = db_path.name
        _check_no_pending_publication_pinned(dst_fd, db_name, db_path)

        insp = _inspect_existing_db_readonly(db_path, allow_rw_fallback=True, dst_fd=dst_fd)
        db_exists = insp.status != "missing"
        existing_inode = insp.inode if db_exists else None
        existing_meta = {}
        schema_ok = False
        journal_mode = ""

        if db_exists:
            if insp.status != "ok":
                if insp.status == "locked":
                    raise LockedDatabaseError(insp.error)
                if insp.status == "corrupt":
                    raise CorruptDatabaseError(_format_corrupt_db_message(db_path, insp.error))
                raise ForeignDatabaseError(insp.error)
            existing_meta, schema_ok, journal_mode = insp.meta, insp.schema_ok, insp.journal_mode
            if not force and not refresh:
                _check_schema_compatible_for_query(db_path, existing_meta, schema_ok)
                return {"action": "skipped", "db": str(db_path)}

        # Scan the repository with NO SQLite write connection open, pinning root_fd once
        # and skipping any inode matching active in-process SQLite DBs or the target DB.
        skip_inodes = _active_sqlite_inodes(db_path)
        try:
            root_fd = _open_root_dir_fd(root)
        except OSError as exc:
            if exc.errno in _FD_EXHAUSTION_ERRNOS:
                raise
            raise ValueError(f"Unable to open repository root directory {root}: {exc}") from exc
        try:
            tracked = git_tracked_files(root, root_fd=root_fd)
            head_sha = git_head_sha(root, root_fd=root_fd)
            file_stats, files_fp, full_fp, file_bytes = scan_repo_files(
                root,
                tracked,
                git_head=head_sha,
                collect_bytes=True,
                root_fd=root_fd,
                skip_inodes=skip_inodes,
            )
        finally:
            os.close(root_fd)

        if (
            not force
            and db_exists
            and existing_meta.get("graph_magic") == GRAPH_MAGIC
            and existing_meta.get("schema_version") == SCHEMA_VERSION
            and schema_ok
            and existing_meta.get("files_fingerprint") == files_fp
        ):
            if existing_meta.get("git_head") == head_sha and existing_meta.get("fingerprint") == full_fp:
                has_uncheckpointed_wal = False
                try:
                    w_st = os.stat(db_name + "-wal", dir_fd=dst_fd, follow_symlinks=False)
                    has_uncheckpointed_wal = stat.S_ISREG(w_st.st_mode) and w_st.st_size > 0
                except FileNotFoundError:
                    pass
                if journal_mode != "wal" or has_uncheckpointed_wal:
                    if not (
                        journal_mode == "wal"
                        and has_uncheckpointed_wal
                        and _has_readonly_nonempty_shm(dst_fd, db_name)
                    ):
                        _promote_existing_db_to_wal(db_path, dst_fd=dst_fd, expected_inode=existing_inode)
                return {"action": "up_to_date", "db": str(db_path), "meta": existing_meta}
            new_meta = _update_existing_db_head(
                db_path, head_sha, full_fp, dst_fd=dst_fd, expected_inode=existing_inode
            )
            return {"action": "updated_head", "db": str(db_path), "meta": new_meta}

        # Build the full graph completely in memory before touching SQLite.
        builder = GraphBuilder(root)
        meta, file_rows, nodes, edges = builder.build_full(
            tracked=tracked,
            file_stats=file_stats,
            files_fp=files_fp,
            full_fp=full_fp,
            head_sha=head_sha,
            file_bytes=file_bytes,
        )

        if not db_exists:
            meta = _write_new_sqlite_atomic(root, db_path, meta, file_rows, nodes, edges, dst_fd=dst_fd)
        else:
            meta = _write_existing_sqlite_live(
                root, db_path, meta, file_rows, nodes, edges, dst_fd=dst_fd, expected_inode=existing_inode
            )
        return {"action": "rebuilt", "db": str(db_path), "meta": meta}


# ---------------------------------------------------------------------------
# Query Engine
# ---------------------------------------------------------------------------

def _escape_like(value):
    return value.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")


_GIT_SHA_RE = re.compile(r"^[0-9a-f]{40,64}$")


def _git_tree_regular_files(root, rev_sha, root_fd=None):
    """Return `(regular_paths, error)` for regular tracked blobs (`100644`/`100755`) in `rev_sha`."""
    proc = _run_git(root, ["ls-tree", "-r", "-z", rev_sha], root_fd=root_fd, check=False)
    if proc.returncode != 0:
        err = proc.stderr.decode("utf-8", errors="replace").strip() or f"git ls-tree exited with {proc.returncode}"
        return None, err
    return _parse_git_z_regular_entries(proc.stdout), None


def _git_index_regular_files(root, root_fd=None):
    """Return `(regular_paths, error)` for regular staged blobs (`100644`/`100755`) in the Git index."""
    proc = _run_git(root, ["ls-files", "-s", "-z"], root_fd=root_fd, check=False)
    if proc.returncode != 0:
        err = proc.stderr.decode("utf-8", errors="replace").strip() or f"git ls-files exited with {proc.returncode}"
        return None, err
    return _parse_git_z_regular_entries(proc.stdout), None


def _resolve_git_commit(root, rev, root_fd=None):
    """Safely resolve a git revision to a verified hex commit SHA."""
    if not isinstance(rev, str) or not rev or rev != rev.strip():
        return None, f"Invalid git revision: {rev!r}"
    if rev.startswith("-") or any(ch in rev for ch in ("\x00", "\n", "\r")):
        return None, f"Refusing unsafe git revision: {rev!r}"
    proc = _run_git(
        root,
        ["rev-parse", "--verify", "--end-of-options", f"{rev}^{{commit}}"],
        root_fd=root_fd,
        check=False,
    )
    if proc.returncode != 0:
        err = proc.stderr.decode("utf-8", errors="replace").strip() or f"Could not resolve revision: {rev}"
        return None, err
    sha = proc.stdout.decode("utf-8", errors="replace").strip()
    if not _GIT_SHA_RE.fullmatch(sha):
        return None, f"Unexpected git revision resolution output for {rev!r}"
    return sha, None


class CodeGraphQuery:
    def __init__(self, root, db_path=None, refresh=True):
        self.root = Path(root)
        self.db_path = Path(db_path) if db_path else (self.root / DEFAULT_DB_REL)
        self.refresh_info = ensure_fresh(self.root, self.db_path, refresh=refresh)
        self.conn = open_db(self.db_path)
        self._search_udfs_registered = True

    def close(self):
        self.conn.close()

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        self.close()

    @contextlib.contextmanager
    def _read_snapshot(self):
        """Pin a single consistent SQLite read transaction across multi-statement queries."""
        if self.conn.in_transaction:
            yield
            return
        self.conn.execute("BEGIN DEFERRED")
        try:
            yield
        finally:
            if self.conn.in_transaction:
                try:
                    self.conn.execute("COMMIT")
                except sqlite3.DatabaseError:
                    try:
                        self.conn.execute("ROLLBACK")
                    except sqlite3.DatabaseError:
                        pass

    def _row_to_node(self, row):
        return {
            "id": row["id"],
            "kind": row["kind"],
            "name": row["name"],
            "qualified_name": row["qualified_name"],
            "file": row["file"],
            "line": row["line"],
            "end_line": row["end_line"],
            "unit": row["unit"],
            "summary": row["summary"],
            "metadata": json.loads(row["metadata_json"] or "{}"),
        }

    def status(self):
        with self._read_snapshot():
            meta = dict(self.conn.execute("SELECT key, value FROM meta").fetchall())
            by_node_kind = dict(
                self.conn.execute("SELECT kind, COUNT(*) FROM nodes GROUP BY kind ORDER BY COUNT(*) DESC").fetchall()
            )
            by_edge_kind = dict(
                self.conn.execute("SELECT kind, COUNT(*) FROM edges GROUP BY kind ORDER BY COUNT(*) DESC").fetchall()
            )
            by_lang = dict(
                self.conn.execute("SELECT language, COUNT(*) FROM files GROUP BY language ORDER BY COUNT(*) DESC").fetchall()
            )
        return {
            "db": str(self.db_path),
            "refresh": self.refresh_info.get("action"),
            "meta": meta,
            "nodes_by_kind": by_node_kind,
            "edges_by_kind": by_edge_kind,
            "files_by_language": by_lang,
        }

    def summary(self):
        with self._read_snapshot():
            st = self.status()
            units = []
            for row in self.conn.execute(
                "SELECT u.name, u.metadata_json, "
                "(SELECT COUNT(*) FROM files f WHERE f.unit = u.name) AS files, "
                "(SELECT COUNT(*) FROM nodes n WHERE n.unit = u.name AND n.kind = 'symbol') AS symbols "
                "FROM nodes u WHERE u.kind = 'unit' ORDER BY files DESC, u.name ASC"
            ):
                meta = json.loads(row["metadata_json"] or "{}")
                units.append({
                    "unit": row["name"],
                    "declared": bool(meta.get("declared")),
                    "folder": meta.get("folder"),
                    "allowed_imports": meta.get("allowed_imports", []),
                    "files": row["files"],
                    "symbols": row["symbols"],
                })

            # Top hub files ("god nodes") by inbound degree, excluding tests and generated files
            hubs = []
            for row in self.conn.execute(
                "SELECT n.id, n.qualified_name, n.unit, COUNT(e.src) AS in_degree "
                "FROM nodes n JOIN edges e ON e.dst = n.id "
                "WHERE n.kind = 'file' AND n.file NOT LIKE 'docs/%' "
                "AND n.file NOT LIKE '%/Generated/%' "
                "AND e.kind IN ('imports', 'references_file', 'handled_by', 'tests') "
                "GROUP BY n.id ORDER BY in_degree DESC LIMIT 15"
            ):
                hubs.append({"file": row["qualified_name"], "unit": row["unit"], "in_degree": row["in_degree"]})

        return {
            "meta": st["meta"],
            "nodes_by_kind": st["nodes_by_kind"],
            "edges_by_kind": st["edges_by_kind"],
            "units": units,
            "top_hub_files": hubs,
        }

    def search(self, query, kind=None, unit=None, limit=20):
        q = query.strip()
        if not q or "\x00" in q or limit <= 0:
            return []
        distinct_terms = list(dict.fromkeys(tok for tok in q.split() if tok))
        if len(distinct_terms) > MAX_SEARCH_TERMS:
            raise SearchTermLimitError(
                f"Search query exceeds maximum of {MAX_SEARCH_TERMS} distinct terms "
                f"(got {len(distinct_terms)})"
            )
        results = []
        seen = set()

        filter_clauses = []
        filter_params = []
        if kind:
            filter_clauses.append("n.kind = ?")
            filter_params.append(kind)
        if unit:
            filter_clauses.append("n.unit = ?")
            filter_params.append(unit)
        filter_sql = (" AND " + " AND ".join(filter_clauses)) if filter_clauses else ""

        def add_rows(rows):
            for row in rows:
                if row["id"] in seen:
                    continue
                seen.add(row["id"])
                results.append(self._row_to_node(row))
                if len(results) >= limit:
                    return True
            return False

        with self._read_snapshot():
            # 1. Exact ID / name / qualified_name
            exact = self.conn.execute(
                f"SELECT n.* FROM nodes n WHERE (n.id = ? OR n.name = ? OR n.qualified_name = ?){filter_sql} LIMIT ?",
                (q, q, q, *filter_params, limit),
            ).fetchall()
            if add_rows(exact):
                return results

            # 2. FTS5 search for alphanumeric/whitespace queries (including Unicode
            # letters so unicode61 case-folding matches accented terms like café/CAFÉ,
            # up to MAX_SEARCH_TERMS, ranked with bm25). Any query containing
            # non-alphanumeric punctuation/symbols skips FTS5 so unicode61 never
            # strips literal characters or pre-limits lookalikes.
            has_non_alnum = any(not (ch.isalnum() or ch.isspace()) for ch in q)
            has_fts = self.conn.execute("SELECT value FROM meta WHERE key = 'has_fts'").fetchone()
            if not has_non_alnum and has_fts and has_fts[0] == "1":
                fts_tokens = [f'"{tok}"*' for tok in distinct_terms]
                if fts_tokens:
                    fts_q = " AND ".join(fts_tokens)
                    try:
                        fts_rows = self.conn.execute(
                            "SELECT n.* FROM nodes_fts f JOIN nodes n ON n.id = f.id "
                            f"WHERE nodes_fts MATCH ?{filter_sql} "
                            "ORDER BY bm25(nodes_fts) LIMIT ?",
                            (fts_q, *filter_params, limit + len(seen)),
                        ).fetchall()
                        if add_rows(fts_rows):
                            return results
                    except sqlite3.OperationalError:
                        pass

            # 3. Literal substring search using deterministic Unicode case-folding UDFs
            # (`cg_contains_ci` / `cg_startswith_ci`, registered once when opening the
            # connection) so both ASCII and non-ASCII spellings (e.g. `STRASSE-map` and
            # `straße-map` matching `Straße-Map`) fold symmetrically in SQL before LIMIT.
            if not getattr(self, "_search_udfs_registered", False):
                _register_search_udfs(self.conn)
                self._search_udfs_registered = True
            q_cf = q.casefold()
            term_clauses = []
            term_params = []
            for tok in distinct_terms:
                tok_cf = tok.casefold()
                term_clauses.append(
                    "(cg_contains_ci(n.name, ?) OR cg_contains_ci(n.qualified_name, ?) "
                    "OR cg_contains_ci(n.file, ?) OR cg_contains_ci(n.summary, ?))"
                )
                term_params.extend((tok_cf, tok_cf, tok_cf, tok_cf))
            where_terms = " AND ".join(term_clauses)
            like_rows = self.conn.execute(
                f"SELECT n.* FROM nodes n WHERE ({where_terms}){filter_sql} "
                "ORDER BY CASE WHEN cg_startswith_ci(n.name, ?) THEN 0 "
                "WHEN cg_startswith_ci(n.qualified_name, ?) THEN 1 ELSE 2 END, length(n.qualified_name) "
                "LIMIT ?",
                (*term_params, *filter_params, q_cf, q_cf, limit + len(seen)),
            ).fetchall()
            add_rows(like_rows)
        return results

    def resolve_target(self, target, preferred_kinds=None, allow_fuzzy=True):
        """Resolve a user/agent string (ID, path, op, req, symbol) to matching node IDs."""
        if not isinstance(target, str) or not target:
            return []
        with self._read_snapshot():
            # Preserve exact node IDs (including `file:` paths with significant whitespace).
            raw_row = self.conn.execute("SELECT id FROM nodes WHERE id = ?", (target,)).fetchone()
            if raw_row:
                return [raw_row["id"]]

            t = target.strip()
            # Check exact unstripped `file:{target}` first. For generic lookups
            # (`preferred_kinds is None`), an exact filename match returns ONLY that
            # file so generic `impact` never seeds an unrelated trimmed file or op.
            # For typed lookups (`preferred_kinds` set), include trimmed explicit
            # non-file node IDs and typed shorthand candidates so `preferred_kinds`
            # still ranks typed matches ahead of colliding filenames.
            raw_file_row = self.conn.execute("SELECT id, kind FROM nodes WHERE id = ?", (f"file:{target}",)).fetchone()
            if raw_file_row is not None and not preferred_kinds:
                return [raw_file_row["id"]]
            candidates = []
            if raw_file_row is not None:
                candidates.append(raw_file_row["id"])
            if t:
                if t != target:
                    row = self.conn.execute("SELECT id FROM nodes WHERE id = ?", (t,)).fetchone()
                    if row and (raw_file_row is None or row["id"] != f"file:{t}"):
                        candidates.append(row["id"])
                if raw_file_row is None:
                    candidates.append(f"file:{t}")
                candidates.extend([
                    f"op:{t}",
                    f"command:{t}",
                    f"event:{t}",
                    f"req:{t}",
                    f"adr:{t}",
                    f"rule:{t}",
                    f"unit:{t}",
                    f"table:api:{t}",
                    f"table:accounts:{t}",
                    f"hook:{t}",
                    f"hold:{t}",
                    f"job:{t}",
                    f"provider:{t}",
                    f"harness:{t}",
                    f"schema:{t}",
                ])
            found = []
            seen_cids = set()
            for idx, cid in enumerate(candidates):
                if cid in seen_cids:
                    continue
                seen_cids.add(cid)
                r = self.conn.execute("SELECT id, kind FROM nodes WHERE id = ?", (cid,)).fetchone()
                if r:
                    found.append((r["id"], r["kind"], idx))
            if found:
                if preferred_kinds:
                    found.sort(key=lambda x: (0 if x[1] in preferred_kinds else 1, x[2], x[0]))
                return [f[0] for f in found]

            if not t:
                return []

            # Exact name or qualified_name match
            rows = self.conn.execute(
                "SELECT id, kind FROM nodes WHERE name = ? OR qualified_name = ? ORDER BY kind, id LIMIT 10",
                (t, t),
            ).fetchall()
            if rows:
                ids = [(r["id"], r["kind"]) for r in rows]
                if preferred_kinds:
                    ids.sort(key=lambda x: (0 if x[1] in preferred_kinds else 1, x[0]))
                return [i[0] for i in ids]

            # Path match for operations (e.g. /v1/board)
            if t.startswith("/"):
                op_rows = self.conn.execute(
                    "SELECT id FROM nodes WHERE kind = 'operation' AND qualified_name LIKE ? ESCAPE '\\' LIMIT 10",
                    (f"% {_escape_like(t)} %",),
                ).fetchall()
                if op_rows:
                    return [r["id"] for r in op_rows]

            if not allow_fuzzy:
                return []

            # Fallback: top search hit (skip when query exceeds distinct-term cap)
            try:
                hits = self.search(t, limit=5)
            except SearchTermLimitError:
                return []
            if preferred_kinds:
                hits.sort(key=lambda n: 0 if n["kind"] in preferred_kinds else 1)
            return [h["id"] for h in hits[:1]]

    def inspect(self, target, allow_fuzzy=True):
        with self._read_snapshot():
            ids = self.resolve_target(target) if allow_fuzzy else self.resolve_target(target, allow_fuzzy=False)
            if not ids:
                try:
                    suggestions = [n["id"] for n in self.search(target, limit=5)]
                except SearchTermLimitError:
                    suggestions = []
                return {"found": False, "target": target, "suggestions": suggestions}
            node_id = ids[0]
            node_row = self.conn.execute("SELECT * FROM nodes WHERE id = ?", (node_id,)).fetchone()
            if node_row is None:
                return {"found": False, "target": target, "suggestions": []}
            node = self._row_to_node(node_row)

            outbound = collections.defaultdict(list)
            for row in self.conn.execute(
                "SELECT e.kind AS ekind, e.line, n.id, n.kind, n.name, n.qualified_name, n.file, n.unit "
                "FROM edges e JOIN nodes n ON n.id = e.dst WHERE e.src = ? ORDER BY e.kind, n.qualified_name",
                (node_id,),
            ):
                outbound[row["ekind"]].append({
                    "id": row["id"],
                    "kind": row["kind"],
                    "name": row["qualified_name"],
                    "file": row["file"],
                    "unit": row["unit"],
                    "line": row["line"],
                })

            inbound = collections.defaultdict(list)
            for row in self.conn.execute(
                "SELECT e.kind AS ekind, e.line, n.id, n.kind, n.name, n.qualified_name, n.file, n.unit "
                "FROM edges e JOIN nodes n ON n.id = e.src WHERE e.dst = ? ORDER BY e.kind, n.qualified_name",
                (node_id,),
            ):
                inbound[row["ekind"]].append({
                    "id": row["id"],
                    "kind": row["kind"],
                    "name": row["qualified_name"],
                    "file": row["file"],
                    "unit": row["unit"],
                    "line": row["line"],
                })

        return {
            "found": True,
            "node": node,
            "other_matches": ids[1:],
            "outbound": dict(outbound),
            "inbound": dict(inbound),
        }

    def neighbors(self, target, depth=1, direction="both", edge_kind=None, limit=100):
        with self._read_snapshot():
            ids = self.resolve_target(target)
            if not ids:
                return {"found": False, "target": target}
            start = ids[0]
            if limit <= 0:
                return {
                    "found": True,
                    "root": start,
                    "depth": depth,
                    "direction": direction,
                    "nodes": [],
                    "edges": [],
                }
            visited = {start: 0}
            queue = collections.deque([(start, 0)])
            collected_edges = []

            while queue:
                cur, d = queue.popleft()
                if d >= depth:
                    continue
                queries = []
                if direction in ("both", "out"):
                    queries.append(("out", "SELECT src, dst, kind, file, line FROM edges WHERE src = ?"))
                if direction in ("both", "in"):
                    queries.append(("in", "SELECT src, dst, kind, file, line FROM edges WHERE dst = ?"))
                for dir_label, sql in queries:
                    for row in self.conn.execute(sql, (cur,)):
                        if edge_kind and row["kind"] != edge_kind:
                            continue
                        nxt = row["dst"] if dir_label == "out" else row["src"]
                        # Skip unit hub explosion unless specifically requested
                        if nxt.startswith("unit:") and not edge_kind and d > 0:
                            continue
                        if nxt not in visited:
                            if len(visited) >= limit:
                                continue
                            visited[nxt] = d + 1
                            queue.append((nxt, d + 1))
                        collected_edges.append({
                            "src": row["src"],
                            "dst": row["dst"],
                            "kind": row["kind"],
                            "file": row["file"],
                            "line": row["line"],
                        })

            node_rows = {}
            if visited:
                placeholders = ",".join("?" * len(visited))
                for r in self.conn.execute(f"SELECT * FROM nodes WHERE id IN ({placeholders})", list(visited.keys())):
                    n = self._row_to_node(r)
                    n["distance"] = visited[r["id"]]
                    node_rows[r["id"]] = n

        admitted_edges = []
        seen_edges = set()
        for e in collected_edges:
            if e["src"] not in node_rows or e["dst"] not in node_rows:
                continue
            ekey = (e["src"], e["dst"], e["kind"], e["file"], e["line"])
            if ekey in seen_edges:
                continue
            seen_edges.add(ekey)
            admitted_edges.append(e)
            if len(admitted_edges) >= limit * 3:
                break

        return {
            "found": True,
            "root": start,
            "depth": depth,
            "direction": direction,
            "nodes": sorted(node_rows.values(), key=lambda n: (n["distance"], n["kind"], n["id"])),
            "edges": admitted_edges,
        }

    def _impact_from_seed_ids(self, seed_ids, targets=None, unresolved=None, depth=2):
        """Compute blast radius directly from exact verified node IDs inside an active read snapshot."""
        seed_ids = list(dict.fromkeys(seed_ids))
        unresolved = list(unresolved or [])
        if not seed_ids:
            return {"found": False, "targets": list(targets or []), "unresolved": unresolved}

        # Expand seed files to include symbols defined in those files
        expanded_seeds = set(seed_ids)
        for sid in list(seed_ids):
            if sid.startswith("file:"):
                for r in self.conn.execute("SELECT src FROM edges WHERE dst = ? AND kind = 'defined_in'", (sid,)):
                    expanded_seeds.add(r["src"])

        visited = {s: 0 for s in expanded_seeds}
        queue = collections.deque((s, 0) for s in expanded_seeds)

        # Follow dependency & cross-boundary edges (avoid exploding through shared hubs)
        SKIP_INBOUND = {"belongs_to", "links_to", "cites_rule", "cites_adr", "emits_event", "opens_hold", "closes_hold"}
        SEAM_BRIDGE_KINDS = {"handled_by", "routed_to", "executes_command"}
        while queue:
            cur, d = queue.popleft()
            if d >= depth:
                continue
            # Inbound: who depends on cur?
            for r in self.conn.execute("SELECT src, kind FROM edges WHERE dst = ?", (cur,)):
                if r["kind"] in SKIP_INBOUND or r["src"].startswith("unit:"):
                    continue
                # Don't fan out from a shared controller file reached indirectly into unrelated ops
                if d > 0 and cur.startswith("file:") and r["kind"] == "handled_by":
                    continue
                step = 0 if (r["kind"] in SEAM_BRIDGE_KINDS and r["src"].startswith(("command:", "op:", "route:"))) else 1
                next_d = d + step
                if next_d <= depth and (r["src"] not in visited or next_d < visited[r["src"]]):
                    visited[r["src"]] = next_d
                    if step == 0:
                        queue.appendleft((r["src"], next_d))
                    else:
                        queue.append((r["src"], next_d))
            # Outbound structural seams (op -> route/command -> entry -> event, generator -> generated)
            for r in self.conn.execute(
                "SELECT dst, kind FROM edges WHERE src = ? AND kind IN "
                "('routed_to', 'executes_command', 'handled_by', 'emits_event', 'triggers_hook', 'generates', 'dispatches_command', 'maps_table')",
                (cur,),
            ):
                if d > 0 and r["kind"] == "dispatches_command":
                    continue
                step = 0 if (r["kind"] in SEAM_BRIDGE_KINDS and r["dst"].startswith(("command:", "op:", "route:"))) else 1
                next_d = d + step
                if next_d <= depth and (r["dst"] not in visited or next_d < visited[r["dst"]]):
                    visited[r["dst"]] = next_d
                    if step == 0:
                        queue.appendleft((r["dst"], next_d))
                    else:
                        queue.append((r["dst"], next_d))

        affected_files = set()
        affected_tests = set()
        affected_units = set()
        affected_ops = set()
        affected_cmds = set()
        affected_events = set()
        affected_reqs = set()
        affected_tables = set()

        file_roles = dict(self.conn.execute("SELECT path, role FROM files").fetchall())
        visited_ids = list(visited.keys())
        for offset in range(0, len(visited_ids), 500):
            chunk = visited_ids[offset:offset + 500]
            placeholders = ",".join("?" * len(chunk))
            for r in self.conn.execute(
                f"SELECT id, kind, name, qualified_name, file, unit, metadata_json FROM nodes WHERE id IN ({placeholders})",
                chunk,
            ):
                k = r["kind"]
                if r["unit"]:
                    affected_units.add(r["unit"])
                if k == "file":
                    meta = json.loads(r["metadata_json"] or "{}")
                    if meta.get("role") == "test":
                        affected_tests.add(r["file"])
                    else:
                        affected_files.add(r["file"])
                elif k == "symbol" and r["file"]:
                    if file_roles.get(r["file"]) == "test":
                        affected_tests.add(r["file"])
                    else:
                        affected_files.add(r["file"])
                elif k == "operation":
                    affected_ops.add(r["name"])
                elif k == "command":
                    affected_cmds.add(r["name"])
                elif k == "event":
                    affected_events.add(r["name"])
                elif k == "requirement":
                    affected_reqs.add(r["name"])
                elif k == "table":
                    affected_tables.add(r["qualified_name"])

        return {
            "found": True,
            "seeds": seed_ids,
            "unresolved": unresolved,
            "depth": depth,
            "units": sorted(affected_units),
            "operations": sorted(affected_ops),
            "commands": sorted(affected_cmds),
            "events": sorted(affected_events),
            "tables": sorted(affected_tables),
            "requirements": sorted(affected_reqs),
            "affected_files": sorted(affected_files),
            "tests_to_run": sorted(affected_tests),
        }

    def impact(self, targets, depth=2):
        """Compute blast radius (affected files, units, seams, and tests)."""
        if isinstance(targets, str):
            targets = [targets]
        with self._read_snapshot():
            seed_ids = []
            unresolved = []
            for t in targets:
                ids = self.resolve_target(t)
                if ids:
                    seed_ids.extend(ids[:2])
                else:
                    unresolved.append(t)
            return self._impact_from_seed_ids(seed_ids, targets=targets, unresolved=unresolved, depth=depth)

    def changed_impact(self, base="origin/main", depth=2):
        try:
            root_fd = _open_root_dir_fd(self.root)
        except OSError as exc:
            if exc.errno in _FD_EXHAUSTION_ERRNOS:
                raise
            return {"found": False, "base": base, "error": f"Unable to open repository root: {exc}", "changed_files": [], "impact": None}
        try:
            base_sha, err = _resolve_git_commit(self.root, base, root_fd=root_fd)
            if err is not None:
                return {"found": False, "base": base, "error": err, "changed_files": [], "impact": None}
            head_sha, head_err = _resolve_git_commit(self.root, "HEAD", root_fd=root_fd)
            if head_err is not None:
                return {"found": False, "base": base, "error": head_err, "changed_files": [], "impact": None}

            changed = set()
            worktree_deleted_or_typechanged = set()
            for idx_diff, git_args in enumerate((
                ["diff", "--name-status", "-z", f"{base_sha}...{head_sha}", "--"],
                ["diff", "--name-status", "-z", "--cached", "--"],
                ["diff", "--name-status", "-z", "--"],
            )):
                proc = _run_git(self.root, git_args, root_fd=root_fd, check=False)
                if proc.returncode != 0:
                    git_err = proc.stderr.decode("utf-8", errors="replace").strip() or f"git diff exited with {proc.returncode}"
                    return {"found": False, "base": base, "error": git_err, "changed_files": [], "impact": None}
                ch, dl, tc, _add = _parse_git_z_name_status(proc.stdout)
                changed.update(ch)
                if idx_diff == 2:
                    worktree_deleted_or_typechanged.update(dl)
                    worktree_deleted_or_typechanged.update(tc)

            if not changed:
                return {"found": True, "base": base, "base_sha": base_sha, "changed_files": [], "impact": None}

            mb_proc = _run_git(self.root, ["merge-base", base_sha, head_sha], root_fd=root_fd, check=False)
            if mb_proc.returncode != 0:
                mb_err = mb_proc.stderr.decode("utf-8", errors="replace").strip() or f"git merge-base exited with {mb_proc.returncode}"
                return {"found": False, "base": base, "error": mb_err, "changed_files": [], "impact": None}
            baseline_sha = mb_proc.stdout.decode("utf-8", errors="replace").strip()
            if not _GIT_SHA_RE.fullmatch(baseline_sha):
                return {"found": False, "base": base, "error": f"Unexpected git merge-base output for {base!r}", "changed_files": [], "impact": None}
            baseline_regular, tree_err = _git_tree_regular_files(self.root, baseline_sha, root_fd=root_fd)
            if tree_err is not None:
                return {"found": False, "base": base, "error": tree_err, "changed_files": [], "impact": None}

            tracked_regular_now, idx_err = _git_index_regular_files(self.root, root_fd=root_fd)
            if idx_err is not None:
                return {"found": False, "base": base, "error": idx_err, "changed_files": [], "impact": None}
            sorted_changed = sorted(changed)
            disk_states = {}
            for rel in sorted_changed:
                state, _ = _lstat_repo_path(root_fd, rel)
                disk_states[rel] = state
        finally:
            os.close(root_fd)

        def _find_matching_test_files(target_name_bytes):
            matches = []
            seen = set()

            def _collect(rows):
                for r in rows:
                    nid = r["id"]
                    if nid in seen:
                        continue
                    raw_cand = _decode_repo_rel_path(r["file"])
                    if raw_cand and posixpath.basename(raw_cand) == target_name_bytes:
                        seen.add(nid)
                        matches.append(nid)

            enc_suffix = urllib.parse.quote_from_bytes(target_name_bytes, safe="/._-")
            esc_enc = _escape_like(enc_suffix)
            _collect(
                self.conn.execute(
                    "SELECT id, file FROM nodes WHERE kind = 'file' "
                    "AND (file LIKE ? ESCAPE '\\' OR file = ?)",
                    (f"{NON_UTF8_PATH_PREFIX}%/{esc_enc}", f"{NON_UTF8_PATH_PREFIX}{enc_suffix}"),
                )
            )
            try:
                utf8_suffix = target_name_bytes.decode("utf-8")
            except UnicodeDecodeError:
                utf8_suffix = None
            if utf8_suffix is not None:
                esc_utf8 = _escape_like(utf8_suffix)
                _collect(
                    self.conn.execute(
                        "SELECT id, file FROM nodes WHERE kind = 'file' "
                        "AND file NOT LIKE ? ESCAPE '\\' "
                        "AND (file LIKE ? ESCAPE '\\' OR file = ?)",
                        (f"{NON_UTF8_PATH_PREFIX}%", f"%/{esc_utf8}", utf8_suffix),
                    )
                )
            return matches

        deleted_files = []
        existing_seed_ids = []
        deleted_seeds = []
        unresolved_files = []
        with self._read_snapshot():
            for rel in sorted_changed:
                fid = f"file:{rel}"
                has_node = self.conn.execute("SELECT 1 FROM nodes WHERE id = ?", (fid,)).fetchone() is not None
                if has_node:
                    existing_seed_ids.append(fid)
                # Classify a changed path in `deleted_files` only when the merge-base
                # tree contained a regular tracked file (`100644`/`100755`) at that path
                # and it was removed from the index, replaced by a non-regular entry on
                # disk (symlink/directory), or deleted/typechanged in the working tree
                # (preserving sparse-checkout-omitted tracked files).
                is_deleted = (
                    rel in baseline_regular
                    and (
                        rel not in tracked_regular_now
                        or disk_states.get(rel) == "excluded"
                        or (
                            disk_states.get(rel) != "regular"
                            and rel in worktree_deleted_or_typechanged
                        )
                    )
                )
                if is_deleted:
                    deleted_files.append(rel)
                elif not has_node and rel in tracked_regular_now and disk_states.get(rel) == "regular":
                    unresolved_files.append(rel)

            # For deleted files no longer in the live graph, infer still-present graph seeds
            # (commands, events, routes, or convention-named test files) inside the SAME
            # read snapshot so concurrent rebuilds cannot shift graph generations mid-call.
            existing_seed_set = set(existing_seed_ids)
            for rel in deleted_files:
                if f"file:{rel}" in existing_seed_set:
                    continue
                raw = _decode_repo_rel_path(rel)
                if not raw:
                    continue
                name_bytes = posixpath.basename(raw)
                cands = []
                if raw.startswith(b"api/lib/leverage/transitions/entries/") and name_bytes.endswith(b".rb"):
                    stem_bytes = name_bytes[:-3]
                    try:
                        stem = stem_bytes.decode("utf-8")
                    except UnicodeDecodeError:
                        stem = None
                    if stem is not None:
                        cands.append(f"command:{stem}")
                    cands.append(f"file:{_encode_git_path(b'api/test/engine/entries/' + stem_bytes + b'_test.rb')}")
                elif raw.startswith(b"api/app/controllers/") and name_bytes.endswith(b"_controller.rb"):
                    ctrl_bytes = raw[len(b"api/app/controllers/"):-len(b"_controller.rb")]
                    try:
                        ctrl = ctrl_bytes.decode("utf-8")
                    except UnicodeDecodeError:
                        ctrl = None
                    if ctrl is not None:
                        for r in self.conn.execute(
                            "SELECT id FROM nodes WHERE kind = 'route' AND name LIKE ? ESCAPE '\\'",
                            (f"{_escape_like(ctrl)}#%",),
                        ):
                            cands.append(r["id"])
                    cands.extend(_find_matching_test_files(name_bytes[:-3] + b"_test.rb"))
                elif name_bytes.endswith(b".rb") and not name_bytes.endswith(b"_test.rb"):
                    cands.extend(_find_matching_test_files(name_bytes[:-3] + b"_test.rb"))
                elif name_bytes.endswith(b".swift") and not name_bytes.endswith(b"Tests.swift"):
                    cands.extend(_find_matching_test_files(name_bytes[:-6] + b"Tests.swift"))
                elif name_bytes.endswith(b".py") and not name_bytes.startswith(b"test_"):
                    test_py = _sibling_graph_path(rel, lambda nb: b"test_" + nb)
                    test_sh = _sibling_graph_path(rel, lambda nb: b"test_" + nb[:-3] + b".sh")
                    if test_py:
                        cands.append(f"file:{test_py}")
                    if test_sh:
                        cands.append(f"file:{test_sh}")
                    if raw.startswith(b"mcp/"):
                        parts = raw.split(b"/")
                        if len(parts) >= 3:
                            pkg_tests_prefix = f"file:{_encode_git_path(parts[0] + b'/' + parts[1] + b'/tests/test_')}"
                            for r in self.conn.execute(
                                "SELECT id FROM nodes WHERE kind = 'file' AND id LIKE ? ESCAPE '\\'",
                                (f"{_escape_like(pkg_tests_prefix)}%.py",),
                            ):
                                cands.append(r["id"])
                elif name_bytes.endswith(b".sh") and not name_bytes.startswith(b"test_"):
                    test_sh = _sibling_graph_path(rel, lambda nb: b"test_" + nb)
                    if test_sh:
                        cands.append(f"file:{test_sh}")
                for cid in cands:
                    if self.conn.execute("SELECT 1 FROM nodes WHERE id = ?", (cid,)).fetchone():
                        deleted_seeds.append(cid)

            all_seed_ids = list(dict.fromkeys(existing_seed_ids + deleted_seeds))
            res = (
                self._impact_from_seed_ids(
                    all_seed_ids,
                    targets=all_seed_ids + unresolved_files,
                    unresolved=unresolved_files,
                    depth=depth,
                )
                if (all_seed_ids or unresolved_files)
                else None
            )

        out = {
            "found": True,
            "base": base,
            "base_sha": base_sha,
            "changed_files": sorted_changed,
            "impact": res,
        }
        if deleted_files:
            out["deleted_files"] = deleted_files
        return out

    def trace_operation(self, target, allow_fuzzy=True):
        with self._read_snapshot():
            ids = (
                self.resolve_target(target, preferred_kinds={"operation"})
                if allow_fuzzy
                else self.resolve_target(target, preferred_kinds={"operation"}, allow_fuzzy=False)
            )
            op_id = next((i for i in ids if i.startswith("op:")), None)
            if not op_id:
                return {"found": False, "target": target}
            op_row = self.conn.execute("SELECT * FROM nodes WHERE id = ?", (op_id,)).fetchone()
            if op_row is None:
                return {"found": False, "target": target}
            op_node = self._row_to_node(op_row)

            routes = [r["dst"] for r in self.conn.execute("SELECT dst FROM edges WHERE src = ? AND kind = 'routed_to'", (op_id,))]
            handlers = set()
            for r in self.conn.execute("SELECT dst FROM edges WHERE src = ? AND kind = 'handled_by'", (op_id,)):
                handlers.add(r["dst"])
            for rt in routes:
                for r in self.conn.execute("SELECT dst FROM edges WHERE src = ? AND kind = 'handled_by'", (rt,)):
                    handlers.add(r["dst"])

            commands = [r["dst"] for r in self.conn.execute("SELECT dst FROM edges WHERE src = ? AND kind = 'executes_command'", (op_id,))]
            entries, events, hooks, holds, tables = set(), set(), set(), set(), set()
            for cmd in commands:
                for r in self.conn.execute("SELECT dst, kind FROM edges WHERE src = ?", (cmd,)):
                    if r["kind"] == "handled_by":
                        entries.add(r["dst"])
                    elif r["kind"] == "emits_event":
                        events.add(r["dst"])
                    elif r["kind"] == "triggers_hook":
                        hooks.add(r["dst"])
                    elif r["kind"] in ("opens_hold", "closes_hold"):
                        holds.add((r["kind"], r["dst"]))
            for entry in list(entries):
                if entry.startswith("file:"):
                    for r in self.conn.execute("SELECT dst, kind FROM edges WHERE src = ?", (entry,)):
                        if r["kind"] == "references_table":
                            tables.add(r["dst"])
                        elif r["kind"] == "emits_event":
                            events.add(r["dst"])
            # For read-only operations (and controllers touching tables directly), also follow
            # controller -> references_table and controller -> Leverage::Reads::* -> references_table.
            if not commands:
                ctrl_files = {h for h in handlers if h.startswith("file:")}
                read_files = set(ctrl_files)
                for cf in ctrl_files:
                    for r in self.conn.execute(
                        "SELECT dst FROM edges WHERE src = ? AND kind = 'references_file'",
                        (cf,),
                    ):
                        if r["dst"].startswith("file:api/lib/leverage/reads/"):
                            read_files.add(r["dst"])
                for rf in read_files:
                    for r in self.conn.execute(
                        "SELECT dst FROM edges WHERE src = ? AND kind = 'references_table'",
                        (rf,),
                    ):
                        tables.add(r["dst"])

            direct_schemas = set()
            response_component_schemas = set()
            for r in self.conn.execute(
                "SELECT dst, metadata_json FROM edges WHERE src = ? AND kind = 'uses_schema'",
                (op_id,),
            ):
                meta = json.loads(r["metadata_json"] or "{}")
                if meta.get("via") == "response_component":
                    response_component_schemas.add(r["dst"])
                else:
                    direct_schemas.add(r["dst"])
            # BFS nested component schemas (e.g. HeartbeatTaskCompleted -> HeartbeatResult, CommandName)
            transitive_schemas = set(response_component_schemas - direct_schemas)
            schema_queue = collections.deque(direct_schemas | response_component_schemas)
            seen_schemas = set(direct_schemas | response_component_schemas)
            while schema_queue:
                sc = schema_queue.popleft()
                for r in self.conn.execute(
                    "SELECT dst FROM edges WHERE src = ? AND kind = 'references_schema'",
                    (sc,),
                ):
                    dst = r["dst"]
                    if dst not in seen_schemas:
                        seen_schemas.add(dst)
                        if dst not in direct_schemas:
                            transitive_schemas.add(dst)
                        schema_queue.append(dst)

            # Separate direct Swift transport callers, downstream Swift callers, and direct op tests
            swift_callers = set()
            downstream_swift = set()
            direct_op_tests = set()
            for r in self.conn.execute(
                "SELECT e.src, e.kind, f.role, f.path FROM edges e "
                "LEFT JOIN files f ON ('file:' || f.path) = e.src "
                "WHERE e.dst = ? AND e.kind IN ('calls_operation', 'uses_operation')",
                (op_id,),
            ):
                src = r["src"]
                role = r["role"]
                fpath = r["path"] or ""
                if role == "test":
                    direct_op_tests.add(src)
                elif fpath.endswith(".swift"):
                    if r["kind"] == "calls_operation":
                        swift_callers.add(src)
                    else:
                        downstream_swift.add(src)
            downstream_swift -= swift_callers

            # Requirements and tests touching controllers, entries, or callers.
            # Skip generic file-level test fan-out on high-degree Swift client facades
            # (e.g. AgentClient/OwnerClient with many unrelated tests); tests targeting
            # this specific operation are already collected via direct_op_tests.
            related_files = set()
            for nid in list(handlers) + list(entries) + list(swift_callers) + list(downstream_swift):
                row = self.conn.execute("SELECT file FROM nodes WHERE id = ?", (nid,)).fetchone()
                if row and row["file"]:
                    related_files.add(f"file:{row['file']}")
            reqs = set()
            tests = set(direct_op_tests)
            skipped_hub_tests = []
            for rf in sorted(related_files):
                for r in self.conn.execute("SELECT dst FROM edges WHERE src = ? AND kind = 'cites_requirement'", (rf,)):
                    reqs.add(r["dst"])
                rf_tests = [
                    r["src"]
                    for r in self.conn.execute("SELECT src FROM edges WHERE dst = ? AND kind = 'tests'", (rf,))
                ]
                is_swift_hub = (
                    rf.endswith(".swift")
                    and (rf in swift_callers or rf in downstream_swift)
                    and len(rf_tests) > 6
                )
                if not is_swift_hub:
                    tests.update(rf_tests)
                elif rf_tests:
                    skipped_hub_tests.append(sorted(rf_tests))
                f_row = self.conn.execute("SELECT role, path FROM files WHERE path = ?", (rf.removeprefix("file:"),)).fetchone()
                if f_row and f_row["role"] == "test":
                    tests.add(rf)
            # Fallback if skipping Swift hubs left an operation (e.g. get_health) with zero tests
            if not tests and skipped_hub_tests:
                skipped_hub_tests.sort(key=lambda xs: (len(xs), xs))
                tests.update(skipped_hub_tests[0])

        return {
            "found": True,
            "operation": op_node,
            "routes": sorted(routes),
            "controllers": sorted(handlers),
            "commands": sorted(commands),
            "transition_entries": sorted(entries),
            "events": sorted(events),
            "hooks": sorted(hooks),
            "holds": [{"kind": k, "hold": h} for k, h in sorted(holds)],
            "tables": sorted(tables),
            "schemas": sorted(direct_schemas),
            "transitive_schemas": sorted(transitive_schemas),
            "swift_callers": sorted(swift_callers),
            "downstream_swift_callers": sorted(downstream_swift),
            "requirements": sorted(reqs),
            "tests": sorted(tests),
        }

    def trace_requirement(self, req, allow_fuzzy=True):
        with self._read_snapshot():
            ids = (
                self.resolve_target(req, preferred_kinds={"requirement"})
                if allow_fuzzy
                else self.resolve_target(req, preferred_kinds={"requirement"}, allow_fuzzy=False)
            )
            req_id = next((i for i in ids if i.startswith("req:")), None)
            if not req_id:
                return {"found": False, "target": req}
            req_row = self.conn.execute("SELECT * FROM nodes WHERE id = ?", (req_id,)).fetchone()
            if req_row is None:
                return {"found": False, "target": req}
            node = self._row_to_node(req_row)
            by_unit = collections.defaultdict(list)
            tests = []
            adrs = []
            cited_source_file_ids = []
            already_cited = set()
            for r in self.conn.execute(
                "SELECT n.id, n.kind, n.qualified_name, n.file, n.unit, n.metadata_json "
                "FROM edges e JOIN nodes n ON n.id = e.src WHERE e.dst = ? AND e.kind = 'cites_requirement' "
                "ORDER BY n.unit, n.qualified_name",
                (req_id,),
            ):
                meta = json.loads(r["metadata_json"] or "{}")
                role = meta.get("role")
                already_cited.add(r["qualified_name"])
                if role == "adr":
                    adrs.append(r["qualified_name"])
                elif role == "test":
                    tests.append(r["qualified_name"])
                else:
                    by_unit[r["unit"] or "other"].append(r["qualified_name"])
                    if r["kind"] == "file" and role in ("source", "script", "mcp"):
                        cited_source_file_ids.append(r["id"])

            # 1-hop untagged dependents and tests of non-hub cited source files
            related_untagged_files = set()
            related_untagged_tests = set()
            for src_id in cited_source_file_ids:
                in_deg = self.conn.execute(
                    "SELECT COUNT(*) FROM edges WHERE dst = ? AND kind IN ('references_file', 'tests')",
                    (src_id,),
                ).fetchone()[0]
                if in_deg > 30:
                    continue
                for r in self.conn.execute(
                    "SELECT e.kind AS ekind, n.qualified_name, n.metadata_json "
                    "FROM edges e JOIN nodes n ON n.id = e.src "
                    "WHERE e.dst = ? AND e.kind IN ('references_file', 'tests') AND n.kind = 'file'",
                    (src_id,),
                ):
                    qname = r["qualified_name"]
                    if qname in already_cited:
                        continue
                    meta = json.loads(r["metadata_json"] or "{}")
                    if meta.get("role") == "test" or r["ekind"] == "tests":
                        related_untagged_tests.add(qname)
                    elif meta.get("role") in ("source", "script", "mcp", "contract"):
                        related_untagged_files.add(qname)
        return {
            "found": True,
            "requirement": node,
            "adrs": adrs,
            "references_by_unit": dict(by_unit),
            "tests": tests,
            "related_untagged_files": sorted(related_untagged_files),
            "related_untagged_tests": sorted(related_untagged_tests),
        }

    def trace_event(self, event_name, allow_fuzzy=True):
        with self._read_snapshot():
            ids = (
                self.resolve_target(event_name, preferred_kinds={"event"})
                if allow_fuzzy
                else self.resolve_target(event_name, preferred_kinds={"event"}, allow_fuzzy=False)
            )
            ev_id = next((i for i in ids if i.startswith("event:")), None)
            if not ev_id:
                return {"found": False, "target": event_name}
            ev_row = self.conn.execute("SELECT * FROM nodes WHERE id = ?", (ev_id,)).fetchone()
            if ev_row is None:
                return {"found": False, "target": event_name}
            node = self._row_to_node(ev_row)
            payload_files = [r["dst"] for r in self.conn.execute("SELECT dst FROM edges WHERE src = ? AND kind = 'schema_file'", (ev_id,))]
            emitters = []
            readers = []
            golden_traces = []
            tests = []
            for r in self.conn.execute(
                "SELECT e.kind AS ekind, n.id, n.kind, n.qualified_name, n.unit, n.metadata_json "
                "FROM edges e JOIN nodes n ON n.id = e.src WHERE e.dst = ? ORDER BY e.kind, n.qualified_name",
                (ev_id,),
            ):
                meta = json.loads(r["metadata_json"] or "{}")
                if meta.get("role") == "test":
                    tests.append(r["qualified_name"])
                elif r["qualified_name"].startswith("api/contract/traces/"):
                    golden_traces.append(r["qualified_name"])
                elif r["ekind"] == "emits_event":
                    emitters.append({"id": r["id"], "kind": r["kind"], "name": r["qualified_name"]})
                else:
                    readers.append({"id": r["id"], "kind": r["kind"], "name": r["qualified_name"], "unit": r["unit"]})
        return {
            "found": True,
            "event": node,
            "payload_schemas": sorted(payload_files),
            "emitters": emitters,
            "references": readers,
            "golden_traces": sorted(set(golden_traces)),
            "tests": sorted(set(tests)),
        }

    def trace_table(self, table_name, allow_fuzzy=True):
        with self._read_snapshot():
            ids = (
                self.resolve_target(table_name, preferred_kinds={"table"})
                if allow_fuzzy
                else self.resolve_target(table_name, preferred_kinds={"table"}, allow_fuzzy=False)
            )
            t_ids = [i for i in ids if i.startswith("table:")]
            if not t_ids:
                return {"found": False, "target": table_name}
            results = []
            for tid in t_ids:
                t_row = self.conn.execute("SELECT * FROM nodes WHERE id = ?", (tid,)).fetchone()
                if t_row is None:
                    continue
                node = self._row_to_node(t_row)
                fk_out = [
                    {"table": r["dst"], "metadata": json.loads(r["metadata_json"] or "{}")}
                    for r in self.conn.execute(
                        "SELECT dst, metadata_json FROM edges WHERE src = ? AND kind = 'foreign_key' ORDER BY dst, discriminator",
                        (tid,),
                    )
                ]
                fk_in = [
                    {"table": r["src"], "metadata": json.loads(r["metadata_json"] or "{}")}
                    for r in self.conn.execute(
                        "SELECT src, metadata_json FROM edges WHERE dst = ? AND kind = 'foreign_key' ORDER BY src, discriminator",
                        (tid,),
                    )
                ]
                models = [r["src"] for r in self.conn.execute("SELECT src FROM edges WHERE dst = ? AND kind = 'maps_table'", (tid,))]
                refs = [r["src"] for r in self.conn.execute("SELECT src FROM edges WHERE dst = ? AND kind = 'references_table'", (tid,))]
                results.append({
                    "table": node,
                    "foreign_keys_out": fk_out,
                    "foreign_keys_in": fk_in,
                    "models": sorted(models),
                    "referenced_by": sorted(refs),
                })
        if not results:
            return {"found": False, "target": table_name}
        return {"found": True, "tables": results}

    def shortest_path(self, source, target, max_depth=6):
        with self._read_snapshot():
            s_ids = self.resolve_target(source)
            t_ids = self.resolve_target(target)
            if not s_ids or not t_ids:
                return {"found": False, "source": source, "target": target, "resolved_source": s_ids, "resolved_target": t_ids}
            start, goal = s_ids[0], t_ids[0]
            if start == goal:
                return {"found": True, "source": start, "target": goal, "length": 0, "path": [start], "hops": []}

            # Undirected BFS avoiding noisy unit hubs
            parent = {start: None}
            queue = collections.deque([(start, 0)])
            while queue:
                cur, d = queue.popleft()
                if d >= max_depth:
                    continue
                for row in self.conn.execute(
                    "SELECT src, dst, kind FROM edges WHERE src = ? OR dst = ?",
                    (cur, cur),
                ):
                    if row["kind"] == "belongs_to":
                        continue
                    nxt = row["dst"] if row["src"] == cur else row["src"]
                    if nxt.startswith("unit:") and nxt != goal:
                        continue
                    if nxt not in parent:
                        parent[nxt] = (cur, row["src"], row["dst"], row["kind"])
                        if nxt == goal:
                            hops = []
                            node_cur = goal
                            while parent[node_cur] is not None:
                                prev, esrc, edst, ekind = parent[node_cur]
                                hops.append({"src": esrc, "dst": edst, "kind": ekind})
                                node_cur = prev
                            hops.reverse()
                            return {"found": True, "source": start, "target": goal, "length": len(hops), "hops": hops}
                        queue.append((nxt, d + 1))
        return {"found": False, "source": start, "target": goal, "max_depth": max_depth}

    def unit_deps(self, unit_filter=None):
        with self._read_snapshot():
            units = []
            for row in self.conn.execute("SELECT name, metadata_json FROM nodes WHERE kind = 'unit' ORDER BY name"):
                meta = json.loads(row["metadata_json"] or "{}")
                if not meta.get("declared"):
                    continue
                uname = row["name"]
                if unit_filter and uname != unit_filter:
                    continue
                observed_imports = [
                    r["target_unit"]
                    for r in self.conn.execute(
                        "SELECT DISTINCT CASE WHEN e.dst LIKE 'unit:%' THEN substr(e.dst, 6) ELSE n2.unit END AS target_unit "
                        "FROM edges e "
                        "JOIN nodes n1 ON n1.id = e.src "
                        "JOIN nodes n2 ON n2.id = e.dst "
                        "WHERE n1.unit = ? AND e.kind = 'imports' "
                        "AND (CASE WHEN e.dst LIKE 'unit:%' THEN substr(e.dst, 6) ELSE n2.unit END) != ? "
                        "ORDER BY target_unit",
                        (uname, uname),
                    )
                ]
                op_calls = self.conn.execute(
                    "SELECT COUNT(DISTINCT e.dst) FROM edges e JOIN nodes n ON n.id = e.src "
                    "WHERE n.unit = ? AND e.kind = 'calls_operation'",
                    (uname,),
                ).fetchone()[0]
                allowed = meta.get("allowed_imports", [])
                violations = sorted(set(observed_imports) - set(allowed))
                units.append({
                    "unit": uname,
                    "folder": meta.get("folder"),
                    "allowed_imports": allowed,
                    "observed_imports": observed_imports,
                    "violations": violations,
                    "api_operations_called": op_calls,
                })
        return {"units": units}


# ---------------------------------------------------------------------------
# Compact Text Formatting (token-efficient for terminal agents)
# ---------------------------------------------------------------------------

def format_text(command, data):
    if command == "build":
        m = data.get("meta", {})
        return (
            f"Code graph {data.get('action')}: {data.get('db')}\n"
            f"  head={m.get('git_head', '')[:12]} files={m.get('file_count')} "
            f"nodes={m.get('node_count')} edges={m.get('edge_count')}"
        )

    if command == "status":
        m = data["meta"]
        lines = [
            f"DB: {data['db']} ({data['refresh']})",
            f"HEAD: {m.get('git_head', '')[:12]}  Built: {m.get('built_at')}  "
            f"Files: {m.get('file_count')}  Nodes: {m.get('node_count')}  Edges: {m.get('edge_count')}",
            "Nodes: " + ", ".join(f"{k}={v}" for k, v in data["nodes_by_kind"].items()),
            "Edges: " + ", ".join(f"{k}={v}" for k, v in data["edges_by_kind"].items()),
        ]
        return "\n".join(lines)

    if command == "summary":
        m = data["meta"]
        nbk = data["nodes_by_kind"]
        lines = [
            f"# Leverage Code Graph ({m.get('git_head', '')[:12]})",
            f"Files: {m.get('file_count')} | Nodes: {m.get('node_count')} | Edges: {m.get('edge_count')}",
            "",
            "## Contract & Domain",
            (
                f"operations={nbk.get('operation', 0)}, commands={nbk.get('command', 0)}, "
                f"events={nbk.get('event', 0)}, schemas={nbk.get('schema', 0)}, "
                f"tables={nbk.get('table', 0)}, routes={nbk.get('route', 0)}, "
                f"requirements={nbk.get('requirement', 0)}, adrs={nbk.get('adr', 0)}, "
                f"rules={nbk.get('rule', 0)}, hooks={nbk.get('hook', 0)}, "
                f"holds={nbk.get('hold_reason', 0)}, providers={nbk.get('provider', 0)}, "
                f"harnesses={nbk.get('harness', 0)}"
            ),
            "",
            "## Units",
        ]
        for u in data["units"]:
            if u["files"] == 0 and not u["declared"]:
                continue
            allow = ", ".join(u["allowed_imports"]) if u["allowed_imports"] else "nothing"
            tag = f" [may import: {allow}]" if u["declared"] else ""
            lines.append(f"- {u['unit']}: {u['files']} files, {u['symbols']} symbols{tag}")
        lines.append("")
        lines.append("## Top hub files (inbound refs)")
        for h in data["top_hub_files"]:
            lines.append(f"- {h['file']} ({h['unit']}, in={h['in_degree']})")
        return "\n".join(lines)

    if command == "search":
        if not data:
            return "No matches."
        lines = []
        for n in data:
            loc = f" ({n['file']}:{n['line']})" if n.get("file") and n.get("line") else (f" ({n['file']})" if n.get("file") else "")
            lines.append(f"[{n['kind']}] {n['id']} — {n['qualified_name']}{loc}")
            if n.get("summary"):
                lines.append(f"    {n['summary']}")
        return "\n".join(lines)

    if command == "inspect":
        if not data.get("found"):
            sugg = ", ".join(data.get("suggestions", []))
            return f"Not found: {data.get('target')}" + (f"\nSuggestions: {sugg}" if sugg else "")
        n = data["node"]
        lines = [
            f"[{n['kind']}] {n['id']}",
            f"Name: {n['qualified_name']} | Unit: {n['unit']} | File: {n['file']}:{n['line'] or ''}",
        ]
        if n.get("summary"):
            lines.append(f"Summary: {n['summary']}")
        if data.get("other_matches"):
            lines.append("Other matches: " + ", ".join(data["other_matches"][:5]))
        for label, group in (("Outbound", data["outbound"]), ("Inbound", data["inbound"])):
            if group:
                lines.append(f"\n{label}:")
                for ek, items in group.items():
                    preview = ", ".join(i["id"] for i in items[:15])
                    more = f" (+{len(items) - 15} more)" if len(items) > 15 else ""
                    lines.append(f"  {ek} ({len(items)}): {preview}{more}")
        return "\n".join(lines)

    if command == "neighbors":
        if not data.get("found"):
            return f"Not found: {data.get('target')}"
        lines = [f"Neighbors of {data['root']} (depth={data['depth']}, dir={data['direction']}, nodes={len(data['nodes'])}):"]
        for n in data["nodes"]:
            if n["id"] == data["root"]:
                continue
            lines.append(f"  d={n['distance']} [{n['kind']}] {n['id']} ({n['unit']})")
        return "\n".join(lines)

    if command == "impact":
        if not data.get("found"):
            unresolved = data.get("unresolved") or []
            if unresolved:
                return f"Not found: {data.get('targets')} (unresolved: {', '.join(unresolved)})"
            return f"Not found: {data.get('targets')}"
        lines = [
            f"Impact for {', '.join(data['seeds'])} (depth={data['depth']}):",
            f"  Units ({len(data['units'])}): {', '.join(data['units'])}",
        ]
        if data.get("unresolved"):
            lines.append(
                f"  Unresolved ({len(data['unresolved'])}): {', '.join(data['unresolved'][:20])}"
            )
        for key, label in (
            ("operations", "Operations"),
            ("commands", "Commands"),
            ("events", "Events"),
            ("tables", "Tables"),
            ("requirements", "Requirements"),
        ):
            if data[key]:
                lines.append(f"  {label} ({len(data[key])}): {', '.join(data[key][:20])}")
        lines.append(f"  Affected source files ({len(data['affected_files'])}):")
        for f in data["affected_files"][:25]:
            lines.append(f"    - {f}")
        if len(data["affected_files"]) > 25:
            lines.append(f"    ... +{len(data['affected_files']) - 25} more")
        lines.append(f"  Tests to run ({len(data['tests_to_run'])}):")
        for t in data["tests_to_run"][:25]:
            lines.append(f"    - {t}")
        if len(data["tests_to_run"]) > 25:
            lines.append(f"    ... +{len(data['tests_to_run']) - 25} more")
        return "\n".join(lines)

    if command == "changed-impact":
        if not data.get("found", True):
            return f"Error comparing against {data.get('base')}: {data.get('error', 'git comparison failed')}"
        if not data["changed_files"]:
            return f"No changed files relative to {data['base']}."
        lines = [
            f"Changed files vs {data['base']} ({len(data['changed_files'])}): {', '.join(data['changed_files'][:15])}"
        ]
        if data.get("impact") is not None:
            lines.append(format_text("impact", data["impact"]))
        return "\n".join(lines)

    if command == "trace-op":
        if not data.get("found"):
            return f"Operation not found: {data.get('target')}"
        op = data["operation"]
        lines = [
            f"# Operation {op['name']}: {op['qualified_name']}",
            f"Summary: {op['summary']}",
        ]
        for key, label in (
            ("routes", "Routes"),
            ("controllers", "Controllers"),
            ("commands", "Commands"),
            ("transition_entries", "Transition entries"),
            ("events", "Events"),
            ("hooks", "Hooks"),
            ("tables", "Tables"),
            ("schemas", "OpenAPI schemas"),
            ("transitive_schemas", "Nested schemas"),
            ("swift_callers", "Swift callers"),
            ("downstream_swift_callers", "Downstream Swift"),
            ("requirements", "Requirements"),
            ("tests", "Tests"),
        ):
            vals = data.get(key) or []
            if vals:
                lines.append(f"  {label} ({len(vals)}): {', '.join(vals[:20])}" + (f" (+{len(vals) - 20} more)" if len(vals) > 20 else ""))
        if data["holds"]:
            lines.append("  Holds: " + ", ".join(f"{h['kind']}:{h['hold']}" for h in data["holds"]))
        return "\n".join(lines)

    if command == "trace-req":
        if not data.get("found"):
            return f"Requirement not found: {data.get('target')}"
        req = data["requirement"]
        lines = [f"# {req['name']} ({req['file']}:{req['line']})", f"Summary: {req['summary']}"]
        if data["adrs"]:
            lines.append("  ADRs: " + ", ".join(data["adrs"]))
        for u, items in data["references_by_unit"].items():
            lines.append(f"  [{u}] ({len(items)}): {', '.join(items[:15])}" + (f" (+{len(items) - 15} more)" if len(items) > 15 else ""))
        if data["tests"]:
            lines.append(
                f"  Tests ({len(data['tests'])}): {', '.join(data['tests'][:15])}"
                + (f" (+{len(data['tests']) - 15} more)" if len(data["tests"]) > 15 else "")
            )
        rel_files = data.get("related_untagged_files") or []
        if rel_files:
            lines.append(
                f"  Related 1-hop untagged files ({len(rel_files)}): {', '.join(rel_files[:15])}"
                + (f" (+{len(rel_files) - 15} more)" if len(rel_files) > 15 else "")
            )
        rel_tests = data.get("related_untagged_tests") or []
        if rel_tests:
            lines.append(
                f"  Related 1-hop untagged tests ({len(rel_tests)}): {', '.join(rel_tests[:15])}"
                + (f" (+{len(rel_tests) - 15} more)" if len(rel_tests) > 15 else "")
            )
        return "\n".join(lines)

    if command == "trace-event":
        if not data.get("found"):
            return f"Event not found: {data.get('target')}"
        ev = data["event"]
        lines = [f"# Event {ev['name']}", f"Summary: {ev['summary']}"]
        if data["payload_schemas"]:
            lines.append("  Schemas: " + ", ".join(data["payload_schemas"]))
        if data["emitters"]:
            em = data["emitters"]
            lines.append(
                f"  Emitters ({len(em)}): "
                + ", ".join(e["id"] for e in em[:20])
                + (f" (+{len(em) - 20} more)" if len(em) > 20 else "")
            )
        if data["references"]:
            refs = data["references"]
            lines.append(
                f"  References ({len(refs)}): "
                + ", ".join(r["id"] for r in refs[:20])
                + (f" (+{len(refs) - 20} more)" if len(refs) > 20 else "")
            )
        traces = data.get("golden_traces") or []
        if traces:
            lines.append(
                f"  Golden traces ({len(traces)}): {', '.join(traces[:20])}"
                + (f" (+{len(traces) - 20} more)" if len(traces) > 20 else "")
            )
        if data["tests"]:
            lines.append(
                f"  Tests ({len(data['tests'])}): {', '.join(data['tests'][:15])}"
                + (f" (+{len(data['tests']) - 15} more)" if len(data["tests"]) > 15 else "")
            )
        return "\n".join(lines)

    if command == "trace-table":
        if not data.get("found"):
            return f"Table not found: {data.get('target')}"
        lines = []
        for entry in data["tables"]:
            t = entry["table"]
            cols = t["metadata"].get("columns", [])
            lines.append(f"# Table {t['qualified_name']} ({t['file']}:{t['line']})")
            lines.append(f"  Columns ({len(cols)}): {', '.join(cols[:25])}" + (f" (+{len(cols) - 25} more)" if len(cols) > 25 else ""))
            if entry["foreign_keys_out"]:
                lines.append("  FK -> : " + ", ".join(f"{fk['table']}({fk['metadata'].get('column', '')})" for fk in entry["foreign_keys_out"]))
            if entry["foreign_keys_in"]:
                lines.append("  FK <- : " + ", ".join(f"{fk['table']}({fk['metadata'].get('column', '')})" for fk in entry["foreign_keys_in"]))
            if entry["models"]:
                lines.append("  Models: " + ", ".join(entry["models"]))
            if entry["referenced_by"]:
                rb = entry["referenced_by"]
                lines.append(
                    f"  Referenced by ({len(rb)}): {', '.join(rb[:25])}"
                    + (f" (+{len(rb) - 25} more)" if len(rb) > 25 else "")
                )
        return "\n".join(lines)

    if command == "path":
        if not data.get("found"):
            return f"No path found between {data.get('source')} and {data.get('target')}."
        hops = data.get("hops", [])
        length = data.get("length", len(hops))
        src = data.get("source") or (data.get("path") or [""])[0]
        dst = data.get("target") or (data.get("path") or [""])[-1]
        lines = [f"Shortest path ({length} hops): {src} <-> {dst}"]
        for h in hops:
            lines.append(f"  {h['src']} --[{h['kind']}]--> {h['dst']}")
        return "\n".join(lines)

    if command == "unit-deps":
        lines = ["# Declared code unit dependencies (AR-005)"]
        for u in data["units"]:
            allow = ", ".join(u["allowed_imports"]) or "nothing"
            obs = ", ".join(u["observed_imports"]) or "none"
            ops = f", calls {u['api_operations_called']} API ops" if u["api_operations_called"] else ""
            viol = f" VIOLATIONS=[{', '.join(u['violations'])}]" if u.get("violations") else ""
            lines.append(f"- {u['unit']} ({u['folder']}): allowed=[{allow}] | observed=[{obs}]{ops}{viol}")
        return "\n".join(lines)

    return json.dumps(data, indent=2)


# ---------------------------------------------------------------------------
# CLI Entrypoint
# ---------------------------------------------------------------------------

def default_repo_root():
    """Return the repository root inferred from mcp/code-graph/code_graph/engine.py."""
    return str(Path(__file__).resolve().parents[3])


def build_parser():
    default_root = default_repo_root()
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--root", default=default_root, help="Repository root directory")
    common.add_argument("--db", default=None, help="Path to SQLite graph file (default: <root>/.code-graph/graph.sqlite)")
    common.add_argument("--no-refresh", action="store_true", help="Query existing DB without checking file freshness")
    common.add_argument("--json", action="store_true", dest="as_json", help="Emit JSON output")

    parser = argparse.ArgumentParser(description="Leverage repository code and contract graph CLI")
    sub = parser.add_subparsers(dest="command", required=True)

    p_build = sub.add_parser("build", parents=[common], help="Build or refresh the SQLite code graph")
    p_build.add_argument("--force", action="store_true", help="Force a full clean rebuild")

    sub.add_parser("status", parents=[common], help="Show index status and counts")
    sub.add_parser("summary", parents=[common], help="Show high-level repository map and top hubs")

    p_search = sub.add_parser("search", parents=[common], help="Search nodes across code, contract, schema, and docs")
    p_search.add_argument("query")
    p_search.add_argument("--kind", default=None)
    p_search.add_argument("--unit", default=None)
    p_search.add_argument("--limit", type=int, default=20)

    p_inspect = sub.add_parser("inspect", parents=[common], help="Inspect a node and its inbound/outbound edges")
    p_inspect.add_argument("target")

    p_neigh = sub.add_parser("neighbors", parents=[common], help="Traverse neighbors of a node")
    p_neigh.add_argument("target")
    p_neigh.add_argument("--depth", type=int, default=1)
    p_neigh.add_argument("--direction", choices=("both", "in", "out"), default="both")
    p_neigh.add_argument("--edge-kind", default=None)
    p_neigh.add_argument("--limit", type=int, default=100)

    p_imp = sub.add_parser("impact", parents=[common], help="Compute blast radius and tests to run for targets")
    p_imp.add_argument("targets", nargs="+")
    p_imp.add_argument("--depth", type=int, default=2)

    p_chg = sub.add_parser("changed-impact", parents=[common], help="Compute blast radius for current git diff")
    p_chg.add_argument("--base", default="origin/main")
    p_chg.add_argument("--depth", type=int, default=2)

    p_op = sub.add_parser("trace-op", parents=[common], help="Trace an HTTP operation end to end across API, contract, DB, Swift, and tests")
    p_op.add_argument("target")

    p_req = sub.add_parser("trace-req", parents=[common], help="Trace a PRD requirement (FR-/NFR-/HA-) across ADRs, code, and tests")
    p_req.add_argument("target")

    p_ev = sub.add_parser("trace-event", parents=[common], help="Trace an event type across schemas, commands, emitters, and tests")
    p_ev.add_argument("target")

    p_tbl = sub.add_parser("trace-table", parents=[common], help="Trace a database table across foreign keys, models, and references")
    p_tbl.add_argument("target")

    p_path = sub.add_parser("path", parents=[common], help="Find shortest path between two nodes")
    p_path.add_argument("source")
    p_path.add_argument("target")
    p_path.add_argument("--max-depth", type=int, default=6)

    p_ud = sub.add_parser("unit-deps", parents=[common], help="Show declared vs observed code unit dependencies")
    p_ud.add_argument("--unit", default=None)

    return parser


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)
    root = Path(args.root)
    db_path = Path(args.db) if args.db else (root / DEFAULT_DB_REL)

    try:
        _check_raw_path_no_symlinks(root)
        _check_raw_path_no_symlinks(db_path)
        if hasattr(args, "depth") and not (1 <= args.depth <= 6):
            raise ValueError("--depth must be between 1 and 6")
        if hasattr(args, "max_depth") and not (1 <= args.max_depth <= 10):
            raise ValueError("--max-depth must be between 1 and 10")
        if hasattr(args, "limit") and not (1 <= args.limit <= 500):
            raise ValueError("--limit must be between 1 and 500")
        if args.command == "build":
            res = ensure_fresh(root, db_path, force=args.force, refresh=True)
            print(json.dumps(res, indent=2) if args.as_json else format_text("build", res))
            return 0

        with CodeGraphQuery(root, db_path=db_path, refresh=not args.no_refresh) as g:
            if args.command == "status":
                data = g.status()
            elif args.command == "summary":
                data = g.summary()
            elif args.command == "search":
                data = g.search(args.query, kind=args.kind, unit=args.unit, limit=args.limit)
            elif args.command == "inspect":
                data = g.inspect(args.target)
            elif args.command == "neighbors":
                data = g.neighbors(args.target, depth=args.depth, direction=args.direction, edge_kind=args.edge_kind, limit=args.limit)
            elif args.command == "impact":
                data = g.impact(args.targets, depth=args.depth)
            elif args.command == "changed-impact":
                data = g.changed_impact(base=args.base, depth=args.depth)
            elif args.command == "trace-op":
                data = g.trace_operation(args.target)
            elif args.command == "trace-req":
                data = g.trace_requirement(args.target)
            elif args.command == "trace-event":
                data = g.trace_event(args.target)
            elif args.command == "trace-table":
                data = g.trace_table(args.target)
            elif args.command == "path":
                data = g.shortest_path(args.source, args.target, max_depth=args.max_depth)
            elif args.command == "unit-deps":
                data = g.unit_deps(unit_filter=args.unit)
            else:
                parser.error(f"Unknown command: {args.command}")
                return 2
    except ValueError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 2
    except subprocess.CalledProcessError as exc:
        stderr = (
            exc.stderr.decode("utf-8", errors="replace").strip()
            if isinstance(exc.stderr, (bytes, bytearray))
            else str(exc.stderr or "").strip()
        )
        msg = stderr or str(exc)
        if args.as_json:
            print(json.dumps({"found": False, "error": msg}, indent=2))
        else:
            print(f"Error: {msg}", file=sys.stderr)
        return 1
    except (OSError, sqlite3.Error) as exc:
        msg = str(exc)
        if args.as_json:
            print(json.dumps({"found": False, "error": msg}, indent=2))
        else:
            print(f"Error: {msg}", file=sys.stderr)
        return 1

    print(json.dumps(data, indent=2) if args.as_json else format_text(args.command, data))
    if isinstance(data, dict) and data.get("found") is False:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
