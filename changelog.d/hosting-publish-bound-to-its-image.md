### Fixed

- Hosted apps: a web app's new version is published only from its own
  deploy's code update and is checked to run that deploy's approved image
  before anything calls it. When two deploys of one app cross, the one
  whose function another deploy changed fails `function_failed` with a
  named message and nothing switches, so a receipt never names an image
  the app does not run. Tested against stand-ins, not on AWS.
