#!/bin/bash
# Sourced by workspace-vz.sh --migration after creating a private run directory.
# All paths and project names below derive from that disposable directory.

source_compose() {
  env -i PATH="$PATH" HOME="$HOME" API_IMAGE_TAG="${api_image##*:}" \
    LEVERAGE_BACKUP_DIR="$source_backups" docker --context "$docker_context" compose \
    --project-directory "$source_dir" --project-name "$source_project" \
    -f "$source_dir/compose.yaml" -f "$source_dir/compose.test.yaml" "$@"
}

migration_cleanup() {
  if limactl list --format '{{.Status}}' "$instance" 2>/dev/null | grep -qx Running; then
    guest sudo systemctl stop leverage-probe-api >/dev/null 2>&1 || true
    guest sudo systemctl stop leverage-probe-db >/dev/null 2>&1 || true
    limactl stop "$instance" >/dev/null
  fi
  if [[ "$1" == 0 ]]; then
    source_compose down --volumes >/dev/null
  else
    source_compose down >/dev/null 2>&1 || true
    printf 'Rehearsal failed. The disposable source volume and diagnostics were kept at %s.\n' "$run_dir" >&2
  fi
}

source_psql() {
  local database=$1
  shift
  source_compose exec -T db psql -XAt -v ON_ERROR_STOP=1 -U leverage -d "$database" "$@"
}

target_psql() {
  local database=$1
  shift
  guest sudo ctr -n workspace tasks exec --exec-id "migration-$$-$RANDOM" db \
    env PGOPTIONS='-c default_transaction_read_only=on' \
    psql -XAt -v ON_ERROR_STOP=1 -U leverage -d "$database" "$@" </dev/null
}

# Restore deliberately resets xact_id. Hash all other event fields as well as
# the workspace and owner identities to compare the exact retained snapshot.
fingerprint() {
  "$1" leverage_production -c "
    SELECT count(*), max(seq),
      md5(string_agg((to_jsonb(events) - 'xact_id')::text, E'\\n' ORDER BY workspace_id, seq))
    FROM events;
    SELECT md5(string_agg(id::text, ',' ORDER BY id)) FROM workspaces;
    SELECT md5(string_agg(id::text || ':' || workspace_id::text, ',' ORDER BY id)) FROM users;
  "
}

source_available() {
  source_compose up -d --no-build --pull never --wait db api sweep backup
  local listener
  listener=$(source_compose port api 3000)
  [[ "$listener" =~ ^127[.]0[.]0[.]1:[0-9]+$ ]]
  printf '%s\n' "${listener##*:}" > "$run_dir/port"
  python3 -I "$run_dir/journey.py" "$run_dir"
}

freeze_source() {
  local name=$1
  source_compose stop api sweep backup
  test "$(source_compose ps --status running --services)" = db
  source_compose run --rm --no-deps --pull never backup bin/rails leverage:verify_log
  fingerprint source_psql > "$run_dir/$name.fingerprint"
  local dump
  dump=$(source_compose run --rm --no-deps --pull never backup bin/backup --once |
    sed -n 's|^Backed up to /backups/\([^ ]*\.dump\) .*|\1|p')
  [[ "$dump" =~ ^leverage-[0-9]{8}T[0-9]{9}Z\.dump$ ]]
  test "$(stat -f %Lp "$source_backups/$dump")" = 600
  cp "$source_backups/$dump" "$run_dir/$name.dump"
}

assert_source_stopped() {
  local containers
  containers=$(source_compose ps -a -q)
  test -z "$containers"
}

fence_source() {
  source_compose down
  assert_source_stopped
  docker --context "$docker_context" volume inspect "${source_project}_db-data" >/dev/null
  printf 'Source containers removed; synthetic source volume retained.\n'
}

restore_target() {
  local name=$1 path=/var/lib/leverage-workspace-probe/dumps
  guest sudo bash -ec 'umask 077; cat > "$1"; chown 1000:1000 "$1"' copy "$path/$name.dump" < "$run_dir/$name.dump" || return
  local sum
  sum=$(guest sudo sha256sum "$path/$name.dump" | cut -d ' ' -f 1) || return
  check_archive "$run_dir/$name.dump" "$sum"
  local tasks
  tasks=$(guest sudo ctr -n workspace tasks list -q) || return
  test "$tasks" = db || return
  guest sudo ctr -n workspace run --rm --net-host --env-file /var/lib/leverage-workspace-probe/backup.env \
    --mount "type=bind,src=$path,dst=/backups,options=rbind:ro" "$api_image" restore \
    /rails/bin/docker-entrypoint bin/restore "/backups/$name.dump" </dev/null
}

assert_target_empty() {
  local found
  found=$(target_psql postgres -c "SELECT count(*) FROM pg_database WHERE datname = 'leverage_production' OR datname LIKE 'leverage_production_restoring_%'")
  test "$found" = 0
  test "$(guest sudo ctr -n workspace tasks list -q)" = db
}

rehearse_migration() {
  source_dir="$run_dir/docker-source" source_backups="$run_dir/source-backups"
  local repo endpoint
  source_project="leverage-migration-$(basename "$run_dir" | tr '[:upper:].' '[:lower:]-')"
  docker_context=$(docker context show)
  endpoint=$(docker context inspect "$docker_context" --format '{{.Endpoints.docker.Host}}')
  if [[ "$endpoint" != unix://* ]]; then
    printf 'The migration rehearsal requires a local Docker socket.\n' >&2
    return 1
  fi
  repo=$(cd "$script_dir/../.." && pwd)
  install -d -m 700 "$source_dir"
  install -d -m 1777 "$source_backups"
  cp "$repo/compose.yaml" "$repo/compose.test.yaml" "$source_dir"
  python3 -I "$repo/scripts/make_env.py" --output "$source_dir/.env"
  # Prove the local Docker tag resolves to the platform manifest already
  # imported into the guest. Compose never builds or pulls during this test.
  local docker_digest guest_digest
  docker_digest=$(docker --context "$docker_context" image inspect --platform linux/arm64 "$api_image" --format '{{.Id}}')
  guest_digest=$(guest sudo ctr -n workspace images ls |
    awk -v ref="$api_image" '$1 == ref {print $3; found=1} END {exit !found}')
  test "$docker_digest" = "$guest_digest"
  assert_source_stopped
  if docker --context "$docker_context" volume inspect "${source_project}_db-data" >/dev/null 2>&1; then
    printf 'The disposable source volume already exists.\n' >&2
    return 1
  fi
  trap 'migration_cleanup "$?"' EXIT
  source_available
  freeze_source first

  # Model a backup from a newer schema in a separate scratch database.
  # The copied event log and original source workspace stay untouched.
  source_compose exec -T db createdb -U leverage migration_fault
  source_compose exec -T db pg_restore --no-owner --no-privileges -U leverage -d migration_fault < "$run_dir/first.dump"
  source_psql migration_fault -c "INSERT INTO schema_migrations(version) VALUES ('29991231235959')"
  source_compose exec -T db pg_dump --format=custom --no-owner --no-privileges -U leverage migration_fault > "$run_dir/fault.dump"
  source_compose exec -T db dropdb -U leverage migration_fault
  test "$(fingerprint source_psql)" = "$(cat "$run_dir/first.fingerprint")"
  fence_source

  guest sudo bash -s < "$run_dir/guest-setup.sh"
  guest sudo bash -s -- "$pg_image" "$api_image" db < "$run_dir/guest-start.sh"
  assert_target_empty
  if restore_target fault > "$run_dir/restore-fault.log" 2>&1; then
    printf 'The restore accepted an incompatible schema.\n' >&2
    return 1
  fi
  grep -Fq 'the dump was made by a later version of Leverage' "$run_dir/restore-fault.log"
  assert_target_empty
  printf 'Incompatible schema refused; no target workspace was exposed.\n'

  # Rollback before target API, sweep or backup has ever started.
  source_available
  test "$(fingerprint source_psql)" = "$(cat "$run_dir/first.fingerprint")"
  python3 -I "$run_dir/journey.py" "$run_dir" rollback
  python3 -I "$run_dir/journey.py" "$run_dir"
  printf 'Source reopened from its original volume and acknowledged a new task.\n'
  freeze_source final
  fence_source

  restore_target final
  test "$(fingerprint target_psql)" = "$(cat "$run_dir/final.fingerprint")"
  guest sudo ctr -n workspace run --rm --net-host --env-file /var/lib/leverage-workspace-probe/backup.env \
    "$api_image" replay bin/rails leverage:verify_log </dev/null
  assert_source_stopped
  start_services api
  python3 -I "$run_dir/journey.py" "$run_dir"
  test "$(fingerprint target_psql)" = "$(cat "$run_dir/final.fingerprint")"
  printf 'Target owner and both task IDs match; event history matches the final source snapshot.\n'
  printf 'Migration rehearsal passed. This synthetic target was never given sweep or backup writers.\n'
  migration_cleanup 0
  trap - EXIT
}
