# Vibe Kanban: how it handles many coding-agent providers

This report records, from source, how BloopAI/vibe-kanban structures support for many coding-agent CLIs, as research input for Leverage's provider abstraction.

Source read: shallow clone of `https://github.com/BloopAI/vibe-kanban`, commit
`3918b339571d899a84d93dc2889888b96670776f`. All paths below are relative to
that repository. Nothing in the clone was built or run.

## Architecture idea

Vibe Kanban (VK) is a Rust workspace. Its providers are called
**executors** and live in one crate, `crates/executors`. The pattern is a
**closed enum plus one trait**, with the trait dispatched by the
`enum_dispatch` macro:

- `CodingAgent` (`crates/executors/src/executors/mod.rs`) is an enum with one
  variant per agent: `ClaudeCode`, `Amp`, `Gemini`, `Codex`, `Opencode`,
  `CursorAgent`, `QwenCode`, `Copilot`, `Droid`, `AcpServer`, plus a
  feature-gated `QaMock`. Each variant holds a struct that is also that
  agent's user-editable configuration (for example `Gemini { append_prompt,
  model, yolo, cmd, approvals }`, `executors/gemini.rs`).
- `StandardCodingAgentExecutor` is an `async_trait` that every variant
  implements. `#[enum_dispatch(CodingAgent)]` generates the forwarding, so
  callers hold a `CodingAgent` and call trait methods with no `dyn` and no
  hand-written match.
- Configuration is data. `crates/executors/default_profiles.json` (embedded
  with `include_str!` in `profile.rs`) maps executor name to named variants
  (`DEFAULT`, `PLAN`, ...), and each variant is a serialized `CodingAgent`
  struct. The user's `profiles.json` overrides are merged over the defaults
  (`docs/configuration-customisation/agent-configurations.mdx`).
- The unit of work is a **spawned child process**. `spawn` returns
  `SpawnedChild { child, exit_signal, cancel }`. VK does not call model APIs
  for these agents; it launches the agent's own CLI and then **normalizes the
  CLI's output** into a common conversation format in a separate step
  (`normalize_logs`).
- Beyond the closed enum there is an open door: `AcpServer` is one variant
  that runs any agent published in the Agent Client Protocol registry
  (`executors/acp_server.rs`, `executors/acp/registry.rs`). Its identity is a
  `registry_id` string, so many agents share one variant and one code path.

Net effect: three ways to be a provider, from most to least code: a native
executor with its own protocol client and log parser (Claude, Codex,
OpenCode, Cursor, Droid, Copilot, Amp), a thin ACP wrapper around a shared
harness (Gemini, Qwen), or a data-only registry entry (`AcpServer`).

```mermaid
flowchart LR
  P[default_profiles.json + user profiles.json] --> CFG[ExecutorConfigs]
  CFG -->|get_coding_agent_or_default| CA{{CodingAgent enum}}
  CA -->|enum_dispatch| T[StandardCodingAgentExecutor trait]
  T --> N1[Claude / Codex / OpenCode / Cursor / Droid / Amp: own client + parser]
  T --> N2[Gemini / Qwen / Copilot: AcpAgentHarness]
  T --> N3[AcpServer: registry_id from ACP registry]
  N1 & N2 & N3 -->|spawn| SC[SpawnedChild: process + exit_signal + cancel]
  SC --> RAW[raw stdout/stderr in MsgStore]
  RAW -->|normalize_logs| NE[NormalizedEntry stream]
  NE --> UI[Web UI + DB]
```

## Key abstractions

| Name | File | Responsibility |
| --- | --- | --- |
| `CodingAgent` | `executors/mod.rs` | Closed enum of every agent; the config struct is the variant payload. |
| `StandardCodingAgentExecutor` | `executors/mod.rs` | The provider trait: `spawn`, `spawn_follow_up`, `spawn_review`, `normalize_logs`, `default_mcp_config_path`, `get_availability_info`, `discover_options`, `get_preset_options`, `apply_overrides`, `use_approvals`, `get_setup_helper_action`. |
| `BaseCodingAgent` | `executors/mod.rs` | A `String` newtype key ("CLAUDE_CODE", ...). Deliberately a string so registry agents can mint keys at runtime. |
| `ExecutorConfigs`, `ExecutorProfile`, `ExecutorProfileId`, `ExecutorConfig` | `profile.rs` | Profile store (executor -> variant -> `CodingAgent`); `ExecutorConfig` is the per-run override object (model_id, agent_id, reasoning_id, permission_policy). |
| `CommandBuilder`, `CmdOverrides`, `CommandParts` | `command.rs` | Builds the CLI command line (`npx -y pkg@version` + params); user overrides `base_command_override`, `additional_params`, `env`. |
| `ExecutionEnv` | `env.rs` | Environment and repo context passed to every spawn. |
| `SpawnedChild`, `ExecutorExitSignal`, `CancellationToken` | `executors/mod.rs` | Process handle, agent-initiated exit signal, container-initiated graceful cancel. |
| `NormalizedEntry`, `NormalizedEntryType`, `ToolStatus`, `ActionType` | `logs/mod.rs` | The common transcript model every executor must produce. |
| `MsgStore` | `crates/utils` (imported as `workspace_utils::msg_store`) | Stream of raw log lines that normalizers read and patch into entries. |
| `ExecutorApprovalService` | `approvals.rs` | Trait the host implements; executors call it to ask the owner to approve a tool or answer a question. |
| `ModelSelectorConfig`, `ModelInfo`, `ReasoningOption`, `PermissionPolicy` | `model_selector.rs` | Uniform description of selectable models, reasoning levels, agents and permission modes. |
| `ExecutorDiscoveredOptions` | `executor_discovery.rs` | Result of `discover_options` (models, slash commands, loading flags, `models_complete`). |
| `BaseAgentCapability` | `executors/mod.rs` | `SessionFork`, `SetupHelper`, `ContextUsage`. |
| `AvailabilityInfo` | `executors/mod.rs` | `LoginDetected`, `InstallationFound`, `NotFound`. |
| `AcpAgentHarness` / `AcpAgentHarnessV2` | `executors/acp/harness.rs`, `harness_v2.rs` | Shared ACP client runtime reused by several agents. |

## Adding a provider

Verified touch points from a grep for the Qwen executor (the simplest
recent native wrapper) outside its own file: the list below is what
mentions Qwen anywhere in the repository.

Backend, required:

1. New file `crates/executors/src/executors/<name>.rs`: config struct with
   serde, TS and JsonSchema derives, `build_command_builder`, and a
   `StandardCodingAgentExecutor` impl (Qwen is 210 lines, Gemini 236).
2. `crates/executors/src/executors/mod.rs`: `pub mod`, `use`, a `CodingAgent`
   variant, a `BaseCodingAgent::<name>()` constructor, an entry in
   `BaseCodingAgent::builtins()`, and an arm in `capabilities()` (the
   `match` is exhaustive, so the compiler forces this) and optionally
   `get_mcp_config()` (which has a `_` fallback).
3. `crates/executors/default_profiles.json`: a `DEFAULT` profile entry. A
   unit test (`base_agent_names_match_coding_agents`, `mod.rs`) fails if a
   builtin has no default profile.
4. `crates/executors/src/mcp_config.rs`: mentions Qwen, so MCP-config
   handling may need an arm.
5. `crates/server/src/bin/generate_types.rs` and generated `shared/types.ts`:
   TypeScript types are generated by `ts-rs`; `pnpm generate-types:check`
   (`package.json`) enforces they are current.

Outside the crate, also mentioning Qwen: `crates/mcp/src/task_server/tools/task_attempts.rs`,
`packages/web-core/src/shared/components/AgentIcon.tsx`, and docs
(`docs/settings/agent-configurations.mdx`,
`docs/configuration-customisation/agent-configurations.mdx`,
`docs/integrations/vibe-kanban-mcp-server.mdx`).

Count: about 1 new file and 4 edited Rust/JSON files in the executors crate,
1 generated types file, 1 MCP tool file, 1 frontend icon file, plus docs.
Roughly 8 to 10 files for a thin wrapper. A native protocol agent such as
Claude or Codex adds thousands of lines (`claude.rs` 3,290 lines;
`codex/normalize_logs.rs` 2,998; `opencode/sdk.rs` 1,789).

Not config-only: a CLI agent that is not in the ACP registry needs Rust code
and a rebuild. Config-only is possible only for an agent in the ACP registry
(next section). There is no CONTRIBUTING-style checklist for adding an
executor in `AGENTS.md`/`CLAUDE.md` (they list crates only); the file list
above is inferred from grep, not from a documented procedure.

## Catalog/config

- **Profiles.** `default_profiles.json` holds only per-agent flag defaults
  (for example `"CLAUDE_CODE": {"dangerously_skip_permissions": true}`,
  `"CURSOR_AGENT": {"force": true, "model": "auto"}`). It is parsed once at
  startup (`profile.rs`, `DEFAULT_PROFILES_JSON`, panics if invalid) and
  cached in a `LazyLock<RwLock<ExecutorConfigs>>`.
  Lookup is `get_coding_agent_or_default` (`profile.rs` lines ~471-495):
  exact variant, else `DEFAULT`.
- **Variants.** Names are normalized to SCREAMING_SNAKE_CASE
  (`canonical_variant_key`). Built-in executors and `DEFAULT` cannot be
  deleted (`ProfileError::CannotDeleteExecutor`).
- **Models are not in a central catalog.** Each executor reports its own via
  `discover_options` returning `ModelSelectorConfig`. Gemini hard-codes three
  model ids in `gemini.rs`; Opencode reads models from its server
  (`opencode/models.rs`); ACP agents discover them over the protocol
  (`acp/discovery.rs`, `acp/session_config.rs`). Results are cached with an
  LRU keyed by `ExecutorConfigCacheKey` (`executors/utils.rs`,
  `executor_discovery.rs`).
- **ACP registry.** `acp/registry.rs` fetches
  `https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json`
  (5 s timeout), keeps it in memory and a disk cache, skips malformed
  entries, shows only npx-distributed agents without a built-in executor
  (`HIDDEN_IDS`). A registry agent is persisted as
  `{"KILO": {"DEFAULT": {"ACP_SERVER": {"registry_id": "kilo"}}}}`
  (test `registry_agent_round_trips_through_profiles_json`, `profile.rs`).
  This is the one genuinely data-driven provider path.
- **Pinned versions.** Built-in CLIs are launched through `npx -y` with
  pinned versions (`@google/gemini-cli@0.29.3`, `@qwen-code/qwen-code@0.9.1`).

## Auth

VK holds no provider credentials for these executors. Each CLI uses its own
login on the owner's machine. Availability and sign-in are inferred:

- `get_availability_info` per executor checks files on disk. Gemini looks for
  `~/.gemini/oauth_creds.json` (returns `LoginDetected` with the file's mtime),
  then `settings.json` or `installation_id` (`InstallationFound`)
  (`gemini.rs`). The trait default only checks the MCP config path exists.
  `get_recommended_executor_profile` (`profile.rs`) uses these results to pick
  a default agent.
- Sign-in problems surface two ways: a typed error
  `ExecutorError::AuthRequired(String)` (Codex checks
  `account.requires_openai_auth && account.account.is_none()` before starting
  a thread, `codex.rs` ~line 598), and a log entry
  `NormalizedEntryError::SetupRequired` emitted by Codex, Cursor, OpenCode and
  ACP normalizers (`codex/normalize_logs.rs` ~2576-2606,
  `cursor.rs` ~304, `opencode/normalize_logs.rs` ~304,
  `acp/normalize_logs.rs` ~97). The UI turns `SetupRequired` into a Sign in
  button via `NormalizedEntryType::NextAction { needs_setup, executor_profile_id }`.
- `BaseAgentCapability::SetupHelper` plus `get_setup_helper_action` let an
  executor offer a login script (Codex, Cursor, Copilot).
- Environment variables travel through `CmdOverrides.env` and `ExecutionEnv`.
  Claude warns when `ANTHROPIC_API_KEY` is present because billing switches
  from subscription to pay-as-you-go (`claude.rs` ~line 928).

## Errors & limits

- One error enum, `ExecutorError` (`executors/mod.rs`): `FollowUpNotSupported`,
  `SpawnError`, `ExecutableNotFound`, `AuthRequired`, `SetupHelperNotSupported`,
  `CommandBuild`, ACP registry errors, and `Json`/`Toml`/`Io` wrappers. The
  server maps it to a generic `ApiError::Executor` that reports only
  `ErrorInfo::internal("ExecutorError")` (`crates/server/src/error.rs`).
- Exit is reported through process exit plus an optional
  `ExecutorExitSignal` (oneshot of `Success` or `Failure`) so an executor
  that keeps a process alive can still end the run. Cancellation is a
  `CancellationToken` for graceful stop before kill.
- **Rate limits and quotas are not modelled.** Searching the executors crate
  for rate-limit, quota, 429 and overloaded finds only: Claude's
  `RateLimitEvent` variant, which is parsed and ignored for output
  (`claude.rs` ~912, 1960), Codex's `/status` slash command reading
  `get_account_rate_limits` for display (`codex/slash_commands.rs` ~463), and
  a Cursor test that asserts a rate-limit message is *not* classed as auth
  (`cursor.rs` ~1415). There is no retry, no fallback to another account or
  executor, and no waiting for reset. A limit appears as ordinary failed
  output. (This is the largest gap against Leverage's handoff behaviour.)
- Tool approvals use `ExecutorApprovalService` (`approvals.rs`):
  create, then block on `wait_tool_approval` or `wait_question_answer` with a
  cancellation token; statuses include approved, denied, timed out.
  Executors skip it when their permission policy is `Auto` (for example
  `yolo` in `gemini.rs`).

## Streaming & tools

- Two-stage design. `spawn` starts the process and the host writes its raw
  stdout/stderr lines into a `MsgStore`. `normalize_logs(msg_store,
  worktree_path)` starts one or more tasks that read the store and emit
  JSON-patch updates producing `NormalizedEntry` values. The server calls it
  per execution process (`crates/services/src/services/container.rs`
  ~lines 905-1000), looking the executor up from the stored action's
  `executor_config` via `ExecutorConfigs::get_cached()`.
- The target model (`logs/mod.rs`): `NormalizedEntryType` has `UserMessage`,
  `AssistantMessage`, `ToolUse { tool_name, action_type, status }`,
  `SystemMessage`, `ErrorMessage { error_type }`, `Thinking`, `Loading`,
  `NextAction`, `TokenUsageInfo`, `UserAnsweredQuestions`. `ToolStatus` is
  `Created`, `Success`, `Failed`, `Denied`, `PendingApproval`, `TimedOut`.
  Shell commands get categorized by `shell_command_parsing::CommandCategory`.
- Each protocol has a bespoke parser: Claude stream-json
  (`claude.rs`, `claude/protocol.rs`, `claude/client.rs`), Codex app-server
  JSON-RPC (`codex/client.rs`, `codex/jsonrpc.rs`,
  `codex/normalize_logs.rs`), OpenCode over its HTTP SDK
  (`opencode/sdk.rs`, `opencode/normalize_logs.rs`), Droid, Cursor, and a
  shared ACP parser (`acp/normalize_logs.rs`, 942 lines) for Gemini, Qwen,
  Copilot and registry agents. Plain-text stderr fallbacks use
  `logs/plain_text_processor.rs` and `logs/stderr_processor.rs`.
- Token usage is surfaced only for agents with `BaseAgentCapability::ContextUsage`
  (Claude, OpenCode, Codex).
- Follow-ups: `spawn_follow_up(session_id, reset_to_message_id)`. Session
  continuity and fork are per-executor (`SessionFork` capability); ACP agents
  keep sessions under a namespace string such as `"gemini_sessions"`.
- Not an API-provider design: there is no model-over-HTTP agent loop, no
  chat-completion client, no tool-calling loop owned by VK. Tool calls are
  observed in the CLI's output, never issued by VK.

## Testing

- About 129 `#[test]`/`#[tokio::test]` attributes in `crates/executors/src`
  (grep count) across 22 files with `#[cfg(test)]`. They are unit tests on
  parsers and builders, for example `cursor_agent_deserialization` and
  `base_agent_names_match_coding_agents` (`executors/mod.rs`),
  `validate_merged_accepts_registry_agent` (`profile.rs`), and Cursor
  auth-detection tests.
- Fixtures are captured protocol data: `acp/registry_fixture.json` and
  `acp/copilot_session_fixture.json`.
- A `qa-mode` Cargo feature adds `QaMockExecutor` (`executors/qa_mock.rs`,
  454 lines), a stand-in executor used by the app for UI and flow tests
  without a real agent (`container.rs` swaps it in under `#[cfg(feature =
  "qa-mode")]`).
- `base_agent_names_match_coding_agents` is a registry-consistency test: every
  builtin must have a default profile and profile keys must equal the
  executor's own name.
- Not verified: whether CI runs any real-agent smoke test; no such test was
  found in `crates/executors`.

## Strengths

- One trait, one enum, compiler-enforced coverage: adding a variant breaks the
  build at every exhaustive `match` (for example `capabilities()`), so a
  provider cannot be half-added.
- Configuration struct doubles as profile schema, JSON Schema and TypeScript
  type (serde + schemars + ts-rs), so the settings form and the type
  definitions come from one definition and a `--check` command guards drift.
- `enum_dispatch` gives static dispatch with no `dyn` overhead and no
  hand-written forwarding.
- The ACP harness collapses Gemini, Qwen, Copilot and any registry agent onto
  one protocol runtime. Adding a registry agent is data only.
- Separating `spawn` from `normalize_logs` means a run's raw output is kept
  and can be re-normalized later with improved parsers (the server re-runs
  normalization from stored logs).
- Uniform capability and option description (`BaseAgentCapability`,
  `ModelSelectorConfig`, `PermissionPolicy`) lets one UI drive every agent.
- User overrides (`base_command_override`, `additional_params`, `env`) on
  every executor without code changes.

## Weaknesses

- Closed enum: a new native provider is a recompile of the host. No
  out-of-process or plugin provider unless it speaks ACP.
- `mod.rs` is a fan-in point. `get_mcp_config`, `capabilities`, `builtins`,
  `BaseCodingAgent` constructors are per-provider branches in shared code,
  and the string `BaseCodingAgent` can drift from the enum (guarded only by a
  test).
- Capabilities are a `match` in the enum rather than declared by each
  provider, so the provider's facts live in two places.
- Duplicated per-provider code: Gemini and Qwen repeat the same `spawn`,
  `spawn_follow_up` and approval-gating blocks (compare `gemini.rs` and
  `qwen.rs`).
- Very large provider files (`claude.rs` 3,290 lines, `codex/normalize_logs.rs`
  2,998), because normalization is bespoke per protocol.
- No limit, quota, retry, fallback or account-rotation model; errors collapse
  to `ExecutorError` and a generic API error.
- Credentials are out of scope (CLI login only), so API-key providers are
  not represented.
- Model lists are hard-coded in places (`gemini.rs`) and go stale.
- Availability detection is file-existence heuristics on the user's home
  directory per provider.
- Several touch points beyond the crate (MCP tool file, icon, docs, generated
  types), and no written add-a-provider checklist.

## Lessons for Leverage

Leverage already has the CLI side per provider (drivers, detectors, usage
readers) but spread across four Swift directories and a registry. Concrete
takeaways:

1. **One provider definition, many capabilities.** VK's single
   `StandardCodingAgentExecutor` trait is the part to copy. Leverage's
   per-provider facts (driver, limit and sign-out detector, usage reader,
   token reader) could hang off one Swift protocol or provider descriptor so a
   new provider is one folder, rather than edits in `LeverageRunner`,
   `LeverageKit/Detection`, `LeverageHelper/Readers` and
   `LeverageHelper/Tokens`.
2. **Declare capabilities in the provider, not in a central match.** VK's
   `capabilities()` match is a weakness; a provider-declared capability set
   (session fork, usage reading, setup helper, context usage) avoids it.
3. **Copy the compiler-enforced registry test.** VK's
   `base_agent_names_match_coding_agents` is the same idea as Leverage's
   `check_registry.py`: the provider list, profiles and code must agree, and a
   test or check should fail when they do not.
4. **Share a protocol harness.** VK's ACP harness serves many CLIs; a shared
   Leverage harness for "CLI that speaks a common stream or protocol" turns
   most future CLI providers into a thin config. Only worthwhile if the
   target CLIs share a protocol (ACP covers Gemini, Qwen, Copilot, Kilo and
   others).
5. **Treat the transcript model as the contract.** `NormalizedEntry` is what
   every provider must emit; define Leverage's equivalent first, then let each
   provider own a normalizer.
6. **Keep raw output and normalize separately** so parsers can improve without
   re-running work.
7. **Do not copy the gaps.** VK has no limit, sign-out handoff or credential
   model and no API-provider path. Leverage's detectors, handoff and
   credential vault should be first-class parts of the provider interface
   (limit detector, sign-out detector, usage reader, credential kind), and the
   interface must also allow a Leverage-owned agent loop for API providers,
   which VK does not have. For API providers, VK offers no pattern; look at
   the other researched projects.
8. **Separate data-only providers.** VK's registry-driven `AcpServer` is the
   model for adding an OpenAI-compatible endpoint or an ACP CLI with zero
   code: one generic provider type parameterized by data.

## Evidence

All paths are under the clone of BloopAI/vibe-kanban at commit
`3918b339571d899a84d93dc2889888b96670776f`.

- `crates/executors/src/executors/mod.rs` (enum, trait, errors, capabilities,
  tests)
- `crates/executors/src/executors/gemini.rs`, `qwen.rs`, `acp_server.rs`,
  `codex.rs`, `claude.rs`, `cursor.rs`, `opencode.rs`, `qa_mock.rs`
- `crates/executors/src/executors/acp/` (`registry.rs`, `harness.rs`,
  `harness_v2.rs`, `normalize_logs.rs`, `discovery.rs`, `session_config.rs`)
- `crates/executors/src/profile.rs`, `command.rs`, `env.rs`,
  `model_selector.rs`, `executor_discovery.rs`, `approvals.rs`,
  `logs/mod.rs`, `executors/utils.rs`
- `crates/executors/default_profiles.json`
- `crates/services/src/services/container.rs` (lookup and `normalize_logs`
  call sites)
- `crates/server/src/error.rs`, `crates/server/src/bin/generate_types.rs`
- `package.json` (`generate-types`, `generate-types:check`)
- `docs/configuration-customisation/agent-configurations.mdx`
- `AGENTS.md` (crate list only)

Unverified:

- Whether CI runs a real-agent smoke test.
- The exact full contributor file list for a new executor: derived from a grep
  of Qwen's name, not from documentation.
- The `MsgStore` implementation (`crates/utils`) was not read; its role is
  inferred from `normalize_logs` signatures and call sites.
- How the host writes raw lines into the store and the run lifecycle beyond
  the `container.rs` excerpts read.
- Whether `enum_dispatch` generated code has any runtime cost beyond a match
  (stated from the crate's documented purpose, not measured).
- Frontend behaviour beyond `AgentIcon.tsx` existing; not read.
