# 0050. Limiting sign-in guesses per account

Status: Proposed

Proposed on 7 December 2026, in a delegated run, by the orchestrator under
the owner's delegation. It waits for the owner.

## Context

The account service limits wrong passwords by client address only: 10 in
15 minutes per address (`"sign-in/failures"`), shared with account
deletion's password check. Guesses against one account from many addresses
are not limited, and the internet-facing load balancer has no WAF. The
12-character password minimum keeps the risk low.

A limit keyed by the account is the usual fix, but every attempt on the
account then draws on one shared allowance. Anyone who knows the email can
spend it, so the limit becomes a way to keep the owner out. A backoff was
built and reviewed: 20 free attempts in a rolling 15 minutes, then waits of
1, 2, 4 and up to 60 seconds, with addresses that had signed in exempt. A
simulation against that code had the attacker take each slot as it opened,
which the refusal's Retry-After announces, using about 2 addresses a
minute. Over 2 simulated hours the owner, on a new address, signed in 0
times in 122 tries. The address exemption does not hold up behind carrier
NAT, rotating IPv6 addresses or relays such as iCloud Private Relay, and
the deletion check had the same weakness. The backoff was taken out before
merge.

## Decision

None yet. The options, for the owner:

1. **A device-bound exemption.** A successful sign-in or completed password
   reset issues a device token: a signed cookie in the browser and a token
   in the Mac's Keychain, sent with each sign-in. A per-account backoff
   then applies only to attempts without a valid token for that email,
   recorded as HMAC(email, device id). An owner on a new device during an
   attack resets the password, which issues the token.
2. **An emailed sign-in link or code while the backoff is active.** The
   429 offers a link or code to the account's mailbox, which signs that
   client in or exempts it. It gives the same power as a password reset,
   with no new secret on the device, but adds a mail kind an attacker can
   cause to be sent (coalesced, as reset mail is) and a code entry in the
   Mac.
3. **A WAF rate rule at the load balancer plus the per-address limit
   only.** It never locks the owner out, and managed IP-reputation rules
   catch some proxy traffic, but a slow guesser with many addresses is not
   limited per account.

Recommended: option 1. It is the only one that both bounds guesses on one
account and keeps the owner's sign-in a single step on a known device. Its
cost is a server change (token issue and check, the backoff, and the HMAC
rows in `request_limits`, about the size of the withdrawn change), a Mac
change (store the token in the Keychain and send it on `POST /session`),
a contract field for the token, and tests on both sides. Option 3 can be
added at any time on its own.

## Alternatives considered

The withdrawn backoff without device binding, and a hard lock after N
failures. Both let anyone who knows the email keep its owner out.

## Consequences

Until the owner decides, sign-in stays limited per address only, as
before, and the risk stays open at Low.
