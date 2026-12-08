### Fixed

- Gemini (`agy`) sign-in now works directly inside Add credential, Setup,
  and Sign in again without stray browser OAuth popups: background tool runs
  close standard input at immediate end-of-file (`S_IFIFO` pipe instead of
  `/dev/null`) and detach any controlling terminal on macOS, `AgyTranslation`
  recognizes `"authentication required"` on standard error as `.signedOut`,
  interactive Antigravity login opens the verified `accounts.google.com` URL
  once and accepts the pasted authorization code via an inline `SecureField`
  over local helper stdin (zeroing bytes without logging or sending to the
  API), and clicking Cancel propagates `.cancel_request` to abort in-flight
  helper checks without retiring the credential.
