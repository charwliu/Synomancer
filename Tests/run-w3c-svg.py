#!/usr/bin/env python3
"""Survey the approved static subset of W3C SVG 1.1 Second Edition."""
import argparse
from collections import Counter
import csv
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
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / ".build"
ARCHIVE = BUILD / "W3C_SVG_11_TestSuite.tar.gz"
URL = "https://www.w3.org/Graphics/SVG/Test/20110816/archives/" + ARCHIVE.name
SHA = "b5f46cca1ad79b670f9179770b2366c57efd5c671d084144090feab4b7ff1030"
FONTS = BUILD / "resvg-test-suite"
REV = "d8e064337faf01bc5a9579187a56dbdbe3eacc72"
TESTS = ["ResvgSuiteTests/testW3CScenes", "ResvgSuiteTests/testW3CStaticImages",
         "ResvgSuiteTests/testSVG11PaintBlurSubregion"]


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


# Each entry describes a probe's scope, never a whole-image exemption.
SCENE_PROBES = {
    "text-altglyph-01-b": "smile and frown alternates and SS ligature advance",
    "text-intro-01-t": "seven multilingual lines in logical and visual order",
    "text-intro-04-t": "seven multilingual lines in logical and visual order",
    "text-intro-02-b": "RTL anchor and logical clusters in normal and override order",
    "text-intro-03-b": "Chinese and Japanese column order, glyph axes and advances with Arial Unicode MS",
    "text-intro-05-t": "RTL edge and raw Amiri glyph positions",
    "text-intro-09-b": "RTL anchor and logical clusters in normal and override order",
    "text-fonts-01-t": "listed and generic faces, advances and inherited size",
    "text-fonts-203-t": "ZC regular face advance under a bold parent",
    "text-fonts-02-t": "relative and absolute weight face and advance pairs",
    "text-align-06-b": "vertical baseline deltas and restoration across four columns",
    "text-text-03-b": "nine explicit text origins across two font sizes",
    "text-text-01-b": "SVGFreeSans positions for natural, spaced and scaled text",
    "text-path-01-b": "straight path percentage origin",
    "text-path-02-b": "visible glyphs after signed path offsets",
    "text-align-04-b": "styled spans, tref and path origins and advances",
    "text-align-03-b": "SVGFreeSans pair adjustments, advances and three anchor origins",
    "text-tspan-01-b": "FreeSerif advances, inherited em offset and cumulative baselines",
    "text-spacing-01-b": "six rows of glyph advances and signed letter and word spacing",
    "text-deco-01-b": "declaring element fill and stroke on closed underline bands",
    "text-text-08-b": "independent text fill, stroke and group opacity",
    "text-align-02-b": "SVGFreeSansASCII glyph IDs, advances and script baselines",
    "shapes-polyline-02-t": "six equivalent open paths",
    "shapes-polygon-02-t": "six equivalent closed paths",
    "paths-data-19-f": "six paired centerlines and widths",
    "struct-cond-03-t": "SVGDOM and BasicText branches",
    "styling-css-04-f": "18 cascaded cell colors",
}
PIXEL_PROBES = {
    "pservers-grad-13-b": "16 radial gradients over fractional stripe fills and outlines, cropped replay",
    "masking-path-04-b": "bitmap sampling and translated text clip coverage",
    "coords-viewattr-03-b": "six equal RGBA figures, analytic even-odd interiors and cropped replay",
    "filters-overview-01-b": "both paint panels against separable Gaussian RGBA coverage",
    "painting-marker-03-f": "26 royalblue centers per row, identical RGBA rows, analytic sloped edges and cropped replay",
    "painting-marker-04-f": "no blue centers above, 26 below",
    "pservers-grad-21-b": "three ellipse bounds and paired radial gradient samples",
    "struct-group-03-t": "inherited and explicit property rows",
    "painting-render-01-b": "default versus sRGB and linearRGB gradient bands",
    "painting-render-02-b": "seven gray panels, sRGB and linearRGB source-over, inherited space and cropped replay",
    "text-text-11-t": "four cardinal rotations against explicit matrices",
    "text-intro-01-t": "seven lines replayed with the active fonts",
    "text-intro-04-t": "seven lines and Yiddish marks replayed with the active fonts",
    "text-intro-02-b": "RTL edge against explicit midpoint",
    "text-intro-03-b": "extended viewport crop and offscreen ink with Arial Unicode MS",
    "text-intro-05-t": "RTL midpoint and direct HarfBuzz Arabic mark replay",
    "text-intro-09-b": "RTL edge against explicit midpoint",
    "text-fonts-01-t": "absolute group size against inherited 2em",
    "text-fonts-203-t": "ZC relative weights against explicit 700 and 400",
    "text-fonts-02-t": "relative weights against explicit 700 and 400",
    "text-text-03-b": "absolute positions against equivalent root-relative expressions",
    "text-text-01-b": "textLength against explicit dx lists and horizontal scaling",
    "text-path-01-b": "percentage offset against font-relative distance and dy against baseline shift",
    "text-path-02-b": "signed dx and startOffset against mixed lengths",
    "text-align-04-b": "explicit start coordinates, literal reference text and path offset",
    "text-align-03-b": "end and middle anchors against explicit start coordinates",
    "text-tspan-01-b": "relative tspan offsets against explicit x and y positions",
    "text-spacing-01-b": "explicit relative glyph positions against spacing properties",
    "text-deco-01-b": "underline interior and outline coverage across tspan overrides",
    "text-text-08-b": "premultiplied RGBA from isolated opaque glyph masks",
    "text-align-02-b": "horizontal scripts against explicit dy",
    "text-align-06-b": "vertical scripts against explicit dx and root-relative shifts",
    "paths-data-19-f": "paired stroke coverage",
    "struct-cond-03-t": "two branch interiors",
    "styling-css-04-f": "18 cell centers",
    "painting-stroke-06-t": "dash intervals",
    "filters-blend-01-b": "blend bands",
    "filters-color-01-b": "matrix bands",
    "filters-composite-02-b": "Porter-Duff",
    "filters-composite-03-f": "arithmetic",
    "filters-comptran-01-b": "transfer",
    "filters-displace-01-f": "checker displacement",
    "filters-light-02-f": "distant lighting",
    "filters-morph-01-f": "morphology",
    "filters-turb-01-f": "octaves",
    "filters-turb-02-f": "seeds",
}


def difference_evidence(rows):
    """Report diagnostic signals separately from scene and pixel probe coverage."""
    evidence = []
    for row in rows:
        if row["status"] != "difference":
            continue
        key = Path(row["name"]).stem
        lead = classify(row)
        if key == "struct-cond-03-t":
            lead = "profile-branch"
        elif key.startswith("text-") and lead != "matte":
            if key.startswith(("text-fonts-", "text-intro-", "text-altglyph-")):
                lead = "font-selection-shaping"
            elif key.startswith(("text-deco-", "text-text-03-", "text-text-08-")):
                lead = "text-decoration-opacity"
            else:
                lead = "text-position-spacing"
        evidence.append({
            "name": row["name"], "lead": lead,
            "sceneProbe": SCENE_PROBES.get(key), "pixelProbe": PIXEL_PROBES.get(key),
            "alphaMean": row["alphaMean"], "mean": row["mean"],
            "meanOnWhite": row["meanOnWhite"], "outliers": row["outliers"],
            "outlierShareNearText": row.get("outlierShareNearText"),
        })
    return sorted(evidence, key=lambda item: item["name"])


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


def text_evidence(lines, cases):
    """Keep actual glyph selection and local positions separate from PNG verdicts."""
    expected = {name for name in cases if name.startswith("text-")}
    records = {}
    for line in lines:
        if "W3C_TEXT " not in line:
            continue
        record = json.loads(line.split("W3C_TEXT ", 1)[1])
        if len(record) != 1 or records.keys() & record.keys():
            raise ValueError("Duplicate or malformed W3C glyph record")
        records.update(record)
    if records.keys() != expected:
        raise ValueError("Incomplete W3C text diagnostics")
    return records


IGNORED = {"text-fonts-202-t.svg": "Optional ZalamanderCaps comparison"}
GENERIC = {"serif": "noto serif", "sans-serif": "noto sans",
           "monospace": "noto mono", "system-ui": "noto sans"}


def font_choice(cluster):
    if 0 in cluster["glyphs"]:
        return "missing-glyph"
    if not cluster["glyphs"]:
        return "no-glyph"
    if cluster["outline"]:
        return "svg-outline"
    names = {name.lower() for name in cluster["names"]}
    for index, family in enumerate(cluster["requested"]):
        key = family.lower()
        if GENERIC.get(key, key) in names:
            if key in GENERIC:
                return "generic-fallback" if index else "generic"
            return "listed-fallback" if index else "primary"
    return "unlisted-fallback" if cluster["requested"] else "default"


def font_evidence(folder, cases):
    """One row per Unicode scalar, retaining the complete shaped cluster."""
    summary = {}
    with (folder / "font-characters.csv").open("w", encoding="utf-8-sig", newline="") as output:
        csv_rows = csv.writer(output)
        csv_rows.writerow(["case", "fragment", "scalarIndex", "character", "codePoint", "clusterStart",
                           "clusterEnd", "requested", "faceNames", "glyphIDs", "selection"])
        for name in cases:
            counts = Counter()
            clusters = json.loads((folder / "font-trace" / (name + ".json")).read_text())
            for cluster in clusters:
                start, end = cluster["start"], cluster["end"]
                if end - start != len(cluster["scalars"]):
                    raise ValueError(f"Invalid cluster range in {name}")
                choice = font_choice(cluster)
                for index, value in enumerate(cluster["scalars"], start):
                    counts[choice] += 1
                    csv_rows.writerow([name, cluster["fragment"], index, chr(value), f"U+{value:04X}",
                                       start, end, "|".join(cluster["requested"]), "|".join(cluster["names"]),
                                       "|".join(map(str, cluster["glyphs"])), choice])
            summary[name] = dict(counts)
    (folder / "font-summary.json").write_text(json.dumps(summary, indent=2))
    print("font trace", len(summary), "cases,", sum(bool(s) for s in summary.values()), "with text")


WEBKIT_CASES = {f"text-intro-0{i}-t.svg" for i in (5, 6, 7)}


def browser_references(folder):
    output = folder / "webkit"
    font = FONTS / "fonts" / "Amiri-Regular.ttf"
    subprocess.run(["swift", str(Path(__file__).with_name("w3c-webkit.swift")),
                    str(folder / "fixtures"), str(font), str(output)], check=True, timeout=90)
    paths = {name: output / (Path(name).stem + ".png") for name in sorted(WEBKIT_CASES)}
    hashes = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in [font, *paths.values()]}
    (output / "hashes.json").write_text(json.dumps(hashes, indent=2))
    return {name: path.as_uri() for name, path in paths.items()}


LANGUAGE_CASE = "text-intro-01-t.svg"


def uses_amiri_fallback(clusters):
    body = [c for c in clusters if any(0x600 <= v <= 0x6FF for v in c["scalars"])]
    return bool(body) and all(font_choice(c) == "unlisted-fallback" and
                              "amiri-regular" in c["names"] for c in body)


def review_criteria(folder, rows, group):
    """Bind manual passCriteria findings to the exact output inspected.

    The archive is pinned. A changed render invalidates the review, even if
    the PNG metrics improve. Never infer compliance from a new pixel dump.
    """
    notes = json.loads(Path(__file__).with_name(f"w3c-svg11-{group}-criteria.json").read_text())
    by_name = {r["name"]: r for r in rows}
    evidence = {}
    for name, note in notes.items():
        row = by_name[name]
        source = ET.parse(folder / "fixtures" / "svg" / name)
        criterion, = source.findall(".//{http://www.w3.org/2000/02/svg/testsuite/description/}passCriteria")
        text = " ".join(" ".join(criterion.itertext()).split())
        data = (folder / "font-trace" / (name + ".rgba")).read_bytes()
        trace = json.loads((folder / "font-trace" / (name + ".json")).read_text())
        if not text or (group == "text" and not trace) or row["status"] not in ("match", "difference"):
            raise ValueError(f"Incomplete {group} review: {name}")
        digest = hashlib.sha256(data).hexdigest()
        # A review covers both the inspected pixels and the wording it evaluated.
        reviewed = digest in note["reviewedRGBA"] and note.get("reviewedCriteria", text) == text
        verdict = note["verdict"] if reviewed else "changed"
        # A pending case has no semantic exemption. If it now meets the
        # original PNG gate, report that directly without reusing old notes.
        if group == "graphics" and note["verdict"] == "pending" and row["status"] == "match":
            verdict = "match"
        evidence[name] = dict(passCriteria=text, category=note["category"], review=note["review"] if reviewed else None,
                              rgbaSHA256=digest, pngStatus=row["status"],
                              faces=sorted({c["names"][0] for c in trace if c["names"]}),
                              verdict=verdict)
    (folder / f"{group}-criteria.json").write_text(json.dumps(evidence, indent=2, ensure_ascii=False))
    print(group, "passCriteria", Counter(item["verdict"] for item in evidence.values()))
    return evidence


def review_text(folder, rows):
    return review_criteria(folder, rows, "text")


def acceptance_rows(rows, lines, folder, reviews=None):
    """Keep the PNG measurement separate from the W3C criteria."""
    if sum(line.rstrip().endswith("W3C_LANGUAGE_LINES 7") for line in lines) != 1:
        raise ValueError("Missing or duplicate multilingual rendering check")
    accepted = []
    for row in rows:
        if reviews and reviews.get(row["name"], {}).get("verdict") == "pass":
            accepted.append(dict(row, pngStatus=row["status"], status="pass", criterion="passCriteria"))
        elif row["name"] == LANGUAGE_CASE:
            if row["status"] not in ("match", "difference"):
                raise ValueError("Multilingual text did not render")
            accepted.append(dict(row, pngStatus=row["status"], status="pass", criterion="seven-lines"))
        elif row["name"] in WEBKIT_CASES:
            name = row["name"]
            clusters = json.loads((folder / "font-trace" / (name + ".json")).read_text())
            if not uses_amiri_fallback(clusters):
                accepted.append(row)
                continue
            if row["status"] not in ("match", "difference") or "webkitMatch" not in row:
                raise ValueError(f"Missing WebKit comparison for {name}")
            accepted.append(dict(row, pngStatus=row["status"], criterion="webkit-amiri",
                                 status="pass" if row["webkitMatch"] == 1 else "difference"))
        else:
            accepted.append(row)
    return accepted


# Protect the remaining named-font PNG matches from the previous survey.
REQUESTED_MATCHES = {"filters-comptran-01-b.svg", "filters-overview-01-b.svg", "pservers-grad-21-b.svg", "coords-units-03-b.svg", "filters-composite-02-b.svg",
                     "filters-example-01-b.svg", "painting-fill-02-t.svg",
                     "text-fonts-02-t.svg"}


def report(folder, cases, rows, *, lines, requested=False):
    for row in rows:
        row["triage"] = classify(row)
    (folder / "results.json").write_text(json.dumps(rows, indent=2))
    ignored = [dict(r, reason=IGNORED[r["name"]]) for r in rows if r["name"] in IGNORED]
    (folder / "ignored.json").write_text(json.dumps(ignored, indent=2))
    print("ignored", [r["name"] for r in ignored])
    rows = [r for r in rows if r["name"] not in IGNORED]
    print("metal PNG", Counter(r["status"] for r in rows))
    baseline = json.loads(Path(__file__).with_name("w3c-svg11-baseline.json").read_text())
    if requested:
        for name in sorted(REQUESTED_MATCHES):
            if name in baseline["difference"]:
                baseline["difference"].remove(name)
                baseline["match"].append(name)
    # Preserve the original PNG gate independently of manual acceptance.
    failures = check_baseline(cases, rows, baseline)
    if failures:
        raise SystemExit(f"W3C PNG regressions: {failures}")
    reviews = review_text(folder, rows) if requested else {}
    if requested:
        reviews.update(review_criteria(folder, rows, "graphics"))
    accepted = acceptance_rows(rows, lines, folder, reviews)
    (folder / "acceptance.json").write_text(json.dumps(accepted, indent=2))
    print("W3C accepted", sum(r["status"] in ("pass", "match") for r in accepted), "of", len(accepted))
    rows = [r for r in accepted if r["status"] != "pass"]
    failures.extend((name, "passCriteria", "reviewed", "changed")
                    for name, item in reviews.items() if item["verdict"] == "changed")
    failures.extend((row["name"], "webkit-amiri", "pass", row["status"])
                    for row in rows if row.get("criterion") == "webkit-amiri")
    evidence = difference_evidence(rows)
    (folder / "differences.json").write_text(json.dumps(evidence, indent=2))
    print("difference leads", Counter(item["lead"] for item in evidence))
    if failures:
        raise SystemExit(f"W3C status regressions: {failures}")


def requested_fonts(directory=Path("/System/Library/Fonts")):
    """Add locally available named families after the pinned fallback set."""
    names = ["Arial", "Courier New", "Georgia", "Times New Roman", "Verdana"]
    files = [name + suffix + ".ttf" for name in names for suffix in ("", " Bold", " Italic", " Bold Italic")]
    files += ["Arial Unicode.ttf", "Impact.ttf", "Tahoma.ttf", "Tahoma Bold.ttf"]
    candidates = [directory / "Supplemental" / name for name in sorted(files)]
    candidates.append(directory / "ArialHB.ttc")
    candidates.extend(directory / name for name in ("Times.ttc", "Courier.ttc", "Helvetica.ttc",
                                                     "Geneva.ttf", "Monaco.ttf"))
    return [p for p in candidates if p.is_file()]


def supplemental_fonts(directory):
    names = ["Lucida Console.ttf", "Lucida Sans Unicode.ttf", "msgothic.ttc", "msmincho.ttc",
             "mangal.ttf", "MangalB.ttf", "latha.ttf", "Lathab.ttf", "gulim.ttc", "batang.ttc",
             "mingliu.ttc", "cordia.ttc", "SimHei.ttf", "Simsun.ttc", "Haettenschweiler.ttf"]
    for weight in ("Extralight", "Light", "Regular", "Semibold", "Bold", "Extrabold"):
        names.append(f"ZalamanderCaps-{weight}.otf")
    return [directory / name for name in names if (directory / name).is_file()]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument("--ipad", metavar="SIMULATOR_UDID")
    parser.add_argument("--inventory", action="store_true")
    parser.add_argument("--fonts", choices=("requested", "pinned"), default="requested",
                        help="Add local W3C named faces or reproduce the original pinned font set")
    parser.add_argument("--font-dir", type=Path, action="append", default=[], help="Additional local directory of licensed W3C faces")
    parser.add_argument("--pixels", action="store_true", help="Save premultiplied RGBA and text proximity masks")
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--scene-only", action="store_true",
                        help="Check scene construction and geometry without running the Metal comparison")
    args = parser.parse_args()
    tests = TESTS[:1] if args.scene_only else TESTS
    platform = "ipad" if args.ipad else "mac"
    BUILD.mkdir(exist_ok=True)
    folder = Path(tempfile.mkdtemp(prefix=f"w3c11-{platform}-", dir=BUILD))
    manifest, cases = prepare(folder, args.fetch)
    extra = requested_fonts() if args.fonts == "requested" else []
    for directory in args.font_dir:
        if args.fonts != "requested" or not directory.is_dir():
            parser.error("--font-dir needs the requested profile and an existing directory")
        extra.extend(supplemental_fonts(directory.resolve()))
    if len({font.name for font in extra}) != len(extra):
        parser.error("Duplicate font file names in supplied directories")
    (folder / "font-trace").mkdir()
    selection = json.loads(manifest.read_text())
    if args.fonts == "requested" and not args.scene_only:
        selection["reviewCases"] = sorted(json.loads(
            Path(__file__).with_name("w3c-svg11-graphics-criteria.json").read_text()))
    if not args.scene_only and not args.inventory:
        selection["browserReferences"] = browser_references(folder)
    selection["fonts"].extend(f.as_uri() for f in extra)
    selection["localFaces"] = [f.name for f in extra]
    manifest.write_text(json.dumps(selection))
    (folder / "font-hashes.json").write_text(json.dumps(
        {f.name: hashlib.sha256(f.read_bytes()).hexdigest() for f in extra}, indent=2))
    print("font profile", args.fonts, selection["localFaces"], flush=True)
    if args.inventory:
        return
    env = os.environ.copy()
    if args.pixels:
        pixels = folder / "pixels"
        pixels.mkdir()
        env[("TEST_RUNNER_" if args.ipad else "") + "MVG_W3C_PIXELS"] = str(pixels)
    env[("TEST_RUNNER_" if args.ipad else "") + "MVG_W3C_MANIFEST"] = str(manifest)
    if args.ipad:
        cmd = ["xcodebuild", "-scheme", "MVG-Package", "-configuration", "Release", "ENABLE_TESTABILITY=YES",
               "-destination", f"platform=iOS Simulator,id={args.ipad}", "-derivedDataPath",
               str(BUILD / "DerivedData/MVGResvg"), "-jobs", "6", "test-without-building" if args.skip_build else "test",
               *("-only-testing:SVGRendererTests/" + test for test in tests)]
    else:
        cmd = ["swift", "test", "--scratch-path", str(BUILD / "MVGResvg"), "-c", "release",
               "--filter", "|".join(tests)] + (["--skip-build"] if args.skip_build else [])
    log = folder / "run.log"
    with log.open("w") as output:
        run = subprocess.run(cmd, cwd=ROOT / "Libraries/MVG", env=env, stdout=output, stderr=subprocess.STDOUT)
    lines = log.read_text(errors="replace").splitlines()
    scenes = [line.split("W3C_SCENE ", 1)[1].strip() for line in lines if "W3C_SCENE " in line]
    if Counter(scenes) != Counter(cases):
        raise SystemExit(f"Incomplete scene checks, see {log}")
    font_evidence(folder, cases)
    text = text_evidence(lines, cases)
    (folder / "text-scenes.json").write_text(json.dumps(text, sort_keys=True, indent=2))
    if args.scene_only:
        if run.returncode:
            raise SystemExit(f"SVG scene assertions failed, see {log}")
        print("scene construction", len(scenes), "semantic probes", len(SCENE_PROBES))
        return
    rows = [json.loads(line.split("W3C_RESULT ", 1)[1]) for line in lines
            if "W3C_RESULT " in line]
    if run.returncode or Counter((r["name"], r["backend"]) for r in rows) != Counter(
            (name, "metal") for name in cases):
        raise SystemExit(f"Incomplete results, see {log}")
    print("scene construction", len(scenes), "semantic probes", len(SCENE_PROBES), "pixel probes", len(PIXEL_PROBES))
    report(folder, cases, rows, lines=lines, requested=args.fonts == "requested")


if __name__ == "__main__":
    main()
