# 0026. Owner-initiated Mac updates

Status: Accepted

## Context

The owner wants the Mac app to offer an update in the side pane and to
install it in place, as Campus does. The bundled API must move with the
app. The release operator already controls which notarized disk image
owners receive through the release manifest and the permanent download.

## Decision

The public Mac app uses Sparkle 2.9.5 to present the install, verify the
signed update, replace the bundle and relaunch it. This supersedes the
third-party Swift package choice in
[ADR 0002](0002-pinned-versions-test-tools-and-code-units.md) for this
target. This decision carries forward all other choices in ADR 0002.
Leverage's existing release manifest authorizes the target. The
operator attaches a signed, single-release Sparkle appcast to the same
tagged GitHub release as the notarized DMG. The Leverage signing key binds
both the appcast and the stapled DMG to the installed public key.

The app checks availability separately from installation. It compares
public release sequences. A clean mainline source build can compare its
first-parent revision count with the approved build. Builds without that
metadata can compare marketing versions. A signed build replaced with another
build of the same source revision uses the download because Sparkle requires
a higher bundle version. Only an eligible Developer ID
installation can replace itself. Source builds use the permanent download
and keep their local workspace access policy.

## Alternatives considered

Applying every update in Finder makes the owner replace an installed app
by hand. Writing a bundle swapper would make Leverage responsible for
verifying, replacing and relaunching a running app across failures.

## Consequences

The release Mac keeps a Leverage-specific Ed25519 signing key. The
release procedure signs the final stapled bytes. New public builds embed
the framework and its license. Existing builds and older draft releases
keep their Finder recovery path. Release withdrawal, backup verification
and database compatibility checks still apply after relaunch.

[Sparkle 2.9.5](https://github.com/sparkle-project/Sparkle/releases/tag/2.9.5)
