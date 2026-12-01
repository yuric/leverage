# LiteLLM provider architecture

Research on how BerriAI/litellm (commit `ef35f129`, shallow clone, read with
grep/sed only) handles many LLM and agent providers, and what Leverage can
take from it. All paths are relative to the repo root of that clone.

## Architecture idea

LiteLLM treats the OpenAI chat-completions shape as the canonical wire
format. Callers (the SDK's `litellm.completion`, `litellm/main.py`, or the
proxy gateway in `litellm/proxy/`) always speak OpenAI. Each provider is a
"transformation config": a class that only translates (request out, response
in, error in, stream chunk in) and never performs I/O. One shared HTTP
executor, `BaseLLMHTTPHandler` in `litellm/llms/custom_httpx/llm_http_handler.py`,
looks the config up, calls its transforms, and does the network call. This
is a "canonical model plus per-provider translator (adapter)" design with a
strategy lookup, a data catalog (`model_prices_and_context_window.json`), and
a separate Router for load balancing, retries and fallbacks.

Three registration tiers exist:

1. Data only. OpenAI-compatible providers are entries in
   `litellm/llms/openai_like/providers.json` (46 entries at this commit:
   `base_url`, `api_key_env`, optional `param_mappings`, `constraints`,
   `special_handling`). `create_config_class` in
   `litellm/llms/openai_like/dynamic_config.py` builds a config class at
   runtime. `ProviderConfigManager.get_provider_chat_config`
   (`litellm/utils.py:10787`) tries the Python map first, then falls back to
   the JSON registry.
2. One subclass. A provider with quirks subclasses `OpenAIGPTConfig` (for
   example `OpenrouterConfig` in `litellm/llms/openrouter/chat/transformation.py`
   and the xAI config in `litellm/llms/xai/chat/transformation.py`) and
   overrides a few methods.
3. Full custom config. Non-OpenAI wire formats (Anthropic, Bedrock, Vertex)
   subclass `BaseConfig` directly and implement every abstract method.

A newer, parallel abstraction covers agent runtimes (CLI tools). It lives in
`litellm/llms/base_llm/harness/transformation.py` and is documented below
because it matches Leverage's CLI-tool providers.

```mermaid
flowchart LR
  C[Caller: SDK or proxy] --> M[main.completion]
  M --> G[get_llm_provider]
  G --> PCM[ProviderConfigManager]
  PCM -->|Python map| PC[BaseConfig subclass]
  PCM -->|fallback| JR[JSON registry providers.json]
  JR --> DC[create_config_class]
  DC --> PC
  PC --> H[BaseLLMHTTPHandler]
  H -->|transform_request, validate_environment| N[(Provider HTTP API)]
  N -->|transform_response, get_error_class| H
  H --> S[CustomStreamWrapper]
  CAT[(model_prices JSON)] -.cost and capabilities.-> M
  R[Router: retries, fallbacks, cooldown] --> M
  HC[BaseCLIHarnessConfig] --> HH[harness cli_handler + sandbox]
  HH -->|per-session endpoint| M
```

## Key abstractions

- `LlmProviders` enum, `litellm/types/utils.py:4770` (about 220 values by
  count of assignments, not exact). The provider identity.
- `BaseConfig` (ABC), `litellm/llms/base_llm/chat/transformation.py:110`.
  Abstract methods: `get_supported_openai_params`, `map_openai_params`,
  `validate_environment`, `transform_request`, `transform_response`,
  `get_error_class`, `get_model_response_iterator`. Optional hooks:
  `get_complete_url`, `sign_request`, `transform_extra_body`,
  `should_fake_stream`, `should_retry_llm_api_inside_llm_translation_on_http_error`,
  `calculate_additional_costs`, `has_custom_stream_wrapper`.
  Sibling base classes exist per endpoint under `llms/base_llm/`
  (embedding, responses, anthropic_messages, image_generation, files, batches,
  and about 30 more directories).
- `BaseLLMException` (`base_llm/chat/transformation.py:46`). Provider errors
  are constructed by `get_error_class`.
- `ProviderConfigManager` (`litellm/utils.py:10481`). Factory and registry.
  `_PROVIDER_CONFIG_MAP` maps `LlmProviders` to `(factory, needs_model)`,
  built lazily to avoid circular imports.
- `JSONProviderRegistry` and `SimpleProviderConfig`
  (`litellm/llms/openai_like/json_loader.py`). Data-driven providers.
- `BaseLLMHTTPHandler` (`litellm/llms/custom_httpx/llm_http_handler.py`).
  The single place that does sync and async HTTP, retries on 422, and error
  wrapping (`provider_config.get_error_class` at about line 709).
- `CustomStreamWrapper` (`litellm/litellm_core_utils/streaming_handler.py:600`).
  Normalizes stream chunks into OpenAI `ModelResponseStream`.
- `Router` (`litellm/router.py` plus `litellm/router_utils/`,
  `litellm/router_strategy/`). Deployment groups, strategies (simple-shuffle,
  least-busy, lowest-latency, lowest-cost, tpm/rpm, tag, budget), cooldowns,
  `num_retries`, `fallbacks`, `context_window_fallbacks`,
  `content_policy_fallbacks` (`router.py` constructor args at lines 82 to 110).
- Harness layer: `Harness` enum (`litellm/harness/types.py`: claude_code,
  codex, opencode, pi, deepagents, tool_loop), `BaseHarnessConfig` and
  `BaseCLIHarnessConfig` (`litellm/llms/base_llm/harness/transformation.py`),
  `Capabilities` dataclass (structured_output, tool_approval, tool_filtering,
  history, custom_tools, skills, resume, permission_modes), a handler
  (`litellm/harness/handlers/cli_handler.py`), a sandbox abstraction
  (`litellm/harness/sandbox/{local,docker,snapshot}.py`) and a per-session
  local model endpoint (`litellm/harness/endpoint.py`).

## Adding a provider

Verified entry points, by tier:

- Data only: edit one file, `litellm/llms/openai_like/providers.json`
  (`litellm/llms/openai_like/README.md` says "That's it"). Add a cost entry in
  `model_prices_and_context_window.json` for pricing, and a test such as
  `tests/unit/llms/openai_like/test_<name>_provider.py` (many examples exist).
  Whether the enum entry is also required for JSON providers is unverified:
  `get_llm_provider` at `litellm/utils.py:693` accepts either an enum member or
  a JSON registry hit.
- Python provider: create `litellm/llms/<name>/chat/transformation.py`
  (subclass `OpenAIGPTConfig` or `BaseConfig`), optionally
  `common_utils.py` for the exception class. Then touch shared files. A grep
  for "xai" outside `llms/xai/` in non-UI Python/JSON finds these shared
  files: `litellm/types/utils.py` (enum), `litellm/constants.py` (provider
  lists at lines 865 and 1209), `litellm/__init__.py`,
  `litellm/_lazy_imports_registry.py`, `litellm/utils.py` (config map),
  `litellm/main.py` (a per-provider `_complete_xai` function and an
  `elif custom_llm_provider == "xai"` branch, around line 6852),
  `litellm/litellm_core_utils/get_llm_provider_logic.py:824`,
  `litellm/cost_calculator.py`, `litellm/types/litellm_params.py`, plus the
  dashboard UI files. Count: roughly 8 to 10 core Python files plus catalog,
  tests and docs. Exact minimum is unverified.
- CLI harness: one subclass of `BaseCLIHarnessConfig` in
  `litellm/llms/<harness>/harness/transformation.py`, one enum member in
  `litellm/harness/types.py`, and one branch in
  `ProviderConfigManager.get_provider_harness_config` (`litellm/utils.py:12284`).
  The base-class docstring states this: "one subclass ... plus one line".
  Real examples are 398 lines (Claude Code) and 354 lines (Codex).

## Catalog/config

`model_prices_and_context_window.json` (about 127k lines, 7,214 top-level
keys) maps `provider/model` to `litellm_provider`, `mode`, `max_input_tokens`,
`max_output_tokens`, per-token costs, and `supports_*` capability flags
(function calling, vision, reasoning, prompt caching, response schema). A
`sample_spec` key documents the schema. A backup copy ships inside the package
(`litellm/model_prices_and_context_window_backup.json`) for offline use.
`provider_endpoints_support.json` records which endpoints each provider
serves. Config values for a provider's endpoint, key env var and param
mappings sit in `providers.json`. Cost calculation is in
`litellm/cost_calculator.py`, with per-provider overrides such as
`litellm/llms/xai/cost_calculator.py`.

## Auth

Per-provider `validate_environment(headers, model, messages, optional_params,
litellm_params, api_key, api_base)` returns the final headers. The OpenAI
default sets `Authorization: Bearer <key>`
(`litellm/llms/openai/chat/gpt_transformation.py:977`). Key and base
resolution: explicit argument, then env var through `get_secret_str`
(`litellm/secret_managers/main.py`), as in the xAI config
(`litellm/llms/xai/chat/transformation.py:80`). JSON providers declare
`api_key_env` (single or a list). Non-bearer schemes use `sign_request`
(Bedrock SigV4). Other auth modules exist (`litellm/llms/base_llm/auth/`,
`llms/openai/workload_identity.py`, `llms/xai/oauth.py`). Harness sessions
use a random per-session token against a local endpoint
(`litellm/harness/endpoint.py` docstring), so the CLI never sees real keys.
Subscription-login CLI auth (the Leverage "login" kind) is not modeled as far
as read.

## Errors & limits

Provider classes override `get_error_class` to return a `BaseLLMException`
subclass. A large `exception_type` function
(`litellm/litellm_core_utils/exception_mapping_utils.py:2932`, branching per
provider in 16 `elif custom_llm_provider ==` branches) converts to OpenAI-style
exceptions defined in `litellm/exceptions.py`: `AuthenticationError`,
`RateLimitError` (with a `category` of vendor or LiteLLM limit),
`ContextWindowExceededError`, `ContentPolicyViolationError`,
`PaymentRequiredError`, `ServiceUnavailableError`, `Timeout`, and others, all
subclassing `openai` exceptions so OpenAI-client code works unchanged. The
Router consumes these typed errors for cooldown, retry and fallback
(`litellm/router_utils/cooldown_handlers.py`,
`fallback_event_handlers.py`). Rate-limit state is per deployment (TPM/RPM
strategies, `litellm/router_strategy/lowest_tpm_rpm_v2.py`), with Redis for
sharing across workers per `AGENTS.md`. There is no first-class
"account switch on quota" concept like Leverage's Handoff. Fallback is by
model group, which is the nearest analogue.

## Streaming & tools

Streaming: each config returns a chunk iterator from
`get_model_response_iterator` (`base_llm/chat/transformation.py:457`), a
subclass of `BaseModelResponseIterator`
(`llms/base_llm/base_model_iterator.py`), and `CustomStreamWrapper` unifies
output. `should_fake_stream` lets a non-streaming provider emulate it.
Tools: callers send OpenAI `tools` and `tool_choice`. Each config's
`map_openai_params` and `transform_request` map them, and
`transform_response` maps tool calls back to OpenAI `tool_calls`.
`get_supported_openai_params` declares what a provider accepts, and
`drop_params` silently drops the rest. For agents, the harness layer emits
typed events (`Text`, `Reasoning`, `ToolCall`, `ToolResult`, `FileChange`,
`Approval`, `Compaction`, `Result`, `Done` in `litellm/harness/types.py`),
produced by a pure `transform_stream_line(line, state)` per CLI.

## Testing

Unit tests mirror the source tree under `tests/unit/` and must be in-process
with no network (`tests/unit/AGENTS.md`). Provider examples:
`tests/unit/llms/cerebras/test_cerebras_chat_transformation.py`, many
`tests/unit/llms/openai_like/test_*_provider.py`, and
`tests/unit/llms/claude_code/harness/`, `tests/unit/harness/` (with
`core_fakes.py`). Repo `AGENTS.md` demands live end-to-end proof for any
translation change and mutation-testing-quality tests. A VCR record/replay
setup exists (`tests/VCR_TESTING.md`). Because transforms are pure, tests feed
fixtures and assert outputs.

## Strengths

- Pure translation configs separated from one HTTP executor, so I/O,
  retries, logging and streaming are written once.
- Data-only onboarding for OpenAI-compatible providers (one JSON entry).
- Rich capability and cost catalog keyed by provider/model.
- Typed, OpenAI-compatible error taxonomy that the router can act on.
- Router layer is separate and composable (strategies, cooldowns, fallbacks).
- The harness layer already unifies CLI agents with a capability matrix,
  pure stream-line parsers, a sandbox and credential isolation.

## Weaknesses

- Heavy central registration for Python providers: enum, constants lists,
  `main.py` per-provider dispatch functions and an `elif` chain, lazy-import
  registry, config map. Provider-specific names leak into core files.
- `main.py` is 10,244 lines and `utils.py` is very large. `exception_type`
  branches on provider name instead of delegating wholly to the config.
- The OpenAI shape as lingua franca is lossy for features it lacks (Anthropic
  thinking blocks, cache control), so providers patch around it.
- Python-heavy runtime with many optional dependencies. A JSON-config tier
  covers only OpenAI-compatible APIs.
- Harness layer is separate from the chat-provider layer, so one "provider"
  concept does not cover both. It is also young (new enum, few runtimes).

## Lessons for Leverage

1. Keep a pure transform contract. A provider object should translate a
   Leverage job into either an HTTP request or a CLI invocation and parse
   events back, and a single executor should own I/O. LiteLLM's
   `BaseCLIHarnessConfig` (build argv/env, `transform_stream_line`,
   `get_native_session_id`, `transform_turn_response`) maps almost directly
   onto Leverage's `ToolDriver`.
2. A data-only tier is the biggest win for adding many API providers
   (OpenRouter, xAI, Gemini API, OpenAI-compatible endpoints): one entry in
   `api/contract/registry.json` style data, no code.
3. Add a capability record per provider (LiteLLM's `Capabilities` and
   `supports_*` flags) and consult it instead of branching on provider name.
4. Avoid LiteLLM's central switch. Use a registry the provider registers
   into, so adding one never edits a shared dispatcher, in line with
   Leverage's AR rules on dependency direction.
5. Keep error classification inside the provider (including limit and
   sign-out), mapped to one typed taxonomy. Leverage already has detectors
   per provider, so they should hang off the same provider object.
6. Keep routing and fallback (Handoff) separate from the provider contract,
   as LiteLLM does with `Router`.
7. Keep tests as fixture-driven pure transform tests plus one conformance
   suite every provider must pass.

Terms follow the PRD Terms table where applicable (Handoff, Credentials);
LiteLLM terms are quoted as in its source.

## Evidence

All under the clone at commit `ef35f129` of
<https://github.com/BerriAI/litellm>:

- `litellm/llms/base_llm/chat/transformation.py` (BaseConfig, lines 46 to 575)
- `litellm/llms/base_llm/harness/transformation.py` (harness base classes)
- `litellm/utils.py` (ProviderConfigManager at 10481, get_provider_chat_config
  at 10787, get_provider_harness_config at 12284)
- `litellm/types/utils.py:4770` (LlmProviders)
- `litellm/main.py` (`_complete_xai` at 2411, dispatch chain near 6821)
- `litellm/llms/custom_httpx/llm_http_handler.py`
- `litellm/llms/openai_like/{README.md,providers.json,json_loader.py,dynamic_config.py}`
- `litellm/llms/openrouter/chat/transformation.py`,
  `litellm/llms/xai/chat/transformation.py`,
  `litellm/llms/openai/chat/gpt_transformation.py`
- `litellm/exceptions.py`, `litellm/litellm_core_utils/exception_mapping_utils.py`
- `litellm/router.py`, `litellm/router_utils/`, `litellm/router_strategy/`
- `litellm/harness/{types,endpoint}.py`, `litellm/harness/handlers/`,
  `litellm/llms/{claude_code,codex}/harness/transformation.py`
- `model_prices_and_context_window.json`, `provider_endpoints_support.json`
- `AGENTS.md`, `tests/unit/AGENTS.md`, `tests/unit/llms/`, `tests/unit/harness/`

Unverified: exact minimum file count to add a Python provider; whether JSON
providers need an enum member; how the proxy (`litellm/proxy/`) selects
providers beyond the SDK path (not read); whether harness handlers enforce
per-account limits; real-world quality of the harness layer (not run).
