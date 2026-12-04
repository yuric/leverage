### Fixed

- Hosted apps: a deploy found, after its switch, to serve a version that
  runs another image no longer leaves that version serving. The version
  live before it is put back when its own image is verified; otherwise
  the app's address answers "No app here" until the next deploy. Tested
  against stand-ins, not on AWS.
