# Leverage accounts

This standalone Rails service hosts the verified Leverage identity directory at
`https://accounts.ageoflever.com`. PostgreSQL holds a stable UUID per person,
their normalized email address and bcrypt password digest, revocable session
digests, short-lived workspace grant digests, mail requests and rate counters.
The browser and the Mac sign in separately to the same account.

## Test locally

From the repository root, run the suite in its own Docker Compose project.
The database uses disposable storage on a private Docker network.

```sh
docker compose -p leverage-accounts-test -f accounts/compose.test.yaml run --build --rm test
docker compose -p leverage-accounts-test -f accounts/compose.test.yaml down
```

The command prepares the database, checks eager loading and runs the integration
and model tests. It exercises the email bodies with Rails' test delivery
transport and tests retry after a transport failure.

## Service configuration

Build the accounts Dockerfile with `accounts/` as its build context. Configure
the following values for the web process, mail worker and migration task using
the deployment's secret store.

| Setting | Purpose |
| --- | --- |
| `DATABASE_URL` | Dedicated PostgreSQL database URL. Use a protected connection and encrypted backups. |
| `SECRET_KEY_BASE` | Persistent random Rails signing/encryption secret shared by replicas. Rotation invalidates browser cookies and emailed links. |
| `ACCOUNTS_MAIL_TRANSPORT` | Set to `ses_v2` on ECS to use the mail worker task role and `AWS_REGION`. Defaults to SMTP. |
| `SMTP_ADDRESS`, `SMTP_PORT` | Submission server with verified STARTTLS. Port defaults to 587. |
| `SMTP_USERNAME`, `SMTP_PASSWORD` | SMTP submission credentials. |
| `ACCOUNTS_MAIL_FROM` | Authorized verification and recovery sender. Defaults to `accounts@ageoflever.com`. |
| `LEVERAGE_PUBLIC_DOWNLOAD_ENABLED` | The signed-in account page shows the release download only when set to exactly `true`. Defaults off. |

Run `bin/rails db:prepare` as a release task before starting the web process.
The default command starts Puma on port 3000. Run `bin/mail-worker` in a second
supervised process with the same image and configuration. It reads PostgreSQL
mail requests and account deletion confirmations, retries transient SMTP
failures with backoff and prunes expired
sessions, grants and rate counters. Monitor pending mail age, delivery errors
and both processes. A worker interruption immediately after SMTP acceptance
can deliver a duplicate email.

Terminate public HTTPS at a trusted proxy for `accounts.ageoflever.com`.
Forward the canonical host, the original HTTPS scheme and a trusted client IP.
Disable credential, request-body and query-string logging at the proxy.
The Rails health endpoint is `GET /up`. Verification and recovery links always
use the configured HTTPS host in production. Browser cookies are host-only,
Secure, HttpOnly and SameSite=Lax. The image includes a development mode that
writes emails to `tmp/mail` and builds links for `http://localhost:3100`.

Enable the signed-in Download action after the public release asset and the
requirements on Age of Lever are verified. Restart web replicas after changing
the setting. The fixed URL is the latest GitHub release's
`Leverage-macOS-arm64.dmg` asset. Unset the flag to hide it again.

## Account routes

Start browser signup at `/signup`, sign-in at `/session/new`, resend at
`/verification/new` and recovery at `/forgot-password`. After email verification
and sign-in, `/account` shows the signed-in email and provides sign-out.
Verification links require the original signup password. A mailbox owner who
did not choose that password can recover the account with a fresh email link.
A password change revokes every session and preserves the identity UUID.

`/account` also links to `/account_deletion/new`, which explains what is
deleted and what stays on the Mac. Deletion needs a signed-in session, the
current password and an explicit confirmation. It removes the account row,
and the database removes every browser and native session and every unused
workspace grant in the same transaction. A confirmation email goes to the
address, which is kept in `account_deletion_notices` only until that email
is delivered. Wrong passwords use the client's sign-in failure allowance.
The address can sign up again as a new account with a new UUID, which
cannot open a workspace bound to the deleted one. Encrypted database backups
keep the deleted row until they expire. A restore from a backup taken before
a deletion brings the account back, so repeat the deletion after any restore.

Native clients use `Content-Type: application/json` for JSON request bodies
and `Accept: application/json`. Supply credentials through the Authorization
header only. Errors have a string `error` field.

| Method and path | Request | Success |
| --- | --- | --- |
| `POST /registration` | `registration` with `email_address` and `password` | 202 with a neutral message |
| `POST /session` | `session` with `email_address` and `password` | 201 with `token` and `user` |
| `GET /session` | Native session bearer | 200 with `user` |
| `DELETE /session` | Native session bearer | 204 |
| `POST /workspace_grants` | Native session bearer | 201 with `grant` |
| `POST /workspace_grants/redeem` | One-time workspace grant as bearer | 200 with `user` |
| `POST /account_deletion` | Native session bearer; `account_deletion` with `password` and `confirmation` set to `delete` | 204 |

Account deletion answers 401 when the session has ended, 403 with
`Check your password.` for a wrong password and 422 without the confirmation.

The `user` object contains `id` (UUID), `email_address` and `email_verified`
(true). `GET /session` renews an active native session under the
[release requirements](../docs/first-public-release.md#one-leverage-account).
Browser reads preserve the original expiry. Store the native bearer in macOS
Keychain and use the one-time `lwg_` grant to exchange it for a local session.
Redemption must occur within 60 seconds while the originating native session
and its verified account are still active. Expired, revoked and replayed
credentials return 401.

Browser and native sign-in, and wrong account deletion passwords, share an
allowance of ten failed attempts per client IP address in 15 minutes. Registration, password reset and verification resend
each allow five requests per client IP address in 15 minutes. Rate-limited
requests return 429 with a Retry-After header. Mail requests for the same account,
purpose and link state coalesce within 15 minutes.
