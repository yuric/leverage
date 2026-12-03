### Changed

- Hosted apps: at the $800 cost bar the hosting service now refuses new
  apps and new deploys, a redeploy of a live app among them, with
  `403 budget_reached`, and live apps keep serving, as the owner decided
  ("Stop new apps only"). Spend alerts go out at $100, then every $40
  through $780, then at $800, to several recipients by email and through
  the owner's SMS forwarder; none goes out beyond $800, and nothing caps
  what live apps cost past it (HA-13, HA-21).
