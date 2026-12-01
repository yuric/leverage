# Zed: how it handles multiple LLM and agent providers

This report records, from the source of zed-industries/zed (shallow clone,
commit 9a1128236c49bf49e3e866be655f129838ab6e7c, read with grep and sed
only), how Zed supports many API model providers and many external CLI
agents, and what Leverage can take from it. All paths are under `crates/`
in that repository unless they start with `docs/` or `assets/`.

## Architecture idea

Zed runs two separate provider systems, one per kind of provider, and does
not unify them.

1. API models. A `LanguageModelProvider` trait (plus a supertrait
   `LanguageModelClient` that does the streaming) is implemented once per
   vendor in a single crate, `language_models`. Each provider is registered
   by hand into a global `LanguageModelRegistry` at startup. The agent loop
   (the `agent` crate) lives above the registry and talks only to the
   normalized `LanguageModelRequest` and `LanguageModelCompletionEvent`
   types in `language_model_core`. The loop is Zed's own; the provider only
   supplies one streamed completion at a time.
2. External agents (CLI side). Zed does not drive these CLIs by flags or
   by scraping output. It speaks the Agent Client Protocol (ACP, an
   external crate `agent-client-protocol`, pinned `=5.5.1` in `Cargo.toml`)
   over stdio to a child process. An `AgentServer` trait resolves and
   launches the process; an `AgentConnection` trait (in `acp_thread`) is the
   uniform session interface. The external agent owns its own loop, tools,
   auth and billing (`docs/src/ai/external-agents.md`). Claude, Codex and
   Gemini are not special-cased classes: they are entries in a CDN-hosted
   registry (`https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json`,
   `project/src/agent_registry_store.rs:20`) run through one generic
   `CustomAgentServer`.

So the pattern is: normalized completion interface plus registry for APIs;
a standard wire protocol plus a data registry for CLI agents. The cost of
"add a CLI agent" is near zero in Zed only because the agents themselves
implement ACP.

## Key abstractions

| Name | Where | Responsibility |
| --- | --- | --- |
| `LanguageModelProvider` | `language_model/src/language_model.rs:582` | id, name, icon, model list, default and fast model, `is_authenticated`, `authenticate`, `set_api_key`, `settings_view`, error copy |
| `LanguageModelClient` | `language_model/src/language_model.rs:432` | `stream_completion(model, request, cx)` returning a boxed stream of events; defaults for `stream_completion_text`, `stream_completion_tool`, `count_input_tokens`, `compact` |
| `LanguageModel` (struct, not trait) | `language_model/src/language_model.rs:102` | plain data for one model: ids, capability flags (images, tools, tool choice, thinking, effort levels, fast mode, compaction, max tokens, cost) |
| `LanguageModelRegistry` | `language_model/src/registry.rs:47` | global entity holding `Arc<dyn LanguageModelProvider>`; register, unregister, hide, select default and per-purpose models (inline assist, commit message, summary, compaction) |
| `LanguageModelRequest` and `LanguageModelCompletionEvent` | `language_model_core/src/request.rs`, `language_model_core.rs:42` | provider-neutral request; events `Text`, `Thinking`, `ToolUse`, `Stop`, `UsageUpdate`, `Compaction`, `Queued`, `Started` |
| `LanguageModelCompletionError` and `ProviderErrorCategory` | `language_model_core/src/language_model_core.rs:224`, `:158` | one error enum; `ProviderRejection` keeps raw status and code and adds a semantic category; `is_transient` and `retry_delay` drive shared retry |
| `ApiKeyState` | `language_model/src/api_key.rs:19` | env var first, then OS keychain via `CredentialsProvider`, keyed by API URL |
| `ModelRateLimiters` and `RateLimiter` | `language_model_core/src/rate_limiter.rs` | per-model local concurrency cap (default 16), not a vendor quota tracker |
| `ChatCompletionEventMapper` | `language_model_core/src/chat_completion.rs:478` | shared SSE-chunk to event mapper for every OpenAI-shaped wire format |
| `AgentServer` | `agent_servers/src/agent_servers.rs:52` | `agent_id`, `logo`, `connect(...)` returning `Rc<dyn AgentConnection>`; defaults for mode and config option persistence |
| `AgentConnection` | `acp_thread/src/connection.rs:102` | session lifecycle (`new_session`, `load_session`, `close_session`, `resume_session`), `auth_methods`, `authenticate`, prompt and cancel |
| `ExternalAgentServer` | `project/src/agent_server_store.rs:169` | resolve a launch command (`get_command`) for custom, registry-binary or registry-npx agents, with version and loading-status channels |
| `AgentRegistryStore` | `project/src/agent_registry_store.rs` | fetches and caches the ACP registry; `RegistryAgent::{Binary, Npx}` |

## Adding a provider

API provider, built in (Zed's own contributors). Evidence is the xAI
provider: `grep` for `x_ai` / `XAi` across `crates`, `assets` and `docs`
finds these touch points.

1. `x_ai/Cargo.toml` and `x_ai/src/x_ai.rs` (157 lines): the vendor crate
   (model enum, API URL, capability helpers).
2. `language_models/src/provider/x_ai.rs` (462 lines): the provider,
   state, settings, request build, event mapping.
3. `language_models/src/provider.rs`: `pub mod` line.
4. `language_models/src/language_models.rs`: `use` line and one
   `registry.register_provider(Arc::new(...))` call (lines 214 to 330).
5. `language_models/src/settings.rs`: settings struct field and the
   conversion from the settings content.
6. `settings_content/src/language_model.rs`: the JSON-schema settings type.
7. `assets/settings/default.json`: default block (`"x_ai"`, line 2760).
8. `icons/src/icons.rs`: icon variant (`AiXAi`).
9. `language_models/Cargo.toml` and root `Cargo.toml`: dependency and
   workspace member.
10. `language_model_core/src/provider.rs`: id and name constants (only for
    first-class vendors; not required for generic ones).
11. Docs: `docs/src/ai/use-api-access.md` and
    `docs/src/reference/all-settings.md`.

That is roughly 10 to 12 files across 6 or more crates, and it is code, not
config, plus a recompile. It is cheaper when the wire format is OpenAI-like:
`x_ai.rs` reuses `open_ai::stream_completion`, `into_open_ai` and
`ChatCompletionEventMapper` (`language_models/src/provider/x_ai.rs:185-216`).

API provider, user-added, no code. `openai_compatible` and
`anthropic_compatible` settings entries register a provider at runtime
(`language_models/src/language_models.rs:132-225`,
`provider/open_ai_compatible.rs`, `provider/anthropic_compatible.rs`,
shared state in `provider/api_compatible.rs`). The user adds a settings
block with a name, URL and model list; the API key env var is derived from
the name (`{ID}_API_KEY`, `api_compatible.rs:36`). Zero files for a
contributor. Providers can also ship as extensions
(`language_models/src/extension.rs`, `LanguageModelProviderManifestEntry`
in `extension/src/extension_manifest.rs:126`), and an installed extension
can hide the built-in provider of the same name (`BUILTIN_TO_EXTENSION_MAP`).

External CLI agent. Zero Zed code if the agent speaks ACP: add an entry to
the ACP registry (a repository outside Zed, the registry JSON on the CDN),
and Zed lists it (`project/src/agent_server_store.rs:431-491`,
`RegistryAgent::Binary` or `Npx`). The user can also add a `Custom` entry
with a command and env in settings. A few per-agent quirks are still in
code in `agent_servers/src/custom.rs:221-248` (a `match` on
`CLAUDE_AGENT_ID`, `CODEX_ID`, `GEMINI_ID` that sets env vars such as
`GEMINI_API_KEY`), so the generic path is not fully generic.

## Catalog/config

- Built-in models: a per-vendor Rust enum with a `Custom { .. }` variant
  (`x_ai::Model`); the provider merges built-ins with settings
  `available_models` (`x_ai.rs:106-132`). So the catalog is code plus user
  overrides, not data.
- Dynamic catalogs: `provider/model_catalog_cache.rs` fetches public model
  lists (gzip, 8 MB cap, 15 s timeout, 5 min disk freshness, 1 h refresh)
  and keeps a disk copy so models exist before the network answers; the
  comment notes completion credentials are never sent to the catalog URL.
  Used by OpenCode, OpenRouter-style providers (`opencode/src/catalog.rs`).
- Capabilities are plain fields on the `LanguageModel` struct, so the agent
  loop branches on data (`supports_tools`, `supported_effort_levels`, ...),
  not on provider identity.
- Agent catalog: ACP registry JSON, cached and refreshed when stale
  (`agent_registry_store.rs:209-269`).
- Per-purpose model selection (default, fast, inline assist, commit
  message, summary, compaction) lives in the registry
  (`registry.rs:318-550`).

## Auth

- API providers: `ApiKeyState` reads an env var first, then the OS keychain
  through a `CredentialsProvider`; the key is bound to the API URL, so
  changing the URL invalidates it (`api_key.rs:19`, `handle_url_change`
  `:186`). `set_credentials_read_gate` lets the "disable AI" setting block
  reads (`api_key.rs:40`, `language_models.rs:30`). Subscription logins
  exist as separate providers (`openai_subscribed.rs`, `x_ai_subscribed.rs`).
  `LanguageModelProvider` has `authenticate`, `is_authenticated`,
  `set_api_key`, and `settings_view` returning an `ApiKeyConfiguration`.
- External agents: Zed does not hold their credentials. ACP carries
  `auth_methods` from the agent's `initialize` response, an
  `authenticate(method)` call, optional terminal auth, and an
  `AuthStatusRequest` (`acp_thread/src/connection.rs:208-211`,
  `agent_servers/src/acp/v2.rs:496-570, 1729-1770`). Docs say the Claude,
  Codex and Gemini agents each "own" auth and billing
  (`docs/src/ai/external-agents.md`). Exception: Zed forwards a stored Gemini
  key into the CLI env (`custom.rs:263-275`).

## Errors & limits

- One error enum for all API providers. Providers translate HTTP failures
  into `ProviderRejection { status, code, message, retry_after, category }`.
  `ProviderErrorCategory::from_http_status` classifies (auth, permission,
  payment, rate limit, overloaded, prompt too large, content policy, ...)
  and sniffs 400 bodies for context-overflow and invalid-encrypted-content
  phrasing (`language_model_core.rs:185-210`).
- Shared retry policy: `is_transient()` and `retry_delay(attempt)`
  (exponential backoff 5 s to 40 s, honoring `retry_after`;
  `language_model_core.rs:411-476`). The agent applies it in
  `agent/src/thread.rs` (`RetryStrategy` `:187`, `retry_completion_error`
  `:3499`). A provider-name special case exists (OpenAI 404 retried,
  `is_retryable_provider_status`), so the "uniform" layer still has a
  vendor leak.
- Limits are local only: `ModelRateLimiters` caps concurrency per model; it
  does not track vendor quota or reset times. There is no "switch to next
  account when limited" logic in the sources read.
- A refusal fallback model exists (`refusal_fallback_model_id`,
  `thread.rs:3392`).
- External agents: failures arrive as ACP stop reasons and errors. I saw
  `StopReason::EndTurn` and `Cancelled` in `agent_servers/src/acp/v2.rs`; I
  did not find a rate-limit category in ACP handling, so limit detection for
  a CLI agent is up to the agent (unverified beyond that grep).

## Streaming & tools

- Streaming: `stream_completion` returns a boxed stream of
  `LanguageModelCompletionEvent`; `stream_in_background` moves mapping off
  the UI thread (`language_model.rs:31`). Text and tool variants are derived
  from the base stream by default methods.
- Normalization: the OpenAI chat-completions family shares one mapper,
  `ChatCompletionEventMapper` plus `ReasoningDetailsAccumulator`
  (`chat_completion.rs:286, 478`); Anthropic, Google, Bedrock and Ollama
  each have their own request conversion and mapper inside their provider
  file. `ToolUseJsonParseError` is an event, so malformed streamed tool
  JSON does not kill the stream.
- Tool schemas: `normalize_tool_schema` inlines `$ref` and strips metadata
  because "providers disagree about references and Google rejects them"
  (`tool_schema.rs`).
- External agents stream ACP session updates (`agent_servers/src/acp/
  session_updates.rs`, `terminal_updates.rs`), translated into `acp_thread`
  events. ACP tool calls, permission requests and terminals are protocol
  messages, so there is no per-agent output parsing.

## Testing

- `language_model/src/fake_provider.rs` (334 lines) gives
  `FakeLanguageModelProvider` and `LanguageModelRegistry::test`
  (`registry.rs:136`); registry tests cover registration, hiding on
  extension install, fallback and default selection (`registry.rs:659-877`).
- Unit tests live inside each provider file (counts by `grep`: bedrock 51,
  llama_cpp 16, opencode 17, open_ai_compatible 14, anthropic 7, others
  1 to 8) and in `chat_completion.rs` (36) and `language_model_core.rs`
  (20). I did not see recorded-HTTP or contract-suite tests shared across
  providers; each provider tests its own mapping.
- ACP: `agent_servers/src/acp/v2.rs` and `v1.rs` carry large in-file test
  modules with a fake ACP connection (`FakeAcpAgentServer`,
  `connect_fake_acp_connection`, exported under `test-support`).
  `agent_servers/src/e2e_tests.rs` (594 lines) is a real-agent end-to-end
  harness behind a feature; I did not run or read it in detail.
- Registry-agent detection has its own tests in `custom.rs` (fake registry
  store via `AgentRegistryStore::init_test_global`).

## Strengths

- Clear split by who owns the loop: API providers feed Zed's loop through a
  narrow normalized interface; CLI agents keep their own loop behind a
  protocol. Neither side leaks into the other.
- Capabilities as data on `LanguageModel`, so UI and loop never switch on
  provider names (mostly).
- Error taxonomy keeps raw status and code and adds a category; one shared
  retry and backoff policy, including `retry_after`.
- Two zero-code paths to add a provider: OpenAI-compatible or
  Anthropic-compatible settings entries, and ACP registry entries.
- A shared OpenAI-shape mapper and request builder lets xAI, DeepSeek,
  OpenRouter, Vercel, Mistral and others stay small (xAI 462 lines).
- Registry is a runtime object, so providers can be registered,
  unregistered, hidden or replaced by extensions without restart.
- Catalog caching with a disk copy and a rule that credentials never go to
  catalog URLs.

## Weaknesses

- Built-in providers are registered by hand, one block each, in
  `language_models.rs`, and touch about ten files in several crates; there
  is no declarative provider manifest for built-ins.
- Provider files are large and repeat state, auth and settings code
  (bedrock 6684 lines, llama_cpp 2292, ollama 1608, opencode 1628).
- The "generic" layer has vendor leaks: `is_retryable_provider_status`
  special-cases OpenAI; `provider_name_for_id` and the id constants in
  `language_model_core/src/provider.rs` name vendors; `custom.rs` matches on
  Claude, Codex and Gemini ids for env setup.
- Two unrelated abstractions (`LanguageModelProvider`, `AgentServer`) with
  no common provider concept; a user picks a model in one place and an
  agent in another. A single "provider" object that can be either does not
  exist.
- Heavy coupling to the GPUI framework (`App`, `Entity`, `Task`, `Context`
  in every trait signature), which makes the interfaces hard to lift out
  and unit-test without that runtime.
- Vendor limits are not modeled: only local concurrency caps; no usage
  reader, no sign-out or quota-reset detection, no failover between
  credentials.
- ACP adds a dependency on every CLI vendor adopting the protocol; Zed
  carries two protocol versions (`acp/v1.rs` 10,973 lines and `v2.rs`
  8,606 lines).
- No shared provider contract test suite found.

## Lessons for Leverage

1. Treat the two kinds as two ports behind one catalog. Zed's cleanest idea
   is "who owns the loop". Leverage already has that line: CLI providers
   own their loop (the runner drives them), API providers would run on a
   Leverage-owned loop. A single provider record (id, kind, capabilities,
   credential kinds) can point to one of two adapters. Zed shows that
   unifying the two behind one trait is not needed, but also that not
   unifying them costs a split UI; Leverage's owner-chosen single
   abstraction should unify at the descriptor and registry level, not by
   forcing one method set.
2. Put capabilities on a data record, not in `if provider == ...` code.
   Zed's `LanguageModel` flags map to Leverage's contract registry; keep
   the registry the source of truth (`api/contract/registry.json`).
3. Copy the error shape. Preserve raw status and code, add a category enum,
   keep `retry_after`, and derive `is_transient` and the delay in one place.
   Leverage's limit and sign-out detectors fit a category such as
   RateLimit, Authentication, PaymentRequired; unlike Zed, Leverage should
   also model quota reset times and failover to the next eligible account,
   which Zed does not.
4. Build one shared OpenAI-compatible adapter and make most API providers
   configuration over it (base URL, key env or vault entry, header
   overrides, reasoning-effort map). Zed's xAI, DeepSeek and OpenRouter
   show a vendor is about 450 lines even in the good case; Leverage can
   make it a data entry for OpenAI-compatible vendors and reserve code for
   Anthropic, Gemini and Bedrock-style wire formats.
5. Prefer a protocol for CLI agents where one exists. ACP is the only
   case in Zed where adding an agent is a registry entry. If Leverage adds
   an ACP client driver, Gemini CLI, Claude via adapter, Codex via adapter
   and other registry agents come without a new Swift driver each. Zed's
   own `custom.rs` shows the per-agent env quirks do not disappear, so keep
   a small per-agent override table in data.
6. Avoid Zed's weaknesses: do not leave built-in registration as manual
   code in many files; generate registration from one manifest; keep the
   generic layer free of vendor names; ship a contract test suite that every
   adapter runs (Zed has only a fake provider for the registry, not a shared
   conformance suite).
7. Cache catalogs on disk and never send credentials to catalog endpoints
   (`model_catalog_cache.rs`), which matches Leverage's usage of the model
   catalog.
8. Keep the interface free of any UI framework types (Zed's GPUI coupling is
   the main reason its traits are not portable).

Mapping to Leverage terms: Zed's `LanguageModelProvider` corresponds to a
credential provider plus its model list; `AgentServer` and ACP correspond
to the CLI driver; `ProviderErrorCategory` corresponds to the limit and
sign-out detectors' output. I did not read Leverage's code for this report,
so the mapping uses only the task description.

## Evidence

Read from the clone at commit 9a1128236c49bf49e3e866be655f129838ab6e7c
(HEAD of the shallow clone on 2026-11-30):

- `crates/language_model/src/language_model.rs` (traits `LanguageModelClient`
  `:432`, `LanguageModelProvider` `:582`, struct `LanguageModel` `:102`)
- `crates/language_model/src/registry.rs`, `api_key.rs`, `fake_provider.rs`
- `crates/language_model_core/src/language_model_core.rs` (events `:42`,
  errors `:158-476`), `provider.rs`, `rate_limiter.rs`, `tool_schema.rs`,
  `chat_completion.rs`
- `crates/language_models/src/language_models.rs`, `provider.rs`,
  `settings.rs`, `extension.rs`, `provider/x_ai.rs`,
  `provider/api_compatible.rs`, `provider/model_catalog_cache.rs`, and file
  sizes of every file in `provider/`
- `crates/x_ai/src/x_ai.rs`, `crates/opencode/src/catalog.rs`
- `crates/agent_servers/src/agent_servers.rs`, `custom.rs`, `acp.rs` file
  list, `acp/v2.rs` (auth and stop-reason greps)
- `crates/acp_thread/src/connection.rs`
- `crates/project/src/agent_server_store.rs`, `agent_registry_store.rs`
- `crates/agent/src/thread.rs` (retry greps)
- `Cargo.toml:543` (ACP pin), `docs/src/ai/external-agents.md`
- Grep of `x_ai|XAi|XAI` across `crates`, `assets`, `docs`, `Cargo.toml`
  for the touch-point count

Unverified:

- The ACP registry contents (fetched from a CDN at runtime; not read) and
  the ACP wire protocol itself (an external crate, not in this repository).
- Whether ACP exposes a rate-limit or quota signal; only stop reasons and
  auth calls were read.
- The file count for adding a provider is inferred from xAI's touch points,
  not from a real "add provider" pull request; icons, onboarding or
  cloud-client files (`cloud_llm_client`, `language_models_cloud`,
  `copilot_chat` also mention xAI) may or may not be required.
- Test counts are `grep` counts of test attributes, not a run; no tests were
  executed.
- The body of `agent/src/thread.rs` beyond the retry sites, and the e2e
  tests' contents, were not read in full.
- Extension-based LLM providers: only the proxy and manifest field were
  read, not the extension API.

## Diagram

```mermaid
flowchart LR
  subgraph API["API models (Zed owns the loop)"]
    Loop[agent crate thread loop] --> Reg[LanguageModelRegistry]
    Reg --> P1[AnthropicProvider]
    Reg --> P2[OpenAiProvider]
    Reg --> P3[XAi / OpenRouter / DeepSeek ...]
    Reg --> P4[openai_compatible from settings]
    P2 & P3 & P4 --> Map[ChatCompletionEventMapper]
    P1 & P2 & P3 & P4 --> Ev[LanguageModelCompletionEvent + error category]
  end
  subgraph CLI["External agents (agent owns the loop)"]
    UI[AcpThread] --> Conn[AgentConnection]
    Conn --> Srv[AgentServer / CustomAgentServer]
    Srv --> Store[AgentServerStore]
    Store --> Reg2[ACP registry JSON on CDN]
    Store -->|stdio ACP| Proc[Claude / Codex / Gemini processes]
  end
```
