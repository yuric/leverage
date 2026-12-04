### Fixed

- Hosted apps: a deploy found, after its switch, to serve a version that
  runs another image no longer leaves that version serving. The version
  live before it is put back only when its own image is verified and it
  was neither waived nor found wrong; otherwise the app's address answers
  "No app here" until the next deploy, and a Waive still keeps an earlier
  deploy's database. A repair that fails is tried again until the route is
  safe, and routers stop calling the rejected version at once. Tested
  against stand-ins, not on AWS.
