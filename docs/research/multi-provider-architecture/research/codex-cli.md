# OpenAI Codex CLI: how it handles multiple model providers

Research report on the provider architecture of openai/codex, read from
source at commit 83545f3 (shallow clone, `codex-rs/` Rust workspace), for the
Leverage multi-provider design.

All paths below are relative to `codex-rs/` in that clone unless stated.

## Architecture idea

Codex does not abstract over wire protocols. It fixes one wire protocol, the
OpenAI Responses API, and makes the provider a thin, data-driven description
of where to send it and how to authenticate. A provider is a record in
`config.toml` (`[model_providers.<id>]`), deserialized into `ModelProviderInfo`
(base URL, auth source, headers, retry and timeout knobs, capability
overrides). Any vendor that exposes a Responses-compatible endpoint (Azure,
Ollama, LM Studio, OpenRouter-style gateways, Bedrock's Mantle endpoint,
Vertex's OpenAI-compatible endpoint) is "added" by writing a TOML table, with
no code.

Behavior that cannot be data (credential refresh, request signing, model
catalog discovery, error mapping, per-provider capability bounds) sits behind
one runtime trait, `ModelProvider`, with a default implementation
(`ConfiguredModelProvider`) used by every config-defined provider and two
bespoke implementations (`AmazonBedrockModelProvider`, `GcpModelProvider`).
A factory picks the implementation by inspecting the provider's name.

The key strategic fact, verified in source: `wire_api = "chat"` was removed.
`WireApi` has a single variant, `Responses`, and the deserializer rejects
`"chat"` with a migration message. `grep chat/completions` over the `.rs`
files returns nothing. So "how one wire protocol covers many vendors" is
answered by "the vendor must speak Responses, or sit behind a gateway that
translates to it". Codex pushes protocol translation outside the product.

There is no CLI-agent provider concept: Codex is itself the agent loop and
only talks to HTTP model endpoints. Driving other agent CLIs is out of scope.

```mermaid
flowchart LR
  T[config.toml model_providers] --> I[ModelProviderInfo data]
  B[built-ins: openai, ollama, lmstudio, bedrock, gcp] --> I
  I --> F[create_model_provider factory]
  F -->|name match| BD[AmazonBedrockModelProvider]
  F -->|name match| GC[GcpModelProvider]
  F -->|default| CP[ConfiguredModelProvider]
  BD & GC & CP --> TR[trait ModelProvider]
  TR --> AP[api::Provider + AuthProvider]
  AP --> RC[ResponsesClient SSE or WebSocket]
  RC --> RE[ResponseEvent stream]
  RE --> CORE[core ModelClient and agent loop]
```

## Key abstractions

- `ModelProviderInfo` (`model-provider-info/src/lib.rs`): serde and
  JsonSchema record, `deny_unknown_fields`. Fields: `name`, `base_url`,
  `env_key`, `experimental_bearer_token`, `auth` (command-backed token),
  `gateway_oauth`, `aws`, `project_id`/`location`/`credential_file` (GCP),
  `wire_api`, `capabilities`, `query_params`, `http_headers`,
  `env_http_headers`, `request_max_retries`, `stream_max_retries`,
  `stream_idle_timeout_ms`, `requires_openai_auth`, `supports_websockets`,
  `supports_standalone_web_search`, `model_catalog_url`.
- `WireApi` (same file): enum with the single variant `Responses`.
- `ModelProviderCapabilities` (data, `model-provider-info/src/capabilities.rs`)
  and `ProviderCapabilities` (runtime upper bound,
  `model-provider/src/capabilities.rs`): `reasoning_summaries`,
  `image_generation`, `web_search`, `external_web_access`,
  `remote_compaction`. Config may override only a few fields.
- `trait ModelProvider` (`model-provider/src/provider.rs`, about 40 methods,
  most with defaults): `info`, `capabilities`, `auth_manager`, `auth`,
  `api_auth`, `api_provider`, `runtime_base_url`,
  `is_recoverable_auth_error`, `recover_from_unauthorized`, `map_api_error`,
  `normalize_completed_output_item`, `account_state`, `models_manager*`,
  plus per-provider preferred models for review and memory jobs.
- `SharedModelProvider = Arc<dyn ModelProvider>`; `create_model_provider`
  is the factory (`provider.rs`, `create_model_provider_with_runtime`).
- `codex_api::Provider` (`codex-client/src/provider.rs`): the resolved HTTP
  endpoint (name, base URL, query params, headers, `RetryConfig`, stream idle
  timeout) with `url_for_path` and `build_request`.
- `trait AuthProvider` (`codex-api/src/auth.rs`): `add_auth_headers`,
  `apply_auth` (whole-request signing, used for AWS SigV4),
  `refresh_after_unauthorized`. Impls in `model-provider/src/` such as
  `BearerAuthProvider`.
- `ResponsesClient` (`codex-api/src/endpoint/responses.rs`), plus a
  WebSocket client, producing `ResponseStream` of `ResponseEvent`
  (`codex-api/src/common.rs`).
- `ApiError` (`codex-api/src/error.rs`) mapped to `CodexErr` by
  `map_api_error` (`codex-api/src/api_bridge.rs`); the trait lets a provider
  override the mapping.
- `ModelsManager` family (`models-manager` crate, `StaticModelsManager`,
  `OpenAiModelsManager`) and `ModelCatalogFactory`
  (`model-provider/src/catalog_factory.rs`) for model lists.
- Layering of crates: `codex-client` (generic HTTP, retry, SSE) then
  `codex-api` (typed Responses client) then `codex-model-provider` (trait,
  auth) then `codex-core` (`core/src/client.rs`, agent loop). `codex-core`
  holds a `SharedModelProvider` (`core/src/client.rs`, around line 654).

## Adding a provider

Two paths, and they differ sharply.

1. Responses-compatible HTTP endpoint with a static key, header or
   command-fetched token: zero code. One TOML table, for example (shape taken
   from tests `test_deserialize_azure_model_provider_toml` and
   `test_deserialize_example_model_provider_toml` in
   `model-provider-info/src/model_provider_info_tests.rs`):

   ```toml
   [model_providers.azure]
   name = "Azure"
   base_url = "https://xxxxx.openai.azure.com/openai"
   env_key = "AZURE_OPENAI_API_KEY"
   query_params = { api-version = "2025-04-01-preview" }
   ```

   Then `model_provider = "azure"`. Validation runs at deserialization
   (`validate_model_providers` in `config/src/config_toml.rs`): empty name,
   reserved IDs, and conflicting auth fields are rejected. A `name` of
   `azure` or an Azure-looking URL is auto-detected
   (`codex-api/src/provider.rs::is_azure_responses_provider`) and switches on
   remote compaction in `ProviderCapabilities::from_config`.

2. A first-class built-in with its own auth or catalog behavior (Bedrock,
   GCP). Observed touchpoints, all by reading the source: a
   `create_<x>_provider()` constructor, an ID constant and an entry in
   `built_in_model_providers`, a branch in `merge_configured_model_providers`
   and `RESERVED_MODEL_PROVIDER_IDS`, an `is_<x>()` name test, a branch in
   `create_model_provider_with_runtime`, a new module implementing
   `ModelProvider` (`model-provider/src/gcp/mod.rs` is 257 lines;
   `amazon_bedrock/` is 14 files, about 3,200 lines with tests), and
   validation. Roughly 5 existing files edited plus 1 to 14 new ones. This
   is the unclean part: the "is it Bedrock" decision is a string comparison on
   `ModelProviderInfo.name` (`is_amazon_bedrock`, `is_gcp`, `uses_builtin_auth`).

3. Local OSS runtimes (`--oss`, `--local-provider`, `oss_provider`):
   `create_oss_provider` in `model-provider-info/src/lib.rs` builds an
   ordinary `ModelProviderInfo` (id `ollama` or `lmstudio`, base URL
   `http://localhost:<port>/v1`, overridable by `CODEX_OSS_PORT` and
   `CODEX_OSS_BASE_URL`). Readiness (is the server up, pull the model) is a
   separate dispatch by ID in `utils/oss/src/lib.rs`, with helper crates
   `ollama/` and `lmstudio/`. `validate_oss_provider` accepts only those two
   IDs, so adding another local runtime touches a hard-coded list.

A model of anything not Responses-shaped (Anthropic Messages, Gemini native,
Chat Completions) cannot be added at all under this design.

## Catalog/config

- Two sources, merged by `merge_configured_model_providers`
  (`model-provider-info/src/lib.rs`): built-ins compiled into the binary
  (`built_in_model_providers`: openai, amazon-bedrock, amazon-bedrock-runtime,
  gcp, ollama, lmstudio) and user entries in `config.toml` under
  `model_providers`. User entries extend the set; built-ins are not
  overridable except `openai` (only `model_catalog_url`, and only to an
  allowed ChatGPT host), Bedrock (base URL, auth, headers, `aws.*`) and GCP.
  `RESERVED_MODEL_PROVIDER_IDS` lists 6 reserved IDs
  (`config/src/config_toml.rs`).
- Selection: top-level `model_provider` key (`config_toml.rs` line 186) and
  `oss_provider` for `--oss`.
- Model catalog: bundled models (`bundled_models_response`) or a remote
  `/models`-style fetch (`model-provider/src/models_endpoint.rs`) with a disk
  cache; the catalog format is Codex-native, not the public `/v1/models`
  (doc comment on `model_catalog_url`). Config can supply a static catalog.
- A JSON Schema is derived (`schemars`), so config is machine-checked.

## Auth

- Static: `env_key` read from the process environment
  (`ModelProviderInfo::api_key`, error carries `env_key_instructions`),
  `experimental_bearer_token` (discouraged), extra headers and
  `env_http_headers`.
- Command-backed: `auth = { command, ... }` (`ModelProviderAuthInfo`) for
  tokens minted by an external program, no shell, absolute path or bare name.
- AWS SigV4 (`aws` block, whole-request signing via `AuthProvider::apply_auth`),
  GCP application default credentials, gateway OAuth (`gateway_oauth`).
- First-party: ChatGPT login and OpenAI API key through `AuthManager`
  (`requires_openai_auth`), including token refresh and workspace routing
  (`workspace_routing.rs`).
- Conflict rules are validated: `aws` cannot combine with `env_key`, `auth`,
  bearer token or `requires_openai_auth`; `auth` cannot combine with `env_key`
  or bearer (`ModelProviderInfo::validate`).
- 401 recovery is a provider hook: `is_recoverable_auth_error` plus
  `recover_from_unauthorized`, used in `core/src/client.rs` (around lines
  1969 and 2303).

## Errors & limits

- Layered: `TransportError` (HTTP status, timeout, connection, policy) in
  `codex-client`; `ApiError` with about 30 variants in `codex-api/src/error.rs`
  (context window exceeded, quota exceeded, spend limit, rate limit with
  `retry_after`, model not found, content policy, server overloaded, ...);
  `CodexErr` for the product. `map_api_error` carries `retry_after` through.
- Retry policy is per provider data: `request_max_retries` (default 4, cap
  100), `stream_max_retries` (default 5, cap 100), `stream_idle_timeout_ms`
  (default 300000), converted to `RetryConfig` then `RetryPolicy` with
  exponential backoff and jitter (`codex-client/src/retry.rs`). The built
  provider config sets `retry_429: false`, `retry_5xx: true`,
  `retry_transport: true` (`to_api_provider`), so 429 surfaces to the loop
  instead of being blindly retried.
- Rate-limit headers are parsed into `RateLimitSnapshot` events
  (`codex-api/src/rate_limits.rs`, emitted from `sse/responses.rs`).
- Providers may override `map_api_error`, so vendor error shapes are
  normalized per provider, but the error vocabulary is OpenAI-shaped.

## Streaming & tools

- One normalized stream type. SSE bytes are parsed in
  `codex-api/src/sse/responses.rs` (`spawn_response_stream`) into
  `ResponseEvent`: `Created`, `OutputItemAdded`, `OutputItemDone`,
  `OutputTextDelta`, `ToolCallInputDelta`, `ReasoningSummaryDelta`,
  `RateLimits`, `Completed{token_usage,...}` and others
  (`codex-api/src/common.rs`, around line 200). A WebSocket transport yields
  the same events (`supports_websockets` flag).
- Tools are sent as pre-serialized Responses-API JSON
  (`ResponsesApiTools` wraps `Arc<RawValue>`). There is no per-vendor tool
  schema translation, because the vendor is assumed to accept the Responses
  tool format. `provider.normalize_completed_output_item` is the only
  per-provider repair hook (Bedrock uses it to strip empty annotations).
- Provider quirks that survive are expressed as capability bounds
  (`image_generation`, `web_search`, `remote_compaction`) and as
  `include_internal_metadata`, not as separate stream parsers.

## Testing

- Unit tests per config shape, in-crate:
  `model-provider-info/src/model_provider_info_tests.rs` (1,111 lines: TOML
  to struct for Ollama, Azure, example, the removed `chat` error, AWS,
  Bedrock constructors) and `model-provider/src/provider_tests.rs` (950
  lines) plus tests for auth, capabilities, catalog endpoint, workspace
  routing, runtime auth.
- Integration: `core/tests/suite/` (for example `bedrock_multi_agent_tests.rs`,
  `client.rs`) driven by a `wiremock` mock Responses server and SSE fixtures
  in `core/tests/common/responses.rs` (`MockServer`, `ResponseMock`). No real
  provider is called in these tests.
- Helper-crate tests for `utils/oss` default-model dispatch.
- Unverified: whether CI runs any live-provider smoke test (not seen in the
  tree).

## Strengths

- Adding a compatible vendor is a config edit, and the config is
  schema-validated with clear errors and conflict checks.
- Single wire format means one parser, one tool schema, one set of
  normalized events, so the agent loop never branches on vendor.
- Clean layering (transport, typed API client, provider trait, agent loop)
  with a trait that has defaults, so a custom provider overrides only what
  differs.
- Per-provider retry, timeout and header knobs are data, not code.
- Capability upper bounds decouple "what the vendor can do" from "what the
  turn asks for".
- Wiremock-based tests make the whole provider path testable offline.

## Weaknesses

- Single protocol bet: anything not Responses-compatible (Anthropic Messages,
  Gemini native, plain Chat Completions) is unsupported. Chat support was
  deliberately deleted, which strands the many Chat-only vendors unless a
  gateway translates.
- Provider identity is a string match on `name` (`is_openai`, `is_gcp`,
  `is_amazon_bedrock`, `uses_builtin_auth`), and `ModelProviderInfo` carries
  AWS and GCP specific fields for every provider, so vendor concerns leak
  into the shared record. The trait has about 40 methods and the OpenAI
  ChatGPT-login concerns (`requires_openai_auth`, workspace routing,
  attestation, FedRAMP) are woven into the default implementation.
- Built-in providers are mostly not overridable, forcing rename-to-customize.
- OSS runtime support is a hard-coded two-entry list with per-ID dispatch.
- No notion of driving external agent CLIs; no per-provider usage or limit
  detection beyond OpenAI-style rate-limit headers.
- Error vocabulary is OpenAI-centric (cyber policy, bio policy, ChatGPT plan
  types in `ApiError`).

## Lessons for Leverage

- Adopt the data-first provider record: for the API side, a declarative
  entry (id, base URL, auth source, headers, retry and timeout knobs,
  capability flags) validated by a schema removes code for the long tail
  (OpenRouter, xAI, any OpenAI-compatible endpoint). Leverage's
  `credential_providers` registry (`api/contract/registry.json`) is already
  the natural home for that data.
- Keep a trait with defaults for behavior that cannot be data (auth refresh,
  request signing, error mapping, catalog), and a factory that dispatches on
  an explicit kind field. Do not copy the name-string dispatch.
- Normalize at one boundary: define Leverage's own event stream (text delta,
  tool call, usage, limit, completed) and make every provider, CLI or API,
  produce it. Codex gets this for free by fixing Responses; Leverage cannot,
  because CLI drivers emit different native formats, so the normalized event
  type must be Leverage's, not a vendor's.
- Treat the wire protocol as a second axis. Codex proves one protocol per
  agent loop is simple, but Leverage's scope includes Anthropic, Gemini and
  OpenAI-compatible APIs plus CLIs, so it needs a small set of wire adapters
  (for example responses, chat-completions, anthropic-messages) selected by a
  `wire` field, with the Codex-style config record on top.
- Capability bounds (what a provider can do) should be declared per provider
  and intersected with what a task needs, instead of branching on vendor.
- Put retry, backoff and idle timeout in provider data, and surface 429 to
  the orchestration layer rather than retrying blindly; this matches
  Leverage's existing hand-off to the next eligible account.
- Test with a local mock server and recorded fixtures per wire protocol, plus
  one contract test every provider must pass, which parallels Leverage's
  stand-in tools under `mac/Tests/StandIns/`.
- Avoid the leak: keep vendor-specific config in a per-kind sub-table, not in
  the shared record.

## Evidence

Read in the clone of <https://github.com/openai/codex> at commit
83545f351497540aa2ca4dffecdbc204fc8c0eb6 (shallow, depth 1). Paths relative
to `codex-rs/`:

- `model-provider-info/src/lib.rs` (WireApi, ModelProviderInfo,
  `built_in_model_providers`, `merge_configured_model_providers`,
  `create_oss_provider`, retry defaults, validation)
- `model-provider-info/src/capabilities.rs`
- `model-provider-info/src/model_provider_info_tests.rs`
- `model-provider/src/lib.rs`, `provider.rs` (trait, factory,
  `ConfiguredModelProvider`), `capabilities.rs`, `catalog_factory.rs`,
  `gcp/mod.rs`, `amazon_bedrock/mod.rs`, `models_endpoint.rs`
- `codex-client/src/provider.rs`, `retry.rs`, `lib.rs`
- `codex-api/src/lib.rs`, `auth.rs`, `common.rs` (ResponseEvent,
  ResponsesApiTools), `error.rs`, `api_bridge.rs`, `provider.rs`,
  `rate_limits.rs`, `sse/responses.rs`, `README.md`
- `config/src/config_toml.rs` (model_provider, model_providers,
  RESERVED_MODEL_PROVIDER_IDS, validation, `validate_oss_provider`)
- `core/src/client.rs` (SharedModelProvider use, auth recovery, error map)
- `utils/oss/src/lib.rs`, `ollama/src/lib.rs`, `lmstudio/`
- `core/tests/common/responses.rs`, `core/tests/suite/`
- `../docs/config.md` (defers to external docs)

Unverified:

- Git history of when `wire_api = "chat"` was removed (shallow clone); only
  the removal message and its discussion link (github.com/openai/codex
  discussions/7782) appear in code.
- The exact count of files a maintainer touches for a new built-in provider
  (estimated from the Bedrock and GCP code, not from a commit).
- Whether live-provider smoke tests exist in CI.
- Behavior of the external published config docs (not fetched).
- Whether OpenRouter or similar gateways work end to end with current
  Responses requirements; only the compatibility intent is stated in code
  comments ("Other compatible providers can be added through
  `model_providers`").
