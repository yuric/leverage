### Changed

- The account service limits wrong passwords per account as well as per
  address, at sign-in and at account deletion (ADR 0050, FR-051). A browser
  or Mac that has signed in to the account, or completed a password reset,
  keeps a device token and is limited per address only. The Mac keeps its
  token in the Keychain and sends it with each sign-in. While the account's
  limit is in force, a new device signs in after 15 minutes or after a
  password reset.
