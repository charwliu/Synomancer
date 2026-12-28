"""Match a right-click menu activation to its publication and first visible window frame."""

import math
import statistics
import sys
from pathlib import Path


def intervals(folder):
    frames = []
    for line in (folder / "frames.log").read_text().splitlines():
        fields = line.split()
        if fields and fields[0] == "FRAME":
            frames.append((float(fields[2]), fields[1]))
    events = []
    for line in (folder / "events.log").read_text().splitlines():
        fields = line.split()
        if not events and fields[:2] == ["PUBLISHED", "yellow"]:
            continue  # Initial asynchronous publication may follow SEED.
        if fields and fields[0] in ("EVENT", "PUBLISHED"):
            events.append((float(fields[2]), fields[1]))
    if not frames or not events:
        raise ValueError("No captured frames or mouse events")
    # Never discard an unfinished interaction or pair it with a later retry.
    for index in range(0, len(events), 4):
        batch = events[index:index + 4]
        if len(batch) != 4 or [kind for _, kind in batch[:3]] != ["3", "1", "2"] or batch[3][1].isdigit():
            raise ValueError(f"Incomplete right-click sequence at {batch[0][0]}: {batch}")
        (opened, _), (down, _), (up, _), (published, target) = batch
        following = events[index + 4][0] if index + 4 < len(events) else math.inf
        deadline = min(up + 2, following)
        old = next((name for stamp, name in reversed(frames) if stamp <= opened), None)
        if not old or old in ("none", target) or not opened <= down <= up <= published:
            raise ValueError(f"Invalid transition at {up}")
        match = next((stamp for stamp, name in frames if published <= stamp < deadline and name == target), None)
        if match is None:
            raise ValueError(f"No {target} window frame after publication at {published}")
        # A matched frame alone cannot rule out a blank flash or a stale repaint.
        for stamp, name in frames:
            if opened < stamp < following:
                required = old if stamp < match else target
                if name != required:
                    raise ValueError(f"Unstable highlight at {stamp}: expected {required}, saw {name}")
        yield target, (published - up) * 1000, (match - up) * 1000, (match - down) * 1000


def main():
    rows = list(intervals(Path(sys.argv[1])))
    if not rows:
        raise ValueError("No complete right-click sequences")
    print("style mouseUp-publication mouseUp-frame mouseDown-frame (ms)")
    for name, *values in rows:
        print(name, *(round(value, 2) for value in values))
    for target in sorted({row[0] for row in rows}) + ["all"]:
        selected = [row for row in rows if target == "all" or row[0] == target]
        for label, values in [
            ("up-publication", [row[1] for row in selected]),
            ("up-frame", [row[2] for row in selected]),
            ("down-frame", [row[3] for row in selected]),
            ("publication-frame", [row[2] - row[1] for row in selected]),
        ]:
            values.sort()
            print(target, len(values), label, "median/p95/max", *(round(t, 2) for t in
                  (statistics.median(values), values[math.ceil(len(values) * .95) - 1], max(values))))


if __name__ == "__main__":
    main()
