#!/usr/bin/env bash
# Inspect the production access settings in an assembled Leverage.app.
# Requires Python only. The public app ships a native runtime (Ruby, Rails and
# PostgreSQL in a nested helper app); no Docker or Docker Compose is involved,
# and nothing is launched.
set -euo pipefail

if [[ $# != 1 ]]; then
  echo 'Usage: scripts/check_release_bundle_access.sh PATH/Leverage.app' >&2
  exit 2
fi

python3 -I - "$1" <<'PY'
import json
import mmap
import os
from pathlib import Path
import plistlib
import re
import sys


APP_MARKERS = (
    b"https://accounts.ageoflever.com",
    b"https://ageoflever.com/.well-known/leverage-releases.json",
    b"com.ageoflever.accounts",
)
MAX_BYTES = 1024 * 1024
MARKER_BYTES = 128


class CheckError(Exception):
    pass


def require(condition, finding):
    if not condition:
        raise CheckError(finding)


def required_file(path, executable=False, limit=None):
    require(path.is_file() and not path.is_symlink() and path.stat().st_size > 0,
            f"expected a nonempty {path.name}")
    if executable:
        require(path.stat().st_mode & 0o111, f"expected {path.name} to be executable")
    if limit is not None:
        require(path.stat().st_size <= limit, f"{path.name} is too large")
    return path


def read_plist(path):
    with required_file(path).open("rb") as file:
        return plistlib.load(file)


def bundle_build(info):
    build = info.get("LeverageBuildID")
    require(isinstance(build, str) and re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", build),
            "Info.plist is missing a valid public build ID")
    require(info.get("LeverageAPIImageTag") == f"release-{build}-arm64",
            "Info.plist image tag does not match the public build ID")
    require("LSEnvironment" not in info, "Info.plist must not inject a launch environment")
    return build


def check_api_tree(api, app_root):
    for folder, directories, files in os.walk(api, followlinks=False):
        for name in directories + files:
            path = os.path.join(folder, name)
            if os.path.islink(path):
                target = os.path.realpath(path)
                require(target == app_root or target.startswith(app_root + os.sep),
                        f"native API tree has a link outside the app bundle: {name}")


try:
    app = Path(sys.argv[1])
    app_root = os.path.realpath(app)
    contents = app / "Contents"
    build = bundle_build(read_plist(contents / "Info.plist"))
    with required_file(contents / "MacOS/LeverageApp").open("rb") as file:
        with mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ) as executable:
            require(all(executable.find(marker) >= 0 for marker in APP_MARKERS),
                    "LeverageApp is missing public app markers")

    for name in ("compose.yaml", "leverage-api.tar.gz"):
        path = contents / "Resources" / name
        require(not (path.exists() or path.is_symlink()), f"public bundle must not contain {name}")

    helper = contents / "Helpers/Leverage Native Workspace.app/Contents"
    required_file(helper / "MacOS/NativeWorkspace", executable=True)
    for relative in ("Resources/runtime.rb", "Resources/ruby/bin/ruby", "Resources/postgres/bin/postgres"):
        required_file(helper / relative)
    require(read_plist(helper / "Info.plist").get("LeverageBuildID") == build,
            "native workspace build ID does not match Info.plist")

    api = helper / "Resources/api"
    sealed = api / "config/native-release"
    owner = required_file(sealed / "leverage-owner-auth", limit=MARKER_BYTES)
    require(owner.read_bytes().strip() == b"hosted", "native API is missing the hosted sign-in marker")
    marker = required_file(sealed / "leverage-release-build", limit=MARKER_BYTES)
    require(marker.read_bytes().strip() == build.encode(), "native API build marker does not match Info.plist")
    keys = required_file(sealed / "receipt-keys.json", limit=MAX_BYTES)
    json.loads(keys.read_text(encoding="utf-8"))
    check_api_tree(api, app_root)

    required_file(contents / "MacOS/crane", executable=True)
    required_file(contents / "Helpers/Leverage Image Builder.app/Contents/MacOS/ImageBuilder", executable=True)
except CheckError as error:
    sys.exit(f"check_release_bundle_access: {error}")
except (OSError, EOFError, ValueError, TypeError, AttributeError, KeyError, IndexError,
        plistlib.InvalidFileException):
    sys.exit("check_release_bundle_access: malformed or unreadable release settings")
print("check_release_bundle_access: verified public bundle access settings")
PY
