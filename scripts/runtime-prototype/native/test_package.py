#!/usr/bin/env python3
"""Tests for what package.py copies into the native workspace and signs.

Notarization refuses an app that carries Mach-O files it cannot see a
signature on, such as the object files and debug symbols that a Ruby build
leaves in its tree. package.py leaves those build inputs out and refuses
any Mach-O file in the runtime that it would not sign."""
import importlib.util
from pathlib import Path
import shutil
import struct
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("package", HERE / "package.py")
package = importlib.util.module_from_spec(spec)
spec.loader.exec_module(package)

EXECUTE, DYLIB, BUNDLE, OBJECT, DSYM = 2, 6, 8, 1, 10


def macho(path, filetype):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(bytes.fromhex("cffaedfe") + struct.pack("<III", 0x0100000C, 0, filetype) + bytes(16))


class RuntimeCodeTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)

    def test_signs_executables_libraries_and_bundles(self):
        macho(self.root / "bin/ruby", EXECUTE)
        macho(self.root / "lib/libruby.dylib", DYLIB)
        macho(self.root / "lib/ext/json.bundle", BUNDLE)
        (self.root / "lib/notes.txt").write_text("plain")
        found = {p.relative_to(self.root).as_posix() for p in package.runtime_code(self.root)}
        self.assertEqual(found, {"bin/ruby", "lib/libruby.dylib", "lib/ext/json.bundle"})

    def test_names_every_mach_o_it_would_not_sign(self):
        macho(self.root / "bin/ruby", EXECUTE)
        macho(self.root / "gems/fiddle/ext/fiddle.o", OBJECT)
        macho(self.root / "lib/json.bundle.dSYM/Contents/Resources/DWARF/json.bundle", DSYM)
        found = {p.relative_to(self.root).as_posix() for p in package.unsigned_code(self.root)}
        self.assertEqual(found, {"gems/fiddle/ext/fiddle.o",
                                 "lib/json.bundle.dSYM/Contents/Resources/DWARF/json.bundle"})

    def test_ruby_copy_leaves_out_object_files_and_debug_symbols(self):
        source, target = self.root / "ruby", self.root / "copy"
        macho(source / "bin/ruby", EXECUTE)
        macho(source / "lib/ruby/gems/4.0.0/gems/nkf-0.2.0/ext/nkf/nkf.o", OBJECT)
        macho(source / "lib/ruby/4.0.0/arm64-darwin25/date_core.bundle.dSYM/Contents/Resources/DWARF/date_core.bundle", DSYM)
        macho(source / "lib/ruby/4.0.0/arm64-darwin25/date_core.bundle", BUNDLE)
        shutil.copytree(source, target, symlinks=True, ignore=package.BUILD_INPUTS)
        self.assertEqual(list(package.unsigned_code(target)), [])
        self.assertTrue((target / "bin/ruby").is_file())
        self.assertTrue((target / "lib/ruby/4.0.0/arm64-darwin25/date_core.bundle").is_file())


class PostgresToolTests(unittest.TestCase):
    """beta.9's workspace called dropdb, which its PostgreSQL does not ship,
    so every restore failed and every upgrade left a database behind."""

    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)

    def test_every_postgres_program_the_workspace_runs_is_bundled(self):
        called = package.postgres_programs_called()
        self.assertIn("pg_dump", called, "the scan finds the backup's programs")
        self.assertEqual(sorted(called - set(package.PG_TOOLS)), [],
                         "programs the code runs but postgres-tools.json does not list")

    def test_the_api_tests_bundle_the_same_programs(self):
        source = (package.REPO / "api/test/integration/backup_restore_test.rb").read_text()
        listed = package.re.search(r"BUNDLED_TOOLS = %w\[([^\]]*)\]", source)
        self.assertIsNotNone(listed, "backup_restore_test.rb names BUNDLED_TOOLS")
        self.assertEqual(sorted(listed.group(1).split()), sorted(package.PG_TOOLS))

    def test_the_scan_reads_code_and_leaves_out_comments(self):
        (self.root / "lib").mkdir()
        (self.root / "lib/backup.rb").write_text(
            '# dropdb once did this\n  tool!(t, s, "vacuumdb", name)\n  run(File.join(@pg, "pg_isready"))\n'
            '  "SELECT datname FROM pg_database WHERE NOT rolcreatedb"\n  TOOLS = %w[pg_dumpall reindexdb]\n'
            '  system("sh", "-c", "clusterdb -U x")\n')
        self.assertEqual(package.postgres_programs_called(self.root, ("lib",)),
                         {"vacuumdb", "pg_isready", "pg_dumpall", "reindexdb", "clusterdb"})

    def test_names_the_listed_programs_a_bundle_lacks(self):
        (self.root / "bin").mkdir()
        for tool in package.PG_TOOLS:
            if tool != "psql":
                (self.root / "bin" / tool).write_text("")
        self.assertEqual(package.missing_postgres_tools(self.root / "bin"), ["psql"])


if __name__ == "__main__":
    unittest.main()
