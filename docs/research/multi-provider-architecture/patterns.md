# Multi-provider architecture patterns

This document groups the twelve researched projects into eight distinct
architecture patterns for multi-provider support, and judges each against
Leverage's scope: CLI-tool providers and API providers behind one provider
abstraction.

The evidence for each project is in [research/](research). Leverage's
current design is described in [current-state-mac.md](current-state-mac.md)
and [current-state-api.md](current-state-api.md). "CLI fit" and "API fit"
rate how well a pattern serves Leverage's CLI-tool providers (claude, codex,
gemini, grok, and later opencode, aider, qwen) and its API providers
(OpenRouter, the xAI, Gemini, Anthropic and OpenAI APIs, and any
OpenAI-compatible endpoint), which would run on a Leverage-owned agent loop.

## Comparison

| # | Pattern | Exemplars | CLI fit | API fit | Cost to add a provider | Main risk |
| --- | --- | --- | --- | --- | --- | --- |
| P1 | Class per provider + factory switch | Roo Code, Continue, LiteLLM (Python tier), Leverage today | Medium | Medium | 10 to 19 places, mostly registration | Parallel registries drift; a `default:` branch hides omissions |
| P2 | Closed enum + static dispatch + exhaustiveness checks | Vibe Kanban, Leverage's generated `Provider` enum | High | Low | 8 to 10 files and a rebuild, compiler-guided | Central fan-in file; every provider is a code change |
| P3 | Narrow spec interface + adapter packages + conformance suite | Vercel AI SDK, LangChain | Low | High | One adapter (thin or thick) plus packaging | Adapter code per vendor; release ceremony |
| P4 | Canonical wire format + pure translation configs + shared executor | LiteLLM, Continue (openai-adapters) | Medium | High | One JSON row (OpenAI-compatible) or one transform file | One lossy lingua franca; central dispatch grows |
| P5 | Wire-family adapters + declarative provider catalog | Crush + Catwalk, Codex CLI, OpenCode (protocol + route), Cline SDK, Goose JSON tier | Low alone | Very high | One data row; new wire dialect is rare code | No CLI story on its own; catalog drift |
| P6 | Protocol-first agent hosting (ACP) | Zed agent servers, agentapi ACP, Vibe Kanban `AcpServer`, Goose ACP | High (if the tool speaks ACP) | None | One registry entry, zero host code | No limit, quota or sign-out signal; depends on adoption |
| P7 | One provider trait for API and CLI, differences as capability flags | Goose, Cline SDK (CLI families), OpenCode `claude-agent` bridge | Medium | High | API: data or ~100 lines; CLI: 500 to 1,800 lines | CLI forced into a language-model shape; wide trait |
| P8 | One descriptor registry + two runtime ports split by loop ownership + one outcome vocabulary | Zed (two ports), Vercel (`LanguageModelV4` + `HarnessV1`), LiteLLM (`BaseConfig` + `BaseCLIHarnessConfig`), synthesized for Leverage | High | Very high | API: one data row; CLI: one descriptor + one argv/parse spec | Most up-front design; needs the PRD API-token decision first |

## P1. Class per provider + factory switch

Each provider is a hand-written class behind one interface (`ApiHandler`,
`BaseLLM`, a LiteLLM `BaseConfig` subclass), and a factory picks the class by
switching on a provider string. Roo Code's `buildApiHandler`, Continue's
`LLMClasses` list plus `constructLlmApi` switch, and LiteLLM's `main.py`
dispatch are the clearest cases. Small OpenAI-compatible providers shrink to
a ten-line subclass of a shared base, which is the pattern's strength. Its
cost is registration: the id is repeated in a schema, a switch, an index,
the UI and validators (Roo needs about 16 files), and nothing checks that
they agree. Roo's switch defaults to Anthropic, so an unknown id silently
runs on the wrong vendor. Leverage's current shape is this pattern spread
over three modules: `ProviderShapes.shape`, `Detectors.detector`,
`UsageReaders.reader` and `TokenReaders.read` all switch on the same enum,
two with `default: nil`, and app models restate catalog facts
(`oneForTheMac`, `== .gemini`). It fits CLI drivers adequately and API
providers poorly, because every vendor is code. Main risk: parallel
registries drift and a missing case fails only at run time.

## P2. Closed enum + static dispatch + exhaustiveness checks

All providers are variants of one closed enum, one trait is dispatched
statically (Vibe Kanban's `enum_dispatch` over `CodingAgent`), and the
compiler forces every `match` to cover every variant. A consistency test
ties the enum to a profiles JSON file, and one config struct serves as the
profile schema, JSON Schema and TypeScript type. Leverage already generates
a closed Swift `Provider` enum from `api/contract/registry.json` and uses
exhaustive switches in four places, so it half-adopts this pattern; the
other half (switches with `default: nil`) loses the guarantee. It suits CLI
tools, where each driver genuinely differs, and gives nothing for the API
long tail: OpenRouter's catalog changes weekly and should not need a
rebuild. Vibe Kanban has no API path, no credentials and no limit model.
Main risk: the enum's home file becomes a fan-in point with per-provider
branches, and every provider is a code change.

## P3. Narrow spec interface + adapter packages + conformance suite

A small, versioned, types-only contract (Vercel's `LanguageModelV4` with
`doGenerate` and `doStream`; LangChain's template-method `BaseChatModel`
with `_generate` and `_stream`) is implemented by one adapter per vendor,
each in its own package over shared HTTP utilities. Core behavior lives
above the contract: Vercel's `ai` package owns the tool loop, retries and
middleware; LangChain's base class owns callbacks, caching and rate
limiting. Providers are found through a lazy string-keyed table
(`init_chat_model("provider:model")`, OpenCode's `loadPackage`). The best
idea to borrow is LangChain's shared conformance suite, driven by capability
flags with a guard against overriding standard tests. Vercel's experimental
`HarnessV1` shows the same contract style stretched to CLI agents, at
thousands of lines per harness. In Swift, without runtime package loading,
the packaging half does not carry over. Main risk: every vendor is adapter
code plus release ceremony, and there is no data-only path.

## P4. Canonical wire format + pure translation configs + shared executor

Callers speak one canonical format (OpenAI chat completions in LiteLLM and
Continue). Each provider is a pure transform with no I/O (request, response,
error and stream chunk), and one shared executor does all HTTP, retries,
logging and streaming. OpenAI-compatible providers drop to one JSON entry
(LiteLLM's `openai_like/providers.json`, 46 entries). LiteLLM's typed error
taxonomy feeds a separate Router for cooldown and fallback, which resembles
Leverage's Handoff. Its CLI harness layer (`BaseCLIHarnessConfig`, pure
stream-line parsers) applies the same translate-only idea to Claude Code and
Codex, but as a second abstraction beside the chat providers. For Leverage
the pure-transform plus single-executor split maps cleanly onto
`ProcessToolDriver` (shared mechanics) and `ProviderShape` (per-tool
translation). Main risk: the canonical format loses vendor features such as
thinking blocks and cache control, and central dispatch (`main.py`, 10,244
lines) grows with each Python provider.

## P5. Wire-family adapters + declarative provider catalog

The axis of variation is the wire dialect, not the vendor. A few adapters
(OpenAI chat, OpenAI responses, Anthropic messages, Gemini) are written once,
and each provider is a data row naming its dialect, base URL, key variable,
headers and models. Crush reads Catwalk's per-provider JSON (served with an
ETag, with an embedded fallback). Codex CLI validates `model_providers` TOML
records against a schema and keeps non-data behavior behind a defaulted
trait. OpenCode separates a Protocol (body builder and stream state machine)
from a Route (endpoint, auth, framing applied as a patch), so DeepSeek is 54
lines. Cline generates 313 provider rows from models.dev, and Goose ships 57
JSON definitions over three engines. This is the best-proven answer for the
API half: OpenRouter, xAI and any OpenAI-compatible endpoint become rows in
`api/contract/registry.json`, inside the contract and generator pipeline
Leverage already has. Alone it says nothing about CLI tools, subscription
logins, limits or sign-outs. Main risk: an external catalog drifts, and
quirky vendors leak ID switches into the coordinator (Crush's
`coordinator.go`, about 2,450 lines).

## P6. Protocol-first agent hosting (ACP)

The host speaks one wire protocol, the Agent Client Protocol (stdio
JSON-RPC: initialize with capability negotiation, authenticate,
`session/new`, `session/prompt`, streamed updates, permission requests,
cancel), and per-agent differences move into adapter processes outside the
host. Zed runs CLI agents from a CDN registry through one generic
`CustomAgentServer`; agentapi's ACP transport serves any agent in about 520
lines; Vibe Kanban and Goose use ACP as their data-only escape hatch. Adding
an ACP-speaking agent costs one registry entry and no host code, and ACP's
permission requests map naturally onto Leverage's Questions and approvals.
ACP has no standard rate-limit, quota, usage or sign-out signal, which
Leverage's Handoff depends on, and it does not cover plain API providers.
agentapi's PTY fallback shows the alternative is brittle screen scraping.
Main risk: Leverage's limit and sign-out detection still needs per-tool
rules, and the spec and its adoption are still moving.

## P7. One provider trait for API and CLI, differences as capability flags

A single provider interface covers both kinds, and the host reads a few
flags to treat them differently. Goose's one async `Provider` trait returns
a normalized message stream and a shared `ProviderError`; `ProviderDef`
carries metadata and constructors, and two constants, `SESSION_BOUND` and
`RUNS_OWN_TOOL_LOOP`, tell the host to skip its own tool servers for CLI
providers. Cline's CLI agents are model families with `local-auth` and
`provider-tools` flags, and OpenCode adapts `claude-agent` into its model
interface through a bridge. Capability flags would replace Leverage's
restated `== .gemini` checks and `kind == "login"` tests. The weakness is
the shape: a CLI that owns its loop is forced into a turn-by-turn
language-model interface, the trait grows wide (Goose about 25 methods), and
Goose CLI wrappers run 490 to 1,782 lines each with hand-written parsers,
several now deprecated. Main risk: the unified interface fits neither side
well, and CLI providers become large special cases.

## P8. One descriptor registry + two runtime ports split by loop ownership

This hybrid unifies providers at the descriptor and registry level and
splits them at run time by who owns the agent loop. One generated
descriptor per provider (identity, provider group, sign-in method,
capabilities such as `can_review` and `one_login_per_mac`, models, and a
`runtime` of `cli_tool` or `api_loop`) is the single source for the server,
helper, runner and app. Two ports sit under one run-level seam, an evolved
`ToolDriver`: a CLI-tool port, where each tool is a descriptor plus an argv
and output-parse spec over the shared `ProcessToolDriver`; and a model port,
where a Leverage-owned agent loop calls a few wire-family adapters chosen by
data (P5). Both ports return one neutral outcome vocabulary (answer, limit
with window and reset, rate limited, signed out, failed), so Handoff and the
restart sweep stay provider-blind. Zed proves the two-port split, Vercel
(`LanguageModelV4` and `HarnessV1`) and LiteLLM (`BaseConfig` and
`BaseCLIHarnessConfig`) prove two entry points can share one vocabulary, and
none of them adds the shared descriptor or limit handling, which Leverage
must design. ACP (P6) can join later as a third CLI transport. Main risk:
the most up-front design (an ADR under AR-003, a contract change and a new
agent loop), and the API half cannot run work until the PRD Open decision
"What carries out a task on an API token" is settled.

## Cross-cutting observations

- Every project that makes API providers cheap does so with data rows over
  a few wire adapters (P4, P5, P7's JSON tier). None makes CLI tools cheap
  without a shared protocol (P6) or a shared argv and parse spec.
- No project models subscription limits, usage windows, sign-outs or
  multi-account failover. Leverage's detectors and Handoff have no
  precedent to copy and must become part of whichever port contract wins.
- Projects with hand-edited central lists (Roo, Continue, LiteLLM, Zed,
  Goose's `init.rs`) all show drift. Those that generate registration and
  check it (Vibe Kanban's type check, Catwalk's tests, Cline's generated
  catalog) do not, which matches Leverage's existing generator and `--check`
  pipeline.
