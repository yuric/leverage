### Added

- Agents can manage agents of their own (on by default, with the API kill
  switch `LEVERAGE_AGENT_MANAGEMENT_ENABLED=false` to turn it off): every
  owner-connected seat starts with Manage agents on (Builder and General,
  its own candidate credentials, any workspace credential provider, at
  most 3 at once), and the owner can change its limits or turn it off in
  Connect and Change. A seat can connect, change, pause, resume and remove
  only the agents it added; the roster shows who added an agent. Agents a
  seat adds never get Manage agents by default and only build, and no seat
  judges work of its own lineage (FR-207 to FR-209).
