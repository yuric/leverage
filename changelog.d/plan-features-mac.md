### Added

- The Mac app applies the features of the owner's plan, or of No
  subscription (FR-192 to FR-197). Connect, including Start agents in the
  setup assistant, refuses a new agent at the plan's count of agents, and
  Add token refuses a new API token at its count of API tokens; each
  refusal names the count and offers See plans. Agents and Credentials say
  "Over your plan's N" while the number is above the count, and nothing is
  removed, paused or stopped. Chat, the Analytics section of the Rules tab
  and Imaginarium show a locked panel with See plans when the plan does not
  include them, and their data is kept. A build with no subscription
  service, or one that has not read the plans, limits nothing.
- The app reads the subscription and the plans every five minutes while it
  runs, as well as at start, when it becomes active and before a count is
  checked, so a change applies without a restart.
- Plan cards and the Subscription page list the plan's feature lines before
  its own lines (FR-191).
