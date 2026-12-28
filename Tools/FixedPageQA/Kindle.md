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
