### Fixed

- A sign-out is kept across a restart even when the Keychain cannot record
  it: the Mac also records it in its support folder, and never reopens
  that sign-in offline until Leverage's server confirms the sign-out or
  the owner signs in again.
- Notes on a failed payment saved by an earlier version go only to the
  Leverage account this Mac was signed in to when that version ran, never
  to another account whose payment looks the same. Notes added in an
  earlier version after going back to it show again after the upgrade.
- A saved subscription file that cannot be read is left as it is instead
  of being replaced, so no account's saved subscription or notes are lost.
- Add token sends nothing, not even an earlier Add sent again, once the
  sign-in it was counted in has ended.
- A subscription the Mac has not yet heard of from the subscription
  service no longer locks Chat and Analytics as No subscription would.
  Until the service answers, nothing is limited.
