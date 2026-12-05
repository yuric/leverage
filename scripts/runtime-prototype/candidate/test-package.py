"""Check the Mac packagers' refusal paths without building images or signing."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
RECEIPT_KEYS = ROOT / "candidate/receipt-keys.py"
PACKAGES = [ROOT / "candidate/package.sh", ROOT / "signed/package.sh",
            ROOT / "hosted/stage-app.sh", ROOT / "hosted/disk-image.sh", ROOT / "hosted/check-app.sh"]


class PackageRefusals(unittest.TestCase):
    def test_wrong_input_cannot_reach_the_image_build(self):
        expected = {
            "base": "a55c14fe15b399f6828cd0ecabee1fb0d60b9cc874a727e248723d21a4524ed2",
            "postgres": "a2a2ec8c8e0742ec6329023dc4640923b0515a4cd2540866ac9c169a724e915b",
            "crane": "2231fc8df8806d20d680ff1225db44e095a55dd6ac1ae8eced4faf4b278b78fb",
        }
        for bad in expected:
            with self.subTest(bad=bad), tempfile.TemporaryDirectory() as directory:
                folder = Path(directory)
                for key in expected:
                    (folder / key).write_text("wrong" if key == bad else key)
                # Stand in for hashing three large valid inputs. Unknown bytes
                # always produce a mismatching digest. No build tools are needed.
                checksum = folder / "shasum"
                cases = "".join(f'{key}) echo {value} ;;\n' for key, value in expected.items())
                checksum.write_text('#!/bin/bash\ncase "$(cat)" in\n' + cases + '*) echo unrecognized ;;\nesac\n')
                checksum.chmod(0o755)
                env = dict(os.environ, PATH=f"{folder}:/usr/bin:/bin", LEVERAGE_SIGNING_IDENTITY="test")
                result = subprocess.run(["/bin/bash", str(PACKAGES[0]), str(folder / "base"),
                                         str(folder / "postgres"), str(folder / "packages"), str(folder / "out"),
                                         str(folder / "builder"), str(folder / "crane")],
                                        env=env, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("SHA-256 mismatch", result.stderr)
                self.assertIn(bad, result.stderr.lower())

    def run_candidate(self, folder, *, keys=None, bundled_tools=True):
        """Run the candidate packager with inputs whose hashes all match."""
        expected = {
            "base": "a55c14fe15b399f6828cd0ecabee1fb0d60b9cc874a727e248723d21a4524ed2",
            "postgres": "a2a2ec8c8e0742ec6329023dc4640923b0515a4cd2540866ac9c169a724e915b",
            "crane": "2231fc8df8806d20d680ff1225db44e095a55dd6ac1ae8eced4faf4b278b78fb",
        }
        for key in expected:
            (folder / key).write_text(key)
        cases = "".join(f'{key}) echo {value} ;;\n' for key, value in expected.items())
        # The Debian package check is the first step after the receipt keys:
        # stop there, before any image build, Swift build or signing.
        checksum = folder / "shasum"
        checksum.write_text('#!/bin/bash\nif [[ " $* " == *" --check "* ]]; then\n'
                            '  touch "$(dirname "$0")/reached-build"\n  exit 97\nfi\n'
                            'case "$(cat)" in\n' + cases + '*) echo unrecognized ;;\nesac\n')
        checksum.chmod(0o755)
        (folder / "packages").mkdir()
        listed = (ROOT / "signed/debian-packages.sha256").read_text().split()
        for filename in listed[1::2]:
            (folder / "packages" / filename).touch()
        env = dict(os.environ, PATH=f"{folder}:/usr/bin:/bin", LEVERAGE_SIGNING_IDENTITY="test")
        env.pop("LEVERAGE_HOSTING_RECEIPT_KEYS_FILE", None)
        if keys is not None:
            env["LEVERAGE_HOSTING_RECEIPT_KEYS_FILE"] = str(keys)
        tools = [str(folder / "builder"), str(folder / "crane")] if bundled_tools else []
        return subprocess.run(["/bin/bash", str(PACKAGES[0]), str(folder / "base"), str(folder / "postgres"),
                               str(folder / "packages"), str(folder / "out"), *tools],
                              env=env, capture_output=True, text=True)

    def test_bundled_image_tools_require_verified_receipt_keys(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            result = self.run_candidate(folder)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("LEVERAGE_HOSTING_RECEIPT_KEYS_FILE", result.stderr)
            self.assertFalse((folder / "reached-build").exists())
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            keys = folder / "keys.json"
            keys.write_text(json.dumps({"hosting-p256-1": public_pem(folder, "secp384r1")}))
            result = self.run_candidate(folder, keys=keys)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("not an uncompressed P-256 public key", result.stderr)
            self.assertFalse((folder / "out/media/receipt-keys.json").exists())
            self.assertFalse((folder / "reached-build").exists())
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            keys = folder / "keys.json"
            pem = public_pem(folder)
            keys.write_text(json.dumps({"hosting-p256-1": pem}))
            result = self.run_candidate(folder, keys=keys)
            self.assertTrue((folder / "reached-build").exists(), result.stderr)
            packaged = json.loads((folder / "out/media/receipt-keys.json").read_text())
            self.assertEqual(packaged, {"hosting-p256-1": pem})
            self.assertIn("receipt key hosting-p256-1 sha256:", result.stdout)

    def test_receipt_keys_need_the_bundled_image_tools(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            keys = folder / "keys.json"
            keys.write_text(json.dumps({"hosting-p256-1": public_pem(folder)}))
            result = self.run_candidate(folder, keys=keys, bundled_tools=False)
            self.assertEqual(result.returncode, 2)
            self.assertIn("only with the bundled image builder", result.stderr)
            self.assertFalse((folder / "out").exists())

    def test_previous_workspace_packagers_reject_invalid_team_and_api_reference(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            app = root / "test.app"
            app.mkdir()
            fixture = root / "fixture"
            fixture.touch()
            out = root / "output.dmg"
            env = dict(os.environ, LEVERAGE_SIGNING_IDENTITY="test", LEVERAGE_SIGNING_TEAM="wrong")
            for script, args in [("stage-app.sh", [app, out]), ("disk-image.sh", [app, out]),
                                 ("check-app.sh", [app, fixture, fixture, out])]:
                with self.subTest(script=script):
                    result = subprocess.run(["/bin/bash", ROOT / "hosted" / script, *args],
                                            env=env, capture_output=True, text=True)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("Invalid Developer ID signing team", result.stderr)
                    self.assertFalse(out.exists())
            result = subprocess.run(["/bin/bash", ROOT / "signed/package.sh", fixture, fixture,
                                     fixture, "different-image", root, out], env=env, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Invalid API image reference", result.stderr)
            self.assertFalse(out.exists())

    def test_quoted_shell_conditions_have_explicit_failures(self):
        # Apple's /bin/bash 3.2 exits zero for 'set -e; [[ 0 == 1 ]]; echo ok'.
        # An unmatched standalone condition cannot enforce a packaging guard.
        for path in PACKAGES:
            for line in path.read_text().splitlines():
                if line.lstrip().startswith("[[") and line.rstrip().endswith("]]"):
                    self.fail(f"{path.name} relies on errexit for {line.strip()}")


def public_pem(folder, curve="prime256v1"):
    """A fresh public key, generated for the test and never stored."""
    private = subprocess.run(["openssl", "ecparam", "-name", curve, "-genkey", "-noout"],
                             check=True, capture_output=True).stdout
    public = subprocess.run(["openssl", "ec", "-pubout"], input=private,
                            check=True, capture_output=True).stdout
    return public.decode()


def private_pem():
    return subprocess.run(["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout"],
                          check=True, capture_output=True).stdout.decode()


class ReceiptKeys(unittest.TestCase):
    """Only the hosting service's current and next public keys are packaged."""

    def check(self, keys):
        with tempfile.TemporaryDirectory() as directory:
            source, output = Path(directory) / "keys.json", Path(directory) / "receipt-keys.json"
            source.write_text(keys if isinstance(keys, str) else json.dumps(keys))
            result = subprocess.run(["python3", "-I", str(RECEIPT_KEYS), str(source), str(output)],
                                    capture_output=True, text=True)
            return result, (output.read_text() if output.exists() else None)

    def test_current_and_next_public_keys_are_accepted(self):
        with tempfile.TemporaryDirectory() as directory:
            current, following = public_pem(Path(directory)), public_pem(Path(directory))
        for keys in [{"hosting-p256-1": current}, {"hosting-p256-2": following, "hosting-p256-1": current}]:
            with self.subTest(count=len(keys)):
                result, written = self.check(keys)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(written), keys)
                self.assertEqual(written.count("\n"), 1)
                self.assertEqual(result.stdout.count("receipt key hosting-p256-"), len(keys))

    def test_anything_but_the_public_key_set_is_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            pem, other, third = public_pem(folder), public_pem(folder), public_pem(folder)
            p384 = public_pem(folder, "secp384r1")
        body = pem.strip().split("\n")
        flipped = body[1][:-1] + ("A" if body[1][-1] != "A" else "B")
        cases = {
            "empty object": {},
            "not an object": json.dumps([pem]),
            "three keys": {"hosting-p256-1": pem, "hosting-p256-2": other, "hosting-p256-3": third},
            "other key ID": {"hosting-1": pem},
            "duplicate key ID": '{"hosting-p256-1": %s, "hosting-p256-1": %s}' % (json.dumps(pem), json.dumps(other)),
            "same key twice": {"hosting-p256-1": pem, "hosting-p256-2": pem},
            "private key": {"hosting-p256-1": private_pem()},
            "private key beside it": {"hosting-p256-1": pem + private_pem()},
            "two public keys in one": {"hosting-p256-1": pem + other},
            "text before": {"hosting-p256-1": "note\n" + pem},
            "extra field": {"hosting-p256-1": {"pem": pem}},
            "P-384": {"hosting-p256-1": p384},
            "point off the curve": {"hosting-p256-1": "\n".join([body[0], flipped, *body[2:]]) + "\n"},
            "not JSON": "hosting-p256-1=" + pem,
            "NaN": '{"hosting-p256-1": NaN}',
        }
        for name, keys in cases.items():
            with self.subTest(name):
                result, written = self.check(keys)
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn("hosting receipt keys", result.stderr)
                self.assertIsNone(written)


if __name__ == "__main__":
    unittest.main()
