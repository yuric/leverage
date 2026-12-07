# The hosting service

This folder is the hosting service of [Hosted apps](../docs/hosted-apps/PRD.md):
Ruby code run as Lambda functions in the apps account, as
[ADR 0030](../docs/adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md)
describes. Its HTTP interface is
[hosting-api.md](../docs/hosted-apps/hosting-api.md), and its AWS
resources are the templates in [infra/hosted-apps](../infra/hosted-apps/README.md).

## Layout

| Path | What it is |
| --- | --- |
| `handlers.rb` | The Lambda entry points, `Hosting::Handlers.<name>`, which build the real adapters from the environment |
| `lib/hosting/control_api.rb`, `limits.rb`, `hosting_token.rb` | The Mac's calls: push grants, deploys, a task's app, Share, Rename, Remove app and the public keys, with the per-client limit (an IPv6 client by its /64), the hosting token's local signature check and the memory of invalid bearers |
| `lib/hosting/edge_sites.rb` | The edge's copy of the name table: which shared static sites CloudFront serves from the sites bucket |
| `lib/hosting/admin_api.rb` | The account service's calls: apps, figures, Make private, Allow Share again, Rename, Take down, account states and teardowns |
| `lib/hosting/router.rb`, `gate.rb` | The router: the name table, the gate and its cookie, waking, static sites and the request lines |
| `lib/hosting/deployer.rb`, `app_database.rb` | The deploy worker's steps and each app's database and login |
| `lib/hosting/site_unpacker.rb`, `layer_reader.rb` | The site unpacker: a static site's files copied from its image's layers, streamed, within the site's caps |
| `lib/hosting/renaming.rb` | Renaming a live app, by its owner or an admin (HA-28) |
| `lib/hosting/remover.rb` | Taking an app, one deploy or an account down |
| `lib/hosting/jobs.rb` | The warm invoke, the daily wake of the database, the figures and the edge's reconciliation, the database guard, the visitor salt and the budget's stop |
| `lib/hosting/jcs.rb`, `receipt.rb`, `scram.rb` | RFC 8785 canonical JSON, the signed receipt and the database verifier |
| `lib/hosting/store.rb` | The DynamoDB items, over a key-value adapter |
| `lib/hosting/aws/` | The adapters: the only code that calls AWS |
| `test/` | Minitest tests on in-memory fakes (`test/support/`) and the SDK's stubbed clients |

## Tests

From this folder, with Docker:

```bash
docker compose -f compose.test.yaml run --build --rm test
```

The tests run with no network. Nothing in them calls AWS or the account
service.

## Packaging

The functions run on Lambda's managed Ruby runtime for arm64, from one zip
of this folder with its gems installed for that platform
(`bundle config set --local deployment true`, `bundle install` in an
arm64 Linux build of the runtime's Ruby). Building and uploading the zip
is part of the operator's provisioning in
[infra/hosted-apps](../infra/hosted-apps/README.md); no step here calls AWS.

The test image (`Dockerfile`) runs Ruby 3.4, the version of the Lambda
`ruby3.4` runtime, pinned by digest; the tests run in it only, never on the
host's Ruby.
