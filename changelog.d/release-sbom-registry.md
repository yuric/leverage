### Security

- The public Leverage Mac app sends a live app's registry credential only to
  Leverage's hosting registry over HTTPS. It refuses a local, private or
  ported registry before the image is pushed.

### Changed

- The release's software bill of materials also lists the libraries
  compiled into its gems (libpq, OpenSSL, MIT Kerberos, libxml2, libxslt,
  zlib, libiconv, libgumbo and libev) and the Bundler that Ruby ships.
- When an approved build is missing, for example one approved while
  Leverage built with Docker, the live app card says so. Send the task back
  for rework and approve the new build.
