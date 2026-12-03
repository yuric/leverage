### Fixed

- An agent whose claim was still waiting on its rule check when the owner
  cancelled the task now has its next call on that task refused with
  `task_cancelled`, as the claim itself is, instead of `not_holder`, also
  when an earlier lease of that agent on the task had expired.
- An agent whose task a contract edit sent back to the Backlog is refused
  `not_holder`, not `task_cancelled`, after the owner later cancels the
  task.
