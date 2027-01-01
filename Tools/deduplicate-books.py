#!/usr/bin/env python3
"""Find byte-identical ebooks and move the extra copies out of a directory."""

from __future__ import annotations

import argparse
import errno
import hashlib
import os
import shutil
import stat
import sys
import unicodedata
from collections import defaultdict
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO


BOOK_EXTENSIONS = frozenset(
    "azw azw3 azw4 cb7 cbr cbt cbz djvu epub fb2 ibooks kepub lit mobi pdf".split()
)
BLOCK_SIZE = 1024 * 1024
LINK_UNAVAILABLE = {errno.EXDEV, errno.ENOTSUP, errno.EACCES, errno.EPERM, errno.EMLINK}


def file_version(info: os.stat_result) -> tuple[int, int, int, int]:
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns)


@dataclass(frozen=True)
class Book:
    path: Path
    version: tuple[int, int, int, int]

    def check_version(self, info: os.stat_result) -> None:
        if not stat.S_ISREG(info.st_mode) or file_version(info) != self.version:
            raise OSError(f"File changed during the scan: {self.path}")


@dataclass(frozen=True)
class DuplicateGroup:
    books: list[Book]
    digest: bytes


def hash_stream(stream: BinaryIO) -> bytes:
    digest = hashlib.sha256()
    while block := stream.read(BLOCK_SIZE):
        digest.update(block)
    return digest.digest()


def book_digest(book: Book) -> bytes:
    with book.path.open("rb") as stream:
        book.check_version(os.fstat(stream.fileno()))
        digest = hash_stream(stream)
        book.check_version(os.fstat(stream.fileno()))
    book.check_version(book.path.lstat())
    return digest


def fail_walk(error: OSError) -> None:
    raise error


def find_duplicates(source: Path, destination: Path, extensions: frozenset[str]) -> list[DuplicateGroup]:
    by_size = defaultdict(list)
    destination_info = destination.stat() if destination.exists() else None
    for directory, folders, filenames in os.walk(source, onerror=fail_walk):
        root = Path(directory)
        if destination_info is not None and os.path.samestat(root.stat(), destination_info):
            folders.clear()
            continue
        for name in filenames:
            path = root / name
            if name.startswith("._") or path.suffix.lstrip(".").lower() not in extensions:
                continue
            info = path.lstat()
            if stat.S_ISREG(info.st_mode):
                by_size[info.st_size].append(Book(path, file_version(info)))

    def keep_order(book: Book) -> tuple[int, str, str]:
        relative = book.path.relative_to(source)
        return (len(relative.parts), str(relative).casefold(), str(relative))

    groups = []
    for candidates in by_size.values():
        if len(candidates) < 2:
            continue
        by_digest = defaultdict(list)
        for book in candidates:
            by_digest[book_digest(book)].append(book)
        groups.extend(
            DuplicateGroup(sorted(books, key=keep_order), digest)
            for digest, books in by_digest.items()
            if len(books) > 1
        )
    return sorted(groups, key=lambda group: keep_order(group.books[0]))


def target_path(book: Book, destination: Path, reserved: set[str]) -> Path:
    target = destination / book.path.name
    number = 2
    while True:
        key = unicodedata.normalize("NFC", target.name).casefold()
        if key not in reserved and not os.path.lexists(target):
            reserved.add(key)
            return target
        target = destination / f"{book.path.stem} ({number}){book.path.suffix}"
        number += 1


def copy_verified(book: Book, target: Path, digest: bytes) -> None:
    with book.path.open("rb") as source:
        book.check_version(os.fstat(source.fileno()))
        with target.open("x+b") as output:
            try:
                shutil.copyfileobj(source, output, BLOCK_SIZE)
                output.flush()
                os.fsync(output.fileno())
                output.seek(0)
                if hash_stream(output) != digest:
                    raise OSError(f"Copy could not be verified: {target}")
                book.check_version(os.fstat(source.fileno()))
                shutil.copystat(book.path, target)
            except BaseException:
                target.unlink()
                raise


def move_duplicate(book: Book, keep: Book, target: Path, digest: bytes) -> None:
    book.check_version(book.path.lstat())
    keep.check_version(keep.path.lstat())
    try:
        os.link(book.path, target, follow_symlinks=False)
    except OSError as error:
        if error.errno not in LINK_UNAVAILABLE:
            raise
        copy_verified(book, target, digest)
    try:
        book.check_version(book.path.lstat())
        keep.check_version(keep.path.lstat())
        book.path.unlink()
    except OSError:
        target.unlink()
        raise


def parse_extensions(value: str) -> frozenset[str]:
    extensions = frozenset(part.strip().lower().lstrip(".") for part in value.split(","))
    if not all(extension.isalnum() for extension in extensions):
        raise argparse.ArgumentTypeError("provide comma-separated file extensions, e.g. pdf,epub")
    return extensions


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="directory to scan recursively")
    parser.add_argument("destination", type=Path, help="directory to receive extra copies")
    parser.add_argument("--apply", action="store_true", help="execute the planned moves")
    parser.add_argument("--extensions", type=parse_extensions, default=BOOK_EXTENSIONS,
                        help="override the ebook formats with a comma-separated list, e.g. pdf,epub")
    args = parser.parse_args()

    try:
        source = args.source.expanduser().resolve(strict=True)
        destination = args.destination.expanduser().resolve()
        if not source.is_dir():
            parser.error("the source must be a directory")
        if destination.exists():
            if not destination.is_dir():
                parser.error("the destination must be a directory")
            if source.samefile(destination):
                parser.error("the source and destination must differ")

        groups = find_duplicates(source, destination, args.extensions)
        reserved: set[str] = set()
        planned = []
        for group in groups:
            keep, *duplicates = group.books
            print(f"Keep: {keep.path}")
            for book in duplicates:
                target = target_path(book, destination, reserved)
                print(f"  Move: {book.path} -> {target}")
                planned.append((book, keep, target, group.digest))

        print(f"{len(groups)} duplicate group(s), {len(planned)} extra file(s).", flush=True)
        if not planned:
            return 0
        if not args.apply:
            print("Preview only. Run again with --apply to move the files.")
            return 0

        destination.mkdir(parents=True, exist_ok=True)
        moved = 0
        for book, keep, target, digest in planned:
            try:
                move_duplicate(book, keep, target, digest)
            except (OSError, KeyboardInterrupt):
                print(f"Stopped after moving {moved} of {len(planned)} file(s).", file=sys.stderr)
                raise
            moved += 1
        print(f"Moved {moved} file(s).")
        return 0
    except OSError as error:
        print(f"Error: {error}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main())
