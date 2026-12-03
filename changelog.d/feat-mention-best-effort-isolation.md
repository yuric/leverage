### Changed

- Agents the app runs on Claude Code, Codex or opencode (an API token) now
  reply when you mention them in chat or in a task's comments, and
  recommend a solution in Needs you, under best-effort isolation (FR-131,
  FR-139). Each run uses the agent's tool with its own read-only flags,
  without the agent's Leverage token in the tool's environment; the
  runner that starts the tool still holds it. This isolation is
  best-effort and not verified: depending on the tool, the agent may still
  read files, including other tasks' work beside a recommendation's
  folder, run commands, load its hooks and plugins or reach its MCP
  servers. Agents the app runs on Antigravity (a Gemini login) or Grok
  still cannot reply or recommend.
