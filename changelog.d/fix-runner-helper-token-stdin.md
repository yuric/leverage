### Security

- The Mac app gives the helper its token, and the helper gives each agent
  it runs that agent's token, on the program's standard input instead of
  in its environment, which other programs of the same Mac user can read.
