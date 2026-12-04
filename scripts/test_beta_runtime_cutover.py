"""Exercise the installed beta's file fence and durable restart boundaries."""
import fcntl
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("cutover", Path(__file__).with_name("beta_runtime_cutover.py"))
cutover = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cutover)


class Source:
    def __init__(self):
        self.identity = {"engine": "original-engine", "volume": "original-volume"}
        self.writers = True
        self.db = True
        self.count = 18

    def identify(self):
        return self.identity.copy()

    def freeze(self, archive):
        self.writers = False
        archive.write_bytes(f"archive {self.count}".encode())
        return [{"id": "workspace", "count": self.count, "last": self.count}]

    def retire(self):
        if self.writers:
            raise RuntimeError("unexpected writers")
        self.db = False

    def check_retired(self):
        if self.db or self.writers:
            raise RuntimeError("source is occupied")


class CutoverTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.support = Path(temporary.name).resolve()
        self.server = self.support / "server"
        self.server.mkdir()
        self.env = self.server / ".env"
        self.env.write_text("POSTGRES_PASSWORD=fixture\n")
        self.env.chmod(0o600)
        self.source = Source()

    def operate(self, action, staged_sha256=None):
        return cutover.operate(self.support, "fixture", action, self.source, staged_sha256)

    def test_interrupted_first_checkpoint_retries_without_adopting_an_unknown_folder(self):
        work = self.support / "runtime-cutover"
        work.mkdir(mode=0o700)
        (work / "state.partial").write_bytes(b"incomplete")
        other = work / "unrecognized"
        other.touch()
        with self.assertRaisesRegex(RuntimeError, "Unrecognized"):
            self.operate("prepare")
        other.unlink()
        self.assertEqual(self.operate("prepare")["phase"], "fenced")

    def test_unknown_checkpoint_cannot_return_write_access_to_retired_beta(self):
        state = self.operate("prepare")
        state["phase"] = "unknown"
        (self.support / "runtime-cutover/state.json").write_text(json.dumps(state))
        with self.assertRaisesRegex(RuntimeError, "Unknown"):
            self.operate("cancel")
        self.assertTrue(self.env.is_dir())

    def test_database_network_with_another_client_cannot_freeze(self):
        beta = cutover.InstalledBeta(self.support, "fixture")
        labels = {"com.docker.compose.project.working_dir": str(self.server),
                  "com.docker.compose.project.config_files": str(self.server / "compose.yaml"),
                  "com.docker.compose.service": "db", "com.docker.compose.oneoff": "False"}
        mounts = [{"Name": "fixture_db-data", "Destination": "/var/lib/postgresql/data"}]

        def docker(*args):
            if args[0] == "ps":
                return "db-id"
            if args[0] == "inspect":
                return "\t".join(["db-id", json.dumps(labels), json.dumps(mounts)])
            if args[:2] == ("container", "inspect"):
                return "{}\t" + json.dumps({"fixture_default": {"NetworkID": "network-id"}})
            if args[:2] == ("network", "inspect"):
                self.assertEqual(args[-1], "fixture_default", "a stopped db has no NetworkID after a crash")
                return json.dumps({"db-id": {}, "other-project": {}})
            self.fail(f"Unexpected Docker mutation {args[0]}")

        with patch.object(beta, "command", side_effect=docker):
            with self.assertRaisesRegex(RuntimeError, "network"):
                beta.containers()

    def test_beta_app_lock_or_unreachable_engine_preserves_live_source(self):
        with (self.support / "app.lock").open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            with self.assertRaisesRegex(RuntimeError, "Quit Leverage"):
                self.operate("prepare")
        with patch.object(self.source, "identify", side_effect=RuntimeError("Docker is offline")):
            with self.assertRaisesRegex(RuntimeError, "offline"):
                self.operate("prepare")
        self.assertTrue(self.source.writers)
        self.assertTrue(self.env.is_file())
        self.assertFalse((self.support / "runtime-cutover" / "state.json").exists())

    def test_crash_with_unfenced_source_requires_a_new_snapshot(self):
        with patch.object(cutover, "park_environment", side_effect=OSError("disk full")):
            with self.assertRaisesRegex(OSError, "disk full"):
                self.operate("prepare")
        self.assertTrue(self.env.is_file())
        self.source.count += 1  # The old beta was reopened after that process exited.
        result = self.operate("prepare")
        self.assertEqual(result["workspaces"][0]["last"], 19)
        self.assertTrue(self.env.is_dir())
        self.assertFalse(self.source.db)
        self.assertEqual(result["phase"], "fenced")

    def test_retry_after_environment_move_and_cancel_before_handoff(self):
        with patch.object(self.source, "retire", side_effect=RuntimeError("Docker stopped")):
            with self.assertRaisesRegex(RuntimeError, "Docker stopped"):
                self.operate("prepare")
        self.assertTrue(self.env.is_dir())
        with patch.object(self.source, "freeze", side_effect=AssertionError("duplicate export")):
            self.assertEqual(self.operate("prepare")["phase"], "fenced")
        self.assertEqual(self.operate("cancel")["phase"], "cancelled")
        self.assertEqual(self.env.read_text(), "POSTGRES_PASSWORD=fixture\n")
        self.assertEqual(self.operate("cancel")["phase"], "cancelled")

    def test_handoff_rechecks_original_engine_archive_and_exclusivity(self):
        result = self.operate("prepare")
        self.source.identity["engine"] = "another-engine"
        with self.assertRaisesRegex(RuntimeError, "identity"):
            self.operate("handoff", result["sha256"])
        self.source.identity["engine"] = "original-engine"
        self.source.writers = True
        with self.assertRaisesRegex(RuntimeError, "occupied"):
            self.operate("handoff", result["sha256"])
        self.source.writers = False
        dump = self.support / "runtime-cutover" / "source.dump"
        original = dump.read_bytes()
        dump.write_bytes(b"truncated")
        with self.assertRaisesRegex(RuntimeError, "archive"):
            self.operate("handoff", result["sha256"])
        dump.write_bytes(original)
        with self.assertRaisesRegex(RuntimeError, "staged archive"):
            self.operate("handoff", "0" * 64)
        with self.assertRaisesRegex(RuntimeError, "staged archive"):
            self.operate("handoff")
        self.assertEqual(self.operate("handoff", result["sha256"])["sha256"], result["sha256"])
        with self.assertRaisesRegex(RuntimeError, "reverse restore"):
            self.operate("cancel")
        self.assertTrue(self.env.is_dir())


if __name__ == "__main__":
    unittest.main()
