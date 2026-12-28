#!/usr/bin/env python3
"""Survey the approved static subset of W3C SVG 1.1 Second Edition."""
import argparse
from collections import Counter
import gzip
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / ".build"
ARCHIVE = BUILD / "W3C_SVG_11_TestSuite.tar.gz"
URL = "https://www.w3.org/Graphics/SVG/Test/20110816/archives/" + ARCHIVE.name
SHA = "b5f46cca1ad79b670f9179770b2366c57efd5c671d084144090feab4b7ff1030"
FONTS = BUILD / "resvg-test-suite"
REV = "d8e064337faf01bc5a9579187a56dbdbe3eacc72"
TEST = "ResvgSuiteTests/testW3CStaticImages"


def exclude(name, data):
    if name.startswith("animate-"):
        return "animation"
    if name.startswith("fonts-"):
        return "svg-fonts"
    if name.startswith(("interact-", "text-tselect-")) or (
            name.startswith("linking-") and name != "linking-a-10-f.svg") or name in {
            "struct-frag-05-t.svg", "styling-css-06-b.svg"}:
        return "interaction"
    xml = re.sub(rb"<!--.*?-->", b"", data, flags=re.S)
    if name.startswith(("script-", "struct-dom-", "coords-dom-")) or re.search(
            rb"<(?:[\w.-]+:)?script\b|\son[a-z]+\s*=", xml):
        return "script-dom"
    if re.search(rb"<(?:[\w.-]+:)?(?:animate\w*|set|discard)\b", xml):
        return "animation"
    return None


def prepare(folder, fetch):
    if fetch and not ARCHIVE.exists():
        with urllib.request.urlopen(URL, timeout=90) as response:
            data = response.read()
        if hashlib.sha256(data).hexdigest() != SHA:
            raise SystemExit("Unexpected W3C download")
        ARCHIVE.write_bytes(data)
    if not ARCHIVE.exists() or hashlib.sha256(ARCHIVE.read_bytes()).hexdigest() != SHA:
        raise SystemExit(f"Missing or changed {ARCHIVE}, use --fetch with a clean cache")
    if fetch and not FONTS.exists():
        subprocess.run(["git", "clone", "https://github.com/linebender/resvg-test-suite.git", str(FONTS)], check=True)
        subprocess.run(["git", "-C", str(FONTS), "checkout", "--detach", REV], check=True)

    def git(*args):
        return subprocess.check_output(["git", "-C", str(FONTS), *args], text=True).strip()
    if not FONTS.exists() or git("rev-parse", "HEAD") != REV or git("status", "--porcelain", "--ignored", "--", "fonts"):
        raise SystemExit(f"Need clean resvg fonts at {REV}, use --fetch for a missing checkout")
    root = folder / "fixtures"
    approved, sources, resources = set(), [], []
    with tarfile.open(ARCHIVE, "r|gz") as archive:
        for member in archive:
            path = Path(member.name)
            if not member.isfile() or ".." in path.parts:
                continue
            if path.parent == Path("harness/htmlObjectApproved") and path.suffix == ".html" and path.stem != "index":
                approved.add(path.stem)
            if path.parts[0] not in ("svg", "png", "images", "resources"):
                continue
            target = root / path
            target.parent.mkdir(parents=True, exist_ok=True)
            with target.open("wb") as output:
                shutil.copyfileobj(archive.extractfile(member), output)
            if path.parent == Path("svg") and path.suffix in (".svg", ".svgz"):
                sources.append(path)
            if path.parts[0] in ("images", "resources"):
                resources.append(str(path))
    cases, excluded = [], {}
    for path in sorted(sources):
        if not (root / "png" / (path.stem + ".png")).is_file():
            raise SystemExit(f"Missing PNG for {path}")
        data = (root / path).read_bytes()
        reason = "unapproved"
        if path.stem in approved:
            reason = exclude(path.name, gzip.decompress(data) if path.suffix == ".svgz" else data)
        if reason:
            excluded[path.name] = reason
        else:
            cases.append(path.name)
    if len(sources) != 526 or len(excluded) != 254 or len(approved) != 433 or len(cases) != 272:
        raise SystemExit("Unexpected W3C inventory")
    fonts = sorted(f.as_uri() for f in (FONTS / "fonts").glob("*.ttf"))
    manifest = folder / "manifest.json"
    manifest.write_text(json.dumps(dict(root=root.as_uri(), cases=cases, resources=resources, fonts=fonts)))
    (folder / "excluded.json").write_text(json.dumps(excluded, indent=2))
    print(folder, len(cases), Counter(excluded.values()), flush=True)
    return manifest, cases


def classify(row):
    """Diagnostic leads, not alternate pixel verdicts."""
    name = row["name"]
    status = row["status"]
    if status == "parse":
        if name.endswith(".svgz"):
            return "svgz-input"
        return "dtd-attlist" if name in {"text-tref-02-b.svg", "text-tref-03-b.svg"} else status
    if status == "scene":
        if name.startswith("text-altglyph-"):
            return "altGlyph"
        if name in {"struct-image-05-b.svg", "struct-use-04-b.svg", "struct-use-05-b.svg", "text-tref-01-b.svg"}:
            return "external-svg-doctype"
        return "xml-base" if name == "struct-image-07-t.svg" else status
    if status != "difference":
        return status
    if row["alphaMean"] > 128 and row["meanOnWhite"] < row["mean"] / 4:
        return "matte"
    if name in ("color-prop-04-t.svg", "struct-cond-02-t.svg"):
        return "environment"
    if name.startswith("text-"):
        return "font-layout"
    if row.get("outlierShareNearText", 0) > 0.5:
        return "label-region"
    return {
        "filters": "filter", "pservers": "paint-server", "masking": "clip-mask",
        "painting": "paint-stroke", "paths": "geometry", "shapes": "geometry",
        "coords": "viewport", "styling": "style-color", "color": "style-color",
        "render": "compositing",
    }.get(name.split("-")[0], "structure-resource")


def check_baseline(cases, rows, baseline):
    expected = {name: status for status, names in baseline.items() for name in names}
    if Counter(name for names in baseline.values() for name in names) != Counter(cases):
        raise ValueError("Baseline and static inventory disagree")
    failures = []
    for row in rows:
        before, now = expected[row["name"]], row["status"]
        if now != before and now != "match" and not (now == "difference" and before in ("scene", "parse")):
            failures.append((row["name"], row["backend"], before, now))
    return failures


def report(folder, cases, rows):
    for row in rows:
        row["triage"] = classify(row)
    (folder / "results.json").write_text(json.dumps(rows, indent=2))
    for backend in ("system", "metal"):
        selected = [r for r in rows if r["backend"] == backend]
        print(backend, Counter(r["status"] for r in selected), Counter(r["triage"] for r in selected))
    baseline = json.loads(Path(__file__).with_name("w3c-svg11-baseline.json").read_text())
    failures = check_baseline(cases, rows, baseline)
    if failures:
        raise SystemExit(f"W3C status regressions: {failures}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument("--ipad", metavar="SIMULATOR_UDID")
    parser.add_argument("--inventory", action="store_true")
    parser.add_argument("--skip-build", action="store_true")
    args = parser.parse_args()
    platform = "ipad" if args.ipad else "mac"
    BUILD.mkdir(exist_ok=True)
    folder = Path(tempfile.mkdtemp(prefix=f"w3c11-{platform}-", dir=BUILD))
    manifest, cases = prepare(folder, args.fetch)
    if args.inventory:
        return
    env = os.environ.copy()
    env[("TEST_RUNNER_" if args.ipad else "") + "MVG_W3C_MANIFEST"] = str(manifest)
    if args.ipad:
        cmd = ["xcodebuild", "-scheme", "MVG-Package", "-configuration", "Release", "ENABLE_TESTABILITY=YES",
               "-destination", f"platform=iOS Simulator,id={args.ipad}", "-derivedDataPath",
               str(BUILD / "DerivedData/MVGResvg"), "-jobs", "6", "test-without-building" if args.skip_build else "test",
               "-only-testing:SVGRendererTests/" + TEST]
    else:
        cmd = ["swift", "test", "--scratch-path", str(BUILD / "MVGResvg"), "-c", "release",
               "--filter", TEST] + (["--skip-build"] if args.skip_build else [])
    log = folder / "run.log"
    with log.open("w") as output:
        run = subprocess.run(cmd, cwd=ROOT / "Libraries/MVG", env=env, stdout=output, stderr=subprocess.STDOUT)
    rows = [json.loads(line.split("W3C_RESULT ", 1)[1]) for line in log.read_text(errors="replace").splitlines()
            if "W3C_RESULT " in line]
    if run.returncode or Counter((r["name"], r["backend"]) for r in rows) != Counter(
            (name, api) for name in cases for api in ("system", "metal")):
        raise SystemExit(f"Incomplete results, see {log}")
    report(folder, cases, rows)


if __name__ == "__main__":
    main()
