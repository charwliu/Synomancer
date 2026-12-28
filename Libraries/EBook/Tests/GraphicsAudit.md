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

## iPad Pro 13-inch M5 · iPadOS 27.3 · Release

On 2026-12-28, FixedPageQA ran on the physical device using an isolated
copy of revision `13f9d2f1` plus the alternating-frame benchmark in
`LayoutTests.swift`. The build excluded local renderer changes. All 28
distinct tests passed. The three profile runs repeated six tests each,
with seven additional raster tests in the first run and 15 separate
rendering checks (40 executions, no failures or skips). The harness
exercises the EPUB snapshots, playback and rendering APIs directly.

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
| English 2 | 7.47 / 1.98 | 10.86 / 8.99 | 0.8443 | 0.4449% |
| Chinese 1 | 10.69 / 1.90 | 20.46 / 14.68 | 0.2836 | 0.0419% |

The scroll test includes cached pixels and strip updates. Values are
medians of 36 viewport renders per book.

| Scroll sequence | Metal, ms | Core Graphics, ms | MAE | Pixels above 32 |
| --- | ---: | ---: | ---: | ---: |
| English | 9.16 | 8.70 | 0.6496 | 0.3467% |
| Chinese | 3.98 | 17.46 | 0.3216 | 0.0544% |

Metal was faster on warm single pages and Chinese scrolling. English
scrolling took about 0.46 ms longer on Metal. The single-page MAE and
outlier fractions match the pre-playback baseline at the precision shown.

### Animated inline artwork

The inline-artwork EPUB test substitutes a 160 × 96 two-frame image for its
signal flag. GIF, animated WebP and APNG use identical red and blue frames
lasting 70 and 130 ms. The test checks both renderers, including a Metal
window cache lookup, a full loop and an independent poster capture. The
native canvas also checks cancellation and a GIF with one repeat.

The decode timer surrounds only `RasterDecoder.decode` on in-memory bytes
at source resolution. Frame 1 includes reconstruction of preceding content.
Each value is the median of three per-run medians, each with 30 calls after
one warm-up. Drawing uses the same two predecoded page snapshots, alternating
frames and varying which backend runs first. After one warm-up per frame,
each backend rendered 20 times per format per run. Draw times are medians
of 60 calls including image publication, excluding layout, decode, playback
delays, pixel comparisons and the Metal window cache.

| Format | Decode frame 0, ms | Decode frame 1, ms | Metal draw, ms | Core Graphics draw, ms |
| --- | ---: | ---: | ---: | ---: |
| GIF | 0.500 | 0.572 | 2.090 | 0.497 |
| Animated WebP | 0.134 | 0.157 | 2.051 | 0.506 |
| APNG | 0.124 | 0.156 | 2.148 | 0.544 |

Across all three formats, both frames on the 500 × 250 page had MAE 0.2866
and 0.0544% of pixels above 32. Core Graphics was faster for these small
redraws. The images have identical, simple content, so small differences
in draw time cannot establish a format advantage. These measurements do
not predict decoding costs for large images or long animation sequences.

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
| English 2 | 12.69 / 2.03 | 12.46 / 2.66 | 0.8443 | 0.4449% |
| Chinese 1 | 15.64 / 1.60 | 44.83 / 43.13 | 0.3300 | 0.0837% |

Scroll medians over 36 frames per book were 8.45 / 4.45 ms for English and
5.89 / 47.28 ms for Chinese (Metal / Core Graphics). Concurrent MVG work was
present in this working tree. These figures compare backends within a run.
