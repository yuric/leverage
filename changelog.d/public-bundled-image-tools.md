### Changed

- The public Leverage Mac app builds and publishes live apps with the image
  builder and registry client bundled inside it, never with Docker. If
  either is missing, the live app card asks you to reinstall Leverage.
- The release's software bill of materials lists what the app ships: its
  Ruby, OpenSSL, libyaml, production gems, PostgreSQL 17.12, image builder
  and crane, instead of the Docker API image.
