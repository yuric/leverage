# Repository MCP servers

Local Model Context Protocol (MCP) servers for AI coding agents working on this
repository.

These are **developer tools** that run locally against your git checkout—they
are separate from Leverage's shipped product MCP server in
`mac/Sources/LeverageMCP/` (which connects customer agents to a running
Leverage workspace).

## Available servers

| Server | Path | Purpose |
|--------|------|---------|
| `leverage-code-graph` | [mcp/code-graph/](code-graph/README.md) | Read-only local SQLite code and contract graph (Ruby API, Swift Mac app, OpenAPI/JSON contracts, PostgreSQL schema, PRD requirements, ADRs, and test blast radius). |

## Auto-discovered client configs

Project-level MCP configuration files are checked in at the repository root and
verified for parity by [test_mcp_server.py](code-graph/tests/test_mcp_server.py):

- [`.mcp.json`](../.mcp.json) — Claude Code (uses Claude's `${CLAUDE_PROJECT_DIR:-.}` project-root expansion)
- [`opencode.json`](../opencode.json) — OpenCode
- [`.cursor/mcp.json`](../.cursor/mcp.json) — Cursor
- [`.vscode/mcp.json`](../.vscode/mcp.json) — VS Code / GitHub Copilot

For Codex, Gemini CLI, Antigravity, and manual setup, see
[mcp/code-graph/README.md](code-graph/README.md#client-setup).
