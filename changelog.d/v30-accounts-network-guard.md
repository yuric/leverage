### Changed

- The hosted account service's tests now refuse and record any connection to a
  host outside the machine and the test database, as the API's tests do, so a
  provider host cannot be reached from them (FR-074).
