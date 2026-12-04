"""Exercise the installed beta's file fence and durable restart boundaries."""
import fcntl
import importlib.util
import json
import subprocess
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

    def preflight(self, schema):
        if schema != "e" * 64:
            raise RuntimeError("candidate schema differs")

    def freeze(self, archive):
        self.writers = False
        archive.write_bytes(f"archive {self.count}".encode())
        return [{"id": "workspace", "count": self.count, "last": self.count}]

    def retire(self, watermarks):
        if self.writers:
            raise RuntimeError("unexpected writers")
        if self.db and self.count != watermarks[0]["count"]:
            raise RuntimeError("source changed")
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

    def operate(self, action, receipt=None, schema="e" * 64):
        profile = {"version": 1, "schema": schema, "system_identifier": "12345",
                   "database": "candidate", "build": "development"}
        return cutover.operate(self.support, "fixture", action, self.source, receipt, profile)

    def receipt(self, result):
        path = self.support / "receipt.json"
        path.write_text(json.dumps({"sha256": result["sha256"], "generation": result["generation"],
                                    "system_identifier": "12345", "database": "candidate", "build": "development",
                                    "stage_id": "d" * 64, "version": 1, "schema": "e" * 64}))
        return path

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

    def test_wrong_project_and_changed_unparked_environment_do_not_trap_the_owner(self):
        with patch.object(self.source, "preflight", side_effect=RuntimeError("foreign project")):
            with self.assertRaisesRegex(RuntimeError, "foreign project"):
                self.operate("prepare")
        self.assertFalse((self.support / "runtime-cutover/state.json").exists())
        with patch.object(self.source, "freeze", side_effect=RuntimeError("Docker stopped")):
            with self.assertRaisesRegex(RuntimeError, "Docker stopped"):
                self.operate("prepare")
        self.env.write_text("POSTGRES_PASSWORD=new-beta-password\n")
        self.assertEqual(self.operate("cancel")["phase"], "cancelled")
        self.assertEqual(self.env.read_text(), "POSTGRES_PASSWORD=new-beta-password\n")
        self.assertEqual(self.operate("prepare")["phase"], "fenced")

    def test_schema_mismatch_cannot_stop_writers_or_poison_a_retry(self):
        with self.assertRaisesRegex(RuntimeError, "schema"):
            self.operate("prepare", schema="0" * 64)
        self.assertTrue(self.source.writers)
        self.assertTrue(self.env.is_file())
        self.assertFalse((self.support / "runtime-cutover/state.json").exists())

    def test_parked_database_that_changed_during_an_interruption_stays_recoverable(self):
        with patch.object(self.source, "retire", side_effect=RuntimeError("interrupted")):
            with self.assertRaisesRegex(RuntimeError, "interrupted"):
                self.operate("prepare")
        self.source.count += 1
        with self.assertRaisesRegex(RuntimeError, "source changed"):
            self.operate("prepare")
        self.assertEqual(self.operate("cancel")["phase"], "cancelled")
        self.assertTrue(self.env.is_file())

    def test_export_refuses_a_failed_dump_or_changed_watermark(self):
        beta = cutover.InstalledBeta(self.support, "fixture")
        for fault in ("dump", "watermark"):
            with self.subTest(fault=fault):
                def dump(_command, **options):
                    options["stdout"].write(b"partial-or-complete")
                    return subprocess.CompletedProcess([], int(fault == "dump"))

                path = self.support / "test.partial"
                with patch.object(beta, "containers", side_effect=lambda: {"db": "id"}), \
                     patch.object(beta, "watermarks", side_effect=[[18], [19]]), \
                     patch.object(beta, "command", return_value=""), patch("subprocess.run", side_effect=dump):
                    with self.assertRaisesRegex(RuntimeError, "export failed|source changed"):
                        beta.freeze(path)

    def test_remote_engines_and_foreign_volume_labels_are_refused(self):
        for endpoint in ("tcp://elsewhere", "ssh://elsewhere"):
            beta = cutover.InstalledBeta(self.support, "fixture")
            with patch.object(beta, "command", side_effect=["context", endpoint]):
                with self.assertRaisesRegex(RuntimeError, "local Docker"):
                    beta.identify()
        beta = cutover.InstalledBeta(self.support, "fixture")
        volume = {"Name": "fixture_db-data", "CreatedAt": "today", "Labels": {"com.docker.compose.project": "other"}}
        with patch.object(beta, "command", side_effect=["local", "unix:///fixture.sock", "engine", json.dumps([volume])]):
            with self.assertRaisesRegex(RuntimeError, "identity"):
                beta.identify()

    def test_interruption_before_and_after_the_password_exchange(self):
        with patch.object(cutover, "exchange_environment", side_effect=OSError("interrupted exchange")):
            with self.assertRaisesRegex(OSError, "interrupted"):
                self.operate("prepare")
        self.assertTrue(self.env.is_file())
        self.source.count += 1
        self.assertEqual(self.operate("prepare")["workspaces"][0]["last"], 19)
        self.assertTrue(self.env.is_dir())
        with patch.object(cutover, "exchange_environment", side_effect=OSError("interrupted cancel")):
            with self.assertRaisesRegex(OSError, "interrupted"):
                self.operate("cancel")
        self.assertTrue(self.env.is_dir())
        self.assertEqual(self.operate("cancel")["phase"], "cancelled")
        self.assertTrue(self.env.is_file())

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
        receipt = self.receipt(result)
        self.source.identity["engine"] = "another-engine"
        with self.assertRaisesRegex(RuntimeError, "identity"):
            self.operate("handoff", receipt)
        self.source.identity["engine"] = "original-engine"
        self.source.writers = True
        with self.assertRaisesRegex(RuntimeError, "occupied"):
            self.operate("handoff", receipt)
        self.source.writers = False
        dump = self.support / "runtime-cutover" / "source.dump"
        original = dump.read_bytes()
        dump.write_bytes(b"truncated")
        with self.assertRaisesRegex(RuntimeError, "archive"):
            self.operate("handoff", receipt)
        dump.write_bytes(original)
        with self.assertRaisesRegex(RuntimeError, "receipt"):
            self.operate("handoff")
        stale = self.support / "stale.json"
        stale.write_text(json.dumps(dict(json.loads(receipt.read_text()), generation="1" * 64)))
        with self.assertRaisesRegex(RuntimeError, "receipt"):
            self.operate("handoff", stale)
        for change in ({"build": "other"}, {"system_identifier": "23456"}, {"database": "elsewhere"}):
            stale.write_text(json.dumps(dict(json.loads(receipt.read_text()), **change)))
            with self.assertRaisesRegex(RuntimeError, "receipt"):
                self.operate("handoff", stale)
        self.assertEqual(self.operate("handoff", receipt)["sha256"], result["sha256"])
        other = dict(json.loads(receipt.read_text()), stage_id="a" * 64)
        stale.write_text(json.dumps(other))
        with self.assertRaisesRegex(RuntimeError, "another target"):
            self.operate("handoff", stale)
        with self.assertRaisesRegex(RuntimeError, "reverse restore"):
            self.operate("cancel")
        self.assertTrue(self.env.is_dir())


if __name__ == "__main__":
    unittest.main()
