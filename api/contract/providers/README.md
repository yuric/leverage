# Adding a provider or a harness

This guide is where every new provider, harness or wire family starts: it
says how Leverage describes them and lists every file to change and every
check to run for each kind of addition (PRD FR-084).

The architecture is [ADR 0022](../../../docs/adr/0022-providers-and-harnesses.md);
the requirements are the PRD's
[Providers and harnesses](../../../docs/PRD.md#providers-and-harnesses).
It is being built in steps (the
[migration plan](../../../docs/research/multi-provider-architecture/option-descriptor-registry-two-ports.md#6-migration-plan)),
so the recipes below name both the descriptor files and the hand-written
places that still restate their facts. A pull request that changes one of
these steps, a descriptor schema or a kind of harness updates this guide.

## The model

- A **provider** issues and bills a credential: `claude` (a login),
  `claude_api` (an API token), `openrouter`. Its name, kind and provider
  group are in `api/contract/registry.json` `credential_providers`. Every
  other fact about it is in its **provider descriptor**,
  `api/contract/providers/<provider>.json`.
- A **harness** carries out the work on a credential: `claude_code`,
  `codex`, `agy` (Antigravity) and `grok` (Grok Build) today. Its facts
  are in its **harness descriptor**, `api/contract/harnesses/<harness>.json`
  (see [the harnesses folder](../harnesses/README.md)).
- A **run** is one harness on one credential. A harness has one of two
  runtimes:
  - `cli_tool`: the runner starts the provider's own command-line tool
    and reads its output. Every harness today is one.
  - `leverage_loop`: a loop Leverage runs over a provider's API. It is not
    built. A token runs on a command-line harness that takes a key,
    opencode first ([ADR 0024](../../../docs/adr/0024-tokens-through-opencode.md));
    the loop stays a possible later answer.
- A **wire family** is a provider API's request and reply format
  (`openai_chat`, `openai_responses`, `anthropic_messages`,
  `gemini_generate`). Every token provider records the families its chat
  endpoint speaks (`api.wire_families`), the endpoint's base address
  (`api.chat_base_url`) and the rules that judge a failed request on it
  (`api.http_outcomes`). Today each speaks `openai_chat`.
- A token runs on the one harness whose `accepts.api_token_wire_families`
  meets its provider's `api.wire_families`; the generator refuses a
  provider that two harnesses would accept (ADR 0024 item 5).
- Every run ends in an answer or in one outcome: limit, rate limited,
  signed out or failed. Handoff, the holds and the restart sweep act on
  the outcome, never on the provider or the harness (FR-066).

Today every login runs on exactly one harness and every token provider
runs on opencode (`harnesses/opencode.json`, the one harness that accepts
`openai_chat`). Every token provider says `"runs_work": true`. OpenRouter,
an aggregator, counts as its own provider (FR-075). Switching a provider
on is its own pull request (FR-071).

## Where each fact lives

| Fact | Home |
| --- | --- |
| Provider name, kind, group | `api/contract/registry.json` |
| Display name, carries out work, single login, a token's API (base address, token header, validity request, reader kind, allowed response headers, wire families, chat base address, HTTP outcome rules) | `api/contract/providers/<provider>.json` |
| Runtime, accepted logins and wire families, can review, can act, can run commands, whether a mention can run with file and shell tools off or under best-effort isolation, whether an agent the app runs on it has an image tool, whether a token's key is hidden from its commands, the two subagent facts (whether its usage reading includes subagents, and the way to turn them off), the tool (program, version, account folder variable, key variable, status check, sign-in, installer, extra environment, extra search folders) | `api/contract/harnesses/<harness>.json` |
| A login's models, efforts, default model, whether the driver passes an effort; a token provider's priced snapshot (each model's vendor, tools, context window and price) | `api/contract/models.json` |
| The reply file each HTTP outcome rule names | `mac/Tests/StandIns/replies/<harness>/<provider>/run-*.json` |
| Usage figures and tested tool versions | `api/contract/readers.json` |
| Field names, closed values, the base-address host allow-list | `api/contract/meta/providers.schema.json`, `harnesses.schema.json` |
| Swift copies | `mac/Sources/LeverageKit/Generated/Contract.swift` (`Provider.descriptor`, `Harness.descriptor`) and `ModelCatalog.swift` |
| The stand-ins' copy | `mac/Tests/StandIns/providers.json` |
| A harness's command line, output reading, and limit and sign-out rules | `mac/Sources/LeverageRunner/Harnesses/<Harness>/<Harness>Translation.swift` (one `HarnessTranslation` each; [the folder](../../../mac/Sources/LeverageRunner/Harnesses/README.md)) |
| A token's verdict | `mac/Sources/LeverageKit/Providers/TokenValidity.swift`, per reader kind; the helper's `Tokens/TokenChecks.swift` turns it into the check's result |
| A token's usage figures | `mac/Sources/LeverageHelper/Tokens/TokenReaders.swift` |
| Every provider request on the Mac and its guards | `mac/Sources/LeverageKit/ProviderHTTP.swift` (FR-079); the runner builds it in `mac/Sources/LeverageRunner/RunnerHTTP.swift` |
| How a failed provider request is judged | `HTTPReplyRecord` and `HTTPOutcomes` in `mac/Sources/LeverageKit/Detection/` (FR-067), from the provider's `api.http_outcomes` |
| A run's usage | `RunUsage` in `mac/Sources/LeverageRunner/RunUsage.swift`, in each `ToolAnswer` |

`scripts/generate_swift_contract.py` writes the Swift copies and the
stand-ins' copy from the descriptors. Never edit them by hand.

A tool's installer is one of three kinds, or null, when Add credential asks
the owner to install the tool: `script`, the vendor's script run with its
shell; `archive`, a release archive unpacked into the support folder; or
`binary`, a vendor's signed program the helper fetches itself. A `binary`
installer names the address that answers the current version, the
program's address with `{version}`, the Apple team that signs it, the folder
under the home folder it goes in, and the vendor's script that Add credential
offers to copy. The helper runs the program only after `codesign` finds that
team and Apple's notarization (`mac/Sources/LeverageHelper/ToolInstaller.swift`).

### What reads the descriptors now

- The generator, and through it `Contract.swift` and the stand-ins' copy.
- `mac/Tests/StandIns/provider_api.py` (token endpoints and headers) and
  `provider_tool.py` (account variables, reply folders).
- `scripts/check_reply_fixtures.py` (login providers, allowed response
  headers, and the harness folders the HTTP outcome rules name).
- `scripts/check_model_catalog.py` (a token snapshot only for a provider
  that names its wire families) and `scripts/refresh_models.py` (the
  listing address, token header and allowed hosts).
- The server, only through `Leverage::Providers`
  (`api/lib/leverage/providers.rb`): a provider's group, kind, whether it
  carries out work, whether it allows a single login, its display name,
  its wire families, the harness that runs it (by login or by wire
  family) and whether that harness can review or is a command-line tool.
  `Leverage::ModelCatalog` (`api/lib/leverage/model_catalog.rb`) reads a
  token model's price, tools, context window and vendor. No other Ruby under `api/lib/` or `api/app/` names a
  provider; `scripts/check_provider_ids.py` fails when one does.
- LeverageKit's `ProviderHTTP`, from a token provider's `api`: the
  validity request's address and method, the token header, the fixed
  request headers and the allowed response headers. `HTTPReplyRecord`
  keeps only those allowed headers, and `TokenValidity` reads the
  `reader` kind.
- The Mac app and the helper, through `ProviderTables` in
  `mac/Sources/LeverageKit/ProviderTables.swift`: which harness runs a
  provider, `runsWork`, `singleLogin`, `canReview` and whether the tool
  has a sign-in command. Connect, Change, the roster and the setup
  assistant offer only credentials that run work and hide from a Reviewer
  a login whose harness cannot review; Handoff shows a credential that
  runs no work as not used for work yet; Add credential marks a single
  login; the sign-in copy follows the tool's sign-in command.
  `ProviderCatalog.entries` (each login's tool) and
  `ProviderCatalog.tokenEntries` (each token provider's harness tool,
  opencode, which the helper's launcher finds for a token's run) are built
  from the harness descriptors, a token's validity request is its provider's
  `descriptor.api`, the app's names are the descriptors' display names,
  and `ProviderCatalog.loginUsage`, `UsageReaders` and `AccountFacts` are
  keyed by harness. `scripts/check_provider_ids.py` fails on
  `oneForTheMac`, a comparison with a provider or harness case
  (`== .gemini`) or a `case` pattern on one in `mac/Sources/` outside its
  allowed paths: the generated files, `ProviderTables.swift`,
  `ProviderCatalog.swift` (case patterns only, for `loginUsage`), the harness
  translations and the helper's usage readers. The script says why each
  is allowed.
- The runner, also through `ProviderTables`: the one harness that runs the
  seat's provider (`RunConfiguration.harness`), whose runtime chooses the
  driver and whose `canReview` decides whether a Reviewer starts and
  whether General takes reviews; its `hasImageTool` adds `image_tool` to
  the capabilities the run declares when it starts (FR-038). `HarnessTranslations.translation(for:provider:)`
  switches over the generated `Harness` enum with no `default`, so the
  run's harness always has its translation. The helper's
  `Launcher.harnessRuntime(for:)` asks `ProviderTables` the same question.
  `Interruption` asks the harness's translation about a failed tool run,
  and `HTTPOutcomes.rules(for:)` about a failed provider request; that
  lookup answers the provider's generated `api.httpOutcomes`, and no rules
  for a login. opencode's translation reads the provider's
  `api.chatBaseURL` for its inline configuration and judges its `error`
  and `retry` lines by `HTTPOutcomes.rules(for:)`. A token run's
  `RunConfiguration` reads its model's price from `ModelCatalog.tokenEntry`.

## Rules every descriptor follows

- For FR-038, record `has_image_tool` in each harness descriptor: whether
  an agent the app runs on it can make a picture file with an
  image-generation tool, with the runner's own flags. The runner declares
  `image_tool` for each run on a harness that says true, and the Needs
  you item "Needs an agent with an image tool" names those harnesses.
  True needs evidence `probe` from a real run whose prompt asked for a
  picture and that wrote one in the work folder; leave it false while no
  such run has been made, with evidence `unverified`.
- For FR-221, record `subagent_usage_read` and `subagent_off` in each
  harness descriptor, each with the tool version it was checked on, or
  null when it never was. `subagent_usage_read` is `true` only when the
  runner's reading includes every subagent's usage and, for a harness that
  runs tokens, reads each subagent request's usage as it arrives; otherwise
  `false` or `unknown`. `subagent_off` names the way the runner turns
  subagents off, or `none`; a new way also needs its case in the runner's
  translation. FR-221 applies a named way even when it was never run. For
  now, as a temporary narrowing while
  [question 63](../../../docs/IMPLEMENTATION.md#questions-for-the-owner)
  waits for the maintainer's probe, the reference runner applies a way only
  once its evidence is `probe`, from a run that asked for a subagent and
  saw none start.
- For FR-131, record `can_disable_file_and_shell_tools` in each harness
  descriptor. Cite the vendor source and the CLI version checked in its
  `sources` entry. Require a run-scoped setting that makes all file and
  shell tools unavailable, including tools reachable through MCP or
  delegation. Account, project and managed settings may load hooks and
  plugins before the model responds. Cite the controls covering those
  paths in the credential mode the harness uses. Leave the value false
  while any path is unverified.
- Also record `best_effort_isolation`
  ([ADR 0033](../../../docs/adr/0033-best-effort-isolation-for-app-run-replies.md)):
  true when the owner accepts what the tool offers for a mention
  reply or a recommendation, sourced to the owner's decision. Its note names
  those flags and what they leave on, and says the isolation is not
  verified. The harness's translation then conforms to
  `IsolatedHarnessTranslation`, whose `isolatedArguments` never uses a
  build's flags. It is true for all five shipping harnesses. A harness
  whose tool has no restricting flag says so in its note, as Antigravity's
  does: it replies with full tools. An app-run seat on a harness with it
  false cannot reply in chat or give a recommendation, and the server
  refuses both to it.
- Also record `reply_restricts_tools`: true when that isolated invocation
  passes a flag meant to restrict the tool (read-only flags, a read-only
  agent or plan mode), false when it runs with full tools, as
  Antigravity's does. Source it to the translation's `isolatedArguments`
  and say in its note that the restriction is not verified. The
  `orchestrator` alias prefers a seat whose harness sets it (FR-154).
- It carries `"schema_version": 1`. The generator refuses any version it
  does not read, so a new version changes the schema, the generator and
  this guide together.
- Its file is named after its `provider` or `harness`.
- Every fact has an entry under `sources`, keyed by its name or dotted
  path (`api.base_url`, `tool.status`), with where it is stated (see
  [How to cite a source](#how-to-cite-a-source)) and an `evidence` level:
  `probe`, `probe (full environment)`, `help`, `documented`, `unverified`,
  `schema` or `PRD`. These are the kit's `Evidence` levels; `models.json`
  admits only the first four.
- A token's `base_url` is `https` on a host in the schema's
  `allowed_host` list, with no user, port, query or fragment. No contract
  file may name a loopback host (FR-078). A test reaches a stand-in only
  through the Mac's guarded loopback override, never through a descriptor.
- A provider that carries out work runs on exactly one harness.
- A token provider states `api.wire_families`, `api.chat_base_url` and
  `api.http_outcomes` together or not at all. The chat base address
  follows the same host rules as `base_url`.
- Each `http_outcomes` rule names a status and, for a 403, an error code
  that says the key is invalid; a limit names an error code or an allowed
  response header and its `window`. A whole-number `error.code` is matched
  as its decimal text, and every code is at most 64 bytes (FR-067). The
  rule names its reply file under `mac/Tests/StandIns/replies/`, whose
  `meta` gives the same provider, outcome, window and basis; the
  generator refuses a rule its file does not show. A rule is `invented`
  until a real reply is recorded (ADR 0009).
- A command-line harness that accepts a token wire family names
  `tool.key_variable` and records `key_hidden_from_commands` with its
  evidence (FR-069); no other harness names either.

## How to cite a source

A fact's `source` is one of two things:

- an external page, by its `https://` address (a vendor's documentation,
  for `documented`);
- lines of this repository, as a GitHub permalink at a full 40-character
  commit:
  `https://github.com/yuric/leverage/blob/<commit>/<path>#L<n>` or
  `…#L<n>-L<m>`. A Markdown file takes `?plain=1` before the `#`
  (`…/docs/PRD.md?plain=1#L693`), so that the link opens on its lines.

A bare `path:line` is refused, and so is a repository link at a branch,
a short commit or with no lines: such a citation keeps naming the same
line numbers after the code moves, and nothing notices that they no
longer hold the fact. To pin one:

1. Read the code or document on `main` and find the lines that hold the
   fact today; do not reuse an older citation's numbers.
2. Take the commit with `git fetch origin && git rev-parse origin/main`.
3. Write `https://github.com/yuric/leverage/blob/<that commit>/<path>#L<n>-L<m>`
   and keep the fact's `evidence` level.

`scripts/generate_swift_contract.py` refuses any other form and names the
fact; the descriptor schemas' `source` pattern says the same. A permalink
does not go stale, but it says only what was true at its commit: when a
fact's value changes, its source is pinned again at a commit that holds the
new value.

## Recipes

Each recipe ends with the [checks](#checks). Product changes go to the PRD
first: a provider is a row of the
[Two kinds](../../../docs/PRD.md#two-kinds) and
[What each account shows](../../../docs/PRD.md#what-each-account-shows)
tables.

### A token provider on a known wire family

A token provider whose host can go on the allow-list and whose validity
reply one of today's reader kinds reads (`anthropic_models`,
`openai_models`, `gemini_models`, `xai_key`, `openrouter_key`).

1. `api/contract/registry.json`: a `credential_providers` entry with kind
   `api_token`, and its group in `lists.provider_groups` if new.
2. `api/contract/openapi.json`: the name in the seven provider enums
   (`PathProvider`, `Seat`, `ConnectSeatRequest`, `ConnectAgentRequest`,
   `Credential`, `AddCredentialRequest`, `HelperRequestParams`).
3. `api/contract/readers.json`: its reader, in registry order.
4. `api/contract/providers/<provider>.json`: `runs_work` false,
   `single_login` false, and `api`. A host not on the allow-list is a
   change to `meta/providers.schema.json` (`allowed_host` and the
   `base_url` pattern, which the contract test holds equal), reviewed on
   its own.
5. If its chat endpoint speaks a wire family a harness accepts, in the
   same file: `api.wire_families`, `api.chat_base_url` and
   `api.http_outcomes`, each with its source (see
   [Rules every descriptor follows](#rules-every-descriptor-follows)), and
   the reply file of each rule plus one bare 403 under
   `mac/Tests/StandIns/replies/<harness>/<provider>/run-*.json`. Each is
   that harness's run reply (for opencode, an `error` line), made up and
   with no account detail (`scripts/check_reply_fixtures.py`).
6. `api/contract/models.json`: a token snapshot for it, after the login
   entries, if it has wire families. Each model has `id`, `vendor`,
   `supports_tools`, `context_window` and a `price` from the vendor's
   pricing page: input, output, cache read and cache write in US dollars
   per million tokens as decimal strings (`cache_write` null where the page
   states none), and a `long_prompt` tier where the page prices long
   prompts apart. Leave out a model you cannot price with a source.
   `scripts/refresh_models.py` (maintainer only) later rewrites the ids
   and dates from the provider's listing and keeps the prices.
7. Run `python3 -I scripts/generate_swift_contract.py` and commit the
   regenerated files.
8. Nothing on the Mac: `ProviderHTTP`, `TokenValidity` (the token
   check's verdict) and `TokenReaders.read` follow the descriptor's `api`
   and its reader kind, `HTTPOutcomes` its rules, `ProviderTables` its
   harness, and the app takes its name from the descriptor.
9. `mac/Tests/StandIns/replies/<provider>/usage-*.json`: its validity
   replies. `provider_api.py` serves the endpoint from the stand-ins' copy.

10. `docs/PRD.md`: its name in the Providers cell of the API token row of
    [Two kinds](../../../docs/PRD.md#two-kinds), and its row in the API
    token table of [What each account shows](../../../docs/PRD.md#what-each-account-shows)
    (display name, `GET` and the validity address, what it reports).
    `scripts/check_contract_tables.py` fails until both agree with the
    descriptors. A provider that runs through a command-line harness adds
    nothing else to the PRD.

`scripts/made_up_provider_check.py` takes steps 1 to 7 and 9 and 10 for a
made-up provider in a copy of the repository, in CI (FR-076): any step
this recipe needs and does not name fails it. It is the recipe's test, so
a change to the steps changes it too.

A new reader kind is code: a value in the schema's `reader` list and its
branch in `TokenReaders` and, if it decides the check, `TokenValidity`.

### A new wire family

A wire family is a value of both schemas' wire family lists, which the
generator holds equal. A family is useful once a harness accepts it: a
command-line harness that speaks it (next recipes) or Leverage's own loop
with an adapter and a stand-in. That pull request adds the value where
missing, the harness's `accepts.api_token_wire_families`, the providers'
`api.wire_families`, and a recipe here.

The pieces a run on a provider's API will use exist already (migration
step 10), with nothing calling them for a run yet:

- `ProviderHTTP` (LeverageKit): the executor, with every guard of the
  token checks. It sends only the validity GET; the bounded POST a loop
  needs comes with the loop.
- `RunnerHTTP` (runner): the executor built from the runner's own
  program, so a bundled runner refuses the loopback override.
- `HTTPReplyRecord` and `RunEvidence` (LeverageKit `Detection/`): the
  bounded record of a failed request. It reads `error.code` and
  `error.type` in the shape `openai_chat` and `anthropic_messages` share;
  each family's adapter will extract its own fields.
- `HTTPOutcomes` (LeverageKit `Detection/`): the evaluator, over the
  provider's generated `api.httpOutcomes` (`HTTPOutcomeRule` values).
  `HTTPOutcomesTests` reads each rule's reply file and the provider's bare
  403 and holds each to the outcome its `meta` expects.
- `Interruption` (runner): routes a reply record to `HTTPOutcomes` and
  treats its rate limit as a failure.
- `RunUsage` (runner): input, output and cache tokens and a stated cost
  in each answer. `RunPricing` computes a token run's spend from it and the
  model catalog's prices, request by request (FR-077); `SpendMeter` holds
  the running total against the per-run ceiling.
- Not built: the tool version a run with no command-line tool reports
  (FR-081), a `TODO` in `Interruption.report`.

### A new command-line harness

1. `api/contract/harnesses/<harness>.json`: `runtime` `cli_tool`, the
   logins it `accepts`, `can_review`, `can_act`, `can_run_commands`,
   `can_disable_file_and_shell_tools`, `best_effort_isolation`,
   `reply_restricts_tools`, `has_image_tool` and the `tool` block, each
   with its source. A harness today runs a login,
   so it comes with a login provider (next recipe) or replaces an
   existing provider's harness. `tool.extra_search_folders` lists the
   folders, relative to the home folder and with no `.` or `..` part,
   where only this tool is looked for and which only its `PATH` holds,
   after the folders every tool shares; `[]` when the shared ones are
   enough. Never add a folder there for another harness's tool. A
   `binary` installer's install folder is looked in before every other
   folder, so the program whose signature the helper checked is the one
   found.
   `tool.set_environment`, optional, names variables every run of the
   tool is given with a fixed value, such as Grok's
   `GROK_DISABLE_AUTOUPDATER`; they never replace `PATH` or the account
   folder variable, and they override the same name in Leverage's own
   environment. The schema refuses `PATH`, `HOME`, `TMPDIR`, `LANG`,
   `USER` and any `LEVERAGE_`, `DYLD_` or `LD_` variable there, and a contract
   test refuses the harness's key or account folder variable.
2. `api/contract/openapi.json`: the harness in `HelperRequestParams`'s
   `harness` enum. Regenerate; the generated `Harness` enum gains the case.
3. Its translation,
   `mac/Sources/LeverageRunner/Harnesses/<Harness>/<Harness>Translation.swift`,
   named after the descriptor's id (`claude_code` is `ClaudeCode`): one
   `HarnessTranslation` with its arguments for each purpose, the reading
   of its answer, and its limit and sign-out rules, each rule naming its
   reply file and basis. Add its case to the exhaustive `switch` in
   `HarnessTranslations.translation(for:)` (`Harnesses/HarnessTranslation.swift`),
   and its cases in `ProviderCatalog.loginUsage`, `UsageReaders.reader` and
   `AccountFacts`: the compiler names each. Whether it can review is only
   its descriptor's `can_review`. Its tool's `ProviderEntry` is built from
   the descriptor.
4. Stand-ins: `mac/Tests/StandIns/bin/<tool>`, its `VERSIONS` entry,
   handler and `TOOLS` row in `provider_tool.py`, its name in
   `mac/Tests/LeverageTestSupport/StandIns.swift` `toolNames`, and run
   replies under `replies/<provider>/` for limit, rate limited, signed out
   and failed (the runner's `DetectorFixtureTests` requires each, for
   every login the harness accepts).
5. `scripts/real_provider_run.sh`: the provider-to-program map, for the
   maintainer's check.
6. Documents: [ARCHITECTURE, Providers' tools](../../../docs/ARCHITECTURE.md#providers-tools)
   and `CHANGELOG.md`.

### A login provider

1. Registry, `openapi.json` and `readers.json` as for a token, with kind
   `login`. Extend the literal login list in
   `api/test/contract/readers_test.rb`.
2. `api/contract/models.json`: its models, each with evidence
   (`scripts/check_model_catalog.py` fails on a login without an entry).
3. `api/contract/providers/<provider>.json`: `runs_work` true and
   `single_login` true when its tool has one sign-in for the Mac.
4. A harness that accepts it: a new one (previous recipe) or an existing
   one's `accepts.logins`.
5. Regenerate.
6. The server, the app and the database read `single_login` and
   `can_review` from the descriptors. A new single-login provider needs no
   migration (FR-064). Changing an existing provider's `single_login` does
   not change rows already added: that needs a migration that checks for
   duplicates and sets the column, as
   `api/db/migrate/20261201010000_add_single_login_to_credentials.rb` does.
   If its usage or plan is read, add a reader in `UsageReaders` and
   `AccountFacts` in the helper, keyed by its harness.
7. Documents: the PRD tables above, ARCHITECTURE's Providers' tools, and
   `CHANGELOG.md`.

### A token through a command-line harness

A harness that runs a provider's token on its chat endpoint, as opencode
does on `openai_chat` ([ADR 0024](../../../docs/adr/0024-tokens-through-opencode.md)).

1. `api/contract/harnesses/<harness>.json`, as for any command-line
   harness (the recipe above), with `accepts.logins` empty or its logins, and
   `accepts.api_token_wire_families` the families it runs. No other
   harness may accept a family a provider it runs speaks: the generator
   refuses a provider two harnesses would accept.
2. In the same file, `tool.key_variable`, the one variable of the tool's
   environment that holds the key, and `key_hidden_from_commands`, whether
   the commands the tool runs are kept from reading it, each with its
   evidence (FR-069). `tool.environment` lists only variables without a
   secret.
3. `api/contract/openapi.json`: the harness in `HelperRequestParams`'s
   `harness` enum, which the contract test holds equal to the harness
   files.
4. Each provider it runs has `api.wire_families`, `api.chat_base_url` and
   `api.http_outcomes` with their reply files under
   `mac/Tests/StandIns/replies/<harness>/<provider>/` (first recipe, step
   5), and a priced snapshot in `models.json` (step 6).
5. Regenerate. `ProviderTables.harness(for:)` and
   `Leverage::Providers.harness_for` then answer the harness for each
   such provider; `HarnessTool.keyVariable` and
   `HarnessDescriptor.keyHiddenFromCommands` carry the key facts.
6. Its translation, its stand-in and its case in the exhaustive
   `switch`, as for any command-line harness, and its case in
   `ProviderCatalog.loginUsage`, `UsageReaders.reader` and `AccountFacts`,
   which read no usage from a tool that runs only tokens. The token
   reaches the runner once, on its standard input, and only the tool's own
   environment holds it, in the key variable (FR-069): the translation's
   `environment(_:tool:)` adds `ToolSettings.keyEnvironment(variable:)` to
   that run's child environment, and nothing else holds it. The
   translation is given the provider
   (`HarnessTranslations.translation(for:provider:)`), builds an
   `HTTPReplyRecord` from the tool's report of a failed request, and
   `HTTPOutcomes` decides the outcome from the provider's rules; its
   `rules` name each rule's reply file and the provider's bare 403. It
   reads each request's usage in `watch(line:)`, which `RunPricing` prices
   and the driver stops at the per-run ceiling (FR-077), and it may refuse
   a tool version (`refusal(toolVersion:)`, from `LEVERAGE_TOOL_VERSION`)
   and take the prompt on standard input (`promptOnStandardInput`). Its
   stand-in reads the key variable from the stand-ins' copy
   (`providers.json` `tools.<tool>.key_variable`) and records only whether
   it held a made-up token. `DetectorFixtureTests` reads the reply files
   under `<harness>/<provider>/`.
7. The helper's start request names the harness and the credential kind
   (`HelperRequestParams.harness` and `credential_kind`), so it never
   infers a token run; the launcher refuses a harness that does not run
   the provider, and hands the request's `run_spend_ceiling` to the runner
   as `LEVERAGE_RUN_SPEND_CEILING`. A token run whose model has no price
   in `models.json`, or does not support tools, is refused before any tool
   starts.
8. Turning a provider's `runs_work` to true is a pull request of its own,
   after the stand-in end-to-end cases pass (FR-071): add or adapt a case
   in `mac/Tests/LeverageEndToEndTests/TokenWorkEndToEndTests.swift` and
   run `scripts/e2e_tokens.sh`.

## Checks

Run these from the repository root after any addition:

```bash
python3 -I scripts/generate_swift_contract.py --check
python3 -I scripts/test_generate_swift_contract.py
python3 -I scripts/test_made_up_provider_check.py
docker compose run --rm --no-deps --entrypoint "" -v "$PWD/api:/rails" api bin/contract_test
python3 scripts/check_registry.py
python3 -I scripts/check_provider_ids.py
python3 -I scripts/test_check_provider_ids.py
python3 scripts/check_contract_tables.py
python3 scripts/test_check_contract_tables.py
python3 -I scripts/check_model_catalog.py
python3 -I scripts/test_check_model_catalog.py
python3 -I scripts/check_reply_fixtures.py
python3 -I scripts/test_check_reply_fixtures.py
python3 -I mac/Tests/StandIns/test_provider_tool.py
(cd mac && LEVERAGE_ONLY=kit swift test --filter "ProviderDescriptorTests|ProviderTablesTests|ProviderCatalogTests|ProviderHTTPTests|HTTPReplyRecordTests|HTTPOutcomesTests|TokenValidityTests")
(cd mac && LEVERAGE_ONLY=runner swift test --filter "DetectorFixtureTests|DriverTests|RunConfigurationSplitTests|RunnerConfigurationTests|InterruptionTests|RunUsageTests|RunnerHTTPTests|OpenCodeTranslationTests|ProviderTokenChannelTests")
```

Then the core checks in [AGENTS.md](../../../AGENTS.md#checks), the full check
and build reference in [docs/DEVELOPMENT.md](../../../docs/DEVELOPMENT.md#checks),
and the end-to-end runs for a harness.
