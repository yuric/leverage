### Fixed

- An agent whose claim was still waiting on its rule check when the owner
  cancelled the task now has its next call on that task refused with
  `task_cancelled`, as the claim itself is, instead of `not_holder`.
