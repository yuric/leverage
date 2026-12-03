### Added

- An Imaginarium picture prompt sent to Ready while no connected agent has
  an image tool now waits in Blocked, with the Needs you item "Needs an
  agent with an image tool", and goes on as soon as an agent declares
  `image_tool`. Agents declare it with `POST /v1/seat/capabilities`.
