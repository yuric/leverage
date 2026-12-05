# The native Mac workspace

The public **Leverage** app runs its workspace on the Mac without Docker:
Ruby 4.0.10, the production Rails bundle and PostgreSQL 17.12, signed inside
`Leverage.app/Contents/Helpers/Leverage Native Workspace.app`. The app
starts it through `ManagedGuestServer`, in its ordinary support folder
(`~/Library/Application Support/leverage`, or `LEVERAGE_SUPPORT_DIR`). The
database lives in `native/` there, the release record in
`server/release-status`, backups in `backups` and the runtime's log in
`logs/native-workspace.log`. Quitting the app closes PostgreSQL and the
workspace services; so does the app's process ending.

A later build reopens the same workspace. Before it runs a pending
migration, it writes a private `before-upgrade-*.dump` to `backups`,
restores and replays that dump in a staging database, and only then
migrates. If the backup cannot be verified, the workspace does not start
and its database is left as it was. An older build refuses a newer schema.
Importing a Docker beta workspace is not supported yet. The app also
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
for test in test_runtime test_upgrade; do
  "$work/runtime/ruby/bin/ruby" -I "$work/runtime/ruby/lib/ruby/gems/4.0.0/gems/minitest-6.0.0/lib" \
    "scripts/runtime-prototype/native/$test.rb"
done
```
