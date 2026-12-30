"""Summarize cold launches per device/book. Keep readbacks out of timing."""
from pathlib import Path
from statistics import median
import argparse
import math


def read(path, check=False, require_stages=False):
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
    for mode in ("burst", "remount"):
        if path.name.endswith("-" + mode):
            outcome = one(mode.upper())
            if outcome[1] != "PASS" or int(outcome[2]) < 2:
                raise ValueError(f"{path}: no replacement submission")
    skips = [int(row[1]) for row in lines if row[0] == "SKIPPED"]
    if len(skips) != int(one("PASS")[2]):
        raise ValueError(f"{path}: unmatched presentation callbacks")
    # Original phase-one logs have no attempt numbers or FIRST record.
    if any(row[0] == "FIRST" or (row[0] == "SKIPPED" and len(row) > 2) for row in lines):
        first = one("FIRST")
        missed = [row for row in lines if row[0] == "SKIPPED" and row[1] == "1"]
        if not (0 <= int(first[1]) <= 3 and float(first[3]) >= float(first[2]) > 0):
            raise ValueError(f"{path}: invalid first presentation")
        if sorted(int(row[2]) for row in missed) != list(range(int(first[1]))):
            raise ValueError(f"{path}: incomplete retry sequence")
        if path.name.endswith("-recover"):
            if int(first[1]) < 2:
                raise ValueError(f"{path}: missing forced recovery")
        elif any(float(row[4]) != 0 for row in missed):
            raise ValueError(f"{path}: positive timestamp counted as a miss")
    timing = {}
    if not check:
        # An image-heavy leaf can cost a refresh interval more than its neighbor.
        # Keep both distributions instead of relying on the pooled median alone.
        for phase, row in zip(("forward_1", "forward_2", "back_1", "back_0"), frames[1:]):
            for metric, value in zip(("capture", "draw", "present", "total"), row[2:6]):
                timing[f"{phase}_{metric}_ms"] = float(value)
    stages = [row for row in lines if row[0] == "STAGE"]
    if stages or require_stages:
        if len(stages) != len(frames) + len(skips):
            raise ValueError(f"{path}: incomplete GPU timeline")
        for serial, row in enumerate(frames, 1):
            attempts = [step for step in stages if int(step[1]) == serial]
            if [int(step[2]) for step in attempts] != list(range(1 + skips.count(serial))):
                raise ValueError(f"{path}: incomplete attempts for frame {serial}")
            if any(float(step[-1]) != 0 for step in attempts[:-1]):
                raise ValueError(f"{path}: retry after successful presentation")
            raster, submitted, start, end, shown = map(float, attempts[-1][3:])
            if not (0 < raster <= submitted <= start <= end <= shown and math.isclose(
                    (shown - raster) * 1000, float(row[4]), abs_tol=0.001)):
                raise ValueError(f"{path}: invalid GPU or presentation clock for frame {serial}")
            phase = "first" if serial == 1 else "forward" if serial <= 3 else "back"
            if phase == "back" and int(row[6]) != serial - 3:
                raise ValueError(f"{path}: missing page cache hit")
            for key, delta in (("encode_retry", submitted - raster), ("queue", start - submitted),
                               ("gpu", end - start), ("display", shown - end)):
                timing.setdefault(f"{phase}_{key}_ms", []).append(delta * 1000)
    return {
        **timing,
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


def artwork(path):
    rows = [line.split() for line in path.read_text().splitlines() if line.startswith("BGRA_DIGEST ")]
    if len(rows) != 1 or len(rows[0]) != 7:
        raise ValueError(f"{path}: expected two artwork digests")
    hashes = rows[0][3], rows[0][6]
    if hashes[0] == hashes[1] or any(len(h) != 64 or len(bytes.fromhex(h)) != 32 for h in hashes):
        raise ValueError(f"{path}: invalid artwork digests")
    return hashes


def report(folder, count=3, extended=False, require_stages=False, baseline=None):
    for platform in ("mac", "pad"):
        for mode in ("recover", "burst", "remount"):
            sample = folder / f"{platform}-{mode}"
            if extended or sample.exists():
                read(sample, check=True)
                print(platform, mode, "BGRA PASS")
        for book in ("en", "zh"):
            prefix = f"{platform}-{book}"
            sample = folder / f"{prefix}-check"
            read(sample, check=True)
            if baseline is not None:
                reference = baseline / sample.name
                read(reference, check=True)
                if artwork(sample) != artwork(reference):
                    raise ValueError(f"{prefix}: original page or patched pixels changed")
                print(prefix, "artwork matches baseline")
            runs = [read(folder / f"{prefix}-{i}", require_stages=require_stages)
                    for i in range(1, count + 1)]
            if any(run.keys() != runs[0].keys() for run in runs):
                raise ValueError(f"{prefix}: mixed timing formats")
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
    parser = argparse.ArgumentParser()
    parser.add_argument("folder", type=Path)
    parser.add_argument("--count", type=int, default=3)
    parser.add_argument("--extended", action="store_true", help="require recover, burst and remount probes")
    parser.add_argument("--stages", action="store_true", help="require GPU and presentation timestamps")
    parser.add_argument("--baseline", type=Path, help="compare original and patched BGRA digests")
    args = parser.parse_args()
    if args.count < 1:
        parser.error("--count must be positive")
    report(args.folder, args.count, args.extended, args.stages, args.baseline)
