### Added

- The hosted apps alarms stack alarms when Lambda drops an asynchronous
  event for the deploy worker or the teardown worker without it succeeding
  (D110). The operator deploys the alarms stack to add them.
