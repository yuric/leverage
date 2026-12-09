# AGENTS.md

Instructions for AI coding agents working in this repository. Follows the
[AGENTS.md](https://agents.md) convention.

## Start here

- Read [docs/IMPLEMENTATION.md](docs/IMPLEMENTATION.md) for current milestone
  status, active delegated runs, and items waiting on the owner.
- Use the local code graph before broad file scans (native
  `leverage-code-graph` MCP tools via `.mcp.json` / `opencode.json` /
  `.cursor/mcp.json` / `.vscode/mcp.json`, or `python3 -I mcp/code-graph/cli.py
  summary`, `trace-op`, `trace-req`, `impact`, `changed-impact`; see
  [mcp/code-graph/README.md](mcp/code-graph/README.md) and the
  [code-graph skill](.agents/skills/code-graph/SKILL.md)).
- Keep this file short and invariant-only. Do not add feature summaries,
  progress logs, or script inventories here: status belongs in
  [docs/IMPLEMENTATION.md](docs/IMPLEMENTATION.md), full build/test commands in
  [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md), and the live layout comes from
  the code graph and [README.md](README.md).

## Source of truth

1. [docs/PRD.md](docs/PRD.md) defines **what** is built; product behavior must
   trace to a requirement there.
2. [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) defines **how** it is built.
3. [docs/DEPLOY.md](docs/DEPLOY.md) defines how it is shipped and operated.
4. [MAINTENANCE.md](MAINTENANCE.md) defines scope limits.
5. [docs/IMPLEMENTATION.md](docs/IMPLEMENTATION.md) records progress and any
   delegated run's terms; it defines nothing about the product.

Do not fill in sections marked _TBD_ by guessing—stop and ask, or open an
issue. In a maintainer-delegated run
([CONTRIBUTING.md](CONTRIBUTING.md#ai-assisted-contributions)), record open
questions and interim choices under "Questions for the owner" in
[docs/IMPLEMENTATION.md](docs/IMPLEMENTATION.md) and continue; a delegated run
does not supersede an accepted ADR and does not answer `Deviates` to a
rule—record the question and take a path that needs neither—and lists every new
ADR as waiting for the owner.

## Architecture rules

- Read all active `AR-` rules in
  [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#rules) before editing.
- Before opening or updating a pull request, follow the
  [check-rules skill](.agents/skills/check-rules/SKILL.md) to answer every
  active rule from your diff (`.claude/skills` symlinks to `.agents/skills`;
  read `.agents/skills/` directly if symlinks are not checked out).

## Working rules

- **Adding a provider or harness?** Start at
  [api/contract/providers/README.md](api/contract/providers/README.md) (PRD
  FR-084, [ADR 0022](docs/adr/0022-providers-and-harnesses.md)).
- **TDD first:** follow
  [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#engineering-practices).
- **Do not invent requirements or terms:** propose changes in
  [docs/PRD.md](docs/PRD.md) and reuse the PRD's [Terms](docs/PRD.md#terms)
  without coining synonyms.
- **Verify before you claim:** state only what current files and checks prove;
  if a check was not run, say so.
- **Keep docs in step:** update matching docs in the same pull request.
- **Never commit secrets or real home paths** in code, docs, tests, fixtures,
  or commit messages (`scripts/check_home_paths.py`).
- **Stay in scope (`AR-001`)** and **declare/pin dependencies (`AR-004`)**.
- **Codebase hygiene:** for periodic or requested maintenance sweeps, follow
  the [codebase-hygiene skill](.agents/skills/codebase-hygiene/SKILL.md) on
  dedicated branches; never run opportunistic repo-wide refactors inside
  unrelated feature or bugfix pull requests (`AR-001`).
- **Security findings** go through [SECURITY.md](SECURITY.md), never public PRs
  or issues.

## Workflow

- `main` is protected: land every change through a pull request with passing
  checks; never force-push or bypass rulesets (if a ruleset blocks something
  legitimate, say so and stop).
- Start PR descriptions from `.github/PULL_REQUEST_TEMPLATE.md` (`gh pr create`
  with `--body` or `--body-file` skips the template). Name the AI tool and what
  it did, and **leave both AI-assistance boxes unticked** for the reviewer to
  tick.
- Do not open unsolicited PRs ("No unattended agents" in
  [CONTRIBUTING.md](CONTRIBUTING.md#ai-assisted-contributions)), except in a
  maintainer-delegated run.
- Use [Conventional Commits](https://www.conventionalcommits.org/) for PR
  titles and commit messages, and cite PRD IDs (`FR-…`, `NFR-…`) when
  applicable.
- Record user-visible changes as files in `changelog.d/`
  ([changelog.d/README.md](changelog.d/README.md)), never by editing the
  `Unreleased` section of [CHANGELOG.md](CHANGELOG.md).
- Add a `Co-Authored-By` trailer on every agent-authored commit and verify
  before pushing:
  `git log --no-merges --format='%h %(trailers:key=Co-Authored-By,valueonly)' origin/main..HEAD`.

## Checks

Run the checks relevant to your change before reporting done (see
[docs/DEVELOPMENT.md](docs/DEVELOPMENT.md#checks) for the full CI suite):

```bash
npx --yes markdownlint-cli2@0.24.2 "**/*.md"                # Markdown lint (CI version)
lychee --offline --include-fragments './**/*.md'            # internal links
python3 -I scripts/check_prd_ids.py                         # PRD requirement IDs
python3 -I scripts/check_rules.py                           # architecture rules (add --base origin/main --body-file <file> for a PR)
python3 -I scripts/check_imports.py                         # AR-005 import directions
python3 -I scripts/check_home_paths.py                      # no real home paths
python3 -I scripts/changelog.py --check --base origin/main  # changelog.d/ fragments
python3 -I scripts/check_registry.py                        # PRD lists vs registry
python3 -I scripts/check_contract_tables.py                 # PRD tables vs contract
python3 -I scripts/generate_swift_contract.py --check       # generated contract files current
python3 -I mcp/code-graph/tests/test_code_graph.py          # local code graph engine tests
python3 -I mcp/code-graph/tests/test_mcp_server.py          # code graph MCP server & config parity tests
```

After changing any `api/contract/` file that feeds the generator (registry,
hooks, readers, roles, models, provider/harness descriptors, or OpenAPI enums),
run `python3 -I scripts/generate_swift_contract.py` and commit the regenerated
files under `mac/Sources/LeverageKit/Generated/` and
`mac/Tests/StandIns/providers.json`. Run full CI on a branch with
`gh workflow run ci.yml --ref <branch>`. If a tool is missing locally, say
which check could not run.

## GitHub Actions

Workflows in `.github/workflows/` must:

- Set `permissions:` explicitly with least privilege (default `contents: read`).
- Pin every third-party action to a full commit SHA with a trailing version
  comment (never a tag or branch).
- Never use `pull_request_target`.
- Pass untrusted values through `env:`, never `${{ … }}` inside `run:`.

## Build, test, and run

Ruby never runs on the Mac host: all Ruby/Rails commands run inside the `api`
Docker container. Create `.env` once with `python3 -I scripts/make_env.py`.

```bash
docker compose build api && docker compose run --rm api bin/rails test
docker compose run --rm --no-deps api bin/rubocop
docker compose run --rm --no-deps --entrypoint "" -v "$PWD/api:/rails" api bin/contract_test
LEVERAGE_ONLY=<lane> python3 -I scripts/swift_test_complete.py --package-path mac
```

Key operational rules (full commands, E2E suites, and Sparkle checks live in
[docs/DEVELOPMENT.md](docs/DEVELOPMENT.md)):

- **Parallel worktrees/agents:** set unique `COMPOSE_PROJECT_NAME` and
  `API_IMAGE_TAG` for Docker runs (clean up with `docker compose down -v`), use
  `--scratch-path` with `LEVERAGE_ONLY=<lane>` (`kit`, `runner`, `helper`,
  `services`, `app`, `mcp`, `e2e`) for Swift, and export a temporary
  `LEVERAGE_BACKUP_DIR` before starting `backup` or running `bin/backup` /
  `bin/restore`.
- **Swift test reliability:** wrap `swift test` in
  `scripts/swift_test_complete.py`; on slower machines set
  `LEVERAGE_TEST_PATIENCE=4` and pass `--no-parallel`.
- **No real provider calls:** never set `LEVERAGE_REAL_PROVIDER`,
  `LEVERAGE_EVAL_REAL`, or `LEVERAGE_REAL_MCP` (maintainer or managing agent of
  a delegated run only). Automated runs use stand-ins via `LEVERAGE_TOOL_DIR`.

## Documentation style

- Markdown wrapped at about 80 columns, with a one-sentence purpose at the top.
- Write what is true now; put plans in the PRD or issues.
- Prefer a short, correct document to a long, speculative one.
