#!/usr/bin/env python3
"""Self-tests for mcp/code-graph (graph engine, CLI, and MCP framing).

Runs synthetic multi-language fixture tests (Ruby, Swift, Python, SQL, contract
JSON, transactional live-DB refresh, CLI output, and MCP stdio JSON-RPC framing) plus
live-repository invariant checks against a temporary SQLite database.

Usage:
  python3 -I mcp/code-graph/tests/test_code_graph.py
"""

import sys

sys.dont_write_bytecode = True
import os  # noqa: E402

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:] = [
    p for p in sys.path if os.path.realpath(p or os.curdir) != os.path.realpath(_HERE)
]

import collections  # noqa: E402
import contextlib  # noqa: E402
import errno  # noqa: E402
import gc  # noqa: E402
import importlib.util  # noqa: E402
import io  # noqa: E402
import json  # noqa: E402
import sqlite3  # noqa: E402
import subprocess  # noqa: E402
import tempfile  # noqa: E402
import threading  # noqa: E402
import time  # noqa: E402
import unittest  # noqa: E402
import unittest.mock  # noqa: E402
from pathlib import Path  # noqa: E402


_PKG_ROOT = Path(_HERE).parent
REPO_ROOT = _PKG_ROOT.parents[1]
CLI_SCRIPT = _PKG_ROOT / "cli.py"
ENGINE_SCRIPT = _PKG_ROOT / "code_graph" / "engine.py"
SERVER_SCRIPT = _PKG_ROOT / "server.py"


def _load(name, path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


CG = _load("code_graph", ENGINE_SCRIPT)
MCP = _load("code_graph_mcp", SERVER_SCRIPT)


def _write(root, rel, content):
    full = root / rel
    full.parent.mkdir(parents=True, exist_ok=True)
    full.write_text(content, encoding="utf-8")


def _make_fixture_repo(root):
    """Build a minimal git-tracked Leverage-shaped fixture repository."""
    _write(
        root,
        "docs/ARCHITECTURE.md",
        """# Architecture

## Rules

| ID | Rule | Status |
|---|---|---|
| AR-001 | [Requirement-scoped pull requests](#ar-001) | Active |
| AR-005 | [Declared dependency direction](#ar-005) | Active |

## Components

### Allowed dependency directions

| Code unit | Folder | May import |
|---|---|---|
| `LeverageKit` | `mac/Sources/LeverageKit/` | nothing |
| `LeverageApp` | `mac/Sources/LeverageApp/` | `LeverageKit` |
| `LeverageKitTests` | `mac/Tests/LeverageKitTests/` | `LeverageKit` |
| `api` | `api/` | nothing |
""",
    )
    _write(
        root,
        "docs/PRD.md",
        """# PRD

| ID | Requirement |
|---|---|
| FR-001 | A builder seat claims the next eligible task. |
| NFR-001 | Commands complete inside a single database transaction. |
""",
    )
    _write(
        root,
        "docs/adr/0001-sample-architecture.md",
        """# ADR 0001: Sample architecture

| | |
|---|---|
| **Status** | Accepted |

Implements FR-001 and follows AR-005.
""",
    )
    _write(
        root,
        "api/contract/registry.json",
        json.dumps(
            {
                "event_types": [
                    {
                        "type": "task.claimed",
                        "group": "Task",
                        "subject_kinds": [None],
                        "schema_versions": [1],
                        "written_as_side_event": False,
                    },
                    {
                        "type": "hold.opened",
                        "group": "Hold",
                        "subject_kinds": [None],
                        "schema_versions": [1],
                        "written_as_side_event": True,
                    },
                ],
                "hooks": ["task.before_claim"],
                "hold_reasons": [
                    {"reason": "claim_gate_failed", "lease_clock": "no_lease", "needs_you_item": "claim_blocked"}
                ],
                "needs_you_items": ["claim_blocked"],
                "job_kinds": ["rule_check"],
                "commands": ["claim", "cancel"],
                "operations": [
                    {
                        "operation_id": "claim_next_task",
                        "method": "POST",
                        "path": "/v1/tasks/claim-next",
                        "caller": "builder",
                        "commands": ["claim"],
                        "tag": "agent",
                    },
                    {
                        "operation_id": "cancel_task",
                        "method": "POST",
                        "path": "/v1/tasks/{id}/cancel",
                        "caller": "owner",
                        "commands": ["cancel"],
                        "tag": "owner",
                    },
                ],
            },
            indent=2,
        ),
    )
    _write(
        root,
        "api/contract/payloads/task.claimed.v1.json",
        json.dumps({"title": "task.claimed v1", "type": "object"}),
    )
    _write(
        root,
        "api/contract/state_machine.json",
        json.dumps(
            {
                "groups": [
                    {
                        "rows": [
                            {
                                "command": "claim",
                                "hook": "task.before_claim",
                                "events": ["task.claimed"],
                                "side_events": [
                                    {
                                        "event": "hold.opened",
                                        "when": "claim_gate_failed",
                                        "note": "Object-shaped side_events entry matching live contract.",
                                    }
                                ],
                                "holds_opened": ["claim_gate_failed"],
                            }
                        ]
                    }
                ]
            }
        ),
    )
    _write(
        root,
        "api/contract/openapi.json",
        json.dumps(
            {
                "paths": {
                    "/v1/tasks/claim-next": {
                        "post": {
                            "operationId": "claim_next_task",
                            "summary": "Claim next task",
                            "responses": {
                                "200": {
                                    "content": {
                                        "application/json": {
                                            "schema": {"$ref": "#/components/schemas/ClaimResult"}
                                        }
                                    }
                                }
                            },
                        }
                    }
                },
                "components": {
                    "schemas": {
                        "ClaimResult": {
                            "type": "object",
                            "properties": {"task": {"$ref": "#/components/schemas/TaskSummary"}},
                        },
                        "TaskSummary": {"type": "object"},
                    }
                },
            }
        ),
    )
    _write(
        root,
        "api/contract/providers/codex.json",
        json.dumps(
            {
                "schema_version": 1,
                "provider": "codex",
                "display_name": "Codex",
                "runs_work": True,
            }
        ),
    )
    _write(
        root,
        "api/contract/providers/openai_api.json",
        json.dumps(
            {
                "schema_version": 1,
                "provider": "openai_api",
                "display_name": "OpenAI API",
                "api": {"wire_families": ["openai_chat"]},
            }
        ),
    )
    _write(
        root,
        "api/contract/harnesses/codex.json",
        json.dumps(
            {
                "schema_version": 1,
                "harness": "codex",
                "display_name": "Codex",
                "runtime": "cli_tool",
                "accepts": {"logins": ["codex"], "api_token_wire_families": []},
            }
        ),
    )
    _write(
        root,
        "api/contract/harnesses/opencode.json",
        json.dumps(
            {
                "schema_version": 1,
                "harness": "opencode",
                "display_name": "OpenCode",
                "runtime": "cli_tool",
                "accepts": {"logins": [], "api_token_wire_families": ["openai_chat"]},
            }
        ),
    )
    _write(
        root,
        "api/db/structure.sql",
        """CREATE TABLE public.workspaces (
    id uuid NOT NULL
);

CREATE TABLE public.seats (
    id uuid NOT NULL,
    added_by_seat_id uuid
);

CREATE TABLE public.tasks (
    id uuid NOT NULL,
    workspace_id uuid NOT NULL,
    builder_seat_id uuid,
    holder_seat_id uuid,
    delegate_seat_id uuid,
    state text NOT NULL
);

CREATE TABLE public.events (
    id uuid NOT NULL,
    cause_id uuid
);

CREATE TABLE public.criteria (
    id uuid NOT NULL,
    task_id uuid NOT NULL
);

ALTER TABLE ONLY public.tasks
    ADD CONSTRAINT fk_tasks_workspace FOREIGN KEY (workspace_id) REFERENCES public.workspaces(id);

ALTER TABLE ONLY public.tasks
    ADD CONSTRAINT fk_tasks_builder_seat FOREIGN KEY (builder_seat_id) REFERENCES public.seats(id);

ALTER TABLE ONLY public.tasks
    ADD CONSTRAINT fk_tasks_holder_seat FOREIGN KEY (holder_seat_id) REFERENCES public.seats(id);

ALTER TABLE ONLY public.tasks
    ADD CONSTRAINT fk_tasks_delegate_seat FOREIGN KEY (delegate_seat_id) REFERENCES public.seats(id);

ALTER TABLE ONLY public.events
    ADD CONSTRAINT fk_events_cause FOREIGN KEY (cause_id) REFERENCES public.events(id);

ALTER TABLE ONLY public.seats
    ADD CONSTRAINT fk_seats_added_by FOREIGN KEY (added_by_seat_id) REFERENCES public.seats(id);
""",
    )
    _write(
        root,
        "api/app/models/task.rb",
        """class Task < ApplicationRecord
  belongs_to :workspace
end
""",
    )
    _write(
        root,
        "api/lib/leverage/http/route_table.rb",
        """module Leverage
  module Http
    module RouteTable
      ROUTES = {
        "claim_next_task" => "v1/agent/tasks#claim_next",
        "cancel_task" => "v1/agent/tasks#cancel"
      }.freeze
    end
  end
end
""",
    )
    _write(
        root,
        "api/lib/leverage/transitions/table.rb",
        """module Leverage
  module Transitions
    module Table
      COMMANDS = %w[claim cancel].freeze
    end
  end
end
""",
    )
    _write(
        root,
        "api/app/controllers/v1/agent/tasks_controller.rb",
        """module V1
  module Agent
    # Implements FR-001 (ADR 0001).
    class TasksController < BaseController
      def claim_next = run("claim_next_task", "claim")
      def cancel = run("cancel_task", "cancel")
    end
  end
end
""",
    )
    _write(
        root,
        "api/lib/leverage/transitions/entries/claim.rb",
        """module Leverage
  module Transitions
    module Entries
      # Claims a task (FR-001).
      class Claim < Entry
        def perform(ctx)
          Task.where(state: "ready").first
          Criterion.where(task_id: 1).count
          ctx.emit("task.claimed", {})
        end
      end
    end
  end
end
""",
    )
    _write(
        root,
        "api/lib/leverage/transitions/entries/cancel.rb",
        """module Leverage
  module Transitions
    module Entries
      class Cancel < Entry
        def perform(ctx)
        end
      end
    end
  end
end
""",
    )
    _write(
        root,
        "api/lib/leverage/replay.rb",
        """module Leverage
  class Replay
    EVENTS = %w[task.claimed].freeze
    def apply(ev)
      return if EVENTS.include?(ev)
    end
  end
end
""",
    )
    _write(
        root,
        "api/test/engine/entries/claim_test.rb",
        """require_relative "../../test_helper"

class ClaimTest < ActiveSupport::TestCase
  def test_claims_task
    assert_equal "task.claimed", "task.claimed"
  end
end
""",
    )
    _write(
        root,
        "mac/Sources/LeverageKit/AgentClient.swift",
        """import Foundation

/// Agent HTTP client (FR-001).
public struct AgentClient {
    public func claimNextTask() async throws {
        try await transport.command(.claimNextTask)
    }
}
""",
    )
    _write(
        root,
        "mac/Sources/LeverageApp/TaskBoardView.swift",
        """import LeverageKit

public struct TaskBoardView {
    let client: AgentClient
    let important = [.taskClaimed]
    public func refresh() {}
}
""",
    )
    _write(
        root,
        "mac/Tests/LeverageKitTests/AgentClientTests.swift",
        """import LeverageKit

struct AgentClientTests {
    func testClaim() {
        _ = AgentClient.self
    }
}
""",
    )
    _write(
        root,
        "scripts/helper_tool.py",
        """#!/usr/bin/env python3
def run_helper():
    return "api/contract/registry.json"
""",
    )
    _write(
        root,
        "scripts/test_helper_tool.py",
        """#!/usr/bin/env python3
def test_run_helper():
    assert True
""",
    )

    subprocess.run(["git", "-C", str(root), "init", "-q"], check=True)
    subprocess.run(["git", "-C", str(root), "config", "user.email", "someone@example.com"], check=True)
    subprocess.run(["git", "-C", str(root), "config", "user.name", "Someone"], check=True)
    subprocess.run(["git", "-C", str(root), "add", "."], check=True)
    subprocess.run(["git", "-C", str(root), "commit", "-q", "-m", "initial fixture"], check=True)


class FixtureCodeGraphTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        _make_fixture_repo(self.root)
        self.db = self.root / ".code-graph" / "graph.sqlite"

    def tearDown(self):
        self.tmp.cleanup()

    def test_full_build_and_cross_boundary_trace(self):
        res = CG.ensure_fresh(self.root, self.db)
        self.assertEqual(res["action"], "rebuilt")
        self.assertTrue(self.db.is_file())

        with CG.CodeGraphQuery(self.root, db_path=self.db) as g:
            self.assertEqual(g.refresh_info["action"], "up_to_date")

            tr = g.trace_operation("claim_next_task")
            self.assertTrue(tr["found"])
            self.assertIn("route:api:claim_next_task", tr["routes"])
            self.assertIn("file:api/app/controllers/v1/agent/tasks_controller.rb", tr["controllers"])
            self.assertIn("command:claim", tr["commands"])
            self.assertIn("file:api/lib/leverage/transitions/entries/claim.rb", tr["transition_entries"])
            self.assertIn("event:task.claimed", tr["events"])
            self.assertIn("event:hold.opened", tr["events"])
            self.assertIn("hook:task.before_claim", tr["hooks"])
            self.assertIn("table:api:tasks", tr["tables"])
            self.assertIn("table:api:criteria", tr["tables"])
            self.assertIn("schema:ClaimResult", tr["schemas"])
            self.assertIn("file:mac/Sources/LeverageKit/AgentClient.swift", tr["swift_callers"])
            self.assertIn("req:FR-001", tr["requirements"])
            self.assertIn("file:api/test/engine/entries/claim_test.rb", tr["tests"])
            self.assertIn("file:mac/Tests/LeverageKitTests/AgentClientTests.swift", tr["tests"])

            req = g.trace_requirement("FR-001")
            self.assertTrue(req["found"])
            self.assertIn("docs/adr/0001-sample-architecture.md", req["adrs"])
            self.assertIn("mac/Sources/LeverageKit/AgentClient.swift", req["references_by_unit"].get("LeverageKit", []))

            ev = g.trace_event("task.claimed")
            self.assertTrue(ev["found"])
            self.assertIn("file:api/contract/payloads/task.claimed.v1.json", ev["payload_schemas"])
            emitter_ids = {e["id"] for e in ev["emitters"]}
            self.assertIn("command:claim", emitter_ids)
            self.assertIn("file:api/lib/leverage/transitions/entries/claim.rb", emitter_ids)
            ref_ids = {r["id"] for r in ev["references"]}
            self.assertIn("file:api/lib/leverage/replay.rb", ref_ids)
            self.assertIn("file:mac/Sources/LeverageApp/TaskBoardView.swift", ref_ids)

            tbl = g.trace_table("tasks")
            self.assertTrue(tbl["found"])
            t0 = tbl["tables"][0]
            self.assertIn("table:api:workspaces", [fk["table"] for fk in t0["foreign_keys_out"]])
            seat_fk_cols = sorted(
                fk["metadata"].get("column")
                for fk in t0["foreign_keys_out"]
                if fk["table"] == "table:api:seats"
            )
            self.assertEqual(seat_fk_cols, ["builder_seat_id", "delegate_seat_id", "holder_seat_id"])
            self.assertIn("file:api/app/models/task.rb", t0["models"])
            self.assertIn("file:api/lib/leverage/transitions/entries/claim.rb", t0["referenced_by"])

            ev_tbl = g.trace_table("events")
            self.assertTrue(ev_tbl["found"])
            ev_t0 = ev_tbl["tables"][0]
            self.assertIn(
                ("table:api:events", "cause_id"),
                [(fk["table"], fk["metadata"].get("column")) for fk in ev_t0["foreign_keys_out"]],
            )
            self.assertIn(
                ("table:api:events", "cause_id"),
                [(fk["table"], fk["metadata"].get("column")) for fk in ev_t0["foreign_keys_in"]],
            )

            # Harness -> provider edges from nested accepts.logins and api_token_wire_families
            codex_ins = g.inspect("harness:codex")
            self.assertTrue(codex_ins["found"])
            self.assertIn(
                "provider:codex",
                [e["id"] for e in codex_ins["outbound"].get("accepts_provider", [])],
            )
            opencode_ins = g.inspect("harness:opencode")
            self.assertTrue(opencode_ins["found"])
            self.assertIn(
                "provider:openai_api",
                [e["id"] for e in opencode_ins["outbound"].get("accepts_provider", [])],
            )

    def test_surgical_impact_avoids_unrelated_controller_fanout(self):
        with CG.CodeGraphQuery(self.root, db_path=self.db) as g:
            imp = g.impact("api/lib/leverage/transitions/entries/claim.rb", depth=2)
            self.assertTrue(imp["found"])
            self.assertEqual(imp["operations"], ["claim_next_task"])
            self.assertEqual(imp["commands"], ["claim"])
            self.assertIn("mac/Sources/LeverageKit/AgentClient.swift", imp["affected_files"])
            self.assertIn("api/lib/leverage/replay.rb", imp["affected_files"])
            self.assertNotIn("api/lib/leverage/transitions/entries/cancel.rb", imp["affected_files"])
            self.assertIn("api/test/engine/entries/claim_test.rb", imp["tests_to_run"])
            self.assertIn("mac/Tests/LeverageKitTests/AgentClientTests.swift", imp["tests_to_run"])

    def test_refresh_preserves_all_edges_and_tests_after_single_file_edit(self):
        CG.ensure_fresh(self.root, self.db)

        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            before_trace = g.trace_operation("claim_next_task")
            self.assertIn("file:api/lib/leverage/transitions/entries/claim.rb", before_trace["transition_entries"])
            self.assertIn("file:api/test/engine/entries/claim_test.rb", before_trace["tests"])
            self.assertIn("file:mac/Tests/LeverageKitTests/AgentClientTests.swift", before_trace["tests"])

        # Edit claim.rb itself: refresh must preserve ALL incoming edges and tests!
        claim_path = self.root / "api/lib/leverage/transitions/entries/claim.rb"
        claim_path.write_text(
            claim_path.read_text(encoding="utf-8") + "\n# minor comment edit\n",
            encoding="utf-8",
        )
        res_claim = CG.ensure_fresh(self.root, self.db)
        self.assertEqual(res_claim["action"], "rebuilt")

        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            after_trace = g.trace_operation("claim_next_task")
            self.assertEqual(after_trace["transition_entries"], before_trace["transition_entries"])
            self.assertEqual(after_trace["tests"], before_trace["tests"])
            self.assertEqual(after_trace["events"], before_trace["events"])
            self.assertEqual(after_trace["tables"], before_trace["tables"])

        # Modify a single Swift file -> new symbol indexed cleanly
        target = self.root / "mac/Sources/LeverageApp/TaskBoardView.swift"
        target.write_text(
            target.read_text(encoding="utf-8") + "\npublic struct AddedBannerView {}\n",
            encoding="utf-8",
        )
        res = CG.ensure_fresh(self.root, self.db)
        self.assertEqual(res["action"], "rebuilt")

        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            hits = g.search("AddedBannerView")
            self.assertTrue(any(h["name"] == "AddedBannerView" for h in hits))

        # Compare refreshed DB against a clean build into a separate DB: must match identically.
        clean_db = self.root / ".code-graph" / "clean-compare.sqlite"
        CG.ensure_fresh(self.root, clean_db, force=True)
        c1, c2 = CG.open_db(self.db), CG.open_db(clean_db)
        try:
            nodes1 = c1.execute("SELECT id, kind, name, qualified_name, file, line, unit FROM nodes ORDER BY id").fetchall()
            nodes2 = c2.execute("SELECT id, kind, name, qualified_name, file, line, unit FROM nodes ORDER BY id").fetchall()
            edges1 = c1.execute("SELECT src, dst, kind, discriminator, file, line FROM edges ORDER BY src, dst, kind, discriminator").fetchall()
            edges2 = c2.execute("SELECT src, dst, kind, discriminator, file, line FROM edges ORDER BY src, dst, kind, discriminator").fetchall()
            self.assertEqual([tuple(r) for r in nodes1], [tuple(r) for r in nodes2])
            self.assertEqual([tuple(r) for r in edges1], [tuple(r) for r in edges2])
        finally:
            c1.close()
            c2.close()

        # Modify a structural authority -> rebuilt with new hook
        reg_path = self.root / "api/contract/registry.json"
        reg = json.loads(reg_path.read_text(encoding="utf-8"))
        reg["hooks"].append("task.after_claim")
        reg_path.write_text(json.dumps(reg, indent=2), encoding="utf-8")
        res2 = CG.ensure_fresh(self.root, self.db)
        self.assertEqual(res2["action"], "rebuilt")
        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            self.assertTrue(g.inspect("hook:task.after_claim")["found"])

    def test_refuses_to_overwrite_unrelated_file_or_symlinked_cache(self):
        # 1. Existing non-empty unrelated text file must NEVER be overwritten or modified
        unrelated = self.root / "important.txt"
        unrelated.write_text("do not overwrite me\n", encoding="utf-8")
        unrelated_mtime_before = unrelated.stat().st_mtime_ns
        with self.assertRaises(CG.ForeignDatabaseError) as unrel_ctx:
            CG.ensure_fresh(self.root, unrelated)
        self.assertIn("--db", str(unrel_ctx.exception))
        self.assertIn("preserve", str(unrel_ctx.exception).lower())
        self.assertNotIn(f"remove {unrelated}", str(unrel_ctx.exception))
        with self.assertRaises(CG.ForeignDatabaseError) as unrel_force_ctx:
            CG.ensure_fresh(self.root, unrelated, force=True)
        self.assertIn("--db", str(unrel_force_ctx.exception))
        self.assertNotIn(f"remove {unrelated}", str(unrel_force_ctx.exception))
        with self.assertRaises(CG.ForeignDatabaseError):
            CG.CodeGraphQuery(self.root, db_path=unrelated)
        cli_proc = subprocess.run(
            [sys.executable, "-I", str(CLI_SCRIPT), "summary", "--root", str(self.root), "--db", str(unrelated)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(cli_proc.returncode, 0)
        self.assertEqual(unrelated.read_text(encoding="utf-8"), "do not overwrite me\n")
        self.assertEqual(unrelated.stat().st_mtime_ns, unrelated_mtime_before)
        for suf in ("-wal", "-shm", "-journal", ".lock"):
            self.assertFalse(Path(str(unrelated) + suf).exists())

        # 2. Existing 0-byte file must also be refused (both without AND with a stale .lock)
        empty_file = self.root / "empty.dat"
        empty_file.write_bytes(b"")
        with self.assertRaises(ValueError):
            CG.ensure_fresh(self.root, empty_file)
        self.assertEqual(empty_file.read_bytes(), b"")

        # 2b. H1: A stale .lock from a prior successful build MUST NEVER authorize overwriting
        # an unrelated 0-byte file at the DB path, under ensure_fresh, force=True, OR --no-refresh.
        stale_lock_db = self.root / ".code-graph" / "stale-lock-target.sqlite"
        CG.ensure_fresh(self.root, stale_lock_db)
        self.assertTrue(Path(str(stale_lock_db) + ".lock").exists())
        for suf in ("", "-wal", "-shm", "-journal"):
            p = Path(str(stale_lock_db) + suf)
            if p.exists():
                p.unlink()
        stale_lock_db.write_bytes(b"")
        self.assertTrue(Path(str(stale_lock_db) + ".lock").exists())
        with self.assertRaises(ValueError):
            CG.ensure_fresh(self.root, stale_lock_db)
        with self.assertRaises(ValueError):
            CG.ensure_fresh(self.root, stale_lock_db, force=True)
        with self.assertRaises(ValueError):
            CG.CodeGraphQuery(self.root, db_path=stale_lock_db, refresh=False)
        self.assertEqual(stale_lock_db.read_bytes(), b"")
        stale_lock_db.unlink()
        Path(str(stale_lock_db) + ".lock").unlink()

        # 3. Existing unrelated SQLite database (even with a meta table!) must be refused
        other_db = self.root / "other_app.sqlite"
        conn = sqlite3.connect(str(other_db))
        conn.execute("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT)")
        conn.execute("INSERT INTO meta VALUES ('app', 'unrelated')")
        conn.commit()
        conn.close()
        with self.assertRaises(ValueError):
            CG.ensure_fresh(self.root, other_db)
        conn = sqlite3.connect(str(other_db))
        self.assertEqual(conn.execute("SELECT value FROM meta WHERE key = 'app'").fetchone()[0], "unrelated")
        conn.close()

        # 4. Symlinked .code-graph cache directory must be refused
        with tempfile.TemporaryDirectory() as outside_tmp:
            outside = Path(outside_tmp)
            cache_dir = self.root / ".code-graph"
            if cache_dir.exists():
                for child in cache_dir.iterdir():
                    child.unlink()
                cache_dir.rmdir()
            os.symlink(str(outside), str(cache_dir))
            with self.assertRaises(ValueError):
                CG.ensure_fresh(self.root, cache_dir / "graph.sqlite")
            self.assertEqual(list(outside.iterdir()), [])
            cache_dir.unlink()

            # 5. Symlinked DB file inside real .code-graph directory must be refused
            cache_dir.mkdir()
            target_file = outside / "victim.sqlite"
            target_file.write_text("victim", encoding="utf-8")
            os.symlink(str(target_file), str(cache_dir / "graph.sqlite"))
            with self.assertRaises(ValueError):
                CG.ensure_fresh(self.root, cache_dir / "graph.sqlite")
            self.assertEqual(target_file.read_text(encoding="utf-8"), "victim")
            (cache_dir / "graph.sqlite").unlink()

    def test_structural_and_source_extractors_enforce_repo_boundary(self):
        with tempfile.TemporaryDirectory() as outside_tmp:
            outside = Path(outside_tmp)
            secret_adr = outside / "secret-adr.md"
            secret_adr.write_text("# ADR 0002: TOP_SECRET_OUTSIDE_HEADING\n\nStatus: Accepted\n", encoding="utf-8")
            secret_dir = outside / "ext_dir"
            secret_dir.mkdir()
            (secret_dir / "0003-dir-escape.md").write_text("# ADR 0003: DIR_ESCAPE_SECRET\n", encoding="utf-8")
            (secret_dir / "leak.rb").write_text("class OutsideSecretLeak; end\n", encoding="utf-8")
            secret_harness = outside / "evil_harness.json"
            secret_harness.write_text(
                json.dumps({"harness": "evil_outside", "display_name": "EVIL_OUTSIDE", "accepts": {"logins": ["codex"]}}),
                encoding="utf-8",
            )

            # Track leaf symlinks AND simulate a working-tree symlinked ancestor directory
            # (where git ls-files still lists a path underneath a directory replaced by a symlink!)
            _write(self.root, "api/lib/submod/leak.rb", "class BenignTracked; end\n")
            subprocess.run(["git", "-C", str(self.root), "add", "api/lib/submod/leak.rb"], check=True)
            subprocess.run(["git", "-C", str(self.root), "commit", "-q", "-m", "track submod"], check=True)
            (self.root / "api/lib/submod/leak.rb").unlink()
            (self.root / "api/lib/submod").rmdir()
            os.symlink(str(secret_dir), str(self.root / "api/lib/submod"))

            os.symlink(str(secret_adr), str(self.root / "docs/adr/0002-secret-leak.md"))
            os.symlink(str(secret_harness), str(self.root / "api/contract/harnesses/evil.json"))
            os.symlink(str(secret_dir), str(self.root / "docs/linked_dir"))
            subprocess.run(["git", "-C", str(self.root), "add", "docs/adr/0002-secret-leak.md", "api/contract/harnesses/evil.json", "docs/linked_dir"], check=True)

            # Also verify read_repo_file rejects ancestor symlink, leaf symlink, traversal, and oversized file
            self.assertIsNone(CG.read_repo_file(self.root, "docs/adr/0002-secret-leak.md"))
            self.assertIsNone(CG.read_repo_file(self.root, "docs/linked_dir/0003-dir-escape.md"))
            self.assertIsNone(CG.read_repo_file(self.root, "api/lib/submod/leak.rb"))
            self.assertIsNone(CG.read_repo_file(self.root, "../outside"))
            self.assertIsNone(CG.read_repo_file(self.root, "docs/PRD.md", max_bytes=10))

            # Build and verify none of the outside content leaked into the graph
            CG.ensure_fresh(self.root, self.db, force=True)
            with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
                self.assertEqual(g.search("TOP_SECRET_OUTSIDE_HEADING"), [])
                self.assertEqual(g.search("DIR_ESCAPE_SECRET"), [])
                self.assertEqual(g.search("OutsideSecretLeak"), [])
                self.assertEqual(g.search("EVIL_OUTSIDE"), [])
                self.assertFalse(g.inspect("adr:ADR-0002")["found"])
                self.assertFalse(g.inspect("harness:evil_outside")["found"])

    def test_concurrent_reader_survives_live_wal_rebuild(self):
        CG.ensure_fresh(self.root, self.db)

        # Hold an active read transaction open across a live rebuild (no os.replace!)
        reader = CG.open_db(self.db)
        try:
            reader.execute("BEGIN")
            initial_count = reader.execute("SELECT COUNT(*) FROM nodes").fetchone()[0]
            self.assertGreater(initial_count, 0)

            target = self.root / "mac/Sources/LeverageApp/TaskBoardView.swift"
            target.write_text(
                target.read_text(encoding="utf-8") + "\npublic struct ConcurrentRebuildMarker {}\n",
                encoding="utf-8",
            )
            res = CG.ensure_fresh(self.root, self.db)
            self.assertEqual(res["action"], "rebuilt")

            # Reader still sees its consistent snapshot without error
            snap_count = reader.execute("SELECT COUNT(*) FROM nodes").fetchone()[0]
            self.assertEqual(snap_count, initial_count)
            reader.commit()

            # After ending its snapshot, the same open connection sees the new data
            marker = reader.execute("SELECT id FROM nodes WHERE name = 'ConcurrentRebuildMarker'").fetchone()
            self.assertIsNotNone(marker)
            self.assertEqual(reader.execute("PRAGMA integrity_check").fetchone()[0], "ok")
        finally:
            reader.close()

        # Concurrent reader thread while main thread rebuilds repeatedly
        errors = []
        stop = threading.Event()

        def reader_loop():
            conn = CG.open_db(self.db)
            try:
                while not stop.is_set():
                    cnt = conn.execute("SELECT COUNT(*) FROM edges").fetchone()[0]
                    if cnt == 0:
                        errors.append(RuntimeError("Saw empty edges mid-rebuild"))
                        break
            except Exception as exc:
                errors.append(exc)
            finally:
                conn.close()

        t = threading.Thread(target=reader_loop)
        t.start()
        try:
            for _ in range(4):
                CG.ensure_fresh(self.root, self.db, force=True)
        finally:
            stop.set()
            t.join(timeout=10)
        self.assertEqual(errors, [])

    def test_changed_impact_blocks_git_option_injection_and_surfaces_errors_and_quoted_paths(self):
        CG.ensure_fresh(self.root, self.db)

        with tempfile.TemporaryDirectory() as evil_dir:
            evil_file = Path(evil_dir) / "pwned.txt"
            bad_base = f"--output={evil_file}"

            # 1. Python API refuses leading-dash base and creates no file
            with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
                res = g.changed_impact(base=bad_base)
                self.assertFalse(res["found"])
                self.assertIn("error", res)
                self.assertFalse(evil_file.exists())

                # 2. Missing git ref returns found=False + error (never clean branch!)
                missing_ref = g.changed_impact(base="nonexistent-base-ref-xyz")
                self.assertFalse(missing_ref["found"])
                self.assertTrue(missing_ref.get("error"))
                self.assertIn("Error comparing", CG.format_text("changed-impact", missing_ref))

            # 3. MCP rejects leading-dash base with -32602 and creates no file
            reply = MCP.handle_request(
                self.root,
                self.db,
                {
                    "jsonrpc": "2.0",
                    "id": 42,
                    "method": "tools/call",
                    "params": {"name": "graph_changed_impact", "arguments": {"base": bad_base}},
                },
            )
            self.assertEqual(reply["error"]["code"], -32602)
            self.assertFalse(evil_file.exists())

            # 4. CLI exits non-zero on missing ref or unsafe base
            cli_bad = subprocess.run(
                [sys.executable, "-I", str(CLI_SCRIPT), "changed-impact", f"--base={bad_base}", "--root", str(self.root), "--db", str(self.db)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(cli_bad.returncode, 1)
            self.assertFalse(evil_file.exists())

        # 5. Filenames with spaces, quotes, and non-ASCII are preserved via git diff -z
        tricky_rel = 'docs/space "quoted" café.md'
        _write(self.root, tricky_rel, "# Tricky doc\nMentions FR-001.\n")
        subprocess.run(["git", "-C", str(self.root), "add", tricky_rel], check=True)
        subprocess.run(["git", "-C", str(self.root), "commit", "-q", "-m", "add tricky filename"], check=True)

        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=True) as g:
            ci = g.changed_impact(base="HEAD~1")
            self.assertTrue(ci["found"])
            self.assertIn(tricky_rel, ci["changed_files"])

    def test_filtered_search_applies_filters_before_limit_and_escapes_like(self):
        # Add many files/symbols containing "task" plus LIKE/FTS punctuation lookalikes
        _write(
            self.root,
            "docs/alpha-beta.md",
            "# alpha-beta\nHyphenated doc that must NOT match literal alpha_beta.\n",
        )
        # Add 4 hyphenated "alpha-beta worker" lookalikes alphabetically before 1 exact "alpha_beta worker"
        for i in range(1, 5):
            _write(
                self.root,
                f"docs/aa_lookalike_{i}.md",
                f"# alpha-beta worker {i}\nHyphenated lookalike {i}.\n",
            )
        _write(
            self.root,
            "docs/zz_exact_worker.md",
            "# alpha_beta worker\nExact underscore worker doc.\n",
        )
        _write(
            self.root,
            "scripts/task_like_probe.py",
            """def alphaXbeta():
    return 1

def rate1000():
    return 2

def price_refused():
    return 3

class Refused:
    pass

def task_helper_one():
    return 3

def task_helper_two():
    return 4

def task_helper_three():
    return 5

def task_helper_four():
    return 6
""",
        )
        subprocess.run(
            [
                "git", "-C", str(self.root), "add",
                "docs/alpha-beta.md",
                "docs/aa_lookalike_1.md",
                "docs/aa_lookalike_2.md",
                "docs/aa_lookalike_3.md",
                "docs/aa_lookalike_4.md",
                "docs/zz_exact_worker.md",
                "scripts/task_like_probe.py",
            ],
            check=True,
        )

        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=True) as g:
            # Filtered search must apply kind='operation' BEFORE LIMIT
            ops = g.search("task", kind="operation", limit=2)
            self.assertEqual(len(ops), 2)
            self.assertTrue(all(h["kind"] == "operation" for h in ops))

            # Literal punctuation search must NOT return false positives via FTS unicode61
            self.assertEqual(g.search("refused!"), [])
            self.assertFalse(any("alpha-beta" in h["qualified_name"] or h["name"] == "alphaXbeta" for h in g.search("alpha_beta")))
            self.assertEqual(g.search("rate100%"), [])
            self.assertEqual(g.search("alpha\\beta"), [])
            self.assertTrue(any(h["name"] == "alphaXbeta" for h in g.search("alphaXbeta")))
            self.assertTrue(any("alpha-beta" in h["qualified_name"] for h in g.search("alpha-beta")))

            # Multi-word punctuation query must filter in SQL WHERE before LIMIT so
            # 4 hyphenated lookalikes never hide the exact underscore match at limit=1.
            worker_hits = g.search("alpha_beta worker", limit=1)
            self.assertEqual(len(worker_hits), 1)
            self.assertEqual(worker_hits[0]["id"], "file:docs/zz_exact_worker.md")

    def test_language_regex_edge_cases(self):
        _write(
            self.root,
            "api/lib/leverage/predicate_sample.rb",
            """module Leverage
  class PredicateSample
    def refused?
      true
    end

    def save!(validate: false)
      validate
    end

    def title=(val)
      @title = val
    end
  end
end
""",
        )
        _write(
            self.root,
            "mac/Sources/LeverageKit/SetupState.swift",
            """import Foundation

public struct SetupState: Codable, Equatable, Sendable {
    public let ready: Bool
}

public extension Array: CustomStringConvertible where Element: Equatable {
    var description: String { "" }
}
""",
        )
        _write(
            self.root,
            "marketing-page/polyfill.js",
            "export function installPolyfill() {}\n",
        )
        _write(
            self.root,
            "marketing-page/entry.js",
            """import './polyfill.js';
// import './commented_out.js';
export function boot() {}
""",
        )
        subprocess.run(["git", "-C", str(self.root), "add", "-A"], check=True)

        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=True) as g:
            # Ruby ?, !, = methods
            rb_syms = {
                r["name"]
                for r in g.conn.execute(
                    "SELECT name FROM nodes WHERE file = 'api/lib/leverage/predicate_sample.rb' AND kind = 'symbol'"
                )
            }
            self.assertIn("refused?", rb_syms)
            self.assertIn("save!", rb_syms)
            self.assertIn("title=", rb_syms)

            # Swift Codable conformance not truncated to Codabl, and where-clause excluded
            setup_row = g.conn.execute(
                "SELECT metadata_json FROM nodes WHERE file = 'mac/Sources/LeverageKit/SetupState.swift' AND name = 'SetupState'"
            ).fetchone()
            self.assertIsNotNone(setup_row)
            conformances = json.loads(setup_row["metadata_json"])["conformances"]
            self.assertEqual(conformances, ["Codable", "Equatable", "Sendable"])

            ext_row = g.conn.execute(
                "SELECT metadata_json FROM nodes WHERE file = 'mac/Sources/LeverageKit/SetupState.swift' AND name = 'Array'"
            ).fetchone()
            self.assertIsNotNone(ext_row)
            self.assertEqual(json.loads(ext_row["metadata_json"])["conformances"], ["CustomStringConvertible"])

            # JS side-effect-only import
            entry_ins = g.inspect("file:marketing-page/entry.js")
            imported = [e["id"] for e in entry_ins["outbound"].get("imports", [])]
            self.assertIn("file:marketing-page/polyfill.js", imported)

    def test_zero_hop_path_text_and_cli_formatting(self):
        with CG.CodeGraphQuery(self.root, db_path=self.db) as g:
            sp = g.shortest_path("claim_next_task", "claim_next_task")
            self.assertTrue(sp["found"])
            self.assertEqual(sp["length"], 0)
            self.assertEqual(sp["source"], "op:claim_next_task")
            self.assertEqual(sp["target"], "op:claim_next_task")
            self.assertEqual(sp["hops"], [])
            formatted = CG.format_text("path", sp)
            self.assertIn("0 hops", formatted)
            self.assertIn("op:claim_next_task", formatted)

        cli_zero = subprocess.run(
            [sys.executable, "-I", str(CLI_SCRIPT), "path", "claim_next_task", "claim_next_task", "--root", str(self.root), "--db", str(self.db)],
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertIn("0 hops", cli_zero.stdout)

    def test_freshness_detects_same_size_same_mtime_edit_and_head_change(self):
        CG.ensure_fresh(self.root, self.db)

        # 1. Same-size edit with preserved mtime_ns must trigger rebuild
        target = self.root / "scripts/helper_tool.py"
        orig_text = target.read_text(encoding="utf-8")
        orig_stat = target.stat()
        new_text = orig_text.replace("run_helper", "run_helpr2")
        self.assertEqual(len(new_text.encode("utf-8")), len(orig_text.encode("utf-8")))
        target.write_text(new_text, encoding="utf-8")
        os.utime(target, ns=(orig_stat.st_atime_ns, orig_stat.st_mtime_ns))

        res = CG.ensure_fresh(self.root, self.db)
        self.assertEqual(res["action"], "rebuilt")
        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            self.assertTrue(any(h["name"] == "run_helpr2" for h in g.search("run_helpr2")))

        # Commit current state so working tree is clean, rebuild, then make HEAD-only empty commit
        subprocess.run(["git", "-C", str(self.root), "add", "-A"], check=True)
        subprocess.run(["git", "-C", str(self.root), "commit", "-q", "-m", "commit edit"], check=True)
        CG.ensure_fresh(self.root, self.db)
        old_head = CG.git_head_sha(self.root)

        subprocess.run(["git", "-C", str(self.root), "commit", "--allow-empty", "-q", "-m", "head only bump"], check=True)
        new_head = CG.git_head_sha(self.root)
        self.assertNotEqual(old_head, new_head)

        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=True) as g:
            st = g.status()
            self.assertEqual(st["meta"]["git_head"], new_head)

    def test_mcp_malformed_and_oversized_frames_do_not_crash_server(self):
        # 1. Recoverable malformed JSONL frames: JSON null (not EOF!), array, primitive,
        # non-dict params, invalid UTF-8, invalid JSON, deeply nested JSON (RecursionError),
        # huge integer JSON (ValueError) — followed by a valid ping that MUST still succeed.
        deep_nested = (b"[" * 2500) + (b"]" * 2500) + b"\n"
        huge_int_json = (b"9" * 5000) + b"\n"
        raw_stream = (
            b"null\n"
            b"[1, 2, 3]\n"
            b"42\n"
            b'{"jsonrpc":"2.0","id":10,"method":"ping","params":[1,2]}\n'
            b"\xff\xfe\n"
            b"{bad json\n"
            + deep_nested
            + huge_int_json
            + b'{"jsonrpc":"2.0","id":99,"method":"ping"}\n'
        )
        out_buf = io.BytesIO()
        MCP.serve(self.root, self.db, stdin=io.BytesIO(raw_stream), stdout=out_buf, max_frame_bytes=8192)
        raw_out = out_buf.getvalue()
        parsed = []
        stream_out = io.BytesIO(raw_out)
        while True:
            msg, _ = MCP.read_message(stream_out)
            if msg is MCP._EOF:
                break
            parsed.append(msg)

        codes = [m["error"]["code"] for m in parsed[:-1]]
        effective_limit = sys.get_int_max_str_digits() if hasattr(sys, "get_int_max_str_digits") else 0
        expected_huge_int_code = -32700 if (effective_limit > 0 and 5000 > effective_limit) else -32600
        self.assertEqual(codes, [-32600, -32600, -32600, -32602, -32700, -32700, -32700, expected_huge_int_code])
        self.assertEqual(parsed[-1], {"jsonrpc": "2.0", "id": 99, "result": {}})

        # 1a. Valid zero-padded Content-Length (>20 chars total, <=20 significant digits) succeeds,
        # while a leading-whitespace continuation header (`  Content-Length: ...`) is rejected.
        ping_body = b'{"jsonrpc":"2.0","id":101,"method":"ping"}'
        padded_len = str(len(ping_body)).zfill(25).encode("ascii")
        padded_stream = b"Content-Length: " + padded_len + b"\r\n\r\n" + ping_body
        padded_out = io.BytesIO()
        MCP.serve(self.root, self.db, stdin=io.BytesIO(padded_stream), stdout=padded_out, max_frame_bytes=8192)
        padded_resp, padded_framing = MCP.read_message(io.BytesIO(padded_out.getvalue()))
        self.assertEqual(padded_framing, "lsp")
        self.assertEqual(padded_resp, {"jsonrpc": "2.0", "id": 101, "result": {}})

        for indented_stream in (
            b"  Content-Length: " + str(len(ping_body)).encode("ascii") + b"\r\n\r\n" + ping_body + b'{"jsonrpc":"2.0","id":888,"method":"ping"}\n',
            b"\x0bContent-Length: " + str(len(ping_body)).encode("ascii") + b"\r\n\r\n" + ping_body + b'{"jsonrpc":"2.0","id":888,"method":"ping"}\n',
            b"\x00Content-Length: " + str(len(ping_body)).encode("ascii") + b"\r\n\r\n" + ping_body + b'{"jsonrpc":"2.0","id":888,"method":"ping"}\n',
            b"\x7fContent-Length: " + str(len(ping_body)).encode("ascii") + b"\r\n\r\n" + ping_body + b'{"jsonrpc":"2.0","id":888,"method":"ping"}\n',
            b"Content-Type: application/json\r\n  Content-Length: " + str(len(ping_body)).encode("ascii") + b"\r\n\r\n" + ping_body + b'{"jsonrpc":"2.0","id":888,"method":"ping"}\n',
            b"Content-Length: \x0b" + str(len(ping_body)).encode("ascii") + b"\x0b\r\n\r\n" + ping_body + b'{"jsonrpc":"2.0","id":888,"method":"ping"}\n',
        ):
            indented_out = io.BytesIO()
            MCP.serve(self.root, self.db, stdin=io.BytesIO(indented_stream), stdout=indented_out, max_frame_bytes=8192)
            ind_reader = io.BytesIO(indented_out.getvalue())
            indented_resp, ind_framing = MCP.read_message(ind_reader)
            indented_next, _ = MCP.read_message(ind_reader)
            self.assertEqual(ind_framing, "lsp")
            self.assertEqual(indented_resp["error"]["code"], -32700)
            self.assertIs(indented_next, MCP._EOF)

        # 1b. M4/M5: Oversized lines (JSONL OR first LSP header line) are ALWAYS fatal (-32700)
        # so an oversized header can NEVER drain and desynchronize into executing trailing bytes.
        trailing = b'{"jsonrpc":"2.0","id":777,"method":"ping"}\n'
        oversized_cases = [
            (b"{" + b"a" * 10000 + b"}\n" + trailing, "jsonl"),
            (b"Content-Length: 42" + b" " * 10000 + b"\r\n\r\n" + trailing, "lsp"),
            (b"Content-Type: " + b"x" * 10000 + b"\r\nContent-Length: 42\r\n\r\n" + trailing, "lsp"),
            (b"X-Custom: " + b"y" * 10000 + b"\r\nContent-Length: 42\r\n\r\n" + trailing, "lsp"),
        ]
        for bad_stream, expected_framing in oversized_cases:
            out_over = io.BytesIO()
            MCP.serve(self.root, self.db, stdin=io.BytesIO(bad_stream), stdout=out_over, max_frame_bytes=8192)
            reader = io.BytesIO(out_over.getvalue())
            first, f_over = MCP.read_message(reader)
            second, _ = MCP.read_message(reader)
            self.assertEqual(f_over, expected_framing)
            self.assertEqual(first["error"]["code"], -32700)
            self.assertIs(second, MCP._EOF)

        # 2. Deeply nested JSON inside a valid Content-Length LSP frame returns -32700 and stays alive
        lsp_deep_body = (b"[" * 2500) + (b"]" * 2500)
        lsp_ping_body = b'{"jsonrpc":"2.0","id":100,"method":"ping"}'
        lsp_stream = (
            f"Content-Length: {len(lsp_deep_body)}\r\n\r\n".encode("ascii")
            + lsp_deep_body
            + f"Content-Length: {len(lsp_ping_body)}\r\n\r\n".encode("ascii")
            + lsp_ping_body
        )
        lsp_out = io.BytesIO()
        MCP.serve(self.root, self.db, stdin=io.BytesIO(lsp_stream), stdout=lsp_out, max_frame_bytes=16384)
        lsp_reader = io.BytesIO(lsp_out.getvalue())
        err_msg, f1 = MCP.read_message(lsp_reader)
        ok_msg, f2 = MCP.read_message(lsp_reader)
        self.assertEqual((f1, f2), ("lsp", "lsp"))
        self.assertEqual(err_msg["error"]["code"], -32700)
        self.assertEqual(ok_msg, {"jsonrpc": "2.0", "id": 100, "result": {}})

        # 3. Oversized Content-Length header rejected BEFORE allocating body
        huge_hdr = b"Content-Length: 999999999999\r\n\r\n"
        out_huge = io.BytesIO()
        MCP.serve(self.root, self.db, stdin=io.BytesIO(huge_hdr), stdout=out_huge, max_frame_bytes=1024)
        huge_reply, framing = MCP.read_message(io.BytesIO(out_huge.getvalue()))
        self.assertEqual(framing, "lsp")
        self.assertEqual(huge_reply["error"]["code"], -32600)

        # 4. Huge-digit Content-Length (>4300 digits within header cap), invalid Content-Length,
        # and missing Content-Length are all fatal (-32700) and never misparse trailing bytes.
        trailing = b'{"jsonrpc":"2.0","id":777,"method":"ping"}\n'
        for bad_hdr in (
            b"Content-Length: " + (b"9" * 5000) + b"\r\n\r\n" + trailing,
            b"Content-Length: notanumber\r\n\r\n" + trailing,
            b"Content-Type: application/json\r\n\r\n" + trailing,
        ):
            out_bad = io.BytesIO()
            MCP.serve(self.root, self.db, stdin=io.BytesIO(bad_hdr), stdout=out_bad)
            reader = io.BytesIO(out_bad.getvalue())
            first, f_bad = MCP.read_message(reader)
            second, _ = MCP.read_message(reader)
            self.assertEqual(f_bad, "lsp")
            self.assertEqual(first["error"]["code"], -32700)
            self.assertIs(second, MCP._EOF)

    def test_mcp_validates_tool_name_types_and_bounds_before_opening_sqlite(self):
        # Use a DB path that does NOT exist yet; every rejected call must NOT create or open it!
        unused_db = self.root / ".code-graph" / "must-never-be-created.sqlite"
        bad_calls = [
            {"name": "no_such_tool", "arguments": {}},
            {"name": "graph_search", "arguments": {"query": "task", "limit": True}},
            {"name": "graph_search", "arguments": {"query": "task", "limit": None}},
            {"name": "graph_search", "arguments": {"query": "task", "kind": None}},
            {"name": "graph_search", "arguments": {"query": "task", "format": None}},
            {"name": "graph_search", "arguments": {"query": "task", "limit": 0}},
            {"name": "graph_search", "arguments": {"query": "task", "limit": 101}},
            {"name": "graph_search", "arguments": {"query": "task", "unknown_arg": 1}},
            {"name": "graph_search", "arguments": {"query": "   "}},
            {"name": "graph_neighbors", "arguments": {"target": "claim", "depth": None}},
            {"name": "graph_neighbors", "arguments": {"target": "claim", "depth": 5}},
            {"name": "graph_neighbors", "arguments": {"target": "claim", "limit": 201}},
            {"name": "graph_neighbors", "arguments": {"target": "claim", "direction": "sideways"}},
            {"name": "graph_impact", "arguments": {"targets": []}},
            {"name": "graph_impact", "arguments": {"targets": ["t"] * (MCP.MAX_IMPACT_TARGETS + 1)}},
            {"name": "graph_impact", "arguments": {"targets": [123]}},
            {"name": "graph_path", "arguments": {"source": "a", "target": "b", "max_depth": 11}},
            {"name": "graph_changed_impact", "arguments": {"base": "--output=/tmp/never"}},
            {"name": "graph_summary", "arguments": {"format": "xml"}},
            {"name": "graph_summary", "arguments": {"format": None}},
            {"name": "graph_summary", "arguments": ["not-an-object"]},
        ]
        for idx, params in enumerate(bad_calls, start=1):
            reply = MCP.handle_request(
                self.root,
                unused_db,
                {"jsonrpc": "2.0", "id": idx, "method": "tools/call", "params": params},
            )
            self.assertIn("error", reply, f"Expected error for params={params}")
            self.assertEqual(reply["error"]["code"], -32602, f"Expected -32602 for params={params}")
            self.assertFalse(unused_db.exists(), f"SQLite DB was touched for invalid params={params}")

    def test_unit_deps_path_and_cli(self):
        with CG.CodeGraphQuery(self.root, db_path=self.db) as g:
            ud = g.unit_deps()
            by_name = {u["unit"]: u for u in ud["units"]}
            self.assertEqual(by_name["LeverageApp"]["observed_imports"], ["LeverageKit"])
            self.assertEqual(by_name["LeverageKit"]["api_operations_called"], 1)

            sp = g.shortest_path("FR-001", "table:api:tasks")
            self.assertTrue(sp["found"])
            self.assertLessEqual(sp["length"], 3)

        # CLI JSON output & not-found exit code
        out = subprocess.run(
            [sys.executable, "-I", str(CLI_SCRIPT), "trace-op", "claim_next_task", "--root", str(self.root), "--db", str(self.db), "--json"],
            capture_output=True,
            text=True,
            check=True,
        )
        parsed = json.loads(out.stdout)
        self.assertTrue(parsed["found"])

        missing = subprocess.run(
            [sys.executable, "-I", str(CLI_SCRIPT), "inspect", "does_not_exist_xyz", "--root", str(self.root), "--db", str(self.db)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(missing.returncode, 1)

    def test_mcp_stdio_jsonl_and_lsp_framing(self):
        # 1. Newline-delimited JSON-RPC session
        requests = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}},
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 2, "method": "ping"},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/list"},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "graph_trace_operation", "arguments": {"target": "claim_next_task", "format": "json"}}},
            {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "no_such_tool", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 6, "method": "unknown/method"},
        ]
        in_buf = io.BytesIO(("\n".join(json.dumps(r) for r in requests) + "\n").encode("utf-8"))
        out_buf = io.BytesIO()
        MCP.serve(self.root, self.db, stdin=in_buf, stdout=out_buf)

        replies = [json.loads(line) for line in out_buf.getvalue().decode("utf-8").splitlines() if line.strip()]
        self.assertEqual([r["id"] for r in replies], [1, 2, 3, 4, 5, 6])
        self.assertEqual(replies[0]["result"]["serverInfo"]["name"], "leverage-code-graph")
        self.assertEqual(replies[1]["result"], {})
        tool_names = {t["name"] for t in replies[2]["result"]["tools"]}
        self.assertIn("graph_trace_operation", tool_names)
        self.assertIn("graph_impact", tool_names)
        payload = json.loads(replies[3]["result"]["content"][0]["text"])
        self.assertTrue(payload["found"])
        self.assertIn("command:claim", payload["commands"])
        self.assertEqual(replies[4]["error"]["code"], -32602)
        self.assertEqual(replies[5]["error"]["code"], -32601)

        # 2. Content-Length framed request
        body = json.dumps({"jsonrpc": "2.0", "id": 9, "method": "ping"}).encode("utf-8")
        lsp_in = io.BytesIO(f"Content-Length: {len(body)}\r\n\r\n".encode("ascii") + body)
        lsp_out = io.BytesIO()
        MCP.serve(self.root, self.db, stdin=lsp_in, stdout=lsp_out)
        raw = lsp_out.getvalue()
        self.assertTrue(raw.startswith(b"Content-Length: "))
        self.assertIn(b'"id":9', raw)

    def test_descriptor_relative_source_reads_never_reopen_full_path(self):
        # Verify H1: read_repo_bytes and is_repo_file traverse strictly via dir_fd + O_NOFOLLOW
        orig_open = os.open
        seen_calls = []

        def spy_open(path, flags, *args, **kwargs):
            seen_calls.append((path, flags, kwargs.get("dir_fd")))
            return orig_open(path, flags, *args, **kwargs)

        with unittest.mock.patch.object(os, "open", side_effect=spy_open):
            data = CG.read_repo_bytes(self.root, "api/lib/leverage/transitions/entries/claim.rb")
            self.assertIsNotNone(data)
            self.assertTrue(CG.is_repo_file(self.root, "api/lib/leverage/transitions/entries/claim.rb"))

        # Root walk starts at `/` (O_DIRECTORY) and walks every subsequent segment via dir_fd + O_NOFOLLOW
        # (allowing only macOS OS root aliases `/var`, `/tmp`, `/etc`). No full pathname is ever opened.
        self.assertGreaterEqual(len(seen_calls), 6)
        darwin_alias_names = {p.name for p in CG._DARWIN_OS_ROOT_SYMLINKS}
        for path, flags, dir_fd in seen_calls:
            if dir_fd is None:
                self.assertEqual(path, "/")
                self.assertTrue(flags & os.O_DIRECTORY)
            else:
                self.assertNotIn("/", str(path))
                if str(path) not in darwin_alias_names:
                    self.assertTrue(flags & os.O_NOFOLLOW)

        # Reject symlinked repository root cleanly (never follow replacement)
        with tempfile.TemporaryDirectory() as link_parent:
            symlink_root = Path(link_parent) / "repo_symlink"
            os.symlink(str(self.root), str(symlink_root))
            with self.assertRaises(OSError):
                CG._open_root_dir_fd(symlink_root)
            with self.assertRaises(ValueError):
                CG.scan_repo_files(symlink_root, ["docs/PRD.md"])
            with self.assertRaises(ValueError):
                CG.ensure_fresh(symlink_root, Path(link_parent) / "out.sqlite")

        # scan_repo_files must fail cleanly if root_fd cannot be opened (zero per-file retries)
        open_attempts = []
        def fail_root_open(*args, **kwargs):
            open_attempts.append(args)
            raise OSError("simulated root open failure")

        with unittest.mock.patch.object(CG, "_open_root_dir_fd", side_effect=fail_root_open):
            with self.assertRaises(ValueError):
                CG.scan_repo_files(self.root, ["docs/PRD.md", "docs/ARCHITECTURE.md", "scripts/helper_tool.py"])
        self.assertEqual(len(open_attempts), 1)

        # Reject invalid segments and non-regular directories
        self.assertFalse(CG.is_repo_file(self.root, "api/lib"))
        self.assertFalse(CG.is_repo_file(self.root, "api//lib/leverage/transitions/entries/claim.rb"))
        self.assertIsNone(CG.read_repo_bytes(self.root, "api/./lib/leverage/transitions/entries/claim.rb"))

    def test_orphan_sidecars_refused_on_first_build_and_db_verification_uses_no_raw_open(self):
        # H3: When DB does not exist yet, any orphan regular file at -wal, -shm, or -journal
        # MUST be refused and left completely untouched.
        for suffix in ("-wal", "-shm", "-journal"):
            fresh_db = self.root / ".code-graph" / f"orphan_{suffix.lstrip('-')}.sqlite"
            fresh_db.parent.mkdir(parents=True, exist_ok=True)
            sidecar = Path(str(fresh_db) + suffix)
            sidecar.write_text("precious unrelated file\n", encoding="utf-8")
            mtime_before = sidecar.stat().st_mtime_ns
            with self.assertRaises(ValueError) as ctx:
                CG.ensure_fresh(self.root, fresh_db)
            self.assertIn("orphan SQLite sidecar", str(ctx.exception))
            self.assertFalse(fresh_db.exists())
            self.assertFalse(Path(str(fresh_db) + ".lock").exists())
            self.assertEqual(sidecar.read_text(encoding="utf-8"), "precious unrelated file\n")
            self.assertEqual(sidecar.stat().st_mtime_ns, mtime_before)
            sidecar.unlink()

        # H2: Unrelated SQLite DB with matching table names (no graph_magic) or unexpected extra table
        # must be refused on the same pinned connection without altering bytes, mtime, or journal mode.
        fake_db = self.root / "fake_graph.sqlite"
        c = sqlite3.connect(str(fake_db))
        for stmt in CG.DB_SCHEMA_STATEMENTS[:4]:
            c.execute(stmt)
        c.execute("INSERT INTO meta VALUES ('owner', 'other_app')")
        c.commit()
        c.close()
        raw_before = fake_db.read_bytes()
        mtime_before = fake_db.stat().st_mtime_ns
        with self.assertRaises(ValueError):
            CG.ensure_fresh(self.root, fake_db, force=True)
        self.assertEqual(fake_db.read_bytes(), raw_before)
        self.assertEqual(fake_db.stat().st_mtime_ns, mtime_before)
        self.assertFalse(Path(str(fake_db) + "-wal").exists())

        extra_tbl_db = self.root / "extra_table_graph.sqlite"
        c = sqlite3.connect(str(extra_tbl_db))
        for stmt in CG.DB_SCHEMA_STATEMENTS[:4]:
            c.execute(stmt)
        c.execute("CREATE TABLE users (id INTEGER PRIMARY KEY)")
        c.execute("INSERT INTO meta VALUES ('graph_magic', ?)", (CG.GRAPH_MAGIC,))
        c.commit()
        c.close()
        raw_extra_before = extra_tbl_db.read_bytes()
        with self.assertRaises(ValueError):
            CG.ensure_fresh(self.root, extra_tbl_db, force=True)
        self.assertEqual(extra_tbl_db.read_bytes(), raw_extra_before)

        # H2: A regular file appearing at -journal DURING repo scan on a first build
        # must NEVER be reused or deleted by SQLite and must be refused cleanly.
        race_db = self.root / ".code-graph" / "race_sidecar.sqlite"
        race_journal = Path(str(race_db) + "-journal")
        orig_scan = CG.scan_repo_files

        def inject_journal_during_scan(*args, **kwargs):
            res = orig_scan(*args, **kwargs)
            race_journal.write_text("concurrently placed file\n", encoding="utf-8")
            return res

        with unittest.mock.patch.object(CG, "scan_repo_files", side_effect=inject_journal_during_scan):
            with self.assertRaises(ValueError) as ctx:
                CG.ensure_fresh(self.root, race_db)
        self.assertIn("orphan SQLite sidecar", str(ctx.exception))
        self.assertFalse(race_db.exists())
        self.assertEqual(race_journal.read_text(encoding="utf-8"), "concurrently placed file\n")
        race_journal.unlink()
        if Path(str(race_db) + ".lock").exists():
            Path(str(race_db) + ".lock").unlink()

        # M1: ensure_fresh must NEVER call raw os.open on the SQLite DB file itself when --db
        # is tracked in git (`st_nlink == 1`), and any hard-linked DB (`st_nlink > 1`) MUST be
        # unconditionally refused at BOTH paths so locking and WAL recovery can never split.
        tracked_db = self.root / "tracked_graph.sqlite"
        CG.ensure_fresh(self.root, tracked_db, force=True)
        subprocess.run(["git", "-C", str(self.root), "add", "tracked_graph.sqlite"], check=True)
        db_st = os.lstat(tracked_db)
        db_inode = (db_st.st_dev, db_st.st_ino)
        orig_open = os.open

        def forbid_db_inode_open(path, flags, *args, **kwargs):
            fd = orig_open(path, flags, *args, **kwargs)
            fst = os.fstat(fd)
            if (fst.st_dev, fst.st_ino) == db_inode:
                os.close(fd)
                raise AssertionError(f"Raw os.open called on live SQLite DB inode: {path}")
            return fd

        reader = CG.open_db(tracked_db)
        try:
            reader.execute("BEGIN")
            initial_cnt = reader.execute("SELECT COUNT(*) FROM nodes").fetchone()[0]
            self.assertGreater(initial_cnt, 0)
            with unittest.mock.patch.object(os, "open", side_effect=forbid_db_inode_open):
                CG.ensure_fresh(self.root, tracked_db)
                CG.ensure_fresh(self.root, tracked_db, force=True)
            self.assertEqual(reader.execute("SELECT COUNT(*) FROM nodes").fetchone()[0], initial_cnt)
            reader.commit()
            self.assertEqual(reader.execute("PRAGMA integrity_check").fetchone()[0], "ok")
        finally:
            reader.close()

        # Once a hard link exists (`st_nlink > 1`), BOTH paths MUST be unconditionally refused.
        hardlink_db = self.root / "docs/hardlinked_graph.sqlite"
        os.link(str(tracked_db), str(hardlink_db))
        try:
            for linked_path in (tracked_db, hardlink_db):
                with self.assertRaises(ValueError):
                    CG.ensure_fresh(self.root, linked_path)
                with self.assertRaises(ValueError):
                    CG.open_db(linked_path)
        finally:
            hardlink_db.unlink(missing_ok=True)
            subprocess.run(["git", "-C", str(self.root), "rm", "-qf", "tracked_graph.sqlite"], check=True)
            for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                Path(str(tracked_db) + suf).unlink(missing_ok=True)

        # Direct open_db() MUST also reject a symlinked grandparent component.
        gp_real = self.root / ".code-graph" / "gp_real_dir"
        gp_sub = gp_real / "child"
        gp_sub.mkdir(parents=True, exist_ok=True)
        gp_db = gp_sub / "graph.sqlite"
        gp_sym = self.root / ".code-graph" / "gp_sym_link"
        try:
            CG.ensure_fresh(self.root, gp_db, force=True)
            os.symlink(str(gp_real), str(gp_sym))
            with self.assertRaises(ValueError):
                CG.open_db(gp_sym / "child" / "graph.sqlite")
        finally:
            gp_sym.unlink(missing_ok=True)
            for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                Path(str(gp_db) + suf).unlink(missing_ok=True)
            if gp_sub.exists():
                gp_sub.rmdir()
            if gp_real.exists():
                gp_real.rmdir()
        # Direct open_db() MUST also reject hard-linked (-wal/-shm/-journal) sidecars BEFORE _connect_sqlite.
        sc_test_db = self.root / ".code-graph" / "direct_open_sidecar.sqlite"
        CG.ensure_fresh(self.root, sc_test_db, force=True)
        extra_link = self.root / ".code-graph" / "sidecar_hardlink_extra"
        try:
            for suf in ("-wal", "-shm", "-journal"):
                sc_p = Path(str(sc_test_db) + suf)
                if not sc_p.exists():
                    sc_p.write_bytes(b"sidecar")
                os.link(str(sc_p), str(extra_link))
                try:
                    with unittest.mock.patch.object(
                        CG, "_connect_sqlite", side_effect=AssertionError("_connect_sqlite must not run on hard-linked sidecar")
                    ):
                        with self.assertRaises(ValueError):
                            CG.open_db(sc_test_db)
                finally:
                    extra_link.unlink(missing_ok=True)
                    if suf == "-journal":
                        sc_p.unlink(missing_ok=True)
        finally:
            for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                Path(str(sc_test_db) + suf).unlink(missing_ok=True)

    def test_concurrent_and_interrupted_first_build_recovery(self):
        # M2a: Concurrent callers racing on a brand-new DB must all succeed without false rejection
        race_db = self.root / ".code-graph" / "concurrent-first.sqlite"
        errors = []
        results = []
        barrier = threading.Barrier(4)

        def worker():
            try:
                barrier.wait(timeout=5)
                res = CG.ensure_fresh(self.root, race_db)
                results.append(res["action"])
            except Exception as exc:
                errors.append(exc)

        threads = [threading.Thread(target=worker) for _ in range(4)]
        for t in threads:
            t.start()
        for t in threads:
            t.join(timeout=30)
        self.assertEqual(errors, [])
        self.assertEqual(len(results), 4)
        self.assertIn("rebuilt", results)
        conn = CG.open_db(race_db)
        try:
            self.assertEqual(conn.execute("PRAGMA integrity_check").fetchone()[0], "ok")
            self.assertEqual(conn.execute("PRAGMA journal_mode").fetchone()[0].lower(), "wal")
        finally:
            conn.close()

        # M2b: Interrupted first build (SIGKILL mid-build before atomic link) leaves no broken
        # target DB stub and zero temp files/staging dirs on disk (build runs in :memory:),
        # and subsequent ensure_fresh builds cleanly and fsyncs destination dir.
        crashed_db = self.root / ".code-graph" / "interrupted-first.sqlite"
        crash_script = (
            "import importlib.util, os\n"
            f"spec = importlib.util.spec_from_file_location('cg', {str(ENGINE_SCRIPT)!r})\n"
            "cg = importlib.util.module_from_spec(spec)\n"
            "spec.loader.exec_module(cg)\n"
            "orig = cg._write_graph_in_transaction\n"
            "def die(*a, **kw):\n"
            "    orig(*a, **kw)\n"
            "    os._exit(42)\n"
            "cg._write_graph_in_transaction = die\n"
            f"cg.ensure_fresh({str(self.root)!r}, {str(crashed_db)!r})\n"
        )
        proc = subprocess.run([sys.executable, "-I", "-c", crash_script], check=False)
        self.assertEqual(proc.returncode, 42)
        self.assertFalse(crashed_db.exists())
        self.assertEqual(list(crashed_db.parent.glob(".cg-stage-*")), [])
        self.assertFalse((crashed_db.parent / CG._pending_publication_name(crashed_db.name)).exists())
        recovered = CG.ensure_fresh(self.root, crashed_db)
        self.assertEqual(recovered["action"], "rebuilt")
        # Verify `_publish_serialized_sqlite_pinned` fsyncs both temp file fd and destination dir fd.
        fsync_db = self.root / ".code-graph" / "fsync_check.sqlite"
        fsync_bytes = crashed_db.read_bytes()
        fsynced_fds = []
        orig_fsync = os.fsync

        def spy_fsync(fd):
            fsynced_fds.append(fd)
            return orig_fsync(fd)

        dst_fd_fs = CG._open_parent_dir_fd(fsync_db.parent)
        try:
            with unittest.mock.patch.object(os, "fsync", side_effect=spy_fsync):
                CG._publish_serialized_sqlite_pinned(dst_fd_fs, fsync_db.name, fsync_db, fsync_bytes)
        finally:
            os.close(dst_fd_fs)
            fsync_db.unlink(missing_ok=True)
        self.assertGreaterEqual(len(fsynced_fds), 2)
        self.assertEqual(list(crashed_db.parent.glob(f".{crashed_db.name}.init-*")), [])
        self.assertEqual(list(crashed_db.parent.glob(f".{crashed_db.name}.tmp-*")), [])
        with CG.CodeGraphQuery(self.root, db_path=crashed_db, refresh=False) as g:
            self.assertGreater(len(g.search("claim_next_task")), 0)
            self.assertEqual(g.conn.execute("PRAGMA journal_mode").fetchone()[0].lower(), "wal")

        # M3/M2c: Pre-lock validation must NOT falsely report an orphan sidecar when a concurrent
        # builder already holds .lock; authoritative check inside lock DOES reject true orphans.
        prelock_db = self.root / ".code-graph" / "prelock-race.sqlite"
        prelock_db.parent.mkdir(parents=True, exist_ok=True)
        Path(str(prelock_db) + ".lock").write_bytes(b"")
        Path(str(prelock_db) + "-journal").write_bytes(b"j")
        CG._validate_db_path(self.root, prelock_db, check_orphan_sidecars=False)
        with self.assertRaises(ValueError):
            CG._validate_db_path(self.root, prelock_db, check_orphan_sidecars=True)
        Path(str(prelock_db) + "-journal").unlink()
        Path(str(prelock_db) + ".lock").unlink()

        # M3/Finding #6: An existing recognized DB in DELETE journal mode with a current
        # fingerprint must be promoted to WAL on ensure_fresh (without requiring --force).
        CG.ensure_fresh(self.root, self.db, force=True)
        c = sqlite3.connect(str(self.db), isolation_level=None)
        try:
            self.assertEqual(c.execute("PRAGMA journal_mode = DELETE").fetchone()[0].lower(), "delete")
        finally:
            c.close()
        self.assertEqual(CG.ensure_fresh(self.root, self.db, refresh=False)["action"], "skipped")
        c = sqlite3.connect(str(self.db), isolation_level=None)
        try:
            self.assertEqual(c.execute("PRAGMA journal_mode").fetchone()[0].lower(), "delete")
        finally:
            c.close()
        promoted = CG.ensure_fresh(self.root, self.db)
        self.assertEqual(promoted["action"], "up_to_date")
        c = sqlite3.connect(str(self.db), isolation_level=None)
        try:
            self.assertEqual(c.execute("PRAGMA journal_mode").fetchone()[0].lower(), "wal")
        finally:
            c.close()

    def test_multi_statement_queries_use_single_read_snapshot(self):
        # M3: A rebuild removing a node mid-query cannot mix two generations inside inspect/status/neighbors/trace_op
        _write(self.root, "scripts/ephemeral_node.py", "def ephemeral_snapshot_fn():\n    return 1\n")
        subprocess.run(["git", "-C", str(self.root), "add", "scripts/ephemeral_node.py"], check=True)
        CG.ensure_fresh(self.root, self.db, force=True)

        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            orig_resolve = g.resolve_target
            tx_states = []

            def resolve_then_rebuild(target, preferred_kinds=None):
                ids = orig_resolve(target, preferred_kinds=preferred_kinds)
                tx_states.append(g.conn.in_transaction)
                # Remove the file and rebuild the live DB while inspect is mid-flight!
                subprocess.run(["git", "-C", str(self.root), "rm", "-qf", "scripts/ephemeral_node.py"], check=True)
                CG.ensure_fresh(self.root, self.db, force=True)
                return ids

            g.resolve_target = resolve_then_rebuild
            ins = g.inspect("ephemeral_snapshot_fn")
            self.assertTrue(ins["found"])
            self.assertEqual(ins["node"]["name"], "ephemeral_snapshot_fn")
            self.assertEqual(tx_states, [True])
            self.assertFalse(g.conn.in_transaction)

            # After the snapshot ends, a new query sees the new generation where the node is gone
            g.resolve_target = orig_resolve
            self.assertFalse(g.inspect("ephemeral_snapshot_fn")["found"])

    def test_fingerprint_and_extraction_use_identical_bytes_snapshot(self):
        # M4: Even if a file is modified on disk after scan_repo_files hashes it,
        # GraphBuilder extracts from the exact hashed bytes snapshot (never rereading disk).
        target_rel = "scripts/helper_tool.py"
        target_path = self.root / target_rel
        orig_text = target_path.read_text(encoding="utf-8")

        tracked = CG.git_tracked_files(self.root)
        head_sha = CG.git_head_sha(self.root)
        file_stats, files_fp, full_fp, file_bytes = CG.scan_repo_files(
            self.root, tracked, git_head=head_sha, collect_bytes=True
        )
        # Mutate the file on disk AFTER hashing!
        target_path.write_text(orig_text + "\ndef ghost_post_hash_symbol():\n    return 99\n", encoding="utf-8")
        try:
            builder = CG.GraphBuilder(self.root)
            meta, _, nodes, _ = builder.build_full(
                tracked=tracked,
                file_stats=file_stats,
                files_fp=files_fp,
                full_fp=full_fp,
                head_sha=head_sha,
                file_bytes=file_bytes,
            )
            self.assertEqual(meta["files_fingerprint"], files_fp)
            names = {n["name"] for n in nodes}
            self.assertIn("run_helper", names)
            self.assertNotIn("ghost_post_hash_symbol", names)
        finally:
            target_path.write_text(orig_text, encoding="utf-8")

    def test_v1_schema_cache_rejected_cleanly_on_no_refresh_and_migrated_on_refresh(self):
        # M6: A recognized Round-1 (v1) cache (no discriminator column, no graph_magic)
        # must fail cleanly on --no-refresh instead of crashing with OperationalError,
        # and seamlessly upgrade on refresh=True.
        v1_db = self.root / ".code-graph" / "legacy-v1.sqlite"
        v1_db.parent.mkdir(parents=True, exist_ok=True)
        conn = sqlite3.connect(str(v1_db))
        conn.executescript(
            """
            CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE files (
                path TEXT PRIMARY KEY, language TEXT NOT NULL, unit TEXT NOT NULL,
                role TEXT NOT NULL, mtime_ns INTEGER NOT NULL, size INTEGER NOT NULL, line_count INTEGER NOT NULL
            );
            CREATE TABLE nodes (
                id TEXT PRIMARY KEY, kind TEXT NOT NULL, name TEXT NOT NULL,
                qualified_name TEXT NOT NULL, file TEXT, line INTEGER, end_line INTEGER,
                unit TEXT, summary TEXT, metadata_json TEXT NOT NULL DEFAULT '{}'
            );
            CREATE TABLE edges (
                src TEXT NOT NULL, dst TEXT NOT NULL, kind TEXT NOT NULL,
                file TEXT, line INTEGER, metadata_json TEXT NOT NULL DEFAULT '{}',
                PRIMARY KEY (src, dst, kind)
            );
            INSERT INTO meta VALUES ('schema_version', '1');
            INSERT INTO meta VALUES ('fingerprint', 'oldfp');
            INSERT INTO meta VALUES ('built_at', '2026-01-01T00:00:00+00:00');
            INSERT INTO meta VALUES ('file_count', '1');
            INSERT INTO meta VALUES ('node_count', '1');
            INSERT INTO meta VALUES ('edge_count', '0');
            INSERT INTO nodes VALUES ('table:api:tasks', 'table', 'tasks', 'api.tasks', 'api/db/structure.sql', 1, NULL, 'api', '', '{}');
            """
        )
        conn.commit()
        conn.close()

        with self.assertRaises(ValueError) as ctx:
            CG.CodeGraphQuery(self.root, db_path=v1_db, refresh=False)
        self.assertIn("schema v1", str(ctx.exception))
        self.assertIn("--no-refresh", str(ctx.exception))

        cli_v1 = subprocess.run(
            [sys.executable, "-I", str(CLI_SCRIPT), "trace-table", "tasks", "--no-refresh", "--root", str(self.root), "--db", str(v1_db)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(cli_v1.returncode, 2)
        self.assertIn("schema v1", cli_v1.stderr)

        with CG.CodeGraphQuery(self.root, db_path=v1_db, refresh=True) as g:
            self.assertEqual(g.refresh_info["action"], "rebuilt")
            tr = g.trace_table("tasks")
            self.assertTrue(tr["found"])

        # Low/#10: A damaged v2 cache missing a required column (e.g. files.language) must be
        # rejected cleanly on --no-refresh with the rebuild diagnostic, and repaired on refresh.
        damaged_v2 = self.root / ".code-graph" / "damaged-v2.sqlite"
        CG.ensure_fresh(self.root, damaged_v2, force=True)
        dconn = sqlite3.connect(str(damaged_v2))
        dconn.executescript(
            """
            DROP TABLE files;
            CREATE TABLE files (
                path TEXT PRIMARY KEY, unit TEXT NOT NULL, role TEXT NOT NULL,
                mtime_ns INTEGER NOT NULL, size INTEGER NOT NULL, line_count INTEGER NOT NULL
            );
            """
        )
        dconn.commit()
        dconn.close()

        with self.assertRaises(ValueError) as dctx:
            CG.CodeGraphQuery(self.root, db_path=damaged_v2, refresh=False)
        self.assertIn("--no-refresh", str(dctx.exception))

        cli_damaged = subprocess.run(
            [sys.executable, "-I", str(CLI_SCRIPT), "status", "--no-refresh", "--root", str(self.root), "--db", str(damaged_v2)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(cli_damaged.returncode, 2)
        self.assertIn("--no-refresh", cli_damaged.stderr)

        with CG.CodeGraphQuery(self.root, db_path=damaged_v2, refresh=True) as g:
            self.assertEqual(g.refresh_info["action"], "rebuilt")
            st = g.status()
            self.assertGreater(sum(st["files_by_language"].values()), 0)

    def test_non_utf8_tracked_filenames_do_not_break_refresh_or_collapse_in_changed_impact(self):
        # M7/#8: Real non-UTF-8 tracked filenames in git are represented losslessly and
        # injectively across git_tracked_files, scan_repo_files, GraphBuilder, and changed_impact.
        CG.ensure_fresh(self.root, self.db, force=True)
        blob = subprocess.check_output(
            ["git", "-C", str(self.root), "hash-object", "-w", "--stdin"],
            input=b"# Non-UTF-8 doc\nMentions FR-001.\n",
        ).decode("ascii").strip()
        index_entries = (
            f"100644 {blob}\t".encode("ascii") + b"docs/nonutf8_\xfe.md\x00"
            + f"100644 {blob}\t".encode("ascii") + b"docs/nonutf8_\xff.md\x00"
        )
        subprocess.run(
            ["git", "-C", str(self.root), "update-index", "-z", "--index-info"],
            input=index_entries,
            check=True,
        )
        _write(self.root, "docs/nonutf8_%FE.md", "# Literal percent-FE UTF-8 doc\n")
        _write(self.root, "docs/valid_alongside.md", "# Valid doc\nMentions FR-001.\n")
        subprocess.run(["git", "-C", str(self.root), "add", "docs/nonutf8_%FE.md", "docs/valid_alongside.md"], check=True)
        subprocess.run(["git", "-C", str(self.root), "commit", "-q", "-m", "add non-utf8 paths"], check=True)

        key_fe = "non-utf8://docs/nonutf8_%FE.md"
        key_ff = "non-utf8://docs/nonutf8_%FF.md"
        tracked = CG.git_tracked_files(self.root)
        self.assertIn("docs/valid_alongside.md", tracked)
        self.assertIn("docs/nonutf8_%FE.md", tracked)
        self.assertIn(key_fe, tracked)
        self.assertIn(key_ff, tracked)
        self.assertEqual(CG._decode_repo_rel_path(key_fe), b"docs/nonutf8_\xfe.md")
        self.assertEqual(CG._decode_repo_rel_path(key_ff), b"docs/nonutf8_\xff.md")

        backing = self.root / "docs" / ".nonutf8_fe_backing.md"
        backing.write_text("# Non-UTF-8 doc\nMentions FR-001.\n", encoding="utf-8")
        native_non_utf8 = False
        fd = None
        try:
            raw_path = os.path.join(str(self.root).encode("utf-8"), b"docs", b"nonutf8_\xfe.md")
            fd = os.open(raw_path, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o644)
            os.write(fd, b"# Non-UTF-8 doc\nMentions FR-001.\n")
            native_non_utf8 = True
        except OSError as exc:
            if exc.errno not in (errno.EILSEQ, errno.EINVAL, errno.ENOENT):
                raise
            native_non_utf8 = False
        finally:
            if fd is not None:
                os.close(fd)

        orig_open = os.open
        orig_stat = os.stat

        def shim_open(path, flags, *args, **kwargs):
            if path == b"nonutf8_\xfe.md" and kwargs.get("dir_fd") is not None:
                return orig_open(b".nonutf8_fe_backing.md", flags, *args, **kwargs)
            return orig_open(path, flags, *args, **kwargs)

        def shim_stat(path, *args, **kwargs):
            if path == b"nonutf8_\xfe.md" and kwargs.get("dir_fd") is not None:
                return orig_stat(b".nonutf8_fe_backing.md", *args, **kwargs)
            return orig_stat(path, *args, **kwargs)

        ctx = contextlib.nullcontext() if native_non_utf8 else contextlib.ExitStack()
        with ctx as stack:
            if not native_non_utf8:
                stack.enter_context(unittest.mock.patch.object(os, "open", side_effect=shim_open))
                stack.enter_context(unittest.mock.patch.object(os, "stat", side_effect=shim_stat))

            res1 = CG.ensure_fresh(self.root, self.db, force=True)
            self.assertEqual(res1["action"], "rebuilt")
            fp1 = res1["meta"]["files_fingerprint"]

            with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
                ins = g.inspect(f"file:{key_fe}")
                self.assertTrue(ins["found"])
                self.assertEqual(ins["node"]["unit"], "docs")
                cited = {e["id"] for e in ins["outbound"].get("cites_requirement", [])}
                self.assertIn("req:FR-001", cited)
                ci = g.changed_impact(base="HEAD~1")
                self.assertTrue(ci["found"])
                self.assertIn("docs/valid_alongside.md", ci["changed_files"])
                self.assertIn("docs/nonutf8_%FE.md", ci["changed_files"])
                self.assertIn(key_fe, ci["changed_files"])
                self.assertIn(key_ff, ci["changed_files"])
                self.assertNotIn("\ufffd", "".join(ci["changed_files"]))
                self.assertIn(f"file:{key_fe}", ci["impact"]["seeds"])
                self.assertIn(key_fe, ci["impact"]["affected_files"])

            if native_non_utf8:
                fd = os.open(raw_path, os.O_WRONLY | os.O_TRUNC)
                os.write(fd, b"# Non-UTF-8 doc edited\nMentions FR-001 and NFR-001.\n")
                os.close(fd)
            else:
                backing.write_text("# Non-UTF-8 doc edited\nMentions FR-001 and NFR-001.\n", encoding="utf-8")

            res2 = CG.ensure_fresh(self.root, self.db)
            self.assertEqual(res2["action"], "rebuilt")
            self.assertNotEqual(res2["meta"]["files_fingerprint"], fp1)
            with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
                ins2 = g.inspect(f"file:{key_fe}")
                self.assertTrue(ins2["found"])
                cited2 = {e["id"] for e in ins2["outbound"].get("cites_requirement", [])}
                self.assertIn("req:NFR-001", cited2)
                imp_only = g.impact([key_fe], depth=1)
                self.assertTrue(imp_only["found"])
                self.assertIn(key_fe, imp_only["affected_files"])

    def test_limited_neighbors_returns_no_dangling_edges(self):
        # L3: Every edge returned by neighbors(limit=2) must connect two returned nodes.
        CG.ensure_fresh(self.root, self.db)
        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            res = g.neighbors("op:claim_next_task", depth=2, limit=2)
            self.assertTrue(res["found"])
            self.assertEqual(len(res["nodes"]), 2)
            node_ids = {n["id"] for n in res["nodes"]}
            self.assertGreater(len(res["edges"]), 0)
            for edge in res["edges"]:
                self.assertIn(edge["src"], node_ids)
                self.assertIn(edge["dst"], node_ids)

    def test_grandparent_symlink_rejected_and_corrupt_default_cache_recovers_on_force(self):
        # B2: Grandparent symlink must be rejected even when nearest existing ancestor is a real dir.
        with tempfile.TemporaryDirectory() as outer_tmp:
            outer = Path(outer_tmp)
            real_target = outer / "real_target"
            (real_target / "real_sub").mkdir(parents=True)
            link_dir = outer / "evil_link"
            os.symlink(real_target, link_dir)
            with self.assertRaises(ValueError):
                CG.ensure_fresh(self.root, link_dir / "real_sub" / "new_sub" / "graph.sqlite")

        # B2 (macOS): /tmp -> private/tmp OS root alias must not be falsely rejected.
        if sys.platform == "darwin":
            with tempfile.TemporaryDirectory(prefix="leverage_cg_alias_", dir="/tmp") as mac_tmp_dir:
                mac_tmp_db = Path(mac_tmp_dir) / "db.sqlite"
                mac_dotdot_db = Path("/private/../tmp") / Path(mac_tmp_dir).name / "db_alias.sqlite"
                res = CG.ensure_fresh(self.root, mac_tmp_db, force=True)
                self.assertEqual(res["action"], "rebuilt")
                res_alias = CG.ensure_fresh(self.root, mac_dotdot_db, force=True)
                self.assertEqual(res_alias["action"], "rebuilt")

        # B3: Corrupt/truncated SQLite-header default cache is NEVER silently deleted, renamed,
        # or quarantined (even under `build --force`); it is refused with CorruptDatabaseError
        # instructing manual removal, preserving the file intact. 0-byte files, arbitrary user
        # files, and foreign SQLite DBs remain strictly refused as well.
        self.db.parent.mkdir(parents=True, exist_ok=True)
        trunc_bytes = b"SQLite format 3\x00" + b"\x00" * 40
        self.db.write_bytes(trunc_bytes)
        with self.assertRaises(CG.CorruptDatabaseError) as cor_ctx:
            CG.ensure_fresh(self.root, self.db)
        self.assertIn(str(self.db), str(cor_ctx.exception))
        self.assertIn("manually", str(cor_ctx.exception).lower())
        with self.assertRaises(CG.CorruptDatabaseError) as cor_force_ctx:
            CG.ensure_fresh(self.root, self.db, force=True)
        self.assertIn(str(self.db), str(cor_force_ctx.exception))
        self.assertIn("manually", str(cor_force_ctx.exception).lower())
        self.assertEqual(self.db.read_bytes(), trunc_bytes)
        self.db.unlink(missing_ok=True)

        # 0-byte file at default cache (even with stale .lock and --force) MUST be refused (H1)
        for suf in ("", "-wal", "-shm", "-journal"):
            Path(str(self.db) + suf).unlink(missing_ok=True)
        self.db.write_bytes(b"")
        with self.assertRaises(ValueError):
            CG.ensure_fresh(self.root, self.db)
        with self.assertRaises(ValueError):
            CG.ensure_fresh(self.root, self.db, force=True)
        with self.assertRaises(ValueError):
            CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False)
        self.assertEqual(self.db.read_bytes(), b"")

        # Non-SQLite file must still be refused even under --force, WITHOUT telling user to delete it
        self.db.write_text("not a sqlite database", encoding="utf-8")
        with self.assertRaises(CG.ForeignDatabaseError) as non_sql_ctx:
            CG.ensure_fresh(self.root, self.db, force=True)
        self.assertIn("--db", str(non_sql_ctx.exception))
        self.assertIn("preserve", str(non_sql_ctx.exception).lower())
        self.assertNotIn(f"remove {self.db}", str(non_sql_ctx.exception))
        self.db.unlink(missing_ok=True)

        # Damaged `edges` data page in an otherwise readable code-graph DB MUST be caught
        # by inspection (even under refresh=False) and by live rebuild with CorruptDatabaseError
        # naming the path, never silently accepted as `skipped` or leaking raw sqlite3 errors.
        CG.ensure_fresh(self.root, self.db, force=True)
        c_loc = sqlite3.connect(str(self.db))
        try:
            c_loc.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            c_loc.execute("PRAGMA journal_mode = DELETE")
            page_size = c_loc.execute("PRAGMA page_size").fetchone()[0]
            edges_root = c_loc.execute(
                "SELECT rootpage FROM sqlite_master WHERE type='table' AND name='edges'"
            ).fetchone()[0]
        finally:
            c_loc.close()
        raw_db = bytearray(self.db.read_bytes())
        page_off = (edges_root - 1) * page_size
        self.assertLess(page_off + page_size, len(raw_db) + 1)
        raw_db[page_off : page_off + 64] = b"\xff" * 64
        self.db.write_bytes(raw_db)
        with self.assertRaises(CG.CorruptDatabaseError) as dmg_ro_ctx:
            CG.ensure_fresh(self.root, self.db, refresh=False)
        self.assertIn(str(self.db), str(dmg_ro_ctx.exception))
        self.assertIn("manually", str(dmg_ro_ctx.exception).lower())
        with self.assertRaises(CG.CorruptDatabaseError) as dmg_force_ctx:
            CG.ensure_fresh(self.root, self.db, force=True)
        self.assertIn(str(self.db), str(dmg_force_ctx.exception))
        self.assertIn("manually", str(dmg_force_ctx.exception).lower())
        # Also verify live rebuild translates mid-write SQLITE_CORRUPT (specifically inside
        # `_db_has_current_schema` during live write, AFTER initial inspection passes) into
        # CorruptDatabaseError without dropping tables, preserves non-corruption operational
        # errors like SQLITE_FULL/SQLITE_IOERR with numeric sqlite_errorcode (never ForeignDatabaseError),
        # propagates SQLITE_FULL during FTS5 creation, and closes open_db connections on setup failure.
        for suf in ("", "-wal", "-shm", "-journal"):
            Path(str(self.db) + suf).unlink(missing_ok=True)
        CG.ensure_fresh(self.root, self.db, force=True)
        c_chk = CG.open_db(self.db)
        try:
            nodes_before = c_chk.execute("SELECT COUNT(*) FROM nodes").fetchone()[0]
        finally:
            c_chk.close()
        corrupt_write_err = sqlite3.DatabaseError("database disk image is malformed")
        corrupt_write_err.sqlite_errorcode = 11
        orig_has_schema = CG._db_has_current_schema
        schema_calls = [0]

        def fail_live_schema_probe(conn, **kwargs):
            schema_calls[0] += 1
            # Calls 1..2 are fast-path and LOCK_EX inspections; call 3 is inside live writer.
            if conn.in_transaction:
                raise corrupt_write_err
            return orig_has_schema(conn, **kwargs)

        with unittest.mock.patch.object(CG, "_db_has_current_schema", side_effect=fail_live_schema_probe):
            with self.assertRaises(CG.CorruptDatabaseError) as schema_cor_ctx:
                CG.ensure_fresh(self.root, self.db, force=True)
        self.assertGreaterEqual(schema_calls[0], 2)
        self.assertIn(str(self.db), str(schema_cor_ctx.exception))
        self.assertIn("manually", str(schema_cor_ctx.exception).lower())
        # Previous graph tables and rows MUST survive intact (no DROP TABLE executed).
        c_after = CG.open_db(self.db)
        try:
            self.assertEqual(c_after.execute("SELECT COUNT(*) FROM nodes").fetchone()[0], nodes_before)
        finally:
            c_after.close()
        # Verify `_db_has_current_schema` itself does NOT swallow sqlite3.DatabaseError.
        class _CorruptProbeConn:
            def execute(self, sql, *args, **kwargs):
                raise corrupt_write_err
        with self.assertRaises(sqlite3.DatabaseError):
            CG._db_has_current_schema(_CorruptProbeConn())
        # Verify SQLITE_FULL during live write stays OperationalError with numeric code 13.
        disk_full_err = sqlite3.OperationalError("database or disk is full")
        disk_full_err.sqlite_errorcode = 13
        with unittest.mock.patch.object(CG, "_write_graph_in_transaction", side_effect=disk_full_err):
            with self.assertRaises(sqlite3.OperationalError) as full_ctx:
                CG.ensure_fresh(self.root, self.db, force=True)
        self.assertNotIsInstance(full_ctx.exception, CG.ForeignDatabaseError)
        self.assertIn(str(self.db), str(full_ctx.exception))
        self.assertEqual(getattr(full_ctx.exception, "sqlite_errorcode", None), 13)
        self.assertIs(full_ctx.exception.__cause__, disk_full_err)
        # Verify SQLITE_IOERR during live ownership recheck stays OperationalError (code 10).
        io_err = sqlite3.OperationalError("disk I/O error")
        io_err.sqlite_errorcode = 10
        orig_verify = CG._verify_open_db_is_code_graph

        def fail_live_verify(conn, db_p, preserve_operational=False):
            if preserve_operational:
                class _IoConn:
                    def execute(self, *a, **kw):
                        raise io_err
                return orig_verify(_IoConn(), db_p, preserve_operational=True)
            return orig_verify(conn, db_p, preserve_operational=preserve_operational)

        with unittest.mock.patch.object(CG, "_verify_open_db_is_code_graph", side_effect=fail_live_verify):
            with self.assertRaises(sqlite3.OperationalError) as io_ctx:
                CG.ensure_fresh(self.root, self.db, force=True)
        self.assertNotIsInstance(io_ctx.exception, CG.ForeignDatabaseError)
        self.assertEqual(getattr(io_ctx.exception, "sqlite_errorcode", None), 10)
        # Verify FTS5 creation does NOT swallow SQLITE_FULL as has_fts=0.
        mem_fts = sqlite3.connect(":memory:", isolation_level=None)
        try:
            class _FtsFullConn:
                def execute(self, sql, *a, **kw):
                    if "USING fts5" in sql:
                        raise disk_full_err
                    return mem_fts.execute(sql, *a, **kw)
                def executemany(self, *a, **kw):
                    return mem_fts.executemany(*a, **kw)
            mem_fts.execute("BEGIN IMMEDIATE")
            with self.assertRaises(sqlite3.OperationalError) as fts_full_ctx:
                CG._write_graph_in_transaction(_FtsFullConn(), {}, [], [], [])
            self.assertIs(fts_full_ctx.exception, disk_full_err)
        finally:
            mem_fts.close()
        # Verify open_db closes connection even if initial sqlite_master probe raises plain DatabaseError.
        closed_on_err = []
        class _BadProbeConn:
            def execute(self, sql, *a, **kw):
                if "sqlite_master" in sql:
                    raise sqlite3.DatabaseError("malformed")
                return self
            def close(self):
                closed_on_err.append(True)
        ok_insp = CG.DbInspection("ok", {"graph_magic": CG.GRAPH_MAGIC}, True, "wal", None, None)
        with (
            unittest.mock.patch.object(CG, "_inspect_existing_db_readonly", return_value=ok_insp),
            unittest.mock.patch.object(CG, "_connect_sqlite", return_value=_BadProbeConn()),
        ):
            with self.assertRaises(sqlite3.DatabaseError):
                CG.open_db(self.db)
        self.assertEqual(closed_on_err, [True])

        # Verify valid has_fts=1 cache remains readable when SQLite lacks FTS5 module,
        # while write-side schema check reports missing capability cleanly.
        class _NoFtsSchemaConn:
            def execute(self, sql, *a, **kw):
                if "sqlite_master" in sql:
                    return [("meta",), ("files",), ("nodes",), ("edges",), ("nodes_fts",)]
                if "PRAGMA table_info(nodes_fts)" in sql:
                    raise sqlite3.OperationalError("no such module: fts5")
                if "PRAGMA table_info(" in sql:
                    tbl = sql.split("(", 1)[1].split(")", 1)[0]
                    return [(i, c) for i, c in enumerate(CG.REQUIRED_TABLE_COLUMNS[tbl])]
                if "has_fts" in sql:
                    return type("_R", (), {"fetchone": lambda s: ("1",)})()
                return []
        self.assertTrue(CG._db_has_current_schema(_NoFtsSchemaConn(), allow_missing_fts_module=True))
        self.assertFalse(CG._db_has_current_schema(_NoFtsSchemaConn(), allow_missing_fts_module=False))

        # Verify GraphBuilder(".") anchors its root at construction time across later os.chdir().
        orig_cwd_gb = os.getcwd()
        with tempfile.TemporaryDirectory() as other_dir:
            try:
                os.chdir(self.root)
                gb_rel = CG.GraphBuilder(".")
                os.chdir(other_dir)
                gb_meta, gb_files, gb_nodes, _ = gb_rel.build_full()
                self.assertGreater(len(gb_files), 0)
                self.assertGreater(len(gb_nodes), 0)
                self.assertEqual(gb_meta["schema_version"], CG.SCHEMA_VERSION)
            finally:
                os.chdir(orig_cwd_gb)
        # Verify _ensure_wal_mode propagates checkpoint disk I/O errors (with committed note & code)
        # while suppressing expected lock/busy contention.
        class _CheckpointConn:
            def __init__(self, ckpt_err):
                self._ckpt_err = ckpt_err
            def execute(self, sql, *a, **kw):
                if sql == "PRAGMA journal_mode":
                    return type("_R", (), {"fetchone": lambda self: ("wal",)})()
                if "wal_checkpoint" in sql:
                    raise self._ckpt_err
                return self
        busy_err = sqlite3.OperationalError("database is locked")
        busy_err.sqlite_errorcode = 5
        CG._ensure_wal_mode(_CheckpointConn(busy_err))
        with self.assertRaises(sqlite3.OperationalError) as ckpt_io_ctx:
            CG._ensure_wal_mode(_CheckpointConn(io_err))
        self.assertEqual(getattr(ckpt_io_ctx.exception, "sqlite_errorcode", None), 10)
        self.assertIn("committed", str(ckpt_io_ctx.exception).lower())

        # Verify write-side PRAGMA integrity_check(1) catches index inconsistencies before mutating.
        orig_verify_ic = CG._verify_write_db_integrity
        seen_ic_sql = []

        class _BadIcConn:
            def execute(self, sql):
                seen_ic_sql.append(sql)
                assert sql.strip().upper() == "PRAGMA INTEGRITY_CHECK(1)", f"Unexpected SQL: {sql!r}"
                return type("_R", (), {"fetchall": lambda s: [("row 1 missing from index idx_nodes_file",)]})()

        with unittest.mock.patch.object(
            CG,
            "_verify_write_db_integrity",
            side_effect=lambda conn, db_p: orig_verify_ic(_BadIcConn(), db_p),
        ):
            with self.assertRaises(CG.CorruptDatabaseError) as ic_ctx:
                CG.ensure_fresh(self.root, self.db, force=True)
        self.assertEqual(seen_ic_sql, ["PRAGMA integrity_check(1)"])
        self.assertIn("integrity_check", str(ic_ctx.exception))
        self.assertIn(str(self.db), str(ic_ctx.exception))

        # Verify SQLITE_READONLY_ROLLBACK (520) with neutral message text triggers rw recovery
        # under lock (or retry_under_lock when allow_rw_fallback=False) rather than ForeignDatabaseError.
        ro_rollback_err = sqlite3.OperationalError("sqlite recovery required")
        ro_rollback_err.sqlite_errorcode = 520
        orig_connect = CG._connect_sqlite
        ro_failed_once = [False]

        def fail_ro_with_hot_journal(db_p, mode, *a, **kw):
            if mode == "ro" and not kw.get("immutable") and not ro_failed_once[0]:
                ro_failed_once[0] = True
                raise ro_rollback_err
            return orig_connect(db_p, mode, *a, **kw)

        with unittest.mock.patch.object(CG, "_connect_sqlite", side_effect=fail_ro_with_hot_journal):
            insp_retry = CG._inspect_existing_db_readonly(self.db, allow_rw_fallback=False)
            self.assertEqual(insp_retry.status, "retry_under_lock")
            ro_failed_once[0] = False
            insp_rec = CG._inspect_existing_db_readonly(self.db, allow_rw_fallback=True)
            self.assertEqual(insp_rec.status, "ok")

        # Real hot rollback-journal tests with genuine SQLite pre-transaction journal pages:
        # (a) valid legacy cache fails closed under LOCK_SH (open_db / refresh=False), and
        #     recovers under LOCK_EX (ensure_fresh refresh=True), genuinely restoring
        #     'before_crash' from the journal (proven by checking 'uncommitted_crash' first);
        # (b) interrupted rebuild that spilled `meta` still recovers via header `LVCG` app_id;
        # (c) partially corrupt cache + hot journal refuses with CorruptDatabaseError and
        #     preserves BOTH DB and `-journal` byte-for-byte untouched on disk;
        # (d) foreign SQLite DB + hot journal is refused by BOTH ensure_fresh AND direct
        #     open_db without ever opening `?mode=rw` or touching `-journal`.
        src_hot = self.root / ".code-graph" / "src_hot.sqlite"
        valid_hot = self.root / ".code-graph" / "valid_hot.sqlite"
        spilled_hot = self.root / ".code-graph" / "spilled_hot.sqlite"
        corrupt_hot = self.root / ".code-graph" / "corrupt_hot.sqlite"
        foreign_hot = self.root / ".code-graph" / "foreign_hot.sqlite"
        try:
            CG.ensure_fresh(self.root, src_hot, force=True)
            # Confirm SQLite header carries PRAGMA application_id = 0x4C564347 (b"LVCG").
            self.assertEqual(src_hot.read_bytes()[68:72], b"LVCG")
            ch = sqlite3.connect(str(src_hot), isolation_level=None)
            try:
                ch.execute("PRAGMA journal_mode = DELETE")
                ch.execute("BEGIN IMMEDIATE")
                ch.execute("INSERT OR REPLACE INTO meta (key, value) VALUES ('hot_sentinel', 'before_crash')")
                ch.execute("COMMIT")
                page_size_h = ch.execute("PRAGMA page_size").fetchone()[0]
                edges_root_h = ch.execute(
                    "SELECT rootpage FROM sqlite_master WHERE type='table' AND name='edges'"
                ).fetchone()[0]
                # Start uncommitted write so SQLite genuinely spills dirty `meta` pages into
                # the main DB file while the hot `-journal` holds the pre-transaction page.
                ch.execute("PRAGMA cache_size = 1")
                ch.execute("PRAGMA cache_spill = 1")
                ch.execute("BEGIN EXCLUSIVE")
                ch.execute("UPDATE meta SET value = 'uncommitted_crash' WHERE key = 'hot_sentinel'")
                ch.executemany(
                    "INSERT INTO nodes (id, kind, name, qualified_name, file, line, end_line, unit, summary, metadata_json) "
                    "VALUES (?, 'symbol', ?, ?, 'pad.py', 1, 1, 'pad', ?, '{}')",
                    [(f"pad:{i}", f"p{i}", f"p{i}", "x" * 4000) for i in range(40)],
                )
                hot_db_bytes = src_hot.read_bytes()
                hot_j_bytes = Path(str(src_hot) + "-journal").read_bytes()
                self.assertGreater(len(hot_j_bytes), 0)
                ch.execute("ROLLBACK")
                # Second fixture: spill an uncommitted DELETE FROM meta (simulating interrupted rebuild).
                ch.execute("BEGIN EXCLUSIVE")
                ch.execute("DELETE FROM meta")
                ch.executemany(
                    "INSERT INTO nodes (id, kind, name, qualified_name, file, line, end_line, unit, summary, metadata_json) "
                    "VALUES (?, 'symbol', ?, ?, 'pad.py', 1, 1, 'pad', ?, '{}')",
                    [(f"pad2:{i}", f"q{i}", f"q{i}", "y" * 4000) for i in range(40)],
                )
                spilled_db_bytes = src_hot.read_bytes()
                spilled_j_bytes = Path(str(src_hot) + "-journal").read_bytes()
                ch.execute("ROLLBACK")
                # Third fixture: legacy cache with NO LVCG application_id (origin/main format)
                # that spilled DELETE FROM meta with a hot journal.
                ch.execute("BEGIN IMMEDIATE")
                ch.execute("PRAGMA application_id = 0")
                ch.execute("COMMIT")
                ch.execute("BEGIN EXCLUSIVE")
                ch.execute("DELETE FROM meta")
                ch.executemany(
                    "INSERT INTO nodes (id, kind, name, qualified_name, file, line, end_line, unit, summary, metadata_json) "
                    "VALUES (?, 'symbol', ?, ?, 'pad.py', 1, 1, 'pad', ?, '{}')",
                    [(f"pad3:{i}", f"r{i}", f"r{i}", "z" * 4000) for i in range(40)],
                )
                legacy_spilled_db_bytes = src_hot.read_bytes()
                legacy_spilled_j_bytes = Path(str(src_hot) + "-journal").read_bytes()
                ch.execute("ROLLBACK")
                # Fourth fixture: legacy cache (application_id == 0) that spilled DROP TABLE
                # during an interrupted schema migration with a hot rollback journal.
                # Use page_size=1024 so sqlite_master spans a spillable leaf page.
                ch.execute("PRAGMA page_size = 1024")
                ch.execute("VACUUM")
                ch.execute("PRAGMA application_id = 0")
                ch.execute("PRAGMA cache_size = 1")
                ch.execute("PRAGMA cache_spill = 1")
                ch.execute("BEGIN EXCLUSIVE")
                ch.execute("DROP TABLE nodes")
                ch.executemany(
                    "INSERT INTO edges (src, dst, kind, discriminator, file, line, metadata_json) "
                    "VALUES (?, ?, 'pad', '', 'pad.py', 1, ?)",
                    [(f"pad_src:{i}", f"pad_dst:{i}", "w" * 2000) for i in range(40)],
                )
                legacy_drop_db_bytes = src_hot.read_bytes()
                legacy_drop_j_bytes = Path(str(src_hot) + "-journal").read_bytes()
                ch.execute("ROLLBACK")
            finally:
                ch.close()

            # (a) Verify captured main file actually holds 'uncommitted_crash' before recovery,
            # create `.lock` so LOCK_SH is genuinely acquired, confirm LOCK_SH callers
            # (open_db / refresh=False) fail closed with hot-journal error without mutating,
            # and confirm public ensure_fresh(..., refresh=True) recovers under LOCK_EX and
            # restores 'before_crash'.
            valid_hot.write_bytes(hot_db_bytes)
            c_imm_chk = sqlite3.connect(CG._sqlite_uri(valid_hot, "ro", immutable=True), uri=True)
            try:
                raw_val = c_imm_chk.execute(
                    "SELECT value FROM meta WHERE key = 'hot_sentinel'"
                ).fetchone()[0]
                self.assertEqual(raw_val, "uncommitted_crash")
            finally:
                c_imm_chk.close()
            Path(str(valid_hot) + "-journal").write_bytes(hot_j_bytes)
            Path(str(valid_hot) + ".lock").write_bytes(b"")
            with self.assertRaises(ValueError) as open_hot_ctx:
                CG.open_db(valid_hot)
            self.assertIn("hot rollback journal", str(open_hot_ctx.exception).lower())
            with self.assertRaises(ValueError) as noref_hot_ctx:
                CG.ensure_fresh(self.root, valid_hot, refresh=False)
            self.assertIn("hot rollback journal", str(noref_hot_ctx.exception).lower())
            self.assertEqual(valid_hot.read_bytes(), hot_db_bytes)
            self.assertEqual(Path(str(valid_hot) + "-journal").read_bytes(), hot_j_bytes)
            # Recover via public ensure_fresh(refresh=True) (upgrades to LOCK_EX) and verify
            # SQLite restored 'before_crash' from the hot journal!
            res_rec_pub = CG.ensure_fresh(self.root, valid_hot, refresh=True)
            self.assertIn(res_rec_pub["action"], ("up_to_date", "rebuilt"))
            c_after_pub = CG.open_db(valid_hot)
            try:
                self.assertEqual(
                    c_after_pub.execute("SELECT value FROM meta WHERE key = 'hot_sentinel'").fetchone()[0],
                    "before_crash",
                )
            finally:
                c_after_pub.close()

            # (b) Spilled uncommitted DELETE FROM meta recovers cleanly via private-copy
            # verification under LOCK_EX — BOTH with header `LVCG` app_id AND for legacy
            # `origin/main` caches without `LVCG` (application_id == 0)!
            for sp_bytes, sp_j_bytes in (
                (spilled_db_bytes, spilled_j_bytes),
                (legacy_spilled_db_bytes, legacy_spilled_j_bytes),
            ):
                for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                    Path(str(spilled_hot) + suf).unlink(missing_ok=True)
                spilled_hot.write_bytes(sp_bytes)
                c_imm_sp = sqlite3.connect(CG._sqlite_uri(spilled_hot, "ro", immutable=True), uri=True)
                try:
                    self.assertEqual(c_imm_sp.execute("SELECT COUNT(*) FROM meta").fetchone()[0], 0)
                finally:
                    c_imm_sp.close()
                Path(str(spilled_hot) + "-journal").write_bytes(sp_j_bytes)
                res_sp = CG.ensure_fresh(self.root, spilled_hot, refresh=True)
                self.assertIn(res_sp["action"], ("up_to_date", "rebuilt"))
                c_sp_after = CG.open_db(spilled_hot)
                try:
                    self.assertEqual(
                        c_sp_after.execute("SELECT value FROM meta WHERE key = 'hot_sentinel'").fetchone()[0],
                        "before_crash",
                    )
                finally:
                    c_sp_after.close()

            # (b2) Legacy cache (application_id == 0) with spilled DROP TABLE nodes + hot journal
            # under an existing `.lock` defers from LOCK_SH to LOCK_EX private-copy recovery cleanly!
            for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                Path(str(spilled_hot) + suf).unlink(missing_ok=True)
            spilled_hot.write_bytes(legacy_drop_db_bytes)
            c_imm_drop = sqlite3.connect(CG._sqlite_uri(spilled_hot, "ro", immutable=True), uri=True)
            try:
                drop_tbls = {
                    r[0]
                    for r in c_imm_drop.execute(
                        "SELECT name FROM sqlite_master WHERE type = 'table'"
                    ).fetchall()
                }
                self.assertNotIn("nodes", drop_tbls)
            finally:
                c_imm_drop.close()
            Path(str(spilled_hot) + "-journal").write_bytes(legacy_drop_j_bytes)
            Path(str(spilled_hot) + ".lock").write_bytes(b"")
            res_drop = CG.ensure_fresh(self.root, spilled_hot, refresh=True)
            self.assertIn(res_drop["action"], ("up_to_date", "rebuilt"))
            c_drop_after = CG.open_db(spilled_hot)
            try:
                self.assertEqual(
                    c_drop_after.execute("SELECT value FROM meta WHERE key = 'hot_sentinel'").fetchone()[0],
                    "before_crash",
                )
            finally:
                c_drop_after.close()

            # (c) Partially corrupt cache (valid meta, corrupted edges page) + hot journal
            # MUST NOT mutate DB or journal on disk.
            bad_hot_bytes = bytearray(hot_db_bytes)
            ep_off = (edges_root_h - 1) * page_size_h
            bad_hot_bytes[ep_off : ep_off + 64] = b"\xff" * 64
            bad_hot_bytes = bytes(bad_hot_bytes)
            corrupt_hot.write_bytes(bad_hot_bytes)
            Path(str(corrupt_hot) + "-journal").write_bytes(hot_j_bytes)
            with self.assertRaises(CG.CorruptDatabaseError):
                CG.ensure_fresh(self.root, corrupt_hot, force=True)
            self.assertEqual(corrupt_hot.read_bytes(), bad_hot_bytes)
            self.assertEqual(Path(str(corrupt_hot) + "-journal").read_bytes(), hot_j_bytes)
            with self.assertRaises(ValueError):
                CG.open_db(corrupt_hot)
            self.assertEqual(corrupt_hot.read_bytes(), bad_hot_bytes)
            self.assertEqual(Path(str(corrupt_hot) + "-journal").read_bytes(), hot_j_bytes)

            # (d) Foreign SQLite DB + hot journal never opens `?mode=rw` via ensure_fresh or open_db.
            cf = sqlite3.connect(str(foreign_hot))
            cf.execute("CREATE TABLE other(id INTEGER PRIMARY KEY)")
            cf.commit()
            cf.close()
            f_journal = Path(str(foreign_hot) + "-journal")
            f_journal.write_bytes(hot_j_bytes)
            rw_calls_on_foreign = []

            def spy_connect_foreign(db_p, mode, *a, **kw):
                if mode == "rw" and str(foreign_hot.name) in str(db_p):
                    rw_calls_on_foreign.append((db_p, mode))
                return orig_connect(db_p, mode, *a, **kw)

            with unittest.mock.patch.object(CG, "_connect_sqlite", side_effect=spy_connect_foreign):
                with self.assertRaises(CG.ForeignDatabaseError):
                    CG.ensure_fresh(self.root, foreign_hot, force=True)
                with self.assertRaises(CG.ForeignDatabaseError):
                    CG.open_db(foreign_hot)
            self.assertEqual(rw_calls_on_foreign, [])
            self.assertEqual(f_journal.read_bytes(), hot_j_bytes)

            # (e) Crashed WAL (non-empty `-wal`, no `-shm`) and SQLITE_READONLY_RECOVERY
            # MUST NOT run WAL recovery or open `?mode=rw` under LOCK_SH in open_db() or
            # ensure_fresh(..., refresh=False), and recover cleanly under LOCK_EX on refresh=True.
            crashed_wal = self.root / ".code-graph" / "crashed-wal-recovery.sqlite"
            src_wal = self.root / ".code-graph" / "src-wal-recovery.sqlite"
            try:
                CG.ensure_fresh(self.root, src_wal, force=True)
                cw = sqlite3.connect(str(src_wal), isolation_level=None)
                try:
                    cw.execute("PRAGMA wal_autocheckpoint = 0")
                    wal_page_size = cw.execute("PRAGMA page_size").fetchone()[0]
                    meta_root_wal = cw.execute(
                        "SELECT rootpage FROM sqlite_master WHERE type='table' AND name='meta'"
                    ).fetchone()[0]
                    cw.execute("BEGIN IMMEDIATE")
                    cw.execute("INSERT OR REPLACE INTO meta (key, value) VALUES ('wal_sentinel', 'in_wal_only')")
                    cw.execute("COMMIT")
                    wal_db_bytes = src_wal.read_bytes()
                    wal_side_bytes = Path(str(src_wal) + "-wal").read_bytes()
                    wal_shm_bytes = Path(str(src_wal) + "-shm").read_bytes()
                    self.assertGreater(len(wal_side_bytes), 0)
                    self.assertGreater(len(wal_shm_bytes), 0)
                finally:
                    cw.close()
                # Test BOTH missing `-shm` AND stale non-empty `-shm` alongside non-empty `-wal`:
                # (1) Under LOCK_SH (`allow_rw_fallback=False`), `_inspect_existing_db_readonly`
                #     MUST return `retry_under_lock` (`wal_recovery`) WITHOUT opening SQLite!
                # (2) In a writable directory, `open_db()` and `ensure_fresh(..., refresh=False)`
                #     upgrade to LOCK_EX, run private-copy `(db, -wal)` verification, and succeed cleanly.
                for stale_shm_bytes in (None, b"\x00" * 32768):
                    for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                        Path(str(crashed_wal) + suf).unlink(missing_ok=True)
                    crashed_wal.write_bytes(wal_db_bytes)
                    Path(str(crashed_wal) + "-wal").write_bytes(wal_side_bytes)
                    if stale_shm_bytes is not None:
                        Path(str(crashed_wal) + "-shm").write_bytes(stale_shm_bytes)
                    Path(str(crashed_wal) + ".lock").write_bytes(b"")
                    sh_connect_calls = []

                    def spy_sh_connect(db_p, mode, *a, **kw):
                        if str(crashed_wal.name) in str(db_p):
                            sh_connect_calls.append((db_p, mode, kw.get("immutable", False)))
                        return orig_connect(db_p, mode, *a, **kw)

                    with unittest.mock.patch.object(CG, "_connect_sqlite", side_effect=spy_sh_connect):
                        insp_sh = CG._inspect_existing_db_readonly(crashed_wal, allow_rw_fallback=False)
                    self.assertEqual(insp_sh.status, "retry_under_lock")
                    self.assertEqual(insp_sh.journal_mode, "wal_recovery")
                    self.assertEqual(sh_connect_calls, [])
                    if stale_shm_bytes is None:
                        self.assertFalse(Path(str(crashed_wal) + "-shm").exists())

                    # Writable directory: open_db() and ensure_fresh(refresh=False) upgrade to LOCK_EX cleanly.
                    res_nr_wal = CG.ensure_fresh(self.root, crashed_wal, refresh=False)
                    self.assertEqual(res_nr_wal["action"], "skipped")
                    c_open_wal = CG.open_db(crashed_wal)
                    try:
                        self.assertEqual(
                            c_open_wal.execute("SELECT value FROM meta WHERE key = 'wal_sentinel'").fetchone()[0],
                            "in_wal_only",
                        )
                    finally:
                        c_open_wal.close()

                # Read-only directory: `open_db()` and `ensure_fresh(..., refresh=False)` MUST fail
                # closed cleanly when LOCK_EX cannot be acquired for WAL recovery.
                ro_wal_dir = self.root / ".code-graph" / "ro-wal-dir"
                ro_wal_dir.mkdir(parents=True, exist_ok=True)
                ro_wal_db = ro_wal_dir / "ro-crashed.sqlite"
                try:
                    ro_wal_db.write_bytes(wal_db_bytes)
                    Path(str(ro_wal_db) + "-wal").write_bytes(wal_side_bytes)
                    os.chmod(ro_wal_dir, 0o555)
                    if os.geteuid() != 0:
                        with self.assertRaises(ValueError) as ro_open_ctx:
                            CG.open_db(ro_wal_db)
                        self.assertIn("wal recovery", str(ro_open_ctx.exception).lower())
                        with self.assertRaises(ValueError) as ro_nr_ctx:
                            CG.ensure_fresh(self.root, ro_wal_db, refresh=False)
                        self.assertIn("wal recovery", str(ro_nr_ctx.exception).lower())
                        self.assertFalse(Path(str(ro_wal_db) + "-shm").exists())
                finally:
                    os.chmod(ro_wal_dir, 0o755)
                    for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                        Path(str(ro_wal_db) + suf).unlink(missing_ok=True)
                    ro_wal_dir.rmdir()

                # Read-only media with a non-empty read-only `-shm` alongside DB + `-wal`:
                # `ensure_fresh(..., refresh=False)`, `open_db()`, and `CodeGraphQuery(..., refresh=False)`
                # MUST succeed strictly read-only without disk writes; if `-shm` is writable (`0o644`)
                # in a `0o555` dir, they MUST still fail closed to avoid uncoordinated writes.
                ro_healthy_dir = self.root / ".code-graph" / "ro-healthy-wal-dir"
                ro_healthy_dir.mkdir(parents=True, exist_ok=True)
                ro_healthy_db = ro_healthy_dir / "ro-healthy.sqlite"
                try:
                    ro_healthy_db.write_bytes(wal_db_bytes)
                    Path(str(ro_healthy_db) + "-wal").write_bytes(wal_side_bytes)
                    Path(str(ro_healthy_db) + "-shm").write_bytes(wal_shm_bytes)
                    for suf in ("", "-wal", "-shm"):
                        os.chmod(str(ro_healthy_db) + suf, 0o444)
                    os.chmod(ro_healthy_dir, 0o555)
                    if os.geteuid() != 0:
                        res_ro_healthy = CG.ensure_fresh(self.root, ro_healthy_db, refresh=False)
                        self.assertEqual(res_ro_healthy["action"], "skipped")
                        c_ro_healthy = CG.open_db(ro_healthy_db)
                        try:
                            self.assertEqual(
                                c_ro_healthy.execute(
                                    "SELECT value FROM meta WHERE key = 'wal_sentinel'"
                                ).fetchone()[0],
                                "in_wal_only",
                            )
                        finally:
                            c_ro_healthy.close()
                        with CG.CodeGraphQuery(self.root, db_path=ro_healthy_db, refresh=False) as g_ro_wal:
                            self.assertEqual(
                                g_ro_wal.conn.execute(
                                    "SELECT value FROM meta WHERE key = 'wal_sentinel'"
                                ).fetchone()[0],
                                "in_wal_only",
                            )
                        # Default `refresh=True` (CLI / MCP) MUST also succeed on read-only media
                        # when HEAD + tracked-file fingerprint match, and raise PermissionError if stale.
                        res_ro_rf = CG.ensure_fresh(self.root, ro_healthy_db, refresh=True)
                        self.assertEqual(res_ro_rf["action"], "up_to_date")
                        with CG.CodeGraphQuery(self.root, db_path=ro_healthy_db, refresh=True) as g_ro_rf:
                            self.assertEqual(
                                g_ro_rf.conn.execute(
                                    "SELECT value FROM meta WHERE key = 'wal_sentinel'"
                                ).fetchone()[0],
                                "in_wal_only",
                            )
                        stale_probe_file = self.root / "docs" / "PRD.md"
                        orig_probe_bytes = stale_probe_file.read_bytes()
                        try:
                            stale_probe_file.write_bytes(orig_probe_bytes + b"\n<!-- stale-check -->\n")
                            with self.assertRaises(PermissionError):
                                CG.ensure_fresh(self.root, ro_healthy_db, refresh=True)
                            # CLI `status --json` must catch PermissionError cleanly without traceback.
                            cli_ro_buf = io.StringIO()
                            with contextlib.redirect_stdout(cli_ro_buf):
                                rc_ro_stale = CG.main(
                                    ["status", "--root", str(self.root), "--db", str(ro_healthy_db), "--json"]
                                )
                            self.assertEqual(rc_ro_stale, 1)
                            cli_ro_data = json.loads(cli_ro_buf.getvalue())
                            self.assertFalse(cli_ro_data["found"])
                            self.assertTrue(cli_ro_data.get("error"))
                        finally:
                            stale_probe_file.write_bytes(orig_probe_bytes)
                        # Fresh read-only WAL cache with an existing owner-writable `0o600` `.lock`
                        # (so `LOCK_EX` succeeds!) MUST still return `up_to_date` and serve queries
                        # without failing on checkpointing.
                        os.chmod(ro_healthy_dir, 0o755)
                        ro_wlock_path = ro_healthy_dir / CG._lock_file_name(ro_healthy_db.name)
                        ro_wlock_path.write_bytes(b"")
                        os.chmod(ro_wlock_path, 0o600)
                        os.chmod(ro_healthy_dir, 0o555)
                        res_ro_wlock = CG.ensure_fresh(self.root, ro_healthy_db, refresh=True)
                        self.assertEqual(res_ro_wlock["action"], "up_to_date")
                        with CG.CodeGraphQuery(self.root, db_path=ro_healthy_db, refresh=True) as g_ro_wlock:
                            self.assertEqual(
                                g_ro_wlock.conn.execute(
                                    "SELECT value FROM meta WHERE key = 'wal_sentinel'"
                                ).fetchone()[0],
                                "in_wal_only",
                            )
                        # Stale read-only cache WITH a writable `0o600` `.lock` raises sqlite3.OperationalError
                        # in the library, and CLI `status --json` must catch it cleanly without traceback.
                        try:
                            stale_probe_file.write_bytes(orig_probe_bytes + b"\n<!-- stale-wlock -->\n")
                            with self.assertRaises(sqlite3.OperationalError):
                                CG.ensure_fresh(self.root, ro_healthy_db, refresh=True)
                            cli_wlock_buf = io.StringIO()
                            with contextlib.redirect_stdout(cli_wlock_buf):
                                rc_wlock_stale = CG.main(
                                    ["status", "--root", str(self.root), "--db", str(ro_healthy_db), "--json"]
                                )
                            self.assertEqual(rc_wlock_stale, 1)
                            cli_wlock_data = json.loads(cli_wlock_buf.getvalue())
                            self.assertFalse(cli_wlock_data["found"])
                            self.assertTrue(cli_wlock_data.get("error"))
                        finally:
                            stale_probe_file.write_bytes(orig_probe_bytes)
                        os.chmod(ro_healthy_dir, 0o755)
                        ro_wlock_path.unlink(missing_ok=True)
                        os.chmod(ro_healthy_dir, 0o555)
                        # Writable `-shm` (`0o644`) in a `0o555` dir must still fail closed.
                        os.chmod(ro_healthy_dir, 0o755)
                        os.chmod(str(ro_healthy_db) + "-shm", 0o644)
                        os.chmod(ro_healthy_dir, 0o555)
                        with self.assertRaises(ValueError) as rw_shm_open_ctx:
                            CG.open_db(ro_healthy_db)
                        self.assertIn("wal recovery", str(rw_shm_open_ctx.exception).lower())
                        with self.assertRaises(ValueError) as rw_shm_nr_ctx:
                            CG.ensure_fresh(self.root, ro_healthy_db, refresh=False)
                        self.assertIn("wal recovery", str(rw_shm_nr_ctx.exception).lower())
                finally:
                    os.chmod(ro_healthy_dir, 0o755)
                    for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                        p = Path(str(ro_healthy_db) + suf)
                        if p.exists():
                            os.chmod(p, 0o644)
                            p.unlink(missing_ok=True)
                    ro_healthy_dir.rmdir()

                # Interrupted checkpoint: main DB's `meta` root page fails `quick_check(1)` alone
                # while DB + `-wal` (which carries the valid committed replacement page) is valid!
                # LOCK_SH must NOT falsely raise CorruptDatabaseError; ensure_fresh(refresh=True)
                # must defer to LOCK_EX, verify via private copy, and recover cleanly!
                for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                    Path(str(crashed_wal) + suf).unlink(missing_ok=True)
                damaged_main = bytearray(wal_db_bytes)
                m_off = (meta_root_wal - 1) * wal_page_size
                damaged_main[m_off : m_off + 64] = b"\xff" * 64
                crashed_wal.write_bytes(bytes(damaged_main))
                c_imm_ckpt = sqlite3.connect(CG._sqlite_uri(crashed_wal, "ro", immutable=True), uri=True)
                try:
                    try:
                        imm_qc_res = c_imm_ckpt.execute("PRAGMA quick_check(1)").fetchone()[0]
                    except sqlite3.DatabaseError:
                        imm_qc_res = "corrupt"
                    self.assertNotEqual(str(imm_qc_res).lower(), "ok")
                finally:
                    c_imm_ckpt.close()
                Path(str(crashed_wal) + "-wal").write_bytes(wal_side_bytes)
                Path(str(crashed_wal) + ".lock").write_bytes(b"")
                res_wal_rec = CG.ensure_fresh(self.root, crashed_wal, refresh=True)
                self.assertIn(res_wal_rec["action"], ("up_to_date", "rebuilt"))
                c_wal_after = CG.open_db(crashed_wal)
                try:
                    self.assertEqual(
                        c_wal_after.execute("SELECT value FROM meta WHERE key = 'wal_sentinel'").fetchone()[0],
                        "in_wal_only",
                    )
                finally:
                    c_wal_after.close()

                # Foreign WAL-only database (empty main file + foreign table committed only in `-wal`)
                # MUST be rejected via private-copy verification WITHOUT opening the real DB writable
                # or checkpointing/modifying its main file or `-wal`.
                foreign_wal_src = self.root / ".code-graph" / "foreign-wal-src.sqlite"
                foreign_wal = self.root / ".code-graph" / "foreign-wal-only.sqlite"
                try:
                    cfw = sqlite3.connect(str(foreign_wal_src), isolation_level=None)
                    try:
                        cfw.execute("PRAGMA journal_mode = WAL")
                        cfw.execute("PRAGMA wal_autocheckpoint = 0")
                        cfw.execute("CREATE TABLE foreign_only(id INTEGER PRIMARY KEY)")
                        cfw.execute("INSERT INTO foreign_only VALUES (42)")
                        fw_main_bytes = foreign_wal_src.read_bytes()
                        fw_wal_bytes = Path(str(foreign_wal_src) + "-wal").read_bytes()
                        self.assertGreater(len(fw_wal_bytes), 0)
                    finally:
                        cfw.close()
                    foreign_wal.write_bytes(fw_main_bytes)
                    Path(str(foreign_wal) + "-wal").write_bytes(fw_wal_bytes)
                    fw_connect_calls = []

                    def spy_fw_connect(db_p, mode, *a, **kw):
                        if str(foreign_wal.name) in str(db_p):
                            fw_connect_calls.append((db_p, mode))
                        return orig_connect(db_p, mode, *a, **kw)

                    with unittest.mock.patch.object(CG, "_connect_sqlite", side_effect=spy_fw_connect):
                        with self.assertRaises(CG.ForeignDatabaseError):
                            CG.open_db(foreign_wal)
                        with self.assertRaises(CG.ForeignDatabaseError):
                            CG.ensure_fresh(self.root, foreign_wal, force=True)
                    self.assertEqual(fw_connect_calls, [])
                    self.assertEqual(foreign_wal.read_bytes(), fw_main_bytes)
                    self.assertEqual(Path(str(foreign_wal) + "-wal").read_bytes(), fw_wal_bytes)
                finally:
                    for p_fw in (foreign_wal_src, foreign_wal):
                        for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                            Path(str(p_fw) + suf).unlink(missing_ok=True)

                # Concurrent reader #1 holding an active read snapshot across a rebuild blocks
                # `wal_checkpoint(TRUNCATE)` leaving `-wal` nonempty; reader #2 (`CodeGraphQuery`
                # and `open_db`) MUST still succeed cleanly, AND repeated shared-lock WAL checks
                # while reader #1 is open MUST NOT park extra file descriptors!
                conc_wal_db = self.root / ".code-graph" / "conc-snapshot-wal.sqlite"
                try:
                    CG.ensure_fresh(self.root, conc_wal_db, force=True)
                    with CG.CodeGraphQuery(self.root, db_path=conc_wal_db, refresh=False) as g_r1:
                        g_r1.conn.execute("BEGIN DEFERRED")
                        self.assertGreater(g_r1.conn.execute("SELECT COUNT(*) FROM nodes").fetchone()[0], 0)
                        try:
                            CG.ensure_fresh(self.root, conc_wal_db, force=True)
                            wal_p = Path(str(conc_wal_db) + "-wal")
                            self.assertTrue(wal_p.exists() and wal_p.stat().st_size > 0)
                            # Repeated shared-lock probes must NOT leak/park fds while g_r1 is open!
                            with CG._SQLITE_REGISTRY_LOCK:
                                parked_before = sum(len(v) for v in CG._DEFERRED_CLOSE_FDS.values())
                            for _ in range(5):
                                insp_rep = CG._inspect_existing_db_readonly(conc_wal_db, allow_rw_fallback=False)
                                self.assertEqual(insp_rep.status, "retry_under_lock")
                                self.assertEqual(insp_rep.journal_mode, "wal_recovery")
                            with CG._SQLITE_REGISTRY_LOCK:
                                parked_after = sum(len(v) for v in CG._DEFERRED_CLOSE_FDS.values())
                            self.assertEqual(parked_after, parked_before)
                            # Reader #2 (both CodeGraphQuery with refresh=True and direct open_db) succeeds!
                            with CG.CodeGraphQuery(self.root, db_path=conc_wal_db, refresh=True) as g_r2:
                                self.assertGreater(g_r2.conn.execute("SELECT COUNT(*) FROM nodes").fetchone()[0], 0)
                            c_r2 = CG.open_db(conc_wal_db)
                            try:
                                self.assertGreater(c_r2.execute("SELECT COUNT(*) FROM nodes").fetchone()[0], 0)
                            finally:
                                c_r2.close()
                        finally:
                            if g_r1.conn.in_transaction:
                                g_r1.conn.execute("ROLLBACK")
                    # An unverified open connection holding the same inode MUST NOT cause
                    # `_is_verified_open_db_inode()` to return True once verified connections close!
                    conc_st = os.stat(conc_wal_db)
                    conc_ino = (conc_st.st_dev, conc_st.st_ino)
                    self.assertFalse(CG._is_verified_open_db_inode(conc_ino))
                    c_unver = CG._connect_sqlite(str(conc_wal_db), "ro")
                    try:
                        self.assertFalse(CG._is_verified_open_db_inode(conc_ino))
                    finally:
                        c_unver.close()

                    # If another process checkpoints and removes `-wal` between copying the
                    # main DB and opening `-wal`, inspection MUST retry cleanly under LOCK_EX
                    # and preserve the checkpointed WAL-only sentinel.
                    vanish_wal = self.root / ".code-graph" / "vanish-wal.sqlite"
                    try:
                        vanish_wal.write_bytes(wal_db_bytes)
                        Path(str(vanish_wal) + "-wal").write_bytes(wal_side_bytes)
                        orig_stream = CG._stream_pinned_file_to_path
                        checkpointed_once = [False]

                        def spy_stream_vanish(dfd, name, dest_path, expected_inode=None):
                            if name == vanish_wal.name + "-wal" and not checkpointed_once[0]:
                                checkpointed_once[0] = True
                                ck = sqlite3.connect(str(vanish_wal), isolation_level=None)
                                try:
                                    ck.execute("SELECT 1 FROM sqlite_master").fetchall()
                                    ck.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchall()
                                finally:
                                    ck.close()
                                # Remove the truncated 0-byte `-wal` (modeling final-connection unlink).
                                Path(str(vanish_wal) + "-wal").unlink(missing_ok=True)
                                self.assertFalse(Path(str(vanish_wal) + "-wal").exists())
                            return orig_stream(dfd, name, dest_path, expected_inode=expected_inode)

                        with unittest.mock.patch.object(CG, "_stream_pinned_file_to_path", side_effect=spy_stream_vanish):
                            c_van = CG.open_db(vanish_wal)
                        try:
                            self.assertTrue(checkpointed_once[0])
                            self.assertEqual(
                                c_van.execute("SELECT value FROM meta WHERE key = 'wal_sentinel'").fetchone()[0],
                                "in_wal_only",
                            )
                        finally:
                            c_van.close()
                    finally:
                        for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                            Path(str(vanish_wal) + suf).unlink(missing_ok=True)

                    # Direct `open_db()` MUST report a durable `.publishing` marker (with manual
                    # remediation instructions, including the staged file path when recorded in
                    # `state.json` and still present on disk) even when the DB leaf itself is absent.
                    pending_only_db = self.root / ".code-graph" / "pending-only-absent.sqlite"
                    pending_only_dir = pending_only_db.parent / CG._pending_publication_name(pending_only_db.name)
                    pending_stage_dir = pending_only_db.parent / ".cg-stage-diagtest"
                    pending_only_dir.mkdir(parents=True, exist_ok=True)
                    pending_stage_dir.mkdir(parents=True, exist_ok=True)
                    (pending_stage_dir / "stage.sqlite").write_bytes(b"")
                    (pending_only_dir / "state.json").write_text(
                        json.dumps({"db": str(pending_only_db), "stage_rel": ".cg-stage-diagtest/stage.sqlite"}),
                        encoding="utf-8",
                    )
                    try:
                        with self.assertRaises(ValueError) as pend_ctx:
                            CG.open_db(pending_only_db)
                        self.assertIn("publication marker", str(pend_ctx.exception).lower())
                        self.assertIn("stage=", str(pend_ctx.exception))
                        self.assertIn(".cg-stage-diagtest/stage.sqlite", str(pend_ctx.exception))
                        # If `stage.sqlite` was already unlinked and only the staging directory
                        # remains, report `stage_dir=` instead of a nonexistent file path.
                        (pending_stage_dir / "stage.sqlite").unlink()
                        with self.assertRaises(ValueError) as pend_dir_ctx:
                            CG.open_db(pending_only_db)
                        self.assertIn("stage_dir=", str(pend_dir_ctx.exception))
                        self.assertNotIn("stage.sqlite", str(pend_dir_ctx.exception))
                    finally:
                        (pending_only_dir / "state.json").unlink(missing_ok=True)
                        (pending_stage_dir / "stage.sqlite").unlink(missing_ok=True)
                        pending_stage_dir.rmdir()
                        pending_only_dir.rmdir()

                    # If `.lock` is absent on the reader's unlocked check and a cooperative
                    # first-build publisher creates `.lock` + holds `LOCK_EX` + creates `.publishing`
                    # BEFORE `_check_no_pending_publication_pinned` runs, `open_db()` MUST retry
                    # under `LOCK_SH`, block until the publisher finishes, and open cleanly!
                    race_pub_db = self.root / ".code-graph" / "race-first-build.sqlite"
                    race_lock_path = race_pub_db.parent / CG._lock_file_name(race_pub_db.name)
                    race_pend_dir = race_pub_db.parent / CG._pending_publication_name(race_pub_db.name)
                    pub_thread_holder = []
                    try:
                        orig_check_pend = CG._check_no_pending_publication_pinned
                        orig_flock = CG.fcntl.flock
                        pub_locked_ev = threading.Event()
                        reader_at_lock_ev = threading.Event()
                        pub_waited_ok = [False]
                        injected_once = [False]

                        def _publisher_worker():
                            fd_lk = os.open(race_lock_path, os.O_RDWR | os.O_CREAT, 0o600)
                            try:
                                orig_flock(fd_lk, CG.fcntl.LOCK_EX)
                                race_pend_dir.mkdir(exist_ok=True)
                                pub_locked_ev.set()
                                # Wait deterministically until the reader enters LOCK_SH retry.
                                pub_waited_ok[0] = reader_at_lock_ev.wait(timeout=5.0)
                                # Install DB bytes BEFORE clearing `.publishing`, then release LOCK_EX.
                                race_pub_db.write_bytes(wal_db_bytes)
                                race_pend_dir.rmdir()
                            finally:
                                try:
                                    orig_flock(fd_lk, CG.fcntl.LOCK_UN)
                                finally:
                                    os.close(fd_lk)

                        def spy_check_pend(dfd, name, disp):
                            if name == race_pub_db.name and not injected_once[0]:
                                injected_once[0] = True
                                t_pub = threading.Thread(target=_publisher_worker)
                                pub_thread_holder.append(t_pub)
                                t_pub.start()
                                self.assertTrue(pub_locked_ev.wait(timeout=5.0))
                            return orig_check_pend(dfd, name, disp)

                        def spy_flock(fd, op):
                            if op == CG.fcntl.LOCK_SH and injected_once[0]:
                                reader_at_lock_ev.set()
                            return orig_flock(fd, op)

                        with unittest.mock.patch.object(CG, "_check_no_pending_publication_pinned", side_effect=spy_check_pend), \
                                unittest.mock.patch.object(CG.fcntl, "flock", side_effect=spy_flock):
                            c_race = CG.open_db(race_pub_db)
                        try:
                            self.assertTrue(injected_once[0])
                            self.assertTrue(reader_at_lock_ev.is_set())
                            self.assertTrue(pub_waited_ok[0])
                            self.assertGreater(c_race.execute("SELECT COUNT(*) FROM nodes").fetchone()[0], 0)
                        finally:
                            c_race.close()
                    finally:
                        for t_p in pub_thread_holder:
                            t_p.join(timeout=5.0)
                        if race_pend_dir.exists():
                            race_pend_dir.rmdir()
                        for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                            Path(str(race_pub_db) + suf).unlink(missing_ok=True)

                    # Backwards-compat GC cleanup: current-version connections record verified
                    # inodes under `verified_graph_inodes` (NOT `verified_inodes`), so neither
                    # explicit close NOR legacy GC draining can decrement a legacy reader's
                    # `verified_db_inode_counts` entry, whereas releasing a legacy state DOES.
                    fake_verified = collections.Counter({conc_ino: 1})
                    had_legacy_attr = hasattr(CG._SQLITE_REGISTRY, "verified_db_inode_counts")
                    prev_legacy = getattr(CG._SQLITE_REGISTRY, "verified_db_inode_counts", None)
                    CG._SQLITE_REGISTRY.verified_db_inode_counts = fake_verified
                    try:
                        c_curr_ver = CG.open_db(conc_wal_db)
                        curr_state = c_curr_ver._tracking_state
                        self.assertIn(conc_ino, curr_state["verified_graph_inodes"])
                        self.assertNotIn("verified_inodes", curr_state)
                        c_curr_ver.close()
                        self.assertEqual(fake_verified[conc_ino], 1)
                        # Simulate an older module draining a GC-queued current-version state.
                        c_gc_ver = CG.open_db(conc_wal_db)
                        gc_state = c_gc_ver._tracking_state
                        del c_gc_ver
                        gc.collect()
                        for vino in gc_state.get("verified_inodes", ()):
                            fake_verified[vino] -= 1
                        with CG._SQLITE_REGISTRY_LOCK:
                            CG._drain_pending_gc_releases_locked()
                        self.assertEqual(fake_verified[conc_ino], 1)
                        # Intermediate state with `verified_counter_tracked=False` MUST NOT decrement.
                        intermediate_state = {
                            "abs_path": str(conc_wal_db),
                            "inodes": set(),
                            "verified_inodes": {conc_ino},
                            "verified_counter_tracked": False,
                            "released": False,
                        }
                        with CG._SQLITE_REGISTRY_LOCK:
                            CG._apply_release_state_locked(intermediate_state)
                        self.assertEqual(fake_verified[conc_ino], 1)
                        # Releasing a genuine legacy state (with `verified_inodes`) DOES decrement it.
                        legacy_state = {
                            "abs_path": str(conc_wal_db),
                            "inodes": set(),
                            "verified_inodes": {conc_ino},
                            "released": False,
                        }
                        with CG._SQLITE_REGISTRY_LOCK:
                            CG._apply_release_state_locked(legacy_state)
                        self.assertNotIn(conc_ino, fake_verified)
                    finally:
                        if had_legacy_attr:
                            CG._SQLITE_REGISTRY.verified_db_inode_counts = prev_legacy
                        else:
                            delattr(CG._SQLITE_REGISTRY, "verified_db_inode_counts")

                    # Direct `write_sqlite_live` MUST preserve PermissionError (not NameError)
                    # on lock acquisition failure, and `ensure_fresh(..., refresh=False)` on a
                    # missing cache in a read-only dir MUST NOT misreport WAL recovery.
                    ro_empty_dir = self.root / ".code-graph" / "ro-empty-dir"
                    ro_empty_dir.mkdir(parents=True, exist_ok=True)
                    ro_missing_db = ro_empty_dir / "missing.sqlite"
                    try:
                        os.chmod(ro_empty_dir, 0o555)
                        if os.geteuid() != 0:
                            with self.assertRaises(PermissionError):
                                CG.write_sqlite_live(self.root, ro_missing_db, {}, [], [], [])
                            with self.assertRaises(PermissionError):
                                CG.ensure_fresh(self.root, ro_missing_db, refresh=False)
                    finally:
                        os.chmod(ro_empty_dir, 0o755)
                        ro_empty_dir.rmdir()
                finally:
                    for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                        Path(str(conc_wal_db) + suf).unlink(missing_ok=True)
            finally:
                for p_w in (src_wal, crashed_wal):
                    for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                        Path(str(p_w) + suf).unlink(missing_ok=True)
        finally:
            for p in (src_hot, valid_hot, spilled_hot, corrupt_hot, foreign_hot):
                for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                    Path(str(p) + suf).unlink(missing_ok=True)

        # Verify reserved SQLite/internal database suffixes are rejected case-insensitively.
        for bad_name in (
            "graph.sqlite-wal",
            "graph.sqlite-WAL",
            "graph.sqlite-shm",
            "graph.sqlite-journal",
            "graph.sqlite.lock",
            ".graph.sqlite.publishing",
            ".cg-stage-deadbeef",
        ):
            bad_p = self.root / ".code-graph" / bad_name
            with self.assertRaises(ValueError):
                CG.ensure_fresh(self.root, bad_p)
            with self.assertRaises(ValueError):
                CG.open_db(bad_p)

        # Verify _sqlite_uri handles non-UTF-8 byte paths cleanly, and on POSIX filesystems
        # allowing non-UTF-8 filenames (e.g. Linux ext4/tmpfs) exercise full build/open/rebuild.
        non_utf8_name = os.fsdecode(b"bad_\xff_cache.sqlite")
        non_utf8_full = str(self.root / ".code-graph" / non_utf8_name)
        uri_non_utf8 = CG._sqlite_uri(non_utf8_full, "ro")
        self.assertIn("%FF", uri_non_utf8)
        probe_nonutf8 = self.root / ".code-graph" / os.fsdecode(b"probe_\xff.tmp")
        probe_nonutf8.parent.mkdir(parents=True, exist_ok=True)
        fs_allows_nonutf8 = False
        try:
            probe_nonutf8.write_bytes(b"ok")
            fs_allows_nonutf8 = True
        except OSError as exc:
            if exc.errno not in (errno.EILSEQ, errno.EINVAL, errno.ENOENT):
                raise
            fs_allows_nonutf8 = False
        finally:
            try:
                probe_nonutf8.unlink()
            except OSError:
                pass
        if fs_allows_nonutf8:
            try:
                res_n1 = CG.ensure_fresh(self.root, non_utf8_full)
                self.assertEqual(res_n1["action"], "rebuilt")
                c_n1 = CG.open_db(non_utf8_full)
                try:
                    self.assertEqual(c_n1.execute("PRAGMA integrity_check(1)").fetchone()[0], "ok")
                finally:
                    c_n1.close()
                res_n2 = CG.ensure_fresh(self.root, non_utf8_full, force=True)
                self.assertEqual(res_n2["action"], "rebuilt")
                c_n2 = CG.open_db(non_utf8_full)
                try:
                    self.assertEqual(c_n2.execute("PRAGMA integrity_check(1)").fetchone()[0], "ok")
                finally:
                    c_n2.close()
            finally:
                for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                    try:
                        os.unlink(os.fsencode(non_utf8_full + suf))
                    except OSError:
                        pass

        # Verify relative or empty PATH entries cannot execute a `git` binary inside an
        # inspected --root, even when the caller's cwd equals --root.
        evil_git = self.root / "git"
        evil_git.write_text("#!/bin/sh\necho EVIL_GIT_RAN >&2\nexit 99\n", encoding="utf-8")
        evil_git.chmod(0o755)
        orig_path_env = os.environ.get("PATH", "")
        orig_cwd = os.getcwd()
        try:
            os.chdir(self.root)
            for test_path in (f".:{orig_path_env}", f":{orig_path_env}"):
                with unittest.mock.patch.dict(os.environ, {"PATH": test_path}):
                    tracked_safe = CG.git_tracked_files(self.root)
                self.assertIsInstance(tracked_safe, list)
                self.assertGreater(len(tracked_safe), 0)
        finally:
            os.chdir(orig_cwd)
            evil_git.unlink(missing_ok=True)

        # Verify first publication unlinks the private staging entry and confirms
        # st_nlink == 1 BEFORE clearing `.publishing`, and returns persisted `has_fts`
        # on both fresh builds and in-place rebuilds.
        pub_order_db = self.root / ".code-graph" / "pub-order-check.sqlite"
        pending_dir_name = CG._pending_publication_name(pub_order_db.name)
        nlink_at_marker_clear = []
        orig_rmdir = os.rmdir

        def spy_rmdir(path, *a, **kw):
            if path == pending_dir_name and kw.get("dir_fd") is not None:
                nlink_at_marker_clear.append(os.stat(pub_order_db).st_nlink)
            return orig_rmdir(path, *a, **kw)

        try:
            with unittest.mock.patch.object(os, "rmdir", side_effect=spy_rmdir):
                res_pub1 = CG.ensure_fresh(self.root, pub_order_db)
            self.assertEqual(res_pub1["action"], "rebuilt")
            self.assertIn(res_pub1["meta"].get("has_fts"), ("0", "1"))
            self.assertEqual(nlink_at_marker_clear, [1])
            res_pub2 = CG.ensure_fresh(self.root, pub_order_db, force=True)
            self.assertEqual(res_pub2["action"], "rebuilt")
            self.assertIn(res_pub2["meta"].get("has_fts"), ("0", "1"))
        finally:
            for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                Path(str(pub_order_db) + suf).unlink(missing_ok=True)

        # Verify Unicode case-insensitive search (both alphanumeric FTS5 and punctuation-bearing
        # literal search via `cg_contains_ci`, including symmetric ASCII/Unicode folding like
        # `straße-map` / `STRASSE-map` matching `Straße-Map`, even with an active open cursor).
        _write(
            self.root,
            "docs/cafe_note.md",
            "# CAFÉ-AU notes Straße-Map\nDetails about CAFÉ-AU notes.\n",
        )
        subprocess.run(["git", "-C", str(self.root), "add", "docs/cafe_note.md"], check=True)
        try:
            res_uni = CG.ensure_fresh(self.root, self.db, force=True)
            self.assertIn(res_uni["meta"].get("has_fts"), ("0", "1"))
            with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g_uni:
                hits_punct = g_uni.search("café-au notes")
                self.assertTrue(any(h.get("file") == "docs/cafe_note.md" for h in hits_punct))
                hits_ss_uni = g_uni.search("straße-map")
                hits_ss_ascii = g_uni.search("STRASSE-map")
                self.assertTrue(any(h.get("file") == "docs/cafe_note.md" for h in hits_ss_uni))
                self.assertTrue(any(h.get("file") == "docs/cafe_note.md" for h in hits_ss_ascii))
                # Active mid-iteration cursor on g_uni.conn must NOT break repeated searches.
                active_cur = g_uni.conn.execute("SELECT id FROM nodes")
                self.assertIsNotNone(active_cur.fetchone())
                try:
                    hits_mid = g_uni.search("café-au notes")
                    self.assertTrue(any(h.get("file") == "docs/cafe_note.md" for h in hits_mid))
                finally:
                    active_cur.close()
                if g_uni.status()["meta"].get("has_fts") == "1":
                    hits_uni = g_uni.search("café")
                    self.assertTrue(any(h.get("file") == "docs/cafe_note.md" for h in hits_uni))
        finally:
            subprocess.run(["git", "-C", str(self.root), "rm", "-qf", "docs/cafe_note.md"], check=True)

        # Verify direct write_sqlite_live also rejects non-SQLite files with ForeignDatabaseError.
        plain_target = self.root / "plain_readme.md"
        plain_target.write_text("# Keep me\n", encoding="utf-8")
        try:
            with self.assertRaises(CG.ForeignDatabaseError) as direct_ctx:
                CG.write_sqlite_live(self.root, plain_target, {}, [], [], [])
            self.assertIn("--db", str(direct_ctx.exception))
            self.assertNotIn(f"remove {plain_target}", str(direct_ctx.exception))
            self.assertEqual(plain_target.read_text(encoding="utf-8"), "# Keep me\n")
        finally:
            plain_target.unlink(missing_ok=True)
            Path(str(plain_target) + ".lock").unlink(missing_ok=True)

    def test_wal_checkpoint_truncates_and_parsers_handle_edge_cases(self):
        # H1: Repeated live rebuilds should leave -wal truncated (<= 4 KiB).
        for _ in range(3):
            CG.ensure_fresh(self.root, self.db, force=True)
        wal_path = Path(str(self.db) + "-wal")
        if wal_path.exists():
            self.assertEqual(wal_path.stat().st_size, 0)

        # H2: Ruby one-line class, class << self, paired %w delimiters, Swift single-line struct & @Test
        _write(
            self.root,
            "api/lib/leverage/sample_edge.rb",
            """module Leverage
  module SampleEdge
    class CustomErr < StandardError; end
    PIPE_EVENTS = %w|task.claimed|.freeze
    NESTED_EVENTS = %w[a(b) task.claimed].freeze
    class << self
      def helper_one
        Task.order(:id).first
      end
    end
  end
end
""",
        )
        _write(
            self.root,
            "mac/Sources/LeverageApp/SingleLineBox.swift",
            """import LeverageKit
public struct SingleLineBox { let value: Int }
public struct NextType {
    public func runBox() {}
}
""",
        )
        _write(
            self.root,
            "mac/Tests/LeverageKitTests/SwiftTestingSampleTests.swift",
            """import Testing
import LeverageKit

struct SwiftTestingSampleTests {
    @Test("claims a task cleanly")
    func claimsCleanly() {}

    @Test func inlineAttrCase() {}
}
""",
        )
        subprocess.run(["git", "-C", str(self.root), "add", "."], check=True)
        subprocess.run(["git", "-C", str(self.root), "commit", "-q", "-m", "parser edge cases"], check=True)

        CG.ensure_fresh(self.root, self.db)
        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            # One-line class must not pollute helper_one scope; class << self must mark class_method
            rows = g.conn.execute(
                "SELECT qualified_name, metadata_json FROM nodes WHERE file = 'api/lib/leverage/sample_edge.rb' AND name = 'helper_one'"
            ).fetchall()
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]["qualified_name"], "Leverage::SampleEdge.helper_one")
            self.assertTrue(json.loads(rows[0]["metadata_json"])["class_method"])

            # Paired %w delimiters resolved task.claimed
            ev_edges = g.conn.execute(
                "SELECT dst FROM edges WHERE src = 'file:api/lib/leverage/sample_edge.rb' AND kind = 'references_event'"
            ).fetchall()
            self.assertIn("event:task.claimed", {r["dst"] for r in ev_edges})

            # Swift single-line struct must not nest NextType inside SingleLineBox
            next_rows = g.conn.execute(
                "SELECT qualified_name FROM nodes WHERE file = 'mac/Sources/LeverageApp/SingleLineBox.swift' AND name = 'NextType'"
            ).fetchall()
            self.assertEqual([r["qualified_name"] for r in next_rows], ["LeverageApp.NextType"])

            # Swift Testing @Test functions indexed
            st_funcs = {
                r["name"]
                for r in g.conn.execute(
                    "SELECT name FROM nodes WHERE file = 'mac/Tests/LeverageKitTests/SwiftTestingSampleTests.swift' AND kind = 'symbol'"
                ).fetchall()
            }
            self.assertIn("claimsCleanly", st_funcs)
            self.assertIn("inlineAttrCase", st_funcs)

            # H4: FTS5 1000-token query is bounded and fast; NUL & quote queries do not explode
            t0 = time.monotonic()
            _ = g.search("a " * 1000, limit=5)
            self.assertLess(time.monotonic() - t0, 0.5)
            self.assertEqual(g.search("task\x00claimed"), [])
            self.assertEqual(g.search('nonexistent"quoted'), [])

            # M4: unit_deps exposes violations list
            ud = g.unit_deps()
            self.assertTrue(all("violations" in u for u in ud["units"]))

    def test_changed_impact_handles_deleted_files_and_cli_bounds(self):
        # H3: Deleting a tracked entry file must still report downstream blast radius
        CG.ensure_fresh(self.root, self.db)
        (self.root / "api/lib/leverage/transitions/entries/claim.rb").unlink()
        with CG.CodeGraphQuery(self.root, db_path=self.db) as g:
            ci = g.changed_impact(base="HEAD")
            self.assertTrue(ci["found"])
            self.assertIn("api/lib/leverage/transitions/entries/claim.rb", ci.get("deleted_files", []))
            self.assertIsNotNone(ci["impact"])
            self.assertTrue(ci["impact"]["found"])
            self.assertIn("claim_next_task", ci["impact"]["operations"])
            self.assertIn("api/test/engine/entries/claim_test.rb", ci["impact"]["tests_to_run"])

        # M5: CLI rejects out-of-range numeric bounds
        bad = subprocess.run(
            [sys.executable, "-I", str(CLI_SCRIPT), "impact", "claim_next_task", "--depth", "99", "--root", str(self.root), "--db", str(self.db)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(bad.returncode, 2)

    def test_mcp_protocol_strictness_and_arbitrary_lsp_headers(self):
        CG.ensure_fresh(self.root, self.db)
        # Missing/invalid jsonrpc, explicit id=null, oversized protocolVersion
        requests = [
            {"id": 1, "method": "ping"},
            {"jsonrpc": "1.0", "id": 2, "method": "ping"},
            {"jsonrpc": "2.0", "id": None, "method": "ping"},
            {"jsonrpc": "2.0", "id": 3, "method": "initialize", "params": {"protocolVersion": "x" * 100}},
        ]
        in_buf = io.BytesIO(("\n".join(json.dumps(r) for r in requests) + "\n").encode("utf-8"))
        out_buf = io.BytesIO()
        MCP.serve(self.root, self.db, stdin=in_buf, stdout=out_buf)
        replies = [json.loads(line) for line in out_buf.getvalue().decode("utf-8").splitlines() if line.strip()]
        self.assertEqual(len(replies), 4)
        self.assertEqual(replies[0]["error"]["code"], -32600)
        self.assertEqual(replies[1]["error"]["code"], -32600)
        self.assertEqual(replies[2]["error"]["code"], -32600)
        self.assertEqual(replies[3]["error"]["code"], -32602)

        # Arbitrary leading LSP header before Content-Length
        body = json.dumps({"jsonrpc": "2.0", "id": 7, "method": "ping"}).encode("utf-8")
        frame = f"X-Custom: ok\r\nContent-Length: {len(body)}\r\n\r\n".encode("ascii") + body
        lsp_out = io.BytesIO()
        MCP.serve(self.root, self.db, stdin=io.BytesIO(frame), stdout=lsp_out)
        self.assertIn(b'"id":7', lsp_out.getvalue())

    def test_force_recovery_preserves_foreign_and_locked_databases_at_default_cache(self):
        # Healthy foreign SQLite DB at the default cache path with matching table names
        # (meta, files, nodes, edges) but incompatible columns must be classified as
        # foreign and preserved untouched even under --force.
        self.db.parent.mkdir(parents=True, exist_ok=True)
        for suf in ("", "-wal", "-shm", "-journal"):
            Path(str(self.db) + suf).unlink(missing_ok=True)
        c = sqlite3.connect(str(self.db))
        c.executescript(
            """
            CREATE TABLE meta (id INTEGER PRIMARY KEY, label TEXT);
            CREATE TABLE files (id INTEGER PRIMARY KEY);
            CREATE TABLE nodes (id INTEGER PRIMARY KEY);
            CREATE TABLE edges (id INTEGER PRIMARY KEY);
            INSERT INTO meta VALUES (1, 'foreign-app');
            """
        )
        c.commit()
        c.close()
        raw_before = self.db.read_bytes()
        mtime_before = self.db.stat().st_mtime_ns
        insp = CG._inspect_existing_db_readonly(self.db)
        self.assertEqual(insp.status, "foreign")
        with self.assertRaises(CG.ForeignDatabaseError):
            CG.ensure_fresh(self.root, self.db, force=True)
        self.assertTrue(self.db.exists())
        self.assertEqual(self.db.read_bytes(), raw_before)
        self.assertEqual(self.db.stat().st_mtime_ns, mtime_before)
        self.db.unlink()

        # Locked healthy SQLite DB at the default cache path must be classified as locked
        # and preserved untouched even under --force.
        CG.ensure_fresh(self.root, self.db, force=True)
        locker = sqlite3.connect(str(self.db), isolation_level=None)
        try:
            self.assertEqual(locker.execute("PRAGMA journal_mode = DELETE").fetchone()[0].lower(), "delete")
            raw_locked_before = self.db.read_bytes()
            locker.execute("BEGIN EXCLUSIVE")
            with (
                unittest.mock.patch.object(CG, "SQLITE_TIMEOUT_SEC", 0.05),
                unittest.mock.patch.object(CG, "SQLITE_BUSY_TIMEOUT_MS", 50),
            ):
                insp_locked = CG._inspect_existing_db_readonly(self.db)
                self.assertEqual(insp_locked.status, "locked")
                with self.assertRaises(CG.LockedDatabaseError):
                    CG.ensure_fresh(self.root, self.db, force=True)
        finally:
            if locker.in_transaction:
                locker.execute("ROLLBACK")
            locker.close()
        self.assertTrue(self.db.exists())
        self.assertEqual(self.db.read_bytes(), raw_locked_before)

    def test_publication_rolls_back_on_concurrent_sidecar_and_staging_cleanup_pins_dir(self):
        # Post-link sidecar race: if an unexpected sidecar appears after `os.link`, publication
        # MUST NOT rename or unlink the public database; instead it leaves the pending-publication
        # marker in place so subsequent opens/queries/builds refuse the ambiguous DB+sidecar and
        # report all conflicting paths.
        sample_db = self.root / ".code-graph" / "sample_payload.sqlite"
        CG.ensure_fresh(self.root, sample_db)
        sample_bytes = sample_db.read_bytes()
        for suf in ("", "-wal", "-shm", "-journal", ".lock"):
            Path(str(sample_db) + suf).unlink(missing_ok=True)

        for suffix in ("-wal", "-shm", "-journal"):
            pub_db = self.root / ".code-graph" / f"postlink_{suffix.lstrip('-')}.sqlite"
            pub_db.parent.mkdir(parents=True, exist_ok=True)
            sidecar = Path(str(pub_db) + suffix)
            pending_dir = pub_db.parent / CG._pending_publication_name(pub_db.name)
            orig_link = os.link

            def link_with_concurrent_sidecar(src, dst, *args, **kwargs):
                sidecar.write_text("unrelated sidecar\n", encoding="utf-8")
                return orig_link(src, dst, *args, **kwargs)

            dst_fd_pub = CG._open_parent_dir_fd(pub_db.parent)
            try:
                with unittest.mock.patch.object(os, "link", side_effect=link_with_concurrent_sidecar):
                    with self.assertRaises(ValueError) as ctx:
                        CG._publish_serialized_sqlite_pinned(dst_fd_pub, pub_db.name, pub_db, sample_bytes)
                self.assertIn(str(pub_db), str(ctx.exception))
                self.assertIn(str(sidecar), str(ctx.exception))
                self.assertIn(pending_dir.name, str(ctx.exception))
                # Public DB and sidecar are NOT renamed/unlinked; pending marker blocks opens!
                self.assertTrue(pub_db.exists())
                self.assertEqual(sidecar.read_text(encoding="utf-8"), "unrelated sidecar\n")
                self.assertTrue(pending_dir.is_dir())
                with self.assertRaises(CG.CorruptDatabaseError) as open_ctx:
                    CG.open_db(pub_db)
                self.assertIn(pending_dir.name, str(open_ctx.exception))
                self.assertIn(sidecar.name, str(open_ctx.exception))
                with self.assertRaises((CG.CorruptDatabaseError, CG.ForeignDatabaseError)):
                    CG.ensure_fresh(self.root, pub_db, force=True)
            finally:
                os.close(dst_fd_pub)
                if (pending_dir / "state.json").exists():
                    (pending_dir / "state.json").unlink()
                if pending_dir.exists():
                    pending_dir.rmdir()
                pub_db.unlink(missing_ok=True)
                sidecar.unlink(missing_ok=True)
                Path(str(pub_db) + ".lock").unlink(missing_ok=True)

        # Simultaneous post-link sidecars (-wal + -shm) must BOTH be reported on the initial error.
        both_db = self.root / ".code-graph" / "postlink_both.sqlite"
        both_wal = Path(str(both_db) + "-wal")
        both_shm = Path(str(both_db) + "-shm")
        both_pending = both_db.parent / CG._pending_publication_name(both_db.name)
        orig_link = os.link

        def link_with_two_sidecars(src, dst, *args, **kwargs):
            both_wal.write_text("wal\n", encoding="utf-8")
            both_shm.write_text("shm\n", encoding="utf-8")
            return orig_link(src, dst, *args, **kwargs)

        dst_fd_both = CG._open_parent_dir_fd(both_db.parent)
        try:
            with unittest.mock.patch.object(os, "link", side_effect=link_with_two_sidecars):
                with self.assertRaises(ValueError) as both_ctx:
                    CG._publish_serialized_sqlite_pinned(dst_fd_both, both_db.name, both_db, sample_bytes)
            self.assertIn(str(both_wal), str(both_ctx.exception))
            self.assertIn(str(both_shm), str(both_ctx.exception))
            self.assertIn(both_pending.name, str(both_ctx.exception))
            self.assertTrue(both_pending.is_dir())
        finally:
            os.close(dst_fd_both)
            if (both_pending / "state.json").exists():
                (both_pending / "state.json").unlink()
            if both_pending.exists():
                both_pending.rmdir()
            for p in (both_db, both_wal, both_shm, Path(str(both_db) + ".lock")):
                p.unlink(missing_ok=True)

        # Failed marker-directory fsync (EINVAL) MUST abort before os.link is ever called.
        fsync_db = self.root / ".code-graph" / "fsync_einval.sqlite"
        fsync_pending = fsync_db.parent / CG._pending_publication_name(fsync_db.name)
        orig_fsync = os.fsync

        def fail_dir_fsync(fd):
            if CG.stat.S_ISDIR(os.fstat(fd).st_mode):
                raise OSError(errno.EINVAL, "Invalid argument")
            return orig_fsync(fd)

        dst_fd_fsync = CG._open_parent_dir_fd(fsync_db.parent)
        try:
            with (
                unittest.mock.patch.object(os, "fsync", side_effect=fail_dir_fsync),
                unittest.mock.patch.object(os, "link", wraps=os.link) as link_spy,
            ):
                with self.assertRaises(OSError) as fsync_ctx:
                    CG._publish_serialized_sqlite_pinned(dst_fd_fsync, fsync_db.name, fsync_db, sample_bytes)
            self.assertEqual(fsync_ctx.exception.errno, errno.EINVAL)
            link_spy.assert_not_called()
            self.assertFalse(fsync_db.exists())
            self.assertFalse(fsync_pending.exists())
        finally:
            os.close(dst_fd_fsync)
            if (fsync_pending / "state.json").exists():
                (fsync_pending / "state.json").unlink()
            if fsync_pending.exists():
                fsync_pending.rmdir()
            fsync_db.unlink(missing_ok=True)

        # Failed os.link (e.g. ENOSPC) leaving destination & sidecars absent MUST clear
        # the owned pending marker so a subsequent retry succeeds cleanly.
        enospc_db = self.root / ".code-graph" / "enospc_retry.sqlite"
        enospc_pending = enospc_db.parent / CG._pending_publication_name(enospc_db.name)
        dst_fd_enospc = CG._open_parent_dir_fd(enospc_db.parent)
        try:
            with unittest.mock.patch.object(
                os, "link", side_effect=OSError(errno.ENOSPC, "No space left on device")
            ):
                with self.assertRaises(OSError) as enospc_ctx:
                    CG._publish_serialized_sqlite_pinned(dst_fd_enospc, enospc_db.name, enospc_db, sample_bytes)
            self.assertEqual(enospc_ctx.exception.errno, errno.ENOSPC)
            self.assertFalse(enospc_db.exists())
            self.assertFalse(enospc_pending.exists())
            # Retry now succeeds without manual marker cleanup.
            CG._publish_serialized_sqlite_pinned(dst_fd_enospc, enospc_db.name, enospc_db, sample_bytes)
            self.assertTrue(enospc_db.exists())
            self.assertFalse(enospc_pending.exists())
        finally:
            os.close(dst_fd_enospc)
            if (enospc_pending / "state.json").exists():
                (enospc_pending / "state.json").unlink()
            if enospc_pending.exists():
                enospc_pending.rmdir()
            for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                Path(str(enospc_db) + suf).unlink(missing_ok=True)

        # EMFILE between os.mkdir(pending_name) and os.open(pending_name) MUST clean up
        # the empty marker dir (and staging dir) so subsequent builds are not blocked.
        emfile_db = self.root / ".code-graph" / "emfile_marker.sqlite"
        emfile_pending = emfile_db.parent / CG._pending_publication_name(emfile_db.name)
        orig_open_em = os.open

        def emfile_on_pending_open(path, flags, *args, **kwargs):
            if path == emfile_pending.name:
                raise OSError(errno.EMFILE, "Too many open files")
            return orig_open_em(path, flags, *args, **kwargs)

        dst_fd_em = CG._open_parent_dir_fd(emfile_db.parent)
        try:
            with unittest.mock.patch.object(os, "open", side_effect=emfile_on_pending_open):
                with self.assertRaises(OSError) as em_ctx:
                    CG._publish_serialized_sqlite_pinned(dst_fd_em, emfile_db.name, emfile_db, sample_bytes)
            self.assertEqual(em_ctx.exception.errno, errno.EMFILE)
            self.assertFalse(emfile_pending.exists())
            self.assertFalse(emfile_db.exists())
            # Subsequent build succeeds cleanly.
            CG._publish_serialized_sqlite_pinned(dst_fd_em, emfile_db.name, emfile_db, sample_bytes)
            self.assertTrue(emfile_db.exists())
        finally:
            os.close(dst_fd_em)
            for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                Path(str(emfile_db) + suf).unlink(missing_ok=True)

        # EMFILE between os.mkdir(chosen_stage) and os.open(chosen_stage) MUST also clean up
        # the empty staging directory without leaving stray `.cg-stage-*` dirs behind.
        emfile_stage_db = self.root / ".code-graph" / "emfile_stage.sqlite"
        stages_before_em = set(emfile_stage_db.parent.glob(".cg-stage-*"))

        def emfile_on_stage_open(path, flags, *args, **kwargs):
            if isinstance(path, str) and path.startswith(".cg-stage-"):
                raise OSError(errno.EMFILE, "Too many open files")
            return orig_open_em(path, flags, *args, **kwargs)

        dst_fd_em_st = CG._open_parent_dir_fd(emfile_stage_db.parent)
        try:
            with unittest.mock.patch.object(os, "open", side_effect=emfile_on_stage_open):
                with self.assertRaises(OSError) as em_st_ctx:
                    CG._publish_serialized_sqlite_pinned(
                        dst_fd_em_st, emfile_stage_db.name, emfile_stage_db, sample_bytes
                    )
            self.assertEqual(em_st_ctx.exception.errno, errno.EMFILE)
            self.assertEqual(set(emfile_stage_db.parent.glob(".cg-stage-*")), stages_before_em)
            self.assertFalse(emfile_stage_db.exists())
        finally:
            os.close(dst_fd_em_st)
            emfile_stage_db.unlink(missing_ok=True)

        # Long custom --db basename (235 bytes, within 243-byte marker budget) succeeds;
        # overlong basenames (247 bytes, whose `.name.publishing` exceeds 255 bytes) are
        # rejected cleanly so marker/lock names always preserve exact OS case-equivalence.
        long_db = self.root / ".code-graph" / ("x" * 228 + ".sqlite")
        self.assertEqual(len(long_db.name), 235)
        lock_p = long_db.parent / CG._lock_file_name(long_db.name)
        try:
            res_long = CG.ensure_fresh(self.root, long_db, force=True)
            self.assertEqual(res_long["action"], "rebuilt")
            self.assertTrue(long_db.exists())
            with CG.CodeGraphQuery(self.root, db_path=long_db, refresh=False) as g_long:
                self.assertGreater(int(g_long.status()["meta"]["node_count"]), 0)
        finally:
            for suf in ("", "-wal", "-shm", "-journal"):
                Path(str(long_db) + suf).unlink(missing_ok=True)
            lock_p.unlink(missing_ok=True)

        too_long_db = self.root / ".code-graph" / ("y" * 240 + ".sqlite")
        self.assertEqual(len(too_long_db.name), 247)
        with self.assertRaises(ValueError):
            CG.ensure_fresh(self.root, too_long_db, force=True)
        with self.assertRaises(ValueError):
            CG.open_db(too_long_db)

        # Concurrent reader + first-build publisher: pause publisher RIGHT AFTER os.link
        # (before post-link verification clears the pending marker) and launch a concurrent
        # reader. Because the reader acquires LOCK_SH on `.lock`, it blocks until the
        # publisher finishes, never creates -wal/-shm during publication, and succeeds cleanly.
        conc_db = self.root / ".code-graph" / "concurrent_reader_pub.sqlite"
        conc_db.parent.mkdir(parents=True, exist_ok=True)
        linked_evt = threading.Event()
        release_pub_evt = threading.Event()
        reader_locking_evt = threading.Event()
        reader_finished_evt = threading.Event()
        reader_result = {}
        orig_link = os.link
        orig_flock = CG.fcntl.flock if CG.fcntl is not None else None

        def spy_flock(fd, op):
            if CG.fcntl is not None and op == CG.fcntl.LOCK_SH and linked_evt.is_set():
                # Verify real kernel LOCK_EX contention via LOCK_SH | LOCK_NB before blocking.
                try:
                    orig_flock(fd, CG.fcntl.LOCK_SH | CG.fcntl.LOCK_NB)
                except BlockingIOError:
                    reader_result["contended_on_lock_ex"] = True
                else:
                    orig_flock(fd, CG.fcntl.LOCK_UN)
                reader_locking_evt.set()
            return orig_flock(fd, op)

        def pause_after_link(src, dst, *args, **kwargs):
            res = orig_link(src, dst, *args, **kwargs)
            if dst == conc_db.name:
                linked_evt.set()
                release_pub_evt.wait(timeout=10)
            return res

        def reader_worker():
            linked_evt.wait(timeout=10)
            try:
                res = CG.ensure_fresh(self.root, conc_db, refresh=False)
                with CG.CodeGraphQuery(self.root, db_path=conc_db, refresh=False) as g:
                    hits = g.search("claim_next_task")
                reader_result["action"] = res["action"]
                reader_result["hits"] = len(hits)
            except Exception as exc:
                reader_result["error"] = exc
            finally:
                reader_finished_evt.set()

        t_reader = threading.Thread(target=reader_worker)
        t_reader.start()
        try:
            def release_after_reader_blocks():
                if CG.fcntl is not None:
                    self.assertTrue(reader_locking_evt.wait(timeout=10))
                # Reader must still be blocked on LOCK_SH while publisher holds LOCK_EX.
                reader_result["blocked_during_pub"] = not reader_finished_evt.is_set()
                release_pub_evt.set()

            t_rel = threading.Thread(target=release_after_reader_blocks)
            t_rel.start()
            flock_cm = (
                unittest.mock.patch.object(CG.fcntl, "flock", side_effect=spy_flock)
                if CG.fcntl is not None
                else contextlib.nullcontext()
            )
            with (
                flock_cm,
                unittest.mock.patch.object(os, "link", side_effect=pause_after_link),
            ):
                pub_res = CG.ensure_fresh(self.root, conc_db)
            t_rel.join(timeout=10)
        finally:
            release_pub_evt.set()
            t_reader.join(timeout=10)
        self.assertEqual(pub_res["action"], "rebuilt")
        self.assertNotIn("error", reader_result)
        self.assertTrue(reader_result.get("blocked_during_pub"))
        if CG.fcntl is not None:
            self.assertTrue(reader_result.get("contended_on_lock_ex"))
        self.assertEqual(reader_result.get("action"), "skipped")
        self.assertGreater(reader_result.get("hits", 0), 0)
        self.assertEqual(list(conc_db.parent.glob(".cg-stage-*")), [])
        self.assertFalse((conc_db.parent / CG._pending_publication_name(conc_db.name)).exists())

        # Unrelated private directories (`.graph.sqlite.init-backup` and hex-suffixed
        # `.init-*` directories) MUST survive BOTH the first build AND a subsequent
        # `--force` build completely untouched (no staging dir sweep exists).
        priv_db = self.root / ".code-graph" / "priv_keep.sqlite"
        priv_db.parent.mkdir(parents=True, exist_ok=True)
        keep_dirs = [
            priv_db.parent / f".{priv_db.name}.init-backup",
            priv_db.parent / f".{priv_db.name}.init-0123456789abcdef",
        ]
        try:
            for d in keep_dirs:
                d.mkdir(mode=0o700, exist_ok=True)
                (d / "graph.sqlite").write_text("private backup data\n", encoding="utf-8")
            res1 = CG.ensure_fresh(self.root, priv_db)
            self.assertEqual(res1["action"], "rebuilt")
            res2 = CG.ensure_fresh(self.root, priv_db, force=True)
            self.assertEqual(res2["action"], "rebuilt")
            for d in keep_dirs:
                self.assertTrue(d.is_dir())
                self.assertEqual((d / "graph.sqlite").read_text(encoding="utf-8"), "private backup data\n")
        finally:
            for d in keep_dirs:
                if (d / "graph.sqlite").exists():
                    (d / "graph.sqlite").unlink()
                if d.exists():
                    d.rmdir()
            for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                Path(str(priv_db) + suf).unlink(missing_ok=True)

        # Leading-dash and POSIX backslash custom DB basenames MUST build and query cleanly.
        for special_name in ("-index.sqlite", "cache\\index.sqlite"):
            special_db = self.root / ".code-graph" / special_name
            try:
                sres = CG.ensure_fresh(self.root, special_db)
                self.assertEqual(sres["action"], "rebuilt")
                with CG.CodeGraphQuery(self.root, db_path=special_db, refresh=False) as sg:
                    self.assertGreater(len(sg.search("claim_next_task")), 0)
            finally:
                for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                    Path(str(special_db) + suf).unlink(missing_ok=True)

        # Read-only cache directory works cleanly with --no-refresh using genuine mode=ro
        # (never immutable=1 on a writable filesystem), both with `.lock` present (via
        # O_RDONLY LOCK_SH) and without `.lock`. Uses DELETE mode so the test never depends
        # on platform-specific WAL -shm persistence after connection close.
        # Also verifies unreadable `.lock` raises PermissionError, FIFO `.lock` never hangs,
        # and hard-linked `.lock` aliasing the DB inode is rejected.
        ro_dir = self.root / ".code-graph" / "ro_cache_dir"
        ro_dir.mkdir(parents=True, exist_ok=True)
        ro_db = ro_dir / "graph.sqlite"
        CG.ensure_fresh(self.root, ro_db)
        c_del = sqlite3.connect(str(ro_db), isolation_level=None)
        try:
            self.assertEqual(c_del.execute("PRAGMA journal_mode = DELETE").fetchone()[0].lower(), "delete")
        finally:
            c_del.close()
        ro_lock = Path(str(ro_db) + ".lock")
        try:
            # Unreadable existing `.lock` must raise PermissionError, never bypass LOCK_SH.
            os.chmod(ro_lock, 0o000)
            try:
                if hasattr(os, "geteuid") and os.geteuid() != 0:
                    with self.assertRaises(PermissionError):
                        CG.ensure_fresh(self.root, ro_db, refresh=False)
            finally:
                os.chmod(ro_lock, 0o600)

            # FIFO at `.lock` must be rejected immediately (O_NONBLOCK), never hang.
            ro_lock.unlink(missing_ok=True)
            os.mkfifo(str(ro_lock))
            try:
                with self.assertRaises(ValueError):
                    CG.open_db(ro_db)
            finally:
                ro_lock.unlink(missing_ok=True)

            # Hard-linked `.lock` aliasing the DB inode must be refused without touching DB locks.
            os.link(str(ro_db), str(ro_lock))
            try:
                with self.assertRaises(ValueError):
                    CG.open_db(ro_db)
            finally:
                ro_lock.unlink(missing_ok=True)

            # Restore normal regular `.lock` and test read-only dir with and without `.lock`.
            ro_lock.write_bytes(b"")
            os.chmod(ro_dir, 0o500)
            res_ro = CG.ensure_fresh(self.root, ro_db, refresh=False)
            self.assertEqual(res_ro["action"], "skipped")
            with CG.CodeGraphQuery(self.root, db_path=ro_db, refresh=False) as g:
                self.assertGreater(len(g.search("claim_next_task")), 0)
            os.chmod(ro_dir, 0o700)
            ro_lock.unlink(missing_ok=True)
            os.chmod(ro_dir, 0o500)
            res_ro2 = CG.ensure_fresh(self.root, ro_db, refresh=False)
            self.assertEqual(res_ro2["action"], "skipped")
            with CG.CodeGraphQuery(self.root, db_path=ro_db, refresh=False) as g:
                self.assertGreater(len(g.search("claim_next_task")), 0)
        finally:
            os.chmod(ro_dir, 0o700)
            for p in ro_dir.iterdir():
                p.unlink(missing_ok=True)
            ro_dir.rmdir()

    def test_pinned_root_anchors_git_and_direct_builder_rejects_symlink_root(self):
        # Direct GraphBuilder must reject both a symlinked root and a `symlink/..` root.
        with tempfile.TemporaryDirectory() as link_parent:
            sym_root = Path(link_parent) / "sym_repo"
            os.symlink(str(self.root), str(sym_root))
            with self.assertRaises(ValueError):
                CG.GraphBuilder(sym_root).build_full()
            with self.assertRaises(ValueError):
                CG.GraphBuilder(sym_root / "docs" / "..").build_full()

        # Pinning root_fd anchors both git and the scanner to the exact open directory inode
        # even if the root pathname is swapped to a different repo and restored.
        with tempfile.TemporaryDirectory() as swap_parent:
            sp = Path(swap_parent)
            repo_a = sp / "repo_a"
            repo_b = sp / "repo_b"
            for r, fname in ((repo_a, "only_in_a.md"), (repo_b, "only_in_b.md")):
                r.mkdir()
                subprocess.run(["git", "-C", str(r), "init", "-q"], check=True)
                subprocess.run(["git", "-C", str(r), "config", "user.email", "test@example.com"], check=True)
                subprocess.run(["git", "-C", str(r), "config", "user.name", "Test"], check=True)
                (r / fname).write_text(f"# {fname}\n", encoding="utf-8")
                subprocess.run(["git", "-C", str(r), "add", fname], check=True)
                subprocess.run(["git", "-C", str(r), "commit", "-q", "-m", "init"], check=True)

            root_fd = CG._open_root_dir_fd(repo_a)
            moved_a = sp / "repo_a_moved"
            try:
                os.rename(repo_a, moved_a)
                os.rename(repo_b, repo_a)
                tracked = CG.git_tracked_files(repo_a, root_fd=root_fd)
                self.assertEqual(tracked, ["only_in_a.md"])
                stats, _, _, file_bytes = CG.scan_repo_files(repo_a, tracked, collect_bytes=True, root_fd=root_fd)
                self.assertIn("only_in_a.md", stats)
                self.assertEqual(file_bytes["only_in_a.md"], b"# only_in_a.md\n")
            finally:
                os.close(root_fd)

            # M1: Git repo-selection & history env vars (GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE,
            # GIT_GRAFT_FILE) must be stripped when invoking git on the pinned repo.
            os.rename(repo_a, repo_b)
            os.rename(moved_a, repo_a)
            # Add a second commit in repo_a so HEAD has a real parent commit.
            (repo_a / "second_a.md").write_text("# second\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo_a), "add", "second_a.md"], check=True)
            subprocess.run(["git", "-C", str(repo_a), "commit", "-q", "-m", "second"], check=True)
            head_a_real = subprocess.run(
                ["git", "-C", str(repo_a), "rev-parse", "HEAD"],
                capture_output=True,
                text=True,
                check=True,
            ).stdout.strip()
            graft_file = sp / "evil.graft"
            graft_file.write_text(f"{head_a_real}\n", encoding="utf-8")
            override_env = {
                "GIT_DIR": str(repo_b / ".git"),
                "GIT_WORK_TREE": str(repo_b),
                "GIT_INDEX_FILE": str(repo_b / ".git" / "index"),
                "GIT_GRAFT_FILE": str(graft_file),
            }
            with unittest.mock.patch.dict(os.environ, override_env, clear=False):
                self.assertEqual(CG.git_tracked_files(repo_a), ["only_in_a.md", "second_a.md"])
                self.assertEqual(CG.git_head_sha(repo_a), head_a_real)
                parents_out = CG._run_git(repo_a, ["rev-list", "--parents", "-n", "1", "HEAD"], check=True).stdout.decode("utf-8").strip().split()
                # Must see both HEAD and its real parent (graft stripped!).
                self.assertEqual(len(parents_out), 2)

            # Execute-only (`0o111` for owner, analogous to `0o711` for non-owner) intermediate
            # ancestor directories must still allow indexing and querying a readable checkout.
            exec_parent = sp / "exec_only_parent"
            exec_repo = exec_parent / "repo"
            exec_repo.mkdir(parents=True)
            subprocess.run(["git", "-C", str(exec_repo), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(exec_repo), "config", "user.email", "test@example.com"], check=True)
            subprocess.run(["git", "-C", str(exec_repo), "config", "user.name", "Test"], check=True)
            (exec_repo / "hello.md").write_text("# Hello Exec Parent\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(exec_repo), "add", "hello.md"], check=True)
            subprocess.run(["git", "-C", str(exec_repo), "commit", "-q", "-m", "init"], check=True)
            exec_db = exec_repo / ".code-graph" / "graph.sqlite"
            os.chmod(exec_parent, 0o111)
            try:
                if os.geteuid() != 0:
                    with self.assertRaises(PermissionError):
                        bad_fd = os.open(
                            exec_parent,
                            os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0),
                        )
                        os.close(bad_fd)
                res_exec = CG.ensure_fresh(exec_repo, exec_db, refresh=True)
                self.assertEqual(res_exec["action"], "rebuilt")
                res_exec2 = CG.ensure_fresh(exec_repo, exec_db, refresh=True)
                self.assertEqual(res_exec2["action"], "up_to_date")
                with CG.CodeGraphQuery(exec_repo, db_path=exec_db, refresh=True) as g_exec:
                    self.assertIsNotNone(
                        g_exec.conn.execute("SELECT 1 FROM nodes WHERE id = 'file:hello.md'").fetchone()
                    )
            finally:
                os.chmod(exec_parent, 0o755)

    def test_active_sqlite_inodes_protected_across_caches_and_toctou_never_closes_fd(self):
        # Race-free second cache: while tracked cache A is open in this process,
        # building cache B must never call os.open on cache A's inode.
        cache_a = self.root / "tracked_cache_a.sqlite"
        cache_b = self.root / ".code-graph" / "cache_b.sqlite"
        CG.ensure_fresh(self.root, cache_a, force=True)
        subprocess.run(["git", "-C", str(self.root), "add", "tracked_cache_a.sqlite"], check=True)
        a_st = os.lstat(cache_a)
        a_inode = (a_st.st_dev, a_st.st_ino)
        orig_open = os.open

        def forbid_cache_a_open(path, flags, *args, **kwargs):
            fd = orig_open(path, flags, *args, **kwargs)
            fst = os.fstat(fd)
            if (fst.st_dev, fst.st_ino) == a_inode:
                os.close(fd)
                raise AssertionError("os.open called on active second cache A inode")
            return fd

        def assert_cross_process_exclusive_locked(db_file):
            probe = subprocess.run(
                [
                    sys.executable,
                    "-I",
                    "-c",
                    "import sqlite3, sys; c = sqlite3.connect(sys.argv[1], timeout=0.0, isolation_level=None); c.execute('BEGIN EXCLUSIVE')",
                    str(db_file),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(probe.returncode, 0, "Expected kernel POSIX SHARED read lock to block independent process BEGIN EXCLUSIVE")
            self.assertIn("locked", probe.stderr.lower())

        conn_a = CG.open_db(cache_a)
        try:
            # Capture WAL/SHM inodes while active in WAL mode, then switch to DELETE mode.
            # Unlinked sidecar inodes MUST NOT linger in `_ACTIVE_DB_INODE_COUNTS` or park
            # `.lock` fds if the OS (Linux tmpfs/ext4) immediately reuses them.
            wal_a = Path(str(cache_a) + "-wal")
            shm_a = Path(str(cache_a) + "-shm")
            old_sidecar_inodes = []
            for sc in (wal_a, shm_a):
                if sc.exists():
                    sc_st = os.lstat(sc)
                    old_sidecar_inodes.append((sc, (sc_st.st_dev, sc_st.st_ino)))
            # Switch cache_a to DELETE journal mode and execute a real SELECT inside BEGIN
            # so SQLite actually holds a POSIX SHARED read lock before the scan.
            self.assertEqual(conn_a.execute("PRAGMA journal_mode = DELETE").fetchone()[0].lower(), "delete")
            for sc, old_ino in old_sidecar_inodes:
                self.assertNotIn(old_ino, CG._ACTIVE_DB_INODE_COUNTS)
                if not sc.exists():
                    self.assertNotIn(old_ino, CG._active_sqlite_inodes())
            conn_a.execute("BEGIN")
            cnt_before = conn_a.execute("SELECT COUNT(*) FROM nodes").fetchone()[0]
            self.assertGreater(cnt_before, 0)
            # Confirm an independent OS process sees the kernel POSIX SHARED read lock before scan.
            assert_cross_process_exclusive_locked(cache_a)
            with unittest.mock.patch.object(os, "open", side_effect=forbid_cache_a_open):
                res_b = CG.ensure_fresh(self.root, cache_b, force=True)
                self.assertEqual(res_b["action"], "rebuilt")
            # Verify the kernel POSIX SHARED read lock survived the scan in an independent OS process.
            assert_cross_process_exclusive_locked(cache_a)
            self.assertEqual(conn_a.execute("SELECT COUNT(*) FROM nodes").fetchone()[0], cnt_before)
            self.assertEqual(conn_a.execute("PRAGMA integrity_check").fetchone()[0], "ok")

            # Repeated lock acquire/release cycles on another cache while conn_a stays open
            # MUST NOT leak or defer-park lock file descriptors.
            deferred_before = sum(len(v) for v in CG._DEFERRED_CLOSE_FDS.values())
            for _ in range(8):
                self.assertEqual(CG.ensure_fresh(self.root, cache_b, refresh=False)["action"], "skipped")
                c_tmp = CG.open_db(cache_b)
                c_tmp.close()
            deferred_after = sum(len(v) for v in CG._DEFERRED_CLOSE_FDS.values())
            self.assertEqual(deferred_after, deferred_before)
        finally:
            if conn_a.in_transaction:
                conn_a.execute("ROLLBACK")
            conn_a.close()

        # TOCTOU race between lstat and open: if a tracked leaf resolves to an active SQLite
        # inode at open time, os.close MUST NOT be called while the SQLite connection holds
        # locks; a failed wrong-thread close() MUST NOT unregister protection or close the
        # deferred fd; an unexhausted cursor is closed before super().close(); deferred fd
        # is closed only after close() succeeds on the owning thread.
        raced_target = self.root / "docs/raced_leaf.md"
        raced_target.write_text("# initial\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(self.root), "add", "docs/raced_leaf.md"], check=True)
        conn_a = CG.open_db(cache_a)
        opened_raced_fds = []
        closed_fds = []
        orig_close = os.close

        def spy_open_raced(path, flags, *args, **kwargs):
            if path == b"raced_leaf.md" and kwargs.get("dir_fd") is not None:
                fd = orig_open(str(cache_a), os.O_RDONLY)
                opened_raced_fds.append(fd)
                return fd
            return orig_open(path, flags, *args, **kwargs)

        def spy_close(fd):
            if opened_raced_fds:
                closed_fds.append(fd)
            return orig_close(fd)

        live_cur = None
        try:
            conn_a.execute("BEGIN")
            # Execute a real SELECT before the scan so SQLite holds a POSIX SHARED lock,
            # and keep an unexhausted cursor open across close() to verify cursor cleanup.
            live_cur = conn_a.execute("SELECT id FROM nodes")
            self.assertIsNotNone(live_cur.fetchone())
            with (
                unittest.mock.patch.object(os, "open", side_effect=spy_open_raced),
                unittest.mock.patch.object(os, "close", side_effect=spy_close),
            ):
                with self.assertRaises(ValueError) as ctx:
                    CG.ensure_fresh(self.root, cache_b, force=True)
            self.assertIn("active SQLite database inode", str(ctx.exception))
            self.assertEqual(len(opened_raced_fds), 1)
            raced_fd = opened_raced_fds[0]
            self.assertNotIn(raced_fd, closed_fds)
            # Confirm the deferred descriptor is genuinely still open and the kernel POSIX lock survived.
            self.assertEqual((os.fstat(raced_fd).st_dev, os.fstat(raced_fd).st_ino), a_inode)
            assert_cross_process_exclusive_locked(cache_a)
            # Wrong-thread close() fails with ProgrammingError and MUST NOT unregister protection.
            wrong_thread_err = []

            def bad_close():
                try:
                    conn_a.close()
                except Exception as exc:
                    wrong_thread_err.append(exc)

            wt = threading.Thread(target=bad_close)
            wt.start()
            wt.join(timeout=5)
            self.assertEqual(len(wrong_thread_err), 1)
            self.assertIsInstance(wrong_thread_err[0], sqlite3.ProgrammingError)
            self.assertIn(a_inode, CG._active_sqlite_inodes())
            self.assertEqual((os.fstat(raced_fd).st_dev, os.fstat(raced_fd).st_ino), a_inode)
            self.assertEqual(conn_a.execute("PRAGMA integrity_check").fetchone()[0], "ok")
        finally:
            if conn_a.in_transaction:
                conn_a.execute("ROLLBACK")
            with unittest.mock.patch.object(os, "close", side_effect=spy_close):
                conn_a.close()
        # Unexhausted cursor must have been closed before super().close().
        with self.assertRaises(sqlite3.ProgrammingError):
            live_cur.fetchone()
        self.assertIn(raced_fd, closed_fds)
        with self.assertRaises(OSError) as ebadf_ctx:
            os.fstat(raced_fd)
        self.assertEqual(ebadf_ctx.exception.errno, errno.EBADF)

        # Cross-thread GC of an unclosed connection must cleanly release its registration.
        conn_gc = CG.open_db(cache_a)
        self.assertIn(a_inode, CG._active_sqlite_inodes())
        gc_holder = [conn_gc]
        del conn_gc

        def drop_and_gc_on_other_thread():
            gc_holder.clear()
            gc.collect()

        gc_t = threading.Thread(target=drop_and_gc_on_other_thread)
        gc_t.start()
        gc_t.join(timeout=5)
        gc.collect()
        self.assertNotIn(a_inode, CG._active_sqlite_inodes())

        # Verify embedded MCP and direct code_graph share ONE process-wide SQLite lock registry,
        # MCP loader never overwrites an unrelated or partially-initialized `sys.modules['code_graph']`,
        # and distinct worktree paths get distinct private module keys.
        self.assertIs(CG._SQLITE_REGISTRY, MCP.CG._SQLITE_REGISTRY)
        target_real = os.path.realpath(os.path.join(MCP._PKG_DIR, "engine.py"))
        priv_name = MCP._private_cg_module_name(target_real)
        partial_mod = type(sys)("code_graph")
        partial_mod.__file__ = target_real  # Simulates concurrent in-progress import missing CodeGraphQuery
        orig_cg_mod = sys.modules.get("code_graph")
        orig_priv_mod = sys.modules.pop(priv_name, None)
        try:
            sys.modules["code_graph"] = partial_mod
            reloaded_cg = MCP._load_code_graph()
            self.assertIs(sys.modules.get("code_graph"), partial_mod)
            self.assertTrue(hasattr(reloaded_cg, "CodeGraphQuery"))
            self.assertIs(reloaded_cg._SQLITE_REGISTRY, CG._SQLITE_REGISTRY)
            self.assertNotEqual(
                MCP._private_cg_module_name("/worktree_a/mcp/code-graph/code_graph/engine.py"),
                MCP._private_cg_module_name("/worktree_b/mcp/code-graph/code_graph/engine.py"),
            )
        finally:
            if orig_cg_mod is None:
                sys.modules.pop("code_graph", None)
            else:
                sys.modules["code_graph"] = orig_cg_mod
            if orig_priv_mod is not None:
                sys.modules[priv_name] = orig_priv_mod

        # Failed os.fstat(leaf_fd) while a SQLite connection is active must NOT call os.close(leaf_fd).
        conn_fstat = CG.open_db(cache_a)
        fstat_opened = []
        fstat_closed = []
        orig_fstat = os.fstat

        def spy_open_fstat_case(path, flags, *args, **kwargs):
            fd = orig_open(path, flags, *args, **kwargs)
            if path == b"raced_leaf.md" and kwargs.get("dir_fd") is not None:
                fstat_opened.append(fd)
            return fd

        def fail_fstat_on_leaf(fd):
            if fd in fstat_opened:
                raise OSError(errno.EIO, "Synthetic fstat failure")
            return orig_fstat(fd)

        def spy_close_fstat(fd):
            if fd in fstat_opened:
                fstat_closed.append(fd)
            return orig_close(fd)

        try:
            with (
                unittest.mock.patch.object(os, "open", side_effect=spy_open_fstat_case),
                unittest.mock.patch.object(os, "fstat", side_effect=fail_fstat_on_leaf),
                unittest.mock.patch.object(os, "close", side_effect=spy_close_fstat),
            ):
                with self.assertRaises(OSError) as fstat_ctx:
                    CG._open_repo_file_fd(self.root, "docs/raced_leaf.md")
            self.assertEqual(fstat_ctx.exception.errno, errno.EIO)
            self.assertEqual(len(fstat_opened), 1)
            self.assertEqual(fstat_closed, [])
        finally:
            with unittest.mock.patch.object(os, "close", side_effect=spy_close_fstat):
                conn_fstat.close()
        self.assertEqual(fstat_closed, fstat_opened)

    def test_fd_exhaustion_aborts_build_and_dir_cache_is_bounded(self):
        # Initial valid graph
        CG.ensure_fresh(self.root, self.db, force=True)
        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            orig_files = int(g.status()["meta"]["file_count"])

        # EMFILE during scan must propagate and preserve the existing graph (never publish partial).
        orig_open = os.open
        calls = {"n": 0}

        def fail_with_emfile(path, flags, *args, **kwargs):
            if kwargs.get("dir_fd") is not None:
                calls["n"] += 1
                if calls["n"] >= 3:
                    raise OSError(errno.EMFILE, "Too many open files")
            return orig_open(path, flags, *args, **kwargs)

        with unittest.mock.patch.object(os, "open", side_effect=fail_with_emfile):
            with self.assertRaises(OSError) as ctx:
                CG.ensure_fresh(self.root, self.db, force=True)
        self.assertEqual(ctx.exception.errno, errno.EMFILE)
        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            self.assertEqual(int(g.status()["meta"]["file_count"]), orig_files)

        # Bounded LRU dir_fd_cache never exceeds max_open while scanning many directories.
        extra_paths = []
        for idx in range(75):
            rel = f"docs/many_dirs/d_{idx:03d}/note.md"
            _write(self.root, rel, f"# Note {idx}\n")
            extra_paths.append(rel)
        subprocess.run(["git", "-C", str(self.root), "add", "docs/many_dirs"], check=True)

        peak_open = {"max": 0}
        orig_put = CG._BoundedDirFdCache.put

        def track_put(cache_self, key, fd, keep_fd=None):
            res = orig_put(cache_self, key, fd, keep_fd=keep_fd)
            peak_open["max"] = max(peak_open["max"], len(cache_self))
            return res

        with unittest.mock.patch.object(CG._BoundedDirFdCache, "put", track_put):
            stats, _, _ = CG.scan_repo_files(self.root, extra_paths, max_open_dir_fds=16)
        self.assertEqual(len(stats), 75)
        self.assertLessEqual(peak_open["max"], 16)

        # Low #2: max_open=1 never permits 2 entries, both on direct keep_fd collision and full scan.
        peak_one = {"max": 0}

        def track_put_one(cache_self, key, fd, keep_fd=None):
            res = orig_put(cache_self, key, fd, keep_fd=keep_fd)
            peak_one["max"] = max(peak_one["max"], len(cache_self))
            return res

        with unittest.mock.patch.object(CG._BoundedDirFdCache, "put", track_put_one):
            stats1, _, _ = CG.scan_repo_files(self.root, extra_paths, max_open_dir_fds=1)
        self.assertEqual(len(stats1), 75)
        self.assertLessEqual(peak_one["max"], 1)

        c1 = CG._BoundedDirFdCache(max_open=1)
        fd1 = os.open(str(self.root / "docs"), os.O_RDONLY)
        fd2 = os.open(str(self.root / "scripts"), os.O_RDONLY)
        try:
            self.assertTrue(c1.put(b"docs", fd1))
            self.assertEqual(len(c1), 1)
            self.assertFalse(c1.put(b"scripts", fd2, keep_fd=fd1))
            self.assertEqual(len(c1), 1)
        finally:
            c1.close_all()
            os.close(fd2)

    def test_mcp_oversized_rfc9110_extension_headers_are_fatal_under_default_frame_cap(self):
        # Valid extension header with underscore works normally.
        ping_body = b'{"jsonrpc":"2.0","id":41,"method":"ping"}'
        ok_frame = f"X_Trace_Id: abc\r\nContent-Length: {len(ping_body)}\r\n\r\n".encode("ascii") + ping_body
        out_ok = io.BytesIO()
        MCP.serve(self.root, self.db, stdin=io.BytesIO(ok_frame), stdout=out_ok)
        ok_reply, ok_framing = MCP.read_message(io.BytesIO(out_ok.getvalue()))
        self.assertEqual(ok_framing, "lsp")
        self.assertEqual(ok_reply, {"jsonrpc": "2.0", "id": 41, "result": {}})

        # Under default MAX_FRAME_BYTES (1 MiB), an oversized RFC 9110 extension header
        # between 8 KiB and 1 MiB (e.g. containing '_' or '.') must be fatal (-32700)
        # and NEVER fall back to recoverable JSONL or execute trailing payload bytes.
        trailing = (
            f"Content-Length: {len(ping_body)}\r\n\r\n".encode("ascii")
            + ping_body
            + b'\n{"jsonrpc":"2.0","id":42,"method":"ping"}\n'
        )
        for bad_hdr_name in (b"X_Custom_Ext", b"_ext.hdr", b"X!Token~1"):
            bad_stream = bad_hdr_name + b": " + (b"v" * 10000) + b"\r\n" + trailing
            out_bad = io.BytesIO()
            MCP.serve(self.root, self.db, stdin=io.BytesIO(bad_stream), stdout=out_bad)
            reader = io.BytesIO(out_bad.getvalue())
            first, framing = MCP.read_message(reader)
            second, _ = MCP.read_message(reader)
            self.assertEqual(framing, "lsp")
            self.assertEqual(first["error"]["code"], -32700)
            self.assertIs(second, MCP._EOF)

    def test_non_utf8_markdown_links_deleted_python_test_and_posix_backslash_filenames(self):
        # 1. Valid POSIX filename containing a raw backslash is scanned and indexed.
        if os.sep != "\\":
            bs_rel = "docs/back\\slash.md"
            _write(self.root, bs_rel, "# Backslash doc\nMentions FR-001.\n")
            subprocess.run(["git", "-C", str(self.root), "add", bs_rel], check=True)
            subprocess.run(["git", "-C", str(self.root), "commit", "-q", "-m", "add backslash file"], check=True)
            CG.ensure_fresh(self.root, self.db, force=True)
            with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
                ins = g.inspect(f"file:{bs_rel}")
                self.assertTrue(ins["found"])
                self.assertEqual(ins["node"]["file"], bs_rel)

        # 2. Relative Markdown link from a non-UTF-8 file resolves to ordinary UTF-8 README.md.
        _write(self.root, "README.md", "# Root README\n")
        subprocess.run(["git", "-C", str(self.root), "add", "README.md"], check=True)
        subprocess.run(["git", "-C", str(self.root), "commit", "-q", "-m", "add readme"], check=True)

        nonutf8_md = "non-utf8://docs/note_%FE.md"
        self.assertEqual(CG._resolve_rel_graph_path(nonutf8_md, "../README.md"), "README.md")
        builder = CG.GraphBuilder(self.root)
        file_bytes = {
            "README.md": b"# Root README\n",
            nonutf8_md: b"# Byte doc\nSee [root](../README.md).\n",
        }
        file_stats = {k: (1, len(v)) for k, v in file_bytes.items()}
        _, _, _, edges = builder.build_full(
            tracked=sorted(file_bytes.keys()),
            file_stats=file_stats,
            files_fp="fp",
            full_fp="fullfp",
            head_sha="0" * 40,
            file_bytes=file_bytes,
        )
        link_pairs = {(e["src"], e["dst"], e["kind"]) for e in edges}
        self.assertIn((f"file:{nonutf8_md}", "file:README.md", "links_to"), link_pairs)

        # 3. Deleted non-UTF-8 Python file selects non-utf8:// test, NEVER literal %FE UTF-8 test.
        _write(self.root, "scripts/test_mod_%FE.py", "def test_literal_utf8():\n    pass\n")
        subprocess.run(["git", "-C", str(self.root), "add", "scripts/test_mod_%FE.py"], check=True)
        subprocess.run(["git", "-C", str(self.root), "commit", "-q", "-m", "add literal %FE test"], check=True)
        CG.ensure_fresh(self.root, self.db, force=True)

        nonutf8_py = "non-utf8://scripts/mod_%FE.py"
        nonutf8_test = "non-utf8://scripts/test_mod_%FE.py"
        self.assertEqual(CG._sibling_graph_path(nonutf8_py, lambda nb: b"test_" + nb), nonutf8_test)

        # Inject the non-UTF-8 test node directly in SQLite and simulate git reporting deletion of nonutf8_py.
        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            g.conn.execute(
                "INSERT INTO files (path, language, unit, role, mtime_ns, size, line_count) VALUES (?, 'python', 'scripts', 'test', 1, 10, 1)",
                (nonutf8_test,),
            )
            g.conn.execute(
                "INSERT INTO nodes (id, kind, name, qualified_name, file, line, end_line, unit, summary, metadata_json) "
                "VALUES (?, 'file', 'test_mod_%FE.py', ?, ?, NULL, NULL, 'scripts', 'test (python)', '{\"language\":\"python\",\"role\":\"test\"}')",
                (f"file:{nonutf8_test}", nonutf8_test, nonutf8_test),
            )
            fake_diff_out = b"D\x00scripts/mod_\xfe.py\x00"
            orig_run_git = CG._run_git

            def mock_diff(root, git_args, root_fd=None, check=False):
                if git_args[:2] == ["diff", "--name-status"]:
                    if git_args[-2:] == ["--cached", "--"]:
                        return subprocess.CompletedProcess(git_args, 0, b"", b"")
                    if git_args[-1:] == ["--"] and len(git_args) == 4:
                        return subprocess.CompletedProcess(git_args, 0, fake_diff_out, b"")
                    return subprocess.CompletedProcess(git_args, 0, b"", b"")
                if git_args[:3] == ["ls-tree", "-r", "-z"]:
                    res = orig_run_git(root, git_args, root_fd=root_fd, check=check)
                    extra = b"100644 blob " + (b"0" * 40) + b"\tscripts/mod_\xfe.py\x00"
                    return subprocess.CompletedProcess(git_args, res.returncode, res.stdout + extra, res.stderr)
                return orig_run_git(root, git_args, root_fd=root_fd, check=check)

            with unittest.mock.patch.object(CG, "_run_git", side_effect=mock_diff):
                ci = g.changed_impact(base="HEAD")
            self.assertIn(nonutf8_py, ci.get("deleted_files", []))
            self.assertEqual(ci["impact"]["seeds"], [f"file:{nonutf8_test}"])
            self.assertIn(nonutf8_test, ci["impact"]["tests_to_run"])
            self.assertNotIn("scripts/test_mod_%FE.py", ci["impact"]["tests_to_run"])

    def test_changed_impact_classification_whitespace_transaction_and_ruby_like_escape(self):
        # 1. File with leading/trailing whitespace in filename resolves directly by exact file ID.
        spaced_rel = "docs/ spaced_name .md"
        _write(self.root, spaced_rel, "# Spaced doc\nMentions FR-001.\n")
        subprocess.run(["git", "-C", str(self.root), "add", spaced_rel], check=True)
        subprocess.run(["git", "-C", str(self.root), "commit", "-q", "-m", "add spaced file"], check=True)
        CG.ensure_fresh(self.root, self.db, force=True)

        _write(self.root, spaced_rel, "# Spaced doc edited\nMentions FR-001.\n")
        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=True) as g:
            ci = g.changed_impact(base="HEAD")
            self.assertTrue(ci["found"])
            self.assertIn(f"file:{spaced_rel}", ci["impact"]["seeds"])
            self.assertIn(spaced_rel, ci["impact"]["affected_files"])
            self.assertNotIn(spaced_rel, ci.get("deleted_files", []))
        subprocess.run(["git", "-C", str(self.root), "checkout", "--", spaced_rel], check=True)

        # 2. Newly added file under --no-refresh AND tracked symlink are NOT classified as deleted.
        _write(self.root, "docs/new_unindexed.md", "# Brand new file\n")
        sym_path = self.root / "docs/linked_doc.md"
        os.symlink("PRD.md", sym_path)
        subprocess.run(["git", "-C", str(self.root), "add", "docs/new_unindexed.md", "docs/linked_doc.md"], check=True)
        subprocess.run(["git", "-C", str(self.root), "commit", "-q", "-m", "add unindexed and symlink"], check=True)

        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            ci_stale = g.changed_impact(base="HEAD~1")
            self.assertTrue(ci_stale["found"])
            self.assertIn("docs/new_unindexed.md", ci_stale["changed_files"])
            self.assertIn("docs/linked_doc.md", ci_stale["changed_files"])
            self.assertNotIn("docs/new_unindexed.md", ci_stale.get("deleted_files", []))
            self.assertNotIn("docs/linked_doc.md", ci_stale.get("deleted_files", []))
            self.assertIsNotNone(ci_stale["impact"])
            self.assertFalse(ci_stale["impact"]["found"])
            self.assertIn("docs/new_unindexed.md", ci_stale["impact"]["unresolved"])
            # Mixed indexed + unindexed changes under --no-refresh keep both seeds and unresolved
            # in both JSON and formatted text output.
            _write(self.root, spaced_rel, "# Spaced doc edited again\nMentions FR-001.\n")
            try:
                ci_mixed = g.changed_impact(base="HEAD~1")
                self.assertTrue(ci_mixed["impact"]["found"])
                self.assertIn(f"file:{spaced_rel}", ci_mixed["impact"]["seeds"])
                self.assertIn("docs/new_unindexed.md", ci_mixed["impact"]["unresolved"])
                mixed_text = CG.format_text("changed-impact", ci_mixed)
                self.assertIn("Unresolved", mixed_text)
                self.assertIn("docs/new_unindexed.md", mixed_text)
            finally:
                subprocess.run(["git", "-C", str(self.root), "checkout", "--", spaced_rel], check=True)

        # 3. Single consistent read snapshot across classification and traversal in changed_impact.
        _write(self.root, "scripts/tx_target.py", "def tx_target_fn():\n    return 1\n")
        subprocess.run(["git", "-C", str(self.root), "add", "scripts/tx_target.py"], check=True)
        subprocess.run(["git", "-C", str(self.root), "commit", "-q", "-m", "add tx target"], check=True)
        CG.ensure_fresh(self.root, self.db, force=True)

        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            orig_impact_seeds = g._impact_from_seed_ids
            tx_states = []

            def rebuild_mid_changed_impact(seed_ids, **kwargs):
                tx_states.append(g.conn.in_transaction)
                subprocess.run(["git", "-C", str(self.root), "rm", "-qf", "scripts/tx_target.py"], check=True)
                CG.ensure_fresh(self.root, self.db, force=True)
                return orig_impact_seeds(seed_ids, **kwargs)

            g._impact_from_seed_ids = rebuild_mid_changed_impact
            ci_tx = g.changed_impact(base="HEAD~1")
            self.assertEqual(tx_states, [True])
            self.assertFalse(g.conn.in_transaction)
            self.assertIn("scripts/tx_target.py", ci_tx["impact"]["affected_files"])

        # 4. Deleted Ruby file test inference must escape '_' in '_test.rb' so 'Xtest.rb' is never matched.
        _write(self.root, "api/lib/leverage/widget.rb", "module Leverage\n  class Widget\n  end\nend\n")
        _write(self.root, "api/test/widget_test.rb", "class WidgetTest\nend\n")
        _write(self.root, "api/test/widgetXtest.rb", "class WidgetXTest\nend\n")
        subprocess.run(["git", "-C", str(self.root), "add", "api/lib/leverage/widget.rb", "api/test/widget_test.rb", "api/test/widgetXtest.rb"], check=True)
        subprocess.run(["git", "-C", str(self.root), "commit", "-q", "-m", "add widget ruby files"], check=True)
        CG.ensure_fresh(self.root, self.db, force=True)
        (self.root / "api/lib/leverage/widget.rb").unlink()
        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=True) as g:
            ci_rb = g.changed_impact(base="HEAD")
            self.assertIn("api/lib/leverage/widget.rb", ci_rb.get("deleted_files", []))
            self.assertIn("api/test/widget_test.rb", ci_rb["impact"]["tests_to_run"])
            self.assertNotIn("api/test/widgetXtest.rb", ci_rb["impact"]["tests_to_run"])
        # Replacing the deleted tracked file with an unstaged directory must STILL infer its test!
        (self.root / "api/lib/leverage/widget.rb").mkdir()
        try:
            with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=True) as g:
                ci_dir_repl = g.changed_impact(base="HEAD")
                self.assertIn("api/lib/leverage/widget.rb", ci_dir_repl.get("deleted_files", []))
                self.assertIn("api/test/widget_test.rb", ci_dir_repl["impact"]["tests_to_run"])
        finally:
            (self.root / "api/lib/leverage/widget.rb").rmdir()
        # Replacing a tracked regular file with a symlink must report it in `deleted_files`
        # under BOTH --no-refresh (while keeping cached node as impact seed) and refresh=True.
        subprocess.run(["git", "-C", str(self.root), "checkout", "--", "api/lib/leverage/widget.rb"], check=True)
        CG.ensure_fresh(self.root, self.db, force=True)
        (self.root / "api/lib/leverage/widget.rb").unlink()
        os.symlink("widget_test.rb", self.root / "api/lib/leverage/widget.rb")
        try:
            with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g_nr:
                ci_sym_nr = g_nr.changed_impact(base="HEAD")
                self.assertIn("api/lib/leverage/widget.rb", ci_sym_nr.get("deleted_files", []))
                self.assertIn("file:api/lib/leverage/widget.rb", ci_sym_nr["impact"]["seeds"])
            with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=True) as g_rf:
                ci_sym_rf = g_rf.changed_impact(base="HEAD")
                self.assertIn("api/lib/leverage/widget.rb", ci_sym_rf.get("deleted_files", []))
                self.assertIn("api/test/widget_test.rb", ci_sym_rf["impact"]["tests_to_run"])
        finally:
            (self.root / "api/lib/leverage/widget.rb").unlink(missing_ok=True)
        # Newly staged regular file (A in index) replaced by symlink in worktree (T) MUST NOT
        # be classified in `deleted_files`.
        _write(self.root, "api/lib/leverage/brand_new_sym.rb", "module Leverage; end\n")
        subprocess.run(["git", "-C", str(self.root), "add", "api/lib/leverage/brand_new_sym.rb"], check=True)
        (self.root / "api/lib/leverage/brand_new_sym.rb").unlink()
        os.symlink("widget_test.rb", self.root / "api/lib/leverage/brand_new_sym.rb")
        try:
            with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g_new_sym:
                ci_new_sym = g_new_sym.changed_impact(base="HEAD")
                self.assertTrue(ci_new_sym["found"])
                self.assertIn("api/lib/leverage/brand_new_sym.rb", ci_new_sym["changed_files"])
                self.assertNotIn("api/lib/leverage/brand_new_sym.rb", ci_new_sym.get("deleted_files", []))
        finally:
            subprocess.run(["git", "-C", str(self.root), "rm", "-qf", "api/lib/leverage/brand_new_sym.rb"], check=True)
            (self.root / "api/lib/leverage/brand_new_sym.rb").unlink(missing_ok=True)
        # Staged rename (R100: old -> new) with destination replaced by symlink (T) in worktree
        # must match D+A semantics: only the old path is in `deleted_files`, never the new path.
        subprocess.run(["git", "-C", str(self.root), "checkout", "--", "api/lib/leverage/widget.rb"], check=True)
        subprocess.run(
            ["git", "-C", str(self.root), "mv", "api/lib/leverage/widget.rb", "api/lib/leverage/widget_renamed.rb"],
            check=True,
        )
        (self.root / "api/lib/leverage/widget_renamed.rb").unlink()
        os.symlink("widget_test.rb", self.root / "api/lib/leverage/widget_renamed.rb")
        try:
            with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g_ren_sym:
                ci_ren_sym = g_ren_sym.changed_impact(base="HEAD")
                self.assertTrue(ci_ren_sym["found"])
                self.assertIn("api/lib/leverage/widget.rb", ci_ren_sym["changed_files"])
                self.assertIn("api/lib/leverage/widget_renamed.rb", ci_ren_sym["changed_files"])
                self.assertIn("api/lib/leverage/widget.rb", ci_ren_sym.get("deleted_files", []))
                self.assertNotIn("api/lib/leverage/widget_renamed.rb", ci_ren_sym.get("deleted_files", []))
        finally:
            subprocess.run(["git", "-C", str(self.root), "reset", "-q", "HEAD", "--", "api/lib/leverage/widget.rb", "api/lib/leverage/widget_renamed.rb"], check=True)
            (self.root / "api/lib/leverage/widget_renamed.rb").unlink(missing_ok=True)
            subprocess.run(["git", "-C", str(self.root), "checkout", "--", "api/lib/leverage/widget.rb"], check=True)
        # Branch-added committed file (A in base...HEAD) replaced by a symlink (T) in worktree
        # MUST NOT be reported in `deleted_files` relative to `base`.
        base_before_branch_add = subprocess.run(
            ["git", "-C", str(self.root), "rev-parse", "HEAD"],
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()
        _write(self.root, "api/lib/leverage/branch_added_sym.rb", "module Leverage; end\n")
        subprocess.run(["git", "-C", str(self.root), "add", "api/lib/leverage/branch_added_sym.rb"], check=True)
        subprocess.run(["git", "-C", str(self.root), "commit", "-q", "-m", "add branch_added_sym"], check=True)
        (self.root / "api/lib/leverage/branch_added_sym.rb").unlink()
        os.symlink("widget_test.rb", self.root / "api/lib/leverage/branch_added_sym.rb")
        try:
            with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g_br_sym:
                ci_br_sym = g_br_sym.changed_impact(base=base_before_branch_add)
                self.assertTrue(ci_br_sym["found"])
                self.assertIn("api/lib/leverage/branch_added_sym.rb", ci_br_sym["changed_files"])
                self.assertNotIn("api/lib/leverage/branch_added_sym.rb", ci_br_sym.get("deleted_files", []))
            # Branch-added committed file subsequently removed from worktree MUST NOT enter `deleted_files`.
            (self.root / "api/lib/leverage/branch_added_sym.rb").unlink()
            with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g_br_del:
                ci_br_del = g_br_del.changed_impact(base=base_before_branch_add)
                self.assertTrue(ci_br_del["found"])
                self.assertIn("api/lib/leverage/branch_added_sym.rb", ci_br_del["changed_files"])
                self.assertNotIn("api/lib/leverage/branch_added_sym.rb", ci_br_del.get("deleted_files", []))
        finally:
            (self.root / "api/lib/leverage/branch_added_sym.rb").unlink(missing_ok=True)
            subprocess.run(["git", "-C", str(self.root), "reset", "-q", "--hard", base_before_branch_add], check=True)
        # Base symlink (120000) staged as a regular file (100644) and restored to symlink in worktree
        # MUST NOT enter `deleted_files` relative to `base`.
        os.symlink("widget_test.rb", self.root / "api/lib/leverage/base_link.rb")
        subprocess.run(["git", "-C", str(self.root), "add", "api/lib/leverage/base_link.rb"], check=True)
        subprocess.run(["git", "-C", str(self.root), "commit", "-q", "-m", "add base symlink"], check=True)
        base_with_link = subprocess.run(
            ["git", "-C", str(self.root), "rev-parse", "HEAD"],
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()
        try:
            # Tracked `120000` symlinks MUST be excluded from `git_tracked_files` (even under core.symlinks=false).
            self.assertNotIn("api/lib/leverage/base_link.rb", CG.git_tracked_files(self.root))
            # Newly staged `120000` symlink materialized as a regular file on disk (core.symlinks=false)
            # MUST NOT be reported in `unresolved` or `deleted_files`.
            link_blob_sha = subprocess.run(
                ["git", "-C", str(self.root), "hash-object", "-w", "--stdin"],
                input=b"widget_test.rb",
                capture_output=True,
                check=True,
            ).stdout.decode("ascii").strip()
            subprocess.run(
                [
                    "git",
                    "-C",
                    str(self.root),
                    "update-index",
                    "--add",
                    "--cacheinfo",
                    f"120000,{link_blob_sha},api/lib/leverage/staged_nosym_link.rb",
                ],
                check=True,
            )
            _write(self.root, "api/lib/leverage/staged_nosym_link.rb", "widget_test.rb")
            try:
                with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g_nosym:
                    ci_nosym = g_nosym.changed_impact(base=base_with_link)
                    self.assertTrue(ci_nosym["found"])
                    self.assertIn("api/lib/leverage/staged_nosym_link.rb", ci_nosym["changed_files"])
                    self.assertNotIn("api/lib/leverage/staged_nosym_link.rb", ci_nosym.get("deleted_files", []))
                    self.assertNotIn(
                        "api/lib/leverage/staged_nosym_link.rb",
                        (ci_nosym.get("impact") or {}).get("unresolved", []),
                    )
            finally:
                subprocess.run(
                    ["git", "-C", str(self.root), "rm", "-qf", "api/lib/leverage/staged_nosym_link.rb"],
                    check=True,
                )
                (self.root / "api/lib/leverage/staged_nosym_link.rb").unlink(missing_ok=True)
            (self.root / "api/lib/leverage/base_link.rb").unlink()
            _write(self.root, "api/lib/leverage/base_link.rb", "module Leverage; end\n")
            subprocess.run(["git", "-C", str(self.root), "add", "api/lib/leverage/base_link.rb"], check=True)
            (self.root / "api/lib/leverage/base_link.rb").unlink()
            os.symlink("widget_test.rb", self.root / "api/lib/leverage/base_link.rb")
            with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g_base_link:
                ci_bl = g_base_link.changed_impact(base=base_with_link)
                self.assertTrue(ci_bl["found"])
                self.assertIn("api/lib/leverage/base_link.rb", ci_bl["changed_files"])
                self.assertNotIn("api/lib/leverage/base_link.rb", ci_bl.get("deleted_files", []))
            # Propagate `git ls-tree` failure cleanly as `found=False` instead of falling back.
            orig_run_git_lt = CG._run_git

            def fail_ls_tree(root, git_args, root_fd=None, check=False):
                if git_args[:3] == ["ls-tree", "-r", "-z"]:
                    return subprocess.CompletedProcess(git_args, 128, b"", b"fatal: ls-tree failed")
                return orig_run_git_lt(root, git_args, root_fd=root_fd, check=check)

            with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g_lt_err:
                with unittest.mock.patch.object(CG, "_run_git", side_effect=fail_ls_tree):
                    ci_lt_err = g_lt_err.changed_impact(base=base_with_link)
                self.assertFalse(ci_lt_err["found"])
                self.assertIn("ls-tree failed", ci_lt_err.get("error", ""))

            # Propagate `git merge-base` failure cleanly as `found=False` instead of falling back.
            def fail_merge_base(root, git_args, root_fd=None, check=False):
                if git_args[:1] == ["merge-base"]:
                    return subprocess.CompletedProcess(git_args, 1, b"", b"fatal: merge-base failed")
                return orig_run_git_lt(root, git_args, root_fd=root_fd, check=check)

            with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g_mb_err:
                with unittest.mock.patch.object(CG, "_run_git", side_effect=fail_merge_base):
                    ci_mb_err = g_mb_err.changed_impact(base=base_with_link)
                self.assertFalse(ci_mb_err["found"])
                self.assertIn("merge-base failed", ci_mb_err.get("error", ""))

            # Sparse-checkout-omitted tracked files (both committed `M` AND branch `D` restored
            # as regular `A` in staging outside the sparse cone) MUST NOT enter `deleted_files`.
            orig_lstat_repo = CG._lstat_repo_path

            for committed_out, cached_out in (
                (b"M\x00api/lib/leverage/widget.rb\x00", b""),
                (b"D\x00api/lib/leverage/widget.rb\x00", b"A\x00api/lib/leverage/widget.rb\x00"),
            ):
                def mock_sparse_diff(root, git_args, root_fd=None, check=False, _c=committed_out, _s=cached_out):
                    if git_args[:2] == ["diff", "--name-status"]:
                        if git_args[-1:] == ["--"] and len(git_args) == 5 and "..." in git_args[3]:
                            return subprocess.CompletedProcess(git_args, 0, _c, b"")
                        if git_args[-2:] == ["--cached", "--"]:
                            return subprocess.CompletedProcess(git_args, 0, _s, b"")
                        return subprocess.CompletedProcess(git_args, 0, b"", b"")
                    return orig_run_git_lt(root, git_args, root_fd=root_fd, check=check)

                def mock_sparse_lstat(rfd, rel):
                    if rel == "api/lib/leverage/widget.rb":
                        return "missing", None
                    return orig_lstat_repo(rfd, rel)

                with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g_sp:
                    with unittest.mock.patch.object(CG, "_run_git", side_effect=mock_sparse_diff), \
                            unittest.mock.patch.object(CG, "_lstat_repo_path", side_effect=mock_sparse_lstat):
                        ci_sp = g_sp.changed_impact(base=base_with_link)
                    self.assertTrue(ci_sp["found"])
                    self.assertIn("api/lib/leverage/widget.rb", ci_sp["changed_files"])
                    self.assertNotIn("api/lib/leverage/widget.rb", ci_sp.get("deleted_files", []))

            # Sparse-checkout-omitted baseline regular file turned into a `120000` symlink in the
            # index MUST enter `deleted_files` and infer its test even with no worktree `D`/`T`.
            def mock_sparse_symlink_index(root, git_args, root_fd=None, check=False):
                if git_args[:2] == ["diff", "--name-status"]:
                    if git_args[-1:] == ["--"] and len(git_args) == 5 and "..." in git_args[3]:
                        return subprocess.CompletedProcess(git_args, 0, b"T\x00api/lib/leverage/widget.rb\x00", b"")
                    return subprocess.CompletedProcess(git_args, 0, b"", b"")
                if git_args[:3] == ["ls-files", "-s", "-z"]:
                    res = orig_run_git_lt(root, git_args, root_fd=root_fd, check=check)
                    lines = []
                    for entry in res.stdout.split(b"\x00"):
                        if entry.endswith(b"\tapi/lib/leverage/widget.rb"):
                            entry = b"120000" + entry[6:]
                        lines.append(entry)
                    return subprocess.CompletedProcess(git_args, res.returncode, b"\x00".join(lines), res.stderr)
                return orig_run_git_lt(root, git_args, root_fd=root_fd, check=check)

            def mock_sparse_widget_missing(rfd, rel):
                if rel == "api/lib/leverage/widget.rb":
                    return "missing", None
                return orig_lstat_repo(rfd, rel)

            with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g_sp_sym:
                with unittest.mock.patch.object(CG, "_run_git", side_effect=mock_sparse_symlink_index), \
                        unittest.mock.patch.object(CG, "_lstat_repo_path", side_effect=mock_sparse_widget_missing):
                    ci_sp_sym = g_sp_sym.changed_impact(base=base_with_link)
                self.assertTrue(ci_sp_sym["found"])
                self.assertIn("api/lib/leverage/widget.rb", ci_sp_sym.get("deleted_files", []))
                self.assertIn("api/test/widget_test.rb", ci_sp_sym["impact"]["tests_to_run"])

            # Failed `git ls-files -s -z` MUST return structured `found=False` error (not CalledProcessError).
            def fail_ls_files(root, git_args, root_fd=None, check=False):
                if git_args[:3] == ["ls-files", "-s", "-z"]:
                    return subprocess.CompletedProcess(git_args, 128, b"", b"fatal: ls-files failed")
                return orig_run_git_lt(root, git_args, root_fd=root_fd, check=check)

            with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g_lf_err:
                with unittest.mock.patch.object(CG, "_run_git", side_effect=fail_ls_files):
                    ci_lf_err = g_lf_err.changed_impact(base=base_with_link)
                self.assertFalse(ci_lf_err["found"])
                self.assertIn("ls-files failed", ci_lf_err.get("error", ""))

            # Default CLI path (`changed-impact --json`) MUST also handle `CalledProcessError`
            # from auto-refresh `git ls-files` cleanly as JSON (exit code 1, no traceback).
            def fail_ls_files_refresh(root, git_args, root_fd=None, check=False):
                if git_args[:1] == ["ls-files"]:
                    raise subprocess.CalledProcessError(128, ["git"] + git_args, stderr=b"fatal: index unreadable")
                return orig_run_git_lt(root, git_args, root_fd=root_fd, check=check)

            cli_buf = io.StringIO()
            with unittest.mock.patch.object(CG, "_run_git", side_effect=fail_ls_files_refresh), \
                    contextlib.redirect_stdout(cli_buf):
                rc_cli_err = CG.main(["changed-impact", "--root", str(self.root), "--db", str(self.db), "--json"])
            self.assertEqual(rc_cli_err, 1)
            cli_payload = json.loads(cli_buf.getvalue())
            self.assertFalse(cli_payload["found"])
            self.assertIn("index unreadable", cli_payload["error"])

            # Unset `PATH` MUST fall back to `os.defpath` (filtered to absolute entries) to find
            # `git`, while an explicitly empty `PATH=""` raises FileNotFoundError handled by main().
            real_git = CG._resolve_git_executable(dict(os.environ))
            with unittest.mock.patch.object(os, "defpath", f".{os.pathsep}{os.path.dirname(real_git)}"):
                resolved_default_git = CG._resolve_git_executable({})
            self.assertEqual(os.path.realpath(resolved_default_git), os.path.realpath(real_git))
            cli_nogit_buf = io.StringIO()
            with unittest.mock.patch.dict(os.environ, {"PATH": ""}), \
                    contextlib.redirect_stdout(cli_nogit_buf):
                rc_nogit = CG.main(["changed-impact", "--root", str(self.root), "--db", str(self.db), "--json"])
            self.assertEqual(rc_nogit, 1)
            nogit_payload = json.loads(cli_nogit_buf.getvalue())
            self.assertFalse(nogit_payload["found"])
            self.assertIn("git executable not found", nogit_payload["error"])
        finally:
            subprocess.run(["git", "-C", str(self.root), "reset", "-q", "--hard", base_before_branch_add], check=True)

    def test_search_checks_17th_term_and_rejects_over_limit_queries(self):
        # Node containing 16 distinct tokens in its summary/name, NOT containing "absent!".
        sixteen = [f"tok{i:02d}" for i in range(1, 17)]
        _write(self.root, "scripts/many_terms.py", f"def {'_'.join(sixteen)}():\n    return 1\n")
        subprocess.run(["git", "-C", str(self.root), "add", "scripts/many_terms.py"], check=True)
        subprocess.run(["git", "-C", str(self.root), "commit", "-q", "-m", "add many_terms"], check=True)
        CG.ensure_fresh(self.root, self.db, force=True)

        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            self.assertGreater(len(g.search(" ".join(sixteen))), 0)
            # 17th distinct term 'absent!' MUST NOT be silently discarded.
            self.assertEqual(g.search(" ".join(sixteen + ["absent!"])), [])
            # Queries exceeding MAX_SEARCH_TERMS distinct terms raise SearchTermLimitError (subclass of ValueError).
            over_limit_q = " ".join(f"w{i}" for i in range(CG.MAX_SEARCH_TERMS + 1))
            with self.assertRaises(CG.SearchTermLimitError):
                g.search(over_limit_q)

        # Damaged node metadata_json MUST surface json.JSONDecodeError from inspect() instead
        # of being swallowed into a false `found: False` result.
        bad_json_db = self.root / ".code-graph" / "bad-metadata-json.sqlite"
        try:
            CG.ensure_fresh(self.root, bad_json_db, force=True)
            c_bj = sqlite3.connect(str(bad_json_db), isolation_level=None)
            try:
                c_bj.execute(
                    "UPDATE nodes SET metadata_json = '{damaged' WHERE file = 'scripts/many_terms.py'"
                )
            finally:
                c_bj.close()
            with CG.CodeGraphQuery(self.root, db_path=bad_json_db, refresh=False) as g_bj:
                with self.assertRaises(json.JSONDecodeError):
                    g_bj.inspect("tok01")
        finally:
            for suf in ("", "-wal", "-shm", "-journal", ".lock"):
                Path(str(bad_json_db) + suf).unlink(missing_ok=True)

        # MCP rejects over-limit search queries with -32602 before opening SQLite.
        unused_db = self.root / ".code-graph" / "unused-search-cap.sqlite"
        over_limit_q = " ".join(f"w{i}" for i in range(CG.MAX_SEARCH_TERMS + 1))
        reply = MCP.handle_request(
            self.root,
            unused_db,
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "graph_search", "arguments": {"query": over_limit_q}}},
        )
        self.assertEqual(reply["error"]["code"], -32602)
        self.assertFalse(unused_db.exists())

    def test_wal_promotion_verifies_sqlite_returned_mode(self):
        CG.ensure_fresh(self.root, self.db, force=True)
        c = sqlite3.connect(str(self.db), isolation_level=None)
        try:
            self.assertEqual(c.execute("PRAGMA journal_mode = DELETE").fetchone()[0].lower(), "delete")
        finally:
            c.close()

        class FakeCursor:
            def __init__(self, row):
                self._row = row

            def fetchone(self):
                return self._row

        class FakeConn:
            def execute(self, sql, *args):
                if sql.strip().upper() == "PRAGMA JOURNAL_MODE":
                    return FakeCursor(("delete",))
                if sql.strip().upper() == "PRAGMA JOURNAL_MODE = WAL":
                    return FakeCursor(("delete",))
                return FakeCursor(("ok",))

        with self.assertRaises(RuntimeError) as ctx:
            CG._ensure_wal_mode(FakeConn())
        self.assertIn("Failed to enable WAL journal mode", str(ctx.exception))

    def test_round5_recovery_symlink_dotdot_errorcode_and_unlink_failures(self):
        # (a) `..` after symlink path consistency:
        # `root/.code-graph/sublink/../graph.sqlite` where `sublink -> other/sub` resolves
        # via the OS to `other/graph.sqlite`, NEVER `root/.code-graph/graph.sqlite`.
        self.db.parent.mkdir(parents=True, exist_ok=True)
        self.db.write_bytes(b"SQLite format 3\x00" + b"\x00" * 40)
        with tempfile.TemporaryDirectory() as other_tmp:
            other_dir = Path(other_tmp)
            other_sub = other_dir / "sub"
            other_sub.mkdir()
            other_db = other_dir / "graph.sqlite"
            CG.ensure_fresh(self.root, other_db, force=True)
            other_raw_before = other_db.read_bytes()
            other_st = os.lstat(other_db)
            other_inode = (other_st.st_dev, other_st.st_ino)
            sublink = self.db.parent / "sublink"
            os.symlink(str(other_sub), str(sublink))
            try:
                tricky_path = self.db.parent / "sublink" / ".." / "graph.sqlite"
                self.assertFalse(CG._is_default_cache_path(self.root, tricky_path))
                insp = CG._inspect_existing_db_readonly(tricky_path)
                self.assertEqual(insp.status, "ok")
                self.assertEqual(insp.inode, other_inode)
                with self.assertRaises(ValueError):
                    CG.ensure_fresh(self.root, tricky_path, force=True)
                # CLI and MCP entry points must ALSO reject `--root <symlink/..>` before deriving default DB!
                tricky_root = str(self.db.parent / "sublink" / "..")
                with contextlib.redirect_stderr(io.StringIO()):
                    self.assertEqual(CG.main(["build", "--force", "--root", tricky_root]), 2)
                    self.assertEqual(MCP.main(["--root", tricky_root]), 2)
                self.assertEqual(other_db.read_bytes(), other_raw_before)
                self.assertTrue(self.db.exists())
            finally:
                sublink.unlink(missing_ok=True)

        # 1. Corrupt cache (with or without sidecars) MUST NEVER be deleted, renamed, or
        #    quarantined under `build --force`; it is refused with CorruptDatabaseError
        #    instructing manual removal, leaving all files intact!
        trunc_raw = b"SQLite format 3\x00" + b"\x00" * 40
        self.db.write_bytes(trunc_raw)
        with self.assertRaises(CG.CorruptDatabaseError) as cor_single:
            CG.ensure_fresh(self.root, self.db, force=True)
        self.assertIn(str(self.db), str(cor_single.exception))
        self.assertIn("manually", str(cor_single.exception).lower())
        self.assertEqual(self.db.read_bytes(), trunc_raw)
        for sidecar_suf in ("-wal", "-shm", "-journal"):
            sc_path = Path(str(self.db) + sidecar_suf)
            sc_path.write_bytes(b"existing sidecar bytes")
            with self.assertRaises((CG.CorruptDatabaseError, CG.ForeignDatabaseError)):
                CG.ensure_fresh(self.root, self.db, force=True)
            self.assertEqual(self.db.read_bytes(), trunc_raw)
            self.assertEqual(sc_path.read_bytes(), b"existing sidecar bytes")
            sc_path.unlink(missing_ok=True)
        self.db.unlink(missing_ok=True)

        # 2. Healthy forced rebuilds MUST NOT accumulate deferred fds while a long-lived
        #    reader stays open!
        CG.ensure_fresh(self.root, self.db, force=True)
        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as reader_live:
            self.assertEqual(reader_live.status()["meta"]["graph_magic"], CG.GRAPH_MAGIC)
            with CG._SQLITE_REGISTRY_LOCK:
                deferred_before = sum(len(v) for v in CG._DEFERRED_CLOSE_FDS.values())
            for _ in range(5):
                res_ok = CG.ensure_fresh(self.root, self.db, force=True)
                self.assertEqual(res_ok["action"], "rebuilt")
            with CG._SQLITE_REGISTRY_LOCK:
                deferred_after = sum(len(v) for v in CG._DEFERRED_CLOSE_FDS.values())
            self.assertEqual(deferred_after, deferred_before)
        for suf in ("", "-wal", "-shm", "-journal"):
            Path(str(self.db) + suf).unlink(missing_ok=True)

        # 3. Existing-cache rebuild MUST refuse to overwrite if a different valid graph DB is
        #    swapped into `db_path` during repo scan!
        CG.ensure_fresh(self.root, self.db, force=True)
        other_valid = self.root / ".code-graph" / "other_valid_swap.sqlite"
        CG.ensure_fresh(self.root, other_valid, force=True)
        other_valid_bytes = other_valid.read_bytes()
        orig_scan_fn = CG.scan_repo_files

        def swap_valid_db_mid_scan(*args, **kwargs):
            res = orig_scan_fn(*args, **kwargs)
            os.replace(other_valid, self.db)
            return res

        with unittest.mock.patch.object(CG, "scan_repo_files", side_effect=swap_valid_db_mid_scan):
            with self.assertRaises(ValueError) as swap_ctx:
                CG.ensure_fresh(self.root, self.db, force=True)
        self.assertIn("changed identity", str(swap_ctx.exception))
        self.assertEqual(self.db.read_bytes(), other_valid_bytes)
        for suf in ("", "-wal", "-shm", "-journal"):
            Path(str(self.db) + suf).unlink(missing_ok=True)
            Path(str(other_valid) + suf).unlink(missing_ok=True)

        # (b) Explicit non-corruption sqlite_errorcode (e.g. SQLITE_ERROR=1) or code-less
        #     OperationalError with "malformed" in message text MUST NOT be classified as corrupt.
        fake_err = sqlite3.DatabaseError("malformed database schema (bad_view)")
        fake_err.sqlite_errorcode = 1  # SQLITE_ERROR, not SQLITE_CORRUPT (11) or SQLITE_NOTADB (26)
        self.assertFalse(CG._is_sqlite_corruption_error(fake_err))
        codeless_op_err = sqlite3.OperationalError("malformed database schema (bad_view)")
        self.assertFalse(CG._is_sqlite_corruption_error(codeless_op_err))

        CG.ensure_fresh(self.root, self.db, force=True)
        raw_valid = self.db.read_bytes()
        with unittest.mock.patch.object(CG, "_verify_open_db_is_code_graph", side_effect=fake_err):
            insp_err = CG._inspect_existing_db_readonly(self.db)
            self.assertEqual(insp_err.status, "foreign")
            with self.assertRaises(CG.ForeignDatabaseError):
                CG.ensure_fresh(self.root, self.db, force=True)
        self.assertEqual(self.db.read_bytes(), raw_valid)

    def test_round5_eio_read_error_aborts_build(self):
        CG.ensure_fresh(self.root, self.db, force=True)
        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            orig_files = int(g.status()["meta"]["file_count"])

        orig_read = os.read
        calls = {"n": 0}

        def fail_with_eio(fd, size):
            calls["n"] += 1
            if calls["n"] >= 3:
                raise OSError(errno.EIO, "Input/output error")
            return orig_read(fd, size)

        with unittest.mock.patch.object(os, "read", side_effect=fail_with_eio):
            with self.assertRaises(OSError) as ctx:
                CG.ensure_fresh(self.root, self.db, force=True)
        self.assertEqual(ctx.exception.errno, errno.EIO)
        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            self.assertEqual(int(g.status()["meta"]["file_count"]), orig_files)

    def test_round5_resolve_target_typed_ranking_endpoint_whitespace_and_overlimit_inspect(self):
        # 1. Tracked file named `claim_next_task` must NOT hide `trace_operation("claim_next_task")`.
        _write(self.root, "claim_next_task", "plain file sharing operation name\n")
        # 2. Tracked root files `" edge_space.md "` AND `"edge_space.md"` must NOT collide:
        # requesting `" edge_space.md "` must seed ONLY `file: edge_space.md `, NOT `file:edge_space.md`.
        # Also a file named `" op:claim_next_task "` must NOT hide `trace_operation(" op:claim_next_task ")`.
        endpoint_ws = " edge_space.md "
        trimmed_name = "edge_space.md"
        op_ws_file = " op:claim_next_task "
        _write(self.root, endpoint_ws, "# Edge whitespace\nMentions FR-001.\n")
        _write(self.root, trimmed_name, "# Trimmed sibling\n")
        _write(self.root, op_ws_file, "file colliding with trimmed explicit op id\n")
        subprocess.run(["git", "-C", str(self.root), "add", "claim_next_task", endpoint_ws, trimmed_name, op_ws_file], check=True)
        subprocess.run(["git", "-C", str(self.root), "commit", "-q", "-m", "add colliding and endpoint-ws files"], check=True)
        CG.ensure_fresh(self.root, self.db, force=True)

        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            tr = g.trace_operation("claim_next_task")
            self.assertTrue(tr["found"])
            self.assertEqual(tr["operation"]["id"], "op:claim_next_task")
            tr_ws = g.trace_operation(" op:claim_next_task ")
            self.assertTrue(tr_ws["found"])
            self.assertEqual(tr_ws["operation"]["id"], "op:claim_next_task")
            # Generic impact for exact filename `" op:claim_next_task "` seeds ONLY that file, NOT the op!
            op_ws_imp = g.impact(op_ws_file)
            self.assertEqual(op_ws_imp["seeds"], [f"file:{op_ws_file}"])
            self.assertNotIn("claim_next_task", op_ws_imp["operations"])
            f_ins = g.inspect("file:claim_next_task")
            self.assertTrue(f_ins["found"])
            self.assertEqual(f_ins["node"]["kind"], "file")

            self.assertEqual(g.resolve_target(endpoint_ws), [f"file:{endpoint_ws}"])
            ws_imp = g.impact(endpoint_ws)
            self.assertEqual(ws_imp["seeds"], [f"file:{endpoint_ws}"])
            self.assertNotIn(trimmed_name, ws_imp["affected_files"])
            ws_ins = g.inspect(endpoint_ws)
            self.assertTrue(ws_ins["found"])
            self.assertEqual(ws_ins["node"]["id"], f"file:{endpoint_ws}")

            # Low #3: inspect on an unmatched 33-distinct-word target returns unresolved cleanly.
            over_limit_target = " ".join(f"unmatchedtok{i}" for i in range(CG.MAX_SEARCH_TERMS + 1))
            ins_over = g.inspect(over_limit_target)
            self.assertFalse(ins_over["found"])
            self.assertEqual(ins_over["suggestions"], [])

    def test_round5_staged_deletion_kept_on_disk_reports_impact(self):
        CG.ensure_fresh(self.root, self.db, force=True)
        claim_rel = "api/lib/leverage/transitions/entries/claim.rb"
        subprocess.run(["git", "-C", str(self.root), "rm", "--cached", "-q", claim_rel], check=True)
        # File is STILL present on disk after `git rm --cached`!
        self.assertTrue((self.root / claim_rel).is_file())
        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=True) as g:
            ci = g.changed_impact(base="HEAD")
            self.assertTrue(ci["found"])
            self.assertIn(claim_rel, ci.get("deleted_files", []))
            self.assertIsNotNone(ci["impact"])
            self.assertTrue(ci["impact"]["found"])
            self.assertIn("claim_next_task", ci["impact"]["operations"])
            self.assertIn("api/test/engine/entries/claim_test.rb", ci["impact"]["tests_to_run"])

        # Replacing a tracked regular source file with a symlink (`T` typechange) must ALSO
        # run deleted-source test inference after the refreshed graph excludes the symlink.
        subprocess.run(["git", "-C", str(self.root), "reset", "-q", "HEAD", "--", claim_rel], check=True)
        (self.root / claim_rel).unlink()
        os.symlink("README.md", self.root / claim_rel)
        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=True) as g:
            ci_sym = g.changed_impact(base="HEAD")
            self.assertTrue(ci_sym["found"])
            self.assertIn(claim_rel, ci_sym.get("deleted_files", []))
            self.assertIsNotNone(ci_sym["impact"])
            self.assertIn("claim_next_task", ci_sym["impact"]["operations"])
            self.assertIn("api/test/engine/entries/claim_test.rb", ci_sym["impact"]["tests_to_run"])
        subprocess.run(["git", "-C", str(self.root), "checkout", "--", claim_rel], check=True)

        # Replacing a tracked shell script with a symlink (`T` typechange) must also discover its sibling test.
        _write(self.root, "scripts/eval_rule.sh", "#!/bin/sh\necho ok\n")
        _write(self.root, "scripts/test_eval_rule.sh", "#!/bin/sh\n./scripts/eval_rule.sh\n")
        subprocess.run(["git", "-C", str(self.root), "add", "scripts/eval_rule.sh", "scripts/test_eval_rule.sh"], check=True)
        subprocess.run(["git", "-C", str(self.root), "commit", "-q", "-m", "add shell script and test"], check=True)
        CG.ensure_fresh(self.root, self.db, force=True)
        (self.root / "scripts/eval_rule.sh").unlink()
        os.symlink("test_eval_rule.sh", self.root / "scripts/eval_rule.sh")
        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=True) as g:
            ci_sh = g.changed_impact(base="HEAD")
            self.assertTrue(ci_sh["found"])
            self.assertIn("scripts/eval_rule.sh", ci_sh.get("deleted_files", []))
            self.assertIsNotNone(ci_sh["impact"])
            self.assertIn("scripts/test_eval_rule.sh", ci_sh["impact"]["tests_to_run"])

    def test_round5_markdown_percent_encoded_links_and_ruby_swift_byte_tests(self):
        # M5: Markdown links TO percent-encoded byte filenames decode to raw bytes first.
        lit_pct = "docs/note_%FE.md"
        byte_md = "non-utf8://docs/note_%FE.md"
        index_md = "docs/index_m5.md"
        builder = CG.GraphBuilder(self.root)
        file_bytes = {
            lit_pct: b"# Literal percent file\n",
            byte_md: b"# Raw 0xFE byte file\n",
            index_md: b"# Index\nSee [byte](note_%FE.md).\n",
        }
        file_stats = {k: (1, len(v)) for k, v in file_bytes.items()}
        _, _, _, edges = builder.build_full(
            tracked=sorted(file_bytes.keys()),
            file_stats=file_stats,
            files_fp="fp1",
            full_fp="fullfp1",
            head_sha="0" * 40,
            file_bytes=file_bytes,
        )
        link_pairs = {(e["src"], e["dst"], e["kind"]) for e in edges}
        self.assertIn((f"file:{index_md}", f"file:{byte_md}", "links_to"), link_pairs)
        self.assertNotIn((f"file:{index_md}", f"file:{lit_pct}", "links_to"), link_pairs)

        # Explicit %25FE targets the literal %FE filename.
        builder2 = CG.GraphBuilder(self.root)
        file_bytes2 = {
            lit_pct: b"# Literal percent file\n",
            byte_md: b"# Raw 0xFE byte file\n",
            index_md: b"# Index\nSee [lit](note_%25FE.md).\n",
        }
        file_stats2 = {k: (1, len(v)) for k, v in file_bytes2.items()}
        _, _, _, edges2 = builder2.build_full(
            tracked=sorted(file_bytes2.keys()),
            file_stats=file_stats2,
            files_fp="fp2",
            full_fp="fullfp2",
            head_sha="0" * 40,
            file_bytes=file_bytes2,
        )
        link_pairs2 = {(e["src"], e["dst"], e["kind"]) for e in edges2}
        self.assertIn((f"file:{index_md}", f"file:{lit_pct}", "links_to"), link_pairs2)
        self.assertNotIn((f"file:{index_md}", f"file:{byte_md}", "links_to"), link_pairs2)

        # Self-link via percent encoding (`docs/a.md` linking to `%61.md`) must NOT fall back
        # to a different literal file `docs/%61.md`.
        builder_self = CG.GraphBuilder(self.root)
        file_bytes_self = {
            "docs/a.md": b"# Self\nSee [self](%61.md).\n",
            "docs/%61.md": b"# Literal %61\n",
        }
        file_stats_self = {k: (1, len(v)) for k, v in file_bytes_self.items()}
        _, _, _, edges_self = builder_self.build_full(
            tracked=sorted(file_bytes_self.keys()),
            file_stats=file_stats_self,
            files_fp="fpself",
            full_fp="fullfpself",
            head_sha="0" * 40,
            file_bytes=file_bytes_self,
        )
        link_pairs_self = {(e["src"], e["dst"], e["kind"]) for e in edges_self}
        self.assertNotIn(("file:docs/a.md", "file:docs/%61.md", "links_to"), link_pairs_self)

        # Medium #5 (live Swift test discovery under mac/Tests/ with non-UTF-8 filename):
        swift_src = "non-utf8://mac/Sources/LeverageKit/Byte_%FE.swift"
        swift_test = "non-utf8://mac/Tests/LeverageKitTests/Byte_%FETests.swift"
        builder3 = CG.GraphBuilder(self.root)
        file_bytes3 = {
            swift_src: b"public struct ByteModel {}\n",
            swift_test: b"import Testing\n@Test func works() {}\n",
        }
        file_stats3 = {k: (1, len(v)) for k, v in file_bytes3.items()}
        _, _, _, edges3 = builder3.build_full(
            tracked=sorted(file_bytes3.keys()),
            file_stats=file_stats3,
            files_fp="fp3",
            full_fp="fullfp3",
            head_sha="0" * 40,
            file_bytes=file_bytes3,
        )
        test_pairs3 = {(e["src"], e["dst"], e["kind"]) for e in edges3}
        self.assertIn((f"file:{swift_test}", f"file:{swift_src}", "tests"), test_pairs3)

        # Non-UTF-8 Ruby file under accounts/ must resolve table edges against `accounts`, NOT `api`.
        acct_nonutf8 = "non-utf8://accounts/lib/dir_%FE/acct_lookup.rb"
        builder_acct = CG.GraphBuilder(self.root)
        acct_file_bytes = {
            "accounts/db/schema.rb": b'create_table "users" do |t|\nend\n',
            "api/db/structure.sql": b"CREATE TABLE public.users (id bigint);\n",
            acct_nonutf8: b"class AcctLookup\n  def run\n    User.where(active: true)\n  end\nend\n",
        }
        acct_file_stats = {k: (1, len(v)) for k, v in acct_file_bytes.items()}
        _, _, _, acct_edges = builder_acct.build_full(
            tracked=sorted(acct_file_bytes.keys()),
            file_stats=acct_file_stats,
            files_fp="fp_acct",
            full_fp="fullfp_acct",
            head_sha="0" * 40,
            file_bytes=acct_file_bytes,
        )
        acct_tbl_edges = {(e["src"], e["dst"], e["kind"]) for e in acct_edges}
        self.assertIn((f"file:{acct_nonutf8}", "table:accounts:users", "references_table"), acct_tbl_edges)
        self.assertNotIn((f"file:{acct_nonutf8}", "table:api:users", "references_table"), acct_tbl_edges)

        # Medium #5 (deleted Ruby, Ruby controller, & Swift ASCII basenames in non-UTF-8 directories match UTF-8 tests):
        _write(self.root, "api/test/byte_dir_widget_test.rb", "class ByteDirWidgetTest\nend\n")
        _write(self.root, "api/test/byte_ctrl_controller_test.rb", "class ByteCtrlControllerTest\nend\n")
        _write(self.root, "mac/Tests/LeverageKitTests/ByteDirWidgetTests.swift", "import Testing\n")
        subprocess.run(
            [
                "git",
                "-C",
                str(self.root),
                "add",
                "api/test/byte_dir_widget_test.rb",
                "api/test/byte_ctrl_controller_test.rb",
                "mac/Tests/LeverageKitTests/ByteDirWidgetTests.swift",
            ],
            check=True,
        )
        subprocess.run(["git", "-C", str(self.root), "commit", "-q", "-m", "add utf8 ruby and swift tests"], check=True)
        CG.ensure_fresh(self.root, self.db, force=True)

        fake_diff_out = (
            b"D\x00api/lib/dir_\xfe/byte_dir_widget.rb\x00"
            b"D\x00api/app/controllers/dir_\xfe/byte_ctrl_controller.rb\x00"
            b"D\x00mac/Sources/LeverageKit/dir_\xfe/ByteDirWidget.swift\x00"
        )
        orig_run_git = CG._run_git

        def mock_byte_dir_diff(root, git_args, root_fd=None, check=False):
            if git_args[:2] == ["diff", "--name-status"]:
                if git_args[-1:] == ["--"] and len(git_args) == 4:
                    return subprocess.CompletedProcess(git_args, 0, fake_diff_out, b"")
                return subprocess.CompletedProcess(git_args, 0, b"", b"")
            if git_args[:3] == ["ls-tree", "-r", "-z"]:
                res = orig_run_git(root, git_args, root_fd=root_fd, check=check)
                extra = (
                    b"100644 blob " + (b"0" * 40) + b"\tapi/lib/dir_\xfe/byte_dir_widget.rb\x00"
                    b"100644 blob " + (b"0" * 40) + b"\tapi/app/controllers/dir_\xfe/byte_ctrl_controller.rb\x00"
                    b"100644 blob " + (b"0" * 40) + b"\tmac/Sources/LeverageKit/dir_\xfe/ByteDirWidget.swift\x00"
                )
                return subprocess.CompletedProcess(git_args, res.returncode, res.stdout + extra, res.stderr)
            return orig_run_git(root, git_args, root_fd=root_fd, check=check)

        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            with unittest.mock.patch.object(CG, "_run_git", side_effect=mock_byte_dir_diff):
                ci = g.changed_impact(base="HEAD")
            self.assertIn("api/test/byte_dir_widget_test.rb", ci["impact"]["tests_to_run"])
            self.assertIn("api/test/byte_ctrl_controller_test.rb", ci["impact"]["tests_to_run"])
            self.assertIn("mac/Tests/LeverageKitTests/ByteDirWidgetTests.swift", ci["impact"]["tests_to_run"])

        # Tracked PRD.md inside a non-UTF-8 directory under docs/ MUST still extract requirements.
        prd_nonutf8 = "non-utf8://docs/topic_%FE/PRD.md"
        builder_prd = CG.GraphBuilder(self.root)
        prd_bytes = {
            prd_nonutf8: b"# Topic PRD\n\n| ID | Requirement |\n|---|---|\n| FR-999 | Non-UTF-8 topic requirement |\n",
        }
        _, _, prd_nodes, _ = builder_prd.build_full(
            tracked=[prd_nonutf8],
            file_stats={prd_nonutf8: (1, len(prd_bytes[prd_nonutf8]))},
            files_fp="fp_prd",
            full_fp="fullfp_prd",
            head_sha="0" * 40,
            file_bytes=prd_bytes,
        )
        prd_node_ids = {n["id"] for n in prd_nodes}
        self.assertIn("req:FR-999", prd_node_ids)

    def test_round5_mcp_rejects_whitespace_before_header_colon(self):
        ping_body = b'{"jsonrpc":"2.0","id":77,"method":"ping"}'
        # Duplicate malformed header `Content-Length : 10` alongside valid Content-Length must be fatal (-32700).
        bad_dup = (
            f"Content-Length: {len(ping_body)}\r\nContent-Length : 10\r\n\r\n".encode("ascii")
            + ping_body
        )
        out_dup = io.BytesIO()
        MCP.serve(self.root, self.db, stdin=io.BytesIO(bad_dup), stdout=out_dup)
        reader_dup = io.BytesIO(out_dup.getvalue())
        first, framing = MCP.read_message(reader_dup)
        second, _ = MCP.read_message(reader_dup)
        self.assertEqual(framing, "lsp")
        self.assertEqual(first["error"]["code"], -32700)
        self.assertIs(second, MCP._EOF)

        # Leading malformed header `Content-Length : 10` MUST be fatal (framing="lsp") so serve()
        # stops immediately and NEVER executes the trailing body as a new JSONL request!
        bad_first = b"Content-Length : 10\r\n\r\n" + ping_body + b"\n"
        with self.assertRaises(MCP.FrameError) as ctx:
            MCP.read_message(io.BytesIO(bad_first))
        self.assertEqual(ctx.exception.code, -32700)
        self.assertEqual(ctx.exception.framing, "lsp")
        self.assertTrue(ctx.exception.fatal)

        out_first = io.BytesIO()
        MCP.serve(self.root, self.db, stdin=io.BytesIO(bad_first), stdout=out_first)
        reader_first = io.BytesIO(out_first.getvalue())
        err_reply, err_framing = MCP.read_message(reader_first)
        next_reply, _ = MCP.read_message(reader_first)
        self.assertEqual(err_framing, "lsp")
        self.assertEqual(err_reply["error"]["code"], -32700)
        self.assertIs(next_reply, MCP._EOF)

        # Malformed `Content-Length` without a colon (including compact `Content-Length42`,
        # `Content-Length 42`, and `Content-Length=42`) MUST fail fatally as an LSP frame so
        # the trailing body never reaches the JSONL dispatcher.
        for bad_hdr_line in (b"Content-Length 42", b"Content-Length42", b"Content-Length=42"):
            bad_no_colon = bad_hdr_line + b"\r\n\r\n" + ping_body + b"\n"
            out_nc = io.BytesIO()
            MCP.serve(self.root, self.db, stdin=io.BytesIO(bad_no_colon), stdout=out_nc)
            reader_nc = io.BytesIO(out_nc.getvalue())
            nc_reply, nc_framing = MCP.read_message(reader_nc)
            nc_next, _ = MCP.read_message(reader_nc)
            self.assertEqual(nc_framing, "lsp")
            self.assertEqual(nc_reply["error"]["code"], -32700)
            self.assertIs(nc_next, MCP._EOF)

        # Valid RFC 9110 leading extension header whose name starts with `Content-Length`
        # (e.g. `Content-Length2: marker`) MUST still parse as a valid LSP header.
        valid_ext = (
            f"Content-Length2: marker\r\nContent-Length: {len(ping_body)}\r\n\r\n".encode("ascii")
            + ping_body
        )
        out_ext = io.BytesIO()
        MCP.serve(self.root, self.db, stdin=io.BytesIO(valid_ext), stdout=out_ext)
        reader_ext = io.BytesIO(out_ext.getvalue())
        ext_reply, ext_framing = MCP.read_message(reader_ext)
        ext_next, _ = MCP.read_message(reader_ext)
        self.assertEqual(ext_framing, "lsp")
        self.assertEqual(ext_reply.get("id"), 77)
        self.assertNotIn("error", ext_reply)
        self.assertIs(ext_next, MCP._EOF)

        # Oversized NUL- or DEL-prefixed LSP header MUST report fatal LSP framing, not JSONL.
        for ctrl_prefix in (b"\x00", b"\x7f"):
            oversized_ctrl = ctrl_prefix + b"Content-Length: " + (b"1" * 512) + b"\r\n\r\n"
            with self.assertRaises(MCP.FrameError) as over_ctx:
                MCP.read_message(io.BytesIO(oversized_ctrl), max_frame_bytes=256)
            self.assertEqual(over_ctx.exception.code, -32700)
            self.assertEqual(over_ctx.exception.framing, "lsp")
            self.assertTrue(over_ctx.exception.fatal)


class LiveRepositoryCodeGraphTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.db = Path(cls.tmp.name) / "live-graph.sqlite"
        CG.ensure_fresh(REPO_ROOT, cls.db, force=True)
        cls.graph = CG.CodeGraphQuery(REPO_ROOT, db_path=cls.db, refresh=False)

    @classmethod
    def tearDownClass(cls):
        cls.graph.close()
        cls.tmp.cleanup()

    def test_live_repo_counts_and_declared_units(self):
        st = self.graph.status()
        nbk = st["nodes_by_kind"]
        self.assertGreaterEqual(nbk.get("operation", 0), 150)
        self.assertGreaterEqual(nbk.get("command", 0), 120)
        self.assertGreaterEqual(nbk.get("event", 0), 100)
        self.assertGreaterEqual(nbk.get("table", 0), 40)
        self.assertGreaterEqual(nbk.get("adr", 0), 50)
        self.assertGreaterEqual(nbk.get("requirement", 0), 150)

        ud = self.graph.unit_deps()
        by_name = {u["unit"]: u for u in ud["units"]}
        for required_unit in ("api", "accounts", "hosting", "LeverageKit", "LeverageApp", "LeverageRunner", "LeverageHelper", "LeverageMCP"):
            self.assertIn(required_unit, by_name)
        self.assertGreaterEqual(by_name["LeverageKit"]["api_operations_called"], 100)

    def test_live_claim_next_task_cross_boundary_trace(self):
        tr = self.graph.trace_operation("claim_next_task")
        self.assertTrue(tr["found"])
        self.assertIn("file:api/app/controllers/v1/agent/tasks_controller.rb", tr["controllers"])
        self.assertIn("command:claim", tr["commands"])
        self.assertIn("file:api/lib/leverage/transitions/entries/claim.rb", tr["transition_entries"])
        self.assertIn("event:task.claimed", tr["events"])
        self.assertIn("table:api:tasks", tr["tables"])
        self.assertIn("file:mac/Sources/LeverageKit/AgentClient.swift", tr["swift_callers"])
        self.assertIn("file:api/test/engine/entries/claim_test.rb", tr["tests"])

    def test_live_requirement_and_table_traces(self):
        req = self.graph.trace_requirement("FR-213")
        self.assertTrue(req["found"])
        self.assertIn("docs/adr/0044-a-project-scoped-board-read-for-seats.md", req["adrs"])
        self.assertIn("api/app/controllers/v1/agent/board_controller.rb", req["references_by_unit"].get("api", []))

        tbl = self.graph.trace_table("tasks")
        self.assertTrue(tbl["found"])
        api_tasks = next(t for t in tbl["tables"] if t["table"]["id"] == "table:api:tasks")
        self.assertIn("file:api/app/models/task.rb", api_tasks["models"])
        self.assertGreaterEqual(len(api_tasks["foreign_keys_in"]), 10)
        seat_fk_cols = sorted(
            fk["metadata"].get("column")
            for fk in api_tasks["foreign_keys_out"]
            if fk["table"] == "table:api:seats"
        )
        self.assertEqual(seat_fk_cols, ["builder_seat_id", "delegate_seat_id", "holder_seat_id"])

        # Self-referential FKs on events.cause_id and seats.added_by_seat_id
        ev_tbl = self.graph.trace_table("events")
        self.assertTrue(ev_tbl["found"])
        api_events = next(t for t in ev_tbl["tables"] if t["table"]["id"] == "table:api:events")
        self.assertIn(
            ("table:api:events", "cause_id"),
            [(fk["table"], fk["metadata"].get("column")) for fk in api_events["foreign_keys_out"]],
        )
        seats_tbl = self.graph.trace_table("seats")
        self.assertTrue(seats_tbl["found"])
        api_seats = next(t for t in seats_tbl["tables"] if t["table"]["id"] == "table:api:seats")
        self.assertIn(
            ("table:api:seats", "added_by_seat_id"),
            [(fk["table"], fk["metadata"].get("column")) for fk in api_seats["foreign_keys_out"]],
        )

        # Verify %w[...] event arrays, Swift .camelCase event enums, and irregular criteria plural
        ev = self.graph.trace_event("review.failed")
        self.assertTrue(ev["found"])
        ref_ids = {r["id"] for r in ev["references"]}
        self.assertIn("file:api/lib/leverage/reclaim_wait.rb", ref_ids)
        self.assertIn("file:mac/Sources/LeverageApp/TaskPage/TaskLog.swift", ref_ids)
        gv = self.graph.trace_operation("give_verdict")
        self.assertIn("table:api:criteria", gv["tables"])

    def test_live_side_events_harnesses_filtered_search_and_regexes(self):
        # 1. Object-shaped side_events: add_task -> hold.opened
        add_task_ins = self.graph.inspect("command:add_task")
        self.assertTrue(add_task_ins["found"])
        emitted = {e["id"] for e in add_task_ins["outbound"].get("emits_event", [])}
        self.assertIn("event:hold.opened", emitted)

        # 2. Filtered search applies kind filter before LIMIT
        ops = self.graph.search("task", kind="operation", limit=5)
        self.assertEqual(len(ops), 5)
        self.assertTrue(all(h["kind"] == "operation" for h in ops))

        # 3. Harness -> provider edges from nested accepts.logins & wire families
        st = self.graph.status()
        self.assertGreaterEqual(st["edges_by_kind"].get("accepts_provider", 0), 5)
        for hid, expected_prov in (
            ("codex", "provider:codex"),
            ("claude_code", "provider:claude"),
            ("agy", "provider:gemini"),
            ("grok", "provider:grok"),
            ("opencode", "provider:openai_api"),
        ):
            h_ins = self.graph.inspect(f"harness:{hid}")
            self.assertTrue(h_ins["found"], f"Missing harness:{hid}")
            accepted = {e["id"] for e in h_ins["outbound"].get("accepts_provider", [])}
            self.assertIn(expected_prov, accepted)

        # 4. Ruby ?-suffix methods, literal punctuation search, and Swift Codable conformance on live repo
        refused = self.graph.conn.execute(
            "SELECT name FROM nodes WHERE kind = 'symbol' AND name = 'refused?'"
        ).fetchall()
        self.assertGreater(len(refused), 0)
        self.assertEqual(self.graph.search("refused!"), [])
        self.assertGreater(len(self.graph.search("refused?")), 0)
        codabl = self.graph.conn.execute(
            "SELECT id FROM nodes WHERE kind = 'symbol' AND metadata_json LIKE '%\"Codabl\"%'"
        ).fetchall()
        self.assertEqual(codabl, [])

        # 5. Live parser accuracy regressions (H2):
        # - api/lib/leverage/transitions/table.rb methods not mis-scoped under UnknownCommand
        bad_table_syms = self.graph.conn.execute(
            "SELECT qualified_name FROM nodes WHERE file = 'api/lib/leverage/transitions/table.rb' AND qualified_name LIKE '%UnknownCommand#%'"
        ).fetchall()
        self.assertEqual(bad_table_syms, [])
        # - table:api:jobs has real callers (> 10)
        jobs_tbl = self.graph.trace_table("jobs")
        self.assertTrue(jobs_tbl["found"])
        api_jobs = next(t for t in jobs_tbl["tables"] if t["table"]["id"] == "table:api:jobs")
        self.assertGreaterEqual(len(api_jobs["referenced_by"]), 10)
        # - Swift Testing @Test functions indexed (> 500 across mac/Tests/)
        swift_test_funcs = self.graph.conn.execute(
            "SELECT COUNT(*) FROM nodes WHERE kind = 'symbol' AND file LIKE 'mac/Tests/%' AND metadata_json LIKE '%\"symbol_kind\": \"func\"%'"
        ).fetchone()[0]
        self.assertGreaterEqual(swift_test_funcs, 500)
        # - Read-only operation traces PostgreSQL tables
        board_op = self.graph.trace_operation("get_board")
        self.assertTrue(board_op["found"])
        self.assertGreater(len(board_op["tables"]), 0)

        # 6. Benchmark blind-spot regressions:
        # - ActiveRecord Model.exists? and Model => hash-key table dispatch
        self.assertIn("file:api/lib/leverage/credential_use.rb", api_jobs["referenced_by"])
        self.assertIn("file:api/lib/leverage/log_audit.rb", api_jobs["referenced_by"])
        self.assertIn("file:api/lib/leverage/content_deletion.rb", api_jobs["referenced_by"])
        # - trace_operation resolves nested OpenAPI schemas, downstream Swift callers, and targeted tests
        hb_op = self.graph.trace_operation("heartbeat_task")
        self.assertTrue(hb_op["found"])
        self.assertIn("schema:HeartbeatResult", hb_op["transitive_schemas"])
        self.assertIn("schema:TransportError", hb_op["transitive_schemas"])
        self.assertIn("file:mac/Sources/LeverageMCP/HeldWork.swift", hb_op["swift_callers"])
        self.assertIn("file:mac/Sources/LeverageRunner/Heartbeat.swift", hb_op["downstream_swift_callers"])
        self.assertIn("file:mac/Tests/LeverageMCPTests/HeartbeatPumpTests.swift", hb_op["tests"])
        self.assertNotIn("file:mac/Tests/LeverageAppTests/AgentFloorRefreshIntegrationTests.swift", hb_op["tests"])
        # - trace_event surfaces golden contract traces
        done_ev = self.graph.trace_event("task.done")
        self.assertTrue(done_ev["found"])
        self.assertGreaterEqual(len(done_ev["golden_traces"]), 21)
        self.assertIn("api/contract/traces/01-happy-path.json", done_ev["golden_traces"])
        # - impact on openapi.json surfaces generated Swift files
        oa_imp = self.graph.impact(["api/contract/openapi.json"], depth=1)
        self.assertTrue(oa_imp["found"])
        self.assertIn("mac/Sources/LeverageKit/Generated/Contract.swift", oa_imp["affected_files"])
        self.assertIn("mac/Sources/LeverageKit/Generated/AgentTools.swift", oa_imp["affected_files"])
        # - trace_requirement surfaces 1-hop untagged dependents cleanly
        fr207 = self.graph.trace_requirement("FR-207")
        self.assertTrue(fr207["found"])
        self.assertIn("api/app/controllers/v1/agent/agents_controller.rb", fr207["related_untagged_files"])
        self.assertIn("mac/Sources/LeverageApp/Agents/ConnectAgentSheet.swift", fr207["related_untagged_files"])

        # 7. Adversarial review regressions (H3/H4/M6/M7/M8/L3):
        self.assertEqual(CG.SCHEMA_VERSION, "4")
        unit_names = {u["unit"] for u in self.graph.summary()["units"]}
        self.assertIn("mcp-code-graph", unit_names)
        self.assertTrue(self.graph.inspect("unit:mcp-code-graph")["found"])
        # No duplicate TransportError uses_schema edges on inspect(op:heartbeat_task)
        hb_ins = self.graph.inspect("op:heartbeat_task")
        te_edges = [e for e in hb_ins["outbound"].get("uses_schema", []) if e["id"] == "schema:TransportError"]
        self.assertEqual(len(te_edges), 1)
        # HelperRequestKind.startSeat must not false-match HTTP op:start_seat (including InterruptionReporterTests)
        start_op = self.graph.trace_operation("start_seat")
        self.assertTrue(start_op["found"])
        self.assertNotIn("file:mac/Tests/LeverageHelperTests/LauncherTests.swift", start_op["tests"])
        self.assertNotIn("file:mac/Tests/LeverageHelperTests/InterruptionReporterTests.swift", start_op["tests"])
        # Cross-caller / cross-service Swift scoping regressions (H2)
        add_comment_op = self.graph.trace_operation("add_comment")
        self.assertTrue(add_comment_op["found"])
        self.assertNotIn("file:mac/Sources/LeverageKit/OwnerClient.swift", add_comment_op["downstream_swift_callers"])
        self.assertNotIn("file:mac/Sources/LeverageApp/TaskPage/TaskPageModel.swift", add_comment_op["downstream_swift_callers"])
        list_creds_op = self.graph.trace_operation("list_credentials")
        self.assertTrue(list_creds_op["found"])
        self.assertNotIn("file:mac/Sources/LeverageKit/HelperClient.swift", list_creds_op["downstream_swift_callers"])
        self.assertNotIn("file:mac/Sources/LeverageHelper/StartupCredentialSweep.swift", list_creds_op["downstream_swift_callers"])
        remove_agent_op = self.graph.trace_operation("remove_agent")
        self.assertTrue(remove_agent_op["found"])
        self.assertNotIn("file:mac/Sources/LeverageApp/Chat/MentionComposer.swift", remove_agent_op["downstream_swift_callers"])
        sign_in_op = self.graph.trace_operation("sign_in_again")
        self.assertTrue(sign_in_op["found"])
        self.assertNotIn("file:mac/Sources/LeverageHelper/AddChecks.swift", sign_in_op["downstream_swift_callers"])
        remove_app_op = self.graph.trace_operation("remove_app")
        self.assertTrue(remove_app_op["found"])
        self.assertNotIn("file:mac/Sources/LeverageKit/HostingClient.swift", remove_app_op["downstream_swift_callers"])
        # get_health must retain fallback tests even though LeverageClient is a hub
        health_op = self.graph.trace_operation("get_health")
        self.assertTrue(health_op["found"])
        self.assertGreater(len(health_op["tests"]), 0)
        # mcp/code-graph/ self-test discovery via impact
        cg_imp = self.graph.impact(["mcp/code-graph/code_graph/engine.py"], depth=1)
        self.assertTrue(cg_imp["found"])
        self.assertIn("mcp/code-graph/tests/test_code_graph.py", cg_imp["tests_to_run"])
        self.assertIn("mcp/code-graph/tests/test_mcp_server.py", cg_imp["tests_to_run"])

    def test_null_contract_json_and_ruby_rescue_do_not_crash_or_false_match(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td) / "repo"
            root.mkdir()
            _make_fixture_repo(root)
            _write(
                root,
                "api/contract/openapi.json",
                json.dumps({"components": {"schemas": None, "responses": None}, "paths": None}),
            )
            _write(
                root,
                "api/contract/traces/null_cmds.json",
                json.dumps({"name": "null_cmds", "commands": None}),
            )
            _write(
                root,
                "api/contract/traces/null_events.json",
                json.dumps({"name": "null_events", "commands": [{"command": "claim", "expect": {"events": None}}]}),
            )
            _write(
                root,
                "api/lib/leverage/rescue_only.rb",
                (
                    "module Leverage\n"
                    "  def self.run\n"
                    "    # Task => comment must not match\n"
                    "    msg = 'Task => literal must not match'\n"
                    "    raise msg\n"
                    "  rescue  Task => err\n"
                    "    err\n"
                    "  rescue StandardError, Task => err\n"
                    "    err\n"
                    "  end\n"
                    "end\n"
                ),
            )
            _write(
                root,
                "api/lib/leverage/top_level_const_map.rb",
                "module Leverage\n  MAP = { ::Task => :primary }\nend\n",
            )
            subprocess.run(["git", "-C", str(root), "add", "."], check=True, capture_output=True)
            subprocess.run(["git", "-C", str(root), "commit", "-q", "-m", "null contract edge cases"], check=True, capture_output=True)
            db = Path(td) / "graph.sqlite"
            CG.ensure_fresh(root, db_path=db, force=True)
            with CG.CodeGraphQuery(root, db_path=db, refresh=False) as g:
                tbl = g.trace_table("tasks")
                self.assertTrue(tbl["found"])
                api_tasks = next(t for t in tbl["tables"] if t["table"]["id"] == "table:api:tasks")
                self.assertNotIn("file:api/lib/leverage/rescue_only.rb", api_tasks["referenced_by"])
                self.assertIn("file:api/lib/leverage/top_level_const_map.rb", api_tasks["referenced_by"])


if __name__ == "__main__":
    unittest.main()
