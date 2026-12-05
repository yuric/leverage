### Fixed

- The hosting service's minute database guard no longer keeps the shared
  apps database awake when no app is using it. It now sends statements
  only after a recent app request or while the database still holds a
  connection, so the database pauses and stops billing for its capacity.
