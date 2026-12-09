# Development, testing, and checks

How to build, run, and verify Leverage from source on a developer machine.
Agent rules and pull-request invariants live in [AGENTS.md](../AGENTS.md);
production operation and deployment live in [docs/DEPLOY.md](DEPLOY.md).

## Prerequisites and setup

Building from source requires a Mac with Docker Desktop running and Xcode 26 or
later ([prerequisites](DEPLOY.md#prerequisites)). Ruby is never run on the Mac
host: every Ruby and Rails command runs in the `api` container. Run commands
from the repository root unless noted otherwise.

Create `.env` once from `.env.example` with fresh local secrets (never
overwrites an existing `.env`; the end-to-end scripts also run this when `.env`
is absent):

```bash
python3 -I scripts/make_env.py
```

## API (`api/`)

```bash
docker compose build api                             # build the API image
docker compose run --rm api bin/rails test           # tests, against PostgreSQL
docker compose run --rm api bin/rails test test/performance/directing_reads.rb  # 100 reads each with 50 agents and 10,000 tasks
docker compose run --rm api bin/rails zeitwerk:check # autoloading
docker compose run --rm -e SEED=1 -e WALKS=1000 api bin/rails test test/engine/step_partition_test.rb  # 1000 random walks
docker compose run --rm --no-deps api bin/rubocop    # style
docker compose up -d                                 # run the API, the sweep, the database and the daily backup (into ./backups)
curl -s http://127.0.0.1:3000/v1/health              # check it answers
docker compose exec -T api bin/rails leverage:verify_log       # replay every workspace's log
docker compose exec -T api bin/rails leverage:recovery_times   # every recovery time
docker compose exec -T api bin/rails leverage:rule_timing      # each rule's runs and times
docker compose down                                  # stop; the data is kept
```

`API_PORT` in `.env` moves the API off port 3000 when that port is taken; use
the same port in the `curl` line. An automated `up` adds
`-f compose.yaml -f compose.test.yaml`, so Docker picks the port, and reads it
with `docker compose -f compose.yaml -f compose.test.yaml port api 3000`.

The contract tests need no database. While changing code, run them from the
checkout through a bind mount without rebuilding the image:

```bash
docker compose run --rm --no-deps --entrypoint "" -v "$PWD/api:/rails" api bin/contract_test
```

When several checkouts (git worktrees) or several agents run containers at
once, export distinct `COMPOSE_PROJECT_NAME` and `API_IMAGE_TAG` values in each
so containers, image tags, and database volumes do not collide.

## Mac side (`mac/`)

```bash
cd mac
swift build                                          # build every target
swift test                                           # tests
```

`LEVERAGE_ONLY=<lane>` builds and tests one lane of the package: `kit`,
`runner`, `helper`, `services`, `app`, `mcp`, or `e2e`. CI builds the `e2e`
lane on Linux, including the MCP server. When several agents work in parallel,
each builds its own lane with its own `--scratch-path` so a half-written file
in one lane never blocks another from compiling.

On a slower machine, such as GitHub's three-core macOS runner, run tests
serially with extra patience:

```bash
LEVERAGE_TEST_PATIENCE=4 swift test --no-parallel
```

`LEVERAGE_TEST_PATIENCE` multiplies only waits for asynchronous events,
stand-in/fake response ceilings, and suite time limits; short timeout
assertions are never multiplied. Unset, it is 1.

Because a Swift test process can exit with status 0 before finishing all
planned tests, CI wraps `swift test` in `scripts/swift_test_complete.py`. Run a
lane the same way from the repository root:

```bash
LEVERAGE_ONLY=app LEVERAGE_TEST_PATIENCE=4 python3 -I scripts/swift_test_complete.py --package-path mac --no-parallel
```

To test Sparkle installer and appcast signing on a Mac, build the public
variant with `LEVERAGE_PUBLIC_RELEASE=1` and run
`python3 -I scripts/test_sparkle_signing.py --sparkle-bin
mac/.build/artifacts/sparkle/Sparkle/bin` (or the
`artifacts/sparkle/Sparkle/bin` folder of your Swift scratch path).

## Hosted services (`accounts/` and `hosting/`)

- **Account service (`accounts/`):** see
  [accounts/README.md](../accounts/README.md#test-locally) for local setup and
  Rails tests.
- **Hosting service (`hosting/`):** see
  [hosting/README.md](../hosting/README.md#tests) for running the Minitest
  suite with `hosting/compose.test.yaml`.

## End-to-end and operational runs

Run from the repository root (requires Docker and Swift only):

```bash
scripts/e2e_core_loop.sh                             # 15 cases including mentions over HTTP, MCP, four app-run seats and a delegated claim
scripts/e2e_workspace_export_erasure.sh              # Mac only: erase content and inspect both real export files
scripts/e2e_workspace_export_erasure.sh --saved-view-refresh  # Mac only: time the saved list and count on the local API
scripts/e2e_workspace_export_erasure.sh --floor-refresh       # Mac only: time a claim and a connection boundary on the Agents floor
scripts/e2e_handoff.sh                               # nine interrupted runs and a restart case, one compose project each
scripts/e2e_rule_checks.sh                           # eleven runs, one compose project each
scripts/e2e_questions_approvals.sh                   # nine runs with stand-ins, including MCP
scripts/e2e_credentials.sh                           # three stand-in Credentials cases
scripts/e2e_tokens.sh                                # seven stand-in cases of tokens that carry out work
scripts/restore_drill.sh                             # back up, empty the cluster, restore, replay
python3 -I scripts/made_up_provider_check.py         # add a made-up provider by data alone: build runner lane and run its suites
scripts/speed_run.sh                                 # 50 seats for 120 s; prints the speed table
scripts/build_app.sh && scripts/smoke_app.sh         # build dist/Leverage.app, open it, check its server
```

Each script starts its own compose project and removes it on exit or failure.
`e2e_handoff.sh` and `restore_drill.sh` create a sticky backup folder under
`TMPDIR` and honor `API_IMAGE_TAG` when set. Any other run that starts the
`backup` service or calls `bin/backup` or `bin/restore` must export
`LEVERAGE_BACKUP_DIR` to a temporary folder first so nothing writes into
`./backups`. `smoke_app.sh` uses its own support folder and compose project
(`leverage-smoke-<pid>`), sets `LEVERAGE_NOTIFICATIONS=off` and
`LEVERAGE_TOKEN_STORE=memory`, creates a made-up owner, and waits for the first
dump. Automated tests never call real providers; they point `LEVERAGE_TOOL_DIR`
at stand-ins under `mac/Tests/StandIns/`.

## Checks

The pinned Markdown lint command and core pull-request checks are listed in
[AGENTS.md](../AGENTS.md#checks). Below are the additional repository checks
and script self-tests; `.github/workflows/docs.yml` and
`.github/workflows/ci.yml` are the live authority for what CI runs on pull
requests versus pushes to `main`.

```bash
# Docs, rules, and repository hygiene (beyond the core checks in AGENTS.md)
npm exec --yes --package=markdown-it@15.0.3 -- node docs/beta-setup/render.cjs --check
npm exec --yes --package=markdown-it@15.0.3 -- node --test docs/beta-setup/render.test.cjs
python3 -I scripts/test_check_rules.py
python3 -I scripts/test_changelog.py
python3 -I scripts/test_check_imports.py
python3 -I scripts/test_check_home_paths.py
python3 -I scripts/test_hygiene_scan.py
python3 -I scripts/check_image_secrets.py
python3 -I scripts/test_check_image_secrets.py
python3 -I scripts/test_ci_code_changed.py
python3 -I scripts/test_ci_workflows.py
python3 -I scripts/test_require_main_ci.py

# Contract, providers, models, and migrations
python3 -I scripts/test_check_registry.py
python3 -I scripts/test_check_contract_tables.py
python3 -I scripts/test_generate_swift_contract.py
python3 -I scripts/check_provider_ids.py
python3 -I scripts/test_check_provider_ids.py
python3 -I scripts/check_provider_hosts.py
python3 -I scripts/test_check_provider_hosts.py
python3 -I scripts/check_model_catalog.py
python3 -I scripts/test_check_model_catalog.py
python3 -I scripts/test_made_up_provider_check.py
python3 -I scripts/test_refresh_models.py
python3 -I scripts/check_reply_fixtures.py
python3 -I scripts/test_check_reply_fixtures.py
python3 -I scripts/test_capture_reader_reply.py
python3 -I scripts/check_migration_versions.py --base origin/main
python3 -I scripts/test_check_migration_versions.py

# Evals and stand-in harness self-tests
python3 -I mac/Tests/StandIns/test_provider_tool.py
python3 -I scripts/check_evals.py
python3 -I scripts/test_check_evals.py
python3 -I scripts/test_eval_score.py
bash scripts/test_eval_rule.sh
bash scripts/test_real_rule_check.sh
bash scripts/test_real_mention_isolation_check.sh
bash scripts/test_real_mcp_run.sh
bash scripts/test_real_approval_check.sh
python3 -I scripts/test_real_gemini_through_app.py
python3 -I scripts/test_real_provider_run.py
python3 -I scripts/test_real_harness_facts.py
python3 -I scripts/test_e2e_core_loop.py
python3 -I scripts/test_speed_report.py
python3 -I scripts/test_swift_test_complete.py

# Packaging, release, runtime, web, and infra self-tests
python3 -I scripts/test_make_env.py
python3 -I scripts/test_secret_scan.py
python3 -I scripts/test_app_compose.py
python3 -I scripts/test_beta_runtime_cutover.py
python3 -I scripts/test_hosted_apps_cost_model.py
python3 -I scripts/test_mac_release_channel.py
python3 -I scripts/test_source_revision.py
python3 -I scripts/test_sparkle_appcast.py
python3 -I scripts/test_deploy_mac_beta.py
python3 -I scripts/test_make_sbom.py
python3 -I scripts/test_caio_release_check.py
python3 -I scripts/test_mac_draft_assets.py
bash scripts/test_verify_public_mac_download.sh
bash scripts/test_mac_release_credentials.sh
bash scripts/test_deploy_marketing_page.sh
bash scripts/test_check_release_bundle_access.sh
node --test docs/subscription/preview/mock-billing.test.cjs
node --test scripts/test_marketing_demo.mjs
node --test scripts/test_beta_download.mjs
node --test infra/hosted-apps/test_viewer_function.mjs
node --test accounts/test/javascript/admin_confirm_email_test.mjs
python3 -I infra/hosted-apps/test_templates.py
python3 -I infra/hosted-apps/test_check_guardrails.py
python3 -I infra/accounts/test_templates.py
python3 -I infra/accounts/test_release.py
```

After changing any `api/contract/` file that feeds `generate_swift_contract.py`
(registry, hooks, readers, roles, models, provider/harness descriptors, or
OpenAPI enums), regenerate and commit the outputs under
`mac/Sources/LeverageKit/Generated/` and `mac/Tests/StandIns/providers.json`:

```bash
python3 -I scripts/generate_swift_contract.py
```

Full CI runs on every push to `main`. To trigger the same suites on a branch
before merging, run `gh workflow run ci.yml --ref <branch>`.

## Maintainer checks against real tools

These checks call real provider CLIs already signed in on the Mac, never run in
CI, and are run **only** by the maintainer or the managing agent of a delegated
run (each requires setting its explicit opt-in switch by hand):

```bash
LEVERAGE_REAL_PROVIDER=claude scripts/real_provider_run.sh claude   # or codex, gemini, grok
LEVERAGE_EVAL=specific-details LEVERAGE_EVAL_REAL=1 scripts/eval_rule.sh specific-details
LEVERAGE_EVAL=approves-actions LEVERAGE_EVAL_REAL=1 scripts/eval_rule.sh approves-actions
LEVERAGE_REAL_MCP=1 LEVERAGE_REAL_PROVIDER=claude scripts/real_mcp_run.sh claude
LEVERAGE_REAL_PROVIDER=claude scripts/real_approval_check.sh claude   # or codex, gemini, grok
LEVERAGE_REAL_PROVIDER=claude scripts/real_rule_check.sh claude       # or codex, gemini, grok; gemini --through-app
LEVERAGE_REAL_PROVIDER=claude scripts/real_harness_facts.sh claude    # can_run_commands, can_act, can_review
```

`real_harness_facts.sh` runs a build, an in-folder approved action, and a
review with the arguments a seat's run gives the tool, prints each fact with
evidence, and never edits a descriptor; it refuses when loaded Claude Code
settings contain hooks or added folders. `scripts/real_gemini_through_app.sh`
runs only with `LEVERAGE_REAL_PROVIDER=gemini` and never in CI.

Anyone may run the offline self-tests above against stand-ins with
`LEVERAGE_TOOL_DIR` pointed at a copy of `mac/Tests/StandIns/bin` and all real
switches unset (`eval_rule.sh` also accepts `--out <folder>`).
