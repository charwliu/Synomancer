"""Summarize PDF_FRAME_TRACE timings or join them to a Mac Animation Hitches trace."""
import argparse
import bisect
import csv
import math
import subprocess
import sys
import xml.etree.ElementTree as ET


def export(trace, schema):
    query = f'/trace-toc/run[@number="1"]/data/table[@schema="{schema}"]'
    result = subprocess.check_output(["xcrun", "xctrace", "export", "--input", trace, "--xpath", query])
    root = ET.fromstring(result)
    refs = {v.get("id"): v for v in root.iter() if v.get("id")}
    for row in root.findall("./node/row"):
        yield [refs.get(v.get("ref"), v) for v in row]


def frames(trace, display):
    # Exported start times are ns from trace start. CACurrentMediaTime uses
    # mach_absolute_time, not wall time or time since the last system wake.
    info = next(export(trace, "time-info"))
    numerator, denominator = map(int, info[3].get("fmt").split("/"))
    origin = int(info[1].text) * numerator / denominator
    result = []
    for start, duration, screen, frame, *_ in export(trace, "hitches-frame-lifetimes"):
        if screen.text == display:
            begin = (origin + int(start.text)) / 1e9
            result.append((begin + int(duration.text) / 1e9, begin, frame.text))
    if not result:
        raise ValueError(f"No frame lifetimes for {display}")
    renders = {}
    for start, duration, screen, _, frame, *_ in export(trace, "hitches-renders"):
        if screen.text == display:
            begin = (origin + int(start.text)) / 1e9
            renders.setdefault(frame.text, []).append((begin, begin + int(duration.text) / 1e9))
    return sorted(result), renders


def read_events(log):
    gpu, shown, turns = {}, {}, []
    book = None
    for line in log:
        fields = line.split()
        if fields[:3] == ["Metal", "PDF", "pages"]:
            book = int(fields[3])
        elif fields[:1] == ["GPU"]:
            commit, start, end = map(float, fields[1:])
            gpu[commit] = (start, end)
        elif fields[:1] == ["SHOW"]:
            admitted, acquired, commit, presented = map(float, fields[1:])
            if presented >= commit:
                shown.setdefault(presented, []).append((admitted, acquired, commit))
        elif fields[:1] == ["START"]:
            turns.append((book, float(fields[1]), float(fields[2]), dict(zip(fields[3::2], fields[4::2]))))

    return gpu, shown, turns


def summarize(log, output):
    """Pair request and GPU timestamps without inferring WindowServer frame IDs."""
    lines = list(log)
    if any("PDF rendering test failed" in line for line in lines):
        raise ValueError("Failed test run")
    gpu, shown, turns = read_events(lines)
    groups = {}
    for pages, request, presented, flags in turns:
        draws = [v for v in shown.get(presented, []) if v[0] >= request]
        if len(draws) != 1 or draws[0][2] not in gpu or flags.get("foreground") != "true":
            raise ValueError(f"Unmatched or background turn at {request}")
        commit = draws[0][2]
        start, end = gpu[commit]
        if not request <= commit <= start <= end <= presented:
            raise ValueError(f"Invalid timing at {request}")
        groups.setdefault(pages, []).append(((end - request) * 1000, (presented - end) * 1000,
                                             (presented - request) * 1000))
    if not groups or any(len(samples) != 100 for samples in groups.values()):
        raise ValueError("Expected one complete 100-turn run per book")
    writer = csv.writer(output)
    writer.writerow(["pages", "samples", "request_to_gpu_end_p95_ms", "gpu_end_to_display_p95_ms",
                     "request_to_display_p95_ms"])
    for pages, samples in groups.items():
        rank = math.ceil(len(samples) * 0.95) - 1
        writer.writerow([pages, len(samples), *(round(sorted(seg)[rank], 3) for seg in zip(*samples))])


def stages(log, output):
    """Use only a confirmed drawable. Report retries separately from first attempts."""
    lines = list(log)
    gpu, shown, turns = read_events(lines)
    completed = [line.split() for line in lines if line.startswith("N ")]
    if (len(turns) != 100 or len(completed) != 1 or completed[0][:2] != ["N", "100"]
            or completed[0][-6:] != ["cancelled", "0", "failures", "0", "pending", "0"]
            or any("PDF rendering test failed" in line for line in lines)):
        raise ValueError("Expected a successful 100-turn takeover run")
    mounts, accepted, callbacks = {}, {}, {}
    events = {"MOUNT": mounts, "ACCEPT": accepted, "CALLBACK": callbacks}
    for line in lines:
        fields = line.split()
        if fields and fields[0] in events:
            records = events[fields[0]]
            key = float(fields[1])
            if key in records:
                raise ValueError(f"Duplicate {fields[0]} timestamp: {key}")
            records[key] = tuple(map(float, fields[2:]))
    groups = {}
    for _, request, presented, flags in turns:
        draws = [v for v in shown.get(presented, []) if v[0] >= request]
        exchanges = [key for key in accepted if request <= key <= presented]
        if len(draws) != 1 or len(exchanges) != 1 or flags["foreground"] != "true":
            raise ValueError(f"Ambiguous or background turn at {request}")
        admitted, acquired, commit = draws[0]
        exchange = exchanges[0]
        if exchange not in mounts or commit not in gpu or commit not in callbacks:
            raise ValueError(f"Missing submission or callback for {request}")
        start, end = gpu[commit]
        callback, resumed = callbacks[commit]
        times = [request, exchange, mounts[exchange][0], admitted, acquired, commit,
                 start, end, presented, callback, resumed, accepted[exchange][0]]
        if times != sorted(times) or not all(map(math.isfinite, times)):
            raise ValueError(f"Inconsistent clocks at {request}: {times}")
        durations = [b - a for a, b in zip(times, times[1:])]
        durations.extend([presented - request, times[-1] - request])
        group = "retry" if flags["retry"] == "true" else "hit" if flags["hit"] == "true" else "miss"
        for name in ("all", group):
            groups.setdefault(name, []).append(durations)
    writer = csv.writer(output)
    writer.writerow(["group", "samples", "stage", "p50_ms", "p95_ms"])
    names = ["prepare", "exchange_to_publish", "setup_to_admit", "drawable", "encode", "queue",
             "gpu", "gpu_end_to_display", "callback", "main_actor", "confirm", "to_display", "to_confirm"]
    for group, samples in groups.items():
        for name, values in zip(names, zip(*samples)):
            ordered = sorted(values)
            writer.writerow([group, len(samples), name,
                             *(round(1000 * ordered[math.ceil(len(values) * p) - 1], 3) for p in (0.5, 0.95))])


def analyze(log, timeline, renders, output):
    gpu, shown, turns = read_events(log)
    writer = csv.writer(output)
    writer.writerow(["pages", "request_s", "display_ms", "foreground", "retry", "match",
                     "frame_id", "admit_ms", "acquired_ms", "commit_ms", "gpu_start_ms",
                     "gpu_end_ms", "frame_start_ms", "frame_duration_ms",
                     "prior_frame_id", "prior_render_start_ms", "prior_render_end_ms", "prior_display_ms"])
    ends = [row[0] for row in timeline]
    # Avoid assigning the nearest frame when a trace has a gap, or two
    # frame lifetimes end at the same refresh. All times except duration
    # are offsets from the original request, including any retries.
    matched = 0
    for pages, request, presented, flags in turns:
        row = [pages, request, round((presented - request) * 1000, 4),
               flags.get("foreground", ""), flags.get("retry", "")]
        index = bisect.bisect_left(ends, presented - 0.0001)
        candidates = timeline[index:bisect.bisect_right(ends, presented + 0.0001)]
        draws = [v for v in shown.get(presented, []) if v[0] >= request]
        if len(candidates) != 1 or len(draws) != 1 or draws[0][2] not in gpu:
            writer.writerow(row + ["unmatched"] + [""] * 12)
            continue
        end, begin, frame = candidates[0]
        offsets = (*draws[0], *gpu[draws[0][2]], begin)
        # Report the prior display render only when its refresh occurred
        # after the request. It may contain updates from unrelated processes.
        prior = [""] * 4
        if index and ends[index - 1] > request:
            refresh, _, previous = timeline[index - 1]
            spans = renders.get(previous, [])
            if len(spans) == 1 and (index == 1 or ends[index - 2] != refresh):
                prior = [previous] + [round((v - request) * 1000, 4) for v in (*spans[0], refresh)]
        writer.writerow(row + ["matched", frame] + [round((v - request) * 1000, 4) for v in offsets]
                        + [round((end - begin) * 1000, 4)] + prior)
        matched += 1
    return matched, len(turns)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("trace", nargs="?")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--stages", action="store_true", help="Summarize a --takeover frame trace")
    mode.add_argument("--summary", action="store_true", help="Summarize foreground Metal timings without a trace")
    parser.add_argument("log", type=argparse.FileType("r"))
    parser.add_argument("--display", help="Instruments display name, e.g. Display 1")
    args = parser.parse_args()
    if args.stages:
        stages(args.log, sys.stdout)
        sys.exit(0)
    if args.summary:
        summarize(args.log, sys.stdout)
        sys.exit(0)
    if not args.trace or not args.display:
        parser.error("Provide trace and --display or use --summary")
    count, total = analyze(args.log, *frames(args.trace, args.display), sys.stdout)
    print(f"Matched {count}/{total} turns", file=sys.stderr)
    if not count:
        sys.exit(1)
