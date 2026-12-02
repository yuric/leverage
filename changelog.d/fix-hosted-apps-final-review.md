### Changed

- Hosted apps: while the server has no hosting receipt key in
  `LEVERAGE_HOSTING_KEYS`, Add task, Complete contract and Edit contract
  refuse Deploy a live app and say why (FR-170, FR-178).
- The Live app card offers Stop, not Waive, while a deploy waits for the
  owner's approval (FR-181).
- Share on, Share off and Remove app show as being made until the helper
  reports them; the log records them only then, and a change that fails
  opens Live app change failed in Needs you (FR-187).

### Fixed

- Remove app takes down what a deploy created when its receipt failed its
  check, and cancelling a task whose deploy started does the same, so no
  app is left online with nothing to remove it (FR-178, FR-180).
- A deploy receipt that arrives after Waive, or for an action already
  done, is refused and no longer holds the task (FR-178).
