# Multi-provider architecture: research and decision

This folder holds the research, the three voted proposals and the
recommendation for how Leverage should support many providers, both CLI
tools and API tokens, so that a new one can be added quickly. The owner
accepted Option 1 on 2026-11-30, recorded in
[ADR 0022](../../adr/0022-providers-and-harnesses.md) and the PRD's
[Providers and harnesses](../../PRD.md#providers-and-harnesses) section.
These files are the record of how it was chosen.

## How it was produced

- **Current state:** two agents mapped today's provider handling from the
  code, with file:line references:
  [Mac](current-state-mac.md) and [API and contract](current-state-api.md).
- **Research:** twelve agents each read the source of one open-source
  project. The reports are in [research/](research):
  [OpenCode](research/opencode.md),
  [Vercel AI SDK](research/vercel-ai-sdk.md),
  [LiteLLM](research/litellm.md), [Goose](research/goose.md),
  [Zed](research/zed.md), [Cline and Roo Code](research/cline-roo.md),
  [Continue](research/continue.md),
  [Crush and Catwalk](research/crush-catwalk.md),
  [Codex CLI](research/codex-cli.md), [LangChain](research/langchain.md),
  [Vibe Kanban](research/vibe-kanban.md) and
  [agentapi and ACP](research/agentapi-acp.md).
- **Patterns:** one agent merged the projects into eight distinct
  architecture patterns: [patterns.md](patterns.md).
- **First vote:** five voters each ranked their top five patterns through
  one lens (ease of adding a provider, decoupling, fit with Leverage,
  robustness, future-proofing). A Borda count picked the top three.
- **Proposals:** each of the top three got a full proposal with a PRD,
  diagrams, worked examples and a migration plan. Two adversarial
  reviewers attacked each one, one checking it against the code and one
  attacking the design, and the writer revised it in response. Every
  proposal ends with its review table.
- **Final vote:** five judges read the three revised proposals and each
  picked a winner. The winner then absorbed the best ideas the judges
  named from the other two.

## How Leverage does it today

Leverage runs tasks only by driving agent CLIs. A provider is a single
closed, generated Swift `enum Provider` that mixes two meanings: who
issues and bills the credential, and what tool runs the work.

```mermaid
flowchart LR
  REG["registry.json<br/>9 credential providers<br/>login or api_token"] --> GEN[generate_swift_contract.py]
  GEN --> ENUM["enum Provider<br/>(closed, generated)"]
  ENUM --> S1["ProviderShapes switch<br/>(default: nil)"]
  ENUM --> S2["Detectors switch"]
  ENUM --> S3["UsageReaders switch<br/>(default: nil)"]
  ENUM --> S4["TokenReaders switch"]
  S1 --> DRV["Claude / Codex / Antigravity / Grok<br/>drivers: argv + output parsing"]
  DRV --> CLI[(agent CLI process)]
  REG --> RB["Rails: provider group map x3,<br/>9 kind == login checks,<br/>Gemini special cases"]
  TOK["API tokens<br/>(Keychain)"] -. "validity and usage only;<br/>never run a task" .-> X((no runtime))
```

What it costs to add one provider today:

- 26 touch points on the Mac and 23 in the API and contract
  ([Mac](current-state-mac.md), [API](current-state-api.md)).
- Four parallel factory switches keyed on one enum across three modules.
  Two of them end in `default: nil`, so a missing provider fails silently
  (`mac/Sources/LeverageRunner/ToolDriver.swift:128-135`).
- The runner refuses any provider that is not a login
  (`mac/Sources/LeverageRunner/RunnerConfiguration.swift:103`), so
  OpenRouter and the other API tokens can never run work.
- Facts are restated in several places. The Gemini cannot-review rule is
  in nine places. The single-login rule is a Ruby constant for Gemini and
  Grok (`add_credential.rb:26`), but the database index covers Gemini only
  (`api/db/structure.sql:1235`). The provider-group map is built three
  times with different fallbacks.

## Results

### Votes

| Pattern | Borda (first vote) | Final-vote wins | Mean judge score (of 50) |
| --- | --- | --- | --- |
| **Descriptor registry + two runtime ports** | **25** (5 of 5 firsts) | **5 of 5** | **41.6** |
| Canonical format + translation gateway | 14 | 0 | 37.8 |
| Wire-family adapters + declarative catalog | 18 | 0 | 34.0 |
| Closed enum + static dispatch (today's shape) | 8 | not advanced | |
| Protocol-first agent hosting (ACP) | 5 | not advanced | |
| Spec interface + adapter packages (AI SDK) | 4 | not advanced | |
| One trait + capability flags (Goose) | 1 | not advanced | |
| Class per provider + factory switch (Roo) | 0 | not advanced | |

The judges scored five criteria from 1 to 10. These are the means across
the five judges:

| Criterion | Option 1 | Option 2 | Option 3 |
| --- | --- | --- | --- |
| Ease of adding a provider | 7.2 | 7.4 | 7.2 |
| Decoupling and testability | **9.0** | 7.0 | 7.8 |
| Fit with Leverage | **8.8** | 5.8 | 7.6 |
| Robustness | 7.6 | 6.8 | **8.0** |
| Future-proofing | **9.0** | 7.0 | 7.2 |

The wire-family option came second in the first vote, which was on
patterns in the abstract. The canonical-format option scored higher once
the three were written against Leverage's code. Both are presented below
as runners-up.

### Winner: Option 1, descriptor registry with two runtime ports

The full proposal and PRD are in
[option-descriptor-registry-two-ports.md](option-descriptor-registry-two-ports.md).

**The idea.** Split the one overloaded word into two axes:

- A **provider** is who issues and bills the credential: `claude`,
  `claude_api`, `openrouter`, `grok_api`.
- A **harness** is what runs the work: `claude_code`, `codex`, `agy`,
  `grok`, later `opencode` and `leverage_loop`.

A run is a (harness, credential) pair. Each fact lives once in
`api/contract/` as data: `providers/<id>.json` and `harnesses/<id>.json`
next to the existing `registry.json` and `models.json`. One generator
carries them to Rails, the helper, the runner and the app. At run time the
existing `ToolDriver` seam has two ports, the CLI port and an optional
Leverage-owned model port, and both end in today's `RunOutcome`. Handoff
does not change.

Drawn from Zed (two ports split by who owns the agent loop), the Vercel AI
SDK (a model spec beside a harness spec), LiteLLM (transformation configs
beside CLI harness configs) and Crush/Catwalk (a data catalog).

```mermaid
flowchart TB
  subgraph Contract["api/contract: data, one home per fact"]
    P["providers/&lt;id&gt;.json<br/>who bills: auth, base_url (allow-listed),<br/>limits, single_login, runs_work"]
    H["harnesses/&lt;id&gt;.json<br/>what runs: runtime, accepts,<br/>can_review, can_act, tool block"]
    M["models.json<br/>efforts, tools, prices"]
  end
  Contract --> G[[generator --check]]
  G --> SW[Swift descriptor tables]
  Contract --> RB[Rails Leverage::Providers]
  RB --> C["Candidates and Handoff<br/>pick (harness, credential)"]
  C --> L[Helper Launcher]
  L --> SEAM{{ToolDriver seam}}
  SEAM -->|cli_tool| CLI["ProcessExecutor +<br/>Harnesses/&lt;X&gt;: argv, parse, detect"]
  SEAM -->|leverage_loop| LOOP["AgentLoop + WireAdapter<br/>(openai_chat ...) + HTTPExecutor"]
  CLI --> OUT[RunOutcome]
  LOOP --> OUT
  OUT --> HO[Handoff, unchanged]
```

**Adding a provider** (counts from the proposal's worked examples):

- **API token on an existing wire family** (OpenRouter, xAI, an
  OpenAI-compatible endpoint): one provider data file, model rows,
  reply fixtures, regenerate and rebuild. No hand-written code.
- **A new CLI agent** (opencode, aider, qwen): one harness data file and
  one Swift translation file that holds the argv, the output parser and
  the detector, plus fixtures and a stand-in.
- **A token run through a CLI**, for example an OpenRouter key through
  opencode: data only, through the harness's `accepts` list.

Pros:

- It is the only option that separates billing from execution. N
  providers and M harnesses compose as data instead of N×M special cases.
  opencode becomes a harness, not a fake login provider.
- It fits Leverage as it is. It keeps the contract, the generator with
  `--check`, the closed enum, `ToolDriver`, `RunOutcome` and the injected
  sign-in probe in `Interruption`. It respects AR-002 (one home per fact)
  and adds no dependency.
- It removes the silent `default: nil` arms. Exhaustive generated enums
  fail the build when code is missing, and conformance tests fail when
  data is missing.
- The cheap path, a token through an existing CLI, reuses the CLI tools'
  own sandboxing. The Leverage-owned loop is built only if the owner
  chooses it.

Cons:

- It is the most up-front structure: two new contract file families, two
  ADRs, a split `RunnerConfiguration` and a breaking change to the
  `Detector` protocol.
- Candidates and eligibility must check both axes, for example what the
  harness can do for outward actions and builds.
- `Provider` stays a closed generated enum, so every new provider still
  means a rebuild. "No code" means no hand-written code, not no build.
- A Leverage-owned loop (path 2b) owns its own safety: the tool set,
  edits, context policy and an OS sandbox. That is the largest cost, and
  it waits on an owner decision.

Rev 3 takes 27 ideas the judges named from the runners-up (section 9 of
the proposal lists each one as adopted or rejected, with a reason). The
main ones:

- An API token reaches the runner over stdin and never enters its
  environment.
- A schema-enforced host allow-list for every `base_url`.
- A bounded HTTP evidence record, in which a 403 is not a sign-out by
  default.
- Each harness's spec and detector in one file under
  `LeverageRunner/Harnesses/<X>/`.
- A CI test that adds a made-up provider to a copy of the contract, to
  prove the data-only claim.
- A content-block turn model for the loop.
- Per-run spend ceilings.
- A mapping of `MP-001`…`MP-024` to `FR-059`…`FR-083` for merging into
  `docs/PRD.md`.

One correction changed the plan. Codex CLI no longer accepts
Chat-Completions endpoints: its `WireApi` has only `Responses`, which I
checked in its source. So path 2a now runs tokens through opencode, after
a spike.

Effort, in engineer-weeks from section 6 of the proposal:

| Part | Weeks |
| --- | --- |
| Phase 1: descriptors, capabilities, CLI port cleanup | about 6–9 |
| Path 2a: tokens through opencode | about 5–7 |
| Path 2b: Leverage-owned loop, check and review only | about 6–9 |
| Total with 2a, or with 2b | 11–16, or 12–18 |

A builder loop that can edit files waits on a sandbox ADR and is not
estimated.

### Runner-up: Option 3, canonical format with pure translations

[option-canonical-format-translation-gateway.md](option-canonical-format-translation-gateway.md)
is the highest-scored runner-up. It is modeled on LiteLLM and Continue's
`openai-adapters`. Each provider is one pure translation (argv or an HTTP
request in, output out, then classify into `RunOutcome`), and two shared
executors do all the I/O.

```mermaid
flowchart LR
  REG["registry.json +<br/>translations.json + models.json"] --> GEN[generator]
  GEN --> TR["TranslationRegistry<br/>(generated, exhaustive)"]
  TR --> CT["CLITranslation<br/>argv, read, classify"]
  TR --> HT["ChatTranslation<br/>content-block turns"]
  CT --> PE[ProcessExecutor] --> CLI[(CLI tool)]
  HT --> HE["HTTPExecutor<br/>(ProviderHTTP guards)"] --> API[(HTTP API)]
  CT --> OUT[RunOutcome]
  HT --> OUT
```

- **Pros:** its first four steps are pure refactors that pay off even if
  API providers never run work. Translations are tested from reply files
  alone. It scored best on robustness, and its content-block turn model
  keeps reasoning blocks intact across tool calls.
- **Cons:** the CLI and API halves share only `classify`, so the
  unification is shallower. A token is tied to one tool by a per-provider
  `through:` field. A native wire family costs 400–900 lines. Four
  omissions stay silent.
- **Effort:** about 12–19 engineer-weeks through its stage B.

### Runner-up: Option 2, wire-family adapters with a declarative catalog

[option-wire-family-declarative-catalog.md](option-wire-family-declarative-catalog.md)
is modeled on Crush/Catwalk, Codex CLI's `model_providers` and OpenCode
with models.dev. One data entry per provider is stored in
`api/contract/providers/*.json`. HTTP providers share a few wire dialects,
and their outcome rules are data.

```mermaid
flowchart LR
  PJ["providers/*.json<br/>(all facts, evidenced)"] --> GEN[generator]
  GEN --> FAC{DriverFactory}
  FAC -->|process| FAM["Tool family<br/>argv + parser"] --> DET[Named detector]
  FAC -->|http| DIA["Wire dialect<br/>openai_chat"] --> RULES["Outcome rules (data)"]
  DET --> OUT[RunOutcome]
  RULES --> OUT
```

- **Pros:** it is the cheapest per OpenAI-compatible API provider, at one
  row plus reply files. It closes the same scattered-fact gaps, and it
  brings a host allow-list, the stdin token channel and lints that tie
  the PRD tables to the catalog.
- **Cons:** open entry IDs give up compiler exhaustiveness. A new CLI
  still needs a family, a detector and a stand-in (about 250–400 lines).
  Aggregators such as opencode do not fit "one entry, one provider". It
  scored lowest on fit with Leverage. A single-login provider still needs
  a migration.
- **Effort:** about 11–16 weeks for version 1.

## Decision and what remains open

- Decided: Option 1, revision 3. See
  [ADR 0022](../../adr/0022-providers-and-harnesses.md). Its requirements
  are FR-059 to FR-084 in the PRD. FR-084 is the guide to adding a
  provider, at `api/contract/providers/README.md`, created with that
  folder.
- Open: how a task runs on an API token. Path 2a goes through a CLI
  harness such as opencode, path 2b is a Leverage-owned agent loop, or
  2a can come first and 2b later. This is still an open decision in the
  PRD.
- Open: the TBDs the proposal lists, for example the provider rule for
  aggregators.
