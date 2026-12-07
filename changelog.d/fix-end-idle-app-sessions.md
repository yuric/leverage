### Fixed

- The hosting service's database guard now also ends a hosted app's
  database session that has been idle for more than 70 seconds, and once a
  run sets each app login's idle and statement timeouts to 60 and 25
  seconds again, so the shared cluster can pause when apps are quiet.
