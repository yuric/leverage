"""Package the pinned Ubuntu base for a private guest configured without any network interface."""

import argparse
import hashlib
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile
import uuid


SOURCE_SHA256 = "3dc8370d923978d4b610fa7964d1b36ba040eefb43198809ca5bc8ac51777b18"
LINUX_FILESYSTEM = uuid.UUID("0fc63daf-8483-4772-8e79-3d69d8477de4")
UNIT = "systemd-networkd-wait-online.service"


def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            checksum.update(block)
    return checksum.hexdigest()


def root_partition(raw):
    with raw.open("rb") as disk:
        disk.seek(512)
        header = disk.read(512)
        if header[:8] != b"EFI PART":
            raise ValueError("expected the Ubuntu GPT")
        entries, count, size = struct.unpack_from("<QII", header, 72)
        if not (0 < count <= 128 and size == 128):
            raise ValueError("unexpected GPT layout")
        disk.seek(entries * 512)
        roots = []
        for _ in range(count):
            entry = disk.read(size)
            if uuid.UUID(bytes_le=entry[:16]) == LINUX_FILESYSTEM:
                first, last = struct.unpack_from("<QQ", entry, 32)
                roots.append((first, last - first + 1))
    if roots != [(2099200, 5240799)]:
        raise ValueError("unexpected Ubuntu root partition")
    return roots[0][0] * 512, roots[0][1] * 512


def copy_range(source, dest, remaining):
    while remaining:
        data = source.read(min(remaining, 1024 * 1024))
        if not data:
            raise ValueError("short partition")
        dest.write(data)
        remaining -= len(data)


def mask_unit(directory, tools_image):
    def run(program, *args):
        command = [program, *args]
        if tools_image:
            command = ["docker", "run", "--rm", "--pull=never", "--network=none",
                       "--read-only", "--cap-drop=ALL", "--security-opt=no-new-privileges",
                       "--user", f"{os.getuid()}:{os.getgid()}", "--workdir", "/disk",
                       "--mount", f"type=bind,src={directory},dst=/disk",
                       "--entrypoint", program, tools_image, *args]
        return subprocess.check_output(command, cwd=directory, text=True, stderr=subprocess.STDOUT)

    if "debugfs 1.47.2" not in run("debugfs", "-V"):
        raise ValueError("expected e2fsprogs 1.47.2")
    stock = "/usr/lib/systemd/system/" + UNIT
    override = "/etc/systemd/system/" + UNIT

    def stat(path):
        return run("debugfs", "-R", "stat " + path, "root.ext4")

    if "Inode:" not in stat(stock) or "File not found" not in stat(override):
        raise ValueError("unexpected systemd unit state")
    # One build-time clock for the new symlink and filesystem metadata.
    (directory / "commands").write_text("set_current_time 20260101000000\n"
                                         + "symlink " + override + " /dev/null\n")
    run("debugfs", "-w", "-f", "commands", "root.ext4")
    if 'Fast link dest: "/dev/null"' not in stat(override):
        raise ValueError("offline guest unit override was not installed")
    run("e2fsck", "-fn", "root.ext4")


def prepare(source, output, tools_image):
    if tools_image and not re.fullmatch(r"sha256:[0-9a-f]{64}", tools_image):
        raise ValueError("the build-tools image must be a local immutable image ID")
    if output.exists() or digest(source) != SOURCE_SHA256:
        raise ValueError("expected the pinned Ubuntu image and a new output file")
    with tempfile.TemporaryDirectory(prefix="offline-base-", dir=output.parent) as name:
        stage = Path(name).resolve()
        raw = stage / "base.raw"
        subprocess.run(["qemu-img", "convert", "-f", "qcow2", "-O", "raw", source, raw], check=True)
        offset, size = root_partition(raw)
        tools = stage / "tools"
        tools.mkdir()
        part = tools / "root.ext4"
        with raw.open("rb") as disk, part.open("xb") as data:
            disk.seek(offset)
            copy_range(disk, data, size)
        mask_unit(tools, tools_image)
        if part.stat().st_size != size:
            raise ValueError("the build tool changed the root partition size")
        with part.open("rb") as data, raw.open("r+b") as disk:
            disk.seek(offset)
            copy_range(data, disk, size)
        part.unlink()
        compressed = stage / "base.raw.gz"
        with compressed.open("xb") as target:
            subprocess.run(["gzip", "-n", "-1", "-c", raw], check=True, stdout=target)
        os.link(compressed, output)
    print(digest(output), output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--tools-image", default=os.environ.get("LEVERAGE_OFFLINE_TOOLS_IMAGE"),
                        help="local immutable e2fsprogs build image ID for packaging")
    options = parser.parse_args()
    prepare(options.source, options.output, options.tools_image)
