### Added

- Verified admins can manage hosted accounts, profile images, roles,
  subscriptions and the live apps per account setting from the browser
  (FR-087 to FR-091, FR-094 to FR-103).

### Changed

- An admin change to a hosted account's email sends a notice to the
  former address (FR-096).
- A deletion notice now says when the Leverage team deleted the account
  (FR-099).
- The last verified, unlocked admin cannot delete their own account.
  The account service returns `last_admin` (FR-086, FR-100).
- Sign-in, account deletion and admin pages use a same-origin referrer
  policy so their forms reach CSRF validation with a valid Origin
  (FR-086, FR-089).
