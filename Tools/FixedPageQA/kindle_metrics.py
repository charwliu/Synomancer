"""Compare two 2x KindleReader captures. Requires NumPy and Pillow."""
from pathlib import Path
import sys

import numpy as np
from PIL import Image


def measure(folder):
    def rgb(name):
        with Image.open(folder / (name + ".png")) as image:
            if image.size != (1520, 1864):
                raise ValueError(f"Unexpected geometry {image.size}")
            return np.asarray(image.convert("RGB"))[64:]

    lines = (folder / "reader.log").read_text().splitlines()
    turns = [float(line.split()[2]) for line in lines if line.startswith("TURN ")]
    if len(turns) != 8 or "FINISHED" not in lines:
        raise ValueError(f"Incomplete run in {folder}")
    memory = next(line.split()[1:] for line in lines if line.startswith("MEMORY "))
    page = rgb("page-1")
    if np.array_equal(page, rgb("page-2")) or np.count_nonzero(page[:, :, 1] < 160) < 1000:
        raise ValueError(f"Empty or unchanged page in {folder}")
    # Below the heading artwork, or the full page for short one-paragraph openings.
    gray = page[900:, :, 1].astype(float)
    if (gray < 100).sum() < 1000:
        gray = page[:, :, 1].astype(float)
    gradient = np.abs(np.diff(gray, axis=1))
    edge = np.sum(gradient ** 2) / np.sum(gradient)
    drag = rgb("drag")
    changed = np.any(drag != page, axis=2)
    cleared = np.any(rgb("clear") != page, axis=2).sum()
    returned = np.any(rgb("page-3") != page, axis=2).sum()

    def ink(frame, tint):
        # Use neighboring tinted pixels to locate the stroke interiors even
        # when the stroke itself has kept its original neutral color.
        neighbors = sum(np.roll(tint.astype(int), dx, axis=1) for dx in (-4, -2, 2, 4))
        core = (neighbors >= 2) & (page.max(axis=2) < 50)
        if core.sum() < 20:
            raise ValueError(f"Missing highlighted text in {folder}")
        return np.median(frame[core], axis=0).astype(int).tolist()

    amber = (drag[:, :, 0].astype(int) - drag[:, :, 2] > 10) & changed
    rows = amber.sum(axis=1) > 10
    outside = int(changed[~(rows | np.roll(rows, 1) | np.roll(rows, -1))].sum())
    print(folder.name, "edge %.2f median %.2f max %.2f MiB" % (edge, np.median(turns), max(turns)),
          *(round(int(v) / 2**20, 1) for v in memory), "outside/clear/back", outside, cleared, returned,
          "drag", ink(drag, amber))
    if not rows.any() or outside or cleared or returned:
        raise ValueError(f"Missing selection or unstable page in {folder}")
    if (folder / "green.png").exists():
        green = rgb("green")
        tint = (green[:, :, 1].astype(int) - green[:, :, 0] > 15) & np.any(green != page, axis=2)
        removed = np.any(rgb("removed") != page, axis=2).sum()
        print("green", ink(green, tint), "removed", removed)
        if removed or max(ink(drag, amber)) > 60 or max(ink(green, tint)) > 60:
            raise ValueError(f"Washed out ink or unstable mark in {folder}")
    return turns


if __name__ == "__main__":
    timings = [t for path in sys.argv[1:] for t in measure(Path(path))]
    print("turns", len(timings), "p50/p95/max", np.percentile(timings, [50, 95, 100]))
