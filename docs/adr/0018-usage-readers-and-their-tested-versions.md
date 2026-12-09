# 0018. Usage readers and their tested versions

Status: Accepted

## Context

Provider tools and account APIs can change the shape of a usage reply
independently of Leverage. A wrong number can show false capacity
or resume work waiting on a limit (CR-2, CR-3, CR-4, CR-8, CR-10,
CR-12, CR-37, RD-1 to RD-3, RD-7, RD-8).

## Decision

- Keep the bounded tool or HTTP call and the parser in the helper.
  A typed reading leaves the helper. Raw provider replies stay in
  memory on the product path.
- Gate a login reader on the exact normalized tool version in
  `api/contract/readers.json`. The Swift catalog is generated from it.
  The server queues the first read at Add, queues Refresh on request
  and schedules due reads in the sweep.
- Use the existing subprocess mechanism with open standard input for
  version-gated JSON line sessions (`codex app-server`, `claude`
  `stream-json` control requests, and `grok agent stdio`) and bounded
  one-shot JSON commands (`agy usage --json`). For Codex, check the
  account home before asking for data. Once the required replies arrive,
  stop and reap the child. The allowed methods and commands are in
  [Architecture](../ARCHITECTURE.md#trust-boundaries).
- Keep recorded usage replies out of the repository. Scrub a
  maintainer's developer capture before writing it. Test parsers with
  made-up replies following the known structure and check the
  fixtures before accepting them.

## Alternatives considered

- Accept later tool versions if the JSON still decodes. Decoding
  cannot show that the numbers still mean the same thing.
- Drive a usage screen through a pseudo-terminal. Each login tool now
  exposes a narrower structured command or stdio protocol (`claude`
  stream-json `get_usage`, `codex app-server`, `agy usage --json`,
  `grok agent stdio`), with Gemini still marked unverified in the
  contract until full UI parity is confirmed.
- Guess Claude's usage grammar or a reset grant from the reported
  envelope. The quota fields and real reset-cache shape are missing
  from the evidence.
- Have the helper schedule its own reads. The server already
  coordinates requests and deduplicates Refresh with scheduled work.

## Consequences

Each login harness whose live reply has been captured registers a
version-gated usage reader (`ClaudeUsageReader`, `CodexUsageReader`,
`GeminiUsageReader`, `GrokUsageReader`), while `Readers` entries
remain provisional (`verified: false` for Gemini). A later tool
version needs a recording and a contract/build update. The five token
readers remain provisional and use documentation-based fixtures. See the
[provider evidence table](../ARCHITECTURE.md#usage-readers).
