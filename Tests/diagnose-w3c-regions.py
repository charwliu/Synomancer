"""Read a W3C --pixels run. Spatial diagnostics only, never an acceptance input."""
import argparse
import json
import runpy
from pathlib import Path

import numpy as np

# Reuse the four-way comparison windows, without starting either browser.
comparison = runpy.run_path(str(Path(__file__).with_name("compare-w3c-graphics.py")))
PROBES = {**comparison["REGIONS"], **comparison["TEXT_REGIONS"]}

WIDTH, HEIGHT = 480, 360
AREA = WIDTH * HEIGHT
REGIONS = ("background", "subject", "labels", "revision", "frame")
# Half-open device rectangles from the fixture layout, including stroke fringes.
# Text under test belongs to the subject, even when used as a clip.
# Values are frame inset, subject windows, explanatory labels.
LAYOUT = {
    "filters-blend-01-b": (5, [(120, 15, 420, 309), (90, 30, 450, 294)],
                           [(5, 20, 90, 300)]),
    "filters-color-01-b": (2, [(19, y, 461, y + 24) for y in range(16, 249, 58)]
                           + [(8, 4, 472, 6), (8, 294, 472, 296),
                              (8, 6, 10, 294), (470, 6, 472, 294)],
                           [(15, y, 470, min(y + 26, 294)) for y in range(40, 273, 58)]),
    "filters-light-02-f": (2, [(5, 150, 478, 251)], [(100, 35, 380, 61)]),
    "filters-morph-01-f": (2, [(x, y, x + 185, y + 119)
                              for x in (20, 275) for y in (20, 160)],
                           [(90, 3, 390, 20), (5, 139, 475, 156), (5, 279, 475, 296)]),
    "filters-turb-01-f": (2, [(x, y, x + 100, y + 75)
                             for x in (25, 175, 325) for y in (25, 180)],
                          [(8, 106, 449, 145), (8, 261, 449, 300)]),
    "masking-path-04-b": (2, [(30, 20, 440, 160), (20, 170, 430, 300)], []),
    "pservers-grad-13-b": (2, [(x - 1, y - 1, x + 102, y + 61)
                              for x in (17, 130, 242, 355) for y in (45, 110, 175, 240)],
                           [(5, 10, 475, 40)]),
    "text-path-01-b": (2, [(4, 2, 435, 168), (110, 211, 416, 243)],
                       [(16, 168, 292, 211), (117, 249, 379, 292)]),
    "text-spacing-01-b": (10, [(10, 10, 470, 300)], []),
}


def partition(case):
    inset, subject, labels = LAYOUT[case]
    ids = np.zeros((HEIGHT, WIDTH), dtype=np.uint8)
    revision = [(10, 310, 360 if case == "text-spacing-01-b" else 300, 350)]
    for index, boxes in enumerate((subject, labels, revision), 1):
        for left, top, right, bottom in boxes:
            ids[top:bottom, left:right] = index
    ids[:inset] = ids[-inset:] = 4
    ids[:, :inset] = ids[:, -inset:] = 4
    return ids


def measure(case, actual, reference):
    ids = partition(case)
    delta = actual.astype(np.int32) - reference.astype(np.int32)
    rgba = np.abs(delta)
    white = np.abs(delta[:, :, :3] - delta[:, :, 3:])
    values = dict(sumAbs=rgba.sum(axis=2), alphaSum=rgba[:, :, 3],
                  outlierCount=rgba.max(axis=2) > 32, whiteSum=white.sum(axis=2),
                  whiteOutlierCount=white.max(axis=2) > 32)

    def stats(mask):
        n = int(mask.sum())
        row = {key: int(field[mask].sum()) for key, field in values.items()}
        row.update(pixels=n, pageMeanContribution=row["sumAbs"] / (4 * AREA),
                   pageFractionContribution=row["outlierCount"] / AREA)
        if n:
            row.update(mean=row["sumAbs"] / (4 * n), alphaMean=row["alphaSum"] / n,
                       outliers=row["outlierCount"] / n, meanOnWhite=row["whiteSum"] / (4 * n),
                       outliersOnWhite=row["whiteOutlierCount"] / n)
        return row

    page = stats(ids >= 0)
    regions = {name: stats(ids == i) for i, name in enumerate(REGIONS)}
    for key in ("pixels", *values):
        if sum(r[key] for r in regions.values()) != page[key]:
            raise ValueError(f"{case} inconsistent {key}")
    return dict(page=page, regions=regions,
                stage417Subject=stats(comparison["body_mask"](PROBES[case])),
                withoutFrameAndRevision=stats(ids < 3),
                withoutFrameRevisionAndLabels=stats(ids < 2))


def diagnose(folder):
    results = {r["name"]: r for r in json.loads((folder / "results.json").read_text())
               if r["backend"] == "metal"}
    report = {}
    for case in LAYOUT:
        name = case + ".svg"

        def read(kind):
            path = folder / "pixels" / f"{name}.{kind}.rgba"
            return np.fromfile(path, np.uint8).reshape(HEIGHT, WIDTH, 4)

        row = measure(case, read("metal"), read("reference"))
        record = results[name]
        for key in ("mean", "outliers", "alphaMean", "meanOnWhite", "outliersOnWhite"):
            if (key in ("mean", "outliers") or key in record) and row["page"][key] != record[key]:
                raise ValueError(f"{case} disagrees with full-page {key}")
        report[name] = row
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path)
    args = parser.parse_args()
    print(json.dumps(diagnose(args.run), indent=2))
