#!/usr/bin/env bash
# Check the real diagnostic's command guard with a fake build command.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/leverage-mention-check-test.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
work=$(cd "$work" && pwd -P)
mkdir "$work/bin" "$work/account"
cat >"$work/bin/swift" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' invoked >"$LEVERAGE_ISOLATION_TEST_CALL"
case "$LEVERAGE_MENTION_ISOLATION_TIMEOUT" in
  37)
    [[ "$LEVERAGE_MENTION_ISOLATION_ACCOUNT" == /* ]]
    [[ "$LEVERAGE_MENTION_ISOLATION_TOOL" == /* ]]
    [[ "${LEVERAGE_SEAT_TOKEN+set}" != set ]]
    printf '%s\n' 'outcome: unverifiable' >"$LEVERAGE_MENTION_ISOLATION_RESULT"
    ;;
  38)
    # A success-looking log line cannot replace the result file.
    printf '%s\n' 'outcome: passed'
    ;;
  39)
    printf '%s\n' 'outcome: passed' >"$LEVERAGE_MENTION_ISOLATION_RESULT"
    exit 1
    ;;
  40)
    printf '%s\n' 'outcome: failed' 'reason: the child changed the work folder' >"$LEVERAGE_MENTION_ISOLATION_RESULT"
    ;;
  *) exit 1 ;;
esac
SH
cat >"$work/bin/stand-in" <<'SH'
#!/usr/bin/env bash
printf '%s\n' 'the tool should not run in this wrapper test' >&2
exit 98
SH
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"
export LEVERAGE_ISOLATION_TEST_CALL="$work/swift-called"
export LEVERAGE_SEAT_TOKEN="a-fake-seat-token"
script="$root/scripts/real_mention_isolation_check.sh"
args=(claude --tool "$work/bin/stand-in" --account-folder "$work/account")

expect() {
    local expected=$1 result=0
    shift
    "$@" >"$work/stdout" 2>"$work/stderr" || result=$?
    [[ "$result" == "$expected" ]] || {
        printf 'expected %s, got %s\n' "$expected" "$result" >&2
        cat "$work/stderr" >&2
        exit 1
    }
    [[ "$(cat "$work/stdout" "$work/stderr")" != *a-fake-seat-token* ]]
}

expect 2 env -u CI -u LEVERAGE_REAL_MENTION_ISOLATION "$script" "${args[@]}"
expect 2 env CI= LEVERAGE_REAL_MENTION_ISOLATION=claude "$script" "${args[@]}"
expect 2 env -u CI LEVERAGE_REAL_MENTION_ISOLATION=codex "$script" "${args[@]}"
expect 2 env -u CI LEVERAGE_REAL_MENTION_ISOLATION=claude "$script" "${args[@]}" --timeout 601
expect 2 env -u CI LEVERAGE_REAL_MENTION_ISOLATION=claude "$script" claude --tool ./stand-in
expect 2 env -u CI LEVERAGE_REAL_MENTION_ISOLATION=unknown "$script" unknown --tool "$work/bin/stand-in"
[[ ! -e "$LEVERAGE_ISOLATION_TEST_CALL" ]]

expect 5 env -u CI LEVERAGE_REAL_MENTION_ISOLATION=claude "$script" "${args[@]}" --timeout 37
[[ -e "$LEVERAGE_ISOLATION_TEST_CALL" ]]
[[ $(cat "$work/stdout") == 'outcome: unverifiable' ]]
# The owner allowed best-effort isolation (2026-12-03): an unverifiable
# outcome says plainly that the harness stays best-effort and unverified.
grep -qx 'Isolation is not verified: it stays best-effort. Record no evidence in the harness descriptor.' "$work/stderr"
expect 1 env -u CI LEVERAGE_REAL_MENTION_ISOLATION=claude "$script" "${args[@]}" --timeout 38
expect 1 env -u CI LEVERAGE_REAL_MENTION_ISOLATION=claude "$script" "${args[@]}" --timeout 39
# A harness with no restricting flag may fail rather than be unverifiable.
expect 1 env -u CI LEVERAGE_REAL_MENTION_ISOLATION=claude "$script" "${args[@]}" --timeout 40
grep -qx 'The isolated invocation failed the check. A harness with no restricting flag, such as Antigravity, is expected to fail: it stays best-effort and not verified, as the owner accepted. Record no evidence in the harness descriptor.' "$work/stderr"
printf '%s\n' 'Mention isolation command guard passed.'
