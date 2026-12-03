#!/usr/bin/env python3
"""Self-test for check_image_secrets.py.

Each case builds a made-up image in a temporary git repository and runs the
check there. A secret-shaped text in a PNG's tEXt, compressed zTXt or iTXt
chunk, in a JPEG's comment or EXIF-style segment, in a WebP's XMP chunk, in
an SVG and in a file's raw bytes is found; clean images, an untracked image
and text that is not secret-shaped pass; a PNG or JPEG that cannot be walked
is reported. The last case shows plainly that a token drawn in pixels is not
found (the check does not read pixels). One case runs the check on the
repository itself.

Usage: python3 -I scripts/test_check_image_secrets.py [-v]
Standard library and git only. Every value is made up; the token-shaped text
is put together from pieces so that this file is not itself a hit.
"""

import struct
import subprocess
import sys
import tempfile
import unittest
import zlib
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
SCRIPT = HERE / "check_image_secrets.py"

TOKEN = ("lv" + "s_") + "A1b2C3d4E5f6G7h8I9j0"
BEARER = "Bea" + "rer " + "abcdefghijklmnop1234"
MARKER = "LVRG-" + "TOKEN-" + "0123456789ab"
CLEAN = "A made-up caption with lvs_short and no secret."


def chunk(kind, body):
    return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))


def png(*extra):
    header = chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0))
    pixels = chunk(b"IDAT", zlib.compress(b"\0\0\0\0"))
    return b"\x89PNG\r\n\x1a\n" + header + b"".join(extra) + pixels + chunk(b"IEND", b"")


SCAN = b"\xff\xda" + struct.pack(">H", 8) + b"\x01\x01\x00\x00\x3f\x00"
SCAN_DATA = b"\x12\xff\x00\x34\xff\xd0\x56"


def segment(marker, body):
    return b"\xff" + bytes([marker]) + struct.pack(">H", len(body) + 2) + body


def jpeg(segment_marker=None, body=b""):
    out = b"\xff\xd8"
    if segment_marker is not None:
        out += segment(segment_marker, body)
    return out + SCAN + SCAN_DATA + b"\xff\xd9"


def progressive_jpeg(between):
    """Two scans of a progressive JPEG, with `between` (a segment) after the first."""
    frame = segment(0xC2, b"\x08\x00\x01\x00\x01\x01\x01\x11\x00")
    return b"\xff\xd8" + frame + SCAN + SCAN_DATA + between + SCAN + SCAN_DATA + b"\xff\xd9"


def webp(kind, body):
    padded = body + (b"\0" if len(body) & 1 else b"")
    inner = b"WEBP" + kind + struct.pack("<I", len(body)) + padded
    return b"RIFF" + struct.pack("<I", len(inner)) + inner


def itxt(keyword, text, compressed):
    body = keyword + b"\0" + (b"\x01" if compressed else b"\0") + b"\0" + b"\0" + b"\0"
    return chunk(b"iTXt", body + (zlib.compress(text) if compressed else text))


def exif_xp_comment(text):
    """A small TIFF block as a JPEG's EXIF holds it: one XPComment entry
    (tag 0x9C9C, bytes), whose value is UTF-16LE text."""
    value = text.encode("utf-16-le") + b"\0\0"
    header = b"II*\0" + struct.pack("<I", 8)
    entry = struct.pack("<HHII", 0x9C9C, 1, len(value), 8 + 2 + 12 + 4)  # 12 bytes: tag, type, count, offset
    assert len(entry) == 12
    return b"Exif\0\0" + header + struct.pack("<H", 1) + entry + struct.pack("<I", 0) + value


def xp_comment_of(block):
    """The XPComment the TIFF block holds, read the way an EXIF reader does."""
    tiff = block[6:]
    (offset,) = struct.unpack("<I", tiff[4:8])
    (entries,) = struct.unpack("<H", tiff[offset:offset + 2])
    for index in range(entries):
        tag, _kind, count, value = struct.unpack("<HHII", tiff[offset + 2 + 12 * index:offset + 14 + 12 * index])
        if tag == 0x9C9C:
            return tiff[value:value + count].decode("utf-16-le").rstrip("\0")
    return None


def check(root):
    result = subprocess.run([sys.executable, "-I", str(SCRIPT), "--root", str(root)],
                            capture_output=True, text=True, check=False, timeout=60)
    return result.returncode, result.stdout + result.stderr


class Repository:
    def __init__(self, test):
        folder = tempfile.TemporaryDirectory()
        test.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)

    def add(self, name, data, *, track=True):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        if track:
            subprocess.run(["git", "-C", str(self.root), "add", name], check=True)


class CheckImageSecretsTest(unittest.TestCase):
    def found(self, name, data, text):
        repo = Repository(self)
        repo.add(name, data)
        code, out = check(repo.root)
        self.assertEqual(code, 1, out)
        self.assertIn(f"{name}: ", out)
        self.assertNotIn(text, out, "the output must not repeat the secret")
        return out

    def test_a_png_text_chunk(self):
        out = self.found("a.png", png(chunk(b"tEXt", b"Comment\0" + TOKEN.encode())), TOKEN)
        self.assertIn("PNG tEXt chunk", out)

    def test_a_png_compressed_text_chunk_is_expanded(self):
        data = png(chunk(b"zTXt", b"Comment\0\0" + zlib.compress(("see " + TOKEN).encode())))
        # The raw bytes do not hold the token; only the expanded chunk does.
        self.assertNotIn(TOKEN.encode(), data)
        self.assertIn("PNG zTXt chunk", self.found("b.png", data, TOKEN))

    def test_a_png_international_text_chunk_plain_and_compressed(self):
        for compressed in (False, True):
            with self.subTest(compressed=compressed):
                data = png(itxt(b"XML:com.adobe.xmp", ("<x>" + BEARER + "</x>").encode(), compressed))
                self.assertIn("PNG iTXt chunk", self.found(f"c{compressed}.png", data, BEARER))

    def test_a_png_exif_chunk(self):
        self.assertIn("PNG eXIf chunk", self.found("d.png", png(chunk(b"eXIf", b"II*\0" + MARKER.encode())), MARKER))

    def test_a_jpeg_comment_and_an_exif_style_segment(self):
        self.assertIn("JPEG segment 0xFE", self.found("e.jpg", jpeg(0xFE, TOKEN.encode()), TOKEN))
        self.assertIn("JPEG segment 0xE1", self.found("f.jpeg", jpeg(0xE1, b"Exif\0\0" + BEARER.encode()), BEARER))

    def test_a_webp_xmp_chunk(self):
        self.assertIn("WebP XMP chunk", self.found("g.webp", webp(b"XMP ", TOKEN.encode()), TOKEN))

    def test_an_svg_and_raw_bytes_of_any_image(self):
        self.found("h.svg", f"<svg><text>{TOKEN}</text></svg>".encode(), TOKEN)
        out = self.found("i.gif", b"GIF89a" + TOKEN.encode(), TOKEN)
        self.assertIn("raw bytes", out)

    def test_clean_images_and_look_alikes_pass(self):
        repo = Repository(self)
        repo.add("clean.png", png(chunk(b"tEXt", b"Comment\0" + CLEAN.encode())))
        repo.add("clean.jpg", jpeg(0xFE, CLEAN.encode()))
        repo.add("clean.webp", webp(b"EXIF", CLEAN.encode()))
        repo.add("clean.svg", b"<svg><text>Made-up</text></svg>")
        code, out = check(repo.root)
        self.assertEqual(code, 0, out)
        self.assertIn("4 image files", out)
        self.assertIn("pixels are not read", out)

    def test_an_untracked_image_and_a_non_image_are_not_read(self):
        repo = Repository(self)
        repo.add("loose.png", png(chunk(b"tEXt", b"Comment\0" + TOKEN.encode())), track=False)
        repo.add("notes.txt", TOKEN.encode())
        code, out = check(repo.root)
        self.assertEqual(code, 0, out)

    def test_a_unicode_exif_comment_is_read(self):
        # A Windows XPComment is UTF-16LE: a zero byte between each ASCII one.
        block = exif_xp_comment("see " + TOKEN)
        self.assertEqual("see " + TOKEN, xp_comment_of(block), "the fixture must hold the comment")
        self.assertNotIn(TOKEN.encode(), block)
        out = self.found("xp.jpg", jpeg(0xE1, block), TOKEN)
        self.assertIn("JPEG segment 0xE1", out)
        self.assertIn("read as UTF-16", out)
        # The same field with clean text passes.
        repo = Repository(self)
        repo.add("clean-xp.jpg", jpeg(0xE1, exif_xp_comment(CLEAN)))
        self.assertEqual(check(repo.root)[0], 0)

    def test_a_comment_between_the_scans_of_a_progressive_jpeg_is_read(self):
        between = segment(0xE1, exif_xp_comment("see " + TOKEN))
        out = self.found("progressive.jpg", progressive_jpeg(between), TOKEN)
        self.assertIn("read as UTF-16", out)
        repo = Repository(self)
        repo.add("clean-progressive.jpg", progressive_jpeg(segment(0xFE, CLEAN.encode())))
        self.assertEqual(check(repo.root)[0], 0)

    def test_provider_keys_in_metadata_are_found_and_not_repeated(self):
        keys = {
            "OpenAI": "sk-" + "proj-" + "A1b2C3d4E5f6G7h8I9j0K1",
            "xAI": "xa" + "i-" + "A1b2C3d4E5f6G7h8I9j0K1",
            "Google": "AI" + "za" + "A1b2C3d4E5f6G7h8I9j0K1",
            "Anthropic": "sk-" + "ant-" + "A1b2C3d4E5f6",
        }
        for kind, key in keys.items():
            with self.subTest(kind=kind):
                out = self.found(f"{kind}.png", png(chunk(b"tEXt", b"Comment\0" + key.encode())), key)
                self.assertIn(f"{kind} key", out)
                self.assertIn("PNG tEXt chunk", out)

    def unreadable(self, name, data, diagnostic):
        repo = Repository(self)
        repo.add(name, data)
        code, out = check(repo.root)
        self.assertEqual(code, 1, out)
        self.assertIn(f"{name}: cannot read its metadata: ", out)
        self.assertIn(diagnostic, out)

    def test_each_truncated_or_malformed_image_has_its_own_diagnostic(self):
        whole = png()
        self.unreadable("exactly-before-iend.png", whole[:-12], "the PNG ends before IEND")
        self.unreadable("mid-chunk.png", whole[:-9], "is cut short")
        self.unreadable("wrong.png", b"not a png at all", "not a PNG")
        bad_crc = png(chunk(b"tEXt", b"Comment\0made-up"))
        at = bad_crc.index(b"tEXt") + 4 + len(b"Comment\0made-up")
        self.unreadable("crc.png", bad_crc[:at] + b"\0\0\0\0" + bad_crc[at + 4:], "fails its checksum")
        self.unreadable("no-ihdr.png", b"\x89PNG\r\n\x1a\n" + chunk(b"IEND", b""), "must start with IHDR")
        self.unreadable("only-start.jpg", b"\xff\xd8", "no end of image")
        self.unreadable("no-scan-header.jpg", b"\xff\xd8\xff\xda", "length is cut short")
        self.unreadable("bad-scan-header.jpg", b"\xff\xd8\xff\xda\x00\x03\x01\xff\xd9", "malformed")
        self.unreadable("bad-components.jpg", b"\xff\xd8\xff\xda\x00\x08\x09\x01\x00\x00\x3f\x00\xff\xd9",
                        "malformed")
        self.unreadable("short.jpg", b"\xff\xd8\xff\xfe\x00\x40abc", "is cut short")
        self.unreadable("no-end.jpg", jpeg()[:-2], "a JPEG scan is cut short")
        self.unreadable("cut-second-scan.jpg", progressive_jpeg(b"")[:-2], "a JPEG scan is cut short")
        self.unreadable("empty.webp", b"RIFF\0\0\0\0WEBP", "declared length is not the file's")
        whole_webp = webp(b"XMP ", b"made-up")
        self.unreadable("cut.webp", whole_webp[:-4], "declared length is not the file's")
        padded = whole_webp + b"\0\0"
        padded = padded[:4] + struct.pack("<I", len(padded) - 8) + padded[8:]
        self.unreadable("trailing.webp", padded, "chunks do not fill the file")

    def test_compressed_text_that_is_too_long_or_cut_short_is_not_half_read(self):
        # A secret after the limit would pass if only the first 4 MiB were read.
        long_text = b"x" * (4 * 1024 * 1024 + 10) + TOKEN.encode()
        self.unreadable("big.png", png(chunk(b"zTXt", b"Comment\0\0" + zlib.compress(long_text))), "longer than")
        short = zlib.compress(b"a made-up caption " * 50)[:-6]
        self.unreadable("cut-z.png", png(chunk(b"zTXt", b"Comment\0\0" + short)), "cut short")
        header = b"Comment\0\x01\0\0\0"
        self.unreadable("cut-i.png", png(chunk(b"iTXt", header + short)), "cut short")

    def test_a_token_drawn_in_pixels_is_not_found(self):
        # This is the limit the docstring states: nothing here decodes the
        # picture, so text that only a reader of the pixels could see passes.
        repo = Repository(self)
        repo.add("pixels.png", png())
        code, out = check(repo.root)
        self.assertEqual(code, 0, out)

    def test_the_repository_itself_passes(self):
        code, out = check(ROOT)
        self.assertEqual(code, 0, out)
        self.assertIn("image files", out)


if __name__ == "__main__":
    unittest.main()
