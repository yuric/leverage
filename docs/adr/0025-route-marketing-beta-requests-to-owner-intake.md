# 0025. Route marketing beta requests to owner intake

Status: Deprecated

## Context

The marketing site is static. Its beta request form needs to notify the
owner without making the account service part of the public flow.

## Decision

Use the existing AWS-hosted owner intake to accept beta requests from
the two production website origins. The server controls the destination,
uses Twilio for both channels, and keeps provider credentials off the site.
A request ID lets the relay accept retries without sending the same
notification again.

## Consequences

A request is confirmed only when the intake accepts both channels. On
failure the browser keeps the visitor's input. The marketing deploy
workflow continues to publish the static site.
