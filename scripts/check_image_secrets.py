#!/usr/bin/env python3
"""Look for secret-shaped text in the tracked image files (PRD Credentials
acceptance criterion: no login, sign-in token, link, code or API token in any
"screenshot" in the repository).

WHAT THIS DOES NOT DO: IT DOES NOT READ PIXELS. There is no OCR here and no
dependency, so a token drawn in a screenshot is not found. A person still
looks at each new screenshot. This check covers only what a program can read
without decoding the picture:

- the raw bytes of every tracked image file, for the shapes that
  scripts/secret_scan.py looks for: a Leverage token (`lvs_`, `lvh_`, `lvo_`
  and 16 or more URL-safe base64 characters), a bearer header's value of 16
  or more characters, and the test token marker. The shapes are read from
  secret_scan.py, so a new shape there is covered here;
- the text a file carries beside its pixels, decoded first so that
  compression does not hide it: a PNG's tEXt, zTXt and iTXt chunks and its
  eXIf chunk; a JPEG's comment and application segments (EXIF, XMP and the
  rest); and a WebP's EXIF and XMP chunks. Each piece is read as written and
  again with its zero bytes removed, which is how UTF-16 text in an EXIF
  field (a Windows XPComment, a user comment) spells ASCII. Compressed text
  is expanded to at most 4 MiB; a stream that is longer, or that ends before
  its end marker, is reported, never half read.

An image file is one git tracks whose name ends .png, .jpg, .jpeg, .gif,
.webp, .heic, .tif, .tiff, .bmp, .icns, .ico or .svg (an SVG is text, so its
raw bytes are all there is). A PNG, JPEG or WebP that cannot be walked to its end is
reported: its metadata cannot be vouched for. A PNG must start with IHDR, have
chunks whose checksums hold and end with IEND; a JPEG's segment lengths and scan headers must hold and its
markers, through every scan, must reach an end of image; a WebP's declared length
must be the file's and its chunks must fill it.

A hit is printed as "<file>: <where>: <what>", never with the text itself.

Usage: python3 -I scripts/check_image_secrets.py [--root DIR]
Standard library and git only; exits 0 when nothing is found, 1 on any hit or
unreadable image, 2 when the shapes cannot be read from secret_scan.py.
"""

import argparse
import importlib.util
import re
import struct
import subprocess
import sys
import zlib
from pathlib import Path

HERE = Path(__file__).resolve().parent
IMAGE_SUFFIXES = (".png", ".jpg", ".jpeg", ".gif", ".webp", ".heic", ".tif", ".tiff", ".bmp", ".icns", ".ico", ".svg")
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
LIMIT = 4 * 1024 * 1024


class Unreadable(Exception):
    """The image could not be walked to its end."""


def load(name):
    """A script of this folder, read by path so that -I (no script folder on
    the import path) is kept."""
    spec = importlib.util.spec_from_file_location(name[:-3], HERE / name)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def shapes():
    """The (what, pattern) shapes to look for: those of secret_scan.py, and
    the token and provider-key patterns of check_reply_fixtures.py, made
    byte patterns. A hit names the kind of shape, never the text."""
    found = list(load("secret_scan.py").SHAPES)
    for what, pattern in load("check_reply_fixtures.py").TOKENS:
        found.append((what, re.compile(pattern.pattern.encode("utf-8"), pattern.flags & ~re.UNICODE)))
    return found


def expand(data):
    """Inflate zlib data, to at most LIMIT bytes. A stream that does not end
    inside the limit, or ends early, is Unreadable: part of it was not read."""
    try:
        inflater = zlib.decompressobj()
        out = inflater.decompress(data, LIMIT)
    except zlib.error as error:
        raise Unreadable(f"compressed text does not inflate ({error})") from error
    if not inflater.eof:
        raise Unreadable(f"compressed text is longer than {LIMIT} bytes or its stream is cut short")
    return out


def png_pieces(data):
    """[(where, bytes)] for the text chunks of a PNG."""
    if not data.startswith(PNG_SIGNATURE):
        raise Unreadable("not a PNG (bad signature)")
    pieces = []
    at = len(PNG_SIGNATURE)
    ended = False
    first = True
    while at < len(data):
        if at + 8 > len(data):
            raise Unreadable("a PNG chunk header is cut short")
        length, kind = struct.unpack(">I4s", data[at:at + 8])
        body = data[at + 8:at + 8 + length]
        if len(body) != length or at + 12 + length > len(data):
            raise Unreadable(f"the PNG chunk {kind.decode('latin-1')} is cut short")
        name = kind.decode("latin-1")
        if first and name != "IHDR":
            raise Unreadable("a PNG must start with IHDR")
        first = False
        crc = struct.unpack(">I", data[at + 8 + length:at + 12 + length])[0]
        if crc != zlib.crc32(kind + body):
            raise Unreadable(f"the PNG chunk {name} at byte {at} fails its checksum")
        if name == "tEXt":
            pieces.append((f"PNG tEXt chunk at byte {at}", body))
        elif name == "zTXt":
            keyword, _, rest = body.partition(b"\0")
            pieces.append((f"PNG zTXt chunk at byte {at}", keyword + b"\0" + expand(rest[1:])))
        elif name == "iTXt":
            keyword, _, rest = body.partition(b"\0")
            if len(rest) < 2:
                raise Unreadable(f"the PNG iTXt chunk at byte {at} is cut short")
            compressed = rest[0] == 1
            _language, _, rest = rest[2:].partition(b"\0")
            _translated, _, text = rest.partition(b"\0")
            pieces.append((f"PNG iTXt chunk at byte {at}", keyword + b"\0" + (expand(text) if compressed else text)))
        elif name == "eXIf":
            pieces.append((f"PNG eXIf chunk at byte {at}", body))
        at += 12 + length
        if name == "IEND":
            ended = True
            break
    if not ended:
        raise Unreadable("the PNG ends before IEND")
    return pieces


def jpeg_pieces(data):
    """[(where, bytes)] for the comment and application segments of a JPEG,
    walked marker by marker through every scan to the end of image."""
    if not data.startswith(b"\xff\xd8"):
        raise Unreadable("not a JPEG (bad start)")
    pieces = []
    at = 2
    ended = False
    while at < len(data):
        if data[at] != 0xFF:
            raise Unreadable(f"no JPEG marker at byte {at}")
        while at < len(data) and data[at] == 0xFF:
            at += 1
        if at >= len(data):
            raise Unreadable("a JPEG marker is cut short")
        marker = data[at]
        at += 1
        if marker == 0xD9:
            ended = True
            break
        if marker == 0x01 or 0xD0 <= marker <= 0xD8:
            continue
        if marker == 0x00:
            raise Unreadable(f"a stuffed zero outside scan data at byte {at}")
        if at + 2 > len(data):
            raise Unreadable("a JPEG segment length is cut short")
        length = struct.unpack(">H", data[at:at + 2])[0]
        body = data[at + 2:at + length]
        if length < 2 or len(body) != length - 2:
            raise Unreadable(f"the JPEG segment at byte {at} is cut short")
        if marker == 0xDA and not (body and 1 <= body[0] <= 4 and length == 6 + 2 * body[0]):
            raise Unreadable(f"the JPEG start-of-scan header at byte {at} is malformed")
        if marker == 0xFE or 0xE0 <= marker <= 0xEF:
            pieces.append((f"JPEG segment 0x{marker:02X} at byte {at}", body))
        at += length
        if marker == 0xDA:
            at = end_of_scan(data, at)
    if not ended:
        raise Unreadable("the JPEG has no end of image")
    return pieces


def end_of_scan(data, at):
    """The offset of the first marker after the scan data that starts at `at`:
    a stuffed zero and a restart marker belong to the data."""
    while True:
        found = data.find(b"\xff", at)
        if found < 0 or found + 1 >= len(data):
            raise Unreadable("a JPEG scan is cut short")
        following = data[found + 1]
        if following == 0 or 0xD0 <= following <= 0xD7:
            at = found + 2
        elif following == 0xFF:
            at = found + 1
        else:
            return found


def webp_pieces(data):
    """[(where, bytes)] for the EXIF and XMP chunks of a WebP."""
    if data[:4] != b"RIFF" or data[8:12] != b"WEBP":
        raise Unreadable("not a WebP (bad header)")
    if struct.unpack("<I", data[4:8])[0] != len(data) - 8:
        raise Unreadable("the WebP's declared length is not the file's")
    pieces = []
    at = 12
    while at + 8 <= len(data):
        kind = data[at:at + 4]
        length = struct.unpack("<I", data[at + 4:at + 8])[0]
        if at + 8 + length > len(data):
            raise Unreadable(f"the WebP chunk {kind.decode('latin-1')} is cut short")
        if kind in (b"EXIF", b"XMP "):
            pieces.append((f"WebP {kind.decode('latin-1').strip()} chunk at byte {at}", data[at + 8:at + 8 + length]))
        at += 8 + length + (length & 1)
    if at != len(data):
        raise Unreadable("the WebP's chunks do not fill the file")
    return pieces


def metadata(name, data):
    lower = name.lower()
    if lower.endswith(".png"):
        return png_pieces(data)
    if lower.endswith((".jpg", ".jpeg")):
        return jpeg_pieces(data)
    if lower.endswith(".webp"):
        return webp_pieces(data)
    return []


def tracked_images(root):
    listing = subprocess.run(["git", "-C", str(root), "ls-files", "-z"],
                             capture_output=True, check=True).stdout
    names = [name for name in listing.decode("utf-8").split("\0") if name]
    return [name for name in names if name.lower().endswith(IMAGE_SUFFIXES)]


def scan(root, found_shapes):
    problems = []
    images = tracked_images(root)
    for name in images:
        path = root / name
        if not path.is_file() or path.is_symlink():
            continue
        data = path.read_bytes()
        for what, shape in found_shapes:
            if shape.search(data):
                problems.append(f"{name}: raw bytes: {what}")
        try:
            pieces = metadata(name, data)
        except Unreadable as error:
            problems.append(f"{name}: cannot read its metadata: {error}")
            continue
        for where, text in pieces:
            reported = set()
            for how, view in (("", text), (" read as UTF-16", text.replace(b"\0", b""))):
                for what, shape in found_shapes:
                    if what not in reported and shape.search(view):
                        reported.add(what)
                        problems.append(f"{name}: {where}{how}: {what}")
    return images, problems


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", default=str(HERE.parent))
    arguments = parser.parse_args(argv)
    try:
        found_shapes = shapes()
        if not found_shapes:
            raise ValueError("no shapes")
    except (OSError, AttributeError, ValueError) as error:
        print(f"check_image_secrets: cannot read the shapes of secret_scan.py: {error}", file=sys.stderr)
        return 2
    images, problems = scan(Path(arguments.root), found_shapes)
    for problem in problems:
        print(problem)
    if problems:
        print(f"check_image_secrets: {len(images)} image files, {len(problems)} problems (pixels are not read)")
        return 1
    print(f"check_image_secrets: {len(images)} image files, their bytes and text metadata hold no secret shape "
          "(pixels are not read)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
