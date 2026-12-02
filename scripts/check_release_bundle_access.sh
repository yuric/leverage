#!/usr/bin/env bash
# Inspect the production access settings in an assembled Leverage.app.
# Requires Python and Docker Compose. No image load or container start is needed.
set -euo pipefail

if [[ $# != 1 ]]; then
  echo 'Usage: scripts/check_release_bundle_access.sh PATH/Leverage.app' >&2
  exit 2
fi

python3 -I - "$1" <<'PY'
import json
import mmap
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile


APP_MARKERS = (
    b"https://accounts.ageoflever.com",
    b"https://ageoflever.com/.well-known/leverage-releases.json",
    b"com.ageoflever.accounts",
)
AUTH_FILE = "etc/leverage-owner-auth"
BUILD_FILE = "etc/leverage-release-build"
IMAGE_SERVICES = ("api", "sweep", "backup")
ENVIRONMENT = {
    "API_DATABASE_URL", "DATABASE_URL", "DB_POOL", "LEVERAGE_API_DB_PASSWORD",
    "RAILS_MAX_THREADS", "SECRET_KEY_BASE",
    # Hosted apps (FR-178): the receipt public keys, empty until the hosting
    # service is deployed; with none set the API refuses every receipt.
    "LEVERAGE_HOSTING_KEYS",
}
PERMIT_TARGET = "/run/leverage-release"


class CheckError(Exception):
    pass


def require(condition, finding):
    if not condition:
        raise CheckError(finding)


def required_file(path):
    require(path.is_file() and not path.is_symlink() and path.stat().st_size > 0,
            f"expected a nonempty {path.name}")
    return path


def bundle_settings(path):
    with required_file(path).open("rb") as file:
        info = plistlib.load(file)
    build = info.get("LeverageBuildID")
    require(isinstance(build, str) and re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", build),
            "Info.plist is missing a valid public build ID")
    tag = f"release-{build}-arm64"
    require(info.get("LeverageAPIImageTag") == tag, "Info.plist image tag does not match the public build ID")
    require("LSEnvironment" not in info, "Info.plist must not inject a launch environment")
    return build, f"leverage-api:{tag}"


def check_compose(path, image):
    with tempfile.TemporaryDirectory(prefix="leverage-release-check-") as directory:
        folder = Path(directory).resolve()
        compose = folder / "compose.yaml"
        shutil.copyfile(required_file(path), compose)
        env_file = folder / ".env"
        backup_directory = folder / "backups"
        api_port = 47130
        # Supply only disposable stand-ins for the settings the application writes.
        env_file.write_text(
            "POSTGRES_USER=fixture\nPOSTGRES_PASSWORD=fixture\nLEVERAGE_API_DB_PASSWORD=fixture\n"
            "SECRET_KEY_BASE=fixture\nRAILS_ASSUME_SSL=false\nRAILS_FORCE_SSL=false\n"
            f"API_IMAGE_TAG={image.split(':', 1)[1]}\nAPI_PORT={api_port}\n"
            f"LEVERAGE_BACKUP_DIR={backup_directory}\n",
            encoding="utf-8",
        )
        docker = shutil.which("docker")
        require(docker, "Docker Compose is required to inspect compose.yaml")
        docker_env = {name: os.environ[name] for name in ("HOME", "DOCKER_CONFIG", "PATH") if name in os.environ}
        result = subprocess.run(
            [docker, "compose", "--env-file", str(env_file), "-f", str(compose),
             "config", "--no-env-resolution", "--format", "json"],
            cwd=folder, env=docker_env,
            text=True, capture_output=True,
        )
        require(result.returncode == 0, "Docker Compose could not resolve packaged compose.yaml")
        services = json.loads(result.stdout)["services"]
        require(set(services) == {"db", *IMAGE_SERVICES}, "compose.yaml has an unexpected service set")
        for name, service in services.items():
            require(not service.get("network_mode") and set(service.get("networks", {})) == {"default"},
                    f"{name} must use the default Compose network")
            ports = service.get("ports", [])
            if name == "api":
                require(
                    len(ports) == 1 and ports[0].get("host_ip") == "127.0.0.1"
                    and ports[0].get("target") == 3000 and str(ports[0].get("published")) == str(api_port)
                    and ports[0].get("protocol") == "tcp",
                    "api must publish only the configured loopback port",
                )
            else:
                require(not ports, f"{name} must not publish ports")

        for name in IMAGE_SERVICES:
            service = services[name]
            require(service.get("image") == image and service.get("pull_policy") == "never" and "build" not in service,
                    f"{name} must use the exact bundled image")
            command = None if name == "api" else [f"bin/{name}"]
            require(service.get("entrypoint") is None and service.get("command") == command,
                    f"{name} has an unexpected startup command")
            # Inspect explicit overrides separately from the app-generated env file.
            allowed = ENVIRONMENT | {
                "api": {"LEVERAGE_MCP_COMMAND"},
                "sweep": set(),
                "backup": {"BACKUP_DIR", "BACKUP_KEEP", "BACKUP_EVERY_HOURS"},
            }[name]
            # Newer Compose releases fold the env file's own keys into the service's
            # environment; those are the app-written settings, not overrides.
            written = dict(line.split("=", 1) for line in env_file.read_text().splitlines() if "=" in line)
            env_file_keys = set(written)
            extra = sorted(set(service.get("environment", {})) - allowed - env_file_keys)
            require(not extra, f"{name} has an unexpected environment setting: {', '.join(extra)}")
            # A key the env file writes must keep the written value. The backup
            # service blanks the database password by design.
            changed = sorted(
                key for key, value in service.get("environment", {}).items()
                if key in written and str(value) != written[key]
                and not (key == "LEVERAGE_API_DB_PASSWORD" and value in ("", None)))
            require(not changed, f"{name} overrides an environment setting: {', '.join(changed)}")
            env_files = service.get("env_file", [])
            # Compose 2.40 inlines the env file into the environment and drops env_file.
            require(not env_files or (len(env_files) == 1 and env_files[0].get("path") == str(env_file)
                    and env_files[0].get("required", True) and not env_files[0].get("format")),
                    f"{name} must use only the app-generated environment file")
            volumes = service.get("volumes", [])
            permits = [volume for volume in volumes if volume.get("target") == PERMIT_TARGET]
            require(
                len(permits) == 1 and permits[0].get("type") == "bind" and permits[0].get("read_only") is True
                and permits[0].get("source") == str(folder / "release-status"),
                f"{name} must mount the read-only release permit",
            )
            expected_mounts = {PERMIT_TARGET, "/backups"} if name == "backup" else {PERMIT_TARGET}
            require({volume.get("target") for volume in volumes} == expected_mounts,
                    f"{name} has unexpected mounts")
            if name == "backup":
                backup = next(volume for volume in volumes if volume.get("target") == "/backups")
                require(backup.get("type") == "bind" and backup.get("source") == str(backup_directory),
                        "backup must use the app-configured backup directory")


def archive_json(archive, name):
    member = archive.getmember(name)
    require(member.isfile() and member.size <= 1024 * 1024, "invalid API image archive metadata")
    with archive.extractfile(member) as file:
        return json.load(file)


def check_layer(file, markers):
    # Docker save lists the filesystem layers from base to top. Only the
    # surviving regular files count, including when a later layer deletes one.
    paths = (AUTH_FILE, BUILD_FILE)
    changes = {}
    with tarfile.open(fileobj=file, mode="r|*") as layer:
        for member in layer:
            name = str(PurePosixPath(member.name))
            if name in (".wh.etc", ".wh..wh..opq", "etc/.wh..wh..opq") or name == "etc" and not member.isdir():
                markers.clear()
            elif name in ("etc/.wh.leverage-owner-auth", "etc/.wh.leverage-release-build"):
                markers.pop(name.replace("/.wh.", "/"), None)
            elif name in paths:
                require(name not in changes and member.isfile() and member.size <= 128,
                        "invalid API image access marker")
                with layer.extractfile(member) as value:
                    changes[name] = value.read().strip()
    markers.update(changes)


def check_image(path, image, build):
    with tarfile.open(required_file(path), "r:gz") as archive:
        manifest = archive_json(archive, "manifest.json")
        require(len(manifest) == 1 and manifest[0].get("RepoTags") == [image],
                "API image archive must contain only the exact release tag")
        config = archive_json(archive, manifest[0]["Config"])
        require(config.get("os") == "linux" and config.get("architecture") == "arm64",
                "bundled API image must be linux/arm64")
        launch = config["config"]
        require(launch.get("Entrypoint") == ["/rails/bin/docker-entrypoint"]
                and launch.get("Cmd") == ["./bin/rails", "server"], "API image has an unexpected startup command")
        require([setting for setting in launch.get("Env", []) if setting.startswith("RAILS_ENV=")]
                == ["RAILS_ENV=production"], "API image must start Rails in production mode")
        markers = {}
        for name in manifest[0]["Layers"]:
            layer = archive.getmember(name)
            require(layer.isfile(), "invalid API image archive layer")
            with archive.extractfile(layer) as file:
                check_layer(file, markers)
        require(markers.get(AUTH_FILE) == b"hosted", "API image is missing the hosted sign-in marker")
        require(markers.get(BUILD_FILE) == build.encode(), "API image build marker does not match Info.plist")


try:
    contents = Path(sys.argv[1]) / "Contents"
    resources = contents / "Resources"
    build, image = bundle_settings(contents / "Info.plist")
    with required_file(contents / "MacOS/LeverageApp").open("rb") as file:
        with mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ) as executable:
            require(all(executable.find(marker) >= 0 for marker in APP_MARKERS),
                    "LeverageApp is missing public app markers")
    check_compose(resources / "compose.yaml", image)
    check_image(resources / "leverage-api.tar.gz", image, build)
except CheckError as error:
    sys.exit(f"check_release_bundle_access: {error}")
except (OSError, EOFError, ValueError, TypeError, AttributeError, KeyError, IndexError,
        tarfile.TarError, plistlib.InvalidFileException):
    sys.exit("check_release_bundle_access: malformed or unreadable release settings")
print("check_release_bundle_access: verified public bundle access settings")
PY
