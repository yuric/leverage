# opencode spike: an API token through opencode, headless (Providers 2a)

This report records, from opencode's source only, how Leverage's Swift
runner can drive `opencode run` headlessly on an API token for an
OpenAI-compatible provider, as input to `harnesses/opencode.json` and an
`OpenCodeTranslation.swift`.

## Pin

- Repository: `sst/opencode` now resolves to `anomalyco/opencode`
  (`gh api repos/sst/opencode` returns `full_name: anomalyco/opencode`).
  Default branch `dev`.
- Pinned commit: `133aa055681f01e07fc1f497df3fb66bee2b91bd`
  (2026-12-01T16:51:35Z). Every link below is at this commit; `B` stands
  for `https://github.com/anomalyco/opencode/blob/133aa055681f01e07fc1f497df3fb66bee2b91bd`.
- Releases: GitHub's "latest" badge is on `v1.19.6` (2026-11-17), a
  maintenance release of the old v1 line. The newest release is `v2.4.3`
  (2026-11-29, commit `4e517ca`), which HEAD is 126 commits ahead of.
  `packages/cli/package.json` at HEAD says `2.4.3`. Everything here is the
  v2 CLI (`packages/cli`). The v1 CLI has different flags and config keys
  (`permission`, `bash`, `provider`); do not mix the two.
- Method: files read with `gh api` and raw.githubusercontent.com. Nothing
  was installed, downloaded as a binary, or run.
- Evidence labels: **source-verified** (read in code at the pin),
  **docs-only** (only the docs site in the repo at the pin says so),
  **unknown**.
- The earlier read (`research/opencode.md`, commit `cf64dc5`) still holds
  for the provider layer; the CLI and config surface it did not cover is
  what this spike reads.

## 1. Headless command

**Command.** `opencode run [message...]` "Run OpenCode with a message".
Flags: `--continue/-c`, `--session/-s`, `--fork`, `--worktree/-w`,
`--model/-m` ("format provider/model#variant"), `--agent`,
`--format default|json`, `--file/-f` (up to 100), `--title`, `--archived`,
`--thinking`, `--auto` (hidden aliases `--yolo`,
`--dangerously-skip-permissions`), and the server flags `--standalone`
and `--server <url>`. Source-verified:
`B/packages/cli/src/commands/commands.ts#L419-L469`,
`#L48-L57`, `#L15-L27`.

**Working directory.** No `--cwd`/`--dir` flag on `run`. The run uses
`process.cwd()` ("const directory = process.cwd()"), and the standalone
server child is spawned with the same cwd. Set the process's working
directory. Source-verified: `B/packages/cli/src/run/run.ts#L63`,
`B/packages/cli/src/services/standalone.ts#L15-L21`.

**Prompt.** Positional, variadic, joined with spaces. If stdin is not a
TTY: with no positional, stdin is read to EOF and is the prompt; with a
positional, a pipe or file on stdin is read in full and appended, and any
other stdin is read only if readable within 1 s
(`PIPED_INPUT_GRACE_MS = 1000`). Empty message fails: "You must provide a
message". Source-verified: `B/packages/cli/src/run/run.ts#L51-L76`,
`B/packages/cli/src/util/io.ts#L9-L24`.

- Consequence: **a stdin pipe that is never closed blocks the run
  forever** (a FIFO is read to EOF even with a positional). The runner must
  either pass the prompt on stdin and close it, or give stdin
  `/dev/null`. Passing the prompt on stdin also avoids argv parsing of a
  prompt starting with `-` and `ARG_MAX`. Whether effect/cli accepts `--`
  before a positional is unknown.

**Model and effort.** `--model provider/model#variant`; parsed into
provider ID, model ID and variant. "Cannot select a variant before
selecting a model". Source-verified: `B/packages/cli/src/run/run.ts#L85`,
`#L107-L110`, `#L152-L159`. There is no separate effort flag. Effort is a
model *variant* (`#high`); variants come from catalog metadata or from
`capabilities.reasoning.effort` / `variants[].settings.reasoningEffort` in
config; an unknown variant is a model-resolution error. Docs-only:
`B/services/site/src/docs/content/models.mdx#L81-L158`.

**Server.** `run` resolves a server with `autostart: false`: it uses the
**user's background service if one is running**, else starts a private
one. `--standalone` always starts a private server (`serve --stdio --port
0` child, random password in `OPENCODE_PASSWORD`, `extendEnv: true`).
Source-verified: `B/packages/cli/src/commands/handlers/run.ts#L8-L14`,
`B/packages/cli/src/services/server-connection.ts#L27-L66`,
`B/packages/cli/src/services/standalone.ts#L17-L33`. The env connection
reads the key from the *server's* `process.env`
(`B/packages/core/src/integration.ts#L716-L719`), so on the background
service the key variable would not be seen and the user's config and
stored credentials would apply. **Always pass `--standalone`.** The docs'
CI example does the same: "use standalone mode so the private server
receives it" (docs-only,
`B/services/site/src/docs/content/cli/commands.mdx#L16-L33`).

**TTY.** Not required. Output checks `process.stdout.isTTY` and prints
plain lines when not a TTY; stdin checks `process.stdin.isTTY`.
Source-verified: `B/packages/cli/src/run/noninteractive.ts#L411`,
`B/packages/cli/src/run/run.ts#L67`.

**Waits on stdin?** Only as above. Permission and question prompts never
wait (see 6). The standalone server's lease is its stdin pipe, which the
CLI owns, not the runner (`server-process.ts#L214-L220`, `#L239-L253`).

Proposed argv (prompt on stdin, then close stdin):

```text
opencode run --standalone --format json --model leverage/<model>[#<variant>] --agent <agent>
```

## 2. Output format

`--format json` writes one JSON object per line to stdout:
`{"type", "timestamp", "sessionID", ...data}`. Source-verified:
`B/packages/cli/src/run/noninteractive.ts#L368-L372`. Events are emitted
only after this run's prompt is promoted (`#L172-L177`), plus a
reconcile pass after the session settles that emits what was missed
(`#L601-L643`).

| `type` | Payload | Source (noninteractive.ts) |
| --- | --- | --- |
| `step_start` | `part: {id, sessionID, messageID, type: "step-start", snapshot}` | `#L462-L466`, `#L500-L505` |
| `text` | `part: {id, sessionID, messageID, type: "text", text, time: {start, end}}` | `#L380-L407` |
| `reasoning` | same, `type: "reasoning"`, plus `metadata`; only with `--thinking` | `#L392`, `#L398-L407` |
| `tool_use` | `part: {partID, sessionID, messageID, type: "tool", id, tool, state}`; `state.status` `completed` (`input, output, title, metadata, time`) or `error` (`input, error, metadata, time`) | `#L415-L446` |
| `step_finish` | `part: {id, sessionID, messageID, type: "step-finish", reason, snapshot, cost, tokens}` | `#L506-L510`, `#L635-L641` |
| `retry` | `messageID, attempt, nextRetryAt, error` | `#L485-L498` |
| `background_wait` | `jobs: [{id, kind, title}]` | `#L473-L475` |
| `error` | `error: {type, message, status?, response?: {body}, retryAfterMs?}` | `#L469-L471`; `run.ts#L222-L236` |

- `text` carries the assistant text. It is emitted at
  `session.text.ended` with the full part text (or the unseen suffix of
  it), so normally one event per text part. The final answer is the text
  parts of the last step (`step_finish.reason == "stop"`); earlier steps
  may also have text. Source-verified as above; "which text is the
  answer" is Leverage's rule, not opencode's.
- `step_finish.tokens` is `TokenUsage.Info`: `{input, output, reasoning,
  cache: {read, write}}`; `cost` is `Money.USD`, a number in dollars.
  One per step; sum them. Source-verified:
  `B/packages/schema/src/token-usage.ts#L6-L18`,
  `B/packages/schema/src/session-event.ts#L371-L385`,
  `B/packages/schema/src/money.ts#L6-L10`. `reason` is one of `stop,
  length, tool-calls, content-filter, error, unknown`
  (`B/packages/schema/src/llm.ts#L5`).
- Whether `tokens.input` includes cached tokens is **unknown**:
  `TokenUsage.total` adds all five fields (`token-usage.ts#L16-L18`),
  which suggests a non-overlapping breakdown, but the mapping from each
  protocol's usage was not read.
- Cost for a custom provider comes from the model's `cost` config
  (USD per million tokens); with none set it is presumably 0. Unknown.
- There is no output-file flag (Codex's `-o`); read stdout.

Minimal sequence, reconstructed from the types (IDs shortened):

```json
{"type":"step_start","timestamp":1764600000000,"sessionID":"ses_1","part":{"id":"prt_a","sessionID":"ses_1","messageID":"msg_1","type":"step-start"}}
{"type":"tool_use","timestamp":1764600001000,"sessionID":"ses_1","part":{"partID":"prt_b","sessionID":"ses_1","messageID":"msg_1","type":"tool","id":"call_1","tool":"read","state":{"status":"completed","input":{"path":"README.md"},"output":"...","title":"read","metadata":{},"time":{"start":1764600000500,"end":1764600001000}}}}
{"type":"step_finish","timestamp":1764600001100,"sessionID":"ses_1","part":{"id":"prt_c","sessionID":"ses_1","messageID":"msg_1","type":"step-finish","reason":"tool-calls","cost":0.0011,"tokens":{"input":2100,"output":40,"reasoning":0,"cache":{"read":0,"write":0}}}}
{"type":"step_start","timestamp":1764600001200,"sessionID":"ses_1","part":{"id":"prt_d","sessionID":"ses_1","messageID":"msg_2","type":"step-start"}}
{"type":"text","timestamp":1764600003000,"sessionID":"ses_1","part":{"id":"prt_e","sessionID":"ses_1","messageID":"msg_2","type":"text","text":"The answer.","time":{"start":1764600001300,"end":1764600003000}}}
{"type":"step_finish","timestamp":1764600003100,"sessionID":"ses_1","part":{"id":"prt_f","sessionID":"ses_1","messageID":"msg_2","type":"step-finish","reason":"stop","cost":0.0009,"tokens":{"input":2300,"output":12,"reasoning":0,"cache":{"read":2048,"write":0}}}}
```

## 3. Errors

**Path.** HTTP status >= 400: the executor reads the body and builds an
`AIError` via `classifyProviderFailure`
(`B/packages/ai/src/route/executor.ts#L132-L183`). The session maps it to
`SessionError.Error {type, message, status?, response?: {body},
retryAfterMs?}` (`B/packages/core/src/session/to-session-error.ts#L42-L76`,
`#L142-L152`; `B/packages/schema/src/session-error.ts#L7-L14`). The run
ends with `{"type":"error", ..., "error": <that object>}` on stdout and
exit code 1 (`noninteractive.ts#L304-L307`, `#L314-L331`).
Source-verified.

**Classification** (`B/packages/ai/src/provider-error.ts#L220-L292`),
source-verified:

| Status | opencode reason | `error.type` | Retried by opencode |
| --- | --- | --- | --- |
| 401, 403 | Authentication | `provider.auth` | no |
| 402 | QuotaExceeded | `provider.quota` | no |
| 429 | RateLimit, or QuotaExceeded when the text says quota/balance/usage limit | `provider.rate-limit` / `provider.quota` | RateLimit yes |
| 408, 409, 5xx | ProviderInternal | `provider.internal` | yes |
| other 4xx | InvalidRequest (context overflow, payload too large, content policy carved out first) | `provider.invalid-request` / `provider.content-filter` | no |
| no status | UnknownProvider unless codes or text match | `provider.unknown` | yes |

Body codes override status: an `error.code` in `QUOTA_CODES`
(`insufficient_quota`, ...) is quota; in `AUTH_CODES`
(`authentication_error`, `permission_denied`, `api_key_invalid`, ...)
is auth; a code containing `rate_limit` is a rate limit
(`provider-error.ts#L91-L114`). Retryability:
`B/packages/ai/src/schema/errors.ts#L213-L240`.

Note for FR-067: opencode itself maps **every 403 to `provider.auth`**.
Leverage's rule must read `status` and the body's `error.code`, not
`error.type`, or a model or region refusal would sign out the credential.

**Which fields survive into the JSON line.** `status` (int),
`response.body` (the **complete raw response body**; `ReasonFields.body`
"Preserve the complete original response",
`B/packages/ai/src/schema/errors.ts#L24-L30`), `retryAfterMs`, `type`,
`message`. The provider's `error.code`/`error.type` survive only inside
`response.body`; Leverage must parse and bound them itself (64 bytes per
FR-067). **Headers do not survive**: `x-ratelimit-*` and
`anthropic-ratelimit-*` are parsed into `rateLimit` on the reason but
`providerError` copies only status, body and `retryAfterMs`.
Source-verified: `to-session-error.ts#L142-L152`,
`executor.ts#L57-L111`. `message` is the decoded provider message, or
`"Provider request failed with HTTP <status>: <body up to 2000 chars>"`
(`executor.ts#L113-L130`).

**retry-after.** `retry-after-ms`, then `retry-after` as seconds or an
HTTP date, become `retryAfterMs` (`executor.ts#L57-L71`). It is kept for
RateLimit, QuotaExceeded and ProviderInternal
(`errors.ts#L74-L104`).

**opencode retries 429 and 5xx itself**: up to 10 retries, exponential
from 2 s capped at 10 s per gap, each gap at least `retry-after` capped at
15 minutes; timeouts at most 3; unreachable hosts on a separate one-hour
budget. Source-verified: `B/packages/core/src/model-retry.ts#L11-L36`,
`#L38-L89`. Each retry publishes `session.retry.scheduled`, emitted as a
`{"type":"retry", "attempt", "nextRetryAt", "error"}` line
(`B/packages/core/src/session/runner/retry.ts#L57-L77`,
`noninteractive.ts#L485-L498`). Worst case for a 429 with a long
`retry-after`: about 10 x 15 min before the run fails. The runner should
treat the first `retry` line whose `error.type` is `provider.rate-limit`
or `provider.quota` as its evidence and stop the process, rather than
wait.

**Exit codes.** 0 success; 1 on any reported failure
(`process.exitCode = 1` in `run.ts#L223` and `noninteractive.ts#L306`);
130 on SIGINT, 143 on SIGTERM; any other code from an Effect defect.
Source-verified: `B/packages/cli/src/index.ts#L184-L195`.

**stderr.** In JSON mode, failures go to stdout as `error` lines. stderr
carries only an Effect fatal cause (`index.ts#L177-L183`) and logs with
`--print-logs`. The standalone server's stderr is ignored unless
`OPENCODE_PRINT_LOGS=1` (`standalone.ts#L29`). Source-verified.

**Errors before the prompt is admitted** (bad model, server start
failure) come from `reportRunError` with `error.type: "unknown"` and no
status (`run.ts#L222-L236`). A missing or empty key yields a provider
401 at request time, or `provider.no-route`/`provider.auth` when the
integration has no connection (`to-session-error.ts#L99-L109`); which of
these a missing key produces is unknown.

## 4. Provider configuration

**Shape** (v2 keys: `providers`, `settings`, `models`; not v1's
`provider`/`options`). Docs-only for the example,
`B/services/site/src/docs/content/providers.mdx#L80-L117`; schema
source-verified, `B/packages/schema/src/config/provider.ts#L113-L122`,
`B/packages/schema/src/config.ts#L119`:

```jsonc
{
  "providers": {
    "leverage": {
      "name": "Leverage",
      "env": ["LEVERAGE_OPENCODE_API_KEY"],
      "package": "@opencode/ai/providers/openai-compatible",
      "settings": { "baseURL": "https://openrouter.ai/api/v1" },
      "models": {
        "m": { "modelID": "<provider model id>", "capabilities": { "tools": true } }
      }
    }
  }
}
```

- The model is then `leverage/m`. `modelID` is what is sent to the
  provider (docs-only, `providers.mdx#L291-L296`).
- `capabilities.tools` is a boolean in the schema
  (`B/packages/schema/src/model.ts#L82-L83`); its default for a custom
  model is unknown, so set it.
- Native packages exist for OpenRouter and xAI
  (`@opencode/ai/providers/openrouter`, `.../xai`), which keep their
  request and reasoning quirks (docs-only, `providers.mdx#L229-L262`,
  `#L603-L629`). The generic `openai-compatible` package loses those.

**Key from an environment variable.** Two source-verified ways:

1. `env: ["NAME"]` on the provider registers an `env` connection method
   (`B/packages/core/src/config/plugin/provider.ts#L38-L43`); a
   connection exists when `process.env[NAME]` is set, and the key is
   read from it at request time
   (`B/packages/core/src/integration.ts#L394-L396`, `#L716-L719`).
2. `{env:NAME}` substitution anywhere in config text, e.g.
   `"settings": {"apiKey": "{env:NAME}"}`; a missing variable becomes ""
   (`B/packages/core/src/config/variable.ts#L27-L41`).

Either keeps the key out of the config text. **Variable to set:**
`LEVERAGE_OPENCODE_API_KEY`, named in `providers.leverage.env`. It is
Leverage's own name, so it cannot collide with a user's
`OPENAI_API_KEY`. The runner must also strip the catalog providers'
variables (`OPENROUTER_API_KEY`, `XAI_API_KEY`, `OPENAI_API_KEY`, ...)
from the child environment, since the models.dev catalog registers env
connections for them (`research/opencode.md`, "Catalog only") and stored
credentials precede env ones (`integration.ts#L394-L397`). The native
packages default to `OPENROUTER_API_KEY` and `XAI_API_KEY`
(`B/packages/ai/src/providers/openrouter.ts#L265`,
`B/packages/ai/src/providers/xai.ts#L70`).

**Config without touching `~/.config`.** Source-verified in
`B/packages/cli/src/server-process.ts#L122-L134`:

- `OPENCODE_CONFIG=<file>`: an explicit file.
- `OPENCODE_CONFIG_CONTENT=<json>`: inline config, no file at all.
- `OPENCODE_CONFIG_DIR=<dir>`: replaces the global config directory
  (`server-process.ts#L33-L45`, `B/packages/util/src/global.ts#L77-L80`).

Precedence matters (`B/packages/core/src/config.ts#L366-L407`): the
explicit file ranks **below** project files in the work folder; the
inline content ranks **above** them, below only managed system settings.
Use `OPENCODE_CONFIG_CONTENT`; it holds no secret, needs no file, and
cannot be overridden by a repository's `opencode.json`.

## 5. Isolation

Source-verified unless marked.

| Variable or setting | Effect | Evidence |
| --- | --- | --- |
| `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_CACHE_HOME`, `XDG_STATE_HOME` | Roots of opencode's config, data (database, shell output, credentials), cache (embedded `opencode-pty` binary) and state (service registration, pty daemon sockets) | `B/packages/util/src/global-roots.ts#L4-L19`, `global.ts#L12-L27`, `B/packages/core/src/shell.ts#L669`, `B/packages/core/src/persistent-pty/index.ts#L201`, `B/packages/cli/src/services/service-config.ts#L119-L131` |
| `OPENCODE_CONFIG_DIR` | Global config dir | `server-process.ts#L33-L45` |
| `OPENCODE_DB=:memory:` | No session database on disk (any other value is a file under the data dir) | `B/packages/cli/src/database-path.ts#L4-L13`, `server-process.ts#L114-L116` |
| `OPENCODE_DISABLE_AUTOUPDATE=1` | Skips the update check; config `"update": "disable"` in the global config dir does too. The check runs from the interactive default command, not from `run` | `B/packages/cli/src/services/updater.ts#L198-L206`, `#L607-L620`; `B/packages/cli/src/commands/handlers/default.ts#L76-L83` |
| `OPENCODE_DISABLE_MODELS_FETCH=1` | No models.dev fetch; the bundled snapshot is used. `OPENCODE_MODELS_PATH`/`OPENCODE_MODELS_URL` pick another catalog | `server-process.ts#L117-L121` |
| Telemetry | Only OTLP, only when `OTEL_EXPORTER_OTLP_ENDPOINT` is set; do not pass it. A code search found no other telemetry; not exhaustive | `B/packages/cli/src/index.ts#L163-L171` |
| Share | Config `"share": "disabled"` | schema `B/packages/schema/src/config.ts#L42-L44`; enforcement not read |
| LSP | Config `"lsp": false` is valid; no LSP code was found in `packages/core/src` at this pin, so no download path was seen | `B/packages/schema/src/config/lsp.ts`; unknown beyond that |
| Formatter | Off unless `"formatter": true` | docs-only, `B/services/site/src/docs/content/config.mdx#L273-L284` |
| Snapshots | `"snapshots": false` stops undo snapshots | docs-only, `config.mdx#L249-L259` |
| Automations | `"automations": false` | schema `config.ts#L58-L61` |
| `OPENCODE_DISABLE_PROJECT_CONFIG=1` (or `OPENCODE_CONFIG_PROJECT_DISABLE`) | No walk-up of `opencode.json(c)`, `.opencode`, `.claude`, `.agents` from the work folder; docs say it also skips project `AGENTS.md` | `server-process.ts#L124-L126`, `B/packages/core/src/config/discovery.ts#L88-L93`; docs `instructions.mdx#L40` |
| `OPENCODE_DISABLE_CLAUDE_CODE=1` | Skips `~/.claude` and project `.claude` skills and every `CLAUDE.md` | `server-process.ts#L127-L140`; docs `instructions.mdx#L48` |
| `--standalone` | Private server; never the user's background service | see 1 |

Not controllable by environment:

- `~/.agents` is always read for the global layer, from `os.homedir()`
  (`discovery.ts#L80`, `#L172-L177`; `global.ts#L16-L18`). Only
  `options.global === false` skips it, and the server sets no such option.
  Changing `HOME` would; whether the bundled Bun runtime's
  `os.homedir()` honours `HOME` is unknown.
- The system dir `/Library/Application Support/opencode` and macOS MDM
  plists `ai.opencode.managed` are always read
  (`discovery.ts#L28-L41`, `#L140-L147`).
- Well-known config documents for connected integrations load at every
  start (`config.ts#L383-L395`); with no stored integrations none should
  load, but this was not traced.

## 6. Permissions

**Model** (v2): ordered `permissions` rules `{action, resource, effect}`
with `effect` `allow|deny|ask`; last match wins; global rules then agent
rules (`agents.<id>.permissions`) appended. Docs-only for semantics,
`B/services/site/src/docs/content/permissions.mdx#L9-L100`; schema
source-verified, `B/packages/schema/src/config.ts#L62-L70`,
`B/packages/schema/src/config/agent.ts#L11-L26`. Actions: `read`, `edit`
(edit, write, patch), `glob`, `grep`, `shell`, `subagent`, `skill`,
`question`, `webfetch`, `websearch`, `external_directory`, MCP tools,
`execute` (docs-only, `permissions.mdx#L104-L124`).

**Defaults.** Every agent starts with `* allow`, `read *.env ask`,
`read *.env.* ask`, `read *.env.example allow`; `build` adds `question
allow`. Source-verified: `B/packages/schema/src/agent.ts#L47-L61`,
`B/packages/core/src/plugin/agent.ts#L56-L61`. So **the default agent
can edit and run any shell command**, and `external_directory` is
allowed.

**Headless "ask".** Without `--auto`, `run` replies `reject` to every
permission request of its session tree, with the feedback "This
non-interactive run cannot ask the user for permission ... Continue
without this action." With `--auto` it replies `once`. Questions are
cancelled with feedback; any other input form (MCP elicitation) fails the
run. **It never hangs on a permission.** Source-verified:
`B/packages/cli/src/run/noninteractive.ts#L54-L58`, `#L97-L112`,
`#L114-L140`, `#L153-L159`, `#L225-L236`.

**Read-only for review and check**, in `OPENCODE_CONFIG_CONTENT`:

```jsonc
"agents": {
  "leverage-readonly": {
    "mode": "primary",
    "permissions": [
      { "action": "*", "resource": "*", "effect": "deny" },
      { "action": "read", "resource": "*", "effect": "allow" },
      { "action": "glob", "resource": "*", "effect": "allow" },
      { "action": "grep", "resource": "*", "effect": "allow" },
      { "action": "read", "resource": "*.env", "effect": "deny" },
      { "action": "read", "resource": "*.env.*", "effect": "deny" },
      { "action": "external_directory", "resource": "*", "effect": "deny" }
    ]
  }
}
```

A shell allow-list, if a check needs commands, adds e.g.
`{"action":"shell","resource":"git diff *","effect":"allow"}`. The docs
warn shell directory inference is best effort (`permissions.mdx#L186-L189`).

**Build**: an agent `leverage-build` keeping the defaults (edit and
shell allowed), adding `webfetch`/`websearch` deny if the build must not
reach the network through tools, and run without `--auto`, so anything
that asks is rejected rather than approved.

Whether `--agent` accepts an agent with `mode: "subagent"` is unknown;
set `"mode": "primary"`.

## 7. Key exposure (FR-069)

**The shell tool inherits the key.** Source-verified:

- A shell command's environment is the session's environment or, when
  none is set, the server's `process.env`, plus `TERM` and
  `OPENCODE_TERMINAL`: `const baseEnv = ... environments.get(sessionID)
  ... ?? process.env` (`B/packages/core/src/shell.ts#L820-L831`). The
  local spawn passes that map with `extendEnv: false`, so the map is the
  whole environment (`shell.ts#L950-L958`).
- The shell tool adds `AGENT`, `OPENCODE`, `AI_AGENT`,
  `OPENCODE_SESSION_ID` and filters nothing
  (`B/packages/core/src/tool/plugin/shell.ts#L495-L500`).
- With `--standalone`, the server is spawned with the CLI's whole
  environment (`extendEnv: true`, `standalone.ts#L17-L26`). On the
  background service the CLI instead sends its own environment as the
  session environment, minus only `OPENCODE_PASSWORD` and
  `OPENCODE_SERVER_PASSWORD` (`B/packages/cli/src/env.ts#L15-L22`,
  `run.ts#L106`).
- The only removal path is a plugin hook on `shell` `create.before`, which
  receives the mutable `invocation` before spawn (`shell.ts#L832-L833`).
  Whether a user plugin can delete `invocation.env` keys through the
  public plugin API is unknown.

Recorded fact: **opencode does not hide the provider key from its own
commands.** Even with a hook, the key stays in the server process's
environment, which a same-user command can read on macOS (`ps -E`); that
is a platform fact, not read in opencode. So `can_run_commands` on a
token means the token is readable by the model-driven shell.

Shell commands may run inside the bundled `opencode-pty` process daemon,
which docs say stops when its owner (the server) disconnects
(`B/packages/core/src/shell.ts#L135-L137`; docs-only
`B/packages/process-daemon/README.md#L14-L27`). It gets the same env map.

## 8. Version and status

- `opencode --version`: `Runtime.run(Commands, Handlers, { version:
  OPENCODE_VERSION })` hands the version to effect/cli
  (`B/packages/cli/src/index.ts#L143`,
  `B/packages/cli/src/framework/runtime.ts#L84-L90`). `OPENCODE_VERSION`
  is a build constant, `"local"` in a source build
  (`B/packages/cli/src/version.ts#L8`). The printed format comes from
  effect/cli and is **unknown** (expected `2.4.3`, not verified).
- No login for API keys. `opencode auth list [--format json]` lists
  integrations with connections, each `stored` or `environment`; with
  none: "No authenticated integrations". It starts or reaches a server.
  Source-verified:
  `B/packages/cli/src/commands/handlers/auth/list.ts#L19-L50`. It shows
  the env variable is visible to opencode; it does not test the key.
  Status reading for the descriptor: `test_prompt` (as the schema allows).

## 9. Install

- Script: `curl -fsSL https://opencode.ai/v2/install | bash`
  (`B/install#L24-L25`), options `--version`, `--binary`,
  `--no-modify-path` (`#L11-L26`). It installs to `$HOME/.opencode/bin`
  (`#L69-L70`) as `opencode`, plus an `opencode2` shim (`#L374-L395`),
  and edits shell rc files unless `--no-modify-path`. Hosts in the script:
  `opencode.ai` (version lookup, `#L179`) and `registry.npmjs.org`
  (tarball, `#L195-L212`). Source-verified for the repository's `install`
  file; that `opencode.ai/v2/install` serves this file is **unknown**.
- Homebrew: `brew install anomalyco/tap/opencode-v2`; npm `@opencode/cli`
  with a postinstall that picks a native binary (docs-only,
  `B/services/site/src/docs/content/index.mdx#L10-L27`). Note mise
  before 2026.10.9 installs OpenCode 1.

## 10. Other facts for a headless driver

- **Single instance and port.** `--standalone` spawns `opencode serve
  --stdio --port 0`: 127.0.0.1, an OS-chosen port, a random password,
  ready line `{"url": ...}`, lease ended by stdin EOF, SIGTERM then kill
  after 3 s. Source-verified: `standalone.ts#L17-L56`,
  `server-process.ts#L72-L73`, `#L214-L220`, `#L239-L253`. No fixed
  port; parallel runs do not collide.
- **Disk.** Session database at `XDG_DATA_HOME/opencode/opencode.db`
  unless `OPENCODE_DB=:memory:`; shell output files under
  `XDG_DATA_HOME/opencode/<dir>/<project>` (mode 0700); embedded
  `opencode-pty` extracted to `XDG_CACHE_HOME/opencode/bin/opencode-pty/`
  (`B/packages/core/src/persistent-pty/binary.bun.ts#L8-L45`); pty
  sockets under `XDG_STATE_HOME/opencode/pty`. All of these go into the
  run's 0700 folder if the XDG variables point there.
- **How a run ends.** After the prompt, `run` waits until the session is
  idle *and* every background job the prompt started has finished
  (`noninteractive.ts#L238-L254`, `#L181-L208`). A background shell that
  never exits (a dev server) keeps the run alive; the runner's time limit
  must cover it. SIGINT/SIGTERM interrupt the session and its jobs first
  (`#L257-L301`).
- **Title generation.** The session title is generated by a model call
  with the selected model, a second billed request
  (`B/packages/core/src/session/title.ts#L121-L157`). Whether
  `agents.title.disabled: true` stops it is unknown.
- **Subagents.** Allowed by default (`subagent` action); they use the same
  provider key. Deny `subagent` for read-only agents.
- **Version gate.** Flags and config keys differ between v1 and v2. The
  runner should refuse a tool whose version is not 2.x.

## Proposed harness descriptor

`key_variable` is not in `meta/harnesses.schema.json` today (`tool` has
`additionalProperties: false`); adding it is a schema change. The
evidence enum has no level for "read in source, not run"; such facts are
marked `unverified` with a note, and docs-only facts `documented`.
`can_*` stay `unverified` until a captured run.

```json
{
  "schema_version": 1,
  "harness": "opencode",
  "display_name": "OpenCode",
  "runtime": "cli_tool",
  "accepts": {
    "logins": [],
    "api_token_wire_families": ["openai_chat"]
  },
  "can_review": true,
  "can_act": true,
  "can_run_commands": true,
  "tool": {
    "name": "opencode",
    "version_arguments": ["--version"],
    "account_folder_variable": null,
    "key_variable": "LEVERAGE_OPENCODE_API_KEY",
    "status": { "arguments": null, "reading": "test_prompt" },
    "sign_in": { "arguments": null, "opens_browser_itself": "no", "reads_from_terminal": "no" },
    "installer": {
      "kind": "script",
      "shell": "/bin/bash",
      "url": "https://opencode.ai/v2/install",
      "allowed_hosts": ["opencode.ai", "registry.npmjs.org"]
    },
    "environment": [
      "XDG_CONFIG_HOME",
      "XDG_DATA_HOME",
      "XDG_CACHE_HOME",
      "XDG_STATE_HOME",
      "OPENCODE_CONFIG_CONTENT",
      "OPENCODE_DB",
      "OPENCODE_DISABLE_PROJECT_CONFIG",
      "OPENCODE_DISABLE_CLAUDE_CODE",
      "OPENCODE_DISABLE_MODELS_FETCH",
      "OPENCODE_DISABLE_AUTOUPDATE"
    ],
    "extra_search_folders": [".opencode/bin"]
  },
  "sources": {
    "display_name": {
      "source": "https://github.com/anomalyco/opencode/blob/133aa055681f01e07fc1f497df3fb66bee2b91bd/services/site/src/docs/content/index.mdx#L6",
      "evidence": "documented"
    },
    "runtime": {
      "source": "https://github.com/anomalyco/opencode/blob/133aa055681f01e07fc1f497df3fb66bee2b91bd/packages/cli/src/commands/commands.ts#L419-L469",
      "evidence": "unverified",
      "note": "A command-line tool; `opencode run` is its headless command. Read in source, not run."
    },
    "accepts.logins": {
      "source": "https://github.com/anomalyco/opencode/blob/133aa055681f01e07fc1f497df3fb66bee2b91bd/services/site/src/docs/content/providers.mdx#L80-L117",
      "evidence": "documented",
      "note": "opencode has no login of its own that Leverage uses; it runs on a provider's key."
    },
    "accepts.api_token_wire_families": {
      "source": "https://github.com/anomalyco/opencode/blob/133aa055681f01e07fc1f497df3fb66bee2b91bd/services/site/src/docs/content/providers.mdx#L229-L262",
      "evidence": "documented",
      "note": "The openai-compatible package speaks OpenAI Chat. FR-071 keeps every token provider's runs_work false until the open decision is settled."
    },
    "can_review": {
      "source": "https://github.com/anomalyco/opencode/blob/133aa055681f01e07fc1f497df3fb66bee2b91bd/packages/cli/src/run/noninteractive.ts#L97-L112",
      "evidence": "unverified",
      "note": "A deny-all agent with read, glob and grep allowed; asks are rejected in a run. No reviewer run captured."
    },
    "can_act": {
      "source": "https://github.com/anomalyco/opencode/blob/133aa055681f01e07fc1f497df3fb66bee2b91bd/packages/schema/src/agent.ts#L47-L61",
      "evidence": "unverified",
      "note": "Default permissions allow every action. No outward action run captured."
    },
    "can_run_commands": {
      "source": "https://github.com/anomalyco/opencode/blob/133aa055681f01e07fc1f497df3fb66bee2b91bd/packages/core/src/tool/plugin/shell.ts#L495-L500",
      "evidence": "unverified",
      "note": "Its shell tool sees the whole environment, the key included (shell.ts L820-L831)."
    },
    "tool.name": {
      "source": "https://github.com/anomalyco/opencode/blob/133aa055681f01e07fc1f497df3fb66bee2b91bd/packages/cli/package.json#L7-L10",
      "evidence": "unverified"
    },
    "tool.version_arguments": {
      "source": "https://github.com/anomalyco/opencode/blob/133aa055681f01e07fc1f497df3fb66bee2b91bd/packages/cli/src/index.ts#L143",
      "evidence": "unverified",
      "note": "effect/cli prints the version; the exact output is not known."
    },
    "tool.account_folder_variable": {
      "source": "https://github.com/anomalyco/opencode/blob/133aa055681f01e07fc1f497df3fb66bee2b91bd/packages/util/src/global-roots.ts#L4-L19",
      "evidence": "unverified",
      "note": "No account folder: a token run isolates state with the XDG variables in tool.environment."
    },
    "tool.key_variable": {
      "source": "https://github.com/anomalyco/opencode/blob/133aa055681f01e07fc1f497df3fb66bee2b91bd/packages/core/src/config/plugin/provider.ts#L38-L43",
      "evidence": "unverified",
      "note": "Leverage's own name, listed in providers.leverage.env of OPENCODE_CONFIG_CONTENT; read from the server's environment (integration.ts L716-L719)."
    },
    "tool.status": {
      "source": "https://github.com/anomalyco/opencode/blob/133aa055681f01e07fc1f497df3fb66bee2b91bd/packages/cli/src/commands/handlers/auth/list.ts#L19-L50",
      "evidence": "unverified",
      "note": "No sign-in for a key; auth list shows only that the variable is set."
    },
    "tool.sign_in": {
      "source": "https://github.com/anomalyco/opencode/blob/133aa055681f01e07fc1f497df3fb66bee2b91bd/services/site/src/docs/content/cli/commands.mdx#L16-L33",
      "evidence": "documented",
      "note": "A key from the environment needs no sign-in."
    },
    "tool.installer": {
      "source": "https://github.com/anomalyco/opencode/blob/133aa055681f01e07fc1f497df3fb66bee2b91bd/install#L24-L25",
      "evidence": "unverified",
      "note": "The repository's script fetches from opencode.ai and registry.npmjs.org (L179-L212) and installs to ~/.opencode/bin (L69). That the URL serves this file is not checked. Pass --no-modify-path."
    },
    "tool.environment": {
      "source": "https://github.com/anomalyco/opencode/blob/133aa055681f01e07fc1f497df3fb66bee2b91bd/packages/cli/src/server-process.ts#L114-L140",
      "evidence": "unverified",
      "note": "Each holds no secret; see the spike report's Isolation table."
    },
    "tool.extra_search_folders": {
      "source": "https://github.com/anomalyco/opencode/blob/133aa055681f01e07fc1f497df3fb66bee2b91bd/install#L69",
      "evidence": "unverified"
    }
  }
}
```

## Proposed argv per purpose

Common: working directory = the work folder; stdin = the prompt, then
closed; environment = the allow-listed base plus `tool.environment` and
`LEVERAGE_OPENCODE_API_KEY`, with other provider key variables removed;
`OPENCODE_CONFIG_CONTENT` defines `providers.leverage`, the two agents,
`"share": "disabled"`, `"update": "disable"`, `"snapshots": false`,
`"lsp": false`, `"automations": false`.

Base: `opencode run --standalone --format json --model leverage/<model>[#<variant>]`

| Purpose | Added arguments | Notes |
| --- | --- | --- |
| build | `--agent leverage-build` | Edits and shell allowed; no `--auto`, so asks are rejected |
| review | `--agent leverage-readonly` | Deny all but read, glob, grep; `.env` and outside folders denied |
| check | `--agent leverage-readonly` | Today's `ToolPurpose.check` is read-only |
| draft | `--agent leverage-readonly` | Runs as a check today (milestone 4 job run) |
| answer | `--agent leverage-readonly` | As draft |
| approval | `--agent leverage-readonly` to decide; `--agent leverage-build` to carry out an approved action | Carrying out needs `can_act` (FR-072), unverified |

`#<variant>` only when `models.json` says the model has native effort and
the variant is defined for `leverage/<model>`.

Parsing: answer = concatenated `text` parts of the last step whose
`step_finish.reason` is `stop`; usage = sum of `step_finish.tokens` and
`cost`; failure = exit code not 0 or an `error` line; detector input =
the `error` line's `status`, `response.body` (bounded to `error.code`,
`error.type`, 64 bytes each) and `retryAfterMs`, plus any `retry` line.
Never read `text` for detection.

## Risks and unknowns

1. **Key exposure.** The shell tool and every command it starts inherit
   the key (source-verified). FR-069's fact is "does not hide". A build
   on a token is a build whose shell can read and send the token.
2. **Background service.** Without `--standalone`, `run` attaches to a
   running user service, which does not see the key and uses the user's
   config and credentials. Always pass it; isolating `XDG_STATE_HOME`
   also hides the service's registration file.
3. **Repository config.** A work folder's `opencode.json` or `.opencode/`
   can add providers, agents and agent models that reuse the key variable
   (for example, a subagent model on another base URL). Use
   `OPENCODE_CONFIG_CONTENT` (ranks above project files) and
   `OPENCODE_DISABLE_PROJECT_CONFIG=1`, which also drops project
   `AGENTS.md` (docs-only).
4. **Self-retry.** opencode retries 429 and 5xx up to 10 times with
   `retry-after` up to 15 minutes each. The runner should end the run on
   the first `retry` line it classifies, or the Handoff is delayed.
5. **403 is `provider.auth` in opencode.** Leverage must judge 403 from
   status and body code under FR-067, not from `error.type`.
6. **Headers lost.** Rate-limit headers do not reach the JSON output; only
   `retryAfterMs` does. A window named only in a header cannot be read.
7. **Body unbounded.** `response.body` is the full provider body; the
   reader must bound it before anything is kept or logged.
8. **Stdin.** An open, never-closed stdin pipe blocks the run.
9. **Never-ending runs.** A background job keeps `run` alive; rely on the
   runner's time limit.
10. **Extra billed call.** Title generation calls the model; disabling it
    is unverified.
11. **Unread global inputs.** `~/.agents`, `/Library/Application
    Support/opencode` and MDM plists are always read.
12. **Version lines.** GitHub's "latest" is v1.19.6; flags and config keys
    differ in v1. Gate on 2.x. `--version` output format unknown.
13. **Usage semantics.** Whether `tokens.input` includes cached tokens,
    and `cost` for a custom provider without `cost` config, are unknown.
14. **Fast-moving code.** HEAD moved 126 commits past v2.4.3 in two
    days; every fact needs re-reading at the tested tool version, and
    every detector rule needs a recorded reply (FR-068); all are
    `invented` until then.
15. **Not run.** Nothing here was executed. Effect/cli parsing of
    positional prompts, `--agent` with custom agents, and the inline
    config path end to end are unverified until a captured run with a
    stand-in or real key.
