#!/usr/bin/env python3
"""Exercise Sparkle 2.9.5 signing with a disposable key and temporary test app."""

import argparse
import base64
import importlib.util
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]
APPCAST_SCRIPT = ROOT / "scripts/sparkle_appcast.py"


def checked(args, **kwargs):
    return subprocess.run(args, check=True, capture_output=True, **kwargs)


def import_appcast():
    spec = importlib.util.spec_from_file_location("sparkle_appcast", APPCAST_SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def write_tool_wrapper(path, actual, seed_file):
    path.write_text(f"""#!/usr/bin/env python3
import subprocess
import sys
from pathlib import Path

actual = Path({str(actual)!r})
seed_file = Path({str(seed_file)!r})
arguments = sys.argv[1:]
while "--account" in arguments:
    index = arguments.index("--account")
    del arguments[index:index + 2]
arguments.extend(["--ed-key-file", "-"])
result = subprocess.run([str(actual), *arguments], input=seed_file.read_text(),
                        text=True, capture_output=True)
sys.exit(result.returncode)
""", encoding="utf-8")
    path.chmod(0o700)


def temporary_public_key(seed, folder):
    source = folder / "derive-public-key.swift"
    source.write_text("""import CryptoKit
import Foundation

let seed = FileHandle.standardInput.readDataToEndOfFile()
let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
print(key.publicKey.rawRepresentation.base64EncodedString())
""", encoding="utf-8")
    result = checked(["swift", str(source)], input=seed)
    public = result.stdout.decode("utf-8").strip()
    if len(base64.b64decode(public, validate=True)) != 32:
        raise AssertionError("Disposable Sparkle public key is not 32 bytes")
    return public


def make_test_dmg(folder, public_key, appcast):
    app = folder / "Leverage.app"
    contents = app / "Contents"
    macos = contents / "MacOS"
    macos.mkdir(parents=True)
    source = folder / "main.c"
    source.write_text("int main(void) { return 0; }\n", encoding="utf-8")
    checked(["/usr/bin/clang", "-arch", "arm64", "-o", str(macos / "LeverageApp"), str(source)])
    info = {
        "CFBundleIdentifier": "local.leverage.app",
        "CFBundleExecutable": "LeverageApp",
        "CFBundlePackageType": "APPL",
        "CFBundleVersion": "123",
        "CFBundleShortVersionString": "0.1.0",
        "LSMinimumSystemVersion": "14.0",
        "SUPublicEDKey": public_key,
    }
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    checked(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", str(app)])
    dmg = folder / appcast.DMG
    checked(["/usr/bin/hdiutil", "create", "-quiet", "-srcfolder", str(app), "-volname", "Disposable",
             "-fs", "HFS+", "-format", "UDZO", str(dmg)])
    return dmg


def require_tool(path):
    if not path.is_file() or not os.access(path, os.X_OK):
        raise SystemExit(f"Missing executable Sparkle tool: {path}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sparkle-bin", required=True, type=Path,
                        help="bin directory from the pinned Sparkle 2.9.5 package build")
    args = parser.parse_args()
    sparkle_bin = args.sparkle_bin.resolve()
    tools = {name: sparkle_bin / name for name in ("generate_appcast", "sign_update")}
    for path in tools.values():
        require_tool(path)

    appcast = import_appcast()
    with tempfile.TemporaryDirectory(prefix="leverage-sparkle-signing-") as temporary:
        folder = Path(temporary)
        seed = os.urandom(32)
        seed_file = folder / "ed25519-seed"
        seed_file.write_text(base64.b64encode(seed).decode("ascii"), encoding="ascii")
        seed_file.chmod(0o600)
        public_key = temporary_public_key(seed, folder)

        wrappers = folder / "sparkle-bin"
        wrappers.mkdir()
        for name in ("generate_appcast", "sign_update"):
            write_tool_wrapper(wrappers / name, tools[name], seed_file)
        test_tools = {
            "generate_appcast": wrappers / "generate_appcast",
            "sign_update": wrappers / "sign_update",
        }

        dmg = make_test_dmg(folder, public_key, appcast)
        feed = folder / appcast.APPCAST
        checksum = appcast.create_feed(dmg, feed, tag="v0.1.0-beta.2", version="0.1.0", revision=123,
                                       tools=test_tools)
        signature = appcast.validate_appcast(
            feed, tag="v0.1.0-beta.2", version="0.1.0", revision=123,
            enclosure_url=f"https://github.com/{appcast.REPO}/releases/download/v0.1.0-beta.2/{appcast.DMG}",
            artifact_length=dmg.stat().st_size)
        if not signature or len(checksum) != 64:
            raise AssertionError("Generated appcast did not contain a signed update")

        # Keep the length unchanged so only the update archive's signature detects this edit.
        original = dmg.read_bytes()
        dmg.write_bytes(bytes((original[0] ^ 1,)) + original[1:])
        try:
            appcast.verify_feed(feed, dmg, tag="v0.1.0-beta.2", version="0.1.0", revision=123,
                                tools=test_tools)
        except subprocess.CalledProcessError:
            pass
        else:
            raise AssertionError("Sparkle accepted a same-length modified DMG")

        # This calls Sparkle's own XML parser and appcast signature validator, not ElementTree.
        changed_feed = feed.read_bytes().replace(b"<title>0.1.0</title>", b"<title>0.1.1</title>", 1)
        if changed_feed == feed.read_bytes():
            raise AssertionError("Could not find the appcast title to mutate")
        feed.write_bytes(changed_feed)
        verify_xml = subprocess.run([str(test_tools["sign_update"]), "--verify", "--account",
                                     appcast.ACCOUNT, str(feed)], capture_output=True, text=True)
        if verify_xml.returncode == 0:
            raise AssertionError("Sparkle accepted a modified signed appcast")

    print("Sparkle 2.9.5 signed and verified the disposable per-tag appcast and DMG.")
    print("The generated item used the source revision, display version, per-tag URL, and exact byte length.")
    print("Sparkle rejected same-length DMG and signed XML mutations.")


if __name__ == "__main__":
    main()
