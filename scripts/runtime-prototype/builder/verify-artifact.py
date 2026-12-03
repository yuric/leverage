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
    if json.loads(archive["oci-layout"]) != {"imageLayoutVersion": "1.0.0"}:
        raise ValueError("unexpected OCI layout")
    index = json.loads(archive["index.json"])
    manifest, = index["manifests"]

    def blob(descriptor):
        digest = descriptor["digest"]
        if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
            raise ValueError("invalid OCI digest")
        data = archive["blobs/sha256/" + digest[7:]]
        if len(data) != descriptor["size"] or hashlib.sha256(data).hexdigest() != digest[7:]:
            raise ValueError("incorrect content digest")
        return data

    image = json.loads(blob(manifest))
    if image["mediaType"] != "application/vnd.oci.image.manifest.v1+json":
        raise ValueError("unexpected OCI manifest")
    config = json.loads(blob(image["config"]))
    if (config["os"], config["architecture"]) != ("linux", "arm64"):
        raise ValueError("wrong platform")
    layer, = image["layers"]
    with gzip.GzipFile(fileobj=io.BytesIO(blob(layer))) as compressed:
        uncompressed = checked_bytes(compressed)
    if b"Excluded made-up fixture" in uncompressed:
        raise ValueError("fixture marker found in the image layer")
    files = read_archive(uncompressed)
    if set(files) != {"site/site.txt", "site/leverage-app.json"} or files["site/site.txt"] != PAGE:
        raise ValueError("incorrect snapshot contents")
    if json.loads(files["site/leverage-app.json"]) != {"stack": "static_site"}:
        raise ValueError("incorrect static-site manifest")
    return manifest["digest"], archive


if __name__ == "__main__":
    digest, _ = verify(Path(sys.argv[1]))
    print(digest)
