### Fixed

- A live app's push keeps the hosting service's registry login in the
  push's own Docker folder. Before, Docker could store it in the macOS
  login keychain, because the folder started with no login in it.
