"""Return the OCI layout on the bounded output device. Publish magic last."""
import os
from pathlib import Path
import shutil
import struct
import sys

root = Path("export")
files = [Path("metadata.json"), root / "oci-layout", root / "index.json", *sorted((root / "blobs/sha256").iterdir())]
with open(sys.argv[1], "r+b", buffering=0) as disk:
    disk.seek(8)
    disk.write(struct.pack(">I", len(files)))
    for path in files:
        name = path.name.encode("ascii")
        if len(name) > 64 or not path.is_file():
            raise ValueError("unexpected image entry")
        disk.write(name.ljust(64, b"\0") + struct.pack(">Q", path.stat().st_size))
        with path.open("rb") as data:
            shutil.copyfileobj(data, disk, 1 << 20)
    disk.write(b"LVOCIDON")
    os.fsync(disk.fileno())
    disk.seek(0)
    disk.write(b"LVOCI001")
    os.fsync(disk.fileno())
