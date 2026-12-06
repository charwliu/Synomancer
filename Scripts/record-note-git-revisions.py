#!/usr/bin/env python3
"""Refresh the local Synomancer manifest from committed Markdown in a Git working tree."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile


def git(folder: Path, *args: str) -> bytes:
    return subprocess.check_output(["git", "-C", str(folder), *args])


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path, help="Markdown folder linked in Synomancer")
    parser.add_argument("revision", nargs="?", default="HEAD", help="Git commit or ref")
    args = parser.parse_args()
    folder = args.folder.resolve(strict=True)
    commit = git(folder, "rev-parse", "--verify", "--end-of-options", f"{args.revision}^{{commit}}").decode().strip()
    name_pattern = re.compile(r"[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\.md")
    manifest = {}
    for entry in git(folder, "ls-tree", "-z", commit, "--", ".").split(b"\0"):
        if not entry:
            continue
        metadata, filename = entry.split(b"\t", 1)
        if not name_pattern.fullmatch(filename.decode("ascii", errors="replace")):
            continue
        mode, kind, oid = metadata.split()
        if kind != b"blob" or mode not in {b"100644", b"100755"}:
            continue
        source = git(folder, "cat-file", "blob", oid.decode("ascii"))
        manifest[filename.decode("ascii")] = {"commit": commit, "sha256": hashlib.sha256(source).hexdigest()}

    destination = folder / ".synomancer-git.json"
    with tempfile.NamedTemporaryFile("w", dir=folder, prefix=".synomancer-git-", delete=False) as temporary:
        path = Path(temporary.name)
        try:
            json.dump(manifest, temporary, ensure_ascii=False, indent=2, sort_keys=True)
            temporary.write("\n")
            temporary.close()
            path.replace(destination)
        finally:
            path.unlink(missing_ok=True)


if __name__ == "__main__":
    main()
