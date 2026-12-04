#!/usr/bin/env bash
set -euo pipefail
umask 077
here=$(cd "$(dirname "$0")" && pwd)
if [[ "$#" != 3 || ! -f "$1" || ! -f "$2" ]]; then
  echo "Usage: $0 VERIFIED_OCI_ARCHIVE CRANE_DARWIN_ARM64_TAR_GZ LOCAL_API_IMAGE" >&2
  exit 2
fi
archive=$1
crane_archive=$2
api_image=$3
repo=$(cd "$here/../../../.." && pwd)
python3 -I "$here/../verify-artifact.py" "$archive"
test "$(shasum -a 256 < "$crane_archive" | cut -d ' ' -f1)" = 2231fc8df8806d20d680ff1225db44e095a55dd6ac1ae8eced4faf4b278b78fb
state=$(mktemp -d /private/tmp/lv-direct-custody-XXXXXX)
scope=$(basename "$state" | tr '[:upper:]' '[:lower:]')
app_pid=
cleanup() {
  test -z "$app_pid" || kill "$app_pid" 2>/dev/null || true
  docker rm -fv "$scope-test" "$scope-registry" "$scope-db" >/dev/null 2>&1 || true
  docker network rm "$scope" >/dev/null 2>&1 || true
  rm -r -- "$state"
}
trap cleanup EXIT
mkdir "$state/ipc" "$state/bin"
tar -xzf "$crane_archive" -C "$state/bin" crane
git -C "$repo" archive HEAD api hosting | tar -xf - -C "$state"
python3 -I "$here/stage-artifacts.py" "$archive" "$state"
pg_image=postgres:17.12-trixie@sha256:97fb53376be3e4fb1a8a61421daa69dcc3bf2fa39bda3259f5245f9a455af1a9
reg_image=registry@sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373
docker network create "$scope" >/dev/null
password=$(openssl rand -hex 24)
db_password=$(openssl rand -hex 32)
printf '%s' "$password" > "$state/ipc/password"
printf '%s' "$password" | docker run --rm -i --network none --entrypoint bundle "$api_image" exec ruby -rbcrypt -e 'puts "probe:"+BCrypt::Password.create(STDIN.read)' > "$state/htpasswd"
docker run -d --name "$scope-db" --network "$scope" --network-alias db -e POSTGRES_PASSWORD="$db_password" "$pg_image" >/dev/null
docker run -d --name "$scope-registry" --network "$scope" --network-alias registry -p 127.0.0.1::5000 \
  -v "$state/htpasswd:/auth/htpasswd:ro" -e REGISTRY_AUTH=htpasswd -e REGISTRY_AUTH_HTPASSWD_REALM=local \
  -e REGISTRY_AUTH_HTPASSWD_PATH=/auth/htpasswd "$reg_image" >/dev/null
port=$(docker port "$scope-registry" 5000/tcp | sed -n 's/^127.0.0.1://p')
endpoint="127.0.0.1:$port"
printf '%s' "$endpoint" > "$state/ipc/registry"
mkdir "$state/anon"
for _ in {1..50}; do
  status=$(curl -s -o /dev/null -w '%{http_code}' "http://$endpoint/v2/" || true)
  [[ "$status" == 401 ]] && break
  sleep 0.2
done
test "$status" = 401
test "$(curl -s -o /dev/null -w '%{http_code}' -X POST "http://$endpoint/v2/apps/preapproval/blobs/uploads/")" = 401
if env -i PATH=/usr/bin:/bin HOME="$state/anon" DOCKER_CONFIG="$state/anon" "$state/bin/crane" push --insecure "$state/approved" "$endpoint/apps/preapproval:before" >"$state/anonymous.log" 2>&1; then exit 1; fi
grep -iq 'UNAUTHORIZED' "$state/anonymous.log"
echo "Anonymous registry upload refused with HTTP 401."
cp "$here/workspace_test.rb" "$state/api/test/engine/approval_test.rb"
# All code, the database, Image Distribution, credentials and the workspace are disposable.
# The guest has no cloud credentials; the hosting World uses only local adapters.
docker run --rm --name "$scope-test" --network "container:$scope-registry" --user 0:0 \
  -v "$state/api:/rails" -v "$state/hosting:/hosting:ro" -v "$state/ipc:/ipc" \
  -e DATABASE_URL=postgres://postgres@db:5432 -e PGPASSWORD="$db_password" -e PARALLEL_WORKERS=1 -e RAILS_ENV=test \
  -e SECRET_KEY_BASE_DUMMY=1 "$api_image" bin/rails test test/engine/approval_test.rb > "$state/rails.log" 2>&1 &
app_pid=$!
for _ in {1..360}; do
  [[ -f "$state/ipc/grant" ]] && break
  if ! kill -0 "$app_pid" 2>/dev/null; then cat "$state/rails.log"; exit 1; fi
  sleep 0.5
done
test -s "$state/ipc/grant" || { cat "$state/rails.log"; exit 1; }
python3 -I "$here/push.py" "$state" "$state/bin/crane"
touch "$state/ipc/pushed"
status=0; wait "$app_pid" || status=$?
app_pid=
cat "$state/rails.log"
exit "$status"
