# 0057. Mac recording defaults and delivery

Status: Accepted

This supersedes [ADR 0055](0055-hosted-macinteractionkit.md) at the
owner’s request for FR-225.

[ADR 0058](0058-mac-interaction-screenshots.md) supersedes the statement
below that layout events omit screen images, when the owner turns on
screenshots.

## Context

The hosted collector rejects an entire invalid request. A SwiftUI
attachment’s visible region can exceed its bounds. A press in the extra
strip then produces a point outside the reported viewport. Rejecting the
batch also loses the durations of valid visits.

## Decision

Pin the MIT-licensed MacInteractionKit 1.5.0 in LeverageApp only. Use the
window content as the coordinate space of the eligible main window root.
Keep Leverage’s sensitive-surface checks and fixed identifiers. Feed the
SDK’s hosted encoder through the existing session and sharing gates.
Keep its ordered queue in memory. Report focus changes, five-second
checkpoints and section exits. Split rejected payloads to isolate a bad
row, keeping recording IDs and sequences on retries.

Enable the SDK's visual replay in the same eligible recording. It emits
bounded `layout` events with an array of nodes and the viewport size. Each
node contains a control role, a rectangle in whole points and an optional
static control ID. Untagged controls appear as unnamed shapes. Layout
events omit screen images, video, accessibility labels, text and values.

Distinguish an unset preference from a saved off switch for both sharing
and movement. Start both enabled on signed-in hosted accounts unless
overridden. A hosted preference takes priority over a legacy choice.
Keep the toolbar stop button, Settings controls and published disclosure.
Private workspace rehearsals never start a hosted recorder.

## Alternatives considered

- Continuing to use the view’s visible region alone can produce impossible
  replay coordinates.
- Resetting preferences on upgrade would undo explicit opt-outs.

## Consequences

A measured interval reaches the dashboard before a long tab visit ends.
After a storage pause outlasted the original five retries, Leverage
adopted the SDK's ordered retries with capped backoff. Respect the
collector's retry delay on HTTP 429 and 503. The queue is still bounded.
Overflow, a crash or shutdown can lose events. Withdrawal and session
end discard unsent events.
The [hosted endpoint](../ARCHITECTURE.md#interfaces), project access and
[retention rules](../PRD.md#optional-mac-interaction-analytics) stay in
place. Older builds keep their existing behavior.
