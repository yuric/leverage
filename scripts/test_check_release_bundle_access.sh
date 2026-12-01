#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
script="$root/scripts/check_release_bundle_access.sh"
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
app="$fixture/Leverage.app"
resources="$app/Contents/Resources"
mkdir -p "$app/Contents/MacOS" "$resources"
python3 -I "$root/scripts/app_compose.py" --public-release --output "$resources/compose.yaml"
cp "$resources/compose.yaml" "$fixture/public.yaml"
printf '%s\n' 'https://accounts.ageoflever.com' \
  'https://ageoflever.com/.well-known/leverage-releases.json' \
  'com.ageoflever.accounts' > "$app/Contents/MacOS/LeverageApp"

make_image() {
  python3 -I - "$app" "$@" <<'PY'
import io
from hashlib import sha256
import json
import plistlib
from pathlib import Path
import sys
import tarfile

app = Path(sys.argv[1])
mode, image_build, rails_env = sys.argv[2:]
build = "01234567-89ab-cdef-0123-456789abcdef"
tag = f"release-{build}-arm64"
(app / "Contents/Info.plist").write_bytes(plistlib.dumps({
    "LeverageBuildID": build,
    "LeverageAPIImageTag": tag,
}))

def add(archive, name, data):
    member = tarfile.TarInfo(name)
    member.size = len(data)
    archive.addfile(member, io.BytesIO(data))

layer = io.BytesIO()
with tarfile.open(fileobj=layer, mode="w") as archive:
    if mode == "deleted":
        add(archive, "etc/.wh.leverage-owner-auth", b"")
    elif mode != "missing":
        add(archive, "etc/leverage-owner-auth", f"{mode}\n".encode())
    add(archive, "etc/leverage-release-build", f"{image_build}\n".encode())

base = io.BytesIO()
with tarfile.open(fileobj=base, mode="w") as archive:
    add(archive, "etc/hostname", b"fixture\n")
    if mode == "deleted":
        add(archive, "etc/leverage-owner-auth", b"hosted\n")

with tarfile.open(app / "Contents/Resources/leverage-api.tar.gz", "w:gz") as archive:
    def blob(data):
        name = f"blobs/sha256/{sha256(data).hexdigest()}"
        add(archive, name, data)
        return name

    layers = [blob(base.getvalue()), blob(layer.getvalue())]
    config = blob(json.dumps({
        "os": "linux", "architecture": "arm64",
        "config": {
            "Env": [f"RAILS_ENV={rails_env}"],
            "Entrypoint": ["/rails/bin/docker-entrypoint"],
            "Cmd": ["./bin/rails", "server"],
        },
    }).encode())
    add(archive, "manifest.json", json.dumps([{
        "Config": config, "RepoTags": [f"leverage-api:{tag}"], "Layers": layers,
    }]).encode())
PY
}

assert_rejected() {
  local finding=$1
  if "$script" "$app" > "$fixture/output" 2>&1; then
    echo "Expected release bundle verification to reject $finding." >&2
    exit 1
  fi
  if ! grep -Fq -- "$finding" "$fixture/output"; then
    cat "$fixture/output" >&2
    echo "Expected release bundle verification to report $finding." >&2
    exit 1
  fi
}

build=01234567-89ab-cdef-0123-456789abcdef
make_image hosted "$build" production
"$script" "$app"
make_image development "$build" production
assert_rejected 'hosted sign-in marker'
make_image missing "$build" production
assert_rejected 'hosted sign-in marker'
make_image deleted "$build" production
assert_rejected 'hosted sign-in marker'
make_image hosted "$build" development
assert_rejected 'production mode'
make_image hosted 00000000-0000-0000-0000-000000000000 production
assert_rejected 'API image build marker'
make_image hosted "$build" production

sed 's/127\.0\.0\.1:/0.0.0.0:/' "$fixture/public.yaml" > "$resources/compose.yaml"
assert_rejected 'loopback'
sed 's|/run/leverage-release:ro|/run/leverage-release|' "$fixture/public.yaml" > "$resources/compose.yaml"
assert_rejected 'read-only release permit'
sed '/LEVERAGE_MCP_COMMAND:/a\
      LEVERAGE_PROVIDER_API_BASE: http://127.0.0.1:4000
' "$fixture/public.yaml" > "$resources/compose.yaml"
assert_rejected 'unexpected environment setting: LEVERAGE_PROVIDER_API_BASE'
cp "$fixture/public.yaml" "$resources/compose.yaml"

python3 -I - "$app/Contents/Info.plist" <<'PY'
import plistlib
from pathlib import Path
import sys

info = Path(sys.argv[1])
settings = plistlib.loads(info.read_bytes())
settings["LSEnvironment"] = {"LEVERAGE_API_URL": "http://127.0.0.1:4000"}
info.write_bytes(plistlib.dumps(settings))
PY
assert_rejected 'must not inject a launch environment'
make_image hosted "$build" production

mv "$app/Contents/MacOS/LeverageApp" "$fixture/executable"
printf '%s\n' 'development executable' > "$app/Contents/MacOS/LeverageApp"
assert_rejected 'public app markers'
mv "$fixture/executable" "$app/Contents/MacOS/LeverageApp"

mv "$resources/leverage-api.tar.gz" "$fixture/image"
assert_rejected 'leverage-api.tar.gz'
mv "$fixture/image" "$resources/leverage-api.tar.gz"
mv "$app/Contents/Info.plist" "$fixture/plist"
assert_rejected 'Info.plist'
mv "$fixture/plist" "$app/Contents/Info.plist"
mv "$resources/compose.yaml" "$fixture/compose.yaml"
assert_rejected 'compose.yaml'

# Compose 2.40 inlines the env file into each service's environment and drops
# env_file. Those app-written keys must pass; any other key must still fail.
real_docker=$(command -v docker)
mkdir -p "$fixture/shim"
cat > "$fixture/shim/docker" <<SHIM
#!/usr/bin/env bash
"$real_docker" "\$@" | python3 -I -c '
import json, os, sys
config = json.load(sys.stdin)
extra = os.path.exists("$fixture/extra-key") and open("$fixture/extra-key").read().strip()
override = os.path.exists("$fixture/override-key") and open("$fixture/override-key").read().strip()
for service in config["services"].values():
    for item in service.pop("env_file", []):
        for line in open(item["path"]).read().splitlines():
            key, _, value = line.partition("=")
            service.setdefault("environment", {})[key] = value
    if extra:
        service.setdefault("environment", {})[extra] = "x"
    if override:
        service["environment"][override] = "true"
json.dump(config, sys.stdout)
'
SHIM
chmod +x "$fixture/shim/docker"
make_image hosted "$build" production
cp "$fixture/public.yaml" "$resources/compose.yaml"
PATH="$fixture/shim:$PATH" "$script" "$app"
echo LEVERAGE_DEV_LOGIN > "$fixture/extra-key"
if PATH="$fixture/shim:$PATH" "$script" "$app" > "$fixture/output" 2>&1 \
  || ! grep -Fq 'unexpected environment setting: LEVERAGE_DEV_LOGIN' "$fixture/output"; then
  cat "$fixture/output" >&2
  echo "Expected an inlined env file plus an extra key to be rejected by name." >&2
  exit 1
fi
rm "$fixture/extra-key"
for key in RAILS_FORCE_SSL API_IMAGE_TAG SECRET_KEY_BASE; do
  echo "$key" > "$fixture/override-key"
  if PATH="$fixture/shim:$PATH" "$script" "$app" > "$fixture/output" 2>&1 \
    || ! grep -Fq "overrides an environment setting: $key" "$fixture/output"; then
    cat "$fixture/output" >&2
    echo "Expected a changed $key value to be rejected by name." >&2
    exit 1
  fi
done
