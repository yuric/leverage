### Fixed

- The task page's API response gives a finish time for a rule check's attempt
  that started and then timed out before the check was queued again. It
  gave none for that attempt. The Mac app does not show this time.
