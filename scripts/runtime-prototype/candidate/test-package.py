"""Check the Mac packagers' refusal paths without building images or signing."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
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


if __name__ == "__main__":
    unittest.main()
