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
    built, and whether a token runs on it or on a command-line tool that
    takes a key is the PRD's open decision "What carries out a task on an
    API token".
- A **wire family** is a provider API's request and reply format
  (`openai_chat`, `openai_responses`, `anthropic_messages`,
  `gemini_generate`). No provider records one yet, since nothing sends a
  model request.
- Every run ends in an answer or in one outcome: limit, rate limited,
  signed out or failed. Handoff, the holds and the restart sweep act on
  the outcome, never on the provider or the harness (FR-066).

Today every login runs on exactly one harness, no harness accepts a token,
and every token provider says `"runs_work": false` (FR-071). Changing that
is its own pull request, after the open decision is settled.

## Where each fact lives

| Fact | Home |
| --- | --- |
| Provider name, kind, group | `api/contract/registry.json` |
| Display name, carries out work, single login, a token's API (base address, token header, validity request, reader kind, allowed response headers) | `api/contract/providers/<provider>.json` |
| Runtime, accepted logins and wire families, can review, can act, can run commands, the tool (program, version, account folder variable, status check, sign-in, installer, extra environment, extra search folders) | `api/contract/harnesses/<harness>.json` |
| Models, efforts, default model, whether the driver passes an effort | `api/contract/models.json` |
| Usage figures and tested tool versions | `api/contract/readers.json` |
| Field names, closed values, the base-address host allow-list | `api/contract/meta/providers.schema.json`, `harnesses.schema.json` |
| Swift copies | `mac/Sources/LeverageKit/Generated/Contract.swift` (`Provider.descriptor`, `Harness.descriptor`) and `ModelCatalog.swift` |
| The stand-ins' copy | `mac/Tests/StandIns/providers.json` |
| A harness's command line, output reading, and limit and sign-out rules | `mac/Sources/LeverageRunner/Harnesses/<Harness>/<Harness>Translation.swift` (one `HarnessTranslation` each; [the folder](../../../mac/Sources/LeverageRunner/Harnesses/README.md)) |
| A token's verdict | `mac/Sources/LeverageKit/Providers/TokenValidity.swift`, per reader kind; the helper's `Tokens/TokenChecks.swift` turns it into the check's result |
| A token's usage figures | `mac/Sources/LeverageHelper/Tokens/TokenReaders.swift` |
| Every provider request on the Mac and its guards | `mac/Sources/LeverageKit/ProviderHTTP.swift` (FR-079); the runner builds it in `mac/Sources/LeverageRunner/RunnerHTTP.swift` |
| How a failed provider request is judged | `HTTPReplyRecord` and `HTTPOutcomes` in `mac/Sources/LeverageKit/Detection/` (FR-067); no descriptor holds rules yet |
| A run's usage | `RunUsage` in `mac/Sources/LeverageRunner/RunUsage.swift`, in each `ToolAnswer` |

`scripts/generate_swift_contract.py` writes the Swift copies and the
stand-ins' copy from the descriptors. Never edit them by hand.

### What reads the descriptors now

- The generator, and through it `Contract.swift` and the stand-ins' copy.
- `mac/Tests/StandIns/provider_api.py` (token endpoints and headers) and
  `provider_tool.py` (account variables, reply folders).
- `scripts/check_reply_fixtures.py` (login providers, allowed response
  headers).
- The server, only through `Leverage::Providers`
  (`api/lib/leverage/providers.rb`): a provider's group, kind, whether it
  carries out work, whether it allows a single login, its display name,
  the harness that accepts it and whether that harness can review or is a
  command-line tool. No other Ruby under `api/lib/` or `api/app/` names a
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
  `ProviderCatalog.entries` (each login's tool) is built from the harness
  descriptors, a token's validity request is its provider's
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
  whether General takes reviews. `HarnessTranslations.translation(for:)`
  switches over the generated `Harness` enum with no `default`, so the
  run's harness always has its translation. The helper's
  `Launcher.harnessRuntime(for:)` asks `ProviderTables` the same question.
  `Interruption` asks the harness's translation about a failed tool run,
  and `HTTPOutcomes.rules(for:)` about a failed provider request; that
  lookup answers no rules for every provider until phase 2 adds them to
  the descriptors.

## Rules every descriptor follows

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
2. `api/contract/openapi.json`: the name in the six provider enums
   (`PathProvider`, `Seat`, `ConnectSeatRequest`, `Credential`,
   `AddCredentialRequest`, `HelperRequestParams`).
3. `api/contract/readers.json`: its reader, in registry order.
4. `api/contract/providers/<provider>.json`: `runs_work` false,
   `single_login` false, and `api`. A host not on the allow-list is a
   change to `meta/providers.schema.json` (`allowed_host` and the
   `base_url` pattern, which the contract test holds equal), reviewed on
   its own.
5. Run `python3 -I scripts/generate_swift_contract.py` and commit the
   regenerated files.
6. Nothing on the Mac: `ProviderHTTP`, `TokenValidity` (the token
   check's verdict) and `TokenReaders.read` follow the descriptor's `api`
   and its reader kind, and the app takes its name from the descriptor.
7. `mac/Tests/StandIns/replies/<provider>/usage-*.json`: its validity
   replies. `provider_api.py` serves the endpoint from the stand-ins' copy.

A new reader kind is code: a value in the schema's `reader` list and its
branch in `TokenReaders` and, if it decides the check, `TokenValidity`.

### A new wire family

Not possible yet: no Leverage code sends a model request, so no adapter
or stand-in exists to add one to. When the open decision is settled, the
pull request that builds the first adapter adds the value to both
schemas' wire family lists, its adapter and stand-in, and a recipe here.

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
- `HTTPOutcomes` (LeverageKit `Detection/`): the evaluator. Its rules are
  the Swift type `HTTPOutcomeRule`; the descriptor fact `api.http_outcomes`,
  its schema and each family's reply files (one per outcome and one for a
  bare 403) are still to add, and until then every reply is `failed`.
- `Interruption` (runner): routes a reply record to `HTTPOutcomes` and
  treats its rate limit as a failure.
- `RunUsage` (runner): input, output and cache tokens and a stated cost
  in each answer; spend is not computed from it yet (FR-077).
- Not built: the tool version a run with no command-line tool reports
  (FR-081), a `TODO` in `Interruption.report`.

### A new command-line harness

1. `api/contract/harnesses/<harness>.json`: `runtime` `cli_tool`, the
   logins it `accepts`, `can_review`, `can_act`, `can_run_commands` and
   the `tool` block, each with its source. A harness today runs a login,
   so it comes with a login provider (next recipe) or replaces an
   existing provider's harness. `tool.extra_search_folders` lists the
   folders, relative to the home folder and with no `.` or `..` part,
   where only this tool is looked for and which only its `PATH` holds,
   after the folders every tool shares; `[]` when the shared ones are
   enough. Never add a folder there for another harness's tool.
2. Regenerate; the generated `Harness` enum gains the case.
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

### An API key through a command-line harness

Not possible yet. It waits on the open decision; its first candidate is
opencode after a spike (ADR 0022). Once chosen, its pull request adds a
key-variable fact to the harness schema, the wire family to the harness's
`accepts.api_token_wire_families`, the standard-input token channel
(FR-069), and a recipe here. Turning a provider's `runs_work` to true is a
pull request of its own (FR-071).

## Checks

Run these from the repository root after any addition:

```bash
python3 -I scripts/generate_swift_contract.py --check
python3 -I scripts/test_generate_swift_contract.py
docker compose run --rm --no-deps --entrypoint "" -v "$PWD/api:/rails" api bin/contract_test
python3 scripts/check_registry.py
python3 -I scripts/check_provider_ids.py
python3 -I scripts/test_check_provider_ids.py
python3 scripts/check_contract_tables.py
python3 scripts/test_check_contract_tables.py
python3 -I scripts/check_model_catalog.py
python3 -I scripts/check_reply_fixtures.py
python3 -I mac/Tests/StandIns/test_provider_tool.py
(cd mac && LEVERAGE_ONLY=kit swift test --filter "ProviderDescriptorTests|ProviderTablesTests|ProviderCatalogTests|ProviderHTTPTests|HTTPReplyRecordTests|HTTPOutcomesTests|TokenValidityTests")
(cd mac && LEVERAGE_ONLY=runner swift test --filter "DetectorFixtureTests|DriverTests|RunConfigurationSplitTests|RunnerConfigurationTests|InterruptionTests|RunUsageTests|RunnerHTTPTests")
```

Then the whole list under Checks and Build, test, and run in
[AGENTS.md](../../../AGENTS.md#checks), and the end-to-end runs for a
harness.
