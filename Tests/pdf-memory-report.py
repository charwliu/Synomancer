"""Summarize PDFSurfaceBenchmark book=... memoryTrace separately from timing runs."""
from pathlib import Path
import argparse


def report(path):
    rows = [line.split() for line in path.read_text().splitlines() if line.strip()]
    begins = [i for i, row in enumerate(rows) if row[0] == "BEGIN"]
    if [rows[i][1] for i in begins] != ["scroll", "inertia", "zoom"] or not any(r[0] == "PASS" for r in rows):
        raise ValueError(f"{path}: incomplete motion run")
    previous = int(next(row[-1] for row in rows if row[0] == "BOOK"))
    for i, j in zip(begins, begins[1:] + [len(rows)]):
        name = rows[i][1]
        end, = (k for k in range(i, j) if rows[k][:2] == ["END", name])
        frames = [row[1] for row in rows[i:end] if row[0] == "FRAME"]
        samples = [row for row in rows[i:end] if row[0] == "MEM"]
        if not frames or frames != [row[1] for row in samples] or len(set(frames)) != len(frames):
            raise ValueError(f"{path}: missing or duplicate {name} frame samples")
        peak = int(rows[end][5])
        gpu = tiles = 0
        for row in samples:
            process, allocated, visible, count = map(int, row[2:])
            if not previous <= process <= peak or min(allocated, visible, count) < 0:
                raise ValueError(f"{path}: invalid memory counters on frame {row[1]}")
            previous = process
            gpu = max(gpu, allocated)
            tiles = max(tiles, visible)
        previous = peak
        print(path.name, name, f"frames={len(frames)}", f"peak_MiB={peak/2**20:.2f}",
              f"device_sample_max_MiB={gpu/2**20:.2f}", f"frame_tiles_max_MiB={tiles/2**20:.2f}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("logs", type=Path, nargs="+")
    for log in parser.parse_args().logs:
        report(log)
