### Fixed

- Add token counts the tokens still being checked, including one whose
  pop-up was closed during its check or whose Add answer was lost, and
  counts one Add at a time, so two Adds in the app can no longer both take
  the plan's last API token (FR-193).
- Add token sends nothing when the model or the spend ceiling is changed
  while it counts, as it already did for the name and the token.
