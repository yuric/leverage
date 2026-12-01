# Providers phase 2a run: API tokens carry out work through opencode

This file records the run that delivered path 2a of
[ADR 0022](../adr/0022-providers-and-harnesses.md): what was decided, what
merged, what the run met, and what waits for the owner.

## The brief

On 2026-12-01 the owner chose path 2a, "start phase 2 and do 2a", and asked
for the run to go to completion. One Claude Code session orchestrated Claude
Code subagents (Opus 5.5 for design-heavy tracks, Sonnet 5.5 for narrow
ones). Each track had its own worktree, branch and pull request, and the
orchestrator verified and merged each one after CI.

## Decisions

The owner delegated the decisions of path 2a. They are recorded in
[ADR 0024](../adr/0024-tokens-through-opencode.md), which is still
Proposed. The choices most worth the owner's reading:

- opencode 2.x is the harness, run with `--standalone` and inline
  configuration, so no configuration file is written.
- A token's harness follows from its provider's wire family. No column is
  added.
- The token reaches the runner once, on standard input, and only opencode's
  environment holds it.
- opencode does not hide the key from the commands it runs, so a build's
  commands can read the token. That fact is recorded, and the token's row
  says so.
- A per-run spend ceiling on each token holds the task with `budget` when
  it is reached. A provider's spend limit hands the work off instead.
- OpenRouter stays off until the owner settles the aggregator question
  (FR-075, IMPLEMENTATION.md question 29).

## Tracker

- [x] Spike opencode from its source, with nothing installed
  ([research](../research/multi-provider-architecture/research/opencode-spike.md))
- [x] ADR 0024 and the PRD's open decision ([#90](https://github.com/yuric/leverage/pull/90))
- [x] Token on the runner's standard input, per-run folder
  ([#91](https://github.com/yuric/leverage/pull/91))
- [x] Contract: wire families, chat endpoints, outcome rules, priced token
  models, `refresh_models.py` ([#92](https://github.com/yuric/leverage/pull/92))
- [x] App: model and ceiling at Add token, token row, Token stopped working
  ([#93](https://github.com/yuric/leverage/pull/93))
- [x] opencode harness and runner: argv, isolation, detection, spend,
  ceiling stop ([#94](https://github.com/yuric/leverage/pull/94))
- [x] Server: `set_spend_ceiling`, `token_stopped`, tokens as handoff
  targets, FR-072 ([#95](https://github.com/yuric/leverage/pull/95))
- [x] Made-up provider CI test (FR-076)
  ([#96](https://github.com/yuric/leverage/pull/96))
- [x] A token review reports what it spent
  ([#97](https://github.com/yuric/leverage/pull/97))
- [x] App: change a token's spend ceiling
  ([#98](https://github.com/yuric/leverage/pull/98))
- [x] Fix main after #93 and #94 met
  ([#99](https://github.com/yuric/leverage/pull/99))
- [x] Switch on four token providers, six end-to-end token cases
  ([#101](https://github.com/yuric/leverage/pull/101))

## What the run met

1. **Pull requests that each passed CI broke `main` when they met.** #93's
   app test helper and #94's real opencode harness both accepted
   `openai_chat`, so a token's harness became ambiguous, and two app tests
   failed on `main`. #99 fixed it. #95's server test world had the same
   overlap. Merging pull requests with no requirement to be up to date
   with `main` lets this through.
2. **A branch stacked on a squash-merged branch conflicts everywhere.** #101
   was built on #95's commits. Merging `main` after #95's squash conflicted
   in six files, so #101's own changes were replayed onto `main` and pushed
   as an ordinary merge commit.
3. **A contract that has no implementation cannot be registered.** The
   contract tests require every command, operation and event to be served
   and written. So `set_spend_ceiling` moved from the contract pull request
   into the server's.
4. **CI logs are unreadable until the whole run ends.** A failed Swift step
   could not be diagnosed for up to 30 minutes, so failures were
   reproduced locally.
5. **A macOS framework Python names itself "Python".** A stand-in test that
   compared the parent's program name with `sys.executable` passed locally
   and failed on GitHub's runner.
6. **A first review sent one track back.** #94 at first reported no spend
   for a token run that failed part way. The money is billed either way,
   so failed runs and ceiling stops now report it.

## Unverified

- No real opencode run has been made on any token. Every opencode fact
  comes from reading its source at release 2.4.3.
- Every token outcome rule is `invented` until a real reply is recorded
  ([ADR 0009](../adr/0009-detectors-from-recorded-and-made-replies.md)).
- The setup screens' login-only titles were left as the onboarding
  mock-ups have them.

## Waiting for the owner

- Read [ADR 0024](../adr/0024-tokens-through-opencode.md). Merging #101
  put it into effect while it is Proposed. Accepting it, or changing it,
  is the review.
- Decide FR-075: whether the provider rule compares the vendor of the model
  an aggregator runs. OpenRouter tokens stay off until then.
- Run a maintainer check with a real opencode and a real token, and record
  its replies.
- Tick the AI-assistance boxes of #90 to #99 and #101 after reading them.
