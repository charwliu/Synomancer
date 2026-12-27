# EPUB geometry and rendering audit

Run the Release suite with the three local book fixtures configured as described in
the package README. Then inspect the object files and the layout dynamic library.

```sh
swift test --scratch-path .build/unified -c release
bash Tests/audit-graphics-dependencies.sh
```

The script reports unique undefined symbols per object and fails if a checked
object or the dynamic layout library still references the platform graphics
frameworks. An individual zero count does not prove that the linked product is
independent. The system renderer and its platform adapters are intentionally
outside the object list.

The strict audit still fails on EBookLayout. All other checked objects, including
MVG, SVGMVGRenderer and SVGHBText, have zero matches. EBookLayout has 158
unique undefined matches and its dynamic library links CoreGraphics. Its public
geometry and drawing interfaces, raster decoding, SVG effects, gradients and
path operations still need platform-independent implementations.

MVG uploads pixels directly and expands strokes with GraphicsCore. The optional
MVGCG product provides Quartz path import and image snapshots. SVGHBText shapes
text without the system renderer. Clients that need the ImageIO decoder for
embedded SVG images should link SVGHBRenderer. The PDF font and glyph recorder
now lives in EBookSystemRenderer. The layout engine still calls the recorder
while drawing to a platform context.

## iPad Pro 13-inch M5, Release

The following measurements are for commit 4b1935c8, before the subsequent
change to capture HB outlines and math directly in GraphicsCore.

Three FixedPageQA profile runs used the same HarfBuzz page snapshot per backend
at 2064 × 2752 pixels. First draw is the median of three measurements. Warm draw
is the median of nine repeats. Times include image publication and exclude layout
and renderer construction. They do not measure display refresh or a texture-only
consumer.

| Sample page | Metal first / warm, ms | Core Graphics first / warm, ms | Mean absolute RGBA channel difference, 0–255 | Pixels with any channel difference > 32 |
| --- | ---: | ---: | ---: | ---: |
| English 2 | 7.95 / 1.99 | 10.61 / 9.10 | 0.8443 | 0.4449% |
| Chinese 1 | 10.93 / 1.86 | 20.03 / 14.64 | 0.2836 | 0.0419% |

The scroll sequence includes cache hits and strip updates. Across 36 frames per
book, median Metal / Core Graphics times were 9.08 / 8.84 ms for English and
3.96 / 17.38 ms for Chinese. The English scroll sequence did not show a Metal
speedup. The single-page image differences compare renderers without designating
either renderer as ground truth.
