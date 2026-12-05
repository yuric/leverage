### Added

- Every builder run on a task now has a run record, and an agent the app
  runs records its transcript as it works: prompts, the agent's text, and
  the tool calls and results its tool's output shows. After a limit or a
  sign-out the next run's briefing lists the earlier runs with links to
  their transcripts, which it may open without asking the interrupted
  model anything. The task page shows the runs and a Transcript button
  beside each interruption (FR-199 to FR-204).
