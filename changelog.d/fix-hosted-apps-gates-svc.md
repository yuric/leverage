### Changed

- A shared static site is served from CloudFront's cache; a private app is
  never cached (HA-13, HA-15).
- An admin's Make private now holds every app of the account, new ones
  included, until an admin allows Share again (AD-7).

### Security

- The hosting service checks a hosting token's signature before it asks
  the account service anything, so a forged token costs no call (FR-188).
- A rate rule limits each address's requests to apps, and at the month's
  budget the apps and the control API stop until the owner restores them.
- A static site's image layers honour deleted files, so a file removed in
  a later layer is not published.
