#!/usr/bin/env python3
"""Self-tests for scripts/code_graph.py and scripts/code_graph_mcp.py.

Runs synthetic multi-language fixture tests (Ruby, Swift, Python, SQL, contract
JSON, incremental refresh, CLI output, and MCP stdio JSON-RPC framing) plus
live-repository invariant checks against a temporary SQLite database.

Usage:
  python3 -I scripts/test_code_graph.py
"""

import sys

sys.dont_write_bytecode = True
import os  # noqa: E402

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:] = [
    p for p in sys.path if os.path.realpath(p or os.curdir) != os.path.realpath(_HERE)
]

import importlib.util  # noqa: E402
import io  # noqa: E402
import json  # noqa: E402
import subprocess  # noqa: E402
import tempfile  # noqa: E402
import time  # noqa: E402
import unittest  # noqa: E402
from pathlib import Path  # noqa: E402


def _load(name):
    spec = importlib.util.spec_from_file_location(name, os.path.join(_HERE, f"{name}.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


CG = _load("code_graph")
MCP = _load("code_graph_mcp")
REPO_ROOT = Path(_HERE).parent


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
                    }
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
        "api/db/structure.sql",
        """CREATE TABLE public.workspaces (
    id uuid NOT NULL
);

CREATE TABLE public.tasks (
    id uuid NOT NULL,
    workspace_id uuid NOT NULL,
    state text NOT NULL
);

CREATE TABLE public.criteria (
    id uuid NOT NULL,
    task_id uuid NOT NULL
);

ALTER TABLE ONLY public.tasks
    ADD CONSTRAINT fk_tasks_workspace FOREIGN KEY (workspace_id) REFERENCES public.workspaces(id);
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
            self.assertIn("file:api/app/models/task.rb", t0["models"])
            self.assertIn("file:api/lib/leverage/transitions/entries/claim.rb", t0["referenced_by"])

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

    def test_incremental_refresh_and_structural_rebuild(self):
        CG.ensure_fresh(self.root, self.db)

        # Modify a single non-structural file -> incremental update
        target = self.root / "mac/Sources/LeverageApp/TaskBoardView.swift"
        time.sleep(0.02)
        target.write_text(
            target.read_text(encoding="utf-8") + "\npublic struct AddedBannerView {}\n",
            encoding="utf-8",
        )
        res = CG.ensure_fresh(self.root, self.db)
        self.assertEqual(res["action"], "incremental")
        self.assertEqual(res["updated_files"], 1)

        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            hits = g.search("AddedBannerView")
            self.assertTrue(any(h["name"] == "AddedBannerView" for h in hits))

        # Modify a structural authority -> full rebuild
        reg_path = self.root / "api/contract/registry.json"
        time.sleep(0.02)
        reg = json.loads(reg_path.read_text(encoding="utf-8"))
        reg["hooks"].append("task.after_claim")
        reg_path.write_text(json.dumps(reg, indent=2), encoding="utf-8")
        res2 = CG.ensure_fresh(self.root, self.db)
        self.assertEqual(res2["action"], "rebuilt")
        with CG.CodeGraphQuery(self.root, db_path=self.db, refresh=False) as g:
            self.assertTrue(g.inspect("hook:task.after_claim")["found"])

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
            [sys.executable, "-I", str(REPO_ROOT / "scripts/code_graph.py"), "trace-op", "claim_next_task", "--root", str(self.root), "--db", str(self.db), "--json"],
            capture_output=True,
            text=True,
            check=True,
        )
        parsed = json.loads(out.stdout)
        self.assertTrue(parsed["found"])

        missing = subprocess.run(
            [sys.executable, "-I", str(REPO_ROOT / "scripts/code_graph.py"), "inspect", "does_not_exist_xyz", "--root", str(self.root), "--db", str(self.db)],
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

        # Verify %w[...] event arrays, Swift .camelCase event enums, and irregular criteria plural
        ev = self.graph.trace_event("review.failed")
        self.assertTrue(ev["found"])
        ref_ids = {r["id"] for r in ev["references"]}
        self.assertIn("file:api/lib/leverage/reclaim_wait.rb", ref_ids)
        self.assertIn("file:mac/Sources/LeverageApp/TaskPage/TaskLog.swift", ref_ids)
        gv = self.graph.trace_operation("give_verdict")
        self.assertIn("table:api:criteria", gv["tables"])


if __name__ == "__main__":
    unittest.main()
