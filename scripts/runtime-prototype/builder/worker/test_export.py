"""Exercise the Mac reader at the disposable guest disk boundary."""
import hashlib
from pathlib import Path
import struct
import subprocess
import tempfile
import unittest

SOURCE = Path(__file__).resolve().parent
MAGIC = b"LVOCI001"
END = b"LVOCIDON"
BLOB = hashlib.sha256(b"body").hexdigest().encode()


def record(name, contents):
    return name.ljust(64, b"\0") + struct.pack(">Q", len(contents)) + contents


def frame(records):
    return MAGIC + struct.pack(">I", len(records)) + b"".join(records) + END


class ExportTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.scratch = tempfile.TemporaryDirectory()
        root = Path(cls.scratch.name)
        (root / "main.swift").write_text("""
import Foundation
do {
    try WorkerExport.unpack(FileHandle(forReadingFrom: URL(fileURLWithPath: CommandLine.arguments[1])),
                            to: URL(fileURLWithPath: CommandLine.arguments[2]))
} catch { exit(1) }
""")
        cls.reader = root / "reader"
        subprocess.run(["xcrun", "swiftc", SOURCE / "WorkerExport.swift",
                        root / "main.swift", "-o", cls.reader], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.scratch.cleanup()

    def check(self, data, valid=False):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            disk = root / "disk"
            disk.write_bytes(data)
            output = root / "result"
            output.mkdir()
            result = subprocess.run([self.reader, disk, output], capture_output=True)
            self.assertEqual(result.returncode == 0, valid)
            if valid:
                self.assertEqual((output / "metadata.json").read_bytes(), b"meta")
                self.assertEqual((output / "export/blobs/sha256" / BLOB.decode()).read_bytes(), b"body")

    def test_allowlisted_export(self):
        self.check(frame([record(b"metadata.json", b"meta"), record(b"oci-layout", b"layout"),
                          record(b"index.json", b"index"), record(BLOB, b"body")]), True)

    def test_bad_record_path_repeat_truncation_and_bounds(self):
        records = [record(b"metadata.json", b"meta"), record(b"oci-layout", b"layout"),
                   record(b"index.json", b"index"), record(BLOB, b"body")]
        for invalid in [frame(records + [record(b"../escape", b"x")]),
                        frame(records + [records[0]]), frame(records)[:-1],
                        frame(records[1:]), MAGIC + struct.pack(">I", 1025),
                        frame(records + [record(b"f" * 64, b"")[:-8] + struct.pack(">Q", 2**63)])]:
            self.check(invalid)


if __name__ == "__main__":
    unittest.main()
