### Added

- A live app's card can offer Rename, which asks for a new name's prefix,
  shows the address it gives and says the old address and QR code stop
  working for good. It shows only while the server's renaming setting is
  on, which is off in every public build (FR-205).
- The card records a live app's new address after an admin renamed it,
  and the task log says who renamed it (FR-205).

### Fixed

- A deploy whose catalog short name the hosting service refuses falls
  back to the short name `app` instead of failing.
