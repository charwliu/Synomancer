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
663a1516 plus the simultaneous playback and scrolling changes.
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

The second pass reversed test order before the retry described below. Changes are the range
per band across both runs. Window edges can shift counts by one. Gap is
the longest observed interval ending in a color change. The callback columns
give the worse run's p95 and overall maximum, then the pooled number over
25 ms. Unknown counts callbacks without six readable bands. Peak is the
range of sampled process phys_footprint maxima in MiB, measured at phase
start and every tenth callback. It includes the app, book and probe and
does not isolate GPU allocations. All intervals are in ms.

| Mode / backend | Phase | Changes | Gap | Callback p95 / max | >25 | Unknown / callbacks | Peak MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| scroll / Metal | steady | 120 | 84.58 | 23.13 / 24.76 | 0 | 0 / 1008 | 486.1–640.0 |
| scroll / Metal | motion | 48 | 87.50 | 22.39 / 24.28 | 0 | 0 / 388 | 469.8–604.8 |
| scroll / Metal | settled | 20 | 83.66 | 22.69 / 23.88 | 0 | 0 / 170 | 467.2–604.0 |
| scroll / CG | steady | 120 | 75.84 | 16.13 / 17.04 | 0 | 0 / 1777 | 356.3–375.9 |
| scroll / CG | motion | 48 | 77.35 | 16.91 / 20.37 | 0 | 0 / 696 | 348.0–367.8 |
| scroll / CG | settled | 20 | 75.86 | 16.07 / 25.00 | 1 | 0 / 298 | 348.0–367.3 |
| page / Metal | steady | 121 | 88.83 | 21.79 / 25.03 | 9 | 0 / 1030 | 498.5–625.2 |
| page / Metal | motion | 45–48 | 174.26 | 34.62 / 68.49 | 78 | 0 / 311 | 786.7–864.2 |
| page / Metal | settled | 21 | 88.15 | 21.83 / 22.49 | 0 | 0 / 174 | 552.6–679.2 |
| page / CG | steady | 120 | 83.33 | 8.33 / 16.67 | 0 | 0 / 1991 | 486.2 |
| page / CG | motion | 29–32 | 433.33 | 29.69 / 52.20 | 50 | 19 / 527 | 738.6–739.6 |
| page / CG | settled | 20 | 83.33 | 8.33 / 16.67 | 0 | 0 / 333 | 522.1–523.0 |

One Core Graphics scroll launch returned no measurements and was repeated
after the sample profiles. Only complete logs enter the table. Publication
counters confirmed the requested backend. The original build showed only
15 changes per image over a scroll sequence, with gaps of 413.26 ms on
Metal and 408.52 ms on Core Graphics. Each scroll offset had been treated
as a new playback request, resetting decoders to the poster.

Native page views now keep the same player while their origins move.
Metal anchors animation tiles to the visible sheets and translates the
result with the view. This is bounded to 16 Mi pixels and 16,384 pixels
per edge. Larger unions retain viewport rendering. Changing visible sheets
can still restart playback. Simultaneously registered images share a first
paint time, avoiding redundant native redraws. Neither scroll run on either
backend restarted playback. In a separate six-image pixel test both sampled
states matched full Metal exactly and had zero MAE against Core Graphics.

Every turn reached its destination, with one new display request per turn.
Core Graphics showed fewer visible color changes and more unreadable bands
during turns. Both paths still have longer callback gaps during transitions.
The old and new chapters start distinct timelines and the turning sheet can
cover the new one. A count deficit here cannot be converted into an exact
animation drop rate. Neither path showed a persistent stall after turning.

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
| GIF | Metal | 120 / 120 | 75.00 / 81.75 | 8.37 |
| GIF | Core Graphics | 120 / 120 | 75.00 / 83.29 | 8.37 |
| Animated WebP | Metal | 120 / 120 | 75.00 / 81.82 | 8.37 |
| Animated WebP | Core Graphics | 120 / 120 | 75.00 / 81.71 | 18.21 |
| APNG | Metal | 120 / 120 | 75.00 / 81.78 | 8.33 |
| APNG | Core Graphics | 120 / 120 | 75.00 / 81.73 | 17.65 |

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
| GIF | 37.50 | 4.97 | 27.51 | 1.25 |
| Animated WebP | 25.38 | 7.12 | 39.08 | 1.25 |
| APNG | 29.74 | 6.61 | 35.06 | 1.26 |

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
| English 2 | 7.36 / 2.02 | 10.72 / 8.64 | 0.8443 | 0.4449% |
| Chinese 1 | 10.87 / 1.91 | 20.77 / 14.51 | 0.2836 | 0.0419% |

The scroll test includes cached pixels and strip updates. Values are
medians of 36 viewport renders per book.

| Scroll sequence | Metal, ms | Core Graphics, ms | MAE | Pixels above 32 |
| --- | ---: | ---: | ---: | ---: |
| English | 9.07 | 8.43 | 0.6496 | 0.3467% |
| Chinese | 3.94 | 17.35 | 0.3216 | 0.0544% |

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
| GIF | 0.157 | 0.261 | 1.375 | 2.174 | 0.608 |
| Animated WebP | 0.074 | 0.097 | 1.793 | 2.165 | 0.588 |
| APNG | 0.083 | 0.112 | 1.760 | 2.184 | 0.590 |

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
| GIF | 3.133 | 7.725 | 2.678 | 59.4% |
| Animated WebP | 3.091 | 7.890 | 2.555 | 60.8% |
| APNG | 3.086 | 7.860 | 2.620 | 60.7% |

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
| GIF | 8.406 | 70.68 / 73.88 | 4.287 | 5.165 |
| Animated WebP | 8.408 | 70.95 / 73.84 | 6.024 | 6.838 |
| APNG | 8.407 | 70.85 / 73.72 | 4.703 | 5.851 |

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
| GIF | 0.106 | 12.938 | 7.890 | 7.854 | 7.880 | 8.372 |
| Animated WebP | 0.079 | 3.080 | 3.040 | 3.043 | 3.057 | 3.179 |
| APNG | 0.046 | 4.505 | 4.483 | 4.473 | 4.485 | 4.575 |

Independent indexed decodes use the same in-memory inputs. Values are
medians of three calls per index. The final column compares the indexed
and sequential medians at frame 119. Indices are zero-based.

| Format | Indexed 0 | Indexed 60 | Indexed 119 | Speedup at 119 |
| --- | ---: | ---: | ---: | ---: |
| GIF | 8.061 | 333.414 | 653.177 | 83.2× |
| Animated WebP | 3.183 | 35.501 | 66.945 | 22.0× |
| APNG | 4.637 | 119.193 | 231.806 | 51.8× |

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
