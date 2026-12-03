### Changed

- A mention reply whose run fails, or returns nothing the agent can post,
  ends at once. The chat shows Ask again straight away, instead of saying
  the agent is replying for up to 10 minutes. Agents end such an attempt
  with the new call `POST /v1/mentions/{id}/fail` (the MCP tool
  `fail_mention`), and the log records the attempt as failed.
