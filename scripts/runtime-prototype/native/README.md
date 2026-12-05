# Private native Mac workspace

Open the disk image, copy **Leverage Native Candidate.app** to an Applications
folder and open the copy. Sign in with a verified hosted account. The signed
app runs Ruby 4.0.10, the production Rails bundle and PostgreSQL 17.12 on the
Mac. Its database, backups and release record live under
`~/Library/Application Support/Leverage Native Candidate`. Quit in the
Leverage menu to close PostgreSQL and the workspace services.

A later build of the candidate reopens the same workspace. Before it runs
a pending migration, it writes a private `before-upgrade-*.dump` to
`backups`, restores and replays that dump in a staging database, and only
then migrates. If the backup cannot be verified, the workspace does not
start and its database is left as it was. An older build refuses a newer
schema. The candidate
includes the signed image builder and registry client of the helper build
pinned in `helper-input.json`. The staged release record expires after
seven days.

The hosted API reads its sealed hosted mode and build UUID from
`api/config/native-release` inside the signed bundle, and its release
permit from `server/release-status` in the support folder
(`api/lib/leverage/release_paths.rb`). The offline lease uses the Mac's
boot session UUID and a monotonic clock that keeps counting during sleep
(`api/lib/leverage/lease_clock_source.rb`). The download has a Developer ID signature and lacks Apple
notarization. The first installed GUI run used macOS 26.5.1 on Apple Silicon.
The native code targets macOS 14.

## Moving a Docker beta workspace

Before it creates a new workspace, the candidate looks for the Docker
beta's support folder (`~/Library/Application Support/leverage`). The owner
can choose it, start a new workspace or cancel. The beta must have the
same applied migrations as the candidate's API, contain a populated
workspace and have no live app waiting for approval or deploying. Those
images exist only in the beta's Docker engine. Quit the beta app. Its
Compose services keep running; keep Docker Desktop running for the export.
If Docker is stopped or missing, or a step fails, the import stops with an
alert naming the step; fix it and choose Try again. Quitting during the
export ends the running Docker command.

The app (`mac/Sources/LeverageAppServices/InstalledBeta*.swift`) writes the
same `runtime-cutover` checkpoint as `scripts/beta_runtime_cutover.py`
(docs/DEPLOY.md). `runtime.rb` performs the destination steps through
`bin/restore` (`api/lib/leverage/runtime_handoff.rb`) before the API, sweep
or backup start:

1. The runtime writes its profile to `runtime-import/reply/target.json`.
2. The app checks the beta's engine, volume, containers and schema. It
   stops the beta's API, sweep and backup and runs replay and audit. It
   dumps the database, records each workspace's watermarks and parks the
   beta's `server/.env` in `runtime-cutover`. Then it removes the
   database container. The volume and existing backups stay. It copies
   the dump and checkpoint to `runtime-import/input`.
3. The runtime restores into a staging database, checks the digest and
   watermarks, replays and audits it, and publishes it closed to every
   connection with `reply/receipt.json`.
4. The app records the handoff in the beta's checkpoint. It installs the
   copied login settings into `accounts`, and the review snapshots of live
   apps not yet built into `snapshots`; the helper checks each snapshot's
   hash before it builds. It leaves `server/MOVED-TO-NATIVE.txt` beside the
   fenced `.env` and writes `input/handed-off.json`.
5. The runtime enables the database and records `reply/enabled`, then
   starts normally.

Each step resumes after an interruption. A failed runtime step is named in
`reply/failed`. Before step 4, reopening the app and choosing **Reopen
Beta** restores the beta's `.env` so the beta app can reopen its volume.
Docker is needed only if the `.env` was already parked. The import, including its PostgreSQL cluster, moves to
`abandoned-<id>` in the support folder. Nothing is deleted. After step 4,
only the native workspace runs the sweep and backup, and the beta app
reports a missing database password. Do not give it a new one. A return to
the beta needs the reverse restore in docs/DEPLOY.md. The owner signs in
again, and agents reconnect because the restore ends every bearer token.

## Build on Apple Silicon

Run from the repository root with Xcode and pkg-config available. Set
`work` to a private working directory without spaces. Set `archives` to the
directory containing the three pinned source archives named by
`build-ruby.sh`; set `cache` to the gem archive cache for the checked
Gemfile.lock, including its arm64 Darwin gems.

```sh
scripts/runtime-prototype/native/build-ruby.sh "$work/runtime" "$archives" "$cache"
swift build --package-path mac --scratch-path "$work/swift" --arch arm64 \
  -c release --product LeverageApp \
  -Xswiftc -DLEVERAGE_MANAGED_CANDIDATE -Xswiftc -DLEVERAGE_NATIVE_CANDIDATE
```

Set `api` to the API source matching the helper's contract, `pg` to the signed
private PostgreSQL 17.12 disk image, `helper` to the signed production-origin
candidate app containing the image builder and crane, and `keys` to the
verified hosting receipt **public** keys. Set `LEVERAGE_SIGNING_IDENTITY` to
the Developer ID Application signing identity in the local keychain. The
packager checks the PostgreSQL and key digests and the helper app's signature.

```sh
python3 scripts/runtime-prototype/native/package.py \
  --ruby "$work/runtime/ruby" --gems "$work/runtime/gems" \
  --notices "$work/runtime/notices" --gui "$work/swift/release/LeverageApp" \
  --api "$api" --pg "$pg" --helper-app "$helper" --receipt-keys "$keys" \
  --out "$work/installer"
codesign --verify --deep --strict "$work/installer/stage/Leverage Native Candidate.app"
codesign --verify --strict "$work/installer/Leverage-Native-Candidate-arm64.dmg"
```

The output directory must be new. It contains the signed installer and a
receipt with the fresh build UUID, installer digest and sealed inputs.

`Notices` in the workspace app holds the Ruby, OpenSSL, libyaml, MIT
Kerberos and PostgreSQL 18 (the libpq inside the pg gem) notices.
`gem-notices.rb` writes `Notices/production-gems.json`: each production
gem's declared licenses, archive digest from `Gemfile.lock` and the notice
files shipped in the bundle. It fails when a gem has no license text.
PostgreSQL 17.12 carries its own notices in `postgres/notices`.

Test the runtime and the lease clock with the built Ruby:

```sh
for test in test_runtime test_upgrade test_import; do
  "$work/runtime/ruby/bin/ruby" -I "$work/runtime/ruby/lib/ruby/gems/4.0.0/gems/minitest-6.0.0/lib" \
    "scripts/runtime-prototype/native/$test.rb"
done
```
