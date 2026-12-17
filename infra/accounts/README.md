# Production Leverage accounts

The canonical web host is `accounts.ageoflever.com`. The [deployment decision](../../docs/adr/0028-host-the-account-service-with-a-web-task-role.md),
with its role scopes amended by [ADR 0031](../../docs/adr/0031-the-account-service-roles-call-the-hosting-admin-api.md),
and its HTTPS listener amended by [ADR 0056](../../docs/adr/0056-accounts-http-api.md),
covers hosting. The [service guide](../../accounts/README.md) lists HTTP routes
and handling for verification, recovery, sessions and workspace grants.

## Provisioning order

Use the production account in us-east-1. Select the authorized AWS CLI
profile explicitly and check `aws sts get-caller-identity` before deployment.
The job and backup scripts require `AWS_PROFILE` and verify the account.
The deployment operator needs AWS CLI v2, Docker with ARM64 build support,
Bash, jq, Python 3, Git and an authenticated GitHub CLI. The operator profile
needs ECR push and pull, `ecr:DescribeImages`, `ecr:DescribeRepositories`
and the CloudFormation change set permissions, including
`cloudformation:GetTemplate`. Use change sets to review before executing.
On an existing installation, inspect replacements before updating any
stateful resource.

| Stack | Template | Responsibility |
| --- | --- | --- |
| `leverage-accounts-production-roles` | [IAM bootstrap](iam-bootstrap.yaml) | An IAM administrator creates four dedicated roles and a managed policy that lets the bot pass them to ECS tasks. With `HostingAccountId`, the web and worker task roles may also call the hosting admin API. |
| `leverage-accounts-registry` | [Registry](registry.yaml) | Retained ECR image repository with scanning and immutable tags. |
| `leverage-accounts-certificate` | [Certificate](certificate.yaml) | DNS validation for the account host in the authoritative public zone. |
| `leverage-accounts-data` | [Data](data.yaml) | Private subnets, isolated routes, security groups, generated secrets, the protected RDS instance and the retained profile image bucket. |
| `leverage-accounts-production` | [Service](service.yaml) | Web and worker services, database bootstrap task, HTTPS listener, the HTTP listener that redirects to it, host rule, conditional DNS alias, the web task's optional Stripe configuration, and the [alarms](#alarms) with their encrypted topic. |

1. Confirm `ageoflever.com` is an SES verified sender with successful DKIM and
   production access in us-east-1. The permitted From address is
   `accounts@ageoflever.com`.
2. Have the IAM administrator review and execute the IAM bootstrap stack. The
   execution roles load dedicated secrets. The web task receives its app DB
   password and signing secret. The bootstrap task alone receives the database
   administrator password. The mail worker task role permits SES sending from
   the single configured address. The web task role permits reading, writing
   and deleting objects in the profile image bucket.
3. Provision the registry and certificate. From a clean checkout of the
   release commit, authenticate Docker to the production registry and build the
   ARM64 accounts image. Keep the full commit SHA and the returned digest
   together in the release record.

   ```sh
   registry=138035228493.dkr.ecr.us-east-1.amazonaws.com
   aws --profile "$AWS_PROFILE" --region us-east-1 ecr get-login-password |
     docker login --username AWS --password-stdin "$registry"
   revision=$(git rev-parse HEAD)
   candidate_digest=$(infra/accounts/release.sh build "$revision")
   ```

   The build requires successful CI and Docs push runs on `main` for that SHA.
   It feeds Git's archive of the committed `accounts/` tree to Buildx,
   uses `--pull --no-cache-filter base`, sets the image revision label, and
   pushes the full SHA tag to the immutable repository. It checks the digest
   Buildx returned against that tag, then pulls by digest and verifies the
   ARM64 image's revision label. If the push finishes before the digest is
   recorded, use the immutable commit tag to recover and verify the digest:

   ```sh
   candidate_digest=$(aws --profile "$AWS_PROFILE" --region us-east-1 ecr describe-images \
     --repository-name leverage-accounts-production --image-ids "imageTag=$revision" \
     --query 'imageDetails[0].imageDigest' --output text)
   infra/accounts/release.sh verify "$revision" "$candidate_digest"
   ```

   Run `dpkg-query -W` in the image for the packages in the `base` stage's
   `--only-upgrade` list in the [Dockerfile](../../accounts/Dockerfile) to
   check the installed versions. Inspect scan findings for the ARM64 manifest
   and compare them with Debian's security tracker and the enabled Debian
   security repository. Follow the
   [security policy](../../SECURITY.md#reporting-a-vulnerability) for any
   security-sensitive findings.
4. Confirm the two private CIDRs and existing public subnet IDs in the templates
   are available in the designated VPC. Create the data stack with
   `PostgresVersion` set to a supported 17.x minor release orderable for
   `db.t4g.micro` with gp3 in this region. The initial release was prepared
   against 17.12. Enable termination protection on this stack. Confirm the DB
   has private addressing, encryption, 14-day automated backups and deletion
   protection. The generated passwords stay in Secrets Manager. Confirm the
   retained profile image bucket blocks public access and requires HTTPS.
5. Prepare a service change set with the candidate digest, `DesiredCount=0`,
   `Publish=false`, `EnableDownload=false` and the operator's `AlarmEmail`.
   From the same checkout, run:

   ```sh
   aws --profile "$AWS_PROFILE" --region us-east-1 cloudformation deploy \
     --stack-name leverage-accounts-production --template-file infra/accounts/service.yaml \
     --parameter-overrides "ImageDigest=$candidate_digest" DesiredCount=0 Publish=false \
       EnableDownload=false "AlarmEmail=$alarm_email" --no-execute-changeset
   ```

   For each service promotion, review the change set with
   `aws cloudformation describe-change-set` under the same profile and region.
   Pass its full ARN to the release command to execute it, then wait for stack
   creation or update to finish:

   ```sh
   infra/accounts/release.sh apply "$revision" "$candidate_digest" "$change_set_arn"
   ```

   Apply checks the main CI result, image and tag again. It checks that the
   immutable change set ARN names the production service stack, contains the
   same explicit `ImageDigest` parameter and uses the service template from
   the commit. Confirm the SNS subscription email that the operator receives.
   Alarms reach that address once the subscription is confirmed. ALB and tasks use existing public subnets. The tasks' inbound port
   accepts the ALB security group. Public IPs give tasks access to ECR,
   CloudWatch Logs, Secrets Manager, S3 and SES.
6. From the repository root, run these release tasks in order.

   ```sh
   infra/accounts/run-job.sh bootstrap "$revision" "$candidate_digest"
   infra/accounts/run-job.sh migrate "$revision" "$candidate_digest"
   infra/accounts/run-job.sh check "$revision" "$candidate_digest"
   ```

7. Repeat step 5's change set preparation and execution with
   `"ImageDigest=$candidate_digest" DesiredCount=1` as the parameter overrides.
   Wait for both ECS services to stabilize, inspect stopped reasons,
   verify one healthy web target, and test
   the listener using the canonical host and its certificate before setting the
   public alias. Obtain the load balancer hostname from the stack outputs.

   ```sh
   curl --connect-to "accounts.ageoflever.com:443:${load_balancer_host}:443" \
     --fail --silent --show-error https://accounts.ageoflever.com/up >/dev/null
   ```

8. Repeat step 5 with `"ImageDigest=$candidate_digest" Publish=true`. Check
   the public HTTPS health response and the signup and password reset forms. Have the release tester complete email
   verification and password recovery. Check SES delivery and the worker
   backlog. Keep `EnableDownload=false` until the signed installer and
   download requirements are ready.
9. For later releases, retain the serving revision and digest, build the new
   release as in step 3, and keep the old web and worker running. Run
   `infra/accounts/run-job.sh migrate "$revision" "$candidate_digest"` and then
   `infra/accounts/run-job.sh check "$revision" "$candidate_digest"`. Each command
   registers a temporary task revision with the candidate image from the same
   repository and the web task's network and credentials. After both succeed,
   prepare and apply a service change set as in step 5, with
   `"ImageDigest=$candidate_digest"` as the parameter override. For the Admin
   v1 upgrade, the IAM administrator updates the IAM bootstrap stack first, then the
   operator updates the data stack before running the candidate migration.
   Update the service stack after migration and promote the first admin as
   described below. Roll back the services to their previous digest if health
   fails. A database change incompatible with the previous version needs its
   own migration and rollback plan. A release that changes how billing rows
   are written, and a rollback across one, follows
   [Releases that change billing writes](#releases-that-change-billing-writes)
   instead.
10. For the subscription lifecycle upgrade, once the billing-enabled web
    service is stable on the migrated image, run the one-time
    [billing history import](#billing-history) and check its exit status.

## Gateway rollout

This moves the canonical accounts address without changing the Rails
image, worker, account data, billing settings or web service name. See
[ADR 0056](../../docs/adr/0056-accounts-http-api.md). Initial installations
start at `alb`. Ordinary image releases must preserve the current
`IngressPhase`. Use one operator for this change. Wait until any power
timers and service tests have ended, the DB is available, both ECS services
have settled at one task, and there is no concurrent release.

Keep `YcNetworkMode=awake` during the migration. A sleep or wake operation
must preserve `IngressPhase` with `UsePreviousValue`. Sleep requires zero
tasks and withdraws the public alias. Waking a retired route restores the
alias to CloudFront without recreating the load balancer. Before retirement,
check that the controller can recognize a healthy gateway with no ALB.
The separate gateway stack remains provisioned during sleep. Its external
health alarm can report the intentional outage. Ordinary image releases
must preserve both parameters.

1. Check out the reviewed main commit and confirm its CI and Docs runs
   passed with `python3 -I scripts/require_main_ci.py "$revision"`. Verify
   the AWS account and region from the provisioning steps. Check the live
   stack's image digest against the primary ECS web task and its immutable
   ECR revision tag. Retain the original alias, TTL, stack parameters and
   certificate references privately. Keep customer data and credentials out
   of the evidence.
2. Confirm no conflicting origin record, API custom domain, distribution
   alias, private namespace or function name exists. Review a **CREATE**
   change set for `leverage-accounts-gateway` from
   [gateway.yaml](gateway.yaml). Compare its original template byte for
   byte with the reviewed commit. It should only add dedicated resources
   and the VPC link's TCP 8080 rule on the existing accounts task group.
   The public accounts record remains owned by the service stack. Apply
   the reviewed change set and wait for the link, certificate, domain,
   mapping and distribution to be available. Confirm the execute-api
   endpoint is disabled.
3. For **each** service transition, create an UPDATE change set against
   `leverage-accounts-production` from [service.yaml](service.yaml).
   Supply the current `ImageDigest` explicitly and the next `IngressPhase`.
   Preserve all other parameters with `UsePreviousValue`. Review the
   exact change set before invoking the following from the clean checkout.

   ```sh
   infra/accounts/release.sh apply-ingress "$revision" "$image_revision" \
     "$deployed_digest" "$change_set_arn"
   ```

   Both revisions must have passed CI and Docs on main and the image
   revision must be on the template revision's first-parent history.
   The command checks the current stack, ECS deployment, container images,
   ECR pin, template, parameters and resource actions. It refuses a phase
   jump or replacement of the service. Wait for each stack update, ECS
   steady state and the corresponding health checks before proceeding.
4. Move from `alb` to `dual`. Confirm web container health, adapter
   health, the SRV registration on 8080 and the existing healthy target
   on 3000. The old alias still serves everyone. Use the new distribution
   hostname from the gateway stack output for a forced-route request.

   ```sh
   curl --connect-to "accounts.ageoflever.com:443:${distribution}:443" \
     --fail --silent --show-error https://accounts.ageoflever.com/subscription/plans \
     --output /dev/null
   ```

   Check the canonical host, redirect path and query, actual browser
   sign-in, session cookies, CSRF, distinct client addresses, Mac sign-in,
   session renewal, grant issuance, redemption and sign-out. Check profile
   uploads through 5 MB. Verify the raw signed Stripe body through the
   route using isolated fixtures. Use Stripe sandbox for Checkout and
   signed deliveries, and check that a duplicate does not repeat a change.
   Preserve the registered Stripe endpoint. Keep test events away from
   live billing. Never use real payment details for testing. A 200 from
   `/up` alone skips host and SSL checks.
5. Move to `gateway` to switch the alias while retaining the ALB target.
   Repeat the public checks through DNS. Verify the actual Mac client
   and a successful Stripe sandbox delivery to the unchanged public URL.
   Confirm the new alarms, notification subscription and public health.
   Wait for DNS caches and long requests to drain and inspect ALB requests.
   Resolve any continuing traffic before detachment.
6. Move to `detached`. This sends ECS an empty load balancer list and
   retires only the old target health alarm. Verify ECS and all public
   paths again. Only then move to `retired` to remove the dedicated ALB,
   listeners, rule, target group, edge security group and its ingress rule,
   and remaining ALB alarms. Confirm the resources are gone, both ALB
   addresses are released and the ECS task addresses are unchanged in
   count. Check the next complete billing days separately.

Before retirement, roll back one phase at a time. From `detached` restore
`gateway` first and verify the ALB target before restoring the alias with
`dual`. From `dual` restore `alb` to remove discovery and the adapter.
Keep the foundation stack until there are no consumers of its exports.
A retired load balancer requires a new reviewed recovery deployment.

### Gateway monitoring and access

CloudFront enforces HTTPS, checks the host and sets the viewer IP. The
regional API has a dedicated origin name. Its private integration reaches
only the adapter port. The adapter verifies a generated 64-character
origin value before forwarding to Rails. Only the ECS execution role
receives a grant through the secret policy. Restrict access to CloudFront
configuration and the generated secret. Never dump distribution headers
or raw service parameters. A change to the secret must coordinate the
distribution and new tasks. Keep the existing origin working throughout
any such deployment.

The gateway stack publishes four alarms to the existing encrypted SNS
topic. They cover integration errors, API errors, CloudFront 5xx responses
and a regional Route 53 HTTPS check of the public plan catalog. The check
tracks the active alias and can report redirects as healthy. Check TLS,
response bodies and the actual deployed version separately. A deliberate
shutdown can trigger alarms. The alarms and probes, origin secret,
registration, private hosted zone, logs and API requests can still bill
while the app is off. Check VPC link status before resuming after prolonged
inactivity.

## Alarms

The service stack sends every alarm, and its return to OK, to the SNS topic
`leverage-accounts-alarms`, encrypted with a KMS key of its own that lets
CloudWatch in this account publish. The topic emails `AlarmEmail`, which
must confirm its subscription. The availability alarms exist only while
`DesiredCount=1`, so a stack at `DesiredCount=0` pages nobody about tasks
it is not meant to run. Each alarm's description points here.

| Alarm | Fires when | Missing data | What to do |
| --- | --- | --- | --- |
| `leverage-accounts-web-5xx` | The web task answered 5xx five times or more in five minutes. | No error: the count is published only when there is one. | Read the `web` log streams in `/leverage/accounts/production` for the exceptions. A database or Secrets Manager error points at the data stack; a new error after a release, at rolling back to the previous digest (step 9). |
| `leverage-accounts-load-balancer-5xx` | The load balancer answered 5xx itself five times or more in five minutes: 503 with no healthy target, 502 or 504 when the task fails or times out. | No error. | Check the target's health and the web service's events and stopped tasks. Usually paired with the next two alarms. |
| `leverage-accounts-no-healthy-target` | No web task has passed `/up` for three minutes. | Breaching: the load balancer reports nothing it can serve. | The site is down. Read the ECS service events and the stopped task's reason, then the `web` log streams. Roll back to the previous digest if a release caused it. |
| `leverage-accounts-web-not-running` | The web service has run fewer tasks than desired for five minutes, counted as the sample count of its `CPUUtilization`. | Breaching: no running task reports at all. | Read the service events and the stopped reason (image pull, secret, out of memory). A deployment the circuit breaker rolled back also shows here. |
| `leverage-accounts-worker-not-running` | The same, for the mail worker service. | Breaching. | As above, with the `worker` log streams. While it is down, account mail and hosting requests wait in the database. |
| `leverage-accounts-worker-silent` | The worker has written no once-a-minute report for 15 minutes, counted by the metric filter `leverage-accounts-worker-reports` as `Leverage/Accounts` `WorkerReports`. | Breaching: silence is the failure. | The worker is stuck or cannot read the database, even if its task runs. Read the `worker` log streams, check the database in the data stack, and stop the task so ECS starts a new one. |
| `leverage-accounts-signup-throttled` | Registration refused a request under its existing 15-minute limit. | No throttle. | Check the registration rate before changing any limit. |
| `leverage-accounts-mail-bounced` and `leverage-accounts-mail-complaint` | SES published a bounce or complaint for the worker’s `leverage-accounts` configuration set. | No feedback. | Check the configuration-set metrics and the sender’s SES reputation. The alarm contains a count, with no recipient address. |
| `leverage-accounts-mail-failing` | `Account mail delivery failed` was logged three times or more in 15 minutes, counted by the metric filter `leverage-accounts-mail-failures` as `Leverage/Accounts` `AccountMailFailures`. | No failure: the filter publishes only on a matching line. | The line names the error class. `AccessDenied` points at the worker role's SES permission (IAM bootstrap stack), a throttling or sending error at SES and the verified sender (step 1). Messages are retried with backoff up to every 15 minutes and never dropped. |
| `leverage-accounts-hosting-request-backlog` | With Hosted apps on, see [Hosted apps](#hosted-apps). | Breaching. | See [Hosted apps](#hosted-apps). |

Apply the IAM bootstrap template before updating the service. The new worker
uses the named SES configuration set. For invitation acceptance the release
owner must also confirm receipt of the alerts. The independent-mailbox
rehearsal decision is recorded in the [release checklist](../../docs/first-public-release.md).

The database belongs to the data stack, which has no alarms of its own; a
database that cannot be reached shows here as web 5xx, an unhealthy target
and a silent worker.

## Plain HTTP

During the legacy phase, the load balancer admits port 80 for one listener, whose
only action is a 301 to the same host, path and query over `https://`. No
rule forwards from it, so nothing is served over HTTP. After a stack update,
check it:

```sh
curl -sI http://accounts.ageoflever.com/up
```

It answers `301 Moved Permanently` with a `Location` of
`https://accounts.ageoflever.com/up`.

## First admin

After the Admin v1 web service stabilizes, promote an existing verified,
unlocked account. Enter its email address when prompted. The task takes the
address in its environment and returns a nonzero exit code if the account
does not exist.

```sh
(
  printf 'First admin email address: '
  read -r EMAIL
  export EMAIL
  infra/accounts/run-job.sh make-admin
)
```

Sign in to the web account, then open `/admin`.

## Billing history

From the repository root, run the import on the deployed web task:

```sh
infra/accounts/run-job.sh backfill-billing-history
```

It imports dated evidence for each bound customer in the configured Stripe
environment. A failed customer leaves the others eligible. The job reports
failure counts and exits nonzero if any failed. Check the web task logs,
resolve the reported error class, and rerun the same command. Confirmed
evidence is deduplicated across runs. Earlier records with no provable
actor or transition remain identified as such.

## Retry pending Stripe emails

With billing enabled, run this from the repository root using the authorized
operator profile in `AWS_PROFILE`.

```sh
infra/accounts/run-job.sh sync-stripe-emails
```

The one-off task uses the deployed web container without the gateway
adapter or HTTP probe. It retains the `leverage-accounts-production-web`
task role and the web task's Stripe
configuration. It takes no email address or other environment overrides.
If any updates are still pending, the task exits with a nonzero status and
reports their count in the web task's CloudWatch Logs.

## Billing

The web task runs the subscription service of ADR 0023. It starts with
billing off: `EnableBilling=false`, no Stripe secret, and the billing calls
answer 503. The web task receives the API key and webhook signing secret. The worker
receives the API key to settle pending refunds. Use a Stripe sandbox until the owner's go-live,
and never put a live key in a test.

1. In the Stripe sandbox, create one recurring monthly Price in US dollars
   per plan: Starter $7, Plus $20 and Pro $100. Turn on Stripe Tax and set
   the origin address. The code limits Checkout to card and Link through
   `allowed_payment_method_types` (Apple Pay and Google Pay come through
   card); the Dashboard's default payment method configuration must keep
   card, Link and Apple Pay turned on, and other methods turned on there are
   never offered. In the customer portal, turn on cards, Link and Apple Pay.
   In the portal configuration, allow updating the
   payment method and cancelling at the end of the period. Use Leverage's
   reviewed changes for prorated switching. Keep Stripe portal prorations
   off for price/quantity changes and immediate cancellation to support
   complimentary upgrades on classic billing, including sessions already
   issued while a grant is in effect. Disable the Stripe-hosted no-code
   portal login link on any configuration that would let affected customers
   make prorated changes outside Leverage. Recommended: under the portal's
   customer information, turn off email updates. The account's email is
   the Customer's (FR-022) and Stripe tells the service of no change made
   there. The portal keeps working either way: while the configuration
   allows email updates, or does not say, each web task logs one warning
   naming the setting, and a Customer email changed in Stripe is set back
   to the account's on its next `customer.updated` event. Under
   revenue recovery, set Smart Retries to 2 weeks and "Cancel the
   subscription" when the retries fail.
2. Create a restricted API key with write access to Customers, Checkout
   Sessions, Customer portal and Subscriptions. The plan and cancellation
   calls update the subscription. Enable invoice previews, invoice and
   invoice-item updates, credit notes and refunds. Allow reads of Prices,
   payment methods, invoice payments, payment intents, charges and disputes.
   Also allow Accounts Read: while `STRIPE_ACCOUNT_ID` is set, account
   deletion reads the key's account (`GET /v1/account`), and a key without
   that permission is answered 403, so every deletion of an account with a
   Stripe Customer is refused. Verify these permissions with a test-mode
   change and revocation. Before enabling live billing, confirm the credit
   note on the paid test invoice and the successful refund to its original
   payment method.
3. Add a webhook endpoint at `https://accounts.ageoflever.com/stripe/webhook`
   for `checkout.session.completed`, `checkout.session.expired`,
   `customer.subscription.created`, `customer.subscription.updated`,
   `customer.subscription.deleted`, `invoice.paid`, `invoice.payment_failed`
   and `customer.updated`. For revocation reconciliation also subscribe to
   `refund.created`, `refund.updated`, `refund.failed`, `invoice.voided`,
   `credit_note.created`, `credit_note.updated`, `credit_note.voided`,
   `charge.dispute.created`, `charge.dispute.updated` and
   `charge.dispute.closed`. Create the endpoint at API version
   `2026-11-18.endive`, the version the service pins in
   `accounts/config/initializers/stripe.rb`; Stripe shapes each event for the
   endpoint's version, and the parsers in `accounts/app/models/billing/` read
   that shape. Reveal the endpoint signing secret.
4. Store each value in Secrets Manager from a file that only you can read,
   never on the command line, and remove the files afterwards. Record both
   ARNs from the output.

   ```sh
   aws --profile "$AWS_PROFILE" --region us-east-1 secretsmanager create-secret \
     --name leverage-accounts-production/stripe-api-key --secret-string file://stripe-api-key.txt
   aws --profile "$AWS_PROFILE" --region us-east-1 secretsmanager create-secret \
     --name leverage-accounts-production/stripe-webhook-secret --secret-string file://stripe-webhook-secret.txt
   ```

   To change a value later, use `put-secret-value` with the same names, then
   restart the web and worker services. The IAM bootstrap stack already lets the
   execution role read these two names.
5. Update the service stack with `EnableBilling=true`,
   `StripeApiKeySecretArn`, `StripeWebhookSecretArn`, `StripePriceStarter`,
   `StripePricePlus` and `StripePricePro`. The stack refuses billing without
   all five. Wait for the web service to stabilize. The three Price ids
   seed the plans table once: by its migration on a database that existed
   before it, or, on a database with no plan, by `accounts:seed_plans`, which
   the `migrate` job of step 6 runs after `db:migrate`. After that the
   plans and their Prices are changed on the admin page's Plans page
   (AD-18 of the [admin page](../../docs/admin/PRD.md#requirements)), not
   through the stack.
6. Send a test event from the Stripe dashboard and confirm a 200 delivery.
   In the sandbox, open a Checkout session from the app and confirm that the
   `payment_method_types` of the Checkout Session Stripe returns (the
   computed list, not a request parameter) contains `card`, and that it holds
   nothing beyond `card` and `link`. If `card` is missing, the Dashboard's
   payment method configuration has turned it off. Then run the sandbox checks of the
   [billing handoff](../../docs/subscription/billing-handoff.md#owner-decisions-and-sandbox-acceptance).

To turn billing off, update the stack with `EnableBilling=false`. Stored
subscription rows stay. Do not do this once the service runs on a live
key: without the key it reads as the sandbox, so a live subscription and
a live open Checkout are out of its sight. While billing is off, and
also while any offered plan has no Price, deleting an account that has a
sandbox Stripe Customer is refused as retryable (`billing_unavailable`),
on the web, the Mac and the admin page, until billing is back: the
deletion must list the Customer's subscriptions in Stripe first.

Three more service stack parameters belong to billing, all empty by
default:

- `BillingPurchaseAccounts`, given to the web and worker tasks as
  `BILLING_PURCHASE_ACCOUNTS`, says who may start a purchase: open or
  reopen a Checkout (`POST /subscription/checkout`) or change the plan
  from the app (`POST /subscription/plan`). Empty lets every account
  purchase. `none` lets no account. A comma-separated list of account
  UUIDs, the ids on the admin page, lets only those accounts. Any other
  value lets no account, and the service logs one line saying so when it
  starts. A refused request answers 503 with
  `{"error": "Subscriptions are not available right now.", "code":
  "purchases_paused"}`, which the current Mac app shows as
  "Subscriptions aren't available yet. Everything in Leverage keeps
  working without one." The setting never stops the plan list, the
  subscription read, receipts, the customer portal, Cancel subscription,
  cancelling an open Checkout, the webhook, or anything on the admin page,
  whose plan change is an operator action.
- `StripePortalConfiguration`, given to the web task as
  `STRIPE_PORTAL_CONFIGURATION`, names the customer portal configuration
  (`bpc_…`) the portal opens with. Empty uses Stripe's default
  configuration. Each portal session reads that configuration first; one
  that lets customers change their email still opens, with one warning
  per task.
- `StripeAccountId`, given to the web task as `STRIPE_ACCOUNT_ID`, names
  the Stripe account (`acct_…`) the API key belongs to. When it is set,
  every account deletion that lists a Customer's subscriptions relies on
  the list, empty or not, only while `GET /v1/account` names this
  account. A match is kept for ten minutes per task and key, so it is
  read at most once in that time; another account or a failed read is
  not kept, so it is read again on every deletion, and refuses the
  deletion, to be tried again. The key must be
  able to read its account: a secret key, or a restricted key with the
  Accounts Read permission; otherwise every deletion of an account with a
  Stripe Customer refuses while the parameter is set. Empty, the list is
  trusted, but a Customer Stripe no longer holds refuses the deletion,
  so setting it is the way out after sandbox test data is deleted.

### Pausing purchases

To let only test accounts buy while the service runs on sandbox keys, or to
stop new purchases at the live cutover while everything else keeps working,
update the stack with `BillingPurchaseAccounts` set to the test accounts'
UUIDs or to `none`, and wait for the web service to stabilize. Setting it
back to empty lets everyone purchase again. `EnableBilling=false` is not a
pause: it takes the Stripe secrets away, so the webhook answers 503 and the
service stops recording payments, failures and cancellations, while Stripe
goes on renewing every subscription. The gate does not cover Stripe's
customer portal: if the portal configuration allows switching Prices, an
existing subscriber can still change plans there, so point
`StripePortalConfiguration` at a configuration without plan switching for
as long as the pause must cover plan changes too.

### Rolling back the live switch

The live switch is step 5 with live values: the live key and signing secret
in the two secrets, and live Price ids on the admin page's Plans page. Both
paths below pause purchases first. Pausing never touches the webhook, so
payments already made keep being recorded.

Before any live sale, with no live subscription and no live open Checkout
(check the admin page's Plans and the Stripe dashboard in live mode):

1. Update the stack with `BillingPurchaseAccounts=none`. Wait for the web
   service to stabilize.
2. Put the sandbox values back with `put-secret-value`, from files only you
   can read, as in step 4, and remove the files afterwards:
   `leverage-accounts-production/stripe-api-key` takes the sandbox
   restricted key and `leverage-accounts-production/stripe-webhook-secret`
   the signing secret of the sandbox endpoint. Restart the web and worker
   services.
3. On the Plans page, set each plan's Price back to its sandbox Price. Do
   this after the restart: saving a Price checks it with Stripe, using the
   key now in place. The stack's `StripePrice*` parameters seed the table
   once, on an empty one, and change nothing now; set them to the sandbox ids anyway, so the
   stack agrees with what runs.
4. Verify: `https://accounts.ageoflever.com/up` answers 200;
   `GET /subscription/plans` answers 200 with the three plans, whose
   amounts equal the live ones, so read the Price ids on the Plans page
   instead; a test event from the sandbox dashboard delivers 200.
5. Leave `BillingPurchaseAccounts` at `none`, or at the test accounts'
   UUIDs, until the next go-live.

Once a live subscription or a live open Checkout exists, do not go back to
the sandbox key. Without the live key the service reads as the sandbox and
cannot see those live rows (see the note after step 6). Keep the key, the
signing secret and the live Prices, and:

1. Update the stack with `BillingPurchaseAccounts=none` and wait for the web
   service to stabilize. New purchases stop; renewals, the webhook, the
   portal, Cancel subscription and the admin page keep working. If the
   portal configuration allows switching Prices, see
   [Pausing purchases](#pausing-purchases).
2. Undo only the change that failed. For an image, update the stack with the
   previous digest as in step 9 of the provisioning order, or by
   [Releases that change billing writes](#releases-that-change-billing-writes)
   when the move crosses `sync_version`. For a stack parameter, put that
   parameter back and leave the others. Check `/up`, and in the Stripe
   dashboard resend any event that failed delivery.
3. Help the customers the failure touched from the admin page's Plans for
   the account (change the plan, end renewal at period end, or revoke
   immediately with a prorated settlement) and, for a refund or a dispute,
   from the Stripe dashboard. Refunds and disputes are the owner's.
   Reopen purchases by setting `BillingPurchaseAccounts` back to empty only
   after the failure is fixed.

### Releases that change billing writes

Step 9 of the provisioning order runs the previous release's web task
beside the new one until the new one is healthy (`MinimumHealthyPercent`
100). The release that adds `subscriptions.sync_version`,
`checkout_requests` and `checkout_attempts.stripe_price_id` must not be
deployed that way, and neither must a
rollback from it to the release before. That earlier release saves
whatever it read from Stripe without looking at what was written since,
so its task, beside a new one, can put back a subscription state the new
one has just replaced, such as active over a cancellation. Nothing in the
database can stop that code, and it has no pause it honors:
`EnableBilling=false` is not one, because without the Stripe key it
reads as the sandbox, deletes an account that has a live Checkout open,
and answers `none` for a live subscription, which the Mac app keeps as
the truth. So for these two moves the account service is stopped: no
task of one release runs while a task of the other does. Use the steps
below for that release, for a rollback from it to a release before it,
and for any later release whose notes say it changes how
`subscriptions`, `checkout_attempts` or `checkout_requests` are written.
Two releases that both have `sync_version` and `checkout_requests`
deploy as in step 9.

This is a full outage of the account service, of several minutes: three
stack updates and the migration, or on a rollback three updates and the
step that closes Checkout requests. The website, sign-in, account pages,
the admin page and every billing call answer 503 from the load balancer,
and account mail waits for the worker. A Mac that is signed in keeps working
within its offline lease, and it keeps the subscription it last read,
since a read that fails changes nothing on the Mac. Stripe gets 503 for
its events and delivers each again. Nothing is lost: a payment made in
that time is recorded when its event is delivered again. The
availability alarms do not exist at `DesiredCount=0`;
`leverage-accounts-load-balancer-5xx` may fire and clears afterwards.

The check named in the steps is:

```sh
aws --profile "$AWS_PROFILE" --region us-east-1 ecs describe-services \
  --cluster leverage-accounts-production \
  --services leverage-accounts-web leverage-accounts-worker \
  --query 'services[].[serviceName, length(deployments), runningCount]' --output text
```

To deploy:

1. Update the service stack with `DesiredCount=0`, every other parameter
   as it is, the image digest included. Wait for the update to complete.
   Run the check: both services show `1 0`, one deployment and no running
   task. Then wait one minute: a task that is stopping may still finish a
   request until its stop timeout, which the template leaves at the
   default of 30 seconds.
2. Run `infra/accounts/run-job.sh migrate "$revision" "$candidate_digest"` and then
   `infra/accounts/run-job.sh check "$revision" "$candidate_digest"`. The migrations
   only add two columns and a table, which the previous release ignores.
3. Use step 5's reviewed change set and `release.sh apply` to
   update the service stack with the candidate digest and the count
   still zero. Wait for the update to complete, and run the check: both
   services show `1 0`. No task starts in this step. It makes the
   candidate the only revision the services hold, so that nothing the
   next step does can start the previous one.
4. Change `DesiredCount=1` and nothing else. Again prepare and apply the
   change set with the same explicit candidate digest. Wait for the update
   to complete. Run the check: both services show `1 1`.
   Check `https://accounts.ageoflever.com/up`. If the new task fails its
   health check, the update fails and the stack returns to step 3's
   state, the candidate at zero: the ECS rollback the template enables
   has only the candidate's deployment to return to, and CloudFormation
   returns to the parameters of step 3. Run the check before anything
   else: it must show `1 0`. Then repair the candidate and repeat from
   step 2, or roll back with the steps below. Never go from here to the
   previous digest in one update.
5. In the Stripe dashboard, open the webhook endpoint's deliveries. Each
   event that got a 503 is one Stripe delivers again by itself; resend it
   now instead of waiting. Check that none is left failed.

To roll back to a release from before `sync_version`:

1. Update the service stack with `DesiredCount=0`, the digest as it is.
   Wait, run the check (`1 0` for both), and wait one minute.
2. Run `infra/accounts/run-job.sh close-checkout-requests`. It runs
   `bin/rails accounts:close_checkout_requests` in this release's web
   task, which is the one the stack still names. For every Checkout
   request it asks Stripe for the Customer's sessions, expires the
   request's session if there is one, and removes the request; it asks
   Stripe to create nothing. It fails while a request is left: one made
   or sent in the last five minutes, of which Stripe lists no session
   yet, is kept until no create of it can still be running. It also
   fails when the close of one account's request fails: it logs that
   and closes the other accounts' requests first. Run it again after
   five minutes, unless it says the Stripe key was refused: then check
   the key first, since another run fails the same way. Go on only once
   it has succeeded: the
   previous release reads no request, and would delete an account whose
   request still has an open session in Stripe. The step needs the
   Stripe key, so leave `EnableBilling` as it is.
3. Update the service stack with the previous digest and the count still
   zero. Wait, and run the check (`1 0` for both). Run no migration and
   no `db:rollback`: the columns and the table stay, and the previous
   release ignores them.
4. Update the service stack with `DesiredCount=1` and nothing else. Wait,
   and run the check (`1 1` for both). A failed start returns the stack
   to step 3's state.
5. Resend the failed events as in step 5 above.

A rollback leaves purchases in flight like this. A Checkout whose page
the owner has is an open attempt, which the previous release reopens,
records and expires as it always did. No Checkout request is left: step
2 closed each one, and its owner's open attempt with it, so that owner
chooses the plan again
([Checkout and subscription state](../../accounts/README.md#checkout-and-subscription-state)).

Deleting a hosted account is refused while Stripe would still bill the
account's subscription. Otherwise it expires any open Checkout Session in
Stripe (refusing, retryably, if that fails), the account's billing rows go
with it, and the Stripe Customer, its payments and receipts stay in Stripe
under Stripe's own retention, linked to no account here. The Privacy
page must say so before live mode.

## Hosted apps

The account service's part of [Hosted apps](../../docs/hosted-apps/PRD.md)
stays off until the service stack has the admin function URL
([ADR 0031](../../docs/adr/0031-the-account-service-roles-call-the-hosting-admin-api.md)).
Until then the admin page shows no apps, the `/hosting/v1/` routes accept
no caller, and Lock, Unlock and deletion requests for the hosting service
wait in the database.

1. Create the hosting service's stacks in the apps account
   ([infra/hosted-apps](../hosted-apps/README.md)), whose admin function URL
   allows `leverage-accounts-production-web` and
   `leverage-accounts-production-worker` by name. Record its function URL.
2. Have the IAM administrator update the IAM bootstrap stack with
   `HostingAccountId` set to the apps account. The web and worker task
   roles may then call the function named by `HostingAdminFunctionName`
   (default `leverage-hosting-admin`) through its URL only. The stack
   outputs both roles' ARNs and the function's ARN.
3. Make the hosting token signing key ([Hosting tokens](#hosting-tokens)).
   Update the service stack with `HostingAdminUrl`, `HostingAccountId`,
   `HostingAppsDomain`, `HostingAbuseAddress`,
   `HostingTokenKeySecretArn` and `HostingTokenKeyId`. The URL may keep
   the trailing `/` the function URL output has. The stack refuses the URL
   without the next four. Wait for both services to stabilize.
4. Open an account's profile under `/admin` and check that its Apps panel
   loads. Lock and unlock a test account and check that the worker
   delivers both states: the `hosting_requests` table empties.

The worker retries an unconfirmed request with backoff up to every 15
minutes and never drops one. An Unlock never replaces a Lock the hosting
service has not confirmed: the Lock is delivered first and the Unlock
after it. Once a minute the worker logs how long the oldest undelivered
request has waited, and the metric filter
`leverage-accounts-hosting-request-backlog` turns that line into
`Leverage/Accounts` `HostingRequestOldestSeconds`. The alarm
`leverage-accounts-hosting-request-backlog` emails `AlarmEmail`
([Alarms](#alarms))
when a request has waited 30 minutes, or when the worker has written no
report for 15 minutes, which includes a worker scaled to zero. Find the
request with:

```sql
SELECT account_id, kind, state, attempts, created_at, available_at
FROM hosting_requests ORDER BY created_at;
```

### Hosting tokens

The web task signs each hosting token with an ECDSA P-256 key, and the
hosting service checks it with the public half alone. Without
`HostingTokenKeySecretArn`, `POST /hosting_tokens` answers 503 and no
token checks; the service never falls back to another signature.

1. Make a key pair with a key ID of 1 to 32 of `a-z`, `0-9` and `-`, in
   the service's image or any checkout of `accounts/`:

   ```sh
   KEY_ID=hosting-1 bin/rails hosting_tokens:generate_key > hosting-token-key.txt
   ```

   It prints `HOSTING_TOKEN_SIGNING_KEY` (the base64 DER PKCS#8 private
   key), `HOSTING_TOKEN_KEY_ID` and the hosting service's key entry
   `{"key_id", "public_key"}`. With OpenSSL instead:
   `openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -nocrypt -outform DER | base64`
   for the private key, and `openssl pkey -pubout -outform DER` on it for
   the public key.
2. Put the `HOSTING_TOKEN_SIGNING_KEY` value alone in a file only you can
   read and store it, never on the command line. Remove both files once
   the hosting service has the public entry:

   ```sh
   aws --profile "$AWS_PROFILE" --region us-east-1 secretsmanager create-secret \
     --name leverage-accounts-production/hosting-token-key --secret-string file://hosting-token-private.txt
   ```

3. Add the public entry to the hosting service's `HostingTokenKeys`, then
   update this stack with `HostingTokenKeySecretArn` and
   `HostingTokenKeyId`.

To rotate the key, which leaves no token unchecked:

1. Make a new pair. Add its public entry to the hosting service's
   `HostingTokenKeys` alongside the old one.
2. Store the new private key with `put-secret-value`, and at once update
   this stack with the new `HostingTokenKeyId` and
   `HostingTokenPreviousKeys` set to `[<the old public entry>]`; a task
   reads the secret when it starts. Wait for the web service to stabilize.
3. After 15 minutes, when the last token of the old key has expired, set
   `HostingTokenPreviousKeys` back to `[]` and drop the old entry from the
   hosting service's `HostingTokenKeys`.

## Backup and restore verification

Run `infra/accounts/check-backup.sh` after RDS finishes initial backup
processing. It checks encryption, private addressing, deletion protection,
retention and a nonempty point-in-time restore window. A successful restore
drill also demonstrates that backup data can be used.

1. Record the original database endpoint, source identifier and restorable
   timestamp. Choose a new restore identifier and create a dedicated temporary
   security group accessible only from a temporary verification task in the
   isolated network. Keep the serving tasks pointed to their original endpoint.
2. Use RDS point-in-time restore to create the new instance inside the
   production private database subnet group with that temporary group,
   private addressing and encrypted storage. Use a timestamp returned by
   the preflight. Match the source engine and choose a compatible instance class.
3. Once the clone is available, run a dedicated read-only verification task
   against the clone. Verify the latest applied Rails schema version and
   expected record counts without printing personal account data. Do not
   run the mail worker against a restored outbox during a drill.
4. Record the restore point, observed recovery duration, source and clone IDs,
   and the outcome. Retire only the temporary verification resources after the
   authorized operator checks their identifiers. A production recovery needs
   a separate cutover decision and coordination of secret versions, worker
   restart and session revocation.

### Deletions after the restore point

A database restored from a point before an account deletion brings the
deleted account back. Each completed deletion, by its owner or by an admin,
writes one line to the service's log, `ACCOUNT_DELETED id=<account ID>
at=<time> mac=<MAC>`, with no email or other personal data, once its
transaction commits. The MAC is an HMAC-SHA256 of the ID and the time,
keyed by a key derived from `SECRET_KEY_BASE` for this purpose alone, so a
change of `SECRET_KEY_BASE` leaves earlier lines unverifiable. The log group
keeps the line for 30 days, longer than the 14 days of database backups, so
it outlives every restore point; a row in the database could not, as the
restore takes it back with the account.

In a production recovery, right after cutover and before the account
service takes traffic again, run this from the repository root with the
authorized operator profile in `AWS_PROFILE`, with the restore point in
UTC:

```sh
infra/accounts/run-job.sh reapply-deletions 2026-12-07T10:15:00Z
```

It reads the lines logged since a minute before the restore point, keeps
those in the exact deletion line format and reports how many it left out,
and passes the rest to the `accounts:reapply_deletions` task on the
deployed web task, in batches that fit ECS's 8 KiB override limit. The task
applies only lines whose MAC verifies and whose time is not later than its
own run. It deletes again each account logged as deleted from a minute
before the restore point on, with its sessions, grants and billing rows,
and queues its apps' teardown again. It mails no second confirmation. It is
safe to run again: an account already gone counts as absent. It deletes by
account ID and keeps any account created at or after the restore point, so
an account made later with a deleted account's email is never deleted. A
line that does not verify is skipped and counted, and the other lines of
its batch are still applied. Each batch's counts are in the web task's log.
Do not run it during a restore drill: the drill's clone is not the serving
database.

RDS CA certificates in the image come from the
[public us-east-1 RDS trust bundle](https://truststore.pki.rds.amazonaws.com/us-east-1/us-east-1-bundle.pem).
Review the CA bundle and its validity before rotating the RDS server CA.
