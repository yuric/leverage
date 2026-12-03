### Added

- The admin users list shows each account's number of live apps, read for
  the whole page in one call to the hosting service, and Apps on a row opens
  the account's apps under it (AD-4, AD-6). When the hosting service is not
  set up or does not answer, the list still opens with a dash for the count.

### Fixed

- Open on an account's apps, on the profile and under a users list row, goes
  through the account service's confirmation, so every admin open of an app
  from there is recorded (FR-103), shared apps and repeat opens included.
- An admin open is recorded with the app's owner as the hosting service
  names it, also when the owner's account was deleted after the
  confirmation was shown, and the confirmation page lets its form go on to
  the app's host.
