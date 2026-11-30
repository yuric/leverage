# 0020. One hosted Leverage account for web and Mac

Status: Accepted

## Context

A visitor can begin on ageoflever.com or in the Mac app. The same person
must be able to sign in on both and reopen the local workspace after a
reinstall or password reset. The development sign-in in
[ADR 0006](0006-owner-sign-in-and-tokens.md) lives on one Mac.

## Decision

Use Campus's registration and session pattern in a dedicated hosted
Leverage Rails service with its own PostgreSQL database. The account has
an immutable UUID. Both clients authenticate against that service.
The browser uses a host-only protected cookie. The native app stores its
own revocable token in Keychain. Marketing links go to the canonical
hosted form. Password recovery and email changes retain the UUID.

The local API verifies the native token with the hosted service before
binding a new workspace to that UUID or issuing a local session. A public
build must refuse development password setup and login. Boards and agent
credentials stay on the device. Production recovery, offline use and
acceptance criteria are in the [release PRD](../first-public-release.md).

## Consequences

Leverage operates email verification, account recovery, revocation, abuse
controls, database backups and the account hostname. The first public user
has ordinary privileges. The release operator verifies both signup orders
on a clean Mac before the public invitation.
