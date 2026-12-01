### Added

- API tokens of the Claude API, the OpenAI API, the Gemini API and the
  Grok API carry out work: an agent can run on one, and work hands off to
  one, through opencode, which the owner installs (FR-071, ADR 0024). The
  commands a build runs can read the token, and the token's row says so.
  OpenRouter tokens are not used for work yet (FR-075).

### Changed

- An agent that cannot start says to check its login or token in
  Credentials, and the Handoff tab's last rule says the app asks to verify
  a token that stopped working.
