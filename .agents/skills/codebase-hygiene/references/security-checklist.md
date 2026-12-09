# Private security audit checklist

Verification workflow for local security hygiene findings in Leverage.

The sole authorities are
[Trust boundaries](../../../../docs/ARCHITECTURE.md#trust-boundaries) and
[SECURITY.md](../../../../SECURITY.md) (`AR-002`). Read both before triaging
findings.

## Handling and confidentiality

- All automated security output (`osv-scanner`, `semgrep`, `gitleaks`) stays in
  gitignored `tmp/hygiene/security-private.md`.
- Never commit security reports, never paste them into public PR descriptions,
  and never open public GitHub issues for vulnerabilities.
- Present verified vulnerabilities directly to the maintainer or through
  GitHub private security advisories per
  [SECURITY.md](../../../../SECURITY.md#reporting-a-vulnerability).

## Skeptic verification bar (no unverified noise)

Consistent with
[AI-assisted reports](../../../../SECURITY.md#ai-assisted-reports), a candidate
finding from `semgrep`, `osv-scanner`, `gitleaks`, or manual review counts as a
confirmed finding **only** after you independently verify:

1. **Real code at current `HEAD`:** Cite exact file paths, line numbers, and
   symbols that exist in the current checkout.
2. **Reachable trust-boundary crossing:** Trace attacker-controlled input from
   an entry point (HTTP route, MCP tool, helper IPC, provider output, webhook,
   or CloudFormation/Lambda input) to the sink using `mcp/code-graph` and
   direct source reads.
3. **Fail-open or missing guard check:** Confirm no upstream middleware,
   `RequestSchema`, `BodySizeLimit`, `JsonBodiesOnly`, `config.hosts`,
   `ProviderHTTP`, or caller-role check already neutralizes the path.
4. **Concrete reproduction or proof:** State the exact trigger conditions (or a
   local test case) and the smallest effective fix.

If a scanner finding is unreachable, test-only, or neutralized by an upstream
guard, mark it as `false-positive` with a one-line reason in
`tmp/hygiene/security-private.md` rather than escalating it.

## Priority surfaces in Leverage

When reviewing hotspots or scanner output, prioritize these trust boundaries:

1. **Loopback and caller isolation (`api/`):** Host allow-list (`config.hosts`),
   `lvo_`/`lvh_`/`lvs_` caller-scheme enforcement, `workspace_id` scoping, and
   `SignInThrottle` / `LongPoll` / `BodySizeLimit` / `RequestSchema` guards.
2. **Secrets and token containment (`mac/`, `api/`, `accounts/`, `hosting/`):**
   No bearer or provider tokens in process environments (`Subprocess`), disk
   caches (`HTTPTransport.uncachedSession`), logs (`Redaction`,
   `CommandLog`), event payloads, or reply fixtures.
3. **Untrusted tool output and path containment (`mac/`):** Prompt nonce
   framing, work-reference path canonicalization (no symlink escape into
   forbidden folders), read-only Hosted apps snapshot digest verification, and
   bounded output readers.
4. **External internet-facing services (`accounts/`, `hosting/`, `infra/`):**
   Stripe webhook signatures, SigV4 / hosting token validation, S3/DynamoDB/RDS
   query parameterization, CloudFront viewer function routing, and least-
   privilege IAM in `infra/` templates.
5. **Dependencies and CI (`Gemfile.lock`, `Package.resolved`, workflows):**
   Reachable CVEs reported by `osv-scanner` and GitHub Actions rules in
   [AGENTS.md](../../../../AGENTS.md#github-actions).

## Variant hunting

Whenever one real vulnerability or fail-open default is confirmed, search
sibling endpoints, handlers, and units (`mcp/code-graph` + targeted `semgrep`
or pattern search) for other instances of the same root cause before writing
the fix.
