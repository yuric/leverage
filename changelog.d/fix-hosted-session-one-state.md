### Fixed

- A workspace no longer opens offline for another Leverage account's
  sign-in: the Mac's offline lease names the session it was granted to. A
  lease kept by an earlier build reopens offline after one online check.
- A sign-out this Mac saved keeps the workspace closed after a restart,
  also when the saved record cannot be read. When the sign-out could not
  be saved, the Sign in screen says so.
- After Sign out, no request of the signed-out session starts, while the
  device sign-out after a locked workspace is still sent.
- Notes on a failed payment that came from an earlier build are no longer
  shown, a subscription state the Mac could not save is saved again, and a
  failed payment is announced once.
