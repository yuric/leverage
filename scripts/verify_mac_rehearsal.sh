#!/bin/bash
# Rehearse the exact candidate on physical CAIO; print one JSON receipt on success.
# Configure the leverage-rehearsal-caio SSH alias on the release operator's Mac.
#   verify_mac_rehearsal.sh stage <dmg> <build-uuid> <source-commit> <sha256>
#   verify_mac_rehearsal.sh public <release-tag> <sha256>
set -euo pipefail
umask 077
base=$(cd "$(dirname "$0")" && pwd)
remote=${LEVERAGE_CAIO_HOST:-leverage-rehearsal-caio}
[[ "$remote" =~ ^[a-zA-Z0-9][a-zA-Z0-9_@.-]*$ ]] || { echo "Invalid SSH target." >&2; exit 2; }
ssh_options=(-T -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=8 -o ForwardAgent=no)
if [[ -n ${LEVERAGE_CAIO_KEY:-} ]]; then ssh_options+=(-o IdentitiesOnly=yes -i "$LEVERAGE_CAIO_KEY"); fi
remote_cmd() { /usr/bin/ssh "${ssh_options[@]}" "$remote" "$@"; }
digest_pattern='^[0-9a-f]{64}$'
case ${1:-} in
  stage)
    uuid_pattern='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    [[ $# == 5 && -f "$2" && "$3" =~ $uuid_pattern && "$4" =~ ^[0-9a-f]{40}$ && "$5" =~ $digest_pattern ]] || exit 2
    # Only the candidate bytes cross SSH. GitHub credentials stay on the release host.
    scratch=$(remote_cmd 'umask 077; mktemp -d /private/tmp/leverage-rehearsal.XXXXXXXXXX')
    [[ "$scratch" =~ ^/private/tmp/leverage-rehearsal\.[a-zA-Z0-9]{10}$ ]] || exit 1
    trap 'remote_cmd "rm -f $scratch/candidate.dmg && rmdir $scratch" >&2 || true' EXIT
    remote_cmd "umask 077; cat > $scratch/candidate.dmg" < "$2"
    remote_cmd "/usr/bin/python3 - stage $scratch/candidate.dmg $3 $4 $5" < "$base/caio_release_check.py"
    ;;
  public)
    tag_pattern='^v[0-9]+\.[0-9]+\.[0-9]+(-beta\.[1-9][0-9]*)?$'
    [[ $# == 3 && "$2" =~ $tag_pattern && "$3" =~ $digest_pattern ]] || exit 2
    remote_cmd "/usr/bin/python3 - public $2 $3" < "$base/caio_release_check.py"
    ;;
  *) sed -n '2,5s/^# //p' "$0" >&2; exit 2 ;;
esac
