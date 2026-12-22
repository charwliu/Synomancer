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


def replace_once(path, marker, replacement):
    source = path.read_text()
    if source.count(marker) != 1:
        raise RuntimeError(f"Benchmark hook moved in {path.name}: {marker.strip()}")
    path.write_text(source.replace(marker, replacement, 1))


def instrument_ebooks(repo, worktree):
    reader = worktree / "Applications/Synomancer/Reader"
    replace_once(reader.parent / "SynomancerApp.swift", "@main\nenum SynomancerLauncher", "enum SynomancerLauncher")
    (reader / "ReaderNativePerformance.swift").write_bytes(
        (repo / "Tests/ReaderNativePerformance.swift").read_bytes()
    )
    replace_once(
        reader / "EBookPageView.swift",
        "            page?.draw(in: context, fillsPaper: fillsPaper)",
        "            if let page {\n"
        "                page.draw(in: context, fillsPaper: fillsPaper)\n"
        "                ReaderNativePerformance.didDraw(page)\n"
        "            }",
    )
    # The package cannot call the application's probe. Expose a flag only
    # in the temporary benchmark checkout, then inspect it after drawing.
    layout = worktree / "Libraries/SwiftEBook/Sources/EBookLayout/EBookLayout.swift"
    replace_once(
        layout,
        "public final class EBookLayout {",
        "public final class EBookLayout {\n    public private(set) var benchmarkDrewImage = false",
    )
    replace_once(
        layout,
        "        sampling.draw(image, in: placement.rect, context: context)",
        "        sampling.draw(image, in: placement.rect, context: context)\n"
        "        if Thread.isMainThread { benchmarkDrewImage = true }",
    )


def instrument_heavy_suite(reader):
    replace_once(
        reader / "ReaderPDFNavigation.swift",
        "final class ReaderPDFNavigationView: PDFView, ReaderPDFViewportRestoring {",
        "final class ReaderPDFNavigationView: PDFView, ReaderPDFViewportRestoring {\n"
        "    nonisolated override func drawPagePost(_ page: PDFPage, to context: CGContext) {\n"
        "        // PDFKit can finish its tile on a worker queue. This scan workload has no selection overlay.\n"
        "        ReaderNativePerformance.didDrawPDFPage(ObjectIdentifier(page), in: ObjectIdentifier(self))\n"
        "    }\n",
    )
    pdf = reader / "ReaderPDFView.swift"
    replace_once(
        pdf, "@State private var mode: PDFDisplayMode = .singlePageContinuous",
        "@State private var mode: PDFDisplayMode = .singlePage",
    )
    replace_once(
        pdf, "            pdfView.document = document",
        "            ReaderNativePerformance.attachPDF(pdfView) { turnWithArrow(true) }\n"
        "            pdfView.document = document",
    )
    replace_once(
        reader / "ReaderPDFRecognition.swift", "        try handler.perform([request])",
        "        ReaderNativePerformance.willRecognizePDFImage()\n        try handler.perform([request])",
    )


def build(repo, worktree, scratch, source_packages, *, heavy=False):
    instrument_ebooks(repo, worktree)
    if heavy:
        instrument_heavy_suite(worktree / "Applications/Synomancer/Reader")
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
    fields = {"turn": []}
    for line in result.stdout.splitlines():
        name, _, value = line.partition(" ")
        if name == "turn":
            fields[name].append(float(value))
        elif name in {"seed", "ready", "indexed", "search", "ocr", "ocr_pages", "ocr_cancel"}:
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


def benchmark(executable, fixture, branch, query, runs, scratch, turns_per_start=1):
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
            sample = measure(executable, "open", clone, book, turns_per_start)
        if len(sample["turn"]) != turns_per_start:
            raise RuntimeError(f"{fixture.name} drew {len(sample['turn'])} of {turns_per_start} page turns")
        first_frames.append(sample["open"])
        turns.extend(sample["turn"])
        resident.append(sample["maximum resident set size"])
        footprint.append(sample["peak memory footprint"])
        if (run + 1) % 10 == 0 or run + 1 == runs:
            print(f"{fixture.name}: {run + 1}/{runs} native starts", file=sys.stderr, flush=True)
    entry = {
        "bytes": fixture.stat().st_size, "sha256": fingerprint, "branch": branch,
        "startup": timings(first_frames), "first_turn": timings(turns[::turns_per_start]),
        "max_rss_bytes": max(resident), "max_physical_footprint_bytes": max(footprint),
    }
    if turns_per_start > 1:
        entry["page_turns"] = timings(turns)
        entry["turns_per_start"] = turns_per_start
    if query is not None:
        # Prepare the on-disk index once, then open a separate process for each timed query.
        indexed = measure(executable, "search", library, book, query)["indexed"]
        for _ in range(runs):
            sample = measure(executable, "search", library, book, query)
            if sample["indexed"] != indexed:
                raise RuntimeError(f"Index unit count changed for {fixture.name}")
            searches.append(float(sample["search"]))
        entry["indexed_search"] = timings(searches)
        entry["indexed_units"] = int(indexed)
    if branch == "scan-pdf":
        print(f"{fixture.name}: recognizing and cancelling scans", file=sys.stderr, flush=True)
        pages = 10
        recognition_times = []
        for _ in range(5):
            recognition = measure(executable, "ocr", library, book, pages)
            if int(recognition["ocr_pages"]) != pages:
                raise RuntimeError("Not all scan pages returned verified OCR")
            recognition_times.append(float(recognition["ocr"]))
        entry["ocr"] = {
            "pages_per_trial": pages, "elapsed": timings(recognition_times),
            "median_pages_per_second": pages / statistics.median(recognition_times),
        }
        cancellation = [float(measure(executable, "cancel-ocr", library, book)["ocr_cancel"]) for _ in range(5)]
        entry["ocr_cancellation"] = timings(cancellation)
    return entry


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fixtures", type=Path)
    parser.add_argument("--runs", type=int, default=30)
    parser.add_argument("--suite", choices=("ebooks", "heavy", "all"), default="ebooks",
                        help="Heavy measures a 500-page scan and six-page image EPUB, including OCR")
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
    scan = fixtures / "scan-500.pdf"
    images = fixtures / "large-images.epub"
    ebooks = args.suite in ("ebooks", "all")
    heavy = args.suite in ("heavy", "all")
    required = ([epub, azw3] if ebooks else []) + ([scan, images] if heavy else [])
    for path in required:
        with path.open("rb") as stream:
            if hashlib.file_digest(stream, "sha256").hexdigest() != manifest["files"][path.name]["sha256"]:
                raise RuntimeError(f"Fixture hash does not match manifest for {path.name}")
    hardware, = json.loads(checked_output(["/usr/sbin/system_profiler", "SPHardwareDataType", "-json"]))["SPHardwareDataType"]
    report = {
        "source_commit": checked_output(["git", "rev-parse", "HEAD"], cwd=repo),
        "hardware": {key: hardware[key] for key in ("machine_model", "chip_type", "physical_memory") if key in hardware},
        "macos": checked_output(["sw_vers", "-productVersion"]),
        "suite": args.suite, "starts_per_format": args.runs,
        "file_cache": "preserved", "viewport_points": [940, 690], "results": {},
    }
    if ebooks:
        report["ebook_convert"] = checked_output([args.ebook_convert, "--version"]).splitlines()[0]
        report["queries_per_format"] = args.runs
        report["query"] = manifest["search_query"]
    build_root = repo / ".build"
    build_root.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="reader-native-performance-", dir=build_root) as temporary:
        scratch = Path(temporary)
        checkout = scratch / "app"
        subprocess.run(["git", "clone", "--quiet", "--shared", str(repo), str(checkout)], check=True)
        probe = build(repo, checkout, scratch, source_packages, heavy=heavy)
        if ebooks:
            mobi6, hybrid = scratch / "legacy.mobi", scratch / "hybrid.mobi"
            for path, kind in ((mobi6, "old"), (hybrid, "both")):
                subprocess.run(
                    [args.ebook_convert, str(epub), str(path), "--mobi-file-type", kind, "--output-profile", "tablet"],
                    stdout=subprocess.DEVNULL, check=True,
                )
            for fixture, branch in ((epub, "epub"), (azw3, "kf8"), (mobi6, "mobi6"), (hybrid, "kf8")):
                report["results"][fixture.name] = benchmark(probe, fixture, branch, report["query"], args.runs, scratch)
        if heavy:
            for fixture, branch in ((scan, "scan-pdf"), (images, "fixed-images")):
                report["results"][fixture.name] = benchmark(probe, fixture, branch, None, args.runs, scratch, turns_per_start=4)
    text = json.dumps(report, indent=2) + "\n"
    if args.output:
        args.output.write_text(text)
    else:
        print(text, end="")


if __name__ == "__main__":
    main()
