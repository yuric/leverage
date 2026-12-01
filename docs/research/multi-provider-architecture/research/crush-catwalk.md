# Crush and Catwalk: provider architecture research

This report records how Crush (charmbracelet/crush) and Catwalk
(charmbracelet/catwalk) handle many LLM providers, read from source, to inform
Leverage's provider abstraction.

Sources: shallow clones at crush `9bf5585`, catwalk `0bbd68e`, plus
charmbracelet/fantasy (the client library Crush uses, cloned at its default
branch tip; commit not recorded). Paths below are relative to each repo. Only
grep, sed and cat were used; nothing was built or run.

## Architecture idea

Crush splits "which providers and models exist" from "how to talk to one".

1. **Catalog service (Catwalk).** A Go module and small HTTP server that
   serves a JSON list of providers and models (`GET /v3/providers`, ETag
   revalidation; `main.go`, `pkg/catwalk/client.go`). Each provider is one JSON
   file embedded in the binary (`internal/providers/configs/*.json`,
   `internal/providers/providers.go`). A provider declares its endpoint, its
   API key as an env-var template (`"api_key": "$XAI_API_KEY"`), a wire type,
   default models, and per-model pricing, context window, reasoning levels and
   capabilities.
2. **Wire types, not provider classes.** `catwalk.Type` has three values:
   `completions` (OpenAI Chat Completions), `responses` (OpenAI Responses),
   `messages` (Anthropic Messages) (`pkg/catwalk/provider.go`). A model may
   override the provider's type (`Model.EffectiveType`). Most providers are
   data: a base URL plus one of three wire types.
3. **Client library (Fantasy).** A separate Go library defines the
   `Provider` and `LanguageModel` interfaces and ships adapters for
   anthropic, openai, openaicompat, openrouter, vercel, google, azure,
   bedrock and kronk (`fantasy/providers/`).
4. **Thin glue in Crush.** `internal/agent/coordinator.go` `buildProvider`
   maps a resolved config entry to a Fantasy provider with a `switch` on
   provider ID (for bespoke SDKs and quirks) and then on wire type (the
   default path). Users add custom providers in config with `base_url`, `type`
   and `models`; those flow through the same switch.
5. **Agent loop is Crush's, over the API.** Crush owns the loop, tools and
   sessions. It does not drive third-party agent CLIs (no such code found).

```mermaid
flowchart LR
  subgraph Catwalk
    J[configs/*.json embedded] --> S[HTTP /v3/providers + ETag]
    G[cmd/provider generators] -.updates.-> J
  end
  S --> C[Crush syncer: cache + embedded fallback]
  U[user crush.json custom providers] --> M[Config merge]
  C --> M
  M --> B[coordinator.buildProvider switch: ID then wire type]
  B --> F[Fantasy Provider / LanguageModel]
  F --> A[anthropic] & O[openai] & X[openaicompat] & R[openrouter, google, bedrock, azure, vercel]
  F --> L[Crush agent loop + tools]
```

## Key abstractions

| Name | Where | Responsibility |
| --- | --- | --- |
| `catwalk.Provider` | catwalk `pkg/catwalk/provider.go` | Catalog entry: id, endpoint, key template, type, models, headers, request encoding |
| `catwalk.Type` | same | Wire format enum: completions, responses, messages |
| `catwalk.Model` | same | Pricing per 1M tokens, context window, `Reasoning` (always/never/toggleable plus effort levels), `Capabilities` (vision, audio) |
| `providers.providerRegistry` | catwalk `internal/providers/providers.go` | Ordered slice of loader funcs over `go:embed` JSON |
| `catwalk.Client` | catwalk `pkg/catwalk/client.go` | Fetch catalog with ETag; `ErrNotModified` |
| `syncer[T]` | crush `internal/config/syncer.go` | Cache plus embedded fallback plus background revalidation of the catalog |
| `config.ProviderConfig` | crush `internal/config/config.go` | Resolved provider: `base_url`, `type`, `api_key`, OAuth token, `extra_headers`, `extra_body`, `provider_options`, `discover_models`, models |
| `discover` enrichers | crush `internal/discover/` | Local OpenAI-compatible servers (ollama, lmstudio, llamacpp, litellm, omlx) list models via their API |
| `fantasy.Provider` | fantasy `provider.go` | `Name()` and `LanguageModel(ctx, modelID)` |
| `fantasy.LanguageModel` | fantasy `model.go` | `Generate`, `Stream`, `GenerateObject`, `StreamObject`, `Provider()`, `Model()` |
| `fantasy.StreamPart` | fantasy `model.go` | Normalized event: text, reasoning, tool input, tool call, tool result, source, finish, usage, error |
| `fantasy.ProviderError` | fantasy `errors.go` | Normalized failure: status, headers, body, context-too-large, auth, transient flags |
| `RegisterProviderType` | fantasy `provider_registry.go` | Registry of typed provider-options for JSON round-trip |

## Adding a provider

Three cases, read from source:

- **OpenAI-compatible or Anthropic-compatible endpoint, already in the catalog
  model (the common case).** Catwalk: add one JSON file under
  `internal/providers/configs/`, one `go:embed` var plus loader and a registry
  entry in `internal/providers/providers.go`, one `InferenceProvider` constant
  in `pkg/catwalk/provider.go`. The tests `TestKnownProvidersMatchesRegistry`
  and `TestValidDefaultModels` (`internal/providers/providers_test.go`)
  enforce that these agree. Optionally add `cmd/<name>/main.go` to regenerate
  the JSON from the vendor's models API (about 20 such generators exist;
  `CRUSH.md` says to add each to `.github/workflows/update.yml`). Roughly 3
  files edited, plus 2 optional. Crush needs no change: it falls to the default
  wire-type branch.
- **Local or private server, user only.** Zero code: a `providers` entry in
  `crush.json` with `base_url`, `type`, `api_key` and `models`. Unsupported
  `type` values are skipped with a warning (`internal/config/load.go`, near
  line 617).
- **Provider with quirks or a bespoke SDK** (Bedrock, Azure, Vertex,
  OpenRouter, Vercel, Copilot, OpenCode gateways, ZAI). Fantasy: a new package
  under `providers/` plus a providertests file. Crush: add cases in both
  `servingProvider` and `buildProvider` in `internal/agent/coordinator.go`,
  and a `buildXProvider` helper. That file is about 2,450 lines and already
  holds many `case string(catwalk.InferenceProvider...)` branches.

## Catalog/config

- Catalog entries are JSON with env-var templates for keys; the model list may
  be refreshed by per-vendor generators calling the vendor's models endpoint.
- Crush fetches `GET {CATWALK_URL}/v3/providers` with an ETag, caches the raw
  body, falls back to the embedded copy, and can auto-update or be pinned
  (`CRUSH_DISABLE_PROVIDER_AUTO_UPDATE`) (`internal/config/provider.go`,
  `syncer.go`, `catwalk.go`).
- Catwalk keeps a legacy `/v2` endpoint and `internal/v2compat`; Crush has
  `NormalizeProviderType` to map old type names (`internal/config/load.go`).
  This is visible evidence of the cost of evolving a catalog schema.
- Custom providers live in user config and merge over catalog entries;
  `discover_models` can fill models from `/v1/models`
  (`ProviderConfig.AutoDiscoverModels`).
- `ProviderConfig.ExtraBody` and `ExtraHeaders` are escape hatches for vendor
  extensions.

## Auth

- API key as a string template resolved at use time
  (`c.cfg.Resolve(providerCfg.APIKey)`, `coordinator.go` `buildProvider`);
  headers also support shell-style expansion (`ProviderConfig` comments).
- OAuth token field on `ProviderConfig` for subscription logins (ChatGPT/Codex
  backend path in `buildProvider`; Copilot and Hyper have dedicated files:
  `internal/config/copilot.go`, `hyper.go`).
- Cloud credentials for Bedrock, Vertex, Azure and an `aws_auth_refresh` shell
  hook (`internal/agent/aws_sso_refresh.go`).
- Fantasy exposes `OnAuthRefresh` in `RetryOptions` so a failed auth call can
  trigger a credential refresh and one retry (`fantasy/retry.go`).

## Errors & limits

- `fantasy.ProviderError` carries status, response headers and body.
  `IsRetryable()` covers 408, 409, 429 and 5xx, and a `TransientError` flag for
  errors that arrive inside a 200 SSE stream (`fantasy/errors.go`).
- `RetryWithExponentialBackoffRespectingRetryHeaders` honors `retry-after-ms`
  and `retry-after` when under 60 seconds (`fantasy/retry.go`).
- Context-too-large is a first-class field (`ContextTooLargeErr`, used and max
  tokens).
- Crush adds its own layers: refusal retry, loop detection, usage fallback and
  credits (`internal/agent/refusal_retry.go`, `loop_detection.go`,
  `usage_fallback.go`, `hyper_credits.go`).
- Limits here are HTTP-level only. There is no notion of a subscription
  "limit reached, switch account" handoff like Leverage's. Not verified in
  depth: how Crush surfaces quota exhaustion to users beyond these errors.

## Streaming & tools

- `Stream` returns an `iter.Seq[StreamPart]`. Every adapter converts its
  vendor's SSE shape into the same part types (text, reasoning, tool input
  start/delta/end, tool call, finish with usage).
- Tools are a Fantasy `AgentTool` interface; Crush's tools and MCP tools
  implement it, so the loop is provider-independent.
- Provider-specific knobs ride in typed `ProviderOptions` maps keyed by
  provider name, round-tripped through the registry. Fantasy `openaicompat`
  is a thin wrapper over the `openai` package with hooks
  (`providers/openaicompat/openaicompat.go`), so one OpenAI implementation
  serves all compatible vendors.
- Per-vendor hooks handle quirks (for example `language_model_hooks.go` in
  openaicompat and openrouter).

## Testing

- Catwalk: table tests over every embedded provider (default models exist,
  the constant list matches the registry, valid request encoding and session
  header) (`internal/providers/providers_test.go`).
- Fantasy: `providertests/` runs a shared scenario set per provider using
  `charm.land/x/vcr` recorded HTTP cassettes (`providertests/testdata`), plus
  per-package replay, header and abnormal-finish tests.
- Crush: agent tests with recorded cassettes
  (`internal/agent/testdata/TestCoderAgent`) and many config tests.
- The cassette approach needs no real credentials in CI. Re-recording needs
  them.

## Strengths

- Adding most API vendors is data, not code, because wire type is the unit of
  variation, not the vendor.
- The catalog (pricing, context window, reasoning, capabilities) is separate
  from transport and updates without a client release (ETag, cache, embedded
  fallback).
- User-defined providers need no code.
- One normalized stream and error model keeps the agent loop independent of
  providers; consistency is enforced by shared recorded scenarios.
- Generators keep model lists fresh from vendor APIs.

## Weaknesses

- Quirks leak into the app: `buildProvider` and `servingProvider` in a
  roughly 2,450-line `coordinator.go` branch on provider ID in several places
  (about 20 ID cases in `buildProvider`/`servingProvider` plus more in the
  OpenAI-compat path). The "one JSON file" story holds only for well-behaved
  vendors.
- Adding a provider touches three places in Catwalk (JSON, embed/registry,
  constant) that tests have to keep in sync.
- Only API providers. There is no CLI-agent or subscription-login provider
  kind, no external-process driver, no detection of limit or sign-out from
  tool output. That part of Leverage has no counterpart here.
- Schema evolution is costly (v2 to v3 endpoint, legacy type names, a
  compat package).
- Provider options are stringly typed maps, validated per provider.
- Go-specific compile-time embedding; Leverage's split (Swift app, Ruby API
  registry) would need an equivalent data format and generator.

## Lessons for Leverage

1. **Separate catalog from driver.** Leverage already has
   `api/contract/registry.json` and a model catalog. Extend that data with a
   transport kind and per-model capability, pricing and context fields so a
   new API provider is a data entry.
2. **Make the variation axis the wire protocol.** Three adapters (OpenAI
   chat, OpenAI responses, Anthropic messages) would cover OpenRouter, xAI,
   Gemini's compatible endpoint, Anthropic and OpenAI. Reuse one
   OpenAI-compatible adapter with hooks, as Fantasy does.
3. **Keep CLI tools as a second adapter kind behind the same provider
   interface.** Crush offers nothing here, so Leverage's `ToolDriver`
   family and detectors stay and must be unified by Leverage's own design.
4. **Do not let provider-ID switches accumulate in the loop owner.** Prefer a
   hook or capability object per provider, registered once, over a central
   `switch`. This is the main thing Crush does poorly.
5. **Normalize events and errors at the boundary.** A single stream-part type
   and a single error type with retry classification and "auth", "context
   too large", "transient" flags matches Leverage's need to detect limits and
   sign-out uniformly.
6. **Test with recorded transcripts per adapter**, which matches Leverage's
   existing stand-in tools and reply files, and add a table test that every
   catalog entry is consistent (defaults exist, key variable named, type
   known).
7. **Version the catalog schema from day one** and keep generators per vendor
   optional.

## Unverified

- Fantasy was read at its default branch tip; its commit and its tagged
  version matching Crush's `v0.48.3` pin were not checked.
- Whether Catwalk's hosted service (as opposed to this repo's server) is
  what shipped Crush builds default to; `defaultCatwalkURL` was not read.
- Exact per-vendor quirk coverage in each Fantasy adapter beyond the files
  named; only openaicompat, errors and retry were read closely.
- Quota-exhaustion behavior in the Crush UI.
- The "about 20 generators" count is `ls cmd | wc -l` (20, including
  `format`); "43 configs" is `ls configs | wc -l`.

## Evidence

- catwalk `pkg/catwalk/provider.go`, `client.go`
- catwalk `internal/providers/providers.go`, `providers_test.go`,
  `configs/xai.json`, `configs/openrouter.json`
- catwalk `main.go`, `cmd/xai/main.go`, `CRUSH.md`
- crush `internal/agent/coordinator.go` (`servingProvider`, `buildProvider`,
  `build*Provider`)
- crush `internal/config/config.go`, `provider.go`, `syncer.go`, `catwalk.go`,
  `load.go`
- crush `internal/discover/enricher.go`
- fantasy `provider.go`, `model.go`, `errors.go`, `retry.go`,
  `provider_registry.go`, `providers/openaicompat/openaicompat.go`,
  `providertests/`
- Repos: <https://github.com/charmbracelet/crush>,
  <https://github.com/charmbracelet/catwalk>,
  <https://github.com/charmbracelet/fantasy>
