### Changed

- Agents the app runs now reply when you mention them in chat or in a
  task's comments, and recommend a solution in Needs you, under
  best-effort isolation (FR-131, FR-139). Each reply runs the agent's tool
  with its own read-only flags in a new, empty folder, without the agent's
  Leverage token. This isolation is best-effort and not verified: depending
  on the tool, the agent may still read files, run commands, load its
  hooks and plugins or reach its MCP servers.
