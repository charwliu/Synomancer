# EPUB geometry and rendering audit

Run the Release suite with the three local book fixtures configured as described in
the package README. Then inspect the object files and the layout dynamic library.

```sh
swift test --scratch-path .build/unified -c release
bash Tests/audit-graphics-dependencies.sh
```

The strict audit checks 20 Release objects including CRasterCodec, EBookLayout,
GraphicsCoreHB, MVG and SVGMVGRenderer. All 20 report zero references. It also
checks undefined symbols and direct framework links in both the layout dynamic
library and the independent HBLayoutProbe executable. Both pass. The audit also checks SVGHBRenderer,
EBookSystemRenderer, libEBookRendering and HBRenderProbe for ImageIO,
CGImageSource, ColorSync and Core Text. These four drawing targets allow
Core Graphics. Both layout and drawing products reject dynamic links to
external JPEG, TIFF, WebP and Little CMS libraries. The audit excludes Apple
frameworks’ internal dependencies.

## Rendering boundaries

- Layout geometry uses Point2D, Size2D, Rect2D and Affine2D. Curves are
  flattened at 0.01 layout units for boolean operations. The sweep splits
  at edge crossings and rejects excessive work or output complexity.
- Layout and SVG share GraphicsCore.RasterDecoder. CRasterCodec uses
  stb_image, libwebp, libjpeg-turbo and LibTIFF. Little CMS converts RGB, gray and CMYK
  profiles before premultiplication and downsampling. The device profile
  command also runs synthetic tests independently of the book timings.
  These include a JPEG-compressed YCbCr TIFF page followed by a CMYK page,
  an identically profiled CMYK JPEG, timed WebP and GIF frames and APNG
  compositing with background and previous-frame disposal.
- BookCanvas describes artwork operations. EBookSystemRenderer owns the
  platform canvas, offscreen buffers, gradient callbacks, preview drawing and
  PDF text recording. EBookMVGRenderer consumes GraphicsCore page snapshots.
  The optional MVGCG product supplies platform path import and snapshots.

## Incremental decoding

GraphicsCore keeps a forward-only cursor for each active animated image.
GIF retains its input position, canvas and disposal state. WebP uses the
bundled animation decoder. APNG parses the frame directory once and keeps
the post-disposal canvas in source color space. Returned pixels have
independent storage. The reader displays the cached poster, consumes frame
0 once when starting each loop and then advances one frame per decode.
The indexed API remains available for random access.

## iPad Pro 13-inch M5 · iPadOS 27.3 · Release

On 2026-12-28, FixedPageQA ran on the device using an isolated copy of
663a1516 with the EPUB changes through 6a34215c and this page-turn fix.
The three sample profiles repeated eight tests each. The suite included
seven raster tests, 15 additional rendering checks, a six-image comparison
and a single-image screen test. All 48 executions of 32 distinct tests
passed without skips. The macOS Release suite passed 124 tests with three
book fixtures. The strict audit passed for the 20 objects and linked
products. The iPad Release reader ran eight measured sessions.

### Six animations in the iPad reader

The isolated Release app uses a QA entry point and a separate bundle ID.
It imports a generated two-chapter EPUB through ReaderLibrary and opens
EBookSession and its real SwiftUI reading surface. The QA copy omits cloud
and extension capabilities and an unrelated macOS-only PDF view setting.
See [the device runner](../../../Tools/FixedPageQA/README.md). Each chapter
has two GIFs, two animated WebPs and two APNGs. Each resource contains 120
alternating red and blue frames at 160 × 96 with 70 ms delays.

In landscape at 1376 × 1032 points, each fresh process observes 8.4 s of
steady playback, then four animated 64 pt scroll round trips or four arrow
turns between chapters (1, 0, 1, 0), then 1.4 s at rest. These are programmatic
reader actions. A CADisplayLink samples six color bands in a narrow strip
of the window presentation layer. Sampling adds work. The figures cannot
measure physical panel scanout or distinguish obscured artwork from a
missed update during page turns.

The second pass reversed test order. Changes are the range
per band across both runs. Window edges can shift counts by one. Gap is
the longest observed interval ending in a color change. The callback columns
give the worse run's p95 and overall maximum, then the pooled number over
25 ms. Unknown counts callbacks without six readable bands. Peak is the
range of sampled process phys_footprint maxima in MiB, measured at phase
start and every tenth callback. It includes the app, book and probe and
does not isolate GPU allocations. All intervals are in ms.

| Mode / backend | Phase | Changes | Gap | Callback p95 / max | >25 | Unknown / callbacks | Peak MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| scroll / Metal | steady | 120–121 | 91.67 | 22.71 / 24.04 | 0 | 0 / 1013 | 624.7–639.8 |
| scroll / Metal | motion | 48 | 90.30 | 22.53 / 24.86 | 0 | 0 / 396 | 607.8–609.4 |
| scroll / Metal | settled | 20 | 91.00 | 22.63 / 23.81 | 0 | 0 / 170 | 607.8–607.9 |
| scroll / CG | steady | 120 | 76.00 | 16.24 / 17.29 | 0 | 0 / 1782 | 375.7–503.8 |
| scroll / CG | motion | 48 | 77.58 | 17.32 / 21.06 | 0 | 0 / 697 | 369.2–496.0 |
| scroll / CG | settled | 20 | 75.81 | 16.21 / 16.67 | 0 | 0 / 297 | 368.7–495.6 |
| page / Metal | steady | 120 | 91.67 | 22.09 / 25.00 | 2 | 0 / 1010 | 474.8–604.8 |
| page / Metal | motion | 45–47 | 158.33 | 22.62 / 33.33 | 10 | 0 / 392 | 595.2–702.2 |
| page / Metal | settled | 20 | 91.67 | 21.87 / 22.87 | 0 | 0 / 170 | 517.9–647.4 |
| page / CG | steady | 120 | 75.00 | 8.33 / 16.67 | 0 | 0 / 2017 | 486.1–486.2 |
| page / CG | motion | 48 | 82.96 | 8.33 / 25.00 | 1 | 0 / 775 | 485.3–485.6 |
| page / CG | settled | 20 | 75.00 | 8.33 / 16.67 | 0 | 0 / 339 | 484.9–485.0 |

The earlier reader rendered two full-page snapshots on the main thread
and generated a page curl over frozen content. Animated turns now use a
300 ms moving paper edge above the live view. This covers both renderers.
Static pages keep the snapshot curl. When entering from a static page, the
target draw checks for animations before committing to the curl. Animated
Metal posters bypass the adjacent-page cache. The six-image test checks
zero retained cache bytes on a fresh window and verifies two states byte
for byte against full Metal. Both had zero MAE against Core Graphics.

The comparison uses the largest sampled turn footprint across two final runs
of each build. Allocation and refresh scheduling vary across launches.
First update measures the new display task's start to the first Metal
patch publication or native redraw request, excluding chapter loading and
subsequent display latency. There were eight turns per backend.

| Backend | Previous MiB | Current MiB | Reduction | First update median / max, ms |
| --- | ---: | ---: | ---: | ---: |
| Metal | 864.2 | 702.2 | 18.7% | 76.60 / 82.48 |
| Core Graphics | 739.6 | 485.6 | 34.3% | 78.56 / 80.34 |

Two earlier engineering runs per backend before first-update instrumentation
also showed no unreadable bands. Their worst turn gaps were 138.74 ms on
Metal and 158.33 ms on Core Graphics, with peak footprints of 719.1 and
486.0 MiB. The shorter final Core Graphics gap is not a hard upper bound.

All four turns per session used the live transition and reached the expected
chapter with one display request each. Each chapter starts a fresh timeline.
The poster may match the previous chapter's last color. This can lengthen
the observed color interval across a boundary even when the player updates.
The earlier worst color gaps were 174.26 ms on Metal and 433.33 ms on Core
Graphics, with 19 unclassifiable Core Graphics samples. The regression check
requires all six bands, a first update within two nominal periods and no
color gap above three periods. These tests do not establish zero physical
display drops. Neither scroll pass restarted playback on either backend.

### SwiftUI presentation and GIF pacing

The previous 141.93 ms GIF sample measured the interval between two
renderer outputs. Its log had no stage timestamps. It cannot distinguish
a slow decode, executor scheduling, a late timer or a delayed draw.
Previously the Metal path waited for the deadline before drawing. It now
decodes and renders one tile set ahead, off the main actor, and waits to
publish the prepared images with 1 ms timer tolerance. A small overrun
keeps the original schedule. A full frame of accumulated debt resets the
schedule to avoid issuing a burst of updates. The native path keeps its
current pixels visible until the deadline.

FixedPageQA hosts the reader's EBookAnimationSurface in a foreground
UIWindow via UIHostingController. The Metal test uses the reader's
EBookMetalPlayback. The comparison publishes whole SystemPageRenderer
images to the same SwiftUI surface. This isolates the page from the app's
library, controls and native page-view invalidation. Each test plays 120
transitions at 70 ms, including the return to the poster. A CADisplayLink
samples the flag center from the window's Core Animation presentation
layer. Only an observed red/blue change counts as an animation transition.
This measures on-device presentation, without an external measurement of
panel scanout. Display callbacks can vary with the system refresh rate.
A long callback gap alone does not imply a dropped animation frame.

The table reports one pass per backend and format. Maxima include
the first interval from starting playback. Callback gaps include the short
poster and final-frame observation windows. All intervals are in ms.

| Format | Backend | Changes | Period p95 / max | Max callback gap |
| --- | --- | ---: | ---: | ---: |
| GIF | Metal | 120 / 120 | 75.00 / 81.37 | 8.37 |
| GIF | Core Graphics | 120 / 120 | 75.00 / 81.89 | 8.37 |
| Animated WebP | Metal | 120 / 120 | 75.00 / 81.80 | 8.37 |
| Animated WebP | Core Graphics | 120 / 120 | 75.00 / 83.33 | 18.76 |
| APNG | Metal | 120 / 120 | 75.00 / 81.75 | 8.33 |
| APNG | Core Graphics | 120 / 120 | 75.00 / 81.80 | 17.90 |

All 720 expected color transitions were observed. No samples were
unclassifiable. The median callback interval was 8.33 ms in every pass.
Some gaps spanned more than one nominal 120 Hz refresh. None exceeded
25 ms. No 70 ms animation frames were missed in these runs. Longer stalls
remain possible under different workloads.

Metal timing peaks are taken independently within each pass. Decode
includes cursor preparation and playback bookkeeping. Drawing includes
image creation. Minimum lead is the shortest time between the completed
tile set and its target deadline. Wake measures timer return relative to
the deadline before hopping to the UI actor.

| Format | Max decode | Max draw | Min lead | Max wake delay |
| --- | ---: | ---: | ---: | ---: |
| GIF | 37.30 | 5.07 | 27.06 | 1.26 |
| Animated WebP | 24.80 | 7.54 | 39.55 | 1.26 |
| APNG | 31.60 | 6.05 | 33.03 | 1.27 |

### English and Chinese EPUB samples

Both backends rendered the same HarfBuzz snapshots at 2064 × 2752.
First draw is the median of three first renders on newly created renderers.
Warm draw is the median of nine repeats. Times include image publication
and exclude layout and renderer construction. The English chapter has
three images and the Chinese chapter has none.

MAE is the mean absolute RGBA channel difference on a 0–255 scale.
The last column counts pixels where any channel differs by more than 32.
Neither renderer is treated as ground truth. Each comparison must have
MAE below 3 and fewer than 5.5% of pixels above 32.

| Page | Metal first / warm, ms | Core Graphics first / warm, ms | MAE | Pixels above 32 |
| --- | ---: | ---: | ---: | ---: |
| English 2 | 7.46 / 2.02 | 11.39 / 9.27 | 0.8443 | 0.4449% |
| Chinese 1 | 10.69 / 1.94 | 21.01 / 14.64 | 0.2836 | 0.0419% |

The scroll test includes cached pixels and strip updates. Values are
medians of 36 viewport renders per book.

| Scroll sequence | Metal, ms | Core Graphics, ms | MAE | Pixels above 32 |
| --- | ---: | ---: | ---: | ---: |
| English | 8.97 | 8.79 | 0.6496 | 0.3467% |
| Chinese | 3.85 | 17.60 | 0.3216 | 0.0544% |

### Animated inline artwork

The reader keeps the published page and the captured artwork for the
lifetime of a display request. On each tick it rebinds GraphicsCore pixels,
replays the original commands into changed Metal regions and publishes
only those tiles. Each image has a one-pixel guard band. Overlapping
regions merge. The original transform and command order retain the paper,
clipping and foreground content. A new display request starts with a fresh
page. Disjoint tiles share one compiled scene per tick.

FixedPageQA compares the poster plus the current tile against an independent
full Metal render byte for byte. It also compares the result with Core
Graphics using the page thresholds above. Times are in ms unless marked otherwise.
Draw includes image publication but excludes layout, decode, playback delays,
pixel comparisons, SwiftUI composition and the Metal page-window cache.
Decode times cover GraphicsCore on in-memory source bytes at original
resolution. The two-frame measurements use the indexed API.
Neither renderer invokes a system decoder.

#### Two-frame flag

The inline-artwork EPUB substitutes a 160 × 96 red/blue flag with 70 and
130 ms delays. The tile occupies 15,974 of 125,000 page pixels. Both the
second frame and loop back to the poster matched full Metal exactly.
The native canvas checks cancellation and a GIF with one repeat.
Decode times are medians of three per-run medians of 30 calls after one
warm-up. Each draw time is the median of 60 samples across three runs.
Per run the patch test repeats each decoded frame ten times after warm-up.
Full renders alternate the two snapshots and vary backend order.

| Format | Decode 0 | Decode 1 | Metal tile | Metal full | Core Graphics full |
| --- | ---: | ---: | ---: | ---: | ---: |
| GIF | 0.154 | 0.258 | 1.386 | 2.249 | 0.610 |
| Animated WebP | 0.074 | 0.097 | 1.637 | 2.181 | 0.585 |
| APNG | 0.079 | 0.108 | 1.763 | 2.156 | 0.558 |

Both frames in all three formats had MAE 0.2866 and 0.0544% of pixels
above 32 against Core Graphics.

#### 1024 × 768, 120 frames

The test builds synthetic full-canvas, alternating red/blue frames with
70 ms delays. A generated chapter on a 2064 × 2752 page advances through
frames 1–4 with the live player. Each tile covers 791,046 pixels (13.9%).
All 36 composites matched full Metal exactly. Against Core Graphics the
MAE was 0.0046 with 0.0020% of pixels above 32. Each draw column reports
the median of 12 calls per format, in tile, full Metal, Core Graphics order.

| Format | Metal tile | Metal full | Core Graphics full | Metal time saved |
| --- | ---: | ---: | ---: | ---: |
| GIF | 3.120 | 7.794 | 2.670 | 60.0% |
| Animated WebP | 3.100 | 7.985 | 2.622 | 61.2% |
| APNG | 3.133 | 7.932 | 2.623 | 60.5% |

For both sizes the regional Metal path reduced draw time compared with
full Metal. Core Graphics remained faster on these sparse pages.

#### Renderer control and sequential decode

The original renderer benchmark still waits before drawing, using the
updated timer tolerance and phase rules. This control excludes SwiftUI
and measures a different boundary from the screen test above.

For each format, a separate pass advances from the poster through frames
1–119 and back to the poster at the authored 70 ms interval. The test checks
the center pixel against the expected color in both backends at every step.
Times below cover 360 transitions per format across three runs. The draw
columns are medians. Each run draws the Metal tile first, then the full Core
Graphics page using the same player. The period ends when the Metal tile
image is available. P95 is the median of the three per-run 95th percentiles,
and the maximum is over all three runs. Loop times are medians against an 8.40 s target.

| Format | Loop, s | Period p95 / max, ms | Metal tile, ms | Core Graphics full, ms |
| --- | ---: | ---: | ---: | ---: |
| GIF | 8.399 | 70.72 / 72.20 | 4.297 | 5.187 |
| Animated WebP | 8.401 | 71.18 / 72.31 | 6.043 | 6.901 |
| APNG | 8.400 | 71.04 / 73.99 | 4.724 | 5.810 |

All 1,080 transitions produced the expected color on both paths. The
control measures renderer completion independently of display timing.
The short, back-to-back comparison above
had a different draw order and no pacing.

The standalone sequential benchmark creates a fresh decoder per run and
times each call to `next()`, including compositing and RGBA output. It
checks frame count, duration, first and last pixels and end of stream.
Setup and individual indices use medians of three runs. Per-frame median
and p95 pool 360 calls per format. All values are milliseconds.

| Format | Setup | Frame 0 | Frame 60 | Frame 119 | Median | P95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| GIF | 0.108 | 13.132 | 7.912 | 7.933 | 7.906 | 8.250 |
| Animated WebP | 0.075 | 3.155 | 3.030 | 3.090 | 3.057 | 3.166 |
| APNG | 0.043 | 4.505 | 4.513 | 4.507 | 4.493 | 4.584 |

Independent indexed decodes use the same in-memory inputs. Values are
medians of three calls per index. The final column compares the indexed
and sequential medians at frame 119. Indices are zero-based.

| Format | Indexed 0 | Indexed 60 | Indexed 119 | Speedup at 119 |
| --- | ---: | ---: | ---: | ---: |
| GIF | 7.975 | 333.847 | 653.125 | 82.3× |
| Animated WebP | 3.170 | 35.556 | 67.569 | 21.9× |
| APNG | 4.617 | 119.230 | 232.538 | 51.6× |

The decoder no longer replays earlier frames on each sequential advance.
Solid-color images exercise full-canvas work but cannot predict the cost
of complex photographs or multiple simultaneous animations.

## Earlier macOS Release · sequential playback

The full Release suite passed 123 tests with three books. The strict audit
passed all 20 objects and linked products. All 79 GraphicsCore tests passed,
including the seven raster tests covering disposal and retained frames.

One run used 1024 × 768 images with 120 alternating frames, each lasting
70 ms. The playback test checked both renderers on all 120 transitions,
including the return to the poster. No observed interval exceeded 77 ms.
Standalone decode and live draw times are in milliseconds. Decode includes
pixel output and excludes cursor creation. Draw medians exclude decoding.

| Format | Decode median / p95 | Metal tile | Core Graphics full | Loop, s |
| --- | ---: | ---: | ---: | ---: |
| GIF | 9.665 / 9.778 | 2.552 | 2.635 | 8.404 |
| Animated WebP | 3.495 / 3.557 | 2.564 | 2.628 | 8.406 |
| APNG | 5.448 / 5.549 | 2.557 | 2.643 | 8.405 |

## Earlier macOS Release measurements

The following macOS Release measurements use three runs. Each decode value
is the median of three per-run medians of 30 calls after one warm-up. The
input is already in memory. Each call runs GraphicsCore.RasterDecoder,
including reconstruction of preceding frames, and produces RGBA pixels at
source size. File I/O, layout, paper color changes and drawing are excluded.
These synthetic samples measure small images with simple content.

| Format | Frame 0, ms | Frame 1, ms |
| --- | ---: | ---: |
| GIF | 0.183 | 0.312 |
| Animated WebP | 0.085 | 0.109 |
| APNG | 0.094 | 0.129 |

For each format, both animation frames on the 500 × 250 page had a mean
absolute RGBA channel difference of 0.3640 between the two renderers.
The fraction of pixels with any channel differing by more than 32 was 0.2016%.

Historical macOS sample values below are from c300ea0b. Later report
updates had copied iPad timings into this table.

| macOS sample | Metal first / warm, ms | Core Graphics first / warm, ms | Mean absolute RGBA difference | Pixels above 32 |
| --- | ---: | ---: | ---: | ---: |
| English 2 | 12.69 / 2.03 | 12.46 / 2.66 | 0.8443 | 0.4449% |
| Chinese 1 | 15.64 / 1.60 | 44.83 / 43.13 | 0.3300 | 0.0837% |

Scroll medians over 36 frames per book were 8.45 / 4.45 ms for English and
5.89 / 47.28 ms for Chinese (Metal / Core Graphics). Concurrent MVG work was
present in this working tree. These figures compare backends within a run.
