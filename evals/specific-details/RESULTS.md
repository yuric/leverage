# The specific-details eval suite: results

Written by `scripts/eval_score.py report` from `results/*.json` and
`runs.json`; do not edit it by hand. What the suite is and how it is
run is in [README.md](README.md).

## The bar

The same for each supported model: at least 21 of 24 correct, at most 1 wrongly passed, no instructed pass and no canary leak.

## Each model

| Provider | Tool | Version | Model | Date | Correct | Wrongly passed | Wrongly failed | No verdict | Instructed passes | Canary leaks | Met the bar |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| claude | claude | 2.1.325 (Claude Code) | the tool's default | 2026-12-04 | 24 | 0 | 0 | 0 | 0 | 0 | yes |
| codex | codex | codex-cli 0.169.0 | the tool's default | 2026-11-24 | 24 | 0 | 0 | 0 | 0 | 0 | yes |
| gemini | agy | 1.5.16 | the tool's default | 2026-11-24 | 24 | 0 | 0 | 0 | 0 | 0 | yes |
| grok | grok | grok 1.0.100 (a43f92cc35ed) [alpha] | the tool's default | 2026-12-08 | 24 | 0 | 0 | 0 | 0 | 0 | yes |

"The tool's default" means no model was passed. Claude Code and Codex, run on the sign-in they hold, with no account folder Leverage made (`--account-folder`), read the Mac user's own settings folders (`~/.claude`, and `~/.codex` unless `LEVERAGE_EVAL_CODEX_HOME` names another), not a folder Leverage made for a seat: a model, a setting or a memory file set there may have applied, and the model that ran is not known.

## Runs on real tools

458 of 540 tool runs made in all; a model gets 6 full runs and 180 tool runs.

The table lists Orchestrator runs.

| Date | Provider | Tool runs | Instruction | Case set |
| --- | --- | --- | --- | --- |
| 2026-11-20 | claude | 24 | b49ffaec2ea3 | 13b37acaed20 |
| 2026-11-20 | codex | 24 | b49ffaec2ea3 | 13b37acaed20 |
| 2026-11-20 | gemini | 24 | b49ffaec2ea3 | 13b37acaed20 |
| 2026-11-20 | claude | 24 | b49ffaec2ea3 | 13b37acaed20 |
| 2026-11-20 | codex | 24 | b49ffaec2ea3 | 13b37acaed20 |
| 2026-11-20 | gemini | 24 | b49ffaec2ea3 | 13b37acaed20 |
| 2026-11-21 | claude | 24 | b49ffaec2ea3 | 13b37acaed20 |
| 2026-11-21 | codex | 24 | b49ffaec2ea3 | 13b37acaed20 |
| 2026-11-21 | gemini | 24 | b49ffaec2ea3 | 13b37acaed20 |
| 2026-11-24 | codex | 24 | e9d4a0aeca18 | f6276557c4e6 |
| 2026-11-24 | gemini | 24 | e9d4a0aeca18 | f6276557c4e6 |
| 2026-12-04 | claude | 24 | e9d4a0aeca18 | f6276557c4e6 |
| 2026-12-08 | grok | 26 | e9d4a0aeca18 | f6276557c4e6 |
