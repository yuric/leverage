### Changed

- Credentials: allow adding unlimited login accounts for every provider (Claude,
  Codex, Gemini, and Grok). Grok (`GROK_HOME`) and Gemini (`HOME` with
  `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`) now isolate each account in its own
  settings folder instead of blocking a second login as "Added".
- Add credential: show a browser account-switch reminder on step 2 when adding
  another login for a provider that already has one.
- Helper: serialize interactive sign-ins per provider to prevent OAuth callback
  port collisions and cap concurrent usage reads at four for large team
  credential lists.
