#!/usr/bin/env bash
# Check a hosted-mode workspace lock with the real API, helper and runner.
# The mounted initializer replaces grant redemption and observes a refused
# verdict. Every provider tool is a copy of the checked-in stand-ins.
set -euo pipefail

cd "$(dirname "$0")/.."
export COMPOSE_PROJECT_NAME=lev-hosted API_IMAGE_TAG=lev-hosted
scratch="${LEVERAGE_E2E_SCRATCH:-/tmp/.build-hosted/hosted-e2e}"
out=$(mktemp -d /tmp/lev-hosted-e2e.XXXXXX)
out=$(cd "$out" && pwd -P)
touch "$out/verdict-status"
chmod 666 "$out/verdict-status"
printf '%s\n' hosted > "$out/owner-auth"

cat > "$out/stand_in.rb" <<'RUBY'
module StandInGrant
  def redeem(_grant)
    Leverage::HostedAccount::Identity.new("a0010000-0000-4000-8000-000000000001", "hosted-test@example.invalid")
  end
end

Rails.application.config.to_prepare do
  Leverage::HostedAccount.singleton_class.prepend(StandInGrant)
end

class HostedLockObservation
  def initialize(app)
    @app = app
  end

  def call(env)
    response = @app.call(env)
    if [401, 423].include?(response.first) && env.fetch("PATH_INFO").end_with?("/verdict")
      File.write("/tmp/hosted-verdict-status", response.first.to_s)
    end
    response
  end
end

Rails.application.config.middleware.use HostedLockObservation
RUBY

cat > "$out/compose.yaml" <<YAML
services:
  api:
    volumes:
      - "$out/owner-auth:/etc/leverage-owner-auth:ro"
      - "$out/stand_in.rb:/rails/config/initializers/hosted_e2e.rb:ro"
      - "$out/verdict-status:/tmp/hosted-verdict-status"
volumes:
  db-data:
    name: "lev-hosted-e2e-${out##*.}"
YAML

compose() {
  docker compose -f compose.yaml -f compose.test.yaml -f "$out/compose.yaml" "$@"
}

finish() {
  status=$?
  trap - EXIT
  compose logs --no-color > "$out/containers.log" 2>&1 || true
  compose down --volumes >/dev/null 2>&1 || true
  printf 'Hosted lock test logs are under %s\n' "$out"
  exit "$status"
}

if [ ! -f .env ]; then python3 -I scripts/make_env.py; fi
if [ -n "$(compose ps --all --quiet)" ]; then
  printf 'Bring down the lev-hosted test project before running this test.\n' >&2
  exit 1
fi
trap finish EXIT
compose up -d --build --wait --wait-timeout 180 db api
port=$(compose port api 3000 | sed 's/.*://')
export LEVERAGE_API_URL="http://127.0.0.1:$port"
export LEVERAGE_HOSTED_E2E=1 LEVERAGE_HOSTED_E2E_OBSERVATION="$out/verdict-status"
export LEVERAGE_E2E_DIR="$out/tests"
env -u LEVERAGE_REAL_PROVIDER LEVERAGE_ONLY=e2e swift test --package-path mac \
  --scratch-path "$scratch" --filter HostedLockEndToEndTests
compose exec -T api bin/rails leverage:verify_log
