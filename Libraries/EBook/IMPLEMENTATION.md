# EBook · 实施与验证

[设计、冻结接口与验收判据](DESIGN.md)

## 阅读呈现复核

独立 Release 宿主用 `earlyLookup` 与普通查询交替各运行五轮，按 0、1、2、1、0 顺序取正文页。下表取每本书十个倒翻样本的中位数，单位 ms。准备时间从创建页面上下文前到快照准备好或提前查到纹理，呈现时间从同一起点到首个有效的 presentedTime。没有计入物理输入事件与 SwiftUI 传播。

| 设备与正文 | 准备，原路径 → 提前查找 | 呈现，原路径 → 提前查找 |
| --- | ---: | ---: |
| Mac 英文 | 1.031 → 0.017 | 23.855 → 23.456 |
| Mac 中文 | 0.950 → 0.013 | 23.484 → 23.392 |
| iPad Pro M5 英文 | 1.196 → 0.012 | 23.983 → 23.194 |
| iPad Pro M5 中文 | 0.860 → 0.019 | 23.352 → 23.455 |

两端英文第 3 页含插图，提前查找组的准备中位数仍为 9.35 和 10.02 ms。首次提交时间戳为零的启动次数分别为 Mac 10/10、iPad 9/10（提前查找组），均由重试恢复。每组另跑独立补丁读回，对比整张 5,242,880 字节 BGRA 和前一版的图像摘要。静态命中的 CPU 收益不能直接换算为等量上屏收益。

**版本 4 验收**　macOS Release 两组选测分别通过 46 和 31 项，去重后共 75 项。中文实书第三章在 390 和 768 点宽度下检查标题边界、首段与虚线的距离、相邻页文本范围连续性。在 1032 × 1376 点下，章首页与下一页各 39 行，原文范围在 UTF-16 偏移 1511 处衔接。另用英文实书验证单栏与双栏分页、列表悬挂、跨章插图，以及四个章节的往返翻页。物理页测试检查 A+B、B+C、C+B 和同侧来源的 B+D，核对纹理对象身份、重复命中的缓存计费、换倍率、临时选区和窗口释放。跨章双页另与原整幅输出逐字节比较。完整 EBook Release 套件首轮 164 项通过，另两项指定 PBRT4 实书后补跑通过，共 166 项。

**版本 4 实书复核**　macOS 与 iPad Pro 13 英寸 M5 均安装并启动完整 Release。计时与像素验证使用独立签名或本地 Release 宿主，复用生产排版、Metal 物理页缓存和 drawable 提交路径。英文第七、八章及相邻插图与中文第三、四章在 Mac 3456 × 2064、2752 × 2064、1280 × 1024 和真机 2752 × 2064、1280 × 1024 共检查 107 幅翻页与 80 幅重组。每幅的纹理和上屏读回均与本端独立整幅或对应半幅拼接的 BGRA 逐字节相同。跨章比较连续文本范围及独立排版的逐行范围。2752 × 2064 时英文第八章开篇栏均结束于 UTF-16 偏移 2975，中文第四章分别为 718 和 681。该差异在创建缓存前已经出现，两端均为 7、8 幅。

**未启用已安装字体权限的开篇栏对照**　同一本 EPUB、2752 × 2064 像素、2×。修复前，标题两端均用思源黑体，前 27 行的断点一致。楷体引文在 Mac 使用 SIL Kai，在 iPad 回退到苹方，署名行推进量分别为 262.072 和 243.976 点。两端正文也选到不同汉字字面。累积行高差使 Mac 栏末多出范围 681..<718 的一行。当时的诊断宿主未携带 iPad 应用的 Use Installed Fonts 权限。随后给诊断宿主使用带 app-usage 权限的专用签名配置，复测系统字面。

使用共享衬线字面的对照中，开篇栏均为 0..<681，共 27 行。逐行比较字面、字号、字形数、推进量、基线以及 UTF-16 断点均一致。两端用两种视口回归中英文实书，共检查 95 幅翻页和 72 幅双页重组。跨章往返与重组均核对纹理身份，纹理和实际上屏的 BGRA 与本端独立整幅绘制逐字节一致。

以下为原生窗口三轮不读回计时的中位数，单位 ms。新绘两页取 A+B，复用一页取 B+C 和 C+D，双命中含 C+B、B+D 与返回原组合。准备时间截至取得帧，含快照和必要的绘制。上屏计时从请求到 presentedTime，常规翻页排除章首首次显示，整幅与独立页走相同往返序列。

| 端与样本 | 新绘两页 | 复用一页 | 双命中准备 | 双命中上屏 | 常规翻页整幅 → 独立页上屏 |
|---|---:|---:|---:|---:|---:|
| Mac 英文 | 9.90 | 6.29 | 0.022 | 24.07 | 39.99 → 39.89 |
| Mac 中文 | 13.59 | 7.99 | 0.022 | 23.97 | 40.65 → 39.99 |
| iPad 英文 | 7.62 | 4.85 | 0.009 | 15.57 | 24.38 → 23.81 |
| iPad 中文 | 13.39 | 7.26 | 0.010 | 15.67 | 32.08 → 31.53 |

换位时逐页核对纹理对象身份。双命中避免了重新绘制，常规翻页仍受未命中页、合成及显示刷新影响。

带权限的 iPad 真机与 Mac 均精确选中 Kaiti SC 的 Regular、Bold、Black，Kaiti TC 的 Regular，以及 Heiti SC 和 Heiti TC 各自的 Light、Medium。2752 × 2064 的第四章标题使用 Heiti SC Medium，引文使用 Kaiti SC Regular，两端开篇栏同为 0..<748，29 行的字面、字形组推进量、断点与基线一致。英文开篇栏仍为 0..<2975。两端中英文实书共通过 42 幅翻页及 32 幅双页重组，纹理与上屏 BGRA 对照逐字节一致。EBook Release 166 项全部通过。

**`5720403b` 完整应用复验**

- 从 `5720403b` 的隔离源码重新构建 macOS 与 iPad Pro 13 英寸 M5 真机的签名 Release，分别安装并启动。Mac 已安装可执行文件与构建产物逐字节一致，iPad 运行路径与本次安装路径一致。两端使用同一份中文 EPUB，设备回读的文件与 Mac 测试文件逐字节一致。iPad 完整应用签名包含 Use Installed Fonts 的 `app-usage` 权限。
- 用户在两端完整应用的实际阅读页完成人工验收。Mac 运行日志另确认 EPUB 成功打开、翻页导航和渲染前缓存命中。独立宿主提供下述字体、分页数值、纹理身份及像素验收记录。
- 独立 Release 宿主在两端统一使用 2752 × 2064 像素、2× 的横屏视口。均精确选中 Kaiti SC Regular／Bold／Black、Kaiti TC Regular、Heiti SC Light／Medium 和 Heiti TC Light／Medium。第四章标题使用 Heiti SC Medium，引文使用 Kaiti SC Regular。第四章开篇栏两端均为 29 行，覆盖 UTF-16 范围 `0..<748`，逐行字面、字号、字形组推进量、基线和断点一致。
- 两端各检查 9 幅翻页及 8 幅双页重组，含跨章往返。A+B 换到 B+C 复用 B，换到 C+B 时两页均命中。逐页核对纹理对象身份后，将缓存纹理及上屏读回与本端独立整幅绘制或对应半页的拼接结果比较，BGRA 差异为 0。

**版本 3 实书验收**　Release 独立宿主使用 `leaves nativeSize`，两端按实际可用窗口测试。英文样本包含第七章、第八章、独立插图和图后正文，中文样本包含第三、四章。与章内独立排版比逐行范围，核对开篇栏、下一幅起点和章节覆盖范围。Mac（3456 × 2064）第八章尾段 9 行下方放置 `f0142-01.jpg`，图后正文从右栏开始。iPad 真机（2752 × 2064）图片放在右栏前文下方。各端英文 12 幅、中文 9 幅，含往返，均检查左右栏有内容。drawable 和纹理回读分别对照独立整幅绘制，BGRA 差异为 0。此对照验证呈现和缓存，单栏宽度、与前段的间距、显式跨栏及断页另由合成书几何测试约束。

同版布局下交替测试三轮，表中为整幅 → 允许独立缓存静态页的中位数。快照与纹理统计未命中项，纹理排除章首。呈现从页面请求到有效 presentedTime，排除首次显示，包含倒翻。内存列分别为逐轮采样的进程 footprint 峰值中位数和窗口缓存计费峰值中位数，单位 MiB。实书像素读回单独运行。

| 窗口与正文 | 快照 ms | 纹理 ms | 呈现 ms | 进程 MiB | 缓存 MiB |
| --- | ---: | ---: | ---: | ---: | ---: |
| Mac 英文 | 7.08 → 7.21 | 11.39 → 10.67 | 40.77 → 39.87 | 1958.2 → 1963.0 | 114.7 → 137.6 |
| Mac 中文 | 5.03 → 5.28 | 15.87 → 13.96 | 40.48 → 40.29 | 1844.5 → 1988.0 | 113.6 → 138.1 |
| iPad 英文 | 5.91 → 5.99 | 13.11 → 12.08 | 24.73 → 24.03 | 633.9 → 664.1 | 137.6 → 138.1 |
| iPad 中文 | 4.43 → 4.71 | 14.20 → 11.96 | 31.26 → 31.79 | 452.2 → 464.4 | 136.5 → 136.5 |

静态页分开绘制减少了未命中页的纹理生成时间，整段呈现耗时变化不到 1 ms。Mac 中文进程峰值较整幅高 143.5 MiB。iPad 英文划过第七、八章交界，进程采样由 403.8 增至 623.1 MiB，整幅路径也由 389.7 增至 605.8 MiB。跨章合成的临时资源仍需独立分析。两种模式都执行新版分页，数据不能直接当成与旧分页的速度对比。

**版本 2 历史对照**　独立宿主使用 `leaves nativeSize`，iPad 窗口实测 1376 × 1032 点、2752 × 2064 像素，Mac 加 `padSize` 对齐输出。英文第七、八章各 4 幅，中文第三、四章各 7 幅。分别对照独立章节逻辑范围。按章首、顺翻、章尾、预取下一章、跨章和倒翻取样，短章不重复提交同一幅。两端各 17 次 `check` 读取 drawable 和纹理回读，对照独立整幅渲染，BGRA 差异均为 0。每书 3 次缓存命中，含一次跨章预取。该对照验证合成，标题另查基线与下边框。

表中为整幅 `joined` → 按条件拆分，交替三轮中位数。Snapshot 统计未命中页，纹理耗时统计未命中的非章首页，呈现统计首帧之后从请求到有效 presentedTime，含倒翻。单位为 ms。内存为各轮进程 footprint 峰值中位数（MiB），含宿主、字体、排版和 GPU，不含独立读回。计时不包括手势和 SwiftUI 事件传播。

| 设备与正文 | Snapshot | 纹理生成 | 呈现 | 峰值 MiB |
| --- | ---: | ---: | ---: | ---: |
| Mac 英文 | 5.86 → 5.87 | 10.68 → 9.30 | 31.89 → 31.99 | 1806.1 → 1872.8 |
| Mac 中文 | 4.92 → 4.95 | 14.89 → 12.80 | 35.31 → 36.24 | 1821.3 → 1861.1 |
| iPad 英文 | 5.56 → 5.56 | 12.85 → 11.84 | 23.32 → 23.52 | 423.9 → 427.8 |
| iPad 中文 | 4.59 → 4.72 | 13.33 → 9.71 | 27.71 → 23.25 | 405.2 → 389.2 |

分栏只在满足条件的页面启用。上述英文 8 幅、中文 9 幅中分别有 1 幅和 3 幅直接使用两张纹理。两种模式使用相同的新版分页和标题规则，不能将数据外推到全书。Mac 两组峰值增加约 67 和 40 MiB，呈现没有提速。iPad 中文呈现缩短约 4.46 ms，英文基本持平。小窗口 1280 × 1024 的三个交替轮次中，iPad 英文与中文的拆分组非章首未命中纹理耗时分别为 3.53 和 4.10 ms，不宜代替全屏结果。

**插图预取对照**　测试用 `leaves nativeSize prewarm` 显式提前准备英文第一幅，和未准备交替三轮。iPad 真机全屏的 Snapshot 中位数为 11.51 → 3.30 ms，请求至上屏为 44.88 → 36.74 ms。Mac 同尺寸 Snapshot 为 12.92 → 4.01 ms，请求至上屏为 88.56 → 75.52 ms。提前准备本身在 iPad、Mac 分别耗时 8.17、9.18 ms，未算入上述可见请求。无预取机会时仍需支付这部分成本。预取后两端各另跑 8 幅整图比较，差异为 0。Mac Release 定向测试 19 项通过。翻页着色器在 Mac 单独以红绿纹理验证单页和双页采样。独立宿主不覆盖正式应用的完整翻页手势。

## EPUB geometry and rendering audit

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

### Reader integration

EPUB defaults to MVG Metal when a book has no renderer preference. An explicit
Core Graphics (Quartz) choice remains in that book’s settings. The macOS and
physical iPad checks rendered one horizontal text fixture and three pages
each of the Chinese and English samples on both backends. The checks required
nonblank output and an actual MVG result on the Metal path.

### Rendering boundaries

- Layout geometry uses Point2D, Size2D, Rect2D and Affine2D. Curves are
  flattened at 0.01 layout units for boolean operations. The sweep splits
  at edge crossings and rejects excessive work or output complexity.
- Layout and SVG share GraphicsCore.ImageDecoder. CImageCodec uses
  stb_image, libwebp, libjpeg-turbo and LibTIFF. Little CMS converts RGB, gray and CMYK
  profiles before premultiplication and downsampling. The device profile
  command also runs synthetic tests independently of the book timings.
  These include a JPEG-compressed YCbCr TIFF page followed by a CMYK page,
  an identically profiled CMYK JPEG, timed WebP and GIF frames and APNG
  compositing with background and previous-frame disposal.
- BookCanvas describes artwork operations. EBookSystemRenderer owns the
  platform canvas, offscreen buffers, gradient callbacks, preview drawing and
  PDF text recording. EBookRenderer consumes GraphicsCore page snapshots.
  MVGCG supplies the Metal bitmap bridge for exported and preview SVGs.
  Live reading pages present textures through MTKView on both platforms.

### Incremental decoding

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

### Prepared-frame handoff · macOS Release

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

### macOS · Where the Money Is · 2026-12-28

The isolated Release reader used the local EPUB (9781982185169), repacked
from its unpacked contents with the original OPF, XHTML and assets.
The package probe used the unpacked files directly. No book is committed.

#### HarfBuzz pagination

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

#### Foreground AppKit window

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

### iPad Pro M5 · queued turns and streaming animated posters · 2026-12-28

Release on iPadOS 27.3 in landscape. The same isolated QA builds as the
previous run use the original English and Chinese EPUBs, full TTC fonts
and earlier SVG module names. The macOS package suite uses the isolated
49c899de checkout with cumulative EBook changes. These results exclude
concurrent PDF and unrelated MVG work in the main checkout.

#### Repeated input without waiting for a page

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

#### Individually rendered rapid turns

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

#### Six simultaneous animations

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

#### Rendering the same HarfBuzz snapshots

First / warm median draw and scroll times are in ms, excluding layout.
The samples cover three independent profiles, with nine warm page draws
and 36 viewport draws per book. All 72 scroll traces reported zero explicit
readback time. MAE is mean absolute channel error on a 0–255 scale. The
percentage counts pixels differing by more than 32 in any channel.

| Page | Metal | Core Graphics | MAE | Outliers | Scroll Metal | Scroll CG | Scroll MAE | Outliers |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| English | 7.53 / 2.01 | 11.83 / 9.32 | 0.8443 | 0.4449% | 6.71 | 8.65 | 0.6496 | 0.3467% |
| Chinese | 11.49 / 1.89 | 71.23 / 16.03 | 0.3973 | 0.1111% | 3.55 | 18.16 | 0.4320 | 0.1248% |

#### Single-image screen playback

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

#### Decoder and renderer controls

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

#### Validation

The macOS Release suite passed 126 tests. The strict dependency audit
reported zero violations across 20 modules. The paired iPad XCTest
matrix passed 55 executions of 39 distinct tests, including the new
poster comparisons. All 16 instrumented reader configurations passed
route or playback checks. The first CG scroll launch returned without
measurement lines and was excluded. The table uses the complete rerun.
The playback paths use GraphicsCore decoders throughout.

### iPad Pro M5 · short chapters and compact animated posters · 2026-12-28

Release, iPadOS 27.3, landscape. The comparison uses 9a4bd72c as
baseline and the same isolated reader and FixedPageQA checkouts, full
TTCs and original EPUBs. The device copies use the earlier SVG module
names. The macOS package run used the isolated 49c899de checkout with
the cumulative EBook changes. The modified reader, renderer, MVG and
test sources were checked against the isolated builds. Unrelated
working-tree PDF and MVG changes are outside these measurements.

#### Rapid navigation in original books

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

#### Six simultaneous animations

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

#### Rendering the same HarfBuzz snapshots

First / warm median draw and scroll times are in ms, excluding layout.
The samples cover three independent profiles, with nine warm page draws
and 36 viewport draws per book. All 72 scroll traces reported zero explicit
readback time. MAE is mean absolute channel error on a 0–255 scale. The
percentage counts pixels differing by more than 32 in any channel.

| Page | Metal | Core Graphics | MAE | Outliers | Scroll Metal | Scroll CG | Scroll MAE | Outliers |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| English | 7.50 / 2.06 | 11.99 / 9.25 | 0.8443 | 0.4449% | 6.92 | 8.53 | 0.6496 | 0.3467% |
| Chinese | 11.57 / 1.90 | 47.97 / 16.09 | 0.3973 | 0.1111% | 3.87 | 17.97 | 0.4320 | 0.1248% |

#### Single-image screen playback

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

#### Decoder and renderer controls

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

### iPad Pro M5 · shared static bands and rapid chapter turns · 2026-12-28

Release, iPadOS 27.3, landscape. These are the isolated QA builds used
for d6224be1, updated with the reader and probe changes. They use the
same complete TTCs, original EPUBs and earlier SVG module names. The
macOS package checks used the same isolated 49c899de tree with cumulative
EBook changes. Unrelated PDF and MVG edits are outside these measurements.

#### Six simultaneous animations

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

#### Original books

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

#### Rendering the same HarfBuzz snapshots

First / warm median draw and scroll times are in ms, excluding layout.
The samples cover three independent profiles, with nine warm page draws
and 36 viewport draws per book. All 72 scroll traces reported zero explicit
readback time. MAE is mean absolute channel error on a 0–255 scale. The
percentage counts pixels differing by more than 32 in any channel.

| Page | Metal | Core Graphics | MAE | Outliers | Scroll Metal | Scroll CG | Scroll MAE | Outliers |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| English | 7.48 / 2.05 | 11.05 / 9.19 | 0.8443 | 0.4449% | 6.76 | 8.40 | 0.6496 | 0.3467% |
| Chinese | 11.39 / 1.82 | 45.94 / 15.98 | 0.3973 | 0.1111% | 3.89 | 17.89 | 0.4320 | 0.1248% |

#### Single-image screen playback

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

#### Decoder and renderer controls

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

### iPad Pro M5 · cross-chapter texture prefetch and WebP timing · 2026-12-28

Release, iPadOS 27.3, landscape. The baseline is c2d9c9fe. The isolated
reader and FixedPageQA checkouts used the same books, complete TTCs,
older SVG module names and signing setup as the baseline. The macOS
check used the prior isolated 49c899de checkout with the cumulative EBook
changes so unrelated local font and PDF work did not enter the measurement.
The Release suite passed all 126 tests with the three book fixtures.
The strict audit found zero prohibited references across 20 objects and
passed the linked-product checks. No system image decoding was introduced.

#### Original books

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

#### WebP scheduling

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

#### Rendering the same HarfBuzz snapshots

First / warm median draw and scroll times are in ms, excluding layout.
The samples cover three independent profiles, with nine warm page draws
and 36 viewport draws per book. All 72 scroll traces reported zero explicit
readback time. MAE is mean absolute channel error on a 0–255 scale. The
percentage counts pixels differing by more than 32 in any channel.

| Page | Metal | Core Graphics | MAE | Outliers | Scroll Metal | Scroll CG | Scroll MAE | Outliers |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| English | 7.40 / 1.91 | 10.99 / 9.24 | 0.8443 | 0.4449% | 6.89 | 8.62 | 0.6496 | 0.3467% |
| Chinese | 11.41 / 1.86 | 46.67 / 15.95 | 0.3973 | 0.1111% | 4.02 | 18.11 | 0.4320 | 0.1248% |

#### Single-image screen playback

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

#### Decoder and renderer controls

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

#### Timing breakdown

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

#### Six simultaneous images in the reader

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

### iPad Pro M5 · chapter turns and repeated animation tiles · 2026-12-28

Release, iPadOS 27.3, landscape. The reference below is bc435b61. The
isolated device checkout used the same reader, font collections, probes,
books and older SVG module names as that report, with this round's
reader and EBook changes. The current worktree also contained unrelated
CHarfBuzz header changes. Its macOS build failed to emit the CHarfBuzz
module. The independent macOS run uses 49c899de plus the EBook changes.

#### Original-book navigation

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

#### Animation changes and test coverage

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

#### Rendering the same HarfBuzz snapshots

First / warm median draw and scroll times are in ms, excluding layout.
The samples cover three independent profiles, with nine warm page draws
and 36 viewport draws per book. All 72 scroll traces reported zero explicit
readback time. MAE is mean absolute channel error on a 0–255 scale. The
percentage counts pixels differing by more than 32 in any channel.

| Page | Metal | Core Graphics | MAE | Outliers | Scroll Metal | Scroll CG | Scroll MAE | Outliers |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| English | 7.58 / 1.88 | 10.95 / 9.31 | 0.8443 | 0.4449% | 6.84 | 8.63 | 0.6496 | 0.3467% |
| Chinese | 11.47 / 1.78 | 47.11 / 16.07 | 0.3973 | 0.1111% | 3.70 | 17.92 | 0.4320 | 0.1248% |

#### Single-image screen playback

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

#### Decoder and renderer controls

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

#### Six simultaneous images in the reader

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

### iPad Pro 13-inch M5 · iPadOS 27.3 · Release · mapped fonts and Chinese fallback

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

#### Simplified Chinese coverage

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
The [font manifest](../GraphicsCore/Sources/GraphicsCoreCJK/Fonts/SOURCE.md)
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

#### Full reader on original books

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

#### Six animations in the iPad reader

The isolated Release app uses a QA entry point and a separate bundle ID.
It imports a generated two-chapter EPUB through ReaderLibrary and opens
EBookSession and its real SwiftUI reading surface. The QA copy omits cloud
and extension capabilities and an unrelated macOS-only PDF view setting.
See [the device runner](../../Tools/FixedPageQA/README.md). Each chapter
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

#### GPU viewport and page presentation

The first scroll frame uses the rendered texture directly. An exact hit
returns the same immutable frame. When only one strip changes, MVG copies
the retained rectangle and new strip into one budgeted linear texture on
the GPU. History keeps two completed views when space permits. On iPad
the cross-chapter test compared reconstructed pixels with a full redraw
including reverse movement, exact reuse and fractional offsets. The Mac
suite also covered both vertical writing directions. The 2× six-image poster
matched full Metal byte for byte. Both patched states had zero MAE against CG.

#### Prepared animation frames during turns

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

#### Additional Metal page turns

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

#### Source of the launch-to-launch memory variation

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

#### Earlier cancellation regression (ec6f509f)

The reader used to restart each chapter from its poster. A held color
could therefore span two 70 ms periods plus display latency. There was
also a distinct cancellation race during cursor handoff. The codec had
advanced but the Swift unpacker discarded its pixels if the old task
had just been cancelled. Both pages could report consecutive logical
indices while the actual image stream skipped a frame. The original
158.33 ms log did not include enough evidence to apportion its delay.

A local Release-mode A/B probe compiled the old and new ImageDecoder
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

#### SwiftUI presentation and GIF pacing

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

#### English and Chinese EPUB samples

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

#### Animated inline artwork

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

##### Two-frame flag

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

##### 1024 × 768, 120 frames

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

##### Renderer control and sequential decode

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

### Earlier macOS Release · sequential playback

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

### Earlier macOS Release measurements

The following macOS Release measurements use three runs. Each decode value
is the median of three per-run medians of 30 calls after one warm-up. The
input is already in memory. Each call runs GraphicsCore.ImageDecoder,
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

## Native Kindle reading on macOS

2026-12-28 · macOS 27.3.1 arm64 · Release · baseline `dffd107a`

### Original files

The local iCloud Books collection supplied 28 AZW3 files, four dual-format MOBI
files with KF8 content and eight MOBI6 files. The native scanner opened each
original with `KindleContainer`, selected the reflow publication via `usesKF8`
and recorded `parsedChapter(at:).text.length` for the first 22 spine items or
the entire book if shorter. All 40 opened in both runs (783 items per run).
The window test uses byte-identical local copies, an isolated library and the
original file URL for the session. No EPUB export or conversion is involved.

### Lost MOBI6 sections

The old splitter left a closing page-break tag at the beginning of the next
HTML fragment. The parser could return an empty chapter. The fix consumes
a matching end tag separated only by ASCII whitespace and preserves the
opening byte offset used in spine identifiers.

We repeated the comparison over **all 453 items** in the eight MOBI6 books.
43 previously empty items gained 925,736 UTF-16 units. No previously
nonempty item changed length. Length equality does not prove text identity.
14 items still have zero text, which can include image-only pages and empty
boundaries. This check alone cannot classify them as correct or defective.

| MOBI6 title | Items with restored text |
| --- | ---: |
| 国富论 | 17 |
| Practical SQL | 1 |
| 14 Habits of Highly Productive Developers | 7 |
| The Master Money Blueprint | 4 |
| What's Your Problem? | 14 |

The two synthetic tests cover paired and self-closing tags, case, whitespace,
nonempty elements, UTF-8 byte offsets and a filepos target inside the closing tag.
Both passed with `swift test --package-path Libraries/EBook --filter KindlePageBreakTests`.

### Historical Quartz window checks

A test-only entry point hosted the production `EBookSession.readingSurface`
in an AppKit window. Single column, 760 × 900 points at 2×, instant page
turns, HarfBuzz and the default non-EPUB system renderer (Metal disabled).
The probe checks the native publication type and absence of an EPUB revision.
It invokes session navigation directly, without simulating mouse gestures.
ScreenCaptureKit captured only the test window on opening, jumping to a text
section, moving forward and moving back. The comparison excluded the 64-pixel
title bar. These are sample checks, not a visual review of every page.

In *14 Habits*, the old build displayed the contents but section 2 opened
blank, moved to another blank section and returned blank. With the fix,
section 2 contains 23,727 UTF-16 units and nine pages. The first two pages
showed different English text and navigating back restored the first page.
In *国富论*, section 8 recovered 30,215 units across 48 pages, including
the illustrated portrait on the second page.

| Original | Native format | Section (zero-based) | Pages | Changed pixels forward | Changed pixels back vs. initial section page |
| --- | --- | ---: | ---: | ---: | ---: |
| 历史深处的民国壹晚清 | AZW3 KF8 | 5 | 32 | 256662 | 0 |
| Financially Forward | AZW3 KF8 | 5 | 6 | 392817 | 0 |
| 大明王朝的七张面孔 | Hybrid MOBI KF8 | 4 | 14 | 257471 | 0 |
| 国富论 | MOBI6 | 8 | 48 | 425610 | 0 |
| 14 Habits of Highly Productive Developers | MOBI6 | 2 | 9 | 317191 | 0 |
| Automate the Boring Stuff with Python | MOBI6 | 8 | 13 | 295992 | 0 |
| Practical SQL | MOBI6 | 7 | 3 | 329829 | 0 |
| The Master Money Blueprint | MOBI6 | 3 | 28 | 307865 | 0 |

### Reproducing the current Metal window checks

From a committed checkout with the local signing configuration, package cache,
sibling kernstride checkout and macOS screen capture access, run the following
with an absolute path to a local original. Choose a multi-page text section
or omit KINDLE_SECTION to probe the first long section.

```sh
swift test --package-path Libraries/EBook --filter 'ContainerTests|KindlePageBreakTests'
KINDLE_FILE="/path/to/original.mobi" KINDLE_SECTION=2 bash Tools/FixedPageQA/kindle.sh
```

All eight focused tests passed. The script builds HEAD, prints its temporary
workspace and saves eight private PNGs and a log in results. Run
`python3 Tools/FixedPageQA/kindle_metrics.py /path/to/results` with Pillow
and NumPy for the 2x measurements below. Inspect the images
and compare page-1 with page-2 and page-3 respectively. For the 2× geometry
above use ImageMagick from the results directory (exit 1 means pixels differ).

```sh
magick compare -metric AE -extract 1520x1800+0+64 page-1.png page-2.png null:
magick compare -metric AE -extract 1520x1800+0+64 page-1.png page-3.png null:
```

### HB and Metal screen migration · 2026-12-28

The test used the same original files, zero-based sections and window geometry
listed above. The baseline was the Quartz reader at the MOBI6 fix, before the
screen migration. Both used local Release QA builds, fresh libraries, the same
font resources and HarfBuzz. The QA archive kept the prior library revisions
apart from the MOBI6 fix and the changed reader and artwork files. The signed
application was built separately from 64615a58 plus the production changes.
No original books, screenshots or temporary libraries are distributed.

The new reader requires Metal for EPUB, AZW3, dual-format KF8 and MOBI6.
It retains Kindle flow preferences. AppKit and UIKit handle interaction.
The turn effect can composite an image of the Metal frame, but cannot redraw
the text with Quartz. Cover generation and offscreen reference tests can
still use the system renderer. Expanded tables and formulas use Metal.
The eight originals cover reflow, not every fixed-layout or animated book.

#### Same-section turns

For each book we captured pages 1 and 2, returned, dragged, cleared the
selection, then alternated eight instant forward/back turns with 120 ms
between measurements. Each measurement starts at session arrow dispatch
and ends when a ScreenCaptureKit window image matches the expected page
on a 17 px sample grid. This includes capture and comparison time. It is
an upper bound on visible response, not a GPU timer or physical input
latency. All 64 Metal turns matched at the first capture. This method
cannot distinguish small differences below the capture interval.
The initial AppKit-only Metal experiment produced blank frames because
the host lacked an active SwiftUI scene. Those runs were discarded.
The host now supplies the active phase and rejects blank or identical targets.

Each cell lists **Quartz / Metal**. Footprint is the highest task physical
footprint sampled before or after each window capture during the timed loop.
It includes the QA host, font caches and graphics allocations. It is neither
continuous peak telemetry nor a measure of GPU memory alone.

| Original | Median ms | Peak sample MiB | Edge score |
| --- | ---: | ---: | ---: |
| 历史深处的民国壹晚清 | 32.50 / 35.07 | 1535.1 / 1477.5 | 133.76 / 134.44 |
| Financially Forward | 33.87 / 33.91 | 1586.1 / 1571.3 | 137.17 / 135.18 |
| 大明王朝的七张面孔 | 36.16 / 34.46 | 1741.4 / 1483.1 | 133.43 / 134.50 |
| 国富论 | 34.48 / 33.24 | 1457.6 / 1690.3 | 135.94 / 136.86 |
| 14 Habits | 34.48 / 34.00 | 1552.3 / 1529.1 | 133.99 / 134.94 |
| Automate the Boring Stuff | 34.43 / 34.92 | 1473.9 / 1659.9 | 136.91 / 134.41 |
| Practical SQL | 34.35 / 34.54 | 1474.2 / 1419.5 | 133.45 / 134.46 |
| The Master Money Blueprint | 32.66 / 34.52 | 1624.6 / 1602.2 | 133.19 / 134.24 |

Across 64 turns per build the median was 34.12 / 34.35 ms, P95 was
38.48 / 36.21 ms and maximum was 70.70 / 38.14 ms. Median sampled peak
across books was 1543.7 / 1550.2 MiB. These numbers do not establish a
general speed or memory improvement. Two illustrated books had noticeably
higher Metal samples despite similar response times.

#### Text and selection

The edge score is the sum of squared horizontal green-channel differences
divided by the sum of absolute differences. It uses the bottom half of the
first section page, or the full page when the lower half has fewer than
1000 dark pixels. Higher values indicate stronger transitions. Artwork,
glyph weights and antialiasing affect this proxy. It does not establish a
universal sharpness advantage.

The session started a two-unit selection one third into the page and extended
it 15 times at 25 ms intervals to 32 logical units. All 120 intermediate
ranges matched per build. This exercises the drag callbacks, not physical
mouse event delivery. The final drag, clear, saved green mark and removed
mark were checked at native resolution. The mark test dismisses the transient
selection immediately after saving, matching the desktop menu.

On white paper, the old translucent fill shifted median dark stroke RGB
from (31,31,31) to (122,97,36) in all eight books. The same shift occurred
on Metal before the overlay fix. Multiply blending now keeps drag ink
at (31,28,20). Saved green marks left it at (31,31,31) across all eight.
No changed pixels were found outside the selected rows plus a one-pixel
antialias margin. Clear, back and removal each reproduced the original
content exactly. Dark paper uses screen blending to preserve light ink.
These measurements cover the light theme only.

The QA host also injected an unavailable Metal device for each original
and required a Metal error with no active layout. This is an injected failure,
not a test on hardware lacking Metal. Twelve focused package tests passed,
including native container checks and Metal rendering of cropped table tiles,
vector formulas and image formulas in horizontal and vertical layouts.

#### Illustrated-book memory follow-up

A separate diagnostic run replaced screenshot polling **during the turn loop**
with a 160 ms wait and a footprint sample after each of 40 alternating turns.
It retained the same setup and initial capture sequence. All three books
alternated between the expected page indices. Numbers below are MiB.

| Title | Before loop | First eight high | Last eight high | End |
| --- | ---: | ---: | ---: | ---: |
| 历史深处的民国壹晚清 | 1464.3 | 1473.4 | 1463.0 | 1463.0 |
| 国富论 | 1439.6 | 1682.6 | 1688.0 | 1652.3 |
| Automate the Boring Stuff | 1367.5 | 1622.9 | 1623.2 | 1598.9 |

The two illustrated samples still showed a step up during the first eight
turns without screenshot polling. The final eight stayed within 6 MiB of
the first eight. A separate vmmap sample for 国富论 showed dirty memory in
`owned unmapped (graphics)` moving from 262.7 to 470.7 MiB. This does not
identify a specific allocation or prove a leak. The additional footprint
remains a limitation. This diagnostic did not measure display latency.

#### Metal neighbor retention on reversal (2026-12-28)

We repeated the same macOS Release window test with the Metal reader from
`851fd4d2` and the cache change. Both QA builds used the same isolated source
snapshot, original files, section indices, scale and frame logging. No EPUB
conversion or Quartz display was involved.

Both visible textures already hit on every measured turn. The third cache
slot alternated between two unused neighbors, including a page across the
section boundary. Disabling prefetch in a diagnostic build removed the rise
in both illustrated books. With prefetch enabled, the old window completed
eight more speculative draws per eight turns. The updated window completed
zero during that loop. The device allocation counter did not grow by hundreds
of MiB, so the footprint change cannot be attributed to retained texture
bytes alone.

The window tracks whether a prefetched frame has ever been displayed. When
the two most recent pages would evict their unused outer neighbor to admit
the opposite one, both neighbors can stay within the existing 144 MiB cap.
The next ordinary insertion returns to three slots. The tradeoff is one
extra resident frame on reversal. For 国富论 the cache settled at 65.4 MiB
instead of alternating between 43.2 and 55.0 MiB. The budget includes image
storage and referenced bitmaps. It is separate from the process footprint.

**Eight measured turns per title.** Each pair is old / new. Growth is the
highest sampled footprint including the initial sample minus that initial
sample. Zero means no observed increase. The edge score was identical.

| Original | Peak MiB | Growth MiB | Median ms | Edge |
| --- | ---: | ---: | ---: | ---: |
| 国富论 | 1768.2 / 1423.1 | 243.4 / 0.0 | 35.87 / 34.86 | 136.86 |
| Automate the Boring Stuff | 1787.8 / 1374.0 | 253.3 / 9.7 | 35.98 / 34.50 | 134.41 |
| 历史深处的民国壹晚清 | 1547.7 / 1569.8 | 10.2 / 0.7 | 35.15 / 36.55 | 134.44 |
| 14 Habits of Highly Productive Developers | 1537.4 / 1523.2 | 15.0 / 3.3 | 35.39 / 35.49 | 134.94 |
| 大明王朝的七张面孔 | 1467.5 / 1543.3 | 9.3 / 0.0 | 35.56 / 36.36 | 134.50 |
| Practical SQL | 1441.6 / 1529.5 | 15.0 / 1.4 | 35.16 / 36.49 | 134.46 |
| Financially Forward | 1459.3 / 1710.4 | 14.1 / 8.8 | 36.15 / 35.74 | 135.18 |
| The Master Money Blueprint | 1572.8 / 1597.9 | 2.7 / 3.7 | 35.27 / 34.50 | 134.24 |

All 64 turns per build matched at first capture. P50/P95/max in ms were
35.56/40.20/43.25 and 35.54/45.46/50.17. The median was stable, but the
tail was slower during the new run, which overlapped a Release build.
Absolute peaks rose on five other books. Financially Forward started at
1701.6 vs 1445.2 MiB and ended at 1457.1 vs 1455.1 MiB. Small in-loop
growth cannot establish lower total memory across titles.

The two target pages, drag and green mark had zero changed RGB pixels
between versions in all 32 comparisons below the 64 px title bar.
Returning, clearing selection and removing a mark restored the original
page exactly. This measures consistency at the tested 2× scale.

**Forty turns without capture polling.** Set `KINDLE_STRESS=1` with the
same QA inputs. After setup each turn waits 160 ms, checks the expected
index, then samples footprint and Metal device allocation. Both builds
passed all 80 index checks. Values are MiB. These samples cannot detect
brief spikes or measure presentation latency.

| Original | Build | Start | Peak | Growth | End | Max sampled device allocation |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 国富论 | Old | 1584.9 | 1833.9 | 249.0 | 1798.1 | 36.1 |
| 国富论 | New | 1450.5 | 1451.1 | 0.6 | 1192.8 | 46.6 |
| Automate the Boring Stuff | Old | 1420.3 | 1675.7 | 255.4 | 1651.6 | 36.5 |
| Automate the Boring Stuff | New | 1418.3 | 1428.3 | 10.1 | 1170.5 | 47.0 |

The focused Metal tests `testMetalNeighborReversal`, `testBookPageCache`
and `testRenderWindowLifetime` passed in the isolated package. They cover
unused neighbor hits, promotion counts, eviction after advancing, a budget
one byte below the four-frame cost and zero charged CPU/GPU bytes and
outstanding jobs after drain. The shared Metal window also serves EPUB.
This run only exercised the eight native Kindle originals.

**Repeat after the Release build finished.** Financially Forward, 14 Habits
and Practical SQL contributed 24 turns per version. P50/P95/max were
34.53/37.51/39.37 ms before and 34.73/37.96/38.15 ms after. The 50 ms
outlier did not recur. In that order, peak samples were 1565.7 / 1598.8,
1559.3 / 1602.2 and 1381.9 / 1390.6 MiB. Growth was 16.6 / 3.1,
22.4 / 1.1 and 10.5 / 0.0 MiB. The repeat again shows a cost in absolute
residency and a reduction in turn-time growth. All 12 RGB pairs matched.

### Shared Metal page transitions on macOS and iPad

The reflow readers now hand the immutable Metal frame and its viewport
mapping to a shared Metal view. It retains the frame through command
completion, including the destination of a drag. macOS slides a flat
sheet over the live page with display-linked smoothstep timing. iPad keeps
the curled mesh, reverse shading and shadow. Only the reading surface moves.
The Mac overlay survives the transient absence of a published frame and
reuses its view across turns, releasing both page references when hidden.
A scene requires a sampleable texture. When one is unavailable, when
motion is reduced or when instant turns are selected, navigation can
proceed without a transition. No screenshot or Quartz page rendering is
needed by the new effects.

#### Measurement

Run `TURN_HZ=120 KINDLE_SECTION=8 KINDLE_FILE=... bash Tools/FixedPageQA/kindle.sh`
on a Mac with a matching display, then repeat with 60. Each run imports an
original into an isolated library. The QA window hosts the native session
and reading surface at 760 × 900 pt, 2×. It uses the same first two pages
and reference captures as the instant test. For EPUB use the original
fourth edition of Physically Based Rendering, section 9. This harness
does not include the full library UI or full-window reader chrome.

For each screen and title, eight alternating arrow commands followed two
warm-up turns. ScreenCaptureKit sampled the window at a requested 120 Hz.
We hashed a grid of green-channel samples inside the content area and
compared successive hashes using presentation timestamps in the first
300 ms. Each settled page also had to match its reference grid and index.
We excluded exploratory runs with unexpected navigation during warm-up.
The final harness ignores unrelated pointer and keyboard input in the QA
window. The comparison used the same isolated Metal reader baseline as
the cache tests with animation enabled. Builds running in parallel may
affect scheduling.

Dispatch measures synchronous session work. First and last change are
relative to arrow dispatch, excluding physical keyboard latency. Observed
fps is the number of intervals between changed samples divided by their
total duration within turns. For each such interval we estimate missed
updates as max(0, round(interval × nominal Hz) − 1). Window timestamps can
jitter or coalesce and ProMotion is adaptive. These are capture estimates,
not physical scanout or GPU drop counters. The measured rate can slightly
exceed the nominal refresh rate. A single change supplies no intervals.

Process physical footprint includes graphics allocations and capture,
sampled before the loop and about every 20 ms. Growth is peak minus start.
Extra growth measures how far later turns exceeded the first turn's peak.
Memory summaries use medians across books. Run `turn_metrics.py` on the
result directories for one version at a time.

#### Results

The Mac with a 120 Hz built-in screen ran all nine titles. A 60 Hz external
screen ran the first five titles, covering EPUB, MOBI6, AZW3 and dual-format
KF8. All 224 measured turns landed on the expected pages. The old overlay
was removed when the scene briefly became nil during publication. Despite
animation being enabled, we saw one content change per turn on every old
run. Its animation fps and missed intervals are therefore unavailable.

| Hz | Build | Turns | Changes | Dispatch ms | First ms | Last ms | Observed fps | Missed / intervals | Peak MiB | Growth MiB | Extra MiB |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 120 | Old | 72 | 72 | 2.13 | 20.93 | 20.93 | — | — | 1400.3 | 88.1 | 75.2 |
| 120 | New | 72 | 1572 | 0.42 | 20.45 | 222.05 | 103.4 | 84 / 1584 | 1594.4 | 229.7 | 1.3 |
| 60 | Old | 40 | 40 | 2.20 | 21.35 | 21.35 | — | — | 1351.7 | 84.3 | 73.4 |
| 60 | New | 40 | 529 | 0.42 | 25.37 | 225.28 | 61.1 | 1 / 490 | 1557.3 | 227.8 | 0.7 |

The transition now has intermediate frames. First visible change was
similar on the built-in screen and 4.02 ms later on the external screen.
The effect takes about 0.22 s to finish visibly. Reuse limited growth
after the first measured turn, but peak footprint was substantially
higher on both screens. This comparison cannot isolate the cost of
the drawable pool from other graphics and window-capture allocations.

Pairs below are old / new. Cadence columns cover the new version.

| Hz | Original | First ms | Peak MiB | fps | Missed / intervals |
| ---: | --- | ---: | ---: | ---: | ---: |
| 120 | Physically Based Rendering, 4e | 19.91 / 17.38 | 1449.1 / 1651.1 | 99.5 | 17 / 179 |
| 120 | 国富论 | 18.66 / 18.42 | 1380.6 / 1438.6 | 107.0 | 5 / 176 |
| 120 | Automate the Boring Stuff | 22.02 / 18.84 | 1494.2 / 1673.9 | 101.3 | 10 / 177 |
| 120 | 历史深处的民国壹晚清 | 20.86 / 19.57 | 1433.4 / 1489.3 | 106.8 | 6 / 179 |
| 120 | 大明王朝的七张面孔 | 20.79 / 20.87 | 1385.9 / 1572.5 | 100.0 | 13 / 175 |
| 120 | 14 Habits of Highly Productive Developers | 22.75 / 19.47 | 1425.4 / 1597.3 | 99.1 | 16 / 175 |
| 120 | Practical SQL | 21.79 / 22.02 | 1360.5 / 1594.4 | 103.3 | 9 / 175 |
| 120 | Financially Forward | 22.67 / 27.04 | 1400.3 / 1545.3 | 105.2 | 6 / 171 |
| 120 | The Master Money Blueprint | 21.52 / 21.36 | 1387.1 / 1617.2 | 108.3 | 2 / 177 |
| 60 | Physically Based Rendering, 4e | 23.82 / 19.39 | 1351.7 / 1568.4 | 62.1 | 0 / 102 |
| 60 | 国富论 | 19.69 / 20.67 | 1343.0 / 1531.4 | 61.1 | 1 / 100 |
| 60 | Automate the Boring Stuff | 20.52 / 26.96 | 1502.1 / 1388.9 | 60.3 | 0 / 96 |
| 60 | 历史深处的民国壹晚清 | 21.60 / 27.50 | 1329.7 / 1595.8 | 60.6 | 0 / 96 |
| 60 | 大明王朝的七张面孔 | 20.96 / 27.58 | 1433.8 / 1557.3 | 61.1 | 0 / 96 |

All 42 pairs of settled page images (first, second and return) matched
pixel-for-pixel below the title bar. An additional PBRT window capture
showed the outgoing text sliding over the arriving illustration. The
standalone Mac test exercised 24 rapid forward/back commands and the
nil-scene handoff. The geometry test checked 300 curl meshes with maximum
anchor error below 0.000033 pt. No physical iPad cadence was measured.

The signed macOS Release and unsigned generic iPad Release built successfully
from isolated sources. The iPad build included the separate highlight guard
fix and a fresh device speech library from the adjacent KernStride checkout.

### Reusing published pages and curl surfaces (2026-12-28)

Compared 98803090 with the five reader source changes in this revision in
isolated builds. Mac command slides reuse the existing Metal page image
when there are no patches or playback updates. Core Animation translates
the outgoing sheet. Interactive turns still use a Metal view. On iPad
the curl reuses its view with memoryless depth storage. Commands navigate
through the live session immediately. Reversible drags retain the preview.

Each pair below is baseline / candidate. Each build ran nine originals per
display, eight alternating arrow commands per book, 432 timed turns total.
Times are pooled medians from the command to dispatch return and to the
first and last observed updates within 300 ms. These are warm same-section
turns in the reader QA hosts. They exclude hardware input and chapter loading.

| Display | Dispatch ms | First ms | Last ms | Observed fps | Estimated missed intervals | Miss rate |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Mac 120 Hz | 0.42 / 0.29 | 20.55 / 18.40 | 221.61 / 222.43 | 100.2 / 109.8 | 145 of 1606 / 9 of 1617 | 9.03% / 0.56% |
| Mac 60 Hz | 0.38 / 0.27 | 26.21 / 20.26 | 224.12 / 216.95 | 59.7 / 61.2 | 21 of 877 / 0 of 868 | 2.39% / 0% |
| iPad Pro M5 120 Hz | 2.16 / 0.79 | 17.97 / 24.14 | 262.75 / 255.18 | 113.2 / 118.9 | 120 of 2123 / 18 of 1987 | 5.65% / 0.91% |

| Display | Peak MiB | Growth over warm start MiB | Additional peak after first turn MiB |
| --- | ---: | ---: | ---: |
| Mac 120 Hz | 1517.8 / 1328.8 | 230.3 / 14.9 | 2.1 / 2.9 |
| Mac 60 Hz | 1560.0 / 1322.7 | 230.0 / 14.3 | 3.6 / 1.8 |
| iPad 120 Hz | 466.6 / 415.8 | 117.2 / 10.2 | 21.3 / 0.4 |

Memory columns are independent medians of nine process footprint statistics.
Each run sampled at the start and 22 times per turn at roughly 20 ms intervals.
Short spikes can escape sampling. Capture and app allocations count toward
process memory. These figures cannot isolate GPU storage.

Mac uses changed ScreenCaptureKit window grid samples. Capture coalescing
and timestamp jitter can affect gaps and produce estimates above 60 fps.
The physical iPad used landscape at 1376 × 975 pt and Metal curl drawable
presentation times. There were 158 / 82 zero timestamps during the timed
loops, excluded from valid presentations. A first drawable can look almost
flat. The two instruments measure different events. Estimated misses sum
max(0, round(interval × Hz) − 1) between successive valid observations
within a turn. They exclude initial waits and trailing gaps and cannot
establish the total number of dropped frames.

The iPad first valid presentation regressed by 6.17 ms across the pooled
sample and was slower for all nine titles. Submitting the leading edge
early reduced the intermediate build's 33.68 ms to 24.14 ms. Practical SQL
also gained 0.5 MiB of peak footprint on iPad. Mac first response improved
overall but regressed for 国富论 at 120 Hz and PBRT at 60 Hz.
All 54 settled Mac RGB pairs matched below the top 64 pixels. PBRT
mid-slide captures showed both directions. The AppKit regression covers
24 rapid commands, nil scene handoff, image reuse and reversal cleanup.

The first iPad baseline run of 国富论 had a 7.49 s interruption and was
repeated on the same binary. Five Mac 60 Hz baseline runs that overlapped
a build were repeated (PBRT and the four titles following it below).
The iPad harness checks section and page on each turn. Run from a committed
checkout with EBOOK_TURN_FIXTURES set to a private directory using
`bash Tools/FixedPageQA/motion.sh <UDID>`. In table order the file and
section arguments are `4.mobi:8 3.mobi:8 1.azw3:5 14.mobi:4 5.epub:9
24.mobi:2 12.mobi:7 21.azw3:5 27.mobi:3`. Use turn_metrics.py on the
result directories separately for each device and build.

| Display Hz | Original | First ms | Observed fps | Estimated misses | Peak MiB |
| --- | --- | ---: | ---: | ---: | ---: |
| Mac 120 | 国富论 | 15.32 / 16.82 | 101.9 / 111.2 | 11 / 0 | 1416.3 / 1222.2 |
| Mac 120 | Automate the Boring Stuff | 21.55 / 19.47 | 99.3 / 110.4 | 19 / 2 | 1392.2 / 1123.5 |
| Mac 120 | 历史深处的民国壹晚清 | 20.29 / 16.06 | 105.0 / 110.2 | 9 / 0 | 1513.3 / 1283.4 |
| Mac 120 | 大明王朝的七张面孔 | 19.62 / 19.55 | 97.6 / 110.6 | 21 / 1 | 1491.1 / 1293.4 |
| Mac 120 | Physically Based Rendering, 4e | 19.35 / 17.72 | 93.4 / 110.9 | 27 / 0 | 1585.8 / 1367.9 |
| Mac 120 | 14 Habits of Highly Productive Developers | 20.35 / 19.74 | 99.1 / 107.7 | 17 / 1 | 1680.4 / 1328.8 |
| Mac 120 | Practical SQL | 21.74 / 20.30 | 103.0 / 109.5 | 12 / 0 | 1517.8 / 1336.6 |
| Mac 120 | Financially Forward | 24.78 / 20.52 | 102.5 / 107.3 | 11 / 4 | 1604.1 / 1464.3 |
| Mac 120 | The Master Money Blueprint | 23.87 / 18.00 | 100.3 / 110.2 | 18 / 1 | 1632.2 / 1361.5 |
| Mac 60 | 国富论 | 20.22 / 16.39 | 59.4 / 62.4 | 2 / 0 | 1454.9 / 1160.4 |
| Mac 60 | Automate the Boring Stuff | 31.33 / 21.30 | 59.0 / 60.4 | 3 / 0 | 1414.2 / 1218.3 |
| Mac 60 | 历史深处的民国壹晚清 | 29.21 / 19.53 | 59.6 / 61.5 | 2 / 0 | 1447.7 / 1222.8 |
| Mac 60 | 大明王朝的七张面孔 | 25.69 / 22.19 | 59.8 / 62.1 | 1 / 0 | 1594.8 / 1331.3 |
| Mac 60 | Physically Based Rendering, 4e | 18.42 / 20.58 | 61.5 / 61.1 | 2 / 0 | 1560.0 / 1326.5 |
| Mac 60 | 14 Habits of Highly Productive Developers | 27.87 / 20.66 | 60.3 / 61.1 | 2 / 0 | 1562.5 / 1342.0 |
| Mac 60 | Practical SQL | 29.61 / 19.49 | 57.3 / 61.1 | 6 / 0 | 1456.8 / 1157.2 |
| Mac 60 | Financially Forward | 26.04 / 19.59 | 60.2 / 60.4 | 2 / 0 | 1698.9 / 1345.9 |
| Mac 60 | The Master Money Blueprint | 27.61 / 20.21 | 60.0 / 60.4 | 1 / 0 | 1567.7 / 1322.7 |
| iPad 120 | 国富论 | 17.86 / 23.75 | 113.4 / 120.0 | 13 / 0 | 516.9 / 469.1 |
| iPad 120 | Automate the Boring Stuff | 15.80 / 21.86 | 114.8 / 120.0 | 10 / 0 | 466.6 / 415.8 |
| iPad 120 | 历史深处的民国壹晚清 | 18.42 / 30.37 | 111.5 / 117.8 | 17 / 4 | 418.9 / 359.5 |
| iPad 120 | 大明王朝的七张面孔 | 17.17 / 23.47 | 115.8 / 118.4 | 8 / 3 | 441.1 / 385.7 |
| iPad 120 | Physically Based Rendering, 4e | 16.91 / 23.38 | 115.8 / 120.0 | 8 / 0 | 555.5 / 512.7 |
| iPad 120 | 14 Habits of Highly Productive Developers | 21.31 / 33.89 | 108.8 / 117.3 | 23 / 5 | 442.7 / 391.8 |
| iPad 120 | Practical SQL | 18.01 / 19.65 | 116.3 / 119.4 | 7 / 1 | 491.5 / 492.0 |
| iPad 120 | Financially Forward | 18.07 / 23.74 | 110.7 / 118.4 | 19 / 3 | 512.7 / 421.2 |
| iPad 120 | The Master Money Blueprint | 21.02 / 31.24 | 112.4 / 118.9 | 15 / 2 | 456.5 / 409.6 |

### PBRT fourth edition, Mac two-column contents

At 1440 × 900 pt, turning from the front matter to page 7 (spine 6,
page index 0) reproduced a Metal budget error. The first normal blend
group had 73 distinct input textures for 162 draws. MVG rejected the
group before submission because a batch accepts at most 64 inputs.
Seven consecutive contents spreads failed in the baseline run.

MVG now splits oversized normal groups into ordered batches on a transparent
intermediate surface, applying the outer clip and opacity once. The Metal
input limit remains 64. The regression compares independent texture inputs
against two reused textures with equivalent pixels, including 73 opaque
inputs and 65 and 129 inputs at half opacity. The tolerance is one level
per 8-bit channel.

The isolated Mac reader opened the original EPUB using HarfBuzz and Metal.
All eight contents spreads rendered in order. Seven backward turns returned
identical PNG captures for every revisited spread. A separate run opening
spine 6 directly also matched the first capture after forward and back.
All 143 MVGTests passed on the Mac GPU host.

### PBRT fourth edition, CSS links and mixed-font underlines (macOS)

Opened the original EPUB in Apple Books at 730 × 980 and 1728 × 1084 pt.
Both windows showed the book's inline contents without underlines. The
wide window placed About the Authors beside Contents. The isolated
Synomancer reader used a 1440 × 900 pt content area at 2× and forced
single and double columns independently. Pagination and margins differ.

The book sets black link ink and no decoration for link, visited and
active states. Hover uses red without decoration. Nested spans supply
additional colors. Both readers showed gray numbering, an orange chapter
number, an olive introduction title and black lower-level entries.
Apple Books showed some blue subsection titles. Synomancer uses the
declared black there. The font class on Literate Programming supplies
a family without a color override. The comparison checks styling and
navigation, not pixel parity with Apple Books.

The baseline and candidate used the same original and viewport. Count
the atlas sources referenced by one page at replay, including the direct
Metal text pass. Exclude cover bitmaps, prefetches, repeated frames and
extra captures for pointer states. These counts are neither memory
measurements nor a count of unique glyphs.

| Contents at spine 6 | Baseline atlas inputs | New atlas inputs | Pages in section |
| --- | ---: | ---: | ---: |
| Single, first screen | 37 | 1 | 15 |
| Double, first screen | 73 | 2 | 8 |
| Double, second screen | 84 | 2 | 8 |

Removing unwanted decoration paths lets adjacent text share an atlas.
The general Metal batch limit and the oversized-layer fix remain in place.
The macOS reader tracks visited destinations within the reading surface.
It uses no browser history. Pointer states change text ink and decoration
without changing line breaks. Dark reflow pages retain reader contrast.

For a separate control, changed only the CSS link decoration to underline
in a temporary private copy. On the first double-column contents screen,
the 1.6 number, gap and title all covered rows 521–523 of the 2880 × 1864
window capture, including antialiased edges. The number remained gray
and the title black. The original file was left intact. A synthetic
mixed-size bold and monospace fixture also checks the same Y and height
for the separate painted paths, active removal and visited color.

The CSS package passed 34 tests. The 16 selected EBook tests passed,
including link state specificity, screen baselines, chapter spreads,
atlas text, annotation underlines and PBRT Metal highlight colors.

Navigation check: generated AppKit mouse movement, press and release
events inside the isolated Mac reader window, targeting the 1.1 link.
Both column settings moved from contents (6, 0) to (9, 0). The settled
captures show the uppercase heading 1.1 LITERATE PROGRAMMING. The double
layout opens the target on the right with a blank left leaf. The probe's
case-sensitive mixed-case substring check returned false, so the section,
page and rendered heading were checked together. Early timed shots caught
a blank or previous frame. One inactive-window replay stayed at the contents.
Bringing the QA window forward and waiting for the destination confirmed
the jump. Hover captures show red text and unchanged gray numbering.
These are reader-window input checks, not physical mouse latency tests.

### PBRT fourth edition, cover and direct chapter jumps (macOS)

Used the unmodified original in Apple Books and the native HB + Metal
reader. The previous two-column run showed a cover paired with the
title, then an empty leading leaf on a direct section 1.1 jump.
Two independent issues affected the spread. Joining the declared cover
changed the parity of subsequent leaves. A link into a chapter that
began on a trailing leaf could also install that leaf in isolation.

In Apple Books at 1728 × 1084, the inline contents appeared opposite
About the Authors. Clicking 1.1 reached Introduction and 1.1 on the
left. Going back showed the end of the preface on the left and the
illustrated Chapter One opener on the right. The supplied iPad reference
pairs that opener with Introduction. Different pagination can produce
either pairing. Compare the reading order and occupied leaves across
apps, not absolute page numbers.

The isolated macOS reader window used generated AppKit events, instant
turns and ScreenCaptureKit captures at 2×. The cover appeared alone and
centered. The first contents spread paired spine items 5 and 6. A
forward turn and return restored that pairing. Indices below are zero-based.

| Content size | Target | Settled spread | Next spread | Previous spread from target |
| --- | --- | --- | --- | --- |
| 1440 × 900 | Chapter 01 and 1.1 | 9 page 0, Introduction and illustration | 9 page 1 | 7 page 5 with 8 |
| 1280 × 900 | 1.1 and direct section 9 | 8 with 9 page 0, opener and Introduction | 9 page 1 | 7 page 5 |

For each row, the captured target PNG matched both the forward/back
and back/forward returns byte for byte within the same run. The 1.1
link resolved to chapter001.xhtml#h1-9 at UTF-16 offset 1348. One early
untraced replay landed on the next spread and another missed the link.
Two instrumented 1440-wide runs, including a repeat at the original
coordinates, confirmed the fragment and page 0. The cause of the early
replay discrepancy was not established.

Six focused EBook tests passed with the original EPUB fixture enabled.
The new cover test resolves a title before opening its cover, checks
both document and image references, and retains ordinary illustration
pairing. No book assets or screenshots are distributed.

ReaderLibraryTests --ebook-containers passed, including a bookmark jump
to the second leaf, logical progress, both footer numbers and the next
turn. The isolated unoptimized test copy qualified an unrelated ambiguous
PDFWidgetCellState as PDFKit.PDFWidgetCellState and reused its compiled
modules. The production Release build used the normal signing settings
and no test instrumentation.

## 实施进展

### 九包联合验收中的表格选区与 PDF 搜索

整页选区和快照通过同一个 TableViewport.pageRect 映射到页面。完全可见的矩形平移时保留原始宽高，只在超出表格或裁切范围时计算交集。页缓存用窗口的 pageHits 验证命中，分带读回次数单独计量。

iOS 安装字体可能让康熙部首和统一表意文字共用字形，PDF 反向映射会把“文”读成“⽂”。[PDF 搜索层](Sources/EBookSystemRenderer/PDFText.swift) 对有冲突且无法取得原字体文件的横排单字形簇，使用随包思源黑体的对应字形，按原进宽缩放并保留位置。屏幕和 PDF 的可见轮廓沿用原排版。普通正文和伸展路径文字均检查原文查找及高亮位置。

共享快照已覆盖的页面类型见本节。后续实现边界与数据见[第 28–39 阶段实施与验收](#第-2839-阶段实施与验收)。

| 环节 | 当前交付 | 验收边界 |
| --- | --- | --- |
| 容器与格式 | 出版物基础、EPUB、Kindle 容器、KF8 与 MOBI 解码 | 书库授权、版本选择与同步归宿主 |
| 章节与样式 | 共享标记、章节缓存、CSS 解析与计算 | 书内资源和属性语义由 EBook 适配 |
| 排版 | EBookLayout 已承接分页和固定页，接入受支持的书内 SVG 场景 | 复杂书内对象和原文交互仍需书籍上下文 |
| 输出 | EBookRendering 与 EBookSystemRenderer 已拆分，系统路径可重放共享 SVG。EBookRenderer 可选择绘制静态固定单页、带行内图文或普通表格的横排正文、带行内图片、公式、注音、纵中横、横排块和表格的竖排单页、横排、竖排及横竖混排正文的跨章双页和连续滚动视口（横排和竖排的跨章双页及连续滚动均支持普通表格与独立滚动表格） | 复杂正文和其他双页类型仍需分别接入和验收 |

接口检查只确认调用方向。涉及排版或后端切换时，须对照本文章节中的实际书页、原文映射和异常输入。

### 固定单页的共享快照

第一阶段在布局仍有效时封存静态固定页的有序绘制命令、图像资源、纸张坐标与链接命中几何。快照不持有布局或延迟读取。
系统与 Metal 消费相同的 sRGB 资源和裁切，命中坐标按同一裁切转换为页面点。当前支持纯色填充和现有共享 SVG 场景、
普通位图图层、仿射变换和简单裁切。含正文、活动覆盖层、书内专有画刷或复杂合成的页面继续走已有的系统绘制路径。

实验后端通过 EBookRenderer 的 Reader SPI 注入，默认路径仍为系统绘制。首阶段输出完整图片供对照，Metal 暂使用读回。
预算不足或可恢复的设备错误使用原快照完整绘制一次系统图像，取消或无效数据错误直接传播。
固定页回归沿用每通道平均差小于 3、通道最大差超过 32 的像素占比小于 5.5% 的阈值，并独立核对样点、链接、裁切与页内位置。

macOS 与 iPad Pro（M5）真机用同一组 `static-svg.epub` 和 `raster-image.epub` 验证了整页与二倍倍率裁切。
系统与 Metal 的最大每通道平均差为 0.105，超过 32 的像素占比为 0%。实际限缩 MVG 的 GPU 预算后，
整页系统回退与直接系统绘制逐字节一致。

### 普通横排正文的共享快照

布局层从已有的 Core Text 行提取实际字形、位置、基线、字色及字体租约，同时封存页首和选区 CFI、
选区矩形及朗读传入的高亮矩形。画面重放使用同一份不可变快照，无需重新塑形或访问排版对象。
Core Graphics 直接用冻结字体绘制。实验性的 Metal 路径使用 MVG 原生字形图集，在最终设备坐标生成覆盖率后合成。
系统仍为默认，预算不足沿用整页系统回退。行内图片和公式的支持见[横排正文的行内图片和公式](#横排正文的行内图片和公式)。

`horizontal-text.epub` 在 Mac 和 iPad 真机对照整页及二倍倍率裁切，核对了组合字素选区、重排后 CFI、
页内朗读高亮切换和预算回退。像素阈值沿用固定单页。原有系统路径与共享快照的系统路径也分别作像素对照。
系统与 Metal 的最大平均通道差在 Mac 为 2.710，超差像素占比最高 5.233%。iPad Pro（M5）真机最大平均通道差为
0.028，超差像素占比为 0%。受限 GPU 预算下的完整系统回退与直接系统绘制逐字节一致。

### 横排跨章双页的共享快照

第三阶段使用现有 Core Text 跨章续排。当本章末页与下一章首页同屏时，按书脊阅读顺序封存两页字形、裁切、字体资源和标记。
两页共用一个画布、设备倍率和原点，各自保留所属书脊、页首 CFI 及选区 CFI。跨章选区分别记录两章的原文端点。
从右向左阅读时，两侧在画布上的位置互换，书脊顺序保持一致。中缝不命中正文。

常态阅读与翻页捕获使用整组系统绘制，保留原有的分侧交互和光标。Core Graphics 在同一个位图完成双页合成。
实验性 Metal 路径将两页列表编入同一个输出，保留各章的字体资源域。任一页或整组遇到可恢复的 MVG 错误时，
直接用同一快照完成整组系统绘制。复杂页面沿用原有系统绘制，两页一起提交。

macOS 与 iPad Pro（M5）真机使用同一份 `cross-chapter-spread.epub`，并回归此前的三份样书。
测试覆盖左右阅读方向、整幅画布和二倍倍率裁切、两侧命中、跨章选区、CFI 往返与高亮跨章切换。
沿用平均通道差小于 3、通道差超过 32 的像素占比小于 5.5% 的阈值。跨章双页系统与 Metal 的最大平均通道差在 Mac 为
1.258，超差像素占比最高 2.517%。iPad 真机最大平均通道差为 0.020，超差像素占比为 0%。
实际缩减 MVG 预算，以及一页画面已准备后发生可恢复失败的测试，均得到与直接系统绘制逐字节一致的双页输出。

### 普通横排正文的连续滚动

第四阶段直接用现有的单页正文快照。阅读器按布局的自然滚动高度绘制原生滚动行，系统绘制仍为默认。
滚动由原有的惰性堆栈移动行，书脊项、页号、文内坐标和原文锚点沿用现有规则。复杂页面继续使用原生绘制入口。

实验性 Metal 路径按一次提交封存整个可见区域。每个可见片段持有已有页面快照、内容坐标和裁切矩形，
同一批页面快照可随新的滚动位置重新裁切。选区和朗读高亮与字形共用原点。滚动锚点和命中可通过
可见区域反算到原页坐标，再交给现有定位逻辑。Core Graphics 用同一份视口快照输出完整画面。
任一片段出现可恢复的 MVG 错误时，全视口重新用系统绘制。任务取消仍由协调器传播。

回归用 `horizontal-text.epub` 和 `cross-chapter-spread.epub` 检查同章跨页和跨章的连续滚动，
包括部分可见页、页首及页内续读位置、跨页选区 CFI 和朗读高亮切换。两端也回归此前的固定页样书。
两后端在视口局部坐标绘制。将同一片段整体移到远处的滚动坐标后，各后端的像素输出逐字节一致。
像素比较沿用平均通道差小于 3、通道差超过 32 的像素占比小于 5.5% 的阈值。
Mac 上连续滚动用例的最大平均通道差为 2.447，超差占比最高 4.719%。iPad Pro（M5）真机分别为 0.216 和 0.313%。
真实预算不足及已有片段渲染成功后出现资源错误时，整区回退与直接系统绘制逐字节一致。

### 横排正文的行内图片和公式

第五阶段从已有 Core Text 排版读取图片和公式的实际位置。页内先绘制正文，再按原有顺序绘制行内对象。
同一快照保存位图、可共享的书内 SVG、公式的字形和矢量笔画，以及书内提供的公式替代图。
公式的原文范围保留在阅读器的布局映射中。选区、CFI、朗读高亮和对象命中沿用同一份位置数据。

分页阅读和翻页捕获默认使用系统绘制。连续滚动和跨章双页复用已有快照入口。资源仍在加载或页面包含快照
尚未覆盖的内容时，继续使用原生绘制。Metal 只返回完整画面。任一对象发生 MVG 错误时，协调器用同一份快照重绘整页。

`inline-artwork.epub` 同时包含行内位图、SVG、MathML 根式与分数，以及书内公式替代图。
回归分别比较整页和二倍倍率裁切，检查各对象实际出墨、图片与公式命中、跨公式选区 CFI 和相同原文范围的朗读高亮。
像素阈值沿用平均通道差小于 3、通道差超过 32 的像素占比小于 5.5%。
Mac 系统位图快照关闭字体平滑以匹配 Metal，保留字形抗锯齿。使用同一批样书复测时，
普通横排正文在 1× 和 2× 的平均通道差分别为 0.027 和 0.022，超差像素占比均为 0%。
行内图文和公式的平均通道差分别为 0.029 和 0.019，超差像素占比分别为 0.0008% 和 0%。
两种倍率的系统渲染样张中，正文、根号、分数线和上下标均清晰可辨。
调整前 Mac 行内图文用例的最高超差像素占比为 2.565%。iPad Pro（M5）此前真机结果为 0.0008%。
真实预算不足及分别模拟图片、公式的绘制失败时，回退结果与系统直绘逐字节一致。

### 普通横排表格的共享快照

第六阶段复用现有表格分片，支持正文中的短表和独立分页的普通横排表格。原生绘制和快照封存共用网格绘制规则，
按原有顺序绘制背景、表头底色、边框、高亮、选区和单元格内容。快照中的网格、字形和行内对象与页面裁切一起交给系统或 Metal。
整页快照使用页面坐标，独立表格的原生视图按该表格的页面矩形裁切快照。局部滚动的宽表保留原有交互视图。

系统绘制仍为默认。Metal 用同一份页面快照绘制当前页，表格片段发生可恢复错误时用系统重绘整页。
重复表头沿用源单元格身份，跨页选区和续读 CFI 继续使用原文范围。朗读高亮通过同一个单元格映射绘制。

`horizontal-tables.epub` 覆盖随正文排版的短表、独立跨页表格、标题、合并单元格和两层重复表头。
回归比较整页及二倍倍率裁切，核对跨页的表格行完整性、原文命中、跨页选区 CFI、朗读高亮和整页失败回退。
像素阈值沿用平均通道差小于 3、通道差超过 32 的像素占比小于 5.5%。
Mac 的系统与 Metal 对照中，整页及二倍倍率裁切的最大平均通道差为 0.0445，独立表格分片为 0.1873，
超差像素占比均为 0%。实际预算不足及先完成局部绘制后注入片段错误时，整页回退与系统直绘逐字节一致。
iPad Pro（M5）真机用同一批样书通过 12 项回归。整页及二倍倍率裁切的最大平均通道差为 0.0445，
独立表格分片为 0.1870，超差像素占比均为 0%。整页回退与系统直绘逐字节一致。
iPad 模拟器的整页及二倍倍率裁切、独立表格分片也均无超差像素。

### 横向滚动的宽表

第七阶段将独立横排宽表的快照扩展到当前分片的完整宽度。原生滚动视图负责横向移动和裁切。
网格、文字、选区和朗读高亮共用表格内容坐标，命中时按滚动位置还原坐标，CFI 继续引用原文。
整页绘制仍按页面中的可见表框裁切。系统绘制为默认，MVG 失败时重绘完整请求，包括当前分片的屏外列。
超出快照资源限制的独立表格使用原生绘制。

使用 18 列横排表格对照完整分片以及左、中、右三个位置的 1× 和 2× 视口，
检查首尾列命中、跨列选区、CFI 和末列朗读高亮。模拟完成右侧局部绘制后失败，分别核对整页和完整分片回退。
Mac 的 49 项回归和 iPad 真机的 14 项回归均通过。原生滚动视图按目标列偏移定位后，
系统与 Metal 的最大平均通道差分别为 1.4782 和 1.5006，最高超差像素占比均为 2.86%。
整页和完整分片回退均与系统直绘逐字节一致。Mac 原生位图对照使用与快照一致的字体平滑和裁切设置。

### 纵向滚动的表格

第八阶段对需要纵向滚动的独立表格封存完整分片，原生滚动视图按纵向偏移裁切。
系统和 Metal 共用单元格、选区、高亮和已定位的字形。竖排行的变换包含 Core Text 的行旋转和字形串矩阵，
Metal 按旋转前的水平字形边界分配图集空间。需要额外重绘下伸字形的内容沿用原生路径。
系统仍为默认，MVG 局部绘制失败后按原始快照重绘整页或完整滚动分片。

用 18 个不同港口名称组成的竖排表格，在原生滚动视图的顶部、中部、底部核对命中、跨格选区、CFI 和末格朗读高亮。
Mac 51 项、iPad 真机 16 项回归通过。完整分片与 1×、2× 视口的系统和 Metal 对照中，
最大平均通道差分别为 1.0882 和 1.2505，最高超差像素占比分别为 1.5625% 和 1.9231%。
注入末端局部绘制错误后，整页和完整分片回退均与系统直绘逐字节一致。

### 普通竖排正文的分页快照

第九阶段接入普通竖排单页，支持从右向左排栏的 `vertical-rl` 和从左向右排栏的 `vertical-lr`。
系统和 Metal 复用 Core Text 排好的字形、基线和列序。跨列选区、页首 CFI 与朗读高亮沿用原文映射。
系统绘制仍为默认，MVG 预算不足时按同一快照重绘整页。横排块的接入见第十四阶段。

两端以同一段中文排出多页，检查两种列序的前两页。对照原生页面、系统快照与 Metal 在 1×、2× 下的像素，
逐像素检查开启朗读高亮后的变化范围。Mac 53 项和 iPad 真机 18 项回归通过。
系统快照与 Metal 的最大平均通道差分别为 0.03395 和 0.04279，超差像素占比均为 0%。
两种列序下的预算回退均与系统直绘逐字节一致。

### 普通竖排正文的连续滚动

第十阶段复用竖排页面快照。阅读器按章节的书写方向裁切末页，系统默认绘制原生滚动视图中的各页。
视口按阅读顺序接收页面。`vertical-rl` 从右向左排列，`vertical-lr` 从左向右排列。
检查相邻页是否重叠时使用阅读方向，裁切、命中和标记仍使用物理坐标。滚动时可复用原页面快照。
两个后端按相同的页面位置合成视口。MVG 绘完第一页后发生资源错误时，系统重新绘制整个可见区域。

Mac 54 项和 iPad 真机 19 项回归通过。两端以同一份中文样本验证末两页接缝、半点偏移、
跨页选区、可见文字定位、CFI 往返和跨页朗读高亮。1×、2× 系统与 Metal 对照的最大平均通道差
在 Mac 上为 0.03329，在 iPad 上为 0.04091，超差像素占比均为 0%。整区回退与系统直绘逐字节一致。

### 竖排正文的行内图片与公式

第十一阶段让左右两种列序共用行内对象快照。PNG 和 SVG 插图保持正向。MathML 矢量公式和公式替代图
使用与原生绘制相同的局部变换，以公式框右上角为原点顺时针旋转 90°。对象绘制后恢复栏坐标。
选区、命中、CFI 和朗读高亮沿用原排版位置。资源未就绪时不发布残缺快照，默认使用系统绘制。
MVG 预算不足或部分对象绘制后失败时，系统按同一快照重绘整页。

Mac 55 项、iPad 真机 20 项回归通过。两端在内存中将 `inline-artwork.epub` 的四个对象置于中文竖排正文，
验证两种列序、对象命中、跨公式选区、CFI 往返和朗读高亮。系统与 Metal 的 1× 整页和 2× 裁切页
超差像素占比分别不超过 0.01125% 和 0.00012%。单独比较 2× 公式区域，超差占比低于 0.014%。
整页回退结果与系统直绘逐字节一致。

### 竖排正文的注音快照

第十二阶段支持 `vertical-rl` 和 `vertical-lr` 正文中的 Ruby。系统与 Metal 重放同一份页面快照。
基字沿用章节索引，注音按各自的 `CTLine` 和局部 UTF-16 索引提取字形，沿用原生排版的基线、缩放和栏裁切。
Core Text 可能把注音占位符和紧随其后的 U+2060 合成同一段。只有对应注音已定位时才接受这组占位字符。
注音搜索按 `rt` 路径和局部范围定位，最后叠加命中底色。选区、CFI 和朗读高亮仍按基字定位。
系统绘制保持默认。注音缺失或无法完整捕获时保留原生整页绘制，MVG 失败时由系统重放整页快照。

Mac 56 项和 iPad 真机 21 项回归通过。相同日文样本含两处「東京（とうきょう）」和一处「駅（えき）」，
覆盖压缩注音、重复读音命中、局部搜索、跨列选区、CFI 往返和朗读高亮。两种列序下，1×、2× 的系统与
Metal 整页和注音局部超差像素占比均为 0%。整页最大平均通道差在 Mac 上为 0.01039，在 iPad 上为 0.01075。
限制 Metal 预算后，回退结果与系统直绘逐字节一致。

### 竖排正文的纵中横快照

第十三阶段在 `vertical-rl` 和 `vertical-lr` 正文中复用纵中横的横排 `CTLine`。
组合行按自己的局部字符串提取字形，使用原生布局的居中基线以及独立的宽度、高度缩放比例。
横排组合内不应用侧放拉丁字母的下伸部抬升。组合仍只占一格，命中、光标、选区、CFI 和朗读高亮
沿用章节原文偏移。任一组合无法完整定位时保留原生绘制。系统默认重放页面快照，MVG 失败时整页回退。

Mac 57 项和 iPad 真机 22 项回归通过。两端使用同一份 440 × 340 pt 样本，覆盖两位数字、四位年份、
大写字母以及与 Ruby 同列的小写字母。验证组合内逐字符命中、跨列部分选区、CFI 往返和单个数字的朗读高亮。
1×、2× 的整页和四个组合局部均无超差像素。系统与 Metal 整页最大平均通道差在 Mac 上为 0.00789，
在 iPad 上为 0.00744。限制 Metal 预算后，整页回退结果与系统直绘逐字节一致。

### 竖排正文内的横排块

第十四阶段支持在 `vertical-rl` 和 `vertical-lr` 章节中穿插独立的 `horizontal-tb` 块。
章节方向决定列序和滚动方向。各栏分别按本栏的书写方向捕获正文与 Ruby，复用已有基线、裁切区域和原文位置。
横排块末尾纳入本栏的换行符取消竖排字形属性，保留原字符及索引。整页只有横排续文时仍保留章节的竖排列序。
同一栏内方向不一致时保留原生绘制。系统默认绘制共享页面快照，MVG 失败时系统重绘整页。

Mac 58 项和 iPad 真机 23 项回归通过。两端使用同一份 490 × 390 pt 样本，核对 164 pt 宽的横排注释、
横排 Ruby、前后竖排栏、跨栏选区、裁切后的首个可见字符、CFI、朗读高亮及长横排块的中间续页。
两种列序在 1× 和 2× 下，系统快照与 Metal 的整页和局部超差像素占比均为 0%。
另对照原生直绘与系统快照，Mac 整页和局部超差像素占比分别低于 0.021% 和 0.585%，iPad 均为 0%。
真实 Metal 预算不足时，整页回退结果与系统快照直绘逐字节一致。

### 横竖混排正文连续滚动

第十五阶段沿用第十四阶段的页面快照。将连续页按阅读顺序传给
`EBookTextViewportSnapshot(pages:leadingOffset:size:pixelsPerPoint:)`，偏移从首张快照裁切后的阅读前缘起算。
`vertical-rl` 从右向左堆叠，`vertical-lr` 从左向右堆叠。横排块独占续页时仍沿章节方向滚动。
末页按横排块的完整排版宽度裁切，短行不会缩窄滚动范围。

滚动只更新页面位置和可见片段。命中映射回原页坐标，跨页选区和朗读高亮按同一可见范围裁切，
CFI 保留章节逻辑位置。默认使用系统后端绘制整个视口。选择 Metal 后如任一可见页绘制失败，丢弃部分结果，
由系统重放同一视口的全部可见片段。

Mac 全套 59 项和 iPad 真机 FixedPageQA 24 项通过。两端复用 490 × 390 pt 的混排样本，
在两种列序下核对横排块定位、跨页选区、CFI 和朗读高亮切换。每端 8 组视口对照覆盖 1×、2×、
半点偏移和纯横排续页，各组通道平均绝对误差均低于 0.02276，超差像素占比均为 0%。
模拟 Metal 完成首张页面后报错，回退视口与系统直绘逐字节一致。

### 竖排正文的跨章双页

第十六阶段沿用跨章双页快照。双页分页中，本章末页只占用第一侧且第二侧完整空闲时，
下一线性章可以从空闲侧开始。相邻两章需同为 `vertical-rl` 或同为 `vertical-lr`，
并遵守强制分页和独立开篇设置。出版物的翻页方向决定左右页顺序，正文书写方向决定各页内的列序。
从下一章直接定位时，开篇缓存恢复相同的栏位和文字范围，后文从该范围末尾接排。

系统默认绘制和可选 Metal 绘制共用 `EBookTextSpreadSnapshot`。两侧各自保留页首和选区 CFI，
跨章选区按书脊顺序记录端点。中缝不命中，朗读高亮只更新当前章节。任一侧遇到可恢复的 MVG 错误，
系统用同一份双页快照重绘整组。

Mac 全套 60 项和 iPad 真机 FixedPageQA 25 项通过。两端使用相同的合成双章样本，
核对两种列序、双页定位、选区及高亮跨章切换，并检查强制分页、异向章节和直接打开第二章的行为。
1× 整幅和 2× 裁切的系统快照与 Metal 对照中，最大平均通道差分别为 Mac 0.01946 以下、iPad 0.02216 以下，
超差像素占比均为 0%。另对照原生直绘，系统快照在 Mac 上的超差占比最高约 1.7554%，iPad 为 0%。
沿用原有像素阈值。真实 Metal 预算不足和模拟一侧绘制完成后失败时，整组回退结果与系统直绘逐字节一致。

### 横竖混排正文的跨章双页

第十七阶段将含独立横排块的竖排正文接入跨章双页。相邻两章的竖排列序必须一致。
当本章末页只占第一侧，下一章的混排分页器仅在原文起点使用另一侧的空闲栏位。横排块未排完时，
从已消费的排版偏移继续，复用块宽，下一组恢复完整双页。后续强制分页也使用完整双页。
直接打开下一章时复用相同的开篇栏位。出版物的翻页方向与页内的竖排列序分别处理。

沿用共享双页快照和整组回退。系统为默认后端，Metal 使用同一份字形和裁切数据。
每侧按原章的坐标命中横排块，跨章选区保留两个端点的 CFI，朗读高亮仅落在当前章的朗读范围内。

Mac 全套 61 项和 iPad 真机 FixedPageQA 26 项通过。两端使用同一组 840 × 330 pt 的合成双章样本，
覆盖两种竖排列序、228 pt 横排块命中、跨章选区、CFI 往返、朗读高亮切换、长横排块续排及强制分页。
1× 整幅和 2× 裁切的系统快照与 Metal 对照中，平均通道差在 Mac 和 iPad 上分别低于 0.02077 和 0.02054，
超差像素占比均为 0%。另对照原生直绘，系统快照在 Mac 上超差像素占比最高约 1.81%，iPad 为 0%。
沿用原有阈值。真实 Metal 预算不足和模拟单侧完成后失败时，整组回退结果与系统直绘逐字节一致。

### 竖排正文中的表格

第十八阶段支持 `vertical-rl` 和 `vertical-lr` 正文内的短表及跨页长表。短表复用页面中已定位的单元格文字列，
独立长表分片将单元格局部坐标平移到页面坐标，并按分片边界裁切。两者都沿用已有表格布局、网格和原文字形。
续页重复表头保留原单元格身份，页首 CFI 指向该页的正文数据。选区可跨分片，朗读高亮按当前单元格裁切。

系统和 Metal 共用同一份页面快照，默认由系统绘制。整页绘制过程中遇到可恢复的 MVG 错误，
丢弃局部结果并从同一份快照重绘整页，包括与短表同页的正文和标记。

Mac 全套 63 项、iPad 真机 FixedPageQA 28 项通过。两端使用 340 × 480 pt 的合成中文样本，
覆盖同页短表、含合并单元格的 26 行长表、每个续页的重复表头和页首 CFI、跨页选区、命中与朗读高亮。
系统快照与 Metal 在整页 1× 和局部 2× 下超差像素占比均为 0%，独立表格分片 1× 下最高分别为
0.4294% 和 0.4633%。另对照原生直绘，独立分片最高超差占比分别为 4.4862% 和 0.8341%，
Mac 最大平均通道差约 2.963。保留平均通道差小于 3、通道差超过 32 的像素占比小于 5.5% 的原阈值。
短表及每个长表分片均验证了真实 Metal 预算不足和表头局部绘制后模拟失败，回退与系统整页直绘逐字节一致。

### 带表格的竖排正文连续滚动

第十九阶段沿用表格页面快照和连续滚动视口。与正文同页的短表保留原有布局。
独立表格为了保持合并行完整，可能提前结束当前分片。连续滚动时按分片实际宽度保留两侧页边距，
裁去剩余空白。`vertical-rl` 从右侧起算，`vertical-lr` 从左侧起算。两个后端和命中测试使用相同的裁切范围。

保存阅读位置时优先取可见正文，跳过重复表头。仅露出续页重复表头时使用该页数据起点，
仅露出前页末端的单元格空白时继续查找下一页可见文字。表格内部独立滚动仍使用表格自身的偏移。
系统为默认绘制后端。MVG 在绘制部分页面后发生可恢复错误时，系统重绘整个可见区域。

Mac 全套 64 项、iPad 真机 FixedPageQA 29 项通过。沿用第十八阶段的中文合成样本，
每种列序覆盖短表与长表、长表各相邻分片之间的 7 处接缝。每端对照 56 组视口，包含 1×、2×、半点偏移、
跨页选区、重复表头、CFI 恢复、单元格命中和朗读高亮切换。系统与 Metal 最大平均通道差分别约为 0.23665 和
0.22063，最高超差像素占比分别为 0.3591% 和 0.2208%，沿用原阈值。模拟绘完第一页后资源缺失，
回退结果与系统直接绘制整个视口逐字节一致。

### 带表格的竖排正文跨章双页

第二十阶段允许同页短表和无需独立滚动的长表分片参与跨章双页。书籍翻页方向决定左右页，
书写模式决定表格在页内从哪一侧开始。下一章开篇只使用空闲栏，后续分片恢复常规双页布局。
重复表头仍可命中，续读和页首 CFI 使用数据行起点。独立滚动表格的跨章拼页见第二十三阶段。

系统和 Metal 使用同一个 `EBookTextSpreadSnapshot`。首叶范围包括完整表格边框，次叶按开篇栏裁切。
默认由系统绘制。独立表格保留局部交互层处理命中、光标和辅助功能。MVG 预算不足或一叶绘制完成后
另一叶失败时，丢弃中间结果，系统重绘整组。两种回退结果均与直接系统绘制逐字节一致。

Mac 全套 65 项、iPad 真机 FixedPageQA 30 项通过。两端使用相同的双章中文合成样本，
覆盖 2 行短表、26 行长表、`vertical-rl` 和 `vertical-lr`，逐行核对顺序、CFI 和直接打开下一章的位置，
并验证跨章选区、裁切命中与朗读高亮切换。每端 8 组系统与 Metal 对照（1× 整组、2× 半点裁切），
最大平均通道差分别为 0.03491 以内和 0.03149 以内，峰值通道差大于 32 的像素均为 0%。
沿用平均通道差低于 3、超差像素占比低于 5.5% 的验收条件。

### 竖排正文内的独立滚动表格

第二十一阶段将表内滚动与正文滚动分开。竖排正文支持沿纵轴滚动的竖排表格，
也支持沿横轴滚动的横排宽表。表格的溢出方向决定滚动轴，正文的列序决定表格在页内的位置。
`EBookNativePage` 接收表内偏移，`TableViewport` 将偏移限制在有效范围内，并保存页面裁切框与表格原点。
页面快照用该原点平移网格和字形，选区、朗读高亮和命中使用同一坐标转换。原文范围和页首 CFI 保持不变，
续读位置取当前可见区域中的正文。iPad 选区与高亮菜单的锚点只计算表格可见部分。

原生滚动视图仍通过 `tableOnly` 移动整个表格分片，此时不再应用整页偏移。整页绘制时，
系统和 Metal 接收同一份 `EBookTextPageSnapshot`，系统为默认后端。MVG 出错时重绘整个页面，
保留当前表内位置。测试使用两种竖排列序和两种表格方向，在原生滚动视图中逐一检查首、中、末三个位置，
对照 1× 完整分片以及 1×、2× 的表内可见区域与整页输出。

以 `62968016` 为基线隔离验证本阶段改动，Mac 全套 66 项、iPad 真机 FixedPageQA 31 项通过。
双端使用相同的 18 列合成表格。以下为每端各组系统与 Metal 对照的最大平均通道差及最大超差像素占比。

| 输出 | 每端对照数 | Mac | iPad |
| --- | ---: | ---: | ---: |
| 整页 | 24 | 0.01016 / 0% | 0.01071 / 0% |
| 完整表格分片 | 4 | 1.47818 / 2.8571% | 1.47851 / 2.8571% |
| 表内可见区域 | 24 | 1.47343 / 2.8571% | 1.50062 / 2.8571% |

验收仍要求平均通道差小于 3，峰值通道差大于 32 的像素占比小于 5.5%。
逐位置核对命中、选区和 CFI 回读，比较高亮开关前后的像素变化范围。
滚到末端后模拟 MVG 完成分片绘制再报资源缺失，整页回退与系统直接绘制逐字节一致。

### 竖排连续滚动中的独立表格

第二十二阶段复用第二十一阶段的整页快照。沿正文方向移动时，视口重新放置已捕获的页面。
表内滚动时只需更新表格所在页，邻页可以继续使用原快照。原生表格内容层（`tableOnly`）
不作为独立正文页叠加到连续视口。系统仍为默认绘制后端，Metal 与系统接收同一份视口快照。

`TableViewport` 记录实际表内偏移。外层页面可见区域先与表格边界求交，再转换到表格分片坐标。
`Fragment.visibleTableContentRect` 给出这段可见内容，`Position.tablePoint` 可直接用于单元格命中。
两种列序只决定正文页的堆叠顺序。恢复 CFI 时先计算目标单元格在表内居中并限制到滚动范围后的坐标，
再据此定位正文，防止横向宽表重复计算水平偏移。表格位置未知或只露出单元格空白时，
不以表格首行替代实际可见文字。

以 `9f900164` 为基线隔离验证，Mac 全套 67 项和 iPad 真机 FixedPageQA 32 项通过。
两端复用 18 列合成表格，在 `vertical-rl` 和 `vertical-lr` 正文中分别嵌入横向宽表与纵向长表。
每种组合检查表内首、中、末三个位置，覆盖跨页选区、单元格命中、CFI 恢复、朗读高亮从表格移入正文、
半点裁切和表格滚出可见区域。模拟绘完表格页后资源缺失，整区回退与系统直接绘制逐字节一致。

| 平台 | 1× 与 2× 视口对照总数 | 最大平均通道差 | 最大超差像素占比 |
| --- | ---: | ---: | ---: |
| Mac | 48 | 0.26455 | 0.4032% |
| iPad 真机 | 48 | 0.39603 | 0.4310% |

沿用平均通道差小于 3、峰值通道差大于 32 的像素占比小于 5.5% 的验收条件。

### 竖排跨章双页中的独立滚动表格

第二十三阶段按表格的可见框判断能否放入单侧书页。表内完整内容可以超出该框。
阅读器分别按章节布局、页号和本次展示标识取两张表的偏移，将其写入同一份
`EBookTextSpreadSnapshot`。默认系统绘制和可选 Metal 绘制均使用这份快照。
原生滚动层负责手势和辅助功能，不重复绘制表格。任一页失败时整组改用系统绘制。

`Leaf.tableViewport` 保留原页面坐标，`Position.tablePoint` 在还原双页裁切后再转换为表内坐标。
拖选通过各自的表格偏移映射，跨章选区端点和 CFI 不随表内滚动改变。选区完全不可见时保留
逻辑范围，不绘制越界选框。朗读高亮按所在页的表格可见框裁切。

以 `13b13251` 为基线隔离验证，Mac 全套 68 项、iPad 真机 FixedPageQA 33 项通过。
`testCrossChapterScrollingVerticalTables` 使用两章各 18 格的合成样本，在 `vertical-rl` 和
`vertical-lr` 中交换横向宽表与纵向长表，依次定位到两表的第 1/1、10/1、10/18、18/10 格。
验证从次章直接进入时的页位、另一页不动时的选区、半点裁切后的命中、跨章 CFI 与朗读高亮。
限制 MVG 预算或模拟任一页完成后另一页失败，整组回退与系统直接绘制逐字节一致。

| 平台 | 1× 整组和 2× 裁切对照总数 | 最大平均通道差 | 最大超差像素占比 |
| --- | ---: | ---: | ---: |
| Mac | 16 | 0.021342 | 0% |
| iPad 真机 | 16 | 0.021323 | 0% |

沿用平均通道差小于 3、峰值通道差大于 32 的像素占比小于 5.5% 的验收条件。

### 横排跨章双页中的独立滚动表格

第二十四阶段允许横排正文中的独立滚动表格占用跨章双页的一侧。只检查表格可见框是否
完全落在该页内。若次章以表格开头，首片使用前章空出的页位。前置正文已占用该页位或遇到
新的分页区间时，表格恢复从常规起始页排版。书籍翻页方向决定页面左右位置，表格自身的
书写方向决定表内滚动轴。无需滚动的横排表格分片见下文「带普通表格的横排正文跨章双页」。

复用第二十三阶段的双页快照和手势坐标映射。每侧独立保存表格偏移，系统仍为默认后端。
Metal 不单独提交一侧的画面。资源预算不足或另一侧绘制失败时，系统按同一快照重绘整组。

`testCrossChapterScrollingHorizontalTables` 覆盖左右两种翻页方向、两侧各有一张滚动表格、
单侧宽表与另一侧普通正文。检查直接打开次章、表格后的正文页位、独立滚动、跨章选区、
端点滚出可见区域、CFI 往返、朗读高亮切换和整组回退。

以 `1fe7b23a` 为基线隔离验证。每端对 10 个合成场景分别进行 1× 整组和 2× 半点裁切对照。
正常渲染必须返回 `.mvg`，回退用例另行逐字节对照系统输出。沿用平均通道差小于 3、
峰值通道差大于 32 的像素占比小于 5.5% 的验收条件。

| 平台 | 通过的测试数 | 1× 最大平均通道差 | 2× 最大平均通道差 | 最大超差像素占比 |
| --- | ---: | ---: | ---: | ---: |
| Mac | 69/69 | 0.021342 | 0.009703 | 0% |
| iPad 真机 FixedPageQA | 34/34 | 0.021323 | 0.009540 | 0% |
| iPad Pro 11 英寸模拟器，iOS 27.3，arm64 | 1/1 专项 | 0.021323 | 0.009540 | 0% |
| iPad Pro 13 英寸模拟器，iOS 27.2，arm64 | 1/1 专项 | 0.021323 | 0.009540 | 0% |

两台模拟器均使用 840 × 330 pt 固定视口，仅运行新增的横排滚动表格跨章双页测试。使用 `ONLY_ACTIVE_ARCH=YES ARCHS=arm64`
使测试宿主与依赖架构一致。模拟器可验证 Metal 绘制路径和像素，设备性能仍以真机为准。

### 横排连续滚动中的独立表格

第二十五阶段按滚动表格的可见框和页边距计算横排正文中的页面高度。短宽表下方不再留出
整页剩余空间。表内纵向滚动时，正文滚动距离不包含表格内部已经滚过的部分。未测得表内偏移
或仅露出单元格内边距时，表格不提供阅读锚点，继续查找下一页可见文字。

阅读器用透明的原生表格滚动层接收手势，按实际偏移绘制页面快照。拖选先按裁切后的页面范围
命中，再转换为表格分片坐标，避免表格原始页框遮住下一页正文。朗读定位只更新对应页的表格。
系统默认绘制和可选 Metal 路径复用 `EBookTextPageSnapshot`。正文移动时重新放置页面快照，
表内移动时只更新表格页。MVG 出错时，`EBookTextViewportRenderer` 用系统后端重绘整个可见区域。

`testIndependentHorizontalTableContinuousSnapshots` 使用 420 × 320 pt 的合成章节，覆盖横向宽表
和纵向长表的首、中、末位置。每个位置对照表格与后续正文的朗读高亮、半点裁切以及表格滚出
视口的画面，检查跨页选区、命中、CFI 往返和内外滚动位置恢复。模拟绘完表格页后资源缺失，
整区回退结果与直接系统绘制逐字节一致。

在 `9a2d5333` 基线上隔离验证，Mac 全套 70 项和 iPad Pro 13 英寸模拟器 FixedPageQA 35 项通过。
以下统计仅包含本阶段新增的视口对照。

| 平台 | 1× 和 2× 对照总数 | 最大平均通道差 | 最大超差像素占比 |
| --- | ---: | ---: | ---: |
| Mac | 24 | 0.40190 | 0.4975% |
| iPad Pro 13 英寸模拟器，iOS 27.2，arm64 | 24 | 0.40241 | 0.4975% |

沿用平均通道差小于 3、峰值通道差大于 32 的像素占比小于 5.5% 的验收条件。

### 带普通表格的横排正文跨章双页

次章含表格时，表格分页器直接接收前章留下的空闲页。开篇文字、短表和表后正文按剩余空间
依次排入同一页。长表按行分页，前章末片和次章首片各自完整落在对应页内时才拼成双页。
后续片段恢复常规分页，重复表头不计入新的正文范围。

系统默认绘制和可选的 Metal 绘制共用同一份 `EBookTextSpreadSnapshot`。
`testCrossChapterHorizontalTables` 使用 840 × 330 pt 合成双页，覆盖左右两种翻页方向、
2 行短表和 26 行长表。检查直接打开次章与从前章进入时的表格位置、行序、单元格 CFI、
跨页选区和朗读高亮。限制 GPU 预算触发实际分配失败，并分别模拟一页绘完后另一页出错，
三种情况下整组回退结果均与系统直接绘制逐字节一致。

在 `f838a192` 基线上隔离验证，Mac 全套 81 项和 iPad Pro 13 英寸模拟器 FixedPageQA 36 项通过。
以下仅统计本阶段的系统与 Metal 对照，每个倍率各 4 组。沿用平均通道差小于 3、
峰值通道差大于 32 的像素占比小于 5.5% 的验收条件。

| 平台 | 1× 最大平均通道差 | 2× 最大平均通道差 | 最大超差像素占比 |
| --- | ---: | ---: | ---: |
| Mac | 0.02171 | 0.01084 | 0% |
| iPad Pro 13 英寸模拟器，iOS 27.2，arm64 | 0.02210 | 0.01036 | 0% |

### 横排正文普通表格连续滚动

第二十七阶段将表格宽度计算与是否能随正文排入分开。横排连续模式保留书稿指定的宽度。
短表能放进一栏时，表前文字、表格和表后文字依次使用剩余空间。长表按行分片，保留合并单元格和
重复表头。超宽表和不能拆开的超高行仍使用独立滚动视口。

滚动堆栈根据可见内容加页边距计算高度。只露出上一片末尾的空白时，由下一片提供阅读位置。
只露出重复表头时，锚点使用当前片正文起点，避免跳回原表头。横排表格的交互层把拖选位置
从页坐标换算为片段坐标，普通表格的内部偏移为零。系统默认绘制复用页面快照。
实验后端用同一批页面快照裁出可见区域，任一片段遇到可恢复的 MVG 错误时整区重绘。

在 `2a6ec142` 基线上隔离运行，Mac 的 EBook 全套 84 项和 iPad Pro 13 英寸模拟器的 FixedPageQA 37 项通过。
`testHorizontalTableContinuousViewportSnapshots` 使用 340 × 480 pt 的合成章节，含短表、26 行长表、
跨行单元格和双行表头。逐一检查 4 个相邻片段组合的选区、CFI、朗读高亮和半点滚动。
首片绘制完成后模拟资源缺失，整区回退与直接系统输出逐字节一致。

| 平台 | 1× 和 2× 对照总数 | 最大平均通道差 | 最大超差像素占比 |
| --- | ---: | ---: | ---: |
| Mac | 16 | 0.17426 | 0.1629% |
| iPad Pro 13 英寸模拟器 | 16 | 0.17327 | 0.1629% |

### 第 28–39 阶段实施与验收

#### 已接入路径与回退边界

- **28–31，单页正文**　[排版快照](Sources/EBookLayout/EBookLayout.swift) 复用现有行、字形簇、注音命中和跨页块的可见边框。
  仅跳过内部生成的无墨迹占位符。先画纸色、装饰、表格底纹与浮图，再画选区、高亮、正文和跨栏插图，最后重放注音搜索标记。
  `testHorizontalRubySnapshots` 用重复的东京和单字车站核对部分读音与基字，`testDecoratedFlowSnapshots` 和
  `testCalloutSnapshotOriginalBook` 分别检查合成页和《Effortless English》的首片、续片和尾片。
  `testFigureSnapshots` 覆盖同段两张浮图、图片链接和图注。`testSpanningCaptionContinuationSnapshots` 检查长图注跨页时仅出现一次插图。
- **32–33，组合正文**　[双页](Sources/EBook/TextSpreadSnapshot.swift) 的首叶范围包含独立插图、浮图与跨栏图。
  `testIllustrationContinuationSnapshots` 和 `testComplexChapterCompositions` 组合插图、公式、表格、注音和纵中横。
  横排、两种竖排各自沿阅读顺序组合，[视口](Sources/EBook/TextViewportSnapshot.swift) 拒绝方向不一致的页面。
- **34–36，固定版式**　[固定页及区域](Sources/EBook/FixedPageSnapshot.swift) 使用原排版的文字层、矢量字形、变换、裁切和命中。
  叠加层复用原生选区路径。透明组及支持的混合模式按组隔离。蒙版、滤镜、非默认图像采样和无法重放的字形保留整个原生显示单元。
  固定页组合把页内裁切原点和视口平移各应用一次，允许不同纸张、缺少配对页和面板局部放大。
- **37，静态列表和资源寿命**　[Metal 绘制器](Sources/EBookRenderer/FixedPageMetalRenderer.swift) 以布局字体资源域、页码、
  表格绘制范围及偏移作为键，只复用选区之后、读音标记之前的平衡指令段。纸色和标记在原层次重放，视口裁切与移动不改变列表。
  有图像或嵌套 SVG 的页面不跨捕获复用。窗口内最多 24 个列表，默认按指令、路径和字形的估计大小限制到 8 MiB。
  该估计不代表进程内存。预取无发布权，前台请求优先。窗口跟踪未退出的前台与预取任务，包括已被取消的旧请求。
  `releaseResources()` 立即使当前代次失效、分离旧绘制器，待旧任务全部退出后再释放列表、图集和设备资源。
  重新打开时使用新的绘制器，无需等待旧窗口清理。测试等待预取命中缓存后再触发释放，立即重新打开相同内容，
  只等待窗口返回的清理任务，再断言旧资源归零和新画面有效。测试不额外调用底层清理函数。
- **38，正式阅读窗口**　[阅读器](../../Applications/Synomancer/Reader/EBookReadingSurface.swift) 按书读取绘制偏好，EPUB 默认启用 Metal，按窗口创建后端。未启用时不创建设备。主线程封存借用的页面，渲染工作只接收不可变快照。
  系统画面保持可见，整帧读回成功后，各页按原坐标显示同一张图的对应区域，保留书签、手势和辅助功能。
  更新代次和完整请求共同约束发布。切书、退出、窗口失活和内存警告撤销任务。滚动进行中、放大手势和阅读光标显示时保留原生路径，
  翻页动画仍由原生场景负责。系统兜底不记作 Metal 命中。仅切换绘制引擎不重新排版，仍有原生底图绘制成本。
- **39，压力与性能**　`testRenderWindowLifetime` 在 340 × 290 pt、2× 上使用相同的已排版快照，比较一次首次绘制、
  12 次往返翻页和 12 次半点偏移滚动。计时含 Metal 编译、提交和读回，不含排版、窗口合成和像素断言。
  同一测试还验证未完成的请求失效、取消预取、模拟压力清理和重新打开。包内计时不能代表阅读器实际屏幕帧率。

#### 验证记录

在 `cd160f4a` 的 EBook 和 GraphicsCore 源码基础上隔离包测试，Mac 全套 95 项通过，另测固定页面板缩放恢复 1 项通过。
iPad Pro 13 英寸模拟器运行 FixedPageQA 47 项，另测面板缩放恢复、原书提示框各 1 项，均通过。
两端对《Effortless English》使用原始文件，模拟器临时从测试资源包读取同一文件，仓库不包含该书。
纸色与浅色、Core Text 与 HarfBuzz、1× 与 2× 的提示框共计每端 160 组整页和局部对照，
最大平均通道差 0.63618，最大超差像素占比 0.1681%。初次测试曾有高亮范围外像素变化，
加入静态指令段复用并对齐排版依赖后未再复现，保留原来的逐像素范围断言。
两个正式应用目标均通过编译。此处不将编译成功计为真机压力验收。

#### 第 39 阶段测量记录

包测试使用 Debug 构建，环境中还有其他编译任务。表内单位为毫秒，翻页和滚动两列依次列出中位数和样本第 95 百分位的下取整顺序统计量。
首次绘制指已创建绘制器、尚未画过该页时的首次请求。读回仅统计 `getBytes` 所在区间，按 25 帧求均值。

| 平台 | 后端 | 首次 | 翻页 | 滚动 | 读回均值 |
| --- | --- | ---: | ---: | ---: | ---: |
| Mac | 系统 | 0.26 | 0.28 / 0.34 | 0.36 / 0.38 | — |
| Mac | Metal | 45.94 | 10.93 / 15.32 | 16.10 / 21.20 | 0.37 |
| iPad Pro 13 英寸 M5 模拟器，iOS 27.2 | 系统 | 0.29 | 0.30 / 0.34 | 0.35 / 0.37 | — |
| 同一模拟器 | Metal | 61.60 | 17.29 / 20.92 | 22.01 / 25.22 | 1.21 |
| iPad Pro 13 英寸 M5 真机，iPadOS 27.3 | 系统 | 0.188 | 0.192 / 0.213 | 0.231 / 0.237 | — |
| 同一真机 | Metal | 32.786 | 7.949 / 10.992 | 10.638 / 12.526 | 0.254 |

Mac 和模拟器均有 29 次命中、5 次未命中，列表估算峰值 172,056 字节。MVG 资源池的 CPU 与 GPU 峰值分别为
4,322,472、8,978,432 字节，清理后两项和在途数都为零。资源池统计不含窗口、读回图像和应用其他模块。
即使扣掉读回时间，该正文样本的 Metal 中位耗时仍明显高于系统路径。本阶段保留系统默认，不启动直接纹理呈现。
扩大启用范围前应在真实窗口测量呈现时延，至少确认目标设备 60 Hz 下滚动第 95 百分位不超过 16.67 ms，
且连续重开不会导致资源持续增长。模拟器不能替代真机内存压力和后台恢复验证。

#### 第 39 阶段 iPad 真机压力测试

FixedPageQA Debug 在真机上重复运行 `testRenderWindowLifetime`，5 轮全部通过。
每轮按 340 × 290 pt、2× 绘制首帧、12 次翻页及 12 次反向滚动，共读回 125 帧。
表中真机数据按每轮各指标的中位数汇总，Metal 滚动 P95 最高为 12.612 ms。
每轮列表命中 29 次、未命中 5 次，估算峰值 172,056 字节。MVG 池 CPU/GPU 峰值为
4,322,472 / 9,027,584 字节。旧请求失效、取消预取并清理后，缓存、两类池占用和在途数均归零。
重开后平均通道差 0.018227，超差像素占比 0%。

`testDeviceWarningCancellationAndReopen` 使用 `horizontal-text.epub` 验证两种压力条件。

- 将 GPU 预算限制为 1,024 字节，确认按预算错误整页回退，与系统输出逐字节一致。
- CPU、GPU 各限 16 MiB，在途上限 1，静态列表预算 512 KiB。每轮在旧请求命中缓存后，
  由测试宿主发送 `UIApplication.didReceiveMemoryWarningNotification`，清除已显示图像并释放旧绘制器。
  不等待旧任务排空就从同一文件重新排版。16 轮均取消旧请求，新请求均由 Metal 绘制，
  选区 CFI 一致，平均通道差 0.013502，超差像素占比 0%。
  旧池 CPU/GPU 峰值为 1,676,136 / 9,682,944 字节，排空后两项、在途数和列表字节数均为零。
  每轮结束时 `MTLDevice.currentAllocatedSize` 均为 1,523,712 字节，未随重开次数增长。

上述统计仅覆盖绘制器与 Metal 分配。测试使用真机 GPU 和进程内注入的内存警告，未触发系统杀进程，
也未测量正式阅读窗口的整进程内存、后台恢复或屏幕呈现时延。继续默认使用系统绘制。

#### 分阶段验收范围

| 阶段 | 范围 | 可验收的结果 |
| --- | --- | --- |
| 28 | 横排 Ruby 与读音搜索 | 复用基字和注音放置，覆盖单字、分组、跨行与同音多次出现。点选和搜索落在对应原文，朗读高亮不重复 |
| 29 | 正文块背景、边框与内边距 | 封存跨页块的可见片段。用《Effortless English》提示框核对首片、续片、末片和主题切换，续页不重复首边框 |
| 30 | 浮动插图、绕排与图注 | 核对左右浮图、同段多图、图注换行和链接热区，插图不能遮挡或截断选区 |
| 31 | 跨栏插图、独立插图及续排 | 核对插图占满整栏、跨栏图注延续、前章文字与次章插图同屏，中缝不误命中，任一侧失败整组恢复 |
| 32 | 复杂正文的跨章双页 | 在已有图文、公式、Ruby、纵中横及表格样本中组合不同章节，检查双向拖选、跨章朗读和直接进入次章的位置一致性 |
| 33 | 复杂正文的连续滚动 | 覆盖图文与表格相邻、跨章、半点裁切、滚动中重排。遇到不同书写方向时验证分界和原生回退，避免混用滚动轴 |
| 34 | 固定页文字和交互覆盖层 | 封存 XHTML 与 SVG 文字、裁切、变换和选区。沿用现有字形簇，核对缩放、旋转、链接与原文命中 |
| 35 | 固定页复杂合成 | 分别验证透明组、混合、蒙版、滤镜与图片采样。不能完整重放的组合保留原生路径，验证没有缺层或重复叠画 |
| 36 | 固定页组合与区域导览 | 对照单双页、连续视口和面板路线，覆盖不同纸张大小、缺失配对页及放大后恢复位置 |
| 37 | 缓存与窗口调度 | 按资源域缓存未变的静态绘制列表，标记更新和滚动裁切分别重放。记录复用次数与峰值字节。验证快速反向滚动、预取取消和同书重开均不会发布旧结果 |
| 38 | 正式阅读器可选 Metal 入口 | 先在内部开关下接入单页，再接双页和连续视口。记录实际绘制路径、回退原因和代次。翻页、卷页、切书及关闭时丢弃过期结果 |
| 39 | 性能与资源寿命 | 对照系统与 Metal 的首帧、翻页和滚动帧耗时分布、峰值内存与纹理回收。实测读回开销后再决定是否直接呈现。用真机压力测试验证低内存、取消和重新打开 |

#### 各阶段验收

1. 同一份排版输入先与现有原生画面对照，再比较系统和 Metal。分开记录 Core Text 与 HarfBuzz 的实际路径，
   不将排版差异归为绘制误差。平均通道差小于 3，峰值通道差大于 32 的像素占比小于 5.5%。
2. 新增对象至少核对一次命中、原文范围、CFI 往返、选区和朗读位置。组合测试检查对象进入及离开视口的边界，
   对可用的现有路径先补测试，已有结果满足条件时不增加新渲染分支。
3. 快照构造不支持的内容走完整原生绘制。快照构造成功后，按[协调器](Sources/EBookRendering/RenderCoordinator.swift)
   的错误分类验证可恢复错误只触发一次完整系统重绘，取消和无效输入不发布新帧。始终保留系统默认设置。
4. 正式入口接入前，分别记录包测试、模拟器和真机覆盖范围。上线前用相同样书、设备和倍率建立系统基线，
   明确性能预算后再判断是否扩大启用范围。变更默认后端需另行评审。

### 第 40–49 阶段绘制优化

#### 目标架构

排版只生成一份不可变快照，系统仍为默认。系统路径直接批量绘制定位后的字形，作为像素和交互基线。
Metal 路径按资源寿命分层，以下为目标形态，第 40 阶段只测量，不改变绘制策略。

```text
EBookLayout → 不可变页、双页或可见区域快照
  ├─ 系统 → Core Graphics / Core Text
  └─ Metal → 静态显示列表 → 已编译页面 → 已准备几何
                ├─ 普通正文 → 常驻字形图集 + 字形实例缓冲
                └─ 复杂内容 → 通用 MVG 路径
             → 页面或分块纹理 + 按原绘制顺序合成的动态层
             → 验证窗口代次 → 直接呈现
```

布局、字体资源域、内容版本或主题变化时，按依赖失效。仅移动视口时复用未变的页内几何；
倍率和亚像素相位变化时重新检查字形覆盖，不能通过舍入位置来换取命中。
选区、注音、批注和朗读高亮按原来的层次插入，保留文本命中、CFI 和阅读位置映射。
若混合、透明度、裁切或遮罩依赖跨层内容，退回完整合成。任一片段失败时，整页、整组或整区使用系统结果。
取消和切书先撤销发布资格，GPU 完成后才能回收仍被引用的纹理及缓冲。

#### 实施顺序和验收

| 阶段 | 工作 | 检查项 |
| --- | --- | --- |
| 40 | Release 分段测量 | 同一批快照对照首帧、翻页、反向滚动。分开统计 CPU 侧准备、提交、GPU、等待、读回和图像创建，记录字形命中与上传量 |
| 41 | GPU 常驻字形图集 | 按字体、字形、变换、相位和颜色格式分区，只上传缺失区域。验证淘汰、在途引用和重复绘制上传量 |
| 42 | 缓存字体度量、字形边界和实例 | 复用定位结果，减少逐字查询与实例拷贝。验证竖排、彩色字形、组合字及非整数偏移 |
| 43 | 复用已编译场景和准备好的几何 | 静态子树具有稳定身份，裁切和高亮更新不重建整页。记录编译和准备命中率、内存成本 |
| 44 | 普通正文批量绘制 | 满足条件的文字直接按图集和绘制顺序批量提交，复杂绘制沿用通用路径。核对混排边界和回退 |
| 45 | 页面纹理缓存与相邻页预渲染 | 可见页优先，预取不能发布。验证连续回翻、缩放、主题切换和过时代次 |
| 46 | 连续滚动增量绘制 | 复用已有纹理，仅补齐进入视口的片段。覆盖反向滚动、跨章、独立表格及边缘接缝 |
| 47 | 动态标记分层 | 仅更新受影响区域，核对选择、高亮、批注的层序、遮挡、透明度和原文定位 |
| 48 | Metal 直接呈现 | 避免常态读回和系统重复绘制，保持原生交互及完整回退。测量真实窗口从输入到呈现的时延 |
| 49 | 全局资源预算和压力验收 | 多窗口共享总预算，先回收预取和不可见资源。复测警告、后台、取消、同书重开和峰值 |

优化目标为普通正文首次绘制不超过 5 ms、已编译页 1 ms、缓存回翻 0.5 ms、连续滚动合成 1 ms、
动态标记更新 0.3 ms。这些是候选目标，需按实际画幅、设备和呈现方式复核。
各阶段沿用原像素阈值及独立断言，性能结果不能替代正确性验收。后续优先级由第 40 阶段实测决定。

#### 第 40 阶段 Release 实测

基于 `5b441c91` 加本阶段探针，Mac M4 Max（macOS 27.3）与 iPad Pro 13 英寸 M5 真机
（iPadOS 27.3）均使用 Release。Mac 运行
`swift test -c release --build-system swiftbuild --filter LayoutTests.testRenderWindow`，
真机在 FixedPageQA 的 Release 测试宿主内运行同一份
[LayoutTests](Tests/EBookTests/LayoutTests.swift)，开启测试可见性并使用 `-O`。
每种配置各跑 5 轮 `testRenderWindowLifetime`（不开探针）和 5 轮
`testRenderWindowProfile`（按任务开启探针）。使用第 39 阶段同一组 Core Text 合成正文，
340 × 290 pt、2×。每轮新建绘制器，预先生成快照，逐帧先系统后 Metal，再校验像素。
每端每组统计 5 个首帧、60 个翻页和 60 个滚动帧，按场景合并样本后取中位数。
首次指绘制器首次请求，未清除系统管线缓存。结果不含排版、窗口合成与屏幕刷新。

[MVGFrameTrace](../MVG/Sources/MVG/FrameTrace.swift) 使用单调时钟记录主机侧分段墙钟耗时，
通过任务局部变量隔离帧，完成回调显式持有本次探针。`EBook40` 日志每帧一行，时间单位为毫秒。

- CPU 侧列逐帧汇总录制、编译、准备、分配规划、资源创建与命令编码，含执行器切换，不能当作线程 CPU 占用率。
  字形处理、图集打包、管线预热属于准备阶段，图集上传属于资源创建。
  日志中的 `bytes` 为单次准备生成的图集像素字节数。此样本每次提交都完整上传图集，
  因此每帧实际上传的图集像素字节数为 `bytes × attempts`，`upload` 已累计各次尝试的耗时。
- 等待从每次提交前到结果或溢出返回，累计所有尝试，包含驱动、排队、GPU 和唤醒。
  GPU 列累加已完成命令缓冲的 `gpuEndTime - gpuStartTime`，其中失败提交单列。
  **GPU 已包含在等待中**。资源预算准入等待单独记录为 `admission`，不计入该列。
- 读回仅计 `getBytes`，像素缓冲分配及 CGImage 封装单列在日志。Metal 总计为调用
  `window.display` 到取得图像，含调度和恢复。各列独立取中位数，不能直接相加。

| 平台与场景 | 系统 | Metal 总计 | CPU 侧 | 等待 | 其中 GPU | 其中溢出 GPU | 读回 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Mac 首帧 | 0.193 | 29.618 | 17.401 | 11.819 | 5.503 | 4.701 | 0.275 |
| Mac 翻页 | 0.176 | 3.642 | 1.234 | 2.047 | 1.000 | 0.626 | 0.273 |
| Mac 滚动 | 0.178 | 4.078 | 1.536 | 2.172 | 1.143 | 0.635 | 0.271 |
| iPad 首帧 | 0.142 | 22.683 | 17.330 | 4.933 | 2.247 | 1.541 | 0.328 |
| iPad 翻页 | 0.126 | 2.618 | 0.741 | 1.590 | 0.496 | 0.265 | 0.238 |
| iPad 滚动 | 0.132 | 2.942 | 0.977 | 1.546 | 0.660 | 0.311 | 0.239 |

首帧最重的是管线预热，Mac 为 13.821 ms，iPad 为 15.222 ms。稳定翻页与滚动的主要可消除开销是
**临时缓冲容量溢出导致的重复提交**。两端每 125 帧均有 110 帧提交 3 次、15 个滚动帧提交 4 次，
合计 390 次，其中 265 次输出被丢弃。每次重试都重复分配、上传图集、编码和等待。
[容量初值](../MVG/Sources/MVG/Arena.swift) 对本样本的多层裁切覆盖估计不足。
[扩容提示](../MVG/Sources/MVG/PageRenderer.swift) 使用列表 ID 和视口参数作键，
[外层列表](../MVG/Sources/MVG/Recorder.swift) 每次完成录制都会获得新 UUID。
即使静态正文列表命中，上次成功的容量也不能由新外层列表直接复用。

#### 第 40 阶段容量对照

仅在隔离构建中改变 Arena 的起始容量。表中每对时间为翻页 / 滚动中位数（ms）。
倍数为相应槽位计算式中 `growth` 的下限，命令区只改变动态部分。其他区域保持原有扩容逻辑。
两端每组各 125 个计时帧，所有配置都通过原像素断言、取消及重开检查。

| 容量策略 | Mac | iPad | 每端提交分布 |
| --- | ---: | ---: | --- |
| 原始 | 3.642 / 4.078 | 2.618 / 2.942 | 110 帧三次，15 帧四次 |
| 瓦片 4×、动态命令 8× | 2.342 / 4.548 | 1.946 / 2.611 | 65 帧一次，45 帧两次，15 帧四次 |
| 瓦片 4×、混合栈 8×，命令恢复原值 | 2.561 / 2.838 | 1.979 / 1.790 | 125 帧均一次 |
| 恢复原始配置复测 | 3.360 / 4.011 | 2.645 / 2.997 | 110 帧三次，15 帧四次 |

[溢出位](../MVG/Sources/MVG/Kernels/bump.h) 在原始配置下依次为 2、2，部分滚动帧追加 16。
2 表示瓦片分配失败，16 可能来自粗光栅化的动态命令或混合栈。第一组扩容仍有 60 个滚动帧报 16，
第二组清零，恢复原值后原分布重现，因而可将本样本定位到瓦片和混合栈。第二组相对原始配置，
Mac 翻页和滚动分别减少约 30% 和 30%，iPad 分别减少约 24% 和 39%。
这些倍数只用于诊断，未引入正式分配策略，不能外推到其他页面。

进入第 41 阶段前优先按画幅、裁切覆盖和混合深度改进初始估算，复用有上限的分区反馈，
保留内存预算、溢出重试和整组回退。先验收重复同页无持续溢出，再评估常驻图集。
消除重试后，Mac 翻页/滚动的字形处理仍为 0.369 / 0.511 ms，iPad 为 0.248 / 0.359 ms。
常驻图集还需配合实例复用，单独消除上传或读回都不能抹平与系统的差距。
首帧管线预热应单独测量异步准备对首次可见时间及内存的影响，不以延迟显示系统页换取更小的计时值。

### 第 40 阶段复测 · 自适应瓦片和混合栈容量

MVG 按瓦片网格、绘制数和最大裁切深度预估瓦片槽，按边界瓦片和超过四层的深度预估混合栈。
每个渲染器最多记录 128 种批次形状的溢出需求，按分区取高水位，允许重新录制的帧复用。
清理资源时更换反馈表。预估超出可用预算时退回原分配方案，保留原有预算检查、有限重试和整组回退。

沿用上方原始 Release 基线和相同测试，每端五轮。下表为优化后各帧中位数（ms），等待包含 GPU 执行。

| 设备及操作 | 帧数 | 原总耗时 | 新总耗时 | 新等待 | 新 GPU | 新读回 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Mac 首帧 | 5 | 29.618 | 26.453 | 10.146 | 4.593 | 0.295 |
| Mac 翻页 | 60 | 3.642 | 2.319 | 1.187 | 0.657 | 0.279 |
| Mac 滚动 | 60 | 4.078 | 2.682 | 1.293 | 0.804 | 0.283 |
| iPad 真机首帧 | 5 | 22.683 | 21.162 | 3.322 | 1.544 | 0.310 |
| iPad 真机翻页 | 60 | 2.618 | 1.962 | 1.166 | 0.694 | 0.252 |
| iPad 真机滚动 | 60 | 2.942 | 1.837 | 0.868 | 0.344 | 0.247 |

每端 125 帧的提交次数从 390 降至 125，未发生溢出。MVG 池 GPU 峰值（字节）在 Mac 从
8,978,432 降至 7,225,344，iPad 从 9,027,584 降至 7,290,880。清理后 CPU、GPU 和在途数均为零。
iPad 翻页 GPU 中位数从 0.496 升到 0.694 ms，等待从 1.590 降到 1.166 ms。
本次收益主要来自减少重复提交和等待，首帧仍有预热成本。

### 第 41 阶段 · 常驻字形图集

沿用第 40 阶段 Release 窗口测试，以自适应容量版 `7b7dcc77` 的五轮记录为基线。
每端各测 5 个首帧、60 个翻页帧和 60 个滚动帧。下表为各段中位数（ms），
总耗时涵盖窗口请求到生成 CGImage。上传阶段包含图集查找、槽位分配和缺失矩形写入。
实现和预算规则见 [MVG 字形图集](../MVG/DESIGN.md#轮廓与图集)。

| 设备及操作 | 原总耗时 | 新总耗时 | 原上传 | 新上传 | 新 GPU | 新等待 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Mac 首帧 | 26.453 | 27.439 | 0.156 | 0.167 | 4.833 | 10.261 |
| Mac 翻页 | 2.319 | 2.019 | 0.143 | 0.016 | 0.660 | 1.121 |
| Mac 滚动 | 2.682 | 2.455 | 0.152 | 0.024 | 0.809 | 1.258 |
| iPad 真机首帧 | 21.162 | 20.597 | 0.073 | 0.119 | 1.731 | 3.407 |
| iPad 真机翻页 | 1.962 | 1.864 | 0.060 | 0.010 | 0.694 | 1.166 |
| iPad 真机滚动 | 1.837 | 1.662 | 0.071 | 0.013 | 0.285 | 0.817 |

每端字形纹理上传从 103,424,680 降到 3,443,970 字节（减少 96.7%），包括全图改为缺失区域和单色 RGBA8 改为 R8 的共同收益。
50 个翻页帧、40 个滚动帧无需上传字形，125 帧均一次提交。原像素阈值下超差像素比例均为零。
MVG 池 GPU 峰值在 Mac 从 7,225,344 增至 8,503,296 字节，iPad 从 7,290,880 增至 8,536,064 字节。
清理后 CPU、GPU 和在途数均归零。首帧仍需构建图集，Mac 首帧中位数增加 0.986 ms。
这些数据仅覆盖该合成样本，不能直接推算实际书籍帧率。

### 第 42 阶段 · 字体度量、边界和实例缓存

沿用第 40 阶段窗口分段计时，主样本改为原书。以 `5bb1b07b` 的 MVG 和 EBook 绘制实现为基线，使用相同测试入口、原书文件和 Release 参数。iPad Pro 13 英寸真机报告原生尺寸 2064 × 2752、倍率 2，Mac 和 iPad 都按竖屏单页 1032 × 1376 pt 离屏绘制。两端均为 Core Text、默认字号和单栏，保留原书样式。中文字体和断行因平台而异，按同一设备比较。测试不计解压、分页或快照构建，窗口耗时计到 CGImage 返回，读回包含在内。

`testRealBookWindowProfile` 从本地 `EBOOK_REAL_PROFILE_DIR` 或测试包 Fixtures 读取以下 EPUB，原书不入库。
- `English.epub` 为《Effortless English》第一章 `text/part0002.html`，包含插图和提示框。
- `Chinese.epub` 为《财务自由之路》合集第一册第三章 `OEBPS/Text/part0011.xhtml`，密集中文。

每书五轮，各轮第 1 页冷启动，再往返翻阅前 3 页 12 次，连续模式按 370.25 pt 步长在四个偏移间往返 12 次。每版每端合计 250 帧。下表为窗口耗时中位数（ms），箭头左侧是基线，右侧是第 42 阶段。系统列为本阶段同一快照的翻页和滚动中位数。

| 设备及样书 | 首帧 | 翻页 | 滚动 | 系统翻页 / 滚动 |
| --- | ---: | ---: | ---: | ---: |
| Mac 英文 | 55.472 → 54.408 | 39.519 → 12.546 | 38.627 → 13.463 | 2.499 / 3.094 |
| Mac 中文 | 45.438 → 46.961 | 20.211 → 8.739 | 21.021 → 11.085 | 2.175 / 2.887 |
| iPad 英文 | 42.101 → 41.700 | 33.076 → 13.016 | 33.430 → 14.888 | 2.165 / 2.631 |
| iPad 中文 | 38.659 → 38.607 | 27.461 → 10.902 | 23.517 → 12.485 | 6.374 / 4.992 |

每端每书 120 个非首帧中有 100 帧无需查询原生字形边界。英文 50 帧、中文 90 帧复用过实例缓冲。图文页会重新录制带外部资源的列表，仍有实例重建成本。大页触发的字形样本轮换不再连带清空定位结果，常驻图集改为按字节和张数双重限制。收益包括容量调整，不能全部归于单项缓存。两版英文第 3 页首次出现时每轮均多提交一次，其余帧一次提交。

各端逐帧对照系统，优化前后均值与超差比例一致，最大均值 0.04784 以内、最大超差比例 0.03634% 以内。沿用通道差超过 32、平均差小于 3、超差比例小于 5.5% 的门槛。两本书取最大值，Mac 资源池 CPU/GPU 峰值分别从 24,798,016 / 86,736,896 增至 61,119,184 / 103,874,560 字节，iPad 从 22,915,920 / 87,261,184 增至 61,119,184 / 104,398,848 字节。释放后计费及在途数归零。冷启动未稳定改善，系统仍为默认。

独立回归覆盖两个竖排列序、彩色 Emoji、组合重音和非整数偏移，按原相位重用，改变相位后重新定位。另试《The Rust Programming Language》第八章，两个平台的 11 页都未能建立共享快照，Mac 逐页查到带下划线的文本串，现有快照明确拒绝这种样式。保留回退，未将这些页计入 Metal 对比。

### 第 43 阶段 · 图文页复用正文显示列表和字形实例

原先只要页面含位图或 SVG，正文就会跟着重新录制。现在排版快照为每一栏记录主文字的命令范围，保留空栏序号。正文里有外部图片时，Metal 以字体作用域、页序号、表格模式、表格偏移和栏序号缓存这一段，栏内裁切、位图、SVG、行内对象及标记仍由父列表按原顺序处理。浮图如果只在正文之前，则可复用整个平衡的正文块。图片编号只在一次快照内有效，不能据此复用上次的图片。缓存仍限制为 24 项和 8 MiB，仅未命中时估算录制成本。

子列表身份稳定后，MVG 复用编译结果。字形实例仍按完整绘制变换和画布等条件匹配。裁切或倍率变化可以复用列表，但会按新的设备坐标准备字形。高亮变化不清除静态文字。系统默认、整页或整区回退及像素阈值不变。横排和两种竖排回归同时检查位图、内嵌 SVG、MathML、公式替代图、裁切及高亮，并核对清理后重绘的像素。

沿用第 42 阶段的 Release 测试和两本本地样书，Mac 与 13 英寸 iPad Pro 真机均按 1032 × 1376 pt、2× 单页离屏绘制。重新测量第 42 阶段基线，每端每版 250 帧。表中为 Metal 窗口返回图像的中位毫秒数，含读回，不含排版和快照创建。图文页行是英文翻页中返回章节第 1、3 页的 40 帧子集，不重复计数。

| 设备及样本 | 首帧 | 翻页 | 连续滚动 |
| --- | ---: | ---: | ---: |
| Mac《Effortless English》 | 53.49 → 54.36 | 12.66 → 9.28 | 12.71 → 11.38 |
| Mac 英文图文页 | — | 14.36 → 9.00 | — |
| Mac《财务自由之路》 | 44.32 → 46.29 | 8.50 → 8.58 | 11.07 → 11.33 |
| iPad《Effortless English》 | 41.94 → 43.23 | 13.10 → 11.16 | 14.97 → 12.68 |
| iPad 英文图文页 | — | 14.80 → 11.00 | — |
| iPad《财务自由之路》 | 37.68 → 38.22 | 10.90 → 10.93 | 12.45 → 12.48 |

英文图文页的 40 次翻页中，两端各有 35 次命中已编译子列表并复用准备好的实例，基线有 0 次复用定位结果。另 5 次是每轮第 3 页首次出现。两端每轮英文从 26 次提交降为 25 次。下表按同一图文页子集分别统计，各阶段中位数不能相加。

| 设备 | 录制 ms | 编译 ms | 准备 ms | GPU ms |
| --- | ---: | ---: | ---: | ---: |
| Mac | 0.082 → 0.047 | 1.282 → 0.022 | 3.885 → 0.085 | 2.666 → 3.203 |
| iPad | 0.067 → 0.026 | 1.241 → 0.014 | 3.123 → 0.083 | 4.497 → 5.584 |

每端每书五轮中，正文列表命中 145/170（85.3%），含动态根列表的编译计划命中 145/400（36.3%），字形组准备命中 120/170（70.6%）。英文正文列表峰值 2,259,008 字节，单独计入列表预算。英文 MVG 资源池 CPU 峰值两端均从 61,119,184 降至 46,711,056 字节，GPU 峰值 Mac 从 103,874,560 降至 102,236,160，iPad 从 104,398,848 降至 102,760,448。释放后池内计费和在途数归零。

两端逐帧对照系统的平均误差、超差比例均与基线一致，最大均值 0.04784 以内，最大超差比例 0.03634% 以内。收益集中在重复翻阅图文页的 CPU 编译和准备。首帧和纯中文页未见改善，图文页 GPU 耗时上升，后续批量绘制需关注额外裁切和合成开销。

### 第 44 阶段 · 普通正文批量绘制

MVG 在 Core Text 单块 sRGB 页面回放后检查整幅场景。仅有字形图集、等比例原尺寸放置、普通矩形裁切和透明背景或整幅同色不透明纸张时，按原顺序在一个 Metal 渲染编码器中批量绘制到最终 BGRA 纹理。纸色由加载时清屏设置，连续页纸色带须无重叠、无缝覆盖画布。每批用视口定位已有的字形实例，用整数裁切矩形限制写入，省去图集中间目标、通用矢量合成和末次颜色输出转换。图集管线按目标像素格式缓存。

任一条件不满足，整幅场景沿用原合成路径。包括图文混排、复杂路径、透明组、需要抗锯齿的裁切边缘和分块绘制。系统绘制仍为默认。回归逐字节核对裁切前后的文字，并检查半像素裁切、半透明组及行内图片不走直绘。日志 direct 表示本次准备的直绘批次数。

沿用第 43 阶段 d142e881 的 Release 基线、两本样书及翻页滚动序列，1032 × 1376 pt、2×，每端每版五轮共 250 帧。表中为含读回的窗口返回图像耗时中位数（ms）。英文正文页为章节第 2 页，占 60 次翻页中的 20 次。

| 设备及样本 | 首帧 | 翻页 | 连续滚动 |
| --- | ---: | ---: | ---: |
| Mac《Effortless English》 | 54.36 → 54.91 | 9.28 → 8.64 | 11.38 → 10.99 |
| Mac 英文正文页 | — | 9.40 → 6.75 | — |
| Mac《财务自由之路》 | 46.29 → 38.65 | 8.58 → 5.78 | 11.33 → 9.09 |
| iPad Pro 13 英寸《Effortless English》 | 43.23 → 42.38 | 11.16 → 10.84 | 12.68 → 12.63 |
| iPad 英文正文页 | — | 11.49 → 6.70 | — |
| iPad《财务自由之路》 | 38.22 → 32.82 | 10.93 → 5.94 | 12.48 → 12.12 |

每端 115 帧直绘，包括英文正文翻页 20 帧、中文首帧及翻页 65 帧、中文整像素滚动 30 帧。中文滚动步长 370.25 pt，在 2× 下交替落在整像素与半像素。整像素子集 Mac 11.28 → 6.04 ms，iPad 12.43 → 6.19 ms。另 30 帧保留半像素边界合成。英文图文翻页 40 帧和英文滚动 60 帧均沿用原路径。

英文正文翻页 GPU 中位数 Mac 3.13 → 0.20 ms，iPad 5.63 → 0.58 ms。中文翻页 GPU 中位数 Mac 2.97 → 0.17 ms，iPad 5.44 → 0.49 ms，优化后的读回仍需 3.89 和 3.64 ms。两端均每帧一次提交，整轮资源池 GPU 峰值不变。Mac 的 52 项 MVG 和 14 项 EBook 测试、iPad 的 13 项回归及五轮真实样书测试通过。

沿用原像素阈值。中文逐帧平均误差与超差比例均与基线一致。两端英文正文页平均误差从 0.02408251 变为 0.02408330，超差比例仍为零。全部样本最大平均误差低于 0.04784，最大超差比例低于 0.03634%。

### 第 45 阶段 · 页面纹理缓存和相邻页预渲染

每个 Metal 阅读窗口保留最多 3 个分页正文结果，总上限 144 MiB。按纹理实际分配、显示用 BGRA 图像行跨度与高度、键引用的位图字节计费。纹理由 RenderedTile 保持 MVG 资源池租约。当前窗口仍通过 CGImage 显示，命中时直接复用已读回的图像。分页结果按排版实例的字体作用域、页序、裁切和倍率匹配，重新排版及主题变化产生新作用域。书内位图还比对位置、尺寸与解码字节。选区、标记、注音命中、独立表格视口、非纸面、SVG、跨章组合及连续滚动不复用成品页。系统绘制仍为默认。

当前页显示后按翻页方向预取章内一页，首次向前。可见任务执行中不启动预取。命中同一在途任务时接手，其他预取取消。只有当前代次和任务身份同时匹配的相邻页可以入缓存，不能发布、修改窗口显示路径或挤掉最近显示页。可见任务遇到资源预算不足时清空成品缓存重试一次，仍失败沿用系统回退。窗口释放时清空缓存、取消并排空旧任务。

沿用第 44 阶段 Release 基线及两本样书，1032 × 1376 pt、2×。每端每版 5 轮各 250 帧，每书每轮包含 1 次首帧、12 次往返翻页和 12 次连续滚动。下表为窗口取得图像的毫秒数，包含等待尚未完成的预取，不计入快照创建、预取已提前执行的时间、系统参考图与屏幕呈现。翻页均值和 P95 包括首次访问相邻页的等待。

| 设备及样本 | 首帧中位数 | 翻页均值 | 翻页 P95 | 翻页中位数 | 滚动中位数 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Mac《Effortless English》 | 54.91 → 57.98 | 13.70 → 3.49 | 41.99 → 20.86 | 8.64 → 0.009 | 10.99 → 10.65 |
| Mac《财务自由之路》 | 38.65 → 43.62 | 7.89 → 2.81 | 18.76 → 9.78 | 5.78 → 0.007 | 9.09 → 10.07 |
| iPad Pro 13 英寸《Effortless English》 | 42.38 → 42.45 | 13.51 → 2.67 | 33.61 → 16.03 | 10.84 → 0.004 | 12.63 → 12.70 |
| iPad Pro 13 英寸《财务自由之路》 | 32.82 → 32.42 | 8.65 → 0.67 | 25.88 → 7.24 | 5.94 → 0.004 | 12.12 → 12.23 |

两端每书每轮 13 次分页显示中首次绘制 1 页，接手在途预取 2 次，直接命中 10 次，实际读回从 13 次降至 3 次。样本在三页内反复回翻，恰好能全部驻留。不能据此推算长篇单向阅读或实际屏幕帧率。Mac 追加五轮复测，英文、中文翻页均值分别为 4.13 和 1.52 ms。首帧及滚动没有稳定收益。

缓存代价为英文 139,789,676 字节、中文 139,481,088 字节。整轮 MVG GPU 计费峰值 Mac 从 102,236,160 增至 173,555,712 字节，iPad 从 102,760,448 增至 174,080,000 字节，已含缓存中的纹理。释放后池内计费和在途数均归零。

两端逐帧对系统的平均误差和超差比例与第 44 阶段完全一致，原像素阈值不变。Mac 15 项测试、iPad 真机 14 项回归及五轮真实样书通过。独立用例覆盖预取完成后回翻、重建快照、缩放、切换纸色、选区、容量淘汰、旧代次取消和释放。关闭成品缓存的测试继续单独检查逐帧提交及读回。

### 第 46 阶段 · 连续滚动增量绘制

启用 Metal 的流式正文在滚动过程中也请求可见区域。窗口在分页和滚动之间切换时释放另一种缓存。滚动保留最近两个已完成视口，在原有 144 MiB 限制内保守统计图像、纹理和键引用的位图。每个结果最多包含 16 个不重叠的纹理片段。保留原 RenderedTile 的资源池租约，不覆写正在显示的内容。

按排版作用域和页序找到共同页面，从页面在视口中的实际位置计算平移。倍率、尺寸相同且沿单轴移动整数个设备像素时，逐片核对重叠区域内的页序、裁切、原点、位图内容和表格内容原点。动态标记只在同一不可变快照内复用。跨章可增减视口外的页面。内部表格偏移变化、无匹配相位、片段数超限等情况整区重绘。完全命中直接返回已有图像，否则选重叠最多的视口，裁切旧纹理片段，按原设备坐标向 MVG 提交新露出的条带。沿用原有 CGImage 接口，将旧纹理和新条带按各自区域读到同一缓冲区。只有当前代次的完整结果才能发布。预算不足时清缓存并重试整区，失败后保留整区系统绘制。

Release 复用第 45 阶段两本样书、1032 × 1376 pt、2× 和相同的正反向滚动序列。每端五轮 250 帧，表中仅统计每书 60 帧滚动。单位为 ms，计时从窗口收到快照至返回图像，不含排版、快照构造和屏幕呈现。

| 设备及样本 | 滚动中位数 | 均值 | P95 | GPU 中位数 | 读回中位数 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Mac《Effortless English》 | 10.65 → 10.87 | 18.04 → 15.44 | 37.99 → 37.73 | 3.75 → 1.76 | 4.37 → 4.95 |
| Mac《财务自由之路》 | 10.07 → 7.86 | 12.93 → 10.80 | 34.12 → 34.27 | 2.30 → 0.11 | 4.14 → 4.96 |
| iPad Pro 13 英寸《Effortless English》 | 12.70 → 10.46 | 18.23 → 13.61 | 33.86 → 33.99 | 7.08 → 3.47 | 3.72 → 3.60 |
| iPad Pro 13 英寸《财务自由之路》 | 12.23 → 6.35 | 12.42 → 8.55 | 24.64 → 24.63 | 3.60 → 0.28 | 3.71 → 3.64 |

每端每书 60 帧中 10 帧完全命中、35 帧复用 2,623,344 个像素、15 帧整区绘制。复用率为 43.61%，GPU 提交从 60 次降到 50 次。整轮 MVG GPU 计费峰值 Mac 从 173,555,712 降至 152,044,192 字节，iPad 从 174,080,000 降至 152,568,480 字节。Mac 英文页的准备中位数由 0.16 增至 2.31 ms，部分抵消 GPU 耗时下降的收益。非完全命中时仍需读回整幅图像，P95 未稳定改善。

Mac 20 项测试、iPad 真机 19 项回归及真实书页测试通过。接缝用例逐字节比较增量与完整 Metal 图像，覆盖正反向移动、重复视口、非整数相位、章界和两种竖排列序，另核对宽表与长表内外滚动。真实书页与系统对照的超差比例逐帧不变。中文平均误差不变，英文每端各有 25 帧平均误差变化，变化绝对值小于 0.000001。沿用原阈值，最大平均误差低于 0.04784，最大超差比例低于 0.03634%。

### 纯文字单页 · Core Text + System 与 HarfBuzz + Metal

默认排版和绘制仍为 Core Text + System。普通横排分页正文选择 HarfBuzz + Metal 后，页面快照在原有轮廓命令旁保存对应的定位字形。图集使用 HB 的字形编号、精确字体实例、基线及字形位置，保留断词补字、颜色、下划线和裁切顺序，不再执行第二次排版。同页不同字重可能来自不同的字体实例集合，按 FontID 保留各自的资源。无法组成同一资源作用域或含不支持变换时沿用原有绘制。表格、竖排、连续滚动及跨章双页保持原路径。

MVG 按最终倍率与亚像素相位把轮廓栅格化为覆盖率图集，Metal 批量合成。仅字形直绘时延迟建立通用矢量管线，首次需要计算内核时再加载。路径、非矩形裁切和复杂图层仍走通用合成。列表缓存区分图集与原始命令，原始快照仍可用于整页回退。

`testRealBookSinglePageProfile` 只计时 CT 系统绘制和 HB Metal 绘制。样本为《Effortless English》样本章节第 2 页及《财务自由之路》样本章节第 1 页，1032 × 1376 pt、2×。每次新建渲染器绘制同一快照四次，绕过整页缓存。首帧与其余三次重绘分别取中位数，单位 ms。计时包含 Metal 读回，不含排版、快照创建、像素比较和上屏。两种排版的断行和每页字数可能不同。像素验收仍使用同一份 HB 快照的系统输出，独立检查正文行数、覆盖范围、着墨面积和图集批次，避免双方都缺字时误判通过。

Release 五轮，每端每书每路径 5 次首帧与 15 次重绘。以下数据来自包含本地 `HBSystemFonts` 字体目录与回退实现的工作区。字体改造独立于图集提交。仅应用图集提交时，原有 iPad 字体配置无法正确绘制这本中文样书，不能使用该配置的耗时作为性能基线。

| 设备与样本 | CT 系统首帧 | CT 系统重绘 | HB Metal 首帧 | HB Metal 重绘 | HB 首帧字形准备 | HB 重绘 GPU | HB 重绘读回 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Mac 英文 | 3.62 | 2.09 | 81.53 | 7.83 | 59.93 | 0.20 | 5.04 |
| Mac 中文 | 20.27 | 2.28 | 59.24 | 6.80 | 32.41 | 0.18 | 4.37 |
| iPad Pro 13 英寸英文 | 1.89 | 1.69 | 56.48 | 6.53 | 43.71 | 0.58 | 4.17 |
| iPad Pro 13 英寸中文 | 8.14 | 1.62 | 34.07 | 5.71 | 23.98 | 0.48 | 3.48 |

每端 40 张 HB 图像按既有阈值与同布局系统输出对照，最大平均误差 0.05471 以下，最大超差比例 0.000018% 以下。英文首次生成 5,070 个图集条目，中文 Mac 为 1,464 个、iPad 为 1,199 个。旧字体配置的 iPad 中文页有 38 行却仅 7,497 个深色像素，部分非零字形编号没有轮廓，未计入结果。当前配置的中文页为 33 行、340,376 个深色像素。首帧主要成本为生成字形位图，热重绘主要成本为读回。后续优先评估按需生成轮廓、降低同字形不同亚像素相位的重复工作及直接呈现纹理。

#### HB 轮廓图集的默认位置量化

默认量化在横纵两个方向都保留四种亚像素相位。纵向舍入至整像素会使非整数基线偏移最多半个设备像素。改为 4 × 4 后，两轴各自最多偏移 1/8 像素。相同字形在不同纵向相位可能需要更多缓存条目。精确模式、原生字形和位图字形不变。以下 4 × 1 数据记录此前版本的性能。

#### HB 纯文字图集的 4 × 1 相位对照

仅 EBook 的 HB 轮廓图集在设备像素坐标下将横向位置舍入到最近的 1/4 像素，纵向舍入到整数像素，随后拆分整数原点和小数相位。这样负坐标和跨像素进位都使用同一原点。缓存键包含栅格化模式，精确与量化条目分开。位图字形、CT 原生绘制和排版坐标保持原样。

按 [FixedPageQA 说明](../../Tools/FixedPageQA/README.md) 准备同一份 Noto Serif CJK SC Regular 子集。两本书的样本章节合并空白并重排为两端对齐的满页段落，CSS 字号 18pt、行高 28pt，解析后字号 24。1032 × 1376 pt、2× 下，两端中英文均为 29 行、平均行宽 968 pt。CT 行距约 44.97 pt，HB 约 44.46 pt。HB 英文页覆盖 2328 个 UTF-16 单元，中文页覆盖 1181 个。填充率一致仍有不同的字形数量与重复率。

在 `078ec5e1` 加本次改动的独立目录运行 Release `testMatchedProseProfile` 五轮，每轮依次测 CT 系统、HB 精确、HB 量化。两种 HB 模式各用新渲染器和同一快照。下表各格为首帧 / 热重绘耗时中位数（5 / 15 次，ms），包含读回，不含排版、PNG 导出和显示。首帧指新图集首次绘制，进程和驱动可能已预热。

| 设备与样本 | CT 系统 | HB Metal 精确 | HB Metal 4 × 1 |
| --- | ---: | ---: | ---: |
| Mac 英文 | 2.86 / 1.77 | 40.74 / 5.79 | 15.65 / 5.65 |
| Mac 中文 | 12.36 / 2.19 | 40.24 / 6.03 | 28.95 / 6.03 |
| iPad Pro 13 英寸英文 | 2.23 / 1.60 | 27.27 / 5.56 | 10.47 / 5.51 |
| iPad Pro 13 英寸中文 | 6.38 / 1.79 | 29.86 / 5.91 | 21.14 / 5.87 |

两端首帧计数和像素结果一致。下表每格按精确 → 量化排列。差异图以同一 HB 快照的系统输出为基准。沿用通道平均绝对误差 < 3、最大通道差超过 32 的像素占比 < 5.5% 两项断言。

| 样本 | 首帧新建条目 | 首帧图集命中率 | 平均误差 | 超差像素占比 |
| --- | ---: | ---: | ---: | ---: |
| 英文 | 1930 → 152 | 0% → 92.12% | 0.02558 → 1.23865 | 0% → 1.80337% |
| 中文 | 1096 → 602 | 5.76% → 48.24% | 0.05295 → 1.80512 | 0% → 2.81113% |

量化增加了边缘像素差异，主要减少首帧字形生成耗时。热重绘直接复用实例，未查询图集，命中率不适用。可视化采集单独运行 `testCaptureMatchedProse`，保留 CT 系统、HB 系统基准、HB Metal 及差异图。

#### HB 纯文字页共享输出缓冲区

针对纯文字直绘的内部 BGRA8 输出，支持统一内存的 Apple GPU 在行跨度满足设备对齐、线性缓冲区不增加原有纹理预算时，直接向共享缓冲区上的纹理绘制。GPU 完成后由 `CGDataProvider` 保持纹理及 MVG 预算租约，直到图像释放。每次绘制都分配独立的输出，后续渲染与清缓存不会覆盖已交付的像素。窗口只为这份共享存储计费一次。外部目标、复杂合成、非对齐行宽和无法创建共享纹理时保留原路径。诊断分别统计 `sharedImages` 与 `readbacks`。

沿用上一节独立构建的样书与五轮 Release 方法，比较 4 × 1 相位下的 HB + Metal，每格为首帧 / 热重绘中位数（ms）。统计截止到 GPU 完成并返回可读取的 CGImage，不包含显示合成。对照期间绕过整页缓存。

| 设备与样本 | 复制读回 | 共享输出 |
| --- | ---: | ---: |
| Mac 英文 | 15.65 / 5.65 | 11.90 / 1.35 |
| Mac 中文 | 28.95 / 6.03 | 24.08 / 1.26 |
| iPad Pro 13 英寸英文 | 10.47 / 5.51 | 6.62 / 1.70 |
| iPad Pro 13 英寸中文 | 21.14 / 5.87 | 17.16 / 1.81 |

两端精确和量化模式的首帧平均误差及超差像素占比与上一节逐项一致。该优化消除渲染器内整页 CPU 复制，未测量后续显示系统可能产生的复制。首帧仍需栅格化未命中的字形。

FixedPageQA 在 iPad Pro 13 英寸上启动时默认显示英文精确相位。连续重绘各取五个独占采样窗口，每个窗口至少一秒。最初复制路径的 HB + Metal 中位数为 180.53 FPS，集成到 `c38d40a1` 的共享路径为 993.89 FPS，同轮 CT 系统为 693.54 FPS。两次构建间另有排版和 MVG 改动，隔离输出路径的比较见上表。此处按实际完成的整页图像计数，预览与显示刷新独立。512 和 513 像素宽的测试分别覆盖两端的共享及复制路径，并在清理缓存后核对图像。

#### HB 纯文字页首帧并行生成字形

EBook 轮廓书页的精确和 4 × 1 相位共用这条路径。每批最多收集 256 个连续的字形位置，按完整缓存键排除已有和重复的轮廓。至少 16 个缺失字形、单个带边距的字形不超过 96 × 96 像素时，最多用 6 个工作线程分别生成覆盖率。每个任务只读取不可变路径，使用独立的 Core Graphics 位图上下文。临时覆盖率和工作区先申请 CPU 预算，预算不足或批量过小时串行生成。按原文顺序更新缓存、打包图集、提交实例。遇到位图、大字形和绘制组边界先处理前一批，保留原有颜色与叠放顺序。

在 `9caf734d` 独立构建中做 Release 对照，排除同时进行的模块拆分。沿用上面的中英文满页样本、字体和 1032 × 1376 pt、2× 页面。每个版本各执行五轮 `testMatchedProseProfile`，每轮各模式新建渲染器，首帧后连续重绘三次。表中为优化前 → 后的中位数（ms）。首帧从已有快照绘制到返回图像，包含 GPU 等待，不包含排版和屏幕显示。字形准备是首帧的一部分。

| 样本 | 相位 | 首帧未命中 | 首帧 | 耗时降低 | 字形准备 | 热重绘 |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Mac 中文 | 4 × 1 | 602 | 25.94 → 16.48 | 36.5% | 15.80 → 6.73 | 1.49 → 1.34 |
| Mac 中文 | 精确 | 1096 | 37.07 → 20.32 | 45.2% | 26.49 → 9.81 | 1.48 → 1.45 |
| Mac 英文 | 4 × 1 | 152 | 11.60 → 11.31 | 2.5% | 3.40 → 2.88 | 1.35 → 1.60 |
| Mac 英文 | 精确 | 1930 | 35.09 → 29.90 | 14.8% | 22.46 → 15.87 | 1.56 → 1.65 |
| iPad Pro 13 英寸 中文 | 4 × 1 | 602 | 17.10 → 10.76 | 37.1% | 11.83 → 5.33 | 1.73 → 1.70 |
| iPad Pro 13 英寸 中文 | 精确 | 1096 | 25.64 → 15.05 | 41.3% | 19.58 → 8.67 | 1.55 → 1.64 |
| iPad Pro 13 英寸 英文 | 4 × 1 | 152 | 6.71 → 6.38 | 4.8% | 2.62 → 2.28 | 1.63 → 1.68 |
| iPad Pro 13 英寸 英文 | 精确 | 1930 | 23.06 → 16.80 | 27.1% | 17.40 → 11.08 | 1.57 → 1.60 |

两端各 20 组首帧对照的平均误差和超差像素比例均与基线逐项一致。4 × 1 中文为 1.8051、2.8111%，英文为 1.2387、1.8034%。沿用平均误差 < 3、最大通道差超过 32 的像素比例 < 5.5% 的验收条件。所有热重绘均无新增未命中。另用 `OutlineBatchTests` 逐字节核对顺序和覆盖率，验证临时预算释放及低预算回退。

#### HB + Metal 首帧队列启动与等待

以 `f4694234` 为隔离基线，沿用上一节的中英文样书、页面尺寸、4 × 1 和精确相位。两端 Release 各五轮，每轮重新创建渲染器，以取得可读 CGImage 为终点。此组固定排版和采样相位，未混入同期的 HB 模块拆分、字库和 4 × 4 改动。Mac 首次基线的中文 4 × 1 字形准备用了 8.14 ms，首帧 18.31 ms。表中使用优化后再次运行的未优化基线，字形准备 5.16 ms，更接近优化后的 5.63 ms。

真实页面的主要等待发生在提交命令到 GPU 开始执行之间。缩小命令队列容量、提交空命令均未明显缩短此间隔。跨渲染器复用空闲队列能改善后续创建，但首个渲染器仍需启动队列。最终保留每个渲染器独立的队列，在首次 HB 轮廓整页录制前提交一次 1 × 1 私有纹理清屏，与 CPU 录制、编译和字形准备重叠。正式绘制仍在同一队列提交一次，等其完成后才发布图像。额外清屏由 `queueStarts` 单独计数，占用临时 GPU 预算和在途名额，完成时归还。单在途名额、取消或资源不足时跳过。已有提交的队列和热重绘无需再次启动。系统绘制、外部目标与滚动增量路径不主动启动。

下表为优化前 → 后的中位数（ms）。首帧总时间包含队列启动，等待从页面编码结束到渲染返回。提交到 GPU 开始（`submitToGPU`）包含驱动处理与前序工作的影响，和 CPU 的 `commitCPU` 有重叠。GPU 列仅为正式页面命令的执行时间。完成通知与任务恢复分别记入 `gpuToCallback` 和 `resume`。这些指标不能相加作为首帧时间。

| 样本 | 相位 | 首帧 | 耗时降低 | 等待 | 提交到 GPU 开始 | GPU | 热重绘 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Mac 中文 | 4 × 1 | 14.83 → 10.33 | 30.4% | 6.37 → 1.52 | 5.94 → 1.24 | 0.24 → 0.18 | 1.42 → 1.30 |
| Mac 中文 | 精确 | 18.24 → 13.74 | 24.7% | 6.06 → 1.59 | 5.72 → 1.29 | 0.18 → 0.18 | 1.30 → 1.46 |
| Mac 英文 | 4 × 1 | 11.29 → 7.90 | 30.0% | 6.58 → 3.04 | 6.21 → 2.76 | 0.17 → 0.17 | 1.37 → 1.25 |
| Mac 英文 | 精确 | 23.31 → 18.97 | 18.6% | 6.66 → 1.35 | 5.86 → 0.77 | 0.66 → 0.18 | 1.31 → 1.43 |
| iPad Pro 13 英寸 中文 | 4 × 1 | 10.44 → 9.54 | 8.6% | 2.60 → 1.66 | 1.80 → 0.84 | 0.52 → 0.59 | 1.65 → 1.80 |
| iPad Pro 13 英寸 中文 | 精确 | 14.28 → 13.34 | 6.6% | 2.72 → 1.68 | 1.95 → 0.91 | 0.53 → 0.53 | 1.55 → 1.73 |
| iPad Pro 13 英寸 英文 | 4 × 1 | 6.28 → 5.56 | 11.4% | 2.55 → 1.67 | 1.78 → 0.85 | 0.55 → 0.56 | 1.65 → 1.74 |
| iPad Pro 13 英寸 英文 | 精确 | 16.80 → 15.54 | 7.5% | 2.84 → 1.76 | 1.97 → 0.97 | 0.68 → 0.52 | 1.57 → 1.77 |

中文 4 × 1 的 CPU 提交耗时在 Mac 从 0.027 降至 0.007 ms，在 iPad 从 0.005 降至 0.004 ms。iPad 热重绘本轮偏慢，另跑五轮中文 4 × 1 首帧为 9.61 ms、热重绘 1.67 ms，尚不能据此判断热重绘有稳定收益。两端各 20 组首帧的平均误差和超差像素占比与基线逐项一致，沿用原像素阈值。热重绘未重复清屏，也没有新增图集未命中。

#### HB + Metal 4 × 4 相位的轮廓复用与覆盖率批处理

同一次页面回放内，按资源域、字体实例和字形编号共享未变换的 CGPath，首次使用时才构建。最多保留 1024 项，计入 CPU 预算，上限取 4 MiB 与预算 1/16 中较小者。每个并行工作线程复用自己的 96 × 96 sRGB 位图，逐次清空使用的行，并按各自的变换及相位独立绘制、提取 R8 覆盖率。小批次、预算不足或无法创建工作位图时沿用原有栅格化路径。图集键仍区分全部 16 个相位。

以 `8764689f` 为基线，在隔离的 Release 测试中交替启用旧实现和新实现，两者均为 4 × 4。沿用 `testMatchedProseProfile` 的《财务自由之路》和《Effortless English》正文，1032 × 1376 pt、2×，统一 NotoSerifCJKsc-Regular 24 pt，每页 29 行。每端运行三轮，每轮六对，每种实现每页独立创建 18 个渲染器，每个渲染器首帧后重绘三次。下表是从已有快照绘制至取得可读图像的中位数，单位 ms，像素检查在计时外。降幅按未舍入的首帧中位数计算。

| 样本 | 首帧 | 降幅 | 字形准备 | 等待 | 热重绘 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Mac 中文 | 12.291 → 10.872 | 11.54% | 7.313 → 5.833 | 1.571 → 1.531 | 1.324 → 1.294 |
| Mac 英文 | 8.181 → 7.848 | 4.07% | 4.813 → 3.628 | 1.444 → 2.042 | 1.256 → 1.297 |
| iPad Pro 13 英寸 中文 | 11.417 → 10.125 | 11.31% | 7.015 → 5.781 | 1.656 → 1.644 | 1.732 → 1.756 |
| iPad Pro 13 英寸 英文 | 7.127 → 6.386 | 10.39% | 3.772 → 3.046 | 1.728 → 1.705 | 1.783 → 1.794 |

收益来自降低未命中字形的生成成本。Mac 英文页等待增长抵消了部分收益，热重绘无一致加速。两端首帧图集命中率均保持中文 304/1163（26.14%）、英文 1506/1930（78.03%），热重绘均无新增未命中。新旧整页 RGBA 逐字节相同。与同一 HB 快照的系统绘制相比，中文平均误差 0.622370、最大通道差超过 32 的像素占 0.046390%，英文分别为 0.508594、0.054911%。继续要求平均误差 < 3、超差比例 < 5.5%。

#### HB + Metal 中文首帧字形任务调度

Mac 单独插桩检查上一节的中文页。在并行工作线程计时的轮廓取得、路径添加与填充、Alpha 提取三项中，路径添加与填充占约九成。线程时间有重叠，不能作为整页耗时占比。正式对照已移除这些探针。

原来每个工作线程固定处理一段连续字形，复杂字形集中时其他线程会先完成。现在把每批未命中字形切成约六个一组的小段，线程交回结果时领取下一段，按输入顺序合并。并行上限仍为六，沿用每线程独立工作位图和原有预算。按批次预留任务和索引空间，图集放置时直接使用查到或刚分配的槽位。用 251 个复杂度不均的字形验证非整除分组、顺序、逐字覆盖率及预算归还。

隔离测试沿用上一节的样书、排版、设备和 Release 计时口径，在同一程序内交替执行 `b24888af` 的原始实现及新实现。两边均为 4 × 4，表中是每端每页 18 对新建渲染器的中位数（ms）。末列统计新实现首帧更快的配对数。

| 样本 | 字形准备 | 首帧 | 首帧降幅 | 等待 | 热重绘 | 首帧更快 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Mac 中文 | 6.036 → 5.749 | 11.383 → 11.012 | 3.25% | 1.603 → 1.602 | 1.202 → 1.145 | 14/18 |
| Mac 英文 | 3.852 → 3.543 | 8.238 → 8.131 | 1.30% | 2.124 → 2.392 | 1.264 → 1.385 | 12/18 |
| iPad Pro 13 英寸 中文 | 5.681 → 4.919 | 9.991 → 9.218 | 7.73% | 1.579 → 1.589 | 1.659 → 1.666 | 18/18 |
| iPad Pro 13 英寸 英文 | 3.001 → 2.697 | 6.089 → 5.816 | 4.47% | 1.498 → 1.521 | 1.636 → 1.655 | 18/18 |

中文页的字形准备耗时在 Mac 和 iPad 分别降低 4.76% 和 13.40%。Mac 英文首帧降幅较小，热重绘本轮较慢，不能据此推断热帧有收益。全部新旧首帧的 RGBA 逐字节一致，图集命中率、系统参考误差和超差比例与上一节一致，所有热重绘均无新增未命中。平均误差 < 3、最大通道差超过 32 的像素比例 < 5.5% 两项门槛保持不变。

### 既有样本记录

以下按功能归集历史观测。设备与版本仅描述当次环境，重新验收使用[功能验收](DESIGN.md#功能验收)中的条件。

#### 出版物与原文映射的样本

- Mac 阅读窗口和 iPad M5 模拟器使用《Sous le vent》的 SVG 版与同一份旧索引验收。重开后重建 13 个索引单元，仅存在于无障碍说明的词组从正文结果中消失。搜索可见短语并打开结果，两端都定位到第 2 页的同一 EPUB CFI。iPad 模拟器截图核对了短语的命中底色。 [EPUB 3 社区样书](https://idpf.github.io/epub3-samples/30/samples.html)
- Mac 原生窗口和 iPad 模拟器用含宽表及重复注音的同一 EPUB 验证了搜索跳转。目标列完成横向滚动后，各记录一次位置。暂缓可见回调后改选第二个注音、重放旧视口回调或取消跳转，核对仅确认仍有效的结果。返回后回到发起搜索的段落。布局回归另核对了横排及两种竖排中的注音命中范围和固定版式文字的可见区域。

#### EPUB 容器与导航的样本

- Mac 原生会话用六个样本核对了单个及两个索引损坏、两类列表的补齐顺序及跳转确认。iPad M5 模拟器在 Release 阅读窗口用混合索引样书保留 EPUB 3 的章节目录，并从 NCX 补齐原书页码表。点选「42」后显示第二章原文，重新打开面板时该页码仍标记为当前项，书库保存的 CFI 指向同一原文节点。

#### Kindle 与 MOBI 原件的样本

- Mac Release 阅读器用三页 Windows-1252 合成样书完成系统文件打开验收。封面图片居中显示于第 1 页，点按图片经原文件的 `filepos` 到第 2 页的「Café on the western pier」。RTL 对开页左侧显示第 3 页的 SVG、阴影和竖排表格，右侧保留第 2 页。重复从系统打开同一文件后，继续使用现有标签和原文锚点。退出进程再打开时恢复到第 2 页相同锚点。切成单页和原尺寸后段落仍可见，翻到第 3 页确认 SVG 的绿色填充与紫色阴影像素，再次退出重开后保留第 3 页原文锚点及缩放设置。书库文件的字节与输入原件一致。 [固定版式 MOBI6 回归样本](../../Tests/ReaderLibraryTests.swift)

#### 样式与层叠的样本

- Mac 原生回归在适页和原尺寸核对了混合元素关系、被跳过元素对相邻规则的影响、SVG 复用作用域、绘制色值和链接命中。重排用例核对紧接标题的首行缩进及原文锚点。SVG 搜索用例确认相邻规则隐藏的字句已退出搜索，可见字句仍可检索。iPadOS 27.2 的 M5 模拟器从系统文件入口在 Release 阅读器打开固定页样书，七处绘制颜色与预期相符，点按应用相邻规则的图形跳到第 2 页。入库 EPUB 与输入文件逐字节一致。
- Mac 原生回归用重排样书核对首行缩进、零优先级、ID 与大量类选择器的排序及原文锚点。固定 SVG 在适页和原尺寸下核对嵌套分支、无效参数、实例作用域、隐藏图注和变换后的链接。iPadOS 27.2 的 M5 模拟器从系统文件入口打开固定页样书，八处绘制色值符合预期，点按变换后的图形到达第 2 页。入库 EPUB 与输入文件逐字节一致。
- Mac 原生回归通过适页与原尺寸的 SVG 色值、链接及隐藏文字检索检查，覆盖混合命名空间、隐藏同类元素、复用子树根和无效的 `An+B` 规则。重排样书核对首行缩进、行高、字距和原文锚点。既有子元素和兄弟元素选择器用例一同通过。iPadOS 27.2 的 M5 模拟器从系统文件入口在 Release 阅读器打开固定页样书，六处颜色符合预期，点按图形链接后显示目标页。入库 EPUB 与输入文件逐字节一致。
- Mac 阅读器完整回归纳入重排和固定版式样书。重排核对正向与倒序筛选、嵌套位置选择器、首行缩进、字距和原文锚点。固定 SVG 在适页和原尺寸下核对八处颜色、列表优先级、无效分支、复用作用域、变换后的链接及隐藏图注检索。iPadOS 27.2 的 M5 模拟器从系统文件入口在 Release 阅读器打开固定页样书，截图中八处色值符合预期，点按变换后的图形跳到第 2 页。入库 EPUB 与输入文件逐字节一致。
- Mac 阅读器完整回归在适页和原尺寸核对两种诗行的字距、换行、第二行链接及选区，确认检索段落和 CFI 对应同一原文。另核对 `<pre>` 的默认值及样式覆盖、行内 `pre-line` 和 XHTML 容器隐藏的 SVG 图注。iPadOS 27.2 的 M5 模拟器从系统文件入口在 Release 阅读器打开样书，截图测得两种诗行首对字母的间距分别约为 67.6 和 27.0 原书点，两种模式均保留换行。点按第二行的链接到达第 2 页，入库 EPUB 与来源逐字节一致。
- Mac 阅读器完整回归核对样书中由媒体条件与 CSS 变量隐藏的备用分支、行内隐藏文字及隐藏换行。混合大小写的 `none` 在样式解析后统一处理。隐藏的 `canvas` 不影响打开样书，可见的 `canvas` 仍触发版式提示。适页和原尺寸下，隐藏内联节点前后的文字仍在同一行，相邻选择器的样式、原文锚点及引用隐藏分支定义的 SVG 图形和链接均可用。全文索引随提取版本重建。
- iPadOS 27.2 的 M5 模拟器在 Release 阅读器从系统文件入口打开样书，实测两个被隐藏节点隔开的词组均在原来的一行。书内搜索 `Secret` 得到零结果，`Harbor light` 命中第 1 页并可定位。清除搜索选区后，点按可见的 SVG 实例到达第 2 页。入库原件与输入文件逐字节一致。

#### 分页与连续阅读的样本

- iPad M5 模拟器在同一竖屏视口从《The Voyage of Life》的 Childhood 正文打开两版。前章的文字与页框位置一致，固定画页的滚动高度由 1280 点降为 702.5 点。截图中画页起点提前约 289 点，画页之后可直接看到 Youth 正文。从固定画页冷启动时，截图核对已保存的页内关注点位于视口中央，书库中的位置记录一致。Mac 窄窗口用合成滚轮核对正文与画页的页框相接。原生回归覆盖 SVG 和位图页、适页和原尺寸，以及横排和两种竖排下的定位与链接坐标。
- Mac 阅读窗口用公开样书《The Voyage of Life》核对冷启动从 Childhood 画页续读。用合成滚轮向前进入 Youth 正文，再向后返回 Childhood 画页。在同一画页的两个停留位置保存了不同的归一化坐标。分页阅读另核对了正文第 5–6 页、画页第 7 页、下一章正文第 8–9 页，以及反向翻回第 7 页。原生回归覆盖横排和两种竖排方向。 [EPUB 3 社区样书](https://idpf.github.io/epub3-samples/30/samples.html)
- iPad M5 模拟器以同一份样书从 Childhood 画页冷启动，用竖屏触控自动化拖入 Youth，核对保存的 XHTML 资源和原文 CFI。从该正文位置重开并反向拖动，书库保存 Childhood 画页的书脊项和归一化位置。继续往回滚可看到画页和前一段正文接在同一视口中。

#### 文字与注音的样本

- Mac 原生回归覆盖重排横排、左右两种竖排及固定版式右起竖排，核对正文检索、读音命中的绘制和点选、基字 CFI、无障碍文字顺序和旧索引失效。iPadOS 27.2 的 M5 模拟器通过系统文件入口用 Release 阅读器打开右起竖排样书。截图确认「きょう」位于「京」旁、「し」位于「市」旁，中间的「都」保留空注音。旧式标记中的「にほん」对应「日本」，下一条「ご」对应「語」。入库原件与输入 EPUB 的 SHA-256 一致。

#### 固定版式的样本

- Mac 阅读窗口使用 EPUB 3 样书《Sous le vent》核对过此路径。打开第 3 页时，从侧栏选择旧版保存的第 2 页书签，可回到原页及其中心点，原书签保留。从第 1 页正常翻到第 2 页后添加书签，保存对应书脊项和页内坐标。

#### 书内 SVG 的样本

- Mac 上将 Release 阅读器进程与网络隔离，在独立书库用社区公开样书《Sous le vent》的 SVG 版验证。修复前后截取第 1 页并对照标题字形。翻到第 2 页添加书签，冷启动重新打开后，书签仍在侧栏，续读和书签保存的原文位置均指向同一 SVG 页并逐字段一致。 最终构建为已有书库重建了该书的 13 个检索单元，直接查询新版本全文索引在第 2 页命中样书词组。 [EPUB 3 社区样书](https://idpf.github.io/epub3-samples/30/samples.html)
- Mac 离屏原生绘制对照《Sous le vent》两种 EPUB 版本的第 2、5、12 页。第 2、5 页的小型大写改用衬线字形，原生选区的横向起点均保持在 0.02 pt 容差内，第 12 页的图像像素一致。M5 iPad 模拟器的 Core Text 诊断核对了同一内嵌字体和作者显式备选字体的顺序。 [EPUB 3 社区样书](https://idpf.github.io/epub3-samples/30/samples.html)
- Mac 适页和原尺寸回归核对了字体度量、嵌套上移与下移、路径文字、符号实例和原文定位。iPad 模拟器从书库打开样书，按截图复核文字及裁剪的位置，点击位移后的文字链接到达第 2 页。
- Mac 适页和原尺寸回归核对了描边顺序、局部样式、透明度、曲线字形和原文定位。iPad 模拟器从书库打开同一份样书，核对页面色值，并长按描边标题打开选区菜单。
- Mac 适页和原尺寸回归还核对了跨 `tspan` 的整段渐变、用户坐标系中的渐变描边、曲线路径字形上的书包图案、失效引用的填色结果，以及链接、选区和 CFI。iPad 模拟器从书库打开该样书，按截图色值核对了渐变、描边、曲线文字和后备颜色，并长按字形打开选区菜单。
- Mac 阅读窗口与 iPad 模拟器从正常阅读入口打开固定版式样书，同一行同时跨过斜直线与曲线。截图核对了基线、字形角度与选区，Mac 双击和 iPad 长按均只选中预标的 Copper。自动回归覆盖适页与原尺寸、起始偏移、开放路径裁切、链接及原文锚点。跨文件回归另核对了源 SVG 的内嵌样式、转义片段和引用处的百分比视口。Mac 阅读窗口和 iPad 模拟器从书库打开跨文件样书，核对曲线字形的绘制坐标，点按链接后均到达目标页。
- 拉伸排版回归比较了同一字形在曲线与直线上的绘制像素，核对适页和原尺寸下的选区、文字链接以及裁剪文字的镂空。Mac 阅读窗口和 iPad 模拟器从书库打开包含两种排版方式的样书，截图确认拉伸的字形轮廓沿曲线弯曲，点击弯曲字形后均到达第 2 页。
- Mac 适页与原尺寸回归核对了嵌套实例、跨文件的同名渐变、图形定位和正文选区。iPad 模拟器从书库打开样书并核对绘制色值，点按裁剪区外留在原页，点按可见的外部 SVG 实例进入第 2 页。
- Mac 阅读窗口和 iPad 模拟器从书库打开同一本 SVG 样书，截图核对了透明区域、旋转裁切、蒙版中的 SVG 图片和百分比尺寸。两端均验证了点击外层图片链接可跳到目标页。iPad 模拟器还打开图片详情并核对预览内容。
- Mac 阅读窗口和 iPad 模拟器打开嵌套视口样书，截图核对了百分比定位、`meet` 和 `slice`、可见溢出、零尺寸以及蒙版中的视口。两端点按旋转视口的裁切外区域都停在原页，点按保留区域都打开了目标页。适页和原尺寸的回归另核对了选区和图形定位。
- Mac 原生回归在适页和原尺寸下核对了旋转字形的中心、选区、链接和 CFI，也核对了实线、虚线和透明描边的参考框及按字形范围移动的裁剪。iPadOS 27.2 的 M5 模拟器用 Release 阅读器从系统文件入口打开同一 EPUB，读取截图像素确认红色文字已旋转、绿色文字裁剪已平移。点按实际绘出的红色字形后打开第 2 页。入库文件与输入 EPUB 的 SHA-256 一致。
- Mac 原生回归在适页及原尺寸下核对了图组旋转支点、未裁剪的参考框、完整透明描边、实例及嵌套视口的定位、链接和文字 CFI。iPadOS 27.2 的 M5 模拟器用 Release 阅读器从系统文件入口打开合成 EPUB。截图核对了旋转后对齐的红蓝图形、蓝色图形的裁剪边和两个绿色图形的位置。点按红色图形到第 2 页，入库文件与原件的 SHA-256 一致。
- Mac 原生回归在适页和原尺寸下核对了带偏移的实例旋转、裁剪后的链接、透明虚线描边、嵌套引用和外部符号的书签坐标。iPadOS 27.2 的 M5 模拟器用 Release 阅读器从系统文件打开样书，截图核对了三种实例的显示位置，点按来自书包内另一文件的绿色符号后显示第 2 页。入库文件的 SHA-256 与原件一致。
- Mac 适页和原尺寸回归核对了移动后的裁剪链接、不同参考盒的变换原点、路径文字、选区和图形书签。iPad 模拟器从书库打开同一样书，核对了变换后的屏幕像素，点按裁剪区外留在原页，点按可见图形后跳到 XHTML 页并核对其中的 SVG 旋转。
- Mac Release 阅读窗口从正常入口打开合成固定页，在屏幕截图中对同一幅两像素黑白素材取样。两组最近邻样本的黑白交界均无混色像素，两组平滑样本分别有 110 和 109 个混色像素，两组 `pixelated` 样本均为 2 个。iPad Release 已完成构建，图像缩放的真机交互仍待核对。
- Mac 原生回归在适页和原尺寸下核对了逐字坐标、选区、CFI、检索段落及两条等价复用文字裁剪的绘制结果。iPadOS 27.2 的 M5 模拟器从系统文件入口在 Release 阅读器中打开固定版式样书。原始截图中，含省略片段的正文与对照行左右边界一致，复用文字裁剪和直接绘制的字形左右边界各相差一个像素。该样本还核对了样式级联恢复可见的字符，入库原件与输入 EPUB 的 SHA-256 一致。
- iPad Pro 13 英寸（M5）模拟器使用 iPadOS 27.2 和 `b41fc7e` 的 Release 阅读器，从书库打开两页合成样书。测试书库由正式 EPUB 导入代码生成，入库原件与样书逐字节一致。截图核对了虚线、间隙、计算后的线宽和路径标记。点击间隙留在第 1 页，点击有颜色的虚线段进入第 2 页并显示目标正文。真机与系统「文件」选择器路径待复核。
- Mac 适页和原尺寸回归核对了嵌套视口、错切后的渐变描边、`use` 引用、标记叠放和链接命中。iPad 模拟器从书库打开同一份样书，检查了线宽、虚线、标记尺寸和各层覆盖处的色值。
- Mac 适页和原尺寸回归核对了箭头方向、椭圆弧接点、标记独立裁剪、渐变继承、循环引用和原链接命中。iPad 模拟器从书库打开同一份样书，并对照实际页面的标记位置与色值。
- 渐变回归在适页和原尺寸下核对色值、非等比变换、色标硬边、透明度、图形链接与书签。跨文件样书另外验证了样式表路径、渐变色标克隆、模板继承、循环引用和无效地址的后备颜色。Mac 阅读窗口和 iPad 模拟器从书库打开样书，截图核对填充、描边及后备颜色，点击带渐变的图形都到达第 2 页。
- Mac 回归在适页和原尺寸下核对了重复单元的位置、位图与透明度、链接命中和文字选区。iPad 模拟器从书库打开样书，核对了本页与书包图案，以及描边、旋转和错切。点按裁剪区外留在原页，点按保留图形跳到含 SVG 图案的 XHTML 页面。
- 适页和原尺寸回归核对了圆角、非零 `viewBox`、描边边界、原文选区及完全裁掉的图形定位。iPad 模拟器从书库打开合成样书，点按镂空区域后留在第 1 页，点按有效图形后跳到第 2 页，并核对了 XHTML 的裁剪像素。
- Mac 回归在适页及原尺寸核对了 SVG 和 XHTML 裁剪、嵌套视口、书写方向和链接命中。iPad 模拟器从书库打开同一样书，核对可见边缘和裁剪区外的点按，点按可见链接后验证目标页的两个裁剪区域。
- Mac 适页和原尺寸回归核对了继承与局部覆盖、循环与超长值的备用值、跨文件资源地址、SVG 实例覆盖及蒙版。iPad 模拟器从书库打开同一份样书，截图核对裁剪和填色，并验证点按裁剪区外留在原页，点按可见图形跳到第 2 页。
- 适页和原尺寸回归用等价的 SVG 路径对照曲线像素，并核对混合单位、弧旋转、失效算式、镂空区域和文字选区。iPad 模拟器从书库打开合成样书，截图核对曲线轮廓和计算边界，点按镂空处留在原页，点按可见部分跳到使用计算裁剪的 XHTML 页。
- 跨文件裁剪回归覆盖适页和原尺寸的嵌套裁剪、不同资源的同名定义、引用处视口、字体轮廓、图片预览、文字选区和图形书签。Mac 阅读窗口和 iPad 模拟器从书库打开样书，截图核对裁剪边界及镂空，点击保留区域均到达第 2 页。
- Mac 原生回归在适页和原尺寸下，对照实际绘制的字形核对直接文字、`use` 引用、镂空、链接和图形锚点。iPadOS 27.2 的 M5 模拟器从系统文件入口在 Release 阅读器中打开固定版式样书。直接裁剪和 `use` 引用各有 627 个墨迹采样点与对照行一致。点按镂空处留在第 1 页，点按复用字形的轮廓到达第 2 页；入库 EPUB 与输入文件的 SHA-256 一致。
- Mac 阅读窗口与 iPad 模拟器从书库打开文字裁剪样书，核对了直接字形、沿路径的引用文字和包围盒坐标。两端点按字形的镂空处都停在原页，点按裁剪后保留的色块都跳转至样书的目标页。
- Mac 适页和原尺寸回归用同页实际绘出的位图字形作参照，核对了直接裁剪、沿路径拉伸的引用实例和对象包围盒坐标。iPad 模拟器从书库打开同一样书，点按位图字形的镂空处留在原页，点按保留的环形区域跳至目标页。
- Mac 适页和原尺寸回归核对了分组合成、百分比与数值表达式、渐变与滤镜、原有链接和文字选区。iPad 模拟器从书库打开同一样书，核对半透明 SVG 的色值，点按图形链接后核对固定 XHTML 与内嵌 SVG 的透明度。
- 跨文件蒙版回归核对适页和原尺寸的透明度、线性亮度、嵌套裁剪、字形镂空、链接与书签位置，并验证同名定义、无效及循环引用和静态资源的文件范围。Mac 绘图回归与双端 Release 构建通过。iPad 模拟器从书库打开样书并核对截图，点击蒙版覆盖的图形到达第 2 页。
- Mac 阅读窗口与 iPad 模拟器打开同一固定版式 EPUB，截图核对了透明度和亮度蒙版、旋转后的蒙版范围、嵌套裁剪与位图蒙版。两端另从书库打开文字蒙版样书，将逐字旋转、半透明文字和沿路径文字与同页对照字形比较。回归验证了正文搜索、选区、链接命中与图形定位。
- iPad 模拟器从书库打开含投影的固定页样书，通过截图核对原图形、半透明投影和裁剪外的背景。点按投影后留在原页，点按图形后跳到第 2 页。
- 原生绘制回归在适页和原尺寸下核对色相、饱和度、通道曲线、透明度及原语裁切范围。iPad 模拟器从书库打开同一组合成色样，核对了九处屏幕像素，包括半透明混合和跨步骤色彩空间转换。
- Mac 适页和原尺寸回归对照独立噪声计算，核对两种纹理、对象包围盒坐标、图块相位、位移和链接几何。iPad 模拟器从书库打开同一样书，逐像素检查缩放下跨多个图块的纯色色带，并验证点按原图形可进入目标页。
- Mac 适页和原尺寸回归核对了横纵半径、半透明位移贴图、裁切、书包内引用及选区。iPad 模拟器从书库打开同一样书并核对色值。点按滤镜扩张区域停在原页，点按原图形进入目标页。
- 适页和原尺寸回归核对了书包滤镜的色值、模板裁切、原文选区和图形链接。iPad 模拟器从书库打开合成样书，核对了模板位移、缺失及循环引用的原色，并点按滤镜图形跳到着色后的 XHTML 页。
- Mac 阅读窗口和 iPad 模拟器从正常书库入口打开同一本固定版式样书。两端截图核对了分别定位和旋转的三个字形与椭圆弧填充，Mac 双击和 iPad 长按均只选中预标的 Copper。回归另用适页与原尺寸核对组合字符、选择原文锚点、弧线链接和书签坐标。

#### 原文定位与区域导览的样本

- Mac 会话回归覆盖目录、印刷页码和正文链接，核对失效偏移、重复前后文、选区两端及跳转确认后的续读写入。社区样书《Georgia》的 752 至 758 页均按原文顺序定位，其中 752 和 754 两页同时核对了书稿给出的前后文。 [Georgia CFI 样书](https://idpf.github.io/epub3-samples/30/samples.html)
- Mac 会话回归用《Haruko》原书核对 65 个顶层面板的坐标，从目录打开分布在四页的面板并确认整个目标进入视口。另用自制 EPUB 验证部分目标可见时不写续读、像素裁切、无效区域、前进后退及视口变化。 [Haruko 区域导航样书](https://idpf.github.io/epub3-samples/30/samples.html)
