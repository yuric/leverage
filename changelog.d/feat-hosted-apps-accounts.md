### Added

- The account service's part of Hosted apps: a signed-in owner or admin
  opens a private app through the gate with a one-time code, an admin's
  open is recorded, and the gate's refusal shows the abuse address
  (FR-182, FR-186). The hosting service checks Mac sessions, reads the live
  apps limit and redeems gate codes, each call authenticated by its AWS
  role through STS (FR-183).
- The admin page lists an account's apps, shows an app's owner and
  figures, finds an app by its address, and offers Make private and Take
  down (FR-092, FR-093).
- Lock and Unlock set the account's state on the hosting service, and
  deleting an account tears its apps down, each delivered by the worker
  until the hosting service confirms (FR-184, FR-185).
