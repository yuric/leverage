### Fixed

- The provider rule now keeps a removed credential's provider in a task's
  build record, so a reviewer of a provider that built the task, by handoff
  included, is still refused after the owner removes that credential.
