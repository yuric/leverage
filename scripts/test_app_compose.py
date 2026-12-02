#!/usr/bin/env python3
"""Self-test for app_compose.py.

app_compose.py makes the compose file the app bundle carries from the
repository's compose.yaml (milestone 2 plan PK-1): the `build:` line is
removed and `pull_policy: never` is set on the `api`, `sweep` and `backup`
services (milestone 3 plan WP13),
so a missing image gives the app's "not built on this Mac" sentence and
not a registry error. These cases prove that on the real compose.yaml
exactly that changes and every other line is kept, in order, and that a
compose file of another shape fails and says why instead of being
changed in a way nobody checked.

They also hold what the bundle's images are made from to rule AR-004's
pin: every image that api/Dockerfile (which build_app.sh builds) and
compose.yaml pull from a registry is named with a digest, the Dockerfile's
build frontend included.

Usage: python3 scripts/test_app_compose.py [-v]
Standard library only; exits 0 when every case behaves as expected.
"""

import difflib
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
SCRIPT = HERE / "app_compose.py"
COMPOSE = ROOT / "compose.yaml"
DOCKERFILE = ROOT / "api" / "Dockerfile"
VERBOSE = "-v" in sys.argv[1:]
PULL = "pull_policy: never"
SERVICES = ("api", "sweep", "backup")
HOSTING = "LEVERAGE_HOSTING_KEYS: ${LEVERAGE_HOSTING_KEYS:-}"


def anchor_block(text):
    """The stripped lines of the shared API environment's anchor block."""
    lines = text.splitlines()
    if "x-api-environment: &api-environment" not in lines:
        return []
    block = []
    for line in lines[lines.index("x-api-environment: &api-environment") + 1:]:
        if line and not line.startswith(" "):
            break
        block.append(line.strip())
    return block


def run(text, *arguments, to_file=True):
    """Run the script on `text`; return (code, messages, output text)."""
    with tempfile.TemporaryDirectory() as folder:
        source = Path(folder) / "compose.yaml"
        target = Path(folder) / "out" / "compose.yaml"
        source.write_text(text, encoding="utf-8")
        command = [sys.executable, "-I", str(SCRIPT), "--input", str(source)]
        if to_file:
            command += ["--output", str(target)]
        result = subprocess.run(command + list(arguments), capture_output=True, text=True, check=False)
        if to_file:
            output = target.read_text(encoding="utf-8") if target.exists() else None
            messages = result.stdout + result.stderr
        else:
            output = result.stdout if result.returncode == 0 else None
            messages = result.stderr
    return result.returncode, messages, output


def service_block(text, name):
    """The lines of one service under `services:`, without its key line."""
    lines = text.splitlines()
    if "services:" not in lines:
        return []
    start = lines.index("services:")
    block, inside = [], False
    for line in lines[start + 1:]:
        if line and not line.startswith(" ") and not line.startswith("#"):
            break
        if line.startswith("  ") and not line.startswith("   ") and line.rstrip().endswith(":"):
            inside = line.strip() == f"{name}:"
            continue
        if inside:
            block.append(line)
    return block


def unpinned_images(dockerfile, compose):
    """The registry images the two files name without a digest.

    In the Dockerfile: the build frontend a `# syntax=` line names, which
    BuildKit pulls and runs at every build, and every FROM that is not an
    earlier stage or `scratch`. In the compose file: every `image:` whose
    name is not the locally built `leverage-api`.
    """
    found, stages = [], set()
    for line in dockerfile.splitlines():
        words = line.split()
        if line.startswith("#"):
            directive = line[1:].strip()
            if directive.lower().startswith("syntax=") and "@sha256:" not in directive:
                found.append(line)
        elif words and words[0].upper() == "FROM":
            names = [word for word in words[1:] if not word.startswith("--")]
            image = names[0] if names else ""
            if image not in stages and image != "scratch" and "@sha256:" not in image:
                found.append(line)
            if len(names) >= 3 and names[1].upper() == "AS":
                stages.add(names[2])
    for line in compose.splitlines():
        stripped = line.strip()
        if stripped.startswith("image:"):
            image = stripped.split(":", 1)[1].strip()
            if not image.startswith("leverage-api:") and "@sha256:" not in image:
                found.append(line)
    return found


def first_setting(block):
    for line in block:
        stripped = line.strip()
        if stripped and not stripped.startswith("#"):
            return line
    return None


class Cases:
    def __init__(self):
        self.failures = []
        self.count = 0

    def check(self, name, condition, detail=""):
        self.count += 1
        if condition:
            if VERBOSE:
                print(f"ok   {name}")
        else:
            self.failures.append(name)
            print(f"FAIL {name}")
            if detail:
                print("     " + str(detail).replace("\n", "\n     "))


def main():
    cases = Cases()
    original = COMPOSE.read_text(encoding="utf-8")

    code, messages, made = run(original)
    cases.check("the repository's compose.yaml is accepted", code == 0 and made is not None, messages)
    made = made or ""

    before = original.splitlines()
    after = made.splitlines()
    removed = [line for tag, i1, i2, _, _ in difflib.SequenceMatcher(None, before, after, autojunk=False).get_opcodes()
               if tag in ("delete", "replace") for line in before[i1:i2]]
    added = [line for tag, _, _, j1, j2 in difflib.SequenceMatcher(None, before, after, autojunk=False).get_opcodes()
             if tag in ("insert", "replace") for line in after[j1:j2]]
    build_lines = [line for line in before if line.strip().startswith("build:")]
    cases.check("the repository's compose.yaml has exactly one build line", len(build_lines) == 1, build_lines)
    cases.check("only the build line is removed", removed == build_lines, removed)
    hosting_added = [] if HOSTING in [line.strip() for line in before] else [HOSTING]
    cases.check("only one pull_policy line per service of the API image is added, and the hosting keys if missing",
                sorted(line.strip() for line in added) == sorted([PULL] * len(SERVICES) + hosting_added), added)
    cases.check("every other line is kept, in order",
                [line for line in after if line.strip() not in (PULL, HOSTING)]
                == [line for line in before if line not in build_lines and line.strip() != HOSTING])
    cases.check("the bundle passes LEVERAGE_HOSTING_KEYS through the shared API environment once, empty by default",
                anchor_block(made).count(HOSTING) == 1, anchor_block(made))
    cases.check("no build line is left", not any(line.strip().startswith("build:") for line in after))

    for name in SERVICES:
        block = service_block(made, name)
        first = first_setting(block)
        cases.check(f"{name} starts with pull_policy: never at the service's indentation",
                    first == "    " + PULL, first)
    db = service_block(made, "db")
    cases.check("db is left as it was (its image is pulled by build_app.sh)",
                db == service_block(original, "db") and not any(PULL in line for line in db))
    cases.check("the file still ends with a newline", made.endswith("\n"))

    for label, compose in (("repository", original), ("bundle", made)):
        db = service_block(compose, "db")
        cases.check(f"the {label} database health check waits for PostgreSQL on TCP",
                    any("pg_isready -h 127.0.0.1 " in line for line in db))
        api = service_block(compose, "api")
        cases.check(f"the {label} API extends the shared environment with the MCP command",
                    "    environment:" in api
                    and "      <<: *api-environment" in api
                    and "      LEVERAGE_MCP_COMMAND: ${LEVERAGE_MCP_COMMAND:-}" in api)

    dockerfile = DOCKERFILE.read_text(encoding="utf-8")
    cases.check("every registry image of api/Dockerfile and compose.yaml is named with a digest",
                unpinned_images(dockerfile, original) == [], unpinned_images(dockerfile, original))
    cases.check("the Dockerfile and the compose file each name a registry image at all",
                "@sha256:" in dockerfile and "@sha256:" in original)
    cases.check("a build frontend named by a tag alone is found",
                unpinned_images("# syntax=docker/dockerfile:1\nFROM scratch\n", "") == ["# syntax=docker/dockerfile:1"])
    cases.check("a base image named by a tag alone is found, and a stage name is not an image",
                unpinned_images("FROM ruby:4-slim AS base\nFROM base AS build\nFROM --platform=linux/arm64 base\n", "")
                == ["FROM ruby:4-slim AS base"])
    cases.check("a compose image named by a tag alone is found, and the image built here is not",
                unpinned_images("", "    image: postgres:17\n  image: leverage-api:${API_IMAGE_TAG:-local}\n")
                == ["    image: postgres:17"])

    # Docker's default log driver keeps a container's output without a
    # limit, and the sweep writes lines for as long as the install lives.
    for label, compose in (("repository", original), ("bundle", made)):
        lines = compose.splitlines()
        start = lines.index("x-logging: &logging") if "x-logging: &logging" in lines else None
        block = []
        if start is not None:
            for line in lines[start + 1:]:
                if line and not line.startswith(" "):
                    break
                block.append(line.strip())
        cases.check(f"the {label} compose file caps each container's log by size and file count",
                    "driver: json-file" in block and any(line.startswith("max-size:") for line in block)
                    and any(line.startswith("max-file:") for line in block), block)
        shared = lines[lines.index("x-api: &api") + 1:]
        shared = shared[:next(i for i, line in enumerate(shared) if not line.startswith(" "))]
        cases.check(f"the {label} API, sweep and backup share the log cap", "  logging: *logging" in shared, shared)
        cases.check(f"the {label} database has the log cap",
                    "    logging: *logging" in service_block(compose, "db"))

    code, messages, output = run(original, to_file=False)
    cases.check("without --output it writes the same text to standard output", code == 0 and output == made, messages)

    code, messages, output = run(original.replace(build_lines[0] + "\n", "") if build_lines else original)
    cases.check("a compose file with no build line fails and says so",
                code != 0 and output is None and "build" in messages, messages)

    doubled = original.replace("  image: postgres", "  build: ./db\n    image: postgres", 1)
    code, messages, output = run(doubled)
    cases.check("a compose file with two build lines fails and says so",
                code != 0 and output is None and "build" in messages, messages)

    commented = original.replace("services:\n", "services:\n  # build: ./elsewhere is only a comment\n", 1)
    code, messages, output = run(commented)
    cases.check("a build in a comment is neither counted nor removed",
                code == 0 and output is not None and "# build: ./elsewhere is only a comment" in output, messages)

    no_sweep = original.replace("\n  sweep:\n", "\n  timers:\n", 1)
    code, messages, output = run(no_sweep)
    cases.check("a compose file without a sweep service fails and names it",
                code != 0 and output is None and '"sweep"' in messages, messages)

    no_backup = original.replace("\n  backup:\n", "\n  dumps:\n", 1)
    code, messages, output = run(no_backup)
    cases.check("a compose file without a backup service fails and names it",
                code != 0 and output is None and '"backup"' in messages, messages)

    preset_backup = original.replace("\n  backup:\n", "\n  backup:\n    pull_policy: missing\n", 1)
    code, messages, output = run(preset_backup)
    cases.check("a backup service that already sets pull_policy fails and names it",
                code != 0 and output is None and '"backup"' in messages and "pull_policy" in messages, messages)

    backup = service_block(made, "backup")
    cases.check("backup keeps its bind mount of the host's backup folder",
                any("${LEVERAGE_BACKUP_DIR" in line and ":/backups" in line for line in backup), backup)

    # Review: the backup runs as the owner role and never as the login
    # role, so it is given neither that role's URL nor its password, which
    # .env (env_file) would otherwise give every service of the image.
    cases.check("backup overrides the login role's URL and password with nothing",
                '      API_DATABASE_URL: ""' in backup and '      LEVERAGE_API_DB_PASSWORD: ""' in backup, backup)

    no_api = original.replace("\n  api:\n", "\n  web:\n", 1)
    code, messages, output = run(no_api)
    cases.check("a compose file without an api service fails and names it",
                code != 0 and output is None and '"api"' in messages, messages)

    preset = original.replace("\n  sweep:\n", "\n  sweep:\n    pull_policy: always\n", 1)
    code, messages, output = run(preset)
    cases.check("a service that already sets pull_policy fails and names it",
                code != 0 and output is None and '"sweep"' in messages and "pull_policy" in messages, messages)

    no_services = original.replace("\nservices:\n", "\nservice:\n", 1)
    code, messages, output = run(no_services)
    cases.check("a compose file without services fails",
                code != 0 and output is None and "services" in messages, messages)

    code, messages, public = run(original, "--public-release")
    cases.check("public services can read the release status and only the backup service can access archives",
                code == 0 and public.count("./release-status:/run/leverage-release:ro") == 3
                and public.count("${LEVERAGE_BACKUP_DIR:-./backups}:/backups") == 1
                and "release-status" not in made, messages)

    without = "".join(line for line in original.splitlines(keepends=True) if line.strip() != HOSTING)
    with_line = without.replace("  DB_POOL: ${DB_POOL:-32}\n", "  DB_POOL: ${DB_POOL:-32}\n  " + HOSTING + "\n", 1)
    for label, text in (("without", without), ("with", with_line)):
        code, messages, output = run(text)
        cases.check(f"a compose file {label} the hosting keys line gives exactly one in the shared environment",
                    code == 0 and output is not None and anchor_block(output).count(HOSTING) == 1
                    and sum(line.strip().startswith("LEVERAGE_HOSTING_KEYS:") for line in output.splitlines()) == 1, messages)
    other = with_line.replace(HOSTING, "LEVERAGE_HOSTING_KEYS: made-up", 1)
    code, messages, output = run(other)
    cases.check("a hosting keys line that is not the pass-through fails and says so",
                code != 0 and output is None and "LEVERAGE_HOSTING_KEYS" in messages, messages)

    code, messages, _ = run(original, "--unknown")
    cases.check("an unknown argument fails", code != 0, messages)

    print(f"{cases.count - len(cases.failures)}/{cases.count} cases passed")
    return 1 if cases.failures else 0


if __name__ == "__main__":
    sys.exit(main())
