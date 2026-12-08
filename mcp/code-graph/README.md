# Leverage Code & Contract Graph MCP Server

Read-only local Model Context Protocol (MCP 2025-06-18) server and CLI that
indexes the Leverage repository into a gitignored SQLite graph so AI coding
agents can navigate cross-language code, contracts, schemas, requirements, and
tests without broad file scans.

Zero external dependencies: requires only Python 3 (standard library) and
`git`. Derived cache lives in `.code-graph/graph.sqlite` and refreshes
automatically on every query when tracked files change (~87 ms warm check;
~5.8 s cold build).

> **Not Leverage's product MCP server:** this package is repository developer
> tooling for working *on* Leverage. The shipped Mac product MCP server lives
> in `mac/Sources/LeverageMCP/`.

## Package layout

```text
mcp/code-graph/
├── README.md                    # This guide
├── server.py                    # Executable MCP stdio entrypoint
├── cli.py                       # Executable CLI entrypoint
├── code_graph/
│   ├── engine.py                # Hardened SQLite cache, extractors, queries, CLI
│   ├── loader.py                # Isolated-mode (python3 -I) safe module loader
│   └── mcp/
│       ├── transport.py         # Bounded JSON-RPC 2.0 stdio transport (JSONL + Content-Length)
│       ├── tools.py             # 12 read-only annotated tools + structuredContent
│       ├── resources.py         # 3 static resources + 5 URI resource templates
│       ├── prompts.py           # 4 curated workflow prompts
│       └── server.py            # Protocol router + server instructions
└── tests/
    ├── test_code_graph.py       # Graph engine, security, concurrency, and framing tests
    └── test_mcp_server.py       # MCP 2025-06-18 capabilities & client config parity tests
```

## Client setup

### Auto-discovered clients (zero manual setup)

The repository commits verified project-level configs for four major local MCP
clients:

| Client | Committed config | Notes |
|--------|------------------|-------|
| **Claude Code** | [`.mcp.json`](../../.mcp.json) | Approve the project MCP server once on first launch; LeverageRunner runs pass `--strict-mcp-config` so automated test runs stay isolated. |
| **OpenCode** | [`opencode.json`](../../opencode.json) | Run `/mcp` inside OpenCode to verify `leverage-code-graph` is connected. |
| **Cursor** | [`.cursor/mcp.json`](../../.cursor/mcp.json) | Enable `leverage-code-graph` under Cursor Settings → Tools & MCP. |
| **VS Code / Copilot** | [`.vscode/mcp.json`](../../.vscode/mcp.json) | Trust the workspace and start `leverage-code-graph` from the MCP view. |

### Codex (`~/.codex/config.toml` or `.codex/config.toml`)

```toml
[mcp_servers.leverage-code-graph]
command = "python3"
args = ["-I", "mcp/code-graph/server.py"]
```

### Gemini CLI (`.gemini/settings.json`) & Antigravity

```json
{
  "mcpServers": {
    "leverage-code-graph": {
      "command": "python3",
      "args": ["-I", "mcp/code-graph/server.py"]
    }
  }
}
```

If your host launches from outside the repository root, pass an absolute path
to `mcp/code-graph/server.py` (for example `/Users/someone/leverage/mcp/code-graph/server.py`);
`server.py` resolves the repository root automatically from its own location.

## MCP capabilities (2025-06-18, with 2025-03-26 fallback)

The server sends concise `instructions` during `initialize`, marks every tool
with MCP read-only annotations (`readOnlyHint: true`, `destructiveHint: false`,
`idempotentHint: true`, `openWorldHint: false`), and returns both human-readable
text (`content`) and typed JSON objects (`structuredContent`) matching each
tool's `outputSchema`.

### Tools (12)

| Tool | Purpose |
|------|---------|
| `graph_summary` | High-level map: code units, AR-005 import rules, contract totals, and hub files. |
| `graph_search` | FTS5 + symbol search across files, Ruby/Swift/Python symbols, ops, events, tables, requirements, ADRs, and rules. |
| `graph_inspect` | Inspect any node with grouped inbound and outbound edges. |
| `graph_neighbors` | Traverse inbound, outbound, or bidirectional neighbors up to 4 hops. |
| `graph_impact` | Cross-layer blast radius (units, ops, commands, events, tables, generated files, golden traces, and tests) for one or more targets. |
| `graph_changed_impact` | Blast radius and tests to run for files modified relative to a git base ref (default `origin/main`). |
| `graph_trace_operation` | Trace an HTTP operation across route, controller, command, transition entry, events, hooks, holds, tables, direct & nested OpenAPI schemas, Swift callers, downstream Swift users, requirements, and tests. |
| `graph_trace_requirement` | Trace a PRD requirement (`FR-xxx`, `NFR-xxx`, `HA-xx`) across ADRs, explicitly cited units, tests, and 1-hop untagged dependents. |
| `graph_trace_event` | Trace a contract event across payload schemas, emitting commands/entries, readers, golden traces, and tests. |
| `graph_trace_table` | Trace a PostgreSQL table across columns, inbound/outbound foreign keys, ActiveRecord models, and callers. |
| `graph_path` | Find the shortest path between any two graph nodes. |
| `graph_unit_deps` | Compare declared AR-005 code-unit directions against observed imports and API calls. |

### Resources & URI templates

Static resources (`resources/list`):

- `leverage-graph://summary` (`text/markdown`) — repository map and top hubs
- `leverage-graph://unit-deps` (`text/markdown`) — declared vs. observed AR-005 unit imports
- `leverage-graph://status` (`application/json`) — cache metadata, HEAD SHA, and node/edge counts

Resource templates (`resources/templates/list`):

- `leverage-graph://op/{operation_id}` — full JSON operation trace
- `leverage-graph://req/{requirement_id}` — full JSON PRD requirement trace
- `leverage-graph://event/{event_type}` — full JSON contract event trace
- `leverage-graph://table/{table_name}` — full JSON PostgreSQL table trace
- `leverage-graph://node/{target}` — full JSON node inspection

### Prompts (4)

- `trace-operation` (`operation`) — vertical implementation brief workflow
- `blast-radius` (`target`, optional `depth`) — cross-layer refactor checklist workflow
- `audit-requirement` (`requirement`) — PRD requirement compliance audit workflow
- `pr-review-impact` (optional `base`) — branch diff blast-radius and AR-005 check workflow

## Direct CLI usage

Agents without MCP (or humans in a terminal) can run the exact same queries
directly via `cli.py` (add `--json` for structured output):

```bash
python3 -I mcp/code-graph/cli.py summary
python3 -I mcp/code-graph/cli.py trace-op heartbeat_task
python3 -I mcp/code-graph/cli.py trace-event task.done
python3 -I mcp/code-graph/cli.py trace-table jobs
python3 -I mcp/code-graph/cli.py trace-req FR-207
python3 -I mcp/code-graph/cli.py impact api/contract/openapi.json
python3 -I mcp/code-graph/cli.py changed-impact --base origin/main
python3 -I mcp/code-graph/cli.py unit-deps
python3 -I mcp/code-graph/cli.py build --force
```

## Security & cache design

- **Isolated imports (`python3 -I`):** entrypoints strip untrusted directories
  from `sys.path`, disable `.pyc` bytecode writes, and load internal modules by
  real path under private hashed module names.
- **Symlink & descriptor pinning:** repository reads and SQLite cache
  publication pin directory descriptors with `O_NOFOLLOW`, build fresh caches
  in memory, serialize WAL bytes, and publish atomically under file locks.
- **Bounded stdio transport:** rejects frames > 1 MiB, headers > 8 KiB, > 64
  headers, or JSON nesting > 64 levels, and never writes logs to `stdout`.
- **Never commit `.code-graph/`:** it is a local derived cache listed in
  [`.gitignore`](../../.gitignore).

## Self-tests

Run both suites from the repository root:

```bash
python3 -I mcp/code-graph/tests/test_code_graph.py
python3 -I mcp/code-graph/tests/test_mcp_server.py
```
