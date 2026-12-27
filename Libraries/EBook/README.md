# EBook

Swift 6 本地包，支持 macOS 14 和 iOS 17 及以上版本，需保留相邻的 [SwiftMath](../SwiftMath/Package.swift)、[CSS](../CSS/Package.swift)、[GraphicsCore](../GraphicsCore/Package.swift)、[SVG](../SVG/Package.swift) 和 [MVG](../MVG/Package.swift) 包。EBookStyles 和 EBookLayout 共用公式模型、CSS 数值和颜色解析器。章节样式复用 CSS 的声明、选择器、媒体、层叠排序、背景与边框简写、渐变色标分配、字体和文字装饰解析，无第三方包依赖。[共享核心设计](DESIGN.md) 规定目标接口与独立验收要求。

当前提供五个 SwiftPM 产品。

- `EBook` 提供出版物、资源、导航和定位值类型，以及 `PublicationSource` 协议。内部的 EPUBCore 按需读取 OCF 资源，KindleCore 读取 PalmDB 记录、选择 MOBI6 或 KF8 版本并解码正文和索引。KindleKF8 与 KindleMOBI 重建章节，三种格式共用 EBookStyles 的 CSS、原文定位、章节解析和缓存。
- `EBookSystemRenderer` 提供同步 Core Graphics 绘制，负责正文、固定页、表格和标注的合成。
- `EBookRenderer` 接受注入的绘制操作，协调显示单元、取消和后端回退，无需链接 Metal。
- `EBookMVGRenderer` 提供固定页文字与图形、缩放面板、带 Ruby、装饰块、浮图、跨栏图文或表格的横排正文、含行内图片、公式、注音、纵中横、横排块和表格的竖排单页、横排、竖排及横竖混排正文的跨章双页和连续滚动视口（横排和竖排的跨章双页及连续滚动均支持普通表格与独立滚动表格）的 Metal 绘制入口，与系统后端消费同一份快照。EPUB 阅读器默认优先使用 Metal。
- `BookCompression` 提供共享的 zlib 和原始 DEFLATE 解压。整段解压要求输入完全消耗，前缀解压返回实际消耗的字节数，供 PDF 内联图像等使用。

应用通过 `@_spi(Reader)` 接入格式解析和章节加载。该过渡接口不属于冻结的公开 API。文件授权、书库错误提示和封面缩略图策略由宿主处理。Reader 负责打开分发、视图呈现和交互。内部模块 [EBookLayout](Sources/EBookLayout/EBookLayout.swift) 提供排版、原文与页面几何映射，以及系统绘制所需的排版片段。当前包尚未提供完整的文档打开入口。

## 正文排版后端

### 独立 HB 产品

只需要 HarfBuzz 排版时，在 SwiftPM 中依赖 `.product(name: "EBookLayoutHB", package: "EBook")`，导入 `EBookLayoutHB`。该产品只提供 `.harfBuzz`，默认外观和未指定后端的旧配置都使用 HB。它提供章节排版和页面几何，不包含阅读器、系统绘制器或 Metal 绘制器。

`Sources/EBookLayoutHB` 是指向 `EBookLayout` 的相对符号链接。两个目标共用源文件，独立目标用 `EBOOK_HB_ONLY` 在编译时排除原生字体、排字器、字形提取器和 AppKit 词典接口。数学表达式模型来自 `SwiftMathCore`，不引入 `SwiftMath` 的原生字体加载器。两个模块的排版类型分别编译，宿主应按需选择一个产品。

需要系统绘制或 PDF 导出时，依赖 `EBookSystemRendererHB`，用 `try SystemPageRenderer().pdfData(for: layout)` 导出章节，或传入从零开始的半开页码范围 `pages:`。导出直接重放排版页面，保留可提取的文字层，不需要 PDFKit。Metal 绘制使用 `EBookMVGRendererHB`。同时使用两种绘制器时可选动态库 `EBookRenderingHB`。独立产品共用 `EBookHB` 页面模型和 `EBookLayoutHB` 类型，MVGHB 在编译时排除 Core Text 适配器。各 HB 目标用相对符号链接共享实现。

在本包目录执行以下命令可以单独构建动态库，并在 macOS 检查动态库和验证程序的链接依赖与未定义符号。

```sh
swift build --product EBookLayoutHB
Tests/verify-hb-layout.sh release
Tests/verify-hb-renderers.sh release
```

绘制验证需要 Metal 设备和 Poppler 的 `pdftotext`，逐页比较系统绘制与 Metal 默认字形位置量化模式，检查 PDF 页数和页面尺寸，并验证中文、阿拉伯语整词和曲线路径文字的提取。HB 轮廓图集在两个轴上都按 1/4 设备像素取整，单轴误差最多为 1/8 像素。传入 `quantizeHB: false` 可保留精确位置。

横排阿拉伯语的 PDF 可见轮廓仍由 HB 绘制。隐藏文字层将连字和组合附标还原为源字符，按字形簇的光标边界和排版宽度定位。混排边界若以零宽附标开始，且系统字体能提供零宽的 U+200F，导出时会添加该方向标记，防止阅读器把附标归到前面的拉丁文字。验证带附标的词序时使用 `pdftotext` 默认模式，`-raw` 会按 PDF 内容流顺序拆分双向文字。

脚本默认运行多语言正文、Ruby、公式和固定版式 SVG 用例。设置 `EBOOK_REAL_PROFILE_DIR` 可追加该目录中 `English.epub` 和 `Chinese.epub` 的指定样章。设置 `EBOOK_WHERE_MONEY_IS_FIXTURE` 可追加解包样书的索引章节。未配置样书时只运行内置用例。

### 双后端产品

使用原有 `EBook` 产品时，通过 `LayoutAppearance(textBackend: .harfBuzz)` 或 `configuration.textBackend = .harfBuzz` 选择 GraphicsCoreHB。库的默认值为 `.coreText`，EPUB 阅读器加载偏好时单独应用下述默认值。切换后用新配置重建布局，按章节逻辑位置或 CFI 恢复阅读位置。排版后端与系统、MVG 绘制后端可独立选择。

选择 HB 后，流式正文、固定页文本框、表格、横竖混排块、浮动图注、跨栏插图、Ruby 和纵中横共用 HB 排版和命中几何。浮动区域由 HB 路径排版避让。HBSystemFonts 直接扫描可读的系统及用户字体目录，缓存 OpenType 字体和 TTC/OTC 集合成员，按语言与完整字素选择缺字回退字体。EPUB 内嵌字体只在当前排版中使用。HB 路径自行解析字体与段落样式，不调用 Core Text 匹配字体或排版。沙盒不可读的字体无法参与匹配。复杂页面可能使用系统绘制器，绘制器沿用已排好的字形。可通过 `layout.textBackend` 或 `line.textBackend` 查询实际后端。

固定页 SVG 的两种后端共用路径采样、逐字坐标与旋转、字长调整、形状内换行和选区变换。HB 用原文 UTF-16 范围塑形，按字形簇绘制。显式绝对坐标落在连字内部时，布局器会在对应字素边界重新塑形。

向 PDF 上下文绘制时，系统绘制器保留 HB 的可见轮廓，并将同一字面的字形编号和位置写入不可见的可搜索文字层。位图绘制跳过该步骤。若字体把康熙部首和对应汉字映射到同一字形，文字层优先使用统一汉字。对 SVG `textPath method="stretch"`，可见字形仍沿曲线弯曲。PDF 文字层按弯曲后的字形簇中心定位，并按文本块的切线方向选择横向或纵向阅读轴，便于整词搜索。每个可搜索字形簇与它的可见轮廓标记在同一 PDF 内容段内。

Synomancer 重新打开 PDF 后，按页、按行匹配选区与弯曲字形轮廓。选词和拖选用蓝色标记，搜索命中用金色标记。正向或反向拖动时，轮廓随选区更新，跨行、跨页仍保留一个可复制的原生选区。含有普通文字的页面会为没有轮廓的行保留矩形高亮。未标记的旧文件沿用 PDFKit 高亮，第三方阅读器自行决定高亮样式。

对于允许复制且未加密的 PDF，阅读器在逐页索引之外补查涉及曲线文字页的跨页短语。连续的中日韩文字在页界直接拼接，其他文字按空白分隔。空白页会中断匹配。跨页结果列在命中起始页。

## EPUB 阅读窗口

在阅读外观的“文字排版引擎”中选择 HarfBuzz 或 Core Text，在“页面绘制引擎”中选择 Metal 或 Core Graphics。两项偏好按书保存。新 EPUB 和缺少绘制偏好的旧记录使用 HarfBuzz + Metal，保留原字号、主题等设置。旧版把 Core Text 作为缺省值省略，因此无法区分过去手动选过 Core Text 的记录。新版明确选择的 Core Text 会随绘制偏好一起保留。

仅切换绘制引擎时沿用当前分页、选区和阅读位置。Metal 设备不可用、预算不足或页面不受支持时，系统用同一份布局绘制。HarfBuzz 页面不会因此重新用 Core Text 排版。旧的 `EBookMetalEnabled` 开关只影响未采用 EPUB 绘制偏好的阅读入口。
调试日志按 `EBookRenderer` 类别记录发布代次和回退原因。观察选区或高亮时应确认实际绘制路径。
窗口先显示原生内容，完成整页、整组或整区合成后才采用读回图像。拖动、缩放和阅读光标显示期间可保留原生内容。
目前不建议用该入口评估直接纹理呈现的帧率。

## 验证

样书测试对 Core Text 和 HB 分别执行相同断言。运行前可设置 `EBOOK_EFFORTLESS_ENGLISH_FIXTURE` 指向原版 EPUB 文件，`EBOOK_WHERE_MONEY_IS_FIXTURE` 指向包含 `e9781982185169/xhtml/index.xhtml` 的解包目录。未提供样书时，`testHBSearchablePDF` 仍会检查中英文提取、搜索位置和可见字形。

在本目录运行包测试，模拟器名称可按本机配置替换。

```sh
swift test
xcodebuild -scheme EBook-Package -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5),OS=latest' test
```

`testRenderWindowLifetime` 在同一批快照上记录初帧、往返翻页和反向滚动耗时，检查预取取消、关闭重开、列表复用与回收。
`testDeviceWarningCancellationAndReopen` 在 iOS 上验证低预算回退，并注入内存警告，连续 16 次取消旧请求和重开同一本书。
`testCalloutSnapshotOriginalBook` 使用环境变量 `EBOOK_EFFORTLESS_ENGLISH_FIXTURE` 指定本地原版 EPUB，仅读取书稿。
`testFixedPanelZoomRestore` 验证面板缩放还原后的锚点和链接。

固定页对照使用 `Tests/EBookTests/Fixtures` 中两本自制 EPUB。`LayoutTests/testFixedPageSharedSnapshots`
对照现有系统输出、共享快照的系统与 Metal 输出，以及链接与归一化位置命中。
`testFixedPageBudgetFallbackRepaintsWholeSnapshot` 使用实际的 MVG 预算不足验证整页回退。
`LayoutTests/testHorizontalTextPageSnapshots` 使用 `horizontal-text.epub` 核对正文像素、选区、
页首与选区 CFI、朗读高亮变化及整页回退。
`LayoutTests/testCrossChapterSpreadSnapshots` 使用 `cross-chapter-spread.epub` 核对两页的像素、命中、
跨章选区、CFI 和朗读高亮。`testCrossChapterSpreadFallsBackAsAWhole` 验证整组回退。
`LayoutTests/testContinuousTextViewportSnapshots` 核对同一组页面快照在连续滚动时的裁切、定位、
跨页选区、CFI 和朗读高亮。`testContinuousTextViewportFallsBackAsAWhole` 验证整个可见区域回退。
`LayoutTests/testInlineArtworkSharedPageSnapshots` 用 `inline-artwork.epub` 核对行内对象的像素、命中及原文映射。
`testInlineArtworkWholePageFallback` 验证图片和公式的错误均回退至完整系统页面。
`LayoutTests/testHorizontalTablePageSnapshots` 用 `horizontal-tables.epub` 核对跨页表格、选区、CFI、朗读高亮和像素。
`testHorizontalTableWholePageFallback` 验证表格片段失败时用系统重绘整页。

在 Synomancer 仓库根目录运行新版契约校验和阅读器集成测试。

```sh
python3 Tests/verify-shared-contracts.py
bash Tests/run-reader-library-tests.sh --ebook-containers
bash Tests/run-reader-library-tests.sh --epub-backends
bash Tests/run-reader-library-tests.sh --epub-render
bash Tests/run-reader-library-tests.sh --epub-chapters
bash Tests/run-reader-library-tests.sh --epub-links
bash Tests/run-reader-library-tests.sh --epub-narration
```
