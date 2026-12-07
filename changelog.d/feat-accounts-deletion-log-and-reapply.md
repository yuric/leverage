### Added

- After a restore of the account database, the operator can delete again
  every account deleted after the restore point, from the one line each
  deletion now logs with the account's ID, the time and a MAC the service
  verifies. An account created later with the same email is kept.

### Changed

- The account deletion email names `info@ageoflever.com` for questions,
  after a deletion by the owner and after one by an admin.
