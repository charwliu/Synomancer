# EPUB geometry and rendering audit

Run the Release suite with the three local book fixtures configured as described in
the package README. Then inspect the object files and the layout dynamic library.

```sh
swift test --scratch-path .build/unified -c release
bash Tests/audit-graphics-dependencies.sh
```

The strict audit checks 20 Release objects including CRasterCodec, EBookLayout,
GraphicsCoreHB, MVG and SVGRenderer. All 20 report zero references. It also
checks undefined symbols and direct framework links in both the layout dynamic
library and the independent HBLayoutProbe executable. Both pass. The audit also checks SVGCGRenderer,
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
independent storage.
New images start with the cached poster, consuming frame 0 once per loop.
The next paged request inherits the last published pixels, loop count,
deadline and cursor for matching resource references, decode sizes and
white-removal settings. A cache miss also checks the compressed bytes.
Each generation shares a locked decode step across the handoff. If the old
task already consumed the next frame, the incoming player reuses it.
Native draws pin their starting generation so an asynchronous publication
cannot split existing images between two frames during one paint.
The indexed API remains available for random access.

## Prepared-frame handoff · macOS Release

On 2026-12-28 the local suite passed all 125 tests with three book fixtures.
All 20 audited objects reported zero prohibited references. The linked
product checks passed. The iPad Release application and test plan built.
Xcode could not launch FixedPageQATests because the iPad was locked.
No device measurements are available for this change. The earlier iPad
results below belong to f3a32b12.

The 108.33 ms color gap in the previous iPad run coincided with a maximum
display-link interval of 8.33 ms and consecutive cursor indices. The old
probe cannot establish the exact cause. Code review found that cancelling
the outgoing task could discard patches already prepared for the next
deadline. A compatible turn now uses an imminent update (within 32 ms)
while rendering the new page from the same cursor generation. Old patches
stay on the outgoing layer. The new page uses its own layout. Poster bands
are limited to one Mi pixel and live animated pages evict cached static
neighbors. Timing probes separate frame publication, presentation and
poster readiness.

One local run measured three warm draws per page and 12 scroll renders
per book. MAE uses four page comparisons or 12 scroll comparisons.
Times are medians in ms. These renderer tests exclude iOS presentation.

| Sample | HB + Metal | HB + Core Graphics | MAE |
| --- | ---: | ---: | ---: |
| English warm | 1.85 | 3.28 | 0.8443 |
| Chinese warm | 1.67 | 43.20 | 0.3300 |
| English scroll | 5.38 | 4.84 | 0.6496 |
| Chinese scroll | 3.95 | 46.84 | 0.3631 |

The local 1024 × 768 renderer control completed 120 transitions per format
without a missed color. Both six-image composites had zero MAE against
Core Graphics and matched full Metal exactly. The cursor test covered five
successive transfers per format, including inheriting an already prepared
generation. Decode timings are separate from drawing and use 120 sequential
calls per format. P95 is the sorted sample at zero-based index 114.
These checks do not measure display scanout or iPad process memory.

| Format | Standalone decode median / P95, ms | Metal tile median, ms | Core Graphics page median, ms |
| --- | ---: | ---: | ---: |
| GIF | 9.631 / 9.774 | 2.210 | 2.629 |
| Animated WebP | 3.487 / 3.584 | 2.204 | 2.635 |
| APNG | 5.444 / 5.590 | 2.257 | 2.676 |

## Earlier iPad Pro 13-inch M5 · iPadOS 27.3 · Release · f3a32b12

On 2026-12-28, FixedPageQA ran on the device using an isolated copy of
663a1516 with the EPUB changes through 7ef6cfd2 and the drawable partition changes.
The device build retained the original SVG module names in that checkout.
The local Release suite and audit used SVGRenderer and SVGCGRenderer.
The three sample profiles repeated eight tests each. The suite included
seven raster tests, 17 additional rendering checks, a six-image comparison,
a cursor handoff test and a single-image screen test. All 51 executions of
35 distinct tests passed without skips. The macOS Release suite passed
125 tests with three book fixtures. The strict audit passed for the 20 objects and linked
products. The full reader ran eight measured sessions on the iPad.
The device suite also checked narrow vertical and horizontal bands,
clipping at a leaf edge, and the single-layer path for broad animations.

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
reader actions. A CADisplayLink samples six color bands. Core Graphics
uses a narrow strip of the window presentation layer. CAMetalLayer is
absent from that capture. Only in the QA app, a blit copies the center
column of each final drawable into shared memory. A presented handler
makes the column available to the probe, which maps it to window coordinates
using the presentation layer. This measures presented content, with
callback latency. It cannot detect every occlusion or measure panel scanout.
The probes impose different loads. The previous build (7ef6cfd2) also
used presented columns for Metal, but sampled a single layer per leaf.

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
| scroll / Metal | steady | 120 | 75.00 | 8.33 / 8.37 | 0 | 0 / 2019 | 463.0–596.6 |
| scroll / Metal | motion | 47–48 | 75.00 | 8.33 / 8.37 | 0 | 0 / 800 | 460.8–596.4 |
| scroll / Metal | settled | 20 | 75.00 | 8.33 / 8.37 | 0 | 0 / 337 | 460.4–595.8 |
| scroll / CG | steady | 120 | 75.77 | 16.25 / 17.16 | 0 | 0 / 1778 | 368.0–499.7 |
| scroll / CG | motion | 48–49 | 77.47 | 17.77 / 21.35 | 0 | 0 / 694 | 367.1–492.1 |
| scroll / CG | settled | 20 | 75.37 | 16.15 / 16.63 | 0 | 0 / 298 | 363.3–489.5 |
| page / Metal | steady | 120 | 75.03 | 8.33 / 8.37 | 0 | 0 / 2017 | 461.7–590.0 |
| page / Metal | motion | 46–48 | 108.33 | 8.33 / 8.33 | 0 | 0 / 792 | 485.2–610.8 |
| page / Metal | settled | 20 | 75.03 | 8.33 / 8.37 | 0 | 0 / 338 | 484.9–610.8 |
| page / CG | steady | 120 | 75.03 | 8.33 / 8.37 | 0 | 0 / 2019 | 358.1–486.0 |
| page / CG | motion | 47 | 83.33 | 8.33 / 25.00 | 2 | 0 / 779 | 356.3–484.9 |
| page / CG | settled | 20 | 75.00 | 8.33 / 8.33 | 0 | 0 / 338 | 356.0–484.5 |

### GPU viewport and page presentation

The first scroll frame uses the rendered texture directly. An exact hit
returns the same immutable frame. When only one strip changes, MVG copies
the retained rectangle and new strip into one budgeted linear texture on
the GPU. History keeps two completed views when space permits. On iPad
the cross-chapter test compared reconstructed pixels with a full redraw
including reverse movement, exact reuse and fractional offsets. The Mac
suite also covered both vertical writing directions. The 2× six-image poster
matched full Metal byte for byte. Both patched states had zero MAE against CG.

The previous reader copied the full visible base into a drawable for
every animation update. Its responder could also repaint underneath the
outgoing texture during an animated turn, and the view cached the previous
patch objects. These are sources of avoidable work and overlapping lifetimes.
Process footprint cannot identify individual GPU allocations.

The reader now partitions a leaf into at most three non-overlapping bands
when all possible animation regions fit within half its width or height.
The middle band receives animation updates. The others keep their last
presentation until the base or geometry changes. Each layer uses at most
two drawables. Every submitted drawable receives all its pixels, regardless
of its previous contents. Stable slots preserve layers across compatible
turns. The view compares publication IDs without retaining old patch textures.
The responder checks the actual overlay during the handoff. Partial coverage,
tables and reading carets keep native drawing. Decoding stays in GraphicsCore.

The QA app counts encoded base and patch pixels on animation updates with
an unchanged base. The full estimate adds the same patch pixels to the
previous full-leaf copy for each update. Both exclude new posters, the
presentation probe, decoder work and external compositor traffic. Initial
submissions count first uses of layer views across both launches. They
do not measure physical Metal allocations. MP denotes millions of pixels.

| Mode | Initial submissions | Updates | Copied MP | Full estimate MP | Reduction |
| --- | ---: | ---: | ---: | ---: | ---: |
| Page | 6 | 405 | 421.0 | 2452.2 | 82.8% |
| Scroll | 12 | 814 | 698.9 | 3665.0 | 80.9% |

Paged runs shared 10/10 base and 2430/2430 patch publications. Scroll runs
shared 2/2 base and 4884/4884 patch publications. These include preroll and
reused patches. The six-image scroll fixture moves within an anchored
canvas. The book profiles separately measure actual strip reconstruction.

Each backend made eight live turns across two launches. At publication
the probe checks the loop, index and pixel color for all six images.
First update measures display task start to patch publication or native
redraw request, excluding chapter loading and subsequent presentation.
The first update depends on the phase of the 70 ms animation. Peak and
gap compare the worst motion sample with 7ef6cfd2. Two launches do not
establish a stable upper bound.

| Backend | Previous / current MiB | Peak change | Previous / current max color gap, ms | First update median / max, ms | Publications | Discontinuities |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Metal | 656.6 / 610.8 | -6.98% | 100.00 / 108.33 | 26.36 / 67.27 | 94 | 0 |
| Core Graphics | 484.6 / 484.9 | +0.07% | 83.33 / 83.33 | 33.65 / 74.30 | 94 | 0 |

In 7ef6cfd2 the maximum scroll motion footprints were 620.9 MiB for Metal
and 495.5 MiB for Core Graphics. Metal's first update during turns was
50.32 / 66.09 ms (median / max), with a maximum callback gap of 33.33 ms.
The new worst turn footprint was 45.8 MiB lower. Both backends showed
large launch-to-launch differences. Comparing the turn peak with the
steady peak in each Metal process gives a smaller estimate of the change
specific to turns. Each pair below follows launch order.

| Build | Turn peak minus steady peak, MiB | Max color gap, ms | First update median / max, ms |
| --- | ---: | ---: | ---: |
| 7ef6cfd2 | 48.8 / 45.0 | 100.00 | 50.32 / 66.09 |
| Partitioned | 23.5 / 20.8 | 108.33 | 26.36 / 67.27 |

The reduction in extra footprint is consistent with avoiding a redundant
full-page surface (2064 × 2752 BGRA pixels occupy 21.7 MiB). It does not
prove the allocation source. The longest Metal color gap increased by
8.33 ms, despite shorter callback gaps and an earlier median first update.
Both backends stayed under the 140 ms limit. All six bands were readable
throughout the final tests. The runs do not prove zero physical display
drops. VoiceOver and text selection were outside these automated runs.

### Earlier cancellation regression (ec6f509f)

The reader used to restart each chapter from its poster. A held color
could therefore span two 70 ms periods plus display latency. There was
also a distinct cancellation race during cursor handoff. The codec had
advanced but the Swift unpacker discarded its pixels if the old task
had just been cancelled. Both pages could report consecutive logical
indices while the actual image stream skipped a frame. The original
158.33 ms log did not include enough evidence to apportion its delay.

A local Release-mode A/B probe compiled the old and new RasterDecoder
sources against the same bundled C codecs. It used the suite's 1024 × 768
red/blue inputs, signalled just before the first next() call, requested
cancellation 200 microseconds later and verified that the first two
delivered frames were red then blue. A cancelled call returning nil is
safe only if the next caller can still read the red frame. Timing varies
with scheduling. This is an injected race, not an estimate of drop rates
in ordinary reading.

| Format | Old losses / trials | Fixed losses / trials |
| --- | ---: | ---: |
| GIF | 20 / 20 | 0 / 20 |
| Animated WebP | 19 / 20 | 0 / 20 |
| APNG | 20 / 20 | 0 / 20 |

The cursor now checks cancellation before advancing and preserves any
frame the codec consumes. The application still suppresses publication
from cancelled tasks. The handoff regression also checks five consecutive
page transfers per format after speculative decoding, including inherited
pixels and deadlines. The local GraphicsCore Release suite passed all
79 tests.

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
EBookMetalPlayback. This single-image control retains the shared CGImage display path for
both backends. The comparison publishes whole SystemPageRenderer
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
| GIF | Metal | 120 / 120 | 75.00 / 81.91 | 8.37 |
| GIF | Core Graphics | 120 / 120 | 75.00 / 81.98 | 8.37 |
| Animated WebP | Metal | 120 / 120 | 75.00 / 81.85 | 8.33 |
| Animated WebP | Core Graphics | 120 / 120 | 75.00 / 81.70 | 17.80 |
| APNG | Metal | 120 / 120 | 75.00 / 81.75 | 12.69 |
| APNG | Core Graphics | 120 / 120 | 75.00 / 81.53 | 17.46 |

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
| GIF | 38.29 | 4.28 | 27.53 | 1.24 |
| Animated WebP | 25.56 | 6.08 | 40.14 | 1.20 |
| APNG | 30.78 | 5.62 | 34.59 | 1.20 |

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
| English 2 | 7.44 / 2.02 | 10.71 / 9.21 | 0.8443 | 0.4449% |
| Chinese 1 | 10.74 / 1.90 | 20.89 / 14.64 | 0.2836 | 0.0419% |

The scroll test includes cached pixels and strip updates. Values are
medians of 36 viewport renders per book. All 72 traces reported zero
explicit readback time. Metal medians in 7ef6cfd2 were 6.99 ms for English
and 3.93 ms for Chinese. MAE and outlier rates were unchanged.

| Scroll sequence | Metal, ms | Core Graphics, ms | MAE | Pixels above 32 |
| --- | ---: | ---: | ---: | ---: |
| English | 7.08 | 8.74 | 0.6496 | 0.3467% |
| Chinese | 3.68 | 17.56 | 0.3216 | 0.0544% |

### Animated inline artwork

The reader keeps the published page and the captured artwork for the
lifetime of a display request. On each tick it rebinds GraphicsCore pixels,
replays the original commands into changed Metal regions and publishes
those tiles. The updated drawable also receives its band of base pixels.
Each image has a one-pixel guard band. Overlapping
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
| GIF | 0.154 | 0.259 | 1.414 | 2.234 | 0.588 |
| Animated WebP | 0.074 | 0.098 | 1.743 | 2.125 | 0.539 |
| APNG | 0.083 | 0.111 | 1.707 | 2.147 | 0.590 |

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
| GIF | 2.708 | 8.038 | 2.614 | 66.3% |
| Animated WebP | 2.671 | 8.024 | 2.635 | 66.7% |
| APNG | 2.596 | 7.891 | 2.606 | 67.1% |

For both sizes the regional Metal path reduced draw time compared with
full Metal. Core Graphics was faster for the small flags. The large-frame comparison depends on format and scheduling.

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
| GIF | 8.398 | 70.61 / 71.78 | 3.349 | 5.263 |
| Animated WebP | 8.400 | 70.99 / 72.07 | 4.954 | 7.430 |
| APNG | 8.400 | 71.06 / 72.55 | 4.560 | 6.197 |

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
| GIF | 0.111 | 13.296 | 7.970 | 7.959 | 7.937 | 8.366 |
| Animated WebP | 0.082 | 3.095 | 3.064 | 3.042 | 3.054 | 3.137 |
| APNG | 0.041 | 4.491 | 4.483 | 4.500 | 4.522 | 4.637 |

Independent indexed decodes use the same in-memory inputs. Values are
medians of three calls per index. The final column compares the indexed
and sequential medians at frame 119. Indices are zero-based.

| Format | Indexed 0 | Indexed 60 | Indexed 119 | Speedup at 119 |
| --- | ---: | ---: | ---: | ---: |
| GIF | 8.028 | 333.910 | 653.968 | 82.2× |
| Animated WebP | 3.224 | 35.851 | 67.753 | 22.3× |
| APNG | 4.620 | 119.602 | 232.471 | 51.7× |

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
