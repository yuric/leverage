#!/bin/sh
# The end-to-end harness's runner (FR-074): the helper it starts is given
# this script as its runner, and the script starts the real LeverageRunner
# only when the environment carries the loopback provider address the test
# gave the helper. A helper that dropped it would otherwise start a runner
# whose token sign-in probe goes to a provider's catalog URL. The harness
# writes both values beside the helper's support folder:
#   <support>/../launch-check/provider-api-base   the expected address
#   <support>/../launch-check/runner              the real runner's path
# On a mismatch it starts nothing, leaves launch-check/refused and exits 97.
support="${LEVERAGE_SUPPORT_DIR:-}"
support="${support%/}"
check="${support%/*}/launch-check"
refuse() {
  echo "e2e harness: the runner was started without the test's loopback provider address (FR-074); it was not started" >&2
  : >"$check/refused" 2>/dev/null
  exit 97
}
[ -n "$support" ] && [ -f "$check/provider-api-base" ] && [ -f "$check/runner" ] || refuse
expected=$(cat "$check/provider-api-base")
[ -n "$expected" ] && [ "${LEVERAGE_PROVIDER_API_BASE:-}" = "$expected" ] || refuse
exec "$(cat "$check/runner")" "$@"
