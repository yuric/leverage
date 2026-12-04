### Fixed

- A sign-out is kept across a restart even when the Keychain cannot record
  it: the Mac also records it in its support folder, and never reopens
  that sign-in offline until Leverage's server confirms the sign-out or
  the owner signs in again.
- The subscription an earlier version saved names no Leverage account, so
  it is shown to none: the file is kept unchanged, with the notes on a
  failed payment written in that version, and the subscription is read
  again from the subscription service.
- A saved subscription file that cannot be read is left as it is instead
  of being replaced, so no account's saved subscription or notes are lost.
- Add token sends nothing, not even an earlier Add sent again, once the
  sign-in it was counted in has ended.
- A subscription the Mac has not yet heard of from the subscription
  service no longer locks Chat and Analytics as No subscription would.
  Until the service answers, nothing is limited.
