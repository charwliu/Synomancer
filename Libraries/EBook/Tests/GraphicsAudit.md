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

## iPad Pro 13-inch M5 · iPadOS 27.3 · Release

On 2026-12-28, FixedPageQA ran on the device using an isolated copy of
663a1516 with the EPUB changes through 4e576f4b and the viewport and drawable changes.
The device build retained the original SVG module names in that checkout.
The local Release suite and audit used SVGRenderer and SVGCGRenderer.
The three sample profiles repeated eight tests each. The suite included
seven raster tests, 16 additional rendering checks, a six-image comparison,
a cursor handoff test and a single-image screen test. All 50 executions of
34 distinct tests passed without skips. The macOS Release suite passed
125 tests with three book fixtures. The strict audit passed for the 20 objects and linked
products. All 73 selected MVG Release tests passed, including padded rows,
band placement, invalid blit regions and output budget lifetime. The iPad Release reader ran eight final measured sessions after the
handoff, animated canvas and responder changes. The standalone profiles
preceded those reader fixes and exercised the new static strip renderer.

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
The probes impose different loads. Earlier Metal results used window
capture, so changes in sampling overhead also affect timings and footprints.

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
| scroll / Metal | steady | 120 | 75.03 | 8.33 / 8.37 | 0 | 0 / 2018 | 621.1–637.2 |
| scroll / Metal | motion | 47 | 75.00 | 8.33 / 8.33 | 0 | 0 / 797 | 615.9–620.9 |
| scroll / Metal | settled | 20 | 75.00 | 8.33 / 8.33 | 0 | 0 / 337 | 615.1–619.8 |
| scroll / CG | steady | 120 | 76.60 | 16.20 / 27.11 | 3 | 0 / 1770 | 375.9–503.9 |
| scroll / CG | motion | 48 | 76.05 | 17.20 / 25.00 | 1 | 0 / 710 | 372.2–495.5 |
| scroll / CG | settled | 20 | 75.94 | 16.31 / 16.84 | 0 | 0 / 298 | 372.1–495.2 |
| page / Metal | steady | 120 | 75.03 | 8.33 / 8.37 | 0 | 0 / 2017 | 607.6–607.8 |
| page / Metal | motion | 47 | 100.00 | 8.33 / 33.33 | 1 | 0 / 766 | 652.6–656.6 |
| page / Metal | settled | 20 | 75.00 | 8.33 / 8.33 | 0 | 0 / 343 | 630.7–631.0 |
| page / CG | steady | 120 | 83.33 | 8.33 / 16.67 | 0 | 0 / 1957 | 486.1 |
| page / CG | motion | 47 | 83.33 | 9.24 / 17.61 | 0 | 0 / 759 | 484.6 |
| page / CG | settled | 20–21 | 83.37 | 8.33 / 16.67 | 0 | 0 / 330 | 484.0–484.4 |

### GPU viewport and page presentation

The first scroll frame uses the rendered texture directly. An exact hit
returns the same immutable frame. When only one strip changes, MVG copies
the retained rectangle and new strip into one budgeted linear texture on
the GPU. History keeps two completed views when space permits. On iPad
the cross-chapter test compared reconstructed pixels with a full redraw
including reverse movement, exact reuse and fractional offsets. The Mac
suite also covered both vertical writing directions. The 2× six-image poster
matched full Metal byte for byte. Both patched states had zero MAE against CG.

The iOS reader uses a double-buffered CAMetalLayer for each visible leaf.
It copies the cropped base texture and replaces pixels with intersecting
animation patches in one blit encoder. Unchanged leaves skip submission.
This path creates no per-frame CGImage or CPU pixel copy. GPU copies
into drawables still consume bandwidth. The shared image path remains
available for unsupported targets and the Mac. An unsupported viewport
allocation may still require CPU assembly. All decoding stays in GraphicsCore.

Paged runs shared 10/10 base and 2406/2406 patch publications. Scroll runs
shared 2/2 base and 4860/4860 patch publications. These include preroll and
reused patches. The probe observed 409 paged and 808 scrolling
drawable presentations. Multiple leaves can present in a single refresh.
The six-image scroll fixture moves within the prepared canvas. The separate
sample-book scroll sequences below exercise new strip rendering.

Each backend made eight live turns across two launches. At publication
the probe checks the loop, index and pixel color for all six images.
First update measures display task start to patch publication or native
redraw request, excluding chapter loading and subsequent presentation.
The first update depends on the phase of the 70 ms animation. Peak and
gap compare the worst motion sample with 4e576f4b. Two launches do not
establish a stable upper bound.

| Backend | Previous / current MiB | Peak change | Previous / current max color gap, ms | First update median / max, ms | Publications | Discontinuities |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Metal | 635.2 / 656.6 | +3.4% | 114.79 / 100.00 | 50.32 / 66.09 | 93 | 0 |
| Core Graphics | 484.8 / 484.6 | <0.1% decrease | 83.33 / 83.33 | 61.96 / 71.62 | 95 | 0 |

In 4e576f4b, peak scroll motion footprints were 630.2 MiB for Metal and
432.5 MiB for Core Graphics. Their maximum color gaps during scrolling
were 86.97 and 76.49 ms respectively.

Metal's scroll peak fell 9.3 MiB (1.5%). During turns the longest
observed color gap improved by 14.79 ms but peak memory increased by
21.4 MiB. First update rose from 48.62 / 49.56 ms to 50.32 / 66.09 ms.
One callback interval during Metal turns reached 33.33 ms. No cursor
discontinuities or unreadable six-band samples were observed in the
final runs. The drawable pool and retained base can coexist during
a turn. This test cannot attribute process footprint changes to a
particular allocation.

### Handoff and memory checks during development

In the first direct-display build, removing the old layer before the
next one presented left 24 unclassified callbacks and a 208.34 ms
color gap in one turn sequence. The other sequence had 20 unclassified
callbacks. The six decoder indices advanced together. This probe could
not determine what was visible on the native surface underneath.

The reader now keeps the previous layer for same-sized animated page
turns until the next base texture is available. Animated scrolling bypasses
the static strip cache and uses banded rendering for the anchored canvas.
With these changes the intermediate build passed both runs in each mode,
with maximum Metal motion peaks of 649.4 MiB scrolling and 674.0 MiB
turning. The final build also releases the native responder's bitmap
when the animated texture covers the entire leaf. Partial coverage, tables,
spreads and reading carets retain their normal native drawing path. The
responder and accessibility hierarchy remain in place. VoiceOver and
interactive text selection were not tested in the automation.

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
| GIF | Metal | 120 / 120 | 75.00 / 84.35 | 20.83 |
| GIF | Core Graphics | 120 / 120 | 75.00 / 81.72 | 8.37 |
| Animated WebP | Metal | 120 / 120 | 75.00 / 81.31 | 8.37 |
| Animated WebP | Core Graphics | 120 / 120 | 75.00 / 81.84 | 18.07 |
| APNG | Metal | 120 / 120 | 75.00 / 81.61 | 12.47 |
| APNG | Core Graphics | 120 / 120 | 75.00 / 88.19 | 16.67 |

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
| GIF | 38.54 | 4.59 | 27.20 | 1.28 |
| Animated WebP | 26.42 | 5.40 | 38.55 | 1.27 |
| APNG | 29.22 | 5.71 | 36.30 | 1.25 |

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
| English 2 | 7.67 / 2.05 | 11.12 / 9.62 | 0.8443 | 0.4449% |
| Chinese 1 | 10.70 / 1.86 | 20.83 / 14.66 | 0.2836 | 0.0419% |

The scroll test includes cached pixels and strip updates. Values are
medians of 36 viewport renders per book. All 72 traces reported zero
explicit readback time. Metal medians in 4e576f4b were 9.03 ms for English
and 3.96 ms for Chinese. MAE and outlier rates were unchanged.

| Scroll sequence | Metal, ms | Core Graphics, ms | MAE | Pixels above 32 |
| --- | ---: | ---: | ---: | ---: |
| English | 6.99 | 8.81 | 0.6496 | 0.3467% |
| Chinese | 3.93 | 17.57 | 0.3216 | 0.0544% |

### Animated inline artwork

The reader keeps the published page and the captured artwork for the
lifetime of a display request. On each tick it rebinds GraphicsCore pixels,
replays the original commands into changed Metal regions and publishes
those tiles. The iOS drawable also receives the visible base pixels. Each image has a one-pixel guard band. Overlapping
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
| GIF | 0.154 | 0.258 | 1.350 | 2.134 | 0.564 |
| Animated WebP | 0.074 | 0.096 | 1.723 | 2.063 | 0.548 |
| APNG | 0.080 | 0.109 | 1.707 | 2.070 | 0.551 |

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
| GIF | 2.688 | 7.885 | 2.565 | 65.9% |
| Animated WebP | 2.642 | 8.072 | 2.651 | 67.3% |
| APNG | 2.681 | 8.048 | 2.632 | 66.7% |

For both sizes the regional Metal path reduced draw time compared with
full Metal. Core Graphics was faster for the small flags. The large WebP tile and
full Core Graphics draw differed by less than 0.01 ms.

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
| GIF | 8.398 | 70.60 / 71.68 | 3.362 | 5.272 |
| Animated WebP | 8.400 | 71.20 / 72.95 | 4.905 | 7.260 |
| APNG | 8.400 | 71.07 / 73.01 | 4.529 | 6.135 |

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
| GIF | 0.116 | 13.467 | 7.936 | 7.938 | 7.919 | 8.425 |
| Animated WebP | 0.081 | 3.067 | 3.035 | 3.105 | 3.025 | 3.137 |
| APNG | 0.040 | 4.487 | 4.480 | 4.399 | 4.471 | 4.631 |

Independent indexed decodes use the same in-memory inputs. Values are
medians of three calls per index. The final column compares the indexed
and sequential medians at frame 119. Indices are zero-based.

| Format | Indexed 0 | Indexed 60 | Indexed 119 | Speedup at 119 |
| --- | ---: | ---: | ---: | ---: |
| GIF | 7.981 | 334.283 | 654.291 | 82.4× |
| Animated WebP | 3.117 | 35.470 | 67.350 | 21.7× |
| APNG | 4.573 | 119.141 | 231.721 | 52.7× |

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
