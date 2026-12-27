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
Core Graphics. This scope excludes Apple frameworks’ internal dependencies.

## Rendering boundaries

- Layout geometry uses Point2D, Size2D, Rect2D and Affine2D. Curves are
  flattened at 0.01 layout units for boolean operations. The sweep splits
  at edge crossings and rejects excessive work or output complexity.
- Layout and SVG share GraphicsCore.RasterDecoder. CRasterCodec uses
  stb_image, libwebp and LibTIFF. Little CMS converts embedded RGB and gray
  profiles before premultiplication and downsampling. The device profile
  command also runs synthetic ICC, alpha, orientation and invalid-input
  regression cases independently of the book timings.
- BookCanvas describes artwork operations. EBookSystemRenderer owns the
  platform canvas, offscreen buffers, gradient callbacks, preview drawing and
  PDF text recording. EBookMVGRenderer consumes GraphicsCore page snapshots.
  The optional MVGCG product supplies platform path import and snapshots.

## iPad Pro 13-inch M5, Release

Three FixedPageQA profile runs used the same HarfBuzz page snapshot per backend
at 2064 × 2752 pixels. First draw is the median of three measurements. Warm draw
is the median of nine repeats. Times include image publication and exclude layout
and renderer construction. They do not measure display refresh or a texture-only
consumer. The English chapter has three images and the Chinese chapter
has none. These timings measure page rendering, not isolated codec speed.

| Sample page | Metal first / warm, ms | Core Graphics first / warm, ms | Mean absolute RGBA channel difference, 0–255 | Pixels with any channel difference > 32 |
| --- | ---: | ---: | ---: | ---: |
| English 2 | 7.49 / 1.92 | 11.01 / 8.83 | 0.8443 | 0.4449% |
| Chinese 1 | 10.62 / 1.84 | 20.74 / 14.67 | 0.2836 | 0.0419% |

The scroll sequence includes cache hits and strip updates. Across 36 frames per
book, median Metal / Core Graphics times were 9.08 / 8.56 ms for English and
4.12 / 17.67 ms for Chinese. The English scroll sequence did not show a Metal
speedup. The single-page image differences compare renderers without designating
either renderer as ground truth.

| Scroll sequence | Median RGBA difference | Pixels above 32, median |
| --- | ---: | ---: |
| English | 0.6496 | 0.3467% |
| Chinese | 0.3216 | 0.0544% |

The device also passed 15 focused rendering tests and four independent
raster tests. The separate layout and
PDF probes covered 9 English, 19 Chinese and 30 Where Money Is pages.
