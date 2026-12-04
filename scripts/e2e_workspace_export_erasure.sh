#!/usr/bin/env bash
# Check FR-136, FR-153 or FR-124 against the Mac app and a disposable API database.
set -euo pipefail

case "${1:-}" in
    "")
        test_filter=WorkspaceExportErasureIntegrationTests
        project_prefix=leverage-export-erasure
        export LEVERAGE_E2E_EXPORT_ERASURE=1
        ;;
    --saved-view-refresh)
        test_filter=SavedViewsRefreshIntegrationTests
        project_prefix=leverage-saved-view-refresh
        export LEVERAGE_E2E_SAVED_VIEW_REFRESH=1
        ;;
    --floor-refresh)
        test_filter=AgentFloorRefreshIntegrationTests
        project_prefix=leverage-floor-refresh
        export LEVERAGE_E2E_FLOOR_REFRESH=1
        ;;
    *)
        printf '%s\n' 'Run without arguments for export erasure or pass --saved-view-refresh or --floor-refresh.' >&2
        exit 2
        ;;
esac

if [[ $(uname -s) != Darwin ]]; then
    printf '%s\n' 'These integration checks need the macOS app lane.' >&2
    exit 2
fi

root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root"
export COMPOSE_PROJECT_NAME="$project_prefix-$$"
export API_IMAGE_TAG="$COMPOSE_PROJECT_NAME"
scratch=${LEVERAGE_OWNER_APP_SCRATCH:-${LEVERAGE_EXPORT_ERASURE_SCRATCH:-"$root/mac/.build"}}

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
export LEVERAGE_ONLY=app

swift test --package-path mac --scratch-path "$scratch" --filter "$test_filter"
compose exec -T api bin/rails leverage:verify_log
