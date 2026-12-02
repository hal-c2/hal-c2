#!/usr/bin/env python3
import argparse
import gzip
import os
from pathlib import Path
import stat


def padding(size):
    return b"\0" * ((-size) % 4)


def entry(name, mode, data=b"", inode=0):
    encoded = os.fsencode(name) + b"\0"
    fields = (
        inode,
        mode,
        0,
        0,
        1,
        0,
        len(data),
        0,
        0,
        0,
        0,
        len(encoded),
        0,
    )
    header = b"070701" + b"".join(f"{field:08x}".encode() for field in fields)
    return header + encoded + padding(len(header) + len(encoded)) + data + padding(len(data))


def archive(root):
    yield entry(".", stat.S_IFDIR | 0o755)
    paths = sorted(root.rglob("*"), key=lambda path: os.fsencode(str(path.relative_to(root))))
    for inode, path in enumerate(paths, 1):
        relative = path.relative_to(root)
        name = "./" + str(relative)
        metadata = path.lstat()
        mode = stat.S_IFMT(metadata.st_mode) | stat.S_IMODE(metadata.st_mode)
        if path.is_symlink():
            data = os.fsencode(os.readlink(path))
        elif path.is_file():
            data = path.read_bytes()
        elif path.is_dir():
            data = b""
        else:
            continue
        yield entry(name, mode, data, inode)
    yield entry("TRAILER!!!", 0)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("root", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    with args.output.open("wb") as raw:
        with gzip.GzipFile(filename="", mode="wb", fileobj=raw, mtime=0, compresslevel=9) as output:
            for item in archive(args.root):
                output.write(item)


if __name__ == "__main__":
    main()
