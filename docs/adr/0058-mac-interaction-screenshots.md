# 0058. Screenshots in Mac interaction sharing

Status: Accepted

This supersedes [ADR 0057](0057-mac-recording-defaults.md) at the owner’s
request for FR-225, only where it says layout events and recordings omit
screen images.

## Context

Schematic replay shows where a click landed but not what the window showed.
The owner needs pictures of Leverage’s own window in recordings for usage
analysis. Pictures can show personal content.

## Decision

Pin MacInteractionKit 1.6.0 (revision
`e2a31aed28bb7ec0515f8345173d2555ec358009`) in LeverageApp only. Make
pictures part of interaction sharing rather than a separate setting. They
follow the existing sharing switch, its defaults and saved opt-outs, the
toolbar stop button and withdrawal. Pointer movement keeps its own switch.

While sharing is on, the SDK renders the content of Leverage’s own main
window in the app process about 350 ms after each mouse press and 400 ms
after each section change. It takes at most one picture every 300 ms and
400 per recording, and skips an unchanged picture. Each is a JPEG of at most
1 MiB and 2880 × 1800 pixels. Each picture also adds a `frame` event with
its SHA-256 hash, viewport and pixel size to the ordered event stream.
Leverage never records video, another window or app, or the desktop, and
needs no macOS Screen Recording permission.

The surfaces that already pause recording decide what is never pictured:
Credentials, Leverage’s subscription, any screen while an inline sign-in
code is waiting, and any window with a sheet attached. Private workspace
rehearsals never start a hosted recorder.

Upload each picture apart from event batches through the
[image upload](../ARCHITECTURE.md#interfaces), with the same publishable,
upload-only project key and no account credentials or cookies. Retry only
temporary failures. Keep at most 8 pictures waiting in memory, dropping the
oldest first, with five retries each. Turning off sharing, signing out and
session end discard waiting pictures. Failure to send never blocks work.

The Settings disclosure and the published privacy notice say that
recordings include pictures and what they can show.

## Alternatives considered

- A separate screenshots switch, off by default. Rejected by the owner:
  usage analysis needs the pictures.
- Record video or the screen. Rejected: it needs the macOS Screen Recording
  permission, is larger, and can capture other apps.

## Consequences

Installs that share today start sending pictures after they update, unless
the owner turned sharing off. Pictures use hosted storage and upload
bandwidth. A picture can show the owner’s email address, tasks, chats and
project names. Pictures follow the
[retention rules](../PRD.md#optional-mac-interaction-analytics) of other
recordings: kept 14 days, independently of Leverage account deletion. The
collector removes a picture once no retained recording refers to it. Only
the hosted project owner sees pictures, and can delete a recording or all
recordings. Exports contain picture hashes, not the images. Queue overflow,
a crash or shutdown can lose pictures. Older builds keep schematic-only
behavior.
