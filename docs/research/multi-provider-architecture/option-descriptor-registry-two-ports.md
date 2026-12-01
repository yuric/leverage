# Option 1 (rev 3): provider and harness descriptors, two runtime ports

This document proposes, for the owner's decision, how Leverage would apply
pattern P8 of [patterns.md](patterns.md) so that both CLI-tool providers and
API providers can be added quickly: one generated descriptor per credential
provider, one per harness (the thing that runs the work), two runtime ports
and one outcome vocabulary. It is revision 3. Revision 2 answered two
adversarial reviews (section 8). Revision 3 won the vote against
[Option 2](option-wire-family-declarative-catalog.md) and
[Option 3](option-canonical-format-translation-gateway.md), and takes in
the ideas the judges asked it to borrow from them, each checked against the
code first (section 9).

## Summary

- Two axes, not one. A **credential provider** is the registry's
  `credential_providers` value, which says who issues and bills a
  credential (`claude`, `claude_api`, `openrouter`). Several credential
  providers can belong to one **provider** in the PRD's sense, which the
  registry records as the provider group. A **harness** is what carries
  out the work (`claude_code`, `codex`, `agy`, `grok`, later `opencode`
  and `leverage_loop`). A run is a (harness, credential) pair; the runtime
  (`cli_tool` or `leverage_loop`) belongs to the harness.
- Every fact lives once in `api/contract/`: identity and kind in
  `registry.json` (unchanged), credential-side facts in one file per
  credential provider (`providers/<id>.json`), harness facts in one file
  per harness (`harnesses/<id>.json`), and model facts in `models.json`
  (where `native_effort` already lives). Each new file carries a
  `schema_version`. One generator carries them to Rails, the helper, the
  runner and the app.
- At run time the `ToolDriver` seam has two ports: the CLI port (today's
  `ProcessToolDriver` plus one translation file per harness, holding its
  argv, its parser and its detector) and, only if the owner chooses it,
  the model port (a Leverage-owned loop over wire adapters and a
  content-block turn). The translations do no I/O; `ProcessToolDriver` and
  `ProviderHTTP` are the only executors.
- Both ports end in today's `RunOutcome` (limit, rate limited, signed out,
  failed); the answer still returns through `ToolRun.answered`.
- Phase 1 (descriptors, capability facts, lints, CLI port cleanup, the
  HTTP executor) needs no PRD decision; two of its steps are behavior
  changes and are marked so.
- The Open decision "What carries out a task on an API token" is costed
  with two answers: **2a**, a token through an existing CLI harness that
  takes a key, and **2b**, the Leverage-owned loop. Codex no longer speaks
  chat completions, so the first 2a harness is opencode, after a spike;
  Codex runs a token only against an endpoint that speaks the Responses
  API. Requirements that only 2b needs are conditional.
- An API token reaches the runner on its standard input, read once, and is
  never in the runner's environment.

## 1. How it maps onto Leverage

### 1.1 What stays and what changes

Facts verified at commit 24bc3b6 (see
[current-state-mac.md](current-state-mac.md) and
[current-state-api.md](current-state-api.md)), and re-checked for this
revision:

- `Provider` is a closed Swift enum generated from
  `api/contract/registry.json` `credential_providers` (nine entries, kinds
  `login` and `api_token`, five provider groups).
- `ToolDriver.execute(ToolRunRequest) -> ToolRun` is a process-agnostic
  input seam (`mac/Sources/LeverageRunner/ToolDriver.swift` 83-85).
  `RunOutcome` (`limit`, `rateLimited`, `signedOut`, `failed`) lives in
  LeverageKit (`Detection/RunOutcome.swift`). The answer is not a
  `RunOutcome`: it is `ToolRun.answered(ToolAnswer)`. `ToolRun.failed`
  carries a `ToolRunRecord` (stdout, stderr, exit status).
- The runner is tied to a tool beyond driver construction.
  `ToolConfiguration.init` refuses any provider whose kind is not `login`
  and requires `LEVERAGE_TOOL_PATH` (`RunnerConfiguration.swift:103-110`);
  `workRoot` defaults to the tool's support folder (:191-195); a Gemini
  case sits at :231; `EvalRun.swift:325` repeats the login gate; the
  helper's `Launcher.start` fails `start_seat` when no tool is located
  (`Launcher.swift:56-64`). `Interruption` already takes an injected
  `signInStatus` closure (`Interruption.swift:41-51`); only its
  `runner(tool:)` factory (:58-66) builds it from the tool.
- Factory switches on `Provider`: `ProviderShapes.shape`,
  `Detectors.detector`, `UsageReaders.reader`, `TokenReaders.read`
  (`TokenReaders.swift:14-31`, exhaustive and listing the login cases),
  and `ProviderCatalog.loginUsage` (`ProviderCatalog.swift:230-273`).
- Only the runner uses the detectors: `Interruption.swift:75` is the one
  caller of `Detectors.detector` outside `LeverageKit/Detection` and its
  tests. The helper uses `RunOutcome` and `RunEndReport`
  (`InterruptionReporter.swift`, `Launcher.swift`), not the detectors.
  LeverageApp and LeverageMCP both import LeverageKit.
- The token validity rules (401 and 403 as signed out, Grok's blocked
  flags) live in the helper (`TokenReaders.swift:9-33`,
  `TokenChecks.swift:52-58`). `ProviderHTTP` is helper-internal
  (`LeverageHelper/Tokens/ProviderHTTP.swift`) and has six guards: the
  loopback override `LEVERAGE_PROVIDER_API_BASE` is refused in a bundled
  binary and accepts only `http` on 127.0.0.1 with no path, query or
  credentials (:46-60); a loopback request needs a token matching the test
  marker `LVRG-TOKEN-[0-9a-fA-F]{12}` (:36, :68-70); an ephemeral session
  with no cache, cookies or credential store (:90-97); only allow-listed
  response headers are kept (:98); redirects are refused (:183); the body
  is capped at 1 MiB (:127). Its bundle check calls
  `TokenVaults.isBundled`, which is also helper-internal. AR-005 keeps the
  runner from importing the helper.
- The app already hands a token to the helper on the helper's standard
  input (ADR 0017). The helper hands the seat token to the runner in the
  environment (`Launcher.swift:143-150`), and `Subprocess` can start a
  child with its standard input open (`Subprocess.swift:118-121`).
- Codex removed `wire_api = "chat"`: its `WireApi` has the single variant
  `Responses`, and the deserializer rejects `"chat"`
  ([research/codex-cli.md](research/codex-cli.md), lines 28-33).
  opencode reaches OpenAI-compatible endpoints through a configured
  provider block ([research/opencode.md](research/opencode.md)); its
  headless flags, output format and key variable are not verified.
- Rails builds the provider-to-group map three times and hard-codes Gemini
  in `candidates.rb:173`, `eligibility.rb:255-257` and `reads/board.rb:234`.
  Two of the group lookups treat an unknown provider as its own group
  (`candidates.rb:196-201`, `rules/provider_record.rb:39-43`); the third
  raises (`gating/stand_in.rb:231-236`). Two `review_provider` methods
  answer slightly different questions (`eligibility.rb:284-288`,
  `rules/provider_rule.rb:51-56`). Nine Rails sites test
  `kind == "login"`, with three different meanings (table in 1.6).
- On a handoff within a provider group, `Candidates.model_for` and
  `effort_for` keep the seat's model and effort whatever the target
  credential is (`candidates.rb:120-130`).
- The single-login rule is split: the database has a per-workspace unique
  index for Gemini only (`structure.sql:1235`), and Ruby also covers Grok
  (`add_credential.rb:26`).
- Every runner flow reports `spend: 0` (`BuilderFlow.swift:369`,
  `JobFlow.swift:136`, `ReviewerFlow.swift:144` and others), and
  `ToolAnswer` carries one `tokens: Int`. `report_cost` already reports
  "tokens and spend since the last report", so it can be called more than
  once per task.
- `report_limit` and `run_started` require a `tool_version`
  (`openapi.json` near line 13578), which the helper takes from the
  located tool (`Launcher.swift:99`, :109). `DetectorFixtureTests` checks
  each detector's tested tool versions against its recorded replies
  (:65-73).
- `generate_swift_contract.py:629` refuses a non-login provider in
  `models.json`. The stand-ins hard-code provider lists:
  `provider_api.py:23-29` (`ENDPOINTS`) and `check_reply_fixtures.py:26-41`.
  `check_contract_tables.py` compares several PRD tables with the
  contract, but not the Credentials tables.

This option keeps the provider string, the closed generated enum, the
`ToolDriver` input seam, `ProcessToolDriver`, the `Detector` protocol and
`RunOutcome` in LeverageKit. It adds two contract folders and generated
enums, moves the concrete detectors next to their argv in the runner, moves
`ProviderHTTP` into LeverageKit with every guard, and replaces the switches
and restatements with lookups.

### 1.2 The abstractions

| Abstraction | Responsibility | Home |
| --- | --- | --- |
| Provider identity | Credential provider string, credential kind, provider group. Unchanged. | `api/contract/registry.json` |
| Provider descriptor | Credential-side facts only: `single_login`, whether it `runs_work`, and for a token its `wire_families`, `base_url` (host on the schema's allow-list), auth, validity request and reader kind, allowed response headers, and `http_outcomes` (rules over the bounded HTTP record, each naming its reply file and basis). | `api/contract/providers/<id>.json`, one file per registry provider, with `schema_version` |
| Harness descriptor | What runs work: `runtime` (`cli_tool` or `leverage_loop`), the credential providers and wire families it `accepts` (each evidenced), capability facts `can_review`, `can_act` (outward actions), `can_run_commands`, and for `cli_tool` the tool block (tool name, version arguments, status check, sign-in, installer, account-folder variable, key variable for a token, extra environment, extra search folders). | `api/contract/harnesses/<id>.json`, one file per harness, with `schema_version` |
| Schema | Field names, the closed `runtime` and `wire_family` values, and the `base_url` host allow-list. The generator refuses an unknown `schema_version`. | `api/contract/meta/providers.schema.json`, `harnesses.schema.json` |
| Model facts | `native_effort`, default model, model list, and new `supports_tools`, `context_window`, `vendor` (for aggregators) and evidenced pricing, kept as a dated snapshot. | `api/contract/models.json` (exists; one home per fact) |
| Generated tables | `ProviderDescriptor` and `HarnessDescriptor` values, closed enums `Harness` and `WireFamily`. | `mac/Sources/LeverageKit/Generated/Contract.swift` |
| `Leverage::Providers` | The one Rails reader: `group` (unknown provider is its own group), `group!` (unknown raises), `login?`, `runs_work?`, `single_login?`, `harness_for(credential)`, `can_review?(harness)`, `can_act?(harness)`, and the two review questions as named methods (`seat_review_provider`, `run_review_provider`). | `api/lib/leverage/providers.rb` |
| Run configuration | Runtime-neutral part (provider, credential, home, support folder, work root, time limit) and a per-runtime part (`ToolSettings` for `cli_tool`; endpoint and token for `leverage_loop`). | LeverageRunner `RunnerConfiguration.swift` |
| CLI port | `ProcessToolDriver`, the process executor (byte limit, scratch file, time limit, allow-listed environment, process-group stop), asking a harness translation. | LeverageRunner |
| Harness translation | Per CLI harness, one pure file: `CLIToolSpec` (argv per purpose, model and effort flags, effort only when `models.json` says `native_effort`, parsing to `ToolAnswer`) and its `Detector` (rules over `RunEvidence`, each naming a reply file). Today's `ProviderShape` and detector, merged, so an output format and its detection rules change together. | `mac/Sources/LeverageRunner/Harnesses/<Harness>/<Harness>Translation.swift` |
| `Detector` protocol | `outcome(of: RunEvidence, credential: ProviderDescriptor, at:) -> RunOutcome`, `testedRevisions`, `rules`. Stays public in LeverageKit with `RunOutcome`. Its input changes from `ToolRunRecord` to `RunEvidence`. | LeverageKit `Detection/` |
| Model port (2b only) | `AgentLoopDriver`: send the briefing, run the read-only tools the purpose allows inside the work folder, retry a single request on a rate limit, stop on an answer, the turn cap, the context rule, the spend ceiling or the time limit (spec in 1.8). | `mac/Sources/LeverageRunner/AgentLoop/` |
| Turn (2b only) | Leverage's content-block turn: text, tool call, tool result and opaque reasoning blocks. A reasoning block carries the wire family and the vendor's bytes and is replayed verbatim on later turns. No `extensions` bag. | `mac/Sources/LeverageRunner/AgentLoop/Turn.swift` |
| `WireAdapter` (2b only) | Pure, I/O-free, per wire family: build a request from turns, decode a reply into a turn (no streaming in version 1), extract the bounded error fields. | `mac/Sources/LeverageRunner/Wire/` |
| `TokenValidity` | Pure: the token's verdict (works, rejected, no answer) from the validity reply, per reader kind (`openrouter_key`, `xai_key` with its three-state blocked flag). Usage figures stay in the helper's `TokenReaders`. | `mac/Sources/LeverageKit/Providers/TokenValidity.swift` |
| `ProviderHTTP` | The HTTP executor and the one mechanism for provider requests on the Mac (AR-006): today's helper GET with all six guards, moved to LeverageKit with `isBundled`, plus a bounded non-streaming POST for 2b. The runner applies the bundle check to its own executable. | `mac/Sources/LeverageKit/ProviderHTTP.swift` |
| Run evidence | `RunEvidence.process(ToolRunRecord)` or `.http(HTTPReplyRecord)`. `HTTPReplyRecord` holds the status, allow-listed headers and the wire family's extracted error fields (`error.code`, `error.type`), each at most 64 bytes, and no other body bytes. Prints sizes and status only. | LeverageKit `Detection/` |
| Usage | `RunUsage`: input, output and cache tokens, plus the provider-reported cost where given. Replaces `ToolAnswer.tokens`. | LeverageRunner, reported through `cost.reported` |

A provider file and a harness file, abbreviated (every fact keeps the
`value`, `evidence`, `source`, `checked_on` form of `models.json`):

```json
{"schema_version": 1, "provider": "openrouter",
 "runs_work": false, "single_login": false,
 "api": {"wire_families": ["openai_chat"],
         "base_url": "https://openrouter.ai/api/v1",
         "auth": {"header": "Authorization", "scheme": "Bearer"},
         "validity": {"path": "/key", "reader": "openrouter_key"},
         "response_headers": ["retry-after"],
         "http_outcomes": [
           {"status": 402, "error_code": ["insufficient_credits"],
            "outcome": "limit", "window": "spend",
            "reply": "http-limit-spend.json", "basis": "invented"},
           {"status": 429, "outcome": "rate_limited",
            "reply": "http-rate-limited.json", "basis": "invented"},
           {"status": 401, "outcome": "signed_out",
            "reply": "http-signed-out.json", "basis": "invented"}]}}

{"schema_version": 1, "harness": "opencode", "runtime": "cli_tool",
 "accepts": {"login": [], "api_token_wire_families": ["openai_chat"]},
 "can_review": true, "can_act": true, "can_run_commands": true,
 "tool": {"name": "opencode", "key_variable": "(from the spike)"}}
```

Any reply no rule names is `failed`. That includes a 403: it signs out the
whole credential only when a rule names an error code that says the key is
invalid, so a refusal for one model or region never does.

In phase 1 every login provider is accepted by exactly one harness
(`claude`→`claude_code`, `codex`→`codex`, `gemini`→`agy`, `grok`→`grok`)
and no harness accepts a token, so `harness_for(credential)` is a pure
function of the provider and nothing in `start_seat` changes. The
`runs_work` flag enforces the Open decision in data: every token provider
ships `false`. Under 2a, `opencode.accepts.api_token_wire_families` gains
`openai_chat` after the spike, and `codex` gains `openai_responses` only
for a provider whose endpoint is shown to speak the Responses API (the
OpenAI API is the candidate). Under 2b, `leverage_loop` accepts the
families with an adapter. A token can run on a harness only when the
harness accepts one of the provider's `wire_families`.

### 1.3 Data flow for one task run

1. The server picks the credential by Handoff rules 1-8. `Candidates`
   filters on `Providers.runs_work?` (today: the logins, same set) and,
   for work with an outward action or a build, on `can_act?` and
   `can_run_commands?` of the credential's harness (today: all true).
2. `SeatRuns.start` queues `start_seat` with role, the credential's
   provider, model and effort, unchanged in phase 1. In phase 2 the harness
   of a token is a per-credential choice (_TBD_ in the phase 2 ADR:
   per credential or per seat), sent as a new `harness` parameter.
3. The helper's `Launcher` branches on the harness runtime before it
   locates anything. `cli_tool`: locate the tool and the account folder
   (today's path); for a token on a CLI harness (2a), also read the token
   from the Keychain and make a per-run config folder (mode 0700).
   `leverage_loop`: no tool; read the token.
4. The helper starts `LeverageRunner` with the seat token in its
   environment, as now. A provider token is written once to the runner's
   standard input, which the helper then closes (1.5).
5. The runner builds a `RunConfiguration` (neutral) plus `ToolSettings`
   or loop settings, picks the driver by harness runtime, and builds
   `Interruption` with the runtime's sign-in probe: the status command for
   a login, `TokenValidity` over `ProviderHTTP` for a token. This replaces
   the construction in `main.swift:45-56`, `Probe.swift:13` and
   `EvalRun.swift:111`, and the login gates at `RunnerConfiguration.swift:103`
   and `EvalRun.swift:325`. A token run on a model with no price in
   `models.json` is refused here.
6. `RunnerLoop` claims, briefs and calls `driver.execute(request)`. The
   answer goes to submit; `RunUsage` goes to the cost report.
7. On failure the driver returns `.failed(ToolFailure, RunEvidence?)` and
   `Interruption.decide` asks the harness's detector, or for an HTTP reply
   the provider's `http_outcomes`, for a `RunOutcome`.

### 1.4 How limits and sign-outs feed Handoff

- CLI port: the harness detector reads `RunEvidence.process`; an
  inconclusive run asks the status command, as now. For a token on a CLI
  harness (2a), the detector reads the harness's report of the provider's
  HTTP error, with fixtures per (harness, provider); an inconclusive run
  asks `TokenValidity`.
- Model port (2b): `AgentLoopDriver` retries one request on 429 without a
  window, honouring `Retry-After` or reset headers within today's 5, 15
  and 45 second waits, and only after those retries returns evidence.
  `Interruption` then treats `rateLimited` from the loop as `failed`, not
  `retryInPlace`: re-running a partly done, paid, multi-turn loop is not
  idempotent. The provider's `http_outcomes` give the rest: 401, or 403
  with a named invalid-key code, is `signedOut`; a status whose rule names
  an error field or header naming a window (402 with
  `insufficient_credits` is `spend` for OpenRouter) is `limit`; anything
  else, a bare 403 included, is `failed`. Every limit rule is `invented`
  until a reply is recorded (ADR 0009 amended).
- Both produce the same `RunEndReport` and exit code 5; the helper sends
  `report_limit` or `report_signed_out`. A run with no CLI tool reports
  `tool_version` as `leverage-runner/<version>+<wire family>/<fixture
  revision>`, so `report_limit` and `run_started` stay valid and a
  detection keeps its provenance. A 2a run reports the harness tool's
  version, as now.
- A token is not a login, and its stop needs its own Needs you item
  (MP-006b). Today `account_signed_out` offers only Sign in again
  (`needs_you.json:159-161`), `sign_in_again.rb:20` refuses a token, and
  PRD "What each account shows" says a stopped token is removed and added
  again. The token case gets `token_stopped` with Verify and Remove, closed
  by `credential.verified` (already a close condition of the sign-in hold)
  or by the removal. PRD Handoff ("A login hands off to the next login
  below it, passing over API tokens") must change before any token is a
  handoff target.

### 1.5 How credentials are resolved

| Pair | Secret | Where it stays | How the run reaches it |
| --- | --- | --- | --- |
| login on CLI harness | The provider's login | The account folder the helper made, or the Mac's one sign-in where `single_login` | The folder variable in the allow-listed tool environment, as now |
| token on CLI harness (2a) | The API token | Keychain item of ADR 0017 | The helper writes it once to the runner's standard input. The runner holds it in memory and sets only the harness's `key_variable` in that harness's allow-listed child environment. The non-secret provider entry (base URL, wire API) goes into a per-run config folder of mode 0700, removed at run end and again on the next helper start. Whether the harness hides the key from its own command tools is a per-harness evidenced fact from the spike. |
| token on `leverage_loop` (2b) | The API token | Keychain item | Written once to the runner's standard input, read once, held in memory and given only to `ProviderHTTP`. No command tool of the loop receives it. |

A provider token is never in the runner's environment, a command line, a
file, a log, an event, a fixture or the server. This follows ADR 0017,
where the app already passes a token to the helper on standard input, and
settles the channel revision 2 left _TBD_.

### 1.6 Every login-kind check, classified

Only the "runs work" column changes predicate. The others keep their
meaning when tokens run work.

| Site | Meaning | Predicate |
| --- | --- | --- |
| `candidates.rb:24` | Who can take over the work | `runs_work?` |
| `connect_seat.rb:64` | A seat's credential | `runs_work?` |
| `change_seat.rb:150` | An agent's credential | `runs_work?` |
| `report_limit.rb:91` | Limit reported on a running credential | `runs_work?` |
| `report_job_limit.rb:67` | Same, for jobs | `runs_work?` |
| `credential_order.rb:14` | Logins above tokens, billed per use | `login?` |
| `sign_in_again.rb:20` | Only a login signs in again | `login?` |
| `add_credential.rb:84` | Single-login rule | `login?` and `single_login?` |
| `install_tool.rb:17` | Something to install | a `cli_tool` harness accepts the provider |
| `RunnerConfiguration.swift:103`, `EvalRun.swift:325` | Runner gate | harness runtime |
| `SetupModel.swift:129`, `ConnectAgentModel.swift:223`, `AgentWait.swift:16,19`, `RosterModel.swift:201` | Credentials offered for an agent | `runsWork` |
| `CredentialsView.swift:96,100`, `CredentialRow.swift:27,28,41,48,56,61,80,82` | Credentials tab copy and Sign in again | `login` (unchanged) |

### 1.7 Where the catalog lives, generation and lints

- `scripts/generate_swift_contract.py` reads `registry.json`,
  `providers/*.json`, `harnesses/*.json`, `readers.json` and `models.json`
  and writes `Contract.swift`, `ModelCatalog.swift` and a JSON copy for the
  stand-ins; CI runs `--check` on all three, and
  `test_generate_swift_contract.py` covers the JSON. The generator refuses
  an unknown `schema_version`, a `base_url` host off the allow-list, and a
  harness `accepts` that names no registry provider. Its rule refusing a
  non-login provider in `models.json` (:629) is lifted for providers with
  `runs_work` or a harness that accepts them.
- One file per provider and per harness means a provider pull request
  touches one data file, and the schema checks it alone.
- `enum Harness` and `enum WireFamily` are matched by exhaustive switches
  with no `default`, so a new harness or wire family fails to compile until
  its code exists.
- Adding a provider still regenerates `Provider`, so every new provider
  means a rebuild of the app, helper and runner. "No code" below means no
  hand-written code, never no rebuild.
- `openapi.json`'s six copied provider enums become one
  `components/schemas/ProviderName`.
- The stand-ins read `ACCOUNT_VARIABLES`, `PROVIDER_FOLDERS`, the token
  endpoints and the response headers from the JSON copy, so
  `provider_api.py` and `check_reply_fixtures.py` stop listing providers;
  their fake `VERSIONS` stay.
- Evidence vocabularies are reconciled first: Swift's `Evidence` has
  `unverified`, `schema` and `PRD`, which `models.json`'s
  `evidence_levels` and `check_model_catalog.py` do not admit. The
  contract adopts the Swift set.
- `scripts/check_provider_ids.py` fails on a provider or harness literal in
  Ruby or Swift outside the allowed paths: generated files, `Harnesses/`,
  `Wire/`, the helper's usage readers, `TokenValidity.swift`, `api/db/`,
  the contract and tests. It replaces revision 2's two separate checks
  (MP-002, MP-004) with one script and a self-test.
- `scripts/check_contract_tables.py` gains the Credentials tables ("Two
  kinds", "What each account shows") compared with the provider and
  harness files, with cases in its existing self-test. It already parses
  PRD tables by heading for the same purpose, so a second parser is not
  added.
- `scripts/refresh_models.py`, maintainer-only and never in CI, rewrites a
  provider's model snapshot in `models.json` from its listing endpoint,
  with `checked_on` and the source. The server refuses a model that the
  snapshot does not list, so a stale list narrows choice and never breaks
  a run.

### 1.8 The loop, spend and the made-up provider (2b, and 2a where marked)

The loop is written to a spec in the phase 2 ADR before any code:

- **Purposes.** Check and review only, with read-only tools. A build on the
  loop is not offered until a sandbox ADR names the mechanism (the
  unverified candidate is a generated Seatbelt profile under
  `/usr/bin/sandbox-exec`, write access only to the work folder, no
  network) and a build eval passes.
- **Tools.** `read_file`, `list_folder` and `search_text`, each with a JSON
  schema. No shell and no network tool. Every path is resolved with
  `realpath` and refused unless it lies inside the work folder; a symbolic
  link that leads outside is refused.
- **Limits.** A turn cap stated in the ADR, the run's time limit, a
  per-tool output cap in bytes and the per-run spend ceiling. Each ends the
  run as `failed`, except spend, which becomes the `budget` hold.
- **Context.** History is kept whole up to a stated share of the model's
  `context_window`. After that the oldest tool results are replaced by a
  short marker; tool calls and reasoning blocks stay.
- **Reasoning.** Opaque reasoning blocks are replayed verbatim on later
  turns, so Anthropic thinking blocks and OpenAI or xAI reasoning items
  survive tool round trips. A conformance test round-trips one byte for
  byte through a tool call.
- **Files.** The loop reads the same work folder a CLI run gets and writes
  nothing. Its history lives in runner memory only.
- **Gate.** The review eval suites run on the loop, by the maintainer,
  before a loop reviewer is offered.

Spend, for both 2a and 2b:

- A token run on a model with no price is refused at start.
- The runner reports spend through `report_cost`, which reports "since the
  last report": the loop after each turn whose spend passes a step stated
  in the ADR, a CLI harness after each tool run, as builders already do.
- A run stops at a per-run spend ceiling set on the credential, and the
  existing budget rule holds the task with `budget`. Whether the refusal
  of the loop's next command already tells it so is unverified and is
  checked in step 12.

The data-only claim is a CI test, not a statement: a script adds a made-up
OpenAI-compatible token provider (`providers/made_up.json`, a registry row,
a priced model, fixtures) to a copy of the contract, regenerates, builds
the runner lane on Linux, and runs the conformance suite and the chosen
phase 2 driver against the stand-in to an answer.

## 2. Diagrams

### 2.1 Target architecture

```mermaid
flowchart TB
  subgraph Contract["api/contract (one home per fact, schema_version)"]
    REG[registry.json<br/>identity, kind, group]
    PRV[providers/id.json<br/>runs_work, single_login, wire_families,<br/>base_url on allow-list, http_outcomes]
    HAR[harnesses/id.json<br/>runtime, accepts,<br/>can_review, can_act, tool block]
    MOD[models.json<br/>native_effort, supports_tools,<br/>context_window, vendor, pricing]
  end
  GEN[[generate_swift_contract.py --check]]
  LINT[[check_provider_ids.py,<br/>check_contract_tables.py]]
  Contract --> GEN
  Contract --> LINT
  GEN --> TBL[LeverageKit Generated:<br/>descriptor tables,<br/>enum Harness, enum WireFamily]
  Contract --> RP[Rails Leverage::Providers]
  RP --> CAND[Candidates, Handoff 1-8,<br/>provider rule, same-group model rule]
  CAND -->|start_seat: role, provider,<br/>model, effort, harness in phase 2| HLP[Helper Launcher<br/>branches on runtime]
  TBL --> HLP
  HLP -->|login: account folder in env| RUN
  HLP -->|token: Keychain, stdin once| RUN
  subgraph KIT["LeverageKit (shared)"]
    PH[ProviderHTTP executor<br/>six guards kept]
    TV[TokenValidity]
    DP[Detector protocol, RunOutcome,<br/>RunEvidence, HTTPReplyRecord]
  end
  subgraph RUN["LeverageRunner"]
    CFG[RunConfiguration + per-runtime settings]
    LOOP[RunnerLoop]
    SEAM{{ToolDriver.execute}}
    CFG --> LOOP --> SEAM
    SEAM -->|cli_tool| CLI[ProcessToolDriver]
    CLI --> HT[Harnesses/X/XTranslation:<br/>argv, read, detector]
    SEAM -->|leverage_loop, 2b only| AL[AgentLoopDriver<br/>read-only tools,<br/>per-request retry, spend]
    AL --> WA[Wire adapter<br/>content-block Turn]
    AL --> PH
    HT --> DET[RunOutcome]
    PH --> DET
    DET --> INT[Interruption + runtime sign-in probe<br/>status command or TokenValidity]
  end
  INT -->|exit 5, RunEndReport, tool_version| HLP
  LOOP -->|report_cost during the run| CAND
  HLP -->|report_limit, report_signed_out| CAND
```

### 2.2 Adding a provider or a harness

```mermaid
flowchart LR
  A[New thing] --> B{Provider or harness?}
  B -->|token provider| C{Existing wire family,<br/>validity reader kind,<br/>host on allow-list?}
  C -->|yes| D[Data: registry row, providers/id.json,<br/>priced models in models.json,<br/>readers.json, ProviderName, fixtures]
  C -->|no| E[Code: reader kind in TokenValidity,<br/>or wire adapter; schema allow-list change]
  E --> D
  B -->|login provider| F[Data as above;<br/>if single_login, no migration:<br/>column set from descriptor]
  F --> H1{Existing harness?}
  H1 -->|no| G
  B -->|harness| G[Data: harnesses/id.json<br/>Code: one translation file,<br/>one case per Harness switch]
  G --> H[Reply fixtures + stand-in handler]
  D --> I[Regenerate, rebuild, conformance suite,<br/>made-up provider test, lints]
  H --> I
  H1 -->|yes| I
  I --> J[PRD tables checked, ARCHITECTURE, CHANGELOG]
```

## 3. Worked examples

Counts assume phase 1 and the chosen phase 2 are done. "Config" is contract
data or fixtures; "code" is hand-written Swift, Ruby or Python; generated
files are counted separately and always mean a rebuild.

### 3.1 OpenRouter

`openrouter` is already in the registry with its validity request and
reader kind.

- **Under 2a** (through opencode, once 3.3 is done and `opencode` accepts
  `openai_chat`): edit `providers/openrouter.json` (`wire_families`,
  `http_outcomes`), add priced models with `vendor` to `models.json`, add
  fixtures under `replies/opencode/openrouter/` (limit, rate limited,
  signed out, failed, and a bare 403), flip `runs_work`. 0 code files, 2
  contract files, 5 fixtures, 2 generated files, rebuild, and the PRD
  tables row the table check holds equal. Codex is not a route: OpenRouter
  speaks chat completions, and whether it also speaks the Responses API is
  unverified.
- **Under 2b** (on `leverage_loop`): the same data, fixtures under
  `replies/openai_chat/openrouter/`, models with `supports_tools: true`
  only. 0 code files once the `openai_chat` adapter exists.
- Before `runs_work: true` either way: pricing in `models.json`, and the
  provider rule decision for aggregators (MP-016).

### 3.2 Grok API

`grok_api` is in the registry, group `xai`. Its endpoint is
OpenAI-compatible according to the research (not re-verified). The
blocked-key flag moves into `TokenValidity` reader kind `xai_key`, which
is code written once in step 10. After that: data only, as in 3.1,
through opencode under 2a. Until a recorded or documented reply shows
which xAI field names a window, every xAI 429 is `rate_limited` and no
limit rule is written.

A provider not yet in the registry is "no code" only when it uses an
existing wire family and an existing validity reader kind, its host is on
the allow-list, and it needs no new app copy. It adds a registry row, a
`ProviderName` value, a `readers.json` entry and possibly a provider group.
The made-up provider test in CI is that case.

### 3.3 opencode as a harness

opencode has no login of its own: it runs on other providers' keys. It is
a harness, not a provider, so no provider group question arises. A spike
reads from its source, and records with evidence, its headless command,
output format, the permission settings that keep check and review
read-only, its key variable, whether its command tools see the key, and
how it relays a provider's 402, 403 and 429.

1. `harnesses/opencode.json`: `runtime: cli_tool`, `accepts` the wire
   families it supports, `can_review`/`can_act`/`can_run_commands` from
   captured runs, the tool block with evidence. Config.
2. Regenerate: `Harness` gains `.opencode`; the build fails until step 3.
3. `LeverageRunner/Harnesses/OpenCode/OpenCodeTranslation.swift`: argv per
   purpose, the parser and the detector rules, each naming a reply file;
   one case in each `Harness` switch. Code: 1 new file.
4. Fixtures under `replies/opencode/<provider>/`; stand-in tool
   (`mac/Tests/StandIns/bin/opencode`) and one handler in
   `provider_tool.py`. Code: the handler.
5. PRD, ARCHITECTURE, CHANGELOG, AGENTS.md.

Count: 1 config file, 1 translation file plus the switch cases, 1 stand-in
program and 1 handler, about 5 fixtures per accepted provider, 2 generated
files and 4 documents.

A new **login** provider that ships its own CLI (say `qwen`) adds a
registry row, a provider file and a harness; if it is `single_login`, no
migration is needed, because the index keys on a column (step 4).

## 4. PRD

Written to merge into [docs/PRD.md](../../PRD.md) under Credentials. It uses
the PRD's Terms; "Provider", "Provider group", "Harness", "Runtime" and
"Provider descriptor" are added to the Terms table by MP-001. Requirement
IDs stay `MP-xxx` in this proposal; "Merging into docs/PRD.md" below gives
the `FR-` numbers they take.

### Problem

A provider's facts are spread over the contract, the Mac catalog, five
factory switches and restated server and app constants. Adding one touches
about 19 places on the Mac and 11 on the server, several failing only at
run time. Capabilities such as "a General seat on a Gemini login does no
review" are written as provider names. Nothing can carry out a task on an
API token, and nothing distinguishes who bills a credential from what runs
the work.

### Goals

- One home for every fact about a provider, a harness and a model.
- A token provider on a known wire family and reader kind is added with
  data and a rebuild, and CI proves it.
- A new harness is one translation file and its replies, and the build
  or the conformance suite names anything missing.
- Handoff rules 1-8, the holds and the restart sweep act on outcomes, not
  on providers or runtimes. Needs you gains one item for a stopped token.

### Non-goals

- Deciding what carries out a task on an API token. Both answers are
  costed; MP-010, MP-013, MP-014, MP-017 and MP-021 apply only under the
  answer named.
- Fetching a model list from a provider at run time.
- Owner-defined endpoints, local models among them. If they come later,
  the base URL is per credential and loopback is admitted only there,
  never in a contract file.
- Build runs on the Leverage-owned loop, until MP-014's sandbox and build
  eval exist.
- Hosting agents over ACP.
- Sending a provider secret to the server.

### Requirements

| ID | Requirement | Acceptance criteria |
| --- | --- | --- |
| MP-001 | Every registry provider has one provider file, and every harness one harness file, in the contract, each with a `schema_version`. Terms gain Provider, Provider group, Harness, Runtime and Provider descriptor. | Contract tests fail when a registry provider has no file, or a file or a harness's `accepts` names no registry provider. The generator refuses an unknown `schema_version`. `--check` fails when generated files disagree. |
| MP-002 | The server reads group, kind meaning, `runs_work`, `single_login` and harness capabilities only through `Leverage::Providers`. No server code names a provider. | `check_provider_ids.py` fails on a provider literal under `api/lib/` or `api/app/` outside that module; its self-test proves it. Both group fallbacks and both review questions keep their answers. Golden traces unchanged. |
| MP-003 | Each login-kind check uses one of `login?`, `runs_work?` or harness runtime, as classified in the ADR's table. | Tests for Sign in again, handoff order and the single-login rule are unchanged; a test descriptor with a token that runs work is offered to Connect and still has no Sign in again. |
| MP-004 | The Mac reads the same facts only from the generated tables. | `check_provider_ids.py` fails on `== .gemini`, `oneForTheMac` or a provider case comparison outside the allowed paths. Gemini copy unchanged. |
| MP-005 | "A General seat on a Gemini login does no review" is `can_review: false` on harness `agy`. | Existing Gemini review tests pass; a test harness with `can_review: false` gets the same treatment with no code. |
| MP-006 | "One login" is the provider fact `single_login`: one per workspace in the database, the Mac's one sign-in in the helper. The database enforces it through a `single_login` column on credentials set from the descriptor, so a new such provider needs no migration. | A second Grok login is refused by the database. The migration first reports any workspace already holding two logins of a single-login provider and stops. The restore drill passes. |
| MP-006b | A token that stops working during a run opens `token_stopped`, with Verify and Remove, and its hold closes on `credential.verified` or the removal. It never offers Sign in again. | Stand-in end-to-end case: a token run gets 401, the item opens with those two choices, Verify after fixing closes the hold. |
| MP-007 | Every run ends as an answer or one `RunOutcome`. Handoff, holds, `wait_limit`, recovery time and the restart sweep act on the outcome only. | Handoff, rule-check and restart end-to-end runs pass. A stand-in token run that meets a spend limit writes `credential.limit_reached` and `credential.switched`. |
| MP-008 | A failed provider request is judged from a bounded record only: status, allowed headers and error fields of at most 64 bytes. A 403 is a failure unless a named error code says the key is invalid. A limit needs a rule naming an error field or header that names the window. | Each wire family has a reply file per outcome and one for a bare 403. A test shows `HTTPReplyRecord` cannot hold other body bytes. The contract check refuses a limit rule with no named field. |
| MP-009 | Each CLI harness has one translation file holding its argv, parser and detector, registered in one exhaustive switch, and limit, rate-limited, signed-out and failed replies. | `DetectorFixtureTests`, moved to the runner's tests, runs over every `Harness` and every provider it accepts. |
| MP-010 | A provider token reaches the runner once, on its standard input, and is held in memory. It is never in the runner's environment, a command line, file, log, event, fixture or the server. Under 2b no loop tool receives it. Under 2a only the harness's key variable in its child environment holds it, a per-run config folder (mode 0700) holds no secret and is removed at run end and on the next helper start, and whether the harness hides the key from its own commands is a recorded, evidenced fact. | A stand-in run finds the token in no argument, no environment of the runner, no file, log line or (2b) child environment. No per-run folder remains after the run or the next helper start. Secret scan passes. |
| MP-011 | The model catalog admits token providers, with `supports_tools`, `context_window`, `vendor` and evidenced pricing per model, kept as a dated snapshot that `refresh_models.py` rewrites by hand. A model without `supports_tools` is never a seat model. | `check_model_catalog.py` rejects a model with no evidence, no pricing or no tool support where required. The server refuses a model the snapshot does not list. |
| MP-012 | A token provider runs work only when its descriptor says `runs_work: true`; every token ships `false`. Flipping it is a pull request reviewed under AR-001 and AR-003 after the Open decision is settled. | With `false` no token is an available candidate. |
| MP-013 | Work a harness cannot do is not offered to it: outward actions need `can_act`, builds that run checks need `can_run_commands`. | Candidates and Eligibility tests with a harness lacking each fact. |
| MP-014 | (2b) The loop runs check and review only, with read-only tools inside the work folder, a turn cap, a per-tool output cap and the context rule of 1.8. A build on the loop needs a sandbox named in an ADR and a passing build eval; until then it is not offered. A loop reviewer is offered only after the review eval suites pass on it. | A stand-in model that escapes by path or symbolic link, or writes during a review, is refused. A loop past its turn cap ends as a failure. Connect does not offer build on the loop. |
| MP-015 | No automated test reaches a real provider. Each wire family has a stand-in reached only through the loopback override. | CI's network scan finds no provider host. |
| MP-016 | Before an aggregator token runs work, the owner decides whether the provider rule compares the model's vendor. Until then the PRD's "OpenRouter counts as its own provider" stands. | Provider rule test covers both cases behind the decision. |
| MP-017 | A provider on a known wire family and reader kind needs no hand-written code. | A CI test adds a made-up provider to a copy of the contract, regenerates, builds, and runs the conformance suite and the chosen phase 2 driver against the stand-in to an answer. |
| MP-018 | A token run reports `RunUsage` (input, output, cache tokens, provider cost when given) as it goes; spend is computed from it and `models.json` pricing. It stops at the credential's per-run spend ceiling. A run on a model with no price is refused at start. Required before any `runs_work: true`. | A stand-in token run reports non-zero spend before it ends, a run that crosses the task's cap is held with `budget`, and a run on an unpriced model never starts. |
| MP-019 | Every `base_url` in a provider file has its host on the schema's allow-list, which no contract file can extend to loopback. | The generator and the contract tests refuse a host off the list and a loopback host. |
| MP-020 | All provider HTTP on the Mac goes through one executor that keeps every guard of today's token checks: the loopback override refused in a bundled binary, the test token marker, no redirects, the body cap, an ephemeral session and allow-listed headers. | The helper's `ProviderHTTP` tests are ported first and pass unchanged; a test shows a bundled runner refuses the override. |
| MP-021 | (2b) The loop's turn is a list of content blocks: text, tool call, tool result and opaque reasoning, which is replayed verbatim. | A conformance test per wire family round-trips a reasoning block byte for byte through a tool call. |
| MP-022 | A limit or sign-out from a run with no CLI tool names the runner version, the wire family and its fixture revision as `tool_version`. | `report_limit` from a loop run carries that value, and the reply-file check knows each wire family's fixture revision. |
| MP-023 | A handoff within a provider group keeps the seat's model and effort only when the target credential's provider lists them in the model catalog; otherwise it uses the credential's. Every token carries a model. | An end-to-end case moves a Claude login seat, on a model the API catalog does not list, onto a `claude_api` token, and the run uses the token's model. |
| MP-024 | The PRD's Credentials tables agree with the provider and harness files. | `check_contract_tables.py` fails on a row that names no provider or misses one; its self-test proves it on a planted row. |

### Merging into docs/PRD.md

`scripts/check_prd_ids.py` accepts only `FR-` and `NFR-` IDs, and the
highest in [docs/PRD.md](../../PRD.md) was FR-058 when this was merged
(FR-055 to FR-058 had landed meanwhile). The requirements took these
numbers, in order, and the owner's guide requirement became FR-084:

| Proposal | PRD | Proposal | PRD | Proposal | PRD |
| --- | --- | --- | --- | --- | --- |
| MP-001 | FR-059 | MP-009 | FR-068 | MP-017 | FR-076 |
| MP-002 | FR-060 | MP-010 | FR-069 | MP-018 | FR-077 |
| MP-003 | FR-061 | MP-011 | FR-070 | MP-019 | FR-078 |
| MP-004 | FR-062 | MP-012 | FR-071 | MP-020 | FR-079 |
| MP-005 | FR-063 | MP-013 | FR-072 | MP-021 | FR-080 |
| MP-006 | FR-064 | MP-014 | FR-073 | MP-022 | FR-081 |
| MP-006b | FR-065 | MP-015 | FR-074 | MP-023 | FR-082 |
| MP-007 | FR-066 | MP-016 | FR-075 | MP-024 | FR-083 |
| MP-008 | FR-067 | | | | |

Requirement IDs and class names stay out of the PRD's prose; class and
script names move to the acceptance criteria or to ARCHITECTURE. The
merged text must pass `check_prd_ids.py`; it has not been run on this
draft.

PRD text to amend in the same pull request (line numbers at 24bc3b6):

- **Terms** (lines 40-80). Add Provider (the vendor of a credential, as
  the PRD uses it today: a login and an API token of one vendor are one
  provider, and OpenRouter is its own), Provider group (the providers that
  count as one vendor), Harness (what carries out the work on a
  credential: a provider's own tool or Leverage's loop), Runtime (how a
  harness runs) and Provider descriptor (the contract's description of one
  kind of credential of a provider). Amend Model catalog (line 47) to "each
  provider's models", Credential (line 66) to "used through a harness",
  Candidate (line 68) to drop "An API token is not available until…" once
  the Open decision is settled, and Helper (line 69) to "starts each run
  with the login or token it needs".
- **Clients** (line 611): "it drives the provider's own tool without a
  screen" gains "or, for an API token, the harness its credential names".
  The General-on-Gemini sentence names the harness's review capability.
- **Two kinds** (line 644): the API token row says what carries out a task
  on a token, once decided.
- **Two kinds** bullets (line 652): after the seat token sentence, add that
  a provider token reaches the run once on its standard input and never
  through the environment.
- **What each account shows** (line 674): "one that stopped working is
  removed and added again" becomes the stopped-token item with Verify and
  Remove (MP-006b).
- **Handoff** (line 715): "A login hands off to the next login below it,
  passing over API tokens" changes once tokens run work.
- **What counts as a limit** (line 737): for a provider's API, the reply's
  named error field or header must name the window.
- **Detection** (line 739): "by fixed rules in code" becomes "by fixed
  rules in code for a harness's output, or by the provider descriptor's
  rules over a bounded record for a provider's API".
- **When a login is found signed out** (line 747) becomes "When a
  credential is found signed out", with the token remedy of MP-006b.
- **Which model continues** (line 751): add the rule of MP-023.
- **Data model**: credentials gain the `single_login` column (MP-006).
- **Open decisions** (line 1230): "What carries out a task on an API
  token" records the owner's answer (2a, 2b or both).

## 5. Engineering practice

### Patterns used

- **Two-axis registry.** Credential provider and harness are separate
  descriptors, as Codex CLI's `model_providers` and opencode keep a
  provider catalog apart from the agent that uses it.
- **Ports and adapters.** `ToolDriver` is the port; `ProcessToolDriver`
  and `AgentLoopDriver` are adapters split by who owns the loop.
- **Registry, generated and checked.** Catwalk, Codex `model_providers`,
  Cline's catalog; here through the existing generator, `--check`, a
  schema version and two lints.
- **Strategy.** One translation per harness, one wire adapter per wire
  family.
- **Humble object.** Translations, wire adapters and `TokenValidity` do no
  I/O and are tested from reply files alone. `ProcessToolDriver` and
  `ProviderHTTP` are the only executors (LiteLLM's split).
- **Canonical data model, for the loop only.** A content-block turn after
  the Vercel AI SDK's typed parts, so reasoning survives a tool round
  trip.
- **Anti-corruption layer.** Detectors and `http_outcomes` turn vendor
  output into `RunOutcome`.
- **Capability flags over identity checks.** `can_review`, `can_act`,
  `can_run_commands`, `single_login`, `runs_work`, `supports_tools`.
- **Conformance suite.** One suite every harness and wire family passes
  (LangChain's standard tests), plus the made-up provider test.
- **Exhaustive switches over generated enums** only where code exists.

### Dependency direction

Unchanged from AR-005, and vendor argv and parsing stay out of
LeverageKit, which the app and the MCP server link. LeverageKit gains the
generated descriptors, `RunEvidence` and `HTTPReplyRecord`,
`TokenValidity` and `ProviderHTTP` with `isBundled`, which the helper and
the runner both need. It keeps the `Detector` protocol and `RunOutcome`,
which the helper also reads. The concrete detectors, specs, wire adapters,
the turn model and the drivers move to or stay in LeverageRunner, so no
runner-internal type becomes public. The helper keeps the vault, the
launcher and the usage readers. `check_imports.py` enforces it. Moving
`Detector`'s input to `RunEvidence` changes a public LeverageKit protocol,
and moving the detectors amends ADR 0009 ("one detector per provider, in
LeverageKit").

### Testing plan

- **Rails contract tests.** A file per registry provider; every fact
  evidenced; `accepts` names real providers; `schema_version` known; hosts
  on the allow-list; one `ProviderName` enum.
- **Generator.** `--check` and its self-test cover both folders and the
  stand-in JSON.
- **Lints.** `check_provider_ids.py` with its self-test;
  `check_contract_tables.py` with new self-test cases.
- **Schema.** The `single_login` column and index, with the duplicate
  pre-check migration.
- **CLI conformance (LeverageRunnerTests).** `DetectorFixtureTests`, moved
  from LeverageKitTests, over `Harness × accepted providers`; tested
  versions per harness; the effort flag passed exactly when
  `ModelCatalog.entry(for:).nativeEffort`; no permission-skipping flag in
  review and check argv.
- **Executor.** The helper's `ProviderHTTP` tests move to LeverageKit
  first and pass unchanged; then the runner-side bundle refusal, the POST
  body cap and the time limit.
- **TokenValidity.** The current helper verdict tests move to LeverageKit
  unchanged, then the runner's sign-in probe uses them.
- **Token channel.** A stand-in run checks that the token is absent from
  argv, the runner's environment, files, logs and every child environment
  but the 2a harness's key variable.
- **Wire conformance (2b).** Per family: request, decode, error-field
  extraction, the reasoning round trip; per-request retry with
  `Retry-After`.
- **Agent loop (2b).** Scripted stand-in model: folder confinement and
  symbolic links, read-only purposes, turn, output and context caps, time
  limit, cancellation, a 429 on turn 3 that repeats no earlier tool call,
  spend ceiling, `RunUsage`.
- **Made-up provider.** The CI test of MP-017, on Linux in the `e2e` job.
- **End-to-end.** `e2e_handoff.sh` gains a token spend-limit case, a token
  401 case (MP-006b) and a Claude login handing off to a `claude_api` token
  (MP-023), behind a test descriptor with `runs_work: true`;
  `e2e_rule_checks.sh` gains a `budget` hold on a token run.
- Every step starts with a failing test (AR-007).

### Architecture rules touched

| Rule | How |
| --- | --- |
| AR-001 | Each step below is one pull request with one purpose. |
| AR-002 | Strengthened: removes `oneForTheMac`, the three group maps, `SINGLE_LOGIN_PROVIDERS`, the stand-ins' copied lists; `native_effort` stays only in `models.json`; the PRD Credentials tables are checked against the contract. |
| AR-003 | ADR for the two descriptors, the classification table, the two ports and the stdin channel (phase 1); ADR for the chosen phase 2 answer with the loop spec. ADR 0008, 0009 and 0017 amended. |
| AR-004 | No LLM SDK; `URLSession` only. |
| AR-005 | Complies; no runner type made public; vendor code leaves LeverageKit. |
| AR-006 | `ProviderHTTP` becomes the one Mac mechanism for provider requests, for the helper and the runner. "How a run ends for a reason" names the harness translations and `http_outcomes`. |
| AR-007 | Suites start red; existing tests moved or generalized, never loosened. |

## 6. Migration plan

One pull request per step; estimates are honest guesses for one engineer
with an agent, including tests and docs. A day is an engineer-day; a week
is five.

| Step | Pull request | Behavior | Effort |
| --- | --- | --- | --- |
| 1 | ADR: provider and harness descriptors, classification table, two ports, stdin channel. PRD Terms, MP-001 to MP-009, MP-012, MP-013, MP-019, MP-020, MP-024, and the amendments that do not wait on the Open decision. | none | 2-3 days |
| 2 | Reconcile evidence vocabularies; `providers/*.json` and `harnesses/*.json` with today's facts and sources (9 providers, 4 harnesses, about 8 facts each), schemas with `schema_version` and the host allow-list; generator, enums, stand-in JSON; `provider_api.py` and `check_reply_fixtures.py` read it; contract tests. | none | 5-7 days |
| 3 | Rails `Leverage::Providers`: group maps as `group` and `group!`, `gemini_review?` as `can_review?`, the two review questions as named methods, the nine kind checks per 1.6, one `ProviderName`. | none | 3-5 days |
| 4 | Database: `single_login` column and partial unique index, duplicate pre-check migration, restore drill. | DB refuses a second Grok login | 1-2 days |
| 5 | Mac app and helper read the tables: `oneForTheMac`, `== .gemini`, the agent-credential filters as `runsWork`, `.claude` placeholders, `loginUsage` keyed by harness. | none | 3-4 days |
| 6 | Lints: `check_provider_ids.py` and the Credentials tables in `check_contract_tables.py`, each with self-test cases. | none | 2-3 days |
| 7 | Search path: `~/.grok/bin` becomes the `grok` harness's extra search folder only. End-to-end runs for each tool. | PATH of other tools changes | 1 day |
| 8 | Runner split: `RunConfiguration` plus `ToolSettings`; runtime sign-in probe into `Interruption`; `Launcher` branches on runtime; driver chosen by runtime in `main`, `Probe`, `EvalRun`. | none | 5-7 days |
| 9 | Harness translations: each `ProviderShape` and its detector merged into `Harnesses/<X>/<X>Translation.swift`; concrete detectors, `ReplyReading` and `LimitWindowWords` move to the runner; exhaustive `Harness` switch; `DetectorFixtureTests` moves and runs over harnesses. | none | 3-4 days |
| 10 | `ProviderHTTP` and `isBundled` into LeverageKit, tests ported first, runner bundle check; `RunEvidence` with `HTTPReplyRecord`; `http_outcomes` evaluator; `Detector` takes `RunEvidence`; `TokenValidity` verdicts in LeverageKit; `RunUsage` in `ToolAnswer`. | none | 5-7 days |
| 11 | Gate: owner settles the Open decision (2a, 2b or both, in that order) and MP-016; second ADR with the loop spec if 2b. | owner time | |
| 12a | 2a: spike on opencode (and on Codex with the OpenAI API's Responses endpoint); `opencode` harness, translation, stand-in and fixtures; `start_seat` `harness`; stdin channel and per-run config folder with cleanup; `token_stopped`; same-group model rule; app offers tokens; spend, ceiling, unpriced refusal, pricing and `refresh_models.py`; made-up provider test; e2e cases. | tokens run work | 25-37 days |
| 12b | 2b: content-block turn and `openai_chat` adapter with the reasoning round trip, chat stand-in; `AgentLoopDriver` to the spec for check and review; `tool_version` for loop runs; stdin channel; server and app as in 12a; spend; made-up provider test; one maintainer eval pass. | tokens run work | 31-46 days alone; 21-30 days after 12a |
| 13 | (2b) Builder loop, after the sandbox ADR and a build eval. | | not estimated; at least 10-20 days |
| 14 | (2b) `anthropic_messages` and `gemini_generate` adapters. | | 5-8 days each |

Phase 1 (steps 1-10) is 30 to 43 days, about 6 to 9 weeks; steps 4 and 7
change behavior and carry their own evidence. Phase 2 is about 5 to 7
weeks under 2a, about 6 to 9 weeks under 2b for check and review, or 10 to
14 weeks for 2a followed by 2b. From the start: 11 to 16 weeks with 2a,
12 to 18 with 2b. Revision 2's 2-3 weeks for 2a assumed Codex would take a
chat-completions endpoint, which it cannot; a new harness and its spike
replace a configuration change.

## 7. Pros, cons and risks

### Pros

- Models the owner's real cases: an OpenRouter or xAI token through
  opencode, an OpenAI API token through Codex, a Claude token on a
  Leverage loop, opencode as a harness.
- The cheaper answer to the Open decision (2a) reuses the existing CLI
  port, detectors and tool safety; the loop is built only if chosen.
- No silent omission: compile errors for missing code, contract and
  conformance tests for missing data, and a CI test that adds a provider
  with data alone.
- Fits what exists: contract, generator, `--check`, `ToolDriver`,
  `ProcessToolDriver`, the `Detector` protocol, `RunOutcome`,
  `Interruption`'s injected probe, ADR 0017's standard-input channel.
- Removes the Gemini special cases, the triple group map and the split
  single-login rule; makes every kind check say what it means.
- A harness's output format and its detection rules sit in one file.
- No third-party LLM SDK (AR-004).

### Cons

- Most up-front design of the options: two new contract folders, two
  ADRs, a runner configuration split, a public protocol change and a
  detector move before any provider is added. Phase 1 is now 6-9 weeks.
- Two axes mean the server must also check that a credential's harness
  can do the work (`can_act`, `can_run_commands`).
- Under 2a, the token sits in a third-party harness's environment and may
  reach its command tools; that is a recorded fact per harness, not
  something Leverage controls. The first 2a harness, opencode, is not yet
  captured at all.
- Under 2b, Leverage owns an agent loop and its safety, and it cannot
  build until a sandbox exists.
- Every new provider is a rebuild, because `Provider` is a closed enum.
- Per-use billing needs pricing that weekly-changing aggregator lists make
  hard to keep current; `refresh_models.py` is a maintainer chore.

### Risks and mitigations

| Risk | Mitigation |
| --- | --- |
| A kind check swapped to the wrong predicate lets a token sign in again or reorders Handoff. | The classification table in the ADR; tests per site; only "runs work" sites change. |
| The single-login migration fails on an existing duplicate. | Pre-check migration that reports and stops; restore drill. |
| A token leaks to a log, a child process or the server. | MP-010: standard input, never the runner's environment; `HTTPReplyRecord` keeps no body; secret scan. |
| A data row sends a token to a hostile host. | MP-019 host allow-list, checked by the generator. |
| Moving `ProviderHTTP` drops a guard. | MP-020: its tests ported first and unchanged. |
| A 403 for one model signs out the whole credential. | MP-008: a 403 is a failure unless a named code says otherwise. |
| A whole-run retry pays twice and edits twice. | Per-request retry in the loop; `rateLimited` from the loop is not retried in place. |
| A billed project never pauses, or a key drains mid-run. | MP-018: mid-run reports, a per-run ceiling, unpriced models refused. |
| A same-group handoff sends a CLI model id to an API. | MP-023 model rule and its end-to-end case. |
| A General seat on an aggregator reviews its own vendor's work. | MP-016 settled before `runs_work` on an aggregator. |
| The loop's tools escape the folder. | MP-014: read-only tools, `realpath` and symbolic-link tests, no shell until a sandbox ADR. |
| opencode does not behave as its research suggests. | The spike comes first in 12a; Codex with the OpenAI API is the fallback 2a case; 2b stays available. |
| The migration stalls half-done. | Each step is shippable; golden traces and end-to-end runs guard every step. |

### When not to choose this option

- If the owner decides tokens never carry out tasks, phase 1 alone is
  still worth doing, but a smaller cleanup would suffice.
- If only one or two more CLI tools are expected, finishing today's
  exhaustive switches (P2) costs less.
- If an ACP-first host (P6) is acceptable without limit and sign-out
  detection, it adds CLI agents with less code.

## 8. Adversarial review

Two reviews of revision 1: code-truth (CT) and design-attack (DA). Each
claim was re-checked against the code before resolving. Rows changed by
revision 3 say so.

| Issue | Severity | Lens | Resolution | Why |
| --- | --- | --- | --- | --- |
| Runtime fixed per provider; cannot run a token through a CLI harness; opencode wrongly a login provider | blocker | DA | fixed | Two axes: provider and harness; runtime on the harness; opencode is a harness (1.2, 3.3). |
| Requirements assume a Leverage loop; "token through a CLI harness" not costed | blocker | DA | fixed | Costed as 2a beside 2b; loop-only requirements conditional (steps 12a/12b, MP-010, MP-014). Revision 3 moves 2a from Codex to opencode and re-costs it. |
| Driver choice is not "one lookup"; config, Interruption and Launcher are tool-bound | major | CT, DA | fixed | Step 8 splits `RunConfiguration`, branches `Launcher`; re-estimated. Partly rebutted: `Interruption` already takes an injected `signInStatus` (`Interruption.swift:41-51`); only the factory changes. |
| Token validity logic is helper-only; runner cannot reach it | major | CT | fixed | `TokenValidity` verdicts move to LeverageKit as pure functions (step 10, MP-008); usage figures stay in the helper. |
| Token 401 opens a Needs you item whose only choice refuses tokens | major | CT, DA | fixed | MP-006b `token_stopped` with Verify and Remove; Goals no longer claim Needs you unchanged. |
| Five kind checks were really nine, with three meanings | major | CT, DA | fixed | Classification table 1.6 with file:line; only runs-work sites change; PRD Handoff line noted. |
| `native_effort` given a second home | major | CT, DA | fixed | Removed from descriptors; `models.json` stays its home; conformance reads `ModelCatalog`. |
| "0 code files" overstated; MP-015 needs a harness that does not exist | major | CT, DA | fixed | Preconditions stated, rebuild counted, `TokenReaders`/`loginUsage` in steps 5 and 10. Revision 3 makes MP-017 a CI test over a copy of the contract. |
| Single-login index changes behavior and needs a migration per provider | major | CT, DA | fixed | Column-keyed index (no per-provider migration), duplicate pre-check, marked as behavior change. |
| Phase 2 estimate assumed the cheapest tool set; no capability to keep outward actions off API seats; Linux streaming unverified | major | CT | fixed | `can_act`/`can_run_commands` (MP-013); streaming dropped, non-streaming POST already works on Linux through `HTTPTransport` (dataTask under FoundationNetworking); 2b limited to check and review and re-estimated. |
| Whole-run retry on a per-request 429 | major | DA | fixed | Per-request retry in the loop; loop `rateLimited` not retried in place. |
| Provider rule through an aggregator | major | DA | open | MP-016: model `vendor` in `models.json` and an owner decision before `runs_work`; changing "OpenRouter counts as its own provider" is the owner's call. |
| Loop underspecified (context, edit format, sandbox, streaming) | major | DA | fixed | Revision 3 gives the spec in 1.8: read-only tools, `realpath`, caps, context rule, reasoning blocks, eval gate; build waits on a sandbox ADR, so edit format is deferred with it. |
| Cost never computed; budgets never pause | major | DA | fixed | MP-018 `RunUsage` and pricing, mid-run reports, a per-run ceiling, unpriced models refused. |
| `~/.grok/bin` removal changes PATH | minor | CT | fixed | Own step 7, marked a behavior change. |
| MP-012 Rails test cannot read the PRD | minor | CT, DA | fixed | Test dropped; the flag plus AR-001/AR-003 review gate it. |
| Stand-in versions are not catalog facts; new JSON needs `--check` | minor | CT | fixed | Only account variables, folders, endpoints and headers move; JSON under `--check`. |
| Detector protocol shape and fixture layout unspecified | minor | CT, DA | fixed | `outcome(of: RunEvidence, credential:, at:)`, fixtures per harness or family and provider, suite over `Harness × providers`. |
| `RunOutcome` "answer" case does not exist | minor | DA | fixed | Answer returns through `ToolRun.answered`. |
| Moving `ProviderShape` widens public API; evidence vocabularies differ | minor | CT | fixed | Spec stays in LeverageRunner, now with its detector; vocabularies reconciled in step 2. |
| No per-model tool-calling fact | minor | DA | fixed | `supports_tools` and `context_window` in `models.json` (MP-011). |

**Strongest counterargument, in my words.** This option front-loads the
most structure of the three: two new contract folders, a classification of
every kind check, a runner configuration split, a detector move and a
public protocol change, about 6 to 9 weeks before any new provider runs
work. If the owner picks 2a, most of the value comes from one harness
(opencode) accepting one wire family, which a smaller change could deliver
directly: add an opencode driver with a token path and the four or five
runs-work checks, and leave the rest of the cleanup for when a third
harness actually arrives. Revision 3 makes that counterargument sharper,
not weaker: 2a now needs a whole new harness whose behavior is not yet
captured. The two-axis model is right, but its full registry pays off only
if many harnesses and many token providers are really coming.

## 9. Grafted from the runners-up

The five judges named ideas from Option 2 (wire-family declarative
catalog) and Option 3 (canonical format and translations) for this option
to take. Each was checked against the code at 24bc3b6 before it was
adopted.

| Idea | Source | Decision | Why |
| --- | --- | --- | --- |
| First token-through-CLI harness is opencode; Codex only against a Responses endpoint | Option 3 | adopted | `research/codex-cli.md:28-33`: `wire_api = "chat"` removed. `accepts` now lists wire families per harness, `openai_responses` is a wire family, and 2a is re-costed with a spike (step 12a). |
| Provider token over the runner's standard input, read once, never in the environment | Option 2 | adopted | ADR 0017 already uses standard input from app to helper, and `Subprocess` can open a child's input (`Subprocess.swift:118-121`). Settles revision 2's _TBD_ (MP-010). |
| Host allow-list for `base_url` in the schema | Option 2 | adopted, narrowed | Mirrors `ProviderCatalog.allowedHosts` (:97-114). No contract file may name loopback; the test override stays the separate guarded path, and owner-defined local endpoints are a non-goal (MP-019). |
| Loopback admitted in the allow-list for owner-defined `openai_compatible` providers | Option 2 (one judge) | rejected for now | Owner-defined endpoints are a new product requirement, not a graft; listed as a non-goal with the rule it would follow (base URL per credential, loopback only there). |
| Bounded `HTTPReplyRecord`; 403 failed unless a named code; HTTP limit needs a named field | Option 2 | adopted | Today 401 and 403 are both signed out (`TokenReaders.swift:11`, `TokenChecks.swift:54`). The rule applies to run replies; the validity request at Add keeps 403 as rejected, since that endpoint is about the key, not a model (MP-008). |
| HTTP outcome rules as data per provider, each naming a reply file | Option 2 | adopted | Replaces revision 2's `limit_statuses` with `http_outcomes` over the bounded record: status, named error code, named header, outcome, window, reply, basis. |
| Token validity and usage figures as JSON rules, Grok's blocked flag included | Option 2 | rejected | A JSON path rule language is an inner platform (Option 3's own review). Grok's flag is three-state (`TokenReaders.grokBlocked` returns nil, true or false). Verdicts stay typed Swift per reader kind in `TokenValidity`; figures stay in the helper. |
| `CLIToolSpec` and detector in one translation file under `LeverageRunner/Harnesses/<X>/` | Option 3 | adopted | Only the runner calls `Detectors.detector` (`Interruption.swift:75`); the helper reads only `RunOutcome` and `RunEndReport`. The `Detector` protocol and `RunOutcome` stay in LeverageKit. Amends ADR 0009. |
| Wire adapters in LeverageRunner, not LeverageKit | Option 3 | adopted | Same reason: only the runner uses them, and the app and MCP server link LeverageKit. |
| Humble-object executors; `ProviderHTTP` keeps every guard, tests ported first, runner bundle check | Option 3 | adopted | Six guards confirmed in `ProviderHTTP.swift`; its bundle check needs `TokenVaults.isBundled`, which moves too (MP-020, step 10). Kept the name `ProviderHTTP` rather than `HTTPExecutor` to avoid a rename. |
| CI "made-up provider" test over a copy of the contract | Option 3 | adopted | Strengthens MP-017. Needs the stand-ins to read the catalog: `provider_api.py:23-29` and `check_reply_fixtures.py:26-41` hard-code providers today, so step 2 changes them. |
| Content-block turn with opaque reasoning blocks replayed verbatim, round-trip test | Option 3 | adopted (2b) | MP-021; no `extensions` bag. |
| Streaming tool-call decoding designed into `openai_chat` | Option 2 (one judge) | rejected | Revision 2 dropped streaming after review: non-streaming POST is the path shown to work on Linux. Streaming returns only if a later requirement needs partial answers. |
| `tool_version` for loop runs | Option 3 | adopted | `report_limit` and `run_started` require it (`openapi.json` near 13578); `DetectorFixtureTests:65-73` checks tested versions. Value: runner version, wire family, fixture revision (MP-022). |
| Same-group handoff keeps the seat's model only when the target's catalog lists it | Option 3 | adopted | `Candidates.model_for` keeps `seat.model` within a group (`candidates.rb:120-130`) (MP-023, with an end-to-end case). |
| Keep both Rails group fallbacks as `group` and `group!`; two named review methods | Option 3 | adopted | Confirmed: `candidates.rb:196-201` and `provider_record.rb:39-43` fall back, `stand_in.rb:231-236` raises; `eligibility.rb:284-288` and `provider_rule.rb:51-56` differ in their guard. |
| Spend: mid-run `report_cost`, per-run ceiling, refuse an unpriced model | Option 3 | adopted | `report_cost` reports "since the last report", so mid-run calls fit the contract. Whether a refused command tells the loop of the hold is unverified (MP-018). |
| Per-run config folder of mode 0700 under 2a, removed at run end and on the next helper start | Option 3 | adopted | Needed once a third-party harness reads a provider entry from a config file (MP-010). |
| Detailed read-only loop spec and the eval gate | Option 3 | adopted (2b) | Section 1.8 and MP-014; limits the loop to check and review until a sandbox ADR. |
| `schema_version` on descriptor files; generator refuses unknown versions | Option 2 | adopted | MP-001. |
| `check_provider_ids.py` with a self-test | Option 2 | adopted | Replaces the two literal checks of MP-002 and MP-004 with one script. |
| `check_provider_tables.py` with a self-test | Option 2 | adopted as a change to `check_contract_tables.py` | That script already compares PRD tables with contract files by heading and has a self-test; the Credentials tables join it instead of a second parser (MP-024). |
| One file per provider and per harness | Option 2 | adopted | `providers/<id>.json`, `harnesses/<id>.json`; a provider pull request touches one data file. |
| `refresh_models.py` for evidenced model snapshots | Option 2 | adopted | Settles revision 2's MP-011 _TBD_: dated snapshots, maintainer-only refresh, unlisted models refused. |
| Exact list of PRD text amendments | Option 2 | adopted | "Merging into docs/PRD.md", with line numbers checked at 24bc3b6. |
| Renumber MP- requirements as FR-059 onward | Options 2 and 3 | adopted as a mapping | `check_prd_ids.py:13` accepts only `FR-`/`NFR-`, and FR-058 was the highest at merge. The proposal keeps MP- IDs and maps them on merge. |
| "Provider" kept in the PRD's vendor sense | Option 2's review | adopted | Found while checking the Terms amendments: the PRD's "provider" is the vendor (a login and a token of one vendor are one provider), which the registry calls the provider group. Revision 3 calls the registry value the credential provider. |
