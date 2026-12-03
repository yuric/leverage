"""Stage the verified OCI graph and one distinct, explicitly synthetic registry control."""

import hashlib
import json
import runpy
import shutil
import sys
from pathlib import Path

archive, state = map(Path, sys.argv[1:])
checker = runpy.run_path(str(Path(__file__).resolve().parents[1] / "verify-artifact.py"))
approved = checker["verify"](archive)
with archive.open("rb") as source:
    files = checker["read_archive"](checker["checked_bytes"](source))

layout = state / "approved"
blobs = layout / "blobs" / "sha256"
blobs.mkdir(parents=True)
for name in ("index.json", "oci-layout"):
    (layout / name).write_bytes(files[name])

manifest_name = "blobs/sha256/" + approved[7:]
manifest = json.loads(files[manifest_name])
for digest in [approved, manifest["config"]["digest"], *(layer["digest"] for layer in manifest["layers"])]:
    name = "blobs/sha256/" + digest[7:]
    (layout / name).write_bytes(files[name])

# The service must reject the different digest even though the registry has it.
other = state / "other"
shutil.copytree(layout, other)
manifest["annotations"] = {"org.opencontainers.image.description": "Synthetic negative control"}
different = json.dumps(manifest, separators=(",", ":")).encode()
other_hash = hashlib.sha256(different).hexdigest()
(other / "blobs" / "sha256" / other_hash).write_bytes(different)
index = json.loads(files["index.json"])
index["manifests"][0].update(digest="sha256:" + other_hash, size=len(different))
(other / "index.json").write_text(json.dumps(index))
(state / "ipc" / "digests.json").write_text(json.dumps([approved, "sha256:" + other_hash]))
