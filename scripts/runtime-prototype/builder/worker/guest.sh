#!/bin/bash
set -euo pipefail
trap 'systemctl poweroff --no-block' EXIT
[[ $(ls /sys/class/net) == lo ]]
mkdir -p /var/tmp/image-builder/{context,definitions}
cd /var/tmp/image-builder
mount -t virtiofs -o ro,nosuid,nodev,noexec snapshot context
mount -t virtiofs -o ro,nosuid,nodev,noexec definitions definitions
tar -xzf /mnt/builder/buildkit.tgz bin/buildctl bin/buildkitd bin/buildkit-runc
ln -s buildkit-runc bin/runc
export PATH="$PWD/bin:/usr/sbin:/usr/bin:/sbin:/bin"
tar -xf /mnt/builder/bases.tar
mapfile -t bases < /mnt/builder/base-arguments
addr="unix://$PWD/buildkit.sock"
buildkitd --addr "$addr" --root /var/lib/image-builder --oci-worker-snapshotter=overlayfs >daemon.log 2>&1 &
daemon=$!
for _ in {1..100}; do
  buildctl --addr "$addr" debug workers >/dev/null 2>&1 && break
  sleep 0.25
done
buildctl --addr "$addr" build --frontend dockerfile.v0 --opt platform=linux/arm64 \
  --local context=context --local dockerfile=definitions "${bases[@]}" \
  --output "type=oci,tar=false,dest=$PWD/export" --metadata-file metadata.json >build.log 2>&1
kill "$daemon"
wait "$daemon" || true
python3 /mnt/builder/export.py /dev/vdc
