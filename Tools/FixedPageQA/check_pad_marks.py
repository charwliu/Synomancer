"""Check iPad highlight drawable samples and report latency in milliseconds."""
import math
import statistics
import sys
from collections import defaultdict

colors = dict(green="83df76", blue="8db8ff", pink="ff93b4", purple="caabff", yellow="ffdb00")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def analyze(path, count, *, screen=False, prepared=False):
    with open(path, encoding="utf-8", errors="replace") as source:
        lines = source.readlines()
    events = defaultdict(dict)
    touch = None
    done = False
    previous = 0
    for line in lines:
        parts = line.split()
        if parts[:1] == ["TOUCH"]:
            touch = float(parts[1])
        if parts[:2] == ["PAD", "done"]:
            done = int(parts[2]) == count
        if parts[:1] != ["PAD"] or not parts[1].isdigit():
            continue
        step, tag, time = int(parts[1]), parts[2], float(parts[3])
        require(1 <= step <= count and math.isfinite(time) and time >= 0, line)
        row = events[step]
        if tag == "underline":
            raise ValueError("Underline tapped instead of a color")
        if tag in colors:
            require(tag == list(colors)[(step - 1) % 5], line)
            row["expected"] = colors[tag]
            if touch is not None:
                row["touch"] = touch
                touch = None
            tag = "action"
        if tag == "present":
            require("expected" in row, line)
            require(step == previous + 1, line)
            previous = step
            histogram = dict(pair.split("=") for pair in parts[4].split(","))
            require(int(histogram.get("ff" + row["expected"], "0")) > 1000, line)
            for rgb in colors.values():
                if rgb != row["expected"]:
                    require(int(histogram.get("ff" + rgb, "0")) < 100, line)
        require(tag not in row, line)
        row[tag] = time
    require(done and previous == count and len(events) == count, path)
    print("changes", count, "prepared", sum("hit" in r for r in events.values()),
          "zero presentation timestamps", sum(r["present"] == 0 for r in events.values()))
    stages = ["action", "defaults", "saved", "actionEnd", "repaint", "publish", "submit", "present"]
    if count == 5:
        stages.insert(0, "touch")
    for start, end in [*zip(stages, stages[1:]), ("action", "present"), (stages[0], "publish")]:
        values = sorted((row[end] - row[start]) * 1000 for row in events.values() if row[end] > 0)
        if not values:
            raise ValueError("no valid samples")
        require(values[0] >= 0, (start, end, values))
        print(start, end, "P50 %.3f P95 %.3f max %.3f" %
              (statistics.median(values), values[math.ceil(len(values) * .95) - 1], values[-1]))
    samples = 0
    last_step = 0
    for line in lines:
        if not line.startswith("SCREEN "):
            continue
        parts = line.split()
        step = int(parts[1])
        require(last_step <= step <= count and step > 0, line)
        last_step = step
        actual, sep, pixels = parts[4].partition("=")
        if not sep or "," in pixels or int(pixels) < 1000:
            raise ValueError("Missing or mixed screen colors: " + line)
        row = events[step]
        old = events[step - 1]["expected"] if step > 1 else colors["yellow"]
        if actual == "ff" + row["expected"]:
            row.setdefault("seen", float(parts[2]))
        elif actual != "ff" + old or "seen" in row:
            raise ValueError("Unexpected screen pixel or rollback: " + line)
        samples += 1
    if screen and not samples:
        raise ValueError("No screen samples")
    if prepared and not all("hit" in row for row in events.values()):
        raise ValueError("Missing prepared patch")
    if samples:
        require(all("seen" in row for row in events.values()), "Missing screen transition")
        print("screen samples", samples)
    if count == 5:
        print("touch to present", [round((r["present"]-r["touch"])*1000, 2) for r in events.values() if r["present"] > 0])


if __name__ == "__main__":
    analyze(sys.argv[1], 5 if "--manual" in sys.argv else 30,
            screen="--screen" in sys.argv, prepared="--prepared" in sys.argv)
