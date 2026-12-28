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

On 2026-12-28, FixedPageQA ran on the physical device using an isolated
copy of 501e0f5a with the incremental playback changes. All 30 distinct tests passed.
Three runs repeated eight tests each. Seven raster tests in the first run
and 15 separate rendering checks brought the total to 46 executions, with
no failures or skips.
The harness exercises snapshot, playback and rendering APIs directly.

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
| English 2 | 7.40 / 2.08 | 11.02 / 9.27 | 0.8443 | 0.4449% |
| Chinese 1 | 10.70 / 1.91 | 20.81 / 14.54 | 0.2836 | 0.0419% |

The scroll test includes cached pixels and strip updates. Values are
medians of 36 viewport renders per book.

| Scroll sequence | Metal, ms | Core Graphics, ms | MAE | Pixels above 32 |
| --- | ---: | ---: | ---: | ---: |
| English | 9.14 | 8.92 | 0.6496 | 0.3467% |
| Chinese | 4.05 | 17.69 | 0.3216 | 0.0544% |

### Animated inline artwork

The reader keeps the published page and the captured artwork for the
lifetime of a display request. On each tick it rebinds GraphicsCore pixels,
replays the original commands into changed Metal regions and publishes
only those tiles. Each image has a one-pixel guard band. Overlapping
regions merge. The original transform and command order retain the paper,
clipping and foreground content. A new display request starts with a fresh
page. The region optimization still incurs command recording and compilation.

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
| GIF | 0.153 | 0.257 | 1.190 | 2.105 | 0.533 |
| Animated WebP | 0.073 | 0.096 | 1.597 | 2.091 | 0.533 |
| APNG | 0.080 | 0.108 | 1.712 | 2.192 | 0.644 |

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
| GIF | 3.157 | 7.843 | 2.631 | 59.8% |
| Animated WebP | 3.129 | 7.974 | 2.596 | 60.8% |
| APNG | 3.081 | 7.949 | 2.619 | 61.2% |

For both sizes the regional Metal path reduced draw time compared with
full Metal. Core Graphics remained faster on these sparse pages.

#### Sequential playback and decode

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
| GIF | 8.409 | 72.39 / 141.93 | 4.355 | 5.188 |
| Animated WebP | 8.411 | 72.34 / 77.63 | 6.311 | 7.191 |
| APNG | 8.410 | 72.58 / 76.80 | 4.865 | 5.994 |

All 1,080 transitions produced the expected color on both paths. One
interval in the third GIF run exceeded two nominal frame periods
(141.93 ms). The logs do not isolate the cause of that delay. Metal tiles
were faster than full Core Graphics pages in this paced test. The short,
back-to-back comparison above had a different draw order and no pacing.

The harness checks image delivery and timing at the renderer boundary.
It does not measure physical display refresh or SwiftUI scheduling.

The standalone sequential benchmark creates a fresh decoder per run and
times each call to `next()`, including compositing and RGBA output. It
checks frame count, duration, first and last pixels and end of stream.
Setup and individual indices use medians of three runs. Per-frame median
and p95 pool 360 calls per format. All values are milliseconds.

| Format | Setup | Frame 0 | Frame 60 | Frame 119 | Median | P95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| GIF | 0.114 | 12.547 | 7.849 | 7.819 | 7.876 | 8.068 |
| Animated WebP | 0.079 | 3.097 | 3.007 | 2.968 | 3.018 | 3.155 |
| APNG | 0.044 | 4.445 | 4.461 | 4.490 | 4.455 | 4.551 |

Independent indexed decodes use the same in-memory inputs. Values are
medians of three calls per index. The final column compares the indexed
and sequential medians at frame 119. Indices are zero-based.

| Format | Indexed 0 | Indexed 60 | Indexed 119 | Speedup at 119 |
| --- | ---: | ---: | ---: | ---: |
| GIF | 8.028 | 333.653 | 653.390 | 83.6× |
| Animated WebP | 3.065 | 35.557 | 67.296 | 22.7× |
| APNG | 4.559 | 119.590 | 232.161 | 51.7× |

The decoder no longer replays earlier frames on each sequential advance.
Solid-color images exercise full-canvas work but cannot predict the cost
of complex photographs or multiple simultaneous animations.

## macOS Release · sequential playback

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

The playback build also ran the English and Chinese benchmarks on macOS
at 2064 × 2752. The macOS and iPad samples were measured separately.

| macOS sample | Metal first / warm, ms | Core Graphics first / warm, ms | Mean absolute RGBA difference | Pixels above 32 |
| --- | ---: | ---: | ---: | ---: |
| English 2 | 7.40 / 2.08 | 11.02 / 9.27 | 0.8443 | 0.4449% |
| Chinese 1 | 10.70 / 1.91 | 20.81 / 14.54 | 0.2836 | 0.0419% |

Scroll medians over 36 frames per book were 8.45 / 4.45 ms for English and
5.89 / 47.28 ms for Chinese (Metal / Core Graphics). Concurrent MVG work was
present in this working tree. These figures compare backends within a run.
