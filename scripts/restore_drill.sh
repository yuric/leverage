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
# still the one made before the loss, and it restores again. Last it makes
# the database again at the schema before the newest migration (every
# migration but the newest, run on a new database with db/structure.sql
# moved aside, so that no migration's down is ever needed), fills it with
# the seeded walk, dumps it, migrates it forward in place, and restores that
# dump over it: without --replace it must be refused with its message and
# keep the dump's own backup_runs row; with --replace that row must be gone
# (the live database was replaced, not merely migrated), no set-aside or
# staging database may be left beside it, and the restored database
# migrated to the newest version with the same events. The project
# is removed at the end, also on failure, with the folder the drill made
# itself (the caller's folder is left in place).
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
once_out=$(C run --rm --no-deps backup bin/backup --once) || fail "bin/backup --once exited non-zero"
runs_after=$(query "$DATABASE" "SELECT count(*) FROM backup_runs")
[ "$runs_after" -eq $((runs_before + 1)) ] || fail "backup_runs went from $runs_before to $runs_after rows"
dump=$(printf '%s\n' "$once_out" | sed -n 's|^Backed up to /backups/\([^ ]*\.dump\) .*|\1|p' | tail -n 1)
[[ "$dump" =~ ^leverage-[0-9]{8}T[0-9]{9}Z-once\.dump$ ]] || fail "bin/backup --once named an unexpected file: $once_out"
[ "$(query "$DATABASE" "SELECT file_name FROM backup_runs ORDER BY ran_at DESC, id DESC LIMIT 1")" = "$dump" ] ||
  fail "the newest row does not name $dump"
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
newest=$(printf '%s\n' "$files_after" | grep -E '^leverage-[0-9]{8}T[0-9]{9}Z(-once)?\.dump$' | sort | tail -n 1)
[ "$newest" = "$dump" ] || fail "the newest dump is $newest, not $dump, the one made before the loss"
step "the backup made no dump of the empty database; the newest dump is still $dump"
C stop api sweep backup
C run --rm --no-deps backup bin/restore "/backups/$dump" || fail "bin/restore exited non-zero after the second loss"
again=$(figures)
[ "$again" = "$before" ] || fail "the events restored after the second loss differ: before $before, after $again"
step "events after the second restore: $again"


# 7. A populated database at the earlier schema, brought forward the two
# ways an upgrade does it. The log of the steps above is kept for them
# alone: it may hold rows that an earlier schema rejects (a seat that
# declares a capability the earlier schema does not allow), so it is never
# rolled back. Instead the database is made again at the schema before the
# newest migration, and filled by the seeded walk there.
#
# That schema is built by running every migration but the newest on a
# database just created, with db/structure.sql moved aside in the container
# that migrates (the image is not changed). With the file in place, Rails
# loads it into the new database first, the newest migration with it, and
# db:migrate VERSION=<the one before> then runs the newest migration's
# down: an irreversible newest migration would stop the drill, and a
# reversible one would be tested backwards. The check below fails the drill
# if any migration was reverted, whatever the reason.
migrations=$(C run --rm --no-deps --entrypoint "" api sh -c \
  'ls db/migrate | sed "s/_.*//" | sort' | tr -d '\r')
earlier=$(printf '%s\n' "$migrations" | tail -n 2 | head -n 1)
newest=$(printf '%s\n' "$migrations" | tail -n 1)
[[ "$earlier" =~ ^[0-9]{14}$ && "$newest" =~ ^[0-9]{14}$ && "$earlier" < "$newest" ]] ||
  fail "could not read the two newest migration versions: $(printf '%s\n' "$migrations" | tail -n 2)"
all_but_newest=$(printf '%s\n' "$migrations" | sed '$d')
# Every version schema_migrations records, in order, one a line.
versions() { query "$DATABASE" "SELECT version FROM schema_migrations ORDER BY version"; }
# Whether backup_runs holds the row of the named dump. bin/backup writes
# that row after pg_dump has finished, so the dump itself never holds it:
# the row is in the live database until the dump replaces it.
has_row_of() { query "$DATABASE" "SELECT count(*) FROM backup_runs WHERE file_name = '$1'"; }
verify_log() {
  C run --rm --no-deps api bin/rails leverage:verify_log || fail "leverage:verify_log failed $1"
}

step "7. making $DATABASE again at migration $earlier, the one before the newest ($newest), and filling it"
query postgres "DROP DATABASE $DATABASE" >/dev/null
# shellcheck disable=SC2016 # expanded by the container's shell
built=$(C run --rm --no-deps --entrypoint "" api sh -c \
  'mv db/structure.sql /tmp/structure.sql && bin/rails db:create && bin/rails db:migrate VERSION="$1"' sh "$earlier" 2>&1) ||
  fail "the migrations up to $earlier did not run on a new database: $built"
if grep -Eq '(^|[^a-z])(reverting|reverted)([^a-z]|$)' <<<"$built"; then
  fail "building the schema at $earlier reverted a migration; it must only run migrations forward: $built"
fi
[ "$(versions)" = "$all_but_newest" ] ||
  fail "the database does not record exactly the migrations before $newest: $(versions | tr '\n' ' ')"
C run --rm --no-deps api bin/rails runner script/drill/seed.rb ||
  fail "the seeded walk could not fill a database at migration $earlier: today's walk needs what migration $newest adds"
fixture=$(figures)
read -r fixture_count _seq _md5 <<<"$fixture"
[ "$fixture_count" -gt 0 ] || fail "the seeded walk wrote no event at migration $earlier"
verify_log "at migration $earlier"
step "events at migration $earlier: $fixture"

step "7a. a dump at the earlier schema, then the database migrated forward in place"
C run --rm --no-deps backup bin/backup --once
old_dump=$(query "$DATABASE" "SELECT file_name FROM backup_runs ORDER BY ran_at DESC, id DESC LIMIT 1")
[[ "$old_dump" =~ ^leverage-[0-9]{8}T[0-9]{9}Z-once\.dump$ ]] || fail "the newest row names an unexpected file: $old_dump"
[ "$old_dump" != "$dump" ] || fail "no new dump was made at migration $earlier"
C run --rm --no-deps api bin/rails db:migrate || fail "db:migrate exited non-zero"
[ "$(versions)" = "$migrations" ] ||
  fail "the database does not record every migration after db:migrate: $(versions | tr '\n' ' ')"
verify_log "after the in-place migration"
migrated=$(figures)
[ "$migrated" = "$fixture" ] || fail "the events changed in the migration: before $fixture, after $migrated"
[ "$(has_row_of "$old_dump")" = "1" ] || fail "the in-place migration lost the backup_runs row of $old_dump"
step "events after the in-place migration: $migrated"

step "7b. the dump at the earlier schema restored over the live database"
refusal=$(C run --rm --no-deps backup bin/restore "/backups/$old_dump" 2>&1) &&
  fail "bin/restore replaced a database that holds events without --replace"
refused="The restore did not finish: The database $DATABASE holds events. Nothing was changed."
refused="$refused To replace it with the dump, run bin/restore again with --replace."
[ "$(grep -F "The restore did not finish" <<<"$refusal" | tr -d '\r')" = "$refused" ] ||
  fail "bin/restore failed without --replace, but not with its refusal: $refusal"
[ "$(has_row_of "$old_dump")" = "1" ] || fail "the refused restore removed the backup_runs row of $old_dump"
[ "$(figures)" = "$fixture" ] || fail "the refused restore changed the events"
step "without --replace: refused, and the database kept the row of $old_dump"
C run --rm --no-deps backup bin/restore "/backups/$old_dump" --replace ||
  fail "bin/restore --replace exited non-zero on the dump at migration $earlier"
[ "$(has_row_of "$old_dump")" = "0" ] ||
  fail "the backup_runs row of $old_dump is still there: --replace did not replace the live database"
# The live database was set aside while the restored copy took its name,
# and dropped after; the staging database has that name now.
beside=$(query postgres "SELECT coalesce(string_agg(datname, ' '), '') FROM pg_database \
WHERE datname LIKE '${DATABASE}\_before\_restore\_%' OR datname LIKE '${DATABASE}\_restore\_staging\_%'")
[ -z "$beside" ] || fail "bin/restore --replace left databases beside $DATABASE: $beside"
[ "$(versions)" = "$migrations" ] ||
  fail "the restored database does not record every migration, so the dump was not migrated forward: $(versions | tr '\n' ' ')"
verify_log "after restoring the dump at the earlier schema"
final=$(figures)
[ "$final" = "$fixture" ] || fail "the events restored from $old_dump differ: before $fixture, after $final"
step "with --replace: the live database was replaced (the row of $old_dump is gone) and migrated to $newest; events: $final"
