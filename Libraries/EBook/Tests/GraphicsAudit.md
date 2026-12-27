# EPUB geometry and rendering audit

Run the Release suite with the three local book fixtures configured as described in
the package README. Then inspect the object files and the layout dynamic library.

```sh
swift test --scratch-path .build/unified -c release
bash Tests/audit-graphics-dependencies.sh
```

The strict audit checks 20 Release objects including CBookRaster, EBookLayout,
GraphicsCoreHB, MVG and SVGMVGRenderer. All 20 report zero references. It also
checks undefined symbols and direct framework links in both the layout dynamic
library and the independent HBLayoutProbe executable. Both pass. This check
does not apply to the combined rendering product, which includes the system
renderer, or to Apple frameworks' own implementation dependencies.

## Rendering boundaries

- Layout geometry uses Point2D, Size2D, Rect2D and Affine2D. Curves are
  flattened at 0.01 layout units for boolean operations. The sweep splits
  at edge crossings and rejects excessive work or output complexity.
- Layout stores RGBColor and RasterPixels. CBookRaster uses stb_image 2.30
  for PNG, JPEG, GIF and BMP, applying JPEG EXIF orientation and downsampling
  in premultiplied color. It does not perform embedded ICC profile conversion.
  The Reader supplies an additional ImageIO decoder in EBookSystemRenderer
  for other formats such as WebP and TIFF.
- BookCanvas describes artwork operations. EBookSystemRenderer owns the
  platform canvas, offscreen buffers, gradient callbacks, preview drawing and
  PDF text recording. EBookMVGRenderer consumes GraphicsCore page snapshots.
  The optional MVGCG product supplies platform path import and snapshots.

## iPad Pro 13-inch M5, Release

Three FixedPageQA profile runs used the same HarfBuzz page snapshot per backend
at 2064 × 2752 pixels. First draw is the median of three measurements. Warm draw
is the median of nine repeats. Times include image publication and exclude layout
and renderer construction. They do not measure display refresh or a texture-only
consumer.

| Sample page | Metal first / warm, ms | Core Graphics first / warm, ms | Mean absolute RGBA channel difference, 0–255 | Pixels with any channel difference > 32 |
| --- | ---: | ---: | ---: | ---: |
| English 2 | 7.40 / 1.84 | 10.81 / 9.04 | 0.8443 | 0.4449% |
| Chinese 1 | 10.76 / 1.91 | 20.42 / 14.57 | 0.2836 | 0.0419% |

The scroll sequence includes cache hits and strip updates. Across 36 frames per
book, median Metal / Core Graphics times were 8.94 / 8.51 ms for English and
3.93 / 17.34 ms for Chinese. The English scroll sequence did not show a Metal
speedup. The single-page image differences compare renderers without designating
either renderer as ground truth.

| Scroll sequence | Median RGBA difference | Pixels above 32, median |
| --- | ---: | ---: |
| English | 0.6496 | 0.3467% |
| Chinese | 0.3216 | 0.0544% |

The device also passed 14 focused rendering tests. The separate layout and
PDF probes covered 9 English, 19 Chinese and 30 Where Money Is pages.
