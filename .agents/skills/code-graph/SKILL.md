---
name: code-graph
description: Query Leverage's local code and contract graph before scanning files with grep. Traces HTTP operations, state-machine commands, events, PostgreSQL tables, Swift clients, PRD requirements, ADRs, and change blast radius across Ruby, Swift, Python, and docs.
---

# Query the Leverage code graph

Leverage has a zero-dependency local code and contract graph in
[mcp/code-graph/](../../../mcp/code-graph/README.md), cached in gitignored
`.code-graph/graph.sqlite`. Every query checks tracked-file freshness
automatically and rebuilds the index atomically in place when needed.

Use the graph **first** when orienting in the repository, tracing a feature
across the Ruby API and Swift Mac app, checking what a requirement or table
touches, or finding the exact tests to run for a change.

## Native MCP server (preferred when connected)

If your agent client loaded the project MCP config (`.mcp.json`,
`opencode.json`, `.cursor/mcp.json`, or `.vscode/mcp.json`), call the native
read-only `leverage-code-graph` MCP tools directly:

- `graph_summary`, `graph_search`, `graph_inspect`, `graph_neighbors`
- `graph_impact`, `graph_changed_impact`, `graph_unit_deps`, `graph_path`
- `graph_trace_operation`, `graph_trace_requirement`, `graph_trace_event`,
  `graph_trace_table`

The server also exposes `leverage-graph://` resources (`summary`, `unit-deps`,
`status`, `op/{id}`, `req/{id}`, `event/{type}`, `table/{name}`,
`node/{target}`) and prompts (`trace-operation`, `blast-radius`,
`audit-requirement`, `pr-review-impact`). To launch manually:

```bash
python3 -I mcp/code-graph/server.py
```

## CLI queries (fallback when MCP is not attached)

Run from the repository root with `python3 -I` (add `--json` for structured
JSON output):

```bash
# 1. Orient in a fresh session: code units, AR-005 rules, contract totals, hubs
python3 -I mcp/code-graph/cli.py summary

# 2. Trace an HTTP operation end to end (route -> controller -> command ->
#    transition entry -> events -> hooks -> holds -> tables -> schemas -> Swift -> tests)
python3 -I mcp/code-graph/cli.py trace-op claim_next_task

# 3. Trace a PRD requirement across ADRs, API, Mac, docs, tests, and 1-hop untagged callers
python3 -I mcp/code-graph/cli.py trace-req FR-213

# 4. Trace an event type across payload schemas, emitters, readers, golden traces, and tests
python3 -I mcp/code-graph/cli.py trace-event task.claimed

# 5. Trace a PostgreSQL table across columns, foreign keys, models, and callers
python3 -I mcp/code-graph/cli.py trace-table tasks

# 6. Compute blast radius and tests to run before editing a file or symbol
python3 -I mcp/code-graph/cli.py impact api/lib/leverage/transitions/entries/claim.rb

# 7. Compute blast radius for everything changed on the current branch
python3 -I mcp/code-graph/cli.py changed-impact --base origin/main

# 8. Search across symbols, files, operations, commands, events, tables, ADRs
python3 -I mcp/code-graph/cli.py search "board_read" --limit 15

# 9. Inspect one node and all grouped inbound/outbound edges
python3 -I mcp/code-graph/cli.py inspect Leverage::Transitions::Entries::Claim

# 10. Find shortest path between any two nodes
python3 -I mcp/code-graph/cli.py path FR-213 mac/Sources/LeverageKit/AgentClient.swift

# 11. Compare declared AR-005 dependency directions with observed imports
python3 -I mcp/code-graph/cli.py unit-deps
```

## Rules to keep in mind

- Never commit `.code-graph/` (it is a derived cache listed in `.gitignore`).
- The graph speeds up discovery; always read the actual source or contract
  files before making claims or edits ("Verify before you claim" in
  [AGENTS.md](../../../AGENTS.md)).
- Run `python3 -I mcp/code-graph/cli.py build --force` if you want an explicit
  full rebuild.
