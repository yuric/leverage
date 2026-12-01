# Harness translations

This folder holds one translation per command-line harness: its command
line, its reading of the tool's output, and its limit and sign-out rules
(ADR 0022, PRD FR-068).

- `<Harness>/<Harness>Translation.swift`, named after the harness
  descriptor's id: `ClaudeCode/` (`claude_code`), `Codex/`, `Agy/`,
  `Grok/` and `OpenCode/` (`opencode`). Each is one `HarnessTranslation`:
  `arguments` for each purpose, `read` for the answer (its text and its
  `RunUsage`), and, as its `Detector`, `rules`, `testedToolVersions` and
  `outcome`, which reads a tool run's record (`RunEvidence.process`) and
  answers `failed` for any other evidence. A translation does no I/O;
  `ProcessToolDriver` in `../ToolDriver.swift` runs the tool.
- A translation may also give the tool's whole `environment` for a run,
  put the prompt on the tool's standard input (`promptOnStandardInput`),
  `watch` each output line while the tool runs, and refuse a tool version
  it does not drive (`refusal(toolVersion:)`). The defaults are the
  allow-listed environment, the prompt as an argument, no watching and no
  refusal; only opencode changes them.
- `OpenCode/` runs an API token (ADR 0024): the prompt on standard input,
  its state in the run's own folder, an inline configuration, and the key
  in `LEVERAGE_OPENCODE_API_KEY` of its own environment only. It reads
  opencode's `step_finish` usage, which the driver prices from the model
  catalog and stops at the per-run spend ceiling, and it builds an
  `HTTPReplyRecord` from an `error` line, or from a `retry` line with 429
  or 402 that stops the tool, for the provider's `http_outcomes` to judge
  (FR-067). It is the one translation given the credential's provider
  (`translation(for:provider:)`).
- `HarnessTranslation.swift`: the protocol, `TranslationInput`,
  `OutputLine`, and `HarnessTranslations.translation(for:provider:)`, one
  `switch` over the generated `Harness` enum with no `default`. A harness
  added to the contract does not compile until its case and its
  translation exist.
- `ReplyReading.swift` and `LimitWindowWords.swift`: what the
  translations' detection shares.

The `Detector` protocol, `DetectorRule`, `RunOutcome`, `RunEvidence`,
`ToolRunRecord`, `HTTPReplyRecord` and the `HTTPOutcomes` evaluator are in
LeverageKit (`Detection/`). The tests are the runner's
`DetectorFixtureTests`, which run every harness, every login it accepts
and every token provider it runs, against the reply files under
`mac/Tests/StandIns/replies/` (a token's under `opencode/<provider>/`),
and `OpenCodeTranslationTests`.

Before adding or changing a translation, read the guide
[Adding a provider or a harness](../../../../api/contract/providers/README.md).
