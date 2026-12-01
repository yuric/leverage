# LangChain provider architecture research

This report records how LangChain (Python `langchain-ai/langchain` at
`1b7450c`, JS `langchain-ai/langchainjs` at `f8879c4`, both shallow clones read
with grep and sed only) handles many LLM providers, and what Leverage can take
from it. Paths are relative to `py/libs/` (Python) or `js/` (JS) of those
clones.

## Architecture idea

LangChain is a template-method base class plus one package per provider plus a
string-keyed lazy factory. `BaseChatModel` owns everything provider-neutral
(callbacks, caching, rate limiting, streaming fallback, batching, tool and
structured-output binding). A provider subclasses it and implements about two
methods: `_generate` (and optionally `_stream`) and `_llm_type`. Providers live
in separate installable packages (`langchain-xai`, `langchain-openrouter`, ...)
so core never depends on a vendor SDK. `init_chat_model("provider:model")` looks
the provider up in a static table of (package, class) and imports it lazily.
A shared `standard-tests` package gives every provider the same conformance
suite, driven by capability flags the provider sets.

All of this is for **API models**. LangChain has no abstraction for driving a
CLI coding agent as a subprocess; that is the biggest gap against Leverage's
scope (verified: no CLI-agent provider under `partners/`, only API clients).

```mermaid
flowchart TD
  U[caller code] --> F["init_chat_model('xai:grok-4')"]
  F --> T["_BUILTIN_PROVIDERS table<br/>name to (package, class, creator)"]
  T -->|lazy importlib| P["ChatXAI (package langchain-xai)"]
  P -->|subclass| O["BaseChatOpenAI (langchain-openai)"]
  O -->|subclass| B["BaseChatModel (langchain-core)<br/>cache, rate limiter, callbacks,<br/>stream fallback, bind_tools"]
  B --> R["Runnable interface<br/>invoke/stream/batch/astream_events"]
  P -.optional.-> D["data/_profiles.py<br/>ModelProfile capabilities"]
  S["langchain-tests ChatModelUnitTests /<br/>ChatModelIntegrationTests"] -.subclassed by.-> P
```

## Key abstractions

- `BaseChatModel(BaseLanguageModel[AIMessage], ABC)`
  (`core/langchain_core/language_models/chat_models.py:336`). Abstract members:
  `_generate` (line 2281, `@abstractmethod`) and `_llm_type` (line 2403,
  `@abstractmethod`). Optional: `_stream`, `_astream`, `_agenerate` (default
  `_agenerate` runs `_generate` in an executor, line 2300; default `_stream`
  raises `NotImplementedError`, line 2327), `bind_tools` (2438),
  `with_structured_output` (2457), `_get_ls_params`, `_combine_llm_outputs`.
- `BaseLanguageModel` (`language_models/base.py:181`), the parent with
  `generate_prompt`, token counting, `_identifying_params`.
- Fields on the base that providers inherit: `rate_limiter` (line 386),
  `disable_streaming` (389), `output_version` (407), `profile` (430).
- `BaseRateLimiter` / `InMemoryRateLimiter` (`core/.../rate_limiters.py:11,67`),
  a token-bucket client-side limiter, acquired inside
  `_generate_with_cache` (chat_models.py:1998).
- `ModelProfile` TypedDict (`language_models/model_profile.py:13`):
  capability facts per model (context window, modalities, tool calling,
  reasoning). Resolved by the `_resolve_model_profile` hook
  (chat_models.py:450), each partner overriding it with its own data file.
- Typed error hierarchy `ModelError` with `is_retryable`
  (`core/langchain_core/exceptions.py:73-137`): `ModelAuthenticationError`,
  `ModelRateLimitError` (retryable), `ModelTimeoutError`, `ContextOverflowError`,
  `ModelRefusalError`, and others.
- Stream protocol bridge `_compat_bridge.py` (`chunks_to_events`, line 601;
  `message_to_events`, 790): converts legacy chunk output into a content-block
  event stream, so a provider that only yields chunks still gets the new
  event API.
- `init_chat_model` factory and `_BUILTIN_PROVIDERS` registry
  (`langchain_v1/langchain/chat_models/base.py:56,232`).
- Reuse hierarchy: many OpenAI-compatible partners subclass
  `BaseChatOpenAI` (`partners/openai/langchain_openai/chat_models/base.py:821`):
  `ChatXAI` (`partners/xai/langchain_xai/chat_models.py:65`), `ChatDeepSeek`
  (`partners/deepseek/.../chat_models.py:114`), `AzureChatOpenAI`
  (`partners/openai/.../azure.py:64`). Others subclass `BaseChatModel` directly
  and wrap their own SDK: `ChatOpenRouter` (`partners/openrouter/...:105`),
  `ChatGroq` (`partners/groq/...:137`).

## Adding a provider

Two documented routes, verified from the tree:

1. OpenAI-compatible API (thin). `partners/xai` is the model: a package with
   `langchain_xai/{__init__,_version,chat_models}.py` (829 lines, mostly
   docstring), `langchain_xai/data/{_profiles.py,profile_augmentations.toml}`,
   `pyproject.toml`, `Makefile`, `README.md`, `LICENSE`, `scripts/`, and
   `tests/{unit_tests,integration_tests}` including two small standard-test
   files (about 30 lines each, shown below). The class subclasses
   `BaseChatOpenAI`, redefines key and base-URL fields with env-var defaults
   (`XAI_API_KEY`, `XAI_API_BASE`, lines 423-440), overrides
   `_get_request_payload` (597) to adapt request fields,
   `_create_chat_result` (648) and `_convert_chunk_to_generation_chunk` (693) to
   map vendor-specific response fields (reasoning tokens, citations), and
   `_resolve_model_profile` (594). Count: roughly 12 source and config files
   plus tests, but only one real code file with logic.
2. Native SDK (thick). `partners/openrouter/langchain_openrouter/chat_models.py`
   is 1581 lines, `partners/groq/.../chat_models.py` is 1699: full
   `_generate`, `_stream`, message conversion, tool conversion.
3. Registering for `init_chat_model`: one line added to `_BUILTIN_PROVIDERS`
   (`chat_models/base.py:56-103`), plus an optional name-prefix rule in
   `_attempt_infer_model_provider` (547). The source says the table is not
   exhaustive; an installed package works if the caller passes
   `model_provider` explicitly (docstring at base.py:110-125, per the table's
   own note). That is the plug-in escape hatch.
4. JS has a scaffolder: `js/libs/create-langchain-integration/template/` with
   `src/chat_models.ts`, `src/index.ts`, and `src/tests/*` (verified listing).

Net for a contributor: new package directory (about 10 to 14 files, most
boilerplate from a copy of a sibling), 1 real code file, 2 tiny test files,
1 registry line. Core is not touched.

## Catalog/config

- Provider catalog: the `_BUILTIN_PROVIDERS` dict, a Python literal in the
  `langchain` package (not data-driven JSON). Entry shape:
  `(module_path, class_name, creator_callable)`; the creator callable handles
  odd constructors (for example `huggingface` uses `cls.from_model_id`, `ibm`
  maps `model` to `model_id`, `langsmith` injects gateway config).
- Model-to-provider inference: prefix rules in
  `_attempt_infer_model_provider` (`gpt-`, `claude`, `grok`, ...) and a
  `provider:model` split (`_parse_model`, line 614).
- Model capability catalog: per-partner generated `data/_profiles.py` from
  models.dev plus `profile_augmentations.toml`, refreshed by the
  `langchain-profiles` CLI (`model-profiles/langchain_model_profiles/cli.py`;
  command shown in `AGENTS.md` near line 280). Example override file:
  `partners/xai/langchain_xai/data/profile_augmentations.toml`.
- JS mirror: `MODEL_PROVIDER_CONFIG` in
  `js/libs/langchain/src/chat_models/universal.ts:86`, with
  `{package, className}` and a dynamic `import()` plus a friendly
  "install this package" error (universal.ts lines 215-232).

## Auth

Auth is entirely inside each provider class, not a shared abstraction.
Convention: a Pydantic `SecretStr` field with an alias and an env-var default
via `secret_from_env("XAI_API_KEY")` (xai chat_models.py:423-427), a base-URL
field with `from_env`, `lc_secrets` mapping field to env var for serialization
redaction (458-463), and a `validate_environment` validator that raises if the
key is missing (540-568). There is no credential vault, no multi-account
rotation, and no OAuth in the shared layer. One exception: `chatgpt_oauth.py`
exists inside the OpenAI partner (`partners/openai/langchain_openai/`), so
OAuth is a per-provider add-on (content not read in depth; unverified how it
is wired).

## Errors & limits

- Core defines a typed `ModelError` tree with an `is_retryable` flag
  (`exceptions.py:73-137`). Its docstring says provider integrations raise
  subclasses that also inherit the SDK's own exception type. Verified example:
  `GroqContextOverflowError(groq.BadRequestError, ContextOverflowError)`
  (`partners/groq/.../chat_models.py:104`). `ModelRateLimitError` is referenced
  by mistralai and fireworks partner code (grep hit). Adoption looks partial:
  I did not confirm every partner maps its SDK errors, and `xai` has no mapping
  of its own (inherits OpenAI's).
- Retries are per provider, not centralized: `max_retries` field with
  provider-specific meaning (OpenRouter default 2, mapped to an SDK
  `RetryConfig`, `openrouter/.../chat_models.py:225,456-465`).
- Client-side throttling is centralized: `rate_limiter` on the base class.
  It limits requests per second only; it knows nothing about provider quota
  windows, sign-out, or switching to another account.

## Streaming & tools

- Normalization target is a message model: `AIMessage` / `AIMessageChunk`
  with `tool_calls`, `usage_metadata`, `response_metadata`. Providers convert
  vendor payloads into these in `_create_chat_result` and
  `_convert_chunk_to_generation_chunk`.
- Streaming is a provider-optional capability: if `_stream` is not
  implemented, `invoke` still works; the base decides via `_should_stream`
  (chat_models.py:601) and `disable_streaming` (389, including a
  `"tool_calling"` mode).
- Newer layer: a typed event stream (`stream_events(version="v3")`) built by
  `_compat_bridge.chunks_to_events` from chunks. Tests cover it
  (`test_stream_events_v3`, integration_tests/chat_models.py:938).
- Tools: `bind_tools(tools)` is a per-provider override (base chat_models.py:2438
  defines the hook); the provider converts LangChain tool schemas to its
  wire format. `with_structured_output` (2457) is a generic default built on
  tool calling, overridable.
- Provider quirks stay in the subclass (for example xAI moves
  `reasoning_effort` into `extra_body`, drops `stop` for reasoning models,
  and adds reasoning tokens into output tokens: xai chat_models.py:597-690).

## Testing

- `libs/standard-tests` ships `ChatModelUnitTests`
  (`langchain_tests/unit_tests/chat_models.py:277`, 1174 lines, 9 `test_`
  methods: init, init from env, bind tools, structured output, standard
  params, serialization snapshot, init time) and `ChatModelIntegrationTests`
  (`integration_tests/chat_models.py`, 3593 lines, 48 `test_` methods: invoke,
  stream, async, batch, usage metadata, tool calling, tool choice, structured
  output, images, PDF, audio, JSON mode, agent loop, model override).
- A provider writes a small subclass that supplies `chat_model_class` and
  `chat_model_params`, plus capability flags (`has_tool_calling`,
  `supports_image_inputs`, `returns_usage_metadata`, ...). Example:
  `partners/xai/tests/unit_tests/test_chat_models_standard.py` (about 30
  lines, supplies class, params, `init_from_env_params`).
- Guard against cheating: `BaseStandardTests.test_no_overrides_DO_NOT_OVERRIDE`
  (`langchain_tests/base.py`) fails if a provider deletes or overrides a
  standard test without an allowed reason (the xfail with a documented reason
  in `xai/tests/integration_tests/test_chat_models_standard.py` is the allowed
  pattern).
- Integration tests are recorded with VCR cassettes (gzip YAML under
  `partners/openai/tests/cassettes/`, `enable_vcr_tests` flag in unit_tests
  chat_models.py:222), so replay needs no network. Live runs are scheduled
  separately (AGENTS.md near line 343).
- JS has the same pattern: `js/internal/standard-tests` and
  `js/libs/providers/langchain-xai/src/chat_models/tests/completions.standard.test.ts`.

## Strengths

- The conformance suite is the standout: a new provider is proven by
  inheriting a ready test class, and capability flags make partial support
  explicit instead of silent.
- Template-method base keeps provider code small (xAI: one class, overrides
  only the vendor deltas).
- Reuse by inheritance across OpenAI-compatible APIs avoids rewriting
  wire handling for each of them.
- Lazy import by string key keeps core free of vendor SDKs and keeps install
  size down; JS and Python use the same shape.
- Capability data (`ModelProfile`) is separated from code and generated by a
  tool from a public dataset.
- Typed error taxonomy with a retryable flag is a good model.

## Weaknesses

- API models only. No process, sign-in, session or CLI-tool concept; no agent
  loop in the provider layer (the loop is a separate library).
- The registry is a hard-coded Python dict in the library, so a new built-in
  provider still edits central code (the escape hatch is the explicit
  `model_provider` or a direct class import).
- Large base class with many hooks and Pydantic validator-order subtleties
  (comments at chat_models.py:462-495 warn about them); deep inheritance
  chains (`ChatXAI` over `BaseChatOpenAI` over `BaseChatModel`) couple
  partners to the OpenAI package's internals.
- Error normalization and retry policy are convention, not enforced; auth and
  secrets are per provider with no shared credential store.
- Provider packages are large (1.5k to 3k line files), because wire logic is
  re-implemented per SDK.

## Lessons for Leverage

Leverage's scope (CLI tools plus API providers under one abstraction) is
broader than LangChain's. What transfers:

1. Adopt the conformance-suite idea first. Leverage already has per-provider
   stand-in tools and reply files in `mac/Tests/StandIns/`; a shared
   "standard provider tests" protocol that every provider (CLI or API) runs,
   with capability flags, would make "add a provider" verifiable. Include the
   no-override guard.
2. Keep the provider contract small: the equivalent of `_generate` plus
   optional `_stream`, with everything common (rate and limit handling,
   restart, usage, logging) in the base or the runner. For Leverage the common
   part is the existing limit, sign-out and handoff logic.
3. Separate capability data from code: model and effort choices already sit in
   a shared catalog; a LangChain-style per-provider profile (tool calling,
   reasoning effort, context window) would extend that and feed the checks.
4. Use a typed error taxonomy with `is_retryable`: Leverage's limit and
   sign-out detectors map naturally to `rate_limit`, `auth`, `context
   overflow`, `refusal` classes consumed by the Handoff logic.
5. Registry shape: LangChain's `(package, class, creator)` tuple is a code
   registry. Leverage already has `api/contract/registry.json`; a data-driven
   entry per provider (kind: cli or api, capabilities, auth kind) with a
   per-provider adapter in code is a better fit than a Python-style dict,
   and keeps the contract checks that Leverage already runs.
6. Avoid copying: the deep inheritance (`ChatXAI` extends the OpenAI class)
   and per-provider auth. Leverage has Credentials and a vault, so auth should
   stay in the shared layer, not in each adapter.
7. LangChain gives no pattern for CLI agents. That half (process
   management, stream-json parsing, limit detection from tool output) must
   come from other projects' designs or Leverage's existing `ToolDriver`.
8. One real adding-a-provider target worth copying: one logic file, two tiny
   test files, one registry entry, no core edits. Leverage's present count is
   a driver, a detector, a usage reader, a token reader, registry and
   generated Swift contract edits, per the owner's task description.

## Evidence

Python repo (shallow clone of `langchain-ai/langchain`, commit `1b7450c`):

- `libs/core/langchain_core/language_models/chat_models.py` (336, 386-430,
  450-495, 577-660, 1998, 2280-2440)
- `libs/core/langchain_core/language_models/base.py` (181)
- `libs/core/langchain_core/language_models/model_profile.py`
- `libs/core/langchain_core/language_models/_compat_bridge.py`
- `libs/core/langchain_core/rate_limiters.py`
- `libs/core/langchain_core/exceptions.py` (73-137)
- `libs/langchain_v1/langchain/chat_models/base.py` (56-103, 152-195, 547-640)
- `libs/partners/xai/langchain_xai/chat_models.py`,
  `.../data/profile_augmentations.toml`, `partners/xai/pyproject.toml`
- `libs/partners/openai/langchain_openai/chat_models/{base,azure,codex}.py`
- `libs/partners/openrouter/langchain_openrouter/chat_models.py`
- `libs/partners/groq/langchain_groq/chat_models.py` (104-133)
- `libs/partners/deepseek/langchain_deepseek/chat_models.py`
- `libs/standard-tests/langchain_tests/{base.py,unit_tests/chat_models.py,integration_tests/chat_models.py}`
- `libs/partners/xai/tests/{unit_tests,integration_tests}/test_chat_models_standard.py`
- `libs/model-profiles/` (README, `langchain_model_profiles/cli.py`)
- `AGENTS.md` (layers and profile refresh notes)

JS repo (commit `f8879c4`):

- `libs/langchain/src/chat_models/universal.ts` (86, 180-262)
- `libs/langchain-core/src/language_models/chat_models.ts` (221, 1173, 1193)
- `libs/create-langchain-integration/template/src/`
- `libs/providers/langchain-xai/src/chat_models/tests/`
- `internal/standard-tests/src/`

Unverified:

- Whether every partner maps its SDK errors to `ModelError` subclasses (only
  groq, mistralai and fireworks were seen; others not checked).
- The exact file count of a fresh partner package beyond the xai listing
  (counted from `ls`, not from a documented checklist; I did not find a
  written "add a provider" guide in the Python tree, only the JS scaffolder).
- How `chatgpt_oauth.py` and `codex.py` work; only their existence was read.
- Behavior at runtime: nothing was executed, by design.
- The `test_no_overrides` guard's exact allowance rules past the first 40
  lines of `langchain_tests/base.py`.
- Version numbers beyond the commits above; docs.langchain.com was not fetched.
