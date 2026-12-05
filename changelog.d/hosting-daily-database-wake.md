### Fixed

- The hosting service wakes the shared apps database once a day, so it is
  never paused for a whole day. After a longer pause its wake took 75 to
  113 seconds, and a hosted app's first visit could fail (ADR 0030, Waking
  and warm invokes).
