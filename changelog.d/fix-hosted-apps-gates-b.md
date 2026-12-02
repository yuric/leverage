### Fixed

- Unlocking an account just after locking it no longer leaves its live apps
  shared: the hosting service now always learns of the Lock before the
  Unlock (FR-098, FR-184). The account service alarms when a Lock, Unlock or
  teardown for the hosting service has waited 30 minutes.
- A Share or Remove app the Mac never finishes now ends after two minutes in
  Live app change failed, so the Live app card no longer waits for good
  (FR-187).
- When taking down what a waived or cancelled deploy created fails, Live app
  change failed now offers Try again, and it closes once the app is down
  (FR-180, FR-187).
- The Live app card offers Share and Remove app exactly when the server
  accepts them (FR-181).
- The Privacy page now says that a deployed app's files go to the hosting
  service and that admins can open private apps.
