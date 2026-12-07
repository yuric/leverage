### Fixed

- A hosted app's name check reads more digit spellings as letters: each 4,
  7 and 8 is read as a, t and b or left out, one by one, so some names
  that passed the check before are now refused, on a rename and for a new
  app's short name (HA-28).
