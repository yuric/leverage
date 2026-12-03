### Added

- Each plan, and No subscription, has settings for a fixed list of
  features: Agents, API tokens and Hosted apps with counts, and Chat and
  delegation, Analytics and Imaginarium on or off. The admin Settings page
  is now a Plan features grid, `GET /subscription/plans` answers each
  plan's features and the lines that describe them, and the admin Plans
  page shows those lines (FR-189 to FR-191).

### Changed

- The hosting service's live apps limit for an account is the Hosted apps
  count of its plan features, replacing the one live apps per account
  setting (FR-196).
