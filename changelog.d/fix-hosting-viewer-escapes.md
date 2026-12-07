### Security

- The edge sends a shared static site's request whose path holds an escaped
  dot, slash or backslash to the router, which applies its own path rules,
  instead of to the site's files.
