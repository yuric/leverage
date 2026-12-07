### Fixed

- The hosting service now sends each waited-for Lambda invoke and each
  repeated Data API statement once. Their per-timeout clients set
  `retry_limit: 0`, which the AWS SDK's default retry mode ignores, so a
  request could be sent up to three times and a 5-second wait could take
  15 seconds. A throttled invoke is now retried by the router (twice at
  most, after a short pause) and by the deploy worker's site unpacking
  (once), not by the SDK; a timeout is never retried. A connect error while
  the database resumes no longer ends the wait early.
