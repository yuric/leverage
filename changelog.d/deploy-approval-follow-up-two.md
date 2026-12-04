### Fixed

- A teardown of a waived Deploy a live app that the helper never answers
  now ends in Live app change failed with Try again in every task state,
  Backlog to In review included, instead of waiting for ever.
- Let it through once on a check that stopped Deploy a live app runs the
  checks in force first: one you turned on while the deploy was stopped
  stops it again before it reaches your approval.
- Every Live app card button that answers a Needs you item names that
  item, so a Waive or Try again clicked on a card a retry has already
  moved on from is refused instead of acting on the new build.
- The contract editor shows the server's reason when it refuses an edit,
  such as removing Deploy a live app while its app may still be online.
- Adding Deploy a live app back to a task whose earlier deploy reached the
  hosting service is refused, with a reason, since that deploy could
  never run; add a new task instead.
- Approve deploy and Stop sent without the image shown, as the Live app
  card of v0.1.0-beta.6 and earlier sends them, are refused with a reason
  that points to Needs you, where they still work.
