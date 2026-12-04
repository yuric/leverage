"""Verify the small synthetic static site's OCI archive without extracting guest paths."""

import gzip
import hashlib
import io
import json
import re
import sys
import tarfile
from pathlib import Path


LIMIT = 1024 * 1024
MARKER = b"Excluded made-up fixture"
OCI = "application/vnd.oci.image."
PAGE = b"App-managed, isolated static task fixture\n"


def checked_bytes(file):
    data = file.read(LIMIT + 1)
    if len(data) > LIMIT:
        raise ValueError("oversize static-site fixture")
    return data


def read_archive(data):
    files = {}
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:") as archive:
        for entry in archive:
            if entry.isdir():
                continue
            if not entry.isfile() or entry.size > LIMIT or entry.name in files:
                raise ValueError("unexpected tar member")
            files[entry.name] = checked_bytes(archive.extractfile(entry))
    return files


def verify(path):
    with path.open("rb") as source:
        archive = read_archive(checked_bytes(source))
    return verify_graph(archive), archive


def verify_graph(archive):
    expected = {"oci-layout", "index.json"}
    if json.loads(archive["oci-layout"]) != {"imageLayoutVersion": "1.0.0"}:
        raise ValueError("unexpected OCI layout")
    index = json.loads(archive["index.json"])
    if (index["schemaVersion"], index["mediaType"]) != (2, OCI + "index.v1+json"):
        raise ValueError("unexpected OCI index")
    manifest, = index["manifests"]

    def blob(descriptor, media_type):
        if descriptor["mediaType"] != OCI + media_type:
            raise ValueError("unexpected descriptor type")
        digest = descriptor["digest"]
        if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
            raise ValueError("invalid OCI digest")
        name = "blobs/sha256/" + digest[7:]
        expected.add(name)
        data = archive[name]
        if len(data) != descriptor["size"] or hashlib.sha256(data).hexdigest() != digest[7:]:
            raise ValueError("incorrect content digest")
        return data

    image = json.loads(blob(manifest, "manifest.v1+json"))
    if (image["schemaVersion"], image["mediaType"]) != (2, OCI + "manifest.v1+json"):
        raise ValueError("unexpected OCI manifest")
    config = json.loads(blob(image["config"], "config.v1+json"))
    if (config["os"], config["architecture"]) != ("linux", "arm64"):
        raise ValueError("wrong platform")
    layer, = image["layers"]
    with gzip.GzipFile(fileobj=io.BytesIO(blob(layer, "layer.v1.tar+gzip"))) as compressed:
        uncompressed = checked_bytes(compressed)
    if expected != archive.keys():
        raise ValueError("unexpected OCI layout members")
    if any(MARKER in data for data in archive.values()) or MARKER in uncompressed:
        raise ValueError("fixture marker found in the image")
    diff_id = "sha256:" + hashlib.sha256(uncompressed).hexdigest()
    if config["rootfs"] != {"type": "layers", "diff_ids": [diff_id]}:
        raise ValueError("incorrect uncompressed layer digest")
    files = read_archive(uncompressed)
    if set(files) != {"site/site.txt", "site/leverage-app.json"} or files["site/site.txt"] != PAGE:
        raise ValueError("incorrect snapshot contents")
    if json.loads(files["site/leverage-app.json"]) != {"stack": "static_site"}:
        raise ValueError("incorrect static-site manifest")
    return manifest["digest"]


if __name__ == "__main__":
    digest, _ = verify(Path(sys.argv[1]))
    print(digest)
