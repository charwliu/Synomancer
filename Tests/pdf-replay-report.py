"""Aggregate only matched pages. Report all rejected pages separately."""
from pathlib import Path
from math import ceil
from statistics import median
import sys

for folder in sorted(Path(sys.argv[1]).glob("*.pdf/[12]")):
    print(folder.parent.name, folder.name)
    baseline = {}
    for backend in ("quartz", "mvg"):
        rows = {}
        for line in (folder / (backend + ".log")).read_text().splitlines():
            fields = line.split()
            if fields[0] == "page":
                rows[int(fields[1])] = list(map(float, fields[2:]))
            else:
                print(backend, line)
        if backend == "quartz":
            baseline = rows
    matched = sorted(baseline.keys() & rows.keys())
    print("matched", len(matched), "/", len(baseline))
    if not matched:
        continue
    for label, data in (("quartz", baseline), ("mvg", rows)):
        print(label, "first/warm median ms", *(round(median(data[n][i] for n in matched), 3) for i in (2, 3)))
        print(label, "first/warm p95 ms", *(round(sorted(data[n][i] for n in matched)[ceil(len(matched)*0.95)-1], 3) for i in (2, 3)))
    print("mean RGB MAE / fraction above 32", *(round(sum(rows[n][i] for n in matched) / len(matched), 6) for i in (4, 5)))
    # Include source images and rules. The ratio on text pages measures
    # changes in stroke weight independently of pixel alignment.
    if all(len(rows[n]) >= 8 for n in matched):
        reference = sum(rows[n][6] for n in matched)
        if reference:
            print("RGB ink relative to Quartz", round(sum(rows[n][7] for n in matched) / reference, 5))
    worst = max(matched, key=lambda n: rows[n][4])
    print("worst page", worst, rows[worst][4:6])
