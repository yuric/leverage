# Coder agentapi and the Agent Client Protocol: provider architecture

This report describes how coder/agentapi and the Agent Client Protocol (ACP)
drive many agent CLIs, read from source for the lessons Leverage can take.

Sources were shallow clones taken 2026-11-30: coder/agentapi at `7c468d5`
and agentclientprotocol/agent-client-protocol at `927e318` (last commit
2026-11-26). Paths below are relative to those clones, prefixed `agentapi:`
or `acp:`. Nothing in either clone was built or run.

## Architecture idea

Two different ideas sit side by side, and the difference is the lesson.

1. **agentapi, PTY transport (the default).** One HTTP server wraps any
   CLI by running it in a terminal emulator, typing the prompt as
   keystrokes, and diffing the screen to find the reply. The "provider"
   is only an `AgentType` string. All per-agent knowledge is screen-scraping
   heuristics selected by `switch agentType` statements in `lib/msgfmt/`.
   There is no provider interface; a provider is a row in several
   switches plus golden screen captures.
2. **agentapi, ACP transport (experimental, `--experimental-acp`).** The
   server spawns the agent as an ACP subprocess and talks JSON-RPC. This
   path has no per-agent code at all: the same `ACPAgentIO` serves any
   agent that speaks ACP (`agentapi:x/acpio/acpio.go`).
3. **ACP, the protocol.** A host (Client) drives any agent (Agent) through
   one JSON-RPC 2.0 contract over stdio: `initialize` with capability
   negotiation, `authenticate`, `session/new`, `session/prompt`,
   `session/update` notifications for streaming, `session/request_permission`,
   `session/cancel`. Per-agent difference moves out of the host and into an
   adapter process that the agent vendor (or community) ships, such as the
   Claude and Codex adapters listed in `acp:docs/get-started/agents.mdx`.

The core idea is "move the provider boundary to a wire protocol": the host
holds one client implementation, and adding a provider means adding a
subprocess launch line, not host code. The cost is that someone must write
and maintain the adapter.

## Key abstractions

- `AgentType` string enum and `agentTypeAliases` map
  (`agentapi:cmd/server/server.go` lines 30 to 77; `agentapi:lib/msgfmt/msgfmt.go`).
- `screentracker.Conversation` interface: `Messages`, `Send`, `Start`,
  `Status`, `Text`, `SaveState` (`agentapi:lib/screentracker/conversation.go`).
  Two implementations: `PTYConversation`
  (`agentapi:lib/screentracker/pty_conversation.go`, 767 lines) and
  `ACPConversation` (`agentapi:x/acpio/acp_conversation.go`).
- `screentracker.AgentIO` interface: `Write([]byte)`, `ReadScreen() string`.
  Implemented by `termexec.Process` and `acpio.ACPAgentIO`.
- `Emitter` interface (`EmitMessages`, `EmitStatus`, `EmitScreen`,
  `EmitError`) feeding the SSE stream.
- `Transport` enum `pty | acp` (`agentapi:lib/httpapi/models.go`), chosen by
  one flag in `agentapi:cmd/server/server.go` (lines 160 to 190).
- ACP: `Agent` and `Client` method sets, versioned in
  `acp:schema/v1/meta.json` (`initialize`, `authenticate`, `session/new`,
  `session/load`, `session/prompt`, `session/cancel`, `session/set_mode`,
  `session/set_config_option`, `session/list`, and client-side
  `session/request_permission`, `session/update`, `fs/*`, `terminal/*`,
  `elicitation/*`). Schema is generated from Rust types
  (`acp:agent-client-protocol-schema`, `acp:schema/v1/schema.json`).

```mermaid
flowchart LR
  C[HTTP client / chat UI] --> S[agentapi httpapi server]
  S --> V{Conversation}
  V -->|pty transport| P[PTYConversation]
  P --> M[msgfmt switch on AgentType: claude, codex, aider, goose, ...]
  P --> T[termexec PTY] --> A1[Any CLI]
  V -->|acp transport| Q[ACPConversation]
  Q --> I[ACPAgentIO JSON-RPC client]
  I -->|stdio| A2[ACP agent or adapter]
  A2 --> L[LLM provider]
```

## Adding a provider

**agentapi, PTY path (verified by grep for `opencode`).** One new agent type
touches these files, because the type is threaded through switches:

1. `agentapi:cmd/server/server.go`: constant, alias entry(ies).
2. `agentapi:lib/msgfmt/msgfmt.go`: `AgentType` constant, `RemoveUserInput`
   branch if needed, `FormatAgentMessage` case.
3. `agentapi:lib/msgfmt/agent_readiness.go`: case in
   `IsAgentReadyForInitialPrompt`.
4. `agentapi:lib/msgfmt/format_tool_call.go`: case in `FormatToolCall`.
5. `agentapi:lib/msgfmt/message_box.go`: agent-specific input-box remover
   when the TUI differs.
6. `agentapi:lib/screentracker/diff.go`: agent-specific header skipping
   (opencode only).
7. Golden captures under `agentapi:lib/msgfmt/testdata/{format,initialization}/<agent>/`
   and tests in `msgfmt_test.go`, `agent_readiness_test.go`,
   `cmd/server/server_test.go`.
8. `agentapi:chat/src/components/chat-provider.tsx`: TS union and display
   name; plus `README.md`.

That is about 8 source files plus test data, all in the core. A generic
fallback exists (`AgentTypeCustom`, `isGenericAgentReadyForInitialPrompt`), so
an unknown CLI works without edits but with weaker detection.

**agentapi, ACP path.** Zero files in agentapi: run
`agentapi server --experimental-acp -- <acp-agent-command>`
(`agentapi:cmd/server/server.go`). The adapter is out of tree.

**ACP agent.** A vendor writes an ACP server (SDKs listed in
`acp:docs/libraries/`) and registers it in the ACP registry repository by
adding an `agent.json` (`acp:docs/get-started/_registry_agents.mdx`). Hosts
fetch `https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json`.
The registry repo itself was not cloned, so its schema is unverified.

## Catalog/config

- agentapi has no catalog: the alias map in `cmd/server/server.go` is the
  whole registry, compiled in.
- ACP has a hosted registry (JSON with distribution data for install),
  described in `acp:docs/get-started/_registry_agents.mdx` and
  `acp:docs/rfds/acp-agent-registry.mdx`. `acp:docs/get-started/agents.mdx`
  lists about 50 agents; `clients.mdx` about 186 entries.
- Capabilities are the runtime catalog: `agentCapabilities`
  (`loadSession`, `promptCapabilities`, `mcpCapabilities`,
  `auth.logout`) and `clientCapabilities` negotiated at `initialize`; an
  omitted capability means unsupported
  (`acp:docs/protocol/v1/initialization.mdx`).
- Model and mode choice: `session/set_mode` and `session/set_config_option`
  (`acp:docs/protocol/v1/session-config-options.mdx`).
- LLM routing is a draft RFD, not shipped: `providers/list`,
  `providers/set`, `providers/disable` to let a client redirect an agent's
  LLM endpoint (`acp:docs/rfds/custom-llm-endpoint.mdx`, revision history
  through 2026-04-19). Before it, provider config is "environment variables
  or agent-specific config files" per the RFD's own status quo section.

## Auth

- agentapi: none of its own. Sign-in is the CLI's business; the PTY path
  cannot detect a signed-out CLI except by screen text. No credential code
  was found in `agentapi:lib` or `agentapi:x`.
- ACP: agents advertise `authMethods` at `initialize`. Type `agent` means
  the host calls `authenticate(methodId)`; type `terminal` means the host
  launches the agent program interactively (with given `args`/`env`) and
  reconnects, gated by `clientCapabilities.auth.terminal`. Optional
  `logout` method. Error `-32000` signals authentication required
  (`acp:docs/protocol/v1/authentication.mdx`, `error.mdx`).
- ACP security page: the Client should identify the agent from its own
  launch config, not self-reported `agentInfo`; permission requests are
  advisory (`acp:docs/protocol/v1/security.mdx`).
- Tokens never cross the protocol; the agent holds its own credentials.
  The credential-injection RFD above is the only movement in that
  direction.

## Errors and limits

- agentapi has no limit or retry handling (grep for rate-limit terms in
  `lib`, `cmd`, `x` found nothing). The PTY path surfaces
  `EmitError(message, warning|error)` for its own faults only
  (`conversation.go`). `ACPConversation.Send` returns the underlying prompt
  error; status goes `running` then stable.
- ACP errors are JSON-RPC codes: `-32700`, `-32600`, `-32601`, `-32602`,
  `-32603`, standard; `-32800` cancelled, `-32000` auth required,
  `-32002` resource not found; unknown codes must be treated as generic
  failure (`acp:docs/protocol/v1/error.mdx`). There is no standard code for
  rate limit, quota, or provider outage. A turn ends with `StopReason`:
  `end_turn`, `max_tokens`, `max_turn_requests`, `refusal`, `cancelled`
  (`acp:docs/protocol/v1/prompt-turn.mdx` lines 614 to 630).

## Streaming and tools

- PTY: no structured stream. The server snapshots the screen, waits for
  `stableSnapshotsThreshold` unchanged snapshots, diffs against the screen
  before the user message, strips echo and input box
  (`msgfmt.RemoveUserInput`), and extracts tool calls by text patterns
  (`FormatToolCall`, which only strips the Coder `report_task` call).
- ACP: `session/update` notifications carry `agent_message_chunk`,
  `tool_call`, `tool_call_update` with `kind` (read, edit, delete, move,
  search, execute, think, fetch, switch_mode, other) and `status`
  (pending, in_progress, and terminal states) per
  `acp:docs/protocol/v1/tool-calls.mdx`. `session/prompt` blocks until the
  turn ends. Cancellation is the `session/cancel` notification.
- agentapi flattens ACP back to text: `acpClient.SessionUpdate` appends
  `[Tool: kind] title` strings to the response and ignores everything but
  text chunks (`agentapi:x/acpio/acpio.go`). It auto-approves every
  permission request (`RequestPermission` returns option `allow`), and its
  `fs/*` and `terminal/*` handlers are empty stubs. The file's own
  comment says "Phase 1".

## Testing

- PTY: golden screen captures per agent in `agentapi:lib/msgfmt/testdata/`
  (11 agent directories under `format` and `initialization`), table tests in
  `msgfmt_test.go`, a 1776-line `pty_conversation_test.go`, and
  `agentapi:e2e/` with a scripted echo agent (`echo.go`) driven by JSON
  scripts. Real CLIs are not run in tests; captures are recorded by hand.
- ACP: `e2e/acp_echo.go` is an in-process ACP agent for tests;
  `x/acpio/acp_conversation_test.go` (591 lines) uses a fake clock
  (`quartz`).
- Protocol: a separate Test Compatibility Kit (acp-tck, not cloned) launches
  an agent over stdio and reports pass, fail, and not-applicable per spec
  citation; the docs call it experimental
  (`acp:docs/libraries/testing.mdx`).

## Strengths

- The ACP path makes provider count a deployment concern: host code is
  fixed at about 500 lines (`acpio.go` 232, `acp_conversation.go` 292).
- Capability negotiation and an omitted-means-unsupported rule allow
  additive evolution without breaking hosts.
- Auth, permission, cancel, tool kind and status are first-class protocol
  concepts, so a host UI renders any agent uniformly.
- Schema generated from one source with a TCK gives a real conformance
  story.
- agentapi's shared `Conversation` and `AgentIO` interfaces let two
  transports coexist behind one HTTP API.
- Large ecosystem: roughly 50 listed agents and 186 clients.

## Weaknesses

- agentapi's PTY path is the opposite of decoupled: every provider edits
  about 8 core files and depends on fragile screen patterns that break when
  a vendor changes its TUI. Golden captures freeze one version.
- agentapi's ACP path is experimental, loses state persistence
  (`server.go` rejects `--experimental-acp` with save or load state), drops
  structured tool data, and auto-approves permissions.
- ACP covers CLI-shaped agents only. It does not cover a plain API
  provider: nothing in it runs an agent loop, so something must wrap
  OpenRouter or a vendor API in an ACP adapter (an example is listed:
  acp-llm-adapter for DeepSeek, GLM and Groq in `agents.mdx`) and own the
  loop, tools and retries.
- No standard rate-limit, quota, usage-window or sign-out signal. Leverage's
  hand-off depends on exactly those.
- Adapters for Claude and Codex are third-party or vendor-maintained
  processes, adding a dependency and a version-skew surface. Spec is
  moving (v1 and v2 trees, many RFDs).
- No credential or model-catalog standard yet (draft RFD only).

## Lessons for Leverage

1. Keep one provider contract, and make the host talk to a narrow
   interface (`AgentIO` plus `Conversation`) so transports are
   interchangeable. Leverage's `ToolDriver` already plays this role for
   CLIs; an API provider would be a second implementation of the same
   interface, not a special case.
2. Do not copy agentapi's `switch agentType` pattern. Its cost is
   observable in the 8-file change list. Put per-provider facts (readiness,
   limit text, sign-out text, usage reader, model list) behind one
   registered spec per provider, selected by the registry.
3. Adopt ACP as an optional transport, not the abstraction. An ACP
   provider would cost zero Swift per agent for those that ship an adapter,
   but Leverage still needs its own limit and sign-out detectors, because
   ACP defines none. Use ACP's capability negotiation idea for Leverage's
   own spec (declare what each provider supports; absent means no).
4. Borrow ACP's vocabulary for the normalized event stream: message chunk,
   tool call with kind and status, permission request, stop reason. It is a
   proven shape and would let a future ACP transport map one to one.
5. Model auth as capability: `agent` (provider handles it), `terminal`
   (open an interactive login), plus Leverage's existing API token kind.
6. Add a normalized "limit reached" and "signed out" stop reason of
   Leverage's own, since ACP's `StopReason` and error codes lack them.
7. Test with a scripted echo provider and golden replies per provider
   (agentapi's `e2e/echo.go` plus `testdata`, matching Leverage's
   `mac/Tests/StandIns/`), plus a conformance suite every provider must
   pass, in the spirit of the TCK.
8. Do not auto-approve permissions as agentapi does; route them into
   Leverage's Questions and approvals.

## Unverified

- Contents of the ACP registry repository and its `agent.schema.json`
  (not cloned; only referenced from docs).
- The Claude and Codex ACP adapters' behavior, completeness, and whether
  they surface limits or sign-out (not cloned).
- acp-go-sdk internals (the Go SDK agentapi imports); only its use was read.
- Whether any current ACP agent reports rate-limit data through `_meta`
  or extensions (extensibility.mdx was not read in full).
- The acp-tck coverage and the status of the Streamable HTTP transport
  mentioned in `transports.mdx`.
- The statement that agentapi's ACP mode is stable enough for production:
  the flag name and README call it experimental; not tested.
- agentapi's SSE and OpenAPI layers were not read beyond field names.

## Evidence

- `agentapi:AGENTS.md`, `agentapi:go.mod` (imports `coder/acp-go-sdk` v0.6.3)
- `agentapi:cmd/server/server.go` (agent aliases, ACP flag, transport choice)
- `agentapi:lib/screentracker/conversation.go`, `pty_conversation.go`, `diff.go`
- `agentapi:lib/msgfmt/msgfmt.go`, `agent_readiness.go`, `format_tool_call.go`,
  `message_box.go`, `testdata/`
- `agentapi:lib/httpapi/models.go`, `setup.go`, `server.go` (lines 264 to 270
  choose the conversation by transport)
- `agentapi:x/acpio/acpio.go`, `acp_conversation.go`
- `agentapi:e2e/acp_echo.go`, `echo.go`, `testdata/`
- `agentapi:chat/src/components/chat-provider.tsx`
- `acp:schema/v1/meta.json`
- `acp:docs/protocol/v1/{initialization,authentication,error,transports,
  prompt-turn,tool-calls,session-config-options,security}.mdx`
- `acp:docs/rfds/custom-llm-endpoint.mdx`, `acp-agent-registry.mdx`
- `acp:docs/get-started/{agents,clients,registry,_registry_agents}.mdx`
- `acp:docs/libraries/testing.mdx`, `acp:AGENTS.md`
