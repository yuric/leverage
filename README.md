# Leverage

[Download for Mac (Apple Silicon)](https://ageoflever.com/download/mac) · [Installation help](https://ageoflever.com/help.html)

Leverage is a Mac app for coordinating AI agents from multiple providers
without opening a terminal. Connect provider accounts and add a task in a
form. Leverage is built to keep work moving when a provider hits a limit or
a login expires; so far that has been shown only with stand-in tools, not
on a real provider
([how far it is proven](docs/IMPLEMENTATION.md#what-the-handoff-milestone-proves-and-how-far)).

Before you connect a provider login, read what each provider's terms say
about driving its tool from another app and moving work between accounts:
some may not allow it and may suspend an account
([provider terms check](docs/research/provider-terms/README.md),
[PRD Risks](docs/PRD.md#risks)).

> **Status: in development.** See
> [Implementation progress](docs/IMPLEMENTATION.md) for the milestones
> and what each check proved.

Leverage is an open source project that is specified in the open. The
requirements are written first, in [docs/PRD.md](docs/PRD.md); the
architecture, the deployment, and the code in `api/` and `mac/` follow
from them.

## What is here

| File | Purpose |
|------|---------|
| [docs/PRD.md](docs/PRD.md) | Product requirements. The source of truth for what gets built. |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | The architecture rules every pull request answers, and the system design, filled in as requirements settle. |
| [Hosted Leverage accounts](accounts/README.md) | Shared signup, verified email and web and Mac sessions for the first public release. |
| [docs/DEPLOY.md](docs/DEPLOY.md) | How to run and operate Leverage on the owner's Mac. |
| [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) | How to build, test, and run Leverage and its checks from source. |
| [docs/IMPLEMENTATION.md](docs/IMPLEMENTATION.md) | Where the build stands, milestone by milestone. |
| `docs/adr/` | Architecture decision records, listed in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#architecture-decision-records). |
| `api/` | The server: a Rails application in API mode, run with PostgreSQL in Docker containers (`compose.yaml`, `.env.example`). |
| `mac/` | A Swift package with the Mac app, helper, reference runner, MCP server and shared library. |
| `hosting/` | The hosting service of [Hosted apps](docs/hosted-apps/PRD.md), Ruby for AWS Lambda, tested on stand-ins and not yet run on AWS. |
| `infra/` | The CloudFormation templates and operator guides for the [account service](infra/accounts/README.md) and [Hosted apps](infra/hosted-apps/README.md). |
| `scripts/` | The repository's checks, the end-to-end runs with stand-in tools, the restore drill and the app build. |
| [`mcp/`](mcp/README.md) | Local developer MCP servers for agents working on this repository (starting with [mcp/code-graph/](mcp/code-graph/README.md)); separate from Leverage's shipped product MCP server in `mac/Sources/LeverageMCP/`. |
| `evals/` | The eval suites of two shipped rules: [specific details](evals/specific-details/README.md) and [outward action approval](evals/approves-actions/README.md). |
| [docs/onboarding/PRD.md](docs/onboarding/PRD.md) | Onboarding: the setup assistant and the setup checklist. |
| [docs/imaginarium/PRD.md](docs/imaginarium/PRD.md) | The Imaginarium: the gallery of ready-made project prompts. |
| [docs/subscription/README.md](docs/subscription/README.md) | The subscription and account menu design reference, with an offline preview. |
| [`marketing-page/`](marketing-page/) | Age of Lever, the public-facing site for Leverage. |
| [docs/design/](docs/design/README.md) | The design reference: a working mockup of the owner-facing screens. |
| [AGENTS.md](AGENTS.md) | Instructions for AI coding agents working in this repository. |
| [CONTRIBUTING.md](CONTRIBUTING.md) | How to propose changes, including the rules for AI-assisted contributions. |
| [MAINTENANCE.md](MAINTENANCE.md) | What to expect from the maintainer, and what is in and out of scope. |
| [SECURITY.md](SECURITY.md) | Supported versions, what is in scope, and how to report a vulnerability. |
| [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) | Expected behavior in project spaces. |
| [CHANGELOG.md](CHANGELOG.md) | Notable changes, release by release. |
| [docs/research/](docs/research/open-source-practices/README.md) | Research behind the project's repository practices: advice versus what young popular repositories do. |
| [docs/research/provider-terms/](docs/research/provider-terms/README.md) | What each provider's published terms say about driving its tool from another app and moving work between accounts, read on 2026-11-18. |
| [docs/research/prd-review/](docs/research/prd-review/README.md) | The adversarial review of the PRD: 89 findings for the owner to accept or reject. |

## Quick start

![The Task board in the app's design mockup, with a task in In progress](docs/onboarding/screenshots/assistant-6-task-board.png)

The picture is a screenshot of the design mockup of the Task board
([onboarding design](docs/onboarding/PRD.md)), in the dark appearance, with
sample data. It is not a capture of the shipped app.

Install the public beta, `v0.1.0-beta.11`, the newest supported beta
([SECURITY.md](SECURITY.md)):

1. You need an Apple Silicon Mac with macOS 14 or later and an internet
   connection for the first setup. The public app needs no Docker
   ([prerequisites](docs/DEPLOY.md#prerequisites),
   [installation help](https://ageoflever.com/help.html)).
2. Choose Download for Mac at <https://ageoflever.com/download/mac>. The
   marketing page shows the button once the
   [release manifest](https://ageoflever.com/.well-known/leverage-releases.json)
   names an approved build; if no approved installer is available, the link
   shows an availability notice with installation help. Open the disk image in
   Finder, drag Leverage into Applications and open it from Applications. Keep
   Gatekeeper on.
3. The first time you open your board, sign in online with a verified
   Leverage account. If you have none,
   [sign up](https://accounts.ageoflever.com/signup) and verify your email.
   The app checks its release status and opens its server itself; later it
   offers Update App when a newer approved build exists
   ([release status](docs/DEPLOY.md#release-status-and-rollback)).

Run the app from source, on a Mac with Docker Desktop running and Xcode 26
or later ([prerequisites](docs/DEPLOY.md#prerequisites)):

```bash
scripts/build_app.sh     # builds dist/Leverage.app, ad hoc signed
scripts/smoke_app.sh     # optional: starts it, checks the server and backup
open dist/Leverage.app
```

The build needs the network once, for the images. On first open, create the
sign-in (an email address and a password of at least 8 characters, with no
recovery), then follow [the first run](docs/DEPLOY.md#the-first-run).

To run only the server, from the repository root
([details](docs/DEPLOY.md#running-the-server-without-the-app)):

```bash
python3 -I scripts/make_env.py   # makes .env with secrets of its own
docker compose build
docker compose up -d
curl -s http://127.0.0.1:3000/v1/health
```

To run the API and Mac tests from the repository root:

```bash
docker compose run --rm api bin/rails test
(cd mac && swift test)
```

The full build, test, and check reference is in
[docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) (see [AGENTS.md](AGENTS.md#checks)
for agent rules and pull-request checks).

## Preview the marketing page locally

From the repository root, serve the static files:

```bash
python3 -m http.server 8765 --bind 127.0.0.1 --directory marketing-page
```

Open <http://127.0.0.1:8765/>. Run the workflow demo tests with
`node --test scripts/test_marketing_demo.mjs`.

## Getting involved

The most useful contribution right now is feedback on the requirements:

- **Discuss a requirement** by opening an
  [issue](https://github.com/yuric/leverage/issues).
- **Propose a change** with a pull request against
  [docs/PRD.md](docs/PRD.md). Pull requests are welcome at any time; you do
  not need to open an issue first.

Read [CONTRIBUTING.md](CONTRIBUTING.md) before you start, and
[MAINTENANCE.md](MAINTENANCE.md) to know what to expect: Leverage has one
maintainer, and responses are best effort.

## How it is built

Leverage is developed largely with AI coding agents, directed and reviewed by
the maintainer. Every change to `main` goes through a pull request and
automated checks. Contributors may use AI tools too, under the
[same rules](CONTRIBUTING.md#ai-assisted-contributions).

## Attribution

Leverage is created and maintained by Yuri ([@yuric](https://github.com/yuric))
and its contributors, listed in [AUTHORS](AUTHORS).

Codex, Grok, Claude, Gemini and the other provider names in this
repository belong to their respective owners. Leverage is an independent
project and is not affiliated with or endorsed by them.

## License

[MIT](LICENSE) © 2026 Leverage contributors.
