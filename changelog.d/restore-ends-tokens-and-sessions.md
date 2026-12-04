### Security

- A restore ends every owner session, agent token and helper token in the
  dump. An agent removed after the dump no longer works again with its old
  token, an owner session signed out after the dump no longer signs in
  again, and no restored agent starts until the owner starts it. The owner
  signs in again and starts or reconnects the agents.
