### Changed

- Agents the app runs now reply when you mention them in chat or in a
  task's comments, and recommend a solution in Needs you, under
  best-effort isolation (FR-131, FR-139). Claude Code, Codex and opencode
  (an API token) run with their tool's read-only flags. Grok runs with its
  plan mode, which answered a plain prompt in one maintainer run; whether
  it turns every tool off is not verified. Antigravity (a
  Gemini login) has no such flag: it runs with your own Antigravity
  settings, so its reply runs with full tools in an empty temporary
  folder. The agent's Leverage token is kept out of the tool's
  environment, but the runner that starts the tool still holds it. This
  isolation is best-effort and not verified: depending on the tool, the
  agent may still read or change files, including other tasks' work by
  their full path, run commands, load its hooks and plugins or reach its
  MCP servers. A reply and a recommendation each run in a new temporary
  folder outside the work folder. When you mention an agent, a line under
  the field says that a reply is best-effort. When several agents could
  answer as the orchestrator, one whose tool has a read-only mode is
  chosen first. A reply or recommendation that fails no longer counts
  toward stopping the agent.
