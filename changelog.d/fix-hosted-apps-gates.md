### Added

- An app's page on the admin page offers Allow share after an admin's Make
  private, so its owner can share the app again; the change is recorded
  before it is sent (FR-093).

### Security

- The Mac sends the hosting service a hosting token that expires after 15
  minutes and ends with its session, never the hosted session itself
  (FR-188).
- An app's database at its 1 GB cap takes no new connection and its
  sessions end, and statements over 30 seconds are ended (HA-12).
- A static site is refused at deploy over 2,000 files, 100 MiB or 4 MB a
  file, and its image layers are unpacked by a function of their own.
- The hosting control API limits each address's calls and no longer holds
  the database administrator's access.
