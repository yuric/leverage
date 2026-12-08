---
name: code-graph
description: Query Leverage's local code and contract graph before scanning files with grep. Traces HTTP operations, state-machine commands, events, PostgreSQL tables, Swift clients, PRD requirements, ADRs, and change blast radius across Ruby, Swift, Python, and docs.
---

# Query the Leverage code graph

Leverage has a zero-dependency local code and contract graph built by
`scripts/code_graph.py` and cached in gitignored `.code-graph/graph.sqlite`.
Every query checks tracked-file freshness automatically and rebuilds the index
atomically in place when needed.

Use the graph **first** when orienting in the repository, tracing a feature
across the Ruby API and Swift Mac app, checking what a requirement or table
touches, or finding the exact tests to run for a change.

## Common queries

Run from the repository root with `python3 -I` (add `--json` for structured
JSON output):

```bash
# 1. Orient in a fresh session: code units, AR-005 rules, contract totals, hubs
python3 -I scripts/code_graph.py summary

# 2. Trace an HTTP operation end to end (route -> controller -> command ->
#    transition entry -> events -> hooks -> holds -> tables -> Swift -> tests)
python3 -I scripts/code_graph.py trace-op claim_next_task

# 3. Trace a PRD requirement across ADRs, API, Mac, docs, and tests
python3 -I scripts/code_graph.py trace-req FR-213

# 4. Trace an event type across payload schemas, emitters, readers, and tests
python3 -I scripts/code_graph.py trace-event task.claimed

# 5. Trace a PostgreSQL table across columns, foreign keys, models, and callers
python3 -I scripts/code_graph.py trace-table tasks

# 6. Compute blast radius and tests to run before editing a file or symbol
python3 -I scripts/code_graph.py impact api/lib/leverage/transitions/entries/claim.rb

# 7. Compute blast radius for everything changed on the current branch
python3 -I scripts/code_graph.py changed-impact --base origin/main

# 8. Search across symbols, files, operations, commands, events, tables, ADRs
python3 -I scripts/code_graph.py search "board_read" --limit 15

# 9. Inspect one node and all grouped inbound/outbound edges
python3 -I scripts/code_graph.py inspect Leverage::Transitions::Entries::Claim

# 10. Find shortest path between any two nodes
python3 -I scripts/code_graph.py path FR-213 mac/Sources/LeverageKit/AgentClient.swift

# 11. Compare declared AR-005 dependency directions with observed imports
python3 -I scripts/code_graph.py unit-deps
```

## Optional MCP server

Any MCP-capable client (Claude Code, Codex, Antigravity, Cursor) can attach the
read-only stdio server directly with no extra packages:

```bash
python3 -I scripts/code_graph_mcp.py
```

It exposes `graph_summary`, `graph_search`, `graph_inspect`, `graph_neighbors`,
`graph_impact`, `graph_changed_impact`, `graph_trace_operation`,
`graph_trace_requirement`, `graph_trace_event`, `graph_trace_table`,
`graph_path`, and `graph_unit_deps`.

## Rules to keep in mind

- Never commit `.code-graph/` (it is a derived cache listed in `.gitignore`).
- The graph speeds up discovery; always read the actual source or contract
  files before making claims or edits ("Verify before you claim" in
  [AGENTS.md](../../../AGENTS.md)).
- Run `python3 -I scripts/code_graph.py build --force` if you want an explicit
  full rebuild.
