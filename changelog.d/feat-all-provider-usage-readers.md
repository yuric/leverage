### Added

- Live usage readers in the Mac helper for Claude (`2.1.325`, `2.1.340`),
  Gemini / Antigravity (`1.5.27`), and Grok Build (`1.0.106`), plus tested
  support for Codex CLI `0.174.0` and per-model rate limit buckets.
- Grok Build account facts (plan tier and account email) read during add and
  verify checks over `grok agent stdio`.

### Changed

- Codex `account/usage/read` is now optional so rate limits and reset credits
  still surface when the usage summary endpoint fails.
- Login usage refreshes proceed cleanly for status probes that rely on test
  prompts rather than a dedicated status subcommand (`agy usage --json`).
