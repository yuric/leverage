"""Use the local hosting fixture's grant from a separate temporary Mac client."""

import base64
import json
import re
import runpy
import subprocess
import sys
import tempfile
from pathlib import Path


checker = runpy.run_path(str(Path(__file__).resolve().parents[1] / "verify-artifact.py"))


def push(layout, digest, target, crane, grant, state):
    files = {}
    for path in layout.rglob("*"):
        if path.is_file():
            with path.open("rb") as source:
                files[str(path.relative_to(layout))] = checker["checked_bytes"](source)
    if checker["verify_graph"](files) != digest:
        return False
    with tempfile.TemporaryDirectory(dir=state) as folder:
        verified = Path(folder) / "verified"
        for name, data in files.items():
            path = verified / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        credentials = grant["credentials"]
        login = (credentials["username"] + ":" + credentials["password"]).encode()
        auth = {"auth": base64.b64encode(login).decode()}
        (Path(folder) / "config.json").write_text(json.dumps({"auths": {grant["registry"]: auth}}))
        env = {"PATH": "/usr/bin:/bin", "HOME": folder, "DOCKER_CONFIG": folder}
        subprocess.run([crane, "push", "--insecure", verified, target], check=True, env=env,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        actual = subprocess.check_output([crane, "digest", "--insecure", target], text=True, env=env).strip()
        if actual != digest:
            raise ValueError("registry returned a different digest")
    if Path(folder).exists():
        raise RuntimeError("temporary registry config still exists")
    return True


state, crane = map(Path, sys.argv[1:])
grant = json.loads((state / "ipc" / "grant").read_bytes())
registry = (state / "ipc" / "registry").read_text()
repository = grant["repository"]
if (grant["registry"] != registry or not re.fullmatch(r"127\.0\.0\.1:[0-9]{1,5}", registry)
        or not re.fullmatch(re.escape(registry) + r"/apps/[a-z2-7]{12}", repository)):
    raise ValueError("expected the disposable loopback registry and app repository")

approved, other = json.loads((state / "ipc" / "digests.json").read_bytes())
if "sha256:" + grant["image_digest"] != approved:
    raise ValueError("grant does not match the approved manifest")
if push(state / "other", approved, repository + ":retained", crane, grant, state):
    raise ValueError("trusted pusher accepted the alternate image")
if not push(state / "approved", approved, repository + ":retained", crane, grant, state):
    raise ValueError("approved artifact was not pushed")

# Populate the known alternate only to exercise the hosting service's independent refusal.
if not push(state / "other", other, repository + ":negative-control", crane, grant, state):
    raise ValueError("could not prepare the alternate registry control")
print("Verified approved registry digest and removed temporary client credentials.")
