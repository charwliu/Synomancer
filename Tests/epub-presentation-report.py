"""Summarize three cold launches per device/book. Keep readbacks out of timing."""
from pathlib import Path
from statistics import median
import math
import sys


def read(path, check=False):
    lines = [line.split() for line in path.read_text().splitlines() if line.strip()]

    def one(tag):
        rows = [row for row in lines if row[0] == tag]
        if len(rows) != 1:
            raise ValueError(f"{path}: expected one {tag} record")
        return rows[0]

    if any(row[0] in {"TIMEOUT", "FAIL"} for row in lines):
        raise ValueError(f"{path}: failed presentation")
    expected = "Chinese" if "-zh-" in path.name else "FlowMoney"
    if one("LAYOUT")[1] != expected or int(one("LAYOUT")[2]) < 3:
        raise ValueError(f"{path}: unexpected book or empty page range")
    frames = [row for row in lines if row[0] == "FRAME"]
    if [int(row[1]) for row in frames] != ([1] if check else [0, 1, 2, 1, 0]):
        raise ValueError(f"{path}: incomplete sequence")
    for row in frames:
        capture, draw, present, total = map(float, row[2:6])
        if not all(math.isfinite(t) and t >= 0 for t in (capture, draw, present, total)) or not math.isclose(
            capture + draw + present, total, abs_tol=0.001
        ):
            raise ValueError(f"{path}: invalid timing")
    if check and one("BGRA")[1:] != ["PASS", "5242880"]:
        raise ValueError(f"{path}: missing pixel comparison")
    skips = [int(row[1]) for row in lines if row[0] == "SKIPPED"]
    if len(skips) != int(one("PASS")[2]):
        raise ValueError(f"{path}: unmatched presentation callbacks")
    return {
        "font_ms": float(one("FONTS")[1]),
        "font_peak_MiB": int(one("FONTS")[2]) / 2**20,
        "layout_cumulative_ms": float(one("LAYOUT")[3]),
        "first_capture_ms": float(frames[0][2]),
        "first_draw_ms": float(frames[0][3]),
        "first_present_ms": float(frames[0][4]),
        "first_total_ms": float(frames[0][5]),
        "forward_ms": [float(row[5]) for row in frames[1:3]],
        "back_ms": [float(row[5]) for row in frames[3:]],
        "peak_MiB": int(one("PASS")[1]) / 2**20,
        "hits": int(frames[-1][6]),
        "skips": skips,
    }


def report(folder):
    for platform in ("mac", "pad"):
        for book in ("en", "zh"):
            prefix = f"{platform}-{book}"
            read(folder / f"{prefix}-check", check=True)
            runs = [read(folder / f"{prefix}-{i}") for i in range(1, 4)]
            print(prefix, "BGRA PASS")
            for key in runs[0]:
                values = [run[key] for run in runs]
                if key in ("hits", "skips"):
                    print(key, values)
                else:
                    if isinstance(values[0], list):
                        values = [sample for pair in values for sample in pair]
                    print(key, round(median(values), 3))


if __name__ == "__main__":
    report(Path(sys.argv[1]))
