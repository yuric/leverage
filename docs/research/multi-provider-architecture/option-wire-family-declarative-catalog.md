# Option 2: Wire-family adapters and a declarative provider catalog

This document proposes describing every provider entry once, as data in a
contract catalog, with vendor code allowed only behind named, registered
escape hatches. It was voted second of the three finalists for Leverage's
multi-provider architecture, and has been revised after two adversarial
reviews (section 8).

> This option was not chosen. Its draft requirement IDs are written `W-0nn`
> so that they do not clash with the PRD's FR IDs. The accepted
> requirements are in [ADR 0022](../../adr/0022-providers-and-harnesses.md).

## Summary

- Each provider entry becomes one file, `api/contract/providers/<id>.json`.
  It holds identity, provider, capabilities, how a run happens, validity and
  usage rules, outcome rules for HTTP replies, and models, each fact with its
  evidence. The existing generator turns these files into **Swift only**.
  Rails reads the JSON at boot, and `openapi.json` stays hand-written,
  held equal to the catalog by `openapi_test.rb`.
- Vendor code is allowed only behind **named, registered escape hatches**: a
  tool family (argv builder plus output parser, in Swift), a CLI detector, a
  login usage reader and a database migration. Everything else is data. A
  lint with an explicit allow-list enforces this.
- **API providers.** Once steps 8 to 11 exist, adding an `openai_chat`
  endpoint such as OpenRouter or the Grok API is one data row and its reply
  files. Before that, the dialect, its stand-in, the outcome engine and the
  agent loop must be written, and none of them exists today.
- **CLI providers.** Each agent CLI has its own output format, so a new CLI
  tool almost always needs a new tool family (about 100 to 200 lines with
  tests). The saving for CLI tools comes from removing the 19 scattered
  places a provider touches today, six of which fail silently, not from
  data-only additions.
- **Running work on an API token** waits on the PRD Open decision "What
  carries out a task on an API token". This option proposes a staged
  Leverage-owned agent loop: version 1 takes only rule checks, reviews and
  jobs with read-only tools and no shell. Build and outward actions on a
  token stay refused until a sandbox and shell policy is specified. Section
  1.8 sets out the cheaper alternative the owner can choose at the gate:
  running a token through an existing agent CLI that accepts a custom
  endpoint.

## 1. How it maps onto Leverage

### 1.1 The idea in one paragraph

Today Leverage varies by **vendor**. Each provider has its own Swift
driver, detector, reader and app special cases, and these are joined by
four parallel switches on a closed `Provider` enum
([current-state-mac.md](current-state-mac.md)). This option moves every
**fact** about a provider entry into data, and keeps **behaviour** in a
small set of named code units chosen by that data:

- a wire dialect, if the entry is an HTTP API (shared by many entries);
- a tool family, if the entry is a CLI tool (in practice one per tool);
- a named detector, for a CLI tool whose limit text needs parsing;
- a named usage reader, for a login (ADR 0018).

The facts are: base URL or tool name, account folder variable, flag names,
how it signs in, what it may do, which HTTP replies mean a limit or a
sign-out, which models it offers and what they cost.

This is the Crush and Catwalk, Codex CLI `model_providers`, OpenCode
Protocol/Route, Goose declarative tier and Cline generated-row pattern
([patterns.md](patterns.md#p5-wire-family-adapters--declarative-provider-catalog)).
For HTTP providers it is a direct fit. For CLI tools Leverage takes only the
catalog half: facts in data, argv and parsing in a Swift family.

### 1.2 Abstractions and where each lives

| Abstraction | Kind | Responsibility | Home |
| --- | --- | --- | --- |
| Provider entry | Data | One credential type: `id`, `display_name`, `kind` (login / api_token), `provider` (the vendor, in the PRD's sense), `capabilities`, `runtime`, `validity`, `usage`, `outcomes`, `models`, `copy`. Every fact carries an evidence level, matching today's `Evidenced`. | `api/contract/providers/<id>.json`, schema `api/contract/meta/providers.schema.json` |
| Wire dialect | Closed code enum | The HTTP format a `runtime.transport: http` entry speaks. It encodes a request body (including effort as a body parameter), decodes a response or stream into neutral turn events, and extracts a bounded error record. Pure, no I/O. | `mac/Sources/LeverageKit/Providers/Dialects/` (`OpenAIChat.swift`, later `AnthropicMessages.swift`) |
| Tool family | Closed code enum | For a `transport: process` entry: builds the argv for each purpose from the entry's facts, and reads stdout and the output file into a `ToolAnswer` or `ToolFailure`. Today's four drivers become the first four families, unchanged in logic. | `mac/Sources/LeverageKit/Providers/Families/` (moved from `LeverageRunner/*Driver.swift`) |
| CLI detector | Named code | Today's `Detector` protocol and its four detectors, with their rule and reply-file metadata, named by the entry (`"detector": "claude_v1"`). | `LeverageKit/Detection/` (unchanged) |
| HTTP outcome rules | Data | Ordered rules over an `HTTPReplyRecord`: status, allow-listed headers and the dialect's extracted error fields. They give a `RunOutcome`. Each rule names its reply file and basis (ADR 0009). | the entry's `outcomes`; evaluator `LeverageKit/Providers/OutcomeRules.swift` |
| Validity rules | Data | Rules over the validity reply during Add, giving `passes`, `rejected` or `no_answer`. A separate vocabulary from run outcomes. | the entry's `validity` |
| Provider descriptor | Generated Swift values | A typed, read-only view of every entry, replacing the hand-written `ProviderCatalog` entries | `mac/Sources/LeverageKit/Generated/Providers.swift` |
| `ProviderID` | Generated open struct | `RawRepresentable` string with generated static constants. It replaces the closed `enum Provider`. | same generated file |
| `ProcessToolDriver` | Code (exists) | Prompt limit, scratch output file, time limit, allow-listed env, process-group stop. Its argv and parse come from the family. | `LeverageRunner/ToolDriver.swift` |
| `ModelLoopDriver` | Code (new, gated) | The Leverage-owned agent loop for `transport: http`: per-request retry of short rate limits, a context budget, per-turn spend, a cap stop, and the tool set the purpose allows. | `LeverageRunner/ModelLoop/` |
| `DriverFactory` | Code (new, one switch) | `switch descriptor.runtime.transport { case .process, .http }` | `LeverageRunner/DriverFactory.swift` |
| `ProviderHTTPClient` | Code (evolves `ProviderHTTP`) | The one place a provider HTTP request is sent: auth from the descriptor, host allow-list, the loopback override for tests, allowed response headers only (AR-006) | `LeverageKit/Providers/ProviderHTTPClient.swift` |
| `Leverage::Providers` | Ruby module (new) | The one reader of the catalog on the server: `provider_of`, `kind`, `runs_work?`, `capability?`, `display_name`, `models`, `price`. Replaces three group maps, `SINGLE_LOGIN_PROVIDERS` and the hard-coded `gemini`. | `api/lib/leverage/providers.rb` |
| Login usage reader | Code, registered by name | Usage reading for a login tool stays code (ADR 0018). Token usage is data: a JSON path to figure mapping over the validity reply. | `LeverageHelper/Readers/`, the entry's `usage` |

The dialect, family, detector and reader names are **closed** enums, so the
compiler checks every switch over them. Entry ids are **open**, because they
are data, and the catalog conformance suite checks them (section 5).

### 1.3 A provider entry

API entry, abridged. Evidence objects are shown once and elided after.

```json
{
  "schema_version": 1,
  "id": "openrouter",
  "display_name": "OpenRouter",
  "kind": "api_token",
  "provider": "openrouter",
  "capabilities": {
    "runs_work": false, "reviews": true, "one_login_per_mac": false,
    "purposes": ["check", "review", "job"]
  },
  "runtime": {
    "transport": "http",
    "dialect": "openai_chat",
    "base_url": {"value": "https://openrouter.ai/api/v1",
                 "evidence": "documented", "source": "…", "checked_on": "…"},
    "auth": {"header": "Authorization", "scheme": "Bearer"}
  },
  "validity": {
    "method": "GET", "path": "/key",
    "rules": [
      {"when": {"status": [401, 403]}, "result": "rejected"},
      {"when": {"status": 200}, "result": "passes"},
      {"when": {"otherwise": true}, "result": "no_answer"}
    ],
    "figures": {"spend": "$.data.usage"}
  },
  "outcomes": [
    {"when": {"status": 402, "error_code": ["insufficient_credits"]},
     "outcome": "limit", "window": "spend",
     "reply": "http-limit-spend.json", "basis": "invented"},
    {"when": {"status": 429}, "outcome": "rate_limited",
     "reply": "http-rate-limited.json", "basis": "invented"},
    {"when": {"status": 401}, "outcome": "signed_out",
     "reply": "http-signed-out.json", "basis": "invented"},
    {"when": {"otherwise": true}, "outcome": "failed",
     "reply": "http-failed.json", "basis": "invented"}
  ],
  "models": {
    "default": null,
    "listing": "https://openrouter.ai/api/v1/models",
    "price_source": "reply_usage_cost",
    "items": [{"id": "…", "supports_tools": true, "context_window": 200000,
               "effort_values": {"low": "low", "high": "high"},
               "evidence": "provider listing", "source": "…",
               "checked_on": "…"}]
  }
}
```

Three points the review changed. A 403 is `failed`, not `signed_out`, so a
model or region refusal never signs out the whole credential. The 402 rule
requires an error field naming credits or quota and stays `invented` until a
reply is recorded (ADR 0009 is amended, section 5.4). `price_source` says
where spend comes from: the provider's reported cost on the reply, as
OpenRouter returns, or a per-model `price` with evidence.

CLI entry, abridged (Claude Code today). There is no argv template: the
`claude_json` family builds the argv in Swift, exactly as `ClaudeDriver`
does today, from these facts.

```json
{
  "id": "claude", "kind": "login", "provider": "anthropic",
  "capabilities": {"runs_work": true, "reviews": true,
                   "one_login_per_mac": false,
                   "purposes": ["check", "review", "build", "job", "action"]},
  "runtime": {
    "transport": "process", "family": "claude_json", "tool": "claude",
    "account_folder_variable": "CLAUDE_CONFIG_DIR",
    "model_flag": "--model", "effort_flag": "--effort",
    "status_check": {"…": "today's StatusCheck"},
    "sign_in": {"…": "today's SignIn"}, "installer": {"…": "…"}
  },
  "outcomes": {"detector": "claude_v1"},
  "usage": {"reader": "claude_v1"},
  "copy": {"sign_in_waiting": null},
  "models": {"…": "today's models.json entry"}
}
```

Gemini's entry carries `"reviews": false`, `"one_login_per_mac": true` and
`"copy": {"sign_in_waiting": "Sign in to Antigravity on this Mac. Leverage
continues on its own."}`, which today lives in `NeedsYouCopy.swift:63` and
`CredentialsCopy.swift:107`.

### 1.4 Data flow for one task run

1. The server picks a candidate credential for the seat, using
   `Leverage::Providers.runs_work?(credential, purpose)` where the code now
   checks `kind == "login"`. It sends the helper `start_seat` with role,
   provider, model, effort and work, unchanged (`seat_runs.rb:322-344`).
   The helper reads the transport from its generated copy of the catalog
   (AR-002).
2. The helper's `Launcher` looks up the descriptor:
   - `transport: process`: it locates the tool and the account folder, as
     today.
   - `transport: http`: it reads the token from the Keychain vault by
     credential id and writes it once to the runner's **stdin**, then
     closes the pipe. It never goes in the environment, argv, a file or a
     log (W-067).
3. The runner builds `RunnerConfiguration` from the descriptor, and
   `DriverFactory` picks `ProcessToolDriver` or `ModelLoopDriver`. The
   `RunnerLoop`, flows, prompts and answer parsers see only
   `ToolDriver.execute(ToolRunRequest) -> ToolRun`. The flows do change in
   one place: a builder reports spend computed by the driver instead of the
   constant `spend: 0` (`BuilderFlow.swift:369`, and likewise in
   `ReviewerFlow`, `CheckJob`, `JobFlow` and `DraftJob`).
4. **Process**: the family builds argv and parses the answer. On failure the
   `ToolRunRecord` (stdout, stderr, exit) goes to the entry's named
   detector, as today.
   **HTTP**: the loop encodes a turn with the dialect and posts it through
   `ProviderHTTPClient`. A 429 that no rule names as a limit is retried
   **per request** inside the loop, after 5, 15 and 45 seconds, so turns
   already taken are never replayed. It runs tool calls the purpose allows
   (version 1: read, list and search in the work folder, no shell, no
   writes) and repeats until a final answer, the step limit, the time
   limit, the context budget or the task's remaining cap. On a terminal
   failure it builds an `HTTPReplyRecord` and sends it to the outcome rules.
5. Only terminal outcomes (`limit`, `signedOut`, `failed`) reach
   `Interruption`. For HTTP, `Interruption` sees an already-decided outcome
   and never re-runs `attempt()` for a rate limit. A handoff mid-loop keeps
   only saved work, per the PRD's Saved work; the conversation is not
   carried to the next candidate.

### 1.5 How limits and sign-outs feed Handoff

Handoff is untouched downstream of `RunOutcome`. A `limit` or `signedOut`
becomes a `RunEndReport`, the helper sends `report_limit` or the sign-out
report, and the server's candidates, holds and `credential.switched` run as
today (ADR 0008).

For HTTP entries the rules see an `HTTPReplyRecord`, which holds exactly:
the status, the values of headers on the entry's allow-list
(`retry-after`, `x-ratelimit-reset-*`), and a fixed set of fields the
dialect extracts (`error.code`, `error.type`), each truncated to 64 bytes.
It holds no other body bytes, and HTTP rules cannot match free text. A reset
time comes only from a header or field the rule names, and a 429 is a
`limit` only when a rule names its window and an error field naming it,
which keeps "What counts as a limit" (PRD:737).

A token found signed out (a 401) needs a remedy the owner can act on.
Today `SignInAgain` refuses anything but a login (`sign_in_again.rb:20`),
so the `account_signed_out` Needs you item offers **Replace token** for a
token: the owner pastes a new token into the existing Refresh flow, the
checks run, and the credential returns to the order (W-066).

### 1.6 How credentials are resolved

- **Login**: as today. `account_folder_variable` and `env_extras` feed
  `ProviderCatalog.toolEnvironment` (CL-10). An entry with
  `one_login_per_mac: true` has no folder. The database keeps a partial
  unique index for each such entry (section 1.9).
- **API token**: the Keychain item `leverage API token`, keyed by
  credential id (ADR 0017). It reaches the runner over stdin, is held only
  in `ProviderHTTPClient`, and is applied with the entry's `auth.header`
  and `auth.scheme`. A loop subprocess, if a later version allows one, gets
  only `toolEnvironment`'s allow-listed environment, and the runner's own
  environment never contained the token.
- **Base URL**: every `base_url` host must be on an allow-list in the
  schema, mirroring `allowedHosts` in `ProviderCatalog.swift:97-113`, so a
  data row cannot send a token to an arbitrary host.
- **Custom endpoint** (any OpenAI-compatible URL the owner types): out of
  scope for version 1 (TBD, W-070).

### 1.7 Where the catalog lives and how the contract is generated

- **Home (AR-002).** `api/contract/providers/*.json` becomes the one home
  for provider facts. Folded into it:
  - `registry.json` `credential_providers` and `lists.provider_groups`;
  - the per-provider parts of `readers.json` and `models.json`;
  - the hand-written facts in `ProviderCatalog.swift`, with their
    `Evidenced` levels.

  The tested-providers lists stay in the registry, because they record eval
  results and are not provider facts.
- **Generator.** `scripts/generate_swift_contract.py` today writes three
  Swift files (`Contract.swift`, `AgentTools.swift`, `ModelCatalog.swift`)
  and reads `openapi.json` as input. It gains `Generated/Providers.swift`
  and token entries in `ModelCatalog.swift`, checked with `--check`.
- **OpenAPI** stays hand-written. `openapi_test.rb:275-289` already holds
  its six provider enums equal to the provider list; it reads that list
  through `Leverage::Providers` instead of `credential_providers`.
- **Rails** reads the JSON at boot through `Leverage::Providers`.
- **Model lists for API entries** are a snapshot in the entry, with
  evidence per model. `scripts/refresh_models.py`, maintainer-only and never
  in CI, rewrites a snapshot from the listing. Live refresh is TBD (W-069).

### 1.8 The alternative for running work on a token

At the owner gate (step 7), the owner picks one of two paths for running
work on an API token. Both use the same catalog; they differ only in
`runtime.transport`.

| | Path A: Leverage's own loop (`transport: http`) | Path B: an agent CLI pointed at the endpoint (`transport: process`) |
| --- | --- | --- |
| How | `ModelLoopDriver` over a wire dialect | A CLI that accepts a custom provider (Codex `model_providers`, opencode) runs with the token, as a `process` entry of its own family |
| Build and shell | Must be written: sandbox, path confinement, shell policy | The CLI's own sandbox (Codex `--sandbox`) |
| Token exposure | Held in one process's memory | Must enter the tool's environment or config, which ADR 0017 and W-067 forbid today; needs an ADR 0017 amendment |
| Limit detection | Data rules on HTTP replies | Through the CLI's output, so per-family detection of a provider's errors relayed by another tool (unverified how Codex reports a relayed 402) |
| Cost | 6 to 10 weeks for the full loop | 1 to 2 weeks per CLI, if its relay behaviour is as documented (unverified in this repository) |

This document details Path A, staged so that version 1 needs no shell.

### 1.9 What stays vendor code, and where

The goal is "vendor code only behind named, registered escape hatches",
not "no vendor code". The escape hatches, which the lint allows:

- tool families in `LeverageKit/Providers/Families/`;
- detectors in `LeverageKit/Detection/`;
- login usage readers in `LeverageHelper/Readers/` (ADR 0018);
- `api/db/migrate/`, `api/db/structure.sql` and
  `api/test/db/expected_schema.rb`.

The single-login rule is split today: `add_credential.rb:26` covers Gemini
and Grok, while the partial index
`index_credentials_one_gemini_login_per_workspace` (`structure.sql:1235`)
covers Gemini only. The plan keeps the database guarantee and makes it
match: a migration adds the missing Grok index, and the conformance suite
fails unless every `one_login_per_mac` entry has a matching partial index in
`structure.sql`. So a single-login provider is data plus one migration,
stated honestly, and no guarantee is weakened (AR-007).

## 2. Diagrams

### 2.1 Target architecture

```mermaid
flowchart TB
  subgraph Contract["api/contract (data, one home)"]
    PJ["providers/*.json<br/>identity, provider, capabilities, runtime,<br/>validity, HTTP outcomes, models + prices"]
    SC["meta/providers.schema.json<br/>(dialect, family, detector, reader names;<br/>host allow-list)"]
  end
  GEN["generate_swift_contract.py --check<br/>(writes Swift only)"]
  PJ --> GEN
  SC --> GEN
  GEN --> SW["Generated/Providers.swift<br/>Generated/ModelCatalog.swift"]
  PJ --> RB["Rails: Leverage::Providers<br/>(provider_of, runs_work?, capabilities, price)"]
  OA["openapi.json (hand-written)"] -. "openapi_test.rb equality" .- RB
  RB --> CAND["Candidates / Eligibility / Transitions / Costs"]
  CAND -- "start_seat (role, provider, model)" --> HL

  subgraph Mac["Mac (LeverageKit shared by helper + runner)"]
    SW --> DESC["ProviderDescriptor"]
    HL["Helper Launcher<br/>locate tool OR read Keychain token"]
    DESC --> HL
    HL -- "env: seat token; stdin: provider token" --> RUN
    subgraph RUN["Runner"]
      LOOP["RunnerLoop + flows<br/>(report driver's spend)"]
      FAC["DriverFactory<br/>switch transport"]
      LOOP --> FAC
      FAC -->|process| PTD["ProcessToolDriver"]
      FAC -->|http, gated| MLD["ModelLoopDriver<br/>read-only tools v1,<br/>429 retry per request,<br/>spend + cap stop"]
      PTD --> FAM["Tool families (Swift)<br/>argv + parse:<br/>claude_json, codex_jsonl,<br/>agy_status, grok_text"]
      MLD --> DIA["Wire dialects<br/>openai_chat (anthropic_messages later)"]
      DIA --> HTTP["ProviderHTTPClient<br/>host allow-list"]
    end
    FAM -- "ToolRunRecord" --> DET["Named detectors<br/>(Detector protocol)"]
    HTTP -- "HTTPReplyRecord<br/>(status, headers, error fields)" --> OR["OutcomeRules (data)"]
    DET --> INT["Interruption → RunOutcome"]
    OR --> INT
  end
  INT -- "RunEndReport (kind, window, reset)" --> HL
  HL -- "report_limit / signed_out" --> CAND
  PTD --> CLI["claude / codex / agy / grok"]
  HTTP --> API["OpenRouter / api.x.ai / others on the allow-list"]
```

### 2.2 Adding a provider

```mermaid
flowchart LR
  A["New provider entry"] --> Q{"HTTP API or CLI tool?"}
  Q -->|HTTP| D{"Dialect exists?<br/>(openai_chat after step 9)"}
  D -->|yes| R1["providers/id.json<br/>(host on allow-list, rules, models, prices)<br/>+ http reply files"]
  D -->|no| C1["One dialect codec<br/>+ stand-in endpoint"] --> R1
  Q -->|CLI| F{"Family exists?<br/>(usually no)"}
  F -->|no| C2["One family: argv + parser<br/>+ detector + stand-in handler"] --> R2
  F -->|yes| R2["providers/id.json<br/>(tool, folder var, flags, status, install)<br/>+ run replies"]
  R1 --> S{"one_login_per_mac?"}
  R2 --> S
  S -->|yes| M["Migration: partial index"] --> G
  S -->|no| G["Run generator<br/>commit generated Swift"]
  G --> T["Conformance suite over every entry"]
  T --> P["PRD rows (checked by check_provider_tables.py)<br/>+ CHANGELOG"]
```

## 3. Worked examples

These counts assume the migration in section 6 is finished, including the
gated steps. "Config" means JSON data, "code" means hand-written Swift,
Ruby or Python, "generated" means files the generator writes, and "docs"
means Markdown.

### 3.1 OpenRouter as an API provider

OpenRouter speaks the OpenAI chat-completions dialect at
`https://openrouter.ai/api/v1`. The row exists today as a token provider
whose only use is a validity check.

1. Edit `api/contract/providers/openrouter.json`: set `runs_work: true`
   with purposes `check`, `review` and `job`; add `runtime`; add HTTP
   `outcomes`; add a `models` snapshot with `supports_tools`,
   `context_window`, effort values and evidence. Config.
2. Add `mac/Tests/StandIns/replies/openrouter/http-limit-spend.json`,
   `http-rate-limited.json`, `http-signed-out.json` and `http-failed.json`.
   Config, required by the conformance suite.
3. Run `python3 scripts/generate_swift_contract.py`. The OpenAPI enums do
   not change, because `openrouter` is already in them.
4. Update the PRD "Two kinds" and "What each account shows" rows, which
   `check_provider_tables.py` (added in step 7) compares with the catalog,
   and add a CHANGELOG entry.

**Total: 5 config files, 2 generated and 2 docs, no code** — but only
after step 9 has made `provider_api.py` and `check_reply_fixtures.py`
catalog-driven. Today `provider_api.py:23-29` hard-codes an `ENDPOINTS` map
by provider id and serves only validity GETs (`do_GET`, line 163), and
`check_reply_fixtures.py:26-41` hard-codes its provider list, response
headers and reply kinds (`run`, `status`). Both are code written once in
steps 7 and 9, not per entry.

### 3.2 Grok API (xAI)

xAI serves an OpenAI-compatible chat endpoint at `https://api.x.ai/v1`. The
row `grok_api` exists today.

1. Edit `providers/grok_api.json` as for OpenRouter. The blocked-key branch
   in `TokenChecks.swift:52-58` becomes two validity rules, in the validity
   vocabulary: `$.blocked == true` → `rejected`, and `$.blocked` missing →
   `no_answer`, which keeps today's `grokBlocked` nil case. That Swift
   branch is deleted. Config.
2. Add the `replies/grok_api/http-*.json` files. Config.
3. Regenerate, and update the PRD rows and CHANGELOG.

**Total: 5 config files, 2 generated and 2 docs, no code**, on the same
condition as 3.1. Unverified: which xAI header or field states a window or
reset. Until a recorded or documented reply shows one, every xAI 429 is
`rate_limited`, no `limit` rule is written, and the entry carries an
explicit `"limit": "none_known"` marker with a basis.

### 3.3 opencode as a new CLI agent

The output format of `opencode run --format json` was not verified for
this proposal. A new family is expected, as for every CLI so far.

1. New `api/contract/providers/opencode.json`: `kind: login`; `provider:
   TBD`, because opencode reaches many vendors (W-068); `transport:
   process`, `family: opencode_json`, `tool: opencode`; flag names; the
   account-folder variable, if opencode honours one (unverified);
   `status_check`, `sign_in` and `installer` from allow-listed HTTPS hosts;
   capabilities, including `reviews` (unverified); `detector`; `models`
   with evidence. Config.
2. New `LeverageKit/Providers/Families/OpenCodeJSON.swift`: argv per
   purpose and the parser, about 60 to 120 lines. One case in the closed
   `ToolFamily` enum. Code.
3. New `LeverageKit/Detection/OpenCodeDetector.swift` and its registration,
   unless opencode's limit text is already covered. Code.
4. Tests for both, and a golden argv test per purpose. Code.
5. `mac/Tests/StandIns/provider_tool.py`: one handler for the family, with
   the tool's name, version and folder variable read from the catalog; and
   `mac/Tests/StandIns/bin/opencode`, a three-line shim. Code.
6. Five replies under `replies/opencode/`. Config.
7. Regenerate the Swift; add `opencode` to the six hand-written enums in
   `openapi.json`, which `openapi_test.rb` checks. Generated and config.
8. Update the PRD tables, ARCHITECTURE "Providers' tools", CHANGELOG and
   AGENTS.md "Current state". Docs.

**Total: 7 config files, 5 to 6 code files (about 250 to 400 lines with
tests), 2 generated files and 4 docs.** Compared with today, the code is
the same size; what disappears is the other 19 places in 15 or more files,
six of which fail silently.

## 4. PRD section (ready to merge)

> Draft for `docs/PRD.md`, to go under Credentials as "Provider entries".
> It keeps the PRD's meaning of **provider** (the vendor: a login and an API
> token of one vendor are one provider, PRD:649). It proposes one new term,
> Provider entry, and the amendments listed at the end. Requirement IDs
> continue from FR-054 so that `check_prd_ids.py` and the AR-002 check see
> them.

### Provider entries

**Problem.** The facts about each kind of credential are spread across
three contract files, a hand-written Swift catalog, four per-provider switch
statements in three Mac programs, app constants (the Gemini review rule is
restated in nine places, including the Reviewer filter in Connect and
Change) and three Ruby group maps. Adding one touches 19 or more places,
six of which fail only when a seat runs. The single-login rule is in Ruby
for Gemini and Grok but in the database for Gemini only. An API token can
be checked but cannot carry out a task.

**Goals.**

1. Each kind of credential is described once, as data, in the contract.
   The server, the helper, the reference runner and the app read that one
   description.
2. Vendor code exists only behind named escape hatches: a tool family, a
   detector, a login usage reader, a migration.
3. An HTTP provider entry that speaks a known wire dialect is added with
   data and reply files only.
4. Limits and sign-outs from either transport reach Handoff through the
   same outcome kinds.
5. Once the owner settles the Open decision, an API token can be a
   Candidate for the purposes its entry allows, and its spend counts
   against task caps and project budgets.

**Non-goals.** Running a model call on the server; live model catalog
updates without a release (W-069); owner-defined endpoints (W-070);
hosting agents over the Agent Client Protocol; build or outward actions on
an API token in version 1.

**Proposed Term.**

| Term | Meaning |
| --- | --- |
| Provider entry | The contract's one description of a kind of credential: its provider, kind, capabilities, how a run reaches it, which replies mean a limit or a sign-out, and its models and prices. A provider has one entry per kind it offers, for example Grok (login) and Grok API (API token). |

**Requirements.**

| ID | Requirement | Acceptance criteria |
| --- | --- | --- |
| W-055 | Each kind of credential has exactly one provider entry in `api/contract/providers/`, validated by a schema. Provider facts are stated only there, in generated files, in tests, and in the named escape hatches. | The schema check fails on an unknown field, an unknown dialect, family, detector or reader name, a missing required field, or a fact without an evidence level. `credential_providers`, the provider parts of `readers.json` and `models.json`, and the hand-written `ProviderCatalog` facts no longer exist. A secret scan of every entry finds nothing. |
| W-056 | The Swift descriptors and model catalog are generated from the entries. The server reads them through one module. `openapi.json` stays hand-written and is held equal. | `generate_swift_contract.py --check` fails when an entry changes without a regeneration. `openapi_test.rb` holds the six provider enums equal to the entries. |
| W-057 | The PRD's "Two kinds" and "What each account shows" tables agree with the entries. | `scripts/check_provider_tables.py` fails when a row names a provider entry that does not exist, or misses one; its self-test proves it fails on a planted row. |
| W-058 | No Ruby or Swift source outside the allowed paths names a provider entry id. | `scripts/check_provider_ids.py` fails on a literal id outside generated files, tests, families, detectors, readers, `api/db/` and the contract; its self-test proves it. |
| W-059 | Capabilities replace provider special cases: `runs_work` with its `purposes`, `reviews`, and `one_login_per_mac`. | With `reviews: false` on Gemini: a General seat on Gemini still does no review (PRD Clients); Connect and Change still hide Gemini logins for the Reviewer role; the runner's `reviews()` check reads the capability. Board, eligibility and candidates give the same answers as before on the golden traces. A workspace still holds one Gemini login and one Grok login, enforced by the transition and by a partial unique index for each `one_login_per_mac` entry. |
| W-060 | "Can carry out work" is `runs_work` for the purpose, not `kind == login`. | `candidates.rb:24`, `connect_seat.rb:64`, `change_seat.rb:150`, `report_limit.rb:91`, `report_job_limit.rb:67` read `runs_work?`; `install_tool.rb:17` reads `transport == process`. `credential_order.rb:14` (CR-29, logins above tokens) stays a kind rule, because it is order policy. With every API entry at `runs_work: false`, behaviour is unchanged. |
| W-061 | A CLI provider entry names a tool family that builds its argv per purpose and reads its output. | For each of the four current tools, a golden test shows the same argv as today for check, build and review, including Claude's flag order, Codex's optional `-o` and Antigravity's `--print-timeout`. No read-only purpose's argv contains a permission-skipping flag, checked against each family's blocklist. |
| W-062 | CLI detection stays in named detectors. HTTP detection is a data rule list per entry over a bounded reply record. | Every `runs_work` entry has a detector or rules covering limit (or `none_known` with a basis), rate limited, signed out and failed. Each HTTP rule names a reply file that exists and gives its outcome. An HTTP limit rule requires a status and an error field naming credits, quota or a window. A 403 is `failed` unless a named error code says the key is invalid. `HTTPReplyRecord` holds status, allow-listed headers and dialect-extracted error fields of at most 64 bytes, and a test shows it cannot hold other body bytes. |
| W-063 | `native_effort` agrees with the entry: an effort flag for a process entry, `effort_values` per model for an HTTP entry. | The conformance suite fails on a mismatch. |
| W-064 | An HTTP entry names a dialect, a base URL on the host allow-list, and an auth header. The reference runner reaches it through one HTTP client. | The suite fails on a host off the allow-list. One loopback endpoint per dialect in `provider_api.py`, configured from the catalog, serves every entry of that dialect; `check_reply_fixtures.py` reads its providers from the catalog and accepts an `http` reply kind. No automated test reaches a real host. |
| W-065 | A run on an API token reports spend, and stops before passing the task's remaining cap. | Spend per turn comes from `price_source`. The loop stops when the next request could pass the remaining cap, and the existing budget hold opens. An e2e case reaches a project budget on a token run. |
| W-066 | A token found signed out has a remedy. | The `account_signed_out` Needs you item offers Replace token for an API token, through the existing Refresh flow. An e2e case: an HTTP stand-in returns 401, the work moves on, the owner replaces the token, and the credential returns. |
| W-067 | An API token reaches the run over the runner's stdin, read once into memory. | The token is absent from argv, the runner's environment, every file, log, event and fixture, and from the environment of any process the runner starts; a test proves each. |
| W-068 | TBD: the provider of an entry that reaches several vendors (opencode). | Until decided, such an entry is its own provider. The provider rule behaves exactly as today for the nine current entries. |
| W-069 | TBD: whether model lists of API entries refresh at run time. Version 1: a snapshot with evidence, `supports_tools`, `context_window` and `checked_on`. | `check_model_catalog.py` accepts token entries. The server rejects a model not in the snapshot, and refuses a model without tool support for any purpose that needs tools. |
| W-070 | TBD: owner-defined OpenAI-compatible endpoints. | Not built in version 1. |
| W-071 | TBD (owner gate): what carries out a task on an API token, Path A or Path B. If Path A: version 1 takes `check`, `review` and `job` only, with read, list and search tools confined to the work folder, no shell and no writes. | Until settled, every API entry has `runs_work: false` and the Candidate term is unchanged. Under Path A, a build or an outward action is never offered to a token seat. |
| W-072 | Restart, Needs you and Handoff (FR-048 to FR-050) work for both transports; a short rate limit on HTTP is retried per request. | `e2e_handoff.sh` gains an HTTP stand-in seat that ends with a 402 limit and moves to the next Candidate. A unit test shows a 429 on turn N does not repeat turns 1 to N-1. |

**Amendments to existing PRD text.**

- PRD:611 (Clients): "It drives the provider's own tool without a screen"
  becomes "It drives the provider's own tool without a screen, or, for an
  API token whose entry allows it, its own agent loop over the provider's
  API." The General-on-Gemini sentence names the `reviews` capability.
- PRD:739 (Detection): "by fixed rules in code" becomes "by a named
  detector in code for a provider's tool, or by the data rules of its
  provider entry for a provider's API".
- PRD:747: "When a login is found signed out" becomes "When a credential
  is found signed out", with the token remedy of W-066.
- PRD:751 (Which model continues): add "A handoff between a login and an
  API token of the same provider uses the model and effort set on the
  target credential", since CLI model ids and efforts do not carry over to
  a wire dialect.
- Terms: Candidate (line 68) drops "An API token is not available until…"
  once W-071 is settled; Helper (line 69) adds "or hands an API token to
  the run"; the Login and API token rows (lines 643-644) name what runs a
  task on each.

## 5. Engineering practice

### 5.1 Patterns used

- **Declarative registry.** Provider facts are data rows, validated by a
  schema, compiled by the existing generator for Swift, and read directly
  by Rails. This follows Catwalk, Codex `model_providers` and Goose's JSON
  tier.
- **Strategy over a closed set.** Wire dialects, tool families, detectors
  and readers are strategies chosen by name from data. Each set is a closed
  Swift enum, so the compiler covers the code; the open set of entries is
  checked by tests.
- **Ports and adapters.** `ToolDriver` is the port, `ProcessToolDriver` and
  `ModelLoopDriver` its two adapters, `DriverFactory` the one branch.
- **Anti-corruption layer.** Dialect decoders, family parsers, detectors and
  outcome rules keep vendor shapes out of `RunnerLoop`, `Interruption` and
  Handoff.
- **Small rule engine, for HTTP only.** `OutcomeRules` matches status,
  allow-listed headers and bounded error fields. It is introduced with its
  first users (step 8), not before.
- **Pure transform with a single executor** (P4). `ProviderHTTPClient` and
  `ProcessToolDriver` are the only executors.
- **Contract tests**, parameterised over every entry and every dialect.

### 5.2 Dependency direction (AR-005)

Unchanged, and no new code unit. `LeverageKit` owns descriptors, dialects,
families, detectors, outcome rules and `ProviderHTTPClient`;
`LeverageRunner` owns the drivers and the loop; `LeverageHelper` owns the
launcher, vault and readers; `LeverageApp` reads descriptors through
`LeverageKit`. The runner and helper never import each other. No HTTP or
LLM SDK is added (AR-004). If schema validation in Python wants
`jsonschema`, it is declared and pinned; otherwise the hand-written check
style is extended.

### 5.3 Testing plan

1. **Catalog conformance suite** (Swift in `LeverageKitTests`, and a Python
   twin `scripts/check_providers.py`), over every entry: schema valid, every
   fact has evidence, names known, read-only argv free of blocked flags,
   effort agreement, models with evidence, `supports_tools` for tool
   purposes, outcome kinds covered with existing reply files, no
   environment extra starting with `LEVERAGE_`, installer and base URL hosts
   allow-listed, display names unique, a partial index for each
   `one_login_per_mac` entry. `DetectorFixtureTests` is generalised, not
   weakened (AR-007).
2. **Family suite**: golden argv per purpose and golden stdout per family.
3. **Dialect suite**: golden request bodies, recorded streams with tool
   calls, error extraction.
4. **Stand-ins**: `provider_tool.py` and `provider_api.py` read the catalog;
   `provider_api.py` gains a POST chat endpoint per dialect with tool-call
   conversations, 401, 402, 403 and 429; `check_reply_fixtures.py` gains
   the `http` kind.
5. **Agent loop**: read-only tools refuse a write and a path outside the
   folder; step, time and context limits; cancellation stops the request;
   per-request 429 retry; spend per turn and the cap stop; the token absent
   from every child environment.
6. **Lints**: `check_provider_ids.py`, `check_provider_tables.py` and their
   self-tests.
7. **End-to-end**: `e2e_core_loop.sh` with an HTTP stand-in reviewer;
   `e2e_handoff.sh` with a 402 move and a 401 Replace token; a budget case.
8. **Real checks** (maintainer only): `real_provider_run.sh` gains
   `openrouter` behind `LEVERAGE_REAL_PROVIDER`.

### 5.4 Architecture rules touched

| Rule | Effect |
| --- | --- |
| AR-001 | Each step below is one requirement-scoped PR. The outcome engine and the transport switch arrive with their first users, not as speculative layers. |
| AR-002 | Central. Removes `ProviderNames`, `oneForTheMac`, every `== .gemini`, the three group maps, `SINGLE_LOGIN_PROVIDERS`, the stand-in constants and the script lists. |
| AR-003 | New ADRs: "Provider entries and the generated catalog", and "Running work on an API token" (after the owner gate). Amended: ADR 0009, to allow HTTP limit rules of status plus a named error field, `invented` until a reply is recorded; ADR 0017, for the stdin channel; ADR 0008, for login-only wording. |
| AR-004 | No new runtime dependency. |
| AR-005 | No new direction. |
| AR-006 | One provider HTTP client; one outcome vocabulary for both transports. |
| AR-007 | Fixture and equality tests change shape and gain cases. The database single-login guarantee is extended to Grok, not dropped. |

## 6. Migration plan

Small PRs in order. Steps 1 to 7 change no behaviour for the owner and pay
off for CLI providers. Estimates are for one engineer who knows the
codebase.

| # | PR | Effort |
| --- | --- | --- |
| 1 | Schema (with evidence on every fact) and `providers/*.json` holding today's facts. The generator reads them and emits byte-identical `Contract.swift` and `ModelCatalog.swift`; `meta/registry.schema.json` and `meta/models.schema.json` change. | 4 to 5 days |
| 2 | Move the 31 files that read `credential_providers` (Ruby lib, contract and db tests, `provider_world.rb`, `check_model_catalog.py`, `RegistryDecodingTests.swift` and others) to the catalog. | 3 to 4 days |
| 3 | `Leverage::Providers` in Rails: three group maps, `review_provider`, the `gemini` review checks (now `reviews`), `SINGLE_LOGIN_PROVIDERS` and the Grok partial-index migration, the W-060 sites. Golden traces unchanged. | 3 to 4 days |
| 4 | Swift: generated descriptors replace `ProviderEntry` and `TokenProviderEntry`; `ProviderID` is open; remove `ProviderNames`, `oneForTheMac`, every `== .gemini` (including the Reviewer filters), and move sign-in copy into entries. | 4 to 5 days |
| 5 | CLI: the four drivers become tool families in `LeverageKit`, reading flag names and tool facts from the descriptor; golden argv tests. `provider_tool.py` reads the catalog. | 3 to 4 days |
| 6 | Token validity rules and usage figures as data, including Grok's blocked flag. | 2 to 3 days |
| 7 | `check_provider_ids.py`, `check_provider_tables.py`, `check_reply_fixtures.py` catalog-driven, the conformance suite at full strength. | 2 to 3 days |
| — | **Owner gate:** settle W-071 (Path A or B) and W-067. ADR. | owner |
| 8 | `RunRecord`, `HTTPReplyRecord`, `OutcomeRules`; ADR 0009 amendment. | 3 to 4 days |
| 9 | `openai_chat` dialect with streaming tool calls; `ProviderHTTPClient` with the host allow-list; `provider_api.py` chat endpoint. | 7 to 10 days |
| 10 | `ModelLoopDriver` version 1: read, list and search tools with path confinement; step, time and context budget with prompt truncation against `context_window`; per-request 429 retry; cancellation; spend per turn, the flows' `report_cost` change and the cap stop; `DriverFactory`. | 15 to 20 days |
| 11 | Launcher and stdin token channel; model catalog for token entries; `refresh_models.py`; Replace token remedy. | 5 to 7 days |
| 12 | App: offer API tokens to Connect, Roster, Agent wait and Setup for their purposes. | 3 to 5 days |
| 13 | `runs_work: true` on OpenRouter and the Grok API for check, review and job; e2e cases; real check; docs. | 3 to 4 days |
| later | Build on a token: write tools, a shell policy and a sandbox (for example a seatbelt profile), outward actions, the `anthropic_messages` dialect. A separate ADR. | 20 to 30 days |

**Total to version 1 (steps 1 to 13): about 57 to 78 engineer-days, 11 to
16 weeks.** Steps 1 to 7 take about 21 to 28 days. Steps 8 to 11 (the API
half) take 30 to 41 days, 6 to 8 weeks. Build on a token adds 4 to 6 weeks
more, so the full API half is 10 to 14 weeks. Path B replaces steps 8 to
11 with about 1 to 2 weeks per CLI, if its relay behaviour is as documented.

## 7. Pros, cons, risks

### Pros

- Cheapest per API provider once the dialect exists: one row and reply
  files for any `openai_chat` endpoint on the allow-list.
- Fits Leverage's pipeline: contract JSON, the generator with `--check`,
  equality tests, and a new PRD-table check.
- Tests run per dialect and per family; one stand-in endpoint covers every
  row of a dialect.
- Removes every silent omission found today (`ProviderShapes` `default:
  nil`, `UsageReaders`, `AccountFacts`, `oneForTheMac`, the Gemini review
  rule), each becoming a failing conformance test.
- Closes real gaps: the single-login rule now enforced in the database for
  Grok too; three group maps that disagree; effort flags unchecked.
- Spend and budgets work for token runs from the first version.

### Cons

- For CLI tools the saving is in scattered sites, not in per-tool code: a
  new CLI still needs a family, a detector and a stand-in handler.
- Making entry ids open gives up compiler exhaustiveness for providers; the
  conformance suite replaces it, and a test is easier to skip than a build
  error.
- The API half is a large new component with real money at stake. Even
  version 1, with no shell, is 6 to 8 weeks.
- A single-login provider still needs a migration.
- An aggregator such as opencode or OpenRouter does not fit "one entry, one
  provider" (W-068).

### Risks and mitigations

| Risk | Mitigation |
| --- | --- |
| Quirky vendors bring id branches into the loop, as Crush's 2,450-line `coordinator.go` did. | `check_provider_ids.py` fails the build. Quirks become dialect options in data or a new dialect. |
| A runaway loop spends money. | Spend per turn, the cap stop, the step limit and the budget hold (W-065). |
| A data row sends a token to a hostile host. | Base URL host allow-list in the schema (W-064). |
| A token leaks to a child process. | Stdin channel, never in the environment; child environments allow-listed; tests (W-067). |
| A 429 at turn N replays the conversation. | Per-request retry inside the loop; only terminal outcomes reach `Interruption` (W-072). |
| A 403 for one model signs out the credential. | 403 is `failed` unless a named error code says otherwise (W-062). |
| Model snapshots go stale. | `refresh_models.py`, dated evidence; the server refuses unlisted models, so staleness narrows choice and never breaks a run. |
| The schema changes and breaks old entries. | `schema_version` from day one; the generator refuses an unknown version. |

### When you would NOT choose this option

- **When CLI tools stay the main way work runs.** The catalog still pays for
  itself by removing silent omissions, but the descriptor-and-ports option
  (P8) does the same with less machinery.
- **When the owner picks Path B or decides tokens never carry out work.**
  The dialect, outcome rules and loop are then unused, and only steps 1 to 7
  remain.
- **When compile-time exhaustiveness over providers is a firm requirement.**
- **When the long tail of providers is not a goal.**

## 8. Adversarial review

Two reviews were run: a code-truth review and a design attack. Each claim
was checked against the code before it was accepted.

| Issue | Severity | Lens | Resolution | Why |
| --- | --- | --- | --- | --- |
| `openai_chat` stand-in said to exist already | major | code-truth | fixed | `provider_api.py` serves only validity GETs; 3.1 now says the stand-in comes in step 9, and steps 7 and 9 make it and `check_reply_fixtures.py` catalog-driven. |
| PRD tables said to be checked against the contract | major | code-truth | fixed | No check does this today; W-057 adds `check_provider_tables.py` in step 7. |
| `general_reviews` mis-scoped | major | code-truth | fixed | Renamed `reviews`; W-059 covers the General exclusion, the Reviewer filters and the runner's `reviews()`. |
| Gemini partial index, vendor copy, "no other file" | major | code-truth | fixed | Section 1.9 keeps and extends the index (adds Grok), the suite checks one index per flagged entry; copy moves into entries; lint allow-list includes `api/db/`. |
| Missed login-only sites | major | code-truth | fixed | W-060 lists all sites; `credential_order.rb` kept as policy; W-066 adds Replace token for a signed-out token. |
| Agent loop under-estimated, no spend | major | code-truth | fixed | Itemized step 10 (15 to 20 days); API half 6 to 8 weeks for version 1, 10 to 14 with build; W-065 spend and cap stop. |
| "Code never written per vendor"; argv templates cannot express drivers | major | code-truth, design-attack | fixed | Argv templates dropped: argv stays Swift per family, only facts move to data. Goal restated as named escape hatches. Golden argv test covers flag order, `-o` and `--print-timeout`. |
| Generator said to write Ruby and OpenAPI | minor | code-truth | fixed | It writes Swift only; OpenAPI stays hand-written under `openapi_test.rb`. |
| PR 1 scope and evidence loss | minor | code-truth | fixed | Split into PR 1 (schema, generator) and PR 2 (31 consumers); evidence required on every fact. |
| Grok blocked rule mixed vocabularies | minor | code-truth | fixed | Separate validity vocabulary with an explicit missing-field rule. |
| PRD:739 and PRD:611 unamended | minor | code-truth | fixed | Amendments listed in section 4. |
| Token through environment | minor | code-truth, design-attack | fixed | Stdin channel, never the environment; W-067 tests child environments. |
| 403 → signed out | minor | code-truth | fixed | 403 is `failed` unless a named code says the key is invalid. |
| Loop underspecified; consider Path B | blocker | design-attack | fixed | Version 1 is check, review and job only, read-only tools, no shell; build is a later gated ADR; Path B set out in 1.8 for the owner. |
| No budget enforcement during a run | major | design-attack | fixed | W-065 and a budget e2e case. |
| 429 retry replays the loop | major | design-attack | fixed | Verified at `Interruption.swift:95-125`; per-request retry and W-072 test. |
| "Provider" term conflicts with PRD | major | design-attack | fixed | Provider keeps the vendor meaning; the row is a Provider entry; JSON field `provider` is the vendor. The `credentials.provider` column still holds the entry id, an existing name left as is. |
| Model and effort on same-provider handoff | major | design-attack | fixed | PRD:751 amendment: a transport change takes the target credential's model and effort; dialects carry `effort_values`. |
| 402 status rule breaks ADR 0009 | major | design-attack | fixed | Rule needs a named error field; basis `invented`; ADR 0009 amended under AR-003. |
| HTTP record contradicts "no body text" | major | design-attack | fixed | Record is status, allow-listed headers and bounded extracted fields; no text matching for HTTP. Grok `$.blocked` is a validity rule on a 200 Add reply, not a failure record, so it is not a contradiction. |
| Argv DSL adds code | major | design-attack | fixed | Same fix as above: no DSL. |
| Vendor code claims false; single-login needs migration | major | design-attack | fixed | Escape hatches named and allow-listed; migration stated. |
| Token to any host | major | design-attack | fixed | Base URL host allow-list (W-064). |
| MP- IDs invisible to checks | minor | design-attack | fixed | Renumbered W-055 to W-072; amendments added. |
| Stand-in missing; no `supports_tools` | minor | design-attack | fixed | Stand-in in step 9; `supports_tools` and `context_window` per model (W-069). |
| OutcomeRules engine speculative in step 5 | minor | design-attack | fixed | Moved to step 8 with its first users; CLI detectors stay the `Detector` protocol. |
| A builder needs a shell to attach evidence | (within blocker) | design-attack | open | Not verified in this revision; it is moot for version 1, which refuses build on a token, and is a question for the later build ADR. |
| Codex `model_providers` relay of 402 and token handling (Path B) | — | design-attack | open | Unverified in this repository; the owner decides at the gate after a spike. |

**Strongest counterargument against this option.** After the review, the
CLI half of this option is mostly the descriptor-and-ports option under
another name: facts move into data, but every new CLI tool still needs a
family, a detector and a stand-in, because agent CLIs do not share an
output format. The distinct value of the wire-family pattern is on the API
side, and that value is only realised by owning an agent loop: 6 to 8 weeks
for a version that cannot build, and 10 to 14 weeks for one that can, with
sandboxing and spend that Leverage has never had to own. If Path B works —
an existing CLI with its own sandbox, pointed at OpenRouter — the owner gets
build-capable token runs for a fraction of that, and the dialect machinery
here becomes cost without a user. The option is strongest only if the owner
wants many HTTP providers and accepts owning the loop.
