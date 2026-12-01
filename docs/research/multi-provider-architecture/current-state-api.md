# Providers today: the API and contract side

A verified map of how the contract, the Rails API, the database, the
generators and the product documents handle providers today, with what
must change to add one.

Every claim cites the file and line it was read from at commit `24bc3b6`.
Where a comment or document disagrees with code, both are named. The Mac
side (drivers, detectors, readers, token vaults) is mapped only as far as
the contract reaches into it; it is someone else's map.

## Summary

- The API treats a **provider** as one flat string that fuses vendor and
  credential kind: `claude` (login) and `claude_api` (API token) are two
  providers of one **provider group**, `anthropic`
  (`api/contract/registry.json:341-351`). The only source of that table is
  the registry's `credential_providers`; the group list is
  `lists.provider_groups` (`api/contract/registry.json:406`).
- The server is almost data driven: it reads `credential_providers`,
  `models.json` and `readers.json` at run time. Three hard-coded provider
  names remain in Ruby, all of them Gemini or Grok exceptions
  (`api/lib/leverage/eligibility.rb:256`,
  `api/lib/leverage/candidates.rb:173`,
  `api/lib/leverage/transitions/entries/add_credential.rb:26`), plus one
  in the schema (`api/db/structure.sql:1235`).
- **Nothing runs a task on an API token.** That is enforced in five
  places, all keyed on `kind == "login"`: candidates
  (`api/lib/leverage/candidates.rb:24`), Connect
  (`api/lib/leverage/transitions/entries/connect_seat.rb:64`), Change
  (`api/lib/leverage/transitions/entries/change_seat.rb:150`), and the two
  limit reports (`api/lib/leverage/transitions/entries/report_limit.rb:91`,
  `api/lib/leverage/transitions/entries/report_job_limit.rb:67`). The PRD
  marks it an open decision (`docs/PRD.md:1230`, `docs/PRD.md:68`).
- The provider list is copied, not referenced, into six enums in
  `api/contract/openapi.json` and one generated Swift `enum Provider`, which
  the Mac side switches on exhaustively. Contract tests hold the copies
  equal, so a new provider is a multi-file edit even though the Ruby
  engine would accept it.

## The provider facts and their homes

| Fact | Home | Read by |
| --- | --- | --- |
| Provider name, kind, group | `registry.json` `credential_providers` (`api/contract/registry.json:341-351`) | `Candidates.provider_group` (`api/lib/leverage/candidates.rb:198-202`), `Rules::ProviderRecord.group` (`api/lib/leverage/rules/provider_record.rb:39-43`), `Gating::StandIn#provider_group` (`api/lib/leverage/gating/stand_in.rb:231-236`), `AddCredential#provider_matches_kind?` (`api/lib/leverage/transitions/entries/add_credential.rb:78-81`), `InstallTool#load` (`api/lib/leverage/transitions/entries/install_tool.rb:16-18`), Swift generator (`scripts/generate_swift_contract.py:158`, `:289-297`) |
| Provider groups | `lists.provider_groups` (`api/contract/registry.json:406`) | `registry_test.rb:129-136` holds it equal to the groups used |
| Credential kinds | `lists.credential_kinds` (`api/contract/registry.json:404`) | openapi enum test (`api/test/contract/openapi_test.rb:287-289`) |
| Provider enum in the interface | `openapi.json`: `PathProvider`, `Seat.provider`, `ConnectSeatRequest.provider`, `Credential.provider`, `AddCredentialRequest.provider`, `HelperRequestParams.provider` (lines 8330, 12813, 13006, 13292, 13912, 17989) | `ToolsController#provider` (`api/app/controllers/v1/owner/tools_controller.rb:18-23`); held equal to the registry by `api/test/contract/openapi_test.rb:273-289` |
| Model catalog (login providers only) | `api/contract/models.json` | `Leverage::ModelCatalog` (`api/lib/leverage/model_catalog.rb:1-55`); `scripts/check_model_catalog.py:91-131`; generated `ModelCatalog.swift` (`scripts/generate_swift_contract.py:544-560`) |
| Usage readers (one per provider) | `api/contract/readers.json` | `api/test/contract/readers_test.rb:18-23` (one per provider, registry order); generator `reader_properties` (`scripts/generate_swift_contract.py:416-434`) |
| Tested providers per mode | `lists.orchestrator_tested_providers`, `lists.general_tested_providers` (`api/contract/registry.json:433-440`) | `scripts/check_evals.py:526`; generator `LIST_REFERENCES` (`scripts/generate_swift_contract.py:133-143`) |
| Stored provider | `credentials.provider text`, `seats.provider text` (`api/db/structure.sql:198`, `:633`), no CHECK constraint | Every engine module |

The architecture document names these homes in its list of contract files
(`docs/ARCHITECTURE.md:930-942`), as rule AR-002 requires.

## Current structure

```mermaid
flowchart TD
  subgraph Contract["api/contract (one home per fact, AR-002)"]
    REG["registry.json<br/>credential_providers: provider, kind, group<br/>lists.provider_groups, credential_kinds<br/>lists.*_tested_providers"]
    OAS["openapi.json<br/>6 copied provider enums"]
    MOD["models.json<br/>login providers only"]
    RDR["readers.json<br/>one reader per provider"]
  end

  subgraph Checks["scripts and contract tests"]
    GEN["generate_swift_contract.py"]
    CMC["check_model_catalog.py"]
    CT["openapi_test, readers_test,<br/>models_catalog_contract_test,<br/>schema_test, registry_test"]
  end

  subgraph API["api/lib/leverage (Rails engine)"]
    MC["ModelCatalog"]
    CAND["Candidates<br/>kind == login only<br/>provider_group copy 1"]
    PREC["Rules::ProviderRecord<br/>provider_group copy 2"]
    STAND["Gating::StandIn<br/>provider_group copy 3"]
    ELIG["Eligibility<br/>gemini_review? hard-coded"]
    ENT["Entries: AddCredential (gemini/grok single login),<br/>ConnectSeat, ChangeSeat, InstallTool,<br/>ReportLimit, ReportJobLimit (login only)"]
    SR["SeatRuns.start<br/>start_seat params: role, provider, model, effort"]
  end

  DB[("credentials.provider, seats.provider<br/>text; partial index on 'gemini'")]

  subgraph Mac["mac/ (generated, exhaustive switches)"]
    SW["Contract.swift enum Provider<br/>ModelCatalog.swift"]
    DRV["ToolDriver ProviderShapes<br/>Claude/Codex/Antigravity/Grok drivers"]
    DET["Detector per login provider"]
    TOK["TokenReaders, ProviderCatalog"]
  end

  REG --> GEN --> SW
  MOD --> GEN
  RDR --> GEN
  OAS --> GEN
  REG -.held equal.-> CT
  OAS -.held equal.-> CT
  MOD --> CMC
  REG --> CMC
  REG --> CAND & PREC & STAND & ENT
  MOD --> MC --> ENT
  CAND --> ELIG
  PREC --> ELIG
  ENT --> DB
  SR -->|helper request start_seat| Mac
  SW --> DRV & DET & TOK
```

## How the API uses a provider

### Credential and kind

- A provider must match the kind the registry gives it, or Add is
  refused (`api/lib/leverage/transitions/entries/add_credential.rb:30`,
  `:78-81`). A token takes no model or effort; a login takes no effort and
  a model the catalog lists
  (`api/lib/leverage/transitions/entries/add_credential.rb:66-75`).
- One login per Mac is enforced for `gemini` and `grok` by a Ruby constant
  (`api/lib/leverage/transitions/entries/add_credential.rb:26`, `:39-41`),
  but the database index covers only Gemini
  (`api/db/structure.sql:1235`). The schema test pins that index value to
  the registry (`api/test/db/expected_schema.rb:708`). The PRD gives the
  Grok rule as provisional (`docs/PRD.md:647`).
- Add queues `run_add_checks` with `provider` and `credential_kind`
  (`api/lib/leverage/transitions/entries/add_credential.rb:58-59`); Verify
  and Sign in again do the same
  (`api/lib/leverage/transitions/entries/verify_credential.rb:42`,
  `api/lib/leverage/transitions/entries/sign_in_again.rb:29`), and the
  usage sweep queues `read_usage` with both
  (`api/lib/leverage/usage_reads.rb:36`). The helper, not the server,
  knows what each provider does with them.
- A sign-out found at check time is read differently per kind: a token by
  `token_works` failing `rejected` or `not_signed_in`, a login by
  `signed_in` (`api/lib/leverage/transitions/entries/report_request_result.rb:96-104`).
- Install is allowed only for a `login` provider
  (`api/lib/leverage/transitions/entries/install_tool.rb:16-18`); the path
  is checked against the `PathProvider` enum, not the registry
  (`api/app/controllers/v1/owner/tools_controller.rb:18-23`).
- Handoff order places a new login above the first token, a new token last
  (`api/lib/leverage/credential_order.rb:12-21`).

### Seat and model

- A Native seat takes its login's provider and must use a catalog model
  (`api/lib/leverage/transitions/entries/connect_seat.rb:62-71`). A Prompt
  seat must name a provider that has a model catalog entry, which today
  means a login provider
  (`api/lib/leverage/transitions/entries/connect_seat.rb:73-79`). So a Prompt
  seat cannot say it runs on OpenRouter.
- Change checks the new model against the catalog and keeps the seat on an
  added login (`api/lib/leverage/transitions/entries/change_seat.rb:111-120`,
  `:150`, `:170`).
- `ModelCatalog` is a pure reader of `models.json`
  (`api/lib/leverage/model_catalog.rb:50-53`); its error text says
  "the tool's default" and "runner", assuming a CLI tool
  (`api/lib/leverage/model_catalog.rb:24`, `:33`).
- `GET /v1/join` gives a Prompt seat the catalog's models
  (`api/lib/leverage/reads/join_instructions.rb:44`).

### Handoff and eligibility

- Rule 1: candidates are added `login` credentials at or after the seat's
  own position (`api/lib/leverage/candidates.rb:18-27`). Tokens are never
  candidates; the comment cites PRD "L672", but the rule now lives in the
  Candidates paragraph (`docs/PRD.md:735`), so the line reference is stale.
- Model and effort on handoff: the seat's within its provider group, the
  credential's in another (`api/lib/leverage/candidates.rb:121-136`).
- Rule 3 adds two provider-specific refusals for reviews: a General seat on
  a `gemini` credential never reviews
  (`api/lib/leverage/candidates.rb:173`), and the provider rule
  (`api/lib/leverage/candidates.rb:175`). The same Gemini rule is repeated
  as `Eligibility.gemini_review?` (`api/lib/leverage/eligibility.rb:255-257`),
  used at `api/lib/leverage/eligibility.rb:139`, `:171` and
  `api/lib/leverage/reads/board.rb:234`. The PRD states it
  (`docs/PRD.md:611`).
- The provider rule compares provider groups
  (`api/lib/leverage/rules/provider_rule.rb:38-43`) built from the log by
  `ProviderRecord.groups` (`api/lib/leverage/rules/provider_record.rb:21-35`).
- `start_seat` carries `role`, `provider`, `model`, `effort` and the work
  (`api/lib/leverage/seat_runs.rb:322-344`). There is no field that names
  *how* a provider is run (tool or API loop); the helper infers it from the
  provider string.
- The orchestrator's rule-check input names the provider in prose:
  "Provider: … Model: …" (`api/lib/leverage/job_inputs/rule_check.rb:85-91`).
- Limit and sign-out reports are refused for anything but an added login
  (`api/lib/leverage/transitions/entries/report_limit.rb:91-92`,
  `api/lib/leverage/transitions/entries/report_job_limit.rb:67`).

## Every hard-coded provider name

Data files (`registry.json`, `models.json`, `readers.json`, `openapi.json`,
27 traces under `api/contract/traces/`) name providers by design. Outside
them:

| Where | Name | What it does |
| --- | --- | --- |
| `api/lib/leverage/eligibility.rb:256` | `gemini` | General seat on Gemini does no review |
| `api/lib/leverage/candidates.rb:173` | `gemini` | Same rule, inside candidate rule 3 |
| `api/lib/leverage/transitions/entries/add_credential.rb:26` | `gemini`, `grok` | One login per Mac |
| `api/db/structure.sql:1235` | `gemini` | Partial unique index, one Gemini login per workspace |
| `api/test/db/expected_schema.rb:708` | `gemini` | Pins that index |
| `api/test/contract/readers_test.rb:27` | `claude codex gemini grok` | Login readers list, literal |
| `api/contract/registry.json:433-440` | `codex`, `gemini` | Tested providers per mode |
| `mac/Sources/LeverageRunner/ToolDriver.swift:129-136` | four logins | Driver per provider, `default: nil` |
| `mac/Sources/LeverageKit/Detection/Detector.swift:48-54` | all nine | Detector per provider, tokens `nil` |
| `mac/Sources/LeverageKit/ProviderCatalog.swift:202-210`, `:232-272` | all nine | Tool and token facts |
| `mac/Sources/LeverageHelper/Tokens/TokenReaders.swift:15` | token providers | Reader per token provider |
| `mac/Sources/LeverageHelper/Readers/AccountFacts.swift` | login providers | Account facts per provider |
| `mac/Sources/LeverageApp/Credentials/ProviderNames.swift:18` | all nine | Display names |

Stand-in tools and replies are also per provider
(`mac/Tests/StandIns/bin/{agy,claude,codex,grok}`,
`mac/Tests/StandIns/replies/<provider>/`). About 90 API test files name a
provider (`grep -rl "codex\|gemini" api/test`).

## What it takes to add a provider today

### A new CLI tool provider (for example `opencode`)

1. Add a `credential_providers` entry, and a group if it is new
   (`api/contract/registry.json:341-351`, `:406`). An aggregator tool such
   as opencode reaches several vendors, and the one-group-per-provider
   shape cannot say so.
2. Add the value to the six enums in `api/contract/openapi.json`.
3. Add a reader in registry order to `api/contract/readers.json`
   (`api/test/contract/readers_test.rb:18-23`) and extend the literal list
   at `api/test/contract/readers_test.rb:27`.
4. Add a `models.json` entry with evidence for every model
   (`scripts/check_model_catalog.py:129-131` fails without it).
5. Regenerate `Contract.swift` and `ModelCatalog.swift`
   (`scripts/generate_swift_contract.py`).
6. If the tool has one sign-in per Mac: add it to `SINGLE_LOGIN_PROVIDERS`
   (`api/lib/leverage/transitions/entries/add_credential.rb:26`), and
   possibly a partial index migration plus `expected_schema.rb`.
7. If it cannot review read-only: a third copy of the Gemini exception
   (`api/lib/leverage/candidates.rb:173`, `api/lib/leverage/eligibility.rb:256`).
8. Tested lists stay unchanged until evals run (`scripts/check_evals.py:526`).
9. Mac: a driver and its `ProviderShapes` case, a detector and its
   `Detector` case, `ProviderCatalog`, `AccountFacts`, `ProviderNames`,
   and any exhaustive `switch` the new enum case breaks.
10. A stand-in tool and recorded replies under `mac/Tests/StandIns/`.
11. Documents: PRD Two kinds table (`docs/PRD.md:641-645`), What each
    account shows (`docs/PRD.md:672-699`), Adding a credential
    ("a login for one of four providers", `docs/PRD.md:660`); ARCHITECTURE
    Providers' tools and Usage readers tables (`docs/ARCHITECTURE.md:974-1072`);
    CHANGELOG; AGENTS.md "Current state".

About 11 API-and-contract places plus 5 to 7 Mac files, and a minimum of
three documents. Only steps 1 to 5 and 9 are always needed.

### OpenRouter as a task-running provider

OpenRouter is already registered as an `api_token`
(`api/contract/registry.json:350`), checked and usage-read. To run tasks on
it:

1. A PRD decision first: the open decision "What carries out a task on an
   API token" (`docs/PRD.md:1230`), the Candidate term (`docs/PRD.md:68`),
   "A login hands off to the next login below it, passing over API tokens"
   (`docs/PRD.md:715`), the Candidates paragraph (`docs/PRD.md:735`), the
   Two kinds table (`docs/PRD.md:644`), and the Model catalog term, which
   says "each login provider's" (`docs/PRD.md:47`).
2. Candidate rule 1 (`api/lib/leverage/candidates.rb:24`).
3. Connect and Change login checks
   (`api/lib/leverage/transitions/entries/connect_seat.rb:64`,
   `api/lib/leverage/transitions/entries/change_seat.rb:150`).
4. Limit and sign-out reports
   (`api/lib/leverage/transitions/entries/report_limit.rb:91`,
   `api/lib/leverage/transitions/entries/report_job_limit.rb:67`).
5. Model on a token: Add refuses any model on a token
   (`api/lib/leverage/transitions/entries/add_credential.rb:67-69`), yet
   handoff to another group uses the credential's model
   (`api/lib/leverage/candidates.rb:123-125`). A token run would have no
   model, and "the tool's default" has no meaning for an API.
6. The catalog: `models.json`, `check_model_catalog.py:96-104` and the
   generator (`scripts/generate_swift_contract.py:546`) admit only login
   providers. OpenRouter lists hundreds of models that change weekly; the
   catalog's per-model evidence rule (`scripts/check_model_catalog.py:1-25`)
   does not scale to that.
7. Probably a new `start_seat` field, or a new registry fact, naming the
   runtime (tool or API loop), since `start_params` sends only the
   provider (`api/lib/leverage/seat_runs.rb:322-344`).
8. Mac: an agent loop that does not exist, a detector for HTTP 429 and
   402 replies (today `Detector.swift:53` returns `nil` for every token),
   and a driver entry (`ToolDriver.swift:135` returns `nil`).
9. ADRs: ADR 0008 (how a run moves to another account) and ADR 0017 (API
   tokens and the Keychain) are both affected; rule AR-003 asks for a
   decision record.

About 9 API-and-contract places, at least 6 PRD passages, 2 ADRs, and new
Mac code.

## Coupling problems

1. **Provider fuses vendor and kind.** `claude` versus `claude_api` is a
   naming convention; the kind is a second lookup. A vendor with two
   tools, or one tool over several vendors, has no clean value.
2. **Group mapping copied three times** with different fallbacks:
   unknown provider is its own group in `Candidates`
   (`api/lib/leverage/candidates.rb:201`) and `ProviderRecord`
   (`api/lib/leverage/rules/provider_record.rb:42`), but raises in the
   stand-in (`api/lib/leverage/gating/stand_in.rb:233`).
3. **`review_provider` duplicated** in `Eligibility`
   (`api/lib/leverage/eligibility.rb:284-288`) and `ProviderRule`
   (`api/lib/leverage/rules/provider_rule.rb:52-56`).
4. **Gemini review exception repeated** in three call sites through two
   functions (`candidates.rb:173`, `eligibility.rb:256`, `board.rb:234`)
   rather than a capability fact in the contract.
5. **Single-login rule split** between a Ruby constant (Gemini, Grok) and
   a database index (Gemini only).
6. **Login-ness as a proxy for "can run work".** Five checks test
   `kind == "login"` when they mean "has a runtime".
7. **Six copied enums in `openapi.json`** plus the registry plus the
   generated Swift enum; contract tests keep them equal, but each addition
   touches them all.
8. **Closed Swift enum.** `enum Provider` with exhaustive switches makes a
   new provider a compile-time change across Mac targets.
9. **Model catalog assumes a tool.** Wording ("the tool's default",
   "runner") and the login-only rule are baked into
   `api/lib/leverage/model_catalog.rb:24`, `:33`.
10. **`ToolsController` checks the OpenAPI enum**, not the registry
    (`api/app/controllers/v1/owner/tools_controller.rb:20`), a second
    source for the same list.
11. **No "runtime" fact anywhere.** The server cannot tell the helper how
    to run a provider; that knowledge lives only in Swift switches.

## Documentation drift found

- `api/contract/README.md:591-594` says the suite set
  `orchestrator_tested_providers` to `claude`, `codex` and `gemini`; the
  registry has `codex`, `gemini` (`api/contract/registry.json:433-436`).
- `api/contract/README.md:855-857` says `general_tested_providers` is
  empty until the maintainer runs the suites; it holds `codex`, `gemini`
  (`api/contract/registry.json:437-440`).
- `docs/ARCHITECTURE.md:939` says 25 golden traces; `api/contract/traces/`
  holds 27.
- Comments cite PRD line numbers ("L672", "L448", "L588") that no longer
  match (`api/lib/leverage/candidates.rb:15`, `:133`;
  `api/lib/leverage/rules/provider_record.rb:3`).
- The PRD Terms table defines Credential, Candidate and Model catalog
  (`docs/PRD.md:47`, `:66-68`) but not "provider" or "provider group",
  which the code and the registry use throughout. Under AGENTS.md, a new
  term is a PRD change.

## Invariants a refactor must keep

- **The server holds no provider login, no provider code and no secret.**
  It cannot call a model (`docs/PRD.md:1196`, `docs/PRD.md:809`). Tokens
  stay in the Keychain and never reach the server (`docs/PRD.md:635`,
  ADR 0017). An API agent loop must run on the Mac, not in Rails.
- **The API calls nothing on the Mac side; the Mac reaches the API only
  over HTTP**, along the allowed directions (rule AR-005,
  `docs/ARCHITECTURE.md:708-742`).
- **One home per fact** (rule AR-002): providers stay in the contract and
  the Swift copy stays generated (`scripts/generate_swift_contract.py
  --check` in CI).
- **The fixed handoff rules** (`docs/PRD.md:724-731`): one order whatever
  the provider, automatic moves, back to the seat's own credential, the
  credential recorded on `task.claimed`, `review.started`, `job.claimed`
  and `credential.switched`, holds `credential_limit` and
  `credential_signed_out`, and recovery time.
- **Group semantics:** a login and an API token of one vendor are one
  provider; OpenRouter is its own (`docs/PRD.md:649`, `:483`). The
  provider rule compares groups, and a handoff adds the group to the
  task's builders (`docs/PRD.md:755`).
- **Model and effort on handoff** (`docs/PRD.md:650`; HE-5 in
  `api/lib/leverage/candidates.rb:121-131`).
- **A seat that connects on its own never hands off** and is never held
  for a credential (`docs/PRD.md:651`).
- **Limit detection by fixed rules in code**, shared by runner and
  helper, reporting only kind, window and reset (`docs/PRD.md:739`,
  ADR 0009). A limit counts only on a named window (`docs/PRD.md:737`).
- **Readers run only for tested tool versions** and show "unavailable"
  otherwise (`docs/PRD.md:687`, ADR 0018); figures are never estimated.
- **Catalog evidence:** every model entry says how it is known
  (`scripts/check_model_catalog.py:1-25`, contract decisions UX-4, UX-5).
- **Restart behavior** for app-run seats (FR-048, FR-049, FR-050).
- **Contract tests stay strong:** the enum, reader and catalog equality
  tests may change shape but must not be weakened (rule AR-007).
- **No automated test calls a real provider**; stand-ins are found only
  through `LEVERAGE_TOOL_DIR` (AGENTS.md, "Build, test, and run").
