"""Stand-in for `docker`, for the helper's Hosted apps tests (FR-175, FR-177).

Tests never run a real Docker. `bin/docker` starts this file. A test copies
the StandIns folder to a temporary folder of its own and names the copy's
`bin/docker` to the helper; the stand-in talks to the test only through
files beside it, in `state/`:

  state/docker.json         written by the test, every key optional:
                              {"engine": "down"}         every command but a
                                                         usage error fails as
                                                         with no engine
                              {"image_store": "classic"} `docker info` names
                                                         no containerd image
                                                         store
                              {"build": "fail"}          `buildx build` fails
                              {"login": "fail"}          `login` fails
                              {"push": "fail"}           `push` fails
                              {"image_rm": "fail"}       `image rm` fails
                                                         and removes nothing
                              {"wait": {"buildx": 1.5}}  each command named
                                                         waits that many
                                                         seconds before it
                                                         runs, without
                                                         holding the others
                              {"loading": 1.5}           `buildx build` reads
                                                         its context, then
                                                         waits that many
                                                         seconds, letting
                                                         other commands run,
                                                         before it loads the
                                                         image, as BuildKit
                                                         does
                              {"push_digest": "built"}   `push` reports the
                                                         digest the build
                                                         made; without it,
                                                         another one, as an
                                                         engine whose image
                                                         store rewrites the
                                                         manifest would
  state/docker-calls.jsonl  one line per run: argv, `DOCKER_CONFIG` and
                            `DOCKER_HOST` as the run had them, for `login`
                            the length of its standard input (never the
                            bytes) and whether the configuration names a
                            credential store or helpers
  state/docker-images.json  each tag the stand-in holds, with its digest;
                            `image ls --filter reference=<repository>`
                            lists that repository's tags, one a line, and
                            `image rm <tag>...` removes them
  state/docker-contexts.json  each built tag, with the context's files the
                            build kept, after the ignore file
  state/docker-pushed.json  each pushed reference, with its digest; a push
                            to a reference already there fails, as to an
                            ECR repository with immutable tags

Logins are kept as real Docker keeps them without a credential store: in
`config.json` of the folder `DOCKER_CONFIG` names (`state/docker-config`
when unset), under `auths`, so a push needs a login in its own folder.
Each login call records `credential_store`: whether real Docker would have
used a credential store, which it does when the configuration names one,
names credential helpers, or has no entry under `auths` (it then picks the
platform's default helper, on macOS the login keychain).

The build's digest is the SHA-256 of the Dockerfile and of every file of
the build context the ignore file leaves, by path, so the same context
gives the same digest and a changed one another. The ignore file is
`<Dockerfile>.dockerignore` beside the Dockerfile, else the context's
`.dockerignore`; the stand-in reads lines of the form `**/<name glob>`,
which leave out every entry with a matching name at any depth. A build
without `--platform linux/arm64`, `--provenance=false` and `--sbom=false`
fails, as the hosting service would refuse its image. Standard library
only.
"""

import base64
import fcntl
import fnmatch
import hashlib
import json
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
STATE = os.path.join(HERE, "state")
# The run's lock file while it holds it (locked_main).
LOCK = None
NO_ENGINE = "Cannot connect to the Docker daemon. Is the docker daemon running?"
CONTAINERD = [["driver-type", "io.containerd.snapshotter.v1"]]
CLASSIC = [["Backing Filesystem", "extfs"], ["Supports d_type", "true"], ["Using metacopy", "false"]]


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


def config_folder():
    return os.environ.get("DOCKER_CONFIG") or os.path.join(STATE, "docker-config")


def load_config():
    try:
        with open(os.path.join(config_folder(), "config.json")) as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return {}


def save_config(config):
    os.makedirs(config_folder(), exist_ok=True)
    with open(os.path.join(config_folder(), "config.json"), "w") as handle:
        json.dump(config, handle, sort_keys=True)


def ignore_globs(dockerfile, context):
    for path in (dockerfile + ".dockerignore", os.path.join(context, ".dockerignore")):
        if os.path.isfile(path):
            with open(path) as handle:
                lines = [line.strip() for line in handle]
            return [line[3:] for line in lines if line.startswith("**/") and "/" not in line[3:]]
    return []


def kept_files(context, globs):
    kept = []
    for folder, folders, files in os.walk(context):
        folders[:] = sorted(name for name in folders if not any(fnmatch.fnmatchcase(name, g) for g in globs))
        for name in sorted(files):
            if any(fnmatch.fnmatchcase(name, glob) for glob in globs):
                continue
            kept.append(os.path.relpath(os.path.join(folder, name), context))
    return kept


def context_digest(dockerfile, context, files):
    digest = hashlib.sha256()
    with open(dockerfile, "rb") as handle:
        digest.update(handle.read())
    for relative in files:
        path = os.path.join(context, relative)
        digest.update(relative.encode() + b"\0")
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
    files = kept_files(context, ignore_globs(dockerfile, context))
    digest = "sha256:" + context_digest(dockerfile, context, files)
    if isinstance(scenario.get("loading"), (int, float)) and LOCK is not None:
        fcntl.flock(LOCK, fcntl.LOCK_UN)
        time.sleep(scenario["loading"])
        fcntl.flock(LOCK, fcntl.LOCK_EX)
    images = load("docker-images.json", {})
    images[tag] = digest
    save("docker-images.json", images)
    contexts = load("docker-contexts.json", {})
    contexts[tag] = files
    save("docker-contexts.json", contexts)
    with open(metadata, "w") as handle:
        json.dump({"containerimage.config.digest": "sha256:" + "0" * 64,
                   "containerimage.digest": digest}, handle)
    return 0


def push(reference, scenario):
    images = load("docker-images.json", {})
    registry = reference.split("/", 1)[0]
    if reference not in images:
        return fail("An image does not exist locally with the tag: " + reference)
    if registry not in load_config().get("auths", {}) or scenario.get("push") == "fail":
        return fail("denied: stand-in push refused")
    if reference in load("docker-pushed.json", {}):
        return fail("tag invalid: The image tag '" + reference.rsplit(":", 1)[-1]
                    + "' already exists in the repository and cannot be overwritten because the tag is immutable.")
    digest = images[reference]
    if scenario.get("push_digest") != "built":
        digest = "sha256:" + hashlib.sha256((digest + " rewritten").encode()).hexdigest()
    pushed = load("docker-pushed.json", {})
    pushed[reference] = digest
    save("docker-pushed.json", pushed)
    print("The push refers to repository [" + reference.rsplit(":", 1)[0] + "]")
    print(reference.rsplit(":", 1)[-1] + ": digest: " + digest + " size: 1234")
    return 0


def login(argv, scenario, password):
    if scenario.get("login") == "fail" or not password:
        return fail("Error response from daemon: login attempt failed")
    config = load_config()
    auth = base64.b64encode((option(argv, "--username") or "").encode() + b":" + password).decode()
    config.setdefault("auths", {})[argv[-1]] = {"auth": auth}
    save_config(config)
    print("Login Succeeded")
    return 0


def main(argv):
    scenario = load("docker.json", {})
    entry = {"argv": argv, "docker_config": os.environ.get("DOCKER_CONFIG"),
             "docker_host": os.environ.get("DOCKER_HOST")}
    password = b""
    if argv[:1] == ["login"]:
        password = sys.stdin.buffer.read()
        entry["stdin_bytes"] = len(password)
        config = load_config()
        # As the Docker CLI decides: a configuration with no credsStore, no
        # credHelpers and no entry under auths gets the platform's default
        # credential helper (the macOS keychain when its helper is on the PATH).
        entry["credential_store"] = ("credsStore" in config or "credHelpers" in config
                                     or not config.get("auths"))
    record(entry)
    if not argv:
        return fail("usage: docker COMMAND")
    if scenario.get("engine") == "down":
        return fail(NO_ENGINE)
    command = argv[0]
    if command == "info":
        if "DriverStatus" in (option(argv, "--format") or ""):
            print(json.dumps(CLASSIC if scenario.get("image_store") == "classic" else CONTAINERD))
        else:
            print("27.0.0-standin")
        return 0
    if argv[:2] == ["context", "inspect"]:
        print("unix:///standin/docker.sock")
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
        return login(argv, scenario, password)
    if command == "logout":
        config = load_config()
        config.get("auths", {}).pop(argv[-1], None)
        save_config(config)
        return 0
    if command == "push" and len(argv) == 2:
        return push(argv[1], scenario)
    if argv[:2] == ["image", "ls"]:
        wanted = option(argv, "--filter") or ""
        repository = wanted[len("reference="):] if wanted.startswith("reference=") else None
        for tag in sorted(load("docker-images.json", {})):
            if repository is None or tag.rsplit(":", 1)[0] == repository:
                print(tag)
        return 0
    if argv[:2] == ["image", "rm"] and len(argv) > 2:
        if scenario.get("image_rm") == "fail":
            return fail("Error response from daemon: conflict: unable to remove repository reference")
        images = load("docker-images.json", {})
        missing = [reference for reference in argv[2:] if reference not in images]
        for reference in argv[2:]:
            images.pop(reference, None)
        save("docker-images.json", images)
        return fail("Error response from daemon: No such image: " + missing[0]) if missing else 0
    return fail("stand-in docker: unknown command " + " ".join(argv[:2]))


def locked_main(argv):
    """Runs one command at a time, so that runs at once keep the state whole."""
    os.makedirs(STATE, exist_ok=True)
    wait = load("docker.json", {}).get("wait", {})
    if argv and isinstance(wait, dict) and isinstance(wait.get(argv[0]), (int, float)):
        time.sleep(wait[argv[0]])
    global LOCK
    with open(os.path.join(STATE, ".lock"), "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        LOCK = lock
        return main(argv)


if __name__ == "__main__":
    sys.exit(locked_main(sys.argv[1:]))
