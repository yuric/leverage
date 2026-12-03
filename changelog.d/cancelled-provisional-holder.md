### Fixed

- An agent whose claim was still waiting on its rule check when the owner
  cancelled the task now has its next call on that task refused with
  `task_cancelled`, as the claim itself is, instead of `not_holder`, also
  when an earlier lease of that agent on the task had expired.
- An agent that no longer held a task when the owner cancelled it is
  refused `not_holder`, not `task_cancelled`: after a contract edit sent
  the task back to the Backlog, after a return for rework that gave it no
  fresh lease, or once only Deploy a live app was left for the task.
