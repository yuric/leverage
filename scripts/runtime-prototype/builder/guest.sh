#!/bin/bash
set -euo pipefail
mark() { printf '\n%s\n' "$1" >/dev/hvc0; }
trap 'status=$?; if [[ $status != 0 ]]; then mark BUILDER_FAILED; fi; systemctl poweroff --no-block' EXIT
for program in docker dockerd containerd; do if command -v "$program"; then exit 1; fi; done
[[ $(ls /sys/class/net) == lo ]]
test ! -e /var/run/docker.sock
mark BUILDER_OFFLINE
mkdir -p /run/isolated-build/bin /run/isolated-build/context /run/isolated-build/defs
cd /run/isolated-build
tar -xzf /mnt/builder/buildkit.tgz bin/buildctl bin/buildkitd bin/buildkit-runc
ln -s buildkit-runc bin/runc
export PATH="$PWD/bin:/usr/sbin:/usr/bin:/sbin:/bin"
tar -xf /mnt/builder/snapshot.tar
expected=$(printf '%s\n' .env leverage-app.json site.txt)
[[ "$(find context -type f -printf '%P\n' | LC_ALL=C sort)" == "$expected" ]]
[[ "$(cat context/.env)" == 'Excluded made-up fixture' ]]
mark BUILDER_SNAPSHOT_VERIFIED
buildkitd --addr "unix://$PWD/buildkit.sock" --root /var/lib/probe-buildkit --oci-worker-snapshotter=native >daemon.log 2>&1 &
daemon=$!
for _ in $(seq 1 80); do buildctl --addr "unix://$PWD/buildkit.sock" debug workers >/dev/null 2>&1 && break; sleep 0.25; done
buildctl --addr "unix://$PWD/buildkit.sock" debug workers >/dev/null
mark BUILDER_READY
buildctl --addr "unix://$PWD/buildkit.sock" build --frontend dockerfile.v0 --local context=context --local dockerfile=defs \
  --opt platform=linux/arm64 --output "type=oci,dest=$PWD/artifact.tar" --metadata-file metadata.json >build.log 2>&1
kill "$daemon"
wait "$daemon" || true
mark BUILDER_EXPORTED
python3 - <<'PY'
import socket
from pathlib import Path
with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as stream:
    stream.settimeout(15)
    stream.connect((socket.VMADDR_CID_HOST, 52403))
    stream.sendall(Path("artifact.tar").read_bytes())
    stream.shutdown(socket.SHUT_WR)
    answer = b""
    while len(answer) < 7:
        chunk = stream.recv(7 - len(answer))
        if not chunk:
            break
        answer += chunk
    if answer != b"stored\n":
        raise ValueError("no receipt from the Mac")
PY
mark BUILDER_STOPPING
