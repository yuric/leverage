### Added

- Add credential offers to install Grok Build when it is missing. Leverage
  fetches xAI's signed program from x.ai itself, checks that it is signed by
  X.AI Corporation and notarized by Apple before it ever runs, and puts it in
  `~/.grok/bin`. It changes no shell file and makes no other command names,
  and it removes a program that does not report the version x.ai named.
  The sheet still shows xAI's own command to copy. It no longer says it
  can't install Grok Build.
- Grok runs report their token counts, read from Grok's JSON output.
- Leverage runs Grok with its automatic update turned off, so that the
  program Leverage checked is the one that runs.
- Add credential says that Grok takes one login per Mac where a second one
  would be added.
- The maintainer's real rule check and approval check also take `grok`.

### Changed

- A Grok run that stops in a way Leverage does not recognize says
  "Grok stopped: " and its exit code in its transcript. Grok's limit
  messages are matched more broadly. Only "You are not authenticated" stops
  a Grok login as signed out at once; any other failure is checked with a
  sign-in probe first.
