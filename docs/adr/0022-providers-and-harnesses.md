# 0022. Providers and harnesses

Status: Accepted

## Context

Leverage runs a task only by driving a provider's own command-line tool.
One generated `Provider` value stands for two things: who issues and bills
a credential, and what tool carries out the work. Adding one provider
touches about 26 places on the Mac and 23 in the API and contract
([current state, Mac](../research/multi-provider-architecture/current-state-mac.md),
[API](../research/multi-provider-architecture/current-state-api.md)).
Two of the four provider switches end in `default: nil`, so a missing
provider fails silently. The runner refuses any credential that is not a
login, so an API token (OpenRouter, xAI, the Gemini API) never runs work.

The owner asked for an architecture that makes a new provider quick to
add, both agent CLIs and API providers. Agents studied twelve open-source
projects, reduced them to eight patterns, voted, and wrote three full
proposals. Each proposal was reviewed adversarially and revised, and five
judges then voted. The record is in
[docs/research/multi-provider-architecture/](../research/multi-provider-architecture/README.md).

## Decision

Adopt [Option 1, revision 3](../research/multi-provider-architecture/option-descriptor-registry-two-ports.md):
provider and harness descriptors and two runtime ports.

- Two axes. A **provider** issues and bills a credential (`claude`,
  `claude_api`, `openrouter`, `grok_api`). A **harness** carries out the
  work (`claude_code`, `codex`, `agy`, `grok`, later `opencode` and a
  Leverage-owned loop). A run is a (harness, credential) pair. The
  runtime, `cli_tool` or `leverage_loop`, belongs to the harness.
- Every fact has one home in `api/contract/`. `registry.json` is
  unchanged. Each provider gets a descriptor in `providers/<id>.json`,
  each harness one in `harnesses/<id>.json`, and model facts stay in
  `models.json`. Each descriptor file carries a `schema_version`. The
  existing generator, run with `--check`, carries the facts to Swift, and
  Rails reads them through one `Leverage::Providers` module.
- The `ToolDriver` seam keeps one interface with two ports. The CLI port
  is the process executor plus one translation per harness under
  `mac/Sources/LeverageRunner/Harnesses/<Harness>/`, which holds its argv,
  output parsing and detector. The model port is a Leverage-owned agent
  loop over wire adapters and an HTTP executor. Both ports end in
  today's `RunOutcome`, so Handoff, restarts and Needs you do not change.
- Guards that come with the change:
  - An API token reaches the runner once, over standard input, and never
    through the environment.
  - Every `base_url` is on a host allow-list that the schema enforces.
  - HTTP outcomes are judged from a bounded reply record.
  - Spend is reported during a run and capped per run.
  - CI proves the data-only claim with a made-up provider.
  - `check_provider_ids.py` keeps provider names out of core code.
- A guide to adding a provider lives at `api/contract/providers/README.md`
  (PRD FR-084). Short READMEs in `api/contract/harnesses/` and
  `mac/Sources/LeverageRunner/Harnesses/` point to it, and so does
  AGENTS.md. It is created with the folder and changes in the same pull
  request as any step it describes.

The PRD's Providers and harnesses section holds the requirements.

## Alternatives considered

- **Canonical format and pure translations** (Option 3, LiteLLM-style).
  The judges scored it second, 37.8 of 50 against 41.6. Its CLI and API
  halves share only classification. It ties a token to one tool through
  a per-provider field, and it leaves four omissions silent.
- **Wire-family adapters and a declarative catalog** (Option 2,
  Crush/Catwalk-style). It is the cheapest per OpenAI-compatible
  provider. But its open entry IDs give up compiler exhaustiveness, an
  aggregator such as opencode does not fit "one entry, one provider", and
  it scored lowest on fit with Leverage.
- **Protocol-first hosting (ACP), one trait with capability flags, a
  class per provider, and a third-party LLM SDK.** These were voted out
  in the first round. An SDK would also be a new dependency under AR-004.

Option 1 takes ideas from both runners-up. The proposal's section 9 lists
each one, adopted or rejected, with the reason.

## Consequences

- A token provider on an existing wire family needs data files, reply
  fixtures and a rebuild. A new CLI harness needs one data file and one
  Swift translation file. `Provider` stays a closed generated enum, so
  each addition still means a rebuild.
- Phase 1 changes no behaviour the owner sees except two steps that the
  proposal marks: the database refuses a second Grok login, and the Grok
  install folder is no longer on every tool's search path. Phase 1 covers
  the descriptors, capability facts, the CLI port clean-up and the moved
  detectors, about 6–9 weeks.
- The PRD's open decision "What carries out a task on an API token" is
  still open. Path 2a sends a token through a CLI harness such as
  opencode, after a spike, and costs about 5–7 weeks. Path 2b is a
  Leverage-owned check-and-review loop and costs about 6–9 weeks. Codex
  CLI accepts only the Responses wire API, so it is not the 2a harness
  for Chat-Completions endpoints.
- A builder loop that edits files waits for its own ADR on sandboxing.
- opencode's headless flags, its output format and the variable that
  holds its key are unverified. They are read from its source before its
  harness file is written.
