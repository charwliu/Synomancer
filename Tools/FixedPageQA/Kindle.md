# Native Kindle reading on macOS

2026-12-28 · macOS 27.3.1 arm64 · Release · baseline `dffd107a`

## Original files

The local iCloud Books collection supplied 28 AZW3 files, four dual-format MOBI
files with KF8 content and eight MOBI6 files. The native scanner opened each
original with `KindleContainer`, selected the reflow publication via `usesKF8`
and recorded `parsedChapter(at:).text.length` for the first 22 spine items or
the entire book if shorter. All 40 opened in both runs (783 items per run).
The window test uses byte-identical local copies, an isolated library and the
original file URL for the session. No EPUB export or conversion is involved.

## Lost MOBI6 sections

The old splitter left a closing page-break tag at the beginning of the next
HTML fragment. The parser could return an empty chapter. The fix consumes
a matching end tag separated only by ASCII whitespace and preserves the
opening byte offset used in spine identifiers.

We repeated the comparison over **all 453 items** in the eight MOBI6 books.
43 previously empty items gained 925,736 UTF-16 units. No previously
nonempty item changed length. Length equality does not prove text identity.
14 items still have zero text, which can include image-only pages and empty
boundaries. This check alone cannot classify them as correct or defective.

| MOBI6 title | Items with restored text |
| --- | ---: |
| 国富论 | 17 |
| Practical SQL | 1 |
| 14 Habits of Highly Productive Developers | 7 |
| The Master Money Blueprint | 4 |
| What's Your Problem? | 14 |

The two synthetic tests cover paired and self-closing tags, case, whitespace,
nonempty elements, UTF-8 byte offsets and a filepos target inside the closing tag.
Both passed with `swift test --package-path Libraries/EBook --filter KindlePageBreakTests`.

## Historical Quartz window checks

A test-only entry point hosted the production `EBookSession.readingSurface`
in an AppKit window. Single column, 760 × 900 points at 2×, instant page
turns, HarfBuzz and the default non-EPUB system renderer (Metal disabled).
The probe checks the native publication type and absence of an EPUB revision.
It invokes session navigation directly, without simulating mouse gestures.
ScreenCaptureKit captured only the test window on opening, jumping to a text
section, moving forward and moving back. The comparison excluded the 64-pixel
title bar. These are sample checks, not a visual review of every page.

In *14 Habits*, the old build displayed the contents but section 2 opened
blank, moved to another blank section and returned blank. With the fix,
section 2 contains 23,727 UTF-16 units and nine pages. The first two pages
showed different English text and navigating back restored the first page.
In *国富论*, section 8 recovered 30,215 units across 48 pages, including
the illustrated portrait on the second page.

| Original | Native format | Section (zero-based) | Pages | Changed pixels forward | Changed pixels back vs. initial section page |
| --- | --- | ---: | ---: | ---: | ---: |
| 历史深处的民国壹晚清 | AZW3 KF8 | 5 | 32 | 256662 | 0 |
| Financially Forward | AZW3 KF8 | 5 | 6 | 392817 | 0 |
| 大明王朝的七张面孔 | Hybrid MOBI KF8 | 4 | 14 | 257471 | 0 |
| 国富论 | MOBI6 | 8 | 48 | 425610 | 0 |
| 14 Habits of Highly Productive Developers | MOBI6 | 2 | 9 | 317191 | 0 |
| Automate the Boring Stuff with Python | MOBI6 | 8 | 13 | 295992 | 0 |
| Practical SQL | MOBI6 | 7 | 3 | 329829 | 0 |
| The Master Money Blueprint | MOBI6 | 3 | 28 | 307865 | 0 |

## Reproducing the current Metal window checks

From a committed checkout with the local signing configuration, package cache,
sibling kernstride checkout and macOS screen capture access, run the following
with an absolute path to a local original. Choose a multi-page text section
or omit KINDLE_SECTION to probe the first long section.

```sh
swift test --package-path Libraries/EBook --filter 'ContainerTests|KindlePageBreakTests'
KINDLE_FILE="/path/to/original.mobi" KINDLE_SECTION=2 bash Tools/FixedPageQA/kindle.sh
```

All eight focused tests passed. The script builds HEAD, prints its temporary
workspace and saves eight private PNGs and a log in results. Run
`python3 Tools/FixedPageQA/kindle_metrics.py /path/to/results` with Pillow
and NumPy for the 2x measurements below. Inspect the images
and compare page-1 with page-2 and page-3 respectively. For the 2× geometry
above use ImageMagick from the results directory (exit 1 means pixels differ).

```sh
magick compare -metric AE -extract 1520x1800+0+64 page-1.png page-2.png null:
magick compare -metric AE -extract 1520x1800+0+64 page-1.png page-3.png null:
```

## HB and Metal screen migration · 2026-12-28

The test used the same original files, zero-based sections and window geometry
listed above. The baseline was the Quartz reader at the MOBI6 fix, before the
screen migration. Both used local Release QA builds, fresh libraries, the same
font resources and HarfBuzz. The QA archive kept the prior library revisions
apart from the MOBI6 fix and the changed reader and artwork files. The signed
application was built separately from 64615a58 plus the production changes.
No original books, screenshots or temporary libraries are distributed.

The new reader requires Metal for EPUB, AZW3, dual-format KF8 and MOBI6.
It retains Kindle flow preferences. AppKit and UIKit handle interaction.
The turn effect can composite an image of the Metal frame, but cannot redraw
the text with Quartz. Cover generation and offscreen reference tests can
still use the system renderer. Expanded tables and formulas use Metal.
The eight originals cover reflow, not every fixed-layout or animated book.

### Same-section turns

For each book we captured pages 1 and 2, returned, dragged, cleared the
selection, then alternated eight instant forward/back turns with 120 ms
between measurements. Each measurement starts at session arrow dispatch
and ends when a ScreenCaptureKit window image matches the expected page
on a 17 px sample grid. This includes capture and comparison time. It is
an upper bound on visible response, not a GPU timer or physical input
latency. All 64 Metal turns matched at the first capture. This method
cannot distinguish small differences below the capture interval.
The initial AppKit-only Metal experiment produced blank frames because
the host lacked an active SwiftUI scene. Those runs were discarded.
The host now supplies the active phase and rejects blank or identical targets.

Each cell lists **Quartz / Metal**. Footprint is the highest task physical
footprint sampled before or after each window capture during the timed loop.
It includes the QA host, font caches and graphics allocations. It is neither
continuous peak telemetry nor a measure of GPU memory alone.

| Original | Median ms | Peak sample MiB | Edge score |
| --- | ---: | ---: | ---: |
| 历史深处的民国壹晚清 | 32.50 / 35.07 | 1535.1 / 1477.5 | 133.76 / 134.44 |
| Financially Forward | 33.87 / 33.91 | 1586.1 / 1571.3 | 137.17 / 135.18 |
| 大明王朝的七张面孔 | 36.16 / 34.46 | 1741.4 / 1483.1 | 133.43 / 134.50 |
| 国富论 | 34.48 / 33.24 | 1457.6 / 1690.3 | 135.94 / 136.86 |
| 14 Habits | 34.48 / 34.00 | 1552.3 / 1529.1 | 133.99 / 134.94 |
| Automate the Boring Stuff | 34.43 / 34.92 | 1473.9 / 1659.9 | 136.91 / 134.41 |
| Practical SQL | 34.35 / 34.54 | 1474.2 / 1419.5 | 133.45 / 134.46 |
| The Master Money Blueprint | 32.66 / 34.52 | 1624.6 / 1602.2 | 133.19 / 134.24 |

Across 64 turns per build the median was 34.12 / 34.35 ms, P95 was
38.48 / 36.21 ms and maximum was 70.70 / 38.14 ms. Median sampled peak
across books was 1543.7 / 1550.2 MiB. These numbers do not establish a
general speed or memory improvement. Two illustrated books had noticeably
higher Metal samples despite similar response times.

### Text and selection

The edge score is the sum of squared horizontal green-channel differences
divided by the sum of absolute differences. It uses the bottom half of the
first section page, or the full page when the lower half has fewer than
1000 dark pixels. Higher values indicate stronger transitions. Artwork,
glyph weights and antialiasing affect this proxy. It does not establish a
universal sharpness advantage.

The session started a two-unit selection one third into the page and extended
it 15 times at 25 ms intervals to 32 logical units. All 120 intermediate
ranges matched per build. This exercises the drag callbacks, not physical
mouse event delivery. The final drag, clear, saved green mark and removed
mark were checked at native resolution. The mark test dismisses the transient
selection immediately after saving, matching the desktop menu.

On white paper, the old translucent fill shifted median dark stroke RGB
from (31,31,31) to (122,97,36) in all eight books. The same shift occurred
on Metal before the overlay fix. Multiply blending now keeps drag ink
at (31,28,20). Saved green marks left it at (31,31,31) across all eight.
No changed pixels were found outside the selected rows plus a one-pixel
antialias margin. Clear, back and removal each reproduced the original
content exactly. Dark paper uses screen blending to preserve light ink.
These measurements cover the light theme only.

The QA host also injected an unavailable Metal device for each original
and required a Metal error with no active layout. This is an injected failure,
not a test on hardware lacking Metal. Twelve focused package tests passed,
including native container checks and Metal rendering of cropped table tiles,
vector formulas and image formulas in horizontal and vertical layouts.

### Illustrated-book memory follow-up

A separate diagnostic run replaced screenshot polling **during the turn loop**
with a 160 ms wait and a footprint sample after each of 40 alternating turns.
It retained the same setup and initial capture sequence. All three books
alternated between the expected page indices. Numbers below are MiB.

| Title | Before loop | First eight high | Last eight high | End |
| --- | ---: | ---: | ---: | ---: |
| 历史深处的民国壹晚清 | 1464.3 | 1473.4 | 1463.0 | 1463.0 |
| 国富论 | 1439.6 | 1682.6 | 1688.0 | 1652.3 |
| Automate the Boring Stuff | 1367.5 | 1622.9 | 1623.2 | 1598.9 |

The two illustrated samples still showed a step up during the first eight
turns without screenshot polling. The final eight stayed within 6 MiB of
the first eight. A separate vmmap sample for 国富论 showed dirty memory in
`owned unmapped (graphics)` moving from 262.7 to 470.7 MiB. This does not
identify a specific allocation or prove a leak. The additional footprint
remains a limitation. This diagnostic did not measure display latency.

### Metal neighbor retention on reversal (2026-12-28)

We repeated the same macOS Release window test with the Metal reader from
`851fd4d2` and the cache change. Both QA builds used the same isolated source
snapshot, original files, section indices, scale and frame logging. No EPUB
conversion or Quartz display was involved.

Both visible textures already hit on every measured turn. The third cache
slot alternated between two unused neighbors, including a page across the
section boundary. Disabling prefetch in a diagnostic build removed the rise
in both illustrated books. With prefetch enabled, the old window completed
eight more speculative draws per eight turns. The updated window completed
zero during that loop. The device allocation counter did not grow by hundreds
of MiB, so the footprint change cannot be attributed to retained texture
bytes alone.

The window tracks whether a prefetched frame has ever been displayed. When
the two most recent pages would evict their unused outer neighbor to admit
the opposite one, both neighbors can stay within the existing 144 MiB cap.
The next ordinary insertion returns to three slots. The tradeoff is one
extra resident frame on reversal. For 国富论 the cache settled at 65.4 MiB
instead of alternating between 43.2 and 55.0 MiB. The budget includes image
storage and referenced bitmaps. It is separate from the process footprint.

**Eight measured turns per title.** Each pair is old / new. Growth is the
highest sampled footprint including the initial sample minus that initial
sample. Zero means no observed increase. The edge score was identical.

| Original | Peak MiB | Growth MiB | Median ms | Edge |
| --- | ---: | ---: | ---: | ---: |
| 国富论 | 1768.2 / 1423.1 | 243.4 / 0.0 | 35.87 / 34.86 | 136.86 |
| Automate the Boring Stuff | 1787.8 / 1374.0 | 253.3 / 9.7 | 35.98 / 34.50 | 134.41 |
| 历史深处的民国壹晚清 | 1547.7 / 1569.8 | 10.2 / 0.7 | 35.15 / 36.55 | 134.44 |
| 14 Habits of Highly Productive Developers | 1537.4 / 1523.2 | 15.0 / 3.3 | 35.39 / 35.49 | 134.94 |
| 大明王朝的七张面孔 | 1467.5 / 1543.3 | 9.3 / 0.0 | 35.56 / 36.36 | 134.50 |
| Practical SQL | 1441.6 / 1529.5 | 15.0 / 1.4 | 35.16 / 36.49 | 134.46 |
| Financially Forward | 1459.3 / 1710.4 | 14.1 / 8.8 | 36.15 / 35.74 | 135.18 |
| The Master Money Blueprint | 1572.8 / 1597.9 | 2.7 / 3.7 | 35.27 / 34.50 | 134.24 |

All 64 turns per build matched at first capture. P50/P95/max in ms were
35.56/40.20/43.25 and 35.54/45.46/50.17. The median was stable, but the
tail was slower during the new run, which overlapped a Release build.
Absolute peaks rose on five other books. Financially Forward started at
1701.6 vs 1445.2 MiB and ended at 1457.1 vs 1455.1 MiB. Small in-loop
growth cannot establish lower total memory across titles.

The two target pages, drag and green mark had zero changed RGB pixels
between versions in all 32 comparisons below the 64 px title bar.
Returning, clearing selection and removing a mark restored the original
page exactly. This measures consistency at the tested 2× scale.

**Forty turns without capture polling.** Set `KINDLE_STRESS=1` with the
same QA inputs. After setup each turn waits 160 ms, checks the expected
index, then samples footprint and Metal device allocation. Both builds
passed all 80 index checks. Values are MiB. These samples cannot detect
brief spikes or measure presentation latency.

| Original | Build | Start | Peak | Growth | End | Max sampled device allocation |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 国富论 | Old | 1584.9 | 1833.9 | 249.0 | 1798.1 | 36.1 |
| 国富论 | New | 1450.5 | 1451.1 | 0.6 | 1192.8 | 46.6 |
| Automate the Boring Stuff | Old | 1420.3 | 1675.7 | 255.4 | 1651.6 | 36.5 |
| Automate the Boring Stuff | New | 1418.3 | 1428.3 | 10.1 | 1170.5 | 47.0 |

The focused Metal tests `testMetalNeighborReversal`, `testBookPageCache`
and `testRenderWindowLifetime` passed in the isolated package. They cover
unused neighbor hits, promotion counts, eviction after advancing, a budget
one byte below the four-frame cost and zero charged CPU/GPU bytes and
outstanding jobs after drain. The shared Metal window also serves EPUB.
This run only exercised the eight native Kindle originals.

**Repeat after the Release build finished.** Financially Forward, 14 Habits
and Practical SQL contributed 24 turns per version. P50/P95/max were
34.53/37.51/39.37 ms before and 34.73/37.96/38.15 ms after. The 50 ms
outlier did not recur. In that order, peak samples were 1565.7 / 1598.8,
1559.3 / 1602.2 and 1381.9 / 1390.6 MiB. Growth was 16.6 / 3.1,
22.4 / 1.1 and 10.5 / 0.0 MiB. The repeat again shows a cost in absolute
residency and a reduction in turn-time growth. All 12 RGB pairs matched.

## Shared Metal page transitions on macOS and iPad

The reflow readers now hand the immutable Metal frame and its viewport
mapping to a shared Metal view. It retains the frame through command
completion, including the destination of a drag. macOS slides a flat
sheet over the live page with display-linked smoothstep timing. iPad keeps
the curled mesh, reverse shading and shadow. Only the reading surface moves.
The Mac overlay survives the transient absence of a published frame and
reuses its view across turns, releasing both page references when hidden.
A scene requires a sampleable texture. When one is unavailable, when
motion is reduced or when instant turns are selected, navigation can
proceed without a transition. No screenshot or Quartz page rendering is
needed by the new effects.

### Measurement

Run `TURN_HZ=120 KINDLE_SECTION=8 KINDLE_FILE=... bash Tools/FixedPageQA/kindle.sh`
on a Mac with a matching display, then repeat with 60. Each run imports an
original into an isolated library. The QA window hosts the native session
and reading surface at 760 × 900 pt, 2×. It uses the same first two pages
and reference captures as the instant test. For EPUB use the original
fourth edition of Physically Based Rendering, section 9. This harness
does not include the full library UI or full-window reader chrome.

For each screen and title, eight alternating arrow commands followed two
warm-up turns. ScreenCaptureKit sampled the window at a requested 120 Hz.
We hashed a grid of green-channel samples inside the content area and
compared successive hashes using presentation timestamps in the first
300 ms. Each settled page also had to match its reference grid and index.
We excluded exploratory runs with unexpected navigation during warm-up.
The final harness ignores unrelated pointer and keyboard input in the QA
window. The comparison used the same isolated Metal reader baseline as
the cache tests with animation enabled. Builds running in parallel may
affect scheduling.

Dispatch measures synchronous session work. First and last change are
relative to arrow dispatch, excluding physical keyboard latency. Observed
fps is the number of intervals between changed samples divided by their
total duration within turns. For each such interval we estimate missed
updates as max(0, round(interval × nominal Hz) − 1). Window timestamps can
jitter or coalesce and ProMotion is adaptive. These are capture estimates,
not physical scanout or GPU drop counters. The measured rate can slightly
exceed the nominal refresh rate. A single change supplies no intervals.

Process physical footprint includes graphics allocations and capture,
sampled before the loop and about every 20 ms. Growth is peak minus start.
Extra growth measures how far later turns exceeded the first turn's peak.
Memory summaries use medians across books. Run `turn_metrics.py` on the
result directories for one version at a time.

### Results

The Mac with a 120 Hz built-in screen ran all nine titles. A 60 Hz external
screen ran the first five titles, covering EPUB, MOBI6, AZW3 and dual-format
KF8. All 224 measured turns landed on the expected pages. The old overlay
was removed when the scene briefly became nil during publication. Despite
animation being enabled, we saw one content change per turn on every old
run. Its animation fps and missed intervals are therefore unavailable.

| Hz | Build | Turns | Changes | Dispatch ms | First ms | Last ms | Observed fps | Missed / intervals | Peak MiB | Growth MiB | Extra MiB |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 120 | Old | 72 | 72 | 2.13 | 20.93 | 20.93 | — | — | 1400.3 | 88.1 | 75.2 |
| 120 | New | 72 | 1572 | 0.42 | 20.45 | 222.05 | 103.4 | 84 / 1584 | 1594.4 | 229.7 | 1.3 |
| 60 | Old | 40 | 40 | 2.20 | 21.35 | 21.35 | — | — | 1351.7 | 84.3 | 73.4 |
| 60 | New | 40 | 529 | 0.42 | 25.37 | 225.28 | 61.1 | 1 / 490 | 1557.3 | 227.8 | 0.7 |

The transition now has intermediate frames. First visible change was
similar on the built-in screen and 4.02 ms later on the external screen.
The effect takes about 0.22 s to finish visibly. Reuse limited growth
after the first measured turn, but peak footprint was substantially
higher on both screens. This comparison cannot isolate the cost of
the drawable pool from other graphics and window-capture allocations.

Pairs below are old / new. Cadence columns cover the new version.

| Hz | Original | First ms | Peak MiB | fps | Missed / intervals |
| ---: | --- | ---: | ---: | ---: | ---: |
| 120 | Physically Based Rendering, 4e | 19.91 / 17.38 | 1449.1 / 1651.1 | 99.5 | 17 / 179 |
| 120 | 国富论 | 18.66 / 18.42 | 1380.6 / 1438.6 | 107.0 | 5 / 176 |
| 120 | Automate the Boring Stuff | 22.02 / 18.84 | 1494.2 / 1673.9 | 101.3 | 10 / 177 |
| 120 | 历史深处的民国壹晚清 | 20.86 / 19.57 | 1433.4 / 1489.3 | 106.8 | 6 / 179 |
| 120 | 大明王朝的七张面孔 | 20.79 / 20.87 | 1385.9 / 1572.5 | 100.0 | 13 / 175 |
| 120 | 14 Habits of Highly Productive Developers | 22.75 / 19.47 | 1425.4 / 1597.3 | 99.1 | 16 / 175 |
| 120 | Practical SQL | 21.79 / 22.02 | 1360.5 / 1594.4 | 103.3 | 9 / 175 |
| 120 | Financially Forward | 22.67 / 27.04 | 1400.3 / 1545.3 | 105.2 | 6 / 171 |
| 120 | The Master Money Blueprint | 21.52 / 21.36 | 1387.1 / 1617.2 | 108.3 | 2 / 177 |
| 60 | Physically Based Rendering, 4e | 23.82 / 19.39 | 1351.7 / 1568.4 | 62.1 | 0 / 102 |
| 60 | 国富论 | 19.69 / 20.67 | 1343.0 / 1531.4 | 61.1 | 1 / 100 |
| 60 | Automate the Boring Stuff | 20.52 / 26.96 | 1502.1 / 1388.9 | 60.3 | 0 / 96 |
| 60 | 历史深处的民国壹晚清 | 21.60 / 27.50 | 1329.7 / 1595.8 | 60.6 | 0 / 96 |
| 60 | 大明王朝的七张面孔 | 20.96 / 27.58 | 1433.8 / 1557.3 | 61.1 | 0 / 96 |

All 42 pairs of settled page images (first, second and return) matched
pixel-for-pixel below the title bar. An additional PBRT window capture
showed the outgoing text sliding over the arriving illustration. The
standalone Mac test exercised 24 rapid forward/back commands and the
nil-scene handoff. The geometry test checked 300 curl meshes with maximum
anchor error below 0.000033 pt. No physical iPad cadence was measured.

The signed macOS Release and unsigned generic iPad Release built successfully
from isolated sources. The iPad build included the separate highlight guard
fix and a fresh device speech library from the adjacent KernStride checkout.

## Reusing published pages and curl surfaces (2026-12-28)

Compared 98803090 with the five reader source changes in this revision in
isolated builds. Mac command slides reuse the existing Metal page image
when there are no patches or playback updates. Core Animation translates
the outgoing sheet. Interactive turns still use a Metal view. On iPad
the curl reuses its view with memoryless depth storage. Commands navigate
through the live session immediately. Reversible drags retain the preview.

Each pair below is baseline / candidate. Each build ran nine originals per
display, eight alternating arrow commands per book, 432 timed turns total.
Times are pooled medians from the command to dispatch return and to the
first and last observed updates within 300 ms. These are warm same-section
turns in the reader QA hosts. They exclude hardware input and chapter loading.

| Display | Dispatch ms | First ms | Last ms | Observed fps | Estimated missed intervals | Miss rate |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Mac 120 Hz | 0.42 / 0.29 | 20.55 / 18.40 | 221.61 / 222.43 | 100.2 / 109.8 | 145 of 1606 / 9 of 1617 | 9.03% / 0.56% |
| Mac 60 Hz | 0.38 / 0.27 | 26.21 / 20.26 | 224.12 / 216.95 | 59.7 / 61.2 | 21 of 877 / 0 of 868 | 2.39% / 0% |
| iPad Pro M5 120 Hz | 2.16 / 0.79 | 17.97 / 24.14 | 262.75 / 255.18 | 113.2 / 118.9 | 120 of 2123 / 18 of 1987 | 5.65% / 0.91% |

| Display | Peak MiB | Growth over warm start MiB | Additional peak after first turn MiB |
| --- | ---: | ---: | ---: |
| Mac 120 Hz | 1517.8 / 1328.8 | 230.3 / 14.9 | 2.1 / 2.9 |
| Mac 60 Hz | 1560.0 / 1322.7 | 230.0 / 14.3 | 3.6 / 1.8 |
| iPad 120 Hz | 466.6 / 415.8 | 117.2 / 10.2 | 21.3 / 0.4 |

Memory columns are independent medians of nine process footprint statistics.
Each run sampled at the start and 22 times per turn at roughly 20 ms intervals.
Short spikes can escape sampling. Capture and app allocations count toward
process memory. These figures cannot isolate GPU storage.

Mac uses changed ScreenCaptureKit window grid samples. Capture coalescing
and timestamp jitter can affect gaps and produce estimates above 60 fps.
The physical iPad used landscape at 1376 × 975 pt and Metal curl drawable
presentation times. There were 158 / 82 zero timestamps during the timed
loops, excluded from valid presentations. A first drawable can look almost
flat. The two instruments measure different events. Estimated misses sum
max(0, round(interval × Hz) − 1) between successive valid observations
within a turn. They exclude initial waits and trailing gaps and cannot
establish the total number of dropped frames.

The iPad first valid presentation regressed by 6.17 ms across the pooled
sample and was slower for all nine titles. Submitting the leading edge
early reduced the intermediate build's 33.68 ms to 24.14 ms. Practical SQL
also gained 0.5 MiB of peak footprint on iPad. Mac first response improved
overall but regressed for 国富论 at 120 Hz and PBRT at 60 Hz.
All 54 settled Mac RGB pairs matched below the top 64 pixels. PBRT
mid-slide captures showed both directions. The AppKit regression covers
24 rapid commands, nil scene handoff, image reuse and reversal cleanup.

The first iPad baseline run of 国富论 had a 7.49 s interruption and was
repeated on the same binary. Five Mac 60 Hz baseline runs that overlapped
a build were repeated (PBRT and the four titles following it below).
The iPad harness checks section and page on each turn. Run from a committed
checkout with EBOOK_TURN_FIXTURES set to a private directory using
`bash Tools/FixedPageQA/motion.sh <UDID>`. In table order the file and
section arguments are `4.mobi:8 3.mobi:8 1.azw3:5 14.mobi:4 5.epub:9
24.mobi:2 12.mobi:7 21.azw3:5 27.mobi:3`. Use turn_metrics.py on the
result directories separately for each device and build.

| Display Hz | Original | First ms | Observed fps | Estimated misses | Peak MiB |
| --- | --- | ---: | ---: | ---: | ---: |
| Mac 120 | 国富论 | 15.32 / 16.82 | 101.9 / 111.2 | 11 / 0 | 1416.3 / 1222.2 |
| Mac 120 | Automate the Boring Stuff | 21.55 / 19.47 | 99.3 / 110.4 | 19 / 2 | 1392.2 / 1123.5 |
| Mac 120 | 历史深处的民国壹晚清 | 20.29 / 16.06 | 105.0 / 110.2 | 9 / 0 | 1513.3 / 1283.4 |
| Mac 120 | 大明王朝的七张面孔 | 19.62 / 19.55 | 97.6 / 110.6 | 21 / 1 | 1491.1 / 1293.4 |
| Mac 120 | Physically Based Rendering, 4e | 19.35 / 17.72 | 93.4 / 110.9 | 27 / 0 | 1585.8 / 1367.9 |
| Mac 120 | 14 Habits of Highly Productive Developers | 20.35 / 19.74 | 99.1 / 107.7 | 17 / 1 | 1680.4 / 1328.8 |
| Mac 120 | Practical SQL | 21.74 / 20.30 | 103.0 / 109.5 | 12 / 0 | 1517.8 / 1336.6 |
| Mac 120 | Financially Forward | 24.78 / 20.52 | 102.5 / 107.3 | 11 / 4 | 1604.1 / 1464.3 |
| Mac 120 | The Master Money Blueprint | 23.87 / 18.00 | 100.3 / 110.2 | 18 / 1 | 1632.2 / 1361.5 |
| Mac 60 | 国富论 | 20.22 / 16.39 | 59.4 / 62.4 | 2 / 0 | 1454.9 / 1160.4 |
| Mac 60 | Automate the Boring Stuff | 31.33 / 21.30 | 59.0 / 60.4 | 3 / 0 | 1414.2 / 1218.3 |
| Mac 60 | 历史深处的民国壹晚清 | 29.21 / 19.53 | 59.6 / 61.5 | 2 / 0 | 1447.7 / 1222.8 |
| Mac 60 | 大明王朝的七张面孔 | 25.69 / 22.19 | 59.8 / 62.1 | 1 / 0 | 1594.8 / 1331.3 |
| Mac 60 | Physically Based Rendering, 4e | 18.42 / 20.58 | 61.5 / 61.1 | 2 / 0 | 1560.0 / 1326.5 |
| Mac 60 | 14 Habits of Highly Productive Developers | 27.87 / 20.66 | 60.3 / 61.1 | 2 / 0 | 1562.5 / 1342.0 |
| Mac 60 | Practical SQL | 29.61 / 19.49 | 57.3 / 61.1 | 6 / 0 | 1456.8 / 1157.2 |
| Mac 60 | Financially Forward | 26.04 / 19.59 | 60.2 / 60.4 | 2 / 0 | 1698.9 / 1345.9 |
| Mac 60 | The Master Money Blueprint | 27.61 / 20.21 | 60.0 / 60.4 | 1 / 0 | 1567.7 / 1322.7 |
| iPad 120 | 国富论 | 17.86 / 23.75 | 113.4 / 120.0 | 13 / 0 | 516.9 / 469.1 |
| iPad 120 | Automate the Boring Stuff | 15.80 / 21.86 | 114.8 / 120.0 | 10 / 0 | 466.6 / 415.8 |
| iPad 120 | 历史深处的民国壹晚清 | 18.42 / 30.37 | 111.5 / 117.8 | 17 / 4 | 418.9 / 359.5 |
| iPad 120 | 大明王朝的七张面孔 | 17.17 / 23.47 | 115.8 / 118.4 | 8 / 3 | 441.1 / 385.7 |
| iPad 120 | Physically Based Rendering, 4e | 16.91 / 23.38 | 115.8 / 120.0 | 8 / 0 | 555.5 / 512.7 |
| iPad 120 | 14 Habits of Highly Productive Developers | 21.31 / 33.89 | 108.8 / 117.3 | 23 / 5 | 442.7 / 391.8 |
| iPad 120 | Practical SQL | 18.01 / 19.65 | 116.3 / 119.4 | 7 / 1 | 491.5 / 492.0 |
| iPad 120 | Financially Forward | 18.07 / 23.74 | 110.7 / 118.4 | 19 / 3 | 512.7 / 421.2 |
| iPad 120 | The Master Money Blueprint | 21.02 / 31.24 | 112.4 / 118.9 | 15 / 2 | 456.5 / 409.6 |

## PBRT fourth edition, Mac two-column contents

At 1440 × 900 pt, turning from the front matter to page 7 (spine 6,
page index 0) reproduced a Metal budget error. The first normal blend
group had 73 distinct input textures for 162 draws. MVG rejected the
group before submission because a batch accepts at most 64 inputs.
Seven consecutive contents spreads failed in the baseline run.

MVG now splits oversized normal groups into ordered batches on a transparent
intermediate surface, applying the outer clip and opacity once. The Metal
input limit remains 64. The regression compares independent texture inputs
against two reused textures with equivalent pixels, including 73 opaque
inputs and 65 and 129 inputs at half opacity. The tolerance is one level
per 8-bit channel.

The isolated Mac reader opened the original EPUB using HarfBuzz and Metal.
All eight contents spreads rendered in order. Seven backward turns returned
identical PNG captures for every revisited spread. A separate run opening
spine 6 directly also matched the first capture after forward and back.
All 143 MVGTests passed on the Mac GPU host.

## PBRT fourth edition, CSS links and mixed-font underlines (macOS)

Opened the original EPUB in Apple Books at 730 × 980 and 1728 × 1084 pt.
Both windows showed the book's inline contents without underlines. The
wide window placed About the Authors beside Contents. The isolated
Synomancer reader used a 1440 × 900 pt content area at 2× and forced
single and double columns independently. Pagination and margins differ.

The book sets black link ink and no decoration for link, visited and
active states. Hover uses red without decoration. Nested spans supply
additional colors. Both readers showed gray numbering, an orange chapter
number, an olive introduction title and black lower-level entries.
Apple Books showed some blue subsection titles. Synomancer uses the
declared black there. The font class on Literate Programming supplies
a family without a color override. The comparison checks styling and
navigation, not pixel parity with Apple Books.

The baseline and candidate used the same original and viewport. Count
the atlas sources referenced by one page at replay, including the direct
Metal text pass. Exclude cover bitmaps, prefetches, repeated frames and
extra captures for pointer states. These counts are neither memory
measurements nor a count of unique glyphs.

| Contents at spine 6 | Baseline atlas inputs | New atlas inputs | Pages in section |
| --- | ---: | ---: | ---: |
| Single, first screen | 37 | 1 | 15 |
| Double, first screen | 73 | 2 | 8 |
| Double, second screen | 84 | 2 | 8 |

Removing unwanted decoration paths lets adjacent text share an atlas.
The general Metal batch limit and the oversized-layer fix remain in place.
The macOS reader tracks visited destinations within the reading surface.
It uses no browser history. Pointer states change text ink and decoration
without changing line breaks. Dark reflow pages retain reader contrast.

For a separate control, changed only the CSS link decoration to underline
in a temporary private copy. On the first double-column contents screen,
the 1.6 number, gap and title all covered rows 521–523 of the 2880 × 1864
window capture, including antialiased edges. The number remained gray
and the title black. The original file was left intact. A synthetic
mixed-size bold and monospace fixture also checks the same Y and height
for the separate painted paths, active removal and visited color.

The CSS package passed 34 tests. The 16 selected EBook tests passed,
including link state specificity, screen baselines, chapter spreads,
atlas text, annotation underlines and PBRT Metal highlight colors.

Navigation check: generated AppKit mouse movement, press and release
events inside the isolated Mac reader window, targeting the 1.1 link.
Both column settings moved from contents (6, 0) to (9, 0). The settled
captures show the uppercase heading 1.1 LITERATE PROGRAMMING. The double
layout opens the target on the right with a blank left leaf. The probe's
case-sensitive mixed-case substring check returned false, so the section,
page and rendered heading were checked together. Early timed shots caught
a blank or previous frame. One inactive-window replay stayed at the contents.
Bringing the QA window forward and waiting for the destination confirmed
the jump. Hover captures show red text and unchanged gray numbering.
These are reader-window input checks, not physical mouse latency tests.

## PBRT fourth edition, cover and direct chapter jumps (macOS)

Used the unmodified original in Apple Books and the native HB + Metal
reader. The previous two-column run showed a cover paired with the
title, then an empty leading leaf on a direct section 1.1 jump.
Two independent issues affected the spread. Joining the declared cover
changed the parity of subsequent leaves. A link into a chapter that
began on a trailing leaf could also install that leaf in isolation.

In Apple Books at 1728 × 1084, the inline contents appeared opposite
About the Authors. Clicking 1.1 reached Introduction and 1.1 on the
left. Going back showed the end of the preface on the left and the
illustrated Chapter One opener on the right. The supplied iPad reference
pairs that opener with Introduction. Different pagination can produce
either pairing. Compare the reading order and occupied leaves across
apps, not absolute page numbers.

The isolated macOS reader window used generated AppKit events, instant
turns and ScreenCaptureKit captures at 2×. The cover appeared alone and
centered. The first contents spread paired spine items 5 and 6. A
forward turn and return restored that pairing. Indices below are zero-based.

| Content size | Target | Settled spread | Next spread | Previous spread from target |
| --- | --- | --- | --- | --- |
| 1440 × 900 | Chapter 01 and 1.1 | 9 page 0, Introduction and illustration | 9 page 1 | 7 page 5 with 8 |
| 1280 × 900 | 1.1 and direct section 9 | 8 with 9 page 0, opener and Introduction | 9 page 1 | 7 page 5 |

For each row, the captured target PNG matched both the forward/back
and back/forward returns byte for byte within the same run. The 1.1
link resolved to chapter001.xhtml#h1-9 at UTF-16 offset 1348. One early
untraced replay landed on the next spread and another missed the link.
Two instrumented 1440-wide runs, including a repeat at the original
coordinates, confirmed the fragment and page 0. The cause of the early
replay discrepancy was not established.

Six focused EBook tests passed with the original EPUB fixture enabled.
The new cover test resolves a title before opening its cover, checks
both document and image references, and retains ordinary illustration
pairing. No book assets or screenshots are distributed.

ReaderLibraryTests --ebook-containers passed, including a bookmark jump
to the second leaf, logical progress, both footer numbers and the next
turn. The isolated unoptimized test copy qualified an unrelated ambiguous
PDFWidgetCellState as PDFKit.PDFWidgetCellState and reused its compiled
modules. The production Release build used the normal signing settings
and no test instrumentation.
