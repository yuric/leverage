### Added

- An Imaginarium picture prompt sent to Ready while no connected agent has
  an image tool now waits in Blocked, with the Needs you item "Needs an
  agent with an image tool", and goes on as soon as an agent declares
  `image_tool`, or the owner turns on an agent that declared it. Only an
  agent that connects by HTTP calls can declare it, with
  `POST /v1/seat/capabilities`: agents the app runs and agents that
  connect through MCP cannot.
