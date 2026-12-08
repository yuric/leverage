#!/usr/bin/env python3
"""Self-tests for the Leverage code-graph MCP 2025-06-18 server and client configs.

Verifies:
  - MCP protocol negotiation (2025-06-18 / 2025-03-26 / 2024-11-05), capabilities,
    and server instructions.
  - All 12 read-only tools: MCP ToolAnnotations, inputSchema/outputSchema, and
    `structuredContent` conformance on both found and not-found results.
  - All static resources and URI resource templates (including URL-encoded paths,
    -32002 ResourceNotFound, and -32602 InvalidParams).
  - All 4 curated prompts and strict argument validation.
  - Live `python3 -I mcp/code-graph/server.py` stdio sessions (JSONL and LSP
    Content-Length framing) launched both inside and outside the repository root.
  - Parity and schema validity across committed client configs:
    `.mcp.json`, `opencode.json`, `.cursor/mcp.json`, and `.vscode/mcp.json`.

Usage:
  python3 -I mcp/code-graph/tests/test_mcp_server.py
"""

import sys

sys.dont_write_bytecode = True
import os  # noqa: E402

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:] = [
    p for p in sys.path if os.path.realpath(p or os.curdir) != os.path.realpath(_HERE)
]

import importlib.util  # noqa: E402
import json  # noqa: E402
import subprocess  # noqa: E402
import tempfile  # noqa: E402
import unittest  # noqa: E402
from pathlib import Path  # noqa: E402

_PKG_ROOT = Path(_HERE).parent
REPO_ROOT = _PKG_ROOT.parents[1]
SERVER_SCRIPT = _PKG_ROOT / "server.py"
CLI_SCRIPT = _PKG_ROOT / "cli.py"
TEST_CG_SCRIPT = _PKG_ROOT / "tests" / "test_code_graph.py"


def _load(name, path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


MCP = _load("code_graph_mcp_server_under_test", SERVER_SCRIPT)
TEST_CG = _load("code_graph_fixture_helpers", TEST_CG_SCRIPT)
CG = MCP.CG


def _assert_matches_output_schema(test_case, schema, value, label):
    test_case.assertEqual(schema.get("type"), "object", f"{label}: outputSchema must be object")
    test_case.assertIsInstance(value, dict, f"{label}: structuredContent must be JSON object")
    for req_key in schema.get("required", []):
        test_case.assertIn(req_key, value, f"{label}: missing required structuredContent key {req_key!r}")
    props = schema.get("properties", {})
    type_map = {
        "object": dict,
        "array": list,
        "string": str,
        "boolean": bool,
        "integer": int,
        "null": type(None),
    }
    for key in value:
        test_case.assertIn(
            key,
            props,
            f"{label}: undeclared key {key!r} in structuredContent (missing from outputSchema.properties)",
        )
    for key, prop in props.items():
        if key not in value:
            continue
        expected = prop.get("type")
        if isinstance(expected, str):
            expected = [expected]
        if expected:
            actual = value[key]
            ok = False
            for tname in expected:
                if tname == "integer":
                    ok = ok or (isinstance(actual, int) and not isinstance(actual, bool))
                else:
                    ok = ok or isinstance(actual, type_map[tname])
            test_case.assertTrue(
                ok, f"{label}.{key}: expected {expected}, got {type(actual).__name__}"
            )


class MCPServerProtocolTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._tmpdir = tempfile.TemporaryDirectory()
        cls.root = Path(cls._tmpdir.name) / "repo"
        cls.root.mkdir()
        TEST_CG._make_fixture_repo(cls.root)
        # Add a sample golden trace and generated Swift file to fixture repo
        TEST_CG._write(
            cls.root,
            "api/contract/traces/01-sample.json",
            json.dumps(
                {
                    "name": "01-sample",
                    "commands": [
                        {
                            "command": "claim",
                            "operation_id": "claim_next_task",
                            "expect": {"events": [{"type": "task.claimed"}]},
                        }
                    ],
                }
            ),
        )
        TEST_CG._write(
            cls.root,
            "api/lib/leverage/credential_check.rb",
            "module Leverage\n  module CredentialCheck\n    def self.active?(id)\n      Task.exists?(id: id)\n    end\n  end\nend\n",
        )
        subprocess.run(["git", "-C", str(cls.root), "add", "."], check=True, capture_output=True)
        subprocess.run(
            ["git", "-C", str(cls.root), "commit", "-q", "-m", "add fixture extras"],
            check=True,
            capture_output=True,
        )
        cls.db = Path(cls._tmpdir.name) / "graph.sqlite"
        CG.ensure_fresh(cls.root, db_path=cls.db, force=True)

    @classmethod
    def tearDownClass(cls):
        cls._tmpdir.cleanup()

    def _req(self, method, params=None, req_id=1):
        msg = {"jsonrpc": "2.0", "id": req_id, "method": method}
        if params is not None:
            msg["params"] = params
        return MCP.handle_request(self.root, self.db, msg)

    def test_initialize_negotiation_capabilities_and_instructions(self):
        # Default / 2025-06-18 negotiation
        r1 = self._req("initialize", {"protocolVersion": "2025-06-18"})
        res1 = r1["result"]
        self.assertEqual(res1["protocolVersion"], "2025-06-18")
        self.assertEqual(res1["serverInfo"]["name"], "leverage-code-graph")
        self.assertTrue(res1["serverInfo"].get("title"))
        self.assertEqual(set(res1["capabilities"].keys()), {"tools", "resources", "prompts"})
        self.assertIn("graph_summary", res1["instructions"])
        self.assertIn("graph_trace_operation", res1["instructions"])

        # Backward compatibility with 2025-03-26 and 2024-11-05
        r2 = self._req("initialize", {"protocolVersion": "2025-03-26"})
        self.assertEqual(r2["result"]["protocolVersion"], "2025-03-26")
        r3 = self._req("initialize", {"protocolVersion": "2024-11-05"})
        self.assertEqual(r3["result"]["protocolVersion"], "2024-11-05")

        # Unsupported future version negotiates back to server's latest supported version
        r4 = self._req("initialize", {"protocolVersion": "2099-01-01"})
        self.assertEqual(r4["result"]["protocolVersion"], MCP.DEFAULT_PROTOCOL_VERSION)

        # Invalid / explicit null protocolVersion fails cleanly
        for bad_proto in ("   ", None, 123, "x" * 100):
            r5 = self._req("initialize", {"protocolVersion": bad_proto})
            self.assertEqual(r5["error"]["code"], -32602, f"Expected -32602 for {bad_proto!r}")

    def test_session_protocol_version_gating(self):
        import io

        # 2024-11-05 client must NOT receive 2025-03-26/2025-06-18-only fields
        msgs_2024 = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05"}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "graph_summary", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 4, "method": "resources/list"},
            {"jsonrpc": "2.0", "id": 5, "method": "prompts/list"},
        ]
        out_2024 = io.BytesIO()
        MCP.serve(
            self.root,
            self.db,
            stdin=io.BytesIO(("\n".join(json.dumps(m) for m in msgs_2024) + "\n").encode("utf-8")),
            stdout=out_2024,
        )
        r_2024 = [json.loads(line) for line in out_2024.getvalue().decode("utf-8").splitlines() if line.strip()]
        self.assertEqual(r_2024[0]["result"]["protocolVersion"], "2024-11-05")
        self.assertNotIn("title", r_2024[0]["result"]["serverInfo"])
        self.assertNotIn("instructions", r_2024[0]["result"])
        for t in r_2024[1]["result"]["tools"]:
            self.assertNotIn("title", t)
            self.assertNotIn("outputSchema", t)
            self.assertNotIn("annotations", t)
        self.assertNotIn("structuredContent", r_2024[2]["result"])
        self.assertTrue(all("title" not in r for r in r_2024[3]["result"]["resources"]))
        self.assertTrue(all("title" not in p for p in r_2024[4]["result"]["prompts"]))

        # 2025-03-26 client gets annotations & instructions, but NOT 2025-06-18-only fields
        msgs_03 = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "graph_summary", "arguments": {}}},
        ]
        out_03 = io.BytesIO()
        MCP.serve(
            self.root,
            self.db,
            stdin=io.BytesIO(("\n".join(json.dumps(m) for m in msgs_03) + "\n").encode("utf-8")),
            stdout=out_03,
        )
        r_03 = [json.loads(line) for line in out_03.getvalue().decode("utf-8").splitlines() if line.strip()]
        self.assertEqual(r_03[0]["result"]["protocolVersion"], "2025-03-26")
        self.assertNotIn("title", r_03[0]["result"]["serverInfo"])
        self.assertIn("instructions", r_03[0]["result"])
        for t in r_03[1]["result"]["tools"]:
            self.assertIn("annotations", t)
            self.assertNotIn("title", t)
            self.assertNotIn("outputSchema", t)
        self.assertNotIn("structuredContent", r_03[2]["result"])

    def test_broken_pipe_exits_serve_cleanly(self):
        # Real-pipe subprocess teardown must exit rc=0 with empty stderr (no CPython BufferedWriter traceback)
        proc = subprocess.Popen(
            [sys.executable, "-I", str(SERVER_SCRIPT), "--root", str(self.root), "--db", str(self.db)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        assert proc.stdin is not None and proc.stdout is not None and proc.stderr is not None
        proc.stdout.close()
        req = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "graph_summary", "arguments": {}}}) + "\n"
        try:
            proc.stdin.write(req.encode("utf-8"))
            proc.stdin.flush()
        except BrokenPipeError:
            pass
        proc.stdin.close()
        stderr = proc.stderr.read()
        rc = proc.wait(timeout=15)
        proc.stderr.close()
        self.assertEqual(rc, 0, f"Expected clean exit on BrokenPipeError, got rc={rc}, stderr={stderr!r}")
        self.assertEqual(stderr, b"", f"Unexpected stderr on BrokenPipeError: {stderr!r}")

    def test_symlinked_server_and_cli_launch_cleanly(self):
        with tempfile.TemporaryDirectory() as td:
            sym_server = Path(td) / "symlink_server.py"
            sym_cli = Path(td) / "symlink_cli.py"
            os.symlink(str(SERVER_SCRIPT), str(sym_server))
            os.symlink(str(CLI_SCRIPT), str(sym_cli))
            r_srv = subprocess.run([sys.executable, "-I", str(sym_server), "--help"], capture_output=True, text=True, check=False)
            self.assertEqual(r_srv.returncode, 0, r_srv.stderr)
            r_cli = subprocess.run([sys.executable, "-I", str(sym_cli), "--help"], capture_output=True, text=True, check=False)
            self.assertEqual(r_cli.returncode, 0, r_cli.stderr)

    def test_non_standard_json_constants_and_catalog_non_aliasing(self):
        import io

        # L3: NaN / Infinity rejected with -32700 Parse error
        for bad_json in (
            '{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":NaN}}\n',
            '{"jsonrpc":"2.0","id":2,"method":"ping","params":{"x":Infinity}}\n',
        ):
            out = io.BytesIO()
            MCP.serve(self.root, self.db, stdin=io.BytesIO(bad_json.encode("utf-8")), stdout=out)
            reply = json.loads(out.getvalue().decode("utf-8").strip())
            self.assertEqual(reply["error"]["code"], -32700)

        # L4: 2025-06-18 catalog responses must not alias global dicts
        tools_copy = self._req("tools/list")["result"]["tools"]
        self.assertIsNot(tools_copy[0], MCP.TOOLS[0])
        tools_copy[0]["title"] = "MUTATED"
        self.assertNotEqual(MCP.TOOLS[0]["title"], "MUTATED")
        res_copy = self._req("resources/list")["result"]["resources"]
        self.assertIsNot(res_copy[0], MCP.RESOURCES[0])
        prompts_copy = self._req("prompts/list")["result"]["prompts"]
        self.assertIsNot(prompts_copy[0], MCP.PROMPTS[0])

    def test_all_tools_have_readonly_annotations_and_valid_structured_content(self):
        tools_res = self._req("tools/list")["result"]["tools"]
        self.assertEqual(len(tools_res), 12)
        for tool in tools_res:
            ann = tool.get("annotations")
            self.assertIsInstance(ann, dict, f"{tool['name']} missing annotations")
            self.assertTrue(ann["readOnlyHint"], f"{tool['name']} must set readOnlyHint=True")
            self.assertFalse(ann["destructiveHint"], f"{tool['name']} must set destructiveHint=False")
            self.assertTrue(ann["idempotentHint"], f"{tool['name']} must set idempotentHint=True")
            self.assertFalse(ann["openWorldHint"], f"{tool['name']} must set openWorldHint=False")
            self.assertTrue(ann.get("title"), f"{tool['name']} missing annotation title")
            self.assertIn("outputSchema", tool, f"{tool['name']} missing outputSchema")

        # Exercise all 12 tools (plus not-found cases) and verify structuredContent matches outputSchema
        calls = [
            ("graph_summary", {}),
            ("graph_search", {"query": "claim"}),
            ("graph_inspect", {"target": "claim_next_task"}),
            ("graph_inspect", {"target": "does_not_exist_xyz"}),
            ("graph_neighbors", {"target": "op:claim_next_task", "depth": 1}),
            ("graph_impact", {"targets": ["api/lib/leverage/transitions/entries/claim.rb"]}),
            ("graph_changed_impact", {"base": "HEAD"}),
            ("graph_trace_operation", {"target": "claim_next_task"}),
            ("graph_trace_operation", {"target": "no_such_op"}),
            ("graph_trace_requirement", {"target": "FR-001"}),
            ("graph_trace_event", {"target": "task.claimed"}),
            ("graph_trace_table", {"target": "tasks"}),
            ("graph_path", {"source": "op:claim_next_task", "target": "table:api:tasks"}),
            ("graph_path", {"source": "zzz_never_exists_xyz", "target": "op:claim_next_task"}),
            ("graph_path", {"source": "op:claim_next_task", "target": "zzz_never_exists_xyz"}),
            ("graph_path", {"source": "op:claim_next_task", "target": "op:claim_next_task"}),
            ("graph_path", {"source": "op:claim_next_task", "target": "table:api:tasks", "max_depth": 1}),
            ("graph_unit_deps", {}),
        ]
        for tool_name, args in calls:
            reply = self._req("tools/call", {"name": tool_name, "arguments": args})
            self.assertNotIn("error", reply, f"{tool_name} returned JSON-RPC error: {reply}")
            res = reply["result"]
            self.assertFalse(res["isError"], f"{tool_name} unexpectedly set isError=True")
            self.assertTrue(res["content"][0]["text"])
            self.assertIn("structuredContent", res, f"{tool_name} missing structuredContent")
            _assert_matches_output_schema(
                self,
                MCP.TOOLS_BY_NAME[tool_name]["outputSchema"],
                res["structuredContent"],
                f"{tool_name}({args})",
            )

        # Verify graph_search format="json" text matches structuredContent (M3)
        sr = self._req("tools/call", {"name": "graph_search", "arguments": {"query": "claim", "format": "json"}})["result"]
        self.assertEqual(json.loads(sr["content"][0]["text"]), sr["structuredContent"])

        # Verify fixture extras surfaced in structuredContent
        ev_sc = self._req("tools/call", {"name": "graph_trace_event", "arguments": {"target": "task.claimed"}})["result"]["structuredContent"]
        self.assertIn("api/contract/traces/01-sample.json", ev_sc["golden_traces"])
        tbl_sc = self._req("tools/call", {"name": "graph_trace_table", "arguments": {"target": "tasks"}})["result"]["structuredContent"]
        api_tasks = next(t for t in tbl_sc["tables"] if t["table"]["id"] == "table:api:tasks")
        self.assertIn("file:api/lib/leverage/credential_check.rb", api_tasks["referenced_by"])

    def test_resources_and_templates(self):
        static_res = self._req("resources/list")["result"]["resources"]
        uris = {r["uri"] for r in static_res}
        self.assertEqual(
            uris,
            {"leverage-graph://summary", "leverage-graph://unit-deps", "leverage-graph://status"},
        )

        tpl_res = self._req("resources/templates/list")["result"]["resourceTemplates"]
        tpls = {t["uriTemplate"] for t in tpl_res}
        self.assertEqual(
            tpls,
            {
                "leverage-graph://op/{operation_id}",
                "leverage-graph://req/{requirement_id}",
                "leverage-graph://event/{event_type}",
                "leverage-graph://table/{table_name}",
                "leverage-graph://node/{target}",
            },
        )

        # Read static resources
        sum_r = self._req("resources/read", {"uri": "leverage-graph://summary"})["result"]["contents"][0]
        self.assertEqual(sum_r["mimeType"], "text/markdown")
        self.assertIn("Leverage Code Graph", sum_r["text"])

        ud_r = self._req("resources/read", {"uri": "leverage-graph://unit-deps"})["result"]["contents"][0]
        self.assertEqual(ud_r["mimeType"], "text/markdown")
        self.assertIn("AR-005", ud_r["text"])

        st_r = self._req("resources/read", {"uri": "leverage-graph://status"})["result"]["contents"][0]
        self.assertEqual(st_r["mimeType"], "application/json")
        self.assertIn("nodes_by_kind", json.loads(st_r["text"]))

        # Read templated resources (including percent-encoded file path)
        for uri in (
            "leverage-graph://op/claim_next_task",
            "leverage-graph://req/FR-001",
            "leverage-graph://event/task.claimed",
            "leverage-graph://table/tasks",
            "leverage-graph://node/api%2Flib%2Fleverage%2Ftransitions%2Fentries%2Fclaim.rb",
        ):
            r = self._req("resources/read", {"uri": uri})
            self.assertNotIn("error", r, f"Failed reading {uri}: {r}")
            body = json.loads(r["result"]["contents"][0]["text"])
            self.assertTrue(body["found"], f"Expected found=True for {uri}")

        # Missing target, partial prefix (exact-only, no FTS5 fuzzy fallback), & unknown scheme return -32002 with data.uri
        for bad_uri in (
            "leverage-graph://op/nonexistent_op",
            "leverage-graph://op/claim_next_tas",
            "leverage-graph://req/FR-00",
            "leverage-graph://event/task.claime",
            "leverage-graph://table/task",
            "leverage-graph://node/a",
            "leverage-graph://unknown/foo",
            "file:///etc/passwd",
            "leverage-graph://",
        ):
            err = self._req("resources/read", {"uri": bad_uri})["error"]
            self.assertEqual(err["code"], -32002, f"Expected -32002 for {bad_uri}")
            self.assertEqual(err["data"]["uri"], bad_uri)

        # Malformed uri parameter (including percent-encoded control chars) returns -32602
        for malformed in (
            None,
            "",
            "   ",
            123,
            "leverage-graph://summary\n",
            "leverage-graph://op/claim_next_task%0A",
            "leverage-graph://node/%00",
            "leverage-graph://" + "a" * 3000,
        ):
            err = self._req("resources/read", {"uri": malformed})["error"]
            self.assertEqual(err["code"], -32602, f"Expected -32602 for {malformed!r}")

        # Unknown route/scheme or malformed URI must NOT open/refresh SQLite (M4)
        import unittest.mock

        with unittest.mock.patch.object(CG, "CodeGraphQuery", side_effect=AssertionError("SQLite must not open")):
            self.assertEqual(self._req("resources/read", {"uri": "leverage-graph://bogus/foo"})["error"]["code"], -32002)
            self.assertEqual(self._req("resources/read", {"uri": "file:///etc/passwd"})["error"]["code"], -32002)
            self.assertEqual(self._req("resources/read", {"uri": "leverage-graph://op/bad%0A"})["error"]["code"], -32602)

    def test_prompts_list_get_and_validation(self):
        prompts = self._req("prompts/list")["result"]["prompts"]
        names = {p["name"] for p in prompts}
        self.assertEqual(names, {"trace-operation", "blast-radius", "audit-requirement", "pr-review-impact"})

        # Valid prompt renderings
        p1 = self._req("prompts/get", {"name": "trace-operation", "arguments": {"operation": "claim_next_task"}})["result"]
        self.assertIn("claim_next_task", p1["messages"][0]["content"]["text"])
        self.assertIn("graph_trace_operation", p1["messages"][0]["content"]["text"])

        p2 = self._req("prompts/get", {"name": "blast-radius", "arguments": {"target": "task.claimed", "depth": "3"}})["result"]
        self.assertIn('"depth": 3', p2["messages"][0]["content"]["text"])

        p3 = self._req("prompts/get", {"name": "audit-requirement", "arguments": {"requirement": "FR-001"}})["result"]
        self.assertIn("graph_trace_requirement", p3["messages"][0]["content"]["text"])

        p4 = self._req("prompts/get", {"name": "pr-review-impact"})["result"]
        self.assertIn("origin/main", p4["messages"][0]["content"]["text"])

        # Validation failures (including Unicode superscript digits, control chars, backticks, explicit null) return -32602
        bad_cases = [
            {"name": "unknown-prompt"},
            {"name": "trace-operation", "arguments": {}},
            {"name": "trace-operation", "arguments": {"operation": "   "}},
            {"name": "trace-operation", "arguments": {"operation": "foo\nbar"}},
            {"name": "trace-operation", "arguments": {"operation": "foo\u2028bar"}},
            {"name": "trace-operation", "arguments": {"operation": "foo\u2029bar"}},
            {"name": "trace-operation", "arguments": {"operation": "foo\u0085bar"}},
            {"name": "trace-operation", "arguments": {"operation": "foo`bar"}},
            {"name": "trace-operation", "arguments": {"operation": "x", "extra": "y"}},
            {"name": "blast-radius", "arguments": {"target": "tasks", "depth": "99"}},
            {"name": "blast-radius", "arguments": {"target": "tasks", "depth": "\u00b2"}},
            {"name": "blast-radius", "arguments": {"target": "tasks", "depth": None}},
            {"name": "pr-review-impact", "arguments": {"base": "--exec=bad"}},
            {"name": "pr-review-impact", "arguments": {"base": 'origin/main", "x": "'}},
            {"name": "trace-operation", "arguments": "not-a-dict"},
        ]
        for params in bad_cases:
            err = self._req("prompts/get", params)["error"]
            self.assertEqual(err["code"], -32602, f"Expected -32602 for {params}")

        # Quoted strings are safely JSON-serialized inside prompt text (H2)
        p_quoted = self._req("prompts/get", {"name": "trace-operation", "arguments": {"operation": 'claim"x'}})["result"]
        self.assertIn(json.dumps({"target": 'claim"x'}), p_quoted["messages"][0]["content"]["text"])

    def test_live_subprocess_stdio_jsonl_and_lsp_from_outside_repo(self):
        with tempfile.TemporaryDirectory() as other_cwd:
            # 1. JSONL session launched from an unrelated cwd (tests default_root resolution too)
            msgs = [
                {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}},
                {"jsonrpc": "2.0", "method": "notifications/initialized"},
                {"jsonrpc": "2.0", "id": 2, "method": "resources/read", "params": {"uri": "leverage-graph://status"}},
                {"jsonrpc": "2.0", "id": 3, "method": "prompts/get", "params": {"name": "pr-review-impact"}},
            ]
            proc = subprocess.run(
                [sys.executable, "-I", str(SERVER_SCRIPT), "--root", str(self.root), "--db", str(self.db)],
                input=("\n".join(json.dumps(m) for m in msgs) + "\n").encode("utf-8"),
                cwd=other_cwd,
                capture_output=True,
                check=True,
            )
            self.assertEqual(proc.stderr, b"")
            replies = [json.loads(line) for line in proc.stdout.decode("utf-8").splitlines() if line.strip()]
            self.assertEqual([r["id"] for r in replies], [1, 2, 3])
            self.assertEqual(replies[0]["result"]["protocolVersion"], "2025-06-18")
            self.assertIn("nodes_by_kind", json.loads(replies[1]["result"]["contents"][0]["text"]))

            # 2. Content-Length framed LSP-style session
            body = json.dumps({"jsonrpc": "2.0", "id": 7, "method": "ping"}).encode("utf-8")
            proc_lsp = subprocess.run(
                [sys.executable, "-I", str(SERVER_SCRIPT), "--root", str(self.root), "--db", str(self.db)],
                input=f"Content-Length: {len(body)}\r\n\r\n".encode("ascii") + body,
                cwd=other_cwd,
                capture_output=True,
                check=True,
            )
            self.assertEqual(proc_lsp.stderr, b"")
            self.assertTrue(proc_lsp.stdout.startswith(b"Content-Length: "))
            self.assertIn(b'"id":7', proc_lsp.stdout)


class ClientConfigParityTests(unittest.TestCase):
    """AR-002 parity guard: ensure all committed MCP client configs agree and stay valid."""

    EXPECTED_SERVER_NAME = "leverage-code-graph"
    EXPECTED_SCRIPT_REL = "mcp/code-graph/server.py"

    def test_entrypoint_scripts_exist_and_are_executable(self):
        self.assertTrue(SERVER_SCRIPT.is_file())
        self.assertTrue(CLI_SCRIPT.is_file())
        self.assertTrue(os.access(SERVER_SCRIPT, os.X_OK), "mcp/code-graph/server.py must be executable")
        self.assertTrue(os.access(CLI_SCRIPT, os.X_OK), "mcp/code-graph/cli.py must be executable")
        self.assertEqual(CG.default_repo_root(), str(REPO_ROOT.resolve()))

    def test_all_four_client_configs_match_server_entrypoint(self):
        # 1. Claude Code / standard .mcp.json
        mcp_json = json.loads((REPO_ROOT / ".mcp.json").read_text(encoding="utf-8"))
        claude_entry = mcp_json["mcpServers"][self.EXPECTED_SERVER_NAME]
        self.assertEqual(claude_entry["type"], "stdio")
        self.assertEqual(claude_entry["command"], "python3")
        self.assertEqual(claude_entry["args"], ["-I", f"${{CLAUDE_PROJECT_DIR:-.}}/{self.EXPECTED_SCRIPT_REL}"])

        # 2. OpenCode opencode.json
        oc_json = json.loads((REPO_ROOT / "opencode.json").read_text(encoding="utf-8"))
        self.assertEqual(oc_json.get("$schema"), "https://opencode.ai/config.json")
        oc_entry = oc_json["mcp"][self.EXPECTED_SERVER_NAME]
        self.assertEqual(oc_entry["type"], "local")
        self.assertTrue(oc_entry["enabled"])
        self.assertEqual(oc_entry["command"], ["python3", "-I", self.EXPECTED_SCRIPT_REL])

        # 3. Cursor .cursor/mcp.json
        cursor_json = json.loads((REPO_ROOT / ".cursor/mcp.json").read_text(encoding="utf-8"))
        cursor_entry = cursor_json["mcpServers"][self.EXPECTED_SERVER_NAME]
        self.assertEqual(cursor_entry["command"], "python3")
        self.assertEqual(cursor_entry["args"], ["-I", f"${{workspaceFolder}}/{self.EXPECTED_SCRIPT_REL}"])

        # 4. VS Code .vscode/mcp.json
        vscode_json = json.loads((REPO_ROOT / ".vscode/mcp.json").read_text(encoding="utf-8"))
        vscode_entry = vscode_json["servers"][self.EXPECTED_SERVER_NAME]
        self.assertEqual(vscode_entry["type"], "stdio")
        self.assertEqual(vscode_entry["command"], "python3")
        self.assertEqual(vscode_entry["args"], ["-I", f"${{workspaceFolder}}/{self.EXPECTED_SCRIPT_REL}"])

        # Verify .gitignore explicitly allows .vscode/mcp.json
        gitignore_lines = (REPO_ROOT / ".gitignore").read_text(encoding="utf-8").splitlines()
        self.assertIn("!.vscode/mcp.json", gitignore_lines)


if __name__ == "__main__":
    unittest.main()
