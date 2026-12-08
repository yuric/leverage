# 0050. Limiting sign-in guesses per account

Status: Accepted

The owner approved it on 2026-12-08.

Proposed on 7 December 2026, in a delegated run, by the orchestrator under
the owner's delegation. It waits for the owner: the orchestrator rules on
it overnight under that delegation, and the owner has yet to confirm it.

## Context

The account service limits wrong passwords by client address: 10 in 15
minutes per address, an allowance that account deletion's password check
shares. Nothing limits wrong passwords per account. Guessing that is spread
across many addresses is therefore limited only by the strength of the
password and its 12-character minimum. The risk is rated Low.

A limit keyed by the account alone is the usual answer, and it has a cost:
every attempt on the account, the owner's included, draws on one allowance,
and anyone who knows the email address can use it up. A per-account backoff
with an exemption for addresses that had signed in before was built and
reviewed. It was withdrawn before merge, because an address is not a stable
sign of the owner (shared, rotating and relayed addresses), so the backoff
could keep the owner out of the account. A per-account limit needs a way to
tell the owner's device from any other client.

## Decision

Proposed: limit wrong passwords per account, and exempt the owner's devices
from that limit with a device token.

- A successful sign-in, or a completed password reset, issues a device
  token to that client: a signed cookie in the browser, and a token the Mac
  app keeps in the Keychain and sends with each sign-in.
- The per-account limit counts only attempts that carry no valid device
  token for that account. An attempt with one is limited per address, as
  today.
- An owner on a new device while the limit is in force resets the password,
  which issues the token.
- The per-address limit stays as it is.

This needs a server change (issuing and checking the token, and the
per-account limit in `request_limits`), a Mac change (keep the token and
send it when signing in), a field for the token in the sign-in call, and
tests on both sides. It adds no dependency and no service.

## Alternatives considered

- **An emailed sign-in link or code while the limit is in force.** It also
  lets the owner in, with no new secret on the device. It makes sign-in
  depend on mail delivery at the moment the owner is being kept out, adds a
  kind of mail that someone else can cause to be sent, and adds a code entry
  to the Mac. The device token needs none of these, so it is preferred.
- **A rate limit at the network edge, in front of the service.** It never
  keeps an owner out and is worth having, but it limits by address and not
  by account, so it does not answer this risk alone. It is complementary:
  it can be added at any time, with or without the device token.
- **A per-account limit or lock without a device exemption.** Declined:
  anyone who knows the email address could keep its owner out.

## Consequences

- Until this is decided and built, sign-in stays limited per address only,
  and the risk stays open at Low.
- Once built, wrong passwords for one account are limited however many
  addresses they come from, and an owner on a device that has signed in
  before is not affected by that limit.
- An owner whose first sign-in on a new device falls while the limit is in
  force resets the password, which depends on the reset mail as it does
  today.
- A device token is one more credential to issue, store and end. It is
  bound to the account and grants nothing without the password.
