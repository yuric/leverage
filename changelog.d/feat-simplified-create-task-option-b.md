### Added

- Prompt-first Add task sheet ("Ask your team to do something") in the Mac app
  with automatic title derivation, inline Project, Folder or link, and Priority
  controls, a ready-to-start banner, and a collapsed Advanced drawer for custom
  titles, explicit checks, outward actions, labels, and tags.
- Whole-task builder and reviewer execution in LeverageRunner so prompt-only
  human tasks without explicit build checks are built, independently reviewed
  under whole-task verdicts, and cleanly reworked on failed reviews.

### Changed

- Owner prompt-only contracts without explicit build criteria bypass the shipped
  acceptance-criteria and specific-details ready gates as not applicable so
  human tasks start immediately, while explicit build contracts, seat-created
  tasks (`POST /v1/tasks`), and planner drafts remain strictly gated.
- Review failures on tasks without explicit build criteria accept failing the
  whole review or naming live review criteria rather than requiring build
  criteria.
