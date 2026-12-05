"""Both Developer ID packagers must refuse untrusted inputs under Apple's bash."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

WORKER = Path(__file__).resolve().parent


class PackageInputTests(unittest.TestCase):
    def test_rejects_bad_team_base_and_buildkit_before_building(self):
        packagers = [
            (WORKER / "package.sh", "a925dfb3c048094b6777b33ab0791d207b6e012adbdd102aa77a668094a95d01"),
            (WORKER.parent / "package.sh", "3dc8370d923978d4b610fa7964d1b36ba040eefb43198809ca5bc8ac51777b18"),
        ]
        for packager, base_digest in packagers:
            for check in ["team", "base", "BuildKit"]:
                with self.subTest(packager=packager, check=check), tempfile.TemporaryDirectory() as directory:
                    root = Path(directory)
                    base, buildkit = root / "base", root / "buildkit"
                    base.write_bytes(b"test base\n")
                    buildkit.write_bytes(b"wrong archive\n")
                    # Simulate a verified base only for the second archive test.
                    # All actual wrong bytes go through the system checksum utility.
                    shasum = root / "shasum"
                    shasum.write_text(f"""#!/bin/sh
read -r line
if [ "$line" = 'test base' ] && [ "$CHECK" = BuildKit ]; then
  echo '{base_digest}  -'
else
  printf '%s\\n' "$line" | /usr/bin/shasum "$@"
fi
""")
                    shasum.chmod(0o755)
                    # Never invoke a real build/signing tool in a negative test.
                    for program in ["swift", "xcrun", "python3", "codesign"]:
                        barrier = root / program
                        barrier.write_text('#!/bin/sh\necho "unexpected build step" >&2\nexit 77\n')
                        barrier.chmod(0o755)
                    args = ["/bin/bash", packager, base, buildkit]
                    if packager.parent == WORKER:
                        args.append(root)
                    args.append(root / "output")
                    env = dict(os.environ, PATH=str(root) + ":/usr/bin:/bin", CHECK=check,
                               LEVERAGE_SIGNING_IDENTITY="unused", LEVERAGE_SIGNING_TEAM="0123456789" if check != "team" else "bad")
                    run = subprocess.run(args, env=env, capture_output=True, text=True)
                    self.assertNotEqual(run.returncode, 0)
                    self.assertIn(check, run.stderr)
                    self.assertNotIn("unexpected build step", run.stderr)
                    self.assertFalse((root / "output").exists())


if __name__ == "__main__":
    unittest.main()
