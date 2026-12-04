import os
from pathlib import Path
import subprocess
import tempfile
import unittest

script = Path(__file__).resolve().parents[1] / "clear-stopped-services.sh"
fake_ctr = """#!/bin/bash
set -eu
test "$1 $2" = '-n workspace'
shift 2
case "$*" in
  'tasks list -q') cat "$CASE/tasks"; test ! -e "$CASE/unavailable" ;;
  'containers list -q') echo api ;;
  'snapshots list') cat "$CASE/snapshots" ;;
  'containers rm '*|'snapshots rm '*) echo "$*" >> "$CASE/removed" ;;
  *) exit 2 ;;
esac
"""


class StoppedServicesTests(unittest.TestCase):
    def run_cleanup(self, tasks="", snapshots="", unavailable=False):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            ctr = folder / "ctr"
            ctr.write_text(fake_ctr)
            ctr.chmod(0o755)
            (folder / "tasks").write_text(tasks)
            (folder / "snapshots").write_text(snapshots)
            if unavailable:
                (folder / "unavailable").touch()
            removed = folder / "removed"
            removed.touch()
            env = dict(os.environ, PATH=f"{folder}:/usr/bin:/bin", CASE=tmp)
            result = subprocess.run(["/bin/bash", script], env=env, capture_output=True)
            return result.returncode, removed.read_text().splitlines()

    def test_releases_only_the_services_abandoned_writable_layers(self):
        rows = "KEY PARENT KIND\nsweep sha256:base Active\nother sha256:base Active\nsha256:base Committed\n"
        self.assertEqual(self.run_cleanup(snapshots=rows), (0, ["containers rm api", "snapshots rm sweep"]))

    def test_occupied_or_unreadable_namespace_fails_before_cleanup(self):
        for args in [{"tasks": "db\n"}, {"unavailable": True}]:
            with self.subTest(args=args):
                status, removed = self.run_cleanup(**args)
                self.assertNotEqual(status, 0)
                self.assertEqual(removed, [])

    def test_refuses_a_service_named_committed_image_layer(self):
        status, removed = self.run_cleanup(snapshots="sweep sha256:base Committed\n")
        self.assertNotEqual(status, 0)
        self.assertNotIn("snapshots rm sweep", removed)


if __name__ == "__main__":
    unittest.main()
