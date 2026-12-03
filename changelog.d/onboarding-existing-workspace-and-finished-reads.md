### Fixed

- A workspace that already held a login, an agent or a task when it first
  got onboarding no longer opens the setup assistant at a later launch
  after everything in it was removed (OB-6). One case remains: a
  workspace that got the checklist from an earlier build with onboarding,
  never held a task, and had every login and agent removed before this
  update opens the assistant once, because nothing the app reads shows
  what was removed.
- A workspace whose only credential is an API token is new, and opens the
  setup assistant (OB-3).
- Once setup is over, the app no longer reads the logins, agents and
  tasks for setup, at launch or when the window is opened again (OB-9).
