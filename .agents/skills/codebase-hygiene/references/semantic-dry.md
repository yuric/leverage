# Semantic DRY, duplication, and architecture review

Guide for distinguishing real semantic duplication and structural debt from
coincidental similarity during `codebase-hygiene` runs.

## Semantic DRY vs. coincidental similarity

`jscpd` finds syntactic clones, but semantic DRY requires engineering judgment:

- **Consolidate shared domain invariants (`AR-002`, `AR-006`).** Extract or
  centralize code when two or more sites encode the same business rule,
  validation contract, error mapping, protocol framing, or state-transition
  invariant, such that changing one without the other would create a bug.
- **Apply the Rule of Three for general helpers.** Do not invent a shared
  abstraction for two small snippets unless they represent a single
  authoritative contract or invariant. A wrong abstraction with boolean flags
  is worse than two clear call sites.
- **Respect unit boundaries (`AR-005`).** `api/`, `accounts/`, and `hosting/`
  are deliberately separate code units that may not load files from each other
  ([Allowed dependency directions](../../../../docs/ARCHITECTURE.md#allowed-dependency-directions)).
  Never introduce cross-unit coupling to remove minor repetition; keep shared
  facts in contracts/schemas where appropriate, or accept local duplication
  across deployment boundaries.
- **No speculative indirection (`AR-001`).** Never introduce a protocol,
  base class, factory, or wrapper layer that has only one production
  implementation (unless a test stand-in is genuinely needed).

## DAMP over DRY in tests

Tests under `api/test/`, `accounts/test/`, `hosting/test/`, `mac/Tests/`, and
`scripts/test_*.py` are intentionally excluded from `.jscpd.json`:

- Prefer descriptive, locally readable tests over heavily abstracted test
  frameworks that hide setup and assertions.
- Only extract a test helper when repetitive boilerplate actively obscures what
  each test verifies, and never weaken or merge assertions (`AR-007`).

## Architectural refactoring criteria (deep vs. shallow modules)

When inspecting top churn or largest-file hotspots (for example oversized files
under `hosting/lib/hosting/`, `api/lib/leverage/`, or `mac/Sources/`):

1. Check `mcp/code-graph/cli.py impact <file>` and `inspect <symbol>` first to
   see inbound callers and contract boundaries.
2. Look for **cohesive internal seams** (for example separating pure parsing,
   validation, or state formatting from I/O/network orchestration) where the
   public interface stays small and deep while internals become easier to test
   in isolation.
3. Avoid splitting a large cohesive file into many pass-through files ("shallow
   modules") that increase indirection without reducing complexity.
4. Keep every refactor PR strictly behavior-preserving (`AR-001`, `AR-007`).

## Intentional exclusions (Chesterton's Fence)

Before proposing any extraction or deletion, check `docs/adr/` and existing
comments to see whether repetition is deliberate. Do not refactor:

- Generated contract outputs under `mac/Sources/LeverageKit/Generated/` or
  `mac/Tests/StandIns/providers.json` — edit `api/contract/` or
  `scripts/generate_swift_contract.py` instead (`AR-002`).
- Scrubbed provider reply fixtures under `mac/Tests/StandIns/replies/` and
  committed eval artifacts under `evals/`.
- Changelog fragments under `changelog.d/`.
- Patterns explicitly justified by an `Accepted` ADR under `docs/adr/`.
