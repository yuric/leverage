### Security

- The hosting service's control API now counts an IPv6 client by its /64
  prefix for its limit of 60 calls a minute, so one client can no longer
  escape the limit by moving through the addresses of its /64. IPv4 still
  counts per address, and an IPv4-mapped IPv6 address counts as its IPv4
  address (D45).
