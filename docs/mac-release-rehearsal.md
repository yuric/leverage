# Rehearse a beta installer on CAIO

The release operator runs these checks from a Mac with a pinned SSH host key and an authorized identity for CAIO. Configure the SSH alias `leverage-rehearsal-caio` or specify your configured alias through `LEVERAGE_CAIO_HOST`. An optional `LEVERAGE_CAIO_KEY` names the local identity file. SSH uses batch mode with strict host-key checking and agent forwarding disabled.

Before promotion, publish the candidate's build record and keep the previous approved download active. Pass the signed, notarized and stapled disk image plus the identifiers from its release record.

```sh
scripts/verify_mac_rehearsal.sh stage "$dmg" "$build_id" "$source_commit" "$sha256" > caio-stage.json
```

CAIO must be a physical Apple Silicon Mac with Docker Desktop running, a graphical login for the SSH account, normal Gatekeeper assessments and a writable Applications folder. The test opens a quarantined copy of the app through Launch Services. If macOS requests an ordinary first-open confirmation, unlock CAIO and click Open. A stale or absent sign-in notice, a different executable, and a mismatched running server all fail the test.

Each run gets a new application directory, support folder and Compose project. The candidate server image must be absent at the start so the app exercises its bundled image. The check stops its own process and removes its own containers and volumes, then removes the build-specific image if it is unused. The stage receipt records the exact disk image hash, source commit, build UUID, macOS and Docker versions, chip and time the sign-in screen appeared. It covers opening the beta through that screen. Completing signup and opening an owner's board require their own verification.

After promotion, fetch the disk image anonymously from both website aliases and the tagged GitHub release asset on CAIO. Each URL must return the staged SHA-256 before the public receipt is emitted.

```sh
scripts/verify_mac_rehearsal.sh public "$tag" "$sha256" > caio-public.json
```

Both commands write one JSON object on success and report failures on standard error. Keep both receipts with the release record.
