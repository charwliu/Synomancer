"""Check the full reader actually presented the requested animation path."""
import re
import sys
from pathlib import Path

log, mode, backend = sys.argv[1:4]
text = Path(log).read_text(errors="replace")
burst = "BURST inputs=" in text
if burst:
    if "BURST inputs=24 commits=24 " not in text or "MOTION failure" in text:
        sys.exit("A burst input was lost or duplicated")
    if f"MOTION start metal={str(backend == 'metal').lower()}" not in text:
        sys.exit("Wrong burst backend")
    events = re.findall(r"BURST step=(\d+) address=(\d+/\d+) .*? shown=([-\d.eE+]+)", text)
    if [int(step) for step, _, _ in events] != list(range(24)) or float(events[-1][2]) <= 0:
        sys.exit("Incomplete burst or no matching final output")
    route = [address for _, address, _ in events]
    if mode in ("English", "Chinese"):
        reference = Path(sys.argv[4]).read_text()
        if "BOOK done" not in reference or route != re.findall(r"BOOK turn step=\d+ address=(\d+/\d+)", reference):
            sys.exit("Queued turns diverged from the individually rendered route")
        sys.exit(0)
    if route != ["1/0", "0/0"] * 12:
        sys.exit("Queued animation commands changed order")

if mode == "English" and backend == "metal":
    if "BOOK done" not in text or "BOOK rapid=true" not in text:
        sys.exit("Rapid English run incomplete")
    # A cached layout alone is insufficient. Verify the texture hit counter
    # at each exit from the three-page chapter on the original route.
    hits = None
    previous = None
    exits = []
    for line in text.splitlines():
        cache = re.match(r"BOOK cache hits=(\d+)", line)
        if cache:
            hits = int(cache[1])
        turn = re.match(r"BOOK turn step=\d+ address=(\d+/\d+)", line)
        if not turn:
            continue
        if previous and previous[0].startswith("4/") and not turn[1].startswith("4/"):
            if hits is None or previous[1] is None or hits != previous[1] + 1:
                sys.exit(f"Missing Metal texture at {previous[0]} to {turn[1]}")
            exits.append((previous[0], turn[1]))
        previous = (turn[1], hits)
    if exits != [("4/2", "5/0"), ("4/0", "3/3")]:
        sys.exit("Missing rapid turns out of the short English chapter")
    sys.exit(0)

if "MOTION done" not in text or "MOTION failure" in text:
    sys.exit("Reader playback did not complete")
if f"MOTION start metal={str(backend == 'metal').lower()} scroll={str(mode == 'scroll').lower()}" not in text:
    sys.exit("Wrong reader configuration")
active, inactive = ("metal", "native") if backend == "metal" else ("native", "metal")
turns = 8 if burst else 20 if "MOTION rapid=true" in text else 4
for stage in ("steady", "motion", "settled"):
    lines = [line for line in text.splitlines() if line.startswith(f"MOTION {stage} ")]
    if len(lines) != 1:
        sys.exit(f"Expected one {stage} measurement")
    line = lines[0]
    fields = dict(re.findall(r"(\w+)=([0-9.]+)", line))
    counts = [int(x) for x in re.search(r"changes=\[([^]]+)\]", line)[1].split(",")]
    if int(fields[inactive]) or not int(fields[active]) or not int(fields["peak"]):
        sys.exit(f"Unexpected renderer or missing memory sample in {stage}")
    if len(counts) != 6 or min(counts) == 0:
        sys.exit(f"Missing animation in {stage}")
    if stage == "motion" and mode == "page":
        if int(fields["starts"]) != turns:
            sys.exit("Expected one display task per chapter change")
        if not burst and re.findall(r"MOTION turn section=(\d+)", text) != ["1", "0"] * (turns // 2):
            sys.exit("Did not reach each page-turn destination")
        timing = re.search(r"MOTION transitions live=(\d+) observed=(\d+) discontinuities=(\d+) firstUpdateMS=\[([^]]*)\]", text)
        if not timing or int(timing[1]) != turns:
            sys.exit("Expected a live transition for each turn")
        if int(timing[2]) != int(fields[active]) or int(timing[3]):
            sys.exit("Cursor rewind, duplicate, skipped frame or phase mismatch")
        first = [float(x) for x in timing[4].split(",") if x.strip()]
        if len(first) != turns or not all(0 < ms <= 140 for ms in first):
            sys.exit("A chapter missed its first two animation deadlines")
        # The six resources are reused across both chapters. Changing a
        # sheet cannot reset a timeline or skip a visible color transition.
        if int(fields["missing"]) or min(counts) < float(fields["span"]) / 0.070 - 2:
            sys.exit("Animation obscured or stalled during page turns")
        if float(fields["worst"]) >= 140:
            sys.exit("No color change for two frame intervals")
        continue
    if stage == "motion" and int(fields["travel"]) < 50:
        sys.exit("The scroll stack did not move far enough to exercise playback")
    if int(fields["starts"]) or int(fields["missing"]):
        sys.exit(f"Playback restarted or flags disappeared in {stage}")
    # Allow an interval at either edge of the observation window.
    expected = float(fields["span"]) / 0.070
    if abs(int(fields[active]) - expected) > 2:
        sys.exit(f"Unexpected number of frame publications in {stage}")
    if min(counts) < expected - 2:
        sys.exit(f"Too few color transitions in {stage}")

drawables = re.search(r"MOTION drawables presented=(\d+)", text)
if not drawables or (backend == "system" and int(drawables[1])):
    sys.exit("Missing or unexpected drawable telemetry")
if backend == "metal":
    # Burst motion lasts ~1.65 s in addition to 120 steady and 20 settled frames.
    minimum = 160 if burst else 180
    if int(drawables[1]) < minimum:
        sys.exit("Expected direct Metal presentations throughout playback")
    stages = re.search(r"MOTION timing bridges=(\d+) deadlineMax=([-\d.eE+]+) presentMax=([\d.eE+]+) decodeMax=([\d.eE+]+) drawMax=([\d.eE+]+) posterMS=\[([^]]*)\]", text)
    if not stages or not all(float(stages[i]) > 0 for i in (3, 4, 5)):
        sys.exit("Missing Metal decode, draw or presentation measurements")
    posters = [float(value) for value in stages[6].split(",") if value.strip()]
    if mode == "page" and (len(posters) != turns or int(stages[1]) > turns or min(posters) <= 0):
        sys.exit("Invalid handoff or incoming poster timing")
    if mode == "scroll" and (posters or int(stages[1])):
        sys.exit("Unexpected page handoff during scrolling")
    copies = re.search(r"MOTION copies refreshes=(\d+) pixels=(\d+) full=(\d+) initial=(\d+)", text)
    if not copies:
        sys.exit("Missing drawable copy measurements")
    refreshes, pixels, full, initial = map(int, copies.groups())
    # This centered six-flag fixture fits inside one narrow strip per leaf.
    # Static sides share the poster. Only the moving center needs a drawable.
    layers = 1 if mode == "page" else 2
    if refreshes < minimum or not 0 < pixels < full / 2 or not 0 < initial <= layers:
        sys.exit("Expected persistent drawable layers and localized animation blits")
    storage = re.search(r"MOTION storage pages=(\d+) sharedPages=(\d+) patches=(\d+) sharedPatches=(\d+)", text)
    if not storage:
        sys.exit("Missing Metal storage counters")
    pages, shared_pages, patches, shared_patches = map(int, storage.groups())
    if not pages or not patches or patches != shared_patches:
        sys.exit("Expected shared storage for all animation patches")
    sizes = re.findall(r"MOTION poster width=(\d+) height=(\d+) margin=(\d+)", text)
    if len(sizes) != pages or any(int(width) <= 0 or int(height) <= 0 or int(margin) <= 0
                                    for width, height, margin in sizes):
        sys.exit("Expected compact Metal posters for all centered six-image sheets")
    if pages != shared_pages or (mode == "page" and pages < turns + 1):
        sys.exit("Expected shared base textures for all viewport and page publications")
