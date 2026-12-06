### Fixed

- A task made Ready in a project at its budget, with the budget rule on,
  no longer asks the rules once per builder while every other command of
  the workspace waits for it. Completing such a contract with 50 builders
  sends 69 statements instead of 216 (#379).
