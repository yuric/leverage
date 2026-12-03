#!/usr/bin/env bash
# The restore drill (milestone 3 plan §5.3, HB-6): proves that a backup
# made by bin/backup restores, with bin/restore, into a cluster whose
# volume was removed (no database, no leverage_app role), and that the
# restored log is the same log and passes the replay test.
#
#   scripts/restore_drill.sh
#       makes a backup folder of its own (mode 1777, under TMPDIR), starts
#       db and api in a compose project of its own and fills it with
#       bin/rails runner script/drill/seed.rb.
#   scripts/restore_drill.sh --from-project <name>
#       uses a compose project that is up and holds a log, and the backup
#       folder it was started with, which LEVERAGE_BACKUP_DIR must name.
#       The drill removes that project and its database volume, also on
#       failure, so it takes only an end-to-end run's own project, whose
#       name starts with leverage-e2e- (scripts/e2e_handoff.sh), and refuses
#       any other name, such as the owner's `leverage` or the app's
#       `leverage-app`, before any docker call.
#
# Then: stops api, sweep and backup and reads three figures of the events
# (count, highest seq, an MD5 over every id in seq order); makes one
# backup; removes the project's volumes; starts db alone and restores the
# newest dump; reads the figures again and compares; starts api and asks
# whether an owner exists. Then it removes the volumes once more and starts
# every service on the empty cluster, as the app does when it opens: the
# backup must make no dump of the empty database, so the newest dump is
# still the one made before the loss, and it restores again. The project is
# removed at the end, also on failure, with the folder the drill made itself
# (the caller's folder is left in place).
#
# Every compose call names both files and the project, so api is never
# published on a fixed port. A dump's name and mode are read only from
# inside a container: on Linux the file belongs to uid 1000, not to the
# user running this script. API_IMAGE_TAG picks the image, as for compose.
set -euo pipefail

cd "$(dirname "$0")/.."
for file in compose.yaml compose.test.yaml; do
  if [ ! -f "$file" ]; then
    echo "restore_drill: $file is missing" >&2
    exit 2
  fi
done

usage() {
  echo "Usage: scripts/restore_drill.sh [--from-project <leverage-e2e-... test project>]" >&2
}

from_project=""
case "$#" in
  0) ;;
  2)
    if [ "$1" != "--from-project" ] || [ -z "$2" ]; then
      usage
      exit 2
    fi
    from_project=$2
    if ! [[ "$from_project" =~ ^leverage-e2e-[a-z0-9][a-z0-9-]*$ ]]; then
      echo "restore_drill: --from-project removes the project and its database volume, also on failure;" \
        "it only takes an end-to-end run's project, whose name starts with leverage-e2e-" >&2
      exit 2
    fi
    ;;
  *)
    usage
    exit 2
    ;;
esac

DATABASE=leverage_production
image="leverage-api:${API_IMAGE_TAG:-local}"
own_folder=false
folder=""

if [ -n "$from_project" ]; then
  project=$from_project
  folder=${LEVERAGE_BACKUP_DIR:?restore_drill: with --from-project, LEVERAGE_BACKUP_DIR must name the folder the project was started with}
else
  project="leverage-drill-$$"
  folder=$(mktemp -d "${TMPDIR:-/tmp}/leverage-drill.XXXXXX")
  own_folder=true
  chmod 1777 "$folder"
fi
export LEVERAGE_BACKUP_DIR="$folder"

C() { docker compose -f compose.yaml -f compose.test.yaml -p "$project" "$@"; }

step() { echo "restore_drill: $*"; }
fail() {
  echo "restore_drill: FAILED: $*" >&2
  exit 1
}

cleanup() {
  local status=$?
  step "removing project $project and its volumes"
  C down --volumes --remove-orphans >/dev/null 2>&1 || true
  if $own_folder && [ -d "$folder" ]; then
    # The dumps may belong to uid 1000: remove them as that user first.
    docker run --rm --entrypoint "" -v "$folder:/backups" "$image" \
      find /backups -mindepth 1 -delete >/dev/null 2>&1 || true
    rm -rf "$folder"
  fi
  if [ "$status" -eq 0 ]; then
    step "passed"
  fi
  exit "$status"
}
trap cleanup EXIT

# One SQL query through the db container, as the cluster's owner role.
query() {
  # shellcheck disable=SC2016 # expanded by the container's shell
  C exec -T db sh -c 'psql -U "$POSTGRES_USER" -d "$1" -AtX -v ON_ERROR_STOP=1 -c "$2"' sh "$1" "$2"
}

figures() {
  query "$DATABASE" "SELECT count(*) || ' ' || coalesce(max(seq), 0) || ' ' || \
md5(coalesce(string_agg(id::text, ',' ORDER BY seq, id), '')) FROM events"
}

if [ -z "$from_project" ]; then
  step "starting db and api in project $project, backups in $folder"
  C up -d --wait db api
  step "filling the database"
  C run --rm --no-deps api bin/rails runner script/drill/seed.rb
fi

# With --from-project, the project's own backup service makes the first
# dump about 30 s after the owner signs up (it makes none while the
# database holds no workspace): wait for it, a while, before stopping it.
if [ -n "$from_project" ]; then
  waited=0
  until [ "$(query "$DATABASE" "SELECT count(*) FROM backup_runs")" -ge 1 ]; do
    [ "$waited" -lt 120 ] || fail "the project's backup service made no dump of its log within 120 s"
    sleep 2
    waited=$((waited + 2))
  done
fi

# 1. Nothing writes while the drill measures.
step "1. stopping api, sweep and backup"
C stop api sweep backup
before=$(figures)
read -r count _seq _md5 <<<"$before"
[ "$count" -gt 0 ] || fail "the database holds no event to restore"
runs_before=$(query "$DATABASE" "SELECT count(*) FROM backup_runs")
step "events before: $before; backup_runs rows: $runs_before"
if [ -n "$from_project" ] && [ "$runs_before" -lt 1 ]; then
  fail "the project's backup service made no dump of its log"
fi

# 2. One backup.
step "2. bin/backup --once"
C run --rm --no-deps backup bin/backup --once
runs_after=$(query "$DATABASE" "SELECT count(*) FROM backup_runs")
[ "$runs_after" -eq $((runs_before + 1)) ] || fail "backup_runs went from $runs_before to $runs_after rows"
dump=$(query "$DATABASE" "SELECT file_name FROM backup_runs ORDER BY ran_at DESC, id DESC LIMIT 1")
[[ "$dump" =~ ^leverage-[0-9]{8}T[0-9]{9}Z\.dump$ ]] || fail "the newest row names an unexpected file: $dump"
# shellcheck disable=SC2016 # expanded by the container's shell
mode=$(C run --rm --no-deps --entrypoint "" backup sh -c \
  'test -f "/backups/$1" && test ! -e "/backups/$1.partial" && stat -c %a "/backups/$1"' sh "$dump") ||
  fail "$dump is not in the folder, or a partial file is beside it"
mode=${mode//[$'\r\n']/}
[ "$mode" = "600" ] || fail "$dump has mode $mode, not 600"
step "the newest dump is $dump, mode $mode"

# 3. The database, the cluster and its roles are gone.
step "3. removing the project's volumes"
C down --volumes

# 4. A new cluster, and the restore.
step "4. starting db alone, and restoring"
C up -d --wait db
[ "$(query postgres "SELECT count(*) FROM pg_database WHERE datname = '$DATABASE'")" = "0" ] ||
  fail "the new cluster already has $DATABASE"
[ "$(query postgres "SELECT count(*) FROM pg_roles WHERE rolname = 'leverage_app'")" = "0" ] ||
  fail "the new cluster already has the role leverage_app"
C run --rm --no-deps backup bin/restore "/backups/$dump" || fail "bin/restore exited non-zero"

# 5. The same log, and an API that answers from it.
after=$(figures)
step "5. events after: $after"
[ "$after" = "$before" ] || fail "the restored events differ: before $before, after $after"
C up -d --wait api
port=$(C port api 3000 | sed 's/.*://')
[ -n "$port" ] || fail "the API has no port"
setup=$(curl -fsS "http://127.0.0.1:$port/v1/owner/setup") || fail "get_setup_state did not answer"
[[ "$setup" == *'"owner_exists":true'* ]] || fail "get_setup_state says no owner exists: $setup"
step "get_setup_state: $setup"

# 6. The volume lost again, and every service started on the new, empty
# cluster, as the app does when it opens: the backup makes no dump of the
# empty database, so the newest dump is still the one made before the
# loss, which restores as in step 4.
listing() {
  C run --rm --no-deps --entrypoint "" backup ls -1 /backups | tr -d '\r'
}
step "6. removing the volumes again, and starting every service on the empty cluster"
C down --volumes
files_before=$(listing)
C up -d --wait db api sweep backup
waited=0
until C logs backup 2>/dev/null | grep -q "holds no workspace"; do
  [ "$waited" -lt 60 ] || fail "the backup service did not say that the database holds no workspace"
  sleep 2
  waited=$((waited + 2))
done
files_after=$(listing)
[ "$files_after" = "$files_before" ] ||
  fail "the backup wrote into the folder on the empty database: before [$files_before], after [$files_after]"
newest=$(printf '%s\n' "$files_after" | grep -E '^leverage-[0-9]{8}T[0-9]{9}Z\.dump$' | sort | tail -n 1)
[ "$newest" = "$dump" ] || fail "the newest dump is $newest, not $dump, the one made before the loss"
step "the backup made no dump of the empty database; the newest dump is still $dump"
C stop api sweep backup
C run --rm --no-deps backup bin/restore "/backups/$dump" || fail "bin/restore exited non-zero after the second loss"
again=$(figures)
[ "$again" = "$before" ] || fail "the events restored after the second loss differ: before $before, after $again"
step "events after the second restore: $again"


# 7. A non-empty database migrated forward. The newest migration is rolled
# back, so that the database stands at the schema of an earlier version
# with its whole log in it, and then brought forward the two ways an
# upgrade does it: in place, and by restoring a dump made at the older
# schema over the live database.
newest=$(C run --rm --no-deps --entrypoint "" api sh -c \
  'ls db/migrate | sed "s/_.*//" | sort | tail -n 1' | tr -d '\r')
[[ "$newest" =~ ^[0-9]{14}$ ]] || fail "could not read the newest migration version: $newest"
has_newest() { query "$DATABASE" "SELECT count(*) FROM schema_migrations WHERE version = '$newest'"; }
# Rolls back the newest migration. Returns 0 when it did, 3 when it is
# irreversible (the only failure that is no failure of the drill).
roll_back() {
  local out status=0
  out=$(C run --rm --no-deps api bin/rails db:rollback STEP=1 2>&1) || status=$?
  printf '%s\n' "$out"
  if [ "$status" -ne 0 ]; then
    grep -q "ActiveRecord::IrreversibleMigration" <<<"$out" && return 3
    fail "db:rollback exited $status"
  fi
  [ "$(has_newest)" = "0" ] || fail "the newest migration $newest is still recorded after the rollback"
}
verify_log() {
  C run --rm --no-deps api bin/rails leverage:verify_log || fail "leverage:verify_log failed $1"
}
[ "$(has_newest)" = "1" ] || fail "the restored database does not record the newest migration $newest"
step "7. the database holds $count events; rolling back migration $newest"
forward_part=true
roll_back || forward_part=false
if ! $forward_part; then
  step "7. SKIPPED the forward-migration part: the newest migration $newest is irreversible"
  # A failed rollback may have changed the database: put back the dump of
  # the earlier steps and replay it.
  C run --rm --no-deps backup bin/restore "/backups/$dump" --replace ||
    fail "bin/restore --replace exited non-zero after the skipped rollback"
  verify_log "after restoring the earlier dump"
  skipped_figures=$(figures)
  [ "$skipped_figures" = "$before" ] || fail "the events differ after the skipped part: before $before, after $skipped_figures"
fi
if $forward_part; then

step "7a. migrating the non-empty database forward in place"
C run --rm --no-deps api bin/rails db:migrate || fail "db:migrate exited non-zero"
[ "$(has_newest)" = "1" ] || fail "migration $newest is not recorded after db:migrate"
verify_log "after the in-place migration"
migrated=$(figures)
[ "$migrated" = "$before" ] || fail "the events changed in the migration: before $before, after $migrated"
step "events after the in-place migration: $migrated"

step "7b. rolling back again, making a dump at the older schema, and restoring it over the live database"
roll_back || fail "the newest migration was reversible a moment ago and is not now"
C run --rm --no-deps backup bin/backup --once
old_dump=$(query "$DATABASE" "SELECT file_name FROM backup_runs ORDER BY ran_at DESC, id DESC LIMIT 1")
[[ "$old_dump" =~ ^leverage-[0-9]{8}T[0-9]{9}Z\.dump$ ]] || fail "the newest row names an unexpected file: $old_dump"
[ "$old_dump" != "$dump" ] || fail "no new dump was made at the older schema"
# A refusal without --replace proves the database is not empty.
if C run --rm --no-deps backup bin/restore "/backups/$old_dump" >/dev/null 2>&1; then
  fail "bin/restore replaced a database that holds events without --replace"
fi
[ "$(has_newest)" = "0" ] || fail "the refused restore changed the database"
C run --rm --no-deps backup bin/restore "/backups/$old_dump" --replace ||
  fail "bin/restore --replace exited non-zero on the older dump"
[ "$(has_newest)" = "1" ] || fail "the restored database does not record migration $newest: the dump was not migrated forward"
verify_log "after restoring the older dump"
final=$(figures)
[ "$final" = "$before" ] || fail "the events restored from the older dump differ: before $before, after $final"
step "events after restoring the older dump over the live database: $final"
fi
