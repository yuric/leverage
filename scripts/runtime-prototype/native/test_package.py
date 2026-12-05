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


if __name__ == "__main__":
    unittest.main()
