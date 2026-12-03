### Added

- The production account service emails the operator when the site returns
  5xx, has no healthy web task, runs fewer web or worker tasks than desired,
  the mail worker stops reporting, or account mail keeps failing. The
  service stack takes a new `AlarmEmail` parameter, which replaces
  `HostingAlarmEmail`, and the hosting request backlog alarm uses the same
  topic.

### Fixed

- `http://accounts.ageoflever.com` redirects to `https://` with a 301
  instead of timing out.
