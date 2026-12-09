---
name: codebase-hygiene
description: >-
  Runs Leverage's local codebase hygiene scan across invariants, git-churn
  hotspots, duplication, AR-006 cross-cutting drift, and private security
  checks, then iteratively fixes prioritized issues through TDD pull requests.
  Use when asked to run codebase hygiene, audit tech debt, eliminate
  duplication, refactor architecture, or perform periodic repository maintenance.
---

# Codebase hygiene

Run deterministic local scans, triage real engineering debt against Leverage's
architecture rules, and fix prioritized non-security issues one TDD pull request
at a time.

## Authority and safety rules

Read the authoritative documents rather than restating them (`AR-002`):

- Rules and engineering practices:
  [docs/ARCHITECTURE.md](../../../docs/ARCHITECTURE.md#rules)
- Cross-cutting mechanisms:
  [Cross-cutting mechanisms](../../../docs/ARCHITECTURE.md#cross-cutting-mechanisms)
- Trust boundaries:
  [Trust boundaries](../../../docs/ARCHITECTURE.md#trust-boundaries)
- Security handling: [SECURITY.md](../../../SECURITY.md)
- Contributor and agent policy:
  [CONTRIBUTING.md](../../../CONTRIBUTING.md#ai-assisted-contributions) and
  [MAINTENANCE.md](../../../MAINTENANCE.md#scope)

Hard boundaries for every run:

- **Dedicated runs only (`AR-001`).** Never run this skill opportunistically
  inside an unrelated feature or bugfix pull request.
- **Keep security findings private.** Security tool output goes strictly to
  gitignored `tmp/hygiene/security-private.md`. Never commit `tmp/hygiene/` and
  never open public issues or pull requests for verified or suspected security
  vulnerabilities; report them privately to the maintainer per
  [SECURITY.md](../../../SECURITY.md).
- **No unsolicited pull requests.** Only open pull requests when invoked by the
  maintainer (or an authorized delegated run recorded in
  `docs/IMPLEMENTATION.md`). External contributors should run `audit` mode or
  follow [CONTRIBUTING.md](../../../CONTRIBUTING.md).
- **No host Ruby, no real providers.** Follow
  [AGENTS.md](../../../AGENTS.md#build-test-and-run): run Ruby inside Docker
  containers, wrap Swift tests in `scripts/swift_test_complete.py`, and never
  set `LEVERAGE_REAL_*` switches.

## Modes

Choose the mode matching the request (default to `audit` if unspecified):

- **`audit`** — read-only scan, skeptic triage, and ranked backlog in
  `tmp/hygiene/ledger.md` (plus private `tmp/hygiene/security-private.md`).
- **`fix [N]`** — iteratively resolve up to `N` (default `3`) top-ranked
  non-security items, one focused branch and pull request per item.
- **`focused <area>`** — scope scanning and triage to `dry`, `ar006`,
  `architecture`, `security`, or a relative path such as
  `mac/Sources/LeverageHelper` or `hosting`.

## Phase 0: Pre-flight

1. Confirm a clean working tree (`git status --short`) before `fix` mode.
2. Fetch `origin/main` (`git fetch origin main`).
3. If `fix` mode is requested, verify the baseline tests for the target area
   are green before editing anything. Never refactor on top of a broken
   baseline.

## Phase 1: Deterministic scan

Run [scripts/hygiene_scan.py](../../../scripts/hygiene_scan.py) with
`python3 -I` from the repository root:

```bash
# Full local hygiene scan (writes to tmp/hygiene/)
python3 -I scripts/hygiene_scan.py

# Focused path or offline-only scan
python3 -I scripts/hygiene_scan.py --scope hosting
python3 -I scripts/hygiene_scan.py --only invariants,hotspots,graph,ar006 --skip-external
```

Read `tmp/hygiene/latest-scan.md` (and `tmp/hygiene/security-private.md` locally
when security is in scope). If any optional tool (`jscpd`, `osv-scanner`,
`semgrep`, `gitleaks`) was skipped because it is not installed locally, record
that explicitly in your report ("Verify before you claim").

## Phase 2: Code-graph triage and skeptic filter

1. **Orient with the code graph first.** Use the
   [code-graph skill](../code-graph/SKILL.md) (`summary`, `unit-deps`,
   `impact`, `inspect`, `trace-op`, `trace-table`) on the top churn and size
   hotspots before reading broad swaths of files.
2. **Load only the relevant reference guides** for the active mode:
   - Duplication, semantic DRY, and architecture refactoring:
     [semantic-dry.md](./references/semantic-dry.md)
   - Cross-cutting mechanism drift (`AR-006`):
     [ar006-invariants.md](./references/ar006-invariants.md)
   - Private security verification:
     [security-checklist.md](./references/security-checklist.md)
3. **Run a skeptic pass on every candidate.** Read the real source lines and
   any relevant ADRs in `docs/adr/` before accepting a finding:
   - Drop coincidental code similarity that evolves for different reasons.
   - Drop intentional design choices backed by an accepted ADR or test
     readability (DAMP tests).
   - Drop unverified security noise that lacks a concrete reachable path across
     a real trust boundary.
4. **Write a ranked backlog** to `tmp/hygiene/ledger.md` ordered by return on
   effort:
   1. Broken repository invariants or `AR-005` import violations.
   2. `AR-006` cross-cutting mechanism drift in production code.
   3. Untested high-churn hotspots and semantic DRY / exact duplication in
      active production files.
   4. Architectural shallow modules or oversized files where decomposition
      clearly simplifies callers without adding single-implementation
      indirection (`AR-001`).

Keep verified security findings in `tmp/hygiene/security-private.md` only and
present them privately to the maintainer; do not place them in the public PR
queue.

If running in `audit` mode, stop here and report the ranked summary, skipped
checks, and recommended next items.

## Phase 3: Iterative fix loop (`fix` mode)

Process up to `N` (default `3`) non-security items from `tmp/hygiene/ledger.md`,
one focused pull request per item:

1. **Start clean from `origin/main`.** Create a dedicated branch
   `hygiene/<YYYY-MM-DD>-<short-slug>` off `origin/main`. Do not combine
   unrelated issues in one branch (`AR-001`).
2. **Check blast radius.** Run
   `python3 -I mcp/code-graph/cli.py impact <path>` to list affected callers,
   contracts, and test suites.
3. **TDD and characterization first (`AR-007`).**
   - For a defect fix: write a test that fails before the change and record its
     failure output for the PR description.
   - For a behavior-preserving refactor: verify existing assertions cover the
     behavior; if coverage is missing, add characterization tests first so
     behavior is locked in before moving code. Never delete, skip, or weaken an
     existing assertion without naming it and the reason.
4. **Apply the smallest clean change.**
   - Do not mix refactoring with new behavior or speculative abstractions
     (`AR-001`).
   - Never edit generated files by hand (`AR-002`); update the source under
     `api/contract/` and run `python3 -I scripts/generate_swift_contract.py`.
   - Keep matching documentation in step.
5. **Verify thoroughly.** Run the tests and checks for every touched component
   per [docs/DEVELOPMENT.md](../../../docs/DEVELOPMENT.md#checks):
   - `api/`: `docker compose build api`, `bin/rails test`, `bin/rubocop`, and
     `bin/contract_test` (using unique `COMPOSE_PROJECT_NAME` / `API_IMAGE_TAG`
     if parallel runs exist, and `docker compose down -v` afterward).
   - `accounts/` or `hosting/`: their respective `compose.test.yaml` suites.
   - `mac/`: `LEVERAGE_ONLY=<lane> python3 -I scripts/swift_test_complete.py
     --package-path mac --scratch-path <tmp-path>`.
   - `scripts/` or docs: matching `scripts/test_*.py`,
     `npx --yes markdownlint-cli2@0.24.2 "**/*.md"`,
     `lychee --offline --include-fragments './**/*.md'`, and core checks from
     [AGENTS.md](../../../AGENTS.md#checks).
   - Re-run `python3 -I scripts/hygiene_scan.py --scope <touched-area>` to
     prove the finding is gone and no new drift was introduced.
6. **Auto-revert on persistent failure.** If verification still fails after two
   focused attempts, discard the edits, remove any unused branch, record the
   blocker in `tmp/hygiene/ledger.md`, and advance to the next item.
7. **Ratchet recurring classes.** If the issue represents a recurring pattern
   that static checks missed, propose (or record in `tmp/hygiene/ledger.md`) a
   deterministic rule addition for `scripts/hygiene_scan.py` or existing checks
   so it cannot recur silently.
8. **Commit, check rules, and open the PR.**
   - Commit with Conventional Commits (`refactor(scope): ...` or
     `fix(scope): ...`) and a `Co-Authored-By` trailer.
   - Follow the [check-rules skill](../check-rules/SKILL.md): draft
     `tmp/pr-body.md` from `.github/PULL_REQUEST_TEMPLATE.md`, leave both
     AI-assistance checkboxes unticked for the reviewer, and pass
     `python3 -I scripts/check_rules.py --base origin/main --body-file tmp/pr-body.md`.
   - Open a regular pull request with
     `gh pr create --title "<type>: <summary>" --body-file tmp/pr-body.md`.
   - Log the PR URL and verification summary in `tmp/hygiene/ledger.md`, return
     to a clean state based on `origin/main`, and continue to the next item.

## Never

- Commit anything under `tmp/hygiene/` or `.code-graph/`.
- Open public issues or PRs describing security vulnerabilities.
- Mix multiple unrelated cleanups into one PR (`AR-001`).
- Introduce single-implementation interfaces, wrappers, or new dependency
  manifests without an approved requirement or ADR (`AR-001`, `AR-003`,
  `AR-004`).
- Claim a check passed if it was skipped or could not run locally.
