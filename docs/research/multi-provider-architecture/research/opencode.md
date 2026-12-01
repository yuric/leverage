# OpenCode provider architecture

This report records how OpenCode (sst/opencode) handles many LLM providers,
read from source at commit `cf64dc5` (shallow clone, 2026-11-30), as input to
Leverage's provider-abstraction decision.

The task brief described the provider layer as "Vercel AI SDK plus the
models.dev catalog". At this commit that is only partly true: the Vercel AI
SDK is now a legacy bridge, and the primary path is an in-house, Effect-based
package `@opencode/ai` built around Protocol and Route. Everything below is
about that current shape unless marked legacy.

## Architecture idea

One neutral request and event model, with three separable concerns:

1. **Protocol**: the wire dialect of an API family (OpenAI Chat, OpenAI
   Responses, Anthropic Messages, Gemini, Bedrock Converse). It builds a
   provider-native body from a common `LLMRequest` and decodes the streaming
   response into common `LLMEvent`s through a small state machine.
2. **Route**: a deployment of one protocol. It adds the endpoint (base URL,
   path, query), auth, framing (SSE, AWS event stream), transport (HTTP,
   WebSocket), default options and headers. `route.with(patch)` returns a
   modified copy, so a provider is mostly a patch over a shared route.
3. **Provider package**: a module that exports `model(modelID, settings)` and
   usually `configure(...)`. It is a thin wrapper that picks a route, sets
   the base URL and env var, and adds quirks (for example
   `maxTokensField: "max_tokens"` for DeepSeek).

Above that, `packages/core` holds a catalog of providers and models fed by
models.dev, a plugin system for per-provider behavior (auth flows, model
discovery, headers), and a credential and integration service. A provider in
config or the catalog is data: an ID, a `package` string, `settings`, and a
model list. The `package` string is resolved to a module that implements
`model(...)`.

A legacy bridge (`packages/core/src/aisdk.ts`) still wraps Vercel AI SDK v6
`LanguageModelV3` objects into the native `LanguageModel`, and
`aisdk-native.ts` maps old `@ai-sdk/*` package names to native packages.

One provider is a CLI agent, not an API: `claude-agent`
(`packages/core/src/plugin/provider/claude-agent/`) runs the local `claude`
binary through `@anthropic-ai/claude-agent-sdk`. It is registered as a normal
provider whose package is `aisdk:@opencode/claude-agent`, and an AI SDK hook
(`ClaudeAISDK.register`) supplies a `languageModel` that spawns and manages
Claude sessions. So OpenCode fits a CLI tool under the same provider seam, but
by adapting it to the model interface, not by giving it its own agent loop.

```mermaid
flowchart LR
  subgraph Catalog
    MD[models.dev catalog<br/>5 min TTL + bundled snapshot]
    CFG[opencode.jsonc providers]
  end
  MD --> PS[Provider service<br/>core/src/provider.ts]
  CFG --> PS
  PL[Provider plugins<br/>auth, discovery, headers] --> PS
  PS -->|package string| LP[loadPackage<br/>builtin map / npm / file://]
  LP --> PK[Provider package<br/>model(modelID, settings)]
  PK --> RT[Route = Protocol + Endpoint<br/>+ Auth + Framing + Transport]
  RT --> PR[Protocol<br/>body.from / stream.step]
  PR --> EV[LLMEvent stream<br/>text, reasoning, tool-call, finish]
  AIB[AI SDK bridge<br/>legacy] --> PS
  CA[claude-agent plugin<br/>local CLI] --> AIB
  EV --> SES[Session loop + ModelRetry]
```

## Key abstractions

| Name | Kind | Responsibility | Source |
| --- | --- | --- | --- |
| `Protocol<Body,Frame,Event,State>` | interface | Request body builder plus streaming decoder for one API family | `packages/ai/src/route/protocol.ts` |
| `Route` | value with `.with`, `.model` | Deployment of a protocol: endpoint, auth, framing, transport, defaults | `packages/ai/src/route/client.ts` |
| `Endpoint` | value | Declarative URL (baseURL, path or function, query) | `packages/ai/src/route/endpoint.ts` |
| `Auth` / `Credential` | combinators | Bearer or header auth from string, `Config` or `Redacted`; `orElse`, `andThen` | `packages/ai/src/route/auth.ts` |
| `Framing` | interface | Bytes to frames (SSE, AWS event stream, lines) | `packages/ai/src/route/framing.ts` |
| `Transport` | interface | `prepare` and `execute` (HTTP JSON/SSE, WebSocket) | `packages/ai/src/route/transport/` |
| `RequestExecutor` | service | The only place HTTP is sent; timeouts, TLS, middleware, error classification | `packages/ai/src/route/executor.ts` |
| `LLMRequest` / `LLMEvent` | schema | Provider-neutral request; events `text-*`, `reasoning-*`, `tool-input-*`, `tool-call`, `tool-result`, `step-*`, `finish`, `raw` | `packages/ai/src/schema/events.ts` |
| `AIError` + reason union | schema | `RateLimit`, `QuotaExceeded`, `Authentication`, `InvalidRequest`, `ContentPolicy`, `ProviderInternal`, `Transport`, ... | `packages/ai/src/schema/errors.ts` |
| `ProviderPackage.Definition` | interface | Contract of a loadable package: `model(modelID, settings)` | `packages/ai/src/provider-package.ts` |
| `Provider.Info` / `Settings` | schema | Catalog record: `id`, `package`, `activation`, `settings`, `headers`, `body`; unknown settings keys pass through to the package | `packages/schema/src/provider.ts` |
| `Provider.Service` | service | Editable, snapshot-based registry of providers and models; `available()` filters by connections | `packages/core/src/provider.ts` |
| `Integration` / `Credential` | services | Connection methods (`oauth`, `key`, `env`, `command`, `external`) and stored credentials | `packages/core/src/integration.ts`, `credential.ts`, `packages/schema/src/integration.ts` |
| Provider plugin (`define`) | plugin | Per-provider hooks on integration, provider and model transforms | `packages/core/src/plugin/provider/*.ts` |

## Adding a provider

There are three tiers, from cheapest.

**1. Config only (zero code).** For any OpenAI-compatible or
Anthropic-compatible endpoint, one JSON block in `opencode.jsonc`:
`providers.<id>` with `name`, `env`, `package:
"@opencode/ai/providers/openai-compatible"`, `settings.baseURL`, and a
`models` map (`services/site/src/docs/content/providers.mdx`, "Custom"). The
`package` can also be an npm package or a `file://` URL
(`loadPackage` in `packages/core/src/provider.ts`).

**2. Catalog only.** Providers listed in models.dev appear automatically:
`plugin/models-dev.ts` adds each catalog provider, registers a `key` and an
`env` connection method from its listed environment variables, and loads its
models. The catalog entry names the SDK package per model
(`sdk.opencodeai` or `sdk.aisdk` in the decoder at
`packages/core/src/models-dev.ts`). The catalog lives in a separate
repository; I did not verify what a catalog submission requires.

**3. Native package (the code path).** Using DeepSeek as the worked example,
the files touched are:

1. `packages/ai/src/providers/deepseek.ts` (54 lines): a `Route.make` over
   `OpenAIChat.protocol`, a `configure`, and `model`.
2. `packages/ai/src/providers/index.ts`: one `export * as DeepSeek` line.
3. `packages/ai/package.json`: one `"./providers/deepseek"` subpath export.
4. `packages/core/src/provider.ts`: one entry in the `builtins` map so config
   can name the package.
5. `packages/core/src/model-resolver.ts`: one entry in
   `API_KEY_AUTH_PACKAGES` (decides API-key auth handling).
6. `packages/core/src/aisdk-native.ts`: an entry in `HOSTS` when the catalog
   still names an `@ai-sdk/*` package for that provider ID (legacy mapping).
7. Tests: `packages/ai/test/provider/native-providers.test.ts` and
   `packages/ai/test/exports.test.ts` list providers; a recorded test adds
   cassettes if the wire behavior differs.

That is 1 new source file plus 4 to 6 one-line edits in existing files. The
edits are manual registration points, not generated from one list, which is a
drift risk (see Weaknesses). A provider with a new wire dialect also needs a
new `Protocol` (`packages/ai/src/protocols/`, 900 to 1,650 lines for OpenAI
Chat, Gemini and Anthropic Messages).

A provider with its own sign-in or model discovery adds a plugin under
`packages/core/src/plugin/provider/` and one line in
`packages/core/src/plugin/provider.ts` (`ProviderPlugins`). The xAI plugin
(`plugin/provider/xai.ts`) implements a device-code OAuth flow; the OpenRouter
plugin (`plugin/provider/openrouter.ts`) adds attribution headers and narrows
the catalog to the models the user's key can use.

## Catalog and config

- Catalog source: models.dev, decoded tolerantly: only the fields OpenCode
  reads are decoded, and a model that does not parse is skipped, not fatal
  (`packages/core/src/models-dev.ts`). A committed snapshot
  (`models-dev/snapshot.txt`) is the offline fallback, and the live catalog
  refreshes on a 5 minute TTL (`const ttl = Duration.minutes(5)`).
- Catalog fields per model include price, context limits, modalities,
  capabilities (freeform tools, effort updates), `base_url`, and the SDK
  package. Per-model `package` overrides the provider's.
- User config overlays the catalog: `providers.<id>.settings`, `headers`,
  `body`, `models`. `settings` has a few typed keys OpenCode reads (timeouts,
  `cache`, `transport`, `encoding`, `tls`, `compaction`); every other key is
  passed to the package as a provider option
  (`packages/schema/src/provider.ts`, `Settings`).
- Forward compatibility is a stated rule: unknown options and events must not
  fail a request (`packages/ai/AGENTS.md`).

## Auth

Auth is split in two places.

- **Request signing** is a route concern: `Auth.bearer` or `Auth.header` read a
  `Redacted` secret from a string, an Effect `Config` (env var) or a
  combination with `orElse` (`packages/ai/src/route/auth.ts`,
  `providers/settings.ts` `bearerRouteDefaults(input, "ENV_VAR", baseURL)`).
- **Obtaining credentials** is a core concern: an `Integration` per provider
  lists connection methods (`oauth`, `command`, `key`, `external`, `env`), and
  a `Credential` is stored as `oauth`, `key` or `external`. OAuth refresh is
  serialized across processes under a lock
  (`packages/core/src/credential.ts`). Provider plugins register extra methods
  (device-code login for xAI, Copilot, ChatGPT, others).
- A provider is "available" when its integration has a connection, or it is
  force-enabled (`Provider.Service.snapshot`).

## Errors and limits

- Every failure becomes an `AIError` with a tagged `reason`.
  `classifyProviderFailure` (`packages/ai/src/provider-error.ts`) maps HTTP
  status, provider error codes, response text and AWS error headers to
  `RateLimit`, `QuotaExceeded`, `Authentication`, `ContentPolicy`,
  `InvalidRequest` (with a `context-overflow` classification), or
  `ProviderInternal`. It is a large table of regexes and code sets that
  encodes per-provider quirks (Z.ai, Cerebras, Bedrock, OpenCode Zen, Azure).
  Unrecognized failures stay `UnknownProvider` and are retry-eligible.
- The executor parses `retry-after-ms`, `retry-after`, OpenAI
  `x-ratelimit-*` and Anthropic `anthropic-ratelimit-*` headers into
  `HttpRateLimitDetails` (`route/executor.ts`).
- Retry policy lives in core, not in providers: `ModelRetry.retry`
  (`packages/core/src/model-retry.ts`) uses exponential backoff from 2 s
  capped at 10 s for 10 retries, honors `retry-after` up to 15 minutes, has a
  separate one-hour budget for unreachable-network failures, caps timeout
  retries at 3, and has a stricter `retryOneShot` for calls billed per
  attempt.
- Timeouts have provider-aware defaults (`headerTimeout` 300 s, 600 s for
  `gemini` and `deepseek` families; `chunkTimeout` 900 s)
  (`packages/core/src/provider.ts`).

## Streaming and tools

- Each protocol's `stream.step(state, event)` folds provider events into
  neutral `LLMEvent`s: `tool-input-start`, `tool-input-delta`,
  `tool-input-end`, `tool-call`, then `finish` with a normalized `reason`
  (`stop`, `length`, `tool-calls`, `content-filter`, `error`, `unknown`)
  (`packages/ai/src/route/protocol.ts`, `schema/events.ts`).
- Usage is normalized to inclusive totals plus a non-overlapping breakdown
  (cached read, cached write, reasoning), with the provider's raw payload kept
  in `providerMetadata` (`schema/events.ts`, `Usage` doc comment).
- `ai.loop` runs the tool loop inside `@opencode/ai`: it executes tools, feeds
  results back, and emits step events. Invalid JSON arguments go back to the
  model as an error result (`packages/ai/README.md`, "Tool loop"). Providers
  never run tools; protocols only encode and decode them.
- Tool schemas pass through a per-protocol sanitizer, and `freeform` tools
  map to OpenAI custom tools where supported (`ai/README.md`).
- SSE framing tolerates proxy noise (`data: null`, keepalive comments,
  `[DONE]`) (`route/framing.ts`).

## Testing

- Providers are tested by replaying recorded HTTP cassettes stored as JSON in
  `packages/ai/test/fixtures/recordings/` (90 entries at this commit). Replay
  is the default and needs no keys. Recording needs `RECORD=true` and the
  provider key (`packages/ai/AGENTS.md`).
- Unit tests build a route and assert the compiled request body without
  network (`compileRequest`), for example that DeepSeek, Baseten and Fireworks
  produce the same body as the generic OpenAI-compatible route
  (`packages/ai/test/provider/native-providers.test.ts`).
- A `TestLLM` layer (`packages/ai/src/testing.ts`) scripts `LLMEvent`
  responses for higher-level tests. The Claude Agent plugin injects a fake
  `ClaudeIO` in tests (`plugin/provider/claude-agent/index.ts`).
- Lint forbids `fetch` and `HttpClient` outside the executor, and a types test
  keeps the Promise and Effect APIs in parity (`packages/ai/AGENTS.md`).

## Strengths

- Protocol and Route separation gives real reuse: DeepSeek is 54 lines
  because OpenAI Chat is written once. Many "providers" are patches.
- A custom OpenAI-compatible provider needs no code, only JSON config.
- One neutral event schema and one error taxonomy, so the session loop and
  retry policy are provider-blind.
- A single HTTP chokepoint (`RequestExecutor`) makes timeouts, TLS, tracing
  and middleware uniform and testable.
- Tolerant decoding and an offline bundled catalog keep the app working when
  models.dev changes or is unreachable.
- Recorded cassettes make wire behavior regression-testable without keys.
- CLI-tool providers are not excluded: `claude-agent` sits behind the same
  registry and credential model.

## Weaknesses

- Heavy dependence on Effect and a large custom schema system; the learning
  and porting cost is high. Not portable to Swift or Ruby as code.
- Registration is spread across several files with no single source (builtin
  import map, `package.json` exports, `providers/index.ts`,
  `API_KEY_AUTH_PACKAGES`, `HOSTS`). Each is easy to forget.
- The error classifier is a growing pile of regexes and provider code sets;
  it is correct only as far as someone has seen the provider's wording.
- Two runtimes coexist (native routes and the AI SDK bridge) with a
  string-prefix convention (`aisdk:`) and name-rewriting tables, which is
  transitional complexity.
- The CLI-agent provider is shaped as a language model over a long-lived
  process, with its own session registry, which is a large special case
  (about 520 lines of plugin glue plus the `claude/` and `language-model/`
  folders) rather than a first-class "agent provider" concept.
- Catalog correctness depends on an external repository; the `package` and
  protocol choices per model are decided outside this codebase.

## Lessons for Leverage

1. **Split protocol from deployment.** Leverage's per-provider Swift drivers
   mix both. For API providers, write each wire dialect once (OpenAI Chat,
   Anthropic Messages, Gemini) and treat OpenRouter, xAI, DeepSeek and others
   as route patches with a base URL, env or token reference and quirks.
2. **Make a custom OpenAI-compatible provider data, not code.** Leverage's
   `credential_providers` registry already carries kind and token fields; it
   could carry protocol id, base URL and model list too.
3. **One neutral event and error vocabulary.** Leverage's existing
   per-provider limit and sign-out detectors correspond to OpenCode's error
   reasons (`RateLimit`, `QuotaExceeded`, `Authentication`). A shared
   classification, produced by each adapter, would let the Handoff logic stay
   provider-blind.
4. **Keep retry and handoff policy outside adapters.** OpenCode puts backoff
   in `ModelRetry`; Leverage's equivalent is the Handoff and sweep. Adapters
   should report `retryAfter` and a reason and nothing more.
5. **Put CLI tools behind the same registry, but do not copy the shape.**
   OpenCode adapts a CLI to a model interface. In Leverage a CLI agent owns
   its own loop and tools, so the shared abstraction should be a run-level
   seam (start, stream events, finish, interrupt) with an API-provider
   implementation that supplies Leverage's own loop. This is my inference,
   not something OpenCode demonstrates.
6. **Use one registration source.** Avoid OpenCode's multi-file registration:
   derive the registry, Swift constants and tests from one list, in the
   spirit of `api/contract/registry.json` and the generated Swift contract.
7. **Use recorded fixtures** for API adapters, matching Leverage's existing
   stand-in tool and reply-file approach; keep real-provider checks
   maintainer-only, as AGENTS.md already requires.
8. **Do not import the heavy runtime.** Effect and a TypeScript catalog
   pipeline do not fit a Swift and Rails product. Take the seams, not the
   libraries.

## Evidence

All paths are in the clone of `https://github.com/sst/opencode` at commit
`cf64dc5da4d92bee909ebe8a4c98730a89706cad`.

- `packages/ai/README.md`, `packages/ai/AGENTS.md`
- `packages/ai/src/route/protocol.ts`, `route/client.ts`, `route/auth.ts`,
  `route/endpoint.ts`, `route/framing.ts`, `route/executor.ts`,
  `route/transport/http.ts`
- `packages/ai/src/provider-package.ts`, `provider-error.ts`,
  `schema/events.ts`, `schema/errors.ts`, `testing.ts`
- `packages/ai/src/providers/deepseek.ts`, `xai.ts`, `openrouter.ts`,
  `settings.ts`, `index.ts`; `packages/ai/package.json`
- `packages/ai/test/provider/native-providers.test.ts`,
  `test/provider/openai-compatible-chat.test.ts`, `test/exports.test.ts`
- `packages/core/src/provider.ts`, `aisdk.ts`, `aisdk-native.ts`,
  `model-resolver.ts`, `model-retry.ts`, `models-dev.ts`, `integration.ts`,
  `credential.ts`
- `packages/core/src/plugin/provider.ts`, `plugin/models-dev.ts`,
  `plugin/provider/xai.ts`, `plugin/provider/openrouter.ts`,
  `plugin/provider/claude-agent/index.ts`, `claude-agent/provider.ts`,
  `claude-agent/aisdk.ts`
- `packages/schema/src/provider.ts`, `packages/schema/src/integration.ts`
- `packages/plugin/src/effect/provider.ts`, `plugin/src/effect/aisdk.ts`
- `services/site/src/docs/content/providers.mdx`

## Unverified

- The `anomalyco/opencode` repository named in the brief was not cloned; only
  `sst/opencode` was read. Whether they are the same project is not checked.
- The models.dev catalog repository and its contribution rules were not read,
  so "what a catalog submission requires" is unknown.
- Nothing was executed: no tests, builds or cassette replays were run, so
  claims about passing tests and runtime behavior come from reading code.
- Whether the AI SDK bridge is slated for removal is not stated in the files
  I read; I infer "legacy" from the rewrite tables and the `ai-v6` pin in
  `plugin/provider/sdk-factory.ts`.
- The exact count of native provider packages was not computed; the
  `builtins` map in `packages/core/src/provider.ts` lists them.
- Cassette count (90) is the number of entries in the recordings folder, not
  a count of scenarios.
