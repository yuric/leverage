### Fixed

- A workspace that already held a login, an agent or a task when it first
  got onboarding no longer opens the setup assistant later, even after
  everything in it was removed (OB-6). With no setup choice kept and
  nothing in the workspace, the app reads the workspace's log once: a
  login, an agent or a task there means the workspace was emptied, so it
  gets the checklist. A token added before tokens had a per-run spend
  ceiling looks like a login in that log, so a workspace that held only
  such a token also gets the checklist.
- A workspace whose only credential is an API token is new: it opens the
  setup assistant on Welcome, and the login screens show and count only
  logins (OB-3, OB-11, OB-13). The Agents screen still offers a working
  token.
- Once setup is over, the app no longer reads the logins, agents and
  tasks for setup, at launch, when the window is opened again, or after a
  read that was in flight when the checklist was hidden (OB-9).
