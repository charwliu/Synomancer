"""Compare two independent Mac runs of TurnSelection on the same book and viewport."""
from pathlib import Path
import sys


def inspect(path, warm):
    rows = [line.split() for line in Path(path).read_text().splitlines() if line.strip()]

    def events(name):
        return [row[1:] for row in rows if row[0] == name]

    def single(name):
        matches = events(name)
        if len(matches) != 1:
            raise ValueError(f"{path}: expected one {name}, found {len(matches)}")
        return matches[0]

    single("DRAG_OK")
    loaded, count, at = single("INDEX_LOAD")
    total, done = single("TOTAL")
    starts = events("INDEX_START")
    batches = events("INDEX_BATCH")
    expected = int(count) if warm else 0
    if int(loaded) != expected or len(starts) != int(count) - expected or int(total) <= 0:
        raise ValueError(f"{path}: wrong number of restored or newly paginated sections")
    if any(row[1] == "true" for row in starts) or any(row[2] == "true" for row in batches):
        raise ValueError(f"{path}: pagination started or published while dragging")
    if not batches or batches[-1][0] != count or len(batches) >= int(count) or (warm and len(batches) != 1):
        raise ValueError(f"{path}: unexpected publication batches")
    drags = events("DRAG")
    if len(drags) != 7 or sorted(int(row[1]) for row in drags) != [0, 0, 0, 5, 5, 15, 15]:
        raise ValueError(f"{path}: incomplete drag series")
    first = (float(single("FIRST_READY")[0]) - float(single("OPEN_START")[0])) * 1000
    print(f"{path}: first={first:.2f}ms afterLookup={(float(done)-float(at))*1000:.2f}ms "
          f"restored={loaded}/{count} starts={len(starts)} batches={len(batches)} pages={total}")
    return count, total


def reflow(path, restored):
    rows = [line.split() for line in Path(path).read_text().splitlines() if line.strip()]
    ready = next(i for i, row in enumerate(rows) if row[0] == "REFLOW_READY")
    if any(row[0] == "INDEX_START" for row in rows[:ready]):
        raise ValueError(f"{path}: speculation during resize")
    starts = [row for row in rows[ready:] if row[0] == "INDEX_START"]
    loads = [row for row in rows if row[0] == "INDEX_LOAD"]
    batches = [row for row in rows[ready:] if row[0] == "INDEX_BATCH"]
    if not starts or not batches or len(loads) != 2 or int(loads[-1][1]) != restored:
        raise ValueError(f"{path}: unexpected resume boundary")
    idle = float(starts[0][3]) - float(rows[ready][3])
    if idle < 0.55 or rows[-1][0] != "DRAG_OK":
        raise ValueError(f"{path}: missing idle interval or incomplete run")
    print(f"{path}: restored={restored} idle={idle:.3f}s offset={rows[ready][1]}")
    return int(batches[-1][1])


if __name__ == "__main__":
    if inspect(sys.argv[1], False) != inspect(sys.argv[2], True):
        raise SystemExit("Spine length or page count changed after reopening")
    if len(sys.argv) == 5:
        checkpoint = reflow(sys.argv[3], 0)
        reflow(sys.argv[4], checkpoint)
