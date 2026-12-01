# Harness translations

This folder holds one translation per command-line harness: its command
line, its reading of the tool's output, and its limit and sign-out rules
(ADR 0022, PRD FR-068).

- `<Harness>/<Harness>Translation.swift`, named after the harness
  descriptor's id: `ClaudeCode/` (`claude_code`), `Codex/`, `Agy/` and
  `Grok/`. Each is one `HarnessTranslation`: `arguments` for each purpose,
  `read` for the answer (its text and its `RunUsage`), and, as its
  `Detector`, `rules`, `testedToolVersions` and `outcome`, which reads a
  tool run's record (`RunEvidence.process`) and answers `failed` for any
  other evidence. A translation does no I/O; `ProcessToolDriver` in
  `../ToolDriver.swift` runs the tool.
- `HarnessTranslation.swift`: the protocol, `TranslationInput`, and
  `HarnessTranslations.translation(for:)`, one `switch` over the generated
  `Harness` enum with no `default`. A harness added to the contract does
  not compile until its case and its translation exist.
- `ReplyReading.swift` and `LimitWindowWords.swift`: what the
  translations' detection shares.

The `Detector` protocol, `DetectorRule`, `RunOutcome`, `RunEvidence`,
`ToolRunRecord`, `HTTPReplyRecord` and the `HTTPOutcomes` evaluator are in
LeverageKit (`Detection/`). The tests are the runner's
`DetectorFixtureTests`, which run every harness, and every login it
accepts, against the reply files under `mac/Tests/StandIns/replies/`.

Before adding or changing a translation, read the guide
[Adding a provider or a harness](../../../../api/contract/providers/README.md).
