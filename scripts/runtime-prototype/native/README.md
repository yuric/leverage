# The native Mac workspace

The public **Leverage** app runs its workspace on the Mac without Docker:
Ruby 4.0.10, the production Rails bundle and PostgreSQL 17.12, signed inside
`Leverage.app/Contents/Helpers/Leverage Native Workspace.app`. The app
starts it through `ManagedGuestServer`, in its ordinary support folder
(`~/Library/Application Support/leverage`, or `LEVERAGE_SUPPORT_DIR`). The
database lives in `native/` there, the release record in
`native-release-status`, backups in `backups` and the runtime's log in
`logs/native-workspace.log`. A Docker beta in the same folder keeps its
own release record in `server/release-status`; its API refuses every
request under another build's record, so this build never writes there.
Quitting the app closes PostgreSQL and the workspace services; so does the
app's process ending.

A later build reopens the same workspace. Before it runs a pending
migration, it writes a private `before-upgrade-*.dump` to `backups`,
restores and replays that dump in a staging database, and only then
migrates. If the backup cannot be verified, the workspace does not start
and its database is left as it was. An older build refuses a newer schema.
The app also
bundles the signed image builder and registry client (crane) of the image
tools build pinned in `helper-input.json`; its helper builds and pushes
live apps only with them and never uses Docker. When either is missing it
holds the build with `bundled_image_tools_unavailable`.

The hosted API reads its sealed hosted mode and build UUID from
`api/config/native-release` inside the signed bundle, and its release
permit from the record path the runtime passes in `LEVERAGE_RELEASE_RECORD`
(`api/lib/leverage/release_paths.rb`). The runtime accepts only a workspace,
permit and control folder inside one support folder that only the user can
write. The offline lease uses the Mac's boot session UUID and a monotonic
clock that keeps counting during sleep
(`api/lib/leverage/lease_clock_source.rb`). The native code targets
macOS 14; the first installed GUI run used macOS 26.5.1 on Apple Silicon.

## Moving a Docker beta workspace

The public app and the Docker beta share one support folder, so the move
happens in place, under the app's own `app.lock`, which already keeps the
beta app closed. When the app finds the beta's `server/compose.yaml` and
`server/.env` there, it offers to move the beta's workspace before the
native one starts, unless `native/populated` exists. `runtime.rb` writes
that marker once its database has a workspace or an event. Builds before
this one never wrote it, and the app cannot read the database, so it
offers the move over an unmarked `native/` too; the runtime checks the
database first (step 1). **Start New Workspace** writes
`beta-import-declined` so the offer is not shown again. Logins' settings
(`accounts`), review snapshots (`snapshots`) and `backups` are already
where the native workspace reads them and are not copied.

The beta's applied migrations must be the app's API's or the earliest of
them, as v0.1.0-beta.8's are: the runtime runs the rest in its staging
copy (step 3). A beta newer than the app, or with a migration the app does
not have, is refused before anything stops. The beta must also contain a
populated workspace and have no live app requested, approved or deploying
(checked before and again after its writers stop). Those images exist
only in the beta's Docker engine. Its Compose services keep running
after the beta app quits; keep Docker Desktop running for the export. If
Docker is stopped or missing, or a step fails, the import stops with an
alert naming the step; fix it and reopen Leverage to try again. Quitting
during the export ends the running Docker command.

The app (`mac/Sources/LeverageAppServices/InstalledBeta*.swift`) writes the
same `runtime-cutover` checkpoint as `scripts/beta_runtime_cutover.py`
(docs/DEPLOY.md). `runtime.rb` performs the destination steps through
`bin/restore` (`api/lib/leverage/runtime_handoff.rb`) before the API, sweep
or backup start:

1. The runtime drops a native `leverage_production` that has no workspace
   and no event, or refuses (`reply/failed` names `populated`) and marks
   the workspace populated if it has either. Then it writes its profile to
   `runtime-import/reply/target.json`. The app waits for this answer
   before it needs Docker.
2. The app checks the beta's engine, volume, containers and migrations
   against the profile's. It stops the beta's API, sweep and backup and
   runs replay and audit. It dumps the database, records each workspace's
   watermarks and parks the beta's `server/.env` in `runtime-cutover`,
   leaving an empty folder in its place. Then it removes the database
   container. The volume and existing backups stay. It copies the dump and
   checkpoint to `runtime-import/input`.
3. The runtime restores into a staging database, checks the digest and
   watermarks, runs the migrations the beta lacks, replays and audits it,
   and publishes it closed to every connection with `reply/receipt.json`.
   Staging clears the copy's backup history, so the native backup never
   prunes the beta's dumps.
4. The app records the handoff in the beta's checkpoint, leaves
   `server/MOVED-TO-NATIVE.txt` beside the fenced `.env` and writes
   `input/handed-off.json`.
5. The runtime enables the database and records `reply/enabled`, then
   starts normally.

Each step resumes after an interruption. A failed runtime step is named in
`reply/failed`. Before step 4, reopening the app (or Try again) offers
**Finish Moving**, **Start New Workspace** and **Reopen Beta**. The last
two leave the beta as it was, restoring its `.env` so the beta app can
reopen its volume; Docker is needed only if the `.env` was already
parked. Start New Workspace then opens a workspace in the same start and
the beta is not offered again. The import moves to `abandoned-<id>` in the
support folder. `native/` goes with it only if this import's runtime
published its profile (step 1 cleared the database) and nothing has marked
it populated; any other `native/` stays where it is. Nothing is deleted.
After step 4, only the native workspace runs the sweep and backup, and the
beta app reports a missing database password. Do not give it a new one. A
return to the beta needs the reverse restore in docs/DEPLOY.md, which an
older beta cannot make from a workspace the import migrated. The export
taken at the fence stays in `runtime-cutover/source.dump`, and the beta's
volume as it was. The owner signs in again, and agents reconnect because
the restore ends every bearer token.

## Build on Apple Silicon

Building needs Xcode and pkg-config, and no Docker. Set `work` to a private
working directory without spaces. Set `archives` to the directory containing
the three pinned source archives named by `build-ruby.sh`; set `cache` to
the gem archive cache for the checked `Gemfile.lock`, including its arm64
Darwin gems.

```sh
scripts/runtime-prototype/native/build-ruby.sh "$work/runtime" "$archives" "$cache"
```

Then make the inputs folder `scripts/build_mac_release.sh` reads from
`LEVERAGE_NATIVE_INPUTS` (links are fine):

| Name | What |
| --- | --- |
| `ruby/`, `gems/`, `notices/` | the Ruby install, the production gems and the notices `build-ruby.sh` made |
| `postgres.dmg` | the signed private PostgreSQL 17.12 disk image |
| `image-tools.app` | the signed build named in `helper-input.json`, holding the image builder and crane |
| `receipt-keys.json` | the verified hosting receipt **public** keys |

`package.py` checks the PostgreSQL and key digests, the image tools'
signature, build and file digests, and that every Ruby, gem and PostgreSQL
binary targets macOS 14 and links only system libraries. It signs them with
the hardened runtime and a secure timestamp (the PostgreSQL disk image's
own signatures have no timestamp) and refuses a workspace binary, crane or
image builder without both, as notarization would. With
`LEVERAGE_SIGNING_IDENTITY` set to the Developer ID Application identity:

```sh
LEVERAGE_NATIVE_INPUTS="$work/inputs" scripts/build_mac_release.sh --local-candidate
```

`build_app.sh --native-release` builds the Swift programs from `git archive`
of the commit, adds the workspace with `package.py` and signs the app;
`build_mac_release.sh` checks it with `scripts/check_release_bundle_access.sh`
and makes the disk image.

`Notices` in the workspace app holds the Ruby, OpenSSL, libyaml, MIT
Kerberos and PostgreSQL 18 (the libpq inside the pg gem) notices.
`gem-notices.rb` writes `Notices/production-gems.json`: each production
gem's declared licenses, archive digest from `Gemfile.lock` and the notice
files shipped in the bundle. It fails when a gem has no license text.
`gem-libraries.rb` checks the bundle against `gem-libraries.json`, which
the release SBOM reads. It checks the Bundler Ruby ships, which gems have
compiled code, and the version of each library compiled into them. A
mismatch fails the build.
PostgreSQL 17.12 carries its own notices in `postgres/notices`.

Test the runtime and the lease clock with the built Ruby:

```sh
for test in test_runtime test_upgrade test_import; do
  "$work/runtime/ruby/bin/ruby" -I "$work/runtime/ruby/lib/ruby/gems/4.0.0/gems/minitest-6.0.0/lib" \
    "scripts/runtime-prototype/native/$test.rb"
done
```

`test_serve.rb` starts the API as the runtime does, Puma on the listener
the runtime reserved, and asks `/v1/health`. It needs the Rails app and its
gems, so CI runs it in the API image, from the repository root:

```sh
docker compose run --rm -e LEVERAGE_NATIVE_TEST_API=/rails \
  -v "$PWD/scripts/runtime-prototype/native:/native:ro" api ruby /native/test_serve.rb
```
