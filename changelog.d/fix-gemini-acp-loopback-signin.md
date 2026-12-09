### Fixed

- Gemini (`agy`) sign-in across Add credential, Setup, and Sign in again now
  uses Antigravity's `acp` JSON-RPC stdio loopback (`oauth-personal`, falling
  back automatically to `oauth-business` when a Workspace account disallows
  personal plans) instead of `AGY_CLI_CDE_AUTH_ACTION=login`, completing
  Google OAuth cleanly for personal and enterprise accounts with no manual
  authorization code paste, no `/usr/bin/open` duplication, and no looping.
