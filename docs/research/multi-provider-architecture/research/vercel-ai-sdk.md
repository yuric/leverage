# Vercel AI SDK (vercel/ai): provider architecture research for Leverage

Purpose: record, from source, how vercel/ai separates one stable provider
specification from many provider packages, and what Leverage can reuse for
one abstraction over CLI-tool and API providers.

Source read: shallow clone of `https://github.com/vercel/ai` at commit
`8c871462b95f831a5ac79e86affc8fbdaef2df53` (2026-11-30). Package versions
seen: `ai` 7.0.186, `@ai-sdk/provider` 4.0.39, `@ai-sdk/openai-compatible`
3.0.97, `@ai-sdk/harness` 1.0.198 (experimental). All paths below are
relative to the repo root. The clone was read with grep/sed/cat only.

## Architecture idea

A layered adapter architecture (`contributing/provider-architecture.md`,
`architecture/provider-abstraction.md`):

1. `packages/provider` (`@ai-sdk/provider`): types only. No behavior. It
   defines versioned model interfaces (`LanguageModelV2`, `V3`, `V4`, plus
   embedding, image, speech, transcription, reranking, video) and the
   `ProviderV4` factory interface.
2. `packages/provider-utils`: shared mechanics (HTTP post, SSE parsing,
   response handlers, `loadApiKey`, retries helpers, id generation).
3. `packages/ai`: the user-facing functions (`generateText`, `streamText`)
   plus the agent loop, the provider registry, middleware and version
   adapters. It only ever talks to `LanguageModelV4`.
4. One package per provider (`packages/openai`, `anthropic`, `groq`,
   `cerebras`, ...) implementing the interface against one vendor API.
5. `packages/openai-compatible`: a reusable base so that OpenAI-shaped
   vendors are a thin config file, not a new protocol implementation.
6. A separate, experimental second spec, `HarnessV1`
   (`packages/harness`), for whole coding-agent CLIs (Claude Code, Codex,
   OpenCode, Cursor, Grok Build, ACP agents), implemented the same way:
   one spec package, one package per agent.

The key design choice: the model interface is "one provider turn in, one
normalized stream of parts out". The agent loop (tool execution, step
counting, stop conditions) lives in `ai`, not in the provider. So a
provider never runs tools; it only reports tool calls
(`packages/ai/src/generate-text/stream-text.ts`, `stopWhen`).

```mermaid
graph LR
  APP[App code] --> AI["ai: generateText / streamText<br/>agent loop, retries"]
  AI --> REG[Provider registry<br/>"provider:model" ids]
  REG --> MW["wrapLanguageModel<br/>middleware chain"]
  MW --> LM{{LanguageModelV4<br/>doGenerate / doStream}}
  LM --> OAI[openai pkg]
  LM --> ANT[anthropic pkg]
  LM --> OC["openai-compatible base<br/>groq, cerebras, togetherai"]
  OC --> HTTP[provider-utils HTTP + SSE]
  OAI --> HTTP
  ANT --> HTTP
  AI --> HAR{{HarnessV1 experimental<br/>doStart session}}
  HAR --> CC[harness-claude-code]
  HAR --> CX[harness-codex]
  HAR --> ACP[harness-acp / opencode / cursor]
  CC --> BR[bridge process in sandbox<br/>WebSocket]
```

## Key abstractions

- `LanguageModelV4` (`packages/provider/src/language-model/v4/language-model-v4.ts`):
  `specificationVersion: 'v4'`, `provider`, `modelId`, `supportedUrls`,
  `doGenerate(options)`, `doStream(options)`. Two methods only. The `do`
  prefix discourages direct use.
- `LanguageModelV4CallOptions` (`.../language-model-v4-call-options.ts`):
  prompt, tools (function or provider-defined), `abortSignal`, `reasoning`
  level, `providerOptions` (a per-provider escape hatch map).
- `LanguageModelV4StreamPart` (`.../language-model-v4-stream-part.ts`): a
  closed union: `text-*`, `reasoning-*`, `tool-input-*`, `tool-call`,
  `tool-result`, `tool-approval-request`, `stream-start` (carries warnings),
  `response-metadata`, `finish` (usage, finish reason), `ping`, `raw`,
  `error` (errors are stream parts, so several can occur).
- `LanguageModelV4FinishReason` (`.../language-model-v4-finish-reason.ts`):
  `{ unified: stop|length|content-filter|tool-calls|error|interrupted|other,
  raw }`. Normalized plus original.
- `LanguageModelV4Usage` (`.../language-model-v4-usage.ts`): normalized
  counts plus `raw` provider JSON.
- `ProviderV4` (`packages/provider/src/provider/v4/provider-v4.ts`):
  `languageModel(id)`, `embeddingModel`, `imageModel`, optional
  `transcriptionModel`, `speechModel`, `rerankingModel`, `files`, `skills`.
  Unsupported kinds throw `NoSuchModelError`.
- `LanguageModelV4Middleware`
  (`packages/provider/src/language-model-middleware/v4/language-model-v4-middleware.ts`):
  optional `transformParams`, `wrapGenerate`, `wrapStream`,
  `overrideProvider`, `overrideModelId`, `overrideSupportedUrls`.
- `wrapLanguageModel` (`packages/ai/src/middleware/wrap-language-model.ts`):
  folds a middleware array around a model. Shipped middleware in
  `packages/ai/src/middleware/`: default-settings, extract-reasoning,
  extract-json, simulate-streaming, add-tool-input-examples,
  default-instructions.
- Registry: `createProviderRegistry` and `customProvider`
  (`packages/ai/src/registry/provider-registry.ts`, `custom-provider.ts`).
  Ids are `"<provider><sep><model>"`, default separator `:`. Typed so that
  the model part autocompletes from each provider's model-id union. The
  registry can apply middleware to every model it returns. `customProvider`
  makes aliases and a fallback provider.
- Version adapters (`packages/ai/src/model/as-language-model-v4.ts`,
  `resolve-model.ts`): V2/V3 models are wrapped in a `Proxy` and upgraded to
  V4, so old provider packages keep working. A bare string model id resolves
  through a global default provider, which is the Vercel Gateway
  (`resolveLanguageModel`).
- `ModelCapabilities`, `ModelEntry`, `ProviderOptionDefinitions`
  (`packages/provider/src/model-capabilities.ts`): declarative, per-model
  capability metadata where `unknown` is distinct from `false`. It is "not
  validation"; it drives docs and provider-side request policy.
- `HarnessV1` (`packages/harness/src/v1/harness-v1.ts`): `harnessId`,
  `builtinTools`, support flags, optional `getBootstrap`, and one method
  `doStart(options) -> HarnessV1Session`. `HarnessV1Session`
  (`harness-v1-session.ts`) has `doPromptTurn`, `doCompact`,
  `doReadHistory?`, `doContinueTurn`, `doSuspendTurn`, `doDetach`,
  `doStop`, `doDestroy`. Output is `HarnessV1StreamPart`
  (`harness-v1-stream-part.ts`), which reuses the language-model
  `tool-input-*` parts and adds `finish-step`, `file-change`, `compaction`.
- `HarnessV1Authentication` (`harness-authentication.ts`): `'auto' |
  'ai-gateway' | <adapter-specific choices> | explicit env map`.
  `HarnessV1CredentialForwarding` (`harness-v1-credential-forwarding.ts`)
  is a callback that rewrites a credential before it reaches the sandbox.

## Adding a provider

API provider, documented path (`contributing/add-new-provider.md`,
`skills/add-provider-package/SKILL.md`): create `packages/<provider>`
(version exactly `2.0.0`), add a major changeset, implement workflow
serialization on every model class, add examples under
`examples/ai-functions/src/<function>/<provider>/`, add a docs page under
`content/providers/01-ai-sdk-providers/`, and bootstrap the npm package
and trusted publisher. A first-party package needs a prior issue; third
parties may publish their own package and be linked.

File count, from source (not a stated number):

- Config-only OpenAI-compatible vendor: `createOpenAICompatible({ name,
  baseURL, apiKey, headers, ... })` in
  `packages/openai-compatible/src/openai-compatible-provider.ts` needs no
  package at all; an app can call it directly. Settings include
  `transformRequestBody`, `metadataExtractor`, `convertUsage`,
  `supportsStructuredOutputs`.
- A first-party thin package such as `packages/cerebras/src` has about 8
  source files (provider 194 lines, chat model 167, options, model catalog
  128, metadata extractor, index, version) plus about 8 package scaffolding
  files (`package.json`, `tsconfig.json`, `tsdown.config.ts`,
  `turbo.json`, two vitest configs, `README.md`, `CHANGELOG.md`), plus
  docs and examples. Roughly 20 files including docs and examples.
- A native-protocol vendor (`packages/groq`) has about 25 source files:
  its own message converter, tool preparer, finish-reason mapper, usage
  converter, error handler, API types, model class, catalog, and tests.
- Harness (CLI agent) packages are large: `harness-claude-code/src` is
  about 6,300 lines, `harness-codex` about 4,600, `harness-opencode`
  about 7,800, `harness-acp` about 11,100, each with a bridge subfolder
  that runs inside a sandbox. Adding a CLI agent is a multi-week task, not
  a config entry.

## Catalog/config

There is no central registry file. The set of providers is the set of
installed packages; the registry (`createProviderRegistry`) is built by the
app at runtime from `{ id: providerInstance }`. Per-provider model catalogs
are code, in each package (`packages/groq/src/groq-model-catalog.ts`,
`packages/cerebras/src/cerebras-model-catalog.ts`, `packages/xai/src/
xai-model-catalog.ts`): typed `ModelEntry` records with `capabilities`,
`providerOptions` support per option, and a provider-defined
`requestConfig`. Cerebras reads `getCerebrasLanguageModelEntry(modelId)
.capabilities.language.structuredOutput.jsonSchema` when building a model,
so catalog data drives request behavior. Custom or unknown model ids are
allowed; unknown capabilities are `'unknown'`.

## Auth

API providers: `settings.apiKey` (a string or a `Resolvable` function that
may be async, called per request) else an environment variable, resolved by
`loadApiKey` (`packages/provider-utils/src/load-api-key.ts`), which throws
`LoadAPIKeyError` with the variable name. Headers are built per request
(`getHeaders`), with a user-agent suffix `ai-sdk-<provider>/<version>`. A
custom `fetch` can be injected for tests or proxies.

Harness providers: each package has a `*-auth.ts` and often a
`*-subscription.ts` (for example
`harness-claude-code/src/claude-code-subscription.ts` reads
`CLAUDE_CODE_OAUTH_TOKEN`, can read the macOS Keychain via
`readMacOSKeychainPassword`, and refreshes OAuth tokens). Credentials are
forwarded into a sandbox as env vars, optionally brokered through request
transformations so the sandbox never holds the real token
(`harness/src/utils/sandbox-credential-brokering.ts`). Unverified in depth:
the exact brokering handshake.

## Errors & limits

- One error hierarchy under `AISDKError` with a symbol marker for
  cross-bundle `isInstance` (`packages/provider/src/errors/ai-sdk-error.ts`,
  `api-call-error.ts`). `APICallError` carries url, status, response
  headers and body, and `isRetryable`, which defaults to true for 408, 409,
  429 and 5xx.
- Per-provider error parsing is a small schema plus a message function
  (`groq-error.ts` uses `createJsonErrorResponseHandler`;
  `ProviderErrorStructure` in `openai-compatible-error.ts` adds an optional
  `isRetryable(response, error)`).
- Retries live in the caller, not the provider:
  `packages/ai/src/util/retry-with-exponential-backoff.ts`: default 2
  retries, 2 s initial delay, factor 2, honors `retry-after-ms` and
  `retry-after` only when under 60 s (or under the computed backoff), and
  stops on abort. `maxRetries` is a `streamText` option.
- There is no provider-level concept of "account out of quota, switch
  account" or "signed out"; a 429 is just a retryable `APICallError`.
  Failover across providers is left to the app or to the Gateway
  (`packages/gateway`, `GatewayError`). Leverage's limit/sign-out
  continuation has no equivalent here.
- Harness: `harness/src/errors/` and `harness-v1-diagnostic.ts` carry
  diagnostics and capability-unsupported errors; I did not find a
  structured rate-limit or sign-out classification for CLI agents.
  Unverified beyond a grep.

## Streaming & tools

- Every model implements the same stream-part union. Each provider package
  converts its wire format (SSE chunks) into those parts; unified finish
  reason and usage are produced by per-provider mappers
  (`map-groq-finish-reason.ts`, `convert-groq-usage.ts`,
  `map-openai-compatible-finish-reason.ts`).
- Tool calls are streamed as `tool-input-start/delta/end` then `tool-call`.
  Execution is not the provider's job: `ai` runs tools and loops until a
  `stopWhen` condition (default one step; `stream-text.ts` line 490).
  Provider-executed tools (web search) are flagged `providerExecuted` and
  arrive as `tool-result` parts.
- Unsupported settings do not fail; the model emits `warnings` in
  `stream-start` / generate result (`SharedV4Warning`).
- Reasoning level is a portable field with helper mappers
  (`mapReasoningToProviderEffort`, `mapReasoningToProviderBudget`;
  `architecture/provider-abstraction.md`).
- Harness agents (CLI) stream `HarnessV1StreamPart` through a WebSocket
  bridge process inside a sandbox; the CLI's own loop does the tool
  calling, and host-defined tools are exposed to it
  (`harness-claude-code/src/bridge/host-tool-names.ts`,
  `harness/src/v1/harness-v1-tool-spec.ts`).

## Testing

- Stand-in HTTP server: `packages/test-server` (`create-test-server.ts`,
  `with-vitest.ts`) and recorded real responses as fixtures
  (`packages/groq/src/__fixtures__/*.chunks.txt`, `.json`).
- Mock models for consumers: `packages/ai/src/test/mock-language-model-v*.ts`.
- Type tests (`*.test-d.ts`) for provider and option typing.
- Each package runs Node and Edge vitest configs
  (`vitest.node.config.js`, `vitest.edge.config.js`).
- The skill requires tests for defaults, request serialization, streaming,
  errors and malformed responses, workflow serialization and URL trust.
- No shared "conformance suite" that runs one set of tests against every
  provider was found; each provider writes its own. Unverified: absence
  across the whole repo.

## Strengths

- Tiny, stable core contract (two methods) with a closed, normalized
  stream-part union. Everything else is composition.
- Versioned specs plus `as-language-model-v4` Proxy adapters allow the
  contract to evolve without breaking older providers.
- `openai-compatible` collapses a large class of providers into
  configuration with hooks (`transformRequestBody`, `metadataExtractor`,
  `convertUsage`).
- Middleware composes cross-cutting behavior (defaults, reasoning
  extraction, simulated streaming) without touching providers.
- Typed registry ids (`provider:model`) and `customProvider` aliases and
  fallback.
- Normalized plus raw (finish reason, usage, `raw` stream part,
  `providerMetadata`, `providerOptions`) keeps escape hatches.
- Declarative capability catalog with `unknown` distinct from `false`.
- Unsupported features degrade to warnings.
- The harness spec shows the same pattern applied to CLI agents.

## Weaknesses

- TypeScript-only, runtime-coupled design (Zod, Proxy, symbols, Node/Edge).
  The mechanism does not port to Swift; only the shape does.
- No central data-driven catalog: adding a provider is code plus packaging
  plus docs plus npm release, heavy for a single-owner app.
- Tool loop, retries and failover live outside the provider, so there is no
  provider-side limit, sign-out or account-switch semantics.
- Harness spec is experimental, large, and sandbox-and-WebSocket-centric
  (cloud sandboxes); it is not a model of local subprocess CLI driving.
- Every new capability changes a versioned spec (V2, V3, V4), producing
  multiple parallel spec trees and adapters.
- Capability metadata "does not introduce validation"
  (`model-capabilities.ts`), so it can drift from behavior.
- No shared conformance suite found.

## Lessons for Leverage

1. Define one narrow, versioned provider contract as plain data and
   protocol, owned in `api/contract/` (Leverage's existing place for the
   contract), not as per-provider Swift conditionals. Two entry points,
   "run one turn" for API providers and "start a session" for CLI tools,
   are justified by vercel's own split into `LanguageModelV4` and
   `HarnessV1`. Leverage's owner scope wants one abstraction; vercel shows
   the two kinds share one stream-part vocabulary (`HarnessV1StreamPart`
   reuses `tool-input-*` from the language-model parts), so one event model
   with two adapters is realistic.
2. Normalize outputs to a closed event union with unified plus raw finish
   reason and usage. Leverage already needs this for its runner's
   detectors; make "limit reached" and "signed out" first-class finish
   reasons or error classes, which vercel lacks.
3. Keep the agent loop out of API providers: a Leverage-owned loop calls a
   provider turn and executes tools, as `ai` does with `stopWhen`.
4. A shared OpenAI-compatible base driven by data (base URL, auth header,
   error shape, usage quirks) lets OpenRouter, xAI, Gemini's compatible
   endpoint and local servers be one config record each. This is the
   largest speedup for "many API providers".
5. Put cross-cutting behavior (default effort, retry with `retry-after`,
   usage capture, redaction) in a middleware chain around the provider, not
   in each driver.
6. Declare capabilities per model in a catalog with an `unknown` state, and
   let the catalog drive request building. Leverage already has a shared
   model catalog (`scripts/check_model_catalog.py`); extend it rather than
   adding another list.
7. Resolve providers through a registry keyed by id (`provider:model`),
   with injected fetch/process-runner for stand-in tests, matching
   Leverage's rule that tests find provider tools only through
   `LEVERAGE_TOOL_DIR`.
8. Avoid copying: per-provider npm-style packages and docs/release
   ceremony, V2/V3/V4 parallel trees, and Proxy-based adapters. Prefer one
   contract version with additive fields.
9. Add what vercel lacks and Leverage needs: an account/credential
   dimension (one provider, many logins), limit and sign-out classification,
   and a conformance suite that every provider must pass.

## Evidence

Files read (all under the clone of `vercel/ai`, commit
`8c871462b95f831a5ac79e86affc8fbdaef2df53`):

- `packages/provider/src/language-model/v4/*.ts` (model, stream part,
  finish reason, generate result, usage, call options)
- `packages/provider/src/provider/v4/provider-v4.ts`
- `packages/provider/src/language-model-middleware/v4/language-model-v4-middleware.ts`
- `packages/provider/src/model-capabilities.ts`
- `packages/provider/src/errors/api-call-error.ts`
- `packages/ai/src/registry/provider-registry.ts`, `custom-provider.ts`
- `packages/ai/src/model/resolve-model.ts`, `as-language-model-v4.ts`
- `packages/ai/src/middleware/wrap-language-model.ts` (and directory list)
- `packages/ai/src/util/retry-with-exponential-backoff.ts`
- `packages/ai/src/generate-text/stream-text.ts` (grep: `stopWhen`,
  `maxRetries`)
- `packages/openai-compatible/src/openai-compatible-provider.ts`,
  `openai-compatible-error.ts`
- `packages/groq/src/groq-provider.ts`, `groq-error.ts`,
  `groq-model-catalog.ts`; `packages/cerebras/src/cerebras-provider.ts`,
  `cerebras-model-catalog.ts`
- `packages/provider-utils/src/load-api-key.ts`
- `packages/harness/src/v1/harness-v1.ts`, `harness-v1-session.ts`,
  `harness-v1-stream-part.ts`, `harness-authentication.ts`,
  `harness-v1-credential-forwarding.ts`; `packages/harness/README.md`
- `packages/harness-claude-code/src/claude-code-harness.ts`,
  `claude-code-subscription.ts`, README; directory listings and line
  counts of `harness-codex`, `harness-opencode`, `harness-acp`,
  `harness-cursor`, `harness-grok-build`
- `contributing/add-new-provider.md`, `contributing/provider-architecture.md`,
  `architecture/provider-abstraction.md`, `skills/add-provider-package/SKILL.md`

Unverified: exact file counts for adding a provider (estimated from
directory listings, not a stated rule); the credential brokering handshake;
whether any shared conformance suite exists anywhere in the repo; how
harness packages classify rate limits or sign-out; runtime behavior (nothing
was executed).
