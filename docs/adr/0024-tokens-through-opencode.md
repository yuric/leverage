# 0024. An API token carries out work through opencode

Status: Proposed

This ADR records how an API token carries out work, path 2a of
[ADR 0022](0022-providers-and-harnesses.md). The owner chose path 2a on
2026-12-01 and delegated the decisions below to the orchestrator of the
phase 2a run. They are awaiting the owner's review. Merging with status
`Accepted` is that review.

## Context

ADR 0022 split a credential into its provider, who issues and bills it,
and its harness, what carries out the work. It left open what carries out
a task on an API token: a command-line harness that takes a key (2a), or
Leverage's own loop over the provider's API (2b). Phase 1 built the
descriptors, the generated tables, `Leverage::Providers`, the runner's
harness translations, `ProviderHTTP`, `HTTPReplyRecord` and
`HTTPOutcomes`. Every token provider still says `runs_work: false`, no
harness accepts a wire family, and the helper, the runner and the server
each refuse a token.

Codex CLI accepts only the Responses wire API, so it cannot run a token on
a Chat Completions endpoint. opencode was the remaining candidate, and its
headless behaviour was unverified. A spike read it from its source at
commit `133aa05` (release 2.4.3) and recorded each fact with a permalink:
[research/opencode-spike.md](../research/multi-provider-architecture/research/opencode-spike.md).
Nothing was installed or run.

## Decision

### The harness

- **1.** opencode is a harness, `harnesses/opencode.json`, with runtime
  `cli_tool`. It accepts no login and one wire family, `openai_chat`,
  through its `openai-compatible` package. Release 2.x is required: 1.x
  uses other flags and configuration keys, and the runner refuses it.
- **2.** Every run is `opencode run --standalone --format json --model
  leverage/<model>[#<variant>] --agent <agent>`, in the work folder, with
  the prompt written to the tool's standard input and then closed.
  `--standalone` is required, because without it `run` attaches to a
  background opencode service that has the user's own settings and keys.
- **3.** The provider block is passed inline in `OPENCODE_CONFIG_CONTENT`, so no
  configuration file is written. It names one provider, `leverage`, with
  the credential's chat base address and model, and the key by the
  variable `LEVERAGE_OPENCODE_API_KEY`. It defines two agents.
  `leverage-readonly` allows only read, glob, grep and list, and runs
  checks, reviews, drafts, answers and the decision on an approval.
  `leverage-build` keeps opencode's defaults and runs builds and an
  approved outward action. `--auto` is never passed, so a rule that asks
  is refused and the model is told, and a run never waits on a person.
  Sharing, updates, snapshots, LSP and automations are off.
- **4.** The run is isolated by `XDG_CONFIG_HOME`, `XDG_DATA_HOME`,
  `XDG_CACHE_HOME` and `XDG_STATE_HOME` pointed into a per-run folder,
  `OPENCODE_DB=:memory:`, `OPENCODE_DISABLE_PROJECT_CONFIG=1`,
  `OPENCODE_DISABLE_CLAUDE_CODE=1`, `OPENCODE_DISABLE_MODELS_FETCH=1` and
  `OPENCODE_DISABLE_AUTOUPDATE=1`. The per-run folder is
  `<support>/runs/<run id>`, of mode 0700. It holds no secret. The runner
  removes it at the end of the run, and the helper removes every folder
  under `<support>/runs/` when it starts.

### Which credential runs on it

- **5.** A token provider's descriptor gains `api.wire_families` and
  `api.chat_base_url`, whose host must be on the schema's allow-list. A
  token runs on the one harness whose `accepts.api_token_wire_families`
  meets its provider's wire families. The generator refuses a provider
  that two harnesses would accept. So the harness is per credential and
  follows from its provider, and no column is added. A column comes with
  a second harness for the same wire family.
- **6.** `start_seat` gains `harness` and `credential_kind`, so the helper never
  infers a token run.
- **7.** A token carries a model (FR-082). Add credential asks for one from the
  model catalog for a token whose provider has catalog entries, and
  Change sets it. A token added earlier with no model is not a candidate
  until it has one.

### The token's path

- **8.** The helper reads the token from the Keychain item of
  [ADR 0017](0017-api-tokens-the-keychain-and-the-local-channel.md) and writes it once,
  as one line, to the runner's standard input, which it then closes. The
  runner reads that line only when `LEVERAGE_CREDENTIAL_KIND` is
  `api_token`, and holds the token in memory. Only the opencode child's
  environment holds it, in `LEVERAGE_OPENCODE_API_KEY`. That environment
  is built from the allow-list, so no other provider's key variable
  reaches it.
- **9.** opencode does not hide the key from the commands it runs: its shell tool
  inherits its whole environment
  ([spike, section 7](../research/multi-provider-architecture/research/opencode-spike.md#7-key-exposure-fr-069)).
  The harness file records `key_hidden_from_commands: false` with that
  evidence, as FR-069 asks. A read-only run has no shell tool, so only a
  build or an approved action can reach the key. The token row says so in
  one line.

### How a run ends

- **10.** opencode reports a provider's HTTP error as an `error` line with the
  status, the raw response body and `retryAfterMs`. The translation
  builds an `HTTPReplyRecord` from it, keeping `error.code` and
  `error.type` of at most 64 bytes each and nothing else of the body.
  The provider's `api.http_outcomes` then decide the outcome
  (FR-067). opencode's own labels, which call every 403 an
  authentication failure, are never read. A process failure with no
  `error` line is judged by the harness's detector, as for the other
  harnesses.
- **11.** opencode retries a 429 or a quota reply up to ten times, waiting up to
  15 minutes each time. The runner stops the tool at the first `retry`
  line whose status is 429 or 402 and judges that reply, so Handoff is
  not delayed.
- **12.** A spend limit is a provider's reply under a rule with window `spend`,
  such as OpenRouter's 402 with `insufficient_credits`. It writes
  `credential.limit_reached` and the run hands off. The credential has
  no reset time, so it stays limited until Verify finds it working.
- **13.** A token that stops working, a 401 or a 403 whose error code a rule
  names as an invalid key, opens the `token_stopped` Needs you item with
  Verify and Remove (FR-065). Its hold closes on `credential.verified`
  or on the credential's removal.

### Spend

- **14.** The model catalog admits token providers. Each token model records
  `supports_tools`, `context_window`, `vendor` and `price`: US dollars
  per million input, output, cache-read and cache-write tokens, each fact
  with evidence and `checked_on`. A model that does not support tools is
  never a seat's model. `scripts/refresh_models.py`, run only by the
  maintainer, rewrites a provider's snapshot from its model listing.
- **15.** The runner sums `step_finish` tokens and computes spend from the
  catalog's prices, never from opencode's own cost. A run on a model
  with no price is refused before it starts.
- **16.** A builder reports spend after each tool run, as builders already
  report tokens, and a job reports it in its result. The runner also
  watches the running total and stops the tool when it reaches the
  credential's per-run ceiling. It then reports the spend with
  `run_ceiling_reached`, and the server holds the task with `budget`, so
  the owner decides in Task budget reached.
- **17.** The per-run ceiling is a credential field, `run_spend_ceiling`,
  required for a token and set at Add credential, with $2.00 offered.
  The owner changes it on the token's row, which writes
  `credential.ceiling_changed`.

### What is offered, and switching on

- **18.** Candidates pass over a credential whose harness cannot do the work:
  one that cannot act for an approved outward action, and one that cannot
  run commands for a build whose criteria run checks (FR-072).
- **19.** A token is a handoff target once its provider runs work. A credential
  hands off to the next credential below it that runs work. New
  credentials keep today's default order: logins above tokens.
- **20.** OpenRouter stays its own provider (FR-075).
- **21.** Each token provider whose descriptor names an `openai_chat` endpoint,
  with evidence, is switched to `runs_work: true` in a pull request of
  its own, after the stand-in end-to-end cases pass (FR-071).

## Alternatives considered

- **Codex CLI with the OpenAI API's Responses endpoint.** It would cover
  one provider only, and Codex's configuration has no inline form. It
  stays possible as a second `openai_responses` harness.
- **A configuration file in the per-run folder** (`OPENCODE_CONFIG`). The
  inline variable outranks a repository's own `opencode.json`, while the
  file ranks below it. The inline form also writes nothing to disk.
- **Tokens for checks and reviews only, keeping the key away from every
  command.** It is safer. But builds are the main work, and a build on a
  login already runs the provider's tool with the owner's account. The
  owner can still use a token for review only by giving it to a Reviewer
  seat.
- **A per-run ceiling that hands off like a provider limit.** Moving the
  same task to another account after it has spent its ceiling would spend
  again without the owner deciding. The budget hold asks first.

## Consequences

- Tokens on OpenAI-compatible endpoints carry out work once the switch-on
  pull request merges. A new provider on such an endpoint needs data and
  a rebuild, and the made-up provider test in CI proves it.
- During a build, the commands the model runs can read the token. That is
  recorded, and the token row says so.
- opencode makes a second, billed model call to title each session. The
  spend report counts it.
- A run waits for any background process the model started, so the time
  limit bounds such a run.
- Every limit and sign-out rule for a token is `invented` until a real
  reply is recorded ([ADR 0009](0009-detectors-from-recorded-and-made-replies.md)).
- A real opencode run on a real token is a maintainer's developer check,
  like `scripts/real_provider_run.sh`. Automated tests use a stand-in
  opencode.
- Path 2b, Leverage's own loop, stays open and can follow.
