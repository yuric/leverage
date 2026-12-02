### Security

- Hosted apps: a static site never serves a path with a segment that starts
  with `.`, such as `/.env` or `/.git/config`, and its files are unpacked
  without them; the work snapshot and the image leave out `.git/`, `.env`
  and `.env.*`, `node_modules/` and `.DS_Store` (FR-174).
- An admin's open of another account's app is recorded only after the
  admin confirms it on the account service's page, and a private app visit
  waits at most 5 minutes for sign-in (FR-103, FR-182).
- The account service answers `429` to an address whose hosting service
  calls keep failing the identity check, before it asks AWS again.

### Changed

- The API takes the hosting service's receipt public keys from
  `LEVERAGE_HOSTING_KEYS` in `.env`. Left empty, the server accepts no
  deploy receipt and warns when it starts (FR-178).
- The admin page offers Make private for every live app, shared or not.
