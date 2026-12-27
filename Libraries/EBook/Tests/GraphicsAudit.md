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

## Previous iPad Pro 13-inch M5 Release baseline (before animation playback)

Three FixedPageQA profile runs used the same HarfBuzz page snapshot per backend
at 2064 × 2752 pixels. First draw is the median of three measurements. Warm draw
is the median of nine repeats. Times include image publication and exclude layout
and renderer construction. They do not measure display refresh or a texture-only
consumer. The English chapter has three images and the Chinese chapter
has none. These timings measure page rendering. Separate MVG changes
were present in the working tree during the device run, so the comparison
does not isolate codec performance.

| Sample page | Metal first / warm, ms | Core Graphics first / warm, ms | Mean absolute RGBA channel difference, 0–255 | Pixels with any channel difference > 32 |
| --- | ---: | ---: | ---: | ---: |
| English 2 | 7.58 / 1.99 | 11.43 / 9.62 | 0.8443 | 0.4449% |
| Chinese 1 | 10.80 / 1.89 | 20.59 / 14.66 | 0.2836 | 0.0419% |

The scroll sequence includes cache hits and strip updates. Across 36 frames per
book, median Metal / Core Graphics times were 8.89 / 8.93 ms for English and
3.78 / 17.41 ms for Chinese. The English medians differed by only
0.04 ms. The single-page image differences compare renderers without designating
either renderer as ground truth.

| Scroll sequence | Median RGBA difference | Pixels above 32, median |
| --- | ---: | ---: |
| English | 0.6496 | 0.3467% |
| Chinese | 0.3216 | 0.0544% |

The device also passed 15 focused rendering tests and seven independent
raster tests. The separate layout and PDF probes covered 9 English, 19 Chinese and 30 Where Money Is pages.

## EPUB animation playback

The inline-artwork EPUB test substitutes a 160 × 96 two-frame image for its
signal flag. GIF, animated WebP and APNG use identical red and blue frames
lasting 70 and 130 ms. The test checks both renderers, including a Metal
window cache lookup, a full loop and an independent poster capture. The
native canvas also checks cancellation and a GIF with one repeat.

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
at 2064 × 2752. These results are separate from the older device baseline.
The updated iPad test bundle built successfully but the device required
unlocking before Xcode could run it.

| macOS sample | Metal first / warm, ms | Core Graphics first / warm, ms | Mean absolute RGBA difference | Pixels above 32 |
| --- | ---: | ---: | ---: | ---: |
| English 2 | 12.69 / 2.03 | 12.46 / 2.66 | 0.8443 | 0.4449% |
| Chinese 1 | 15.64 / 1.60 | 44.83 / 43.13 | 0.3300 | 0.0837% |

Scroll medians over 36 frames per book were 8.45 / 4.45 ms for English and
5.89 / 47.28 ms for Chinese (Metal / Core Graphics). Concurrent MVG work was
present in this working tree. These figures compare backends within a run.
