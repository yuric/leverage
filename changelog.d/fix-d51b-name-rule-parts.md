### Fixed

- A hosted app's name check, for a rename or a new app's short name, no
  longer refuses names that only hold a sign-in word inside another
  word: `blog-index`, `bankside-cafe` and
  `secured-notes` pass. Leverage's own name is still refused anywhere, a
  sign-in word such as `bank` or `login` only as a whole part between
  hyphens, and a brand such as `apple` at the start of a part, so
  `apple-pie-recipes` is still refused. An admin renaming an app can
  allow a brand. Renaming stays off until the owner turns it on (HA-28,
  AD-19).
