"""Compare ScreenCaptureKit changes or on-device Metal presentation callbacks for a group of same-rate turns."""
import sys
from pathlib import Path
from statistics import median


def measure(folder):
    lines = (folder / "reader.log").read_text().splitlines()
    if "FINISHED" not in lines:
        raise ValueError(f"Incomplete run in {folder}")
    hz, base = next(map(int, line.split()[1:]) for line in lines if line.startswith("SCREEN "))
    frames = sorted((float(t), signature) for _, t, signature in
                    (line.split() for line in lines if line.startswith("CONTENT ")))
    changes = [t for (_, a), (t, b) in zip(frames, frames[1:]) if a != b]
    # Device callbacks with zero presentedTime have no display timestamp.
    # Count them separately, never turn them into a gap or a successful present.
    if not frames:
        changes = sorted(float(line.split()[1]) for line in lines if line.startswith("PRESENT ")
                         and float(line.split()[1]) > 0)
    starts = [float(line.split()[2]) for line in lines if line.startswith("ARROW ")]
    ends = [float(line.split()[1]) for line in lines if line.startswith("DISPATCH ")]
    samples = [int(line.split()[1]) for line in lines if line.startswith("MEM ")]
    if len(starts) != 8 or len(ends) != 8 or len(samples) != 176:
        raise ValueError(f"Missing turn samples in {folder}")
    if any(not 0.4 <= b - a < 1 for a, b in zip(starts, starts[1:])):
        raise ValueError(f"Interrupted turn loop in {folder}")
    peak = max([base] + samples)
    turns = []
    for start, end in zip(starts, ends):
        times = [t for t in changes if start <= t < start + .300]
        if not times or (not frames and len(times) < 2):
            raise ValueError(f"No visible change in {folder} at {start}")
        turns.append((end - start, [t - start for t in times]))
    memory = (peak, peak - base, max(0, max(samples[22:]) - max(samples[:22])))
    return hz, turns, [x / 2**20 for x in memory]


def report(name, hz, turns, memory):
    gaps = [b - a for _, times in turns for a, b in zip(times, times[1:])]
    # Window capture can coalesce updates. This is a cadence estimate, not GPU telemetry.
    missed = sum(max(0, round(gap * hz) - 1) for gap in gaps)
    print(name, hz, "turns", len(turns), "changes", sum(len(t) for _, t in turns),
          "median dispatch/first/last ms %.2f %.2f %.2f" % (
              1000 * median(d for d, _ in turns), 1000 * median(t[0] for _, t in turns),
              1000 * median(t[-1] for _, t in turns)),
          "fps %.1f missed %d/%d" % (len(gaps) / sum(gaps), missed, missed + len(gaps)) if gaps else "fps/missed n/a",
          "peak/growth/extra after first MiB %.1f %.1f %.1f" % tuple(memory))


if __name__ == "__main__":
    runs = {}
    for folder in map(Path, sys.argv[1:]):
        rate, turns, memory = measure(folder)
        report(folder.name, rate, turns, memory)
        runs.setdefault(rate, []).append((turns, memory))
    for rate, group in runs.items():
        report("pooled", rate, [t for turns, _ in group for t in turns],
               [median(values) for values in zip(*(m for _, m in group))])
