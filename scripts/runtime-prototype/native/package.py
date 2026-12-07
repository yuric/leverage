#!/usr/bin/env python3
"""Add the signed native workspace and the live-app image tools to an assembled Leverage.app.

scripts/build_app.sh runs this for a public release, before it signs the
app itself: Ruby, the production Rails bundle of this checkout and
PostgreSQL go into Contents/Helpers/Leverage Native Workspace.app, signed
with the hardened runtime; the pinned signed image builder and crane come
from the image tools build named in helper-input.json."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import struct
import subprocess
import tempfile
import uuid

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
PG_VERSION = "17.12"
PG_SHA = "6a1a18964e54f9c20cf3527bcfae9685d7c81f6211d02c3c5768b1f623056de5"
KEY_SHA = "a639ce728eccd601558c0b72cfa58e9448e6476dba08d1a7b3c57d1d107ca124"
TEAM = "G5Y92AUZTW"
# PostgreSQL's own programs (PostgreSQL 17). The workspace may run only the
# ones the signed disk image ships, listed in postgres-tools.json.
PG_PROGRAMS = ("clusterdb", "createdb", "createuser", "dropdb", "dropuser", "ecpg", "initdb", "pg_amcheck",
               "pg_archivecleanup", "pg_basebackup", "pg_checksums", "pg_combinebackup", "pg_config",
               "pg_controldata", "pg_createsubscriber", "pg_ctl", "pg_dump", "pg_dumpall", "pg_isready",
               "pg_receivewal", "pg_recvlogical", "pg_resetwal", "pg_restore", "pg_rewind", "pg_test_fsync",
               "pg_test_timing", "pg_upgrade", "pg_verifybackup", "pg_waldump", "pg_walsummary", "pgbench",
               "postgres", "psql", "reindexdb", "vacuumdb")
# Any mention outside a comment counts: a quoted name, a %w[] list, a
# symbol, a shell string or a path.
PG_PROGRAM_NAMED = re.compile(r"(?<![\w-])(%s)(?![\w-])" % "|".join(PG_PROGRAMS))
PG_TOOLS = json.loads((HERE / "postgres-tools.json").read_text())["bundled"]
# What the native workspace runs: the API's library and commands, and the runtime.
PG_CALLERS = ("api/lib", "api/bin", "scripts/runtime-prototype/native/runtime.rb")


def postgres_programs_called(repo=REPO, callers=PG_CALLERS):
    """The PostgreSQL programs named as a string in the code, comments left out."""
    found = set()
    for caller in callers:
        root = repo / caller
        for path in [root] if root.is_file() else sorted(p for p in root.rglob("*") if p.is_file()):
            try:
                lines = path.read_text().splitlines()
            except UnicodeDecodeError:
                continue
            for line in lines:
                if not line.lstrip().startswith("#"):
                    found.update(PG_PROGRAM_NAMED.findall(line))
    return found


def missing_postgres_tools(pg_bin, tools=PG_TOOLS):
    """The listed programs the PostgreSQL bin folder lacks."""
    return sorted(tool for tool in tools if not (pg_bin / tool).is_file())


REQUIREMENT = f'anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "{TEAM}"'


def run(*args):
    return subprocess.check_output(list(map(str, args)), text=True)


def checksum(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def checked_copy(source, target, expected):
    shutil.copyfile(source, target)
    if checksum(target) != expected:
        raise ValueError(f"SHA-256 mismatch for {target.name}")


def plist(bundle, app_info, identifier, name, program):
    info = plistlib.loads((REPO / "mac/Packaging/Info.plist").read_bytes())
    info.update(CFBundleIdentifier=identifier, CFBundleName=name, CFBundleDisplayName=name,
                CFBundleExecutable=program, LeverageBuildID=app_info["LeverageBuildID"],
                CFBundleShortVersionString=app_info["CFBundleShortVersionString"],
                CFBundleVersion=app_info["CFBundleVersion"])
    info.pop("CFBundleIconFile", None)
    (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps(info))


# Compilers, cached archives, extension object files and debug symbols are
# build inputs. Notarization refuses the object files and the DWARF files in
# .dSYM bundles as unsigned code, and the runtime never loads them.
BUILD_INPUTS = shutil.ignore_patterns("*.o", "*.a", "*.dSYM", "*.gem", "mkmf.log", "gem_make.out")


def mach_o(tree):
    """Every regular Mach-O file under tree, with its file type (None for a universal file)."""
    for file in tree.rglob("*"):
        if file.is_file() and not file.is_symlink():
            with file.open("rb") as stream:
                header = stream.read(16)
            if header[:4] in (bytes.fromhex("cffaedfe"), bytes.fromhex("cefaedfe")):
                yield file, struct.unpack("<I", header[12:16])[0]
            elif header[:4] in (bytes.fromhex("cafebabe"), bytes.fromhex("cafebabf")):
                yield file, None


def unsigned_code(tree):
    """The Mach-O files under tree that runtime_code would leave unsigned."""
    for file, kind in mach_o(tree):
        if kind not in (None, 2, 6, 8):
            yield file


def runtime_code(tree):
    for file in tree.rglob("*"):
        if file.is_symlink():
            try:
                file.resolve(strict=True).relative_to(tree.resolve())
            except (ValueError, FileNotFoundError) as error:
                raise ValueError(f"Invalid runtime link {file}") from error
    for file, kind in mach_o(tree):
        if kind in (None, 2, 6, 8):
            yield file


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("app", "ruby", "gems", "notices", "pg", "image_tools", "receipt_keys"):
        parser.add_argument("--" + name.replace("_", "-"), type=Path, required=True)
    parser.add_argument("--signing-identity", required=True)
    args = parser.parse_args()
    app = args.app.resolve()
    signing = ["codesign", "--force", "--options", "runtime", "--timestamp", "--sign", args.signing_identity]
    if os.environ.get("LEVERAGE_SIGNING_KEYCHAIN"):
        signing += ["--keychain", os.environ["LEVERAGE_SIGNING_KEYCHAIN"]]
    sign = lambda path: run(*signing, path)
    app_info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    build = app_info["LeverageBuildID"]
    if str(uuid.UUID(build)) != build:
        raise ValueError("The app has no release build ID")

    # The live-app image builder and registry client, from the pinned signed build.
    tools = args.image_tools
    run("codesign", "--verify", "--strict", "--deep", "-R=" + REQUIREMENT, tools)
    helper = json.loads((HERE / "helper-input.json").read_text())
    if plistlib.loads((tools / "Contents/Info.plist").read_bytes()).get("LeverageBuildID") != helper["build_id"]:
        raise ValueError("Unexpected image tools build")
    run("ditto", tools / "Contents/MacOS/crane", app / "Contents/MacOS/crane")
    run("ditto", tools / "Contents/Helpers/Leverage Image Builder.app",
        app / "Contents/Helpers/Leverage Image Builder.app")
    shutil.copy2(tools / "Contents/Resources/crane-LICENSE", app / "Contents/Resources/crane-LICENSE")
    for relative, expected in helper["sha256"].items():
        if checksum(app / "Contents" / relative) != expected:
            raise ValueError(f"Unexpected signed release component: {relative}")
    if run(app / "Contents/MacOS/crane", "version").strip() != helper["crane_version"]:
        raise ValueError("Unexpected crane version")

    # The workspace: Ruby, the production Rails bundle and PostgreSQL.
    child = app / "Contents/Helpers/Leverage Native Workspace.app"
    res = child / "Contents/Resources"
    for folder in ("Contents/MacOS", "Contents/Resources"):
        (child / folder).mkdir(parents=True)
    plist(child, app_info, app_info["CFBundleIdentifier"] + ".native-workspace", "Leverage Native Workspace",
          "NativeWorkspace")
    notices = res / "Notices"
    notices.mkdir()
    for name in ("Ruby-COPYING", "Ruby-BSDL", "Ruby-LEGAL", "OpenSSL-LICENSE.txt", "LibYAML-License"):
        shutil.copy2(args.notices / name, notices / name)
    for name, sha in (("krb5-NOTICE", "d37fcb886de2ad1c602f61c99c6893bcbd9a1949f54d9a6bb40d191204eb605e"),
                      ("postgresql18-COPYRIGHT", "3d6af92ff8a4c2cdf69afb1cf44edea727922f5cd0cf8b5f72b11cdecac8fdfd")):
        checked_copy(args.notices / name, notices / name, sha)
    # Preserve installed gem metadata, notices and runtime extensions.
    shutil.copytree(args.ruby, res / "ruby", symlinks=True, ignore=BUILD_INPUTS)
    shutil.copytree(args.gems, res / "gems", symlinks=True, ignore=BUILD_INPUTS)
    api = res / "api"
    api.mkdir()
    for name in ("app", "bin", "config", "contract", "db", "lib", "public", "Gemfile", "Gemfile.lock", "Rakefile", "config.ru", ".ruby-version"):
        src = REPO / "api" / name
        if src.is_dir():
            shutil.copytree(src, api / name)
        elif src.is_file():
            shutil.copy2(src, api / name)
        elif name != "public":
            raise FileNotFoundError(src)
    with tempfile.TemporaryDirectory() as home:
        bundle = {"HOME": home, "PATH": "/usr/bin:/bin", "BUNDLE_GEMFILE": str(api / "Gemfile"),
                  "BUNDLE_PATH": str(args.gems.resolve()), "BUNDLE_FROZEN": "true",
                  "BUNDLE_WITHOUT": "development:test", "BUNDLE_DISABLE_SHARED_GEMS": "true"}
        inventory = subprocess.check_output([args.ruby / "bin/ruby", HERE / "gem-notices.rb", notices / "Ruby-LEGAL"],
                                            env=bundle, text=True)
        # The Bundler and the libraries compiled into gems that the SBOM lists.
        print(subprocess.check_output([args.ruby / "bin/ruby", HERE / "gem-libraries.rb", HERE / "gem-libraries.json"],
                                      env=bundle, text=True), end="", flush=True)
    (notices / "production-gems.json").write_text(inventory)
    config = api / "config/native-release"
    config.mkdir()
    (config / "leverage-owner-auth").write_text("hosted\n")
    (config / "leverage-release-build").write_text(build + "\n")
    checked_copy(args.receipt_keys, config / "receipt-keys.json", KEY_SHA)
    with tempfile.TemporaryDirectory() as tmp:
        copy = Path(tmp) / "postgres.dmg"
        checked_copy(args.pg, copy, PG_SHA)
        mount = Path(tmp) / "mount"
        mount.mkdir()
        run("hdiutil", "attach", "-readonly", "-nobrowse", "-quiet", "-mountpoint", mount, copy)
        try:
            run("ditto", mount / "Leverage PostgreSQL", res / "postgres")
        finally:
            run("hdiutil", "detach", mount)
    if run(res / "postgres/bin/postgres", "--version").strip() != f"postgres (PostgreSQL) {PG_VERSION}":
        raise ValueError("Unexpected PostgreSQL version")
    if missing := missing_postgres_tools(res / "postgres/bin"):
        raise ValueError(f"The PostgreSQL image lacks {', '.join(missing)}")
    if unlisted := sorted(postgres_programs_called() - set(PG_TOOLS)):
        raise ValueError(f"The workspace runs PostgreSQL programs it does not ship: {', '.join(unlisted)}")
    shutil.copy2(HERE / "runtime.rb", res / "runtime.rb")
    run("xcrun", "clang", "-target", "arm64-apple-macos14.0", "-O2", "-Wall", "-Werror", HERE / "launcher.c",
        "-o", child / "Contents/MacOS/NativeWorkspace")
    # PostgreSQL comes signed without a secure timestamp, which notarization
    # requires; it is checked and re-signed with the rest of the runtime.
    for directory in ("ruby", "gems", "postgres"):
        for binary in runtime_code(res / directory):
            meta = run("xcrun", "vtool", "-arch", "arm64", "-show-build", binary)
            floor = re.search(r"\bminos (\S+)", meta)
            if not floor or tuple(map(int, floor[1].split("."))) > (14, 0):
                raise ValueError(f"Unsupported macOS target in {binary}")
            deps = [l.strip().split(" (compatibility")[0] for l in run("otool", "-arch", "arm64", "-L", binary).splitlines()[1:]]
            if not all(x.startswith(("@", "/usr/lib/", "/System/Library/")) for x in deps):
                raise ValueError(f"External library in {binary}")
            sign(binary)
    for p in child.rglob("*"):
        if not p.is_symlink():
            p.chmod(0o755 if p.is_dir() or p.stat().st_mode & 0o100 else 0o644)
    stray = sorted(str(p.relative_to(child)) for p in unsigned_code(child))
    if stray:
        raise ValueError("Unsigned Mach-O files in the native workspace: " + ", ".join(stray[:10]))
    sign(child)
    run("codesign", "--verify", "--strict", "--deep", child)
    # Notarization refuses code without the hardened runtime or a secure timestamp.
    for binary in [*runtime_code(child), app / "Contents/MacOS/crane",
                   app / "Contents/Helpers/Leverage Image Builder.app/Contents/MacOS/ImageBuilder"]:
        details = subprocess.run(["codesign", "-dvvv", binary], capture_output=True, text=True).stderr
        if not re.search(r"^Timestamp=", details, re.MULTILINE) or "(runtime)" not in details:
            raise ValueError(f"{binary} lacks the hardened runtime or a secure timestamp")
    print(f"{child}: build {build}", flush=True)


if __name__ == "__main__":
    main()
