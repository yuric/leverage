### Fixed

- While Finishing tasks wait for a busy builder, every heartbeat, other
  command and sweep pass no longer reads each waiting task's approval,
  builder and held work one task at a time while every other command of the
  workspace waits for them (#369).
