### Fixed

- Setup counted a working API token toward "Add two logins", and counted
  agents by provider name, so a Claude login and a Claude API token
  completed setup with no agent allowed to review. Only logins count toward
  the logins step, and the agents step counts providers by vendor, as the
  provider rule does.
