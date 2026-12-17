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
transport and tests retry after a transport failure. Stripe is stubbed at the
HTTP layer with WebMock, and no test reaches a Stripe endpoint.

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
| `ACCOUNTS_PROFILE_IMAGES_BUCKET` | Private S3 bucket for admin profile images. Set on the production web task. |
| `STRIPE_SECRET_KEY` | Web and settlement worker. Stripe API key of one environment: a sandbox key (`sk_test_`, `rk_test_`) or, after go-live, a live key. A live key switches the service to live mode. |
| `STRIPE_WEBHOOK_SECRET` | Web process only. Signing secret of that environment's webhook endpoint (`whsec_`). |
| `STRIPE_PRICE_STARTER`, `STRIPE_PRICE_PLUS`, `STRIPE_PRICE_PRO` | Read only when the three plans are created, as the Price id of each: by the migration that creates the `plans` table on a database that existed before it, or, on a database with no plan, by `bin/rails accounts:seed_plans` (the release job `infra/accounts/run-job.sh migrate` runs it after `db:migrate`) or `db/seeds.rb` (which `bin/rails db:prepare` runs). Neither changes a database that has plans. Set all three, each to a different Price: the seed warns about one that is missing and refuses a Price given twice. After that, an admin sets each plan's Price on the admin page's Plans. Not secret. |
| `STRIPE_PORTAL_CONFIGURATION` | Optional customer portal configuration id. Stripe's default configuration is used without it. Each portal session reads it; one that lets customers change their email, or does not say, still opens, and the process logs one warning naming the setting. |
| `STRIPE_ACCOUNT_ID` | Web process only. The id (`acct_…`) of the Stripe account `STRIPE_SECRET_KEY` belongs to. When set, account deletion relies on a list of the Customer's subscriptions, and on Stripe's answer that it holds no Customer, only while `GET /v1/account` names this account (a match is kept ten minutes per process); another account or a failed read refuses the deletion, to be tried again. The key must be able to read its account: a secret key, or a restricted key with the Accounts Read permission. Otherwise every deletion of an account with a Stripe Customer refuses while this is set. Unset, a list is trusted and a missing Customer refuses. Not secret. |
| `BILLING_PURCHASE_ACCOUNTS` | Who may start a purchase (Checkout or a plan change from the app). Unset or empty: every account. `none`: no account. A comma-separated list of account UUIDs: only those. Any other value lets no account, with one log line at start. See [Purchase gate](#purchase-gate). |
| `HOSTING_ADMIN_URL` | Web and worker. The hosting admin API's function URL, `https://<id>.lambda-url.us-east-1.on.aws`. Without it, hosted apps are off. |
| `HOSTING_AWS_ACCOUNT_ID` | Web. The apps account whose roles call `/hosting/v1/`. Without it, no call is accepted. |
| `HOSTING_ROLE_NAME`, `HOSTING_ROUTER_ROLE_NAME` | Web. The hosting service's calling roles. Default `leverage-hosting` and `leverage-hosting-router`. |
| `HOSTING_APPS_DOMAIN` | Web. The apps domain; the gate sends visitors only to one label under it. |
| `HOSTING_ABUSE_ADDRESS` | Web. The abuse address shown on the gate's refusal page (FR-186). |
| `HOSTING_RENAMES_ENABLED` | Web and worker. `true`, exactly, shows Rename on an app's admin page (FR-206) and lets the worker send waiting renames; anything else, or unset, hides it, its pages answer 404 and the worker sends none. Unset by default. See [Renaming an app](#renaming-an-app) for the deploy order. |

Billing is off until the key and the signing secret are set, at least one
plan is offered, and every offered plan has a Stripe Price. The plans are
rows of the `plans` table, edited at `/admin/plans`, and `GET
/subscription/plans` lists them for the Mac without a credential.
The account routes keep working, `GET /subscription` answers from stored
state without the next payment's amount, and the other subscription calls
and the webhook answer 503.

The web and worker tasks sign their calls to the hosting admin API with
their task role's credentials (SigV4 for the service `lambda`), from the
ECS container credentials endpoint or, elsewhere, the standard
`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and `AWS_SESSION_TOKEN`.

Run `bin/rails db:prepare` as a release task before starting the web process; on the production stack the release task is `infra/accounts/run-job.sh migrate`, which runs `bin/rails db:migrate` and then `bin/rails accounts:seed_plans`.
The default command starts Puma on port 3000. Run `bin/mail-worker` in a second
supervised process with the same image and configuration. It reads PostgreSQL
mail requests, notices to former addresses and account deletion confirmations,
retries transient SMTP
failures with backoff and prunes expired
sessions, grants, gate codes and rate counters. It also delivers Lock,
Unlock and account deletion to the hosting service's admin API as account
states and teardown requests, written in the transaction of the change,
and retries each until the hosting service confirms it (FR-184, FR-185). With billing enabled, Stripe settlement runs on its own thread so a slow
refund leaves the mail and hosting queues available. Give the worker at
least two database connections if overriding the default pool of five.
Monitor pending mail age, delivery errors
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

### Renaming an app

An admin's Rename (FR-206) is recorded, then sent at once by the web task.
One rename of an app waits at a time: another is refused until it ends.
While the app is busy, the hosting service cannot answer or answers
`403 forbidden`, the worker sends it again, with its rename ID, under the
worker task's role. The worker sends nothing once the app has been renamed
since the rename was asked for, and gives a rename up after
`HostingRename::GIVE_UP_AFTER`, 24 hours. The app's admin page shows a
waiting rename and the last one's refusal, supersession or give-up. Once
a minute the worker logs `hosting_rename_oldest_seconds`, the age of the
oldest waiting rename; no alarm reads it.

Deploy in this order:

1. The hosting service release that lets the worker role read and rename
   an app (`docs/hosted-apps/hosting-api.md`, the roles table).
2. Then turn on, together, the hosting service's `RENAMES_ENABLED` and
   this service's `HOSTING_RENAMES_ENABLED`, on both the web and worker
   tasks. `infra/accounts/service.yaml` does not set it yet, so turning
   it on adds it to both task definitions.

With only this switch on, every rename is refused as `not_found`. A
hosting release that does not yet let the worker role read and rename an
app answers its retries `403 forbidden`; they wait, shown on the app's
page as unavailable or forbidden, until it does or the rename is given
up.

## Admin routes

A verified, unlocked admin signs in through the browser at `/session/new`
and opens `/admin`. Promote an existing account with `accounts:make_admin`
and `EMAIL` in the environment. The
[production runbook](../infra/accounts/README.md) covers the first admin
and profile image storage. Development and tests use disk storage.
Replacing an image, choosing Use default or deleting its account schedules
cleanup of the old image after commit. If storage fails, the account service
logs the error and keeps the unattached blob and object key for later cleanup.
The profile change or account deletion still succeeds.

| Method | Route | Use |
| --- | --- | --- |
| GET | `/admin`, `/admin/users` | List, search and page through hosted accounts. |
| GET, PATCH | `/admin/users/:id` | Read or save the profile. Saving a password ends the account’s sessions. |
| GET | `/admin/users/:id/edit` | Open the profile editor. |
| GET, PUT, DELETE | `/admin/users/:id/image` | Read, upload or remove the profile image. |
| GET, POST, PATCH | `/admin/users/:id/change_plan` | Open the review form, issue a quote with POST and confirm the subscription change with PATCH. |
| GET, PATCH | `/admin/users/:id/lock` | Review and confirm Lock. |
| PATCH | `/admin/users/:id/unlock` | Restore access. |
| GET | `/admin/users/:id/confirm_delete` | Open the email confirmation for Delete. |
| DELETE | `/admin/users/:id` | Delete after checking the typed email and billing. |
| GET, PATCH | `/admin/settings` | Read or save all Plan features settings (FR-190). |
| GET | `/admin/apps` | Find an app by its address. |
| GET | `/admin/apps/:app_id` | Read an app's owner and figures from the hosting service. |
| POST | `/admin/apps/:app_id/make_private` | Turn Share off and end every gate cookie. |
| GET, POST | `/admin/apps/:app_id/allow_share` | Review and confirm Allow share, which lets the owner share again after Make private. |
| GET, POST | `/admin/apps/:app_id/take_down` | Review and confirm Take down. |

An account's profile lists its apps. The apps pages, Make private, Allow
share, Take down and the gate's lookup call the hosting admin API with the
web task's role
([hosting-api.md](../docs/hosted-apps/hosting-api.md#account-service-calls)).
Each change and each admin open of an app is recorded before the call.

## Hosted apps routes

The hosting service calls these routes
([hosting-api.md](../docs/hosted-apps/hosting-api.md#calls-to-the-account-service)).
Each answers only a call whose `X-Leverage-Hosting-Identity` header is a
signed `sts:GetCallerIdentity` request for this exact call: the service
checks the audience, the call digest, the signed headers, a signed
random nonce and a five-minute freshness window, forwards the request
to `sts.us-east-1.amazonaws.com` and no other host, and accepts only the
route's role of the configured apps account. A header is good for one
call: its nonce is kept for the freshness window, and a second header with
the same nonce is refused.

| Method | Route | Role | Use |
| --- | --- | --- | --- |
| POST | `/hosting/v1/sessions/check` | `leverage-hosting` | Whether a token is a live hosting token, and for which account; neither extends nor records its session. |
| GET | `/hosting/v1/accounts/:account_id/live-apps-limit` | `leverage-hosting` | The account's Hosted apps count from its plan features: 0 when off, 2147483647 when unlimited (FR-196). |
| POST | `/hosting/v1/gate-codes/redeem` | `leverage-hosting-router` | Redeems a gate code once, for its host, within 30 seconds. |

`account_id` is the hosted account ID the hosting service names accounts
by: the account's user ID, a UUID in lower case.

`GET /hosting/gate?host=<host>&return=<path>` is the browser page the
router sends a visitor to. A signed-in owner of the app, or an admin, goes
back to `https://<host>/.leverage/gate` with a one-time code; anyone else
sees a refusal with the abuse address. A visitor who is not signed in
returns there after sign-in.

Every page uses `Referrer-Policy: same-origin`, so a browser posts its
forms with a verifiable Origin for Rails' CSRF check and sends no referrer
to other origins.

Hosted apps share the registrable domain, so a browser sends the session
cookie on a request an app's page starts (ADR 0030). Every route that can
change state is therefore one of four kinds, listed in
`test/integration/cross_site_request_test.rb`, which fails on a route it
does not list:

- a browser form or the admin page, on the session cookie, which needs
  Rails' authenticity token and a matching Origin;
- a Mac call, authenticated only by a native session's bearer token in the
  Authorization header, which a cross-site form cannot set; the cookie is
  never read, and a JSON body or a `_method` override with `.json` still
  needs the bearer;
- Stripe's webhook, on its signature;
- the hosting service's calls, on their signed AWS identity header.

The session cookie (`__Host-leverage_browser` in production) is host-only,
`Secure` in production, `HttpOnly` and `SameSite=Lax`. Lax does not stop a
same-site request, which is why the token and the Origin check apply.

A changed email stays verified. The mail worker delivers a notice to the
former address. When a Stripe Customer email update is pending, Retry on
the profile, save the profile again, or run `bin/rails accounts:sync_stripe_emails`
with the web task’s billing configuration. The change log keeps the acting
admin’s ID, the target ID when applicable, the field and the time.

## Account routes

Start browser signup at `/signup`, sign-in at `/session/new`, resend at
`/verification/new` and recovery at `/forgot-password`. After email verification
and sign-in, `/account` shows the signed-in email and provides sign-out.
Verification links require the original signup password. A mailbox owner who
did not choose that password can recover the account with a fresh email link.
A password change revokes every session and preserves the identity UUID.

Wrong passwords are limited to 10 in 15 minutes per client address, and to
10 in 15 minutes per account, counted across every address
([ADR 0050](../docs/adr/0050-limiting-sign-in-guesses-per-account.md)).
Only failures count. A successful sign-in or a completed password reset
gives the client a device token: an encrypted cookie in the browser, and
`device_token` in the reply for the Mac, which keeps it in the Keychain.
An attempt with a valid device token for the account it names is limited
per address only. A token lasts 180 days, each sign-in issues a fresh one,
and a password reset ends every earlier one. While the account's limit is
in force, a client without a token waits for the window to end or resets
the password; a completed reset also ends the account's window.

`/account` also links to `/account_deletion/new`, which explains what is
deleted and what stays on the Mac. Deletion needs a signed-in session, the
current password and an explicit confirmation. It removes the account row,
and the database removes every browser and native session and every unused
workspace grant in the same transaction. A confirmation email goes to the
address, which is kept in `account_deletion_notices` only until that email
is delivered. Wrong passwords use the sign-in failure allowances, the
client address's and, without the account's device token, the account's.
The address can sign up again as a new account with a new UUID, which
cannot open a workspace bound to the deleted one.

An admin can delete their own account here when another verified, unlocked
admin remains. On the admin page, Delete always requires another account
as its target.

While Stripe would still bill any subscription of the account (it has not
ended, and a payment is due or another period follows), deletion is refused
and nothing changes; the owner cancels the subscription first. An
`incomplete` subscription counts as billed: its first invoice can still be
paid for about 23 hours, and then it bills; Stripe ends it as
`incomplete_expired` otherwise. When the only billed subscription the
service records is `incomplete`, the refusal keeps its code but its message
says that a first payment is pending and that Stripe ends the subscription
in about a day if it stays unpaid. A subscription set to end with its current
period does not stop deletion, and the rest of that paid period is lost.
The service records one subscription per Stripe environment, the newest
that has not ended, so a deletion of an account with a Stripe Customer in
the service's environment, the admin Delete included, lists every
subscription of that Customer in Stripe (`status: all`, every page) before
it goes on, holding no lock, and judges each one by that rule. A list that
fails refuses the deletion, to be tried again. While `STRIPE_ACCOUNT_ID` is
set, a list is relied on, empty or not, only after `GET /v1/account` names
that account for the key in use: another account, or a failed read (a 403
for a restricted key without Accounts Read included), refuses the deletion
to be tried again. A match is kept in the process for ten minutes for that
key; a mismatch or a failure is read again next time. Unset, a list is
trusted and the account is not read. A service that is not on live keys
cannot list a live Customer, so an account with a live Customer binding
waits for live keys, as for a live Checkout (below). Otherwise deletion also removes the account's billing rows (its
Stripe Customer binding, its subscription state and any Checkout attempt)
in the same transaction. An open Checkout Session is expired in Stripe
first, so a late payment cannot start an unlinked subscription.

A completed Checkout attempt names the subscription its session started
(`checkout_attempts.stripe_subscription_id`). One that names none (a
release before pull request #206 could leave one, and an attempt completed
before the column was added has none) has its session read first, and its
subscription is recorded and named on the attempt; until Stripe names it,
deletion is refused to be tried again. A subscription row does not stand in
for the attempt. If Stripe twice answers that it holds no such session (a
404 with `resource_missing`: sandbox test data deleted, or a key of another
Stripe account), the Customer's subscriptions are listed instead and any
that has not ended is recorded. While Stripe would still bill one of them,
deletion is refused and the attempt stays as it is, to be read again;
otherwise the attempt becomes `missing`, which deletion no longer reads.
An open attempt whose session Stripe twice answers that way, which can
then be neither expired nor read, is set aside the same way, but becomes
`expired`, so the app is never told it was paid; Stripe is not asked to
expire it. A
completed attempt whose owner has no Stripe Customer binding refuses the
deletion to be tried again: bindings go only with their account, so the
database needs looking into. If Stripe holds no such Customer (a 400 with
`resource_missing` for the `customer` parameter), it lists none; that answer
counts only while the key's account is the one `STRIPE_ACCOUNT_ID` names,
else deletion is refused to be tried again. Deletion cancels nothing. Those
reads, the account read and the expiry are deletion's only Stripe calls: the Stripe Customer, its payment records
and receipts stay in Stripe under Stripe's retention, no longer linked to
any account here. Opening the billing portal from a refused deletion
(below) makes one portal session, as the app's `POST /subscription/portal`
does. Encrypted database backups
keep the deleted row until they expire. A restore from a backup taken before
a deletion brings the account back, so repeat the deletion after any restore.

Native clients use `Content-Type: application/json` for JSON request bodies
and `Accept: application/json`. Supply credentials through the Authorization
header only. Errors have a string `error` field.

| Method and path | Request | Success |
| --- | --- | --- |
| `POST /registration` | `registration` with `email_address` and `password` | 202 with a neutral message |
| `POST /session` | `session` with `email_address`, `password` and, when the Mac holds one, `device_token` | 201 with `token`, `user` and `device_token` |
| `GET /session` | Native session bearer | 200 with `user` |
| `DELETE /session` | Native session bearer | 204 |
| `POST /workspace_grants` | Native session bearer | 201 with `grant` |
| `POST /workspace_grants/redeem` | One-time workspace grant as bearer | 200 with `user` |
| `POST /hosting_tokens` | Native session bearer | 201 with `token`, `audience` and `expires_at` |
| `POST /account_deletion` | Native session bearer; `account_deletion` with `password`, `confirmation` set to `delete` and, when the Mac holds one, `device_token` | 204 |
| `POST /password_reset/complete` | `password_reset` with `token` and `password` | 200 with `message` and `device_token` |

Account deletion answers 401 when the session has ended, 403 with
`Check your password.` for a wrong password, and 422 without the
confirmation. The last verified, unlocked admin receives 403 with code
`last_admin`. The service returns 409 with code `subscription_running`
while Stripe would still bill the subscription, or 503 with code
`billing_unavailable` and a Retry-After header when an open Checkout Session
could not be expired in Stripe, or when a live service keeps a sandbox
Checkout that may still be paid. These refusals preserve the account. Only
a wrong password uses the failure allowances. The browser form shows the
same refusals.

The `subscription_running` message also says where to cancel a
subscription Stripe bills that the app's Subscription page does not show:
the app's Cancel subscription, like the admin's End at period end, acts
on the one subscription the service records. In the browser, the refusal
is shown on the deletion page with Open Stripe's billing portal, a form
that posts to `POST /account_deletion/portal` with the browser session.
That opens a customer portal session at its front page, with no flow,
through the same code as `POST /subscription/portal` (the configuration
`STRIPE_PORTAL_CONFIGURATION` names, and the return page), and answers a
page that opens the portal, since the pages' `form-action 'self'` would
refuse a redirect of the form to Stripe. It cancels nothing. Native
calls to it answer 406; the JSON refusal carries the message only.

The `user` object contains `id` (UUID), `email_address` and `email_verified`
(true). `GET /session` renews an active native session under the
[release requirements](../docs/first-public-release.md#one-leverage-account).
Browser reads preserve the original expiry. Store the native bearer in macOS
Keychain and use the one-time `lwg_` grant to exchange it for a local session.
Redemption must occur within 60 seconds while the originating native session
and its verified account are still active. Expired, revoked and replayed
credentials return 401.

`POST /hosting_tokens` mints a hosting token, the only credential the Mac
sends the hosting service
([hosting-api.md](../docs/hosted-apps/hosting-api.md#mac-calls)). It is
an `lht2.` token, signed with an ECDSA P-256 key so that the hosting
service can check it with the public key alone, for the audience
`leverage-hosting`. It expires 15 minutes after it is minted and checks
only while its native session is live. A locked or unverified account
still gets one. The key is `HOSTING_TOKEN_SIGNING_KEY` with its ID in
`HOSTING_TOKEN_KEY_ID`, and `HOSTING_TOKEN_PREVIOUS_KEYS` names the last
key during a rotation
([infra/accounts](../infra/accounts/README.md#hosting-tokens)). Without a
usable key in production the route answers 503 and no token checks;
development and test make a key per process.

## Mac interaction analytics

Older Mac builds that support
[FR-225](../docs/PRD.md#optional-mac-interaction-analytics) use
`POST /mac/interactions` with a verified native bearer and an
`application/json` body shaped as `{"events":[...]}`. The endpoint accepts
up to 100 events and 128 KiB per request. Each account can try 360 requests
in 15 minutes across its Macs. A successful upload or retry returns 204.
Invalid batches return 400, oversized batches return 413, and throttled
requests return 429 with `Retry-After`. These account-linked events expire
after 14 days and are removed when the account is deleted. Newer builds
send separate, pseudonymous recordings to
[hosted MacInteractionKit](../docs/adr/0055-hosted-macinteractionkit.md).

Run the aggregate report inside an accounts container with its database
connection configured.

```sh
bin/rails mac_interactions:summary
```

The command reads the retained 14-day window by time of receipt and writes
JSON counts and active milliseconds grouped by section, event kind and
control to stdout. Active time uses `activeMS` with `keyWindowMS` as a
fallback. The report does not include account or recording identifiers,
raw geometry, or catalog and control inventories.

An operator with accounts database access can export one recording for
the offline trace viewer. Supply its UUID to write SDK events in sequence
order as NDJSON. The command uses the same retention window and refuses
a UUID shared by multiple accounts. A full export also refuses recordings
over 10,000 events. The export includes the opaque recording UUID and
excludes account identifiers.

```sh
bin/rails 'mac_interactions:trace[<recording-uuid>]' > recording.ndjson
```

To export in pages, supply a positive starting sequence. Each page contains
up to 10,000 events starting at or after that sequence. Use the last emitted
sequence plus one for the next page.

```sh
bin/rails 'mac_interactions:trace[<recording-uuid>,1]' > recording-page.ndjson
```

## Subscription routes

The subscription service of ADR 0023
lives in this application, in tables of its own: the Stripe Customer bound to
each account, the last subscription snapshot read from Stripe, Checkout
attempts and handled Stripe event ids. It stores no card number or security
code, only the payment method summary of FR-016. Account-specific calls
require a native session bearer of a verified, enabled account.

| Method and path | Request | Success |
| --- | --- | --- |
| `GET /subscription/plans` | None | 200 with the ordered catalog, feature list and No subscription settings |
| `GET /subscription` | Native session bearer | 200 with `subscription` |
| `POST /subscription/checkout` | `plan`: an offered catalog key | 201 with `checkout` (`id`, `url`, `plan`, `expires_at`); `id` is the Checkout attempt's public id, the same one when the open Checkout is reopened, and `null` for an attempt an earlier release opened whose session carries none |
| `GET /subscription/checkout` | `attempt`: the public `id` the Checkout answer gave; or `plan` and `expires_at` as that answer gave them | 200 with `checkout` (`id`, `plan`, `expires_at`, which may be `null`, and `status`: `open`, `complete` or `expired`), or `null` when the account has no such Checkout, the plan and expiry match more than one, or the remote session no longer carries the attempt’s public id; the read changes nothing |
| `DELETE /subscription/checkout` | Native session bearer | 204; the open Checkout Session is expired |
| `DELETE /subscription/checkout/:attempt` | The public `id` the Checkout answer gave | 200 with `checkout` as the read answers it, `status` `expired` or, when a payment won the race, `complete`; Stripe may report completion before the subscription snapshot is verified; that attempt's session is expired only while it is open and the session Stripe holds carries the same id, and nothing else is ended. 404 when the account has no such attempt, or its session does not carry the id |
| `POST /subscription/portal` | Optional `flow`: `payment_method_update`, `subscription_update` or `subscription_cancel` | 201 with `portal` (`url`), 409 `portal_unavailable_during_grant` when the active classic grant requires safer portal settings, or 422 `portal_flow_unavailable` when Stripe refuses a `subscription_update` or `subscription_cancel` flow with a 400 whose code is not `resource_missing` and that names no parameter or one under `flow_data`, as when the portal configuration has the flow off. Every other Stripe error answers 502, including a missing Customer or configuration, a 400 at another parameter, any error of the configuration read, a refusal with no flow or at `payment_method_update`, and Stripe not being reached |
| `GET /subscription/receipts` | Native session bearer | 200 with `receipts` |
| `POST /subscription/review` | Native bearer, operation and optional offered plan | 200 with the quoted price, effective date, proration, `charged_now` and review token |
| `POST /subscription/confirm` | Native bearer and review token | 200 with the refreshed subscription, 402 when an upgrade's charge did not go through, or 409 if the reviewed terms changed |
| `POST /subscription/plan` | `plan`: an offered catalog key | 200 with `subscription`, on the new plan, or 402 when an upgrade's charge did not go through |
| `POST /subscription/cancel` | Native session bearer | 200 with `subscription`, set to end with its paid period, or 409 `upgrade_pending` while an unpaid upgrade is pending |
| `POST /stripe/webhook` | Stripe's signed event | 200 |
| `GET /subscription/return` | None | The page Stripe sends the browser back to |

An attempt's public id (`checkout_attempts.public_id`) is the id of the
Checkout request it was made from, which the Stripe session carries in its
metadata as `leverage_checkout_request`. It is unguessable, and a restored
database that gives a later attempt an earlier row id gives it another
public id, so a Mac still waiting on the earlier attempt cannot end the
later one. A row an earlier release wrote has none until Checkout reopens
it and takes the one its session carries.

The Mac's "Finish paying in your browser" sheet asks
`GET /subscription/checkout` on each poll about the Checkout it opened,
named by its attempt `id`, and its Cancel is
`DELETE /subscription/checkout/:attempt`. So a sheet whose Checkout a newer
one replaced reads `expired`, and its Cancel leaves the newer Checkout
open. The service answers from its Checkout attempt row; a row still open
past its expiry by the service's clock, or with no expiry, is read from
Stripe, and the webhook or the next Checkout call records the result. The
sheet closes on its own only when the answer is `expired` and the
subscription has no plan; on `null` it keeps waiting for the payment or the
owner's Cancel. Cancel closes the sheet on `expired`; on `complete` the
sheet waits for the plan and offers Done; a 404, as from a service without
the route, keeps the sheet with Try again, and the app never falls back to
the unscoped `DELETE`. When Checkout answers no `id`, as a service before
this route did, the app names the Checkout by `plan` and `expires_at` for
the read, and its Cancel sends nothing and is not confirmed: the sheet ends
when the Checkout expires. The Mac build before these calls polls only
`GET /subscription` and cancels with the unscoped `DELETE`.

Each catalog entry carries its stable key, name, monthly amount and currency,
feature lines, included lines, support and offered state. Divide
`amount_cents` by `minor_units_per_major` to obtain the monthly amount in
major currency units: 1 for the currencies in `Plan::ZERO_DECIMAL`
(including UGX), otherwise 100. Stripe's API carries UGX in hundredths
(`Plan::STRIPE_HUNDREDTHS`), so a plan that takes its amount from a Stripe
Price stores it divided by 100: a 5,000 UGX Price (`unit_amount` 500000) is
stored as 5000. Subscription prices, receipts, `next_payment`, `payment_due`,
change quotes, and settlement amounts stay in Stripe's units. The Mac and
admin pages scale them by Stripe's units for their currency and use the
recurring interval from the actual Stripe Price. The list includes retired
plans so a subscriber can still see their plan. Administrators manage the
catalog under [Plans](../docs/admin/plan-catalog.md).

No stored amount is rewritten by an upgrade or a rollback, so every release
shows the same price for the same row. Saving a plan on the admin page
reads its Price from Stripe again, even when the Price is unchanged, and
writes the Price, its currency and its amount together under the admin
lock. A UGX plan that took its amount from a Price before this conversion
still holds Stripe's `unit_amount` and reads 100 times too high until an
operator opens it on the admin page and saves it, which stores the amount
in whole shillings. A Price that no longer has a fixed amount leaves the
stored amount as it is.

`subscription` has the shape the Mac's `SubscriptionState` decodes, with
dates in ISO 8601 UTC whole seconds:

- `{"status": "none"}`;
- `{"status": "active", "plan": "plus", "renews_on": "…", "next_payment":
  {"amount_cents", "currency"}}`, where `next_payment` is the `amount_due`
  of Stripe's preview of the next invoice, with tax, proration and credit,
  and is left out when Stripe cannot answer;
- `{"status": "cancelled", "plan": "plus", "ends_on": "…"}`, when the
  subscription is set to end;
- `{"status": "payment_due", "payment_due": {"plan", "invoice_id",
  "amount_cents", "currency", "declined_on", "pay_by", "period_ends_on"}}`,
  where `invoice_id` is the failed invoice's Stripe id, as `receipts` names
  a paid one: it stays the same through every failure of that invoice,
  also when an earlier first failure revises `declined_on`, and another
  failed invoice has its own, so that a client can tell two failed
  payments apart by it; `amount_cents` is the failed invoice's amount in the minor unit of its
  `currency`, as Stripe reports it, `currency` is the failed invoice's
  (left out for a payment recorded without one), `declined_on` is the
  first failed attempt, `pay_by` is 14 days later, and `period_ends_on` is
  the end of the paid period, the day a cancellation would take effect.

A state other than none also has `payment_method` when Stripe reports one:
`kind` (`card`, `apple_pay`, `link` or another Stripe type) and, for a card,
`brand`, `last4`, `exp_month` and `exp_year`.

The receipts response can also include `settlements`, each with its
revocation date, amount, currency, adjustment, destination and status.
It is available after the subscription ends.

`receipts` lists the Stripe Customer's last 24 paid invoices, newest first,
each with `id`, `paid_on`, `amount_cents`, `currency`, `plan` (null when
its price is not a plan's), `url` (Stripe's hosted invoice page) and
`pdf_url`. It is empty before a Customer is bound, and nothing of it is
stored.

`POST /subscription/plan` and a confirmed customer's change or switch
charge an upgrade, to a Price with a higher unit amount, when it is made
([ADR 0053](../docs/adr/0053-upgrades-are-paid-when-made.md)):
`proration_behavior=always_invoice` with
`payment_behavior=pending_if_incomplete`, so Stripe invoices the prorated
difference at once and moves the subscription to the new Price only when
that invoice is paid. A review's `charged_now` says so, and its
`adjustment_cents` is then the amount charged now. A downgrade, and an
admin's change, use `proration_behavior=create_prorations`, so the
difference is on the next invoice. When the upgrade's charge is declined
or needs the bank's confirmation, the plan is unchanged and the call
answers 402 with `code` `upgrade_payment_failed` or
`upgrade_needs_authentication` and `invoice_url`, the invoice's Stripe
page, or null. Stripe keeps the upgrade as a pending update for about 23
hours; while it waits, `invoice.payment_failed` for that invoice records
no payment due, and Change plan, Cancel, reviews and account deletion are
refused. Choosing the plan
already in Stripe writes nothing. It answers 409
without a subscription that has not ended, or once one is set to end.
`POST /subscription/cancel` sets `cancel_at_period_end`, with no Stripe page
to confirm; a subscription already set to end is left as it is, and 409
means there is no subscription that has not ended or an upgrade is waiting
for payment (`upgrade_pending`). Both answer the state
after Stripe's reply.

Checkout is refused with 409 while a subscription has not ended. Choosing the
same plan again returns the open session, and another plan expires it first.
Every write to Stripe carries an idempotency key: the Customer's is derived
from the account, a Checkout Session's from its Checkout request, its
expiry's from the attempt row, a plan change's and a
cancellation's from the subscription row and the moment it last changed,
a reviewed change's from its review row (`subscription-review-<id>`),
and each portal session has its own. A review that is confirmed again or
replaced after Stripe's answer was lost is kept, marked consumed, so the
signed event that carries its key still names the admin or customer who
confirmed it, whether it arrives before or after. The webhook verifies the signature with a 300-second tolerance,
refuses the other Stripe environment, records the event id before handling
it, and settles to the Customer, subscription and invoice it fetches from
Stripe. What it writes, and under which lock, is in
[Checkout and subscription state](#checkout-and-subscription-state).
It handles `checkout.session.completed` and `.expired`,
`customer.subscription.created`, `.updated` and `.deleted`, `invoice.paid`,
`invoice.payment_failed` and `customer.updated`. The account's email is
the Customer's: a `customer.updated` event of a bound Customer whose email
differs from the account's sets the account's back on the Customer, keyed
by the event and the address. The account's email never changes from
Stripe. The mail worker prunes
event ids, and reviews, after 30 days. A Stripe failure answers 502 to the app and 503 to
Stripe, which delivers the event again.

### Checkout and subscription state

Stripe holds the truth; the service's rows are what it last learned. Every
write of a billing row is made in a transaction that holds the owner's
account row lock (`SELECT … FOR UPDATE` on `users`), taken before any
billing row's lock. The tests are `test/models/billing_race_test.rb`,
`test/models/billing_rollback_test.rb` and
`test/integration/subscriptions_test.rb`.

A Checkout is a row of `checkout_requests`, and then a row of
`checkout_attempts`:

| State | Rows | In Stripe | Written when |
| --- | --- | --- | --- |
| Requested | A request: the exact parameters of the session, which are the Stripe Customer, the plan and its Price, the account's id and the return page. Its id is in the idempotency key `checkout-request-<id>` and in the session's `metadata.leverage_checkout_request`. | No session, or one whose URL nobody has. | A Checkout call finds no subscription that has not ended, no open attempt and no request. The step commits before Stripe is asked. |
| Open | An attempt with the session's id and its Price, `open`. The request is removed in the same transaction. | An open session. | A plan choice or Cancel sends the request and learns its session: Stripe's answer, its answer to the same key again, or, after any other answer or none, its list of the Customer's sessions. The deletion's close learns it from the list alone. |
| Complete | The attempt, `complete`, naming its subscription. | A paid session. | A read of the session says so: a Checkout call, deletion's close, the state read, or `checkout.session.completed`. The subscription is written first. An account deletion reads the session of a completed attempt that names no subscription again before it goes on. |
| Expired | The attempt, `expired`. | An expired session, or none under this key. | The service's expire call succeeded, with the key `checkout-attempt-<id>-expire`, or a read says so; or an account deletion read an open attempt, Stripe twice answered `resource_missing` for its session, and none of the Customer's subscriptions would still be billed. |
| Missing | The attempt, `missing`. The Mac is told `complete`. | None under this key. | An account deletion read a completed attempt that names no subscription, Stripe twice answered `resource_missing` for its session, and none of the Customer's subscriptions would still be billed. Those that have not ended are recorded first. |
| Retired | None. | No session, or one whose URL nobody has. | Stripe's list of the Customer's sessions has none of this request, and one of: Stripe answered the request's key with a refusal (a 400 or 404) or a failure of its own (500 and above); the plan has moved to another Price, so the request is not sent; or an account deletion finds it five minutes after it was made or last claimed. |

- A Checkout call (`POST` and `DELETE /subscription/checkout`, and the
  close before an account deletion) runs as steps. Each step reads the
  rows, acts once and commits, and the next step starts from what is
  committed. `POST` and `DELETE` hold the account's row lock through a
  step, its calls to Stripe included. The deletion's close holds no lock
  while Stripe answers and takes it for each write.
- The request is the only thing that must be durable before a call to
  Stripe, and it is: it is committed in a step of its own. When Stripe's
  answer is lost or is a failure, the call reads Stripe's list of the
  Customer's sessions and records the request's session if it is there,
  since Stripe may go on answering a key with the failure it first gave.
  When the list cannot be read, when Stripe gave no answer at all, or
  when the worker exits before the answer is recorded, the request
  stays, and the next plan choice or Cancel sends it again, the same
  parameters with the same key. Stripe then answers the session it
  created, or, having created none, creates the first. The Customer is
  created in the step that makes the request, under a key derived from
  the account.
- A call that finds a request of an earlier call claims it before
  sending it: a step of its own sets the request's `updated_at` and
  commits. So `updated_at` is never older than the start of any create
  Stripe may still be working on, also when the sending worker exits.
- A request is retired, which removes its row, only after Stripe's list
  shows no session of it, and then only if Stripe answered its key with
  a refusal or a failure of its own, or its Price is no longer the
  plan's. Stripe keeps such an answer for the key, so the key can give
  no session any more, and a request left pending on it would stop every
  plan choice, Cancel and account deletion. The call that retires a
  request of an earlier call goes on in the same step: a plan choice
  makes a new request with a new key. No answer, a key Stripe says is
  still in use (409), a rate limit and a rejected API key retire
  nothing.
- The session's URL is answered only once the attempt is committed, so no
  one can pay a session that is still only requested.
- The app sends the plan's key and no price, so the service cannot know
  which price the owner last saw in the app. Stripe's Checkout page is
  where the owner sees the price they pay, and the service keeps that
  page at the plan's Price now. A request made at a Price the plan has
  left is therefore never sent to open a session: a session Stripe lists
  for it is recorded and expired, with none listed the request is
  removed, and the same call makes a new request at the plan's Price
  now. Cancel still sends such a request as it was, to learn its session
  and expire it.
- Choosing a plan answers the open session's page only if the session
  is for that plan at the plan's Price now. The attempt holds the Price
  it was opened at; for a row the previous release wrote, which has
  none, the Price is read from the session's line items and kept. A
  session at a Price the plan has left is expired like one of another
  plan, and the call opens a new one.
- The state read (`GET /subscription`) asks Stripe again when a webhook
  may have been missed: the owner has an open attempt or a request, a
  completed attempt that names no subscription, or a payment due. It
  reads those attempts' sessions, lists the Customer's subscriptions and
  reads the failed invoice, and writes through the webhook's own sync,
  which records a completion and clears a payment due once the invoice
  is paid, void or uncollectible (`Billing::Reread`). It claims
  `stripe_customers.stripe_reread_at` with one `UPDATE` first, so each
  owner is read at most once every 30 seconds across web processes, and
  holds no lock while Stripe answers. A Stripe failure is logged and the
  read answers what is stored; Stripe's delivery of the event again stays
  the backstop.
- Complete and expired are final in Stripe and exclude each other, so an
  attempt's writes need no counter: each follows a read or a write of
  Stripe that cannot be undone.
- An open attempt is handled before a request. The two exist together
  only after a rollback to the release before requests and a return from
  it; the previous release reads no request.
- Two calls of one owner for different plans do not take turns undoing
  each other. A call's first step replaces what it finds, as the owner's
  newest choice. Each later step replaces only what the step before left
  it: the request it made, or the attempt it recorded from an earlier
  call's request. If it finds any other open session that is not its own
  choice, or any other request, the later choice stands, and the call
  answers 503 with `Retry-After`, as does a call that used eight steps.
  What it wrote is committed and true, and the app's next call goes on
  from it.
- Cancel takes two steps. The first expires the open session and claims
  the request it finds. The second sends that request and expires its
  session, and touches nothing else: a Checkout another call opened in
  between is the owner's later choice and stays open.
- The deletion's close asks Stripe to create nothing. It expires the
  open session. For a request, it reads Stripe's list: a session of the
  request is recorded as the open attempt, which is committed before the
  session is expired, so a failed expiry or a worker that exits leaves
  the row for the next deletion. With none listed, the request is
  removed once five minutes have passed since it was made or last
  claimed, longer than a create can run, and is kept until then.
- An account is not deleted while it has an open attempt or a request,
  in the service's Stripe environment or in live mode: the deletion
  answers `billing_unavailable`, which the owner can try again. A live
  service cannot expire a sandbox session, so a sandbox attempt or
  request also stops the deletion while its session may still be paid:
  until the attempt's expiry (24 hours after the row for one without it,
  a defensive fallback), or 24 hours and five minutes after the request
  was made or last claimed. The rows are kept until then, and the
  deletion answers `billing_unavailable` with a message and a
  Retry-After that say so. A sandbox payment moves no money, and in live
  mode a sandbox subscription does not count (ADR 0023), so the wait
  keeps those rows only so that a go-live rolled back to the sandbox key
  within that day can still expire the session; the Mac shows its
  general "try again" message for it. The wait ends in about a day.
- The opposite case is refused on purpose: a service on sandbox keys (or
  with no key) cannot expire an owner's live open attempt or request, and
  a live session can take real money. Nor can it list a live Customer's
  subscriptions, so any live Customer binding waits the same way. The deletion answers `503` with
  `billing_unavailable`, a Retry-After of an hour and a message that says
  Leverage is waiting for the service to be back on live keys, not
  "try again in a few minutes". It waits as long as the service is on
  sandbox keys.
- `bin/rails accounts:close_checkout_requests` closes every request as a
  deletion does, with its owner's open session, and fails while one is
  left. When one owner's close fails (Stripe still bills a subscription,
  a Checkout answer does not match, or Stripe returns an error), it logs
  that without the account, closes the other owners' requests, and fails
  at the end. When every failure was Stripe refusing the key
  (authentication or permission), the failure says the key was refused
  and must be checked, not to run it again in five minutes. It is run before a release that
  reads no request is started
  ([Releases that change billing writes](../infra/accounts/README.md#releases-that-change-billing-writes)).

The subscription snapshot is one row of `subscriptions` per owner and
Stripe environment:

- Every writer holds the account's row lock: `Sync.apply!` for a webhook
  event, a completed Checkout, and a plan change or cancellation from the
  app or the admin page, and `Sync.invoice!` for a payment that is due.
- A webhook delivery and the deletion's close read Stripe with no lock.
  Before the read they note the row's `sync_version` and `updated_at`.
  Under the lock they write only if both are unchanged, and add one to
  `sync_version` even when the write changes nothing. Otherwise they read
  Stripe again. A webhook's transaction keeps the lock it took for the
  refused write, so its second read is written. The deletion's close
  takes the lock anew each time: after three reads that were each
  overtaken, the deletion answers `billing_unavailable`.
- A Checkout call, a plan change and a cancellation hold the lock from
  before their read of Stripe to their write, so nothing is written in
  between.
- An invoice event reads the invoice again under the lock and acts on
  that read, so a failure read before a payment another event recorded
  never marks the payment due.
- Nothing has to be durable before a write to Stripe here. A plan change
  or cancellation that Stripe applied and the service did not record,
  because the worker exited, is recorded by the `customer.subscription.updated`
  event Stripe sends for it, and the app's retry repeats the same key.
  A webhook records its event id in the transaction that handles it, so
  a worker that exits leaves the event for Stripe's next delivery.
- The release before `sync_version` writes whatever it read, without
  looking. Its tasks must not run beside this release's: see
  [Releases that change billing writes](../infra/accounts/README.md#releases-that-change-billing-writes).

Without its Stripe secret key the service reads as the sandbox. For an
owner with a live Stripe Customer, `GET /subscription` then answers 503
instead of `none`, which the app takes as a read that failed and keeps
what it has. The key alone decides this: without only the webhook
signing secret, the read answers the stored subscription.

### Purchase gate

`BILLING_PURCHASE_ACCOUNTS` decides who may start a purchase: open or reopen
a Checkout with `POST /subscription/checkout`, or change the plan with
`POST /subscription/plan`, including the request that names the plan already
held. Unset or empty, every account may. `none` refuses every account. A
comma-separated list of account UUIDs, spaces around the commas allowed,
admits only those accounts. Any other value, an empty item or a malformed
UUID included, refuses every account, and the service logs one line naming
the problem, never the value, when it starts. A refused request answers 503
with `{"error": "Subscriptions are not available right now.", "code":
"purchases_paused"}`; the current Mac app reads a 503 from the service as
"Subscriptions aren't available yet. Everything in Leverage keeps working
without one." The gate is checked after billing itself, so with billing off
the answer stays the plain 503 of billing off.

The gate never stops `GET /subscription/plans`, `GET /subscription`,
`GET /subscription/receipts`, `POST /subscription/portal`,
`POST /subscription/cancel`, `GET /subscription/checkout`,
`DELETE /subscription/checkout`, `DELETE /subscription/checkout/:attempt`,
the webhook,
or the admin page, whose plan change is an operator action and is not
gated. The customer portal is Stripe's page: if its configuration allows
switching Prices, a subscriber can change plans there whatever the gate
says.

Browser and native sign-in, and wrong account deletion passwords, share an
allowance of ten failed attempts per client IP address in 15 minutes. Registration, password reset and verification resend
each allow five requests per client IP address in 15 minutes. Rate-limited
requests return 429 with a Retry-After header. Mail requests for the same account,
purpose and link state coalesce within 15 minutes.
