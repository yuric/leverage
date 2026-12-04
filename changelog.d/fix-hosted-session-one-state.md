### Fixed

- A workspace no longer opens offline for another Leverage account's
  sign-in: the Mac's offline lease names the session it was granted to.
  The first launch after this update needs the internet once.
- A sign-out or an expired offline lease keeps the workspace closed after
  a restart, also when the Keychain could not save it, when the app quit
  while the Keychain was answering, or when the saved record cannot be
  read. A record that cannot be read no longer signs the Mac out of its
  offline time. When a sign-out could not be saved, including a Leverage
  account session the Mac could not forget, the Sign in screen says so,
  at later launches too.
- Once a session ends, by Sign out or any other way, no request of it
  starts, billing and hosting calls included, while the device sign-out
  after a locked workspace is still sent. Billing, hosting and account
  deletion are sent only with the Leverage account session the open
  workspace was opened with.
- Notes on a failed payment that came from an earlier build are no longer
  shown, notes the owner wrote are kept with the payment they were
  written on, a subscription state the Mac could not save is saved
  again, a failed payment is announced once, also after an update, and
  an earlier build run again no longer hides notes written by this one.
  A slow answer of the subscription service no longer replaces a newer
  one, also when the two were sent at the same time, and no saved state
  replaces a note: notes stay with their failed payment, and anything
  kept on this Mac that cannot be read is copied aside and kept as it
  was, never written over. Two failed payments of the same plan and
  amount are told apart by their invoice, so the second is announced
  and has its own notes.
- Deleting the Leverage account revokes this Mac's offline access also
  when the confirmation arrives after the workspace closed, and also
  when the owner signed in to the account again meanwhile. A Keychain
  that cannot be read for a moment no longer leaves the Mac at Sign in
  once it answers.
