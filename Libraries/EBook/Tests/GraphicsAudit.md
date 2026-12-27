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

The current strict audit fails. The page snapshots, publication models, CSS,
SwiftMathCore, GraphicsCoreHB, render coordinator and EBookMVGRenderer have zero
matches. EBookLayout still draws into contexts, processes SVG paths, paints
filters, decodes images and records PDF text with Quartz. MVG still uses Quartz
for operations including stroking, dashing and image conversion.

## iPad Pro 13-inch M5, Release

Three FixedPageQA profile runs used the same HarfBuzz page snapshot per backend
at 2064 × 2752 pixels. First draw is the median of three measurements. Warm draw
is the median of nine repeats. Times include image publication and exclude layout
and renderer construction. They do not measure display refresh or a texture-only
consumer.

| Sample page | Metal first / warm, ms | Core Graphics first / warm, ms | Mean absolute RGBA channel difference, 0–255 | Pixels with any channel difference > 32 |
| --- | ---: | ---: | ---: | ---: |
| English 2 | 7.89 / 2.03 | 10.79 / 9.31 | 0.8443 | 0.4449% |
| Chinese 1 | 11.06 / 1.94 | 20.11 / 14.61 | 0.2836 | 0.0419% |

The scroll sequence includes cache hits and strip updates. Across 36 frames per
book, median Metal / Core Graphics times were 8.89 / 8.75 ms for English and
4.03 / 17.44 ms for Chinese. The English scroll sequence did not show a Metal
speedup. The single-page image differences compare renderers without designating
either renderer as ground truth.
