# 0055. Send Mac interactions to hosted MacInteractionKit

Status: Superseded by 0057

This decision supersedes [ADR 0054](0054-optional-mac-interaction-analytics.md)
for new Mac builds at the owner's request.

## Context

FR-225 needs click counts, time spent in each section and schematic replay.
The hosted MacInteractionKit service provides the collector, dashboard and
replay player for the SDK already used by LeverageApp.

## Decision

LeverageApp continues to own consent, sensitive surface exclusions, fixed
section and control IDs, and recorded outcomes. Pin its MIT-licensed
[MacInteractionKit](https://github.com/yuric/MacInteractionKit) dependency
to version 1.1.0, revision `1baa7582c3327b9e675f6c134743478c779f9e52`.
LeverageKit sends batches directly to the
[hosted interface](../ARCHITECTURE.md#interfaces) with the Leverage project's
publishable, upload-only app key. Keep delivery behind both the native
session gate and the consent gate. A new consent preference starts off per
account and Mac for the new destination.

## Alternatives considered

- The account collector in ADR 0054 provides aggregate reports and export
  for offline replay. The hosted dashboard combines those workflows.

## Consequences

The service groups events by pseudonymous random recording ID. Leverage
account tokens, account IDs and workspace data stay out of the upload.
Operators authorized for the Leverage project can inspect schematic replay
and remove individual recordings in the hosted dashboard. The
[retention and deletion rules](../PRD.md#optional-mac-interaction-analytics)
distinguish hosted recordings from legacy account-linked data. Older
builds can continue to use the
[accounts endpoint](../../accounts/README.md#mac-interaction-analytics).
Historical account data stays in the account service until its normal
deletion or expiry.
