#!/usr/bin/env python3
"""Benchmark the Mac native reader in separate processes and a temporary library."""

import argparse
import hashlib
import json
import math
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile
import time


def checked_output(command, **options):
    return subprocess.check_output(command, text=True, **options).strip()


def build(repo, worktree, scratch, source_packages):
    reader = worktree / "Applications/Synomancer/Reader"
    app = reader.parent / "SynomancerApp.swift"
    entry = app.read_text()
    marker = "@main\nstruct SynomancerApp"
    if entry.count(marker) != 1:
        raise RuntimeError("App entry point changed")
    app.write_text(entry.replace(marker, "struct SynomancerApp"))
    (reader / "ReaderNativePerformance.swift").write_bytes(
        (repo / "Tests/ReaderNativePerformance.swift").read_bytes()
    )
    page = reader / "ReaderEPUBPageView.swift"
    source = page.read_text()
    marker = "            page?.draw(in: context)\n        }\n\n        override func mouseDown"
    if source.count(marker) != 1:
        raise RuntimeError("AppKit page drawing callback changed")
    page.write_text(source.replace(marker, marker.replace("page?.draw(in: context)",
        "if let page {\n                page.draw(in: context)\n"
        "                ReaderNativePerformance.didDraw(page)\n            }")))
    (reader / "ReaderRuntime.bundle").rename(scratch / "excluded-ReaderRuntime.bundle")
    derived = scratch / "DerivedData"
    log = scratch / "build.log"
    command = [
        "xcodebuild", "-project", "Synomancer.xcodeproj", "-scheme", "Synomancer-Release",
        "-configuration", "Release", "-destination", "platform=macOS", "-derivedDataPath", str(derived),
        "-clonedSourcePackagesDirPath", str(source_packages), "-disableAutomaticPackageResolution",
        "-skipPackageUpdates", "CODE_SIGNING_ALLOWED=NO", "COMPILER_INDEX_STORE_ENABLE=NO", "build",
    ]
    with log.open("w") as stream:
        result = subprocess.run(command, cwd=worktree, stdout=stream, stderr=subprocess.STDOUT)
    if result.returncode:
        lines = log.read_text(errors="replace").splitlines()
        errors = [line for line in lines if "error:" in line]
        raise RuntimeError("\n".join((errors or lines)[-16:]))
    app = derived / "Build/Products/Release/Synomancer.app"
    if list(app.rglob("ReaderRuntime.bundle")):
        raise RuntimeError("Native probe unexpectedly contains the Web reader runtime")
    return app / "Contents/MacOS/Synomancer"


def measure(executable, *arguments):
    start = time.monotonic()
    result = subprocess.run(
        ["/usr/bin/time", "-l", str(executable), *map(str, arguments)],
        text=True, capture_output=True, timeout=120,
    )
    end = time.monotonic()
    if result.returncode:
        raise RuntimeError(f"{arguments[0]} failed: {result.stderr[-2000:]}")
    fields = {}
    for line in result.stdout.splitlines():
        name, _, value = line.partition(" ")
        if name in {"seed", "ready", "turn", "indexed", "search"}:
            fields[name] = value
    if "ready" in fields:
        draw = float(fields["ready"])
        if not start <= draw <= end:
            raise RuntimeError("Native draw timestamp is outside the measured process lifetime")
        fields["open"] = draw - start
    for line in result.stderr.splitlines():
        value, _, label = line.strip().partition(" ")
        label = label.strip()
        if label in ("maximum resident set size", "peak memory footprint"):
            fields[label] = int(value)
    return fields


def timings(values):
    ordered = sorted(values)
    return {
        "p50_ms": round(statistics.median(values) * 1000, 1),
        "p95_ms": round(ordered[math.ceil(.95 * len(values)) - 1] * 1000, 1),
        "max_ms": round(ordered[-1] * 1000, 1),
        "seconds": values,
    }


def benchmark(executable, fixture, branch, query, runs, scratch):
    library = scratch / fixture.stem
    book = measure(executable, "seed", library, fixture, branch)["seed"]
    with fixture.open("rb") as source:
        fingerprint = hashlib.file_digest(source, "sha256").hexdigest()
    if book != fingerprint:
        raise RuntimeError(f"Imported fingerprint disagrees with {fixture.name}")
    first_frames, turns, searches, resident, footprint = [], [], [], [], []
    for run in range(runs):
        with tempfile.TemporaryDirectory(dir=scratch) as temporary:
            clone = Path(temporary) / "Library"
            subprocess.run(["/bin/cp", "-cR", str(library), str(clone)], check=True)
            sample = measure(executable, "open", clone, book)
        first_frames.append(sample["open"])
        turns.append(float(sample["turn"]))
        resident.append(sample["maximum resident set size"])
        footprint.append(sample["peak memory footprint"])
        if (run + 1) % 10 == 0 or run + 1 == runs:
            print(f"{fixture.name}: {run + 1}/{runs} native starts", file=sys.stderr, flush=True)
    # Prepare the on-disk index once, then open a separate process for each timed query.
    indexed = measure(executable, "search", library, book, query)["indexed"]
    for _ in range(runs):
        sample = measure(executable, "search", library, book, query)
        if sample["indexed"] != indexed:
            raise RuntimeError(f"Index unit count changed for {fixture.name}")
        searches.append(float(sample["search"]))
    return {
        "bytes": fixture.stat().st_size, "sha256": fingerprint, "branch": branch,
        "startup": timings(first_frames), "first_turn": timings(turns), "indexed_search": timings(searches),
        "indexed_units": int(indexed), "max_rss_bytes": max(resident), "max_physical_footprint_bytes": max(footprint),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fixtures", type=Path)
    parser.add_argument("--runs", type=int, default=30)
    parser.add_argument("--ebook-convert", default="ebook-convert")
    parser.add_argument("--source-packages", type=Path)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")
    repo = Path(__file__).resolve().parent.parent
    source_packages = (args.source_packages or repo / ".build/SourcePackages").resolve()
    fixtures = args.fixtures.resolve()
    manifest = json.loads((fixtures / "fixtures.json").read_text())
    epub = fixtures / "reflow-10mib.epub"
    azw3 = fixtures / "kf8-30mib.azw3"
    for path in (epub, azw3):
        with path.open("rb") as stream:
            if hashlib.file_digest(stream, "sha256").hexdigest() != manifest["files"][path.name]["sha256"]:
                raise RuntimeError(f"Fixture hash does not match manifest for {path.name}")
    hardware, = json.loads(checked_output(["/usr/sbin/system_profiler", "SPHardwareDataType", "-json"]))["SPHardwareDataType"]
    report = {
        "source_commit": checked_output(["git", "rev-parse", "HEAD"], cwd=repo),
        "hardware": {key: hardware[key] for key in ("machine_model", "chip_type", "physical_memory") if key in hardware},
        "macos": checked_output(["sw_vers", "-productVersion"]),
        "ebook_convert": checked_output([args.ebook_convert, "--version"]).splitlines()[0],
        "starts_per_format": args.runs, "queries_per_format": args.runs, "query": manifest["search_query"],
        "file_cache": "preserved", "viewport_points": [940, 690], "results": {},
    }
    build_root = repo / ".build"
    build_root.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="reader-native-performance-", dir=build_root) as temporary:
        scratch = Path(temporary)
        worktree = scratch / "app"
        subprocess.run(["git", "worktree", "add", "--detach", str(worktree), "HEAD"], cwd=repo, check=True)
        try:
            probe = build(repo, worktree, scratch, source_packages)
            mobi6, hybrid = scratch / "legacy.mobi", scratch / "hybrid.mobi"
            for path, kind in ((mobi6, "old"), (hybrid, "both")):
                subprocess.run(
                    [args.ebook_convert, str(epub), str(path), "--mobi-file-type", kind, "--output-profile", "tablet"],
                    stdout=subprocess.DEVNULL, check=True,
                )
            for fixture, branch in ((epub, "epub"), (azw3, "kf8"), (mobi6, "mobi6"), (hybrid, "kf8")):
                report["results"][fixture.name] = benchmark(probe, fixture, branch, report["query"], args.runs, scratch)
        finally:
            subprocess.run(["git", "worktree", "remove", "--force", str(worktree)], cwd=repo, check=True)
    text = json.dumps(report, indent=2) + "\n"
    if args.output:
        args.output.write_text(text)
    else:
        print(text, end="")


if __name__ == "__main__":
    main()
