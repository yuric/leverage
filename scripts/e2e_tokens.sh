#!/usr/bin/env bash
# The switch-on cases for API tokens that carry out work (FR-065, FR-069,
# FR-071, FR-077, FR-082; ADR 0024 item 21): a token that stops working, a
# token at its spend limit, a run that crosses its per-run ceiling, a run
# that crosses its task's cap, a model with no price, a Claude login
# handing off to a Claude API token, and an opencode failure no rule names,
# whose sign-in probe from the runner reaches the stand-in (FR-074). Each
# runs on a fresh API, sweep and backup with the real helper and runner; the
# token runs on the stand-in opencode and every token check reaches the
# stand-in provider API. No case reaches a real provider.
#
#   scripts/e2e_tokens.sh
#
# For each case, in its own compose project: the one test with
# LEVERAGE_E2E=tokens, leverage:verify_log, leverage:recovery_times against
# the working bar (the workspace ceiling, else DEFAULT_CEILING_SECONDS=900;
# OPEN=fail), and the secret scan of the containers' logs, the helper's and the runs' logs, the stand-ins'
# record of each call, a data-only dump and the backup listing, for the
# secrets the test used and its token markers, which may appear only in the
# stand-in provider API's record of the credential header. The project and
# its folders are removed, also on failure.
#
# Environment it reads (all optional):
#   API_IMAGE_TAG          the API image's tag, used as it is (never rebuilt);
#                          by default the run builds its own and removes it
#   LEVERAGE_E2E_SCRATCH   Swift's build folder (default: mac/.build)
#   LEVERAGE_E2E_ONLY      run only the tests whose name holds this text
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root"

tests=(
  TokenWorkEndToEndTests/testStoppedTokenVerified
  TokenWorkEndToEndTests/testSpendLimitHandsOff
  TokenWorkEndToEndTests/testRunCeilingHoldsWithBudget
  TokenWorkEndToEndTests/testTaskCapHoldsWithBudget
  TokenWorkEndToEndTests/testUnpricedModelNeverStarts
  TokenWorkEndToEndTests/testLoginToClaudeAPIToken
  TokenWorkEndToEndTests/testUnrecognizedFailureProbesStandIn
)
run_id="leverage-e2e-tokens-$$"
own_image=""
if [ -z "${API_IMAGE_TAG:-}" ]; then
  export API_IMAGE_TAG="$run_id"
  own_image="leverage-api:$API_IMAGE_TAG"
fi
image="leverage-api:$API_IMAGE_TAG"
scratch="${LEVERAGE_E2E_SCRATCH:-$root/mac/.build}"
out=$(mktemp -d "${TMPDIR:-/tmp}/leverage-e2e-tokens.XXXXXX")
out=$(cd "$out" && pwd -P)
project=""
backups=""

say() { printf 'e2e_tokens: %s\n' "$*"; }
U() { docker compose -f compose.yaml -f compose.test.yaml -p "$project" "$@"; }

end_project() {
  if [ -n "$project" ]; then
    U down --volumes --remove-orphans || return
    project=""
  fi
  if [ -n "$backups" ] && [ -d "$backups" ]; then
    # The backup service can have written files as a different uid on Linux.
    docker run --rm --entrypoint "" -v "$backups:/backups" "$image" \
      find /backups -mindepth 1 -delete || return
    backups=""
  fi
}

finish() {
  local status=$?
  trap - EXIT INT TERM
  if [ "$status" -ne 0 ] && [ -n "$project" ]; then
    U logs --no-color >"$out/failed-containers.log" 2>&1 || true
  fi
  end_project || status=1
  if [ -n "$own_image" ]; then docker image rm "$own_image" >/dev/null 2>&1 || true; fi
  if [ "$status" -eq 0 ]; then
    rm -rf "$out"
    say "passed"
  else
    say "kept the run's folder: $out"
    say "FAILED (exit $status)"
  fi
  exit "$status"
}
trap finish EXIT
trap 'exit 130' INT TERM

if [ ! -f .env ]; then python3 -I scripts/make_env.py >/dev/null; fi
if [ -n "$own_image" ]; then
  project="$run_id-build"
  U build api
  project=""
fi

say "building the e2e lane in $scratch"
(cd mac && LEVERAGE_ONLY=e2e swift build --build-tests --scratch-path "$scratch")

n=0
ran=0
for test in "${tests[@]}"; do
  n=$((n + 1))
  if [ -n "${LEVERAGE_E2E_ONLY:-}" ] && [[ "$test" != *"$LEVERAGE_E2E_ONLY"* ]]; then
    continue
  fi
  project="$run_id-$n"
  folder="$out/test-$n"
  backups="$out/backups-$n"
  mkdir -p "$folder" "$backups"
  chmod 1777 "$backups"
  export LEVERAGE_BACKUP_DIR="$backups"

  say "$test: starting db, api, sweep and backup as project $project"
  U up -d --wait --wait-timeout 300 db api sweep backup
  port=$(U port api 3000 | sed 's/.*://')
  export LEVERAGE_API_URL="http://127.0.0.1:$port"
  curl -fsS "$LEVERAGE_API_URL/v1/health" >/dev/null

  # LEVERAGE_REAL_PROVIDER is dropped, so no developer check runs here.
  say "$test: running the test"
  (cd mac && env -u LEVERAGE_REAL_PROVIDER -u LEVERAGE_REAL_MCP LEVERAGE_ONLY=e2e \
    LEVERAGE_E2E=tokens LEVERAGE_E2E_DIR="$folder" \
    swift test --no-parallel --skip-build --scratch-path "$scratch" --filter "$test")
  cases=("$folder"/*/secrets.txt)
  if [ "${#cases[@]}" -ne 1 ] || [ ! -f "${cases[0]}" ]; then
    say "$test: expected exactly one test to write its secret scan inputs"
    exit 1
  fi
  case_dir=$(dirname "${cases[0]}")
  if [ ! -f "$case_dir/support/logs/helper.log" ]; then
    say "$test: the helper log is missing"
    exit 1
  fi

  say "$test: replay and audit"
  U exec -T api bin/rails leverage:verify_log
  say "$test: recovery times"
  U exec -T -e DEFAULT_CEILING_SECONDS=900 -e OPEN=fail api bin/rails leverage:recovery_times

  U logs --no-color >"$folder/containers.log" 2>&1
  # shellcheck disable=SC2016 # expanded by the db container's shell
  U exec -T db sh -c 'pg_dump --data-only --no-owner -U "$POSTGRES_USER" leverage_production' \
    >"$folder/dump.sql" 2>"$folder/dump.err"
  U exec -T backup ls -l /backups >"$folder/backups.txt"
  # A run transcript may keep what a tool showed (FR-200, ADR 0036).
  scan=(python3 -I scripts/secret_scan.py --replies "$case_dir/StandIns/replies" --transcripts
        --credentials-dump "$folder/dump.sql" --secrets "${cases[0]}")
  # A case with a Claude login stores the stand-in's made-up account email
  # in credentials.account_email, and only there; a case with none has it
  # nowhere, which the secret list checks.
  if grep -q 'standin.owner@example.invalid' "$folder/dump.sql"; then
    scan+=(--account-email standin.owner@example.invalid)
  fi
  # A token marker may be only in the stand-in provider API's record of
  # the credential header; a case that checked no token has no record, and
  # a marker-shaped value anywhere scanned is a hit either way.
  record="$case_dir/StandIns/state/provider-api/calls.jsonl"
  if [ -f "$record" ]; then
    scan+=(--provider-api-record "$record" --token-markers "$case_dir/token-markers.txt")
  fi
  for record in "$case_dir"/StandIns/state/{calls,app-server}.jsonl; do
    if [ -f "$record" ]; then scan+=("$record"); fi
  done
  say "$test: scanning logs, the database and the backup listing"
  "${scan[@]}" "$case_dir/support/logs" "$folder/containers.log" "$folder/backups.txt"

  end_project
  ran=$((ran + 1))
done
if [ "$ran" -eq 0 ]; then
  say "no test matches LEVERAGE_E2E_ONLY"
  exit 1
fi
say "$ran of ${#tests[@]} tests passed"
