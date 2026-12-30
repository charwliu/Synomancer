"""Run static WPT svg/ match pairs on Metal. Requires NumPy. See MVG DESIGN stage 421."""
import argparse
import base64
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
from urllib.parse import unquote_to_bytes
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


AHEM = {
    "Ahem.ttf": "b719ecb31c5b21fc573c03f6421c74ac63c271a5a3ff841e34f9705fb94b8448",
    "ahem.css": "5d8b9526d7be573871022125d5ec44f4893e4d851c26ab3fb6df44219422111c",
}


GREEN = "green-256x256.png"
GREEN_DIGEST = "eecab77770d57a583096613a720379c5b4e6cadc85a2ab67d68db233732ef20e"
SIZING = {"styling/image-sizing-min-content.tentative.svg", "styling/image-sizing-min-content-expected.svg"}
LARGE = {"embedded/image-large-bitmap.svg", "embedded/image-large-bitmap-ref.svg"}


# Reviewed static documents with generic or unspecified families. Pin the
# same single-face catalog on both sides without injecting styles into SVG.
GENERIC_TESTS = {
    "struct/reftests/use-no-tspan.svg",
    *("path/distance/pathLength-" + suffix + ".svg" for suffix in
      ("positive", "positive-percentage", "zero", "zero-percentage")),
    *("text/reftests/" + suffix + ".svg" for suffix in (
        "no-background", "no-margin-border-padding", "textpath-pathlength-css-display-none.tentative",
        "textpath-pathlength-zero-offset-percentage", "textpath-pathlength-zero-offset-positive",
        "textpath-pathlength-zero-offset-zero")),
    *("text/reftests/textpath-path-attr" + suffix + ".svg" for suffix in (
        "", "-ancestor-transform", "-dangling-href", "-empty-fallback", "-invalid-path-fallback",
        "-multiple-subpaths", "-pathlength-ignored", "-precedence-over-href", "-side-right",
        "-truncated-coordinate", "-two-textpaths", "-use-up-to-first-error", "-user-space",
        "-whitespace-fallback")),
}
GENERIC_DOCS = GENERIC_TESTS | {
    "path/distance/pathLength-positive-ref.svg", "path/distance/pathLength-zero-ref.svg",
    *("text/reftests/" + suffix + ".svg" for suffix in (
        "no-background-ref", "no-margin-border-padding-ref", "textpath-pathlength-css-display-none-ref.tentative",
        "textpath-pathlength-zero-offset-percentage-ref", "textpath-pathlength-zero-offset-positive-ref",
        "textpath-pathlength-zero-offset-zero-ref")),
    *("text/reftests/textpath-path-attr" + suffix + "-ref.svg" for suffix in (
        "", "-ancestor-transform", "-multiple-subpaths", "-pathlength-ignored", "-side-right",
        "-two-textpaths", "-user-space")),
}


# Use distinguishable outlines for visual order and a 0.6em cell for 1ch.
# Ahem's 1em advance would push the last glyph off the 400px guide.
TEXT_FONTS = {
    "Arial.ttf": "525979822591a3447cfc49d943d6f7683508e25543407871c0ed8fed05fd2bd9",
    "Courier New.ttf": "c886ca3172d8ce9189976992d145ec090500a4ff516ecb9d4df56b1a78336247",
}
FONT_TESTS = {
    "text/reftests/" + stem + ".svg": face
    for face, stems in [
        ("Arial.ttf", ("text-bidi-controls-anchors-1", "text-bidi-controls-anchors-2",
                       "tspan-opacity-mixed-direction")),
        ("Courier New.ttf", ("text-xml-space-001", "textpath-letter-spacing-01")),
        ("Ahem.ttf", ("multiple-textpaths", "text-decoration-zero-width-fragment-stroke")),
    ] for stem in stems
}
# Pin readable labels and the sans-serif fallback on both sides. The WPT
# template's relative FreeSans URL does not resolve in the pinned svg tree.
PAINT_TESTS = {f"painting/marker-{i:03}.svg" for i in range(1, 7)} | {
    "painting/reftests/paint-context-006.svg",
    "painting/reftests/paint-order-003.svg",
    "painting/reftests/paint-order-text-decorations.svg",
    "shapes/reftests/pathlength-003.svg",
}
FONT_TESTS.update(dict.fromkeys(PAINT_TESTS, "Arial.ttf"))
FONT_DOCS = {name[:-4] + suffix: face for name, face in FONT_TESTS.items()
             for suffix in (".svg", "-ref.svg")}


def checked_text_font(face, folder=Path("/System/Library/Fonts/Supplemental")):
    file = folder / face
    if hashlib.sha256(file.read_bytes()).hexdigest() != TEXT_FONTS[face]:
        raise ValueError("Unexpected WPT text font: " + face)
    return file.as_uri()


def verify_paint_geometry(name, image):
    black, clear = (0, 0, 0, 255), (0, 0, 0, 0)
    purple, green, blue = (128, 0, 128, 255), (0, 128, 0, 255), (0, 0, 255, 255)
    alpha = image[:, :, 3]
    probes = {}
    valid = True
    if name.startswith("painting/marker-"):
        number = int(Path(name).stem[-3:])
        # Titles must have black ink independent of the marker artwork.
        bottom = (30, 30, 28, 47, 55, 30)[number - 1]
        title = image[:bottom]
        valid = np.any((title[:, :, 3] > 0) & ~title[:, :, :3].any(axis=2))
        if number in (1, 6):
            # The same 32px markers with two different viewBox origins.
            probes = {(130, 40): purple, (180, 135): green, (180, 185): blue,
                      (180, 230): blue, (165, 245): clear, (170, 280): blue}
        elif number == 2:
            probes = {(30, 60): black, (30, 190): green, (23, 190): black,
                      (270, 190): black, (263, 190): blue}
        elif number == 3:
            probes = {p: (65, 105, 225, 255) for p in
                      ((60, 80), (150, 80), (240, 80), (330, 80), (420, 160))}
        elif number == 4:
            # CSS shorthand is not a presentation attribute.
            valid = valid and not np.any(np.all(image == (255, 0, 0, 255), axis=2))
            probes = {(100, 133): black, (250, 133): black, (625, 200): black}
        else:
            # 0.6 scale, 8px pen, 2-unit viewport. Top-left x=40.8.
            # Only visible/auto allow the larger purple rectangle through.
            for col in range(5):
                x = 90 * col
                probes[x + 41, 92] = purple
                probes[x + 53, 103] = purple if col in (1, 2) else clear
                probes[x + 78, 156] = green
                probes[x + 47, 211] = blue
                probes[x + 40, 99] = (26, 0, 26, 51)
                if col not in (1, 2):
                    probes[x + 82, 160] = (0, 82, 0, 163)  # 0.8 x 0.8
    elif "paint-context" in name:
        # Host ramp spans x=150..690 even inside the nested marker.
        probes = {(100, 90): (255, 0, 0, 255), (420, 90): (127, 0, 128, 255),
                  (675, 400): (7, 0, 248, 255), (100, 200): clear}
    elif "paint-order" in name:
        probes = {(58, 84): (0, 128, 127, 255), (57, 86): blue, (60, 100): (0, 128, 0, 128),
                  (62, 407): blue if "decorations" in name else clear}
    else:
        # Two r=100 circles on a 480x360 viewBox. Glyph ink extends
        # above y=233 at both the measured and calibrated 3/4 offsets.
        valid = not image[:, :, :3].any()
        for cx in (200, 600):
            valid = valid and alpha[200:230, cx - 80:cx + 80].any()
            probes[cx, 400] = clear
            valid = valid and alpha[400, cx + 165:cx + 168].any()
    if not valid or any(tuple(image[y, x]) != rgba for (x, y), rgba in probes.items()):
        raise ValueError("Unexpected painting geometry or RGBA: " + name)


def verify_text_geometry(name, image):
    if name in PAINT_TESTS:
        return verify_paint_geometry(name, image)
    alpha = image[:, :, 3]
    peak = alpha.max(axis=0)
    black = not image[:, :, :3].any()
    if "bidi-controls" in name:
        # Each block has three baselines at x=200. The black ruler
        # contributes no RGB. The first embedding preserves the Latin order.
        rtl = name.endswith("-2.svg")
        valid = np.array_equal(image[30:63], image[70:103]) and not np.array_equal(image[30:63], image[190:223])
        for top in range(30, 300, 40):
            for i, direction in enumerate((1, 0, -1)):
                band = image[top + i * 10:top + i * 10 + 10, :, i]
                ink = np.flatnonzero(band.max(axis=0))
                side = -direction if rtl else direction
                valid = valid and ink.size > 20 and (
                    (ink[0] >= 198 and ink[-1] > 240) if side > 0 else
                    (ink[-1] <= 201 and ink[0] < 160) if side < 0 else
                    (ink[0] < 180 and ink[-1] > 220))
    elif "mixed-direction" in name:
        # a, gimel, bet, b. Only a and bet belong to the half-opacity span.
        valid = black and [int(peak[x:y].max()) for x, y in
                           ((100, 127), (127, 147), (147, 176), (176, 202))] == [128, 255, 128, 255]
    elif "letter-spacing" in name:
        # 30px Courier New, 18px advance + 18px spacing, blank sixth cell.
        valid = black and not peak[:50].any() and not peak[428:].any()
        for i in range(11):
            x = 50 + i * 36
            valid = valid and bool(peak[x:x + 18].any()) == (i != 5) and not peak[x + 18:x + 36].any()
    elif "xml-space" in name:
        valid = black and peak[50:88].any() and not peak[89:107].any() and peak[137:146].any()
    elif "multiple-textpaths" in name:
        valid = all(tuple(image[y, 60]) == (0, 0, 0, 255) for y in (45, 94)) and not alpha[70, 60]
    else:
        # 100px Ahem box with a centered 20px stroke and no second fragment.
        expected = np.zeros_like(alpha)
        expected[30:150, 10:130] = 255
        expected[50:119, 30:110] = 0
        # Underline starts inside row 119. Check both solid and empty areas.
        edge = alpha[119, 30:110]
        valid = (black and np.all((edge > 0) & (edge < 255)) and
                 np.array_equal(alpha[:119], expected[:119]) and
                 np.array_equal(alpha[120:], expected[120:]) and not alpha[:, 130:].any())
    if not valid:
        raise ValueError("Unexpected static text RGBA: " + name)


def verify_generic(name, image):
    key = Path(name).stem
    expected = np.zeros_like(image)

    def row(text, x, baseline, size=16, start=0, end=np.inf):
        # Ahem has square em cells, including the advance of a blank.
        y = np.arange(len(image))
        for i, char in enumerate(text):
            left = x + size * i
            if char != " " and start <= left + size / 2 <= end:
                # Ahem lowercase p has only the 0.2em descender.
                top = baseline if char == "p" else baseline - .8 * size
                coverage = np.clip(np.minimum(y + 1, baseline + .2 * size) - np.maximum(y, top), 0, 1)
                expected[:, left:left + size, 3] = np.maximum(
                    expected[:, left:left + size, 3], np.rint(coverage * 255).astype(np.uint8)[:, None])

    if key == "use-no-tspan":
        expected[:100, :100] = (0, 128, 0, 255)
    elif key.startswith("no-"):
        row("foobarbaz", 0, 50, 32)
    elif key.startswith("pathLength-"):
        for baseline, x in ((50, 50), (100, 150), (150, -50)):
            if baseline == 50 or key != "pathLength-zero":
                row("The quick brown fox", x, baseline, 28, 50, 250)
            # The one-pixel lightblue guide straddles two pixel rows.
            band = expected[baseline-1:baseline+1, 50:250]
            visible = band[..., 3] == 0
            band[visible] = (86, 108, 115, 128)
            # 173 * 0.5 is exactly halfway between two red codes.
            # Check the half-integer tie independently of pairwise byte equality.
            red = image[baseline-1:baseline+1, 50:250, 0][visible]
            if not np.all((red == 86) | (red == 87)):
                raise ValueError("Unexpected guide red channel: " + name)
        if not np.array_equal(image[..., 1:], expected[..., 1:]) or np.any(image[..., 0][expected[..., 0] == 0]):
            raise ValueError("Unexpected pathLength ink or guide coverage: " + name)
        return
    elif key.startswith("textpath-pathlength-css"):
        row("X", 110, 60, 20)
    elif key.endswith("offset-percentage"):
        row("Percentage is not scaled", 200, 50, end=390)
    elif key.endswith("offset-positive"):
        row("This line must render", 10, 100, end=390)
    elif key.endswith("offset-zero"):
        row("Zero offset stays at the start", 10, 50, end=390)
    elif key.endswith("pathlength-ignored"):
        row("Offset along a straight line", 70, 50, end=390)
    elif key.endswith("multiple-subpaths"):
        text = "Text crossing a subpath boundary"
        row(text, 10, 60, end=180)
        row(text, 220 - 170, 140, start=220, end=390)
    else:
        verify_sloped_text(name, image)
        return
    if not np.array_equal(image, expected):
        raise ValueError("Unexpected generic text RGBA: " + name)


def verify_sloped_text(name, image):
    # Independently integrate the centerline in double precision. Check
    # interior ink, spaces and the transparent flanks of every visible cell.
    def probe(points, text):
        distances = np.r_[0, np.cumsum(np.linalg.norm(np.diff(points, axis=0), axis=1))]
        for i, char in enumerate(text):
            mid = (i + .5) * 16
            if mid > distances[-1]:
                break
            j = np.searchsorted(distances, mid)
            tangent = (points[j] - points[j-1]) / (distances[j] - distances[j-1])
            center = points[j-1] + tangent * (mid - distances[j-1])
            normal = np.array([-tangent[1], tangent[0]])
            for offset in (-18, -10, -5, 0, 9):
                x, y = np.floor(center + normal * offset).astype(int)
                if 0 <= y < len(image) and 0 <= x < image.shape[1]:
                    alpha = 255 if char != " " and -12.8 < offset < 3.2 else 0
                    if tuple(image[y, x]) != (0, 0, 0, alpha):
                        raise ValueError(f"Unexpected Ahem sample {name} at {x},{y}")

    def rotate(points, degrees):
        angle = np.deg2rad(degrees)
        c, s = np.cos(angle), np.sin(angle)
        return np.array(points) @ np.array([[c, s], [-s, c]])

    if name.endswith("-ancestor-transform.svg"):
        probe(rotate([[10, 50], [350, 50]], 15) + [40, 30], "Text along a straight line")
    elif name.endswith("-two-textpaths.svg"):
        probe(np.array([[50, 100], [350, 50]]), "Some text.")
        probe(np.array([[50, 150], [350, 190]]), "More text.")
    elif name.endswith("-user-space.svg"):
        probe(rotate([[0, 20], [80, 40], [160, 20]], 45), "Text on a path")
    else:
        t = np.linspace(0, 1, 4097)[:, None]
        weights = np.hstack(((1-t)**2, 2*t*(1-t), t**2))
        first = weights @ [[10, 50], [100, 10], [200, 50]]
        second = weights @ [[200, 50], [300, 90], [390, 50]]
        curve = np.vstack((first, second[1:]))
        probe(curve[::-1] if name.endswith("-side-right.svg") else curve, "Text along a quadratic curve")


def ahem_font(folder):
    pinned_assets(folder, "fonts", AHEM)
    return folder / "Ahem.ttf"


def pinned_assets(folder, directory, assets):
    # Fetch only pinned dependencies, never document URLs.
    folder.mkdir(parents=True, exist_ok=True)
    for name, digest in assets.items():
        path = folder / name
        if not path.exists():
            url = f"https://raw.githubusercontent.com/web-platform-tests/wpt/{REVISION}/{directory}/{name}"
            data = subprocess.check_output(["curl", "-fsSL", "--max-time", "60", url])
            if hashlib.sha256(data).hexdigest() != digest:
                raise ValueError("Unexpected WPT download: " + name)
            with tempfile.NamedTemporaryFile(dir=folder, delete=False) as out:
                out.write(data)
            Path(out.name).replace(path)
        if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
            raise ValueError("Unexpected WPT asset: " + str(path))


def ahem_link(node):
    return (node.get("rel") == "stylesheet" and node.get("href") == "/fonts/ahem.css"
            and node.get("type", "text/css") == "text/css")


def uses_ahem(root):
    return any(ahem_link(node) for node in root.iter(LINK))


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


def static_svg_image(value):
    # Only admit self-contained vector images, with no nested fetches or font dependencies.
    header, _, body = value.partition(",")
    if header.lower() != "data:image/svg+xml" or not body:
        return False
    xml, _, fragment = body.partition("#")
    try:
        raw = unquote_to_bytes(xml)
        child = ET.fromstring(raw)
    except ET.ParseError:
        return False
    if fragment and not any(n.get("id") == fragment and n.get("viewBox")
                            for n in child.iter(SVG + "view")):
        return False
    if any(n.tag in (SVG + "image", SVG + "feImage", LINK) for n in child.iter()):
        return False
    return exclusion(child, raw) is None


def static_data_target(value, tag):
    header, _, payload = value.partition(",")
    body, _, fragment = payload.partition("#")
    if header.lower() != "data:image/svg+xml;base64" or not fragment:
        return False
    try:
        raw = base64.b64decode(body, validate=True)
        child = ET.fromstring(raw)
    except (ValueError, ET.ParseError):
        return False
    # One document only. Do not recursively admit more data URLs.
    if b"data:" in raw.lower() or any(n.tag in (SVG + "image", SVG + "feImage", LINK)
                                     for n in child.iter()):
        return False
    return (any(n.get("id") == fragment for n in child.iter(SVG + tag)) and
            exclusion(child, raw, inline=False) is None)


# Reviewed one-hop dependencies relative to each source page. No filesystem
# discovery from an authored URL, and no implicit resources on the reference side.
EXTERNAL_SVG = {
    "painting/reftests/gradient-external-reference.svg": "support/resources.svg",
    "painting/reftests/pattern-external-reference.svg": "support/resources.svg",
    "painting/reftests/marker-external-reference.svg": "support/resources.svg",
    "struct/reftests/use-same-origin.svg": "support/sprites.svg",
    "struct/reftests/use-external-use.svg": "reference/use-external-use-ref.svg",
    "struct/reftests/image-symbol.svg": "reference/symbol-not-rendered.svg",
}


def exclusion(root, raw, resource=None, inline=True, bitmap=False, generic=False):
    def allowed(url):
        return url.startswith("#") or (resource is not None and url.partition("#")[0] == resource)

    if root.tag != SVG + "svg":
        return "non-svg"
    if b"{{" in raw or b"<?xml-stylesheet" in raw:
        return "server-or-stylesheet"
    ahem = uses_ahem(root)
    for node in root.iter():
        tag = node.tag.split("}")[-1]
        if tag in ("script", "animate", "animateMotion", "animateTransform", "animateColor", "set",
                   "discard") or any(k.startswith("on") for k in node.attrib):
            return "dynamic"
        # A base URL does not affect local fragments. Links are never activated.
        local_base = ahem and node.tag == HTML + "base"
        if (tag == "foreignObject" or (tag == "base" and not local_base) or
                "reftest-wait" in node.get("class", "").split()):
            return "document-context"
        if tag in ("font", "glyph") or (not ahem and not generic and tag in ("text", "tspan", "textPath", "tref")):
            return "font"
        if node.tag == LINK:
            if node.get("rel") == "stylesheet" and not ahem_link(node):
                return "stylesheet"
            continue
        for key, value in node.attrib.items():
            if (local_base or (ahem and node.tag == SVG + "a")) and key.split("}")[-1] == "href":
                continue
            if key.split("}")[-1] in ("href", "src") and not allowed(value.strip()):
                if node.tag == SVG + "a" and not value:
                    continue
                if inline and node.tag == SVG + "use" and static_data_target(value, "rect"):
                    continue
                if bitmap and node.tag == SVG + "image" and (
                        value == "/images/" + GREEN or value.startswith("data:image/png;base64,iVBORw0KGgo")):
                    continue
                if node.tag == SVG + "image" and static_svg_image(value):
                    continue
                return "external-resource"
        css_values = []
        for key, value in node.attrib.items():
            if inline and key in ("marker", "marker-start", "marker-mid", "marker-end"):
                match = re.fullmatch(r"url\(([^()]+)\)", value)
                if match and static_data_target(match[1], "marker"):
                    continue
            css_values.append(value)
        css = " ".join(css_values)
        if tag == "style":
            rules = "".join(node.itertext())
            if node.get("id") == "test-font" and not FONT_UNIT.search(raw):
                rules = rules.replace(OPTIONAL_FACE, "")
            css += " " + rules
        if re.search(r"@font-face", css, re.I):
            return "font-face"
        if re.search(r"@import|@keyframes|animation\s*:|transition\s*:|:hover|:active|:focus", css, re.I):
            return "dynamic-css"
        if any(not allowed(url.strip().strip("'\"").strip())
               for url in re.findall(r"url\s*\((.*?)\)", css, re.I | re.S)):
            return "external-resource"
    return None


def inspect(raw, resource=None, bitmap=False, generic=False):
    try:
        root = ET.fromstring(raw)
    except ET.ParseError:
        return [], None, "invalid-xml"
    links = [n.get("href", "") for n in root.iter(LINK) if n.get("rel") in ("match", "mismatch")]
    if not links and any(node.tag.split("}")[-1] == "link" and node.get("rel") == "match"
                         for node in root.iter()):
        return [], None, "non-xhtml-match"
    size = dimension(root.get("width"), 800), dimension(root.get("height"), 600)
    reason = exclusion(root, raw, resource, bitmap=bitmap, generic=generic)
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
        docs[name] = inspect(raw, EXTERNAL_SVG.get(name), bitmap=name in SIZING | LARGE,
                             generic=name in GENERIC_DOCS or name in FONT_DOCS)
    for name, resource in EXTERNAL_SVG.items():
        if name not in docs:
            continue
        dependency = (Path(name).parent / resource).as_posix()
        if dependency not in docs or dependency in EXTERNAL_SVG or docs[dependency][0] or docs[dependency][2]:
            links, size, _ = docs[name]
            docs[name] = links, size, "external-resource"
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


def prepare(folder, run, font=None, green=None):
    digest, pairs, excluded, docs = select(folder)
    names = sorted(set(pairs) | set(pairs.values()))
    jobs = [dict(source=(folder / name).as_uri(), width=docs[name][1][0], height=docs[name][1][1])
            for name in names]
    for name, job in zip(names, jobs):
        if name in SIZING | LARGE:
            job["bitmap"] = True
        if name in SIZING and green is not None:
            job["greenPNG"] = green.as_uri()
        if name in EXTERNAL_SVG:
            job["resources"] = [EXTERNAL_SVG[name]]
        if font is not None and name in FONT_DOCS:
            face = FONT_DOCS[name]
            if face == "Ahem.ttf":
                job["ahem"] = font.as_uri()
            else:
                job["textFont"] = checked_text_font(face)
        elif font is not None and (name in GENERIC_DOCS or uses_ahem(ET.parse(folder / name).getroot())):
            job["ahem"] = font.as_uri()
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


LINK_STROKE = "styling/stroke-color-inherit-link-visited.svg"
LOCAL_URL_CASES = {
    "painting/reftests/marker-data-uri-reference.svg",
    "struct/reftests/use-data-url.tentative.svg",
    "styling/color-inherit-link-visited.svg",
    "linking/reftests/url-processing-whitespace-001.svg",
    "linking/reftests/url-processing-whitespace-002.svg",
    "linking/reftests/url-processing-whitespace-003.svg",
    "embedded/image-embedding-svg-viewref-with-viewbox.svg",
    "embedded/image-embedding-svg-with-auto-height.svg",
    "embedded/image-embedding-svg-with-fractional-viewbox.svg",
    "embedded/image-embedding-svg-with-viewport-units-inline-style.svg",
    "embedded/image-embedding-svg-with-viewport-units.svg",
    "embedded/image-fractional-width-vertical-fidelity.svg",
}


def verify_geometry(name, image):
    # Independent checks on native readbacks. Identical blank pages must not pass.
    if name in SIZING:
        expected = np.zeros((600, 800, 4), dtype=np.uint8)
        expected[:256, :256] = (0, 255, 0, 255)
        if not np.array_equal(image, expected):
            raise ValueError("Incorrect intrinsic bitmap bounds or color: " + name)
    elif name in LARGE:
        # Independent Pillow decode of each original channel, summed as uint32
        # over disjoint 20x20 boxes and rounded with (sum + 200) // 400.
        digest = "48b936d651d9abfd7a600c0f00e30957b57eb02e4a03c1cbe08c9263e0a306da"
        if (image.shape != (512, 512, 4) or not np.all(image[..., 3] == 255) or
                any(hashlib.sha256(image[..., c].tobytes()).hexdigest() != digest for c in range(3))):
            raise ValueError("Incorrect bitmap area averages or alpha: " + name)
    elif name == LINK_STROKE:
        # The centered 5px stroke leaves an uncovered 95x95 square inside the viewport.
        axis = np.clip(np.minimum(np.arange(100) + 1, 100 - np.arange(100)) - 2.5, 0, 1)
        alpha = np.rint(255 * (1 - np.outer(axis, axis))).astype(np.uint8)
        expected = np.zeros((100, 100, 4), dtype=np.uint8)
        expected[:, :, 0] = expected[:, :, 3] = alpha
        if not np.array_equal(image, expected):
            raise ValueError("Unexpected inherited stroke coverage: " + name)
    elif name in ("geometry/reftests/ellipse-005.svg", "geometry/reftests/ellipse-006.svg"):
        y, x = np.ogrid[:image.shape[0], :image.shape[1]]
        dx, dy = np.abs(x + .5 - 204), np.abs(y + .5 - 56)
        inside = (dx + .5)**2 + (dy + .5)**2 <= 65**2
        outside = np.maximum(dx - .5, 0)**2 + np.maximum(dy - .5, 0)**2 >= 65**2
        # Edge coverage is compared byte-for-byte against the original circle.
        if (not inside.any() or np.any(image[inside] != [0, 0, 255, 255]) or
                np.any(image[outside]) or np.any(image[:, :, :2]) or
                not np.array_equal(image[:, :, 2], image[:, :, 3])):
            raise ValueError("Unexpected blue disk coverage: " + name)
    elif name in EXTERNAL_SVG or name in LOCAL_URL_CASES or name in ("struct/reftests/nested-svg-through-display-contents.svg",
                  "struct/reftests/use-svg-inline-css.svg",
                  "struct/reftests/use-symbol-inline-css-001.svg",
                  "struct/reftests/use-symbol-inline-css-002.svg",
                  "struct/reftests/use-symbol-inline-css-003.svg"):
        expected = np.zeros_like(image)
        expected[:100, :100] = [0, 128, 0, 255]
        if min(image.shape[:2]) < 100 or not np.array_equal(image, expected):
            raise ValueError("Unexpected green rectangle coverage: " + name)


def verify_ahem(name, image):
    # Native transparent canvas. Ahem capitals occupy [baseline-.8em, baseline+.2em).
    key = Path(name).stem
    green, black, blue = (0, 128, 0, 255), (0, 0, 0, 255), (0, 0, 255, 255)
    expected = np.zeros_like(image)
    if key == "font-size-adjust-scale-text":
        expected[:250, :250] = black
    elif key == "dominant-baseline-central-large-font-size":
        expected[:90, :100] = green
    elif key.startswith(("dominant-baseline-", "lengthAdjust-")) or key in (
            "pattern-text-01", "url-reference-local-textpath"):
        expected[:100, :100] = green
    elif key == "first-letter":
        expected[60:110, 100:150] = green
        expected[60:110, 150:300] = black
    elif key == "text-unknown-element-not-rendered":
        for baseline in (40, 80):
            expected[baseline-16:baseline+4, 10:90] = green
    elif key.startswith("textpath-side-right-"):
        # Reversal starts at x=350. Sample below the stroked guide inside the glyphs.
        orange = (255, 165, 0, 255)
        if key.endswith("startoffset"):
            expected[110, 130:190] = orange
            expected[110, 190:250] = blue
        else:
            expected[110, 130:170] = orange
            expected[110, 230:270] = orange
            expected[110, 270:350] = blue
        expected, image = expected[110], image[110]
    elif key == "opacity":
        # Nested half-opacity groups on four 50px X glyphs.
        expected[260:310, 100:300, 3] = 64
        expected, image = expected[260:], image[260:]
    elif key == "text-context-fill":
        # The marker viewport clips the right side of the three green cells.
        expected[12, 60:125] = green
        expected, image = expected[12, 50:], image[12, 50:]
    else:
        # First cell interiors, away from curved guides and antialiased edges.
        probes = {
            "textpath-side-001": [(55, 72, black), (55, 152, black), (344, 242, black)],
            "textpath-side-002": [(55, 72, blue), (55, 152, green)],
            "textpath-side-003": [(344, 102, black)],
            "textpath-side-004": [(55, 72, blue), (55, 152, green)],
            "textpath-side-005": [(235, 108, blue), (225, 312, green)],
        }
        if any(tuple(image[y, x]) != color for x, y, color in probes[key]):
            raise ValueError("Unexpected Ahem path placement: " + name)
        return
    if not np.array_equal(image, expected):
        raise ValueError("Unexpected Ahem RGBA: " + name)


def verify_auto_overlap(test, reference):
    # At scale 0.6 the auto start square begins at (220.8, 148.8).
    # Its 15-unit side spans 14.4px. Only the reference paints it
    # again inside a 10-unit (9.6px) clip. Integrate both edge areas.
    def area(side):
        widths = np.clip(np.minimum(np.arange(1, 12), .8 + side) -
                         np.maximum(np.arange(11), .8), 0, 1)
        return np.outer(widths, widths)

    base, extra = area(14.4), area(9.6)
    for image, coverage in ((test, base), (reference, extra + base * (1 - extra))):
        expected = np.rint(coverage[:, :, None] * [128, 0, 128, 255]).astype(np.uint8)
        if not np.array_equal(image[148:159, 220:231], expected):
            raise ValueError("Unexpected auto marker overlap")


def add_context_control(run):
    # Unroll the two markers in device coordinates. A quarter turn maps
    # (30, 200) to (290, 105) and rotates the letter from -45 to +45.
    # Use the host's absolute ramp and a stroke-only glyph, without a clip.
    source = run / "context-control.svg"
    source.write_text("""<svg xmlns="http://www.w3.org/2000/svg" width="800" height="600">
      <defs><linearGradient id="g" gradientUnits="userSpaceOnUse" x1="150" x2="690">
        <stop stop-color="red"/><stop offset="1" stop-color="blue"/>
      </linearGradient></defs>
      <rect x="90" y="75" width="400" height="100" fill="url(#g)"/>
      <rect x="150" y="125" width="540" height="400" fill="url(#g)"/>
      <text x="290" y="105" font-size="96" rotate="45" fill="none" stroke="black">A</text>
    </svg>""")
    manifest = run / "jobs.json"
    jobs = json.loads(manifest.read_text())
    target = run / f"{len(jobs)}.rgba"
    jobs.append(dict(source=source.as_uri(), width=800, height=600,
                     textFont=checked_text_font("Arial.ttf")))
    manifest.write_text(json.dumps(jobs, indent=2))
    return target


def verify_context_clip(test, reference, control):
    # The marker starts at y=75. Its host and nested content have no
    # other ink above that line. Check both full pages, including Alpha.
    if not np.array_equal(reference, control) or not control[74, :, 3].any():
        raise ValueError("Unexpected unclipped letter or host gradient")
    if test[:75].any() or not np.array_equal(test[75:], control[75:]):
        raise ValueError("Unexpected marker viewport or rotated glyph stroke")


def compare(pairs, jobs, ahem_cases=()):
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
        if name == "painting/marker-005.svg":
            verify_auto_overlap(*images)
        if name in FONT_TESTS:
            for image in images:
                verify_text_geometry(name, image)
        if name in GENERIC_TESTS:
            for image in images:
                verify_generic(name, image)
        if name in ahem_cases:
            for image in images:
                verify_ahem(name, image)
        ok, metrics = compare_images(*images)
        if (name in SIZING | LARGE or name == LINK_STROKE or name in EXTERNAL_SVG or
                name in LOCAL_URL_CASES or (ok and images[0].shape != images[1].shape)):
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
    if name == "painting/marker-005.svg":
        return "reference-auto-marker-overpaint"
    if name == "painting/reftests/paint-context-006.svg":
        return "reference-unclipped-marker-glyph"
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
    font = None if args.inventory else ahem_font(BUILD / ("wpt-" + REVISION) / "fonts")
    images = BUILD / ("wpt-" + REVISION) / "images"
    if not args.inventory:
        pinned_assets(images, "images", {GREEN: GREEN_DIGEST})
    digest, pairs, jobs = prepare(folder, run, font, images / GREEN)
    if digest != DIGEST:
        raise SystemExit("WPT svg inventory or source bytes differ from " + REVISION)
    selection = selection_digest(pairs, jobs)
    header = dict(revision=REVISION, digest=digest, selection=selection)
    baseline = json.loads(BASELINE.read_text())
    if any(baseline[k] != v for k, v in header.items()) or set(pairs) != set(baseline["cases"]):
        raise SystemExit("WPT inputs, references or viewports changed")
    if args.inventory:
        return
    control = add_context_control(run)
    render(run, args.ipad, args.skip_build, args.package)
    ahem_cases = {name for name in pairs if uses_ahem(ET.parse(folder / name).getroot())}
    if len(ahem_cases) != 21:
        raise SystemExit("Pinned Ahem inventory changed")
    results = compare(pairs, jobs, ahem_cases)
    name = "painting/reftests/paint-context-006.svg"
    def rgba(path):
        return np.fromfile(path, np.uint8).reshape(600, 800, 4)
    verify_context_clip(rgba(jobs[name][0].with_suffix(".rgba")),
                        rgba(jobs[pairs[name]][0].with_suffix(".rgba")), rgba(control))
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
