# FixedPageQA 真机可视化验证

使用带本地签名配置的 Mac 和已解锁的 13 英寸 iPad Pro。按 [EBook 第 42 阶段](../../Libraries/EBook/DESIGN.md) 准备两本本地样书，将副本分别命名为 `English.epub` 和 `Chinese.epub`。在仓库根目录运行以下命令。

```sh
EBOOK_REAL_PROFILE_DIR="/path/to/books" bash Tools/FixedPageQA/review.sh "<iPad UDID>"
```

脚本在 `.build/FixedPageQA` 生成 Release 工程，运行 `testCaptureBookReview`，再独立启动查看器。每本书保留前三页和四个滚动位置，每个位置保留首次非首帧采样的 System、Metal 和差异图。设备保留最近一组完整结果，卸载 FixedPageQA 可清除。样书和生成的画面仅供本地验证。

轻触切换面板，滑动切换采样位置。竖屏按 2064 × 2752 像素展示，横屏等比缩放。差异图按 RGBA 的最大通道差着色，黑色表示相同，黄色放大八倍，红色表示超过 32。

静态对照显示采集耗时，包含 Metal 图像交付，不含图片导出和屏幕显示。比较版本性能时单独运行 `testRealBookWindowProfile`，避免采集过程的编码和磁盘活动影响后续帧。

## 原书章首页、代码与表格

本地准备《Physically Based Rendering》第四版 EPUB。以下模式单独构建 iPad 预览应用，不需要另两本样书或 XCTest 连接。测试副本仅放入忽略的构建目录和本机签名的测试应用，不要提交原书、导出图或设备日志。

```sh
EBOOK_PBRT4_FIXTURE="/path/to/book.epub" bash Tools/FixedPageQA/review.sh "<iPad UDID>" --pbrt4
```

等预览出现后滑动翻页，用顶部控件切换 Metal 和 Core Graphics。测试使用原书的 XHTML、外部样式表、嵌入字体和图片。视口为 910 × 1244 逻辑单位，扣除两侧各 32 的页边距后，以 2× 绘制宽 1692 像素的正文。页码随字体和分页变化，测试按表格内容和嵌套代码定位。两处在同一页时只导出一份。

```sh
xcrun devicectl device copy from --device "<iPad UDID>" \
  --domain-type appDataContainer --domain-identifier com.synomancer.ebook.fixedpage.qa \
  --source Library/Caches/PBRTReview --destination "/path/to/new-output-directory"
```

核对导出的 PNG 和 `metrics.json`。JSON 中尺寸和位置使用逻辑单位，PNG 使用物理像素。配套 macOS 回归可在 `Libraries/EBook` 下运行。

```sh
EBOOK_PBRT4_FIXTURE="/path/to/book.epub" swift test --scratch-path .build/unified -c release \
  --filter 'testPBRT4|testReflowTrackingAndKerning|testReflowDeclaredWeightsAndSynthesis|testReflowInheritedLineHeights|testReflowInlineBaselineAlignment|testReflowLineStrutAndBreaks|testReflowFirstChildTopMargin|testReflowTableCellPadding|testReflowBoxAndAuthoredBorders'
```

### 13 英寸 iPad Pro（M5）原书验证结果

独立 Release 应用运行于真机，导出 1820 × 2488 像素的页面图。参考为用户提供的 Apple Books 第 23 页截图，比较区域为正文，不含书名、页码及系统页边距。原书章首页插图宽 1692 像素、高约 710 像素。浅黄色背景为 `#f2edbd`，修复后高 1200 像素。插图与背景的间距从 12 像素调整至约 23 像素，参考图约 22 像素。正文坐标以背景上沿为基准，便于排除页边距与阅读器界面差异。

**标题基线与字体度量**

原书章首页使用内嵌的 Univers LT Std Black。每 em 为 1000 字体单位，上升部 724、下降部 276、行间隙 200，字号为 36 个逻辑单位。此前全部行间隙都留在行底。横排流式文本现在按实际字形串的字体度量，在上、下各分配一半行间隙，理论基线距行顶为 `36 × (724 + 200 / 2) / 1000 = 29.664`。2× 输出中，基线下移约 7.2 个物理像素。生产代码不使用本书的字体名和数值。

在 2× PNG 的标题区域，以红通道值小于 180 识别字形墨迹。两种后端的色块上沿均为 y=797，墨迹从修复前的 y=796–849 移至 y=803–856，相对上沿从 −1 变为 +6 像素。Apple Books 截图目测约 +6 像素。上轮按竖屏截图目测宽度约 578 像素。本轮使用可直接量取像素的横屏原图，按相同阈值测得 576 像素，修复前为 557 像素。

**字宽与字重**

原书用 `<strong>` 请求粗体，但 `@font-face` 没有声明粗体字重。文件名含 Black 不能代替 CSS 字重描述符。原书没有为标题设置 `letter-spacing`。用原字体运行 HarfBuzz，开启和关闭 `kern` 都得到 7833 个设计单位。在 macOS WebKit 中用 36px 和同一内嵌字体单独测量，关闭和允许合成粗体时推进宽度分别为 281.988 和 292.988 逻辑单位。推进宽度含字形两侧的留白，不能直接当作墨迹宽度。

先按字体族、样式与声明字重选择可用字面。允许合成且缺少粗体时，由 HarfBuzz 对对应的内嵌字体实例加粗并调整推进量。`font-synthesis: none` 或 `font-synthesis-weight: none` 可禁用。正负字间距独立于字偶距，零字间距保留原生字偶距。用 Arial 的 AV 字对验证，Georgia 的 AV 在本机没有字偶距变化。

**横屏双页中的章首页**

Apple Books 横屏参考图为 2752 × 2064。左页插图宽 1122、高约 471 像素，下方间隔约 22 像素，色块从 y=693 到 1892，高 1200 像素。原书声明 `height: 600px`，横屏仍保留这个高度。用 625 × 911 逻辑单位模拟单页，另以 625 × 850 模拟工具栏占用更多高度。预览分别导出左页和下一章首屏，未模拟完整双页切换。

显式行高采用行高与字体上升部、下降部之和的差值分配上下留白。无单位倍率随子元素字号重新计算，百分比和长度在声明处计算后继承。段内换行不附加段后距，只有较小文字的行仍保留所在段落的基线度量。回归测试还覆盖负行间距、上下标、嵌套行内元素以及长度和百分比基线偏移。

真机在参考宽度下仅有 1 页，色块逻辑高度 600。短视口修复前有 2 页，第二页仅剩色块的高度占位和空行。横向分页时，若章末只剩固定高度块的结束占位，则将其收至当前栏底。保留原有文本范围和 HarfBuzz 占位行，不缩放插图、标题或正文，不改变连续滚动布局。修复后两种横屏视口在真机上都只有 1 页，两个后端均能生成快照。短页色块覆盖 y=558–1635，恰好止于下页边距前。

按红通道值小于 180 测量，真机横竖两种尺寸下 Metal 标题墨迹宽 579 像素，Core Graphics 宽 580 像素，距离色块顶边均为 6 像素。相对横屏参考图仍宽 3–4 像素。右页的标题链接颜色、下划线和段距仍与参考图有差异。

代码和表格没有对应的 Apple Books 对照图，依据原书样式及真机输出核验。函数体和内层语句分别多缩进 32、24 个逻辑单位，单元格内代码多缩进 21.33。无边框表格未绘制网格，编号右对齐，单元格内边距 2.67，符合原书的 `2pt`。

| 页面 | Metal 与 Core Graphics 的 RGBA 平均绝对误差（0–255） | 任一通道差值超过 32 的像素占比 |
| --- | ---: | ---: |
| 竖屏章首页 | 0.151 | 0.000% |
| 横屏章首页 | 0.183 | 0.0002% |
| 短横屏章首页 | 0.196 | 0.0002% |
| 横屏正文首页 | 0.629 | 0.190% |
| 表格和代码 | 0.374 | 0.104% |
| 嵌套代码 | 0.518 | 0.147% |

数据来自同一版真机应用、同一快照的两份 PNG。真机验证使用独立应用导出页面，未覆盖完整阅读器的 SwiftUI 合成。本轮 macOS EBook 测试 141 项（含原书）、GraphicsCoreHB 测试 39 项均通过。对 20 个目标文件的未定义符号检查未发现直接 Core Graphics 或 ImageIO 引用。另查 Core Text，GraphicsCoreHB 既有的 InstalledFace 系统字体访问路径引用 9 个符号，不属于本次内嵌字体的加粗和排版路径。

### 第一章球面方程上标

原书在四个变量后分别使用 `<sup>2</sup>`。定位时使用未带样式的原文，显示结果应为 x² + y² + z² − r² = 0。原书测试逐个检查四个数字字号小于前面的变量、字形基线提升超过变量字号的四分之一。macOS 的三个定向测试通过，预览增加 `equation.png`。

iPad 的 `equation-Metal.png` 和 `equation-System.png` 均显示四个上标。2× 输出中以红通道小于 128 判断墨迹，四个数字底部均为 y=171，变量 x 底部为 y=182。此次在独立预览中未复现指数与变量平齐，未调整排版器。上述结果不覆盖用户正在使用的阅读器安装版本或纯文本复制。

## 中英文纯文字相位对照

用静态 Noto Serif CJK Super OTC 的第 12 号字面（SC Regular）和 Homebrew 的 `hb-subset` 在样书目录生成本地字体子集。

```sh
export EBOOK_REAL_PROFILE_DIR="/path/to/books"
python3 Tools/FixedPageQA/prepare_font.py "$EBOOK_REAL_PROFILE_DIR" ~/Library/Fonts/NotoSerifCJK.ttc
bash Tools/FixedPageQA/review.sh "<iPad UDID>" --matched
```

`testCaptureMatchedProse` 把两章的原文重排为统一的满页段落。左右滑动或点按「精确」「4 × 4」切换相位。Core Graphics 和 Metal 绘制同一份 HarfBuzz 排版，差异图比较两者的输出。暂停连续绘制后，面板显示采集的首次绘制耗时和图集命中率。单独运行 `testMatchedProseProfile` 可跳过 PNG 导出并测量首次和三次重复绘制。重复绘制直接复用字形实例时没有图集查询。

### 连续绘制

在 `--matched` 模式下选择 HB Core Graphics 或 HB Metal，顶部决定预览画面，底部同时保留两条路径最近一次完整采样的结果。两条路径预热后各自独占至少一秒，交替重复，每条路径约两秒更新一次。蓝色标出当前计时路径。每次以实际完成整页绘制的帧数除以采样经过的秒数。预览只取最新图像，最多每秒更新 30 次，绘制循环不等待显示刷新。

计时复用排版快照和字形资源，绕过整页纹理缓存。HB + Core Graphics 每帧生成新图像，HB + Metal 每帧等待 GPU 完成并交付可读取的图像。满足行对齐和内存预算时，图像直接引用共享缓冲区，读回时间为零。其他情况仍计入复制耗时。结果反映同页重复绘制吞吐量，不含首次排版和页面切换。切换样书、相位或预览路径会重新预热。切换至差异图、暂停或应用失去前台时停止循环。轻触隐藏面板可继续绘制。

## 真机性能与精度回归

准备好上述两本样书和 `Bench.otf` 后，运行以下命令。测试使用签名的 Release 包，不导出 PNG，也不会启动连续预览。

```sh
EBOOK_REAL_PROFILE_DIR="/path/to/books" bash Tools/FixedPageQA/review.sh "<iPad UDID>" --profile
```

- `Single` 比较英文原书第 2 页和中文原书第 1 页。每种绘制器各测首帧和三次重绘，计时不含排版、快照构建与像素比较。
- `Matched` 使用统一字体、字号和版心，分别测量 Core Graphics、Metal 精确位置和 Metal 默认的双轴四分之一像素量化。
- `Book42` 覆盖真实翻页和连续滚动。翻页可能直接命中整页缓存或采用预取结果，滚动可复用已有像素。这两类延迟和单页重绘分开统计。
- `Stream decode` 单独计时顺序解码。每种格式依次读取 120 帧，包含像素合成和 RGBA 输出。
- `Live draw` 在固定的页面内更新动画，重复的红蓝画面可以复用纹理。`Fresh` 逐帧创建新的绘制方案，核对实际 GPU 提交次数和中心像素颜色，单独记录无法复用纹理时的绘制耗时与输出间隔。每种格式均包含回到首帧的第 120 次切换。
- `Pacing live` 和 `Pacing fresh` 记录同一帧在播放游标中的调度、准备、等待、恢复和返回主线程耗时。`late` 表示恢复时刻相对目标时间的偏差，已经包含在对应的处理或等待阶段中。不要把它和其他阶段相加。`decode` 含游标管理与像素处理，独立解码以 `Stream decode` 为准。
- `mean` 是每个 RGBA 通道的平均绝对误差（0–255），`outliers` 是至少一个通道误差超过 32 的像素占比。每次比较要求前者小于 3，后者小于 5.5%。

### 13 英寸 iPad Pro（M5）实测

以 `5b42bee3` 为基线，两版均应用 QA 链接修复。两者使用同一套样书与 Release 配置，单独构建，按串行、并行、并行、串行、串行、并行的顺序在同一设备上运行。页面为 1032 × 1376 pt，输出为 2064 × 2752 像素。下表是并行版的绘制耗时中位数，单位为毫秒。每种绘制器每页有 3 次首帧和 9 次重绘，滚动各有 36 次采样。

| 原书样本 | Core Graphics 首帧 | Metal 首帧 | Core Graphics 重绘 | Metal 重绘 | Core Graphics 滚动 | Metal 滚动 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Effortless English | 201.84 | 7.92 | 201.65 | 2.10 | 153.56 | 9.12 |
| 财务自由之路 | 47.03 | 11.09 | 46.33 | 1.91 | 54.60 | 4.10 |

英文第 1 页含图文，单独观察 `Book42 English first`。最多四路并行准备矢量管线后，准备耗时（`warm`）中位数由 16.41 降至 6.38 毫秒，首帧由 32.31 降至 22.18 毫秒。首帧指本轮新渲染器首次绘制，系统可能复用驱动缓存。探索阶段曾测到 493.62 毫秒的首次图文绘制，未清空设备缓存复现该状态，不能据此估计全冷启动收益。

每轮比较 62 组图像，六轮逐场景的两项误差指标一致。相对 Core Graphics，最大平均通道误差为 0.5984，最高超差像素占比为 0.0386%（向上取整）。统一版心的英文和中文各排 29 行，Metal 精确位置的平均误差分别为 0.0499 和 0.0693，默认 4 × 4 量化为 0.3324 和 0.2850。计时包含图像交付，不含屏幕呈现。

### Quartz 字形批次与轮廓对照

准备上述三份本地资源并导出 `EBOOK_REAL_PROFILE_DIR`。在仓库根目录运行以下命令。

```sh
swift test --package-path Libraries/EBook -c release --filter 'testMatchedProseProfile|testQuartzPositionedGlyphsWithTransparentCrop'
bash Tools/FixedPageQA/review.sh "<iPad UDID>" --prose
```

`--prose` 只运行同页对照与透明裁切，结束后不启动查看器。每种文字只生成一次快照。日志中 `system` 是保留的轮廓对照，`quartz` 是按字形串批量绘制的系统后端。两者各自记录创建上下文和初始变换 `setup`、发布图像 `publish`、端到端 `ms`。轮廓对照另记路径转换与添加 `paths`、光栅填充 `fill`。批量绘制另记匹配字面及准备位置 `prepare`、绘制与状态恢复 `show`，以及批次、字形和剩余填充路径数量。上述分项不覆盖纸色、裁剪等其他命令。各耗时使用毫秒。

分别记录第 0 次和后续中位数，轮廓重绘 3 次、批量重绘 7 次、每种 Metal 相位重绘 3 次。首次调用时字体和驱动缓存可能已热。像素比较使用相同的预乘 RGBA 缓冲，报告通道绝对误差均值和最大通道误差大于 32 的像素比例。另对透明底带下划线的裁切页检查 1× 与 2× 的 Alpha 总量。测试不包含章节解析、排版、快照构建、屏幕呈现或 PNG 导出。

以下为拆分 GraphicsCoreHBCG 后的一轮 Release 实测。2064 × 2752 像素，英文 2317 个字形、中文 1180 个字形，均为 29 批，无正文轮廓回退。除首次外均为同页重绘中位数，各分项独立取中位数。

| 平台与样本 | 原路径总计 | 还原路径 | fillPath | 批量首次 | 批量重绘 | 准备字形 | showGlyphs | Metal 4 × 4 重绘 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Mac 英文 | 75.04 | 0.75 | 72.92 | 8.71 | 2.09 | 0.037 | 0.78 | 1.79 |
| Mac 中文 | 111.31 | 1.05 | 108.98 | 14.33 | 2.20 | 0.021 | 0.96 | 1.00 |
| iPad Pro M5 英文 | 55.70 | 0.56 | 53.90 | 7.00 | 5.78 | 0.025 | 4.69 | 1.68 |
| iPad Pro M5 中文 | 92.69 | 0.79 | 90.65 | 8.39 | 7.31 | 0.021 | 6.23 | 1.62 |

两端批量绘制与轮廓整页对照的英文、中文平均通道绝对误差分别为 0.2195 和 0.1930（满量程 255），最大通道差超过 32 的像素分别占 0.0671% 和 0.0332%。两端均通过与 Metal 两种相位的对照。该结果不代表含图片、遮罩、可变字体或跨章内容的实际翻页帧率。

在 `--profile` 模式下，单图屏幕测试按 APNG、GIF、动态 WebP 分三次启动，
每个后端使用独立的前台窗口。每次检查红色首帧和 120 次颜色变化。
这组测试与下方完整阅读器的六图同时播放分开统计。

## 完整阅读器多图动画

请先安装 Git LFS 并运行 `git lfs pull`，确保三套思源 TTC 已完整下载。

在 Mac 上准备好本地签名配置、同级 kernstride 和已有的 iPad 依赖缓存
`.build/SourcePackages/iPad`。iPad 保持解锁、全屏横向，关闭“减弱动态效果”。
在仓库根目录运行以下命令。

```sh
bash Tools/FixedPageQA/motion.sh "<iPad UDID>"
```

脚本从 Git HEAD 导出隔离副本，在副本中替换启动入口、移除云服务和扩展签名，
以独立的 com.synomancer.ebook.motion.qa 安装。它会从本地测试数据生成两章 EPUB，
通过 ReaderLibrary 导入，打开 EBookSession 和实际阅读视图。每章放置两组
GIF、动态 WebP 和 APNG，每张 120 帧，帧间隔 70 ms。分别以 Metal 和
Core Graphics 启动滚动及分页模式。日志保留在 `.build/motion.*/` 下。

检查脚本验证各阶段的绘制路径、六张图的颜色变化、滚动距离、章节切换和内存采样。
翻页阶段还会检查每次实时纸边过渡、色带可见性和首次更新耗时。firstUpdateMS
从新页面启动绘制任务开始，计至首批 Metal 动画块发布或 Core Graphics 视图
收到首次刷新通知。它不含前面的章节加载，也不等同于面板刷新耗时。两章复用同一组
图片。测试副本在每次动画发布时读取六个游标的累计帧序号，检查循环、重复、
倒退、跳帧和相位分离。discontinuities 必须为零，屏幕颜色连续不变的间隔
必须短于两个帧周期（140 ms）。
peak 是进程 phys_footprint 采样峰值，单位为字节。样书像素比较和独立解码耗时
使用上面的 `review.sh` 加 `--profile` 另测。

在支持线性纹理的 Apple GPU 上，`MOTION storage` 分别统计底图和动画块
发布数及其中共享 Metal 缓冲区的数量。分页模式要求初始页和所有翻页的底图全部
共享。滚动底图与动画块也必须全部共享。

居中六图样书还检查每张 Metal 底图的 `MOTION poster`。width 和 height 是保留的
纹理尺寸，margin 是每侧省去的像素列数。只有逐行确认两侧各自颜色不变，
且动画区域和保护像素都在中央时，才会裁去这些列。边缘以保留的首尾列展开。
普通书籍不满足条件时继续使用完整纹理。裁剪需要一次 GPU 区域拷贝，
不计入下方按动画刷新统计的复制量。

在 iOS 上，静态侧边通过同一张 CGImage 的 contentsRect 展示 Metal 共享底图，
只包装已完成的 BGRA 缓冲区，不调用系统图片解码器。动画区域使用 CAMetalLayer，
窗口的 render(in:) 无法读取其内容。真机测试副本在 GPU
完成底图和动画块合成后，将每个 drawable 中间一列复制到共享缓冲区。只在
addPresentedHandler 确认呈现后，按图层的显示坐标统计颜色变化。
MOTION drawables 记录呈现次数，多张可见页面可在同一帧分别提交。该探针只在
测试副本注入。Core Graphics 继续从窗口显示层抽样。两种探针开销不同，不能由
回调次数推算面板丢帧率。
`testAnimatedSimultaneousPlayback` 还会检查共享地址、行跨度和合成后的像素。
这些计数只覆盖阅读器交给系统显示的图像，无法统计系统合成器内部拷贝。

`MOTION copies` 用于核对居中六图样书的 GPU 复制范围。refreshes 统计底图
不变且有动画块的提交，pixels 为这些提交实际编码的底图与动画块像素之和，
full 为同一批提交按裁剪前整页可见区域加动画块计算的像素数。两者均不含初次绘制、
换底图和探针读回。initial 统计各绘制视图的首次提交，无法据此
推算系统分配的 drawable 数量。该样书要求至少 180 次局部更新、复制面积低于
整页方案的一半，且分页初始提交不超过一次，滚动不超过两次。大面积动画仍可走整页合成。

翻页期间的 `MOTION timing` 以毫秒计。bridges 是沿用已准备动画帧的次数，
随翻页相位变化。firstUpdateMS 包括交接时仍在旧底图上按时发布的帧。
posterMS 从任务启动计至目标页底图可用，包含等待交接的时间。deadlineMax
是发布相对原定时刻的最大偏差，presentMax 是动画块发布至对应 drawable
呈现的最长间隔。decodeMax 和 drawMax 为一批动画更新中游标推进与图块准备
的各自峰值。各项最大值可能来自不同帧，不能相加。单格式解码另用 `--profile`。

## 真实 EPUB 正文翻页

设置 `EBOOK_REAL_PROFILE_DIR` 后，`motion.sh` 还会把本地样书复制到隔离的
测试包。在真机上通过阅读器导入原书，定位到《Effortless English》的
`text/part0002.html` 和《财务自由之路系列（全六册）》的
`OEBPS/Text/part0011.xhtml`。请沿用上文的 English.epub 和 Chinese.epub
版本，测试入口按这两本书的 spine 索引 3 和 12 定位。不要提交或分发带样书的测试包。

每本书分别用 Metal 和 Core Graphics 前翻 12 页、原路回翻 12 页。脚本比对
两条页码轨迹，并逐页检查排版行中是否出现 0 号字形。每次翻页后至少等待
800 ms。日志中的 `ms` 是箭头指令发出到显示回调首次观测到页码变化的时间，
`gap` 是相邻回调的最长间隔，单位均为毫秒。两者都不代表卷页动画结束时间。
`outputMS` 的终点在 Metal 下为 drawable 呈现，在 Core Graphics 下为目标页
UIView 完成绘制。这两个终点不同。峰值 `peak` 是翻页前和显示回调采到的
进程物理内存字节数，主线程阻塞期间可能漏掉短暂峰值。


分页模式下的 `BOOK cache` 记录静态 Metal 页面命中次数、提升为当前任务的
预取次数、预取完成次数和缓存字节数。比较每条命令前后的计数增量，判断是否命中。
默认每页停留至少 800 ms。用以下命令另跑快速翻页。将样书目录指向上述三个文件所在目录。

```sh
EBOOK_RAPID=1 EBOOK_REAL_PROFILE_DIR="<样书目录>" bash Tools/FixedPageQA/motion.sh "<iPad UDID>"
```

快速模式把原书翻页的最短等待缩短到 150 ms。若目标页尚未输出，探针继续等待该页，
最长等到指令发出后 6 秒，避免把上一次输出算到下一页。六图动画测试在两章之间
交替翻页 20 次，每次调用后等待 150 ms，逐次检查目标章节、首次更新和六个帧游标。
滚动测试仍用默认模式执行。

英文快速翻页还会检查从三页短章离开的两次纹理命中。前翻 4/2 → 5/0、回翻
4/0 → 3/3 时，要求 `BOOK cache hits` 各增加一次。可单独检查一次运行的日志。

```sh
python3 Tools/FixedPageQA/check_motion.py "<English-metal.log>" English metal
```

快速模式还会为两种后端各启动一次独立的连续输入测试。有原书时分别测试中英文，
无论是否提供原书都测试六图动画。探针在主队列预先安排 8 组指令，相隔 210 ms，
每组连续调用 3 次翻页入口，不等上一页显示。原书先前翻 12 次再回翻 12 次，
将每次页码提交与上面的逐页日志比对。六图交替前翻、回翻，一共 24 次提交，
每组三次输入合并显示为一次换页，最后再观察 150 ms 的动画更新。

`BURST step` 的 `dispatch`、`commit`、`shown` 均为从该组计划时间起算的毫秒数。
`shown=-1` 表示没有采到该次提交的单独输出。Metal 记录 drawable 呈现，
Core Graphics 记录视图绘制。用 presentation UUID 区分重复访问同一页。
`backlog` 是翻页入口返回时已调用但尚未提交的最大指令数，不含仍在主队列等待的调用。
可用同一后端、同一本书的逐页日志核验连续输入路径。

```sh
python3 Tools/FixedPageQA/check_motion.py "<burst-English-metal.log>" English metal "<English-metal.log>"
```

## EPUB 阅读器的 Metal 页面、公式与拖选

2026-12-28 在 13 英寸 iPad Pro 横屏上测试《Physically Based Rendering》第四版第一章。以下命令使用当前提交，需先将修改提交到本地。完整阅读器的 motion.sh 只测 Metal。上方独立预览工具仍可对照两个绘制库。

```sh
EBOOK_PBRT4_FIXTURE="/path/to/book.epub" bash Tools/FixedPageQA/motion.sh "<iPad UDID>"
```

隔离的 Release 应用使用临时书库和生产版 EBookSession、SwiftUI 阅读界面，跳过书架。测试按公式文本定位，以单栏 1376 × 1032 点显示。脚本调用与点击相同的页面命中函数，再按 CADisplayLink 节奏向拖选处理器发送位置，结束选择并取消。它没有模拟蓝牙鼠标硬件或测试系统输入分发。四张窗口截图保存在脚本输出的 screens 目录。自动检查要求旧的 Core Graphics 偏好不能改变绘制方式，光标和选区必须生效，静态页面的 Metal 提交数和原生重绘数必须保持不变。

原书 chapter001.xhtml 对球面方程的四个 2 使用 sup，代入射线后的公式还使用 sub 标出坐标分量。初始、点击、选中和取消四张截图中均能辨认上下标，未发现需要修改的基线或字号。按原书标记核验，未取得 Apple Books 同一公式截图。

| 单次同页对照 | 修改前 | 修改后 |
| --- | ---: | ---: |
| 点击后 Metal 页面 | 退出 | 保留 |
| 初始到选中时原生页面累计绘制次数 | 1 → 3 | 0 → 0 |
| 点击后相对初始截图变化的 RGB 像素数 | 4,827,673 | 218 |
| 拖选位置更新次数 / 采样次数 | 97 / 98 | 98 / 98 |
| 主线程采样间隔中位数 / P95 / 最大值（ms） | 8.33 / 8.40 / 17.77 | 8.33 / 8.40 / 8.46 |

逐次比较同一次运行内的 2752 × 2064 截图。修复后四个阶段均仅提交一次 Metal 底图。点击和取消后的差异都在光标范围内（x 1246–1250，y 1107–1150）。选中时差异限于选区、手柄和菜单所在区域（x 64–1550，y 1090–1444）。像素数含背景，不代表字形误差。采样间隔反映主线程回调，不能据此断言每个选区更新都实际显示了一帧。

macOS ReaderLibraryTests 的 `--epub-backends`、`--epub-highlights` 和 `--epub-css-values` 通过。无 Metal 分支由注入的设备检测结果模拟，已检查错误消息、未就绪状态和空布局。未在无 Metal 硬件上运行。
