# Option 3: canonical format and pure translations over shared executors

This proposal applies pattern P4 from [patterns.md](patterns.md) to
Leverage, so that CLI-tool and API providers can be added quickly. It ranked
third of the top three in the vote. This is the revision after two
adversarial reviews; the last section records each issue and what was done.

> This option was not chosen. Its draft requirement IDs are written `C-0nn`
> so that they do not clash with the PRD's FR IDs. The accepted
> requirements are in [ADR 0022](../../adr/0022-providers-and-harnesses.md).

## Summary

Everything that runs work speaks a canonical format that Leverage owns.
Each provider has one translation with no I/O: it builds an argv or an HTTP
request, parses the output or reply, and classifies failures into the
existing `RunOutcome` (limit, rate limited, signed out, failed). Shared
executors do the I/O. The process executor is today's
`ProcessToolDriver`, a policy layer over the existing `Subprocess`. The
HTTP executor is the helper's `ProviderHTTP`, with every one of its guards,
moved where the runner can use it too. Handoff stays provider-blind, much as
LiteLLM's Router is separate from its providers.

API providers reach work in two stages, and the owner can stop after
either. Stage A runs a token through a CLI tool that already supports the
endpoint, so the tool's own sandbox and agent loop are reused. Stage B adds
Leverage's own agent loop, for check and review runs only, until its
sandbox is decided in an ADR and the eval suites pass. A new
OpenAI-compatible API provider costs data rows, fixtures and at most one
small Swift file. A new CLI tool costs one translation file, data rows and
fixtures.

## 1. How it maps onto Leverage

The mapping draws on LiteLLM's `BaseConfig`, `BaseLLMHTTPHandler` and
`BaseCLIHarnessConfig` ([research/litellm.md](research/litellm.md)). It
also draws on Continue's `openai-adapters`
([research/continue.md](research/continue.md)), Goose's agent loop and its
`RUNS_OWN_TOOL_LOOP` flag ([research/goose.md](research/goose.md)), and
opencode's provider configuration ([research/opencode.md](research/opencode.md)).
It keeps the split Leverage already has: `ProcessToolDriver` holds the
shared mechanics and `ProviderShape` is a pure per-tool translation
(`mac/Sources/LeverageRunner/ToolDriver.swift:120-137`). The pattern then
extends that split to API providers.

### Two levels of canonical format

LiteLLM uses the OpenAI chat shape as its single lingua franca, and so does
Continue (`research/continue.md:153`). Neither fits a CLI agent, which
returns a whole run rather than one turn. Leverage therefore has two
canonical levels:

| Level | Canonical types | Where they live today | Who speaks it | Translated by |
| --- | --- | --- | --- | --- |
| Run | `ToolRunRequest`, `ToolRun`, `ToolAnswer`, `ToolFailure`, `ToolPurpose`, `ShapeInput` | Internal to LeverageRunner (`ToolDriver.swift:6-117`). They stay there. | Runner loop, `Interruption`, the probe and eval runs | `CLITranslation` (CLI tools) or `AgentLoop` (API providers, stage B) |
| Run outcome | `RunOutcome`, `ToolRunRecord` | Public in LeverageKit (`Detection/RunOutcome.swift:6`, `Detection/ToolRunRecord.swift:7`) | Runner, and through reports the helper and server | Each translation's `classify` |
| Turn | `Turn`, `ContentBlock`, `ToolCallBlock`, `ToolResultBlock`, `ReasoningBlock`, `TurnUsage` (new) | New, in LeverageRunner | `AgentLoop` only | `ChatTranslation`, one per wire family or provider |

The turn level is Leverage's own content-block model, not OpenAI's shape.
A turn is a list of typed blocks: text, tool call, tool result and
reasoning. A reasoning block is opaque. It carries the provider id and the
vendor's bytes, and the loop replays it verbatim on later turns without
reading it. That covers Anthropic thinking blocks and the reasoning items
of OpenAI and xAI, which must be echoed back. For the OpenAI-compatible
translation, text and tool calls still map almost one to one. Continue's
experience shows the OpenAI shape is enough for text and tools across many
vendors. The block model is chosen only because reasoning must survive a
tool round trip, which a flat message cannot carry without a vendor bag.
The Vercel AI SDK's typed content parts are the reference design
([research/vercel-ai-sdk.md](research/vercel-ai-sdk.md)). The model has no
`extensions` bag. Anything a translation needs from an earlier reply is a
reasoning block or a field of the translation's own row.

### Abstractions and where each lives

Vendor argv and parsers stay out of LeverageKit, because LeverageApp and
LeverageMCP link it (ARCHITECTURE "Dependency direction"). The detectors
move from LeverageKit into LeverageRunner beside their shapes. Only the
runner uses them today: `Interruption.swift` and `CodexDriver.swift` are
the only callers outside `LeverageKit/Detection`.

| Abstraction | Responsibility | Home |
| --- | --- | --- |
| `ProviderDescriptor` (generated) | Identity, provider group, credential kind, `runtime` (`cli_tool`, `cli_tool_token`, `api_loop` or none), the tool a `cli_tool_token` provider runs through, translation id, capability flags (`reviews_read_only`, `one_login_per_workspace`, `native_effort`), display name and the provider-specific copy keys. | Data: `api/contract/registry.json` plus a new `api/contract/translations.json`. Code: generated into `mac/Sources/LeverageKit/Generated/Contract.swift`; read by Rails through `Leverage::Contract`. |
| `TranslationRow` (generated) | The data half of a translation, limited to plain facts. For an API provider: wire family, base URL, auth header and scheme, fixed extra headers, the validity endpoint, and a status-only `error_map` (HTTP status to outcome). For a CLI tool: tool name, version args, status check, sign-in, installer, env extras, account-folder variable and search folders, now held in `ProviderEntry` and `ProviderCatalog.searchFolders`. For `cli_tool_token`: the tool's env key for the token and its base-URL setting. | `api/contract/translations.json`, generated into Swift. |
| `ProviderTranslation` (protocol) | The umbrella: an id and `classify(FailureRecord, at:) -> RunOutcome`. That one method absorbs today's `Detector`. | LeverageRunner `Providers/` |
| `CLITranslation: ProviderTranslation` | Pure: `invocation(ShapeInput) -> ProcessSpec` (argv, output file, extra env) and `read(ProcessRecord) -> ToolAnswer`. It merges `ProviderShape` with its `Detector`, so the output format and the detection rules sit in one file. | LeverageRunner `Providers/CLI/<Tool>Translation.swift` |
| `ChatTranslation: ProviderTranslation` | Pure: `request([Turn], TranslationRow, model) -> HTTPRequestSpec` and `response(HTTPReplyRecord) throws -> Turn`. A generic `OpenAICompatibleTranslation` is driven by its row. A provider whose errors need more than a status code overrides `classify` in a small Swift file. Anthropic messages and Gemini `generateContent` are full translations. | LeverageRunner `Providers/Chat/` |
| `ValidityTranslation` | The token validity request from the row, plus a small per-provider Swift function that reads figures and blocked flags. Figure ranges, labels and Grok's three-state blocked flags stay as typed Swift, tested by fixtures, not as JSON rules. | LeverageHelper `Tokens/` |
| `FailureRecord` | `.process(ToolRunRecord)` or `.http(HTTPReplyRecord)`. Neither is `Codable`, and both print only sizes and status. | LeverageKit `Detection/` |
| `ProcessExecutor` | The work-run policy over `Subprocess`: prompt byte limit, scratch output file, time limit, allow-listed env through `ProviderCatalog.toolEnvironment`, process-group stop and exit-to-failure mapping. This is `ProcessToolDriver.execute` (`ToolDriver.swift:224-289`) renamed. `Subprocess` stays the one child-process primitive (ARCHITECTURE "Child processes"). Version, status, sign-in, install and usage invocations keep calling `Subprocess` directly. | LeverageRunner |
| `HTTPExecutor` | All provider HTTP: an ephemeral `URLSession` with no cache or cookies, a time limit, allow-listed response headers, and the auth header from an in-memory token. It never logs a body. It carries over every `ProviderHTTP` guard unchanged: the loopback override (`LEVERAGE_PROVIDER_API_BASE`) is refused in a bundled binary, needs a token matching the test marker `LVRG-TOKEN-[0-9a-fA-F]{12}`, and accepts only `http` on 127.0.0.1 with no path, query or credentials. It also refuses redirects and caps the body size (`ProviderHTTP.swift:47-70`, `:183`, `:194`). The cap rises from the validity size to a stated limit for chat replies, set in the ADR. The runner applies the same bundle check to its own executable. | LeverageKit, used by the helper and the runner |
| `TranslationRegistry` (generated) | An exhaustive `switch` from `Provider` to its translation, with no `default`. The generator writes it into LeverageRunner. A row that names a translation with no Swift type fails the Swift build in CI. The generator checks ids only against an allowed list. | LeverageRunner `Generated/` |
| `RunConfiguration` | Today's `ToolConfiguration` split in two. A runtime-neutral part holds provider, model, effort, time limit, home and support folder. A `cli_tool` part holds the tool path, account folder and tool environment. An `api_loop` part holds the base URL from the row and the token source. `RunnerConfiguration` embeds the neutral part. | LeverageRunner |
| `AgentLoop: ToolDriver` | Stage B. Leverage's loop for `api_loop` providers, for check and review runs only. It sends turns through `HTTPExecutor` and the `ChatTranslation`. It runs read-only tools inside the work folder, retries a rate-limited request in place, counts spend, and returns a `ToolRun`. The full spec is in "The agent loop" below. | LeverageRunner |
| `CLIDriver: ToolDriver` | The `ProcessExecutor` combined with one `CLITranslation`. This is today's driver. It also runs `cli_tool_token` providers, with the token in the tool's env key. | LeverageRunner |
| `Leverage::Providers` | One Ruby module for provider facts: group, runtime and capabilities. It replaces three duplicated lookups over the same registry list. Two of them fall back to the provider itself for an unknown provider (`candidates.rb:197-201`, `rules/provider_record.rb:39-43`), and `gating/stand_in.rb:231-236` raises. Both behaviors stay, as `group` and `group!`, each tested. The two `review_provider` methods answer different questions: Eligibility asks about the seat's own credential (`eligibility.rb:284-288`) and ProviderRule about the run's (`rules/provider_rule.rb:51-56`). They become two named methods, tested before and after. | `api/lib/leverage/providers.rb` |

### Data flow for one task run

1. The server's `start_seat` request names the role, provider, model, effort
   and work (`api/lib/leverage/seat_runs.rb:322-344`). It does not change.
   The helper reads `runtime` from the generated descriptor.
2. The helper's `Launcher` branches on `descriptor.runtime`:
   - `cli_tool`: as today, it locates the tool and the account folder.
   - `cli_tool_token`: it locates the tool the descriptor names, makes an
     empty per-run config folder (mode 0700) under the runner's support
     folder, and passes the token as below.
   - `api_loop`: it reads the token from the Keychain vault.
   In both token cases, the token reaches the runner through one new
   `EnvironmentKeys` name, never on a command line or in a file. The seat
   token reaches the run the same way today. The ADR may choose standard
   input, read once, instead.
3. The runner builds a `RunConfiguration`. `ToolConfiguration.init`
   refuses any provider whose kind is not login and requires a tool path
   (`RunnerConfiguration.swift:101-108`). That check becomes a per-runtime
   check. A factory builds a `CLIDriver` or an `AgentLoop` from the
   descriptor and replaces the hard-wired construction in `main.swift:45`,
   `Probe.swift:11-14` and `EvalRun.swift:103-111`. `RunnerLoop` depends
   only on `any ToolDriver` (`RunnerLoop.swift:86`), but it takes `home`
   and `supportFolder` from `configuration.tool` (`main.swift:51-55`). It
   reads them from the neutral part instead.
4. The driver returns `ToolRun.answered` or `.failed(failure, record)`. The
   record becomes a `FailureRecord`, and `ToolAnswer` gains `spend`.
5. `Interruption.decide` asks the registry's `classify` in place of
   `Detectors.detector(for:)`. `Interruption` takes a sign-in check
   closure built per runtime: the status command for a CLI tool, or the
   validity request for a token. Today it builds the check from
   `tool.entry`, `tool.toolPath` and `tool.toolEnvironment`
   (`Interruption.swift:58-66`), which an API run lacks.

### How limits and sign-outs feed Handoff

This is LiteLLM's "typed error taxonomy feeding a separate Router",
written in Leverage's terms. The taxonomy is `RunOutcome`, which already
carries the PRD's windows (`five_hour`, `weekly`, `per_model`, `spend`).

- A CLI translation's `classify` holds today's detector rules unchanged.
  Each rule still names its reply file and basis (ADR 0009).
- A chat translation's `classify` reads the status-only `error_map` first,
  then its own Swift override if it has one. For OpenRouter, 401 is
  `signed_out` and a bare 429 is `rate_limited`. A 429 whose body names a
  daily or per-model quota is `limit(per_model)` only in Swift, with the
  reset from `Retry-After` or the reply's reset field, never estimated.
- OpenRouter's 402 ("out of credits") names no window and never resets on
  its own. The PRD reports a limit only when the reply names a window
  ("What counts as a limit"). This option therefore maps 402 to
  `limit(spend)` with no reset, as a decision under the Open decision "A
  limit with no reset time". Its working assumption already says such an
  account is available again once Verify passes. The decision is backed by
  a reply fixture made from OpenRouter's documented body, with its basis
  recorded. If the owner rejects it, 402 is `failed` and the validity
  request decides.
- Inside the agent loop, a `rate_limited` reply is retried for that one
  HTTP request. The retry honours `Retry-After`, capped by the same 5, 15
  and 45 second waits, and resumes at the same turn without repeating any
  earlier tool call. Only `limit` and `signed_out` leave the loop as a
  `ToolRun.failed`. `Interruption.run` retries by re-running the whole
  attempt (`Interruption.swift:96-124`). That suits a process, but would
  replay an agent loop's file writes from turn 1.
- From there nothing changes. A limit or sign-out ends the run with exit
  code 5 and a `RunEndReport`. `InterruptionReporter` sends `report_limit`
  or `report_signed_out`, and `Leverage::Handoff` picks the next candidate.
  Handoff never learns which wire format or tool produced the outcome.
- `report_limit` and `run_started` require `tool_version`
  (`openapi.json` near line 13578). The helper fills it from the located
  tool, or "unknown" (`Launcher.swift:99`, `:109`,
  `InterruptionReporter.swift:59`). For a `cli_tool_token` run it is the
  tool's version. For an `api_loop` run it is
  `leverage-runner/<version>+<translation id>/<fixture revision>`. The
  "tested versions" rule of `DetectorFixtureTests` (`:65-73`) generalises
  to a recorded fixture revision for each HTTP translation.

### How credentials are resolved

- A login stays inside the tool. The `CLITranslation`'s row names the
  account-folder variable, and `ProcessExecutor` passes only the
  allow-listed environment (CL-10).
- An API token stays in the helper's Keychain vault until a run starts.
  It then reaches only that runner process, in memory. `HTTPExecutor` puts
  it in the header that the row names, or `ProcessExecutor` puts it in the
  tool's env key. It never reaches the server, a log, a `FailureRecord`'s
  description or a fixture.
- The PRD's "Which model continues" says a handoff within the same
  provider keeps the seat's model, and the code applies it per provider
  group (`Candidates.model_for`, `candidates.rb:123-130`). Seat models are
  the CLI tools' catalog ids (for example Antigravity's
  `gemini-pro-orchestrator`), which an API may reject. This option adds a
  rule. A same-group handoff keeps the seat's model and effort only when
  the target provider's catalog lists that model and accepts that effort.
  Otherwise it uses the credential's model. A token therefore must carry a
  model (C-060).

### Where the catalog lives and how Swift is generated

- Data: `registry.json` keeps identity, kind and group. The new
  `translations.json` holds one row per provider: runtime, translation id,
  capabilities, copy keys, and the CLI, token-tool or HTTP block. It
  absorbs the hand-written `ProviderCatalog` literals
  (`ProviderCatalog.swift:201-211`, `:282-359`) and `searchFolders`
  (`:369-377`). `models.json` gains rows for runtime providers, with
  per-model input, output and cached prices and their evidence.
  `readers.json` is unchanged.
- Code: only translations that cannot be data. That means each CLI tool's
  argv and parser, each non-OpenAI wire family, and any error or figure
  parsing that goes beyond a status code.
- Generation: `scripts/generate_swift_contract.py` emits
  `ProviderDescriptor`, `TranslationRow` constants and the exhaustive
  `TranslationRegistry`. It also lifts the rule that rejects any non-login
  provider in `models.json` (`generate_swift_contract.py:629`) for
  providers with a runtime. `--check` in CI keeps the output current
  (AR-002). The OpenAPI provider enums are already checked against the
  registry (`api/test/contract/openapi_test.rb:275`); this option
  generates them as well. A new `scripts/check_translations.py` checks
  that:
  1. Every provider with a runtime has a row.
  2. Every `translation` id is on the allowed list.
  3. Every `error_map` outcome that is a limit names a PRD window.
  4. `native_effort` in `models.json` agrees with whether the translation
     passes an effort flag.
  5. A provider with `one_login_per_workspace` has a matching unique index
     in `structure.sql`.
  6. Every provider with a runtime has a model with prices, or is a login.
- Exhaustive switches over the generated `Provider` enum that must become
  registry-driven before a new provider is data-only:
  `ProviderCatalog.loginUsageSource` (`ProviderCatalog.swift:270-271`),
  `TokenReaders.read` (`TokenReaders.swift:20-31`),
  `Detectors.detector` (`Detection/Detector.swift:47-54`) and
  `ProviderShapes.shape` (`ToolDriver.swift:122-130`). They move in steps
  3 and 4.

### The agent loop (stage B)

The loop is written to a spec in the ADR before any code:

- **Purposes.** Check and review only. A build on `api_loop` is out of
  scope until a sandbox ADR names the mechanism and the build eval passes.
  The PRD states this.
- **Tools.** `read_file`, `list_folder` and `search_text`, each with a JSON
  schema. There is no shell and no network tool. Every path is resolved
  with `realpath` before use and refused unless it lies inside the work
  folder. Symbolic links that point outside it are refused, as are `..`
  components after resolution.
- **Limits.** A maximum turn count (the ADR states it), the run's time
  limit, a per-tool output cap in bytes, and the per-run spend ceiling.
  Each limit ends the run as `failed`, except spend, which becomes the
  `budget` hold below.
- **Context.** History is kept whole until a stated share of the model's
  context window. After that, the oldest tool results are replaced by a
  short marker, while reasoning blocks and tool calls stay. There is no
  summarising model call.
- **Files.** The loop reads the work folder that the run names, the same
  folder a CLI run gets. It writes nothing there. Its history lives only
  in runner memory and goes when the run ends. There is no account folder.
  A `cli_tool_token` run's config folder is removed when the run ends,
  and also on the helper's next start if a crash left one behind.
- **Interruption mid-loop.** A limit or sign-out leaves the work folder
  untouched, because the loop writes nothing. Handoff restarts the run
  from the start on the next candidate.
- **Shell for a future builder loop.** The candidate mechanism, still
  unverified, is Codex's approach: a generated Seatbelt profile run
  through `/usr/bin/sandbox-exec`, write access only to the work folder,
  network off, with `Subprocess` as the launcher. The PRD's "Isolation of
  agent runs" is not in version 1 today. A builder loop would have to meet
  it before CLI runs do.

### Spend

A login is capped by the vendor's plan, but a token is billed per call.
Today `BuilderFlow` reports `spend: 0` after every run
(`BuilderFlow.swift:369`), and `ToolAnswer` has no spend
(`ToolDriver.swift:16-19`). For token runs:

- `models.json` carries per-model input, output and cached prices with
  evidence. A token run on a model with no price is refused at start.
- The `AgentLoop` computes spend from each reply's usage block. A
  `cli_tool_token` run takes spend from the tool's output when the
  translation can read it. Otherwise it reports tokens only, and the
  Connect sheet says that spend is not counted for that tool.
- The runner reports spend through the existing `report_cost` command
  (`POST /v1/tasks/{id}/cost`) after each turn whose spend passes a stated
  step, not only at the end of the run.
- A run stops at a per-run spend ceiling, set on the credential. The
  existing budget rule holds the task with the reason `budget` when the
  reports reach the task's cap or the project's budget (PRD "Projects
  pause when they reach their budget"). The loop learns of the hold from
  the refusal of its next command and stops. Whether `report_cost`'s reply
  already says so is unverified and is checked in step 9.

## 2. Diagrams

### Target architecture

```mermaid
flowchart TB
  subgraph Contract["api/contract (data, one home per fact)"]
    REG[registry.json<br/>identity, kind, group]
    TRN[translations.json<br/>runtime, translation id,<br/>capabilities, CLI / token-tool / HTTP row,<br/>status error_map, validity endpoint]
    MOD[models.json<br/>models, efforts, prices]
  end
  GEN[generate_swift_contract.py<br/>--check in CI]
  REG --> GEN
  TRN --> GEN
  MOD --> GEN
  REG --> RP[Leverage::Providers<br/>group, runtime, capabilities]
  TRN --> RP
  RP --> CAND[Candidates, Eligibility,<br/>ProviderRule, Handoff]

  subgraph Kit["LeverageKit (linked by app, MCP, helper, runner)"]
    DESC[ProviderDescriptor<br/>generated]
    HEX[HTTPExecutor<br/>ProviderHTTP guards kept]
    OUT[RunOutcome + FailureRecord]
    SUB[Subprocess]
  end
  GEN --> DESC

  subgraph Runner["LeverageRunner"]
    LOOP[RunnerLoop]
    SEAM{{ToolDriver seam}}
    CLID[CLIDriver<br/>cli_tool, cli_tool_token]
    AL[AgentLoop, stage B<br/>check and review only,<br/>in-loop 429 retry, spend]
    REGY[TranslationRegistry<br/>generated, exhaustive]
    subgraph Pure["Pure translations: no I/O"]
      CLIT[CLITranslation<br/>argv, read, classify]
      CHT[ChatTranslation<br/>content blocks]
    end
    PEX[ProcessExecutor]
    INT[Interruption<br/>retries a whole CLI run;<br/>per-runtime sign-in check]
  end
  LOOP --> SEAM
  SEAM --> CLID
  SEAM --> AL
  REGY --> CLIT
  REGY --> CHT
  CLID --> PEX --> SUB
  CLID --> CLIT
  AL --> HEX
  AL --> CHT
  SUB --> TOOL[(Provider CLI tool)]
  HEX --> API[(Provider HTTP API)]
  CLID -- FailureRecord --> INT
  AL -- limit or sign-out only --> INT
  INT -- classify --> REGY
  INT -- RunEndReport exit 5 --> HELP
  LOOP -- report_cost with spend --> CAND

  subgraph Helper["LeverageHelper"]
    HELP[Launcher + InterruptionReporter]
    VAULT[Keychain vault]
    VAL[ValidityTranslation<br/>AddChecks]
    RDR[Usage readers<br/>per-provider code, unchanged]
  end
  VAULT -- token, env only --> CLID
  VAULT -- token, env only --> AL
  VAL --> HEX
  HELP -- report_limit / report_signed_out --> CAND
```

### Adding a provider

```mermaid
flowchart LR
  A[New provider] --> Q{Runtime?}
  Q -->|cli_tool_token| T[Token row naming<br/>a supported tool +<br/>models with prices +<br/>fixtures]
  Q -->|api_loop| W{Wire family<br/>already supported?}
  W -->|OpenAI-compatible,<br/>status codes suffice| D1[Data only:<br/>registry + translations +<br/>models rows + fixtures]
  W -->|error body or figures<br/>need parsing| D2[Data + one small<br/>Swift file, 40-150 lines]
  W -->|new family| D3[Full ChatTranslation<br/>400-900 lines, rare]
  Q -->|cli_tool| C1[One CLITranslation file:<br/>argv, read, classify<br/>+ data rows + fixtures<br/>+ stand-in handler]
  T --> G[Regenerate; Swift build<br/>and conformance suite<br/>over every row in CI]
  D1 --> G
  D2 --> G
  D3 --> G
  C1 --> G
  G --> P[PRD tables + CHANGELOG]
```

## 3. Worked examples

Each count assumes the migration (section 6) has landed. "Generated" files
are written by the generator and are not hand-edited.

### (a) A new API provider: DeepSeek

`deepseek_api` is not in the registry today, so this example adds a new
`Provider` case. DeepSeek documents an OpenAI-compatible endpoint at
`https://api.deepseek.com`. That, and its validity endpoint, are
unverified here and must be read from its documentation first.

1. `registry.json` (config): a `credential_providers` row, kind
   `api_token`, group `deepseek`.
2. `translations.json` (config): `runtime: api_loop`, `translation:
   openai_compatible`, the base URL, a `bearer` header, the validity
   endpoint, and `error_map`: 401 `signed_out`, 429 `rate_limited`.
3. `models.json` (config): model rows with prices and evidence.
4. Generated: `Contract.swift` (with the new enum case, the six OpenAPI
   enums and the registry case) and `ModelCatalog.swift`.
5. `replies/deepseek_api/` (config): `http-401.json`, `http-429.json`,
   `http-500.json` and `validity-ok.json`.
6. Code: none if the validity reply carries no figures to show. If it
   does, one function in `ValidityTranslations.swift`, about 20 lines.
7. Docs: the PRD tables and CHANGELOG.

Count: 3 config files, 4 fixtures, 1 generated output, 0 or 1 small code
change, and 2 documents. CI runs the made-up-row test (C-066), so the
data-only claim is enforced, not asserted.

### (b) OpenRouter, both stages

OpenRouter already exists as an `api_token` provider in group
`openrouter`.

- Stage A: `runtime: cli_tool_token`, `through: opencode`. The row names
  opencode's env key and its OpenRouter provider setting, which
  [research/opencode.md](research/opencode.md) shows as a configuration
  block. The exact key names are unverified. Codex is not a candidate
  tool, because current Codex rejects `wire_api = "chat"` and speaks only
  the Responses API ([research/codex-cli.md](research/codex-cli.md),
  lines 28-33). It would work only through an endpoint that speaks
  Responses, and whether OpenRouter's does is unverified.
- Stage B: `runtime: api_loop`, `translation: openai_compatible`, plus one
  small Swift `classify` override for the 429 body that names a quota, and
  the 402 decision above.

Files for stage B: the translations and models rows, 5 fixtures (401, 402,
429 bare, 429 quota, 500), one Swift file of about 60 lines, the
generated files and 2 documents. The model-list question stays TBD
(C-059).

### (c) A new CLI agent: opencode

1. `registry.json` (config): a `credential_providers` row for an opencode
   login. Its provider group is TBD (C-065). A token run through opencode
   (stage A) takes the token's group and needs no answer.
2. `translations.json` (config): `runtime: cli_tool`, `translation:
   opencode`, tool name, version args, status check, sign-in, installer
   (allow-listed HTTPS host), env extras, account-folder variable, search
   folders, capabilities and copy keys.
3. `readers.json` (config): a reader row with no tested version, so its
   usage shows "unavailable".
4. `models.json` (config): models and efforts with evidence.
5. Generated: `Contract.swift`, the OpenAPI enums, `ModelCatalog.swift`
   and the runner's `TranslationRegistry`. The Swift build fails if the
   type from step 6 is missing.
6. Code: `mac/Sources/LeverageRunner/Providers/CLI/OpenCodeTranslation.swift`
   holds the argv for check, build and review, the model and effort flags,
   the output parser, the permission settings that keep check and review
   read-only (CL-8), and the `classify` rules, each naming a reply file.
   opencode's non-interactive command, output format and permission flags
   are unverified and must be read from its source first.
7. Fixtures: `replies/opencode/run-limit.json`, `run-rate-limited.json`,
   `run-signed-out.json`, `run-failed.json` and `status-signed-out.json`.
8. Stand-in: `mac/Tests/StandIns/bin/opencode` and one handler in
   `provider_tool.py`. Its versions, account variables and folders are
   read from the generated contract. The handler itself stays hand-written.
9. Docs: the PRD tables, the ARCHITECTURE "Providers' tools" table and
   CHANGELOG.

Count: 1 code file, 4 config files, 5 fixtures, 1 stand-in program plus 1
handler, the generated outputs and 3 documents, about 16 files. Today it
is 19 places in 15 or more files. Most omissions are caught by the Swift
build or a check. Four stay silent, and are listed in C-067:

- A missing usage reader (`UsageReaders.reader`, `default: nil`,
  `UsageReader.swift:26-31`) shows "unavailable".
- A missing stand-in handler fails only the e2e runs.
- A missing copy key falls back to the generic text. Today's Gemini-only
  copy (`NeedsYouModel.swift:131`, `AddCredentialModel.swift:302`,
  `SetupAssistantModel.swift:193`) becomes keyed by the
  `one_login_per_workspace` flag.
- Wrong argv for a real tool shows only in the maintainer's real check.

## 4. PRD

This section is meant to merge into [docs/PRD.md](../../PRD.md) under
Credentials, as a "Providers: functional requirements" heading. The IDs
continue from FR-054, the last in the PRD. Class and script names are in
section 5, not here. `python3 scripts/check_prd_ids.py` must pass on the
merged text before the change is opened; it has not been run on this
draft.

### Problem

Facts about each provider are kept in at least eight places across the
contract, Rails and Swift, and several restate one another. Six omissions
fail only at run time. An API token can be added and checked, but nothing
carries out a task on it, and nothing counts what such a run would spend.
Adding a provider costs about 19 places for a CLI tool.

### Goals

- A provider is described once, in the contract, and every part reads
  that description.
- An API provider that speaks an OpenAI-compatible API is added with data,
  fixtures and at most one small code file.
- A provider's tool is added with one translation file, data rows and
  fixtures.
- Limits, sign-outs, Handoff and budgets behave the same whatever the
  provider's runtime.

### Non-goals

- Running a model on the server. The server holds no provider secret and
  calls no model.
- Adopting an LLM SDK, LiteLLM, or a proxy process.
- Agent Client Protocol (ACP) hosting. It may come later as a third
  transport.
- Streaming partial answers to the app.
- Build runs on Leverage's own agent loop, until C-062's conditions are
  met.
- Automatic model-list sync for any provider, until C-059 is decided.

### Providers: functional requirements

| ID | Requirement | Acceptance criteria |
| --- | --- | --- |
| C-055 | The Terms table gains **Provider** (the vendor or tool a credential reaches, such as Claude or OpenRouter), **Provider group** (the providers that count as one vendor) and **Runtime** (how work runs on a provider: its own tool with a login, a supported tool given an API token, or Leverage's agent loop). Model catalog becomes "each provider with a runtime"; Credential gains "used through a tool or Leverage's agent loop"; Helper becomes "starts each run with the login or token it needs". | The Terms table lists the three new terms and the three amended rows. The contract-table check finds every runtime value in the contract. |
| C-056 | Each provider's runtime and capabilities (whether a General seat reviews on it, whether a workspace holds one login of it, whether it takes an effort setting) are stated once in the contract, and every part reads them from there. Usage readers stay per provider. | Outside generated code, translations and usage readers, no provider name is compared in the server or the Mac code, and a check enforces this. Behavior is unchanged: a General seat on a Gemini login still does no review, and a workspace still holds one Gemini login and one Grok login. |
| C-057 | Each provider has one translation. It turns a run into the tool's arguments or an API request, reads the answer back, and classifies a failed run as a limit (naming its window and the reset the reply stated), a short rate limit, a sign-out, or a failure. A translation does no I/O. | Every translation passes the conformance suite using reply files alone, with no process or network. Every classification rule names a reply file and its basis. |
| C-058 | A provider's tool runs work through one mechanism, and requests to a provider's API go through one mechanism. Each owns the time limit, the allow-listed environment or headers, and the rule that no output is logged, kept or sent. The API mechanism keeps every protection that token checks have today, including no redirects, a size cap, and a test address that a shipped app refuses. | The architecture document names both mechanisms. A test shows the shipped app refuses the test address. Logs of a failed run show only the outcome kind. |
| C-059 | The model catalog lists the models, efforts and prices of every provider with a runtime, each with how it is known. How a provider whose model list changes often (OpenRouter) is kept current is **TBD**. | The catalog check accepts API providers with a runtime and rejects an entry without evidence or, for a token, without a price. The server refuses an unlisted model for an API provider, as it does for a login. |
| C-060 | An API token carries a model and an effort setting. A handoff within a provider group keeps the seat's model and effort only when the target provider's catalog lists them; otherwise it uses the credential's. The default model when the owner gives none is **TBD**. | Add credential for a token with a runtime accepts a catalog model. An e2e Handoff case moves a Claude login seat with a model the API catalog does not list onto a Claude API token, and the run uses the token's model. |
| C-061 | A task on an API token is carried out first by a supported provider tool given the token, and later by Leverage's agent loop, both in the runner on the owner's Mac. The token reaches only that run, in memory, and never a command line, file, log, event, fixture or the server. A run's work folder is the one a login run gets. Any config folder a tool needs is made for the run and removed at its end. This answers the Open decision "What carries out a task on an API token", **if the owner accepts it**. | The secret scan finds no token in logs, fixtures or events after the e2e cases. The server's database and requests hold no token. A run's process arguments hold no token. No per-run folder remains after the run or after the next helper start. |
| C-062 | Leverage's agent loop runs check and review only, with read-only tools inside the task's work folder, a turn limit, a per-tool output cap and a context rule. A build run on the loop needs a sandbox, named in an ADR, that keeps a shell inside the work folder with no network, and a passing build eval. Until both exist it is not offered. | A review that asks to write a file gets a refusal as a tool result. A path or symbolic link leading outside the folder is refused. A loop past its turn limit ends as a failure. Connect does not offer build on an agent-loop provider. |
| C-063 | A run on an API token reports what it spends as it goes. It stops at the credential's per-run ceiling, and the budget rule holds the task with the reason `budget` when the task's cap or the project's budget is reached. | A stand-in run that crosses the task's cap is held with `budget` and stops spending. A run on a model with no price is refused at start. |
| C-064 | When a provider has a runtime, an added, signed-in, unlimited credential of it is an available candidate, whatever its kind. A login still hands off before tokens, in the handoff order. | Every server rule that today requires a login requires a runtime instead. The e2e Handoff case moves a run from a limited login to an OpenRouter token on the stand-ins and records `credential.switched`. |
| C-065 | A provider whose own login reaches several vendors through one tool (such as opencode) belongs to one provider group. The rule that chooses it is **TBD**. A token run through such a tool keeps the token's group. | The registry states a group for every provider, and the provider rule uses it unchanged. |
| C-066 | Adding an OpenAI-compatible API provider whose errors are told apart by status code needs no code beyond the generated files. | A CI test adds a made-up provider to a copy of the contract, regenerates, builds, and runs the conformance suite and the agent loop against the stand-in. |
| C-067 | A missing translation, row, price or fixture for a provider is found when the contract is generated, the app is built or the checks run, never at run time. The exceptions are listed: a missing usage reader shows "unavailable", a missing copy key shows the generic text, and a missing stand-in handler fails only the end-to-end runs. | CI fails on a provider with a runtime and no row, on a row with no translation, and on a CLI provider with no limit, rate-limited, signed-out or failed reply. |
| C-068 | A short rate limit on one request of an agent-loop run is retried in place, honouring the provider's wait within the same caps as today. Earlier steps of the run are not repeated. | A stand-in loop that gets a 429 on its third turn finishes, and the stand-in records each earlier tool call once. |
| C-069 | A limit or sign-out reported from a run that used no tool names the runner's version, the translation and its fixture revision in place of a tool version. | `report_limit` from an agent-loop run carries that value, and the reply-file check knows each translation's fixture revision. |

## 5. Engineering practice

### Patterns used

- **Canonical data model** (Enterprise Integration Patterns). One run-level
  and one turn-level format, owned by Leverage. LiteLLM and Continue adopt
  the OpenAI chat shape. Leverage owns a content-block turn instead,
  following the Vercel AI SDK's typed parts, so that reasoning survives a
  tool round trip.
- **Anti-corruption layer.** Each translation is the only code that knows a
  vendor's argv, JSON or error shape.
- **Strategy.** A translation is chosen per provider. `CLIDriver` and
  `AgentLoop` are strategies behind the `ToolDriver` seam.
- **Ports and adapters.** `ToolDriver` is the run port. `ProcessExecutor`
  and `HTTPExecutor` are the I/O adapters, and the translations are pure.
- **Humble object.** Executors are thin, and the logic that can be tested
  lives in pure translations.
- **Generated registry.** Contract data is generated into an exhaustive
  Swift switch and checked with `--check`. This avoids LiteLLM's
  hand-edited `main.py` dispatch, which has grown to 10,244 lines.
- **Table-driven configuration, kept small.** Rows hold plain facts only.
  Parsing stays typed Swift, which avoids an inner-platform JSON language.
- **Contract (conformance) tests.** One parameterized suite runs over every
  row, following LangChain's capability-flag suite.
- **Reference designs for the loop.** Goose's agent loop and its
  `RUNS_OWN_TOOL_LOOP` flag show one product hosting both kinds. Cline's
  and opencode's tool loops show the sandbox and edit questions a builder
  loop must answer ([research/cline-roo.md](research/cline-roo.md)).

### Requirement to implementation

| Requirement | Implementation |
| --- | --- |
| C-056 | `translations.json`, `ProviderDescriptor`, `Leverage::Providers`, and a provider-name check in `check_translations.py` |
| C-057 | `CLITranslation`, `ChatTranslation`, `TranslationRegistry`, the conformance suite in `LeverageRunnerTests` |
| C-058 | `ProcessExecutor` over `Subprocess`; `HTTPExecutor` in LeverageKit, with `ProviderHTTP`'s tests ported first |
| C-059, C-063 | `models.json` prices, `check_model_catalog.py`, `ToolAnswer.spend`, `report_cost` from the runner |
| C-060 | `Candidates.model_for` and `effort_for` check the target's catalog |
| C-062, C-068 | `AgentLoop` and its spec in the ADR |
| C-064 | The nine `kind == "login"` sites below |
| C-066, C-067 | `check_translations.py`, the made-up-row CI test |

### Dependency direction (AR-005)

The table of allowed directions does not change, and no vendor-specific
code enters LeverageKit. LeverageKit gains only `FailureRecord`,
`HTTPExecutor` and the generated `ProviderDescriptor`, which the helper and
runner both need. The run types, translations, detectors (moved from
LeverageKit), `ProcessExecutor`, `AgentLoop` and the runner's generated
registry live in LeverageRunner. `ValidityTranslation` lives in
LeverageHelper. The app reads only generated descriptors, for names,
capabilities and copy keys. Rails reads the same JSON through
`Leverage::Contract`. The detector move takes the public `Detector` API
out of LeverageKit. That is an ADR 0005 change, recorded in the new ADR.

### Testing plan

1. **Translation conformance suite** (`LeverageRunnerTests`),
   parameterized over `TranslationRegistry.all`:
   - For CLI: `invocation` for check, build and review. Check and review
     never contain a permission-skipping flag, and the effort flag appears
     exactly when `native_effort` is true. `read` parses `run-answer.json`.
     `classify` maps every `run-*.json` to the outcome its file name
     states.
   - For chat: `request` puts the token only in the header the row names,
     never in the URL or body. `response` round-trips a tool call. A
     reasoning block survives a tool round trip byte for byte. `classify`
     maps each `http-*.json` fixture to its outcome. No limit is produced
     without a PRD window.
   - For all: the description of a `FailureRecord` contains no fixture
     text.
   - The suite is generalized from `DetectorFixtureTests.swift:41-90`. Its
     current requirements stay in place, including the tested versions,
     which generalise to fixture revisions (AR-007).
2. **Executor tests.** `ProcessExecutor` keeps today's `ProcessToolDriver`
   tests. `ProviderHTTP`'s tests are ported to `HTTPExecutor` before the
   helper switches over. They are extended with a runner-side bundle
   refusal, the chat body cap, the time limit, the header allow-list and
   no caching, against `provider_api.py` on loopback.
3. **Configuration tests.** The runner configuration tests are rewritten
   per runtime. A login provider still needs an absolute tool path, and an
   `api_loop` provider is refused without a token. The probe and eval
   paths build their drivers through the factory.
4. **Model-API stand-in.** `provider_api.py` gains a generic
   OpenAI-compatible chat endpoint that plays scripted turns, usage blocks
   with prices, and the error replies. No test reaches a real provider.
5. **AgentLoop tests.** Path escape, symbolic link escape, a write in
   review, turn limit, output cap, time limit, cancellation, a limit
   mid-loop becoming `accountStopped`, a mid-loop 429 resuming at the same
   turn without repeating tool calls, and a spend ceiling.
6. **Rails.** `Leverage::Providers` unit tests, including both group
   fallbacks and both `review_provider` questions. `registry_test` and
   `openapi_test` stay equal to the registry. The candidate, eligibility
   and board tests are rewritten against capabilities with the same
   expected outcomes. The model rule for same-group handoffs gets its own
   tests.
7. **End to end.** In `e2e_handoff.sh`: a login limit handing off to an
   OpenRouter token, and a Claude login handing off to a Claude API token
   with a model the API does not list. In `e2e_core_loop.sh`: a token seat
   doing a review. In `e2e_rule_checks.sh`: a run held on `budget`.
8. **Evals.** The review eval suites run on the loop before reviewers on
   it are offered. This is the maintainer's run, never CI.
9. **Real checks.** `real_provider_run.sh` gains `cli_tool_token` and
   `api_loop` modes, run only by the maintainer.

### Architecture rules touched

| Rule | Effect |
| --- | --- |
| AR-001 | The migration is split into the single-purpose PRs below. |
| AR-002 | `translations.json` becomes the one home for runtime, capabilities, copy keys and the catalog rows. It removes the restatements in `ProviderNames`, `oneForTheMac`, `== .gemini`, `SINGLE_LOGIN_PROVIDERS`, the duplicated group lookups and the stand-ins' Python lists. |
| AR-003 | A new ADR covers the canonical formats, the translation and executor split, the two token runtimes, the loop spec and the spend rule. It amends ADR 0005 (the detectors move to the runner), ADR 0008 (a run can be an agent loop), ADR 0009 (detectors become translation `classify` rules, HTTP replies included) and ADR 0017 (a token reaches a run). A second ADR covers the builder sandbox before any builder loop. |
| AR-004 | No new dependency: `URLSession` and Foundation only. |
| AR-005 | No change to directions. Only what the helper and runner both need is added to LeverageKit. |
| AR-006 | "Requests to a provider's API" changes from the helper's `ProviderHTTP` to LeverageKit's `HTTPExecutor`, one mechanism for helper and runner. "Child processes" stays `Subprocess`, with `ProcessExecutor` named as the work-run policy over it. "How a run ends for a reason" names translation `classify` in place of detectors. |
| AR-007 | The fixture requirements are generalized and never relaxed. Each refactor step keeps the existing tests green, and the new suites are written to fail first. |

## 6. Migration plan

Each step is one pull request. Steps 1 to 4 change no behavior. The owner
can stop after step 4, after step 7 (stage A) or after step 11 (stage B).

| # | Step | Size |
| --- | --- | --- |
| 0 | ADR plus the PRD change (C-055 to C-069), including the loop spec, the spend rule and the 402 decision. The owner decides the Open decision and the TBDs. | 3-4 days |
| 1 | `translations.json` for the nine existing providers, with runtime, translation id, capabilities, copy keys, and the CLI and token blocks moved from `ProviderCatalog` literals and `searchFolders`. Generator, `check_translations.py`, `ProviderDescriptor`, generated OpenAPI enums. Rails `Leverage::Providers`, which replaces the duplicated group lookups and keeps both fallbacks, each tested. | 4-6 days |
| 2 | Capabilities replace hard-coded names: `gemini_review?`, `candidates.rb:173`, `== .gemini` in seven app and runner files, `oneForTheMac`, `SINGLE_LOGIN_PROVIDERS` and the Gemini-only copy. The one-login rule is read from the descriptor in Ruby. The Gemini unique index stays. A Grok index is added only after a duplicate check on existing data. | 3-5 days |
| 3a | Move each `Detector` from LeverageKit to LeverageRunner and merge it with its `ProviderShape` into a `CLITranslation`. Rename `ProcessToolDriver.execute` to `ProcessExecutor`, add the generated `TranslationRegistry`, and make `ProviderShapes.shape`, `Detectors.detector` and `loginUsageSource` registry-driven. Generalize `DetectorFixtureTests` into the conformance suite. | 4-6 days |
| 3b | Split `ToolConfiguration` into a neutral part plus per-runtime parts. Give `Interruption` a per-runtime sign-in check, and build drivers in `main.swift`, `Probe.swift` and `EvalRun.swift` through one factory. Rewrite the runner configuration tests. | 4-6 days |
| 4 | `FailureRecord` and `HTTPExecutor` in LeverageKit, with every `ProviderHTTP` guard and its ported tests first. The helper's `TokenReaders` and `TokenChecks` move to `ValidityTranslation`, with figure parsing kept in Swift. | 4-6 days |
| 5 | Stage A: the `cli_tool_token` runtime, token delivery from the vault, the per-run config folder and its cleanup, and `OpenCodeTranslation`. opencode's flags are read from its source first. | 6-9 days |
| 6 | Server: the nine `kind == "login"` sites become runtime checks (`candidates.rb:24`, `credential_order.rb:14`, `install_tool.rb:17`, `report_limit.rb:91`, `report_job_limit.rb:67`, `connect_seat.rb:64`, `sign_in_again.rb:20`, `change_seat.rb:150`, `add_credential.rb:84`). Also: API providers in `models.json` with prices, a token carries a model, the same-group model rule, and the candidate and handoff tests. | 5-7 days |
| 7 | App and spend for stage A: offer token credentials in Connect, Change, the roster, AgentWait and Setup; delete `ProviderNames`; `ToolAnswer.spend`; mid-run `report_cost`; per-run ceiling; e2e cases for handoff to a token and for a `budget` hold. | 5-7 days |
| 8 | Stage B: content-block turn types, `OpenAICompatibleTranslation` with `error_map`, the model-API stand-in, and the chat conformance suite. | 6-9 days |
| 9 | Stage B: `AgentLoop` for check and review, with read-only tools, real-path checks, output cap, turn limit, context rule, in-loop rate-limit retry, spend from usage, `tool_version` for loop runs, and the `api_loop` launcher branch. | 8-12 days |
| 10 | Stage B: OpenRouter and Grok API on the loop: rows, Swift overrides, fixtures, e2e cases and docs. | 3-4 days |
| 11 | Stage B: one maintainer pass of the review eval suite on the loop, and the fixes it calls for. | 3-5 days |
| 12 | Builder loop, after the sandbox ADR and a build eval. | Not estimated; at least 10-20 days |
| 13 | Optional: full `AnthropicMessagesTranslation` and `GeminiTranslation`. | 5-8 days each |

Estimate, restated with the added items:

- Steps 0 to 4, the refactor: 26 to 39 days, about 5 to 8 engineer-weeks.
- Steps 5 to 7, stage A: 16 to 23 days, about 3 to 5 engineer-weeks.
- Steps 8 to 11, stage B for check and review: 20 to 30 days, about 4 to 6
  engineer-weeks.
- The total through step 11 is about 12 to 19 engineer-weeks. That is
  before review time and real-provider runs, and before the builder loop,
  which is not estimated.

The previous draft's 9 to 12 weeks left out the type and configuration
moves, the in-loop retry, spend, the nine login sites and an eval pass.

## 7. Pros, cons, risks

### Pros

- It fits code that exists. The `ProcessToolDriver`/`ProviderShape` split is
  already this pattern for CLI tools, so steps 1 to 4 are refactors with
  no change in behavior. They are worth doing even if API providers never
  run work.
- Pure translations can be tested from reply files alone, with no process
  or network. This extends ADR 0009's reply-file discipline to API
  providers.
- I/O, time limits, the environment and header allow-lists, and the
  no-output-logging rule each live in one executor (AR-006). Retries of a
  whole CLI run stay in `Interruption`. Per-request retries live in the
  loop.
- Stage A puts API tokens to work with no Leverage-owned loop, and keeps
  the tool's own sandbox, which is the cheapest safe first step.
- OpenAI-compatible API providers become data rows, the best proven cost
  from LiteLLM's 46-row tier. The claim is enforced by a CI test.
- `RunOutcome` is already the typed taxonomy, so Handoff and the restart
  sweep stay provider-blind.
- A detector and its output format sit in one file, which removes today's
  convention-only coupling across modules. The move also takes vendor
  rules out of LeverageKit.
- Spend on tokens is counted and bounded by the existing budget rule.

### Cons

- There are two kinds of translation (CLI and chat), as with LiteLLM's
  `BaseConfig` and `BaseCLIHarnessConfig`. They share only the umbrella
  protocol and `classify`, so the CLI/API unification is shallower than
  in option P8.
- Leverage must build and keep its own loop for stage B. Goose and Cline
  show it can be done, but the quality of that loop decides whether
  loop-run seats are useful, and the builder loop is still undecided.
- A native (non-OpenAI) wire family is a full translation of several
  hundred lines.
- The generated registry is still a central dispatch. It is generated
  rather than hand-edited, but every new Swift translation adds a case.
- Four omissions stay silent (C-067), and the stand-in handlers stay
  hand-written.
- Stage A depends on third-party tools accepting a token and a base URL.
  Codex no longer accepts chat-format endpoints, so the tool choice is
  narrow, and opencode's details are unverified.

### Risks and mitigations

| Risk | Mitigation |
| --- | --- |
| The central dispatch grows, as LiteLLM's `main.py` did. | The dispatch is generated from data with no per-provider logic. Per-provider code lives only in translation files, and a check refuses provider names elsewhere. |
| Vendor reasoning state is lost or leaks into the loop. | Opaque reasoning blocks are replayed verbatim and tested through a tool round trip. The loop never branches on provider. |
| Vendors' HTTP error bodies do not name a window, so limits are misread. | A limit needs a PRD window, in `error_map` or a Swift override with a fixture. Otherwise the outcome is `rate_limited` or `failed`, and the validity request decides sign-out. |
| The token is exposed in the runner process. | It is passed only by environment or standard input, as the seat token is. Only the executors read it, `FailureRecord` never holds it, and the secret scan runs over e2e logs. The runner refuses the loopback override when bundled. |
| A token run drains a key. | Prices in the catalog, mid-run spend reports, a per-run ceiling and the `budget` hold (C-063). A model with no price is refused. |
| The loop's file access escapes the work folder. | Read-only tools only, real-path checks, symbolic-link refusal, no shell and no network until the sandbox ADR. |
| The loop is too weak, and loop-run seats disappoint. | It runs review and check only, and is gated on the eval suites. Stage A is available without it. |
| OpenRouter's model list changes often. | C-059 stays TBD. Start with a short evidenced list. |
| The PRD Open decision is not settled. | Steps 1 to 4 need no decision. Stop there if the owner declines. |

### When NOT to choose this option

- When the owner wants one provider abstraction that unifies CLI and API
  at the same level. P8 splits by loop ownership under one descriptor and
  outcome vocabulary on purpose. This option keeps two translation kinds
  and shares only their edges.
- When API providers will never run work. The turn layer and the agent
  loop are then cost without use, and steps 1 to 4 (or option P2's
  exhaustive-enum discipline) give the same gain for less.
- When native vendor features (extended thinking budgets, prompt caching,
  Gemini grounding) are central to quality. Reasoning blocks keep the
  state, but using those features still needs a full translation per
  vendor, so per-vendor adapters (P3) fit better.
- When most new providers will be ACP-speaking CLI agents. P6's protocol
  hosting then adds them with no translation at all.

## Adversarial review

Two reviews read the first draft: one against the code (code-truth) and
one against the design (design-attack). Each issue was checked against the
repository before it was resolved.

| Issue | Severity | Lens | Resolution | Why |
| --- | --- | --- | --- | --- |
| Run-level types said to exist in LeverageKit | major | code-truth, design-attack | fixed | They are internal to LeverageRunner (`ToolDriver.swift:6-117`). They stay there, and the detectors move to the runner instead, since only the runner uses them. |
| Runner cannot be configured for an API provider | major | code-truth | fixed | Confirmed at `RunnerConfiguration.swift:101-108` and `Interruption.swift:58-66`. Step 3b splits the configuration and gives `Interruption` a per-runtime sign-in check. |
| `Interruption` would replay a loop's side effects on a 429 | major | code-truth | fixed | `Interruption.run` re-runs the whole attempt (`:96-124`). The loop now retries per request, and only limit and sign-out escape (C-068). |
| PRD IDs `MP-*` fail the ID check; HE-5 is not a PRD ID; class names in criteria | major | code-truth | fixed | `check_prd_ids.py:27` accepts only `FR`/`NFR`. Renumbered C-055 to C-069, cited "Which model continues", moved names to section 5 and amended three Terms rows. The check has not been run on the merged text. |
| "No other code creates a Process or URLSession" cannot hold | major | code-truth, design-attack | fixed | Thirteen files call `Subprocess` for version, status, sign-in, install and usage. C-058 now covers work runs, and `Subprocess` stays the named primitive. No direct `Process()` was found outside `Subprocess`, so the design-attack examples of `ServerSupervisor` and `ToolInstaller` are inaccurate, though the conclusion stands. |
| Data-only claim not shown for a new enum case | major | code-truth | fixed | Four exhaustive switches named and moved in steps 3a and 4. Example (a) is now `deepseek_api`, and the made-up-row test runs in CI. |
| Same-group handoff passes CLI model ids to an API | major | code-truth | fixed | `model_for` returns `seat.model` within a group (`candidates.rb:123-130`). C-060 now keeps it only when the target's catalog lists it, with an e2e case. |
| `HTTPExecutor` omits `ProviderHTTP`'s guards | major | code-truth | fixed | All five guards (`ProviderHTTP.swift:47-70`, `:183`, `:194`) carry over. Their tests are ported first, and the runner applies the bundle check too. |
| Estimate omits required work | major | code-truth | fixed | Added steps 3a, 3b, 5, spend and an eval pass, and listed all nine login sites. The total is now 12 to 19 weeks through step 11, with the builder loop not estimated. |
| No spend model for pay-per-call tokens | blocker | design-attack | fixed | Confirmed: `BuilderFlow` reports `spend: 0`. Prices, mid-run `report_cost`, a per-run ceiling and the `budget` hold (C-063). |
| Loop sandbox weaker than the CLI tools' own | blocker | design-attack | fixed | The loop is limited to check and review with read-only, real-path-checked tools and no shell. A builder needs a sandbox ADR and a build eval (C-062). |
| Simpler path: a token through an existing CLI tool | major | design-attack | fixed, partly rebutted | Adopted as stage A. Codex itself is rebutted as the tool: its research shows `wire_api = "chat"` was removed, so it needs a Responses endpoint. opencode is the candidate, unverified. |
| Vendor code would enter LeverageKit | major | design-attack | fixed | Translations, loop and run types stay in LeverageRunner. LeverageKit gains only `FailureRecord`, `HTTPExecutor` and the descriptor. |
| Usage readers break the "no provider names" criterion | major | design-attack | fixed | Readers are an explicit exemption in C-056, and `UsageReaders`' `default: nil` is a listed silent case. |
| JSON rows become an inner-platform DSL | major | design-attack | fixed | Rows hold plain facts and a status-only `error_map`. Figure parsing and body-based classification are small Swift functions. The cost is "data plus at most one small file". |
| OpenAI-shaped turn with an `extensions` bag | major | design-attack | fixed | Replaced by a content-block turn with opaque reasoning blocks, plus a round-trip conformance test. |
| Loop underspecified (tools, limits, context, mid-loop handoff) | major | design-attack | fixed | "The agent loop" section gives the spec, and the eval gate is in C-062. Edit semantics are deferred with the builder loop, since stage B does not write. |
| Rails lookups are duplicates with different fallbacks; third Gemini hard-code | minor | code-truth | fixed | Both fallbacks and both `review_provider` questions are kept as named methods. `candidates.rb:173` is added to step 2. |
| Single-login index cannot be "generalized" and is per workspace | minor | code-truth | fixed | The index is per workspace (`structure.sql:1235`). The Ruby rule is descriptor-driven, the Gemini index stays, and a Grok index comes only after a duplicate check. |
| Continue and Goose misattributed | minor | code-truth | fixed | Continue adopts OpenAI's shape (`continue.md:153`), and Goose is now cited as the loop and flag reference. |
| "Every silent default removed" overclaims | minor | code-truth | fixed | Four silent cases listed in C-067. Search folders and copy keys moved into the row. |
| OpenAPI enums are already checked | minor | code-truth | fixed | `openapi_test.rb:275` checks them. Only generation is new. |
| `tool_version` undefined for loop runs | minor | code-truth | fixed | Defined in C-069 and section 1, and tested versions generalise to fixture revisions. |
| "Where its files live" unanswered | minor | design-attack | fixed | C-061 and the loop spec state the work folder, the per-run config folder and their cleanup. |
| 402 mapped to a limit without a window | minor | design-attack | fixed | Stated as a decision under the PRD's "A limit with no reset time", which clears on Verify, and backed by a fixture. The fallback is `failed`. |
| Retries said to live in an executor; the generator cannot see Swift types | minor | design-attack | fixed | The pros now say `Interruption` and the loop own retries. C-067 and the registry row say the Swift build catches a missing type. |

### Strongest counterargument

This option is two systems sharing a name. The refactor (steps 1 to 4) is
cheap and clearly right. The parts that make API providers useful,
though, are a spend-metered, sandboxed agent loop and a stage A that
depends on third-party tools' token support. Those cost more than the
refactor, are mostly unverified, and are where a mistake costs the owner
money or file safety. A canonical turn format earns its keep only if the
loop is built. If stage A's tool-backed token runs prove good enough, the
turn layer, the chat translations and the loop (steps 8 to 11, a third of
the effort) are cost without use. Then P2's exhaustive-enum discipline,
plus stage A, would have delivered the same result with less design.
