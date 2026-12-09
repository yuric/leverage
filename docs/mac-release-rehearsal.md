# Rehearse a beta installer on CAIO

The release operator runs these checks from a Mac with a pinned SSH host key and an authorized identity for CAIO. Configure the SSH alias `leverage-rehearsal-caio` or specify your configured alias through `LEVERAGE_CAIO_HOST`. An optional `LEVERAGE_CAIO_KEY` names the local identity file. SSH uses batch mode with strict host-key checking and agent forwarding disabled.

Before promotion, publish the candidate's build record and keep the previous approved download active. Pass the signed, notarized and stapled disk image plus the identifiers from its release record.

```sh
scripts/verify_mac_rehearsal.sh stage "$dmg" "$build_id" "$source_commit" "$sha256" > caio-stage.json
```

CAIO must be a physical Apple Silicon Mac without Docker, with a graphical login for the SSH account, normal Gatekeeper assessments and a writable Applications folder. Before it installs the candidate, and again after the launch, the check refuses to continue if it finds Docker Desktop in either Applications folder, a `docker` program in `/usr/local/bin`, `/opt/homebrew/bin`, `/usr/bin` or `~/.docker/bin`, a Docker socket, Docker Desktop's container or contexts, or a running `com.docker.backend`, `Docker Desktop`, `dockerd` or `containerd` process. The test copies the app with download quarantine intact, verifies its code signature, online notarization, and Gatekeeper execution assessment while quarantined, clears `com.apple.quarantine` so macOS does not prompt for a manual Open click, and launches the app through Launch Services. A stale or absent sign-in notice, a different executable, and a workspace that did not start this build all fail the test.

Each run gets a new application directory and support folder. The app starts its own native workspace there; the check requires the workspace's build record, which only the signed runtime writes, and the bundle's sealed markers to name this build in hosted mode. It then stops its own process and waits for the workspace to release its lock, so that PostgreSQL has stopped. The stage receipt records the exact disk image hash, source commit, build UUID, macOS, chip, `docker: absent` with the list of places checked, and the time the sign-in screen appeared. It covers opening the beta through that screen. Completing signup and opening an owner's board require their own verification.

After promotion, fetch the disk image anonymously from both website aliases and the tagged GitHub release asset on CAIO. Each URL must return the staged SHA-256 before the public receipt is emitted.

```sh
scripts/verify_mac_rehearsal.sh public "$tag" "$sha256" > caio-public.json
```

Both commands write one JSON object on success and report failures on standard error. Keep both receipts with the release record.
