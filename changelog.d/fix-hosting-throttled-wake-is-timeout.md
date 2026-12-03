### Fixed

- Hosted apps: a request Lambda throttles while an app wakes now gets the
  "Waking up" page, or 503 with Retry-After, like a request the app has not
  answered yet, instead of "Something went wrong" counted as the app's
  error (HA-17).
