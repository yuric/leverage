### Fixed

- A task made Ready no longer reads every builder's logins and the task's
  needs once per builder while every other command of the workspace waits
  for it. Completing a contract with 50 builders sends 68 statements
  instead of about 360 (#379).
