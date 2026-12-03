### Fixed

- A hosted web app's generated events front now answers the hosting
  service's migrate event with the body the service accepts when the
  migrations succeeded, and with a failing answer when they did not, so a
  web app with a database can pass its migrate step (HA-2, FR-171).
