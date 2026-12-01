# Continue: how it handles many LLM providers

Purpose: a source-verified study of Continue's multi-provider architecture
(`continuedev/continue`, shallow clone at commit `5522c6f`), written as input
to Leverage's provider-abstraction decision. Paths are relative to that repo.

## Architecture idea

Continue has two stacked provider layers, both keyed by a provider-name string.

1. **Class-per-provider in `core/`.** An abstract `BaseLLM` implements the
   `ILLM` interface (`core/llm/index.ts:90`, `core/index.d.ts:98`). Each
   provider is a subclass with `static providerName` and
   `static defaultOptions` (`core/llm/llms/xAI.ts`). A hand-written array,
   `LLMClasses` (`core/llm/llms/index.ts:73`, about 60 entries), is the
   registry. `llmFromDescription` and `llmFromProviderAndOptions` look the
   class up with `LLMClasses.find(c => c.providerName === name)` and
   `new cls(options)` (`index.ts:137`, `:190`).
2. **Wire-protocol adapters in `packages/openai-adapters`.** `BaseLlmApi`
   (`packages/openai-adapters/src/apis/base.ts`) is an OpenAI-shaped
   interface (chat, stream, completion, FIM, embed, rerank, list). A big
   `switch (config.provider)` in `constructLlmApi`
   (`packages/openai-adapters/src/index.ts:70`) returns an adapter. Most
   providers are a one-line `openAICompatible(<default base URL>, config)`
   (about 25 cases); the others (Anthropic, Gemini, Bedrock, VertexAI, Azure,
   Cohere, OpenRouter...) have their own `apis/*.ts` that translate to and
   from the OpenAI chat shape.

`BaseLLM` constructs the adapter itself (`createOpenAiAdapter`,
`core/llm/index.ts:313`) and routes each request type through it when the
subclass lists that type in `useOpenAIAdapterFor`
(`index.ts:580`, `OpenAI.ts:208`). Otherwise it calls the subclass's own
`_streamChat` / `_streamComplete` / `_embed` hooks (`index.ts:1404-1444`).
So the system is mid-migration from "each class speaks its own wire protocol"
to "one OpenAI-shaped internal protocol plus adapters". Both paths are live.

Continue runs no CLI-tool agents as providers. Every provider is an HTTP API
or a local model server (Ollama, llama.cpp, LM Studio, vLLM). No provider
class spawns a process (grep of `core/llm/llms/index.ts` finds no claude-code
or codex entry).

```mermaid
flowchart LR
  YAML[config.yaml model\nprovider: xAI] --> M[core/config/yaml/models.ts\nmodelConfigToBaseLLM]
  M --> REG[LLMClasses array\nfind by providerName]
  REG --> CLS[Subclass of BaseLLM\nstatic providerName, defaultOptions]
  CLS -->|ctor| ADP[constructLlmApi switch\npackages/openai-adapters]
  ADP --> A1[OpenAIApi + base URL\nxAI, Groq, Mistral...]
  ADP --> A2[Own adapter\nAnthropic, Gemini, Bedrock]
  CLS -->|not in useOpenAIAdapterFor| HOOK[_streamChat / _streamComplete\nown wire code]
  A1 --> HTTP[HTTP / SSE]
  A2 --> HTTP
  HOOK --> HTTP
```

## Key abstractions

| Name | Responsibility | Source |
| --- | --- | --- |
| `ILLM` | Public provider contract: complete, streamComplete, streamFim, streamChat, chat, embed, rerank, countTokens, supports* flags | `core/index.d.ts:98` |
| `BaseLLM` | Abstract base: option defaults, logging, retries, template handling, request routing, error parsing | `core/llm/index.ts:90` |
| `LLMClasses` | Hand-maintained provider registry (class list) | `core/llm/llms/index.ts:73` |
| `llmFromDescription` | Factory from legacy JSON description | `core/llm/llms/index.ts:137` |
| `modelConfigToBaseLLM` | Factory from `config.yaml` model | `core/config/yaml/models.ts:~44` |
| `BaseLlmApi` | OpenAI-shaped wire interface that adapters implement | `packages/openai-adapters/src/apis/base.ts` |
| `constructLlmApi` | Adapter factory (switch on provider string) | `packages/openai-adapters/src/index.ts:70` |
| `openAICompatible()` | Helper: OpenAI adapter with a per-provider default base URL | `packages/openai-adapters/src/index.ts:34` |
| `LLMOptions` | Constructor options (apiKey, apiBase, requestOptions, capabilities...) | `core/index.d.ts:646` |
| `ModelConfig` schema | Zod schema of a `config.yaml` model (`provider` is a free `z.string()`) | `packages/config-yaml/src/schemas/models.ts:203` |
| `llm-info` | Model metadata: context length, recommended roles, name regex | `packages/llm-info/src/providers/*.ts` |
| `PROVIDER_TOOL_SUPPORT` | Per-provider function mapping model name to "supports tools" | `core/llm/toolSupport.ts:3` |
| `LLMError` | Error class that carries the `ILLM` | `core/llm/index.ts:71` |

## Adding a provider

CONTRIBUTING.md "Adding an LLM Provider" (line 240) lists four steps:

1. New `core/llm/llms/<Name>.ts`, a class extending `BaseLLM`.
2. Add it to `LLMClasses` in `core/llm/llms/index.ts`.
3. If it supports images, add to `PROVIDER_SUPPORTS_IMAGES` in
   `core/llm/autodetect.ts` (stated in the doc; not re-checked in code).
4. A docs page under `docs/customize/model-providers/more`.

Observed reality is a little wider:

- **OpenAI-compatible provider** (the common case): `xAI.ts` is 16 lines
  (`providerName`, `defaultOptions.apiBase`, `supportsCompletions`). Add the
  `LLMClasses` import and entry, and one `case` with the base URL in
  `constructLlmApi`. Roughly 3 code files plus docs, about 5 with docs and a
  GUI entry. Optional: `llm-info/providers/<x>.ts`, `toolSupport.ts` entry,
  `gui/.../AddNewModel/configs/providers.ts`.
- **Custom wire protocol**: a class overriding `_streamChat`, or a new
  `apis/<X>.ts` implementing all of `BaseLlmApi` (about 10 methods, many
  stubbed), plus its Zod config entry in `types.ts` and the switch case.
  About 5 to 7 files.

There is no config-only path for a new built-in provider: the class list and
the switch are both compiled in. Users can reach any OpenAI-compatible
endpoint at runtime by using `provider: openai` with a custom `apiBase`.
There is also a `CustomLLM.ts` provider (not read in depth).

## Catalog/config

- User config is `config.yaml` (`packages/config-yaml`). A model entry has
  `provider`, `model`, `apiKey`, `apiBase`, `roles` (chat, autocomplete,
  embed, rerank, edit, apply, summarize, subagent), `capabilities`
  (`tool_use`, `image_input`, `next_edit`), `requestOptions`,
  `defaultCompletionOptions` (`schemas/models.ts:15-60`).
- `provider` is an unconstrained string; an unknown one makes
  `getModelClass` return `undefined` and the model is silently skipped
  (`core/config/yaml/models.ts:44-60`).
- Model metadata is a separate package, `packages/llm-info`, with one file
  per provider holding `{model, contextLength, regex, recommendedFor}`.
  It covers only 16 providers, not all ~60 classes.
- Capability detection is code, not data: `PROVIDER_TOOL_SUPPORT` is a
  map of per-provider regex functions (`core/llm/toolSupport.ts`);
  `config.yaml` `capabilities` overrides it.
- GUI "Add model" catalogs live in `gui/src/pages/AddNewModel/configs/`
  (per CONTRIBUTING.md:264; not read).

## Auth

API key only. `apiKey` is a constructor option read from `config.yaml`
(secrets resolved by the config loader/hub; the loader was not traced).
Adapters send it as a header: the OpenAI SDK uses `Authorization: Bearer`;
Anthropic adds `x-api-key` (`apis/Anthropic.ts` and `AnthropicUtils.ts`).
Cloud providers take extra fields on `LLMOptions` (`region`, `projectId`,
`profile`, `accessKeyId`, `secretAccessKey`, `core/llm/index.ts:285-289`).
Providers do not have a pluggable auth strategy and there is no OAuth or
CLI-login concept. `getConfigurationStatus()` exists on `BaseLLM` (`:309`)
for validity checks. Proxy, TLS and header overrides are in
`requestOptions` (`config-yaml` schema, line 15-25).

## Errors & limits

- `BaseLLM.fetch` wraps `customFetch` in `withExponentialBackoff(..., 5, 0.5)`
  (`core/llm/index.ts:524`). `core/util/withExponentialBackoff.ts` retries on
  HTTP 429, a body matching `"code": 429`, and messages containing
  "overloaded" or "malformed json". It honors `Retry-After`. Everything else
  is rethrown. Retry is by string matching on the message.
- `parseError` (`index.ts:407`) turns HTTP failures into `LLMError`, with
  special-cased text for Ollama 404s and missing `/v1` in the base URL. Some
  provider hints live in the base class (Ollama, Lemonade), a leak of
  provider knowledge into the shared layer.
- `LLMError` carries a message and the `ILLM`; there is no typed taxonomy
  (rate limit vs auth vs context overflow vs sign-out).
- The embed path has its own backoff (`index.ts:1358`). The chat path through
  adapters uses the adapter's SDK. A per-provider retry or quota budget was
  not found.

## Streaming & tools

- Internal canonical form: the OpenAI chat-completion shape. Adapters
  produce `ChatCompletionChunk`; `fromChatCompletionChunk`
  (`core/llm/openaiTypeConverters.ts`) converts to Continue's `ChatMessage`
  (including `toolCalls`, a `thinking` message with `reasoning_content`,
  `reasoning` and `reasoning_details`). `toChatBody` converts back.
- Provider quirks surface as protected boolean flags on subclasses:
  `supportsReasoningField`, `supportsReasoningDetailsField`,
  `supportsReasoningContentField` (`index.ts:93-95`; set in `Deepseek.ts`,
  `OpenRouter.ts`), and as request-body mutation hooks
  (`extraBodyProperties`, `modifyChatBody`, `addGeminiThoughtSignatures` in
  `OpenRouter.ts`).
- Anthropic and Gemini translate their native streams to OpenAI chunks inside
  `packages/openai-adapters/src/apis/Anthropic.ts` and `Gemini.ts`. An
  optional Vercel AI SDK path (`apis/AiSdk.ts`, enabled by env
  `CONTINUE_USE_AI_SDK`, only for openai and anthropic) sits behind the same
  interface.
- Continue owns the tool-call loop at a higher layer; the provider layer only
  normalizes messages. Tool JSON schemas pass through in OpenAI form.

## Testing

- `packages/openai-adapters/src/test/main.test.ts` runs one shared suite
  (`testChat`, `testEmbed`, `testFim`, `testRerank` from `test/util.ts`) over
  a table of provider configs (36 `provider:` entries). It is live: it needs
  real API keys (`dotenv`), so it is not hermetic.
- Mocked unit tests exist per adapter (`Anthropic.test.ts`,
  `Gemini.test.ts`, `ClawRouter.test.ts`, `OpenRouter.test.ts`,
  `test/anthropic-adapter.vitest.ts`) and in `core/llm/llms/*.vitest.ts`.
- `core/llm/llms/llmTestHarness.ts` mocks `fetch` and asserts the request
  URL, headers and body per provider, and plays canned SSE streams.
- A `MockApi` adapter and `Mock.ts` / `Test.ts` LLM classes exist for tests.

## Strengths

- Adding an OpenAI-compatible provider is tiny (16-line class plus one switch
  case) and the shared `BaseLLM` gives logging, retry and templating for free.
- One canonical internal wire shape (OpenAI chat) means the rest of the app
  never sees provider differences.
- Parameterized live conformance suite across providers catches protocol
  drift.
- Free-string `provider` plus `apiBase` lets users reach any compatible
  endpoint with no code change.
- Capability overrides in config (`capabilities`, `roles`) beat code-based
  detection.

## Weaknesses

- Two registries to keep in sync (`LLMClasses` and the `constructLlmApi`
  switch) and a third for model metadata, a fourth for tool support, a fifth
  for GUI catalog. No single source of truth; a provider name typo silently
  drops the model.
- `BaseLLM` is a 1500-line god class (templates, logging, tokens, retry,
  FIM, embedding, rerank); `supportsCompletions()` hard-codes provider names
  and URLs in the base (`index.ts:121-140`).
- Provider semantics leak via string checks (`apiBase.includes("api.groq.com")`,
  model-name `includes("claude")`).
- Two code paths per provider (own `_streamChat` vs the adapter), chosen by a
  per-class string array; the migration is incomplete.
- `BaseLlmApi` forces every adapter to implement FIM, rerank, embed and
  completion even when meaningless; adapters must be OpenAI-shaped, which
  loses provider-native features (thinking signatures, caching) or bolts them
  on as extra fields.
- Error handling is string-matching; no typed limit/auth/sign-out signal.
- Cannot run agent CLIs at all, and has no subscription-login or process
  lifecycle concepts.

## Lessons for Leverage

- Keep the separation of "what a provider is" (identity, defaults) from "how
  the wire works" (adapter). Continue's `openAICompatible(baseURL)` one-liner
  is the right ergonomics for API providers: for Leverage this suggests a
  data-driven descriptor (id, base URL, auth kind, protocol family) rather
  than a class plus a switch case.
- Avoid its failure mode of several parallel registries. Leverage already has
  `api/contract/registry.json`; a provider's identity and kind should live
  there once, with Swift generated from it (as the contract generator
  already does), instead of lists in code.
- Do not copy the god base class. Put retry, limit classification and
  logging in a small shared layer, and make provider-specific error
  knowledge a per-provider hook that returns a typed outcome (rate limit,
  signed out, other), which is what Leverage's detectors already need.
- Normalizing on one internal message and stream-event shape is the
  right call; choose Leverage's own event type instead of adopting the OpenAI
  shape, because CLI providers do not emit it.
- Continue gives no model for CLI agents, so Leverage's `ToolDriver` side has
  no precedent here. The API half of a unified abstraction could borrow the
  descriptor plus family-adapter design.
- Per-provider conformance tests over one shared suite, with mock-fetch
  request assertions and canned SSE replies, map well onto Leverage's
  stand-in tools and reply fixtures.

## Evidence

Read in the clone (commit `5522c6f44ca0ac3528b37244818fbfa39b5af470`):

- `core/llm/index.ts` (BaseLLM, retry, error, adapter routing)
- `core/llm/llms/index.ts`, `llm.ts`, `OpenAI.ts`, `xAI.ts`, `Deepseek.ts`,
  `OpenRouter.ts`, `llmTestHarness.ts`
- `core/index.d.ts` (ILLM, LLMOptions)
- `core/config/yaml/models.ts`
- `core/llm/toolSupport.ts`, `core/llm/openaiTypeConverters.ts` (grep)
- `core/util/withExponentialBackoff.ts`
- `packages/openai-adapters/src/index.ts`, `src/apis/base.ts`,
  `src/apis/OpenAI.ts` (head), `src/test/main.test.ts` (head)
- `packages/config-yaml/src/schemas/models.ts`
- `packages/llm-info/src/providers/xAI.ts`
- `CONTRIBUTING.md` (lines 240-285)

Unverified: the contents of `autodetect.ts` `PROVIDER_SUPPORTS_IMAGES`;
how secrets for `apiKey` are resolved (hub or env, loader not traced);
whether the live adapter tests run in Continue's CI; the full body of
`Anthropic.ts`, `Gemini.ts` and `CustomLLM.ts`; the GUI catalog files;
the exact file count for a real past provider PR.
