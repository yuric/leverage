### Fixed

- Signing in to open a private hosted app now ends at the app in browsers that
  check form-action on redirects, such as Chrome. The password page keeps
  allowing only this service, and each sign-in page carries its own visit, so a
  second tab cannot change where the first one goes.
