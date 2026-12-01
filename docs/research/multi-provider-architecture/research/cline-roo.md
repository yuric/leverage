# Cline and Roo Code: how they handle many LLM providers

This report records, from source, how Cline (`cline/cline`) and Roo Code
(`RooCodeInc/Roo-Code`) abstract many model providers, and what Leverage can
take from them.

Sources were shallow clones read with grep, sed and cat only (nothing run).
Cline at `d92f939`, Roo Code at `b867ec9`. Paths below are relative to each
repo root; `cline:` and `roo:` prefix them. Cline's llms package is
`sdk/packages/llms`, abbreviated `L` (so `cline:L/src/providers/types.ts` is
`cline:sdk/packages/llms/src/providers/types.ts`).

## Architecture idea

The two repos show two generations of the same problem.

Roo Code (and Cline before its SDK rewrite) uses the classic pattern: one
`ApiHandler` interface, one handwritten class per provider, one
`buildApiHandler(settings)` factory that is a `switch` on the `apiProvider`
string, and one Zod settings schema that is a discriminated union over the
same string. Provider-specific quirks live in the class. Small providers
reuse a base class (`BaseOpenAiCompatibleProvider`) and are about ten lines.
Output is normalized to an `ApiStream` of chunks (`text`, `reasoning`,
`usage`, tool-call chunks, `error`).

Cline today replaced that with a layered model: an `@cline/llms` package
that wraps the Vercel AI SDK. A **manifest** (`BuiltinSpec`) describes each
provider as data (id, family, defaults, capabilities, env var names,
catalog source). Providers are grouped into about 14 **families**
(openai-compatible, anthropic, google, bedrock, claude-code, openai-codex,
opencode, ollama...). Each family has one lazily imported vendor module that
returns a `ProviderFactoryResult` of AI SDK models. A central `Gateway`
resolves provider plus model, calls the family factory, and normalizes the
AI SDK stream into one `AgentModelEvent` union. About 313 providers are
generated from the models.dev catalog as pure data rows; 47 are handwritten
specs. Cline's old `buildApiHandler` is now a thin wrapper:
`cline:apps/vscode/src/core/api/index.ts` says it was replaced and
`cline:apps/vscode/src/sdk/sdk-api-handler.ts` calls `createHandler` from
`@cline/llms`.

Short name: **Roo = interface + switch factory + class per provider.
Cline = manifest-as-data + family adapters over AI SDK + gateway.**

```mermaid
flowchart LR
  subgraph Roo["Roo Code (classic)"]
    S[ProviderSettings zod union] --> F{buildApiHandler switch}
    F --> H1[AnthropicHandler]
    F --> H2[XAIHandler]
    F --> H3[SambaNovaHandler extends BaseOpenAiCompatible]
    H1 & H2 & H3 --> AS[ApiStream chunks]
  end
  subgraph Cline["Cline SDK (@cline/llms)"]
    M[BuiltinSpec manifests: 47 handwritten + 313 generated] --> R[GatewayRegistry]
    R --> FAM[family factory: openai-compatible, anthropic, claude-code, ...]
    FAM --> V[vendor module -> AI SDK model]
    V --> MW[retry middleware + stream normalizer]
    MW --> E[AgentModelEvent stream]
  end
```

## Key abstractions

Roo Code:

- `ApiHandler` (`roo:src/api/index.ts`): `createMessage(systemPrompt,
  messages, metadata?) -> ApiStream`, `getModel()`, `countTokens()`.
  Messages are Anthropic-format (`Anthropic.Messages.MessageParam`); each
  handler converts to its own wire format.
- `SingleCompletionHandler` (same file): optional `completePrompt()` for
  one-shot calls, implemented by some handlers via `implements`.
- `buildApiHandler` (same file): switch over `apiProvider`; `default` returns
  `AnthropicHandler`. Retired providers throw a message
  (`isRetiredProvider`).
- `BaseProvider` (`roo:src/api/providers/base-provider.ts`): abstract class
  with shared OpenAI strict-mode tool schema conversion and tiktoken
  `countTokens`.
- `BaseOpenAiCompatibleProvider`
  (`roo:src/api/providers/base-openai-compatible-provider.ts`): constructor
  takes `providerName`, `baseURL`, `defaultProviderModelId`, `providerModels`;
  builds the OpenAI client, streams, and maps chunks.
- `ApiStreamChunk` (`roo:src/api/transform/stream.ts`): union of text,
  reasoning, thinking_complete, usage, grounding, tool_call, tool_call_start,
  tool_call_delta, tool_call_end, tool_call_partial, error.
- `ProviderSettings` (`roo:packages/types/src/provider-settings.ts`): one Zod
  object per provider (`anthropicSchema`, `openRouterSchema`...), merged into
  `providerSettingsSchemaDiscriminated` (a `z.discriminatedUnion` on
  `apiProvider`) and a flat `providerSettingsSchema`.
- `ModelInfo` and per-provider model tables in `roo:packages/types/src/providers/*.ts`
  (for example `sambanova.ts`), plus `MODELS_BY_PROVIDER`.
- Provider categories as const arrays: `dynamicProviders`, `localProviders`,
  `internalProviders`, `customProviders`, `fauxProviders`,
  `retiredProviderNames` (same file).

Cline (SDK):

- `ApiHandler` (`cline:L/src/providers/handler.ts`): `createMessage(system,
  messages, tools?) -> ApiStream`, `getModel()`, optional `abort()`,
  `setAbortSignal()`. Also a `registerHandler` / `registerAsyncHandler`
  registry for out-of-tree handlers (`cline:L/src/providers/factory-registry.ts`).
  The README's primary path is `createHandler(config)`.
- `BuiltinSpec` (`cline:L/src/providers/builtin-types.ts`): the provider
  manifest as data: `id`, `family`, `protocol`, `capabilities`,
  `defaultModelId`, `apiKeyEnv`, `defaults.baseUrl`, `configFields`,
  `metadata`.
- `ProviderFamily` (same file): the closed list of adapter kinds.
- `GatewayProviderManifest`, `GatewayProviderRegistration`,
  `GatewayProviderFactory`, `GatewayProvider.stream(request, context)`
  (`cline:sdk/packages/shared/src/llms/gateway.ts`).
- `ProviderFactoryResult` (`cline:L/src/providers/vendors/types.ts`):
  what a vendor module returns: `operations.language(modelId)` plus optional
  image/speech/video/transcription, `buildModelTools`, `retryEmptyResponses`,
  `buildStreamConfig`.
- `GatewayRegistry` (`cline:L/src/providers/registry.ts`), `DefaultGateway`
  (`cline:L/src/providers/gateway.ts`).
- `AgentModelEvent` (`cline:sdk/packages/shared/src/agent.ts`): the canonical
  event union (`text-delta`, `reasoning-delta`, `tool-call-delta`,
  `tool-result`, `usage`, `media`, `finish` with `errorClass` and
  `errorRetryable`).
- `ProviderCapability` flags such as `tools`, `reasoning`, `prompt-cache`,
  `oauth`, `local-auth`, `provider-tools`
  (values seen in `cline:L/src/providers/builtins.ts`; the full enum is in
  `cline:sdk/packages/shared/src/rpc/runtime.ts`, unverified beyond that line).

## Adding a provider

Roo Code, a small OpenAI-compatible one, SambaNova as the example. Files
that mention it outside docs, locales, changelogs and the lockfile
(counted by grep, `roo:`):

1. `packages/types/src/providers/sambanova.ts` (model table, default id)
2. `packages/types/src/providers/index.ts` (export)
3. `packages/types/src/provider-settings.ts` (schema, union entry, name
   list, `MODELS_BY_PROVIDER`, key maps)
4. `packages/types/src/global-settings.ts`
5. `src/api/providers/sambanova.ts` (the ten-line handler)
6. `src/api/providers/index.ts` (export)
7. `src/api/index.ts` (the `case "sambanova"` line)
8. `src/api/providers/__tests__/sambanova.spec.ts`
9. `src/package.json`
10. `src/shared/ProfileValidator.ts`
11. `webview-ui/src/components/settings/providers/SambaNova.tsx`
12. `webview-ui/src/components/settings/providers/index.ts`
13. `webview-ui/src/components/settings/ApiOptions.tsx`
14. `webview-ui/src/components/settings/constants.ts`
15. `webview-ui/src/components/settings/utils/providerModelConfig.ts`
16. `webview-ui/src/components/ui/hooks/useSelectedModel.ts`
17. `apps/docs/docs/providers/sambanova.md` and `index.json`

So 16 code files plus docs, of which only 2 (items 1 and 5) are the real
provider logic. The rest is registration, a consequence of the string
being repeated in a schema, a factory switch, an index, a settings UI and
validators. A non-OpenAI-compatible provider (a native SDK, for example
`xai.ts` using the Responses API) adds a few hundred lines to item 5 but
touches the same list. Compiler help is partial: the `switch` has a
`default` that silently returns `AnthropicHandler`, so a forgotten case
does not fail to compile.

Cline SDK:

- An OpenAI-compatible provider that models.dev lists: **zero handwritten
  files**. Add it upstream to models.dev (or an id mapping in
  `cline:L/src/providers/provider-keys.ts`), then run `bun run build:models`,
  which regenerates `src/providers/providers.generated.ts`,
  `provider-ids.generated.ts` and `src/catalog/catalog.generated.ts`
  (header of `providers.generated.ts`; `L/scripts/generate-models.ts`). A
  generated row is about 12 lines (`family: "openai-compatible"`,
  `apiKeyEnv`, `defaults.baseUrl`).
- A handwritten provider that reuses a family: one `BuiltinSpec` entry in
  `cline:L/src/providers/builtins.ts` (about 20 lines, see `opencode`) plus an
  enum constant in `cline:L/src/providers/ids.ts`.
- A new protocol (a new family): a vendor module under
  `L/src/providers/vendors/`, a `ProviderFamily` member, a case in
  `createProviderModule` in `ai-sdk.ts` and one in `loadFamilyFactory` in
  `builtins-runtime.ts`: about 4 touch points plus tests.
- An out-of-tree provider: `registerHandler(id, factory)` or
  `registerBuiltinProvider(...)` (`cline:L/README.md`), no change to the
  package.

Net: Cline's cost of adding the common case is a data row; Roo's is a
16-file sweep.

## Catalog / config

Roo: model tables are hand-maintained TypeScript constants per provider
(`roo:packages/types/src/providers/*.ts`). Six "dynamic" providers
(openrouter, vercel-ai-gateway, litellm, requesty, unbound, poe) fetch their
catalog at runtime through `roo:src/api/providers/fetchers/*.ts`, dispatched by
a switch in `fetchers/modelCache.ts`, cached in memory (`NodeCache`, 5 min
TTL) and on disk. Local providers (ollama, lmstudio) query localhost.
Settings are per-provider flat keys (`openRouterApiKey`, `awsRegion`,
`vertexProjectId`...) in one merged Zod object, so the settings object grows
with every provider.

Cline: the catalog is generated from models.dev (`cline:L/src/catalog/README.md`,
`catalog.generated.ts`). `L/AGENTS.md` states the policy: models.dev and AI
SDK behavior are the default sources of truth, and do not build a broad
Cline-maintained capability registry. Provider quirks are typed metadata
(`GatewayProviderMetadata.routing`) and a rule table
(`PROVIDER_OPTION_RULES` plus codecs in `L/src/providers/routing/`), mapped as
"request intent + model/provider facts -> named rule -> wire format".
Provider settings are one generic shape (`GatewayProviderSettings`:
`apiKey`, `apiKeyResolver`, `apiKeyEnv`, `baseUrl`, `headers`, `timeoutMs`,
`fetch`, `options`) plus `configFields` in the manifest that describe extra
fields for a settings UI.

## Auth

Roo: each provider reads its own key field from the settings object and
constructs its own client, for example `new OpenAI({ baseURL, apiKey })` in
`roo:src/api/providers/xai.ts`. `BaseOpenAiCompatibleProvider` throws
`API key is required` when empty. Some providers do OAuth or local
credential files (`openai-codex`, `qwen-code`); Bedrock and Vertex have
many credential keys in the schema. Storage is in the host (VS Code secret
storage via `ContextProxy`; details unverified).

Cline: `resolveApiKey` (`cline:L/src/providers/http.ts`) is one function with
a fixed order: explicit `apiKey`, then `apiKeyResolver()` callback, then env
vars named in `apiKeyEnv`. OAuth providers carry the `oauth` capability.
CLI-backed providers carry `local-auth`: the spawned CLI uses its own
credential store, so Cline reads no key and readiness checks skip it
(comment on `claude-code` in `cline:L/src/providers/builtins.ts`).
Credential storage is in `@cline/core` (`ProviderSettingsManager`; the
SDK ARCHITECTURE notes list "provider settings storage", unverified in
detail).

## Errors & limits

Roo: `handleProviderError` (`roo:src/api/providers/utils/error-handler.ts`)
wraps any SDK error in a user-facing message and copies `status`,
`errorDetails` and `code` onto it so the caller can back off. Retry is not in
the provider: `Task.ts` (`backoffAndAnnounce`, `maybeWaitForProviderRateLimit`)
applies a user-set `rateLimitSeconds` between calls and exponential backoff on
first-chunk and mid-stream errors. There is an `error` chunk type in the
stream.

Cline: errors are classified once at the model boundary.
`cline:L/src/providers/error-classification.ts` maps AI SDK errors
(`APICallError`, `RetryError`) to `errorClass` (`context_window_exceeded`,
`auth`, `unknown`) using status codes (401/403 auth; 400/413/422 plus text
patterns for context overflow; 429 vetoes a context match) and the AI SDK's
typed `isRetryable`, with a retryable status set (408, 409, 425, 429,
500, 502, 503, 504, 529). The `finish` event carries `error`, `errorClass`,
`errorRetryable`, `errorReported`. A gateway middleware
(`L/src/providers/middleware/retry-empty-response.ts`, applied centrally in
`withEmptyResponseRetry` in `ai-sdk.ts`) retries empty turns and pre-output
network drops for every vendor, with a per-vendor opt-out
(`retryEmptyResponses`). There is no provider-limit or quota-window model
(rate-limit windows, reset time, subscription caps): 429 is only a retry
hint. (Search for such a concept found none in `L/src/providers`;
unverified beyond that directory.)

## Streaming & tools

Roo: each handler hand-maps its SDK's stream to `ApiStreamChunk`.
OpenAI-compatible handlers emit `tool_call_partial` chunks (index, id, name,
argument fragments), and `NativeToolCallParser`
(`roo:src/core/assistant-message/NativeToolCallParser.ts`) owns buffering and
emits start/delta/end events (stated in the `ApiStreamToolCallPartialChunk`
comment in `transform/stream.ts`). `BaseProvider` carries shared tool schema
hardening for OpenAI strict mode. Tool definitions arrive as OpenAI
`ChatCompletionTool[]` in the call `metadata`. So the normalization is done
N times in N handlers, with shared helpers under `src/api/transform/`.

Cline: normalization is done once. AI SDK `fullStream` parts are consumed in
`ai-sdk.ts` (`text-delta`, `reasoning-delta`, `tool-call`, `finish`) and
yielded as `AgentModelEvent`; finish reasons map through `mapFinishReason`
(stop, tool-calls, max-tokens, content-filter, error, unknown); usage is
normalized from provider raw fields, including cache read/write and cost
(`normalizeUsage`, types in `vendors/types.ts`). Vendors only construct a
model; they do not touch the stream. CLI agents fit the same shape: the
`claude-code` family loads the optional `ai-sdk-provider-claude-code` package
and `openai-codex-cli` loads `ai-sdk-provider-codex-cli`
(`L/src/providers/vendors/community.ts`); `opencode` is also a family. For
those, the capability `provider-tools` tells the gateway the CLI executes its
own tools, so Cline's tool definitions are not sent for external execution
(`providerDisablesExternalToolExecution` in `ai-sdk.ts`; comment on
`claude-code` in `builtins.ts`), and provider-run tool results come back as
`tool-result` events with an `execution` marker. Permission mode is
hard-coded to `acceptEdits` for Claude Code because there is no interactive
approval path (comment in `community.ts`).

## Testing

Roo: one Vitest spec per provider in `roo:src/api/providers/__tests__/` (about
45 files) mocking the vendor SDK, plus specs for the base classes, error
handler and fetchers. No evidence of recorded-cassette tests (unverified;
only the directory listing was read).

Cline: three layers in `L/src/`. Unit tests per vendor and a very large
gateway test (`providers/gateway.test.ts`, 7,273 lines). "Wire tests"
(`vendors/*.wire.test.ts`) that assert the request body for a provider.
Recorded HTTP cassettes in `L/src/tests/provider-vcr/` (four JSON fixtures)
replayed by `provider-vcr.test.ts`, recorded with an env switch. Live smoke
suites driven by JSON config files with expectations (`requireUsage`,
`requireToolCall`, `requireCacheReadTokens`...), run only when
`LLMS_LIVE_TESTS=1` (`L/README.md`). Live suites hit real providers.

## Strengths

- Roo: trivially readable; one file shows a provider. Tiny base class makes
  OpenAI-compatible providers about ten lines. Zod schema validates
  imported/exported profiles.
- Roo: native-SDK handlers can use every vendor feature (Anthropic thinking
  signatures, Bedrock inference profiles) with no abstraction in the way.
- Cline: adding the common provider is data, not code. Manifest is
  introspectable (capabilities, env names, config fields, docs URL), so UI,
  readiness checks and docs derive from it.
- Cline: one stream normalizer and one error classifier for all providers, so
  retry and recovery logic is written once.
- Cline: CLI agents and HTTP APIs sit behind the same model interface, with
  capability flags (`local-auth`, `provider-tools`) carrying the differences.
- Cline: lazy family imports keep heavy optional packages (a 250 MB Claude
  binary) out of default installs.
- Cline: layered tests (wire, cassette, live) with live ones off by default.

## Weaknesses

- Roo: registering a provider is a 16-file sweep with the string repeated in
  schema, switch, index, settings UI and validators; nothing forces them to
  agree. `default` returns `AnthropicHandler`, so an unknown id silently
  becomes Anthropic. `gemini-cli` is in `providerNames` and the schema union
  but has no `case` in `buildApiHandler` (grep of `roo:src/api/index.ts`
  finds none), so it falls to that default.
- Roo: stream and tool-call normalization is repeated per handler; the flat
  settings object keeps growing.
- Roo: no CLI-agent abstraction. Provider interface assumes the host owns the
  loop and the tools, so a CLI that runs its own tools has no place.
- Cline: heavy dependence on the Vercel AI SDK and third-party community
  packages (`ai-sdk-provider-claude-code`, `-codex-cli`); the Leverage
  equivalent would be our own drivers. A 2,427-line `ai-sdk.ts` and a
  1,536-line `builtins.ts` show the central file becoming a hub.
- Cline: the closed `ProviderFamily` list and two parallel `switch`es
  (`createProviderModule`, `loadFamilyFactory`) still need edits for a new
  protocol, and the legacy `ApiHandler` plus the newer gateway interfaces
  coexist.
- Cline: catalog is generated from an external service (models.dev); a
  generated provider is as correct as that data. No notion of subscription
  limits, usage windows or sign-out detection.
- Both: the loop and tool execution are owned by the host; neither models a
  provider whose own agent loop is the product.

## Lessons for Leverage

1. Keep the manifest-as-data idea. A provider spec (id, kind, family,
   credential kind, capabilities, default model, env names) should be a data
   row, not a class. Leverage already has `credential_providers` in
   `api/contract/registry.json`; it could grow into this spec.
2. Separate the **family adapter** (code, few) from the **provider row**
   (data, many). New OpenAI-compatible API providers (OpenRouter, xAI,
   Gemini via its compatible endpoint) become rows. New CLI tools
   (opencode, aider, qwen) become rows against a CLI family built on
   `ToolDriver.swift`.
3. Use capability flags instead of subclass checks, as Cline does with
   `local-auth` and `provider-tools`. A CLI provider that runs its own tools
   is a capability, not a special case in the runner.
4. Normalize once, at the boundary: one event union for all providers (text,
   reasoning, tool call, usage, finish with error class and retryable flag)
   and one error classifier. Leverage's per-provider limit and sign-out
   detectors are the same idea applied to CLIs; they could be declared by a
   family or row rather than hand-registered.
5. Avoid Roo's failure modes: no `default` that maps an unknown provider
   id to a real one; make a missing registration a startup or CI error (the
   existing `check_registry.py`-style checks fit).
6. Do not copy Cline's dependence on a generated external catalog without a
   review step; Leverage's PRD wants known, checked model lists
   (`scripts/check_model_catalog.py`).
7. Add a layered test plan from the start: a contract test every provider
   row must pass with a stand-in, recorded replies for wire formats (Leverage
   already keeps replies in `mac/Tests/StandIns/replies/`), and live checks
   run only by hand.
8. Leverage's gap is the API path with a Leverage-owned agent loop, which
   neither repo's provider layer covers on its own; both leave the loop and
   tool execution to the host. That loop is the part Leverage must design
   itself.

## Evidence

Cline (`cline/cline`, `d92f939`):

- `AGENTS.md`, `sdk/ARCHITECTURE.md` (`@cline/llms` section, lines 61-73)
- `sdk/packages/llms/README.md`, `AGENTS.md`, `src/catalog/README.md`
- `sdk/packages/llms/src/providers/handler.ts`, `types.ts`, `stream.ts`,
  `factory-registry.ts`, `builtin-types.ts`, `builtins.ts`,
  `builtins-runtime.ts`, `registry.ts`, `gateway.ts`, `ai-sdk.ts`,
  `http.ts`, `error-classification.ts`, `ids.ts`,
  `providers.generated.ts`
- `sdk/packages/llms/src/providers/vendors/types.ts`, `anthropic.ts`,
  `community.ts`
- `sdk/packages/llms/scripts/generate-models.ts`
- `sdk/packages/llms/src/tests/provider-vcr.test.ts` and `provider-vcr/`
- `sdk/packages/shared/src/llms/gateway.ts`, `sdk/packages/shared/src/agent.ts`
- `apps/vscode/src/core/api/index.ts`, `apps/vscode/src/sdk/sdk-api-handler.ts`
- Counts: 313 `id:` lines in `providers.generated.ts`, 47 in `builtins.ts`
  (grep counts, may include nested `id` fields).

Roo Code (`RooCodeInc/Roo-Code`, `b867ec9`):

- `src/api/index.ts`, `src/api/transform/stream.ts`
- `src/api/providers/base-provider.ts`, `base-openai-compatible-provider.ts`,
  `sambanova.ts`, `xai.ts`, `index.ts`, `utils/error-handler.ts`,
  `utils/openai-error-handler.ts`, `fetchers/modelCache.ts`
- `packages/types/src/provider-settings.ts`
- `src/core/task/Task.ts` (backoff and rate-limit sections, by grep)
- `src/api/providers/__tests__/` (listing)

## Unverified

- Cline's classic (pre-SDK) `buildApiHandler` and per-provider classes: the
  clone is shallow and the code was removed; only the replacement comments
  were read. The task's "ApiHandler + buildApiHandler switch" description
  fits Roo today and Cline only historically.
- Whether Roo has recorded-cassette tests (not searched).
- Exact credential storage backends in either host.
- Full body of `ai-sdk.ts` stream loop; only the event mapping, finish and
  error parts were read.
- Whether the `ai-sdk-provider-claude-code` and `-codex-cli` packages behave
  as the vendor comments say (third-party, not read).
- The 16-file count for Roo is from grep for one provider name and may
  include incidental mentions (docs, issue templates excluded from the
  count; `src/package.json` and `ProfileValidator.ts` not opened).
- Mermaid diagram not rendered; markdown checks (markdownlint, lychee) not
  run on this file.
