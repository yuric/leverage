### Changed

- Credentials: allow adding unlimited login accounts for every provider (Claude,
  Codex, Gemini, and Grok). Grok (`GROK_HOME`, with a short per-account
  `GROK_LEADER_SOCKET` under `TMPDIR`) and Gemini (`HOME` with account-scoped
  `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` and host build-tool config passthrough)
  now isolate each account in its own settings folder instead of blocking a
  second login as "Added".
- Upgrade note: existing Gemini and Grok logins must use **Sign in again** once
  after updating so Leverage can create an isolated account folder for each
  login (connected seats and handoff order are preserved).
- Credentials & Add credential: show a browser account-switch reminder when
  adding or re-signing a provider with multiple logins, warn when two logins of
  the same provider report the same email, and allow the check step to scroll.
- Helper: serialize interactive sign-ins per provider within a single shared
  timeout budget, and adaptively throttle concurrent usage reads and
  verifications for large team credential lists while respecting the 90-second
  usage-read pickup window.
