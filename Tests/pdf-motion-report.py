"""Summarize one PDFSurfaceBenchmark book= run per file, with optional readback.

Only nonzero Metal presentation timestamps within the input interval count
toward FPS. Include the settling interval for submission and coverage checks.
"""

import math
import statistics
import sys
from pathlib import Path


def check_blank_frames(rows, ids, prefix):
    """Check no-ink frames against independent pdftoppm grayscale page rasters."""
    images = {}
    seen, unexpected = set(), set()
    for row in rows:
        if row[0] != "REGION" or row[1] not in ids:
            continue
        _, frame, page, *rect = row
        seen.add(frame)
        if page not in images:
            file = Path(f"{prefix}-{int(page):03d}.pgm")
            magic, size, depth, pixels = file.read_bytes().split(b"\n", 3)
            w, h = map(int, size.split())
            if magic != b"P5" or depth != b"255" or len(pixels) != w * h:
                raise ValueError(f"Unsupported reference {file}")
            images[page] = w, h, pixels
        w, h, pixels = images[page]
        left, top, right, bottom = map(float, rect)
        x0, x1 = max(0, int(w * left)), min(w, math.ceil(w * right))
        for y in range(max(0, int(h * top)), min(h, math.ceil(h * bottom))):
            if min(pixels[y * w + x0:y * w + x1], default=255) < 240:
                unexpected.add(frame)
                break
    if ids != seen or unexpected:
        raise ValueError(f"Missing region {ids - seen}, unexpected blank {unexpected}")


def report(path, prefix):
    log = path.read_text()
    phases = log.split("BEGIN ")[1:]
    if len(phases) != 3 or "\nPASS " not in log:
        raise ValueError(f"{path}: incomplete run")
    for phase in phases:
        header, *lines = phase.splitlines()
        name, _, before = header.split()
        rows = [line.split() for line in lines if line.strip()]

        def events(tag):
            return [row for row in rows if row[0] == tag]

        def by_id(tag):
            records = events(tag)
            result = {row[1]: row for row in records}
            if len(result) != len(records):
                raise ValueError(f"{path}: duplicate {tag} callback in {name}")
            return result

        ticks = events("TICK")
        start = float(ticks[0][4])
        stop = float(events("STOP")[0][2])
        end = events("END")[0]
        frames, gpu, displays, ink = map(by_id, ("FRAME", "GPU", "SHOW", "INK"))
        if (int(end[3]) - int(before) != len(frames) or frames.keys() != gpu.keys()
                or frames.keys() != displays.keys() or (ink and frames.keys() != ink.keys())):
            raise ValueError(f"{path}: unmatched {name} events")
        if int(end[4]) < 1 or int(end[6]) != 0:
            raise ValueError(f"{path}: missing final presentation or bitmap fallback")
        shown = {i: float(row[2]) for i, row in displays.items() if float(row[2]) > 0}
        times = sorted(t for t in shown.values() if start <= t <= stop)
        gaps = sorted((b - a) * 1000 for a, b in zip(times, times[1:]))
        p95 = gaps[math.ceil(0.95 * len(gaps)) - 1] if gaps else math.nan
        period = statistics.median(float(row[3]) for row in ticks)
        missed = sum(max(0, round(gap / (1000 * period)) - 1) for gap in gaps)
        partial = sum(float(frames[i][3]) + 1 < float(frames[i][4]) for i in shown)
        empty = sum(float(frames[i][3]) == 0 for i in shown)
        blank = {i for i in shown if int(ink[i][2]) == 0} if ink else set()
        white = len(blank) if ink else "-"
        if prefix:
            if not ink:
                raise ValueError("Reference checks require readback")
            check_blank_frames(rows, blank, prefix)
        ordered = sorted((t, i) for i, t in shown.items() if start <= t <= stop)
        slow = [(i, j) for (a, i), (b, j) in zip(ordered, ordered[1:]) if b - a > 0.031]
        commit = [float(gpu[j][5]) - float(gpu[i][5]) for i, j in slow]
        execution = [float(gpu[j][7]) - float(gpu[j][6]) for _, j in slow]
        if slow:
            print(path.name, name, f"over31ms={len(slow)}",
                  f"commit_gap_ms={statistics.median(commit)*1000:.3f}",
                  f"gpu_ms={statistics.median(execution)*1000:.3f}", file=sys.stderr)
        print(path.name, name, f"fps={len(times)/(stop-start):.2f}",
              f"p95_ms={p95:.2f}", f"max_ms={max(gaps, default=math.nan):.2f}",
              f"missed_intervals={missed}", f"submitted={len(frames)}",
              f"skipped={len(frames)-len(shown)}", f"partial={partial}",
              f"empty={empty}", f"no_ink={white}", f"peak_MiB={int(end[5])/2**20:.2f}")


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", help="Prefix of pdftoppm -gray -scale-to 1200 outputs (NNN pages)")
    parser.add_argument("logs", type=Path, nargs="+")
    args = parser.parse_args()
    for path in args.logs:
        report(path, args.reference)
