# How the Mac side handles providers today

This document maps, from the current code, every place the Mac side of
Leverage (`mac/Sources`, `mac/Tests/StandIns`) knows about a provider, so
that a refactor toward one provider abstraction starts from verified facts.

It describes the tree at commit `24bc3b6`. Every claim cites `file:line`.
Paths are relative to `mac/` unless they start with `api/`, `scripts/` or
`docs/`. Nothing here proposes a design; the coupling and invariant lists at
the end are inputs for one.

## Summary

- One generated enum, `Provider` (`Sources/LeverageKit/Generated/Contract.swift:358-386`),
  names nine providers: four of kind login (`claude`, `codex`, `gemini`,
  `grok`) and five of kind API token (`claude_api`, `openai_api`,
  `gemini_api`, `grok_api`, `openrouter`). It is generated from
  `api/contract/registry.json` `credential_providers`.
- Facts about a provider live in at least five homes: the registry (kind,
  group), `readers.json` (tested versions, figure labels, generated into
  `Contract.swift:1196-1225`), `models.json` (models, efforts, whether the
  driver passes an effort, generated into `Generated/ModelCatalog.swift`),
  the hand-written `ProviderCatalog` (`Sources/LeverageKit/ProviderCatalog.swift`)
  and per-provider Swift types spread over three modules.
- Behaviour is selected by `switch provider` in four factories: the runner's
  `ProviderShapes.shape(for:)` (`Sources/LeverageRunner/ToolDriver.swift:128-137`),
  the detectors' `Detectors.detector(for:)`
  (`Sources/LeverageKit/Detection/Detector.swift:44-55`), the helper's
  `UsageReaders.reader(for:)` (`Sources/LeverageHelper/Readers/UsageReader.swift:23-32`)
  and `TokenReaders.read` (`Sources/LeverageHelper/Tokens/TokenReaders.swift:9-33`).
- Only login providers can run work. `ToolConfiguration` refuses any
  provider whose kind is not login
  (`Sources/LeverageRunner/RunnerConfiguration.swift:103-106`), the only
  `ToolDriver` is `ProcessToolDriver`, which spawns a CLI
  (`Sources/LeverageRunner/ToolDriver.swift:201-284`), and the app offers
  only logins for agents (`Sources/LeverageApp/Agents/ConnectAgentModel.swift:223`,
  `Sources/LeverageApp/Agents/RosterModel.swift:201`). API tokens are added,
  checked and usage-read, but nothing runs a task on one. The PRD records
  this as the open decision "What carries out a task on an API token"
  ([PRD, Open decisions](../../PRD.md#open-decisions)).

## Structure

```mermaid
flowchart TB
  subgraph Contract["api/contract (source of truth, generated into Swift)"]
    REG["registry.json<br/>credential_providers: provider, kind, group"]
    RDR["readers.json<br/>tested_tool_versions, figure labels"]
    MOD["models.json<br/>models, efforts, native_effort"]
  end

  subgraph Kit["LeverageKit"]
    GEN["Generated/Contract.swift<br/>enum Provider, facts, readers switches"]
    MC["Generated/ModelCatalog.swift"]
    PC["ProviderCatalog.swift<br/>4 login ProviderEntry, 5 TokenProviderEntry,<br/>loginUsage switch, searchFolders, toolEnvironment"]
    DET["Detection/Detector.swift<br/>Detectors.detector switch"]
    DETS["Claude/Codex/Antigravity/GrokDetector"]
    SIS["SignInStatus.swift<br/>status command by StatusCheck.Reading"]
  end

  subgraph Runner["LeverageRunner (process per seat)"]
    CFG["RunnerConfiguration.swift<br/>ToolConfiguration: login only;<br/>reviews(): provider != .gemini"]
    TD["ToolDriver.swift<br/>protocol ToolDriver, ProcessToolDriver,<br/>ProviderShapes.shape switch"]
    DRV["Claude/Codex/Antigravity/GrokDriver<br/>(ProviderShape: argv + output parse)"]
    INT["Interruption.swift<br/>detector -> limit / rate limit / sign-out"]
    PRB["Probe.swift<br/>'ready' test prompt"]
  end

  subgraph Helper["LeverageHelper (process)"]
    LAU["Launcher.swift<br/>locate tool, account folder, env, start runner"]
    LOC["ToolLocator.swift"]
    INS["ToolInstaller.swift"]
    ADD["AddChecks.swift<br/>installed, signed in, test prompt"]
    SIW["SignInWindow.swift"]
    AF["AccountFolders.swift"]
    RP["RunnerProbe.swift<br/>runs 'LeverageRunner probe'"]
    UR["UsageRead.swift + Readers/<br/>UsageReaders switch: codex only"]
    TOK["Tokens/<br/>TokenVaults, ProviderHTTP, TokenChecks,<br/>TokenReaders switch"]
  end

  subgraph App["LeverageApp"]
    PN["Credentials/ProviderNames.swift<br/>names switch"]
    ACM["Credentials/AddCredentialModel.swift<br/>oneForTheMac = gemini, grok"]
    AG["Agents/Connect + ChangeAgentModel<br/>logins only; hide gemini for Reviewer"]
    AMP["Agents/AgentModelPicker.swift<br/>models + efforts from ModelCatalog"]
  end

  subgraph StandIns["Tests/StandIns"]
    BIN["bin/claude, codex, agy, grok"]
    PT["provider_tool.py, usage_tool.py"]
    PA["provider_api.py (token endpoints)"]
    REP["replies/&lt;provider&gt;/run-*.json, usage-*.json"]
  end

  REG --> GEN
  RDR --> GEN
  MOD --> MC
  GEN --> PC
  MC --> PC
  PC --> CFG
  CFG --> TD
  TD --> DRV
  TD --> INT
  INT --> DET
  DET --> DETS
  INT --> SIS
  PRB --> TD
  LAU --> LOC
  LAU --> AF
  LAU -- "env: LEVERAGE_PROVIDER, TOOL_PATH,<br/>SETTINGS_DIR, MODEL, EFFORT" --> CFG
  ADD --> LOC
  ADD --> SIW
  ADD --> RP
  RP -- "runner probe" --> PRB
  ADD --> TOK
  UR --> TOK
  UR --> LOC
  PC --> LOC
  PC --> TOK
  PN --> PC
  ACM --> PN
  AG --> AMP
  AMP --> MC
  DETS -. "rules name reply files" .-> REP
  BIN --> PT
  PT --> REP
  PA --> REP
```

The app reaches the helper only through the server and by starting its
process; the runner and the helper never import each other
([ARCHITECTURE, Allowed dependency directions](../../ARCHITECTURE.md#allowed-dependency-directions)).
So provider code that the runner needs (drivers) and that the helper needs
(locating, sign-in, usage) cannot share a module other than LeverageKit.

## 1. Identity: the `Provider` enum and its generated facts

- `Provider` has nine cases with raw values from the registry
  (`Sources/LeverageKit/Generated/Contract.swift:358-367`); `facts` maps each
  to `(CredentialKind, ProviderGroup)` in a generated switch (`:370-382`).
  The registry entries are in `api/contract/registry.json`
  `credential_providers`.
- `ProviderGroup` has five cases, `anthropic`, `openai`, `google`, `xai`,
  `openrouter` (`Contract.swift:635-641`). A login and an API token of one
  vendor share a group; the PRD says they "count as the same provider"
  ([PRD, Two kinds](../../PRD.md#two-kinds)).
- `testedToolVersions` and `figureLabels` are two more generated switches
  over all nine cases (`Contract.swift:1196-1225`), from
  `api/contract/readers.json`. Only Codex has a tested version, `0.169.0`
  (`:1201`).
- Two eval lists name providers: `orchestratorTestedProviders` and
  `generalTestedProviders`, both `[.codex, .gemini]` (`Contract.swift:816-818`).
- `ModelCatalog` (`Sources/LeverageKit/Generated/ModelCatalog.swift`) has one
  `ProviderModels` per login provider, including `nativeEffort`, "Whether the
  reference runner's driver passes an effort to the tool" (`:41-42`). The
  values are Claude true (`:66`), Codex false (`:88`), Gemini true (`:122`),
  Grok false (`:180`). `scripts/check_model_catalog.py` rejects a catalog
  provider that is not a login provider of the registry (its docstring,
  lines 23-24), so an API provider cannot have models today.

## 2. The hand-written catalog: `ProviderCatalog`

`Sources/LeverageKit/ProviderCatalog.swift` is the closest thing to a
provider descriptor.

- `ProviderEntry` (`:118-164`) is login-only: tool program name, display
  names, account folder variable, version arguments, `StatusCheck`, `SignIn`,
  `Installer`, extra environment variables. Each fact carries an `Evidence`
  level (`:5-24`). Its `id` is a `String`, not a `Provider` (`:120`); the
  model facts are found by converting back, `Provider(rawValue: id)` (`:140-142`).
- The four entries are a literal array (`:282-359`): Claude (`CLAUDE_CONFIG_DIR`,
  `auth status` JSON field `loggedIn`), Codex (`CODEX_HOME`, `login status`
  text "Not logged in"), Gemini through `agy` (no account variable, no status
  command, test prompt), Grok (no account variable, `grok models` text "You
  are not authenticated.", no installer).
- `TokenProviderEntry` (`:173-182`) is the API-token descriptor: validity URL,
  method, auth header and scheme, extra headers, response headers allowed to
  reach the reader. The five entries are a literal array (`:201-211`).
- `loginUsage(for:)` is an exhaustive switch over all nine cases (`:230-275`).
- `searchFolders(for:)` (`:369-377`) puts `~/.grok/bin` on the search path of
  every provider (`:375`), a Grok-specific folder applied to all.
- `toolEnvironment(for:...)` (`:384-407`) is the one allow-listed
  environment of every tool (base variables at `:278-280`, plus the entry's
  extras and its account folder variable).

## 3. Running work: the runner

### Configuration and the login-only gate

- `ToolConfiguration.init` reads `LEVERAGE_PROVIDER` and refuses anything
  that is not a login with a catalog entry
  (`Sources/LeverageRunner/RunnerConfiguration.swift:100-106`). It requires
  an absolute `LEVERAGE_TOOL_PATH` (`:107-110`) and, for a provider with an
  account folder variable, an existing `LEVERAGE_SETTINGS_DIR` unless the
  developer switch is set (`:112-123`).
- `RunnerConfiguration.reviews(_:)` hard-codes `provider != .gemini`
  (`:230-232`); a Reviewer seat on Gemini is refused (`:183-185`), and a
  General seat on Gemini gets no reviews (`Sources/LeverageRunner/RunnerLoop.swift:142-143`).
- `RunnerLoop.init` falls back to `Interruption(provider: .claude, hasCredential: false)`
  when none is given (`RunnerLoop.swift:95`), a placeholder provider.

### The driver seam

- `protocol ToolDriver { func execute(_ request: ToolRunRequest) async throws -> ToolRun }`
  (`Sources/LeverageRunner/ToolDriver.swift:83-85`) is process-agnostic: a
  prompt, a folder, a `ToolPurpose` (`check`, `build`, `review`, `:6-12`), an
  optional time limit and whether to pass the seat's model (`:57-77`). It
  answers text and a token count (`:16-19`).
- The failure side is not process-agnostic: `ToolRun.failed` carries a
  `ToolRunRecord` (`:49-53`), which is an exit status plus standard output
  and standard error (`Sources/LeverageKit/Detection/ToolRunRecord.swift:7-28`).
- `protocol ProviderShape` (`ToolDriver.swift:120-126`) is the per-CLI part:
  `usesOutputFile`, `arguments(ShapeInput)`, `read(standardOutput:outputFile:)`.
- `ProviderShapes.shape(for:)` is the factory switch with a `default: nil`
  (`:128-137`), so a new login provider without a shape compiles and fails
  only at start, as `unsupportedProvider` (`:205-208`).
- `ProcessToolDriver` (`:201-284`) owns everything common: the prompt byte
  limit (`:220-227`), a scratch output file (`:237-251`), the time limit
  (`:255`), the allow-listed environment and process-group stop via
  `Subprocess.run` (`:260-266`), and mapping exit and signal to `ToolFailure`
  (`:270-283`).
- The only constructions are `ProcessToolDriver(tool:)` in
  `Sources/LeverageRunner/main.swift:45`, `Probe.swift:13` and
  `EvalRun.swift:111`. There is no driver registry or injection point other
  than `RunnerLoop`'s `driver:` parameter (`RunnerLoop.swift:86`).

### The four shapes

| Provider | File | Mode flags by purpose | Model / effort | Answer read from |
| --- | --- | --- | --- | --- |
| claude | `Sources/LeverageRunner/ClaudeDriver.swift:18-36` | `--permission-mode acceptEdits` build, `dontAsk` otherwise; `--tools ""` for check (`:22-27`) | `--model`, `--effort` (`:28`) | JSON `result`, `is_error`, `usage` (`:31-35`) |
| codex | `Sources/LeverageRunner/CodexDriver.swift:17-45` | `--sandbox workspace-write` build, `read-only` otherwise (`:21`) | `-m` only, effort never (`:27`) | `-o` file; JSONL `turn.failed`, `turn.completed` usage (`:30-44`) |
| gemini (`agy`) | `Sources/LeverageRunner/AntigravityDriver.swift:19-37` | `--mode plan` review, `--mode accept-edits` build (`:24-28`) | `--model`, `--effort` (`:29`) | JSON `status == SUCCESS`, `response` (`:32-36`) |
| grok | `Sources/LeverageRunner/GrokDriver.swift:15-36` | `--permission-mode plan` review, `acceptEdits` build (`:22-26`) | `-m` only (`:27`) | plain text; tokens always 0 (`:30-35`) |

Whether a driver passes an effort is stated twice: in each driver's
`arguments` and in `models.json` `native_effort`. Nothing checks that they
agree; `scripts/check_model_catalog.py` reads only the JSON files.

### Limits, rate limits and sign-outs

- `Interruption.decide` asks `Detectors.detector(for:)` and gives up
  (`goOnAsBefore`) when there is no credential or no detector
  (`Sources/LeverageRunner/Interruption.swift:74-91`). A `.failed` outcome
  falls back to the catalog's status command through `SignInStatus.check`
  (`:58-67`, `:83-89`). Rate limits retry after 5, 15 and 45 seconds (`:31`,
  `:117-123`).
- `Detectors.detector(for:)` is exhaustive and returns nil for all five API
  tokens (`Sources/LeverageKit/Detection/Detector.swift:47-54`); its comment
  says an API token "has no tool in this milestone" (`:45-46`).
- Each detector is a `Detector` (`Detector.swift:33-41`) with fixed rules
  that each name a reply file under `mac/Tests/StandIns/replies/<provider>/`
  (`:15-28`), e.g. `ClaudeDetector` (`Sources/LeverageKit/Detection/ClaudeDetector.swift:16-40`).
  Shared parsing is in `ReplyReading` (`Sources/LeverageKit/Detection/ReplyReading.swift:12-106`).
- Detectors live in LeverageKit while the matching shapes live in
  LeverageRunner; each pair agrees on the output format by convention only
  (compare `ClaudeDriver.swift:31-35` with `ClaudeDetector.swift:44-61`).

### The probe

`LeverageRunner probe` runs the "ready" prompt with `purpose: .check`
(`Sources/LeverageRunner/Probe.swift:10-46`). The helper has no drivers of
its own: its test prompt and Gemini's sign-in check go through this
subcommand (`Sources/LeverageHelper/RunnerProbe.swift:40-55`).

## 4. Credentials and seats: the helper

- **Starting a seat.** `Launcher.start` requires a login catalog entry
  (`Sources/LeverageHelper/Launcher.swift:56-62`), a located tool (`:63-65`)
  and, where the entry has an account folder variable, the folder the add
  made (`:66-75`). It builds the runner's environment through
  `RunnerEnvironment.build` (`Launcher.swift:140-170`,
  `Sources/LeverageHelper/RunnerProbe.swift:15-38`). A token credential can
  never pass this path.
- **Finding and installing tools.** `ToolLocator` searches the catalog's
  folders and then `PATH` for `entry.toolName` and runs its version command
  (`Sources/LeverageHelper/ToolLocator.swift:18-57`). `ToolInstaller`
  downloads from the entry's `Installer` (script or archive) after checking
  the host allow-list (`Sources/LeverageHelper/ToolInstaller.swift:42-68`,
  archive unpacked into `tools/<id>` at `:96-122`).
- **Account folders.** `<support>/accounts/<credential id>`, created fresh,
  never adopted (`Sources/LeverageHelper/AccountFolders.swift:9-46`). Used
  only when `entry.accountFolderVariable.value != nil`, a test repeated in
  `AddChecks.swift:78`, `Launcher.swift:67`, `UsageRead.swift:123` and
  `RunnerConfiguration.swift:113`.
- **Add, Verify, Sign in again.** `AddChecks.run` branches on credential kind
  first: an API token goes to `TokenChecks` (`Sources/LeverageHelper/AddChecks.swift:65-68`);
  a login runs installed, signed in, test prompt (`:58`, `:101-152`).
  `SignInWindow` runs the entry's sign-in command if it has one and polls
  status, polling at the test-prompt interval when the status reading is
  `.testPrompt` (`Sources/LeverageHelper/SignInWindow.swift:20-44`).
  `SignInStatus.check` interprets `StatusCheck.Reading` generically
  (`Sources/LeverageKit/SignInStatus.swift:32-90`).
- **Account facts (plan, email).** `AccountFacts` switches on the provider:
  Claude reads its status JSON, Codex its app-server, everything else gives
  nothing (`Sources/LeverageHelper/Readers/AccountFacts.swift:16-31`).
- **Login usage.** `UsageRead.readLogin` needs a tested version, a reader
  and a catalog entry (`Sources/LeverageHelper/UsageRead.swift:106-110`).
  `UsageReaders.reader(for:)` registers only Codex (`Readers/UsageReader.swift:26-31`).
  `ClaudeUsageReader` exists (`Readers/ClaudeUsageReader.swift:4-21`) but is
  registered only in a test (`Tests/LeverageHelperTests/LoginReaderTests.swift:135`),
  and its parser always answers unavailable
  (`Readers/ClaudeUsageParser.swift:7-9`). `ClaudeResetCache` is referenced
  only by its tests. The code and the contract disagree here:
  `api/contract/readers.json` lists a Claude reader with resets available
  from `.claude.json`, and the PRD table under
  [What each account shows](../../PRD.md#what-each-account-shows) says Claude
  is read from `claude -p /usage`; in the code, no Claude reading is taken.
- **API tokens.** Tokens are kept per credential with their provider
  (`Sources/LeverageHelper/Tokens/TokenVault.swift:4-25`; the Keychain vault
  stores the provider name as `kSecAttrGeneric`, `Tokens/TokenVaults.swift:89`,
  and reads only `apiToken` providers back, `:97`). `ProviderHTTP.get` sends
  the one validity request described by the `TokenProviderEntry`
  (`Tokens/ProviderHTTP.swift:63-98`), with a loopback override for tests
  (`:45-60`). `TokenChecks` special-cases Grok's blocked flags
  (`Tokens/TokenChecks.swift:52-58`). `TokenReaders.read` is an exhaustive
  switch that parses each provider's reply into figures (`Tokens/TokenReaders.swift:9-33`)
  and must list the four login cases to compile (`:30-31`).

## 5. The app

- **Names.** `ProviderNames.name` reads the login names from the catalog and
  switches for the five token names (`Sources/LeverageApp/Credentials/ProviderNames.swift:11-21`),
  which duplicate `TokenProviderEntry.displayName` (`ProviderCatalog.swift:202-210`).
  Its comment says the logins "come from `ProviderCatalog`" (`:4-5`); the
  list `logins` actually comes from `ModelCatalog.providers` (`:8`).
- **Add credential.** Login choices come from `ProviderNames.logins`, token
  choices from `ProviderCatalog.tokenEntries`
  (`Sources/LeverageApp/Credentials/AddCredentialModel.swift:111-118`).
  `oneForTheMac: Set<Provider> = [.gemini, .grok]` (`:80-81`) restates the
  catalog fact "no account folder variable".
- **Gemini special cases.** Copy for a provider with no sign-in command is
  keyed on `== .gemini` in `AddCredentialModel.swift:302`,
  `CredentialsModel.swift:101`, `NeedsYou/NeedsYouModel.swift:131`. The
  "cannot review" rule is restated in `ConnectAgentModel.swift:139-146`,
  `ChangeAgentModel.swift:133-141` and `Setup/Assistant/SetupAssistantModel.swift:64`,
  `:186-194`, `:304`, mirroring `RunnerConfiguration.reviews`.
- **Logins only for agents.** Connect, Change and the roster filter
  credentials to `.login` (`ConnectAgentModel.swift:223`, `RosterModel.swift:201`,
  `AgentWait.swift:16-19`); the setup assistant states "an API token runs
  no agent" (`SetupAssistantModel.swift:187`). Handoff shows a token row as
  "not used for work yet" (`Sources/LeverageApp/Handoff/HandoffModel.swift:217-220`).
- **Model pickers.** `AgentSettingChoice.models` and `.efforts` read only
  `ModelCatalog` and `nativeEffort` (`Sources/LeverageApp/Agents/AgentModelPicker.swift:42-62`);
  `ChangeAgentModel.swift:103` and `RosterModel.swift:68-70` read
  `nativeEffort` too. These are already data-driven.
- **Defaults.** `ConnectAgentModel.provider` defaults to `.claude`
  (`ConnectAgentModel.swift:81`); `NeedsYouModel.swift:475` falls back to
  `.claude` for a failure line.

## 6. Stand-ins

- `mac/Tests/StandIns/bin/{claude,codex,agy,grok}` each exec
  `provider_tool.py <tool>` (for example `bin/claude`, two lines).
- `provider_tool.py` hard-codes per tool: `VERSIONS` (`:141-144`),
  `ACCOUNT_VARIABLES` (`:146`), `PROVIDER_FOLDERS` mapping `agy` to
  `gemini` (`:154`), one function per tool (`claude` `:580`, `codex` `:610`,
  `agy` `:646`, `grok` `:668`) and the `TOOLS` table (`:768`).
- `provider_api.py` serves the five token validity endpoints from
  `ENDPOINTS` (`:22-28`); there is no stand-in for a model API
  (chat or responses endpoint).
- `replies/<provider>/` holds run replies for the four logins and usage
  replies for six providers. `Tests/LeverageKitTests/DetectorFixtureTests.swift:41-90`
  iterates `Provider.allCases.filter { $0.kind == .login }` and requires,
  for every login provider, a detector, one rule per run reply, and run
  replies for each of limit, rate limited, signed out and failed (`:42-47`).
- Outside `mac/`: `scripts/check_reply_fixtures.py:27` hard-codes
  `LOGIN_PROVIDERS`, and `scripts/real_provider_run.sh:71-74` maps provider
  to program.

## 7. Touch points to add one provider today

### A new CLI tool provider, for example opencode

Compile-forced means a generated or exhaustive switch fails to build until
the case is handled. Silent means it builds and fails only at run time or in
a test.

| # | File | Change | Forced? |
| --- | --- | --- | --- |
| 1 | `api/contract/registry.json` | `credential_providers` entry (and `provider_groups` if new); regenerate `Contract.swift` | source |
| 2 | `api/contract/readers.json` | reader entry; regenerates `Contract.swift:1196-1225` | source |
| 3 | `api/contract/models.json` | models, efforts, `native_effort`; regenerates `ModelCatalog.swift` | check script |
| 4 | `Sources/LeverageKit/ProviderCatalog.swift:282-359` | new `ProviderEntry` | silent |
| 5 | `Sources/LeverageKit/ProviderCatalog.swift:230-275` | `loginUsage` case | compile |
| 6 | `Sources/LeverageKit/ProviderCatalog.swift:369-377` | vendor install folder, if any | silent |
| 7 | `Sources/LeverageRunner/<X>Driver.swift` | new `ProviderShape` | silent |
| 8 | `Sources/LeverageRunner/ToolDriver.swift:128-137` | `ProviderShapes.shape` case | silent (`default: nil`) |
| 9 | `Sources/LeverageKit/Detection/<X>Detector.swift` | new `Detector` | test |
| 10 | `Sources/LeverageKit/Detection/Detector.swift:47-54` | `Detectors.detector` case | compile |
| 11 | `Tests/StandIns/replies/<id>/run-*.json` | four run replies (plus status reply) | test |
| 12 | `Tests/StandIns/bin/<tool>`, `provider_tool.py` | stand-in program, `VERSIONS`, `ACCOUNT_VARIABLES`, `PROVIDER_FOLDERS`, handler, `TOOLS` (`:768`) | test |
| 13 | `Sources/LeverageHelper/Tokens/TokenReaders.swift:30` | add to the login case list | compile |
| 14 | `Sources/LeverageApp/Credentials/ProviderNames.swift:19` | add to the login case list | compile |
| 15 | `Sources/LeverageApp/Credentials/AddCredentialModel.swift:81` | `oneForTheMac`, if no account folder | silent |
| 16 | `RunnerConfiguration.swift:230`, `ConnectAgentModel.swift:139-146`, `ChangeAgentModel.swift:133-141`, `SetupAssistantModel.swift`, copy files | if its read-only mode cannot review | silent |
| 17 | `Readers/UsageReader.swift:26-31`, new reader, `AccountFacts.swift:16-31` | if usage or plan is read | silent |
| 18 | `scripts/check_reply_fixtures.py:27`, `scripts/real_provider_run.sh:71-74` | provider lists | check |
| 19 | `docs/PRD.md` Two kinds and What each account shows tables, `CHANGELOG.md` | a new provider is a PRD change | review |

That is about 19 places in 15 or more files, of which 4 Swift switches
force the change at compile time and 6 or more fail silently. The API side
(validation of the provider in Rails) is outside this map and adds more.

### OpenRouter (or any API provider) as a task-running provider

OpenRouter already exists as a credential (`Provider.openrouter`, its
`TokenProviderEntry`, its usage reader at `TokenReaders.swift:15-17`). To run
a task on it:

| # | File | Change |
| --- | --- | --- |
| 1 | `docs/PRD.md` Open decisions | settle "What carries out a task on an API token" first; AGENTS.md says not to guess an undecided section |
| 2 | `RunnerConfiguration.swift:100-123` | admit a non-login provider: no tool path, no account folder |
| 3 | `ToolDriver.swift:83-85` plus a new driver | an agent loop over HTTP: model calls, tool calls (read, edit, shell) confined to the work folder, the purpose's read-only rule, time limit, token count |
| 4 | `ToolDriver.swift:49-53`, `ToolRunRecord.swift:7-28` | a failure record that is not stdout, stderr and an exit status (HTTP status, headers, error body) |
| 5 | `Detector.swift:47-54` plus a new detector | limit, rate limit and sign-out from HTTP replies (401, 402, 429, quota bodies) |
| 6 | `Interruption.swift:58-67` | a sign-in check that is not a CLI status command (the token validity request) |
| 7 | `Launcher.swift:56-75`, `RunnerProbe.swift:15-38` | start a runner with no located tool; get the token to the run (the vault is in the helper, `TokenVault.swift:21-25`) without a command line or file |
| 8 | `main.swift:43-49`, `Probe.swift:11-18`, `EvalRun.swift:111`, `:325-327` | construct the new driver; eval refuses non-login providers |
| 9 | `api/contract/models.json`, `scripts/check_model_catalog.py` | models for a token provider (the check refuses them today) |
| 10 | `ConnectAgentModel.swift:223`, `RosterModel.swift:201`, `AgentWait.swift:16-19`, `HandoffModel.swift:217-220`, `SetupAssistantModel.swift:187` | offer token credentials for agents and in handoff |
| 11 | `Tests/StandIns/provider_api.py:22-28` | a model-API stand-in with tool calls, plus run replies for the detector test |
| 12 | Server side | token candidates become available (PRD, Candidate term) |

That is at least 12 areas, and three of them (the agent loop, the token
handoff to the runner, the HTTP failure record) are new mechanisms rather
than additions to an existing table.

## 8. Coupling problems

1. **Provider facts have many homes.** One provider's facts are split across
   `registry.json`, `readers.json`, `models.json`, `ProviderCatalog.swift`,
   a driver, a detector, readers and app constants. Several restate each
   other: `oneForTheMac` (`AddCredentialModel.swift:81`) restates
   `accountFolderVariable == nil`; token display names in `ProviderNames.swift:14-18`
   restate `ProviderCatalog.swift:202-210`; driver effort flags restate
   `native_effort`. This works against AR-002.
2. **The Gemini review rule is restated in at least five places**
   (`RunnerConfiguration.swift:230-232`, `RunnerLoop.swift:143`,
   `ConnectAgentModel.swift:139-146`, `ChangeAgentModel.swift:133-141`,
   `SetupAssistantModel.swift:64,186-194,304`) instead of one capability
   flag. "No sign-in command" copy is keyed on `.gemini` in three more
   (`AddCredentialModel.swift:302`, `CredentialsModel.swift:101`,
   `NeedsYouModel.swift:131`) though the catalog already says it
   (`signIn.arguments == nil`).
3. **Four parallel factory switches** (`ProviderShapes`, `Detectors`,
   `UsageReaders`, `TokenReaders`) keyed on the same enum, in three modules,
   with mixed exhaustiveness: two use `default: nil`, so a missing case is
   silent.
4. **The login/token split is hard-coded at every layer** (`facts.kind ==
   .login` at `RunnerConfiguration.swift:103`, `EvalRun.swift:325`; the
   `credentialKind` branch at `AddChecks.swift:65`, `UsageRead.swift:70-75`;
   `.login` filters in the app), so "kind" means both "how it signs in" and
   "whether it can run work".
5. **The failure record is subprocess-shaped.** `ToolRunRecord` and every
   detector assume stdout, stderr and an exit code; an HTTP provider does
   not fit the `Detector` protocol without a new record type.
6. **A driver and its detector are a pair split across modules**
   (LeverageRunner and LeverageKit) with no shared type tying output format
   to detection rules.
7. **`ProviderEntry.id` is a `String`** (`ProviderCatalog.swift:120`) and is
   converted to and from `Provider` (`:140-142`, `ProviderNames.swift:12`,
   `AccountFacts.swift:18`, `Launcher.swift:58`), so lookups can miss without
   a compile error.
8. **Grok-specific path for every tool** (`ProviderCatalog.swift:375`).
9. **Placeholder providers**: `Interruption(provider: .claude, ...)` in
   `RunnerLoop.swift:95`, `.claude` defaults in `ConnectAgentModel.swift:81`
   and `NeedsYouModel.swift:475`.
10. **Dead or unregistered code**: `ClaudeUsageReader`, `ClaudeUsageParser`
    and `ClaudeResetCache` have no production caller, while
    `readers.json` and the PRD describe a working Claude reader.
11. **Stand-ins duplicate the catalog** in Python (`provider_tool.py:141-154`),
    and the scripts keep their own provider lists.

## 9. Invariants a refactor must keep

From the PRD ([Credentials](../../PRD.md#credentials),
[Two kinds](../../PRD.md#two-kinds), [Handoff](../../PRD.md#handoff),
[Clients](../../PRD.md#clients), [Reading usage](../../PRD.md#reading-usage)),
the architecture rules, and the code:

- **No secret leaves the Mac or reaches a log.** Tokens stay in the
  Keychain and never reach the server; logins stay inside the provider's
  tool. The seat token reaches a run only through the environment, never a
  command line or file (PRD, Two kinds; `Launcher.swift:136-170`).
- **The allow-listed tool environment.** Every tool gets only the base
  variables, its entry's extras and its account folder variable; no
  `LEVERAGE_` variable passes (`ProviderCatalog.swift:384-407`,
  `RunnerConfiguration.swift:141`).
- **Tool output is never logged, kept or sent.** `ToolRunRecord` is not
  `Codable` and prints only sizes (`ToolRunRecord.swift:3-6`, `:36-52`);
  `Interruption` logs only the outcome kind (`Interruption.swift:77`).
- **Read-only purposes stay read-only.** A review and a check may not edit
  files; no driver passes a permission-skipping flag
  (`ToolDriver.swift:4-12`, `ClaudeDriver.swift:9-13`, `GrokDriver.swift:9`).
- **Handoff on limits and sign-outs.** A limit or sign-out stops the
  account with a `RunEndReport`; a short rate limit retries 5, 15, 45 s; a
  run with no credential detects nothing (`Interruption.swift:31`,
  `:74-126`; PRD, Handoff).
- **Sign-out detection prefers the tool's own error fields** and never
  reads the agent's answer as a limit (`ClaudeDetector.swift:5-10`,
  `GrokDetector.swift:5-15`).
- **Each detector rule names a reply file with its basis**, and every login
  provider has limit, rate limited, signed out and failed replies
  (`DetectorFixtureTests.swift:41-90`; ADR 0009).
- **Usage readers run only on tested tool versions** and never sign in,
  open a browser or spend a reset (`UsageRead.swift:106-120`,
  `VersionGate.swift`; PRD, Reading usage; ADR 0018).
- **Account folders are created, never adopted**, and removed only when
  ownership is proven (`AccountFolders.swift:4-8`,
  `AccountFolderRemoval.swift:12-19`).
- **Installers only from allow-listed HTTPS hosts**
  (`ProviderCatalog.swift:105-114`, `ToolInstaller.swift:42-43`).
- **Model and effort only from the model catalog** (PRD, Two kinds; UX
  decisions in `api/contract/models.json`), and `native_effort` matches what
  the driver passes.
- **No automated test reaches a real provider**: tools are found only
  through `LEVERAGE_TOOL_DIR` on stand-ins, and the token API only through
  the loopback override (`ProviderCatalog.swift:365-372`,
  `ProviderHTTP.swift:45-60`; AGENTS.md, Build, test, and run).
- **Contract generation**: `Contract.swift` and `ModelCatalog.swift` change
  only by regenerating from `api/contract/` (AR-002), and the PRD tables
  must match the contract (`scripts/check_contract_tables.py`).
- **Dependency directions**: runner and helper never import each other;
  shared provider code goes in LeverageKit (AR-005, ADR 0005). A new
  dependency, such as an HTTP or LLM SDK, is declared (AR-004); a
  hard-to-reverse choice gets an ADR (AR-003); one mechanism per concern
  (AR-006); tests fail before the change (AR-007).
- **Open decision**: running a task on an API token is not settled in the
  PRD, so an API-provider runtime needs the owner's decision recorded there
  before it is built.

## Not verified here

- The Rails side (`api/`) was not read for provider handling beyond the
  contract files; its validation and candidate rules add touch points.
- Whether the four detectors' invented replies match real tool output is
  as unverified as their `basis` fields say.
