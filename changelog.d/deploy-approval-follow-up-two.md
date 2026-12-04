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
- Adding Deploy a live app back to a task whose earlier deploy's app the
  hosting service had and took down is refused, with a reason, since that
  deploy could never run; add a new task instead. A deploy whose teardown
  found no app can be added again.
- Approve deploy and Stop sent without the image shown, as the Live app
  card of v0.1.0-beta.3 to v0.1.0-beta.6 sends them, are refused with a
  reason that points to Needs you, where they still work.
- The Live app card's Remove app and Return for rework send the item they
  were clicked for, even if the card changes while you confirm, and
  Return for rework asks which criteria to reopen, as Needs you does.
- While your rules still check a deploy, the Live app card says so
  instead of offering Approve deploy and Stop.
- A Live app card button acts only on the card you clicked: if the deploy
  moved on meanwhile, such as a confirmation arriving while you confirm
  Remove app, nothing is done and the card says to look again.
- A Share asked for before a task was cancelled, that the helper never
  answers, now ends in Live app change failed instead of waiting for ever.
- The helper's clean-up after an app is removed takes only the snapshots
  and images that app had, so a deploy added again keeps its own.
