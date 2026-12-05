### Fixed

- Claiming a review and submitting a task no longer read the provider rule
  once per open review or ask every connected reviewer while every other
  command of the workspace waits for them. With 50 agents, a review claim
  and a submit each hold the workspace about half as long (#369).
