### Added

- Behind the API's `LEVERAGE_AGENT_ACTIONS_ENABLED` switch, off in every
  build: an agent the owner allows with the new Add outward actions
  permission can add a task that ends in Publish or Send actions, each with
  an optional condition such as "CI is green on the pull request". Only
  the owner approves each such action; the Approval item names the agent
  and says Leverage does not check the condition. The builder sends
  evidence that a condition holds when it starts the action, and the task
  page shows it as the builder's own report. Letting the failed check of
  such an action through once opens the owner's Approval item rather than
  approving it. With the switch off, the agents' tools and every request
  and read stay as they were (FR-210 to FR-212, proposed).
