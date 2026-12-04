"""Copy only the two pinned ARM64 manifests and the blobs they reference."""
import hashlib
import io
import json
from pathlib import Path
import sys
import tarfile

# linux/arm64 children of the two AppManifest.Pinned indexes. Keep the parent
# digest in the context mapping so another index revision cannot use this cache.
BASES = {
    "adapter": ("public.ecr.aws/awsguru/aws-lambda-adapter:0.9.1@sha256:46d6625e68cbbdd2efab4a20245977664513f13ffef47915b000d431adcea0b4",
                "cd0ad9539cbf223feb1cabd8f4deb7064b6270f185614274b940a36590cdc8f9"),
    "nodebase": ("public.ecr.aws/docker/library/node:22.20.0-slim@sha256:b21fe589dfbe5cc39365d0544b9be3f1f33f55f3c86c87a76ff65a02f8f5848e",
                 "27e822353e5f2ddf87f5c9d747302a7ba10c4c2ea8440413628555e96b6f50b5"),
}


def add(archive, name, data):
    entry = tarfile.TarInfo(name)
    entry.mode = 0o444
    entry.size = len(data)
    archive.addfile(entry, io.BytesIO(data))


def package(source, media):
    arguments = []
    with tarfile.open(media / "bases.tar", "x:", format=tarfile.USTAR_FORMAT) as archive:
        for name, (reference, digest) in BASES.items():
            source_dir = source / name

            def blob(expected):
                if len(expected) != 64 or any(c not in "0123456789abcdef" for c in expected):
                    raise ValueError("unexpected OCI digest")
                path = "blobs/sha256/" + expected
                data = (source_dir / path).read_bytes()
                if hashlib.sha256(data).hexdigest() != expected:
                    raise ValueError("incorrect packaged base blob")
                add(archive, name + "/" + path, data)
                return data

            manifest_data = blob(digest)
            manifest = json.loads(manifest_data)
            for descriptor in [manifest["config"], *manifest["layers"]]:
                if len(blob(descriptor["digest"].removeprefix("sha256:"))) != descriptor["size"]:
                    raise ValueError("incorrect base descriptor size")
            index = {"schemaVersion": 2, "mediaType": "application/vnd.oci.image.index.v1+json",
                     "manifests": [{"mediaType": manifest["mediaType"], "size": len(manifest_data),
                                    "digest": "sha256:" + digest, "platform": {"os": "linux", "architecture": "arm64"}}]}
            add(archive, name + "/index.json", json.dumps(index).encode())
            add(archive, name + "/oci-layout", b'{"imageLayoutVersion":"1.0.0"}')
            arguments.extend(["--oci-layout", f"{name}=/var/tmp/image-builder/{name}",
                              "--opt", f"context:{reference}=oci-layout://{name}@sha256:{digest}"])
    (media / "base-arguments").write_text("\n".join(arguments) + "\n")


if __name__ == "__main__":
    package(Path(sys.argv[1]), Path(sys.argv[2]))
