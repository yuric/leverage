#!/bin/bash
# PostgreSQL data and backups use their own mounts. The four container
# root filesystems are disposable and reserved to this workspace namespace.
set -euo pipefail
ctr=(ctr -n workspace)
tasks=$("${ctr[@]}" tasks list -q)
test -z "$tasks"
containers=$("${ctr[@]}" containers list -q)
for service in db api sweep backup; do
  if grep -Fxq "$service" <<<"$containers"; then "${ctr[@]}" containers rm "$service"; fi
done
# An abrupt VM exit can persist the writable snapshot before container
# metadata, so removing a stopped container alone cannot recover its name.
snapshots=$("${ctr[@]}" snapshots list)
for service in db api sweep backup; do
  kind=$(awk -v name="$service" '$1 == name {print $NF}' <<<"$snapshots")
  if [[ -n "$kind" ]]; then
    test "$kind" = Active
    "${ctr[@]}" snapshots rm "$service"
  fi
done
