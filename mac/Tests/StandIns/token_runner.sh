#!/bin/sh
# Stand-in for LeverageRunner in the token channel's tests (FR-069): reads
# its standard input to end of file and writes to state/token-runner/<pid>.json
# beside it how many bytes and lines it held, whether that was /dev/null,
# its arguments and its environment. Of what it read it writes only the
# sizes, which lines contain the test's marker, and the first line when it
# is a seat token (`lvs_`, a made-up one in tests). Then it exits 0.
exec python3 -I -c '
import json, os, stat, sys
info = os.fstat(0)
null = os.stat("/dev/null")
is_null = stat.S_ISCHR(info.st_mode) and info.st_rdev == null.st_rdev
data = sys.stdin.buffer.read()
folder = os.path.join(sys.argv[1], "state", "token-runner")
os.makedirs(folder, exist_ok=True)
record = {
    "pid": os.getpid(),
    "stdin_is_dev_null": is_null,
    "input_bytes": len(data),
    "input_lines": data.count(b"\n"),
    "ends_with_newline": data.endswith(b"\n"),
    "holds_marker": b"LVRG-TOKEN-" in data,
    "lines_holding_marker": [b"LVRG-TOKEN-" in line for line in data.split(b"\n")[:data.count(b"\n")]],
    "seat_token_line": data.split(b"\n", 1)[0].decode() if data.startswith(b"lvs_") else None,
    "argv": sys.argv[2:],
    "env": dict(os.environ),
}
del data
path = os.path.join(folder, "%d.json" % os.getpid())
with open(path + ".tmp", "w") as out:
    json.dump(record, out)
os.rename(path + ".tmp", path)
' "$(dirname -- "$0")" "$@"
