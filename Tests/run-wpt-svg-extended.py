"""Static SVG supplements to the frozen WPT inventory. Requires NumPy and fontTools."""
import argparse
import hashlib
import io
import json
from pathlib import Path
import runpy
import subprocess
import tempfile
import xml.etree.ElementTree as ET

import numpy as np

wpt = runpy.run_path(str(Path(__file__).with_name("run-wpt-svg.py")))
BUILD = wpt["BUILD"]
BASELINE = Path(__file__).with_name("wpt-svg-extended.json")
FREE = "6306bb8f54832e8a1e01fa00e419206be035cc3557a8c3348eab9594470daf07"
HTML = [
    "7fb2e40853cf8f6b51e1d7269e1147c2daef9ecef92c5454b2dfa336f234610c",
    "ae0e80d92f2a5bdbcebb07f2d13d93ac3fe70775d57a29be4a80a17aacec5d45",
    "12f6ec2bf53a0a6e86c4a3df38890daf8ad28dde011ab627fdd548ce4e954234",
    "ce532738e2d6779a2ed6aa17a3d5a991f4bae1b791f3976e5a35bec680e0061a",
]


def checked(path, digest):
    if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
        raise ValueError("Unexpected asset: " + path.name)
    return path.as_uri()


def fonts(folder, run):
    from fontTools.ttLib import TTFont
    # The frozen checkout intentionally omits svg/import. Use its Git object
    # without restoring anything into the checkout.
    data = subprocess.check_output(["git", "-C", str(folder), "cat-file", "blob",
                                    wpt["TREE"] + ":import/woffs/FreeSans.woff"])
    if hashlib.sha256(data).hexdigest() != FREE:
        raise ValueError("Unexpected FreeSans")
    face = TTFont(io.BytesIO(data), recalcTimestamp=False)
    face.flavor = None
    dest = run / "FreeSans.ttf"
    face.save(dest)
    ping = next(Path("/System/Library/AssetsV2").glob("com_apple_MobileAsset_Font*/*/AssetData/PingFang.ttc"))
    jp = Path("/System/Library/Fonts/ヒラギノ角ゴシック W3.ttc")
    return (dest.as_uri(),
            checked(ping, "9ff3ce9439fe285cdabb46f9ceb46b1ac58f1ca07e6f4a764e8286db621a0af9"),
            checked(jp, "ff92033a300f55aff2f45f57479a560af2c5467973b425d3f724f870af07f83e"))


def cases(folder):
    digest, pairs, excluded, _ = wpt["select"](folder)
    if digest != wpt["DIGEST"] or len(pairs) != 293:
        raise ValueError("Unexpected WPT tree")
    for name, reason in excluded.items():
        path = folder / name
        if reason == "missing-or-non-svg-reference":
            if path.parent.name == "shapes":
                index = int(path.stem[-1]) - 1
                checked(path.with_name(path.stem + "-ref.html"), HTML[index])
                yield name, "rect", None
            else:
                yield name, "blank", None
        elif reason == "reference-viewport":
            yield name, "viewport", path.with_name(path.stem + "-expected.svg")
        elif reason == "non-xhtml-match":
            if name.startswith("pservers/"):
                yield name, "template", path.parent / "reference/green-100x100.svg"
            else:
                yield name, "origin", path.with_name(path.stem + "-ref.svg")
        elif reason in ("mismatch", "font-face"):
            link = next(e for e in ET.parse(path).iter(wpt["LINK"]) if e.get("rel") in ("match", "mismatch"))
            yield name, reason, path.with_name(link.get("href"))


def rectangle(index):
    # Integrate the CSS outer and inner rounded boxes independently of SVG.
    def coverage(radius, half):
        edge = np.abs(np.arange(70) + .5 - 35)
        if not radius:
            return np.outer(edge < half, edge < half).astype(float)
        def corner(x):
            x = np.clip(x, 0, radius)
            return (x * np.sqrt(radius**2 - x**2) + radius**2 * np.arcsin(x / radius)) / 2
        # Integral of min(y, sqrt(r²-x²)) over [0,x].
        def area(x, y):
            split = np.sqrt(np.maximum(radius**2 - y**2, 0))
            return np.minimum(x, split) * y + corner(x) - corner(np.minimum(x, split))
        x = np.maximum(edge - .5 - half + radius, 0)
        y = x[:, None]
        result = (area(x+1, y+1) - area(x, y+1) - area(x+1, y) + area(x, y))
        return np.where((edge < half-radius) | (edge[:, None] < half-radius),
                        np.outer(edge < half, edge < half), result)

    curved = index >= 3
    if index in (2, 4):
        alpha = coverage(10 if curved else 0, 27) - coverage(6 if curved else 0, 23)
    else:
        alpha = coverage(8 if curved else 0, 25)
    result = np.zeros((600, 800, 4), np.uint8)
    result[:70, :70, 2:] = np.rint(255 * alpha[:, :, None])
    return result


def verify(kind, a, b):
    metrics = wpt["measure"](a, b)
    if kind == "mismatch":
        rows = [a[y:y+100, :, 3] for y in (12, 112, 212)]
        # Each language must have visible ink and localized outlines. The
        # untagged control repeats the same glyphs in all three rows.
        control = [b[y:y+100, :, 3] for y in (12, 112, 212)]
        return (all(row.any() for row in rows + control) and
                all(np.any(np.abs(rows[i].astype(int) - rows[j]) > 32)
                    for i, j in ((0, 1), (1, 2), (0, 2))) and
                all(np.max(np.abs(row.astype(int) - control[0])) <= 1 for row in control)), metrics
    if kind in ("template", "origin", "viewport"):
        x, y, width, height = {"template": (0, 0, 100, 100), "origin": (110, 110, 80, 30),
                               "viewport": (0, 0, 30, 15)}[kind]
        expected = np.zeros_like(a)
        expected[y:y+height, x:x+width] = (0, 128, 0, 255)
        return not metrics["different"] and np.array_equal(a, expected), metrics
    if kind == "blank":
        return not a.any(), metrics
    return (a[:, :, 3].any() and b[:, :, 3].any() and
            wpt["within_limits"](metrics, a.shape[0] * a.shape[1])), metrics


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--svg", type=Path, default=BUILD / ("wpt-" + wpt["REVISION"]) / "svg")
    parser.add_argument("--ipad")
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--package", type=Path, default=wpt["ROOT"] / "Libraries/MVG")
    args = parser.parse_args()
    folder = args.svg.resolve()
    selected = list(cases(folder))
    if len(selected) != 27:
        raise ValueError("Unexpected extension inventory")
    run = Path(tempfile.mkdtemp(dir=BUILD, prefix="wpt-ext-"))
    print(run, flush=True)
    free, cn, jp = fonts(folder, run)
    jobs, records = [], []

    def submit(path, kind, reference=False):
        if path is None:
            return None
        if kind == "viewport" and reference:
            # The root defaults to 300x150. Give the 10% reference that same
            # containing block, without forcing the test's natural viewport.
            host = run / path.name
            host.write_text('<svg xmlns="http://www.w3.org/2000/svg">' + path.read_text() + '</svg>')
            path = host
        width, height = (300, 200) if kind == "origin" else (800, 600)
        if kind == "viewport":
            width, height = 300, 150
        job = dict(source=path.as_uri(), width=width, height=height)
        if kind == "viewport" and not reference:
            job.update(naturalSize=True)
        if kind == "mismatch":
            job.update(textFont=cn, fallbackFonts=[jp])
        elif kind == "font-face":
            job.update(textFont=free, fallbackFonts=[cn])
        jobs.append(job)
        return len(jobs) - 1

    for name, kind, ref in selected:
        records.append((name, kind, submit(folder / name, kind), submit(ref, kind, reference=True)))
    (run / "jobs.json").write_text(json.dumps(jobs))
    wpt["render"](run, args.ipad, args.skip_build, args.package.resolve())

    def pixels(i):
        return np.fromfile(run / f"{i}.rgba", np.uint8).reshape(jobs[i]["height"], jobs[i]["width"], 4)

    results, failures, languages = {}, [], []
    for name, kind, i, j in records:
        a = pixels(i)
        if kind == "rect":
            b = rectangle(int(Path(name).stem[-1]))
        elif kind == "blank":
            b = np.zeros_like(a)
        else:
            b = pixels(j)
        if kind == "mismatch":
            languages.append(a)
        ok, metrics = verify(kind, a, b)
        results[name] = dict(kind=kind, **metrics)
        if not ok:
            failures.append(name)
    if len(languages) != 2 or not np.array_equal(*languages):
        failures.append("lang vs xml:lang")
    # Same authored text, anchors and baselines. The reference for the
    # vertical case uses rotated horizontal text, so also compare line breaks
    # directly, independently of the horizontal-to-vertical baseline mapping.
    images = {Path(name).stem: i for name, _, i, _ in records}
    for suffix in ("001", "002"):
        wrapped = pixels(images["text-inline-size-" + suffix])
        explicit = pixels(images["text-multiline-" + suffix])
        if not np.array_equal(wrapped, explicit):
            failures.append("wrapped vs explicit lines " + suffix)
    report = run / "results.json"
    wpt["write_report"](report, dict(revision=wpt["REVISION"], digest=wpt["DIGEST"]), results)
    if failures:
        raise SystemExit("Failed controls: " + ", ".join(failures))
    if not BASELINE.exists() or report.read_bytes() != BASELINE.read_bytes():
        raise SystemExit("Review extension metrics: " + str(report))
    print("27 extension checks passed")


if __name__ == "__main__":
    main()
