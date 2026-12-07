# 0052. The hosting service's events carry a per-app token

Status: Proposed

Proposed on 7 December 2026, in a delegated run. It waits for the owner. An
overnight ruling by the orchestrator, under the owner's delegation, approved
the design; the owner confirms it ([question 73](../IMPLEMENTATION.md#questions-for-the-owner)).

## Context

A web app runs in its own Lambda function behind the AWS Lambda Web Adapter
0.9.1, pinned by digest (`AppManifest.swift:78-81`). The hosting service
sends the function two events of its own, migrate once per deploy and warm
once a week (`app_events.rb:10-13`; ADR 0030, Waking and warm invokes). The
deployer sets `AWS_LWA_PASS_THROUGH_PATH` to `/events` in the function's
environment (`deployer.rb:658-662`), as the generated Dockerfile does in the
image (`AppManifest.swift:120-121`). The adapter therefore hands each event
to the app's port as `POST /events` with the event as the body. The deployer
sends migrate and waits for the answer (`deployer.rb:466-474`); the jobs
function sends warm without waiting (`jobs.rb:84-91`).

The image's entry point is Leverage's events front, a small Node program the
Mac app writes into every web app's image (`AppManifest.swift:125-129`,
`eventsFront` at 136-175). It answers the hosting service's events itself
(`AppManifest.swift:158-166`). Every other request goes to the app, which the front starts with its own
environment (`AppManifest.swift:141`).

A visitor's request reaches the same function by another route: the router
turns it into an HTTP event and invokes the app's live version
(`router.rb:166-172`), and the adapter sends it to the app's port at the
visitor's path. To the front, both arrive as a request on its port. Nothing
in the request it receives says which route it came by, so keeping
visitors' requests away from the events handler rests on how the router
decides which paths reach an app (`router.rb`): one layer, at a distance
from the handler.

A later change to the router or the adapter, or a second way into the app
function, would leave the handler without a check of its own. A second,
independent check belongs in the front itself, and it needs something a
visitor's request cannot carry: a credential only the hosting service
holds.

The credential cannot be a request header. The adapter builds the
pass-through request itself and the invoker's own headers never reach it:
`lambda_http` 0.14.0, the version the adapter's lock file pins, gives a
pass-through request a `Content-Type` and the X-Ray trace header only
(`lambda-http/src/request.rs:349-366` at tag `lambda-http-0.14.0`), and the
adapter adds two context headers of its own (`src/lib.rs:356-368` at tag
`v0.9.1`). So the credential has to be in the event body, which the adapter
passes through unchanged.

## Decision

1. **Each web app has its own events token.** It is 32 random bytes,
   base64url-encoded, made the same way as the database password
   (`deployer.rb:378`). It is kept on the app's record in the hosting
   service's table, written once with a condition that it is absent, so two
   deploys of one app agree on it, and kept across deploys. A deploy of an
   app made before this change writes it on that deploy.

   A random token on the record is chosen over one derived from a service
   key and the app id. Deriving needs a new secret in the deploy and jobs
   functions, which today hold none (only the router reads a key,
   `handlers.rb:34-44`), and rotating that key changes every app's token at
   once. A random token needs no new secret and no new permission, and one
   app's token can be replaced without touching any other. Its cost is a
   secret in the table: the record's readers are the service's own roles,
   and every admin and control answer names its fields one by one
   (`admin_api.rb:120-127` and `211-220`; the control API's answers are
   built by `Views.app` and `Views.deploy`, `control_api.rb:539-558`, or
   from named fields), so a new field reaches no answer unless one adds it.

2. **Replacing a token is an operator step, not a schedule.** The operator
   writes a new token on the record and the app is deployed again; the
   redeploy must start after that write. The new
   version's environment and migrate event carry the new token. Until then
   the live version holds the old one and refuses the weekly warm event with
   400. That costs nothing that matters: the warm invoke's purpose is to run
   the function, which it still does, and no migrate event goes to a
   version that is already live. The earlier version that stays live after
   a Waive (HA-11) holds the token of its own deploy, with the same effect.

3. **The deployer puts the token in the function's environment** as
   `LEVERAGE_EVENTS_TOKEN`, beside `AWS_LWA_PASS_THROUGH_PATH`, and **in the
   migrate event's body** as `token`, beside `leverage`. The jobs function
   reads the token from each live web app's record and puts it in the warm
   event's body the same way. A warm event to an app whose record has no
   token yet carries none, as today; an old front ignores the field anyway.

   **One value per app, across racing and resumed deploys.** The deployer
   generates a token only when the record has none, and writes it with a
   condition that the field is absent. A deploy whose write loses re-reads
   the record with a strongly consistent read and uses the stored token; a
   redelivered deploy finds the token already there and never generates a
   fresh one. Within a deploy, `function_configuration` and the migrate
   event carry the same value. Deploys resume across workers: a redelivery
   skips `record_version` once the version is recorded
   (`deployer.rb:710`), and what a worker held in memory, as it holds the
   database password (`deployer.rb:378`, `963`), is gone. So `step_migrate`
   never relies on memory: it reads the token from the published version's
   own environment, as `DatabaseUse` reads `DATABASE_URL` from a version
   (`database_use.rb:58`), and sends exactly what that version holds. If
   that environment cannot be read, the step fails as `migration_failed`
   and sends no event. If it holds no token, the version was published
   before this change and its front has no token to check, so the event
   goes without one, as today. Replacing the token during a deploy does not
   change that deploy: the version keeps the token it was published with,
   and the migrate event carries that same token. The new token takes
   effect on the next deploy that starts after the operator's write
   (item 2).

4. **The front checks the token before it does anything.** When
   `LEVERAGE_EVENTS_TOKEN` is set and not empty, the front compares the
   body's `token` with it in constant time (Node's `crypto.timingSafeEqual`
   over equal-length digests of both, so a wrong length takes the same
   time). If the field is missing, not a string or wrong, the front answers
   400 with an empty body, runs nothing and forwards nothing to the app.
   Only then does it read `leverage`. Its answers carry no part of the
   token; the migrated answer stays exactly the body the deployer accepts
   (`app_events.rb:29-45`). When the variable is unset or empty, the front
   behaves as today, so a new image under an older hosting service still
   deploys.

5. **The token is kept out of logs and away from the app as far as the
   platform allows.**
   - The hosting service never logs an event body, a function's
     environment or the token; tests assert that no log line, deploy record
     or error carries it. The router never sees it.
   - The front reads the variable once at start and removes it from the
     environment it gives `npm start` and `npm run migrate`, so the app's
     `process.env` (or its language's equivalent) does not hold it. The
     front never writes the body or the token to its output.
   - It is still in the function's configuration, readable by whoever may
     read the function's configuration in the apps account (the service's
     own roles and the operator), encrypted at rest by Lambda as every
     variable is.
   - The app's code runs in the same sandbox as the front and the adapter,
     so code that goes looking can find it in the process table of the
     sandbox. That is accepted: the token keeps visitors out of the events
     handler; it does not separate an app from itself. An app's own code
     already holds the app's database login and can run its own migrations.

6. **What an app author's code sees: nothing new.** The app never receives
   `POST /events` (the front answers it), its environment does not hold the
   token, and its `migrate` script is run as today. The Mac app writes the
   Dockerfile and the front into every image
   (`mac/Sources/LeverageHelper/HostedApps/HostedApps.swift:396`), so an
   author who builds through Leverage changes nothing.

   An image built before the new front is the exception. Its front passes
   its whole environment to `npm start` and `npm run migrate`
   (`AppManifest.swift:141`, `152`), so once the hosting service ships,
   such an app's environment holds `LEVERAGE_EVENTS_TOKEN`. Because the
   token is written once and kept, it is the same value the new front
   checks after the app's next deploy. That stays within the limit accepted
   in item 5: the app's own code can reach the token in any case, and the
   token is a defence against visitors, not against the app.

7. **The order of release.** The hosting service ships first: an old front
   reads only `leverage` from the body (`AppManifest.swift:163`) and ignores
   the new field and the new variable. Then a Mac build with the new front
   ships. Each app is protected from its next deploy made with that build,
   since the front is baked into its image. Once every live version has been
   deployed again, the deployer may refuse a web app image whose front lacks
   the check. Today the deployer reads no file of a web app's image (the
   layer reader serves static sites, `layer_reader.rb:4-10`), so that is a
   later change with its own decision. It would guard against an out-of-date
   Mac build, not against an image built outside Leverage: whoever pushes
   such an image controls only their own app's front.

## Alternatives considered

1. **The router's path rules alone.** One layer, at a distance from the
   handler it protects, which every later change of the router or the
   adapter has to keep in step. Kept, as the first layer; this decision adds the
   second.
2. **A credential in a header.** The simplest check, and not possible: the
   adapter's pass-through request carries no header the invoker sets
   (Context).
3. **The adapter's own request-context header.** The adapter writes a
   header describing the event's origin on every request it sends, which
   could in principle tell a pass-through event from an HTTP one. It is an
   internal detail of the adapter's serialisation, not a documented
   boundary, and it could change with any adapter upgrade without a test
   here noticing. Not chosen; it could be a third layer later, with a test
   pinned to the adapter's version.
4. **A signed request**, the body signed with a key and a time. It gives
   the same assurance with more machinery: a key in the front, clocks, a
   window, a replay rule. The events carry no data worth binding to a time;
   a fixed per-app token proves the same origin.
5. **Moving the events path under the reserved `/.leverage/` prefix.** The
   router already answers that prefix itself and never forwards it
   (`router.rb:125-126`), so an events path there would fall under the
   rule the router already applies to that prefix. It is complementary, not
   a replacement: it is still the router's one layer. It needs the same
   two-step release, since the path is in the deployer and in every image.
   A possible follow-up.
6. **Turning pass-through off and running migrations another way**, such
   as a separate task with the image, or a migrate step the deployer runs
   against the database itself. It removes the events path, but a separate
   runner needs the app's network, image and database login outside the
   function, and the warm invoke still needs an event the app answers
   without the database (HA-2). Much larger than the problem.

## Consequences

- **App authors:** nothing changes for an app built through Leverage. Its
  `migrate` script, its environment and the requests it receives are the
  same.
- **Hosting service:** the app record gains the token; the deployer writes
  it once, sets `LEVERAGE_EVENTS_TOKEN` and sends it in the migrate event;
  `AppEvents::MIGRATE` and `WARM` become events built with a token; the jobs
  function reads it for each warm event. Tests: `deployer_test.rb` (the
  environment and the migrate body), `jobs_test.rb` (the warm body),
  a test that admin and control answers never carry the field, and a test
  that no log line carries the token.
- **Mac app:** `eventsFront` gains the check and strips the variable from
  the app's and the migration's environment.
  `GeneratedStackTests.swift` gains cases for a right, wrong, missing and
  non-string token, for the variable unset, and for the app's environment.
- **The migration window:** until an app is deployed again from an updated
  Mac build, its live version's front does not check the token, and it
  relies on the router alone; the earlier version that stays live after a
  Waive relies on the router alone too.
- **Docs, when it is built:** the events section of
  [hosting-api.md](../hosted-apps/hosting-api.md#events-the-hosting-service-sends-an-app)
  gains the token field, the variable and the 400 answer.
