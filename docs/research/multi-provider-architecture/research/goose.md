# Goose provider architecture

This report describes how block/goose handles many LLM and agent providers,
read from source at commit `d7c357e` (shallow clone of `main`, taken during
this session), for the Leverage multi-provider proposal.

Paths are relative to `crates/` in the clone unless noted. Line numbers are
from that commit.

## Architecture idea

Goose has one async `Provider` trait with a stream-first contract. Every
backend implements it, whether it is an HTTP API or a child process. A
second trait, `ProviderDef`, is the construction side: a zero-sized type
that returns static `ProviderMetadata` and builds a provider from config.
A `ProviderRegistry` (a map of name to `ProviderEntry`) holds one
type-erased constructor closure per provider.

Three tiers feed that registry:

1. Hand-written Rust providers: native APIs (Anthropic, Google, OpenAI,
   OpenRouter, Bedrock...) and CLI wrappers (`claude_code.rs`, `codex.rs`,
   `gemini_cli.rs`, `cursor_agent.rs`).
2. Declarative providers: JSON files naming one of three wire engines
   (`openai`, `anthropic`, `ollama`) plus base URL, key env var and models.
   57 JSON files are compiled into the binary; users add more at runtime in
   `~/.config/goose/custom_providers/`.
3. ACP providers (Agent Client Protocol): a generic `AcpProvider` talks to
   any ACP-speaking CLI adapter (`claude-acp`, `codex-acp`, `amp-acp`,
   `copilot-acp`, `pi-acp`) over JSON-RPC.

CLI and API providers share the one trait. The difference is expressed as
two compile-time flags on `ProviderDef`, `SESSION_BOUND` and
`RUNS_OWN_TOOL_LOOP`, which the registry copies onto the entry. Goose
reads them to decide whether to start its own MCP tool servers.

```mermaid
flowchart TD
  CFG[Config + keyring secrets] --> DEF
  JSON[57 built-in JSON defs + user custom_providers/*.json] --> DECL[declarative loader]
  DECL --> REG
  DEF[ProviderDef: metadata + from_env] --> REG[ProviderRegistry: name -> ProviderEntry]
  REG -->|create name| P[(dyn Provider)]
  P --> API[OpenAI-compat / Anthropic / Google / Bedrock ...]
  P --> CLI[claude_code / gemini_cli / cursor_agent: spawn child, parse stream-json]
  P --> ACP[AcpProvider: JSON-RPC to claude-acp, codex-acp ...]
  P -->|MessageStream of Message, Usage| LOOP[Goose agent loop]
```

## Key abstractions

- `Provider` trait: `oi-kit-provider-types/src/base.rs:532`. Required:
  `get_name` and `stream(model_config, system, messages, tools)`. Everything
  else has a default: `complete` (collects the stream), `get_context_limit`,
  `retry_config`, `fetch_supported_models`, `refresh_credentials`,
  `configure_oauth`, `resume`, `manages_own_context`,
  `supports_builtin_tools`, `permission_routing`, `update_mode`,
  `set_thinking_effort`.
- `MessageStream`: `base.rs:352`. A pinned stream of
  `Result<(Option<Message>, Option<ProviderUsage>), ProviderError>`.
  Text arrives in partial chunks; tool calls arrive whole.
- `ProviderDescriptor::metadata()`: `base.rs:344`. Returns
  `ProviderMetadata` (`base.rs:30`): name, display name, default model,
  known models, doc link, `config_keys`, setup steps, optional deprecation.
- `ConfigKey` (`base.rs:146`): name, required, secret, default, oauth_flow.
  This is how a provider declares its credentials and settings.
- `ProviderDef` (`goose/src/providers/base.rs:25`): associated
  `type Provider`, consts `SESSION_BOUND` and `RUNS_OWN_TOOL_LOOP`, and
  `from_env(extensions, tls_config) -> BoxFuture<Result<Provider>>`.
- `ProviderRegistry` / `ProviderEntry`
  (`goose/src/providers/provider_registry.rs`): `register::<F>()` captures
  `F::metadata()` and a constructor closure. A global
  `OnceCell<RwLock<ProviderRegistry>>` in `init.rs:55` is built once.
- `ProviderError` (`oi-kit-provider-types/src/errors.rs:7`): 14 variants.
- `DeclarativeProviderConfig`
  (`oi-kit-providers/src/declarative.rs:~160`) and `ProviderEngine`.
- `AcpProvider` / `AcpProviderConfig` (`goose/src/acp/provider.rs:61`):
  command, args, env, work dir, MCP servers, session mode mapping.
- `TestProvider` (`goose/src/providers/testprovider.rs`): record and replay
  wrapper around any provider.

The provider code was recently split out of `goose` into the workspace
crates `oi-kit-provider-types` (trait, errors, model, retry, canonical
model data) and `oi-kit-providers` (OpenAI, Anthropic, Google, OpenRouter,
Ollama, declarative loader, HTTP status mapping). `goose/src/providers/mod.rs`
re-exports them. The extraction was done on purpose, so providers can be
used without the whole agent (the crate also targets wasm32; see the
`MaybeSend` shims in `base.rs`).

## Adding a provider

Counted from source; there is no single "add a provider" guide in the
clone (a doc search found only user-facing docs; see Unverified).

- OpenAI, Anthropic or Ollama compatible API, shipped in the binary: 2
  edits. Add `declarative/definitions/<name>.json` (groq.json is 70 lines,
  mostly the model list) and add `<name>,` to the
  `expose_declarative_providers!` list in `oi-kit-providers/src/declarative.rs`
  (the macro in `declarative/macros.rs` does `include_str!` and exposes
  `create`). `register_declarative_providers`
  (`goose/src/config/declarative_providers.rs:414`) then registers every
  fixed config with no further wiring.
- Same, but for an end user: 0 code. Drop one JSON file in
  `custom_providers/` (loaded at startup and by `refresh_custom_providers`,
  `init.rs:248`); documented in `documentation/docs/getting-started/providers.md`
  around line 424-700.
- Native API provider with its own quirks (xAI, OpenRouter): one new file
  of 90-120 lines (`xai.rs`, `openrouter_def.rs`) implementing
  `ProviderDescriptor` and `ProviderDef`, reusing a shared engine
  (`OpenAiCompatibleProvider`, `OpenRouterProvider`); plus `pub mod` in
  `providers/mod.rs` and one `registry.register...` line in `init.rs`.
  About 3 files. Optional `inventory::registrations` entry for model
  refresh.
- CLI wrapper: a new file of 490 (`gemini_cli.rs`) to 1782
  (`claude_code.rs`) lines that spawns the tool, builds argv, parses its
  JSON lines into `Message`s and maps exit codes to `ProviderError`; plus
  `mod.rs` and `init.rs`; plus a config accessor for the command path
  (`get_gemini_cli_command`, in `config/`). About 4 files, and the stream
  parser is hand-written per tool.
- ACP CLI: `claude_acp.rs` is a thin definition (about 100 lines of
  metadata plus an `AcpProviderConfig`) around the shared `AcpProvider`.
  About 3 files, with no parser to write, but the tool must speak ACP
  (or have an adapter, e.g. `claude-agent-acp`).

Contributor tests are not required by the tier; the per-provider unit tests
inside each file are optional, and the live integration test
`goose/tests/providers.rs` has one `test_<name>_provider` function per
provider (e.g. line 785 for OpenAI) that runs only when credentials exist.

## Catalog/config

- Static metadata lives in `ProviderMetadata` returned by each type, and in
  the JSON for declarative ones. `ModelInfo` carries context limit, cost,
  reasoning flag and vision support.
- A bundled `CanonicalModelRegistry` (`oi-kit-provider-types/src/canonical*`)
  maps provider model names to canonical model data (context, price,
  reasoning); `known_models_from_registry("xai")` is used in `xai.rs`.
  Provider-specific ids are mapped with `map_to_canonical_model`.
- Setup UX is data: `ProviderSetupMetadata::api_key(group)` and
  `::cli_agent(binary, aliases)` (`canonical/catalog.rs:238,249`) tell
  clients how to present the provider (category, method, group).
- Dynamic model lists: `fetch_supported_models` plus
  `fetch_recommended_models` (filtered by the canonical registry);
  declarative `dynamic_models` chooses live `/models` versus the static
  list.
- Registry is keyed by string name; there is no compile-time enum of
  providers. Deprecated providers carry `ProviderDeprecation`
  (e.g. `gemini-cli` points to `gemini_oauth`).

## Auth

- Secrets are read by `ProviderDef::from_env` from
  `Config::global().get_secret("XAI_API_KEY")` (`config/base.rs:957`), which
  is the keyring or environment backed store. Non-secret settings use
  `get_param`. Declared in `ConfigKey` so the UI can prompt for them.
- The `ApiClient` takes an `AuthMethod` (e.g. `BearerToken`) and extra
  headers (`oi-kit-providers/src/api_client.rs`).
- OAuth: `configure_oauth` on the trait; `oauth.rs`, `oauth_device_flow.rs`,
  `gemini_oauth.rs`, `chatgpt_codex.rs`, `xai_oauth.rs`.
- Declarative providers can fetch a credential by running a command
  (`AuthConfig`, `declarative.rs:~125`): run directly, never via a shell,
  cached for `refresh_interval` (default 3600 s), refreshed again after an
  auth failure; mutually exclusive with `api_key_env`
  (`validate_auth`). Test: `goose/tests/custom_provider_command_auth_test.rs`.
- CLI providers rely on the tool's own login. Goose stores only the
  command path (`GEMINI_CLI_COMMAND`). It does not read or manage the CLI's
  tokens, and has no concept of several accounts for one provider.

## Errors & limits

- One `ProviderError` enum for every backend, including `Authentication`,
  `ContextLengthExceeded`, `RateLimitExceeded { retry_delay }`,
  `CreditsExhausted { top_up_url }`, `Refusal`, `ServerError`,
  `NetworkError`, `NotConfigured`, `EndpointNotFound`.
- HTTP mapping is centralized: `http_status.rs:277 map_http_error`
  (401/403 to Authentication, 402 to CreditsExhausted, 429 to
  RateLimitExceeded with parsed retry delay, 413 and context-shaped 400s to
  ContextLengthExceeded, 5xx to ServerError).
- Retry is a shared policy: `RetryConfig` (`retry.rs`; 3 retries, 1 s
  initial, x2 backoff, 30 s cap; `transient_only` option) and
  `retry_operation`, with `Provider::retry_config()` as the override hook.
- CLI providers map errors by hand: `cli_common.rs:error_from_event` turns
  an error event into `ContextLengthExceeded` when the text contains
  "context window exceeded", otherwise `RequestFailed`; a non-zero exit
  becomes `RequestFailed("... exit code N: <stderr>")` (`gemini_cli.rs`
  stream). There is no sign-out or rate-limit classification for CLI
  tools in the code I read. Provider-limit failover to another account is
  not present in the files read (unverified beyond them).

## Streaming & tools

- Normalized output is goose's own `Message` with `MessageContent` blocks
  (text, tool request, thinking...), tracking MCP's `rmcp` types. The
  stream yields `(Option<Message>, Option<ProviderUsage>)`; `collect_stream`
  (`base.rs:432`) coalesces chunks and has many unit tests (lines 906-1100).
- Tools are passed to `stream` as `rmcp::model::Tool` and each API format
  module converts them to the wire format (`oi-kit-providers/src/openai`,
  `anthropic`, `google`, `formats/`). Tool calls return as complete
  message content, not deltas.
- `toolshim` (`goose/src/providers/toolshim.rs`) emulates tool calling for
  models without it; enabled per provider or model config.
- CLI providers ignore `tools` (`_tools` in `gemini_cli.rs`). They declare
  `RUNS_OWN_TOOL_LOOP = true` where the tool runs the loop, so
  `agents/services.rs:455-470` drops goose's stdio and HTTP MCP extensions
  for that session and hands the tool its own MCP servers instead.
  `manages_own_context` is true for them. So a CLI provider is a black box
  that returns finished text and usage; Goose does not control its tool
  steps. `claude_code.rs` additionally keeps a persistent child with
  bidirectional stream-json and a `PermissionRouting::ActionRequired`
  approval path (`claude_code.rs:736`).
- Session handling: `provider_session_id()` and `resume()` on the trait let
  a CLI session id be reused (Gemini: `-r <session>`).

## Testing

- Unit tests live next to each provider (xai.rs asserts catalog metadata;
  gemini_cli.rs spawns a recording fake CLI script on unix and asserts the
  prompt goes over stdin; `http_status` and `openai_compatible.rs` use
  wiremock for status mapping and decoding).
- `init.rs` tests assert registry wiring for several providers.
- Live matrix: `goose/tests/providers.rs` runs one parametrized scenario set
  (`test_basic_response`, `test_tool_usage`, `test_context_length_exceeded_error`,
  image support, model switch, thinking effort, permissions, smart approve)
  over each provider via `ProviderTestConfig`; it needs real credentials
  and records pass, skip or fail per provider (`TestReport`).
- `TestProvider` records and replays provider output keyed by an input hash
  (`testprovider.rs`), used for fixtures without network.
- ACP has its own test suite (`goose/tests/acp_*`) and
  `goose-test-support`.
- Declarative JSON is validated at load (`validate_auth`); no schema file
  or per-JSON CI test was found (unverified).

## Strengths

- One trait for API and CLI backends, with two capability flags instead of
  a second abstraction. Directly matches Leverage's "one abstraction for
  both kinds" scope.
- The long tail of API providers costs almost no code: 57 shipped JSON providers, and
  users can add their own without a build. The engines (OpenAI, Anthropic,
  Ollama wire formats) are where the code lives.
- Metadata is data: config keys, setup UX, models and deprecation are
  returned by `metadata()` so a UI renders onboarding with no
  per-provider code.
- Single error taxonomy and centralized HTTP-to-error mapping and retry.
- Contract-style live test matrix runs the same scenarios against every
  provider.
- Provider code extracted into reusable crates with the canonical model
  registry shared.
- ACP gives a protocol-level way to add CLI agents without a parser.

## Weaknesses

- Registration is still a hand-edited list: `init.rs` has about 40
  `registry.register...` lines and `mod.rs` a long `pub mod` list; native
  providers need edits in 3-4 places. The declarative macro list is also a
  manual list.
- The CLI path is lossy: `stream` takes `tools` but CLI wrappers ignore
  them; the CLI's own tool loop is invisible, so tool-level approval,
  criteria and audit cannot be done by the host except through
  `PermissionRouting` (Claude Code) or ACP.
- CLI wrappers are large and tool-specific (490-1782 lines each) with
  hand-written stream parsers and ad hoc error strings; no shared
  classification of limit or sign-out.
- Several of the CLI providers are marked deprecated in docs and metadata
  in favor of ACP or API providers, which signals that the wrapper-per-CLI
  model did not scale (docs `cli-providers.md` warning, `gemini_cli.rs`
  `.deprecated(...)`).
- Trait is wide (about 25 methods, many defaults) and carries
  product features (goose mode, thinking effort, permissions), so it is not
  a minimal contract.
- Credentials are one key per provider; no multi-account rotation.
- Compile-time registration means a new built-in needs a rebuild, apart
  from JSON.

## Lessons for Leverage

1. Keep one `Provider` abstraction with two construction kinds (login/CLI
   and API token). Leverage already names these `credential_providers`
   kinds in `api/contract/registry.json`, so the new abstraction maps
   cleanly.
2. Copy the declarative tier. Most API providers differ only by base URL,
   key variable, models and engine. A JSON descriptor plus a few engines
   (OpenAI-compatible, Anthropic, Gemini) would add OpenRouter, xAI API
   and others with no Swift code, and let the owner add an endpoint
   without a release. Leverage's registry JSON is the natural home.
3. Express the CLI/API difference as capability flags (`runs_own_tool_loop`,
   `session_bound`) read by the host loop, not as separate code paths.
4. Do better than Goose on CLI wrappers: make a spec that declares argv
   template, stream format and error patterns, and share one parser and
   one limit/sign-out detector. Leverage already has per-provider detectors
   and `ToolDriver.swift`; Goose shows the cost of leaving the parsing
   per-file.
5. Keep metadata (config keys, setup steps, models, deprecation) in the
   descriptor so the Mac app and API can render Credentials and Connect
   from data.
6. Copy the cross-provider live matrix: one scenario suite run over every
   provider, with stand-in tools and recorded replays for CI (Leverage's
   `LEVERAGE_TOOL_DIR` stand-ins already fit; `TestProvider` shows the
   record/replay idea).
7. Avoid the manual central list where possible: derive registration from
   the descriptor files, and have a registry check (like Leverage's
   `check_registry.py`) fail when a descriptor and the list disagree.
8. Goose's single-key auth and absent CLI sign-out/limit classification are
   gaps Leverage already covers (multi-account handoff, detectors); keep
   them in the abstraction rather than adopting Goose's error model alone.
9. A task-run host that must verify criteria (as Leverage does) cannot treat
   a CLI as an opaque black box returning text; plan for an ACP-like or
   MCP-like channel for tool and approval events.

## Evidence

Read from the clone (`d7c357e`, github.com/block/goose, `main`):

- `crates/oi-kit-provider-types/src/base.rs` (Provider, MessageStream,
  ProviderMetadata, ConfigKey, collect_stream, PermissionRouting)
- `crates/oi-kit-provider-types/src/errors.rs`, `retry.rs`
- `crates/oi-kit-providers/src/lib.rs`, `declarative.rs`,
  `declarative/macros.rs`, `declarative/definitions/groq.json` (57 JSON
  files), `openai_compatible.rs`, `http_status.rs`
- `crates/goose/src/providers/mod.rs`, `base.rs`, `init.rs`,
  `provider_registry.rs`, `custom_provider_config.rs`, `xai.rs`,
  `openrouter_def.rs`, `gemini_cli.rs`, `claude_code.rs` (flags only),
  `claude_acp.rs`, `cli_common.rs`, `provider_test.rs`, `testprovider.rs`
- `crates/goose/src/config/declarative_providers.rs`
- `crates/goose/src/acp/provider.rs` (AcpProviderConfig)
- `crates/goose/src/agents/services.rs:455-470`
- `crates/goose/tests/providers.rs`
- `documentation/docs/getting-started/providers.md`,
  `documentation/docs/guides/cli-providers.md`

## Unverified

- No contributor guide for adding a provider was found; file counts above
  are inferred from existing providers, not from official instructions.
- How `inventory` registrations are used end to end (model refresh) was not
  read in depth.
- Internals of `AcpProvider`, `claude_code.rs` beyond its flags,
  `codex.rs` and `cursor_agent.rs` were not read line by line.
- Whether any CI test validates every shipped JSON definition.
- Whether Goose has account rotation or limit failover elsewhere in the
  agent code (not found in the provider files read).
- The `oi-kit-*` crates being separately published and wasm-targeted is
  inferred from `lib.rs`, shims and CHANGELOG files.
