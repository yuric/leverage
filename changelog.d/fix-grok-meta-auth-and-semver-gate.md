### Fixed

- Detect signed-in Grok Build (`grok 1.0.106`) `initialize` replies that place
  `defaultAuthMethodId` under `_meta` instead of the top-level result, while
  still accepting the top-level shape and failing closed to signed-out when
  missing or null.
- Replace exact tool-version matching across usage readers, account facts,
  Credentials rows, and Needs you recovery hints with a shared same-major `>=`
  semver gate (`ToolVersionGate` in `LeverageKit`), and record Antigravity
  `1.5.28` in `api/contract/readers.json`.
