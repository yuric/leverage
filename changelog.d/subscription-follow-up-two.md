### Fixed

- Signed in to Leverage with another account than the one this Mac's
  workspace belongs to, the app no longer opens the workspace offline: it
  signs that account out and asks for the workspace's own account.
- A sign-out recorded neither in the support folder nor in the Keychain
  is reported, and the workspace is not reopened offline until the owner
  signs in again. A sign-out record that cannot be read for a moment no
  longer counts as no sign-out.
- Add token sends nothing more once the owner signs out, also while the
  app waits to send it again after the network failed.
- Notes on a failed payment that could not be read when the app opened
  are kept when the subscription service reports that payment again.
- No subscription, once the subscription service has said so, is
  remembered on the next launch.
