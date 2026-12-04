### Fixed

- Removing a failed deploy no longer makes the Live app card say the app
  is gone when a retried deploy went live in the meantime: Share and
  Remove app stay on the card.
- A Share or Remove app result the helper could not send while Leverage
  was out of reach is kept and sent once it answers again, instead of
  being dropped after thirty tries.
- Live app change failed no longer opens again for a teardown that a
  later teardown already finished.
- Removing a deploy the hosting service no longer has a grant for
  finishes when its app is already removed, instead of failing on every
  try.
- The helper checks that the snapshot it reports is the folder whose
  bytes it hashed.
- A clean-up note that lists a snapshot or image both to remove and to
  keep deletes nothing.
