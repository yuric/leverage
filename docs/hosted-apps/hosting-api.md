# The hosting service's HTTP API

This document is the exact HTTP interface of the hosting service of
[Hosted apps](PRD.md): the calls the Mac helper makes with a hosting token
minted from the owner's hosted session, the admin API the account service
calls with its AWS roles, the calls the hosting service makes to the
account service, and the events the hosting service sends an app.

It implements the requirements HA-8, HA-9, HA-12 to HA-14, HA-17 to HA-19
and HA-23 to HA-26 and HA-28 of the [Hosted apps PRD](PRD.md#requirements) and
FR-177, FR-178, FR-182 to FR-185 and FR-187 of the
[main PRD](../PRD.md#hosted-apps), with the design of
[ADR 0030](../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md).
The hosting service's code is `hosting/`; its tests hold this document's
examples. A change to a request, a response, an error code or an
idempotency rule here is a change to the interface, made in the same pull
request as the code on both sides.

## Conventions

- **Bodies.** Requests and responses are JSON, UTF-8, sent with
  `Content-Type: application/json`. A request body is at most 16 KiB. An
  unknown field in a request is refused `invalid_request`, so a typo never
  passes silently. Responses may gain fields; a client ignores fields it
  does not know.
- **Identifiers.** `workspace_id`, `task_id` and `action_id` are the
  contract's UUIDs, written in lower case. `account_id` is the hosted
  account ID: the account service's user ID, a UUID written in lower case,
  the same ID a workspace is bound to (`hosted_account_id`). Any other
  shape is refused `invalid_request`. The hosting service's own IDs are
  opaque strings:
  - `app_id`: 12 characters of `[a-z2-7]`, which name the app's function
    (`app-<app_id>`), database and login (`app_<app_id>`) and image
    repository (`apps/<app_id>`); it says nothing about the owner;
  - `grant_id`: `grant_` and 26 characters of `[a-z2-7]`;
  - `deploy_id`: `deploy_` and 26 characters of `[a-z2-7]`.
- **Digests.** `image_digest` is the SHA-256 digest of the image's
  manifest as the registry stores it, in 64 lower-case hex characters
  without the `sha256:` prefix, as in the contract's `DeployReceipt`. It is
  the digest `docker push` prints and buildx reports as
  `containerimage.digest`, not the local image ID. The image must be a
  single-platform `linux/arm64` image manifest (Docker v2 schema 2 or OCI),
  not an index: build it with `--platform linux/arm64 --provenance=false
  --sbom=false`, so that the digest the owner approves is the digest the
  registry and Lambda see.
- **Times.** RFC 3339 in UTC with milliseconds and `Z`, such as
  `2026-12-01T10:15:30.250Z`, from the hosting service's clock.
- **Caching.** Every response carries `Cache-Control: no-store`.
- **Errors.** Every error answers with the API's transport error shape,
  `{"error": {"code": "<code>", "message": "<plain words>"}}`, and the
  status [Error codes](#error-codes) gives. A client acts on the code; the
  message is for logs and may change.

## Hosts

| Host | Who calls it | Authentication |
| --- | --- | --- |
| Control API, `https://<control host>` | The Mac helper | A hosting token minted from the owner's hosted session, [Mac calls](#mac-calls) |
| Admin API, the admin function URL `https://<id>.lambda-url.us-east-1.on.aws` | The account service's web task role and worker role | AWS SigV4 (IAM), [Account service calls](#account-service-calls) |
| Account service, `https://accounts.ageoflever.com` | The hosting service's own role | A signed `sts:GetCallerIdentity` request with an audience header, [Calls to the account service](#calls-to-the-account-service) |
| Apps, `https://<name>.<apps domain>` | Visitors' browsers | The gate cookie, [The router](#the-router) |

The control host, the apps domain and the admin function URL are set when
the stacks in `infra/hosted-apps/` are made, and each side reads them as
configuration: the Mac side through its configuration mechanism, the
account service through its environment. None is written into the
contract.

## Mac calls

The helper never sends the Mac's hosted session (FR-188), the account
service's native session token, to the hosting service. It exchanges the
session at the account service for a hosting token
([Mint a hosting token](#mint-a-hosting-token)) and calls the control API
with that token, sent as `Authorization: Bearer <token>`. It keeps the
token until a minute before it expires, mints another then, and mints
another once and retries once when a call is refused `401
session_invalid`. The hosting service never stores the token. On each
call it first checks the token itself, with the account service's public
keys from its configuration: the signature, the audience
`leverage-hosting` and the expiry. A token that fails is refused `401
session_invalid` without any call to the account service, so a forged or
random bearer costs nothing. Only a validly signed token is then asked
about ([Check a hosted session](#check-a-hosted-session)): whether its
session is still live, and for which account, for which the call acts. A
signed token whose session is not live is refused `401 session_invalid`,
and the same token is refused for the next 60 seconds without asking the
account service again; an unverified account
`403 account_unverified`; a locked account `403 account_locked`; an
account being torn down or torn down `403 account_deleted`. A locked or
deleted account's own token may still read a deploy, read its task's app
and remove it. While the hosting service has no public key configured
(`HOSTING_TOKEN_KEYS` missing or empty), no token can be checked, so every
call that needs one answers `503 unavailable` with `Retry-After: 60`,
never `401 session_invalid`.

The control API's function URL is public, with no CloudFront in front of
it. Its reserved concurrency caps the calls it runs at once, and each
execution environment answers a client at most 60 calls a minute,
before anything else, so a flood of bad bearers costs no account service
calls; the 61st call is refused `429 rate_limited` with `Retry-After`, the
seconds to the minute's end. A client is an IPv4 address, or the /64
prefix of an IPv6 address, so that one IPv6 client cannot escape the limit
by moving through the addresses of its /64; an IPv4-mapped IPv6 address
(`::ffff:a.b.c.d`) counts as its IPv4 address.

The hosting service accepts up to two public keys at once, so the account
service's signing key can be rotated without a gap: the new key's public
half is added first, the account service then signs with the new key, and
the old one is dropped from both 15 minutes later
([infra/accounts/README.md](../../infra/accounts/README.md#hosting-tokens)).

### Mint a hosting token

`POST https://accounts.ageoflever.com/hosting_tokens`, a call to the
account service, with the Mac's native session as
`Authorization: Bearer <session>` and the body `{}`.

Response `201 Created`:

```json
{
  "token": "lht2.eyJhdWQiOiJsZXZlcmFnZS1ob3N0aW5nIiwi...",
  "audience": "leverage-hosting",
  "expires_at": "2026-12-01T10:15:00Z"
}
```

The token is good for 15 minutes, for the hosting service alone, and only
while the session it was minted from is live: signing out, deleting the
account or a password reset ends it at once. It is `lht2.`, then
characters of `[A-Za-z0-9_.-]`, at most 512 in all. The Mac treats it as
opaque: it checks no prefix or inner shape, only that the token is not
empty, is of those characters and is at most 512 long. The account service signs it with an ECDSA P-256 key of its own,
whose private half only it holds, and keeps nothing. The token is
`lht2.`, the base64url JSON payload, `.`, and the base64url DER
ECDSA-SHA256 signature of everything before the second `.`, all without
padding. The payload is `{"aud": "leverage-hosting", "kid": <the signing
key's ID>, "sid": <the session>, "sub": <the account service's user>,
"exp": <Unix seconds>}`. The hosting service checks the signature with the
public key `kid` names. A locked or unverified account still gets a
token, so the hosting service can report either. A bearer that is not a
live native session is refused `401` with
`{"error": "A valid Leverage credential is required."}`.

An app belongs to one task: its key is the account, the workspace and the
task, and the first push grant for a task makes it (HA-18, answer 14). The
app's Deploy a live app action is recorded with it, and a later call for
the same task naming another `action_id` is refused `409
binding_mismatch`.

### The app object

The Mac calls answer with this object wherever they say `app`.

```json
{
  "app_id": "k7q2m4xpa3bd",
  "name": "pocket-to-do-7k2q",
  "address": "https://pocket-to-do-7k2q.apps.example",
  "workspace_id": "00000000-0000-4000-8000-000000000303",
  "task_id": "00000000-0000-4000-8000-000000000302",
  "action_id": "00000000-0000-4000-8000-000000000301",
  "stack": "web_app",
  "state": "live",
  "shared": false,
  "admin_private": false,
  "database_full": false,
  "live_image_digest": "5d1e3f2a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e",
  "deployed_at": "2026-12-01T10:15:30.250Z"
}
```

- `state` is one of:
  - `reserved`: the app holds a place (HA-18) but no deploy has gone live;
  - `live`: a version answers at the address;
  - `removing`: Remove app, Take down or a teardown is taking it down;
  - `removed`: nothing of it is left but its name, which is never given out
    again (HA-26).
- `shared` is true while Share is on (HA-14).
- `name` and `address` are the app's current name: a rename
  ([Rename a task's app](#rename-a-tasks-app),
  [Rename an app](#rename-an-app)) changes them, and the receipt keeps the
  address it was signed with.
- `admin_private` is true from an admin's
  [Make private](#make-an-app-private) until an admin
  [allows Share again](#allow-share-again), for the app made private and
  for every other app of its account, new ones included; while it is
  true, Share on is refused `409 admin_private`.
- `database_full` is true while the database is over 1 GB (HA-12): its
  login's connection limit is 0 and its open sessions were ended. The
  hosting service also tries to make the database read-only and to revoke
  the login's privileges on it, best effort: the login owns the database
  and can undo both with `SET` or as the owner. The Live app card says
  "The app's database is full".
- `live_image_digest` and `deployed_at` are null until a deploy goes live.
  `deployed_at` is also null for a `live` app whose version was put back
  from a deploy record written before the replaced version's deploy time
  was kept (The deploy object): that time is unknown, and the admin page
  shows it as "Unknown", not "Not deployed".

### Request a push grant

`POST /v1/push-grants`

Asks for a grant to push one image for one task's app (FR-177, HA-8). The
hosting service makes the app on the task's first grant, holding a place
under the live apps limit, makes its image repository, and returns
registry credentials that can push only to that repository.

Request:

```json
{
  "workspace_id": "00000000-0000-4000-8000-000000000303",
  "task_id": "00000000-0000-4000-8000-000000000302",
  "action_id": "00000000-0000-4000-8000-000000000301",
  "image_digest": "5d1e3f2a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e",
  "catalog_entry": {
    "id": "pocket-to-do",
    "version": 1,
    "short_name": "pocket-to-do"
  },
  "manifest": {
    "stack": "web_app",
    "port": 8080,
    "health_check_path": "/health",
    "database": true
  }
}
```

- `catalog_entry` may be null. `short_name` matches
  `^[a-z0-9](?:[a-z0-9-]{0,40}[a-z0-9])?$`; when the grant makes a new
  app it also follows a rename prefix's rule (see "The name check"), or
  the grant is refused `400 invalid_request`. The app's name is it, a
  hyphen and four random characters of `[a-z0-9]` (HA-26), or more as
  below, or `app` and those characters when `catalog_entry` is null or
  `short_name` is not
  on the hosting service's list of catalog short names
  (`hosting/lib/hosting/catalog_names.rb`, HA-30). A drawn name that is
  already taken is drawn again with one more character, at most 8 times
  and never past 63 characters, so the suffix is 4 to 11 characters. It
  is never one of
  HA-26's reserved names. `id` is at most 128
  characters and `version` a positive integer; the admin page shows both.
- `manifest.stack` is `web_app` or `static_site`. For `web_app`, `port` is
  an integer from 1024 to 65535, `health_check_path` starts with `/` and
  is at most 256 characters, and `database` is a boolean. For
  `static_site`, the other three fields are absent.
- For a task whose app exists, `manifest.stack` must equal the app's
  stack, or the call is refused `409 stack_changed`.

Response `201 Created`:

```json
{
  "grant_id": "grant_abcdefghijklmnopqrstuvwxyz",
  "image_digest": "5d1e3f2a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e",
  "workspace_id": "00000000-0000-4000-8000-000000000303",
  "task_id": "00000000-0000-4000-8000-000000000302",
  "action_id": "00000000-0000-4000-8000-000000000301",
  "new_app": true,
  "app": { "app_id": "k7q2m4xpa3bd", "name": "pocket-to-do-7k2q", "...": "the app object" },
  "registry": "123456789012.dkr.ecr.us-east-1.amazonaws.com",
  "repository": "123456789012.dkr.ecr.us-east-1.amazonaws.com/apps/k7q2m4xpa3bd",
  "credentials": {
    "username": "AWS",
    "password": "<registry token>"
  },
  "issued_at": "2026-12-01T10:00:00.000Z",
  "expires_at": "2026-12-01T10:15:00.000Z"
}
```

- The helper logs in to `registry` with `credentials` (`docker login
  --password-stdin`), tags the approved image as
  `<repository>@sha256:<image_digest>` or with any tag, and pushes it. The
  credentials are an ECR registry token made from a 15-minute role
  session allowed to push only to `repository`. The token lasts 12 hours.
  `expires_at` is the grant's own expiry, the time by which [Start a
  deploy](#start-a-deploy) must be called, not the token's. An image no
  deploy may still bring live is deleted by the hosting service
  ([Image store](../../infra/hosted-apps/README.md#image-store)). The
  credentials are a secret: the helper
  keeps them in memory, never in a log, an event or a file other than
  Docker's own credential store for the push.
- The grant binds `image_digest`, `action_id`, `task_id`, `workspace_id`,
  the account and the `manifest`. The hosting service deploys only that
  digest (HA-7); another image pushed with the credentials runs nowhere.
- `new_app` is true when this grant made the app and its place. The
  place, the name, the task's binding and the app are one write, so a
  call that fails takes no place and claims no name. A new `web_app`
  also takes one of the service's web app places in that write: a count
  of the web apps made and not yet removed, which the write raises only
  while it is below the places the Lambda quota leaves ([Web app
  places](../../infra/hosted-apps/README.md#web-app-places)), so two
  calls at once cannot both take the last one and no quota is read live.
  A refused write is read again, and the call is refused `403
  web_app_places_full` only when the count it reads has no place left;
  with room it is tried again. The app's removal gives the place back
  once, in the write that marks it removed; an app whose route was
  withdrawn keeps its place until then. A place whose app's first grant
  never completed is given back an hour after the app was made, while
  the app still has no grant; a later grant for its task takes a place
  again first, under the places, and is refused `403
  web_app_places_full` when none is left. A `static_site` takes none.
  The repository is made on every grant, so one a failed call left
  unmade is made by the next. Each making is recorded first, only while
  the app is not being removed, and a removal deletes the repository
  once more after every recorded making has ended (90 seconds at most),
  so a grant never leaves a repository behind a removal.
- The grant becomes the app's newest in one write that also checks the
  app is not being removed, its account is not locked or deleted, and no
  deletion of the digest's image can still land.

Refusals, besides the session's: `403 budget_reached` while the budget's
stop holds, for a new app and for a redeploy of an app already there
alike, with no app made and no place taken (HA-13, HA-21); `403
app_limit_reached` when the task has
no app yet and the account's apps holding a place already reach its live
apps limit (HA-18); `403 name_limit_reached` when the task has no app
yet and the account already made 50 new app names that UTC day, with no
app made and no name or place taken (HA-30); `503 unavailable` with
`Retry-After: 1` when every drawn name was taken; `403
web_app_places_full` when the task has no app
yet, the manifest's stack is `web_app` and every web app place is taken,
with no app made and no place taken (a redeploy of an app already there
takes no new place); `503 unavailable` with `Retry-After: 1` when other
new web apps' writes kept meeting this one's on the places' count, and
`503 unavailable` with `Retry-After: 60` when a web app's place would
be taken before the places' count is initialized, or after an update
of the service (a rollback, or a deploy of an earlier release,
included) before the count is recounted under that deployment (the
service's provisioning does both before the service takes traffic,
[Web app places](../../infra/hosted-apps/README.md#web-app-places));
`409
binding_mismatch`; `409 stack_changed`; `409
app_removed` when the task's app was taken down, whose name is never
reused, so the task cannot deploy again, also when its removal began
during the call; `403 account_locked` or `403 account_deleted` when the
account changed during the call; `502 account_service_unavailable`
when the limit cannot be read; `503 unavailable` with `Retry-After: 1`
while the image with the grant's digest is being deleted (a redeploy's
cleanup or a Waive), after which the call issues the grant. A deletion
whose worker stopped holds such grants for at most 16 minutes.

Idempotency: not idempotent. Each call issues a new grant, and a new grant
supersedes every earlier grant of the same app: a deploy under an earlier
grant is refused `409 grant_superseded`, and one already running stops at
its next step with the failure `superseded`. The place is taken once per
task, so a retried call never takes a second one. A helper whose call
failed without an answer asks again and uses the newest grant.

### Start a deploy

`POST /v1/deploys`

Starts the deploy of the grant's image, once the helper has announced
Start action with the `grant_id` and pushed the image (FR-177).

Request:

```json
{
  "grant_id": "grant_abcdefghijklmnopqrstuvwxyz",
  "image_digest": "5d1e3f2a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e"
}
```

`image_digest` must equal the grant's, or the call is refused `409
digest_mismatch`.

Response `202 Accepted` for a new deploy, `200 OK` when the grant already
has one: [the deploy object](#the-deploy-object). The grant's binding to
its deploy and the deploy itself are written in one transaction, so a
call whose answer was lost is repeated and answered the deploy. While
that deploy is still `queued`, a repeat, or a call that lost the binding
to another at the same moment, asks its worker again. Only one delivery
of the worker runs a deploy's steps at a time: another stops before doing
anything, until the first's hold has passed (the worker's 15-minute
timeout).

Refusals, besides the session's: `404 not_found` for a grant of another
account or none; `409 grant_expired` after the grant's `expires_at`; `409
grant_superseded`, also for a grant a Waive revoked before it had a
deploy, whenever the Waive came: the deploy is bound to the grant only
while the grant is not revoked and is still the app's latest; `409
digest_mismatch`; `403 budget_reached` while the budget's stop holds,
even for a grant issued before it; `409 image_not_found` when the app's
repository has no image with the grant's digest; `409 app_removed`, also
when a Waive took the whole app while the start was checking: the deploy
is bound only while the app is neither being removed nor removed, checked
in the same write. A grant that already has its deploy returns it as
below, stop or not.

Idempotency: one deploy per grant. A repeated call with the same grant
returns that deploy, whatever its state, with `200`, and starts nothing.
Retry deploy (FR-180) takes a new grant and so a new deploy.

### Read a deploy

`GET /v1/deploys/{deploy_id}`

Response `200 OK`: [the deploy object](#the-deploy-object). A deploy of
another account answers `404 not_found`. Safe to repeat; the helper reads
it every 2 seconds while the deploy runs, which is also the progress it
reports to the server at least every 30 seconds.

#### The deploy object

```json
{
  "deploy_id": "deploy_abcdefghijklmnopqrstuvwxyz",
  "grant_id": "grant_abcdefghijklmnopqrstuvwxyz",
  "image_digest": "5d1e3f2a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e",
  "state": "running",
  "step": "database",
  "step_started_at": "2026-12-01T10:05:01.000Z",
  "started_at": "2026-12-01T10:05:00.000Z",
  "finished_at": null,
  "failure": null,
  "receipt": null,
  "app": { "app_id": "k7q2m4xpa3bd", "...": "the app object" }
}
```

- `state` is `queued`, `running`, `succeeded` or `failed`.
- `step` is the step running or last run, in this order:

  | Step | What it does | Live app card step |
  | --- | --- | --- |
  | `image` | Checks the repository holds the grant's digest, at most 1 GiB by its compressed size in ECR (HA-29) | Upload to Leverage |
  | `database` | Makes or hardens the database and login (`web_app` with a database only); each statement waits up to 60 seconds for a paused cluster to resume, as every Data API statement of the hosting service does (the deploy worker, a removal or teardown, the hourly figures) except the minute's database guard | Start the database |
  | `function` | Makes or updates the function and publishes a new version beside the live one (`web_app`), or unpacks the site's files (`static_site`) | Start the database |
  | `migrate` | Sends the new version the migrate event (`web_app` with a database only) | Check it answers |
  | `health_check` | Calls the new version's health check path until it answers 2xx, for at most 120 seconds | Check it answers |
  | `switch` | Points the app's route at the new version: the route, the app's live version, the deploy's switch and what it replaced are one write, made only while the app is not being removed, the grant is its newest, no Waive revoked it and the app is still live on the deploy read; when a Waive put another version back meanwhile, the switch reads the app again. A deploy tried again after its switch goes straight to `receipt`, with no second migration or health check | Check it answers |
  | `receipt` | Signs the receipt, and stores it with `succeeded` only while the app is still live on this deploy, its account is not locked or deleted and no Waive revoked its grant; otherwise the deploy fails with the code of what came first | Check it answers |
  | `cleanup` | Not reported: once the deploy has `succeeded`, about 95 seconds after the receipt, the worker deletes what the deploy before it replaced, two versions back: the version, then its image if no newer grant can still bring it live, or a static site's files once two looks at the edge store, 60 seconds apart, found it naming other files. The version this deploy replaced stays, so a Waive after the Mac refused the receipt can put it back. A failure here, or files the edge store still names, leaves the deploy `succeeded`; the hourly sweep has a teardown worker finish the cleanup | none |

- `failure` is null, or `{"code": "<code>", "message": "<plain words>"}`
  once `state` is `failed`. The codes, and the cause the helper reports in
  Report deploy failed (FR-180):

  | Failure code | Meaning | Report deploy failed cause |
  | --- | --- | --- |
  | `image_not_found` | The repository has no image with the digest | `push_failed` |
  | `image_invalid` | The image is over 1 GiB by its compressed size in ECR, or not a `linux/arm64` image Lambda accepts, or a static site's image has no `/site/` folder or is over a [static site's caps](#static-site-caps) | `push_failed` |
  | `database_failed` | The database or login could not be made | `hosting_unreachable` |
  | `function_failed` | The function or its version could not be made, or the version would not run this deploy's image (below) | `hosting_unreachable` |
  | `migration_failed` | The migrate event's answer was not the app's [migrated answer](#events-the-hosting-service-sends-an-app) | `health_check_failed` |
  | `health_check_failed` | The health check did not answer 2xx within 120 seconds | `health_check_failed` |
  | `superseded` | A newer grant for the app was issued | none: the newer grant's deploy is the one that counts |
  | `account_locked` | The account was locked while the deploy ran | `hosting_unreachable` |
  | `account_deleted` | The account is being torn down | `hosting_unreachable` |
  | `app_removed` | The app was taken down while the deploy ran | `hosting_unreachable` |
  | `internal` | Anything else | `hosting_unreachable` |

  Deploys of one app update the same function, and Lambda publishes a
  version from whatever the function's unpublished code is when asked.
  So a `web_app` version is published only from the deploy's own code
  update: once that update has finished, the function must still hold
  the code it returned and the environment it set, and the version is
  published bound to that code and the revision read (`PublishVersion`
  with `CodeSha256` and `RevisionId`). Another deploy's update in between
  fails the deploy `function_failed` with the message "another deploy
  changed the function before its version was published", with no
  version made. The version's resolved image is then read back on every
  run of the step, before anything calls it, and again at `receipt`
  before signing, also for a deploy tried again after its switch: a
  digest other than the deploy's fails it `function_failed`, "the
  published version runs another image", and no receipt is signed. At
  the function step nothing has switched yet. A switched deploy that has
  no receipt and still owns the app's route is read again on every run of
  its worker, before anything else, so a newer grant or a Waive that stops
  its receipt does not skip the check. When it runs another image, the
  deploy records that, whatever the app serves by then, and, while the
  app is still live on it, withdraws its route in the same write, so
  from then on the rejected version never serves, whatever the rest of
  the repair meets. A write that meets another is read again and tried
  again, three times, while the app is still live on the deploy. Then the version it replaced is put back as a Waive
  puts it back, only while the app is still `reserved` from that
  withdrawal and when that version's deploy is known, was never found
  running another image, was not waived, and its version is still there
  and runs its approved digest. The app is `live` on it again, its
  address serves that version, and the app object's `live_image_digest`
  and `deployed_at` are that deploy's. Otherwise the route stays
  withdrawn: the app is `reserved` with no live image, its address
  answers 404 "No app here", and the owner's next deploy, or Remove app,
  goes on from there. Between the withdrawal and the restore the address
  answers 404 too. A Waive of a deploy of such an app
  still takes only what that deploy made when an earlier deploy had gone
  live. An app a later deploy switched meanwhile is left as it is. Once
  the route no longer names the rejected version, the version is
  deleted. The router reads a route to a function version again before
  every call ([The router](#the-router)), so a withdrawn route is not
  served while the deletion fails, and a call that read it just before
  and finds the version deleted reads it again at once. A version that was to go back but runs another image is recorded
  the same way on its own deploy, `succeeded` or not, and deleted once no
  route names it, so a router that still holds a route to it from before
  the switch reads the route again at once too. A switched version that
  Lambda no longer has is handled as one that runs another image, with
  the message "the published version is no longer there", so the address
  never stays at a version that answers 502. A repair that fails (a
  withdrawal that kept meeting other writes, a deletion of the rejected
  version that failed, or a restore that met another write) stays
  pending; the deploy's later deliveries and the hourly sweep try it
  again, and a pending deletion or restore leaves the route withdrawn
  meanwhile. The sweep also asks for the check of a
  switched deploy with no receipt whose version was never read, 15
  minutes after it started: for up to 7 days, and for as long as it
  still owns the app's live route. The sweep's teardown worker only
  checks the version and repairs the route; it never runs a step, claims
  the deploy or signs a receipt, which stays with the deploy worker.
  Either way the deploy fails `function_failed`.
  An older deploy record that names the replaced version but neither its
  deploy time nor its manifest puts back the manifest of that version's
  grant, and leaves `deployed_at` null, as unknown. The helper reports that as
  `hosting_unreachable`, so the task's Live app card shows the deploy as
  failed, with Try again and Waive, not the version that answers. So no
  receipt names an image the app does not run, and no version that runs
  another image goes on serving (HA-7). The binding
  is tested against stubbed and in-memory Lambda, not on AWS.

- `receipt` is null until `state` is `succeeded`, and then
  [the receipt](#the-receipt).
- No step up to and including `switch` begins more than 15 minutes after
  `started_at`: a worker that would (one delivered late, or a retry) fails
  the deploy with `internal` instead. The deadline is enforced only where
  the switch is submitted: its transaction is not sent after minute 15.
  The connection, TLS and read waits for its answer are each bounded by
  the time left, not their sum, and a transaction whose answer did not
  come may still commit later, so the switch can land after minute 15.
  The worker reads such a deploy back: when its switch committed, the edge
  is mended from the name entry and the deploy goes on to its receipt.
  The deploy is failed only while it is still unswitched, so a switch that
  commits after that read is not recorded as failed either: the deploy
  goes on to its receipt. A deploy already switched goes on to its
  receipt, and a switch is recorded only once, so what it replaced stays.
  The helper follows a deploy for 17 minutes; that a late commit always
  lands within them is not verified against DynamoDB.
- A deploy that is `queued` or `running` and whose `step_started_at` is
  more than 16 minutes old has no worker left (the deploy worker stops
  after 15 minutes, and each step sets `step_started_at`): its own
  account's read, or the hourly sweep if nobody reads it, fails it with
  `internal`, and a worker that starts it late does nothing. A read of
  another account's deploy changes nothing.

A failed deploy changes nothing that was live: the live version, its route
and its database stay (HA-11). A failed first deploy keeps the app
`reserved`, holding its place, until Remove app with its grant waives it.

#### Static site caps

A `static_site` deploy's `function` step copies the files under `/site/`
from the image with a function of its own, the site unpacker, whose role
may only read the apps' repositories and write the sites bucket. The deploy
fails `image_invalid` before any file is written when:

- a layer is over 512 MB compressed, or the image's layers unpack to over
  1 GiB or hold over 100,000 entries;
- a file under `/site/` is over 4 MB, the most the router sends in one
  answer;
- the site has over 2,000 files, or over 100 MiB in all (a file a later
  layer replaces counts once).

Files and folders whose name starts with `.` are never copied. A private
site's files are served by the router; a shared site's by CloudFront from
the bucket, through its cache ([The edge](#the-edge)). No file is handed
out as a link to the bucket. A file layers hide with OCI whiteouts
(`.wh.<name>`, `.wh..wh..opq`) is not copied.

### The receipt

The receipt is the contract's `DeployReceipt` (FR-178), with exactly these
fields:

```json
{
  "key_id": "hosting-p256-1",
  "grant_id": "grant_abcdefghijklmnopqrstuvwxyz",
  "address": "https://pocket-to-do-7k2q.apps.example",
  "image_digest": "5d1e3f2a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e",
  "action_id": "00000000-0000-4000-8000-000000000301",
  "task_id": "00000000-0000-4000-8000-000000000302",
  "workspace_id": "00000000-0000-4000-8000-000000000303",
  "signed_at": "2026-12-01T10:05:40.125Z",
  "signature": "MEUCIQ...base64...=="
}
```

- `address` is `https://<name>.<apps domain>`, with no path and no
  trailing slash.
- `signed_at` is the hosting service's time when it signed, which is after
  the deploy started and so after the helper's Start action. The local API
  compares it with the time it recorded that start; a Mac clock far ahead
  of the hosting service's can make a good receipt fail that check.
- The signed bytes are the RFC 8785 (JCS) canonical form of the object of
  every field but `signature`: the eight members sorted by name, no
  whitespace, strings escaped as JCS says. All eight values are strings.
- `signature` is ECDSA P-256 with SHA-256 over those bytes, as AWS KMS
  returns it for `ECDSA_SHA_256`: the DER `SEQUENCE { r, s }`, in standard
  base64 with padding. A verifier hashes the bytes with SHA-256 and checks
  the DER signature with the public key `key_id` names.

The canonical bytes of the contract's example receipt (`signed_at`
`2026-01-01T00:00:00.000Z`) are this one line, whose SHA-256 is
`c656357aadf26ace2fc12493f94b2097e65e82b15af149603ca690bc68ed276a`:

```text
{"action_id":"00000000-0000-4000-8000-000000000301","address":"https://pocket-to-do-7k2q.apps.example","grant_id":"example-grant","image_digest":"5d1e3f2a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e","key_id":"example-key","signed_at":"2026-01-01T00:00:00.000Z","task_id":"00000000-0000-4000-8000-000000000302","workspace_id":"00000000-0000-4000-8000-000000000303"}
```

### Public keys

`GET /v1/keys`, with no authentication.

Response `200 OK`:

```json
{
  "keys": [
    {
      "key_id": "hosting-p256-1",
      "status": "current",
      "algorithm": "ECDSA_SHA_256",
      "curve": "P-256",
      "public_key": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE...base64 DER SubjectPublicKeyInfo..."
    },
    {
      "key_id": "hosting-p256-2",
      "status": "next",
      "algorithm": "ECDSA_SHA_256",
      "curve": "P-256",
      "public_key": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE..."
    }
  ]
}
```

`status` is `current` (the key that signs now) or `next`. The local API
never calls this: the maintainer copies the keys into the contract at
release (ADR 0030, Receipts), and the Mac checks receipts with no call.

### Read a task's app

`GET /v1/workspaces/{workspace_id}/tasks/{task_id}/app`

Response `200 OK`: `{"app": <the app object>}`, so the Live app card can
show Share, the address and a full database. A task with no app answers
`404 not_found`. Safe to repeat.

### Set share

`PUT /v1/workspaces/{workspace_id}/tasks/{task_id}/app/share`

Turns Share on or off (FR-187, HA-14). With Share on the router lets
anyone in; with it off only the owner and admins, through the gate. The
router sees the change within 60 seconds (HA-15). A shared static site is
also published to the edge, so CloudFront serves its files from its
cache, and withdrawn when Share goes off ([The edge](#the-edge)).

Request:

```json
{
  "action_id": "00000000-0000-4000-8000-000000000301",
  "shared": true,
  "share_sequence": 1764583200000000
}
```

`share_sequence` is optional: the change sequence the Leverage API gave
this Share, a whole number from 1 to 2^53 − 1, greater than that of every
earlier Share of the app (FR-187). `null` counts as absent. The service
keeps the last it applied on the app and on its name entry. A Share whose
`share_sequence` is lower than the last applied on either, or equal to it
with the other `shared` value, changes nothing and answers `200` with the
app as it is, so an older Share that arrives after a newer one never
lands. A sequenced Share writes both with its sequence, also when the
value is already theirs, while each holds a lower one or this same Share:
a retry with the same sequence and value writes again. A Share with no
`share_sequence`, as Mac builds from before it send, is applied as before
and leaves the last applied sequence as it is.

Response `200 OK`: `{"app": <the app object>}`.

Share writes the app and its name entry in one transaction: both or
neither, so they never disagree on Share. When that transaction meets
another write of the same items it answers `503 unavailable` with
`Retry-After: 1`, and nothing changed. Share off of a shared static site
whose withdrawal from the edge fails answers `500`, with Share written;
the retry, with the same sequence or none, withdraws it.

Refusals, besides the session's: `404 not_found` when the task has no app,
or when the app or its name entry is gone by the time Share writes;
`409 binding_mismatch`; `409 app_not_live` while the app is `reserved` or
`removing`; `409 app_removed`; `409 admin_private` for `shared: true` while
an admin's Make private holds (`admin_private` in the app object). Share
on writes only while neither the app nor its name entry carries an admin
flag and the account is not held, so a Make private that lands while
Share runs still wins and Share answers `409 admin_private`. Share writes
only while the app is not `removing` or `removed`, so a removal that lands
while Share runs wins and Share answers `409 app_removed`. Share off is
never refused for that. A `share_sequence` that is not a whole number
from 1 to 2^53 − 1 (and not `null`) is refused `400 invalid_request`.

Idempotency: sets the value; setting the value the app already has
changes nothing and answers `200`, as does repeating a sequenced Share.

### Rename a task's app

`PUT /v1/workspaces/{workspace_id}/tasks/{task_id}/app/name`

Renames a live app (HA-28): the owner's Rename app. The new name is the
prefix the owner typed, a hyphen and four random characters of `[a-z0-9]`
that the hosting service draws, as a new app's name is made (HA-26), so it
is never a reserved name and never a name any app had.

Request:

```json
{
  "action_id": "00000000-0000-4000-8000-000000000301",
  "prefix": "birthday-sam",
  "rename_sequence": 1764583200000000
}
```

- `prefix` matches `^[a-z0-9](?:[a-z0-9-]{0,40}[a-z0-9])?$`, holds no
  `--` and no blocked word ([The name check](#the-name-check)); anything
  else is refused `400 invalid_name`.
- `rename_sequence` is required: the change sequence the Leverage API gave
  this rename, from the same sequence space as Share's `share_sequence`, a
  whole number from 1 to 2^53 − 1 (FR-187). The service keeps the last one
  it applied on the app. A rename whose sequence is not greater than it
  changes nothing and answers `200` with the app as it is, so a retry
  never draws a second name and an older rename that arrives after a newer
  one never lands. The app keeps every rename's sequence with the name it
  gave, so a sequence it applied, its last or an earlier one, sent again
  with another prefix is no retry and is refused `409 rename_mismatch`.
  Anything else than such a number is refused `400 invalid_request`.

Response `200 OK`: `{"app": <the app object>}`, with the new `name` and
`address`.

Renaming is off until the service's `RENAMES_ENABLED` setting is
`true`; until then this call and [Rename an app](#rename-an-app) answer
`404 not_found`, as calls that do not exist.

One transaction writes the new name entry, a copy of the old one, only if
no entry has that name; retires the old entry; and changes the app, only
while each is as the call read it, the app still has the old name, the
account is not locked or being deleted, and the old entry holds no lock
or deletion either. A Share, a Make private, a Lock, a deploy's switch or
a withdrawal that lands first refuses it, and so does an Unlock that has
written the account but not yet the app's name; the rename is made again
from the app as it then is, three times in all, and then answered
`503 unavailable` with `Retry-After: 1`. A drawn name that is taken is
drawn again.

- **The old name is retired.** Its entry keeps its app and account and
  gets the state `renamed`, with `renamed_to`, `renamed_at` and
  `renamed_by` (`owner` or `admin`). It is never given out again. The
  router answers it `404`, as a host that names no app, whatever the app
  is now, shared or made private by an admin, at once: the router reads
  a live route again before every answer ([The router](#the-router)). It
  does not redirect.
  [Find an app by host](#find-an-app-by-host) answers it `404`, so the
  gate never resolves it.
- **What carries over.** Share, its last `share_sequence`, an admin's flag,
  the account's state, the gate generation, the route and the figures,
  which are kept by `app_id`. Gate cookies do not: each names one host, so
  the owner passes the gate again at the new address.
- **Earlier names.** The app keeps each name it left, with when and by
  whom, and counts its renames: at most 20 in its lifetime.
- **The edge.** A shared static site is published under the new name and
  withdrawn from the old one ([The edge](#the-edge)). A publish that
  fails is logged and the site stays on the router. A withdrawal that
  fails answers `500`, with the rename made and the old entry marked; the
  retry, with the same `rename_sequence`, withdraws it, and so does the
  hourly mend.
- **Every other writer of a name entry** (Share, a deploy's switch, a
  Waive's restore or withdrawal, Make private, Allow Share again, Set an
  account's state, Tear an account down) writes an entry only while it
  is not `renamed` and the app still has its name, or lists the account's
  names from its apps' records, so none leaves its change on a name the
  app left. A Waive's restore or withdrawal refused because a rename
  landed is made again on the app's new name. A deploy's switch runs only
  while its deploy runs, when a rename is refused (`409 app_busy`).

Refusals, besides the session's: `404 not_found` when the task has no app
or renaming is off;
`409 binding_mismatch`; `409 app_removed`; `409 app_not_live` while the
app is `reserved`; `409 app_busy` while a deploy of the app is queued or
running; `409 rename_limit_reached` after 20 renames; `409
rename_mismatch` for a sequence applied with another prefix; `409 admin_private`
while an admin's Make private holds for the app or its account; `403
account_locked` and `403 account_deleted` for the account's state, also
when it changes while the rename runs.

The hosting service logs `app_renamed` with the app, the old and new
names and who renamed it, and with `"allow_brand": true` when an admin
allowed a brand.

### The name check

A rename's prefix holds no blocked word (HA-28), and neither does a new
app's name. When a push grant would make a new app (the task has none),
`catalog_entry.short_name` follows a rename prefix's rule: no two hyphens
together and no blocked word. A grant that fails is refused
`400 invalid_request`, before any app, name or repository is made. A
grant for a task whose app exists is not refused for its `short_name`,
and a null `catalog_entry` makes the name `app` and four characters.

The name is read in lower case, with `i` and `l` read as one letter, in
the name and in the blocked words alike, and the hyphens dropped. Each
digit is read as the letter it resembles or dropped, each one either way
whatever the others are read as: `0`, `1`, `3`, `4`, `5`, `7` and `8` as
`o`, `l`, `e`, `a`, `s`, `t` and `b`. A match in any such reading
refuses the name. The other digits are dropped. `rn` reads as `m` and `vv` as `w`: each
blocked word is searched for in every spelling these allow. A name is
refused when:

- read whole, it holds `leverage` or `ageoflever` anywhere, so
  `lever-age` is refused;
- a part between its hyphens, read the same way, is `login`, `signin`,
  `verify`, `account`, `secure`, `wallet` or `bank`, so `my-bank` is
  refused and `bankside-cafe`, `blog-index`, `secured-notes` and
  `sign-in` are not;
- a part starts with `paypal`, `apple`, `google`, `microsoft`, `amazon`
  or `stripe`, so `apple-pie-recipes` is refused and `pineapple-shop` is
  not, unless an admin's rename allows a brand (`allow_brand`).

A rename's prefix is refused `400 invalid_name`. The characters drawn
after the prefix (four, or up to eleven for a new app, HA-30), for a new
app and for a rename, never make the
whole name refused (with a brand the admin allowed): such a draw is
drawn again. The API, the Mac app and this service hold the same rule,
and [`api/contract/app_names.json`](../../api/contract/app_names.json)
holds the word lists and the cases all three are tested against. A full
brand check is the owner's decision.

### Remove app

`POST /v1/workspaces/{workspace_id}/tasks/{task_id}/app/remove`

Takes the app down (Remove app, FR-187), or takes down only what one
deploy made (Waive of a started deploy, FR-180, HA-11).

Request:

```json
{
  "action_id": "00000000-0000-4000-8000-000000000301",
  "grant_id": null
}
```

- With `grant_id` null, the whole app goes: route, function, database and
  login, images and files, in that order, and its place is released. The
  name is kept, retired.
- With a `grant_id` (a Waive, or Remove app for a deploy whose receipt
  was never accepted; the request is the same), the whole app goes,
  and its place is released, when the app is that deploy's alone: no
  other grant has a part in it, as follows, and the app has never been
  live, or has been live only through this grant's deploy or one whose
  own Waive is done
  ([The app's database](#the-apps-database)). So a first deploy that
  went live and failed afterwards, or whose receipt the Mac refused,
  goes with its app. Otherwise only what the deploy published goes;
  once a second grant's deploy has been live, that is always so, and
  the function, the database and login, the name and the place stay
  until the app is removed with `grant_id` null. The response's
  removal is `done` only once everything it takes is gone: one whose
  last step marked the whole app for removal is `running`, with scope
  `app`, until the app is `removed`. The app records which grant's
  deploy is making its function, before the first operation, and which
  grant owns it once it is made, with a mark that the ownership is
  confirmed. A grant recorded without that mark (the first release
  recorded it before making anything) is a making still to settle, not
  an owner. The next deploy that needs the function finds a making that
  stopped, adopts what it left (its own grant then owns it) or clears
  the record when nothing was made, only while its grant is still the
  app's newest and the deploy that was making it has no worker left; a
  deploy that cannot settle it, or whose own making another deploy
  settled meanwhile, fails `function_failed`. The database and login
  have a maker instead, recorded under the app's database lease
  ([The app's database](#the-apps-database)). When another grant owns
  the function or may be making it, or another grant is the database's
  maker, only the waived deploy's own goes too, so a Waive of a grant that made nothing
  (its push failed, or its making failed) takes nothing of the app's,
  and the app keeps its place.
  The whole app's removal begins only while the app is still as that
  choice read it: its state, its live deploy, its newest grant, those
  records, and what it records of having been live (`live_before`,
  `first_live_grant_id`, `live_again`), which every switch changes.
  When an earlier version is live, it is only the
  version that deploy published, and its image if no live version uses
  it; the live version, its route and its database stay. When that
  deploy failed after its `switch` and so is what is live, and the app was
  live before it, the route and the app go back to the version that was
  live before, only while no later deploy has switched, that version's
  deploy was never found running another image and was not waived, and
  its version still runs its approved digest, and then the failed version
  goes as above; the earlier version and its database stay. The
  database and login stay, whoever made them
  ([The app's database](#the-apps-database)). When that
  version may not go back, the route is withdrawn instead, as in The
  deploy object, and the failed version goes all the same.
  This holds also for a deploy that `succeeded` whose receipt the Mac
  refused: the version it replaced is kept until the next deploy's
  cleanup. The route and the app's live version go back in one write.
  When it is what is live, there is no version before it and another
  grant has a part in the app, the route is withdrawn and the app is
  `reserved`, with its function and database. The whole app's removal
  begins only while the app is still as read: when a deploy went live
  meanwhile, the choice is made again and only the waived deploy's own
  goes. When it is what is live and the
  version before it cannot be
  put back (a later cleanup deleted it, or the deploy's record does not
  name it), nothing goes and the answer is `200 done` with the app
  `live`. That choice reads the grant, its deploy and the app together,
  as of one moment: an app found `removing` or `removed` there is
  answered with the app's removal; a Waive whose removal has already
  begun is answered with its removal as recorded instead, and one that
  revoked its grant and stopped before it recorded its removal is
  started again, and answered `202 running`. The revocation is written
  only while the grant, the deploy's `previous_retired` and the app's
  state and live deploy are still as that read found them; refused, the
  Waive reads and chooses again, three times in all. So two Waives of
  one deploy never answer one `done` with the deploy kept and the other
  remove it. A grant read with no deploy is revoked only while it still
  has none; one that took a deploy since is chosen for as above. A read
  that meets another write of them, or a choice still refused after the
  third time, is answered `503 unavailable` with `Retry-After`, changing
  nothing.
  A Waive first revokes the grant and fails a deploy that has not
  ended, so a deploy still queued or running never switches or gets a
  receipt afterwards; the record of a site unpack is written only while the
  deploy has not ended and its grant is not revoked, so no unpack begins
  after the Waive. A worker already publishing the deploy's version or
  unpacking its files when the Waive came records them afterwards, so the
  removal first waits until neither may still be under way, and stays
  `running` meanwhile. It deletes the deploy's recorded version and every
  version of the app's function whose description is the deploy's ID. A
  publication that answered nothing keeps its mark for 16 minutes, and the
  removal stays `running` until that has passed and Lambda has been asked
  for the deploy's versions again, so such a version goes too; a static deploy's files go even when its unpacker
  never answered. An image goes only if neither the live version nor
  the version a Waive of it would put back uses it; while another
  deletion of the same image may still land, the removal stays `running`
  and the hourly sweep finishes it. A version that was ever routed to is deleted only
  after the 95 seconds a redeploy's cleanup waits for the routers, and a
  shared site's files only once two looks at the edge store, 60 seconds
  apart, found it naming other files.

Response `202 Accepted` while the removal runs, `200 OK` once it is done:

```json
{
  "removal": {
    "state": "running",
    "scope": "app"
  },
  "app": { "app_id": "k7q2m4xpa3bd", "state": "removing", "...": "the app object" }
}
```

`removal.state` is `running` or `done`; `scope` is `app` or `deploy`. For
scope `deploy` the app object shows the app as it is left, `live`,
`reserved` (its route withdrawn) or `removed`.

Refusals, besides the session's: `404 not_found` when the task has no app,
or when the app or its name entry is gone by the time Share writes;
`404 grant_not_found` when the task has an app but `grant_id` names no
grant of it; `409 binding_mismatch`. A grant is kept from its issue as
long as the record of its app, so a Waive finds it however late, also one
whose push failed and that started nothing.

Idempotency: safe to repeat, and the helper repeats it every 2 seconds
until it answers `200` with `removal.state` `done`. A removal of an app
already `removed` answers `200 done`. Each step of a removal is safe to
repeat. A removal still running 15 minutes after its worker was started
(the worker's timeout) is started again by the next call, which the helper
makes for 17 minutes, or by the hourly sweep, so one whose worker failed
every attempt does not stay `removing`.

### The app's database

An app's database and login (`app_<app_id>`) are made, changed, opened,
closed and dropped only under the app's database lease, one per app
([ADR 0035](../adr/0035-one-fenced-lease-per-app-database.md)). Its
holders are a deploy's `database` step, the settling of a Waive, the
removal of the whole app, the size cap's close or open by the minute
guard and the hourly figures, and the guard's drop of what a stopped
making or drop left.

- The lease is taken by a conditional write of the app record that only
  succeeds when no other holder's time is left, and it adds one to the
  app's fence, which becomes the holder's token. It is held for 120
  seconds, longer than any one statement may wait for a paused cluster
  (60 seconds), and renewed by the same condition before every
  statement. A holder whose renewal fails stops and runs nothing more.
  A deploy or a removal waits up to 125 seconds for a lease another
  holds; then a deploy fails `database_failed` and a removal stays
  `running`. The size cap does not wait: it tries again the next minute
  or hour and logs `database_limit_deferred`.
- Every app record carries the store's format (`format`, 1). A record
  of another format is refused wherever an app is read, and the lease's
  own condition refuses it too. The scheduled jobs read rows in bulk
  through one reader that leaves out every row of such an app, its
  deploys and grants included, and logs `app_format_unsupported`; its
  daily figures are not written. The recount of web app places refuses
  it and closes the count, so a new web app is answered `503
  unavailable` until a later pass has counted every app. The hosting service's first deployment
  is this release or later, and it is never rolled back below it
  ([Provisioning](../../infra/hosted-apps/README.md#the-first-release-and-rollback)).
- The cluster checks the token too. The first statement of every holder
  raises the login's fence, in the table `leverage_database_fences` in
  the administrator's `postgres` database, to its token. Every statement
  that changes the login or its database runs in one PL/pgSQL block
  that raises the fence to the token and fails `leverage_fenced`,
  changing nothing, when it is already higher. So a holder that paused
  past its time, even inside a statement, cannot change anything once a
  newer holder has begun. This needs no extension.
- `CREATE DATABASE` and `DROP DATABASE` cannot run inside a block, and
  neither ever names the app's database. A database is made under the
  holder's own name, `making_app_<app_id>_<token>`, allowing no
  connection and owned by the administrator, so the app's login has no
  right on it. One fenced block then publishes it: it renames it to the
  app's name and makes the login its owner in the same transaction, and
  connections are allowed only after that. So a `CREATE DATABASE` that
  lands after a newer holder began makes only a database no one can
  connect to or publish. A database is dropped only after a fenced
  block stops its connections and renames it for dropping
  (`dropping_app_<app_id>`), under that name. A database left under
  either name is dropped by every holder first, and by the minute
  guard, which lists them on the cluster, takes the lease of up to five
  apps a pass without waiting and logs `database_leftovers_dropped`.
  The guard ends long statements first and begins no drop later than
  10 seconds into its run, asking the time before each one both before
  and after it renews the lease, so no lease is renewed for a drop that
  can no longer begin. Its run's clock starts before it asks CloudWatch
  whether the cluster is awake. Its look for leftovers on the cluster is
  given only what is left until 10 seconds into its run, and none begins
  with too little left. It gives each drop only what is left until 38
  seconds into its run, as a deadline on the whole request: a
  statement still unanswered then is cut off, and an answer that comes
  after it is not taken. Taking the lease is held to the same time: no
  lease is taken with too little left, the write that takes it, each
  renewal, the statements that raise the database's fence, and the
  catalog read when making its table fails, are given only what is
  left, and the time is asked again before the first renewal. So are
  the catalog reads of the clean-up, none begun with too little left.
  The release keeps its own time after that: it is given what is left
  until 40 seconds into the run, and never less than 2 seconds. A
  release that fails or times out is logged
  (`database_lease_unreleased`), and the lease passes at its time. The fence
  table is shared: a holder whose making of it fails goes on when the
  table is there.
- A holder writes, under the lease and before it sends `CREATE
  DATABASE`, until when the statement may land
  (`database_making_until`: the end of its deploy's hold of the worker
  plus 120 seconds), and removes it once the statement answered. A
  Waive and a removal of the whole app wait for that time and stay
  `running` while any is left, so no database of a grant appears after
  its removal is `done`.
- The app records, under the lease, the grant whose deploy made the
  login (`database_login_maker`) and the one whose deploy made the
  database (`database_maker`), each before the first statement that
  makes it. A deploy that finds
  either there uses it and records nothing for it.
- Every switch records on the app that it has been live
  (`live_before`), in the switch's own transaction, and nothing removes
  it; the first also records its grant (`first_live_grant_id`) and a
  later one that a second grant's deploy has been live (`live_again`).
  On an app that has been live, a Waive never drops the database or
  the login, whoever made them, and logs `waived_database_kept` with
  reason `has_been_live` when its grant made one. They go with the
  app: at its removal, or with the removal of the one deploy it has
  ever been live through (Remove app, above). Once a second grant's
  deploy has been live, no removal of one grant's deploy takes the
  whole app (HA-11, HA-12), so what a failed deploy made there and no
  version uses stays until the app is removed.
- On an app that has never been live, a Waive drops the database and
  the login its own grant made, and those a grant whose Waive is done
  made and that Waive kept, the login once no database is left,
  unless a newer grant that is not waived asks for a database (reason
  `in_use`). Before its first statement it writes `waive_dropping` on
  the app, only while the app has never been live and its newest grant
  is the one read; a switch holds only while that mark is absent. A
  deploy that meets the mark at its switch fails `internal` ("deploy
  again"). A refused mark says only that the app changed: the Waive
  reads the app again and decides again, up to three times, so it
  keeps everything when a deploy switched first (reason
  `has_been_live`), drops when only a newer grant without a database
  arrived, and otherwise stays `running` for its next run, never `done`
  with a database kept for nobody. A database or login kept for a newer
  grant is kept only while that grant is still the app's newest and not
  revoked: the removal's last write checks both, and when it is refused
  for that the Waive settles the database again, up to three times, and
  otherwise stays `running`. The mark goes with the
  removal's last write, or at the next deploy's `database` step.
- The last Waive takes the whole app when the app is its alone (Remove
  app, above): no other grant is the app's newest or made or owns
  something of it, a grant whose own Waive is done apart. The choice
  is made when the Waive begins (the response's scope `app`) and again
  in the removal's last write, which records the grant's removal
  `done` and the app `removing` in one transaction, which holds only
  while no other removal's last write came since the app was read
  (`removals_ended`), on a static site too; a refused one reads and
  decides again. The teardown
  worker then removes the app in the same invocation, and a second
  delivery or the hourly sweep finishes one that stopped. The database
  goes with the app.
- A deploy changes the login's password only when no version that
  serves or may be put back holds a `DATABASE_URL`: the live version,
  the earlier versions a Waive or a wrong-image repair would restore,
  the version a repair withdrew and has yet to put back, and the
  version the deploy's own earlier delivery published. Otherwise it
  reuses the password read from one of them. The function's unqualified
  configuration is never read for it: a deploy without a database that
  failed its health check leaves it without one. When Lambda answers a
  version's configuration with `Environment.Error` instead of its
  variables, the deploy fails `database_failed` with the login
  unchanged.
- Whether the database is closed at the size cap is decided from the
  cluster under the lease: the size and the login's connection limit
  are read, the limit is changed when the two disagree, and
  `database_full` is written after it. The flag alone never proves the
  limit, so a write that failed after the limit changed is put right by
  the next minute's or hour's pass. A closed database's login holds no
  session: a pass that finds the limit 0 and a session left ends the
  sessions again. A deploy does the same for a
  database already there; one it makes is open, and dropping the
  database clears the flag.
- A Waive records its removal `done` only under the lease, in the write
  that checks the lease is still its own, after it revoked the grant and
  failed the deploy, so no worker of the waived deploy can make anything
  reachable afterwards: one that had the lease before is fenced, and one
  that takes it after finds the deploy failed.

What is not yet proven on Aurora is in
[the spike's item 4](../../infra/hosted-apps/README.md#the-spike-as-an-operator-checklist).

## Account service calls

The admin API is a Lambda function URL with IAM authentication. The
account service signs each request with AWS SigV4 for the service `lambda`
in `us-east-1`, with the credentials of its ECS task role. The function
URL's resource policy allows `lambda:InvokeFunctionUrl` to two roles of the
account service's AWS account only (ADR 0028): the web task role and the
worker role. The hosting service reads the calling role from the request
context and answers each call only to the role this section names for it;
another allowed role is refused `403 forbidden`.

| Call | Role |
| --- | --- |
| List an account's apps | web |
| Count accounts' live apps | web |
| Read an app | web, worker |
| Find an app by host | web |
| Make an app private | web |
| Allow Share again | web |
| Rename an app | web, worker |
| Take an app down | web |
| Set an account's state | worker |
| Tear an account down | worker |

### List an account's apps

`GET /admin/v1/accounts/{account_id}/apps`

Response `200 OK` (FR-092, AD-4):

```json
{
  "account_id": "3f6c2a1e-8b4d-4c7a-9e21-5d0b7a6c4f18",
  "account_state": "active",
  "apps": [
    {
      "app_id": "k7q2m4xpa3bd",
      "name": "pocket-to-do-7k2q",
      "address": "https://pocket-to-do-7k2q.apps.example",
      "state": "live",
      "shared": false,
      "admin_private": false,
      "awake": false,
      "views_7d": 12,
      "last_visit_at": "2026-12-01T09:00:00.000Z",
      "deployed_at": "2026-11-30T10:00:00.000Z"
    }
  ]
}
```

Apps `removed` are left out, except one an admin made private and has not
yet allowed, which still holds the account. The account's index gives the
apps; each is read again from its record before it is listed, so an app
just removed is shown as it now is, with no visitor figures, or left out.
An account the hosting
service has never seen answers `200` with `account_state` `active` and no
apps. `awake` is true when the app's last visit was in the 15 minutes
before the last hourly fold of its figures.

### Count accounts' live apps

`POST /admin/v1/app-counts`

For the admin users list (AD-4): each account's number of live apps, for
a page of accounts in one call. The body names 1 to 100 hosted account
IDs; a repeated ID is answered once.

```json
{ "account_ids": ["3f6c2a1e-8b4d-4c7a-9e21-5d0b7a6c4f18", "9a1d4e7b-2c5f-4e8a-b3d6-0f7c1a2e5b94"] }
```

Response `200 OK`:

```json
{ "live_apps": { "3f6c2a1e-8b4d-4c7a-9e21-5d0b7a6c4f18": 2, "9a1d4e7b-2c5f-4e8a-b3d6-0f7c1a2e5b94": 0 } }
```

The count is the account's apps in state `live`. An app counts from its
first deploy's switch to a live version until it is taken down, when it
becomes `removing`; a redeploy does not count it again. An app that is
`reserved`, whose first deploy has not switched, does not count, though it
holds a place under the live apps limit (HA-18). An account the hosting
service has never seen counts 0.

No count is kept: deploys and take-downs write nothing for it. The call is
one request to the admin API. The hosting service counts each account when
asked, with a DynamoDB `Query` of the records table's `by-account` index
that returns only the number of the account's apps in state `live`, ten
accounts at a time, all within two seconds of the call. Each request's
connect and read timeouts are the time left, rounded down to a hundredth
of a second, and a failed request is not tried again; a count still
running at the two seconds is stopped, and one that comes back later is
not given. The index is read eventually consistent, page by page, and an
account's count is the sum of its pages, each read separately: a count can
lag a deploy or a take-down by a moment, and when apps go live or are
taken down while an account is being counted, its count may describe no
single moment, nor do the counts of different accounts. An account not
counted within the two seconds, or whose count failed, is left out of
`live_apps`; the account service shows no count for it.

An empty list, more than 100 IDs or an ID of any other shape: `400
invalid_request`.

### Read an app

`GET /admin/v1/apps/{app_id}`

Response `200 OK` (FR-093, AD-7). Figures are as of the last hourly fold;
`database_size_bytes` and `image_size_bytes` are null until first read.

```json
{
  "app_id": "k7q2m4xpa3bd",
  "account_id": "3f6c2a1e-8b4d-4c7a-9e21-5d0b7a6c4f18",
  "name": "pocket-to-do-7k2q",
  "address": "https://pocket-to-do-7k2q.apps.example",
  "previous_names": [],
  "state": "live",
  "stack": "web_app",
  "shared": false,
  "shared_at": null,
  "admin_private": false,
  "catalog_entry": { "id": "pocket-to-do", "version": 1 },
  "workspace_id": "00000000-0000-4000-8000-000000000303",
  "task_id": "00000000-0000-4000-8000-000000000302",
  "deployed_at": "2026-11-30T10:00:00.000Z",
  "image_digest": "5d1e3f2a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e",
  "image_size_bytes": 151000000,
  "database_name": "app_k7q2m4xpa3bd",
  "database_size_bytes": 9000000,
  "database_full": false,
  "figures": {
    "as_of": "2026-12-01T10:00:00.000Z",
    "views_7d": 12,
    "views_all_time": 40,
    "visitors_7d": 3,
    "wake_ups_7d": 2,
    "server_errors_7d": 0,
    "last_visit_at": "2026-12-01T09:00:00.000Z",
    "views_per_day": [
      { "date": "2026-11-18", "views": 0 },
      { "date": "2026-12-01", "views": 5 }
    ]
  }
}
```

`views_per_day` has 14 entries, the oldest first, ending today (UTC).
`previous_names` lists the names the app has left (HA-28), the oldest
first, each as `{"name", "address", "renamed_at", "renamed_by"}`, with
`renamed_by` `owner` or `admin`.
Unknown `app_id`: `404 not_found`. A `removed` app answers `404` too: its
figures went with it (HA-20). The one exception is a `removed` app that
an admin made private and has not yet allowed: it still holds its account
([Allow Share again](#allow-share-again)), so it is read, with no figures,
until it is allowed. Its daily rows are not read, so `views_all_time`
and every `views_per_day` are 0 even while an eventually consistent
read could still return a deleted row. The removal's last write clears
the app's 7-day summary, and the hourly figures write a summary or a
daily row only
while the app is `live` or `reserved`, so a fold that read the app
before its removal began writes nothing back. The removal deletes the
app's daily rows from a strongly consistent read, which sees a row
written just before the app was marked `removing`. A figures write that
meets another write of the app is tried again three times, with a
pause that doubles from 0.2 seconds; one still refused is logged
(`figures_write_busy`), the fold goes on with the other apps and the
hourly sweep, and the run then fails, so its alarm fires, and the next
hour writes it again. An app one of whose daily rows was not written
keeps the summary it had, with its `as_of`, rather than one as of now
without that day. A summary counts the daily rows its own run wrote,
which an eventually consistent read may not return yet. Each hourly
fold reads the router lines by UTC date from a midnight up to now, so
every date before today is read whole and its count is complete. The
service records the last date a fold wrote every app's days for. The
next fold begins at midnight of the date after it, and never later than
midnight of yesterday, so a line the logs took in late is counted the
next day. After missed or failed folds, the next one reads every date
no fold read whole. It reaches back at most 13 dates before today,
inside the router log group's 14-day retention; a date older than that
which no fold read whole keeps the count last written for it. A fold
with any daily row unwritten leaves the record as it was.

The admin reads show no visitor figures for a `removed` app, whatever
its record holds: a removal by an earlier release left its summary in
place.

### Find an app by host

`GET /admin/v1/hosts/{host}`

For the gate ([The gate](#the-gate)): which account owns the app at a
host. `host` is the whole host name, such as
`pocket-to-do-7k2q.apps.example`, in lower case.

Response `200 OK`:

```json
{ "app_id": "k7q2m4xpa3bd", "account_id": "3f6c2a1e-8b4d-4c7a-9e21-5d0b7a6c4f18", "host": "pocket-to-do-7k2q.apps.example", "state": "live" }
```

A host that names no app that is `reserved` or `live` answers `404
not_found`, a name an app has left (HA-28) among them.

For the admin page's search alone, `?include_retired=true` also finds a
name an app has left, so a report that names an old link still finds the
app; the gate never sends it:

```json
{ "app_id": "k7q2m4xpa3bd", "account_id": "3f6c2a1e-8b4d-4c7a-9e21-5d0b7a6c4f18", "host": "pocket-to-do-7k2q.apps.example", "state": "renamed", "current_host": "birthday-sam-4x7m.apps.example" }
```

`include_retired` is `true` or `1`, or `false` or `0`, which are as if it
were absent; any other value is refused `400 invalid_request`.

### Make an app private

`POST /admin/v1/apps/{app_id}/make-private`, with an empty object as the
body.

Turns Share off and raises the app's gate generation, so every gate cookie
issued for it stops working within 60 seconds (HA-15, AD-7). It also sets
the app's `admin_private` flag and holds its account, until an admin
clears both with [Allow Share again](#allow-share-again): while they are
set, the owner's [Set share](#set-share) with `shared: true` is refused
`409 admin_private` for every app of the account, so taking the app down
and deploying it again as a new app does not get around it. The app
object and the admin reads show `admin_private` true for each of them.
The app and its name entry are written in one transaction, only while the
app still has the name read, so a rename that lands in between makes the
call read the app again and flag the name it now has (HA-28); after three
tries it answers `503 unavailable` with `Retry-After: 1`.

What is guaranteed: the app's own flag always refuses its own Share. The
account's hold is weaker. Allow share on another app of the account keeps
the hold by listing the account's apps from the by-account index, which
lags behind writes. A Make private of a brand-new app that races an Allow
share of a different app of the same account can therefore find the new
app missing from the index and lift the hold, so Share can be allowed
for the account's other apps. The new app stays refused throughout. A
record of flagged apps written in the same transaction as each flag,
which would remove the gap, is tracked in
[issue 353](https://github.com/yuric/leverage/issues/353).

Response `200 OK`:
`{"app_id": "...", "shared": false, "admin_private": true, "gate_generation": 4}`.
Idempotent: each call raises the generation again, which only ends
cookies, and Share stays off.

### Allow Share again

`POST /admin/v1/apps/{app_id}/allow-share`, with an empty object as the
body.

Clears the app's `admin_private` flag, which Make private set, and its
account's hold once no app of the account, a `removed` one included,
still carries its own flag: each app an admin made private is allowed on
its own. While the hold remains, the owner's Share stays refused for
every app of the account. Share itself stays off until the owner turns it
on. The flag is cleared as Make private sets it, in one transaction on the
name the app has now (HA-28). Response `200 OK`:
`{"app_id": "...", "admin_private": false, "account_held": false}`, where
`account_held` is true while another app's flag keeps the account held.
Idempotent. Unknown `app_id`, or a `removed` one that no longer carries
the flag: `404 not_found`.

### Rename an app

`POST /admin/v1/apps/{app_id}/rename`

An admin's rename of a live app (HA-28, AD-19), made as
[Rename a task's app](#rename-a-tasks-app) makes the owner's, with
`renamed_by` `admin`. An admin's Make private does not refuse it, and the
new name keeps the flag. The account service's web task sends it, and its
worker sends it again, with the same `rename_id`, while the app is busy or
the service could not answer (FR-206).

```json
{ "prefix": "birthday-sam", "rename_id": "6b1f0e2a-3c4d-4e5f-8a9b-0c1d2e3f4a5b", "allow_brand": false }
```

`rename_id` is the account service's ID of this rename, a UUID in lower
case: the app keeps every rename's ID with the name it gave, and a call
with one of them, the last or an earlier one, answers the app as it is,
so a repeated submission never draws a second name. The same ID with
another prefix is no retry and is refused `409 rename_mismatch`.
`allow_brand`, optional, `true` or `false` (absent is `false`): `true`
when the admin allows a part of the prefix to start with a brand
([The name check](#the-name-check)); the account service sends it only
when it is `true`. Anything else is refused `400 invalid_request`. The
owner's rename takes no such field.

Response `200 OK`:
`{"app_id": "...", "name": "birthday-sam-4x7m", "address": "https://birthday-sam-4x7m.apps.example", "previous_name": "pocket-to-do-7k2q"}`.

Refusals: `400 invalid_name` for the prefix; `404 not_found` for an
unknown or `removed` app; `409 app_removed` while it is `removing`;
`409 app_not_live`; `409 app_busy`; `409 rename_limit_reached`;
`409 rename_mismatch`; `404 not_found` while renaming is off;
`403 account_locked` and `403 account_deleted` for the account's state;
`503 unavailable` with `Retry-After: 1` when the app kept changing.

### Take an app down

`POST /admin/v1/apps/{app_id}/take-down`, with an empty object as the
body.

Removes the whole app as Remove app does with `grant_id` null. Response
`202 Accepted` while it runs, `200 OK` once it is `removed`:
`{"app_id": "...", "state": "removing"}`. Idempotent; the account service
repeats it until `200`, and a call 15 minutes after the removal's worker
was started, or the hourly sweep, starts it again, as for Remove app.

### Set an account's state

`PUT /admin/v1/accounts/{account_id}/state`

Delivers Lock and Unlock (FR-184, HA-23).

```json
{ "state": "disabled", "version": 1733047200123 }
```

- `state` is `active` or `disabled`.
- `version` is a positive integer that grows with each change of the
  account's state in the account service, such as the change's time in
  milliseconds. The hosting service applies a state only if its `version`
  is greater than the last one applied, so a late retry of an older Lock
  or Unlock never undoes a newer one.
- `disabled` also turns Share off on every app of the account and raises
  each app's gate generation (FR-098); `active` leaves the apps private.
- The state is written to the name each app of the account has now, listed
  from the names' index and from the apps' records, which a rename just
  before cannot hide, and never to a name an app has left (HA-28).
  The router refuses every request to a disabled account's apps within 60
  seconds, whatever cookie it carries, and the hosting service refuses
  push grants and deploys.

Response `200 OK`, the state now in force:

```json
{ "account_id": "3f6c2a1e-8b4d-4c7a-9e21-5d0b7a6c4f18", "state": "disabled", "version": 1733047200123 }
```

It is the request's state or a newer one. An account being torn down
answers `200` with `state` `tearing_down` or `torn_down`, which the worker
takes as delivered: no state follows a teardown.

Idempotency: safe to repeat; the worker repeats it until it gets `200`.

### Tear an account down

`POST /admin/v1/accounts/{account_id}/teardown`, with an empty object as
the body.

Delivers the teardown request of an account deletion (FR-185, HA-24).
Before it answers, the hosting service durably marks the account
`tearing_down`, in the account record and in the name table entry each of
its apps has now, listed as for Set an account's state (a name an app has
left is not written): from then on every push grant and deploy is refused, a running
deploy stops at its next step, and the router answers its apps' hosts
`404`. Then, each step safe to repeat, it removes each app's route,
function, database and login, images and repository, and files, and its
figures, and marks the account `torn_down`.

Response `202 Accepted` while apps remain, `200 OK` once nothing is left:

```json
{ "account_id": "3f6c2a1e-8b4d-4c7a-9e21-5d0b7a6c4f18", "state": "tearing_down", "apps_left": 1 }
```

The worker takes either as confirmed: the mark is durable once the
hosting service answers. Idempotent: a repeated call answers the current
progress and restarts no finished step. An account the hosting service
has never seen is recorded `torn_down` and answers `200`.

## Calls to the account service

The hosting service calls the account service for three things: checking a
Mac's hosting token, reading an account's live apps limit, and redeeming
a gate code (FR-183). These are new routes of the account service, under
`/hosting/v1/`; they answer only a caller the identity check below accepts,
and anything else `401` with `{"error": {"code": "unauthenticated",
"message": "..."}}`.

### The identity header

No secret is shared (ADR 0030, Between services). With each call the
hosting service sends the header `X-Leverage-Hosting-Identity`, the
standard base64 of this JSON object:

```json
{
  "method": "POST",
  "url": "https://sts.us-east-1.amazonaws.com/",
  "body": "Action=GetCallerIdentity&Version=2011-06-15",
  "headers": {
    "Authorization": "AWS4-HMAC-SHA256 Credential=ASIA.../20261201/us-east-1/sts/aws4_request, SignedHeaders=content-type;host;x-amz-date;x-amz-security-token;x-leverage-audience;x-leverage-nonce;x-leverage-request-digest, Signature=...",
    "Content-Type": "application/x-www-form-urlencoded; charset=utf-8",
    "Host": "sts.us-east-1.amazonaws.com",
    "X-Amz-Date": "20261201T100000Z",
    "X-Amz-Security-Token": "...",
    "X-Leverage-Audience": "leverage-accounts",
    "X-Leverage-Nonce": "<22 characters of base64url>",
    "X-Leverage-Request-Digest": "<hex SHA-256 of the outer request>"
  }
}
```

It is an `sts:GetCallerIdentity` request signed with SigV4 by the
hosting service's role, never sent by the hosting service itself. The
account service accepts the call only when all of these hold:

1. `method` is `POST`, `url` is exactly
   `https://sts.us-east-1.amazonaws.com/`, and `body` is exactly
   `Action=GetCallerIdentity&Version=2011-06-15`;
2. the credential scope in `Authorization` is `<date>/us-east-1/sts/aws4_request`;
3. `SignedHeaders` includes `host`, `x-amz-date`, `x-leverage-audience`,
   `x-leverage-nonce` and `x-leverage-request-digest`;
4. `X-Leverage-Audience` is `leverage-accounts`;
5. `X-Leverage-Nonce` is 128 random bits the hosting service draws for
   each call, in base64url without padding (22 characters), and no header
   with the same nonce has been accepted within the last 5 minutes. The
   account service keeps each accepted nonce for that window, so a
   captured header is good for one call, while two identical calls in the
   same second, each with its own nonce, both pass;
6. `X-Leverage-Request-Digest` is the lower-case hex SHA-256 of the outer
   request's method, path with query, and body, joined by line feeds
   (`POST\n/hosting/v1/sessions/check\n{"session":"..."}`), so a captured
   header cannot be replayed for another call;
7. `X-Amz-Date` is within 5 minutes of the account service's clock;
8. it sends the request, with those headers, to
   `https://sts.us-east-1.amazonaws.com/` (never to a host the header
   names) and STS answers `200` with an `Arn` whose role is one of the
   hosting service's two calling roles,
   `arn:aws:sts::<apps account>:assumed-role/<role name>/<any session>`:
   `leverage-hosting`, for the session check and the limit, and
   `leverage-hosting-router`, for the gate code only. The account and both
   names are configured in the account service, and it answers each route
   below only to the role named for it.

Any failure answers `401 unauthenticated`. STS unreachable answers `503
unavailable`, which the hosting service treats as
`account_service_unavailable`. An address whose calls were refused 20
times within 15 minutes is answered `429 rate_limited`, with
`Retry-After`, without asking STS, until those 15 minutes end; accepted
calls are not counted.

### Check a hosted session

`POST /hosting/v1/sessions/check`, from `leverage-hosting`.

```json
{ "session": "<the hosting token the Mac sent>" }
```

Response `200 OK` for a live hosting token
([Mint a hosting token](#mint-a-hosting-token)):

```json
{ "account_id": "3f6c2a1e-8b4d-4c7a-9e21-5d0b7a6c4f18", "verified": true, "locked": false }
```

`404` with code `session_invalid` for anything else: a token that is not
a hosting token, the native session's own token or an `lht1.` token
included, or one whose signature fails, whose audience is not
`leverage-hosting`, whose 15 minutes are over, or whose session has
ended. The hosting service asks only about a token whose signature,
audience and expiry it has already checked. The account service neither
extends nor records the session because of this check.

### Read the live apps limit

`GET /hosting/v1/accounts/{account_id}/live-apps-limit`, from
`leverage-hosting`.

Response `200 OK` (FR-196, AD-16). The limit is the Hosted apps count of
the account's plan features (its plan, or No subscription when it has no
subscription that is active, payment due or cancelled but not yet ended):
0 when the feature is off and 2147483647 when it is unlimited.

```json
{ "account_id": "3f6c2a1e-8b4d-4c7a-9e21-5d0b7a6c4f18", "live_apps_limit": 1 }
```

An unknown account: `404 not_found`. An `account_id` that is not a
hosted account ID (a lower-case UUID): `400 invalid_request`.

### Redeem a gate code

`POST /hosting/v1/gate-codes/redeem`, from `leverage-hosting-router`.

```json
{ "code": "<one-time code>", "host": "pocket-to-do-7k2q.apps.example" }
```

Response `200 OK`:

```json
{ "account_id": "3f6c2a1e-8b4d-4c7a-9e21-5d0b7a6c4f18", "host": "pocket-to-do-7k2q.apps.example", "role": "owner" }
```

`role` is `owner` or `admin`. The code is single use, valid for at most
30 seconds and bound to the host it was issued for; any other code, a used
or late one, or one for another host answers `404` with code
`code_invalid`.

## The router

The router answers every request to `https://<name>.<apps domain>`,
behind CloudFront (HA-13). This part is the interface browsers and the
account service see.

The router keeps an app's name entry for at most 60 seconds (HA-15),
except a live route, a static site's or a version of the app's
function: that it reads again, with a strongly consistent read, before
every answer. So once a route is withdrawn (a version found running
another image, The deploy object), Share is turned off, the account is
locked or the app is renamed, no request that reads the entry afterwards
calls that version, passes without the gate or reaches the app under the
name it left, whether or not the version's deletion went through. A
request that read the entry just before may still reach it. Only an
answer of no app is kept up to the 60 seconds.

### The gate

A request to a private app without a valid gate cookie (HA-14):

1. A `GET` or `HEAD` that looks like a page visit (`Sec-Fetch-Mode:
   navigate`, or `Accept` naming `text/html`) is redirected `302` to
   `https://accounts.ageoflever.com/hosting/gate?host=<host>&return=<path>`,
   where `return` is the request's path and query, URL-encoded. Any other
   request is answered `401` with `{"error": {"code": "gate_required",
   "message": "..."}}`.
2. The account service signs the visitor in if needed, asks the admin API
   who owns the host, and, when the signed-in account owns it or is an
   admin, issues a one-time code and redirects `302` to
   `https://<host>/.leverage/gate?code=<code>&return=<path>`. Otherwise it
   shows its own refusal. A visit remembered for sign-in is kept for 5
   minutes; a sign-in after that goes to the account page. An admin who
   does not own the app is first shown a page asking to confirm, and only
   its `POST` to `/hosting/gate`, with the form's token, records the open
   (FR-103) and issues the code, so a `GET` from another page records
   nothing.
3. The router answers `/.leverage/gate` itself, never the app. It redeems
   the code with the account service, checks that the answer names this
   host and that `account_id` owns the app or `role` is `admin`, and
   answers `302` to `return` (a path starting with one `/`; anything else
   becomes `/`) with the gate cookie. A bad code answers `403` with the
   gate page.

Every path under `/.leverage/` is the router's; the app never sees one.
A web app's `/events` path is reserved too: there the app receives the
hosting service's own events ([Events the hosting service sends an
app](#events-the-hosting-service-sends-an-app)), so the app cannot serve a
route of its own at that path. The router answers `/events`, `/events/`
and `/events.` followed by anything (`/events.json`), in any case, as it
answers `/.leverage/`, for every method, on shared and private web apps.
A longer path such as `/api/events`, `/events-log` or `/events/x` still
reaches the app. A static site has no events path and serves its own
`/events` files.

The router takes a path only if it starts with `/` and is made of:

- ASCII letters, digits and `-`, `.`, `_`, `~`, `/`, `@`, `:`, `+`, `,`,
  `=`, `!`, `$`, `&`, `'`, `(`, `)`, `*`;
- percent-escapes, `%` and two hex digits in either case, for any other
  byte: a space (`%20`), the bytes of a character outside ASCII
  (`/caf%C3%A9`), brackets (`%5Bid%5D`) and the like.

It answers `400` with a plain page to every other path, before it looks
the app up, whatever the app. So these never reach an app or a file the
router serves:

- a percent-escape of a character that needs none: a letter, a digit,
  `-`, `.`, `_` or `~` (`%41`, `%2E`, `%7E`);
- a percent-escape of a slash (`%2F`), a backslash (`%5C`), a control
  character (`%00` to `%1F`) or `%7F`, and a `%` not followed by two hex
  digits;
- a `;`, a backslash, a space, a control character, a byte outside ASCII,
  or any other character not listed above, written as itself;
- a `.` or `..` segment or a doubled slash: `/a/../b`, `/a/./b`, `/a//b`.

A browser escapes a space and every character outside ASCII before it
sends a path, so an address with a space or an accented letter in its
path arrives in the permitted form and opens. A path that carries a `;`
must send it as `%3B`. The query string is not part of the path and is
passed on as it came. A web app is sent the path as the router took it,
escapes included. For a static site the router decodes the escapes once
to find the file, so `/My%20Doc.pdf` opens the file `My Doc.pdf`. This
applies to every request the router answers: web apps, private static
sites, and the requests for a shared static site that [the
edge](#the-edge) sends to the router. The files of a shared static site
that CloudFront serves from the sites bucket never pass the router and are
not checked this way.

Every app is a subdomain of the same site, so a browser sends the gate
cookie, which is `SameSite=Lax`, with a request one app's page makes to
another. A private app therefore takes a request whose method is not
`GET`, `HEAD` or `OPTIONS` only from its own origin. When the request
carries `Sec-Fetch-Site`, it must be `same-origin`; without it, an
`Origin` it carries must be `https://<host>`. Otherwise the router answers
`403` with a plain page, before it checks the cookie: such a request never
reaches the gate, so one without a cookie gets this `403`, not `401` with
`gate_required`, and the app never sees it. A request with neither
header, from a client other than a browser, goes to the gate as any
other. Reads from other sites pass, so a
link to the app still opens it, and the gate's own flow is all `GET`s. A
shared app has no gate cookie, so the router leaves its writes to the app.

The gate cookie:

```text
Set-Cookie: __Host-leverage-gate=<value>; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=43200
```

Its value is `<payload>.<mac>`, both base64url without padding: the
payload is the JSON `{"h": host, "a": account_id, "r": role, "g":
gate_generation, "e": expiry in Unix seconds}`, at most 12 hours ahead,
and the MAC is HMAC-SHA256 of the payload's base64url text with the
router's key. The router accepts a cookie only for its host, its
generation, before its expiry, while the account is `active`, and for the
owner or an admin. Its format is the router's own and may change.

The router removes every cookie named `__Host-leverage-gate` (names
compared without regard to case) from the `Cookie` header before the app
sees the request, and drops every `Set-Cookie` of that name from the
app's answer, in its headers and in its `cookies` list.

### Answers the router gives itself

| Case | Answer |
| --- | --- |
| A host that names no app, or an app `reserved`, `removing` or `removed`, or a name an app has left (HA-28) | `404`, a plain page |
| An account `disabled` | `403`, a page saying the app is not available |
| An account `tearing_down` or `torn_down` | `404` |
| A `GET` or `HEAD` page visit the app has not answered within 5 seconds | `503` with `Retry-After: 5`, the "Waking up" HTML page, which reloads itself (HA-17) |
| Any other `GET` or `HEAD` not answered within 5 seconds | `503` with `Retry-After: 5`, no body |
| Any other method not answered within 30 seconds | `503` with `Retry-After: 5`, no body |
| An invoke Lambda throttles, as it does beyond the app's reserved concurrency while an instance wakes | The router sends it again, at most twice, after 100 to 300 ms each (a throttled invoke never ran, so any method is safe); a third throttle gets the answer of the three rows above: the app has not answered yet. A timeout is never sent again |
| A request body over 4 MB, or an app's answer over 6 MB | `413` or `502` |
| A static file over 4 MB, which the site unpacker never copies ([Static site caps](#static-site-caps)) | `502`, a plain page; no link to the bucket is ever given |
| A path that does not start with `/`, holds a character or a percent-escape the router does not take, or has a `.`, `..` or empty segment ([The gate](#the-gate)) | `400`, a plain page, for every host the router answers |
| A static path with a segment that starts with `.` (`/.env`, `/.git/config`), or that is not a file of the site | `404`, a plain page |
| A web app's `/events`, `/events/` or `/events.<anything>`, in any case ([The gate](#the-gate)) | `404`, as for `/.leverage/` |
| A private app's request other than `GET`, `HEAD` or `OPTIONS` from another origin ([The gate](#the-gate)) | `403`, a plain page |

The "Waking up" and gate pages show the abuse address (HA-27). The
router's answers to the app's own requests pass through unchanged but for
the gate cookie and `Cache-Control`: no answer of the router may be kept
by CloudFront (HA-15). A private app's answers, and every answer the
router gives itself, carry `Cache-Control: no-store`. A shared app's own
`Cache-Control` is kept for the browser, with `public`, `s-maxage` and
`proxy-revalidate` taken out and `private` put first; an answer without
one, or with `no-store`, carries `no-store`.

### The edge

CloudFront's viewer function runs before every request (HA-13). It copies
the viewer's `Host` into `X-Leverage-Host` for the router. For a `GET` or
`HEAD` to `<name>.<apps domain>` whose name the edge store, a CloudFront
key value store, holds, it serves the file from the sites bucket under the
prefix the store gives, through CloudFront's cache, with no cookie and no
query string; a path ending in `/` gets `index.html`, and a path with an
empty segment or one starting with `.`, or one holding an escaped `.`, `/`
or `\`, goes to the router, which applies its own path rules. Every other
request goes to the router with `X-Leverage-Nonce`, a value of its own,
in its cache key, so no router request is answered from the cache or
joined to another visitor's. The router removes that header before an
app sees the request.

The store holds an app's name only while its name entry is `live`, its
kind static, `shared` true, its account `active` and no admin flag is on
it. The budget's stop leaves the store alone: live apps keep serving
(HA-13). Every write of a name entry
updates the store at once; a withdrawal that fails fails the call, which
is then tried again, and a publish that fails leaves the site on the
router. The hourly figures reconcile the whole store with the name table,
mending each name they find amiss from its entry as it is then, not as
their scan read it, and the hourly job fails when a mend failed. Every
write of the store names the store's current ETag and is checked against
the name entry after that ETag is read: it is made only while the entry
is publishable and names the prefix written. A withdrawal (before it
deletes the name), and a deletion of a site's previous files, change the
store's ETag once the entry has moved, so a write already past its check
fails on its stale ETag, and its next attempt finds the entry moved and
stops; a write that landed before is deleted. A completed withdrawal wins
over every write still in flight, whether or not the name was there. A site's previous files
are deleted only after that change and two looks at the store itself, 60
seconds apart, that found it not naming them; a look that fails keeps
them. So the edge never serves files that are gone. That a write with a
stale ETag always fails rests on the key value store's documented
behavior and has not been tried on AWS.
A file from the bucket carries `Cache-Control: public, max-age=60` for
the browser. A WAF rate rule limits each address to `WafRateLimit`
requests in 5 minutes (1,000 by default), shared static sites and the
router alike.

## Events the hosting service sends an app

The generated `web_app` stack runs behind the Lambda Web Adapter, which
passes a non-HTTP event to the app as `POST` to its pass-through path,
`/events` (the adapter's `AWS_LWA_PASS_THROUGH_PATH` default), with the
event as the JSON body (FR-171, HA-2). The hosting service sends two:

| Event | Body | When | The app must |
| --- | --- | --- | --- |
| Migrate | `{"leverage": "migrate"}` | Once per deploy, to the new version before its health check | Run its migrations and, when they are done, answer with the body `{"leverage": "migrate", "status": 200}` |
| Warm | `{"leverage": "warm"}` | Once a week, to the live version | Answer 2xx without touching the database |

The adapter hands the hosting service only the body of the app's answer
to a pass-through event, not its status (measured in the spike): an empty
body arrives as `null` whatever the status. So the migrate step counts the
migrations as done only on the body `{"leverage": "migrate", "status":
200}`, exactly, or an answer in the function URL response format with a
2xx status and that body. Any other answer, an empty or unreadable one
included, fails the deploy with `migration_failed`.

The path is reserved: no visitor's request reaches `/events`, so an app
cannot serve a route of its own there. The router answers it itself
([The gate](#the-gate)).

The hosting service sets the function's environment: `PORT` and
`AWS_LWA_PORT` to the manifest's port, `AWS_LWA_READINESS_CHECK_PATH` to
its health check path, `AWS_LWA_PASS_THROUGH_PATH` to `/events`, and, for
an app with a database, `DATABASE_URL` as
`postgres://app_<app_id>:<password>@<cluster endpoint>:5432/app_<app_id>?sslmode=no-verify`.
The cluster refuses a connection without TLS. `sslmode=no-verify` is
node-postgres's spelling of libpq's `sslmode=require`, TLS without a check
of the server's certificate. node-postgres reads `sslmode=require` as a
full check against Node's own certificate store, which lacks the RDS
authority, so with it every connection failed (the spike, `pg` 8.13.1).
A static site's image holds its files under `/site/`; the hosting service
copies them from the image and serves them, `index.html` for a path
ending in `/`.

## Error codes

| Status | Code | Meaning |
| --- | --- | --- |
| 400 | `invalid_request` | The body is not JSON, has an unknown or missing field, or a value of the wrong shape |
| 400 | `invalid_name` | A rename's prefix is not one HA-28 allows |
| 401 | `session_invalid` | The bearer is not a live hosting token of the account service |
| 401 | `unauthenticated` | An admin API call with no usable IAM identity, or an account service call that fails the identity check |
| 401 | `gate_required` | A non-page request to a private app without a valid gate cookie |
| 403 | `forbidden` | The calling role may not make this admin call |
| 403 | `account_unverified` | The account's email is not verified |
| 403 | `account_locked` | The account is disabled (HA-23) |
| 403 | `account_deleted` | The account is being torn down or was (HA-24) |
| 403 | `app_limit_reached` | A new app over the account's live apps limit (HA-18) |
| 403 | `name_limit_reached` | A new app over the account's new app names for the UTC day (HA-30) |
| 403 | `web_app_places_full` | A new web app while every web app place the Lambda quota leaves is taken |
| 403 | `budget_reached` | A push grant or a new deploy while the budget's stop holds, at the apps account's cost bar (HA-13, HA-21) |
| 404 | `not_found` | No such grant, deploy, app or account for this caller |
| 404 | `grant_not_found` | Remove app with a `grant_id` that names no grant of the task's app, which is there |
| 409 | `binding_mismatch` | The task's app is bound to another `action_id` |
| 409 | `stack_changed` | The manifest's stack differs from the app's |
| 409 | `grant_expired` | The grant's `expires_at` has passed |
| 409 | `grant_superseded` | A newer grant for the app was issued, or a Waive revoked the grant before its deploy |
| 409 | `digest_mismatch` | The digest differs from the grant's |
| 409 | `image_not_found` | The app's repository has no image with the grant's digest |
| 409 | `app_not_live` | Share or a rename of an app not `live` |
| 409 | `app_removed` | The app was taken down |
| 409 | `admin_private` | Share on, or the owner's rename, while an admin's Make private holds |
| 409 | `app_busy` | A rename while a deploy of the app is queued or running (HA-28) |
| 409 | `rename_limit_reached` | A rename of an app renamed 20 times (HA-28) |
| 409 | `rename_mismatch` | A rename's `rename_sequence` or `rename_id` that the app already applied with another prefix (HA-28) |
| 413 | `too_large` | The request body is over 16 KiB |
| 429 | `rate_limited` | Too many calls from this address (the control API counts an IPv6 address by its /64); retry after `Retry-After` seconds |
| 500 | `internal` | An error in the hosting service; the message is hidden |
| 502 | `account_service_unavailable` | The account service could not be asked |
| 503 | `unavailable` | The hosting service cannot serve now; retry after `Retry-After` seconds |

A client retries `429`, `500`, `502` and `503` with backoff; every other
error is final for that request.
