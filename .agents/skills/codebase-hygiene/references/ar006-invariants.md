# AR-006 cross-cutting mechanism audit guide

Checklist for triaging mechanical `AR-006` findings from
`scripts/hygiene_scan.py` and catching semantic cross-cutting drift.

The sole authority on each designated mechanism is
[Cross-cutting mechanisms](../../../../docs/ARCHITECTURE.md#cross-cutting-mechanisms)
(`AR-002`). Read that table before recommending a change.

## Mechanical rules checked by `scripts/hygiene_scan.py`

| Rule ID | What it flags | Designated home to check |
| :--- | :--- | :--- |
| `swift-raw-process` | `Process(` outside `Subprocess.swift` | `Subprocess` in `LeverageKit` |
| `swift-shared-urlsession` | `URLSession.shared` or `.default` config | `HTTPTransport.uncachedSession` or `ProviderHTTP` |
| `swift-userdefaults` | `UserDefaults` usage in `mac/Sources/` | `@AppStorage("appAppearance")` only |
| `swift-raw-env-subscript` | `ProcessInfo.processInfo.environment[...]` | `EnvironmentKeys` + injected `environment` |
| `swift-stdout-print` | Bare `print(` outside CLI `main.swift` | `Log` in `LeverageKit` (applies `Redaction`) |
| `ruby-env-outside-config` | `ENV[...]` / `ENV.fetch(...)` in app/lib/handlers | `api/config/`, `Hosting::Config`, or model config |
| `erb-env-read` | `ENV[...]` inside ERB view templates | Controller/model configuration helper |
| `ruby-raw-shell` | `Open3`, `IO.popen`, or `system(` in server code | Verify necessity, quoting, and trust boundary |

## Triage rules for mechanical findings

- **Conditional build / rehearsal code:** Code guarded by `#if` flags such as
  `LEVERAGE_GUEST_REHEARSAL` or `LEVERAGE_MANAGED_CANDIDATE` is still worth
  reviewing—especially `URLSession.shared` (disk caching) or raw `Process()`—
  but prioritize shipping production paths over dev-only harness code.
- **CLI version/protocol output:** `print()` in CLI entrypoints (`main.swift`)
  or machine-readable stdout protocols (`RunEndReport`) may be intentional;
  confirm before flagging.
- **Legitimate subprocess homes:** `api/lib/leverage/backup.rb` (`pg_dump` /
  `pg_restore`) and Rake tasks under `api/lib/tasks/` are excluded from
  `ruby-raw-shell` / `ruby-env-outside-config` by design; still verify they
  pass secrets via environment, never argv.

## Semantic AR-006 checks (manual / LLM review on hotspots)

Because `AR-006` cannot be checked purely by regex, also inspect hot files for:

1. **API writes bypassing `Leverage::Transitions.apply`:** Every workspace
   mutation belongs in the transition function except the four documented
   read/poll/rate-limit exceptions in
   [docs/ARCHITECTURE.md](../../../../docs/ARCHITECTURE.md#api).
2. **Error shape drift:** Controllers rendering ad-hoc JSON error bodies
   instead of `ApplicationController` (`api/`) or `Hosting::Error` (`hosting/`).
3. **Unredacted logging:** `Rails.logger` or Swift `Log` calls printing request
   bodies, headers, rule reasons, task text, emails, or token values.
4. **Duplicate helpers across files in the same unit:** Repeated parsing,
   digest, signing, or JSON-validation logic inside `api/`, `accounts/`,
   `hosting/`, or `mac/Sources/` that bypasses `Leverage::Contract` or
   `LeverageKit`.
