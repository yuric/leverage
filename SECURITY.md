# Security Policy

## Supported versions

Only the newest public beta receives security fixes. To get a fix, update
to it with **Update App** or the download on the
[website](https://ageoflever.com/download/mac). Fixes also land on `main`.

| Version | Status | Security fixes |
| --- | --- | --- |
| v0.1.0-beta.508 | Approved, newest | Yes |
| v0.1.0-beta.505 | Approved, superseded | No |
| v0.1.0-beta.504 | Withdrawn, never approved | No |
| v0.1.0-beta.499 | Approved, superseded | No |
| v0.1.0-beta.495 | Approved, superseded | No |
| v0.1.0-beta.494 | Approved, superseded | No |
| v0.1.0-beta.490 | Approved, superseded | No |
| v0.1.0-beta.485 | Approved, superseded | No |
| v0.1.0-beta.483 | Approved, superseded | No |
| v0.1.0-beta.482 | Approved, superseded | No |
| v0.1.0-beta.16 | Approved, superseded | No |
| v0.1.0-beta.15 | Approved, superseded | No |
| v0.1.0-beta.14 | Approved, superseded | No |
| v0.1.0-beta.13 | Approved, superseded | No |
| v0.1.0-beta.11 | Approved, superseded | No |
| v0.1.0-beta.10 | Withdrawn, never approved | No |
| v0.1.0-beta.9 | Approved, superseded | No |
| v0.1.0-beta.8 | Approved, superseded | No |
| v0.1.0-beta.7 | Approved, superseded | No |
| v0.1.0-beta.6 | Approved, superseded | No |
| v0.1.0-beta.5 | Withdrawn, never approved | No |
| v0.1.0-beta.4 | Approved, superseded | No |
| v0.1.0-beta.3 | Approved, superseded | No |
| v0.1.0-beta.2 | Withdrawn | No |
| v0.1.0-beta.1 | Withdrawn | No |

"Approved" and "withdrawn" are the states in the
[release status](docs/DEPLOY.md#release-status-and-rollback). The table
is updated when a build is promoted or withdrawn.

## Verifying a download

The Mac disk image is signed with a Developer ID, notarized by Apple and
stapled, so macOS Gatekeeper checks it on first launch. Each release
publishes a `SHA256SUMS` file; compare it with `shasum -a 256` of the
download. In-app updates are signed with Leverage's Sparkle key, which the
app checks before installing. The beta release command keeps a software
bill of materials of each released disk image, but does not yet publish
it with the release, and releases do not yet carry provenance
attestations.

## Reporting a vulnerability

**Please do not report security vulnerabilities in public issues, pull
requests, or discussions.**

Report them privately through GitHub:

1. Go to the repository's
   [Security tab](https://github.com/yuric/leverage/security).
2. Choose **Report a vulnerability**
   ([direct link](https://github.com/yuric/leverage/security/advisories/new)).
3. Describe the issue.

A useful report includes:

- what is affected (file, component, version or commit);
- how to reproduce it, ideally with a minimal proof of concept;
- the impact you believe it has;
- any fix or mitigation you have in mind.

## AI-assisted reports

Reports found or drafted with the help of AI tools are welcome, on one
condition: you have verified the finding yourself. Before you report:

- reproduce the problem, and include the steps that worked for you;
- confirm that the code or configuration you describe exists in this
  repository, at the commit you name;
- say which tool you used.

A model-generated report that nobody has reproduced is not a security report
and will be closed. See also
[AI-assisted contributions](CONTRIBUTING.md#ai-assisted-contributions).

## What to expect

Leverage has one maintainer (see the
[maintenance policy](MAINTENANCE.md)), so these are targets rather than
guarantees:

- acknowledgement of your report within 7 days;
- an assessment, and a plan if the report is confirmed, within 30 days;
- credit in the published advisory, unless you prefer to stay anonymous.

Please give us a reasonable chance to release a fix before you disclose the
issue publicly. We will coordinate the disclosure date with you.

## Scope

In scope, in the code and configuration of this repository and in the
services it describes:

- the Mac app, its helper and its MCP server;
- the local API that runs on the owner's Mac;
- the account service at `accounts.ageoflever.com`;
- the hosting service for Hosted apps, once it is deployed;
- the marketing site at `ageoflever.com`.

Out of scope:

- third-party provider tools (Claude Code, Codex, Gemini, Antigravity, Grok
  and opencode) and the providers' own services: report those to their
  makers;
- what the owner's own agents write or do with their own tools and
  accounts, including the output of an app an agent built;
- vulnerabilities in third-party dependencies (report those upstream,
  though we want to know if Leverage is affected);
- problems that require an already-compromised machine or account.
