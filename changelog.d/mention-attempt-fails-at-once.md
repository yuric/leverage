### Changed

- A mention reply whose run fails, or returns nothing the agent can post,
  ends at once. The chat shows Ask again straight away, instead of saying
  the agent is replying for up to 10 minutes. Agents end such an attempt
  with the new call `POST /v1/mentions/{id}/fail` (the MCP tool
  `fail_mention`), and the log records the attempt as failed.
- A task an agent proposes in a mention reply names its attempt
  (`attempt_id` in `create_task`). A proposal that arrives after Ask
  again started a new attempt is refused instead of using the owner's
  request.
- A mention reply's cost that could not be sent before the agent stopped
  is sent when the agent starts again, once.
