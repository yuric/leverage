#!/usr/bin/env bash
# The maintainer's check of a harness's isolated invocation (FR-131, Q10).
# The owner allowed best-effort isolation on 2026-12-03 for all five
# harnesses: one that does not pass stays best-effort and not verified. A
# harness with no restricting flag (Antigravity runs with full tools) may
# report failed rather than unverifiable.
set -euo pipefail
umask 077

refuse() { printf 'real_mention_isolation_check: %s\n' "$1" >&2; exit 2; }
[[ "${CI+set}" != set ]] || refuse "CI is set. The real check runs only on the maintainer’s Mac."
usage='usage: LEVERAGE_REAL_MENTION_ISOLATION=<provider> scripts/real_mention_isolation_check.sh <provider> --tool <absolute path> [--account-folder <absolute path>] [--timeout <seconds>]'
[[ $# -ge 1 ]] || refuse "$usage"
provider=$1
shift
[[ "${LEVERAGE_REAL_MENTION_ISOLATION:-}" == "$provider" ]] || refuse "$usage"
case "$provider" in
  '' | *[!a-z0-9_]*) refuse "unknown provider" ;;
esac

root=$(cd "$(dirname "$0")/.." && pwd -P)
[[ -f "$root/api/contract/providers/$provider.json" ]] || refuse "unknown provider"
tool=""
account=""
timeout=60
while [[ $# -gt 0 ]]; do
    [[ $# -ge 2 && -n "$2" ]] || refuse "$usage"
    case "$1" in
      --tool) tool=$2 ;;
      --account-folder) account=$2 ;;
      --timeout) timeout=$2 ;;
      *) refuse "$usage" ;;
    esac
    shift 2
done
[[ "$tool" == /* && -f "$tool" && -x "$tool" ]] || refuse "give the installed tool's absolute path"
if [[ -n "$account" ]]; then
    [[ "$account" == /* && -d "$account" ]] || refuse "give the existing account folder's absolute path"
fi
[[ "$timeout" =~ ^[1-9][0-9]{0,2}$ && "$timeout" -le 600 ]] || refuse "timeout must be 1 to 600 seconds"

work=$(mktemp -d "${TMPDIR:-/tmp}/leverage-real-mention.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT TERM
work=$(cd "$work" && pwd -P)
mkdir "$work/support"

export LEVERAGE_MENTION_ISOLATION_RESULT="$work/result"
export LEVERAGE_MENTION_ISOLATION_TOOL="$tool"
export LEVERAGE_MENTION_ISOLATION_ACCOUNT="$account"
export LEVERAGE_MENTION_ISOLATION_TIMEOUT="$timeout"
export LEVERAGE_MENTION_ISOLATION_SUPPORT="$work/support"
export LEVERAGE_ONLY=runner
unset LEVERAGE_SEAT_TOKEN
scratch=${LEVERAGE_MENTION_ISOLATION_SCRATCH:-"$root/mac/.build/mention-isolation"}

# Swift Testing logs and tool output are not evidence. Only the test's
# fixed report is printed, and a failing test never yields a passing check.
if ! swift test --package-path "$root/mac" --scratch-path "$scratch" --filter RealMentionIsolationCheckTests     >"$work/test.log" 2>&1 || [[ ! -s "$work/result" ]]; then
    printf '%s\n' 'Could not complete the Swift isolation check.' >&2
    exit 1
fi
cat "$work/result"
case "$(head -n 1 "$work/result")" in
  'outcome: passed') exit 0 ;;
  'outcome: unverifiable')
    printf '%s\n' 'Isolation is not verified: it stays best-effort. Record no evidence in the harness descriptor.' >&2
    exit 5 ;;
  'outcome: failed'*)
    printf '%s\n' 'The isolated invocation failed the check. A harness with no restricting flag, such as Antigravity, is expected to fail: it stays best-effort and not verified, as the owner accepted. Record no evidence in the harness descriptor.' >&2
    exit 1 ;;
  *) exit 1 ;;
esac
