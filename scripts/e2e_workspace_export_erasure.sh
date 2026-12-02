#!/usr/bin/env bash
# Check FR-136 against the Mac app and a disposable API database.
set -euo pipefail

if [[ $(uname -s) != Darwin ]]; then
    printf '%s\n' 'The Workspace Export erasure test needs the macOS app lane.' >&2
    exit 2
fi

root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root"
export COMPOSE_PROJECT_NAME="leverage-export-erasure-$$"
export API_IMAGE_TAG="$COMPOSE_PROJECT_NAME"
scratch=${LEVERAGE_EXPORT_ERASURE_SCRATCH:-"$root/mac/.build"}

compose() { docker compose -f compose.yaml -f compose.test.yaml "$@"; }
cleanup() {
    local status=$?
    trap - EXIT INT TERM
    compose down --volumes --remove-orphans >/dev/null 2>&1 || true
    docker image rm "leverage-api:$API_IMAGE_TAG" >/dev/null 2>&1 || true
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

if [[ ! -f .env ]]; then python3 -I scripts/make_env.py >/dev/null; fi
compose up -d --build --wait --wait-timeout 300 db api
port=$(compose port api 3000 | sed 's/.*://')
export LEVERAGE_API_URL="http://127.0.0.1:$port"
export LEVERAGE_E2E_EXPORT_ERASURE=1
export LEVERAGE_ONLY=app

swift test --package-path mac --scratch-path "$scratch" --filter WorkspaceExportErasureIntegrationTests
compose exec -T api bin/rails leverage:verify_log
