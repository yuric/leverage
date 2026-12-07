# 0030. Host apps on Lambda and Aurora in a shared apps account

Status: Accepted

Accepted on 2026-12-01 by Claude as the owner's delegated judge, open to
the owner's override. The owner has not read it yet.

Amended on 2026-12-02 by the owner's own decision: the Organization is
created in the shared account, which becomes its management account. See
[the amendment][amendment].

Amended on 2026-12-03 by the owner's decision: for now, apps live under
`ageoflever.com`, with no separate apps domain and no Public Suffix List
entry. See [the second amendment][amendment-domain]. At the cost bar,
only new apps and deploys stop. See [the third amendment][amendment-budget].

Amended again on 2026-12-03 by the owner's decision: the domain's risks
are accepted for launch. See [the fourth amendment][amendment-risk].

Correction, 2026-12-07 (overnight ruling by the orchestrator under the
owner's delegation; owner confirms): under Pushing and images, the
registry token a grant hands over does not have a 15-minute lifetime. The
hosting service calls ECR's regional `GetAuthorizationToken`, whose token
AWS documents as valid for 12 hours. The hosting service has not measured
it. The grant still binds one digest and is shorter than the token. The hosting service now deletes, hourly,
any image no deploy may still bring live, a failed deploy's among them;
a deploy refuses an image over 1 GiB; and an alarm watches the sum of all
repositories ([HA-29](../hosted-apps/PRD.md#requirements)).

Correction, 2026-12-07 (overnight ruling by the orchestrator under the
owner's delegation; owner confirms): under [Database](#database), the
statement that only the administrator can change the settings on the
login does not hold: PostgreSQL lets a role change its own settings
with `ALTER ROLE … SET`. So the hosting service no longer relies on the role's
two timeouts alone. Once a run the database guard sets
`idle_session_timeout` and `statement_timeout` again on every app login,
and removes either one where it was set for the login in one database
only. In each pass it also ends any app session idle for more than 70
seconds, besides any statement running for more than 30. The decision
is otherwise unchanged.

## Context

[Hosted apps](../hosted-apps/PRD.md) put an app an agent built on
Leverage's AWS, at an address of its own, private until its owner shares
it. The session of 1 December 2026 decided the runtime (one Lambda function
per app with the Lambda Web Adapter, one database per app on Aurora
Serverless v2 PostgreSQL scaling to 0), one shared member account for every
owner's apps in a new AWS Organization, and four walls between apps
(HA-22). The cost bar was 1,000 idle apps under $50 a month; on 2 December 2026
the owner set it to $800 a month for the apps account (HA-21). This
record holds the hosting service's design and its reasons; the PRD's
[proposed answers](../hosted-apps/PRD.md#proposed-answers) link here.
Choices marked "decided by Claude for the owner, 2026-12-01, open to
override" were ruled on by the owner's delegated judge after an adversarial
review. Facts were read from AWS's pages on 1 December 2026; a fact marked
unverified is a spike measurement or a check at build.

## Decision

### Accounts

As amended on 2026-12-02 ([the amendment][amendment]): the AWS
Organization is created in the shared account where the account service
and other projects already run, which becomes its management account.
Service control policies never apply to a management account
([Organizations][orgs-mgmt]), so it runs no Hosted apps workload. A new
member account, the apps account, holds everything below, in us-east-1.
As first proposed, the management account was a new one with no workloads
and the account service's account joined as a member. Policies at the root
deny leaving the organization and closing accounts. Policies on the apps
account deny other Regions, creating internet gateways, NAT gateways and
VPC endpoints except by the infrastructure role, and the guards of
[Network and permissions](#network-and-permissions) and
[Receipts](#receipts).

### Domain

Set aside for now on 2026-12-03 by the owner: apps live at
`<name>.ageoflever.com` ([the amendment][amendment-domain]). The reasoning
below stays, because its four reasons still apply and the owner has not
answered them.

Apps live at `<name>.<apps domain>`, a domain bought for apps alone and
submitted to the Public Suffix List, not under `ageoflever.com` (decided by
Claude for the owner, 2026-12-01, open to override). Four reasons:

- The list may never carry an entry for `apps.ageoflever.com`: its
  maintainers say small projects are "quite likely to be declined", ask for
  more than two years of registration left, and say there is "no way to
  expedite" ([PSL guidelines][psl]).
- Without the entry, one app can set large cookies on `.ageoflever.com`
  that every visitor then sends to `accounts.ageoflever.com`, which can
  make sign-in fail until they clear cookies. The accounts session cookie
  is a `__Host-` cookie (`accounts/config/application.rb`), so it cannot be
  overwritten, but it can be crowded out.
- A harmful shared app would be blocked by browser safe-browsing lists
  under the domain the account service and the site use.
- An app under `ageoflever.com` is same-site with the account service, so
  browsers send the account service's cookies on requests an app's page
  starts, leaving the account service to its own CSRF checks alone.

Until the new domain's entry ships, apps can still set cookies that other
apps receive; the gate's `__Host-` cookie is safe from that, and the router
strips it both ways ([Routing and the gate](#routing-and-the-gate)).

### Network and permissions

App functions, named `app-<id>`, attach to two private subnets of one VPC
with no internet gateway, NAT gateway or VPC endpoint, and one shared
security group whose only outbound rule is TCP 5432 to the cluster's group.
A function attached to a VPC reaches only what the VPC reaches, and Lambda
shares one network interface per subnet and group across functions
([Lambda VPC][lambda-vpc]), so all apps use two interfaces and have no
internet and no route to an AWS API. A Route 53 Resolver DNS Firewall rule
group allows only the cluster's endpoint names, which closes DNS lookups as
a way out; it costs $0.60 per million queries and $0.0005 per listed domain
a month ([Route 53 pricing][r53-price]). Apps have no function URL; only
the router's role may invoke them.

The apps share one execution role with no logs permission, so apps write no
logs, and an explicit deny on every action when `lambda:SourceFunctionArn`
is present, which Lambda adds to calls from function code and to its own
log writes ([source function ARN][lambda-source-arn]). It keeps only the
network interface actions, which Lambda makes without that key. Credentials
read from the function's environment are therefore useless; whether the key
still applies when they are used outside AWS is unverified (spike
measurement 6).

Organization policies on the apps account guard the placement, so that even
the hosting service's own role cannot put an app outside the network
(HA-25): Lambda's `lambda:VpcIds`, `lambda:SubnetIds` and
`lambda:SecurityGroupIds` condition keys ([Lambda VPC][lambda-vpc]) refuse
`CreateFunction` and `UpdateFunctionConfiguration` on `app-` functions
outside the apps' VPC, subnets and group; function URL actions are refused
except on the hosting service's own functions (the router, the control API
and the admin API); `AddPermission` is refused on `app-` functions; and the
hosting role may pass only the app execution role, to Lambda.

### Database

One Aurora PostgreSQL Serverless v2 cluster, 17.4 or later, minimum 0 ACU,
maximum set by the database stack's `MaxCapacity`, which defaults to 2 ACU
and allows 1 to 2, 300 seconds to auto-pause, with the Data API on. The paused
cluster bills storage only ([Aurora auto-pause][aurora-pause]). One cluster
for all apps: any app in use keeps it awake, at least 0.5 ACU × $0.12 × 730
hours = $43.80 a month ([Aurora pricing][aurora-price]), but more clusters
would each add their own cost when woken. The 2 ACU cap bounds a month
awake at about 2 × $0.12 × 730 = $175 until the spike measures real use;
a CloudWatch alarm on `ServerlessDatabaseCapacity` fires after 3 hours
awake, and a monthly budget, $50 as first written and $800 by the owner's
decision (see [the third amendment][amendment-budget]), at 100 percent
spent stops new apps and new deploys while live apps keep serving
([Routing and the gate](#routing-and-the-gate)), and spend alerts go out
at $100, every $40 through $780 and $800. With a minimum of 0 the cluster never allows
more than 2,000 connections, and fewer at a lower maximum
([Aurora capacity][aurora-capacity]).

The cluster has no IAM roles, so the extensions that reach S3 or Lambda
have nothing to act with, and `rds.allowed_extensions` lists only
`plpgsql`, `pgcrypto`, `citext` and `uuid-ossp`, keeping out `dblink` and
`postgres_fdw`, which open connections from the database.

The hosting service makes each app's database and login through the RDS
Data API with the administrator secret. It computes a SCRAM-SHA-256
verifier and sends only that; the plain password goes only into the
function's encrypted environment. Every deploy, before the function is made
or changed, re-runs the whole grant script, each statement safe to repeat:
the role and database if absent, `REVOKE ALL ON DATABASE app_<id> FROM
PUBLIC`, `REVOKE CONNECT` on `postgres` and `template1` from `PUBLIC`, and
the settings below. The login is not in `rds_superuser` and has no
`CREATEDB` or `CREATEROLE`. Whether the Data API runs `CREATE DATABASE`
outside a transaction is unverified (spike measurement 4).

Each login has:

- `CONNECTION LIMIT 5`, with the function's reserved concurrency of 2 and
  one connection per environment; reserved concurrency costs nothing but
  counts against the account's quota, of which 100 must stay unreserved
  ([reserved concurrency][lambda-reserved], [Lambda quotas][lambda-quotas]);
- `idle_session_timeout` of 60 seconds, on the login, so a frozen, warm
  environment's connection closes; Aurora does not pause while any user connection is
  open ([Aurora auto-pause][aurora-pause]);
- `temp_file_limit` of 256 MB, which the login cannot change in its session;
- `statement_timeout` of 25 seconds, set on the login, which the login
  can override for its session, so a guard that
  runs each minute only while `ServerlessDatabaseCapacity` shows the
  cluster awake, in four passes 14 seconds apart, ends any app statement
  running over 30 seconds;
- a size limit of 1 GB, with the size read as in [Figures](#figures).
  Closing a full database means its login's connection limit becomes 0
  and the login's sessions are ended, in that order, until the size is
  under the cap again. The hosting service then also sets the database
  `default_transaction_read_only` and revokes `CONNECT, CREATE,
  TEMPORARY` on it from the login, best effort: each is tried, and a
  failure is logged, not raised, because the login owns its database and
  can undo both, with `SET` in its session or as the owner. The guard
  closes each full database on its own, so one failure never stops the
  others.

The settings are on the login (`ALTER ROLE … SET`), which only the
administrator can change, and no longer on the database: the login owns its
database, so a setting there protects nothing, and a deploy must never fail
on one (decided by Claude as the owner's delegated judge, 2026-12-02, open
to override). Whether the administrator, a member of `rds_superuser`, can
set a login's connection limit, end its sessions, and set and revoke on a
database the login owns is spike measurement 4.

Two limits are known. A database can pass 1 GB before it is closed: the
guard reads sizes once a minute and only while the cluster is awake, so an
app can write for up to a minute past the cap, and more while the size
cannot be read. And nothing caps one app's CPU: one busy app can hold the
cluster at its `MaxCapacity` and slow every other app's database.

No RDS Proxy: it costs money idle and keeps the cluster from pausing
([Aurora auto-pause][aurora-pause]). The Data API is for the hosting
service's own statements; apps keep plain Postgres, as on the Mac.

### Waking and warm invokes

AWS says a resume "might be approximately 15 seconds", and an instance
paused more than 24 hours can be in "a deeper sleep" taking "30 seconds or
longer" ([Aurora auto-pause][aurora-pause]). If the spike's deep wake misses
the 30-second bar, the hosting service connects to the cluster once a day,
about $1 a month (unverified until the spike shows how long a wake lasts).
It missed it: the database took about 75 seconds to answer after 24.1
hours paused in the spike (3 December 2026), where the app's first request
failed when its own connect gave up at 18 seconds, and 113 seconds after
about 30 hours on the deployed service (5 December 2026). So the daily
connection is built: `leverage-hosting-wake-database` sends one Data API
statement at 04:00 UTC each day and logs how long the answer took. A pause
therefore lasts less than a day, though the one after the wake itself ends
only minutes short of a day. It shortens no ordinary resume, and an app that answers an
error while the cluster resumes still shows that error: HA-17 covers only
a request the app has not answered. Whether every wake is then under 30
seconds is not measured.

A VPC function idle long enough becomes Inactive; its next invocation fails
and it can take minutes to come back ([Lambda VPC][lambda-vpc], [function
states][lambda-states]). Whether that happens when other functions share its
network interface is unverified. The hosting service therefore invokes every
app once a week, all in one hour, with an event the Web Adapter passes to
the app's events path ([Lambda Web Adapter][lwa]). The generated stacks
answer that path without the database, connect only when a request first
needs it, and run migrations only on the hosting service's migrate event
(HA-2), so neither a start nor a warm invoke wakes the cluster.

### Routing and the gate

A router function, one Lambda function outside the VPC, behind one
CloudFront distribution with a wildcard certificate, reads the name table
in DynamoDB with a 60-second cache. Each name table
entry carries its account's state, so the router checks a lock on every
request at no extra cost. The router answers the reserved path
`/.leverage/gate` itself, exchanges the code there, removes the gate cookie
from every request before the app sees it, and drops any `Set-Cookie` of
that name from the app's answers. The gate cookie lasts at most 12 hours and
carries the app's gate generation, which Make private and Lock raise.

A CloudFront Function could not do this: it can make at most one network
call, of at most 1 second and 10 KB ([CloudFront quotas][cf-quotas]), too
little for the code exchange, and it cannot wait 5 seconds and then answer
"Waking up". CloudFront cannot sign POST requests to a Lambda function URL
with origin access control unless the browser sends the body's hash
([Lambda origin access][cf-oac-lambda]), which browsers do not, so the
router's function URL is public and refuses any request without a secret
header that CloudFront adds. The name table is in DynamoDB, not on the
shared cluster, so serving a page never wakes the cluster.

Requests are capped at 60 seconds, the app function's timeout; the router
answers every request within 30 seconds, HA-17's longest wait; and
CloudFront's origin response timeout is 45 seconds, inside its 1 to 120
second range ([CloudFront quotas][cf-quotas]), so CloudFront cuts a request
only if the router itself fails (decided by Claude for the owner,
2026-12-01, open to override). A buffered answer is at most 6 MB each way
([Lambda quotas][lambda-quotas]), hence HA-13's 4 MB static file limit:
a larger file is refused at deploy.

A shared static site is served from CloudFront's cache (gate 1; decided
by Claude as the owner's delegated judge, 2026-12-02, open to override).
The distribution has a second origin, the sites bucket behind origin
access control. A CloudFront Function on every viewer request reads the
host's name from a CloudFront key value store, which holds a name only
while its app is live, static, shared, of an active account and not made
private by an admin, and then sends the `GET` or `HEAD` to the bucket
under the site's prefix. Every other request goes to the router with a
header of its own in the cache key, so no router request shares a key
with another; the router marks every answer so CloudFront never keeps it
(`no-store`, or `private` for a shared app's own caching), because the
cache key holds no cookie. Every write of a name entry updates the store,
and the hourly figures reconcile it. A private app is never cached.

A WAFv2 web ACL on the distribution, in us-east-1 as CloudFront requires,
limits each address to `WafRateLimit` requests in 5 minutes (1,000 by
default). The router's reserved concurrency (`RouterConcurrency`, 50)
caps every app's visits together, so one busy app slows the others.

At all of the monthly budget spent, AWS Budgets publishes to a topic
whose function records a stop, and the control API refuses new apps and
new deploys until the owner removes the record
([the third amendment][amendment-budget]). Live apps keep serving and
billing: nothing is withdrawn from the key value store and no function is
throttled.

The worst case is not bounded by these. One address may fetch the largest
file, 4 MB, about 3.3 times a second under the WAF rule: about 50 GB an
hour, about $4.30 an hour at $0.085 a GB, and about $6 an hour through the
router's 6 MB answers. Addresses add up: the router path tops out near 50
concurrent answers of 6 MB, about 1 TB an hour (about $90) if each answer
takes a second and more if answers are quicker, and the cached path has
no ceiling of ours. The
budget's stop ends neither, and AWS Budgets reads spend only a few times a
day, so its alerts can come hours, up to about a day, after a figure is
passed.

### Figures

The router writes one line per request to CloudWatch Logs with the app, the
status, whether it was a page view or woke the app, and a visitor key: the
hash of the address and browser with a salt that changes weekly, so no
address is kept. An hourly job runs a Logs Insights query and writes each
app's figures for AD-7: views, wake-ups, server errors and the last visit
from the lines; visitors in the last 7 days as distinct keys, so a visitor
whose visits straddle the weekly change counts twice; the image's size from
ECR; the database's size with `pg_database_size` only while
`ServerlessDatabaseCapacity` shows the cluster already awake. CloudFront's
logs could not tell which app answered or that a request woke it.

### Receipts

The hosting service signs receipts with an asymmetric P-256 key in AWS KMS
whose private half never leaves KMS; $1 a month per key and $0.15 per
10,000 signatures ([KMS pricing][kms-price]). The current and the next
public keys are shipped in the contract, so the local API checks a receipt
with no call outside the Mac, whose one outside call stays the workspace
grant ([Architecture](../ARCHITECTURE.md#api)). A receipt names its key and
binds the app's address, the digest, and the action, task and workspace IDs
of the push grant. Rotation: a release carries the next key, the hosting
service switches to it, and a later release adds a new next key; a receipt
is checked once, when recorded.

The private key cannot leak, so the threats are the service's own. Anyone
allowed `kms:Sign` can sign a false receipt: the key policy allows it only
to the deploy role, and a monthly check compares CloudTrail's signatures
with the deploys. Anyone allowed to disable the key or schedule its deletion
stops every deploy from finishing: an organization policy refuses both
except to the break-glass role. After misuse the key is retired as in a
rotation, and false receipts stay checkable until owners install the
release without it; Mac updates are owner-initiated
([ADR 0027](0027-owner-initiated-mac-updates.md)).

### Between services

The hosting admin API is a function URL with IAM authentication whose
policy allows only two roles of
[ADR 0028](0028-host-the-account-service-with-a-web-task-role.md): the web
task role, for the admin page's reads, Make private, Allow share and Take
down; and the
worker role, which delivers account states, Lock and Unlock, and teardown
requests as it delivers mail requests today
(`accounts/app/models/account_mail_request.rb`), retrying until confirmed.
On a teardown the hosting service marks the account first, so an earlier
push grant is refused at its next step, then removes routes, functions,
databases and logins, images and files, each step safe to repeat.

The other way, the hosting service signs an `sts:GetCallerIdentity` request
with its role and sends it with each call: the code exchange, the live apps
limit and the check of the hosting token a Mac sends for a push grant, which
the account service mints from the Mac's hosted session so that the session
itself never reaches the hosting service. The account service signs each
hosting token with an ECDSA P-256 key whose private half only it holds; the
hosting service holds the public halves, at most two so the key can be
rotated, and checks a token's signature, audience and expiry before it
calls the account service at all, so a forged or random bearer costs no
call. Only a validly signed token is checked for a live session (decided by
Claude as the owner's delegated judge, 2026-12-02, open to override). The request
carries a header naming the account service as its audience, among the
signed headers, and the account service sends it only to
`sts.us-east-1.amazonaws.com`, with `us-east-1` in the signature's scope,
never to a host the request names, and accepts the call only if STS answers
with the hosting service's role. This is the pattern of HashiCorp Vault's
AWS authentication ([Vault AWS auth][vault-aws], not reread). No shared
secret is stored or rotated.

### Hosting service

A new code unit, `hosting/`, in Ruby like the account service, run as
Lambda functions outside the VPC: the control API at its own host, which
issues push grants and starts deploys and teardowns; the deploy and
teardown workers, which run each as steps safe to repeat and sign
receipts; the site unpacker, which alone reads a static site's image
layers; the admin API; the router; and the scheduled jobs named above. The
control API's role has no Data API, no database secret and no invoke on
app functions; the admin API and the jobs hold those under a role of their
own. The router and the control API have reserved concurrency, and the
control API limits each address's calls. Its records, the name table and
the figures are DynamoDB tables in the apps account.

The control API's narrowed role still carries risk, recorded here as
accepted (decided by Claude as the owner's delegated judge, 2026-12-02,
open to override). It may write the records and the name table, and invoke
the deploy and teardown workers. Code running as that role, through a bug
or a leaked credential, could write a grant and a deploy and start the
worker on them, point a name entry, which the router and the edge serve,
at any app's version or site, or start a teardown of any app. The deploy
worker narrows the first: before any step it checks the deploy against its
grant and the app (the grant names the deploy, the app, the account and
the digest, the app's action, task and workspace match, and the deploy
began before the grant expired), so a record changed on its own is refused,
but a grant and deploy written whole are not told apart from real ones.
DynamoDB's condition keys cannot narrow this per item: `dynamodb:LeadingKeys`
limits the shape of a key, and nothing ties an item to the account whose
token the call carried. A forged deploy runs only an image in that app's
own repository, but the role may take the push role and push one there.
Its receipt names an action the owner's Mac never asked for, so no Mac
records it, but the image still goes live at the app's address.

### Pushing and images

Each app has an ECR repository of its own, so a push grant reaches one
app's images. For a grant, the hosting service takes a 15-minute role
session limited to pushing to that repository and gives the helper an ECR
global token from it with a 15-minute lifetime; a global token can be as
short as 5 minutes, where a regional one lasts 12 hours
([ECR authentication][ecr-auth]). It deploys only the approved digest, so
another image pushed with the token runs nowhere. A new version runs as a
new function version beside the live one, and the router moves to it only
after its health check passes. The repository keeps the live digest and,
during that time, the previous one: deleting an image a function version
uses makes the function Inactive ([function states][lambda-states]), so the
old version is deleted before its image. Images cost 10 cents per GB-month
in ECR ([ECR pricing][ecr-price]).

## Alternatives considered

- **A Fargate service per app**, costed in the session at about $270 a month
  for 1,000 idle apps, mostly load balancers and their addresses.
- **Lambda Web Functions**, launched in October 2026, run an HTTP server
  without the adapter. They are billed for memory while an environment runs,
  between requests included ([Lambda pricing][lambda-price]); but an idle
  Web Function may have no environment at all and then cost nothing, which
  is not documented either way. CloudFront has a separate origin access
  setup for Web Function origins ([Web Function origins][cf-oac-lambda-web]),
  which may not need the body hash that rules out origin access control for
  a function URL. Either fact could remove a reason for the router's secret
  header or for Lambda functions over Web Functions. Spike measurement 13
  measures both, and decides it; until then the per-app Lambda function
  stays (decided by Claude for the owner, 2026-12-01, open to override).
- **A CloudFront Function with a key-value store** as the router, ruled out
  in [Routing and the gate](#routing-and-the-gate). It only chooses the
  origin for a shared static site, which needs no gate.
- **RDS Proxy**, ruled out in [Database](#database).
- **VPC interface endpoints or a NAT gateway**, which would give apps a way
  out and cost money idle.
- **A cluster per app**, which would multiply the cost of waking.
- **The hosting service's records on the shared cluster**, which would wake
  it for every page.
- **One ECR repository for all apps**, which would let a push grant reach
  every app's images.
- **Apps under `apps.ageoflever.com`**, ruled out in [Domain](#domain).

## Consequences

The cost of 1,000 idle apps, and of a month with 10 of them in use,
measured against the owner's $800 a month bar (HA-21), is priced in
[answer 10 of the PRD](../hosted-apps/PRD.md#proposed-answers). The apps
account's Lambda concurrency quota must be raised to about 2,200 before
1,000 apps. One busy app slows the others' database; 168 apps at 5
connections can be busy at once. Requests last at most 60 seconds and
answers at most 6 MB. Apps have no logs to debug with. Every login can read
the names of other databases and roles in the shared catalogs, and
`pg_stat_activity` shows every session's role, database and state, though
not another role's query text, so names carry an opaque ID and nothing
about the owner.

The web task role and the worker role of ADR 0028 each gain calls to the
hosting admin API, which changes their scopes and needs an ADR superseding
ADR 0028 when it is built. [ADR 0031](0031-the-account-service-roles-call-the-hosting-admin-api.md)
does this by amending ADR 0028's role scopes only; ADR 0028 stays
Accepted. Three more things are declared at build:
DynamoDB, a new persistence mechanism, in the cross-cutting mechanisms
table (AR-006); the Lambda Web Adapter's pinned version and its license in
the dependencies (AR-004); and `hosting/` in the allowed dependency
directions (AR-005). The spike in the Hosted apps document can still reject
the runtime.

## Amendment, 2026-12-02: the shared account is the management account (owner's decision)

On 2 December 2026 the owner, asked directly, decided to create the AWS
Organization in the shared account, where the account
service and other projects already run, which then becomes the
Organization's management account, and to deploy as root. This replaces
two points of [Accounts](#accounts): there is no new management account,
and the account service's account does not join as a member. Everything
else in Accounts stands: a new member account, the apps account, holds
everything Hosted apps runs, in us-east-1, and the policies at the root
and on the apps account are as written.

The guard gap, stated plainly: service control policies never apply to the
management account ([Organizations][orgs-mgmt]). None of the guards of
[Accounts](#accounts), [Network and permissions](#network-and-permissions)
or [Receipts](#receipts) binds the shared account. The management account
therefore runs no Hosted apps workload: no app function, router, hosting
function, database, receipt key, table or bucket. The apps live only in
the apps member account, which the service control policies bind. The
account service and the other projects already in the shared account stay
outside the guards, as they are today; this amendment neither adds nor
removes a guard for them.

Root use is the owner's choice and is recorded here. The owner signs in to
the shared account as its root user to create the Organization and deploy
the organization stack. Work inside the apps account is unchanged: an IAM
administrator there, as
[the operator guide](../../infra/hosted-apps/README.md#provisioning-order)
says.

## Amendment, 2026-12-03: apps live under ageoflever.com (owner's decision)

On 3 December 2026 the owner, asked where apps should live, decided: "lets
use ageoflever.com for now `<appname>.ageoflever.com`". For now, apps live
at `<name>.ageoflever.com`. This sets aside [Domain](#domain), which chose
a domain bought for apps alone and submitted to the Public Suffix List. The
buying of that domain and the submission are deferred, not ruled out. The
owner deferred renaming an app the same way ("Forget about renaming for
now"). Renaming by the user and in the admin page is wanted backlog.
Leverage chooses each name for now (HA-26), and the service's own hosts
stay reserved.

Open risk, waiting for the owner. Domain's four reasons still apply under
`ageoflever.com`, and the owner has not answered whether to accept them:

- An app can set cookies for `.ageoflever.com` that every visitor sends to
  `accounts.ageoflever.com`, which can make sign-in fail until they clear
  them. The accounts session cookie is a `__Host-` cookie, so it cannot be
  overwritten, but it can be crowded out.
- Apps can set cookies that other apps receive, until a separate domain
  with a list entry replaces this choice. The gate's `__Host-` cookie stays
  safe from that, and the router still strips it both ways.
- A harmful shared app can put the domain that the account service and the
  site use on browser safe-browsing lists.
- An app is same-site with the account service, so browsers send the
  account service's cookies on requests an app's page starts, leaving the
  account service to its own CSRF checks.

How the wildcard record and certificate for `ageoflever.com` sit beside the
records already in that domain is settled when the stacks are deployed.

## Amendment, 2026-12-03: at the cost bar, only new apps and deploys stop (owner's decision)

On 2 and 3 December 2026 the owner set the cost bar at $800 a month and,
asked what happens there, chose "Stop new apps only". The decision is
closed. At the bar the hosting service refuses new apps and new deploys.
Apps already live keep serving, and spend can pass $800. This replaces the
budget stop first built, which took every app offline;
[Routing and the gate](#routing-and-the-gate) describes the stop as
rebuilt to this decision. Alerts: from $100, one email every $40 through $780, then one
at $800, 19 in all, and none beyond $800. They go to several recipients
by email and, through a forwarder the owner runs, by SMS.

Open risk, recorded and not closed: nothing in the product caps what live
apps cost, and AWS Budgets reads spend hours late. A flood of traffic can
pass $800 before any alert or refusal. No figure in this record or in the
operator guide is a maximum. The infra README's Budget stop describes the
stop and the alerts as built, and what to do by hand when spend passes
$800.

## Amendment, 2026-12-03: the domain's risks are accepted for launch (owner's decision)

The owner decided on 2026-12-03 to accept, for launch, the four risks
that the second amendment left open as "waiting for the owner" (question 39
in `docs/IMPLEMENTATION.md`). Apps stay at `<name>.ageoflever.com` with no
Public Suffix List entry. The "Open risk" paragraph above is closed as
accepted, not removed: the risks still apply and the reasoning in
[Domain](#domain) stays. A separate domain with a list entry is deferred,
not ruled out, and would replace this choice.

[amendment-risk]: #amendment-2026-12-03-the-domains-risks-are-accepted-for-launch-owners-decision
[amendment-budget]: #amendment-2026-12-03-at-the-cost-bar-only-new-apps-and-deploys-stop-owners-decision
[amendment-domain]: #amendment-2026-12-03-apps-live-under-ageoflevercom-owners-decision
[amendment]: #amendment-2026-12-02-the-shared-account-is-the-management-account-owners-decision
[orgs-mgmt]: https://docs.aws.amazon.com/organizations/latest/userguide/orgs_best-practices_mgmt-acct.html
[psl]: https://github.com/publicsuffix/list/wiki/Guidelines
[lambda-vpc]: https://docs.aws.amazon.com/lambda/latest/dg/configuration-vpc.html
[r53-price]: https://aws.amazon.com/route53/pricing/
[lambda-source-arn]: https://docs.aws.amazon.com/lambda/latest/dg/permissions-source-function-arn.html
[aurora-pause]: https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-serverless-v2-auto-pause.html
[aurora-price]: https://aws.amazon.com/rds/aurora/pricing/
[aurora-capacity]: https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-serverless-v2.setting-capacity.html
[lambda-reserved]: https://docs.aws.amazon.com/lambda/latest/dg/configuration-concurrency.html
[lambda-quotas]: https://docs.aws.amazon.com/lambda/latest/dg/gettingstarted-limits.html
[lambda-states]: https://docs.aws.amazon.com/lambda/latest/dg/functions-states.html
[lwa]: https://github.com/awslabs/aws-lambda-web-adapter
[cf-quotas]: https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/cloudfront-limits.html
[cf-oac-lambda]: https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-restricting-access-to-lambda.html
[cf-oac-lambda-web]: https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-restricting-access-to-lambda-web.html
[kms-price]: https://aws.amazon.com/kms/pricing/
[vault-aws]: https://developer.hashicorp.com/vault/docs/auth/aws
[ecr-auth]: https://docs.aws.amazon.com/AmazonECR/latest/userguide/registry_auth.html
[ecr-price]: https://aws.amazon.com/ecr/pricing/
[lambda-price]: https://aws.amazon.com/lambda/pricing/
