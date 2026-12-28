# EPUB geometry and rendering audit

Run the Release suite with the three local book fixtures configured as described in
the package README. Then inspect the object files and the layout dynamic library.

```sh
swift test --scratch-path .build/unified -c release
bash Tests/audit-graphics-dependencies.sh
```

Layout and SVG modules must not call platform text layout or graphics APIs.
GraphicsCoreHB alone may use the listed Core Text font discovery and trait
symbols. The linked products may include Core Graphics and Core Text through
the vendored CHarfBuzz font bridge. The audit checks project objects separately,
subtracts the vendor object’s exact imported symbols from the linked products
and checks the OT-only shaper entry point. Quartz drawing targets may use Core
Graphics. External image codecs, ImageIO and ColorSync remain excluded.

## Reader integration

EPUB defaults to MVG Metal when a book has no renderer preference. An explicit
Core Graphics (Quartz) choice remains in that book’s settings. The macOS and
physical iPad checks rendered one horizontal text fixture and three pages
each of the Chinese and English samples on both backends. The checks required
nonblank output and an actual MVG result on the Metal path.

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
  MVGCG supplies the Metal bitmap bridge for exported and preview SVGs.
  Live reading pages present textures through MTKView on both platforms.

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

On 2026-12-28 the local suite passed all 126 tests with three book fixtures.
All 20 audited objects reported zero prohibited references. The linked
product checks passed.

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

## macOS · Where the Money Is · 2026-12-28

The isolated Release reader used the local EPUB (9781982185169), repacked
from its unpacked contents with the original OPF, XHTML and assets.
The package probe used the unpacked files directly. No book is committed.

### HarfBuzz pagination

Run `swift test -c release --filter testMoneyPageTurns` in Libraries/EBook
with `EBOOK_WHERE_MONEY_IS_FIXTURE` pointing at the unpacked root.
Set `EBOOK_TRACE_LINES=1` to compare UTF-16 ranges, page numbers, line
bounds and baselines. Capture stdout separately from XCTest diagnostics.
The viewport is 900 × 800 points, single column. Times exclude parsing,
image measurement, snapshot capture and drawing. The first chapter also
pays for cold font initialization. Each value is the median of three
fresh processes on the same Mac. Background compiler activity varied.

| Section | Pages | Before ms | After ms |
| --- | ---: | ---: | ---: |
| Chapter 1 | 9 | 762.04 | 518.57 |
| Chapter 3 | 14 | 468.39 | 154.74 |
| Introduction | 18 | 448.67 | 150.94 |
| Index | 30 | 357.21 | 258.40 |

All 1,755 lines matched exactly. Line breaking still shapes each candidate
at its true boundary, including ligatures, tracking and bidirectional runs.
The probe skips glyph arrays, mappings and caret generation on ordinary
text and reuses face ranking within one typesetting call. Ruby still
uses full composition to measure annotation overhang.

### Foreground AppKit window

The QA entry point hosted the reader at 940 × 690 points. It started at
spine 9, page 0 and called the arrow handler twelve times forward and six
back. A 90 ms sleep between calls tests repeats. A 360 ms sleep tests
ordinary slides. A blocking handler also delays the next call. These are
application measurements, excluding hardware key delivery and scanout.

The previous slide rendered the outgoing and destination pages into
bitmaps and waited for the animation before committing the destination.
While busy, the handler consumed subsequent commands. The new command
path moves the outgoing page over the live reader. The session applies
the relative turn immediately or queues it at a chapter boundary. A new
key can end the previous effect. Gesture previews remain separate.

| Mode | Input max ms | Distinct target updates / 18 | Final spine/page |
| --- | ---: | ---: | --- |
| Metal slide before | 266.15 | 9 | 9/3 |
| Metal slide after | 2.66 | 18 | 9/6 |
| Metal rapid before | 269.38 | 5 | 9/1 |
| Metal rapid after | 2.00 | 18 | 9/6 |
| Metal rapid with window capture after | 45.08 | 18 | 9/6 |
| Metal instant after | 0.25 | 18 | 9/6 |
| CG rapid before | 271.78 | 5 | 9/1 |
| CG rapid after | 12.98 | 18 | 9/6 |

Metal updates count target raster publications. CG updates count native
page draws. AppKit viewport capture still called the native drawing
code synchronously. Using the existing screen rasterizer for offscreen
single-page text snapshots reduced the maximum CG input time to 12.98 ms.
The native path remains available for unsupported layouts.

In rapid Metal paging the image reached the SwiftUI overlay
in 6.41 ms median and 8.39 ms maximum. Full-window mode includes window
chrome capture and reached 22.10 / 51.41 ms. Reusing the outgoing Metal
image avoids synchronous native replay. Keeping the AppKit responder
while skipping its covered bitmap reduced the median end of the AppKit
draw callback from 13.35 to 8.47 ms in the rapid test. The combined
build repeated both Metal rapid routes with 18 updates each, reaching
2.11 ms and 44.90 ms maximum input time respectively. Ordinary CG slides
also reached all 18 destinations with a 13.19 ms maximum input time.

Validation covered 36 GraphicsCoreHB tests, 129 EBook tests and the
20-module dependency audit. The standalone command regression builds
with `swiftc -O -parse-as-library Applications/Synomancer/Reader/ReaderSlidingPageTurn.swift Applications/Synomancer/Reader/ReaderPageTurnScene.swift Tests/EPUBMacTurnTests.swift -o .build/EPUBMacTurnTests`
from the repository root. Run `.build/EPUBMacTurnTests` on macOS.

## iPad Pro M5 · queued turns and streaming animated posters · 2026-12-28

Release on iPadOS 27.3 in landscape. The same isolated QA builds as the
previous run use the original English and Chinese EPUBs, full TTC fonts
and earlier SVG module names. The macOS package suite uses the isolated
49c899de checkout with cumulative EBook changes. These results exclude
concurrent PDF and unrelated MVG work in the main checkout.

### Repeated input without waiting for a page

The probe schedules eight groups 210 ms apart before sending the first
arrow command. Each group makes three calls on the main thread. The
books advance twelve pages and reverse twelve. With the previous reader
(046d2130) Metal committed only 20 of 24 English turns. It reversed at
5/3 instead of 6/0 but still ended at 3/0. A later relative command could
cancel an in-flight crossing or use the page being left as its origin.
A single navigation task now resolves pending commands in order against
the latest committed layout. An absolute jump cancels the sequence.

All six runs committed 24 commands in order. Both books matched their
individually rendered routes, including all intermediate addresses.
The six-image test alternates direction on each command. Three commands
per group produced one visible chapter change. The probe matches output
by presentation UUID, so returning to the same page requires new output.

Dispatch, page commit and final output are measured from each group's
scheduled time in ms. Pending counts dispatched commands still awaiting
commit at the end of each call. It excludes main-queue delay. Outputs
count distinct commits observed before sampling stopped. The UI may
combine intermediate pages. Metal uses drawable presentation and CG uses
UIView draw completion. Neither is physical scanout. Peak is sampled
process footprint during input and drain, which can miss short spikes.

| Input | Backend | Max dispatch | Peak pending | Crossings · median / max commit | Outputs | Last output | Peak MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| English | Metal | 99.09 | 3 | 6 · 39.93 / 170.97 | 9 | 17.26 | 427.6 |
| English | CG | 307.76 | 4 | 6 · 111.56 / 532.96 | 9 | 332.56 | 395.6 |
| Chinese | Metal | 6.17 | 2 | 2 · 8.96 / 10.66 | 8 | 26.67 | 464.5 |
| Chinese | CG | 468.98 | 8 | 2 · 306.93 / 469.03 | 7 | 634.78 | 418.6 |
| Six animations | Metal | 5.93 | 3 | 24 · 3.68 / 6.20 | 8 | 44.37 | 156.9 |
| Six animations | CG | 7.75 | 3 | 24 · 16.48 / 38.25 | 8 | 16.67 | 95.1 |

The largest English Metal commit delay was entry to 6/0. The first
reverse group reached the main thread 99 ms late. CG accumulated up to
eight pending commands in Chinese. Ordering is fixed but both paths can
still stall. This test exercises the reader's arrow entry point and
does not include hardware input delivery or gesture recognition.

### Individually rendered rapid turns

The separate 150 ms minimum dwell test waits for the target output
before proceeding. Both backends followed the same path through 13
distinct pages per book with zero missing glyph IDs. Output time starts
at invocation. Callback gaps measure display callbacks, in ms.

| Book | Backend | Same chapter median / max ms | Crossings · median / max ms | Max callback gap ms | Peak MiB | Hits / 24 |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| English | Metal | 19.20 / 23.61 | 6 · 18.44 / 22.33 | 15.91 | 409.4 | 24 |
| English | CG | 285.67 / 509.64 | 6 · 13.07 / 14.03 | 974.17 | 398.2 | — |
| Chinese | Metal | 16.59 / 20.20 | 2 · 17.92 / 18.46 | 12.99 | 426.0 | 24 |
| Chinese | CG | 246.49 / 532.29 | 2 · 98.69 / 168.06 | 913.04 | 432.0 | — |

### Six simultaneous animations

For eligible animated posters MVG now reuses a full-width scratch band
of at most 1,048,576 pixels. Each completed row must repeat the retained
boundary pixel on each side. A GPU copy places the center into the final
texture before scratch reuse. A failed check, even on the last band,
discards the partial result and renders at full width. No decoder changed.
At 2,752 × 2,064 this replaces a 21.67 MiB full-width intermediate with
about 4 MiB of scratch, excluding alignment and renderer working memory.
The retained poster is still 688 columns wide. Regression tests compare
the center and reconstructed pixels and exercise left-aligned content
and a late nonuniform footer.

Two GIFs, two animated WebPs and two APNGs each change 120 times before
motion. Normal paging uses four turns 800 ms apart, rapid uses twenty
150 ms apart, and burst includes 150 ms after the final output. Turns
count incoming display tasks. First update starts at task entry and
can include a handoff on the outgoing poster. Gap is the longest interval
between observed color changes during motion. Metal samples presented
drawable columns and CG samples the presentation layer. Times are ms.
The two memory columns below use display callbacks, unlike the input
probe above which also samples inside command dispatch.

| Mode | Backend | Turns | Publications | Cursor errors | First update median / max | Gap | Callback max | Callbacks >25 ms | Steady / motion peak MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| normal-page | Metal | 4 | 47 | 0 | 52.54 / 66.08 | 83.33 | 8.37 | 0 | 158.1 / 148.2 |
| normal-page | CG | 4 | 47 | 0 | 40.11 / 55.59 | 83.33 | 19.67 | 0 | 97.0 / 94.5 |
| normal-scroll | Metal | 0 | 47 | 0 | — | 75.00 | 8.37 | 0 | 167.4 / 94.9 |
| normal-scroll | CG | 0 | 48 | 0 | — | 77.30 | 21.48 | 0 | 114.7 / 106.2 |
| rapid-page | Metal | 20 | 45 | 0 | 39.68 / 67.53 | 83.33 | 8.37 | 0 | 158.1 / 153.8 |
| rapid-page | CG | 20 | 45 | 0 | 27.09 / 74.55 | 94.76 | 25.00 | 3 | 96.5 / 95.0 |
| burst-page | Metal | 8 | 24 | 0 | 12.27 / 13.99 | 75.00 | 8.33 | 0 | 158.4 / 146.7 |
| burst-page | CG | 8 | 24 | 0 | 53.15 / 68.06 | 83.33 | 20.37 | 0 | 96.5 / 95.1 |

Across three launches the Metal motion peaks were 153.8, 154.7 and
158.6 MiB for rapid paging. The median was 11.1 MiB below the previous
paired run's 165.8 MiB. Normal paging reached 148.2, 150.5 and 145.4 MiB
versus 145.7 MiB previously. Scrolling reached 94.9 versus 94.8 MiB.
Only rapid paging showed a consistent reduction in this sample. Metal
still used more memory than CG while paging. The four additional paging
runs had no cursor errors and their longest color gap was 75.03 ms.

### Rendering the same HarfBuzz snapshots

First / warm median draw and scroll times are in ms, excluding layout.
The samples cover three independent profiles, with nine warm page draws
and 36 viewport draws per book. All 72 scroll traces reported zero explicit
readback time. MAE is mean absolute channel error on a 0–255 scale. The
percentage counts pixels differing by more than 32 in any channel.

| Page | Metal | Core Graphics | MAE | Outliers | Scroll Metal | Scroll CG | Scroll MAE | Outliers |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| English | 7.53 / 2.01 | 11.83 / 9.32 | 0.8443 | 0.4449% | 6.71 | 8.65 | 0.6496 | 0.3467% |
| Chinese | 11.49 / 1.89 | 71.23 / 16.03 | 0.3973 | 0.1111% | 3.55 | 18.16 | 0.4320 | 0.1248% |

### Single-image screen playback

Each format ran in a fresh foreground test host with a separate key window
per backend. The shared-image SwiftUI control samples a presentation-layer
pixel at display callbacks. This measures color changes, not physical scanout.
Each pass starts with a red poster, advances through 119 frames, then loops
to the poster. The target is 70 ms per change. All times are ms.

| Format | Backend | Changes | Invalid | Period p95 / max | Callback max | Callbacks over 25 ms |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| GIF | Metal | 120 | 0 | 75.00 / 82.03 | 8.37 | 0 |
| GIF | CG | 120 | 0 | 75.00 / 81.94 | 8.37 | 0 |
| WebP | Metal | 120 | 0 | 75.00 / 81.15 | 8.37 | 0 |
| WebP | CG | 120 | 0 | 75.00 / 81.70 | 17.51 | 0 |
| APNG | Metal | 120 | 0 | 75.00 / 80.81 | 8.37 | 0 |
| APNG | CG | 120 | 0 | 75.00 / 81.72 | 17.46 | 0 |

### Decoder and renderer controls

The 1024 × 768 inputs alternate between two solid colors. The decoder
runs independently on in-memory bytes, including compositing and RGBA
output. Each format contributes 360 sequential calls and 360 paced
renderer updates over three launches. The renderer measures Metal tile
availability after the player's wait, followed by a full native render.
Checks compare center pixels at every step. The first four updates of a
separate comparison also match full Metal byte for byte. The test asserts
distinct outputs for different colors and reuse when the first recurs.

A separate 120-update pass per format creates a fresh plan every time
and verifies an actual GPU submission and the expected color for every
tile. This excludes tile reuse and omits the subsequent native draw.
Medians for alternating tiles do not predict timings for novel frames.
Times are in ms. Gaps are maxima between renderer outputs.

| Format | Decode median / p95 | Metal tile median | CG page median | Metal gap | Fresh tile median / p95 | Fresh gap |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| GIF | 7.914 / 8.337 | 0.232 | 5.196 | 70.99 | 4.206 / 4.638 | 71.39 |
| WebP | 3.061 / 3.155 | 0.553 | 7.867 | 72.06 | 5.716 / 6.205 | 71.95 |
| APNG | 4.496 / 4.571 | 0.464 | 7.011 | 72.31 | 5.211 / 6.631 | 147.53 |

In the forced fresh-tile control APNG frame 80 took 147.53 ms between
outputs. The wake deadline was missed by 1.04 ms, then returning to the
main actor took 77.38 ms. The tile draw itself took 4.38 ms. The next
output followed 25.16 ms later. A second 120-frame APNG control peaked at 72.43 ms. This spike did not occur in the
120-change screen test. The measurements do not identify what occupied
the main actor. Decoder initialization medians were 0.116 / 0.076 /
0.043 ms for GIF / WebP / APNG respectively. Maximum isolated frame
decode times were 13.336 / 3.245 / 4.663 ms.

### Validation

The macOS Release suite passed 126 tests. The strict dependency audit
reported zero violations across 20 modules. The paired iPad XCTest
matrix passed 55 executions of 39 distinct tests, including the new
poster comparisons. All 16 instrumented reader configurations passed
route or playback checks. The first CG scroll launch returned without
measurement lines and was excluded. The table uses the complete rerun.
The playback paths use GraphicsCore decoders throughout.

## iPad Pro M5 · short chapters and compact animated posters · 2026-12-28

Release, iPadOS 27.3, landscape. The comparison uses 9a4bd72c as
baseline and the same isolated reader and FixedPageQA checkouts, full
TTCs and original EPUBs. The device copies use the earlier SVG module
names. The macOS package run used the isolated 49c899de checkout with
the cumulative EBook changes. The modified reader, renderer, MVG and
test sources were checked against the isolated builds. Unrelated
working-tree PDF and MVG changes are outside these measurements.

### Rapid navigation in original books

The old reader started the next layout only upon entering the three-page
English chapter. At a 150 ms minimum dwell this left about 450 ms to
paginate and prepare the exit texture. A serial worker now looks one
chapter beyond a cached two- or three-page neighbor in single-column
prose. It runs at user-initiated priority and can finish after landing
on that neighbor. The layout cache grows from three to four entries,
protects the visible and previous chapters, and delays additional
speculation at entry when full. The Metal texture budget is unchanged.
During development, evicting the previous layout caused a 600.45 ms
immediate reverse turn. That version is excluded from the results.

Each launch issued 12 next-page commands followed by the reverse route.
The probe waits at least 150 ms and requires the previous output before
continuing. It does not queue commands over a blocked UI. The English
Metal run was repeated in three processes. Both specific exits advanced
the texture hit counter in every run. The previous 505.11 and 374.95 ms
values are from the same forward and reverse steps.

| Launch | 4/2 → 5/0 ms | 4/0 → 3/3 ms | Maximum of all turns ms | Texture hits |
| --- | ---: | ---: | ---: | ---: |
| 1 | 17.11 | 17.33 | 24.72 | 24 / 24 |
| 2 | 21.59 | 15.39 | 24.35 | 24 / 24 |
| 3 | 22.05 | 17.99 | 24.31 | 24 / 24 |

Launch 3 is the paired comparison below. All 96 paired commands followed
the same paths across backends. The 13 distinct pages in each book had
48,410 English and 14,410 Chinese glyphs and zero missing IDs. Metal
output ends at drawable presentation. CG ends at the target UIView's
draw completion. The different endpoints and small numbers of crossings
limit direct comparisons. Callback gaps are the maximum intervals between
display callbacks. Footprint sampling may miss peaks during stalls.

| Book | Backend | Same chapter median / max ms | Crossings · median / max ms | Max callback gap ms | Peak MiB | Hits / 24 |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| English | Metal | 18.75 / 24.31 | 6 · 17.54 / 22.05 | 15.02 | 412.8 | 24 |
| English | CG | 281.72 / 503.61 | 6 · 11.55 / 23.24 | 919.61 | 393.9 | — |
| Chinese | Metal | 17.17 / 21.92 | 2 · 17.68 / 18.19 | 12.66 | 436.1 | 24 |
| Chinese | CG | 242.58 / 540.01 | 2 · 95.10 / 162.61 | 629.29 | 437.3 | — |

The previous rapid Metal peaks were 433.2 MiB for English and 426.7 MiB
for Chinese. The Chinese peak increased by 9.4 MiB. These runs do not
isolate the cost of retaining an additional layout.

### Six simultaneous animations

Two GIFs, two WebPs and two APNGs reuse their cursors across chapters.
After the original GPU render the worker compares horizontally adjacent
BGRA bytes in the completed shared buffer. A margin is eligible only if
every row repeats its own boundary pixel and no animation or guard pixel
can touch it. Color and alpha can differ between rows or between sides.
One GPU blit keeps the center and the two boundary columns. Static layers
expand these columns with nearest filtering. No CPU pixel buffer or
system decoder is introduced. Pages with nonuniform margins or unsupported
storage keep the full poster. The original and cropped buffers briefly
coexist. The copies counter measures refreshes against the original leaf,
excluding initial poster preparation and compositor-internal copies.

All centered posters retained 688 of 2,752 columns, omitting 1,032 per
side. Height was 2,064 pixels for paging and 2,998 for scrolling. The
storage check includes both shared base textures and animation patches.
The separate six-image test compares reconstruction to the full Metal
image byte for byte and checks that left-aligned artwork stays uncropped.

The first 8.4 s of every launch showed 120 changes on each flag. Normal
paging uses four turns with 800 ms dwell. Rapid paging uses 20 turns
with 150 ms sleeps. First update starts at the incoming draw task and
includes handoffs on the prior poster. The gap measures the longest time
between color changes during motion. Metal samples presented drawable
columns. CG samples the presentation layer. Neither measures physical
scanout. Times are ms and peak memory is sampled process footprint.

| Mode | Backend | Turns | Publications | Cursor errors | First update median / max | Gap | Callback max | Callbacks >25 ms | Steady / motion peak MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| normal-page | Metal | 4 | 47 | 0 | 63.69 / 66.03 | 75.00 | 8.37 | 0 | 157.6 / 145.7 |
| normal-page | CG | 4 | 47 | 0 | 17.88 / 66.97 | 100.00 | 25.00 | 1 | 97.0 / 94.2 |
| normal-scroll | Metal | 0 | 48 | 0 | — | 75.00 | 8.37 | 0 | 167.0 / 94.8 |
| normal-scroll | CG | 0 | 47 | 0 | — | 77.47 | 25.00 | 1 | 114.0 / 106.2 |
| rapid-page | Metal | 20 | 46 | 0 | 34.42 / 66.76 | 75.00 | 17.48 | 0 | 157.5 / 165.8 |
| rapid-page | CG | 20 | 47 | 0 | 35.31 / 67.97 | 92.22 | 25.00 | 5 | 97.0 / 95.2 |

Compared with the preceding paired run, Metal motion peaks fell from
182.1 to 145.7 MiB in normal paging, 185.8 to 165.8 MiB in rapid
paging, and 118.1 to 94.8 MiB during scrolling. In another launch of
the final code rapid paging reached 165.9 MiB and scrolling 95.1 MiB
in a separate process. The 167.0 MiB steady peak before scrolling
still exceeds the CG steady value. Each table row is one launch,
not an upper bound. No unreadable samples or cursor errors occurred.

### Rendering the same HarfBuzz snapshots

First / warm median draw and scroll times are in ms, excluding layout.
The samples cover three independent profiles, with nine warm page draws
and 36 viewport draws per book. All 72 scroll traces reported zero explicit
readback time. MAE is mean absolute channel error on a 0–255 scale. The
percentage counts pixels differing by more than 32 in any channel.

| Page | Metal | Core Graphics | MAE | Outliers | Scroll Metal | Scroll CG | Scroll MAE | Outliers |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| English | 7.50 / 2.06 | 11.99 / 9.25 | 0.8443 | 0.4449% | 6.92 | 8.53 | 0.6496 | 0.3467% |
| Chinese | 11.57 / 1.90 | 47.97 / 16.09 | 0.3973 | 0.1111% | 3.87 | 17.97 | 0.4320 | 0.1248% |

### Single-image screen playback

Each format ran in a fresh foreground test host with a separate key window
per backend. The shared-image SwiftUI control samples a presentation-layer
pixel at display callbacks. This measures color changes, not physical scanout.
Each pass starts with a red poster, advances through 119 frames, then loops
to the poster. The target is 70 ms per change. All times are ms.

| Format | Backend | Changes | Invalid | Period p95 / max | Callback max | Callbacks over 25 ms |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| GIF | Metal | 120 | 0 | 75.00 / 83.03 | 8.37 | 0 |
| GIF | CG | 120 | 0 | 75.00 / 81.57 | 8.37 | 0 |
| WebP | Metal | 120 | 0 | 75.00 / 80.70 | 8.37 | 0 |
| WebP | CG | 120 | 0 | 75.00 / 88.71 | 17.87 | 0 |
| APNG | Metal | 120 | 0 | 75.00 / 80.73 | 8.37 | 0 |
| APNG | CG | 120 | 0 | 75.00 / 81.78 | 17.10 | 0 |

### Decoder and renderer controls

The 1024 × 768 inputs alternate between two solid colors. The decoder
runs independently on in-memory bytes, including compositing and RGBA
output. Each format contributes 360 sequential calls and 360 paced
renderer updates over three launches. The renderer measures Metal tile
availability after the player's wait, followed by a full native render.
Checks compare center pixels at every step. The first four updates of a
separate comparison also match full Metal byte for byte. The test asserts
distinct outputs for different colors and reuse when the first recurs.

A separate 120-update pass per format creates a fresh plan every time
and verifies an actual GPU submission and the expected color for every
tile. This excludes tile reuse and omits the subsequent native draw.
Medians for alternating tiles do not predict timings for novel frames.
Times are in ms. Gaps are maxima between renderer outputs.

| Format | Decode median / p95 | Metal tile median | CG page median | Metal gap | Fresh tile median / p95 | Fresh gap |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| GIF | 7.933 / 8.326 | 0.227 | 5.226 | 71.47 | 3.486 / 4.185 | 72.35 |
| WebP | 3.069 / 3.181 | 0.528 | 7.917 | 72.63 | 5.618 / 6.194 | 72.02 |
| APNG | 4.524 / 4.690 | 0.472 | 7.066 | 71.22 | 5.192 / 6.260 | 72.12 |

The three paced passes per format reported no missed updates. The
separate single-image screen checks recorded all 720 changes across
both renderers. The screen control uses a shared image representation.
The six-image reader runs above exercise the actual drawable path.
All 55 iPad XCTest executions (39 distinct tests) passed without skips.
The reader launches are separate. The macOS Release suite passed 126
tests with the original book fixtures. The strict dependency audit
reported zero prohibited references across all 20 objects and passed
the linked-product checks.

## iPad Pro M5 · shared static bands and rapid chapter turns · 2026-12-28

Release, iPadOS 27.3, landscape. These are the isolated QA builds used
for d6224be1, updated with the reader and probe changes. They use the
same complete TTCs, original EPUBs and earlier SVG module names. The
macOS package checks used the same isolated 49c899de tree with cumulative
EBook changes. Unrelated PDF and MVG edits are outside these measurements.

### Six simultaneous animations

Two GIF, two animated WebP and two APNG resources repeat across two
chapters. Both sides of a narrow animated region now display crops of
one CGImage wrapping the completed Metal buffer. The image provider
retains the immutable tile, including its row padding. No new pixel
buffer, explicit GPU readback or system image decoder is needed for
these crops. The moving strip still composites base and patches on
Metal. Nonshared textures keep the previous drawable path. The probe
cannot count internal compositor copies.

The standard sequence alternates chapters four times at 800 ms dwell.
Rapid mode alternates 20 times with a 150 ms sleep after each command.
The scroll run moves the stack out and back. First update measures
task start to first animation publication, including any handoff on
the old poster. It excludes earlier chapter loading. The color gap
measures the longest interval between changes during motion via a
presented drawable column on Metal or the presentation layer on CG.
Callback gaps are from CADisplayLink. Neither probe measures physical
panel scanout. Values are milliseconds except for sampled footprint.

| Mode | Backend | Turns | Updates | Cursor errors | First update median / max | Color gap | Callback max | Callbacks >25 ms | Steady / motion peak MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| normal-page | Metal | 4 | 47 | 0 | 62.44 / 67.58 | 83.33 | 8.37 | 0 | 174.2 / 182.1 |
| normal-page | CG | 4 | 47 | 0 | 48.43 / 64.61 | 83.33 | 25.00 | 0 | 97.1 / 94.4 |
| normal-scroll | Metal | 0 | 47 | 0 | — | 75.00 | 8.37 | 0 | 189.7 / 118.1 |
| normal-scroll | CG | 0 | 47 | 0 | — | 77.47 | 21.11 | 0 | 114.3 / 106.2 |
| rapid-page | Metal | 20 | 44 | 0 | 38.36 / 65.95 | 83.33 | 17.89 | 0 | 173.7 / 185.8 |
| rapid-page | CG | 20 | 46 | 0 | 29.52 / 76.31 | 94.51 | 25.00 | 2 | 97.1 / 94.8 |

Each of the six runs recorded 120 color changes on every flag during
the 8.4 s steady window. There were no unreadable samples in motion. Each publication
checked all six cumulative cursor positions, including the loop boundary.
The centered fixture required one initial Metal view submission in page
mode and two while scrolling, previously three and six. These counts
measure view submissions, not the size of the system drawable pool.
The previous normal motion maxima were 222.8 MiB for Metal turns and
177.0 MiB for scrolling. This run samples one launch per row. The
previous maxima included multiple launches. The observed reductions
were 18.3% and 33.3% during motion. The 189.7 MiB steady peak before
scrolling is higher than the 118.1 MiB sampled during movement.
The moving Metal strip still uses more memory than the CG reader.

### Original books

Each row covers 12 forward commands and the exact reverse path.
All 192 commands followed matching paths across backends. The 13 distinct pages contained
48,410 English or 14,410 Chinese glyphs, with no missing glyph IDs.
Output is measured from command to drawable presentation on Metal
and target UIView draw completion on CG. The endpoints differ.
Normal and rapid waits are at least 800 and 150 ms respectively.
The probe waits for output before issuing another command, so rapid
mode exercises short dwell without queuing input over a stalled page.
Callback sampling can miss transient memory peaks during a stall.

| Book | Pace | Backend | Same chapter median / max ms | Crossings · median / max ms | Max callback gap ms | Peak MiB | Texture hits / 24 |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |
| English | rapid | Metal | 17.75 / 24.14 | 6 · 17.19 / 505.11 | 201.26 | 433.2 | 22 |
| English | rapid | CG | 283.45 / 496.21 | 6 · 21.29 / 224.06 | 1196.64 | 392.5 | — |
| English | normal | Metal | 17.17 / 26.50 | 6 · 18.98 / 23.48 | 16.47 | 378.0 | 24 |
| English | normal | CG | 282.73 / 507.74 | 6 · 13.46 / 17.19 | 700.04 | 386.5 | — |
| Chinese | rapid | Metal | 16.61 / 21.28 | 2 · 16.57 / 16.58 | 13.07 | 426.7 | 24 |
| Chinese | rapid | CG | 223.79 / 521.57 | 2 · 86.97 / 160.45 | 890.32 | 423.8 | — |
| Chinese | normal | Metal | 16.74 / 21.56 | 2 · 18.47 / 19.82 | 14.37 | 412.2 | 24 |
| Chinese | normal | CG | 245.30 / 542.93 | 2 · 91.54 / 164.65 | 381.66 | 418.9 | — |

With the old two-page trigger in the initial rapid run, Metal crossed
chapters in 295.80 / 699.95 ms for English and 302.05 / 588.86 ms for
Chinese (median / max). The reader now starts the single speculative
pagination job within eight pages of the edge, in the navigation
direction, keeping the three-layout and texture budgets unchanged.
Two rapid turns leaving the short English chapter at spine index 4
still missed the texture cache. Forward 4/2 to 5/0 took 505.11 ms and reverse
4/0 to 3/3 took 374.95 ms. Both counts and peaks are sensitive to
chapter length, access order and available preparation time.

### Rendering the same HarfBuzz snapshots

First / warm median draw and scroll times are in ms, excluding layout.
The samples cover three independent profiles, with nine warm page draws
and 36 viewport draws per book. All 72 scroll traces reported zero explicit
readback time. MAE is mean absolute channel error on a 0–255 scale. The
percentage counts pixels differing by more than 32 in any channel.

| Page | Metal | Core Graphics | MAE | Outliers | Scroll Metal | Scroll CG | Scroll MAE | Outliers |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| English | 7.48 / 2.05 | 11.05 / 9.19 | 0.8443 | 0.4449% | 6.76 | 8.40 | 0.6496 | 0.3467% |
| Chinese | 11.39 / 1.82 | 45.94 / 15.98 | 0.3973 | 0.1111% | 3.89 | 17.89 | 0.4320 | 0.1248% |

### Single-image screen playback

Each format ran in a fresh foreground test host with a separate key window
per backend. The shared-image SwiftUI control samples a presentation-layer
pixel at display callbacks. This measures color changes, not physical scanout.
Each pass starts with a red poster, advances through 119 frames, then loops
to the poster. The target is 70 ms per change. All times are ms.

| Format | Backend | Changes | Invalid | Period p95 / max | Callback max | Callbacks over 25 ms |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| GIF | Metal | 120 | 0 | 75.00 / 81.01 | 8.37 | 0 |
| GIF | CG | 120 | 0 | 75.00 / 82.05 | 8.33 | 0 |
| WebP | Metal | 120 | 0 | 75.00 / 80.93 | 12.48 | 0 |
| WebP | CG | 120 | 0 | 75.00 / 81.32 | 18.23 | 0 |
| APNG | Metal | 120 | 0 | 75.00 / 83.54 | 8.37 | 0 |
| APNG | CG | 120 | 0 | 75.00 / 82.41 | 17.07 | 0 |

### Decoder and renderer controls

The 1024 × 768 inputs alternate between two solid colors. The decoder
runs independently on in-memory bytes, including compositing and RGBA
output. Each format contributes 360 sequential calls and 360 paced
renderer updates over three launches. The renderer measures Metal tile
availability after the player's wait, followed by a full native render.
Checks compare center pixels at every step. The first four updates of a
separate comparison also match full Metal byte for byte. The test asserts
distinct outputs for different colors and reuse when the first recurs.

A separate 120-update pass per format creates a fresh plan every time
and verifies an actual GPU submission and the expected color for every
tile. This excludes tile reuse and omits the subsequent native draw.
Medians for alternating tiles do not predict timings for novel frames.
Times are in ms. Gaps are maxima between renderer outputs.

| Format | Decode median / p95 | Metal tile median | CG page median | Metal gap | Fresh tile median / p95 | Fresh gap |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| GIF | 7.909 / 8.436 | 0.233 | 5.270 | 70.97 | 3.582 / 4.754 | 72.47 |
| WebP | 3.080 / 3.213 | 0.550 | 7.815 | 71.27 | 5.758 / 6.440 | 72.21 |
| APNG | 4.510 / 4.590 | 0.488 | 6.878 | 71.43 | 5.711 / 6.553 | 71.65 |

The three paced passes per format reported no missed updates. The
separate single-image screen checks recorded all 720 changes across
both renderers. The screen control uses a shared image representation.
The six-image reader runs above exercise the actual drawable path.
All 55 iPad XCTest executions (39 distinct tests) passed without skips.
The reader launches are separate. The macOS Release suite passed 126
tests with the original book fixtures. The strict dependency audit
reported zero prohibited references across all 20 objects and passed
the linked-product checks.

## iPad Pro M5 · cross-chapter texture prefetch and WebP timing · 2026-12-28

Release, iPadOS 27.3, landscape. The baseline is c2d9c9fe. The isolated
reader and FixedPageQA checkouts used the same books, complete TTCs,
older SVG module names and signing setup as the baseline. The macOS
check used the prior isolated 49c899de checkout with the cumulative EBook
changes so unrelated local font and PDF work did not enter the measurement.
The Release suite passed all 126 tests with the three book fixtures.
The strict audit found zero prohibited references across 20 objects and
passed the linked-product checks. No system image decoding was introduced.

### Original books

The previous GPU prefetch stopped at the last leaf of each layout.
The single-column paginated reader can now wait for its already requested
neighbor layout and speculatively render the first or last leaf in the
direction of travel. A new presentation or generation invalidates the
request. This reuses the existing Metal page cache and its storage limit.
The probe player keeps animated artwork out of the static cache. Fixed
layouts and opening or continuation spreads do not take this shortcut.

The [original navigation procedure](#full-reader-on-original-books)
issued 96 arrow commands, half in reverse. Both renderers followed the
same paths. The 13 distinct pages per book had no zero glyph IDs.
Address measures the first display callback observing a change.
Output ends at Metal presentation or the native view's draw completion.
These boundaries differ. The two output columns show counts and median /
maximum ms. The gap column measures the largest callback interval in ms.
Footprint samples include the reader and probe, and may miss spikes
during a main-thread stall.

| Book | Backend | Glyphs | Address | Same chapter | Across chapters | Gap | Start / peak MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| English | Metal | 48,410 | 7.90 / 14.01 | 18 · 18.23 / 30.47 | 6 · 17.71 / 24.64 | 17.84 | 242.7 / 348.2 |
| English | CG | 48,410 | 125.01 / 483.24 | 18 · 290.74 / 507.33 | 6 · 68.63 / 172.86 | 600.09 | 88.7 / 380.9 |
| Chinese | Metal | 14,410 | 6.07 / 9.34 | 22 · 17.48 / 22.45 | 2 · 15.50 / 17.38 | 12.34 | 282.5 / 407.2 |
| Chinese | CG | 14,410 | 179.83 / 371.52 | 22 · 229.37 / 533.00 | 2 · 186.80 / 210.84 | 373.47 | 115.5 / 418.2 |

All 48 Metal commands hit cached textures, including the eight chapter
boundaries. English and Chinese Metal cross-chapter medians were previously
203.12 and 143.53 ms. Peaks were 383.8 and 413.6 MiB. Only two Chinese
turns crossed chapters. The 800 ms dwell gives speculation time to finish.
Fast turns, cold jumps and interactive curls may behave differently.
The native cross-chapter medians rose from 18.87 and 180.52 ms. The
native curl still exhibits long callback gaps within chapters.

### WebP scheduling

The prior WebP controls observed intervals of 208.80 and 213.23 ms.
The latter included 3.06 ms of tile drawing and was followed by a
19.19 ms interval. The logs lacked wake timestamps. They demonstrate
catch-up after the long interval but cannot distinguish a late timer,
executor contention, a foreground interruption or a long player advance.

The previous player computed the next deadline before waiting. If the
wait itself consumed another frame period, the next tick was already
overdue. The player now checks at cursor commit, preserving phase for
short overruns and scheduling a full delay after an exhausted interval.
The regression exercises 0, 5, 69, 70 and 144 ms of lateness for a 70 ms
delay. The change prevents a catch-up burst after a late wait. It cannot
force an OS-suspended task to run. The QA host now keeps the display awake
during renderer controls as well as screen probes. This is a test setting.

### Rendering the same HarfBuzz snapshots

First / warm median draw and scroll times are in ms, excluding layout.
The samples cover three independent profiles, with nine warm page draws
and 36 viewport draws per book. All 72 scroll traces reported zero explicit
readback time. MAE is mean absolute channel error on a 0–255 scale. The
percentage counts pixels differing by more than 32 in any channel.

| Page | Metal | Core Graphics | MAE | Outliers | Scroll Metal | Scroll CG | Scroll MAE | Outliers |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| English | 7.40 / 1.91 | 10.99 / 9.24 | 0.8443 | 0.4449% | 6.89 | 8.62 | 0.6496 | 0.3467% |
| Chinese | 11.41 / 1.86 | 46.67 / 15.95 | 0.3973 | 0.1111% | 4.02 | 18.11 | 0.4320 | 0.1248% |

### Single-image screen playback

Each format ran in a fresh foreground test host with a separate key window
per backend. The shared-image SwiftUI control samples a presentation-layer
pixel at display callbacks. This measures color changes, not physical scanout.
Each pass starts with a red poster, advances through 119 frames, then loops
to the poster. The target is 70 ms per change. All times are ms.

| Format | Backend | Changes | Invalid | Period p95 / max | Callback max | Callbacks over 25 ms |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| GIF | Metal | 120 | 0 | 75.00 / 82.36 | 8.37 | 0 |
| GIF | CG | 120 | 0 | 75.00 / 81.58 | 8.37 | 0 |
| WebP | Metal | 120 | 0 | 75.00 / 80.18 | 8.37 | 0 |
| WebP | CG | 120 | 0 | 75.00 / 82.42 | 17.42 | 0 |
| APNG | Metal | 120 | 0 | 75.00 / 80.66 | 8.37 | 0 |
| APNG | CG | 120 | 0 | 75.00 / 81.39 | 18.27 | 0 |

### Decoder and renderer controls

The 1024 × 768 inputs alternate between two solid colors. The decoder
runs independently on in-memory bytes, including compositing and RGBA
output. Each format contributes 360 sequential calls and 360 paced
renderer updates over three launches. The renderer measures Metal tile
availability after the player's wait, followed by a full native render.
Checks compare center pixels at every step. The first four updates of a
separate comparison also match full Metal byte for byte. The test asserts
distinct outputs for different colors and reuse when the first recurs.

A separate 120-update pass per format creates a fresh plan every time
and verifies an actual GPU submission and the expected color for every
tile. This excludes tile reuse and omits the subsequent native draw.
Medians for alternating tiles do not predict timings for novel frames.
Times are in ms. Gaps are maxima between renderer outputs.

| Format | Decode median / p95 | Metal tile median | CG page median | Metal gap | Fresh tile median / p95 | Fresh gap |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| GIF | 7.923 / 8.490 | 0.225 | 5.125 | 71.06 | 3.542 / 4.022 | 73.02 |
| WebP | 3.067 / 3.172 | 0.562 | 7.905 | 71.81 | 5.877 / 6.466 | 71.92 |
| APNG | 4.533 / 4.674 | 0.505 | 7.133 | 71.46 | 5.593 / 6.532 | 72.28 |

### Timing breakdown

Each format ran three paced comparisons and three forced-redraw controls.
The latter two extra launches repeat the first fresh-tile control above.
The tables below use all three launches per condition. Each row covers
360 updates. Times are maxima in ms and may come from different frames.
Dispatch includes entering the worker. Preparation includes selecting due
tracks, advancing the decoder and processing pixels. The wait covers the
timer through resumption. Lateness measures resumption relative to the
authored deadline. Actor time covers commit and return to the UI actor.
Independent sequential decode above excludes scheduling and drawing.

| Format | Mode | Dispatch | Preparation | Wait | Lateness | Actor | Tile draw | Output gap | Gaps ≥140 ms |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| GIF | live | 0.03 | 16.42 | 64.28 | 1.24 | 0.68 | 3.01 | 71.06 | 0 |
| GIF | fresh | 0.09 | 18.36 | 66.58 | 1.16 | 0.24 | 6.73 | 73.11 | 0 |
| WebP | live | 0.11 | 15.26 | 61.17 | 1.26 | 1.65 | 2.82 | 71.81 | 0 |
| WebP | fresh | 0.11 | 21.00 | 64.73 | 1.39 | 0.41 | 7.03 | 72.22 | 0 |
| APNG | live | 0.27 | 16.27 | 62.69 | 1.25 | 1.47 | 2.84 | 71.46 | 0 |
| APNG | fresh | 0.29 | 23.54 | 64.77 | 1.62 | 0.42 | 7.08 | 72.29 | 0 |

Across the six WebP renderer runs the two prior long intervals did not
recur. Fresh frame 90 took 70.07, 69.21 and 70.44 ms between outputs.
The longest observed WebP interval was 72.22 ms. The measured wake and
actor delays were small in these runs. This does not establish the cause
of the earlier stalls or guarantee uninterrupted playback during suspension.
All 57 XCTest executions across 39 distinct tests passed without skips,
including two extra fresh-renderer runs. The screen probe observed all
720 changes. The ten reader launches below are separate from XCTest.

### Six simultaneous images in the reader

Two GIFs, two animated WebPs and two APNGs share a 70 ms cadence.
The [reader procedure](#six-animations-in-the-ipad-reader) covers two
launches per mode and backend, in reversed order for the second pass.
Changes are the range per image. Gap is the longest observed color
interval. Callback p95 and max use the worse launch. Times are ms.
Unknown counts unreadable samples. Peak is sampled process footprint.

| Mode / backend | Phase | Changes | Gap | Callback p95 / max | Over 25 | Unknown / callbacks | Peak MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| scroll / Metal | steady | 120 | 75.03 | 8.33 / 8.37 | 0 | 0 / 2021 | 250.0–250.3 |
| scroll / Metal | motion | 48 | 75.00 | 8.33 / 8.37 | 0 | 0 / 804 | 175.5–177.0 |
| scroll / Metal | settled | 20 | 75.03 | 8.33 / 8.37 | 0 | 0 / 340 | 173.5–174.0 |
| scroll / CG | steady | 120 | 75.97 | 16.09 / 17.07 | 0 | 0 / 1778 | 114.1–114.2 |
| scroll / CG | motion | 48 | 77.61 | 18.55 / 21.50 | 0 | 0 / 681 | 106.5–114.1 |
| scroll / CG | settled | 20 | 75.27 | 16.16 / 16.47 | 0 | 0 / 300 | 105.9–113.7 |
| page / Metal | steady | 120 | 75.03 | 8.33 / 8.37 | 0 | 0 / 2020 | 215.2–215.4 |
| page / Metal | motion | 47–48 | 83.33 | 8.33 / 8.37 | 0 | 0 / 795 | 219.2–222.8 |
| page / Metal | settled | 20 | 75.00 | 8.33 / 8.37 | 0 | 0 / 338 | 219.7–219.8 |
| page / CG | steady | 120 | 83.33 | 8.33 / 16.67 | 0 | 0 / 1962 | 96.7–97.1 |
| page / CG | motion | 47–48 | 83.33 | 15.75 / 17.45 | 0 | 0 / 761 | 94.1–94.9 |
| page / CG | settled | 20 | 75.00 | 8.33 / 16.67 | 0 | 0 / 326 | 93.9–94.7 |

Metal (4 launches, 16 turns) reached 219.1–222.8 MiB, with a maximum color gap of 83.33 ms. All 190 publications passed the six-cursor continuity check.

Core Graphics (2 launches, 8 turns) reached 94.1–94.9 MiB, with a maximum color gap of 83.33 ms. All 95 publications passed the six-cursor continuity check.

The four Metal launches include two extra repetitions outside the paired
table. Reference maxima were 222.6 MiB and 83.33 ms for Metal and
94.7 MiB and 92.34 ms for native. These are short runs on repeated
artwork and cannot establish a worst case for arbitrary animations.

## iPad Pro M5 · chapter turns and repeated animation tiles · 2026-12-28

Release, iPadOS 27.3, landscape. The reference below is bc435b61. The
isolated device checkout used the same reader, font collections, probes,
books and older SVG module names as that report, with this round's
reader and EBook changes. The current worktree also contained unrelated
CHarfBuzz header changes. Its macOS build failed to emit the CHarfBuzz
module. The independent macOS run uses 49c899de plus the EBook changes.

### Original-book navigation

Paginated reflow now starts one neighboring layout within two leaves
of an edge, in the direction of travel. It uses the chapter loader and
transfers the completed layout from a worker to the session. A turn
can await work already in progress. Installation checks the current
layout identity and configuration. The three-layout limit includes
speculation. Fixed layouts and single-page sources skip this prefetch.
Core Graphics also uses the live sweep at prose chapter boundaries,
avoiding two snapshot draws. Ordinary native turns retain the curl.
These are combined changes, so this comparison cannot assign the
improvement to prefetch alone.

The same 12 forward and 12 reverse arrow commands per book and backend
reached all 96 targets with matching paths. No missing glyphs occurred
on the 13 distinct pages checked per run. Timing and probe definitions
are in [the original-book procedure](#full-reader-on-original-books).
Address is the first display-link observation. Output measures a Metal
presentation or native draw completion, depending on the backend.
Compare each backend against its own baseline. Columns show median /
maximum ms, with turn counts before output times. Footprint is sampled
at launch of the sequence and at the peak during navigation.

| Book | Backend | Glyphs | Address | Same chapter | Across chapters | Callback gap | Start / peak MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| English | Metal | 48,410 | 7.68 / 14.64 | 18 · 17.72 / 272.96 | 6 · 203.12 / 266.49 | 241.38 | 242.5 / 383.8 |
| English | CG | 48,410 | 235.18 / 487.03 | 18 · 287.17 / 510.37 | 6 · 18.87 / 222.92 | 491.73 | 87.9 / 380.9 |
| Chinese | Metal | 14,410 | 5.88 / 9.10 | 22 · 18.64 / 198.46 | 2 · 143.53 / 220.32 | 189.45 | 282.1 / 413.6 |
| Chinese | CG | 14,410 | 180.53 / 375.68 | 22 · 257.04 / 544.41 | 2 · 180.52 / 195.14 | 376.16 | 117.9 / 414.3 |

Cross-chapter medians in the previous runs were 530.02 and 667.00 ms
for English and 504.23 and 699.28 ms for Chinese (Metal, then native).
Only two Chinese transitions per backend crossed a chapter boundary.
The previous English peaks were 384.0 and 401.3 MiB. Chinese peaks were
404.8 and 412.4 MiB. Long callback gaps remain, particularly during the
native within-chapter curl. This exercise excludes the outer interactive
curl controller. The 800 ms dwell gives the worker time to paginate.
Rapid input can still reach an unprepared chapter.

One English Metal run stopped logging after turn 16. Bringing the QA
app forward resumed logging with no valid output for turn 17. That
interrupted attempt was excluded and repeated from the start.

### Animation changes and test coverage

The previous combined screen test recorded 238.34 and 216.67 ms APNG
periods, with 188.34 and 204.68 ms gaps between display callbacks.
Those gaps left no opportunity for the probe to observe intermediate
states. They do not identify a decoder fault. The prior GIF control
recorded 152.83 ms inside a Metal tile draw and a 220.81 ms period.

The Metal plan now snapshots dirty keys and composited RGBA inputs under
one lock. A region can reuse either of its last two rendered tiles only
when all of its animated inputs match in dimensions, stride and bytes.
Geometry, overlays and clips are fixed for the life of that plan. The
decoder still advances on every frame and handles disposal, transparency
and the loop boundary. Nonmatching inputs still render through MVG.
The budget for retained source pixels and Metal allocations is 16 MiB
per plan divided evenly across regions and both entries. This is not a
cap on total process memory. The first 8 MiB trial could not accommodate
two full-resolution source and output pairs and failed the reuse assertion.
An extra reader launch also stopped reporting before steady playback
ended and was terminated. All data in this section use the final budget.

The isolated macOS Release suite passed 126 tests with the book fixtures.
All 20 audited objects reported zero prohibited references and the linked
product checks passed. HarfBuzz layout and the bundled GraphicsCore
decoders remain in use. No system image decoder was added.

### Rendering the same HarfBuzz snapshots

First / warm median draw and scroll times are in ms, excluding layout.
The samples cover three independent profiles, with nine warm page draws
and 36 viewport draws per book. All 72 scroll traces reported zero explicit
readback time. MAE is mean absolute channel error on a 0–255 scale. The
percentage counts pixels differing by more than 32 in any channel.

| Page | Metal | Core Graphics | MAE | Outliers | Scroll Metal | Scroll CG | Scroll MAE | Outliers |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| English | 7.58 / 1.88 | 10.95 / 9.31 | 0.8443 | 0.4449% | 6.84 | 8.63 | 0.6496 | 0.3467% |
| Chinese | 11.47 / 1.78 | 47.11 / 16.07 | 0.3973 | 0.1111% | 3.70 | 17.92 | 0.4320 | 0.1248% |

### Single-image screen playback

Each format ran in a fresh foreground test host with a separate key window
per backend. The shared-image SwiftUI control samples a presentation-layer
pixel at display callbacks. This measures color changes, not physical scanout.
Each pass starts with a red poster, advances through 119 frames, then loops
to the poster. The target is 70 ms per change. All times are ms.

| Format | Backend | Changes | Invalid | Period p95 / max | Callback max | Callbacks over 25 ms |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| GIF | Metal | 120 | 0 | 75.00 / 81.07 | 8.37 | 0 |
| GIF | CG | 120 | 0 | 75.00 / 82.41 | 12.49 | 0 |
| WebP | Metal | 120 | 0 | 75.00 / 82.10 | 10.54 | 0 |
| WebP | CG | 120 | 0 | 75.00 / 82.14 | 17.42 | 0 |
| APNG | Metal | 120 | 0 | 75.00 / 82.89 | 12.42 | 0 |
| APNG | CG | 120 | 0 | 75.00 / 82.27 | 17.44 | 0 |

### Decoder and renderer controls

The 1024 × 768 inputs alternate between two solid colors. The decoder
runs independently on in-memory bytes, including compositing and RGBA
output. Each format contributes 360 sequential calls and 360 paced
renderer updates over three launches. The renderer measures Metal tile
availability after the player's wait, followed by a full native render.
Checks compare center pixels at every step. The first four updates of a
separate comparison also match full Metal byte for byte. The test asserts
distinct outputs for different colors and reuse when the first recurs.

A separate 120-update pass per format creates a fresh plan every time
and verifies an actual GPU submission and the expected color for every
tile. This excludes tile reuse and omits the subsequent native draw.
Medians for alternating tiles do not predict timings for novel frames.
Times are in ms. Gaps are maxima between renderer outputs.

| Format | Decode median / p95 | Metal tile median | CG page median | Metal gap | Fresh tile median / p95 | Fresh gap |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| GIF | 7.894 / 8.384 | 0.183 | 5.020 | 71.20 | 3.477 / 4.010 | 72.27 |
| WebP | 3.089 / 3.171 | 0.459 | 6.751 | 208.80 | 5.590 / 6.479 | 213.23 |
| APNG | 4.521 / 4.605 | 0.473 | 7.108 | 75.25 | 3.631 / 4.473 | 76.24 |

All 55 iPad XCTest executions across 39 distinct tests passed. The screen
probe observed 720/720 color transitions. Neither the 220.81 ms GIF
renderer interval nor the earlier long APNG screen gaps recurred in
these runs. The alternating GIF tile draw peaked at 2.91 ms and the
fresh GIF tile draw at 5.89 ms. The previous screen tests had already
passed in isolated hosts. The new readings cannot establish that all
foreground stalls have been fixed.

WebP had one interval above 140 ms in the three paced runs (208.80 ms)
and one in the fresh control (213.23 ms at frame 90). Draws in the
affected paced run took at most 2.75 ms. The fresh frame took 3.06 ms.
The residual time includes waiting, scheduling, test work between frames
and advancing the player. Independent decode times cannot identify its
cause. The long gaps were absent from the WebP screen probe.

### Six simultaneous images in the reader

Two GIFs, two animated WebPs and two APNGs share a 70 ms cadence.
The [reader procedure](#six-animations-in-the-ipad-reader) covers two
launches per mode and backend, in reversed order for the second pass.
Changes are the range per image. Gap is the longest observed color
interval. Callback p95 and max use the worse launch. Times are ms.
Unknown counts unreadable samples. Peak is sampled process footprint.

| Mode / backend | Phase | Changes | Gap | Callback p95 / max | Over 25 | Unknown / callbacks | Peak MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| scroll / Metal | steady | 120 | 75.03 | 8.33 / 8.37 | 0 | 0 / 2017 | 248.1–249.2 |
| scroll / Metal | motion | 48 | 75.00 | 8.33 / 8.37 | 0 | 0 / 799 | 175.8–176.5 |
| scroll / Metal | settled | 20 | 75.00 | 8.33 / 8.37 | 0 | 0 / 341 | 174.3–175.0 |
| scroll / CG | steady | 120 | 76.09 | 16.15 / 17.33 | 0 | 0 / 1778 | 114.3 |
| scroll / CG | motion | 48 | 77.85 | 18.50 / 21.60 | 0 | 0 / 680 | 106.0 |
| scroll / CG | settled | 20 | 75.22 | 16.08 / 16.64 | 0 | 0 / 298 | 105.3–105.5 |
| page / Metal | steady | 120 | 75.03 | 8.33 / 8.37 | 0 | 0 / 2019 | 213.5–214.0 |
| page / Metal | motion | 47 | 75.03 | 8.33 / 8.37 | 0 | 0 / 792 | 222.1–222.6 |
| page / Metal | settled | 20–21 | 75.00 | 8.33 / 8.33 | 0 | 0 / 341 | 218.2–218.4 |
| page / CG | steady | 120 | 83.33 | 8.33 / 16.67 | 0 | 0 / 1986 | 96.5–97.0 |
| page / CG | motion | 47 | 92.34 | 9.25 / 25.00 | 2 | 0 / 753 | 94.1–94.7 |
| page / CG | settled | 20 | 83.33 | 8.33 / 16.67 | 0 | 0 / 328 | 93.9–94.4 |

Metal (4 launches, 16 turns) reached 218.7–222.6 MiB, with a maximum color gap of 83.33 ms. All 191 publications passed the six-cursor continuity check.

Core Graphics (2 launches, 8 turns) reached 94.1–94.7 MiB, with a maximum color gap of 92.34 ms. All 94 publications passed the six-cursor continuity check.

The four Metal launches include two extra repetitions outside the paired
table. Reference maxima were 223.8 MiB and 75.03 ms for Metal and
95.3 MiB and 86.23 ms for native. These are short runs on repeated
artwork and cannot establish a worst case for arbitrary animations.

## iPad Pro 13-inch M5 · iPadOS 27.3 · Release · mapped fonts and Chinese fallback

On 2026-12-28, FixedPageQA ran on the device using an isolated copy of
663a1516 with EPUB changes through e17f30da plus this revision's
font catalog, Chinese fallback, page overlay and QA probes. The two
device builds used the same TTC and book files as the local checks.
The capture and test apps are isolated QA builds. The archived book
files are local fixtures and are excluded from source control.
The device build retained the original SVG module names in that checkout.
The local Release suite and audit used SVGRenderer and SVGCGRenderer.
The three sample profiles repeated eight tests each. The suite included
seven raster tests, 18 additional rendering and font checks, a six-image comparison,
a cursor handoff test and three single-image screen tests. There were
54 successful executions of 38 distinct tests, counting the separate
foreground probes. Earlier combined screen attempts are detailed below.
No tests were skipped. The macOS Release suite passed
all 126 tests with three book fixtures. All 29 GraphicsCoreHB Release
tests passed, including shaping and outline checks for Simplified Chinese. The strict audit passed for the 20 objects and linked
products. The full reader ran eight paired-comparison sessions and two additional
Metal-only sessions on the iPad.
The device suite also checked narrow vertical and horizontal bands,
clipping at a leaf edge, and the single-layer path for broad animations.

### Simplified Chinese coverage

The two drawing backends share HarfBuzz layout. A matching pixel
comparison can therefore pass with identical missing glyphs. The device
catalog initially exposed 262 readable font files without PingFang.
The original Chinese EPUB has no embedded font. For part0011.xhtml the
available Hiragino Mincho face covered 722 of 974 distinct Han characters.
The catalog lacked glyphs for the remaining 252, including 细, 买 and 绪.

The iOS resource bundle includes the three original Source Han TTCs
under the SIL Open Font License. They add 409,964,860 bytes (391.0 MiB)
before compression and are stored with Git LFS. The SHA-256 digests
matched the supplied collections and the files packaged in both apps.
The [font manifest](../../GraphicsCore/Sources/GraphicsCoreCJK/Fonts/SOURCE.md)
lists versions and hashes. The reader keeps the authored embedded faces
first and resolves Chinese aliases such as Hei, SimSun and 思源等宽 to
Source Han Sans SC, Serif SC and Mono SC, respectively.

| Collection | Faces | SC Regular index | Mapped code points | Distinct book Han covered |
| --- | ---: | ---: | ---: | ---: |
| Source Han Sans | 45 | 17 | 44,853 | 2,982 / 2,982 |
| Source Han Serif | 35 | 12 | 44,779 | 2,982 / 2,982 |
| Source Han Mono | 70 | 34 | 44,798 | 2,982 / 2,982 |

An offline cmap check used HTML and XHTML text from all six volumes
in U+3400–9FFF and U+20000–323AF. This checks character availability.
The turn probe separately checks zero glyph IDs in actual HarfBuzz lines.
A 14-frame device capture also supplied matching page crops for visual
inspection. Both Chinese text samples showed legible ideographs without
visible replacement boxes.

### Full reader on original books

The QA app imports the unmodified archives through ReaderLibrary and
opens the same prose chapters as the renderer tests. It issues 12 forward
arrow commands and 12 reverse commands on the landscape reading surface.
The sample starts at section 3 of Effortless English or section 12 of
财务自由之路系列（全六册）. It checks every section/page pair against
the reverse path and compares the two backends. Each command has an
800 ms dwell. A late output stays with its command for up to 6 seconds.

The first static test exposed two problems hidden by animated flags.
The snapshot curl rendered two extra full-page images and could cover
the Metal overlay. A trace also caught a drawable submitted with zero
layer bounds and a presented timestamp of zero. Static Metal leaves now
use the same live edge sweep as animations for these turns. A fully
covered responder releases its redundant bitmap. The view defers the
first blit until it has a window and nonempty bounds, then retries one
discarded first presentation if no newer submission superseded it.
The native path keeps its snapshot curl. The test exercises the reading
surface directly, without the outer window's interactive curl controller.

All 96 commands reached their destinations. The 13 distinct pages of
each book matched in both directions and across backends. No glyph ID
was zero in any sampled line. Glyph totals count the distinct pages once
per run. Address measures the first display callback observing the new
page. Output measures the first matching Metal drawable presentation
or completion of native drawing. These endpoints differ and neither
measures physical scanout. The same-chapter and cross-chapter columns
give turn counts followed by median / maximum command-to-output times.
Gaps are maximum callback intervals. Times are in ms. Memory is sampled
process footprint at the start of the sequence and the largest turn sample.

| Book | Backend | Glyphs | Address median / max | Same chapter | Across chapters | Gap | Start / peak MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| English | Metal | 48,410 | 8.51 / 657.20 | 18 · 19.34 / 277.22 | 6 · 530.02 / 916.31 | 658.50 | 265.0 / 384.0 |
| English | CG | 48,410 | 258.61 / 655.94 | 18 · 286.00 / 506.28 | 6 · 667.00 / 1005.99 | 1045.81 | 136.7 / 401.3 |
| Chinese | Metal | 14,410 | 6.80 / 711.41 | 22 · 17.11 / 200.89 | 2 · 504.23 / 790.21 | 713.80 | 282.6 / 404.8 |
| Chinese | CG | 14,410 | 180.94 / 965.90 | 22 · 228.63 / 534.82 | 2 · 699.28 / 991.48 | 967.31 | 115.6 / 412.4 |

Chapter transitions still cause long stalls. The six-animation fixture
below reuses the same resources across short chapters. Its timing does
not bound navigation latency in these books.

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
The probes impose different loads. The preceding run (5ecfd4b5) used
the same presented column and window probes.

An initial probe counted presentation retries as newly created views.
One additional page run stopped producing logs before the settled
phase and was terminated. The following measurements use fresh launches
with separate first-use and retry counters. The second pass reversed
test order. The main tables cover two launches of each combination. Changes are the range
per band across both runs. Window edges can shift counts by one. Gap is
the longest observed interval ending in a color change. The callback columns
give the worse run's p95 and overall maximum, then the pooled number over
25 ms. Unknown counts callbacks without six readable bands. Peak is the
range of sampled process phys_footprint maxima in MiB, measured at phase
start and every tenth callback. It includes the app, book and probe and
does not isolate GPU allocations. All intervals are in ms.

| Mode / backend | Phase | Changes | Gap | Callback p95 / max | >25 | Unknown / callbacks | Peak MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| scroll / Metal | steady | 120 | 75.00 | 8.33 / 8.33 | 0 | 0 / 2018 | 251.8–253.4 |
| scroll / Metal | motion | 47–48 | 75.00 | 8.33 / 8.33 | 0 | 0 / 799 | 229.3–230.9 |
| scroll / Metal | settled | 20 | 75.03 | 8.33 / 8.37 | 0 | 0 / 337 | 230.2–231.0 |
| scroll / CG | steady | 120 | 75.72 | 16.15 / 16.80 | 0 | 0 / 1776 | 114.3 |
| scroll / CG | motion | 48 | 76.95 | 17.45 / 20.90 | 0 | 0 / 693 | 106.1–113.7 |
| scroll / CG | settled | 20 | 75.61 | 16.07 / 16.67 | 0 | 0 / 297 | 105.6–113.0 |
| page / Metal | steady | 120 | 75.03 | 8.33 / 8.37 | 0 | 0 / 2019 | 219.6–220.8 |
| page / Metal | motion | 46–47 | 75.00 | 8.33 / 8.33 | 0 | 0 / 779 | 219.8–223.8 |
| page / Metal | settled | 20 | 75.00 | 8.33 / 8.37 | 0 | 0 / 339 | 219.2–220.6 |
| page / CG | steady | 120–121 | 75.03 | 8.33 / 16.67 | 0 | 0 / 2021 | 96.4–96.5 |
| page / CG | motion | 46–48 | 86.23 | 8.74 / 19.56 | 0 | 0 / 768 | 94.6–95.3 |
| page / CG | settled | 20 | 83.33 | 8.37 / 16.67 | 0 | 0 / 333 | 94.2–94.5 |

### GPU viewport and page presentation

The first scroll frame uses the rendered texture directly. An exact hit
returns the same immutable frame. When only one strip changes, MVG copies
the retained rectangle and new strip into one budgeted linear texture on
the GPU. History keeps two completed views when space permits. On iPad
the cross-chapter test compared reconstructed pixels with a full redraw
including reverse movement, exact reuse and fractional offsets. The Mac
suite also covered both vertical writing directions. The 2× six-image poster
matched full Metal byte for byte. Both patched states had zero MAE against CG.

### Prepared animation frames during turns

The 108.33 ms gap in f3a32b12 occurred with consecutive cursor indices,
no unreadable flags and a maximum display-link interval of 8.33 ms. The
previous probe lacked per-stage timestamps. In the outgoing task, a fully
rendered update could be discarded when cancellation interrupted its
deadline wait. The destination then waited for the full poster before
redrawing those same animation resources.

For compatible page turns the reader retains one prepared update. If due
within 32 ms it captures the destination using that cursor generation and
renders the poster concurrently with the remaining wait. Only the outgoing
layer receives the old patches. The new poster uses destination geometry.
Later updates use the published cursor as before. The handoff does not
advance a second decoder or intentionally show pixels early. Animated
posters use bands of at most one Mi pixel. Entering an animated page
also retires cached static neighbors and speculative work.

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
submissions count first uses of layer views across both launches. Each of these views
retried its first presentation once (6 page and 12 scroll retries).
The counts do not measure physical Metal allocations. MP denotes millions of pixels.

| Mode | Initial submissions | Updates | Copied MP | Full estimate MP | Reduction |
| --- | ---: | ---: | ---: | ---: | ---: |
| Page | 6 | 401 | 416.8 | 2428.0 | 82.8% |
| Scroll | 12 | 810 | 695.5 | 3646.9 | 80.9% |

Paged runs shared 10/10 base and 2424/2424 patch publications. Scroll runs
shared 2/2 base and 4860/4860 patch publications. These include preroll and
reused patches. The six-image scroll fixture moves within an anchored
canvas. The book profiles separately measure actual strip reconstruction.

Each backend made eight live turns across two launches. At publication
the probe checks the loop, index and pixel color for all six images.
First update measures time from display task start to publication of
the first patch (including a due patch on the outgoing leaf) or native
redraw request. It excludes chapter loading and subsequent presentation.
The first update depends on the phase of the 70 ms animation. Peak and
gap compare the worst motion sample with the paired runs in 5ecfd4b5. Two launches do not
establish a stable upper bound.

| Backend | Previous / current MiB | Peak change | Previous / current max color gap, ms | First update median / max, ms | Publications | Discontinuities |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Metal | 613.3 / 223.8 | -63.51% | 75.03 / 75.00 | 45.27 / 65.83 | 93 | 0 |
| Core Graphics | 484.8 / 95.3 | -80.33% | 91.67 / 86.23 | 50.46 / 74.59 | 94 | 0 |

Each row below is one Metal turn sequence. The four poster times include
snapshot capture and any overlap with the handoff. Deadline error measures
publication minus the scheduled time. Presentation measures the elapsed
time from publication to the drawable's presented timestamp. Decode and
draw cover one batch of simultaneous updates. These maxima are independent
and cannot be summed. Memory delta compares the turn and steady peaks in
the same process. The previous deltas were 23.2 and 21.8 MiB, respectively.

| Run | Bridged turns | Poster median / max, ms | Deadline error max, ms | Presentation max, ms | Decode max, ms | Draw max, ms | Extra MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 2 / 4 | 16.58 / 30.20 | 2.00 | 17.57 | 6.77 | 10.73 | 3.0 |
| 2 | 2 / 4 | 23.57 / 27.95 | 1.86 | 20.01 | 5.85 | 12.26 | 0.2 |

### Additional Metal page turns

Two further cold launches used the same six animations and chapter
sequence. These runs test reproducibility and are excluded from the paired
comparisons. The table includes the original two runs for context.
Times are maxima in ms. Extra memory is the difference between the two
sampled phase peaks in MiB.

| Run | Bridges | Color gap | Callback gap | Deadline error | Publication to presentation | Poster | Peak MiB | Extra MiB | Updates |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 2 / 4 | 75.00 | 8.33 | 2.00 | 17.57 | 30.20 | 223.8 | 3.0 | 47 |
| 2 | 2 / 4 | 75.00 | 8.33 | 1.86 | 20.01 | 27.95 | 219.8 | 0.2 | 46 |
| 3 | 2 / 4 | 75.03 | 8.37 | 1.36 | 17.36 | 24.63 | 220.3 | 0.4 | 47 |
| 4 | 3 / 4 | 75.00 | 8.33 | 1.37 | 22.43 | 19.03 | 223.2 | 3.1 | 48 |

### Source of the launch-to-launch memory variation

In 5ecfd4b5, the four Metal processes already differed by 128.4 MiB
during steady playback. The spread was 130.9 MiB during turns and
persisted after closing the reader. It also occurred with Core Graphics
in scrolling mode. The bundled HarfBuzz build lacks HAVE_MMAP, so its
file loader doubles a heap buffer during reads and retains it with the
font faces. The shared catalog visits all readable faces at startup.
This explains why changing drawable budgets alone had little effect.

The catalog now passes read-only mappings of immutable system and bundled fonts to
HarfBuzz. Collection members share one backing store. The final blob
reference releases it. Mutable font files keep their private copy.
Neither embedded fonts nor the GraphicsCore image decoders changed.
The comparison measures process footprint, without attributing the
old 130 MiB step to any specific file or allocator block.

| Metal pages, four launches | Previous MiB | Current MiB |
| --- | ---: | ---: |
| Steady peak | 461.6–590.1 | 219.6–220.8 |
| Turn peak | 483.4–614.3 | 219.8–223.8 |
| Turn peak minus steady peak, same process | 21.8–25.5 | 0.2–3.1 |
| 400 ms after stopping | 343.3–473.8 | 81.0–82.7 |

Comparing maxima, peak footprint during turns fell by 390.5 MiB.
The spread narrowed to 4.1 MiB using unrounded values.
Most savings were present before turning. All 188 publications
across 16 Metal turns passed the six-cursor checks. The outgoing layer
bridged 9 of those turns. The worst color gap was 75.03 ms
(previously 83.37 ms). The worst deadline overrun was 2.00 ms
(previously 5.05 ms). The longest first update took 65.83 ms
(previously 66.49 ms). These runs cannot exclude rare delays or
establish a causal effect on timing.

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

The initial screen test found no active UIWindowScene within 10 seconds.
The next launch observed GIF and WebP but could not identify the red
APNG Metal poster (15 invalid samples). A further attempt observed all
120 APNG Metal transitions but included a 238.34 ms period and a 188.34 ms
display callback gap. The prepared tile was up to 65.21 ms late. The
following APNG native poster had 15 invalid samples. These incomplete runs
show that startup and presentation stalls remain possible. A repeat
produced another long APNG Metal period (216.67 ms, 204.68 ms callback
gap) followed by the same native poster failure. The cause was not
isolated. Running APNG first with a shared window also lost the native
poster after a 191.67 ms Metal interval. The QA harness now uses a fresh
key window for each backend, lays it out before probing and logs the scene
state and dimensions. The table reports fresh host launches in APNG, GIF and
WebP order, one pass per backend and format. This isolates the probes
and does not demonstrate that the long combined run can no longer stall. Maxima include
the first interval from starting playback. Callback gaps include the short
poster and final-frame observation windows. All intervals are in ms.

| Format | Backend | Changes | Period p95 / max | Max callback gap |
| --- | --- | ---: | ---: | ---: |
| GIF | Metal | 120 / 120 | 75.00 / 81.52 | 8.37 |
| GIF | Core Graphics | 120 / 120 | 75.00 / 81.92 | 8.37 |
| Animated WebP | Metal | 120 / 120 | 75.00 / 81.71 | 8.37 |
| Animated WebP | Core Graphics | 120 / 120 | 75.00 / 82.07 | 17.80 |
| APNG | Metal | 120 / 120 | 75.00 / 84.18 | 8.37 |
| APNG | Core Graphics | 120 / 120 | 75.00 / 82.23 | 17.16 |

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
| GIF | 38.61 | 4.55 | 25.64 | 1.24 |
| Animated WebP | 25.20 | 5.28 | 40.03 | 1.25 |
| APNG | 26.91 | 4.65 | 38.83 | 1.25 |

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
| English 2 | 7.38 / 2.03 | 10.66 / 9.12 | 0.8443 | 0.4449% |
| Chinese 1 | 11.37 / 1.86 | 45.45 / 15.81 | 0.3973 | 0.1111% |

The scroll test includes cached pixels and strip updates. Values are
medians of 36 viewport renders per book. All 72 traces reported zero
explicit readback time. Metal medians in 5ecfd4b5 were 6.99 ms for English
and 3.30 ms for Chinese. The Chinese font selection changed in this run.

| Scroll sequence | Metal, ms | Core Graphics, ms | MAE | Pixels above 32 |
| --- | ---: | ---: | ---: | ---: |
| English | 6.93 | 8.42 | 0.6496 | 0.3467% |
| Chinese | 4.03 | 18.04 | 0.4320 | 0.1248% |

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
| GIF | 0.154 | 0.258 | 1.343 | 2.139 | 0.619 |
| Animated WebP | 0.074 | 0.096 | 1.667 | 2.127 | 0.578 |
| APNG | 0.080 | 0.108 | 1.719 | 2.160 | 0.541 |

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
| GIF | 2.718 | 8.064 | 2.627 | 66.3% |
| Animated WebP | 2.648 | 8.046 | 2.622 | 67.1% |
| APNG | 2.673 | 8.002 | 2.649 | 66.6% |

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
| GIF | 8.396 | 70.54 / 220.81 | 3.368 | 5.288 |
| Animated WebP | 8.398 | 70.99 / 75.17 | 5.040 | 7.487 |
| APNG | 8.398 | 71.03 / 75.85 | 4.680 | 6.415 |

All 1,080 transitions produced the expected color on both paths. The
control measures renderer completion independently of display timing.
The first GIF run had a 220.81 ms interval. Frame 108 recorded 152.83 ms
in the Metal tile draw. Standalone GIF decoding in this run peaked at
14.80 ms. The tests do not isolate scheduling time from GPU work or
time decoding that specific live frame.
The short, back-to-back comparison above
had a different draw order and no pacing.

The standalone sequential benchmark creates a fresh decoder per run and
times each call to `next()`, including compositing and RGBA output. It
checks frame count, duration, first and last pixels and end of stream.
Setup and individual indices use medians of three runs. Per-frame median
and p95 pool 360 calls per format. All values are milliseconds.

| Format | Setup | Frame 0 | Frame 60 | Frame 119 | Median | P95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| GIF | 0.116 | 13.329 | 7.925 | 7.870 | 7.879 | 8.244 |
| Animated WebP | 0.077 | 3.077 | 3.061 | 3.005 | 3.046 | 3.143 |
| APNG | 0.042 | 4.494 | 4.447 | 4.419 | 4.475 | 4.565 |

Independent indexed decodes use the same in-memory inputs. Values are
medians of three calls per index. The final column compares the indexed
and sequential medians at frame 119. Indices are zero-based.

| Format | Indexed 0 | Indexed 60 | Indexed 119 | Speedup at 119 |
| --- | ---: | ---: | ---: | ---: |
| GIF | 7.921 | 333.285 | 653.250 | 83.0× |
| Animated WebP | 3.182 | 36.362 | 67.888 | 22.6× |
| APNG | 4.644 | 119.130 | 231.746 | 52.4× |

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
