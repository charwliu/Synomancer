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


def trace_summary(path, name, events, verify=False):
    stages = events("MOTION")
    if not stages:
        return []
    # Prefetch events use a page number. Regular passes use a viewport generation.
    starts, latest = {}, {}
    ahead, ready = {}, {}
    costs, preparation, lead, hits = [], [], [], []
    measured = set()
    prepared, waiting, dispatch = [], [], []
    encodes = [float(row[3]) for row in stages if row[1] == "encode"]
    for _, event, token, stamp in stages:
        t = float(stamp)
        if event == "prefetch":
            ahead[token] = t
            ready.pop(token, None)
            measured.discard(token)
        elif event == "bytes":
            if verify and (token not in ahead or not 0 < t <= 9 * 2**20):
                raise ValueError(f"{path}: unexpected prefetch cost {t} on page {token}")
            measured.add(token)
            costs.append(int(t))
        elif event == "prefetched" and token in ahead:
            if verify and (token not in measured or t < ahead[token]):
                raise ValueError(f"{path}: invalid preparation on page {token}")
            ready[token] = t
            preparation.append(t - ahead.pop(token))
        elif event == "hit" and token in ready:
            if verify and t < ready[token]:
                raise ValueError(f"{path}: reversed prefetch time on page {token}")
            lead.append(t - ready.pop(token))
            hits.append(int(token))
        elif verify and event in ("prefetched", "hit"):
            raise ValueError(f"{path}: unexpected {event} on page {token}")
        elif event == "prepare":
            starts[token] = t
        elif event == "defer":
            latest[token] = t
        elif event == "ready" and token in starts:
            prepared.append(t - starts[token])
            if token in latest:
                waiting.append(t - latest[token])
            # Next actual composition, possibly for a newer viewport.
            next_encode = next((e for e in encodes if e >= t), None)
            if next_encode is not None:
                dispatch.append(next_encode - t)
    tile_cpu = [float(row[4]) - float(row[3]) for row in events("TILE") if row[2] == "prepared"]

    def ms(samples):
        return round(statistics.median(samples) * 1000, 3) if samples else "-"

    if ahead or preparation:
        print(path.name, name, f"prefetch_ready={len(preparation)}", f"hits={len(lead)}",
              f"prefetch_ms={ms(preparation)}", f"lead_ms={ms(lead)}",
              f"max_prefetch_bytes={max(costs, default=0)}", file=sys.stderr)
    print(path.name, name, f"passes={len(prepared)}/{len(starts)}",
          f"pass_ms={ms(prepared)}", f"tile_cpu_ms={ms(tile_cpu)}",
          f"deferred_passes={len(waiting)}", f"latest_to_ready_ms={ms(waiting)}",
          f"ready_to_next_encode_ms={ms(dispatch)}", file=sys.stderr)
    return hits


def refill_summary(path, name, events, verify):
    starts, costs, ready, hits = {}, {}, {}, []
    for _, event, page, value in events("MOTION"):
        t = float(value)
        if event == "refill":
            starts[page] = t
            costs.pop(page, None)
            ready.pop(page, None)
        elif event == "refillBytes":
            if verify and (page not in starts or not 0 < t <= 9 * 2**20):
                raise ValueError(f"{path}: invalid fitted texture cost {t} on page {page}")
            costs[page] = int(t)
        elif event == "refilled":
            if verify and (page not in costs or page not in starts or t < starts[page]):
                raise ValueError(f"{path}: invalid refill completion on page {page}")
            ready[page] = t
        elif event == "refillHit":
            if page not in ready or page not in starts or page not in costs or t < ready[page]:
                if verify:
                    raise ValueError(f"{path}: unmatched refill on page {page}")
                continue
            end = ready.pop(page)
            print(path.name, name, f"refill_page={page}", f"fitted_bytes={costs[page]}",
                  f"refill_ms={(end-starts.pop(page))*1000:.3f}",
                  f"ready_to_use_ms={(t-end)*1000:.3f}", file=sys.stderr)
            hits.append(int(page))
    return hits


def zoom_intervals(path, ordered, start, frames, gpu):
    """Decompose the initial pair and slow intervals in display order."""
    for index, ((first, i), (second, j)) in enumerate(zip(ordered, ordered[1:])):
        if index and second - first <= 0.020:
            continue
        request, ready, draw, commit, begin, finish, _ = map(float, gpu[j][2:])
        stages = {
            "offset": first - start,
            "gap": second - first,
            "commit_gap": commit - float(gpu[i][5]),
            "previous_gpu_end_to_show": first - float(gpu[i][7]),
            "show_to_next_commit": commit - first,
            "request_to_ready": ready - request,
            "ready_to_draw": draw - ready,
            "encode": commit - draw,
            "queue": begin - commit,
            "execution": finish - begin,
            "gpu_end_to_show": second - finish,
        }
        print(path.name, "zoom", "slow" if index else "initial", f"ids={i},{j}",
              f"previews={frames[i][2]},{frames[j][2]}",
              *(f"{k}_ms={v*1000:.3f}" for k, v in stages.items()), file=sys.stderr)


def report(path, prefix, expected_hits=None, expected_refills=None, verify_startup=False, verify_zoom=False):
    log = path.read_text()
    phases = log.split("BEGIN ")[1:]
    if len(phases) != 3 or "\nPASS " not in log:
        raise ValueError(f"{path}: incomplete run")
    hits, refills = [], []
    startup_seen = zoom_seen = False
    for phase in phases:
        timed, separator, jump = phase.partition("\nREPOSITION")
        if separator:
            callbacks = [line.split() for line in jump.splitlines() if line.startswith("SHOW ")]
            if not any(float(row[2]) > 0 for row in callbacks):
                raise ValueError(f"{path}: no body page presented before zoom")
            skipped_jump = sum(float(row[2]) == 0 for row in callbacks)
            print(path.name, f"jump_skipped={skipped_jump}/{len(callbacks)}", file=sys.stderr)
        header, *lines = timed.splitlines()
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

        refills.extend(refill_summary(path, name, events, verify=expected_refills is not None))
        hits.extend(trace_summary(path, name, events, verify=expected_hits is not None))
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
        if name == "scroll" and gaps:
            # Count intervals by the start of the gap so a stall that crosses
            # the cutoff is still attributed to the initial scroll.
            early = [(b - a, a - start) for a, b in zip(times, times[1:]) if a - start < 0.150]
            if early:
                duration, offset = max(early)
                print(path.name, name, f"first150_max_ms={duration*1000:.2f}",
                      f"gap_start_ms={offset*1000:.2f}", file=sys.stderr)
        p95 = gaps[math.ceil(0.95 * len(gaps)) - 1] if gaps else math.nan
        period = statistics.median(float(row[3]) for row in ticks)
        missed = sum(max(0, round(gap / (1000 * period)) - 1) for gap in gaps)
        partial = sum(float(frames[i][3]) + 1 < float(frames[i][4]) for i in shown)
        empty = sum(float(frames[i][3]) == 0 for i in shown)
        blank = {i for i in shown if int(ink[i][2]) == 0} if ink else set()
        white = len(blank) if ink else "-"
        if name == "zoom" and ink and "REPOSITION" in log:
            ratios = [int(ink[i][2]) / max(1, int(ink[i][3])) for i in shown]
            if not ratios or min(ratios) < 0.01:
                raise ValueError(f"{path}: zoom needs a content-rich page, min ink {min(ratios, default=0)}")
            print(path.name, "minimum_zoom_ink", f"{min(ratios):.2%}", file=sys.stderr)
        if prefix:
            if not ink:
                raise ValueError("Reference checks require readback")
            check_blank_frames(rows, blank, prefix)
        ordered = sorted((t, i) for i, t in shown.items() if start <= t <= stop)
        if name == "zoom":
            if verify_zoom:
                if len(ordered) < 2 or [int(i) for _, i in ordered[:2]] != [int(before) + 1, int(before) + 2]:
                    raise ValueError(f"{path}: missing or reordered initial zoom presentations")
                if len(frames) != len(shown) or partial or empty:
                    raise ValueError(f"{path}: skipped or incomplete zoom frames")
            zoom_seen = True
            zoom_intervals(path, ordered, start, frames, gpu)
        if name == "scroll" and len(ordered) >= 2:
            # Join by submission ID, not by callback order. The next request can
            # arrive before the first presentation, so preserve the signed gap.
            (first, i), (second, j) = ordered[:2]
            request, ready, draw, submitted, begin, finish, completed = map(float, gpu[i][2:])
            # BookMotion sends the initial offset at t=0. Retain the original
            # time origin and separately measure from the first moving tick.
            offsets = events("OFFSET")
            scheduled = by_id("SCHEDULED")
            offset = next((row for row in offsets if float(row[3]) != 0), None)
            tick = next((row for row in ticks if float(row[2]) > float(ticks[0][2])), None)
            moved = float(offset[1]) if offset else (float(tick[4]) if tick else math.nan)
            if offset:
                tick = next((row for row in reversed(ticks) if float(row[4]) <= moved), None)
            target = float(tick[2]) if tick else math.nan
            if verify_startup:
                if (not offset or not float(offset[3]) > 0 or float(offsets[0][3]) != 0
                        or not start <= moved <= request
                        or not moved <= float(offset[2]) <= first):
                    raise ValueError(f"{path}: missing or inconsistent first scroll displacement")
                if int(i) != int(before) + 1 or int(j) != int(i) + 1 or not first < second:
                    raise ValueError(f"{path}: skipped or incomplete initial presentation")
                for serial, presented in ((i, first), (j, second)):
                    commit_time, gpu_start, gpu_end = map(float, gpu[serial][5:8])
                    if (serial not in scheduled or not commit_time <= float(scheduled[serial][2])
                            or not moved <= commit_time <= gpu_start <= gpu_end <= presented):
                        raise ValueError(f"{path}: invalid startup timing for submission {serial}")
            startup_seen = True
            stages = {
                "input_to_move": moved - start,
                "move_to_request": request - moved,
                "move_to_show": first - moved,
                "target_to_show": first - target,
                "commit_to_show": first - submitted,
                "input_to_request": request - start,
                "request_to_ready": ready - request if ready else math.nan,
                "ready_to_draw": draw - ready if ready else math.nan,
                "encode": submitted - draw,
                "queue": begin - submitted,
                "execution": finish - begin,
                "completion": completed - finish,
                "gpu_end_to_show": first - finish,
                "show_to_main": float(displays[i][4]) - first,
                "commit_gap": float(gpu[j][5]) - submitted,
                "show_to_next_commit": float(gpu[j][5]) - first,
                "first_show": first - start,
                "first_gap": second - first,
            }
            if offset:
                stages["move_call"] = float(offset[2]) - moved
            if i in scheduled:
                # Host notifications may arrive after GPU execution starts.
                stages["scheduled_callback"] = float(scheduled[i][2]) - submitted
            print(path.name, name, "startup", *(f"{k}_ms={v*1000:.3f}" for k, v in stages.items()),
                  file=sys.stderr)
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

    if verify_zoom and not zoom_seen:
        raise ValueError(f"{path}: missing zoom phase")
    if verify_startup and not startup_seen:
        raise ValueError(f"{path}: missing initial scroll presentations")
    if expected_refills is not None and refills != expected_refills:
        raise ValueError(f"{path}: expected refill hits {expected_refills}, got {refills}")
    if expected_hits is not None and hits != expected_hits:
        raise ValueError(f"{path}: expected prefetch hits {expected_hits}, got {hits}")


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", help="Prefix of pdftoppm -gray -scale-to 1200 outputs (NNN pages)")
    parser.add_argument("--expect-prefetch", type=lambda s: [int(x) for x in s.split(",")],
                        help="Ordered page numbers in a motionTrace run, e.g. 26,27,28,29")
    parser.add_argument("--expect-refill", type=lambda s: [int(x) for x in s.split(",")],
                        help="Ordered current-page refill hits in a motionTrace run, e.g. 25")
    parser.add_argument("--verify-startup", action="store_true",
                        help="Check actual displacement and first two presentations in a motionTrace run")
    parser.add_argument("--verify-zoom", action="store_true",
                        help="Require both initial zoom frames in order and all zoom frames fully presented")
    parser.add_argument("logs", type=Path, nargs="+")
    args = parser.parse_args()
    for path in args.logs:
        report(path, args.reference, args.expect_prefetch, args.expect_refill, args.verify_startup, args.verify_zoom)
