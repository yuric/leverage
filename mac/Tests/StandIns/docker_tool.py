"""Stand-in for `docker`, for the helper's Hosted apps tests (FR-175, FR-177).

Tests never run a real Docker. `bin/docker` starts this file. A test copies
the StandIns folder to a temporary folder of its own and names the copy's
`bin/docker` to the helper; the stand-in talks to the test only through
files beside it, in `state/`:

  state/docker.json         written by the test, every key optional:
                              {"engine": "down"}        every command but a
                                                        usage error fails as
                                                        with no engine
                              {"build": "fail"}         `buildx build` fails
                              {"login": "fail"}         `login` fails
                              {"push": "fail"}          `push` fails
                              {"push": "other_digest"}  `push` reports
                                                        another digest
  state/docker-calls.jsonl  one line per run: argv, and for `login` the
                            length of its standard input (never the bytes)
  state/docker-images.json  each tag the stand-in holds, with its digest
  state/docker-pushed.json  each pushed reference, with its digest
  state/docker-logins.json  the registries logged in to now

The build's digest is the SHA-256 of the Dockerfile and of every file of
the build context, by path, so the same context gives the same digest and a
changed one another. A build without `--platform linux/arm64`,
`--provenance=false` and `--sbom=false` fails, as the hosting service would
refuse its image. Standard library only.
"""

import hashlib
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
STATE = os.path.join(HERE, "state")
NO_ENGINE = "Cannot connect to the Docker daemon. Is the docker daemon running?"


def load(name, default):
    try:
        with open(os.path.join(STATE, name)) as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return default


def save(name, value):
    os.makedirs(STATE, exist_ok=True)
    with open(os.path.join(STATE, name), "w") as handle:
        json.dump(value, handle, sort_keys=True)


def record(entry):
    os.makedirs(STATE, exist_ok=True)
    with open(os.path.join(STATE, "docker-calls.jsonl"), "a") as handle:
        handle.write(json.dumps(entry, sort_keys=True) + "\n")


def option(argv, name):
    for index, value in enumerate(argv):
        if value == name and index + 1 < len(argv):
            return argv[index + 1]
        if value.startswith(name + "="):
            return value[len(name) + 1:]
    return None


def context_digest(dockerfile, context):
    digest = hashlib.sha256()
    with open(dockerfile, "rb") as handle:
        digest.update(handle.read())
    for folder, folders, files in os.walk(context):
        folders.sort()
        for name in sorted(files):
            path = os.path.join(folder, name)
            digest.update(os.path.relpath(path, context).encode() + b"\0")
            if not os.path.islink(path):
                with open(path, "rb") as handle:
                    digest.update(handle.read())
    return digest.hexdigest()


def fail(message):
    sys.stderr.write(message + "\n")
    return 1


def build(rest, scenario):
    if option(rest, "--platform") != "linux/arm64" or "--provenance=false" not in rest \
            or "--sbom=false" not in rest:
        return fail("stand-in: the build must be a single linux/arm64 image")
    if scenario.get("build") == "fail":
        return fail("ERROR: failed to solve: stand-in build failure")
    dockerfile, tag, metadata = option(rest, "--file"), option(rest, "--tag"), option(rest, "--metadata-file")
    context = rest[-1]
    if not (dockerfile and tag and metadata and os.path.isdir(context)):
        return fail("stand-in: missing --file, --tag, --metadata-file or context")
    digest = "sha256:" + context_digest(dockerfile, context)
    images = load("docker-images.json", {})
    images[tag] = digest
    save("docker-images.json", images)
    with open(metadata, "w") as handle:
        json.dump({"containerimage.config.digest": "sha256:" + "0" * 64,
                   "containerimage.digest": digest}, handle)
    return 0


def push(reference, scenario):
    images = load("docker-images.json", {})
    registry = reference.split("/", 1)[0]
    if reference not in images:
        return fail("An image does not exist locally with the tag: " + reference)
    if registry not in load("docker-logins.json", []) or scenario.get("push") == "fail":
        return fail("denied: stand-in push refused")
    digest = images[reference]
    if scenario.get("push") == "other_digest":
        digest = "sha256:" + "f" * 64
    pushed = load("docker-pushed.json", {})
    pushed[reference] = digest
    save("docker-pushed.json", pushed)
    print("The push refers to repository [" + reference.rsplit(":", 1)[0] + "]")
    print(reference.rsplit(":", 1)[-1] + ": digest: " + digest + " size: 1234")
    return 0


def main(argv):
    scenario = load("docker.json", {})
    entry = {"argv": argv}
    if argv[:1] == ["login"]:
        entry["stdin_bytes"] = len(sys.stdin.buffer.read())
    record(entry)
    if not argv:
        return fail("usage: docker COMMAND")
    if scenario.get("engine") == "down":
        return fail(NO_ENGINE)
    command = argv[0]
    if command == "info":
        print("27.0.0-standin")
        return 0
    if argv[:2] == ["buildx", "build"]:
        return build(argv[2:], scenario)
    if command == "tag" and len(argv) == 3:
        images = load("docker-images.json", {})
        if argv[1] not in images:
            return fail("Error response from daemon: No such image: " + argv[1])
        images[argv[2]] = images[argv[1]]
        save("docker-images.json", images)
        return 0
    if command == "login":
        if scenario.get("login") == "fail" or entry.get("stdin_bytes", 0) == 0:
            return fail("Error response from daemon: login attempt failed")
        save("docker-logins.json", sorted(set(load("docker-logins.json", []) + [argv[-1]])))
        print("Login Succeeded")
        return 0
    if command == "logout":
        save("docker-logins.json", [r for r in load("docker-logins.json", []) if r != argv[-1]])
        return 0
    if command == "push" and len(argv) == 2:
        return push(argv[1], scenario)
    return fail("stand-in docker: unknown command " + " ".join(argv[:2]))


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
