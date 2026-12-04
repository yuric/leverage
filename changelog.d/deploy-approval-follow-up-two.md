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
- The Live app card of a cancelled task whose app is still online offers
  Share off, when the app is shared, and Remove app, so a change that
  failed after the Cancel can be made again. Share on is not offered
  there.
- A second Share or Remove app asked for while the helper still makes
  one is refused, so two windows cannot queue two changes of one app.
- A Live app card command that does not say which card it was chosen on,
  as v0.1.0-beta.3 to v0.1.0-beta.6 send them, is refused with a reason
  that says to update the app. Choices in Needs you still work.
- When a Share change ends without a confirmed result, the Live app card
  says it could not confirm who can open the app and offers Make private,
  also on a cancelled task. If the hosting service says the app is
  shared, the card shows it as shared.
- The helper never follows a link when it lists or deletes snapshots: a
  snapshot folder that is a link is refused, and a link inside one is
  removed without touching what it points to.
- A clean-up note the helper cannot read deletes nothing; the clean-up
  stays pending and is reported.
- The helper's clean-up after an app is removed records what it has
  already deleted and what a later deploy made, so a deploy added again
  with unchanged work keeps its snapshot and image, and a folder it could
  not read is tried again instead of being left.
- A Share that timed out can no longer be made after a later Make
  private: the helper asks the server whether a Share is still wanted
  just before making it, and a new change waits until the helper has said
  the earlier one stopped.
- After a Share the helper checks what the hosting service holds, and
  reports the change failed when it is not what was asked.
- A Share left unfinished when the helper starts again opens Live app
  change failed instead of failing without a word.
- The helper's snapshot clean-up works on the folder it opened, so a
  folder swapped for a link meanwhile is never followed.
- The Live app card drops an earlier read that said the app was shared
  once a newer Share result is recorded.
- A change whose pickup never reached the helper no longer blocks Make
  private and Remove app after it times out: only a change the helper
  said it had started is waited for.
- When the helper says a timed-out change stopped, Live app change
  failed opens again, so an open Live app card offers the change again.
- The helper asks the server whether a removal is still wanted before
  each time it asks the hosting service for it, as it does for a Share.
- The helper takes a snapshot inside the folder it opened, so a task
  folder swapped for a link meanwhile never costs the reviewed copy.
- A clean-up note that lists a name no snapshot can have deletes
  nothing.
- The Live app card ignores an older answer from the hosting service
  that arrives after a newer one.
