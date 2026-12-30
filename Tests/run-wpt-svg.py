"""Run static WPT svg/ match pairs on Metal. Requires NumPy. See MVG DESIGN stage 421."""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import xml.etree.ElementTree as ET

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / ".build"
REVISION = "542a238f92a317d1c6bb0e4a172f8d75904b3435"
BASELINE = Path(__file__).with_name("wpt-svg-baseline.json")
SVG = "{http://www.w3.org/2000/svg}"
HTML = "{http://www.w3.org/1999/xhtml}"
LINK = HTML + "link"
TEST = "ResvgSuiteTests/testWPTStaticSVG"


def dimension(value, default):
    if value in (None, "100%"):
        return default
    if re.fullmatch(r"[0-9]{1,4}(?:px)?", value):
        size = int(value.removesuffix("px"))
        if 0 < size <= 2048:
            return size
    return None


# The pinned WPT template declares this face even on graphics-only pages.
# Ignore just this declaration during inventory, never edit the rendered input.
OPTIONAL_FACE = """@font-face {
      font-family: FreeSans;
      src: url("../fonts/FreeSans.woff") format("woff");
    }"""
FONT_UNIT = re.compile(rb"[0-9.](?:r?(?:em|ex|ch|cap|ic|lh))\b", re.I)


def exclusion(root, raw):
    if root.tag != SVG + "svg":
        return "non-svg"
    if b"{{" in raw or b"<?xml-stylesheet" in raw:
        return "server-or-stylesheet"
    for node in root.iter():
        tag = node.tag.split("}")[-1]
        if tag in ("script", "animate", "animateMotion", "animateTransform", "animateColor", "set",
                   "discard") or any(k.startswith("on") for k in node.attrib):
            return "dynamic"
        if tag in ("foreignObject", "base") or "reftest-wait" in node.get("class", "").split():
            return "document-context"
        if tag in ("text", "tspan", "textPath", "tref", "font", "glyph"):
            return "font"
        if node.tag == LINK:
            if node.get("rel") == "stylesheet":
                return "stylesheet"
            continue
        for key, value in node.attrib.items():
            if key.split("}")[-1] in ("href", "src") and not value.startswith("#"):
                return "external-resource"
        css = " ".join(node.attrib.values())
        if tag == "style":
            rules = "".join(node.itertext())
            if node.get("id") == "test-font" and not FONT_UNIT.search(raw):
                rules = rules.replace(OPTIONAL_FACE, "")
            css += " " + rules
        if re.search(r"@font-face", css, re.I):
            return "font-face"
        if re.search(r"@import|@keyframes|animation\s*:|transition\s*:|:hover|:active|:focus", css, re.I):
            return "dynamic-css"
        if any(not url.strip().strip("'\"").startswith("#")
               for url in re.findall(r"url\s*\((.*?)\)", css, re.I | re.S)):
            return "external-resource"
    return None


def inspect(raw):
    try:
        root = ET.fromstring(raw)
    except ET.ParseError:
        return [], None, "invalid-xml"
    links = [n.get("href", "") for n in root.iter(LINK) if n.get("rel") in ("match", "mismatch")]
    if not links and any(node.tag.split("}")[-1] == "link" and node.get("rel") == "match"
                         for node in root.iter()):
        return [], None, "non-xhtml-match"
    size = dimension(root.get("width"), 800), dimension(root.get("height"), 600)
    reason = exclusion(root, raw)
    if any(n.get("rel") == "mismatch" for n in root.iter(LINK)):
        reason = "mismatch"
    return links, size, reason or ("viewport" if None in size else None)


def select(folder):
    # Enumerate standalone SVG documents only. Never follow a link outside this inventory.
    docs = {}
    digest = hashlib.sha256()
    for path in sorted(folder.rglob("*.svg")):
        name = path.relative_to(folder).as_posix()
        if name.startswith("import/"):
            continue
        raw = path.read_bytes()
        digest.update(name.encode() + b"\0" + hashlib.sha256(raw).digest())
        docs[name] = inspect(raw)
    pairs, excluded = {}, {}
    for name, (links, size, reason) in docs.items():
        if not links:
            if reason == "non-xhtml-match":
                excluded[name] = reason
            continue
        if not reason and len(links) != 1:
            reason = "multiple-references"
        ref = os.path.normpath(os.path.join(os.path.dirname(name), links[0]))
        if not reason:
            if ref not in docs:
                reason = "missing-or-non-svg-reference"
            else:
                chain, _, problem = docs[ref]
                if problem or chain:
                    reason = "reference-" + (problem or "chain")
        if reason:
            excluded[name] = reason
        else:
            pairs[name] = ref
    return digest.hexdigest(), pairs, excluded, docs


def prepare(folder, run):
    digest, pairs, excluded, docs = select(folder)
    names = sorted(set(pairs) | set(pairs.values()))
    jobs = [dict(source=(folder / name).as_uri(), width=docs[name][1][0], height=docs[name][1][1])
            for name in names]
    print(run, len(docs), "SVG files", len(pairs), "pairs", len(jobs), "jobs", digest, flush=True)
    print(Counter(excluded.values()), flush=True)
    unpaired = {name: reason or "no-link" for name, (_, _, reason) in docs.items()
                if name not in pairs and name not in excluded}
    print("Without comparison link (includes references)", Counter(unpaired.values()), flush=True)
    (run / "unpaired.json").write_text(json.dumps(unpaired, indent=2))
    for key, value in (("jobs", jobs), ("pairs", pairs), ("excluded", excluded)):
        (run / (key + ".json")).write_text(json.dumps(value, indent=2))
    return digest, pairs, {name: (run / str(i), docs[name][1]) for i, name in enumerate(names)}


def render(run, ipad, skip, package):
    env = os.environ.copy()
    env[("TEST_RUNNER_" if ipad else "") + "MVG_WPT_MANIFEST"] = str(run / "jobs.json")
    if ipad:
        cmd = ["xcodebuild", "-scheme", "MVG-Package", "-configuration", "Release", "ENABLE_TESTABILITY=YES",
               "-destination", "platform=iOS Simulator,id=" + ipad, "-derivedDataPath",
               str(BUILD / "DerivedData/MVGWPT421"), "-jobs", "6", "test-without-building" if skip else "test",
               "-only-testing:SVGRendererTests/" + TEST]
    else:
        cmd = ["swift", "test", "--scratch-path", str(BUILD / "MVGResvg"), "-c", "release",
               "--filter", TEST] + (["--skip-build"] if skip else [])
    with (run / "run.log").open("w") as log:
        subprocess.run(cmd, cwd=package, stdout=log, stderr=subprocess.STDOUT, env=env, check=True)


def measure(a, b):
    delta = np.abs(a.astype(np.int32) - b.astype(np.int32))
    peak = delta.max(axis=2)
    return dict(absolute=int(delta.sum()), outliers=int((peak > 32).sum()), different=int((peak > 0).sum()),
                alpha=int(delta[:, :, 3].sum()), peak=int(peak.max()))


def within_limits(metrics, pixels):
    return metrics["absolute"] / (4 * pixels) < 3 and metrics["outliers"] / pixels < .055


def compare_images(a, b):
    if a.shape == b.shape:
        metrics = measure(a, b)
        return within_limits(metrics, a.shape[0] * a.shape[1]), metrics
    # Compare on the union canvas at the original pixel scale and origin.
    # Never dilute an error by counting extra transparent pixels in the denominator.
    height, width = max(a.shape[0], b.shape[0]), max(a.shape[1], b.shape[1])

    def extend(image):
        return np.pad(image, ((0, height - image.shape[0]), (0, width - image.shape[1]), (0, 0)))

    metrics = measure(extend(a), extend(b))
    return metrics["different"] == 0, metrics


def verify_geometry(name, image):
    # Independent checks on native readbacks. Identical blank pages must not pass.
    if name in ("geometry/reftests/ellipse-005.svg", "geometry/reftests/ellipse-006.svg"):
        y, x = np.ogrid[:image.shape[0], :image.shape[1]]
        dx, dy = np.abs(x + .5 - 204), np.abs(y + .5 - 56)
        inside = (dx + .5)**2 + (dy + .5)**2 <= 65**2
        outside = np.maximum(dx - .5, 0)**2 + np.maximum(dy - .5, 0)**2 >= 65**2
        # Edge coverage is compared byte-for-byte against the original circle.
        if (not inside.any() or np.any(image[inside] != [0, 0, 255, 255]) or
                np.any(image[outside]) or np.any(image[:, :, :2]) or
                not np.array_equal(image[:, :, 2], image[:, :, 3])):
            raise ValueError("Unexpected blue disk coverage: " + name)
    elif name in ("struct/reftests/nested-svg-through-display-contents.svg",
                  "struct/reftests/use-svg-inline-css.svg",
                  "struct/reftests/use-symbol-inline-css-001.svg",
                  "struct/reftests/use-symbol-inline-css-002.svg",
                  "struct/reftests/use-symbol-inline-css-003.svg"):
        expected = np.zeros_like(image)
        expected[:100, :100] = [0, 128, 0, 255]
        if min(image.shape[:2]) < 100 or not np.array_equal(image, expected):
            raise ValueError("Unexpected green rectangle coverage: " + name)


def compare(pairs, jobs):
    results = {}
    for name, ref in pairs.items():
        images, errors = [], {}
        for side, filename in (("test", name), ("reference", ref)):
            stem, (w, h) = jobs[filename]
            error = stem.with_suffix(".error")
            if error.exists():
                errors[side] = error.read_text().splitlines()[0]
            else:
                images.append(np.fromfile(stem.with_suffix(".rgba"), np.uint8).reshape(h, w, 4))
        if errors:
            results[name] = dict(status="error", errors=errors)
            continue
        ok, metrics = compare_images(*images)
        if ok and images[0].shape != images[1].shape:
            for image in images:
                verify_geometry(name, image)
        results[name] = dict(status="match" if ok else "difference", **metrics)
    return results


# git ls-tree REVISION svg. Fetch this tree directly instead of cloning all WPT history.
TREE = "e6c4837cfcee26f0f66de91d7d4dc57e1e3da73c"
DIGEST = "d855983b654acccd73d4630e5f95bd03148c1ab4885fb95abf0da406c82b5550"


def fetch():
    # Only write a new cache, never restore over a supplied checkout.
    target = Path(tempfile.mkdtemp(dir=BUILD, prefix="wpt-source-")) / "svg"
    target.mkdir()
    for args in (["init", "-q"], ["fetch", "--no-tags", "--depth=1",
                 "https://github.com/web-platform-tests/wpt.git", TREE],
                 ["restore", "--source=" + TREE, "--worktree", "--", ".", ":!import"]):
        subprocess.run(["git", *args], cwd=target, check=True)
    return target


def diagnosis(name):
    # Reviewed families at this revision. These labels never change acceptance.
    if name in ("painting/marker-007.svg", "painting/marker-008.svg"):
        return "marker-rounding"
    for prefix, group in (
        ("painting/reftests/paint-fill-", "css-color-4"),
        ("styling/nested-svg-sizing", "nested-svg-sizing"),
        ("coordinate-systems/viewBox-zero-", "zero-viewBox"),
        ("path/property/", "css-d"),
        ("path/bearing/", "bearing"),
        ("render/order/z-index.", "z-index"),
        ("painting/reftests/marker-units-", "non-scaling-marker"),
        ("painting/reftests/paint-context-", "context-currentColor"),
        ("pservers/reftests/radialgradient-basic-003.", "negative-fr"),
        ("pservers/reftests/radialgradient-fully-overlapping.", "coincident-circles"),
        ("pservers/reftests/", "paint-transform"),
        ("painting/", "marker-orientation"),
        ("path/distance/", "pathLength"),
        ("shapes/line-dasharray.", "dash"),
        ("struct/reftests/use-encoding.", "use-fragment"),
        ("struct/reftests/use-inheritance", "use-inheritance"),
        ("struct/reftests/inner-svg-css-transform.", "css-transform"),
        ("styling/render/transform.", "css-transform"),
    ):
        if name.startswith(prefix):
            return group
    return "unclassified"


def regressions(before, after):
    if set(before) != set(after):
        raise ValueError("WPT case inventory changed")
    failures = []
    for name, old in before.items():
        new = after[name]
        if old["status"] == "error":
            worse = new["status"] == "error" and old["errors"] != new["errors"]
        else:
            worse = (new["status"] == "error" or
                     (old["status"] == "match" and new["status"] != "match") or
                     any(new[key] > old[key] for key in ("absolute", "outliers", "alpha", "different", "peak")))
        if worse:
            failures.append(name)
    return failures


def selection_digest(pairs, jobs):
    records = [(name, ref, jobs[name][1], jobs[ref][1]) for name, ref in pairs.items()]
    return hashlib.sha256(json.dumps(records).encode()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--svg", type=Path, help="Pinned WPT svg directory. Defaults to a local cache.")
    parser.add_argument("--ipad", help="iPad simulator UDID")
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--package", type=Path, default=ROOT / "Libraries/MVG")
    parser.add_argument("--inventory", action="store_true")
    args = parser.parse_args()
    BUILD.mkdir(exist_ok=True)
    folder = args.svg.resolve() if args.svg else BUILD / ("wpt-" + REVISION) / "svg"
    if not args.svg and not folder.exists():
        source = fetch()
        if select(source)[0] != DIGEST:
            raise SystemExit("Unexpected WPT download")
        folder.parent.mkdir(exist_ok=True)
        source.rename(folder)
        source.parent.rmdir()
    run = Path(tempfile.mkdtemp(dir=BUILD, prefix="wpt-ipad-" if args.ipad else "wpt-mac-"))
    digest, pairs, jobs = prepare(folder, run)
    if digest != DIGEST:
        raise SystemExit("WPT svg inventory or source bytes differ from " + REVISION)
    selection = selection_digest(pairs, jobs)
    header = dict(revision=REVISION, digest=digest, selection=selection)
    baseline = json.loads(BASELINE.read_text())
    if any(baseline[k] != v for k, v in header.items()) or set(pairs) != set(baseline["cases"]):
        raise SystemExit("WPT inputs, references or viewports changed")
    if args.inventory:
        return
    render(run, args.ipad, args.skip_build, args.package)
    results = compare(pairs, jobs)
    # Emit a candidate in the run directory only. Never rewrite the checked-in baseline.
    write_report(run / "results.json", header, results)
    check(run, baseline["cases"], results)


def write_report(path, header, results):
    # One line per pair keeps changes to the numerical baseline reviewable.
    with path.open("w") as out:
        print("{", file=out)
        for key, value in header.items():
            print(f'  "{key}": "{value}",', file=out)
        print('  "cases": {', file=out)
        print(",\n".join("    " + json.dumps(k) + ": " + json.dumps(v) for k, v in results.items()), file=out)
        print("  }\n}", file=out)


def check(run, cases, results):
    groups = {name: diagnosis(name) for name, row in results.items() if row.get("different") != 0}
    (run / "diagnosis.json").write_text(json.dumps(groups, indent=2))
    print(Counter(r["status"] for r in results.values()), "exact", sum(r.get("different") == 0 for r in results.values()))
    for status in ("error", "difference", "match"):
        print(status, "non-identical", Counter(group for name, group in groups.items()
                                               if results[name]["status"] == status))
    failed = regressions(cases, results)
    if failed:
        raise SystemExit("WPT regressions: " + ", ".join(failed))


if __name__ == "__main__":
    main()
