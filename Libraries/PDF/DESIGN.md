# PDF · 固定版面与交互

**首版接口**　[九包接口契约](../GraphicsContracts.md) · Swift 6 · macOS 14 / iOS 17

**屏幕呈现**　[EPUB 与 PDF 共享 Metal 呈现](../MVG/DESIGN.md#shared-metal-presentation) 记录统一的三缓冲直接合成、页面请求、缓存预算、失效规则和双端 Release 实书验证。

当前设计目标是与系统 PDFKit 的 Swift 公开接口保持源码兼容。宿主已采用 PDFViewer、PDFRenderer 和 PDFCore。旧版模块拆分、绘制路径和阶段编号供查阅历史设计，当前优先级以接口核查为准。

[Swift 公开接口兼容](#swift-公开接口兼容) · [从文档修订到显示帧](#从文档修订到显示帧) · [独立 PDF 引擎与 MVG 绘制](#独立-pdf-引擎与-mvg-绘制) · [分阶段验收](#分阶段验收) · [冻结接口](#冻结接口) · [迁移验收](#迁移验收) · [实施进展](#实施进展)

## Swift 公开接口兼容

**验收目标**　让使用 Apple PDFKit 公开 Swift 接口的调用方切换到本项目模块后继续编译。允许调整模块导入及显式模块限定名，保留调用方的类型、参数标签、重载选择、返回值和可选性。按平台和可用版本核对协议遵循、继承与可重写点、代理、通知、错误和并发隔离。系统 PDFKit 保留为接口参照和交叉读写对照。

**引用类型例外**　`PDFDocument.documentRef` 和 `PDFPage.pageRef` 分别返回可选的 `PDFDocumentRef` 和 `PDFPageRef`。显式使用 CGPDF 类型的代码需要迁移。文档的 `page(at:)` 从 0 开始，底层引用的 `page(at:)` 和 `pageNumber` 从 1 开始。编辑后，已持有的引用仍指向原修订。通过 `PDFObjectRef` 的键和下标读取目录、页面字典、数组和标量。

普通文档从 PDFObjectStore 读取页树、继承页框与旋转、页码标签、元数据、书签和命名目的地。页面内容数组通过对象索引按原序拼接，允许指令跨流拆分。先处理加密过滤器，再按声明顺序处理 Flate、LZW、ASCIIHex、ASCII85、RunLength 和预测器。标准密码认证、权限、普通 AcroForm 字段继承及选项、批注元数据、链接与常用阅读批注从同一修订读取。未打开渲染资源时无需创建系统文档。签名、循环字段和无效父节点不能授予编辑权限。公开打印掩码遵循 PDFKit，实际高分辨率输出仍核对原修订和权限位。

带有自研页面引用的解释器及 PDFRenderer 的页面和批注层从同一修订解析资源。页面沿父节点继承资源。Form 和 Type 3 字形使用本地资源字典，省略时沿用调用处资源，离开后恢复外层。平铺图案使用自身字典，软蒙版的透明组按 Form 处理。嵌入字体、字宽、CID 到字形映射、编码和 ToUnicode 的继承流、批注正常和按下外观的状态流共用对象索引。CMap 最多八层、解码后合计 4 MiB，拒绝循环。旧文件仅允许无加密、无过滤器的原始 FontFile2 使用 Length1 补足缺失的 Length，并校验流尾。

计算表单以对象号和代次核对字段、子控件、计算顺序与页面位置。公式可来自字符串或解码后不超过 4096 字节的流。目录与编辑入口共用 PDFCore 的字段检查、公式和依赖校验器。只允许已验证的字段事务，保存重开后重新核对计划和字段值。计算校验失败时保持只读。

[解释器资源](Sources/PDFCore/Resource.swift) 在页面入口选择来源。以 PDFPageRef 创建 PageProgram 或从具备原生引用的 PDFReadingSnapshot 读取文本时，页面、字典、数组、流和可选内容均来自 PDFObjectStore。直接对象用所属修订、所在间接对象和字节范围区分。读取标记结构时，按页面、Form 流引用和 MCID 匹配，保留角色映射、段落和替代文本。无效的结构树整体弃用。页面编译过程中不混用两套资源来源。

字体编码差异、横竖字宽、索引色表和软蒙版沿用同一套资源访问。图像先解密并按顺序移除传输过滤器，末端 DCT、JPX、CCITTFaxDecode 和 JBIG2Decode 交给 GraphicsCore 解码。符合条件的 Flate 图像逐行采样，嵌套图像直接使用已解析的流。缺失 AP 时，批注生成器从同一修订读取笔迹、边框、颜色、文本和控件继承属性。

位图 XObject 和图像蒙版使用 [PDFBilevel](Sources/PDFCore/Bilevel.swift) 校验参数、解析 JBIG2Globals 并将数据交给 GraphicsCore。返回值逐行按字节对齐，最高位在前，之后按 PDF 的 Decode 数组处理。CCITT 支持一维、混合和二维编码。仅在 K 非负且 EndOfLine 为真时使用 DamagedRowsBeforeError 指定的坏行预算。JBIG2 支持 MMR 和算术通用区域、Huffman 与算术符号字典、共享符号、细化和半色调。未知长度只用于类型 38 的即时通用区域。位图上限 64 Mi 像素，共享段上限 16 MiB。

PDFRenderer 从 PDFDocumentRef 读取页面和资源。跨线程的屏幕修订复制已认证索引，每个渲染器独立维护解压缓存和读取预算。打印、涂黑、页面插入、链接和大纲编辑、文字和图像修改、批注和评论链、表单动作检查都通过 PDFObjectStore 访问同一修订。计算表单只允许已核准的动作，其他动作检查 Next 链的深度、总量和类型。独立附件认证预览仍使用受限副本。

OCR、内容写入和批注读取使用 PDFObjectStore 的同一修订。PDFRendering SPI 通过 PDFPageRef 的 contentData()、resources(named:) 和 imageBounds() 访问页面内容、资源和未旋转用户空间中的图像范围。PDFObjectRef 的身份包含所属存储，不能跨修订复用。内容提取遵守复制权限。打开或认证失败时不调用系统解析器重试。已移除 renderingDocument 和 renderingPage，显式使用 CGPDF 句柄的调用方需迁移。

PDFCore 原生模型和计算的浮点标量使用 Double。PDFKit 签名兼容和系统绘制适配边界保留必要的 CGFloat 转换。写入选项仍接受系统权限值。正文、图片、涂黑和受保护打印均由 PDFObjectStore.Writer 写入新文档。正文由 PDFShapedText 调用 GraphicsCoreHB 排版，以字形簇为单位嵌入轮廓和 Unicode 映射。图片使用无损采样和独立软蒙版。编辑时只合入新增资源与内容。涂黑只接收裁切、清理后的绘制指令，不导入原文件对象，直接生成细线、插值和渐变蒙版。受保护打印按权限栅格化后逐页写入文件，普通打印保留矢量对象。打印面板和平台视图接收最终的图像或绘制指令。独立回归同时检查 PDFCore、PDFCatalogCore、PDFLabelCore 的目标文件和宿主源码。系统 PDF 解析仅用于 Tests/PDFKitAdapters 等对照测试。

PDFCore 的解释器和写入端用 GraphicsCore.PathBuffer2D 记录子路径。描边和虚线展开由 StrokeStyle 处理。PathBoolean 按扫描带处理非零绕数和奇偶规则，裁切时将曲线离散为折线，按写入精度合并交点。涂黑先求保留区域，再输出清理后的几何和样本。几何运算失败时停止输出。位图涂黑按全页像素网格向外取整，相邻分块共用同一遮挡范围，导出时忽略 RGBX 的填充字节。受保护打印的渐变颜色和灰度遮罩直接在目标像素网格采样。

RasterProfile 在 GraphicsCore 内通过 Little CMS 按渲染意图转换 ICC 数据。设备 CMYK 在 macOS 使用可读取的 Generic CMYK 配置，配置不可用时使用减色模型近似。CalGray 和 CalRGB 使用伽马、黑白点和矩阵转换到 sRGB。

页面字典、解释器状态、字体和图片变换、移动与涂黑裁切均以 GraphicsCore 的 Point2D、Size2D、Rect2D、Affine2D 计算。PDFPageRef.bounds2D(_:) 返回未旋转用户空间的页面框。PageGeometry.bounds2D 是裁切框与媒体框的交集，pageTransform 将其映射到旋转后的左上角坐标，pageSize 为旋转后的尺寸。兼容调用方可继续读取 getBoxRect、userBounds、userToPage 和 size。PageGlyph.transform 现为 Affine2D。

PDFPageRaster 将全页像素尺寸和分块左上角合并为一个 pageToPixels 变换。受保护打印先检查当前修订的权限和分辨率，使用 print 模式合成可打印批注。位图涂黑先展平可见批注，再以 omitted 模式取样。两者直接使用 PDFRenderer 返回的 sRGB RasterPixels。PDFPrintPages.raster 不再接收绘图闭包，PDFRedactedCopy 的 renderBody 接收 PDFPageRef 和 PDFPageRaster。驱动缺失或返回尺寸错误时停止导出。宿主调用 PDFMetalDocument.installPageDrawing() 注册驱动。

普通打印用 PDFReplayTarget 回放路径、描边、渐变和图像。PDFPrintPages.pageSizes 和纸面变换采用 GraphicsCore 几何。宿主从原生打印副本调用 PDFDocument.printOperation。PrintAdapter 和 PlatformOutput 将 AppKit 的打印上下文及 PDFPage.draw 的上下文接到回放接口。

PDFPageEdit 关联值与 PDFOCRLine 使用 Point2D、Size2D 和 Rect2D。EditGeometry 保留旧构造调用，解构编辑动作时需使用新类型。精确涂黑需要合成局部图形时，先在内存中生成临时 PDF 并通过页面驱动取样，清除与遮盖区域相交的像素后才写入目标文档。

分页调度器将正文和透明批注分块按目标行跨度复制到共享 Metal 缓冲区。旧宿主以 GraphicsCore 计算布局和分块，在视图和图层边界转换坐标。单独使用 PDF 包且未安装驱动时，未加密的简易纯色填充页可用 GraphicsCore 路径采样，其他内容需安装驱动。已安装的驱动发生错误时不切换绘制路径。普通缩略图和书库 PDF 封面直接从 Metal 取样。区域 OCR 和正文替换预览保留全页像素相位，先在 Metal 中裁切生成页面和批注图层，再用 GraphicsCore 合成。Vision 接收 BGRA 像素缓冲区，位置通过 GraphicsCore 映射回未旋转 PDF 用户坐标。阅读器的批注预览与保存使用同一套原生外观模型。PDFPage、PDFAnnotation 和 PDFView 的公开绘制覆写仍可接收 CGContext。系统图像在入口用 Accelerate 转为 sRGB RasterPixels，PDF 页和图章由原生像素写入。

PDF 包和独立 MVG 构建使用 SwiftPM 6.1，关闭 GraphicsCore 的 AppleFontAccess。即使 EPUB 同时启用该选项，PDF 仍从 HBSystemFonts.pdf 读取字体文件，支持 TTC 和多语言回退。仅由系统注册且无可读字体文件的字体可能由其他字体替代。正文、批注预览和精确涂黑共用 HB 字形定位。Geometry64 处理仿射变换，RasterPixels 和 ImageDecoder 处理透明度、行跨度和 JPEG 解码。PDFGeometry 只在 PDFRendering SPI 暴露系统几何转换，公开 PDFKit 兼容签名保留平台类型。

PDFCatalogCore 依赖 PDFCore，并重新导出批注、表单与检查结果类型。PDFCatalogSource 的 documentRef、cover 和批注回调分别使用 PDFDocumentRef、PDFPageRef 和 PDFObjectRef。目录和书库共用同一份修订，锁定文件没有页面引用，已认证的加密文件仍禁止目录导入批注和封面。页码树由 PDFDocumentRef 解析，PDFLabelCore 负责编号规则与合并。

宿主通过 [StretchedText](Sources/PDFCore/StretchedText.swift) 从带结构树的页面提取曲线文字轮廓。仅接受带 MCID 的标记区间内不可见文字后绘制的折线填充。遇到内联图像或不平衡的图形状态时保留普通选区，不扫描图像字节。EBookSystemRenderer 负责选区与轮廓匹配。

[打印](Sources/PDFCore/PrintPages.swift) 从 PDFDocumentRef 和 PDFPageRef 构造页面程序，使用打印事件决定图层和批注可见性。页面程序将矢量路径、字形轮廓和图像写入打印上下文。普通打印文件重建文档根和页树，按裁切框及旋转变换内容流，复用原始文字和共享字体，排除历史修订、交互批注和文档动作。绘制资源反向引用页面等不能直接复制的对象时，改用页面程序重绘并从行框估算搜索文字的基线。受保护页面只在权限允许时绘入位图，核对认证修订和高质量打印权限，限制在 150 或 300 DPI，最长边不超过 4096 像素。打印 SPI 的页面参数使用 PDFPageRef，质量核对使用 PDFDocumentRef。PDFKit 风格的公开打印入口保持不变。

本目标不要求替换或卸载系统框架、同名模块、二进制或 Objective-C 运行时兼容，也不要求重写 CGPDF、移除全部旧宿主代码或复刻阅读器交互。下文 P0 至 P4 和冻结接口记录原引擎演进方案，保留其历史含义。当前工作按本节排序。绘制质量、内存和宿主迁移分开跟踪。

### 旧阅读器的 13 个迁移文件

迁移前，[App.xcconfig](../../Configurations/App.xcconfig) 排除了下表 13 个直接导入 PDFKit 的文件（共 26,461 行）和未直接导入 PDFKit 的 `ReaderPDFPagesView.swift`。这 14 份源码现已纳入宿主目标。向 [check-pdf-host.sh](../../Tests/check-pdf-host.sh) 传入构建产物和对应的 Xcode `Synomancer.SwiftFileList`，逐目标检查这些文件是否全部参与编译、宿主源码是否仍导入 PDFKit，以及应用和嵌套可执行文件是否引用 PDFKit。仅传应用时只核查二进制依赖。平台条件编译分支的行为需另行验证。

| 文件 | 原有职责 | 迁移后应验证的行为 |
| --- | --- | --- |
| ReaderPDFPageContent | 解析、创建、替换和删除网页及页内链接，生成涂黑副本并对受影响页重新识别 | 旋转裁切下的链接落点、涂黑后旧文字不可提取 |
| ReaderPDFEditing | 打印、权限及表单计算检查、页序修改、复制页面、维护目录和链接 | 删除或重排后目标正确，拒绝不允许的编辑 |
| ReaderPDFWordSelection | 中文分词、按点选词、标记段落与重叠文字去重 | 双层文本复制不重复，中文词边界正确 |
| ReaderPDFKitSelection | 页面和选区适配、阅读顺序、分栏、翻译、引用定位、OCR 片段 | 选区文本、页码、坐标和引用重定位一致 |
| ReaderPDFSpeech | 将选区、可见页面或 OCR 文字切成朗读片段，跳过页边内容并映射高亮 | 起读位置、续读、跨页和高亮同步 |
| ReaderPDFKitAnnotations | 批注模型与页面对象互转，绘制自定义批注，维护快照、回复、状态和层级 | 墨迹、签名、图章、波浪线和便笺保存重开后保持外观与身份 |
| ReaderPDFTextLayer | 页面合并、导出、文字与图片编辑，增量修复批注外观、表单、标签及目的地 | 编辑导出后重开核对对象关系和正文，区分仍需保留的修复与旧写入器特有的兼容逻辑 |
| ReaderPDFReplay | 使用旧视图的页面布局和命中，异步准备可见页并以 Metal 呈现，叠加批注 | 切页时丢弃过期帧，批注坐标与页面同步 |
| ReaderPDFNavigation | 旧页面视图子类，管理单双页布局、缩放、翻页、历史、位置恢复、选择手势、OCR 与批注预览 | 页面与视图坐标往返、锚点恢复、跨页拖选、表单及链接交互 |
| ReaderPDFPanZoom | macOS 缩放导航浮窗、页面缩略图和可拖动的视口框 | 浮窗与主视图双向同步 |
| ReaderPDFTrackpadSlide | macOS 滑动翻页、编辑和拖动图片时生成视口快照与背景 | 无重影、裁切正确、过渡结束后恢复当前帧 |
| ReaderPDFIPadContentEditor | iPad 正文、图片、链接和涂黑工具，输入法组合文字、悬停与拖动 | iPad 仅检查编译 |
| ReaderPDFView | SwiftUI 主界面、平台桥接，协调打开解锁、搜索、批注、书库版本、保存冲突、导出打印和 PencilKit | macOS 通过真实窗口验证操作，iPad 仅检查编译 |

### 正式阅读器已有功能与复用边界

[ReaderBookView](../../Applications/Synomancer/Reader/ReaderBookView.swift) 将普通 PDF 和翻译原文预览交给同一个 [ReaderPDFView](../../Applications/Synomancer/Reader/ReaderPDFView.swift)。导航视图继承 PDFViewer 的[原生 PDFView](../MVG/Sources/PDFViewer/NativePDFView.swift)，由 PDFCore 管理文档与批注，PDFRenderer 使用 Metal 绘制。两个入口共用选区、查词、朗读、缩放和导航交互。

翻译原文预览只读，按翻译时指定的版本核验文件，不叠加书库后来产生的编辑。macOS 的“保存”写回当前文件，“另存为”选择新路径并打开保存后的文件。“导出副本”输出 PDF 并保留当前阅读上下文。

13 份文件均已移除系统 PDFKit 导入。打印复用 ReaderPDFPrinting 的协议实现。核对正式构建时，分别检查 macOS 与 iPad 的 SwiftFileList、主程序及嵌套可执行文件。书库测试目标仍包含对照适配器，不能用它的链接结果代替正式应用审计。

#### 迁移验证记录

下表按文件列出已验证的行为和范围。用例名对应 [ReaderLibraryTests](../../Tests/ReaderLibraryTests.swift) 的 `--pdf-` 参数。macOS 的独立验证另由 `python3 Scripts/build.py pdf` 执行，覆盖三本样书共 352 页。iPad 只编译。

| 文件（省略 ReaderPDF 前缀） | 验证依据与范围 |
| --- | --- |
| PageContent、Editing | `editing-gaps`、`group`、`grid-library` 和 `insertion` 核对重叠链接、分组撤销、涂黑、插页与目录目标。重排允许保留命名引用，核对解析后的页和视图参数。 |
| WordSelection、KitSelection | `label-selection`、`list-copy`、`citation-books` 与 `recognition` 核对重印去重、跨栏引用、中英文识别范围与换行。 |
| Speech | `narration` 和 `independent-narration` 核对朗读分段、图页跳过、扫描页与文字选区。 |
| KitAnnotations | `annotation-snapshots`、`original-drawings`、`native-import` 和 `annotation-extras` 核对签名、旧墨迹、图章、引线、重名批注和审阅链。越过边框的旧墨迹由输入文件提供，保留新建墨迹的边界校验。 |
| TextLayer | `body-text`、`outline`、`save` 和 `calculated-form` 核对正文编辑、交叉引用流样书的目录增量保存、书库冲突和表单重开。 |
| Replay、Navigation | 两个平台对 Replay 原文件执行 Swift 6 类型检查。macOS 的 `opening`、`confirmed-navigation`、`search-document`、`vertical-paging` 和 `zoom-viewport` 验证窗口定位、取消、跨页搜索、连续翻页与缩放锚点。 |
| PanZoom、TrackpadSlide | `zoom-viewport` 覆盖主视图接收浮窗目标的路径。`previews` 检查四种旋转、偏移裁切、Retina 像素和托管批注前景。实体触控板手势与浮窗拖动仍需界面验收。 |
| IPadContentEditor、View | 以正式编译清单和入口检查为准。独立 Metal 窗口覆盖四种显示模式、双视图与密集批注缩放。宿主菜单、另存为面板和 Pencil 交互不在该窗口测试范围内。 |

本次分批运行的 36 个书库 PDF 测试入口均通过。其中 `print` 单独复测。测试用 qpdf 给已保存的副本设置密码与打印权限，再核对 150 和 300 DPI 的受限打印、禁止打印、旋转裁切和墨迹可见性。三本样书逐页核对打印尺寸并比较原件字节。PDFCore 的原生加密写出另由 [Swift 对照客户端](../../Tests/PDFAPIClient.swift) 和 [加密测试](../MVG/Tests/PDFCoreTests/EncryptionTests.swift) 验证。

### 自定义批注的原生扩展方案

先比较 [PDFAnnotation.snapshot](Sources/PDFCore/Annotation.swift) 与 [PDFPageEdit](Sources/PDFCore/Editing.swift)。前者新建 FreeText 时使用固定 12 点的普通文字，Stamp 使用命名矢量图章，已有基础 Ink、Line、Square、Circle、Text 与标记动作。正式阅读器已通过后者使用 styledText、imageStamp、vectorStamp 和 polyline 等。先让公开对象能读回、修改并再次提交这些动作，复用现有外观生成、撤销、保存与绘制路径。

建议将九种旧绘制子类的外观数据交给自研 [PDFAnnotation](Sources/PDFCore/Annotation.swift) 管理。通用字段继续使用兼容接口，标准属性只有一份可变状态。扩展通过带类型的样式和几何描述表达额外能力，避免要求客户端继承批注类、传入闭包绘制或直接拼装 PDF 字典。此方案属于项目扩展，仍需单独记录系统子类化调用的源码兼容差异。

#### Swift 公开接口提案

以下为目标 API 摘要，省略已存在的 Widget 字段和常规访问器。调用者只需 `import PDFCore`。通过兼容层保留原有 Swift 调用方式，PDFCore 的扩展单独验证，不能计入系统同名接口的兼容率。子类可重写 `draw(with:in:)` 和 `copy(with:)`。

| 范围 | 当前状态与目标 |
| --- | --- |
| 构造与归属 | 保留 `PDFAnnotation(bounds:forType:withProperties:)`、`page` 和 `type`。`withProperties` 的默认值为 `nil` |
| 通用字段 | 沿用 `bounds`、`contents`、`userName`、`modificationDate`、`shouldDisplay`、`shouldPrint`、`color`、`interiorColor`、`border` |
| 标记、线条和笔迹 | 沿用 `markupType`、`quadrilateralPoints`、`startPoint`、`endPoint`、`startLineStyle`、`endLineStyle`、`paths`、`add(_:)`、`remove(_:)` |
| 便笺、图章、链接和表单 | 沿用 `iconType`、`isOpen`、`popup`、`stampName`、`action`、`destination`、`url` 和现有 Widget 字段 |
| 文本兼容属性 | `font: PDFAnnotationFont?`、`fontColor: PDFAnnotationColor?`、`alignment: NSTextAlignment`。字体按平台映射到 NSFont 或 UIFont |
| 待涂黑标记 | `PDFAnnotationSubtype.redact` 和 `PDFMarkupStyle.redact` 写入标准 `/Redact`。可用相对批注左下角的 `quadrilateralPoints` 标出多个范围，缺省取整个矩形。保存仅绘制轮廓，底层文字仍能提取和搜索。永久删除需要单独向 `PDFRedactedCopy` 传入确认过的页码和 PDF 用户坐标区域，导出新文件。目录和快照层支持按页码与名称校验、移动、重绘和删除该标记。快照坐标使用未旋转 PDF 用户空间，保留审阅历史时传入 `reviewHistories`。阅读器的书库类型映射另行接入。 |

下面列出已提供的公开接口。已经存在的 [PDFTextBoxStyle](Sources/PDFCore/StyledText.swift)、[PDFVectorStamp](Sources/PDFCore/VectorStamp.swift) 和 [PDFStampImage](Sources/PDFCore/StampImage.swift) 直接复用，补足客户端读回需要的访问器。

```swift
open class PDFAnnotation: NSObject, NSCopying, PDFAnnotationStyling {
    open func draw(with box: PDFDisplayBox, in context: CGContext)
    open func copy(with zone: NSZone? = nil) -> Any
    public init(bounds: CGRect, forType annotationType: PDFAnnotationSubtype,
                withProperties properties: [AnyHashable: Any]? = nil)

    // 保留上表中的兼容属性。
    public var rotation: Int
    public var opacity: Double
    public var textBoxStyle: PDFTextBoxStyle?
    public var callout: PDFCallout?
    public var stamp: PDFStamp?
    public var signature: PDFSignatureAppearance?
    public var isHandwrittenSignature: Bool { get }
    public var vertices: [Point2D]?
    public var shapeStyle: PDFShapeStyle?
    public var noteStyle: PDFNoteStyle?
    public var penStyle: PDFPenStyle?
    public var canEditInkAppearance: Bool { get }
    public var underlineStyle: PDFUnderlineStyle?
    public var appearance: PDFAnnotationAppearance?
    public var importedAppearance: PDFImportedAppearance? { get }

    public func validate() throws
    public func regenerateAppearance() throws
}
```

#### 外观与几何类型

原生扩展的几何模型使用 GraphicsCore 的 `Point2D`、`Size2D` 和 `Rect2D`，坐标为双精度。`PDFCallout.textBounds` 使用 `Rect2D`，引线点、`vertices`、`PDFTextBoxStyle.points` 和签名分笔使用 `Point2D`。缩放、移动及箭头包围框计算保留这些类型。签名从平台路径展开后以 Point2D 分笔并校验边界，仅在交给既有 PDFPageEdit.ink 时转为 CGPoint。云线边框的三次曲线控制点和外接框同样使用 `Point2D` 和 `Rect2D`。预览和保存共用曲线算法，装饰曲线不写回可编辑顶点。兼容层的 `PDFAnnotation.bounds`、`startPoint`、`endPoint` 与平台路径保持原签名。在平台和现有编辑动作边界通过 `PDFGeometry` 转换。旧编辑器可继续用显式 `[CGPoint]` 初始化 `PDFTextBoxStyle`。

下列结构体提供与所列字段同名的公开初始化参数。新增的页面几何采用未旋转的 PDF 用户坐标，长度单位为点。已有相对坐标接口保持原义，见下方坐标表。引线的点序从箭头尖端指向文字框。签名只表达可见外观，不提供证书签署或验证。

```swift
public struct PDFCallout: Sendable {
    public var textBounds: Rect2D
    public var tip: Point2D
    public var knee: Point2D?
    public var anchor: Point2D
    public var ending: PDFLineStyle
}

public enum PDFStamp: Sendable {
    case named(String)
    case vector(PDFVectorStamp)
    case image(PDFStampImage)
}

public enum PDFSignatureAppearance: Sendable {
    case handwritten([[Point2D]])
    case typed(String, fontName: String)
    case image(PDFStampImage)
}

public struct PDFShapeStyle: Sendable {
    public enum BorderEffect: Sendable {
        case solid
        case cloudy(intensity: Double)
    }
    public var borderEffect: BorderEffect
    public var cornerRadius: Double
    public var fillOpacity: Double
    public var hatch: PDFAnnotationHatch
    public var strokeHidden: Bool
}

public struct PDFNoteStyle: Sendable {
    public enum Weight: Sendable { case regular, medium, bold, italic }
    public var size: Double
    public var weight: Weight
}

public struct PDFPenStyle: Sendable, Equatable {
    public enum Tip: Int, Sendable { case round, square, fountain, marker }
    public var tip: Tip
    public var width: Double
    public var pressureSensitivity: Double
    public var pressureSamples: [[Double]]?
    public init(tip: Tip = .round, width: Double = 1, pressureSensitivity: Double = 1,
                pressureSamples: [[Double]]? = nil)
}

public struct PDFUnderlineStyle: Sendable, Equatable {
    public var amplitude: Double
    public var wavelength: Double
    public var lineWidth: Double
    public init(amplitude: Double = 0.75, wavelength: Double = 6, lineWidth: Double = 0.6)
}

public struct PDFVectorAppearance: Sendable, Equatable {
    public enum Command: Sendable, Equatable {
        case fill([PathElement2D], color: PDFInkColor)
        case stroke([PathElement2D], color: PDFInkColor, width: Double)
        case text(String, in: Rect2D, size: Double, color: PDFInkColor)
    }
    public let size: Size2D
    public let commands: [Command]
    public init(size: Size2D, commands: [Command]) throws
}

public enum PDFAnnotationAppearance: Sendable, Equatable {
    case automatic
    case image(PDFStampImage)
    case vector(PDFVectorAppearance)
    case imported(PDFImportedAppearance)
}
```

矢量画布采用左下角为原点的局部坐标，按两个轴分别缩放到批注矩形。填充、描边、文字按命令顺序绘制，文字由 GraphicsCoreHB 生成轮廓。图片保留原始分辨率和透明蒙版。设置 `PDFAnnotation.appearance` 或 `PDFSnapshotAnnotation.appearance` 后生成标准 `/AP /N`。图片章被覆盖时另存原始图片外观，清除覆盖可恢复图片。

`importedAppearance` 提供对已保存的单个普通 Form 外观的只读访问。可将其赋给另一枚可重绘的批注。同一文档复用原对象，跨文档复制资源并重新编号。仅复制外观，不会把作者、标识和评论移交给目标批注。加密或禁止复制的源文件及按状态选择的外观不提供此接口。显式外观重开后读作 `.imported`，保留绘制结果，无法反推原始命令或可编辑文字。导入外观使用原流内的颜色与透明度。`PDFReadingAnnotation.hasCustomAppearance` 可用于限制会替换外观的直接编辑。通过 `.automatic` 恢复按属性绘制。链接、表单、弹窗和无法重建的外部批注不接受通用外观覆盖。

压感参数本身无法还原逐点压力，笔迹验收必须覆盖原始采样或可保真的轮廓。

#### 九个旧绘制子类的对应关系

| 旧子类 | 标准子类型 | 对应属性 |
| --- | --- | --- |
| ReaderPDFStyledFreeText | `.freeText` | `textBoxStyle`、`contents`、字体、对齐和旋转 |
| ReaderPDFCalloutAnnotation | `.freeText` | `callout` 与 `textBoxStyle` |
| ReaderPDFImageOrTypedSignature | `.stamp` | `signature`，手写分笔可用 `.ink` 保存 |
| ReaderPDFRubberStamp | `.stamp` | `stamp` 与 `stampName` |
| ReaderPDFStickyNote | `.text` | `iconType`、`isOpen`、`popup`、`noteStyle`，便笺颜色沿用 `color` |
| ReaderPDFStyledShape | `.square`、`.circle`、`.line` | `shapeStyle`、边框、填充与端点 |
| ReaderPDFVertexAnnotation | `.polygon`、`.polyLine` | `vertices` 与 `shapeStyle` |
| ReaderPDFStyledPen | `.ink` | `paths` 与 `penStyle` |
| ReaderPDFWavyUnderline | `.squiggly` | `quadrilateralPoints` 与 `underlineStyle` |

#### 阅读器与 PDFCore 的交接约定

本节是迁移验收要求。表中能力按实现进度逐项验证，不以 API 声明或能编译代替重开验证。现有 [ReaderPDFMarks](../../Applications/Synomancer/Reader/ReaderPDFMarks.swift) 的书库记录继续可读。Reader 负责工具预设、面板和书库映射，PDFCore 负责类型识别、坐标转换、外观和文件序列化，PDFViewer 负责命中、预览与编辑事务。公开对象与 [PDFReadingAnnotation](Sources/PDFCore/ReadingAnnotation.swift) 共用解析规则，Reader 无需重新解析私有键。

| 输入或输出 | 坐标与转换责任 |
| --- | --- |
| `bounds`、`callout` 全部点和正文框、新增 `vertices` 与手写签名分笔、`PDFSnapshotAnnotation` | 未旋转的 PDF 页面用户坐标。手写签名与 Ink 共用一份分笔，访问 `paths` 时转换为相对坐标 |
| 兼容属性 `startPoint`、`endPoint`、`paths`、`quadrilateralPoints` | 相对 `bounds` 左下角。序列化加一次原点，读回减一次。每组四点按左上、右上、左下、右下保存，保留倾斜与跨行分组 |
| `PDFViewer` 命中及 `PDFEdit` 编辑动作 | 裁切旋转后左上角为原点的可见页坐标。仅在页面边界使用 `PageGeometry` 正逆变换。缩放和屏幕像素倍率不写入文件 |

同一个 `PDFTextBoxStyle.points` 随容器解释。公开批注与书库快照使用页面用户坐标，编辑动作使用可见页坐标。移动只平移一次，改变尺寸时从拖动前的几何计算，避免连续更新累积误差。不能仅变换外接矩形来代替变换各顶点。跨页复制需独立复制可变路径、边框、弹窗和外观资源，分配新标识，不能让副本的后续修改影响来源。

| 对象 | 面板编辑与保存重开要求 |
| --- | --- |
| FreeText 与引出线 | `color` 对应底色，`fontColor` 对应文字，引线颜色取样式的 `border`。保留字号、字体名、对齐、旋转、透明度、虚线与二点或三点引线。只改字体或颜色不能清空 `/CL`。整体替换样式时明确是否含引线，移除引线保留正文框。缺字体时保留原字体名和字号。正文编辑、便笺与 FreeText 独立分派 |
| 形状与线 | 复用 [PDFAnnotationStroke](Sources/PDFCore/Border.swift) 和 [PDFAnnotationHatch](Sources/PDFCore/AnnotationHatch.swift)。闭合形状支持图案及其 0、45、90、135 度方向，独立于批注旋转。区分保持原填充、清除、设色。隐藏描边写零宽并保留恢复宽度。云线保留强度 0 至 2 和内缩量。矩形与椭圆互换采用一次原位编辑，保留标识、评论与图案。线段和折线的首尾端点分别设置，允许双向箭头 |
| 便笺与文字标记 | 便笺字号 6 至 48 点，字重与图标、弹窗、打开状态分别保存。历史高亮的同行等高与消缝仅用于显示。`PDFPage.annotation(at:)`、查看器的命中与选择边框、摘录和文字范围均使用每组四点围成的区域。支持平行边配对和沿周边排列两种顺序。重绘保留原始顶点顺序，跨行空白和倾斜边界外的点击继续查找下层批注。左侧段落聚合不合并文件中的批注对象 |
| 图章与签名 | 标准章、图片章及带时间的矢量章保留放置时的内容，重开或旋转不能重新取当前时间。签名仅在 Stamp 或 Ink 上识别，沿用 `isSignatureAnnotation`。新建写 `/SynoSignType 1`，兼容两类的 `/SignType 1`、Stamp 的 `/ReaddleSignType 1` 与 `/Name /Signature`、Ink 的 `/SynomancerSignature 1`。不凭图片或文字外观推断。只有导入外观时仍须能识别签名，只读分类 `isHandwrittenSignature` 与可重建的 `signature` 数据分开。普通图章旋转与签名换色分别走已有动作，保留透明蒙版与共享资源 |
| 笔迹 | 沿用分笔、线宽、透明度和虚线，保留原有变宽笔迹。压力数据缺失时不得伪造采样或把轮廓重绘成等宽折线。只支持外观保留时，面板只开放能保真的操作 |

#### 批注键值与 Swift 属性

`annotationKeyValues` 以含斜杠的字符串为键，返回已映射属性的快照。`value(forAnnotationKey:)`、`setValue(_:forAnnotationKey:)`、`setBoolean(_:forAnnotationKey:)`、`setRect(_:forAnnotationKey:)` 和 `removeValue(forAnnotationKey:)` 共用批注的类型化状态。仅允许写入支持的字段，未知键、动作注入和不接受的值返回 false。删除只覆盖可选字段。字典不提供任意 PDF 对象读写，表单和链接的编辑继续走各自的接口。

- `.name` 是批注标识 `/NM`，图章和便笺图标名称使用 `.iconName`（`/Name`）。仅改标识、作者或删除普通评论时保留已有外观流。独立副本入页时生成新标识。
- 键值接口中的 `/L` 和 `/QuadPoints` 使用未旋转 PDF 页面坐标。Swift 兼容属性继续相对批注左下角，原生几何扩展继续使用 GraphicsCore 类型。
- FreeText 的 `/DA` 写入仅支持受限的字体与颜色操作符 Tf、g、rg、k，最多 4096 字节。原值回填保留外观。FreeText 的 `/DS` 支持字符串读写和删除，写入最多 4095 个 UTF-16 码元。单独修改样式字符串保留原外观，不执行 CSS。保留旧签名标记和 `/ReaddleStampText`，通过 `isHandwrittenSignature` 判断手写签名。

#### 单条批注绘制

为兼容旧子类的自有字段，`rotation`、`appearance`、`stamp`、`callout` 由 `PDFAnnotationStyling` 的受限协议扩展提供。以 `PDFAnnotation` 类型访问时读写原生模型，以子类类型访问同名自定义字段时读写子类状态。两者独立。

注册 Metal 驱动后，`PDFPage.draw(with:to:)` 将第一条子类批注之前的原生批注和页面正文一起绘制，再依照批注顺序调用子类及后续原生批注。回调接收已裁切的上下文，子类使用 `page?.transform(context, for: box)` 将页面用户坐标映射到所选页面框，也可直接调用 `super.draw(with:in:)`。各批注独立保存、恢复绘图状态。此扩展适用于内存中的页面绘制和缩略图。文件保存及文档复制只保留原生字段和明确指定的外观，不捕获任意 Swift 绘制代码或子类私有字段。需要持久化的自定义内容请使用原生样式或显式外观。

`PDFAnnotation.draw(with:in:)` 使用 `PDFMetalDocument.installPageDrawing()` 注册的驱动，单独回放目标批注的外观。未注册驱动时不绘制。原始槽位来自页面 `/Annots` 数组，新建批注只在临时修订追加自身。未入页的草稿用副本在临时页面上绘制，保持用户坐标。入页后应用一次指定页面框及旋转变换，保留调用者的缩放、裁切与图形状态。绘制不提交其他草稿，也不回放页面正文。

页面绘制使用写入器实际从 `/Annots` 移除的索引来定位按下状态和首个自定义批注。单独关闭弹窗不会删除其对象。删除弹窗、删除其父批注或连带删除审阅状态时，后续批注仍按临时修订中的顺序呈现。

`hasAppearanceStream` 表示当前仍保留源文件中的普通外观流，按钮和图章按 `/AS` 选取 `/AP/N` 下的状态。可按需生成外观的草稿在写出重开前仍可能为 false。该值不表示允许将外观复制到别的文件。

macOS 的 `removeAllAppearanceStreams()` 清除可重绘批注的普通、按下和悬停外观，链接保留动作和边框。其他可重绘批注在绘制和写出时使用自身参数生成新的普通外观。只影响当前批注，其他引用原外观的批注仍沿用原对象。保留锁定批注、表单控件、仅靠外观表示的签名和无法重建的第三方图章。此操作不会抹除历史修订中的原始图像。

#### 批注归属、类型和分格文本框

`PDFAnnotation.page` 是可写的弱引用。直接赋值只修改该引用。与系统 Swift 接口一致，调用 `PDFPage.addAnnotation(_:)` 和 `removeAnnotation(_:)` 才会修改页面的批注列表。PDFCore 用实际归属页面定位外观和表单，避免调用方改写反向引用后把编辑写到其他页面的同序号对象。

`PDFAnnotation.type` 可直接赋值。新建批注按最终类型和相应字段写入。已有对象支持文字标记类型之间的转换，保存其他跨类型改动时会报错，避免沿用不相容的外观或表单结构。

`PDFAnnotation` 直接保存时按对象区分批注，保留显式指定的同名 `/NM`，新建批注未指定名称时仍生成稳定标识。书库快照仍要求唯一标识，遇到冲突拒绝替换。主批注与审阅记录一起移除时，按主批注统一验证并删除关联的审阅链。单独删除审阅状态或删除包含锁定记录的链会被拒绝。

`PDFAnnotation.hasComb` 控制文本框是否按 `maximumLength` 分格显示。新建时设置正的最大长度，不能同时使用多行或密码模式。对已有独立文本字段修改分格设置时保留其他标志和文本值，重建外观。恢复原值不会重写外观。只读或密码字段不接受修改，带父字段或子控件的共享结构暂不支持写出分格变更。

#### 命名动作

链接、目录和直接按钮支持 `PDFActionResetForm()` 与 `PDFActionRemoteGoTo(pageIndex:at:fileURL:)`。读取和显示均不会打开外部文件或清空表单。显式调用 PDFView.perform 或点击远程链接会通知 pdfViewOpenPDF(_:forRemoteGoToAction:) 代理，由宿主决定是否打开。重置动作区分缺省字段、空数组和排除列表。只允许编辑无动作链、使用字段名称的直接重置按钮，附加动作、脚本、签名和计算字段保留原保护规则。远程跳转支持文件路径和显式 XYZ 目标，页码从零开始。兼容属性 `point` 使用 CGPoint，`PDFPageEdit.actionLink(in:action:)` 使用 Rect2D 与 Point2D。显式相对文件 URL 以相对路径写入，重开时需提供源 PDF 的 URL 才能解析。绝对路径在自研客户端保留，系统 PDFKit 可能无法打开。未识别的原始目标随未修改的对象保留。

显式调用 `PDFView.perform(_:)` 或点击可用的重置按钮、链接时，`PDFDocument.resetForm(_:)` 以单个事务恢复字段默认值，返回受影响的从零开始的页索引，供页面及缩略图刷新。未指定字段时重置全部，空数组在包含模式下不作修改，排除模式下重置全部。支持按完整字段名及父级名称筛选文本、选项、复选框和跨页共享单选组。跳过只读、密码、已移除控件，签名和带计算脚本的文档不执行重置。失败时保留当前值和待保存的编辑。可通过抛错的文档接口取得失败原因。

`PDFPage.selection(from:to:)` 以页面坐标选取文字。`PDFDocument.selection(from:at:to:at:with:)` 接受 `PDFSelectionGranularity.character`、`.word`、`.line`。系统从 macOS 15 和 iOS 18 开始公开该重载。字符端点按完整字形簇处理，单词和行向两端扩展，反向拖动共用同一范围。macOS 双击或三击后拖动分别按词和行扩展，iPad 长按按词扩展。`outlineItem(for:)` 按选区第一页在当前目录中查找最近的目标页，同页采用遍历顺序的最后一项。无前置目标时返回目录根，空选区和其他文档的选区返回 nil。

`PDFSelection.draw(for:active:)` 默认使用裁切框，`draw(for:with:active:)` 使用指定页面框。两者在当前图形上下文中按未旋转的页面坐标绘制，只减去框原点。PDFViewer 的选区和搜索高亮只提取正在绘制页的文字四边形，在视图转换时应用旋转和缩放。独立范围分别合并高亮带，保留倾斜文字和空隙。按点选择的两端覆盖整个字形簇，避免截断连字或 UTF-16 代理对。显式字符索引仍使用 UTF-16 范围。拖动端点落在空白时，优先使用同一行的字形边界，跨页时允许端点在页首或页尾。`characterIndex(at:)` 和单词点击仍要求命中文字。两个空白端点落在同一边界时清除选区。

`PDFView.setCurrentSelection(_:animate:)` 复制传入的选区，直接设置 `currentSelection` 或 `highlightedSelections` 则保留对象身份。视图遵守显式颜色的透明度，允许阅读器以 `.clear` 隐藏原生填充并保留复制、拖动与自定义轮廓。只有未指定颜色的选区使用默认蓝色和 30% 不透明度。

`PDFDestination` 支持独立复制和 `compare(_:)`，按页序、再按未旋转页面的纵坐标从上往下比较，忽略横坐标。未指定的纵坐标按媒体框顶部比较。链接与目录的 `/XYZ` 参数逐项保留 `null`，Swift 层对应 `kPDFDestinationUnspecifiedValue`。新建目的地默认不调整缩放。PDFViewer 在旋转和缩放前按当前视口的页面坐标补齐未指定的轴。供原阅读器使用的快照仍返回裁切后的落点，避免把哨兵值带入几何运算。跨客户端测试用系统完整写出和 PDFCore 增量写出互验，并用 qpdf 核对参数顺序。

表单控件的 `PDFAnnotation.caption` 和 `backgroundColor` 与 `widgetAppearanceDictionary` 共用同一个 `PDFAppearanceCharacteristics`，保留旋转、边框和悬停及按下标题。新建按钮默认背景灰度为 0.75。只给 Widget 写入 `/MK`。临时 `isHighlighted` 可复制，不写入 PDF。Metal 按下外观由链接和表单控件的 `/H` 控制。macOS 链接和操作按钮在原控件内松开才执行。移出或切换文档取消高亮。iPad 沿用轻点触发。

`PDFAnnotation.action` 和 `PDFOutline.action` 可以读写 `PDFActionNamed(name:)`，名称类型为 `PDFActionNamedName`。支持 SDK 的 11 个有效名称，`.none` 不可作为有效目标保存。新增 `PDFPageEdit.namedLink(in:name:)` 接受可见页坐标的 `GraphicsCore.Rect2D`。链接的原始动作未变时保留原字典，改目标时用新动作替换整个字典。读取、复制及重开都不会执行动作或跟随 `/Next`。轻量 `PDFReadingLink` 仍仅表示页码或网页，交互层自行决定允许的命令。

固定客户端分别用 PDFCore 和系统 PDFKit 写链接、互读验证。当前本机系统写出样例时未保留新建的目录树，因此目录用 PDFCore 写出并由双方重开核对。qpdf 检查替换目标后没有沿用原动作链。

#### 调用示例与状态规则

以下引线示例可直接使用公开接口编译。

```swift
import CoreGraphics
import GraphicsCore
import PDFCore

func addCallout(to page: PDFPage) throws {
    let box = CGRect(x: 100, y: 100, width: 200, height: 80)
    let note = PDFAnnotation(bounds: box, forType: .freeText, withProperties: nil)
    note.contents = "这里需要修改"
    note.color = .yellow
    note.fontColor = .red
    note.callout = PDFCallout(textBounds: Rect2D(origin: Point2D(x: box.minX, y: box.minY),
                                               size: Size2D(width: box.width, height: box.height)), tip: Point2D(x: 30, y: 60),
                              knee: Point2D(x: 80, y: 140),
                              anchor: Point2D(x: 100, y: 140), ending: .openArrow)
    try note.validate()
    page.addAnnotation(note)
}
```

- `.ink` 的 `penStyle.width` 与 `border.lineWidth` 联动。`PDFSnapshotAnnotation.penStyle` 的宽度须与墨迹动作一致，已有独立轮廓的快照保留原绘制数据。`PDFReadingAnnotation.penStyle` 供查看器读回。导入时若缺少可重建的笔刷信息且已有外观，`canEditInkAppearance` 为假，保留原外观，只开放元数据等无损操作。
- `pressureSamples` 按 `/InkList` 分笔，每个展平后的顶点对应一个 0 至 1 的采样。保存的 `/SynomancerPen` 数组依次记录笔尖、灵敏度及各笔采样，数值写至小数点后六位。线段宽度按两端平均压力和灵敏度线性调节，最低为标称宽度的 1%。没有采样的 `.fountain` 沿用 `/SynomancerTapered` 的首尾渐细曲线，其他笔尖保持等宽。圆笔和钢笔用圆头，方笔用外延方头，马克笔用平头。颜色、透明度和虚线继续使用标准字段。
- `.squiggly` 可设置 `underlineStyle`。振幅、波长和线宽均按 PDF 用户单位计算。每组四边形沿下边拟合整数个波，圆头和波峰朝文字区域内缩。保存时写入标准 `/AP` 和 `/SynomancerUnderlineStyle` 数组。置空恢复默认折线，原值回填保留原外观。若行高小于两倍振幅加线宽，或线段长度不足以容纳圆头，生成外观会报错。
- 手写分笔使用未旋转 PDF 用户坐标，写入 `.ink`。文字签名和图片签名写入 `.stamp`。这些接口只处理可见签名，不提供证书签署。
- 仅有外观流的导入签名可通过 `isHandwrittenSignature` 识别，此时 `signature` 可能为 `nil`。导入图章可移动、缩放、按 90 度的倍数旋转，并可同时修改作者和评论。只调整大小时仅改 `/Rect`，保持 `/AP` 引用。导入签名还可同时换色，重复换色复用原透明度蒙版并保留旋转矩阵。写入时单独处理目标批注，共用外观的其他批注保持原样。恢复原角度且无其他修改时保留原文件字节。无法重建的外观仍不支持同时修改不透明度或重写图章内嵌文字。
- 普通导入图章和手写签名支持 `copy()` 后跨文档 `addAnnotation(_:)`。要求源文件未加密、允许复制，且 `/AP/N` 为可独立导入的 Form 或由这些 Form 组成的状态字典。副本持有源数据，源文档释放后仍可保存。若有未保存的旋转和签名换色，先在独立的源数据副本上应用，再把正常外观和依赖资源写入目标。副本使用新的 `/NM` 和目标页的 `/P`，不复制原图章动作。重开后仍可继续旋转、换色。缺少正常外观的图章不走此路径。
- 图章的 `value(forAnnotationKey: .appearanceState)` 读取当前正常外观的状态名，保留开头的斜线。支持直接或间接状态字典。旋转和签名换色只替换 `/AS` 指定的 Form，保留其他状态和共用源字典的其他批注。复制整个图章时带上所有正常状态，单独把外观用作其他批注的自定义外观时只取当前 Form。缺少 `/AS` 或名称与状态字典不匹配时不猜测状态。对于可复制且无自定义外观覆盖的导入图章，`setValue("/Off", forAnnotationKey: .appearanceState)` 可选择已存在的正常状态。参数使用解码后的名称，开头的斜线可省略。无效名称返回 `false`，保留当前选择。仅切换状态时原 `/AP` 引用不变，保存前切回原状态且无其他编辑时保留原文件字节。与旋转、换色一起提交时按新状态的 Form 计算外观和蒙版。
- 标准属性和组合样式共享状态。写入样式时同步对应字段，以后修改单个字段时读出的样式反映最新值。图章与签名互斥，不能让两份内容同时决定外观。
- `opacity` 范围为 0 至 1。首批文本框和矢量图章沿用现有 0、90、180、270 度限制。任意角度需要另行验证，不能静默取整。
- `appearance == nil` 表示没有显式覆盖，优先保留未修改的原外观。`.automatic` 明确要求按属性生成。显式图片或矢量外观优先于自动外观，修改作者、日期等元数据不触发重绘。
- `validate()` 检查子类型与属性组合、数值、几何及资源。保存和生成外观时也必须校验。`regenerateAppearance()` 可主动刷新，常规编辑按需刷新。失败时保留上一次有效外观并向调用方报告错误。
- 通过现有批注快照与编辑动作生成外观，MVG 显示、打印与 PDF 保存读取相同结果。避免引入第二套绘制器、撤销记录或保存逻辑。

表单控件通过 `PDFAnnotation.value(forAnnotationKey: .widgetAppearanceDictionary)` 和 `setValue(_:forAnnotationKey:)` 读写 `PDFAppearanceCharacteristics`。原地修改颜色、直角旋转或标题会写入 `/MK`，并更新 `/AP`。按钮的普通、悬停和按下标题分别对应 `/N`、`/R` 和 `/D`，实际交互状态由宿主选择。复选框和单选框保留原导出值。无变化时保留原外观，复制批注时独立复制样式。控件类型由字段标志决定。仅支持不透明颜色，含图标或复杂导出状态的外观修改会明确报错。旋转只作用于控件内部，不更改页面坐标和批注范围。

`PDFReadingAnnotation.markupQuadrilaterals` 返回可见页坐标下的 `[PDFMarkupQuad]`。每组 `vertices` 包含四个按相同绕向排列的 `Point2D`，`bounds` 为 `Rect2D`，可通过 `contains(_:)` 判断点是否在四边形内。兼容接口 `PDFAnnotation.quadrilateralPoints` 仍相对于批注左下角。

以 PDF 用户坐标保存几何，在编辑与绘制边界转换一次。沿用 [编辑动作](Sources/PDFCore/Editing.swift) 和 [批注快照](Sources/PDFCore/AnnotationSnapshot.swift) 的外观生成能力。原样保存未经修改的外部 `/AP`。改变外观后生成标准 `/AP /N`，让其他阅读器也能显示。只有标准字段无法表达的可编辑信息才使用项目扩展键。无法无损重建的外观应保留原件并明确报告编辑限制。

优先用引线文本框验证这条路径。保留 `PDFAnnotation(bounds:forType:withProperties:)`、`contents`、`color` 和 `border`，新增的样式只描述额外布局与引线几何。写入时使用 `/Subtype /FreeText`、`/IT /FreeTextCallout`、`/CL` 和 `/LE`。修改正文或拖动折点后，屏幕与保存使用同一份新外观。只修改作者时保留原外观。签名复用现有 `/SynoSignType` 标记，避免增加另一套识别规则。

引线文本框区分正文框和整条批注的 `bounds`。按 [StyledText](Sources/PDFCore/StyledText.swift) 的几何计算，外框应包住正文、引线、箭头两翼及描边，用 `/RD` 记录正文框与外框的差值。折点或端点变更时重新计算 `/Rect` 和外观流的 `/BBox`，同时刷新新旧范围。回归用例包括箭头越过旧边界、不同倍率和跨瓦片显示。

#### 提交边界与验收

- 公开对象的 setter 修改草稿，`validate()` 不改文档。`regenerateAppearance()` 请求重建并报告错误，不能单独产生一次保存或撤销。读回后原值回填不应触发外观重建。字体、填充、文字、描边各自的透明度与整个批注透明度只合成一次。
- 编辑已有批注按文档修订、页和批注槽位核对目标，保留 `/NM`、回复关系、审阅状态及无关扩展键。槽位不能跨修订复用。拖动和属性预览只刷新新旧范围，结束时一次提交。批注锁定、权限不足、资源损坏或修订过期时保留原件并报告失败。兼容的 `addAnnotation` 无返回值，调用方需核对归属，不能据此判定保存成功。
- 与阅读器的保存流程共用同一修订。显式保存先提交草稿并等待编辑完成。另存为期间暂停会写回原件的延时任务，取消后恢复，成功后在新文件上继续编辑。导出副本不切换文件或清除原件的未保存状态。只浏览及只做显示修正时不得写回。
- 首批用偏移裁切框、90 度旋转页及非零批注原点验证引出线。检查改色后引线仍在、撤销后原外观可用、另存重开后折点未漂移。再覆盖同页共享外观的两个图章、仅有外观的第三方签名、无描边图案形状和跨行删除线。对只改作者的样本比较原外观流及资源引用，对拒绝写入和另存样本比较来源文件字节。

逐类验证新建、复制、移动、撤销、重做、保存、重开及再次编辑。用旋转页、偏移裁切框和跨页复制核对几何，对比 MVG 屏幕、打印和第三方阅读器显示结果。现有底层动作或快照支持某种外观，不代表 `PDFAnnotation` 的公开读写与重开已经覆盖。

### 接口核查与工作顺序

以本机 macOS 和 iPhoneOS SDK，arm64 macOS 14 和 iOS 17 部署目标导出 `PDFKit`、`PDFCore` 和 `PDFViewer` 的 Swift 符号图。按路径筛选候选缺口后，使用同一段调用分别编译。符号图里的重载、继承及导入名称可能不同，不能按路径统计行为覆盖率。macOS SDK 导出报告 `NSAccessibilityElement` 歧义，辅助功能声明仍需单独核查。iPad 仅编译。

在两平台分别构建 PDFViewer Release 后，运行 [接口清单脚本](../../Tests/audit-pdf-swift-api.py)。两个参数分别指向 `xcodebuild -derivedDataPath` 使用的目录。输出保留 SDK 声明、可用性、符号标识与自研模块中的全部同路径候选，区分重载。脚本还对系统与自研模块分别执行 Swift 6 选区、批注、页面代理、通知和打印客户端的类型检查，不启动应用。

```sh
python3 Tests/audit-pdf-swift-api.py --mac-derived "$MAC_DERIVED" --ipad-derived "$IPAD_DERIVED" --output .build/pdf-api.json
```

本轮 macOS 导出 726 条 SDK 声明，其中 28 条没有同路径候选。iOS 导出 601 条，其中 27 条没有同路径候选。脚本将导出工具的标准错误保存在 `symbolGraphDiagnostics`。macOS PDFKit 的导出命令退出码为零，但报告 AppKit 的 `NSAccessibilityElement` 类名和协议名歧义，因此清单可能不完整。

- iOS 的 27 条包括 11 个键或选项类型的 22 个哈希成员、4 个 Swift 3 之前的初始化器拼写和 `PDFOutline.init()`。系统和自研模块都通过了 Swift 6 的哈希调用、现代拼写和无参数目录初始化检查。此项只证明调用能编译。
- macOS 有上述 27 条，另有旧拼写 `PDFAnnotation.init(dictionary:forPage:)`，现代拼写 `init(dictionary:for:)` 已通过两套模块编译。当前审计已覆盖明确缺少的同名属性。路径匹配不证明签名、代理行为和保存结果完全相同。

macOS 的 `PDFView.shouldAntiAlias` 默认开启。关闭时，PDFViewer 将当前绘制请求传给 PDFRenderer，MVG 以像素中心单点计算填充、描边与裁切的绕数，文字轮廓直接参与同一遍绘制。保留原图像采样、灰度和透明度，不对合成结果二值化。切换只重绘当前视图，不改变文档、其他视图或独立导出。系统和自研客户端共同检查文字、斜线、半透明矩形、灰色和恢复默认值后的像素。位图字形保留原图中的灰阶。

macOS 的 `PDFView.greekingThreshold` 默认值为 0。普通实色填充文字的设备像素字号小于等于正阈值时，以字形边界和三分之一原色不透明度绘制占位块，保留原字距、变换和文本提取。描边、裁切、挖空组、Type 3 和无轮廓字形仍走原绘制路径。系统对照在同一文档直接绘页时也沿用阈值，PDFCore 将设置限制在当前视图绘制期间，避免影响其他视图和独立输出。测试覆盖 1×、2× 临界值、恢复原图和视图外独立绘页。
- `readerReplay` 记录 [ReaderPDFReplay](../../Applications/Synomancer/Reader/ReaderPDFReplay.swift) 整份源文件的独立编译结果。脚本在临时副本额外引用 `ReaderPDFReplay.self` 以防条件编译跳过正文。阅读器迁移提交 `4f0c8d26` 后，macOS 和 iPad 都以原始导入通过 Swift 6 类型检查，结果为 `typechecked unchanged`。实际应用链接和交互另行验收。

| 顺序 | 范围 | 已有证据和下一步 |
| --- | --- | --- |
| 1 | 建立接口清单和对照用例 | 以各平台 SDK 导入 Swift 后可见的公开声明为基准，逐项记录可用版本、签名、项目模块、编译结果和行为用例。先覆盖宿主和现有客户端调用，再补齐其余公开声明。未测试项保持未核验。 |
| 2 | 文档、页面、选择与搜索 | `PDFDocument.copy()`、`findString(_:withOptions:)`、`PDFPage.selection(for:)` 和 `PDFSelection.numberOfTextRanges(on:)` 抽查可编译。已核验异步单词和多词查找、反向逐页通知、代理交付和取消。其余代理回调仍需单独核验。 |
| 3 | 批注、表单、目录与动作 | `PDFAnnotation.copy()` 已可编译。已接入阅读器常用批注键的读写。已验证 `PDFActionNamed` 链接和目录。已支持 `PDFAppearanceCharacteristics`。已验证 `PDFActionRemoteGoTo`、`PDFActionResetForm` 的保存重开。 |
| 4 | 视图与代理 | 已提供顶层原生 `PDFView(frame:)`、`PDFThumbnailView`、链接代理和页面覆盖视图。继续补代理其余回调及阅读器专用交互。 |
| 5 | 收齐其余公开接口 | 按清单补齐写入选项、权限、通知、常量、类型别名和其余平台特有声明。核查系统可用、已弃用及明确不可用的区别。签名和表单仅按 SDK 对外公开的调用约定验收。 |

### 兼容验收方法

1. 使用 [Swift 对照客户端](../../Tests/PDFAPIClient.swift) 和 [独立回归入口](../../Tests/run-pdf-independent.sh) 对同一段调用做双侧编译。仅单侧执行的扩展测试单列，不能据此判定两侧源码兼容。用 [独立 PDFCore 客户端](../../Tests/run-pdf-core.sh) 检查不引入视图层时的公开接口。
2. 对缺口逐项增加编译用例。以下为本次抽查中的最小示例，系统侧使用 `import PDFKit`，项目侧使用 `import PDFCore`。两侧使用相同的主线程查找调用。

```swift
@MainActor func startSearch(_ document: PDFDocument, query: String) {
    if document.isFinding { document.cancelFindString() }
    document.beginFindString(query, withOptions: [])
}
```

3. 分开记录“可编译”和“行为已核验”。对已实现的调用核对默认值、对象关系、返回结果、权限失败、保存重开及可取消操作。占位实现、固定空值或忽略参数不能作为行为通过的证据。以每个平台的公开声明清单和双侧编译结果判断源码兼容覆盖范围。

### 原生视图交接

导入 `PDFCore` 和 `PDFViewer` 后，顶层 `PDFView` 可由阅读器继承。原生入口在主执行器安装 Metal 页面驱动，按 `PDFDisplayMode.pageStops` 分组，只为视口创建绘制表面，为可见页提供 `PDFPageOverlayViewProvider` 生命周期回调。点和矩形转换由平台视图处理滚动、缩放、页面框和旋转。外部链接仅转交弱引用代理，不自动打开，命名动作执行页面、历史和缩放命令，查找、跳页及 macOS 打印请求转交代理。macOS 可通过 `pdfViewWillChangeScaleFactor(_:toScale:)` 调整手动及自动缩放。页面绘制后，`drawPagePost(_:to:)` 在视图坐标中绘制选区和自定义内容，调用方可重写并调用父类实现。

`rowSize(for:)` 返回应用当前缩放及页间距后的行尺寸。连续布局共享列宽，单页水平连续模式返回整行宽度。页面顺序、旋转或裁切框改变后调用 `layoutDocumentView()` 重算列宽。五页混合尺寸文档在两种方向、四种布局、封面、间距和缩放组合下与系统客户端逐行对照，覆盖 48 组行尺寸及适配比例。

macOS 的 `PDFAnnotation(dictionary:for:)` 接受类型化键或带斜杠的 PDF 键。有有效矩形和子类型时通过 `addAnnotation` 加入指定页面，遵守页面权限。基类 `init(bounds:)` 创建未指定类型的批注，按 SDK 头文件约定只允许首次通过 `.subtype` 赋值。本机系统版本允许再次改写类型，自研库不依赖这一行为。`mouseUpAction` 与 `action` 共享状态，`toolTip` 优先返回内容，其次使用 URL、页面标签或常见命名动作的英文说明。缺少页面标签时不生成空目标提示。

macOS 兼容使用 `NSGraphicsContext.current` 的 `PDFPage.draw(with:)`、`transformContext(for:)`、`PDFAnnotation.draw(with:)`、`PDFView.draw(_:)` 和 `drawPagePost(_:)`。显式上下文入口可调用只重写旧方法的 Swift 子类。调用期间临时绑定目标上下文，返回时恢复之前的 AppKit 上下文，页面变换仍作用于指定目标。无当前上下文时旧入口直接返回。页面和批注仍由已安装的 Metal 驱动绘制。

`PDFView.enableDataDetectors` 默认关闭。本机 macOS 的系统 PDFKit 实测开启后读回仍为关闭。自研视图开启后按需扫描允许复制的可见页，只接受符合现有链接规则的 HTTP 和 HTTPS 地址。按字符命中，原有批注优先，点击走批注通知及链接代理。临时目标仅由视图缓存，离开可见范围、换文档或关闭识别时释放，不进入 `PDFPage.annotations`、编辑历史、书库或保存结果。当前不自动激活电话、地址或日历事件。

macOS 的 `PDFView.acceptsDraggedFiles` 默认关闭，旧属性 `allowsDragging` 共用此开关。开启后接受允许复制的单个本地 PDF 文件（扩展名忽略大小写）。悬停只检查拖放信息，释放时才用 `PDFDocument(url:)` 读取，成功后通过 `document` 切换并清理旧导航和选区。读取失败保留原文档。关闭时保留宿主原有的拖放类型。此接口不负责询问是否保存，管理未保存编辑的宿主应自行控制开关。

锁定文档绑定到 `PDFView` 后，视图监听该文档的 `PDFDocumentDidUnlock`。成功解锁后在主线程重新布局并更新可见页及缩略图，换书或解绑后忽略旧文档的通知。macOS 的 `takePasswordFrom(_:)` 读取 `NSControl.stringValue` 调用文档解锁，权限仍由文档决定。旧操作 `takeBackgroundColorFrom(_:)` 支持颜色井和颜色面板，本机系统 PDFKit 实测对这两种发送者保持背景色不变。新代码直接设置 `backgroundColor`。

[原生视图客户端](../../Tests/PDFNativeViewClient.swift) 与系统 PDFKit 分别编译并验证页面坐标往返。独立侧另外检查封面双页、RTL、导航历史、选区、覆盖视图和旋转页的离屏 Metal 像素。iPad 只编译。尚未验证真实设备触摸、鼠标拖选或窗口合成。当前使用同步绘制，设置选区时立即刷新，未实现动画。宿主继续负责原阅读器交互和界面迁移。

`areaOfInterest(for:)` 和 `areaOfInterest(forMouse:)` 将视图坐标转回页面坐标。文字、图像与最上层可见批注可以同时命中。图像沿用阅读索引记录变换及裁切包围框，逆变换后检查单位方形，不持有解码像素。非矩形裁切和图像透明像素不做逐像素判断。复制受限时只提供页面及批注区域。文本控件的 `isActivatableTextField` 要求可见且可编辑。macOS 的 `setCursorFor(_:)` 按区域选择链接、控件、文字和便签光标。弹出窗口由宿主单独显示，页面本身不把弹窗字典当作命中区域。

### 原生缩略图交接

`PDFThumbnailView.pdfView` 弱引用主视图，选中当前物理页并在导航后滚动到该页。默认缩略图为 80 × 100 点。只为可见行或列保留图像，复用主视图已注册的 Metal 驱动和 `PDFPage.thumbnail(of:for:)`。通过 `annotationsChanged(on:)` 更新对应页的缩略图，即使该页当前不在主视口内。更换文档、页序或显示框后重新生成可见项。

macOS 默认单列，`maximumNumberOfColumns = 0` 自动适配可用宽度。可选的 Shift 连选、Command 切换选中和拖动重排沿用页面对象身份。拖动只在允许组装文档时调用 `applyPageOrder`，成功后发送 `.PDFThumbnailViewDocumentEdited`，保存由调用方负责。macOS 对照客户端验证属性、翻页联动，独立侧还模拟点击、多选、拖动、保存重开及非当前页的批注增删。iPad 支持横排、竖排和 `contentInset`，仅做编译验证。

### 选区、字形簇与引用范围

`PDFTextCluster.utf8` 用于阅读引擎，`@_spi(PDFRendering)` 的 `utf16` 对应同一字形簇在 `PDFPage.string` 中的范围。两者都计入前面推断出的空格与换行，分隔符本身没有字形。合并组合附标时同步合并两个范围。使用当前每页 4 MiB 文本和 50,000 个字形上限，把三组下标以 32 位整数存储，对外仍提供 `Range<Int>`。提高上限时须同步检查存储宽度。

`characterBounds(at:)`、`PDFSelection.bounds(for:)`、高亮和引用按有序范围二分定位。连字或 ActualText 的一部分可以单独引用，其区域仍覆盖完整字形。引用两端须落在 Unicode 标量边界，拒绝截断 UTF-16 代理对。四种页面旋转、分段选区和偏移裁切框由 [ProgramTests](../MVG/Tests/PDFCoreTests/ProgramTests.swift) 覆盖。

### 视图图像采样、阴影与背景

`PDFView.interpolationQuality` 默认为 `.high`。视图在同步绘制范围内传递采样等级。PDFCore 在解释页面和批注图像时读取设置，打印和无目标像素尺寸的语义解析不采用视图设置。原本要求最近邻的 PDF 图像保持硬边。`.none` 禁用普通图像和模板图像的插值。`.low` 和 `.high` 在放大时使用 Metal 线性采样，满足预缩小条件的大图分别采用标准和高质量的 vImage 重采样。不会把最终页面位图再整体模糊。比较采样特征，未要求 Metal 的滤波核逐像素复现系统 PDFKit。

`pageShadowsEnabled` 默认开启。阴影绘制在页面内容裁剪前，切换只重绘视口，保持页面框、缩放和命中坐标不变。macOS 视图默认使用 `NSColor.underPageBackgroundColor`，缩略图默认透明。iPad 使用系统灰色页面背景和透明滚动层，缩略图背景允许为空。两端同一 Swift 客户端均编译，iPad 未做运行验证。

macOS 回归对照 2×2 黑白图放大后的硬边和灰阶过渡，独立客户端另测 512×512 条纹图缩小、视图之间的采样隔离、直接绘制、阴影开关前后的边缘像素和页面位置。

iPad 通过 `view.isFindInteractionEnabled = true` 启用系统查找面板，用 `view.findInteraction.presentFindNavigator(showingReplace: false)` 打开。查找会话独立于文档代理的异步搜索，不改宿主的 `currentSelection` 和 `highlightedSelections`。主线程按页让出执行权，使用 UTF-16 范围保存结果，支持包含、词首、整词和正反向循环。仅在绘制对应页时生成高亮选区。查询更换、文档切换、关闭面板或禁用交互会清理结果。遵循文档复制权限，不支持跨页合并匹配或替换文字。独立 macOS 客户端验证匹配与导航逻辑，iPad 仅做 Release 构建和调用编译，面板交互仍待设备验证。

iPad 的 `PDFView.isUsingPageViewController` 和 `usePageViewController(_:withViewOptions:)` 支持旧阅读器切回自管翻页。启用后由 UIKit 的 `UIPageViewController` 按 `displayDirection` 单页滚动，横排遵循 `displaysRTL`，可传入 `UIPageViewController.OptionsKey.interPageSpacing`。原 `displayMode` 保留，关闭后按该模式恢复布局。相邻页仅绘制页面预览，交互画布和宿主叠层在翻页完成后切换，取消手势不写导航历史。iPad 仅验证 Release 编译及双客户端调用签名，手势、过渡画面及控制器生命周期尚未在设备上验证。

### 从平台图像创建页面

`PDFPage(image:)` 使用平台图像的点尺寸。`PDFPage(image:options:)` 在未指定 `.mediaBox` 时使用方向校正后的像素尺寸。macOS 系统对照用同一张 80×40 像素、40×20 点的图像确认了两个入口的差异。iPad 编译相同调用，未运行实机对照。平台输入为 `NSImage` 或能提供 `CGImage` 的 `UIImage`。不支持仅有 CIImage 或符号表示且不能取得位图的 UIImage。

`PDFPage.ImageInitializationOption` 接收以下四个选项。

| 选项 | 行为 |
| --- | --- |
| `.mediaBox` | 接收正宽高的矩形，保存时保留非零原点。图像按比例居中，超出页面时缩小。 |
| `.rotation` | 整数度数，必须是 90 的倍数。图像逆时针旋转，页面 `/Rotate` 保留给后续编辑。 |
| `.upscaleIfSmaller` | 显式允许小图按比例放大，默认关闭。 |
| `.compressionQuality` | 取值 0 到 1。省略或传 1 时 RGB 无损压缩，其余值由平台 JPEG 编码器处理。透明度始终单独无损保存。 |

由 PDFCore 写入图像对象、软蒙版、内容流和页面字典。复用图像印章的 sRGB 样本转换，采用页面解释器的图像预算，单边小于 65536 像素，总量不超过 64 × 1024 × 1024 像素。编码期间需完整展开像素。非法角度或质量返回 nil，避免系统初始化器可能抛出的异常。系统输出有时使用不同的压缩格式，并可能将页面原点归零。测试核对显示与重新编辑，未要求文件字节相同。

macOS 客户端双向重开七页样本并检查四种方向、放大与缩小后的像素。qpdf 校验尺寸、过滤器和软蒙版。另测偏移页面框、批注重开、复制、负角度、4097 像素宽图像及无效选项。

### 批注字典与按下外观

`PDFAnnotation` 支持 `NSSecureCoding` 键控归档。自研归档保存常用属性字典和只含当前批注及其弹窗的单页 PDF。解档得到未绑定页面的独立批注，可用 `addAnnotation(_:)` 加入目标页。归档要求允许复制、源文档未加密，且批注能独立写入空白页。不会把源书正文、同页其他批注或指向原页的编辑历史一起归档。未验证依赖原文档目标的链接、表单动作或第三方子类的额外属性。

导入系统旧归档时在当前解码器分别映射 `PDFAnnotation` 和 `PDFBorder` 类名。macOS 已对照方框、圆形和便签的常用属性。系统私有归档中的复杂外观未承诺互通。自研归档另测弹窗、引线、压感笔迹、签名与图章状态，保存重开后仍可编辑。

`PDFBorder` 支持 `NSSecureCoding` 键控归档。读取系统旧归档时在当前解码器调用 `reader.setClass(PDFBorder.self, forClassName: "PDFBorder")`，避免全局类名冲突。保留线宽、样式和数值虚线数组，拒绝非有限或负数长度、布尔值及未知样式。此处只验证系统归档导入及自研库安全归档往返。

`PDFBorder.draw(in:)` 使用平台当前图形上下文，按当前变换对齐外框后向内描边。macOS 系统对照覆盖五种样式、三档缩放及六种线宽，共 90 组像素比较。直接调用使用上下文的描边颜色和虚线设置。PDF 批注外观依旧使用 PDF 用户坐标下的边框样式和线宽，页面绘制继续走 Metal。iPad 仅验证编译。

`PDFBorderKey.lineWidth`、`.style`、`.dashPattern` 与 `W`、`S`、`D` 可互换查询 `borderKeyValues`。批注字典键使用带斜杠的原始值。`PDFAnnotationKey.lineEndingStyles` 支持 Line、PolyLine 的两个 `PDFAnnotationLineEndingStyle` 或字符串，并与 `startLineStyle`、`endLineStyle` 同步。通过 Foundation 字典接口读取时可转换为两种数组。

链接和表单控件支持 `PDFAnnotationKey.highlightingMode`，取值为 `PDFAnnotationHighlightingMode` 或对应名称。`.none` 保留原图，`.invert` 使用差值混合反转矩形内颜色，`.outline` 仅反转宽一个 PDF 用户单位的内侧轮廓。`.push` 和未指定模式沿用原逻辑，优先显示当前状态的 `/AP /D`，缺失时用半透明蓝色提示。实际边框宽度、透明背景和独立叠加层与系统按下效果仍需逐项对照。

`/H` 保存到批注字典。`isHighlighted` 只在屏幕上生效。原值回填保持文件字节不变。测试用旋转按钮核对中心和边缘像素，使用 qpdf 检查初次保存和编辑后的 `/H`、`/MK` 及三种外观流，再由系统 PDFKit 读取两份文件。

### 视图命中、复制与打印

`PDFView` 使用 SDK 的四个通知名称。macOS 按下可见批注时发送 `PDFViewAnnotationWillHit`，在同一批注内松开后、执行动作前发送 `PDFViewAnnotationHit`。拖出后在外面松开或切换文档会取消命中。iPad 轻点时依次发送，当前仅验证编译。两条通知的对象均为视图，项目在 `userInfo` 中用 `PDFAnnotation` 和 `PDFPage` 字符串键提供目标。观察者可同步关闭文档，此时不再执行旧动作。系统 PDFKit 离屏点击探针没有收到这两条通知，触发顺序和附带信息仅验证了自研行为。

复制或打印被权限拒绝时分别发送 `PDFViewCopyPermission` 和 `PDFViewPrintPermission`，拒绝后不写入剪贴板、不提交打印作业。macOS 的 `printView(_:)` 和两个 `print(with:autoRotate:)`、`print(with:autoRotate:pageScaling:)` 重载通过文档打印操作处理页范围、旋转、缩放和代理标题。省略缩放参数等同 `.pageScaleNone`。命名打印动作仅在权限允许时交给代理。回归测试检查加密文档的四个拒绝入口和默认缩放转发，未向打印机发送作业。

### 页面子类与解锁通知

`PDFDocument.pageClass` 返回默认的 `PDFPage.self`。在主线程首次读取未缓存页面时，文档调用弱代理的 `classForPage()`。子类可重写 `draw(with:to:)` 并通过 `super` 绘制正文及批注。代理返回无关类型时使用默认页。已缓存页面保持原对象。创建中递归请求同一页或代理更换了文档修订时，本次请求返回空值。子类初始化时使用独立空白页，返回后才绑定源页，初始化器中写入的临时批注不会导入文档。

`unlock(withPassword:)` 仅在从锁定转为可读后发出一次 `Notification.Name.PDFDocumentDidUnlock`，对象为当前文档。主线程同步调用代理的 `documentDidUnlock(_:)`。错误密码和重复解锁不触发通知。后台独立读取使用默认页并在调用线程发出解锁通知，不跨线程调用主执行器代理。需要自定义页面时，应在主执行器设置代理并首次读取。

### 导入批注的子类代理

macOS 的 [旧式批注子类](Sources/PDFCore/LegacyAnnotation.swift) 覆盖圆形、矩形、直线、墨迹、文本标记、便签、自由文本、链接、弹窗、图章、文本框、按钮和选择框。`init(bounds:)` 根据子类设定类型，旧式方法与 `PDFAnnotation` 属性共享存储、坐标和写出路径。没有注册代理时仍使用统一的 `PDFAnnotation`。旧代理 `class(forAnnotationClass:)` 可返回自定义批注类，参数是对应的旧式类，未映射类型传入基类。两种代理并存时优先采用 `class(forAnnotationType:)` 返回的具体子类，返回基类时再询问旧代理。

表单的现代代理收到 `Widget`。旧代理按本地或继承的 `/FT` 分派到 `PDFAnnotationTextWidget`、`PDFAnnotationButtonWidget` 和 `PDFAnnotationChoiceWidget`，签名等其他类型仍传基类。复选框读取兼容系统旧类写出的字符串 `/V (Yes)`，写出使用名称 `/V /Yes`。双向重开检查字段值、多行标志、长度上限、选项和勾选状态。

文本框、选择框和按钮标题按字段、父字段和 AcroForm 默认值解析 `/DA`、`/Q` 与 `/DR/Font`。修改字色保留原字体资源名和自动字号，回填原值不重建外观。新字体分配独立资源名。标准拉丁字体使用 PDF 内置字体，其他字体以 Helvetica 作为可编辑的替代字体，在 `/SynomancerFont` 保留原名，外观流使用本机可用字体生成轮廓。其他软件重新生成外观时可能替换字体。旧式富文本赋值取纯文本及首字符的字体、颜色，不保留多段样式。按钮标题居中，列表选中行保留高亮配色。

双向重开测试保留系统 PDFKit 生成的原始参考文件。本机系统写出的自由文本字体流可能只有 `/Length1`，qpdf 会报告缺失 `/Length`。自研输出单独执行 qpdf 结构检查。

在主执行器上，首次读取 `page.annotations` 或首次显示批注时，`PDFDocumentDelegate.class(forAnnotationType:)` 按 PDF 的 `/Annots` 顺序逐条接收没有斜杠的类型名，例如 `Circle`。返回 `PDFAnnotation` 子类，或返回 `PDFAnnotation.self` 使用原生模型。返回无关类型使用默认批注类。载入期间递归访问同页批注得到空数组，载入结束后读取缓存。设置代理不会替换已创建的对象。直接添加的批注保持实例和类型。

`PDFAnnotation.init(bounds:forType:withProperties:)` 标为 `required`。只重写绘制的子类自动继承该初始化器。自行声明指定初始化器的子类还需实现该初始化器和 `required init?(coder:)`。导入时先以未旋转用户空间的矩形和类型创建实例，再装载源字典及外观，初始化时 `page` 尚未绑定。

Metal 预览先批量绘制第一个自定义批注之前的内容，之后按数组顺序单独绘制可见批注。重写 `draw(with:in:)` 时可调用 `super` 显示原外观。留空不会透出该批注的原始外观。删除前序批注后按预览快照重算位置。屏幕重写不写入文件，需持久化时使用原生批注样式或外观接口。四个旋转角度下对照三条共享外观的重叠批注，并验证删除、保存及重开。后台读取及未设置代理的文档沿用默认批注类。

整页绘制和命中测试遵守 `shouldDisplay`。阅读器将托管批注设为 `shouldDisplay = false` 后，可在前景显式调用 `PDFAnnotation.draw(with:in:)` 绘制一次。该调用仅在单独绘制时忽略 `NoView`，仍检查 `Hidden`、`Invisible`、图层和弹窗状态。它不修改批注标志或保存内容。页面分块、拖动时按索引筛选的图层和打印继续沿用各自的可见性规则。

### 异步搜索交接

`PDFDocument` 的 `beginFindString`、`beginFindStrings`、`isFinding`、`cancelFindString` 和弱引用 `delegate` 在主执行器使用。非加密文件由独立 actor 读取同一修订的页面，首个命中时将解码结果放入该修订的四页缓存。加密文档逐页使用已解锁的会话，不另存密码。换页序、换修订、取消或重启后停止交付旧结果。启动新搜索时先结束旧搜索。

每页使用从零开始的 `PDFDocumentPageIndexKey`。反向搜索倒序访问页面，页内按输入关键词顺序搜索。代理实现 `didMatchString` 时独占命中回调，否则通过 `.PDFDocumentDidFindMatch` 的 `PDFDocumentFoundSelectionKey` 交付当前文档的选区。结束通知发出前清除 `isFinding`。系统样例行尾词的范围可包含换行，PDFCore 的 UTF-16 范围只包含命中文字。此接口按页搜索，跨页检索沿用阅读器现有索引。

### 独立绘制问题记录

在 `dfc86154` 的隔离诊断构建中，按文件逐页调用 `PDFMetalDocument.pageImage(page:width:)`，宽度 1,224 像素，含屏幕批注。14 份样书共 4,721 页，4,720 页返回图像，唯一失败为 466 页版《缠浪分析.pdf》第 150 页的 `capacityExceeded`。三份各 6 页的带批注版本均完成。这里只核对图像返回和尺寸，未逐页核对视觉正确性。

该页主内容流只有 581 字节，引用 `/Fm88`。在 [Metal 分配计划](../MVG/Sources/MVG/MetalWork.swift) 中，输出纹理计 8.75 MiB，1,402 个中间表面合计预估 831.33 MiB，首个方案总计 846.75 MiB，超过 512 MiB 默认 GPU 预算。该值是提交前预估，不能当作实测常驻内存。此例未触发解释器指令上限。

同一页在 1,224 × 1,732 像素网格上按 512 像素边长调用 `render(page:pixels:region:)`，12 块全部返回，MVG 统计的 GPU 峰值约 79.87 MiB。后续绘制工作先验证中间纹理复用、分块拼接与整页像素一致性，再处理合成页中空图形状态和指令计数。该项独立于 Swift 接口兼容验收。

## 从文档修订到显示帧

会话串行管理原件与变更，快照固定修订、页面身份、原生文本投影和批注数据。布局先按裁切盒与旋转得到显示尺寸，再组合单页或双页。每页各自保留 PDF 用户空间到页组、页组到视口的变换。混排时两页共用缩放基准，短页垂直居中。页缝在设备空间确定一次，不能由左右两页独立舍入。命中按相反顺序变换，页缝和页外背景不投影到最近一页。

### 预渲染与换向

将页内容、批注外观和瞬时交互分开管理。底页复用需要核对文档、页身份、内容修订、裁切、旋转、有效像素尺寸及颜色环境。批注层额外检查外观修订，移动时同时失效旧框与新框。编辑器和选择手柄由原生交互层管理，重放时避免重复画出同一标记。保存或替换页面后重新核对文本、搜索和批注索引，不能只按页码命中。

可见组优先。按速度与渲染耗时估计前方所需覆盖距离，再用缓存和在途预算限制预热页数。保留最近反向组，换向时先撤销远端预取。快速滚动的中间页可使用预览，停稳后按最终质量重建。键盘与跳转直接要求最终质量。双页中只有一页就绪时不能把另一页的旧纹理拼入新组。相同请求合并，单个等待者取消不能释放其他消费者仍在使用的资源。

### 画布与资源回收

准备、编码、提交、GPU 完成和实际显示分别计时。提交前校验请求与画布，提交后即使被新请求取代也保留在途资源。显示回调再核对代次，过期结果只完成回收。只有当前组确认呈现后才更新可见状态。无法取得 drawable 时避免忙等，画布卸载和取消均须结束请求。Metal 负责页面显示，PDFKit 承接原生交互，不并行显示第二份正文。

内存压力下先释放无租约预热项，仍不足时减少新工作。共享纹理按实际分配计一次。将滚动帧间隔与间歇翻页延迟分开报告，附设备、刷新率、页面倍率、窗口数和缓存状态。120 Hz 下 8.33 ms 是连续呈现的参考间隔，不能据单页解码时间推断屏幕刷新率。

## 独立 PDF 引擎与 MVG 绘制

**状态**　宿主通过 PDFViewer 打开、搜索、选择、批注和编辑 PDF，PDFRenderer 使用 MVG 绘制，PDFCore 通过 PDFObjectStore 读取页面及资源，已移除借用 CGPDF 句柄的入口。PDF 包的源码和单元测试均可脱离 PDFKit 编译。旧版视图布局、翻页缓冲和结构化选区的 [PDFKit 对照适配器](../../Tests/PDFKitAdapters) 只由独立测试脚本编入对照程序。[独立回归](../../Tests/run-pdf-independent.sh) 检查源码导入，[宿主检查](../../Tests/check-pdf-host.sh) 验证实际编译的文件和应用二进制。下文保留原分阶段设计。

### 产品边界与组装

沿用 [PDF 包](Package.swift) 与上面的页组调度。下列名称描述目标职责，只有已发布产品可在当前工程导入。文档内部先按源目录分工，有独立编译或隔离平台依赖的需要时才拆 target。

| 组件 | 输入与输出 | 约束 |
| --- | --- | --- |
| PDFCore、PDFDocument | 从 PDFSource 读取对象，PDFSession 发布不可变 PDFSnapshot | 核心维护页树、资源、权限、修订和预算，不持有视图或 GPU 对象 |
| PDFAppleDecoder、PDFNativeDecoder | 把同一页的内容流、资源和字典解成有类型的操作数与事件 | 前者隔离 CGPDF，后者直接解析字节。二者共用解释与诊断规则 |
| PDFInterpreter、PDFFonts | 消费事件，生成有序页面命令、资源表和字形记录 | 只依赖文档值与 GraphicsCore。解析器不接收绘制回调 |
| PDFText、PDFSearch | 从字形记录、结构树和 OCR 区域生成 PDFPageText、命中与选区 | 不访问纹理，不通过图像识别替代已有文本 |
| PDFAnnotation、PDFEditing、PDFWriter | 管理外观、变更事务、版本及导出 | 不从像素重建源文件或可编辑内容 |
| PDFFrameRendering、PDFMetalRenderer | 验证帧请求并管理现有 Quartz 底图及 Metal 呈现 | 保留不含 MVG 的独立构建，作为迁移期对照 |
| PDFRenderer | 将页面命令录入 MVGRecorder，编译、分块重放至 Metal | MVG 包的独立目标，依赖 PDFCore、GraphicsCore 和 MVG。禁止反向依赖 |
| PDFViewer、PDFKitInteraction | 前者按视口自行命中和管理手势，后者在过渡期连接 PDFView | 宿主在主线程选择一个交互实现，正文只呈现一次 |

[九包接口契约](../GraphicsContracts.md)要求现有 PDF Metal 客户端在没有 MVG 的目录里通过编译。PDF 包提供独立的 PDFCore。MVG 包中的 PDFRenderer 依赖 PDFCore 和 MVG，PDFViewer 在此基础上提供 AppKit 和 UIKit 原生视图。PDFFrameRendering 是独立帧请求的契约名称。

宿主在启动场景前调用 `PDFMetalDocument.installPageDrawing()`，让同步的 `PDFPage.draw(with:to:)`、缩略图和页面预览使用 PDFRenderer。注册时不创建设备，绘制时才请求 Metal 资源。渲染器按显示框解释当前页，包含尚未保存的批注修改。关闭批注显示时读取原页正文。绘制失败时不重试系统绘制。仅链接 PDFCore、没有安装绘制器的独立客户端保留原有 CGContext 兼容实现。打印的矢量输出有单独的处理路径。

### 一页只解释一次

1. 宿主固定源文件版本。会话解析继承的 Resources、MediaBox、CropBox、Rotate 与页面 UserUnit，生成页键和坐标变换。禁止按路径或页码跨修订复用。
2. 首阶段从 [结构化选区扫描器](../../Tests/PDFKitAdapters/PDFTaggedSelection.swift) 提取通用操作数读取逻辑。每次扫描独占 CGPDFDocument、操作表和回调状态。数组形式的 Contents 按顺序共享图形状态。所有借用的字符串、字典和流在离开解码器前复制或转换成资源引用。扫描失败、无法确认完整消费或遇到未知绘制操作时，丢弃未完成结果。
3. 解释器按绘制顺序产生页面命令。每条命令带源流、操作序号、嵌套调用路径与保守包围盒。资源身份包含文件修订、对象号、代号和资源作用域。直接对象使用所属字典及局部序号。多次调用同一 Form 可共享资源，仍分别记录变换和文本位置。
4. 冻结页面结果后，文字索引和绘制列表各自延迟生成。文本提取无需 Metal 设备。页面结果不含 PDFPage、PDFSelection、CGContext 或 MTLTexture。并发请求合并，最后一个消费者退出后才能取消尚未提交的工作。
5. 适配器以 [MVGRecorder](../MVG/Sources/MVG/Recorder.swift) 录制路径、图片、字形和子列表，交给 [MVGRenderer](../MVG/Sources/MVG/PageRenderer.swift) 编译。帧只引用同修订的底页、批注外观和瞬时叠层。可见瓦片直接交给呈现器，禁止整页先画成位图再作为 MVG 的唯一图片命令。系统对照帧不进入正式输出。

### 页面命令与资源交接

首阶段按下表定义跨包数据，名称用于讨论。由文档端构造并校验，适配器只读，应用不拼装页键或资源引用。

| 值 | 必需信息 | 消费者 |
| --- | --- | --- |
| PageProgram | 页键、解释策略版本、页空间边界、命令序列、资源表、文本记录、能力清单和占用字节 | 录制器与文字索引 |
| PDFPaintCommand | 状态入栈与出栈、变换、裁剪、路径填充与描边、图片、定位字形、Form 调用。每条命令带来源，绘制命令带边界 | 录制器按给定顺序消费，不按材质跨层重排 |
| PDFGlyphRecord | 内容流与调用实例、原始码区间、字体与字形、局部到页变换、推进量、逻辑映射、可见性 | 绘制、命中、复制和辅助功能 |
| PDFResourceLease | 修订内的资源标识、不可变字节或只读提供者、预算归属、最后一次使用的完成信号 | 解码、录制和 GPU 在途任务 |
| PDFCapabilityIssue | 页键、调用路径、资源或操作序号、原因和受影响的能力 | 宿主判断能否显示、提取或导出，按冻结错误分类返回 |

绘制、文字和写回能力分别判定。缺少 ToUnicode 但字形映射完整时允许显示，受影响的文字范围不能冒充已正确提取。可显示但无法安全重写的文档以只读方式打开。资源表未完成校验、绘制状态栈不平衡或可见内容缺失时，禁止发布成功帧。保存失败仍保留原修订和可重试的变更记录。

### 内容流与首阶段支持范围

每个页面维护图形状态栈、当前路径、待提交裁剪、文本矩阵和文本行矩阵。保存与恢复图形状态时不复制当前路径。路径分段应用构造当时的 CTM，描边使用绘制时的线宽和变换。裁剪在路径结束时生效，不能提前裁掉同一操作绘制的笔画。Form 有独立栈边界、矩阵、BBox 裁剪和资源解析上下文，返回时不得污染父流。

| 内容 | 首阶段可验证子集 | 后续扩展或显式拒绝 |
| --- | --- | --- |
| 状态与路径 | `q Q cm`、`m l c v y h re`、填充与描边组合、`W W* n`、线宽、端点、连接、虚线、两种填充规则 | 发丝线按设备空间定义，未验证的非均匀描边、奇异矩阵不得近似 |
| 颜色与图像 | DeviceGray、DeviceRGB、受支持的 8 位图像 XObject、Decode 与 Interpolate、无透明组的 Form | CMYK、ICC、专色、图案、渐变、软蒙版、内联图像、透明组及叠印逐项验收 |
| 文字 | `BT ET Tf Tm Td TD T* Tj TJ`、两种引号操作、字符距、词距、水平缩放、基线偏移、实心填充与不可见文字 | 描边、文字裁剪、竖排、Type 3 字形程序和复杂字体逐类接入 |
| 文档语义 | 页面标签、链接目标、标记内容栈、MCID、ActualText 与可解码的批注外观 | 可选内容、动态表单、富媒体和未知外观需独立能力检查 |

首阶段只接收可证明完整的页面。CGPDF 回调若不能枚举未知操作符，先以覆盖全部输入的受限词法扫描验证指令和参数边界，无法验证的页不得标记为支持。不能仅凭扫描器返回成功就忽略未知指令。扩展支持范围时同时增加正例、拒绝样本和资源超限用例。

### 字形绘制与文本语义

PDF 已固定字形位置。简单字体按编码和 Differences 定位字形，复合字体按 CMap 的变长码空间读取字符码，再由 CID、CIDToGIDMap 或字体自身映射找到字形。首批覆盖可验证的嵌入 TrueType 简单字体和 Identity-H 的 CIDFontType2。后续补充 Type 1、CFF、竖排 W2 与 DW2、Type 3。字体缺失时只允许记录明确的替代策略，严格模式拒绝不可忠实还原的页面。

- **绘制**　使用原始字形编号、FontMatrix、字号、文本矩阵、字距和 `TJ` 调整生成定位字形。以 GraphicsCore 的 FontResources 取得字形轮廓。可复用 GraphicsCoreHB 的字体服务，不对存量 PDF 正文重新塑形、换行或应用 EPUB 基线吸附。保留旋转、斜切和分数位置。新写入的文字才按作者输入塑形。
- **提取**　为同一条绘制记录保存字符码字节范围、字形编号、变换、四边形、可选轮廓和逻辑区间。ActualText 按标记作用域替换一次，其次使用 ToUnicode，再使用有依据的编码映射。不可逆时保留可见字形并标记映射缺失，不能把字形编号当 Unicode。不可见文字可参与检索，不产生可见墨迹。
- **交互**　结构树可用时优先恢复阅读顺序，否则按栏、行和书写方向分组。逻辑文本使用页内 UTF-8 源域，经 TextProjection 映射回原始记录。跨行、跨页命中返回有序的页键与局部范围。多字连字和组合附标按字素扩展，重复绘制的阴影去重。搜索和拖选共享几何，旋转文字使用四边形，有可靠轮廓时可精细高亮。OCR 只补缺失区域，识别版本参与索引键。

### 渲染选择与故障处理

通过宿主装配解码器、呈现器和交互宿主，排版内容在切换时保持同一修订。首阶段默认保留现有路径，MVG 由显式设置开启。记录用户选择、实际后端、失败页键、操作序号和错误分类，不记录正文或文件密码。

| 选择 | 行为 |
| --- | --- |
| 现有 Quartz + Metal | 继续使用现有页面栅格化与 Metal 呈现，作为兼容和测试基线 |
| 严格 MVG | 只允许 MVG 重放。缺少能力时报告页及原因，测试中禁止调用 `drawPDFPage`、PDFKit 页面绘制和 Core Text |
| 自动选择（后续） | 仅在用户允许兼容路径且预检确认特性不支持时整组选择现有呈现器。切换前重新生成请求代次，不在同一组混画两种底页 |

取消、权限拒绝、格式损坏、预算不足或设备不可用均不触发兼容重试。解码与录制在私有状态完成，失败不得发布部分页面。请求代次变化时释放未提交资源，已提交资源保留至 GPU 完成。切换时以页键和页内锚点恢复缩放与选区，禁止把旧视图的像素坐标直接传给新画布。

### 缓存与坐标一致性

统一使用冻结契约中的 `userToPage` 和 `pageToView`。按内容局部变换、PDF 用户空间、左上原点页空间、视口、设备像素的顺序变换，最后减去瓦片的整数像素原点。相邻瓦片使用全页同一采样相位，带滤镜的内容预留采样边界后再裁切。输入按反向变换命中，屏幕与导出分别处理设备倍率。

| 对象 | 缓存键与失效 |
| --- | --- |
| 页面命令与文字索引 | 页键、解释器版本、资源修订、可选内容配置；文字索引另计提取策略和 OCR 版本 |
| 编译列表与字形 | 页面命令身份、编译选项、设备；字形另计字体实例、字形编号、线性变换、相位和抗锯齿模式 |
| 底页瓦片 | 页面内容身份、有效变换、整数像素范围、质量、颜色环境和后端。实现未证明跨版本等价时按修订失效 |
| 批注与瞬时叠层 | 批注外观修订、选区或高亮修订。只重绘新旧影响范围的并集，翻页和缩放重新投影 |

光栅缓存、字形图集、图像解码和在途纹理遵守同一画布预算，按物理分配去重。解码前检查尺寸乘法、解压后字节上限、页树和 Form 递归深度、对象数量、路径段数与执行步数。循环引用按当前调用链检测，不能禁止合法重复引用。单页失败不得使后续页复用半成品。

### 移除 PDFKit 与系统解析器

先将 Reader 中的 PDFDocument、PDFPage、PDFSelection、PDFAnnotation 和 PDFView 限制在 Apple 适配层。以页键、文字范围、批注身份和修订代替跨层原生对象。PDFViewer 接管拖选、键盘导航、缩放、链接命中、辅助功能和编辑手柄。翻译、朗读、引用、打印、OCR、SwiftTextPDF 也须迁移，单个阅读视图通过测试不能代表整个应用已移除 PDFKit。

自研解码器沿用同一事件边界，按需解析文件尾、交叉引用表或流、增量修订链、对象流、页树和过滤器。分别测试短读、损坏对象、异常压缩比和资源环。受保护文档只经已授权的标准解密实现访问，权限不明确时拒绝读取或写回。链接需要用户动作，禁止执行嵌入脚本、启动程序或自动访问外部资源。

PDFWriter 从对象及变更记录导出。普通批注和旋转先支持副本保存，保留未知字典、原始内容流和资源引用。新批注同时写入标准几何与外观流。生成临时文件并重开验证后由宿主原子替换。增量保存、签名保留和正文编辑分别评审。涉及脱敏时禁止仅覆盖内容或追加增量，须完整重写并验证旧内容不可恢复，未实现前拒绝导出。

## 分阶段验收

| 阶段 | 交付与退出条件 |
| --- | --- |
| P0 基线 | 固定同一源修订、页键、裁切、倍率、颜色和批注。保存系统输出、文字及资源统计，区分现有代码和冻结目标 |
| P1 直接绘制 | CGPDF 适配器、页面命令、PDFRenderer、两种后端切换。严格模式覆盖首阶段矩阵，未支持项可定位，旧 Metal 客户端在没有 MVG 的目录仍可编译 |
| P2 独立阅读 | 文字索引、搜索、跨页选择、批注、表单和 PDFViewer 逐项对齐。移除 PDFKitInteraction 依赖后，独立阅读客户端不导入或链接 PDFKit，仍可使用 CGPDF |
| P3 独立解码 | 同一批文档用两套解码器比较页树、资源、文字映射和绘制结果。独立客户端在移除 Apple 解码适配器后不引用 CGPDF 解析和 Quartz 页面栅格化入口 |
| P4 独立写回 | 保存与重开、未知对象保留、批注外观、权限和失败原子性通过验证。全部宿主调用点迁移后再删除旧适配器，单独审查应用及扩展的链接清单 |

### 第一阶段实施顺序

1. 先从 PDF 包拆出不导入 PDFKit 的值类型和帧协议。用同一请求运行现有呈现器与测试用空呈现器，验证取消、画布代次和资源归还。保持现有应用入口可用。
2. 使用一份带偏移裁切、旋转和嵌套 Form 的最小 PDF 验证路径及图片。检查录制结果确实含路径与源图片，整页与分块分别重放。另构造一页含不支持的软蒙版，断言失败位置与零发布。
3. 加入同一行包含 `TJ` 微调、嵌入字体、连字和不可见文本的样本。对照已知字形原点、文本源区间和搜索几何。重放时不得重新断行或重复绘制识别层。
4. 在阅读器接入严格 MVG 选项。通过双页中仅一页不支持、切换期间旧帧晚到、缩放后跨页选区和连续高亮开关四类场景后，再评审自动选择。保留显式后端开关用于复现。

### 验证矩阵

沿用 [PDF 渲染测试入口](../../Tests/run-pdf-rendering-tests.sh)与 [Metal 阅读器测试](../../Tests/ReaderPDFMetalTests.swift)，新增严格客户端和独立解析样本。下列矩阵覆盖完整迁移，P0、P1 实测范围见实施进展。

- **图像**　用解析几何已知的合成页、英文与中文书、阿拉伯语连字、竖排、扫描件和复杂矢量页，对比 1×、2×、3× 及分数缩放。分别报告平均通道误差、超差像素比例和最差页局部图。预先固定各类样本阈值，沿用已有断言。相同后端同一帧重复绘制、整数原点分块拼接与整页输出逐字节比对，高亮切换要求影响范围外零变化。
- **语义**　校验已知字串、连字与源范围、旋转裁切坐标往返、跨页选区、批注保存重开和文字可搜索性。对同一页校验内容流顺序与阅读顺序各自的映射。严格测试统计原生页面绘制及替代后端调用次数，均须为零。
- **性能**　分别测量解析、录制、编译、GPU、实际呈现，记录冷启动与热缓存、连续滚动、反向翻页、三窗口、内存压力和取消。按设备列出 P50/P95、丢帧、内存及纹理峰值。与同设备基线比较，未完成覆盖和性能评审前不改变默认后端。
- **构建**　分别编译兼容客户端、严格 MVG 客户端、无 PDFKit 客户端和无 Apple 解码器客户端。检查直接依赖、未定义符号及运行时调用计数。核心不引入 EBook、SwiftMarkdown 或 UI 框架。测试工具可单独用 PDFKit 交叉验证导出文件。

## 冻结接口

### 文档与坐标

```swift
// Module: PDF
import GraphicsCore

public enum PDFError: Error {
    case malformed, protectedDocument, unsupported, denied, invalidPage, invalidGeometry
    case staleRevision, wrongDocument, limitExceeded, closed, unavailable
}
public protocol PDFSource: Sendable {
    var identity: String { get }
    var revision: String { get }
    var byteCount: Int { get }
    func read(_ bytes: Range<Int>) async throws -> [UInt8]
}
public struct PDFPageKey: Hashable, Sendable {
    public let document, revision: String
    public let index: Int
}
public struct PDFPageInfo: Sendable {
    public let key: PDFPageKey
    public let crop: Rect2D
    public let rotation: Int
    public let size: Size2D
    public let userToPage: Affine2D
}
public enum PDFColumns: Sendable { case single, paired(coverAlone: Bool) }
public struct PDFPlacement: Sendable {
    public let page: PDFPageInfo
    public let pageToView: Affine2D
}
public struct PDFViewport: Sendable {
    public let placements: [PDFPlacement]
    public let size: Size2D
    public let scale: Double
    public let generation: UInt64
}
public enum PDFLineOrigin: Sendable { case native, recognized(regionID: String) }
public struct PDFTextLine: Sendable {
    public let range: TextRange
    public let bounds: Rect2D
    public let column, paragraph: Int
    public let origin: PDFLineOrigin
    public let gapBefore: Double
}
public struct PDFOCRRegion: Sendable {
    public let id, text: String
    public let bounds: Rect2D
    public init(id: String, text: String, bounds: Rect2D) throws { fatalError() }
}
public struct PDFPageText: Sendable {
    public let key: PDFPageKey
    public let source: TextIndexMap
    public let lines: [PDFTextLine]
    public let nativeProjection: TextProjection
    public let extractionPolicy: String
    public let paragraphs: [TextRange]
    public func matches(_ query: String) throws -> [TextRange] { fatalError() }
    public func selection(_ range: TextRange) throws -> [TextSelectionGeometry] { fatalError() }
    public func hitTest(_ point: Point2D) throws -> TextRange? { fatalError() }
}
public enum PDFMarkup: Sendable { case highlight, underline, squiggle, strikeout }
public enum PDFAnnotationContent: Sendable {
    case markup(PDFMarkup, contours: [[Point2D]], color: ColorValue)
    case ink(paths: [[Point2D]], width: Double, color: ColorValue)
    case note(at: Point2D, text: String)
}
public struct PDFAnnotationRecord: Sendable {
    public let id: String
    public let page: PDFPageKey
    public let content: PDFAnnotationContent
    public init(id: String, page: PDFPageKey, content: PDFAnnotationContent) throws { fatalError() }
}
public enum PDFChange: Sendable {
    case insert(PDFAnnotationRecord)
    case replace(PDFAnnotationRecord)
    case remove(PDFPageKey, annotationID: String)
    case rotate(PDFPageKey, quarterTurns: Int)
}
public struct PDFSnapshot: Sendable {
    public let identity, revision: String
    public let count: Int
    public func page(at index: Int) throws -> PDFPageInfo { fatalError() }
    public func annotationIDs(on key: PDFPageKey) throws -> [String] { fatalError() }
    public func annotations(on key: PDFPageKey) throws -> [PDFAnnotationRecord] { fatalError() }
    public func text(on key: PDFPageKey, recognized: [PDFOCRRegion] = []) async throws -> PDFPageText { fatalError() }
    public func viewport(anchor: PDFPageKey, columns: PDFColumns, continuous: Bool,
                         size: Size2D, scale: Double, zoom: Double, offset: Point2D,
                         generation: UInt64) throws -> PDFViewport { fatalError() }
    public func export(maxBytes: Int) async throws -> [UInt8] { fatalError() }
}
public actor PDFSession {
    public static func open(_ source: any PDFSource, maxResidentBytes: Int) async throws -> PDFSession { fatalError() }
    public func snapshot() throws -> PDFSnapshot { fatalError() }
    public func apply(_ changes: [PDFChange], base: PDFSnapshot) async throws -> PDFSnapshot { fatalError() }
    public func close() {}
}
```

- 宿主提供已授权、身份稳定的只读文件版本，零起点半开字节读取必须返回完整长度。按需读取，拒绝越界、溢出、短读、加密未授权与不支持的特性。禁止执行文档脚本、自动打开链接或加载外部资源。会话串行发布；异步恢复后再次验证来源、修订、取消与关闭。关闭拒绝新任务，已提交 GPU 任务保留资源直到完成。
- 页索引从零起。crop 为 PDF 原始用户空间，rotation 为顺时针归一化的 0、90、180、270 度。userToPage 一次处理裁切、UserUnit、旋转和 y 翻转。页与视口均为左上原点、y 向下、点，scale 为设备像素每点。逆变换命中，禁止重复应用旋转或倍率。大小、缩放和倍率须有限且为正。
- 每组按实际宽度之和与最大高度等比适页，再乘 zoom，页间留一设备像素，垂直居中。封面可独立，尾页不合成假页。offset 为锚点组居中后内容在视口的平移量，连续模式相邻组按顺序向上下延伸，返回与视口相交的完整组，空视口报错。调用者按画布单调分配 generation。
- 每页文字独立源域，段落合并视觉续行并拆分编号条目，重叠同字只计一次。非空查询按标量序返回非重叠匹配，选择扩展到完整字素，跨页由调用者组合。原生坐标映射缺失时报告 unavailable。OCR、翻译、朗读及结果存储由宿主提供。
- apply 仅接受同会话当前版本，按顺序验证权限、页键、批注身份、路径和预算后一次生成新修订。同页 ID 唯一，插入拒绝重名，替换和删除必须命中已有 ID。标记用页坐标闭合轮廓，墨迹为非空折线和正线宽。annotationIDs 含未知类型，annotations 只返回可表达的记录，未知类型不可隐式改写。保留未修改的原始批注。失败不改变原快照，原文件从不就地写入。export 受独立字节上限约束；宿主负责原子落盘、版本关联、书库和同步。正文改写、签名与合并等扩展另行设计。

#### 文字顺序与可追溯性

lines 按逻辑阅读序排列，跨栏标题单独成组。column 在每个分栏区从零计数，跨栏用 -1，paragraph 索引 paragraphs。gapBefore 为同栏上一行底边到本行顶边的非负点数，首行和换栏归零。range 属于当前 source 的 UTF-8 域。nativeProjection 从原生解码文本映射到逻辑文字，折行、连字或重排可产生多个范围；OCR 独有内容以区域 ID 和页坐标定位，禁止伪造原生字形。页键、区域 ID、文字、几何或排序规则变化后重建投影，extractionPolicy 绑定算法版本和区域清单。宿主注入同页、同修订、页范围内的识别行，原生文字优先，重叠行去重后重排。引用验证见 [SwiftText](../SwiftText/DESIGN.md)。

### 帧提交和原生交互

```swift
// Module: PDFFrameRendering
import PDF
import GraphicsCore

public enum PDFRenderQuality: Sendable { case preview, final }
public enum PDFNavigationIntent: Sendable { case keyboard, scroll, drag, zoom, jump, settled }
public enum PDFRenderPriority: Sendable { case visible, imminent, background }
public struct PDFMotion: Sendable {
    public let velocity: Point2D
    public let target: PDFPageKey?
    public init(velocity: Point2D, target: PDFPageKey?) throws { fatalError() }
}
public enum PDFOverlay: Sendable {
    case selection(PDFPageKey, [TextSelectionGeometry], ColorValue)
    case preview(PDFAnnotationRecord)
}
public struct PDFRenderMetrics: Sendable {
    public let requested, presented, dropped, superseded, cancelled, failed: UInt64
    public let prefetchedGroups, eligibleGroups: UInt64
    public let firstFrameP50MS, firstFrameP95MS: Double?
    public let peakManagedBytes, peakDrawableBytes: Int
}
public struct PDFFrameRequest: Sendable {
    public let snapshot: PDFSnapshot
    public let viewport: PDFViewport
    public let overlayRevision: UInt64
    public let intent: PDFNavigationIntent
    public let quality: PDFRenderQuality
    public let priority: PDFRenderPriority
    public let motion: PDFMotion?
    public let overlays: [PDFOverlay]
    public init(snapshot: PDFSnapshot, viewport: PDFViewport, overlayRevision: UInt64,
                overlays: [PDFOverlay], intent: PDFNavigationIntent, quality: PDFRenderQuality,
                priority: PDFRenderPriority, motion: PDFMotion? = nil) throws { fatalError() }
}
public enum PDFOutcome: Sendable { case presented, superseded, dropped }
public protocol PDFPresenter: Sendable {
    func prepare(_ request: PDFFrameRequest) async throws
    func present(_ request: PDFFrameRequest) async throws -> PDFOutcome
    func metrics() async -> PDFRenderMetrics
    func trim() async
}
```

```swift
// Module: PDFMetalRenderer
import PDFFrameRendering
import Metal
import QuartzCore

public final class PDFMetalCanvas: PDFPresenter {
    @MainActor public init(layer: CAMetalLayer, device: any MTLDevice,
                           maxBytes: Int, maxInFlight: Int) throws { fatalError() }
    public func prepare(_ request: PDFFrameRequest) async throws {}
    public func present(_ request: PDFFrameRequest) async throws -> PDFOutcome { fatalError() }
    public func metrics() async -> PDFRenderMetrics { fatalError() }
    public func trim() async {}
}
```

```swift
// Module: PDFKitInteraction
import PDFKit
import PDF

@MainActor public protocol PDFInteractionHost: AnyObject {
    func synchronize(_ viewport: PDFViewport, with view: PDFView) throws
    func clearSelection(in view: PDFView)
}
```

- 请求验证所有放置来自同一快照，临时叠层只允许可见页选区和批注预览，不能删除或旋转页面，更新独立修订号。交互宿主在主线程同步同版 PDFView 的选区和坐标，原生对象不跨 actor。Metal 使用常驻 CAMetalLayer 作为输出目标，不新增 Core Animation 或 PDFKit 渲染回退。设备不可用显式失败。
- 每画布比较代次和叠层修订，过期任务返回 superseded。已提交的旧帧完成不得覆盖新状态。两页正文和批注齐备才整组交换。presented 以实际呈现回调为准，丢帧或无法取得 drawable 有限重试后返回 dropped；取消抛 CancellationError，所有路径只完成一次。不得等待主线程或强制 GPU 回读。
- 预算为正，会话核算解码与索引，画布核算光栅缓存、纹理、暂存和在途分配，按实际分配去重并在提交前预留。分别记录系统 drawable 与自管峰值。trim 只释放无租约资源。按文档、修订、页、变换、裁切、质量、色域和批注版本隔离缓存。连续滚动按速度和历史渲染耗时前向准备，换向保留最近组。中间页允许低分辨率，停止后优先目标及邻页；键盘翻页直接准备最终质量。

#### 调度与指标

- velocity 为视口内容在显示坐标系每秒移动的点数，符号给出方向，零向量表示静止。target 必须属于请求快照。preview 仅用于 scroll、drag、zoom 的中间态，keyboard、jump、settled 一律 final。非法组合在构造时失败。visible 才能 present，imminent 和 background 经 prepare 预热，不能换帧、推进可见代次或挤掉在途资源。
- 以画布为单位取一致快照。requested 只计接纳的 present，每次仅有一个终态，差额为未完成请求。eligibleGroups 计首次请求新组的次数，prefetchedGroups 仅计接纳时整组同质量或更高质量已就绪的次数，分母为零不报命中率。首帧从新组首次接纳到实际显示的首个同代次回调，按画布生命周期成功样本以最近秩计算毫秒分位，无样本为 nil。峰值分开报告，不把异时峰值相加。验收同时核对整组命中、换向、键盘、取消和资源保留。

## 迁移验收

以已迁入的 [页组布局](Sources/PDF/PDFPageLayout.swift)、[渲染调度](Sources/PDF/PDFRendering.swift) 和 [翻页缓冲](../../Tests/PDFKitAdapters/PDFPageBuffer.swift) 为基础，先接入快照、页键和文字定位，再拆分帧请求、Metal 呈现与原生交互产品，最后接入编辑、批注与搜索。用混合方向、偏移裁切、奇数页、密集批注及重复字形样本验证坐标往返、单像素页缝、双页反向翻页、拖动及保存后重开。覆盖旧代次晚到、取消、图层卸载、内存压力与多窗口。两端分别记录预渲染整组命中率、实际呈现间隔、丢帧、首帧 P50/P95 和在途峰值；不能用提交速度替代屏幕帧率。

## 实施进展

[PDF](Package.swift) 承接 Reader 的页组、视口、渲染调度、Metal 呈现、翻页缓冲、标签与结构化选区，以及 PDF 表单计算。保留原有平台编译条件。Reader 负责书库、窗口、导航、编辑会话和错误映射。表单计算只处理 PDF 字段表达式，与数学公式排版分开。冻结声明描述目标分层，现有包尚未完成全部产品拆分。

### Swift 客户端的页序与单页导出

[PDFDocument.documentAttributes](Sources/PDFCore/DocumentAttributes.swift) 读写文档信息字典 `/Info` 的八个标准属性。键支持 `PDFDocumentAttribute` 和对应的字符串。标题、作者、主题、创建程序和生成程序用字符串，创建与修改时间用 `Date`，关键词用字符串数组。普通关键词保存为文本和 Apple 数组。含逗号、空项或首尾空白时沿用 PDFKit 的数组写法，仅识别文本的阅读器可能不显示这些关键词。属性变更和批注、目录、页面几何一起提交。赋值 `nil` 清除当前修订的标准属性，保留其他字段。增量保存保留历史字节，不用于隐私脱敏。书库的独立书籍详情不会由这个接口自动改写。

[文档 XMP](Sources/PDFCore/DocumentXMP.swift) 补充 `/Info` 缺少的属性。编辑文档属性时，如果目录已有 `/Metadata`，同一次增量更新会写入独立的 XML 流并切换目录引用。修改标题或主题时更新 `x-default`，保留其他语言。未改动的作者序列保留原有分项。清除属性会移除相应字段的所有语言。没有 XMP 的文件继续仅写 `/Info`。支持不超过 4 MiB 的 UTF-8 RDF/XML，拒绝 DTD、外部实体和无法解析的元数据。对于声明单层 Flate 且无解码参数的文档元数据流，可识别实际为明文、单层或双层压缩的内容。重写保留第三方 RDF 字段，不保证字节、注释或排版不变。

[增量写入器](Sources/PDFObjectStore/ObjectStore.swift) 根据最后一次 `startxref` 实际指向的表或流选择追加格式。线性化文件的首页目录可向后指向主目录，需核对首对象位置、文件长度和主目录偏移，并保留循环检查。Flate 交叉引用流支持单通道 8 位 PNG 预测器和五种逐行滤波。

[文档权限](Sources/PDFCore/Document.swift) 提供 `majorVersion`、`minorVersion`、`permissionsStatus` 和 `accessPermissions`。新建空文档的版本为 0.0。未加密文档报告 owner，锁定时报告 none 和零权限。加密文档经平台解锁后默认报告 user。只有标准安全处理器 R2 至 R6 的所有者认证、权限验证和可编辑对象图检查均通过后才报告 owner。不会用全部权限位推定所有权。

`PDFAccessPermissions` 保留底层报告的八个权限位，供文档、阅读快照和异步阅读器查询。编辑相关的 `allowsDocumentChanges`、`allowsDocumentAssembly`、`allowsCommenting` 和 `allowsFormFieldEntry` 还受独立写入器能力约束。加密文件的普通用户会话只读。辅助功能权限不会授予复制权限。低质量打印文件的系统权限可能同时包含两个打印位，实际打印继续核对文件中的打印权限并限制分辨率。

[带选项保存](Sources/PDFCore/Document.swift) 提供 `dataRepresentation(options:)`、`write(to:withOptions:)` 和 `write(toFile:withOptions:)`。默认保留可编辑批注。`PDFDocumentWriteOption.burnInAnnotationsOption` 为真时，将当前修订在 1× 下可见的批注和表单外观作为矢量 Form 合入页面，清空批注数组并移除表单目录，原文档内存中的批注仍可编辑。隐藏批注和无外观的链接不会变成可交互对象。缺失彩色背景图案的印章在导出副本里使用透明图案，保留边框和文字。烧录不能用于脱敏。启用 OCR 或图像重编码、未知选项或无效值会返回 nil 或 false，已有目标文件保持不变。

**加密保存**使用 PDFKit 的 Swift 选项名。密码由调用者提供，示例允许低分辨率打印与无障碍读取。

```swift
func saveProtected(_ document: PDFDocument, to url: URL, user: String, owner: String) -> Bool {
    let mask = PDFAccessPermissions.allowsLowQualityPrinting.rawValue
        | PDFAccessPermissions.allowsContentAccessibility.rawValue
    let options: [PDFDocumentWriteOption: Any] = [
        .userPasswordOption: user,
        .ownerPasswordOption: owner,
        .accessPermissionsOption: NSNumber(value: mask)
    ]
    return document.write(to: url, withOptions: options)
}
```

- 新建保护时只传所有者密码，文档可以免密阅读。只传非空用户密码时生成随机所有者凭据，不提供可找回的所有者密码。需再次编辑时应同时传入两组不同密码。显式所有者密码不能为空。密码采用已完成 NFKC 规范化、无控制字符的 UTF-8，最多 127 字节，超限拒绝保存。
- 权限默认全部允许。支持 `NSNumber`、整数、`PDFAccessPermissions` 或 `CGPDFAccessPermissions` 的八位掩码。新建时只给权限而未提供密码会失败。权限限制由阅读器执行，保护打开操作需要非空用户密码。
- [写入器](Sources/PDFObjectStore/ProtectedCopy.swift) 从当前目录和文档信息重新遍历引用，保留共享资源，重建交叉引用表。使用 [标准安全处理器](Sources/PDFObjectStore/StandardSecurity.swift) 和系统密码库为新文件写出 PDF 2.0 AES-256（V5、R6、AESV3），逐个加密字符串和数据流，包括元数据。不会追加旧明文修订或创建明文临时 PDF。加密与烧录组合时先烧录再加密。输出副本不改变原文档的保护状态。
- 用 `unlock(withPassword:)` 验证所有者后可在内存中编辑。普通保存和 `serialized()` 会保留两组密码和权限。只传权限可更改权限并保留密码。换密码需同时提供两组新凭据，未传权限时保留原限制。调用者应检查 `permissionsStatus == .owner`，解锁成功也可能只获得阅读权限。
- [旧版处理器](Sources/PDFObjectStore/LegacySecurity.swift) 接收 R2、R3 的 RC4 和 R4 的 RC4 或 AES-128。普通保存升级为 R6，按 R2 的打印、修改、复制和批注权限映射新增权限位。旧密码有效长度最多 32 字节，可使用空用户密码。R5 普通保存保留 R5 的 AES-256 凭据，同时指定两组新密码可升级为 R6。普通整份文档保护会在保存时一并加密 XMP。
- [对象流](Sources/PDFObjectStore/ObjectStore.swift) 按交叉引用定位，先解密容器再解压，成员中的字符串直接读取。交叉引用流保持明文。支持无过滤器或单层 Flate、单元素过滤器数组、直接或独立间接长度。保存时展开成员并重新加密，保留引用共享关系。签名和无法完整验证的对象图不进入编辑模式。平台直接打开的文件仍可按平台权限阅读。
- 标准密码保护的 R2–R6 文档若将目录或页树根放入加密对象流，PDFCore 在创建 `CGPDFDocument` 前先用对象存储验证凭据，避免系统提前读取页树时找不到默认加密过滤器。空用户密码允许自动阅读。普通用户使用受原权限约束的内存阅读副本，原密文保留用于导出和所有者认证。此路径要求对象图能完整重建。页面绘制仍由 MVG/Metal 完成。
- [旧密码编码](Sources/PDFObjectStore/LegacyPassword.swift) 由 `PDFDocument.unlock(withPassword:)` 和阅读快照共用。对同一输入先按 UTF-8 认证，失败后仅对 Standard R2–R4 尝试可无损表示的 PDFDocEncoding。编辑时按认证成功的编码验证所有者权限。迁移用户密码时，若所有者以 PDFDocEncoding 认证就按该编码解释，否则优先采用有效 UTF-8，无法解码时使用 PDFDocEncoding。旧格式没有记录字符编码，两个密码混用编码或字节存在多种解释时无法保证自动判断正确。已知原密码时可用两组写入选项明确指定新密码。迁移必须满足 R6 的规范化和密码约束。
- [加密过滤器](Sources/PDFObjectStore/CryptFilters.swift) 分别处理字符串 `/StrF`、普通流 `/StmF` 和附件 `/EFF`。流字典里的字符串仍由 `/StrF` 决定。支持 `/Identity`、文档打开时认证的命名过滤器和首位显式 `/Crypt`，包括对象流中的 `[/Crypt /FlateDecode]`。移除已处理的过滤器和对应参数，保留后续解码顺序。普通密码保护保存时统一加密字符串、XMP 和附件。仅保护附件的文档和公钥文档保留各自的加密范围。未知名称、重复或非首位 `/Crypt` 不进入编辑模式。
- [回归测试](../../Tests/run-pdf-independent.sh) 用 qpdf 构造六种加密组合，检查旧批注、明文或加密的元数据、密码轮换和权限。对样书副本生成 AES-128 加密对象流，编辑批注并保存，以自研接口和系统 PDFKit 交叉重开，最后用 qpdf 检查输出。[扩展用例](../../Tests/pdf-crypt-fixtures.py) 覆盖 PDFDocEncoding、中文 UTF-8、混合加密流与未知过滤器。当前测试机的系统 PDFKit 无法用 `café€` 解锁 qpdf 生成的 R6 对照文件，这组改由 PDFCore 重开并用 qpdf 按精确 UTF-8 字节复核。中文与混合流继续由系统 PDFKit 交叉重开。

**独立附件认证和公钥文档**

`PDFDocument` 保留 PDFKit 的密码、权限与保存接口。证书解锁使用 PDFCore 扩展，由调用者提供 `Security` 身份或配对的证书和私钥。PDFCore 不搜索钥匙串，也不导出私钥。

```swift
import PDFCore
import Security

func saveReview(_ document: PDFDocument, identity: SecIdentity, to url: URL) -> Bool {
    guard document.unlock(withIdentity: identity),
          document.permissionsStatus == .owner,
          document.allowsCommenting, let page = document.page(at: 0) else { return false }
    let mark = PDFAnnotation(bounds: .init(x: 30, y: 30, width: 24, height: 24), forType: .text)
    mark.contents = "Review"
    page.addAnnotation(mark)
    return document.write(to: url)
}
```

- `/EFOpen` 支持一个独立的附件过滤器，正文的 `/StmF` 和 `/StrF` 均为 `/Identity`。此时 `isLocked` 为假，`areEmbeddedFilesLocked` 为真。预览只提供公开页面，嵌入文件流为空。认证失败不替换预览，认证成功后重新绑定原页面对象。标准 R4 至 R6 的 `unlock(withPassword:)` 可用用户密码读取附件，再用所有者密码编辑。保存时保持正文公开并为附件写回 `/Crypt` 和 `/EFF`，R4 密码附件升级为 R6。若嵌入文件声明了 `/Params/Size`，对原始数据或单层 Flate 解码后的数据校验长度及可选的 `/CheckSum`，最大 64 MiB。校验失败时保留原预览，禁止编辑。已登录用户的只读副本始终导出原始受保护字节。
- [公钥处理器](Sources/PDFObjectStore/PublicKeySecurity.swift) 通过有效 trailer 识别 `/Adobe.PubSec`。按 [ISO 32000-2 §7.6.5 勘误](https://pdf-issues.pdfa.org/32000-2-2020/clause07.html) 区分不带过滤器的 `adbe.pkcs7.s3/s4` 和带过滤器的 `s5`。V1/V2 旧文件只读入 RC4，编辑后复用原始 CMS 授权信封并升级为 s5 AES-256。旧 CMS 内容算法仍限 AES-CBC。
- [CMS](Sources/PDFObjectStore/CMS.swift) 处理以签发者和序列号寻址的 DER EnvelopedData。RSA 接受 PKCS#1 v1.5 和 OAEP（SHA-256/384/512，MGF1 同摘要、空标签）。新增 RSA 收件人使用至少 2048 位的公钥和 OAEP SHA-256。ECDH 支持 P-256、P-384、P-521 的临时公钥、X9.63 SHA-2、AES Key Wrap。证书信任、用途和有效期由调用者核验。
- [扩展收件人](Sources/PDFObjectStore/ExtendedKey.swift) 用 [OpenSSL 4.1.1](https://github.com/krzyzanowskim/OpenSSL/releases/tag/4.1.1000) 的 EVP 接口处理 X25519、X448 和 SM2。SwiftPM 按清单中的 SHA-256 校验预编译动态框架，首次解析需要联网或命中缓存。宿主应嵌入并签名框架，PDFCore 资源包含 Apache 2.0 许可。原有 RSA 和 NIST 曲线私钥仍通过 Security 使用。
- [X25519 和 X448](https://datatracker.ietf.org/doc/rfc8418/) 使用 CMS KeyAgree、临时公钥、X9.63 SHA-2 和 AES Key Wrap。SM2 使用 CMS KeyTrans，密钥传输 OID 为 `1.2.156.10197.1.301.3`，密文为 ASN.1 SM2Cipher。默认的 Adobe.PubSec 配置继续使用 AES。SM2 密文只接受 ASN.1 编码。
- `unlock(withCertificate:privateKeyPKCS8:)` 接收 X.509 证书和未加密的 PKCS#8 DER。调用者负责私钥安全存储和解封装。验证密钥类型、配对及完整 DER 消费后才进入 CMS 认证。文档不会保存传入的私钥。可以使用 `PDFRecipientIdentity(certificate:privateKeyPKCS8:)` 和 `PDFRecipientIdentity(certificate:privateKey:)` 组合新旧身份，并调用 `unlock(withRecipientIdentities:)`。追加和更换收件人只需要公钥证书，沿用下文所有写入选项。
- `unlock(withCertificate:privateKey:)` 和 `unlock(withIdentity:)` 可传单个身份。`unlock(withIdentities:)` 接受 1 至 16 个身份。s5 的 `/StrF`、`/StmF`、`/EFF` 按名称分别选用 AESV2 或 AESV3 密钥。必须一次解开所有声明的过滤器，正文权限取交集。仅全部操作和更改加密均获准时可编辑。保留每个过滤器原有的 CMS 顺序和权限。支持最多 32 个过滤器。显式流通过首位 `/Crypt` 和对应 `/DecodeParms /Name` 选择非默认密钥。工作副本使用会话内标记跟踪流，保存时恢复选择器及后续解码参数并去掉标记。标记丢失、显式加密的公钥对象流、混用独立 EFOpen 与 DocOpen 均拒绝，避免重写时改变访问范围。
- [PDF MAC](Sources/PDFObjectStore/PDFMAC.swift) 支持独立 `/AuthCode /Standalone` 的 SHA-256 规范 DER 配置。解锁前验证完整 ByteRange、密钥包、内容、属性与 HMAC，保存时在最终 xref 和文件长度确定后签发新令牌。适用于 R6 密码、AESV3 公钥和下述 SM4 扩展。多密钥文档用默认流密钥验证 MAC，替换该密钥时重新派生 MAC 密钥。修改密码及权限保留认证。密码新建可传 `.requiresMACOption: true`。其他摘要未支持。
- [签名内嵌 MAC](Sources/PDFObjectStore/SignedMAC.swift) 通过 `/AttachedToSig` 和 `/SigObjRef` 找到签名。要求单签名者、分离式 CMS、签发者与序列号标识及内嵌证书。支持 SHA-256 配合 RSA PKCS#1 v1.5 或 ECDSA，以及 SM3 配合 SM2。先核验完整 ByteRange、签名属性和签名，再核验唯一的 pdfMacData 与签名值绑定。证书链信任、吊销状态与时间戳验证由调用者负责。解锁后只读，普通保存直接保留原始签名字节，拒绝变更收件人或重写签名。
- 新签名导出使用 `.macSignerOption: PDFMACSigner(identity: identity)`，可与新建 R6 密码或公钥名单组合，也可用于已有 MAC 的可编辑文档。只创建一个不可见签名域，原有非空表单、已有签名、超过 16 KiB 的 CMS 均不写出。身份只在本次导出使用。

#### SM2 签名、SM4 文档与独立数字信封

沿用 `PDFDocument.dataRepresentation(options:)` 和 `write(to:withOptions:)`。以下选项与类型属于 PDFCore 的 Swift 扩展。默认保存策略不变。

- 通过 `PDFSM2Signer(certificate:privateKeyPKCS8:)` 创建签名凭据，传给 `.sm2SignerOption`。普通文件只签名，受保护文件同时写入签名内嵌 PDF MAC。两种签名选项互斥。SM3 对完整 ByteRange 求摘要，SM2 签署 CMS 属性，显式使用 [OpenSSL SM2](https://docs.openssl.org/master/man7/EVP_SIGNATURE-SM2/) 标识 `1234567812345678`。沿用单个不可见签名域和 16 KiB 限制。
- `PDFSM2Signer.verify(_:certificate:)` 对单个签名核验调用方指定的证书、签名属性和完整文件覆盖范围。加密文件还需解锁以核验 PDF MAC。证书链、吊销和用途由调用方确认。普通文件须显式验签。
- `.sm4EncryptionOption: true` 与 `.recipientsOption` 同用，创建私有处理器 `/Synomancer.SM4`，子过滤器为 `/Synomancer.GM1`。仅允许 SM2 证书、一个文档级过滤器及强制 PDF MAC。第三方阅读器需要单独支持此格式。密码加密继续使用原有处理器。
- 每个收件人的国密信封包含 20 字节种子和 4 字节大端权限，权限位 13 清零。种子和有序信封字节拼接后取 SHA-256，前 16 字节作为 SM4 密钥，完整摘要用于已有的 PDF MAC 密钥派生。字符串和流使用 `/Synomancer.SM4GCM`，依次存放随机 12 字节 nonce、密文、16 字节认证标签。先验证文档 MAC，再验证每个对象的标签。普通保存、追加收件人和替换名单均保留 SM4。替换名单会更换种子。

#### GB/T 35275 独立容器

[PDFGMEnvelope](Sources/PDFCore/WriteOptions.swift) 是 PDFCore 的 Swift 扩展。先通过 `PDFDocument.dataRepresentation(options:)` 获得最终 PDF 字节，再封装。验签或解封返回的字节可以直接交给 `PDFDocument(data:)`。编辑保存后需要显式重新签名、封装。容器签名覆盖原文件，不创建 PDF 签名域，也不改变原文件的权限。

| 容器 | 写入 | 读取 |
| --- | --- | --- |
| SignedData | `sign(_:using:detached:)` | `verify(_:certificate:detachedContent:)` |
| EnvelopedData | `seal(_:for:cipher:)` | `open(_:with:cipher:)` |
| SignedAndEnvelopedData | `signAndSeal(_:using:for:cipher:)` | `openAndVerify(_:with:certificate:cipher:)` |

- [签名容器](Sources/PDFObjectStore/GMSignedData.swift) 支持版本 1、1 至 16 个 SM2 签名者、SM3 摘要和签发者加序列号标识。生成 SignedData 时签署内容类型及消息摘要属性，读取时也接受直接签名。默认内嵌原文，只有分离签名允许传入外部原文。单证书入口仅验证指定证书的签名。要验证证书链与吊销状态，可使用离线 `.trusted` 策略或下述异步验证接口。
- [数字信封](Sources/PDFObjectStore/GMEnvelope.swift) 采用 SM2 密钥传输，支持 1 至 128 个收件人和合计 2 MiB 的收件人信息。保留原有两参数接口，默认 SM4-GCM，使用 12 字节 nonce 与 16 字节认证标签。收发双方都须显式选择 `.sm4CBC` 才能使用 CBC，采用随机 16 字节 IV 和 PKCS#7 填充。普通 CBC 信封不验证完整性，建议优先选择 GCM 或签名联合容器。PDF 文档处理器仍只接受 GCM。
- 联合容器使用独立的 SignedAndEnvelopedData 结构，直接签署明文。解密后必须验证签名才能返回内容。普通解封入口拒绝联合容器。签名不覆盖外层收件人名单。当前 DER 子集不支持 BER 不定长编码。
- 样书回归对每本书执行 SM4 导出、解锁、签名、封装、解封及批注重开，比较两种联合容器还原后的原始字节。独立脚本用 OpenSSL 验证 PDF 内嵌签名，用 Python cryptography 和 ASN.1 解密 CBC、GCM 信封与 PDF 批注。
- 可选的 [Go 互操作测试](../../Tests/GMInterop.go) 使用 [gmsm v0.45.7](https://pkg.go.dev/github.com/emmansun/gmsm@v0.45.7/pkcs7) 双向验证内嵌签名、分离签名、双签名及两种加密模式。Go 还检查 Swift 输出的链和 CRL、未签名属性的数量。在临时 Go 模块中固定该版本，编译该单文件，将可执行文件的绝对路径传给 `PDF_GM_INTEROP`，与下文的 `PDF_RECIPIENT_PYTHON` 一同运行。没有设置该变量时只运行 Swift 与 Python 测试。Go 不参与产品构建。

#### 本地文件与非可定位流

[文件接口](Sources/PDFCore/GMFileAPI.swift) 沿用 Swift 的 URL 和 `to:` 参数。已有 `Data` 调用方式保持兼容。独立容器属于 PDFCore 扩展，使用 `PDFDocument.write(to:)` 保存的文件可直接作为输入。

```swift
try PDFGMEnvelope.signAndSeal(pdfURL, to: containerURL, using: signer, for: [recipient])
let signers = try PDFGMEnvelope.openAndVerify(
    containerURL, to: restoredURL, with: identity,
    policy: .trusted(signers: [author], anchors: [root], crls: lists)
)
```

- `seal(_:to:for:cipher:)` 和 `open(_:to:with:cipher:)` 处理数字信封。签名接口接受 `using:` 或 `options:`。分离签名使用 `sign(_:to:using:detached:)`，验证时将原文 URL 传给 `detachedContent:`。两种验签接口都返回签名者信息数组，省略输出 URL 时只验证。异步重载会等待在线吊销检查成功才导出。
- [流接口](Sources/PDFCore/GMStreamAPI.swift) 沿用上述方法名，输入和输出分别换为 Foundation 的 `InputStream` 和 `OutputStream`。分离原文同样可用输入流。适用于阻塞式管道，调用方已打开的流保持打开，库自行打开的流在返回或抛错时关闭。异步验签只在吊销检查时挂起，读写本身会阻塞。短读和短写继续处理，读到零字节视为 EOF，写入零字节视为失败。
- `try PDFGMEnvelope.seal(input, to: output, for: [recipient], contentLength: count)` 精确读取指定字节数，提前结束会抛错。要连续传输多帧，请事先打开输入流。没有提供长度时读取至 EOF。解封、验签要求每条输入流恰好包含一个容器，拒绝尾随字节。全部检查通过后才向输出流写明文。流写出失败时可能留下部分结果，需要原子替换时使用 URL 接口。
- [DER 读写](Sources/PDFObjectStore/GMStream.swift) 使用确定长度编码和溢出检查。[顺序读取](Sources/PDFObjectStore/GMSequential.swift) 只预读一个标签字节，在密文之后读取 GCM 标签。内容以 256 KiB 为一块。SM3、SM2 及 SM4 的 OpenSSL 上下文跨块保持，GCM 每条消息只有一个认证标签。取消原文 512 MiB 和容器 530 MiB 固定上限，实际容量取决于平台整数范围、算法实现和可用存储。证书、CRL、签名属性等元数据仍需内存。`Data` 入口仍会持有输入和输出。
- [文件输出](Sources/PDFObjectStore/GMFile.swift) 对内嵌签名和联合容器先固定原文快照，防止计算签名和写出过程中原文变化。未知长度的普通信封也需暂存原文。已知长度的普通加密和分离签名无需暂存。原文快照或待验证明文在 1 MiB 以内使用内存，超出后转入一个已取消目录链接的私有临时文件。文件和 Foundation 流在省略验签输出时直接增量验证，不暂存正文。URL 解封或验签通过后，在目标目录从尾部逐块写出，同时截短暂存文件，最后原子替换，支持原地转换。实际磁盘峰值受文件系统稀疏文件支持和空间回收影响。生成附带内容的签名文件仍需同时容纳快照和目标文件。单独使用 CBC 解封仍不能证明内容真实性。
- 独立进程默认对 531 MiB 加 17 字节的合成内容执行联合容器往返，逐块比对并记录峰值 RSS。设置 `PDF_GM_WIDE_DER=1` 改测 4 GiB 加 17 字节，覆盖五个长度字节。三本样书覆盖内嵌、分离、联合签名，两种 SM4 模式、吊销失败、损坏标签、截断、原地写入及失败时保留旧文件。

#### 异步读写与背压

[异步接口](Sources/PDFCore/GMAsyncAPI.swift) 继续使用 `PDFGMEnvelope` 的 `seal`、`open`、`sign`、`verify`、`signAndSeal` 和 `openAndVerify`，保留证书、离线策略和在线吊销检查重载。容器属于 PDFCore 扩展，Swift 参数标签沿用文件接口。已有的 `Data`、URL 和阻塞式 Foundation 流调用保持兼容。

```swift
func transmit(_ read: @escaping PDFGMEnvelope.AsyncRead,
              to write: PDFGMEnvelope.AsyncWrite,
              length: Int, recipient: SecCertificate) async throws {
    try await PDFGMEnvelope.seal(read, to: write, for: [recipient], contentLength: length)
}
```

- `AsyncRead` 是 `@Sendable (Int) async throws -> Data`。每次最多请求 256 KiB，允许短读。上游暂时无数据时应挂起，空块表示 EOF。提供长度的普通加密只消费对应帧。其余操作读至 EOF，每条容器流只允许一个完整值。
- `AsyncWrite` 是 `@Sendable (Data) async throws -> Void`。下游接收完整块后返回，库再发送下一块。调用方负责传输层的就绪通知、部分写入重试、取消和关闭。等待期间应响应任务取消。抛错后已交付的字节无法撤回。加解密与验证计算沿用调用方的隔离上下文，大负载可从非 UI 隔离上下文调用。
- [顺序解码](Sources/PDFObjectStore/GMAsyncInput.swift) 检查 DER 边界、长度及尾随数据。已知长度加密、分离签名和省略输出的验签无需暂存正文。签名者信息位于正文之后，因此按指定证书提前建立 SM2 校验上下文并同步计算 SM3 摘要。只有完成全部配置的检查才交付明文。单独的 CBC 解封仍不提供真实性保证。
- [暂存](Sources/PDFObjectStore/GMReplay.swift) 在独立串行队列中读写匿名文件，每 256 KiB 选择原块、LZ4 和 LZFSE 中最小的结果。按编码后的大小保留最多 1 MiB 的数据和最多 1024 个完整块。首个溢出块会利用剩余预算，只将超出的部分写入文件。最后不足 256 KiB 的原文单独留在内存。每个磁盘块另用四字节记录带符号长度。文件按原文 256 KiB、512 KiB、1 MiB 等依次分段，消费完一段就关闭该段。单份快照的逻辑磁盘用量至多为超过 1 MiB 部分向下取整到 256 KiB 的大小。证书、CRL 等元数据另占内存。文件系统的实际分配量可能不同。

#### 原生异步序列

[序列重载](Sources/PDFCore/GMSequenceAPI.swift) 接受元素为 `Data` 的 Swift `AsyncSequence`，默认输出是单次消费的 [`PDFGMEnvelope.ContentStream`](Sources/PDFCore/GMContentStream.swift)。元素为 `UInt8` 时先用 `PDFGMEnvelope.chunks(of:)` 聚合为最多 64 KiB 的块。验签结果 `VerifiedStream` 包含 `signers` 和 `content`。传入 `exportContent: false` 时只验签，内容流为空。

```swift
let sealed = try await PDFGMEnvelope.signAndSeal(source, using: signer, for: [recipient])
let result = try await PDFGMEnvelope.openAndVerify(sealed, with: identity, certificate: certificate)
for try await chunk in result.content {
    try await write(chunk)
}
```

- 输入跳过空数据块，只有迭代器返回 `nil` 才表示结束。分离签名的容器和原文可使用不同的异步序列类型，均以 `Data` 为元素。证书、离线策略和在线吊销检查均可使用，原有可选参数调用仍然有效。已知长度加密只处理指定长度的前缀，最后取到的输入块若跨越帧边界，多余部分不会交还调用方。需要保留下一帧时用按长度读取的回调。
- [按需输出](Sources/PDFObjectStore/GMOutput.swift) 每次 `next()` 最多返回 256 KiB。已知长度加密先交付头部，之后按需读取原文。需要计算长度或签名时先读完输入。解封、验签与在线吊销检查完成后才返回内容流。上游自己的预取和队列容量由上游控制。
- 只有第一个迭代器能消费内容。循环 `break`、`return` 或抛错后，迭代器释放时会丢弃未读数据，即使仍持有流副本或验签结果也会关闭暂存文件。手工持有迭代器时可调用 `iterator.cancel()`。流副本共享状态，`stream.cancel()`、`result.cancel()` 和 `result.content.cancel()` 可重复调用，已验证的签名者信息仍然可读。
- 每次请求最多有一次读取在途。显式取消会取消该次读取，无需取消消费任务。当前或下次读取抛出 `CancellationError`，之后返回 `nil`。正在等待的外部数据源需要响应任务取消。流创建完成前取消调用任务即可停止准备工作。
- `content.throwingStream` 默认返回 `ThrowingStreamAdapter`。适配器按需创建标准 `AsyncThrowingStream<Data, Error>.Iterator`，自身不保留迭代器。正常遍历、提前退出或消费方抛错后，即使继续持有适配器及其副本，也会随循环迭代器释放未读内容。
- 明确要求标准流类型的接口可使用 `content.withThrowingStream` 或 `result.withThrowingStream`。闭包返回或抛错时关闭该次读取，即使外部保存了原始标准流也会释放资源。以下两段示例各自使用新的单次消费结果。

```swift
let adapter = result.content.throwingStream
for try await part in adapter {
    try await inspect(part)
    break
}
```

```swift
try await result.withThrowingStream { (raw: AsyncThrowingStream<Data, Error>) in
    try await consumer.readPrefix(from: raw)
}
```

- 为保留 Swift 源码兼容，显式声明为 `PDFGMEnvelope.ByteStream` 的旧调用仍可直接获取标准流。Swift 标准流与迭代器共享上下文，裸流长期保存时无法单靠 `break` 确定是否还要继续读取。要求提前释放时采用以上任一写法。调用方自行创建的标准流仍负责自己的生产任务。
- 外部 Swift 客户端在 `O_NONBLOCK` 管道上验证短读短写、背压、上游取消、提前退出、损坏容器和分段释放。使用随机数据强制落盘，在保留适配器和原始流时核对临时文件描述符。样书覆盖三类容器的文件、同步流、异步回调、原生序列和标准流适配，检查双签名、分离原文、在线验证、吊销失败和两种 SM4 模式。大文件用文件、回调和原生序列执行无输出验签。

#### 多签名与离线验证

`SigningOptions` 同时用于 `sign(_:options:detached:)` 和 `signAndSeal(_:options:for:cipher:)`。所有签名者签署同一份内容。证书集合按签发者和序列号去重，重复签名者或同一标识对应不同证书时拒绝写入。证书最多 32 张，合计 2 MiB。多签名只作用于独立国密容器，PDF 内嵌签名域仍沿用单签名流程。

```swift
let options = PDFGMEnvelope.SigningOptions(
    signers: [.init(author), .init(reviewer)],
    certificates: [intermediate],
    crls: [issuerCRL, rootCRL]
)
let container = try PDFGMEnvelope.sign(pdfBytes, options: options)
let policy = PDFGMEnvelope.VerificationPolicy.trusted(
    signers: [authorCertificate, reviewerCertificate], anchors: [root]
)
let verified = try PDFGMEnvelope.verify(container, policy: policy)
let document = PDFDocument(data: verified.data)
```

- `verify(_:policy:detachedContent:)` 和 `openAndVerify(_:with:policy:cipher:)` 都要求签名者集合与预期证书完全一致。缺失、重复、额外或无效签名均使整份验证失败。返回的 `VerifiedContent.signers` 按容器中的 DER 顺序排列，按证书识别各签名者。
- `.pinned` 仅核对证书和签名，返回空的 `verifiedChain`。原有 `certificate:` 重载继续使用此模式。`.trusted` 使用 [OpenSSL 路径验证](Sources/PDFObjectStore/GMTrust.swift)，只信任调用方指定的根。验证时间默认为调用时刻，允许指定 `date`。每位签名者的 `verifiedChain` 从叶证书到信任锚。系统证书库和网络均不参与。
- [完整 CRL 检查](https://docs.openssl.org/master/man3/X509_VERIFY_PARAM_set_flags/) 覆盖叶证书和中间证书。传入非空 `crls` 会整体替代内嵌清单，便于使用本地最新数据。可传入不同版本的完整 DER 清单及增量清单，顺序不限。缺少所需清单、过期、签名无效或发生吊销时拒绝验证。同步接口不发起网络请求。
- [未签名属性](Sources/PDFObjectStore/GMAttributes.swift) 使用 `[String: [Data]]`，键为点分 OID，值为完整 ASN.1 DER 编码的集合。每人最多 128 个属性，每个属性最多 128 个值，合计不超过 256 KiB。读取结果位于 `SignerInfo.unsignedAttributes`。属性不受当前签名保护，不参与身份、信任、时间或吊销判定，也不自动验证时间戳或会签。
- 样书回归使用共享中间证书的两位签名者和两份 CRL，检查 SignedData 与两种联合容器。合成用例覆盖分离签名、签名者集合不符、缺失中间证书、缺失或损坏清单、过期清单、叶证书与中间证书吊销。

#### 在线吊销检查与清单更新

[异步验证](Sources/PDFCore/GMOnline.swift) 适用于 SignedData、分离签名和 SignedAndEnvelopedData。宿主为每个签发者配置服务，包括签发中间证书的根。先核对预期签名者和证书路径，再检查路径上的每张非根证书。全部通过后才返回原文。在线策略以配置的服务为准，不使用容器内嵌的清单替代失败的请求。

```swift
let service = try PDFGMEnvelope.RevocationService(sources: [
    .init(issuer: intermediate, ocsp: responderURL, crl: fullURL, deltaCRL: deltaURL),
    .init(issuer: root, crl: rootURL)
])
let result = try await PDFGMEnvelope.verify(
    container, signers: [authorCertificate, reviewerCertificate],
    anchors: [root], revocation: service
)
```

- `openAndVerify(_:with:signers:anchors:revocation:cipher:isolation:)` 使用相同服务。可以单独配置 OCSP 或 CRL。同时配置时两项都必须成功。请求只发往宿主指定的 HTTPS 地址，允许本机测试用的 127.0.0.1 HTTP。拒绝重定向，不跟随文件中的 AIA 或分发点。OCSP 会向响应者发送证书标识，PDF 内容、私钥和批注留在本地。
- [OCSP](Sources/PDFObjectStore/GMOCSP.swift) 使用 POST、SHA-256 CertID 和每次生成的 32 字节随机数。通过 [OpenSSL](https://docs.openssl.org/master/man3/OCSP_resp_find_status/) 校验响应者签名与授权，要求单一匹配结果、随机数回显、good 状态和有效的 thisUpdate、nextUpdate、producedAt。响应时间和状态更新时间最多距今 24 小时。响应上限为 1 MiB。不支持省略随机数或 nextUpdate 的服务。
- [增量清单](Sources/PDFObjectStore/GMRevocation.swift) 支持直接、间接和按原因分区的完整 DER CRL 与 delta CRL。按 [RFC 5280 第 5.2.4 节](https://www.rfc-editor.org/rfc/rfc5280.html#section-5.2.4) 核对基准编号、增量编号和签发者，校验签名及时间，应用新增吊销和解除暂停。要求编号可表示为 UInt64，增量指示器为关键扩展。增量与在线清单限 SM3 或 SHA-256/384/512 签名摘要。
- 每个服务实例按签发者在内存中缓存带编号的清单。默认每小时或到期前 60 秒按需刷新。设置 `refreshInterval: 0` 每次验证刷新。可调用 `try await service.refresh()` 主动更新，或在宿主管理的 Task 内执行 `await service.runAutomaticUpdates()` 定时刷新，取消任务即可停止。刷新失败后不能继续使用旧快照。编号回退、同编号内容变化都会被拒绝。应用挂起时不保证运行。
- 间接和分区清单使用 [OpenSSL 扩展 CRL 校验](https://docs.openssl.org/master/man3/X509_VERIFY_PARAM_set_flags/)。离线时通过 `SigningOptions.certificates` 携带委托签发者，在容器或 `VerificationPolicy.trusted` 中提供完整清单组。在线时通过 `CRLPartition` 指定下载地址和可选签发者。委托签发者也要验证证书链和吊销状态。按 [RFC 5280](https://www.rfc-editor.org/rfc/rfc5280.html#section-5.3.3) 匹配分发点、证书类型和原因覆盖，按条目继承 certificateIssuer。同一范围的各版清单共用编号序列。
- 分区端点要求关键 issuingDistributionPoint。每个分区可独立指定 `deltaCRL` 或多个 `deltaCRLs`，上级和委托签发者也可各自使用完整和增量清单。离线验签按签发者和 issuingDistributionPoint 的 DER 配对，不依赖输入顺序。完整和增量清单必须由同一密钥签名，缺少匹配基准、范围不同或同编号内容冲突均拒绝。只允许解除暂停，永久吊销不能解除。
- 混合验签由 OpenSSL 选择覆盖目标证书的完整清单并验证签发授权，随后对所选清单和对应增量按证书签发者与序列号检查状态。在线校验要求上级证书链提供完整 CRL。仅配置上级 OCSP 时无法完成分区检查。
- [版本选择](Sources/PDFObjectStore/GMVersions.swift) 按签发者名称和分发点范围归组。离线按验证时间排除尚未发布的清单，选择编号最大的完整清单。若更新的增量存在，只应用最新的累积增量，要求其基准编号不超过完整清单编号。较新的完整清单覆盖旧增量。允许历史版本过期，拒绝编号与发布时间倒序、缺号的多版本、同号不同内容或最新版本过期、验签失败。完全相同的副本可重复出现。
- 清单数量和 DER 总量取消单独的 32 份和 8 MiB 上限。证书及信任锚限制保持不变。在线服务按签发者累计全部下载版本，默认预算为物理内存的 1/32，可用 `maximumCRLBytes` 指定字节数，磁盘重开遵从相同预算。OCSP 响应上限仍为 1 MiB。
- 同一范围的多个 URL 代表不同版本，必须全部可访问、通过签名校验且类型和范围一致。按配置区分完整与增量。多版本快照保留下载的原始 DER，重开时重新选择，调整同组内版本 URL 顺序不重置历史编号。
- [持久化缓存](Sources/PDFCore/GMCache.swift) 由调用方传入私有文件目录启用。默认只使用内存。按签发者、完整与增量端点顺序及委托证书区分清单组。逐分区检查完整和增量编号，以整组最早到期时间决定刷新。文件锁和原子替换保护整组更新。存储清单 DER、获取时间和失效标记，重开复核签名、范围、编号和时效。OCSP 响应不落盘。损坏时拒绝使用，清除缓存或更改配置会失去该组历史编号。摘要检测意外损坏，无法防止有本地写权限者恢复旧快照。

以下 Swift 接口是 PDFCore 的国密扩展，保留原有 `PDFDocument` 和单清单调用方式。

```swift
let partitions = try PDFGMEnvelope.RevocationSource(issuer: intermediate, partitions: [
    .init(urls: [olderFullURL, latestFullURL], signer: crlSigner,
          deltaCRLs: [olderDeltaURL, latestDeltaURL]),
    .init(url: signerStatusURL)
])
let service = try PDFGMEnvelope.RevocationService(
    sources: [partitions, .init(issuer: root, crls: [priorRootURL, rootURL])],
    cacheDirectory: privateCacheDirectory,
    maximumCRLBytes: 64 << 20
)
```

- [回归服务](../../Tests/pdf-recipient-fixtures.py) 只监听本机随机端口，以一次性 SM2 身份签发 OCSP 响应和 CRL。覆盖旧响应重放、错误签发者、未知状态、服务错误、拒绝重定向、定时更新、缓存复用、编号回退及增量吊销。以独立进程验证重开和损坏拒绝。覆盖 39 份内嵌清单、含 10 MiB 非关键扩展的签名清单、历史过期与最新失效。三本样书均验证多版本间接分区与增量混用的 SignedData 和 SignedAndEnvelopedData。

#### PDF 收件人选项

收件人选项沿用 PDFKit 的 `write(to:withOptions:)` 和 `dataRepresentation(options:)`。选项名及多身份解锁是 PDFCore 扩展。它们只影响导出副本。

```swift
let manager = PDFEncryptionRecipient(certificate: ownerCertificate)
let reviewer = PDFEncryptionRecipient(certificate: reviewerCertificate,
                                      permissions: .allowsContentCopying)
let options: [PDFDocumentWriteOption: Any] = [.recipientsOption: [manager, reviewer]]
let saved = document.write(to: url, withOptions: options)
```

- `.recipientsOption` 新建或整表替换，生成新种子和 MAC，未列入的旧收件人不能打开新文件。省略权限表示管理员，显式权限掩码只授予读取端权限。至少保留一位管理员。`.additionalRecipientsOption` 追加并保留旧信封，沿用原 MAC 策略。两者都重加密可达对象，不改源文件。整表选项仅用于单密钥整份公钥文档。禁止与密码选项混用。
- `encryptionFilterNames` 列出可编辑公钥会话的过滤器名，不含前导斜杠。`.filterRecipientsOption` 按名称替换并轮换对应种子，`.additionalFilterRecipientsOption` 追加收件人。两者传入 `[String: [PDFEncryptionRecipient]]`，同次导出仅选一种操作。未指定过滤器保留原信封。非默认过滤器的单个 CMS 信封只包含种子，收件人不可指定独立的正文权限。默认过滤器替换至少保留一个管理员。未知名称、重复收件人、空名单、混用整表选项或密码均拒绝。

```swift
let changes = ["Review": [PDFEncryptionRecipient(certificate: reviewerCertificate)]]
let updated = document.dataRepresentation(options: [
    PDFDocumentWriteOption.additionalFilterRecipientsOption: changes
])
```

- [独立验证](../../Tests/pdf-recipient-fixtures.py) 使用装有 pyHanko 0.38.2 的 Python 和支持 SM2 的 OpenSSL CLI（可用 `PDF_OPENSSL` 指定可执行文件），运行 `PDF_RECIPIENT_PYTHON=/path/to/python python3 Scripts/build.py pdf`。脚本在临时目录生成测试证书，通过 [Swift 客户端](../../Tests/PDFRecipientCheck.swift) 交叉验证旧子过滤器、独立密钥、名单变更、附件字节、密码轮换、独立和签名内嵌 MAC 损坏、非默认流的过滤器链、按名称更换收件人及样书签名重开。三本样书各自加入 X25519、X448 和 SM2 身份，逐一验证解锁和保存后读回。pyHanko 未内置 SM2 收件人，测试用 OpenSSL CLI 和 asn1crypto 单独封装和读取 SM2 密钥。s3 由 V1 无过滤器样例改写子过滤器名。未设置该环境变量时仅运行原有 PDF 回归。

组页后的保存和烧录导出会同步发送 `PDFDocumentDidBeginWrite`、每页配对的 `PDFDocumentDidBeginPageWrite` 与 `PDFDocumentDidEndPageWrite`、最后的 `PDFDocumentDidEndWrite`。通知对象为原文档，逐页通知的 `PDFDocumentPageIndexKey` 从 0 开始。组页时页面树已提前构建，通知覆盖对输出快照的逐页校验。烧录时通知覆盖逐页处理批注。单纯增量保存和内部 `serialized()` 快照不发进度通知。回调中对同一文档递归保存会失败。结束通知只表示页面处理结束，文件写入是否成功仍以 `write` 返回值为准。

独立阅读器通过导出工具栏和 macOS 文件菜单提供 `Export Flattened Copy`。确认时锁定修订号，在后台从当前副本生成扁平化数据，重开核对页数。过期修订、未确认的输入、只读文件和计算表单不允许导出。该操作不调用原件或书库写入接口，保留未保存状态和撤销历史。要继续编辑批注或保留交互链接，请使用普通存储副本。

[PDFDocument.copy()](Sources/PDFCore/Document.swift) 通过 `NSCopying` 复制内存中的编辑状态。副本保留来源 URL，保存到其他位置时请指定新 URL。副本与原件共享只读源数据，分别管理读取缓存、页面、批注、弹窗、墨迹、目录和待保存的元数据。内部链接指向副本中的对应页面。复制不要求草稿已经满足写出条件。已锁定文档的副本独立解锁，已解锁文档的副本保留当前读取权限。

对从文件载入的批注，`PDFPage.removeAnnotation(_:)` 后将同一实例加回原页，可恢复原有绘制顺序、弹窗、回复关系和外观资源。临时移除期间可以写出不含该批注的快照。加回时保留期间发生的字段编辑，未改动时无需重写原对象。页面只弱引用移除的实例。删页导致内部链接被清理时，同步调整仍存在的批注位置。文档副本独立保留删除结果。

[PDFAnnotation.copy()](Sources/PDFCore/Annotation.swift) 创建尚未附加到页面的新批注。副本有独立的标识、边框、墨迹和弹窗，文档内链接仍指向原目标页。跨文档插入内部链接前需重新设置目标。表单副本保留原字段名，同一表单中新增独立字段前请指定未占用的名称。复制密码字段时清空当前值和默认值。写入范围仍受新建批注和表单类型支持情况限制。

用 `PDFDocument()` 创建零页文档，用 `PDFPage()` 创建 612 × 792 点的独立空白页。插入前可以调整页面框、旋转和添加批注。第一张导入页通过页面复制器写入新的目录，不带入来源文件的目录动作和历史修订。移除最后一页会清空内存中的页面树、选区和目录，允许继续插页。空文档没有可保存的 PDF 数据，`write(to:)` 返回 `false` 并保留已有文件。

[PDFDocument.insert(_:at:)](Sources/PDFCore/Document.swift) 接收从零到 `pageCount` 的插入位置。需要具体错误时调用 `try insertPage(_:at:)`。插入仍属于其他文档或本书的页面时，原页保留在原位置，新页独立编辑。若需保留传入页面的对象身份，先用 `page.copy() as! PDFPage` 创建副本，或先从原文档移除该页。副本在插入前可以独立旋转、修改页面框和批注。插入已移除页会重新加载其批注。单页导出会清理指向未导出页的链接，导入时重新分配已有的批注名称，避免与原页尚未保存的批注冲突。无法导出时，`copy()` 仅提供已提交页面的快照，插入会失败。整本合并沿用原有批注名称。

[PDFDocument](Sources/PDFCore/Document.swift) 的 `exchangePage(at:withPageAt:)` 和 `removePage(at:)` 使用从零开始的页索引。写入器先生成新修订，重开校验页树和几何，再更新已取得的页面对象。批注和文字选区跟随页面。删除页会移除指向该页的链接，保留页上的批注按新的数组位置写回。删除会重建目录，调用方需要重新读取 `outlineRoot`。越界、权限不足或不能安全修改时，文档保持原状。

`PDFPage.dataRepresentation` 包含当前页尚未保存的批注，导出时重建可达对象图，排除旧修订历史。共享资源和元数据仍可能保留。普通删页采用增量写入，历史修订里仍有被删页面。需要永久删除敏感内容时应使用脱敏功能。

### P2 与 P4 的文件编辑会话（历史记录）

已移除的 SwiftUI 阅读器曾持有一份不可变阅读快照和一个编辑会话。阅读、选词、跨页拖选、搜索与批注使用从 1 开始的页码，坐标以裁切和旋转后的页面左上角为原点。字符位置只对创建它的修订有效。点击目录和链接可以跳到页对象对应的当前页，外部链接只开放 HTTP 与 HTTPS，由用户点击打开。选择 MVG 时绘制失败直接报告错误，不自动切换到 Quartz。

[PDFLabelCore](Sources/PDFLabelCore/PDFPageLabels.swift) 组合原生页码规则，旧阅读器与独立阅读器共享解析规则。独立阅读器的页码按钮打开当前绘制后端生成的缩略图，输入物理页序或完整印刷页码可筛选。页码重复或印刷页码与物理页序冲突时列出全部匹配页。无效页码树不阻止按物理页序阅读。

宿主的页面显示菜单提供当前文件副本入口。ReaderBookView 直接创建 PDFViewer。选中修订时，宿主先取得本地或云端修订文件，按稳定页面标识换算起始页。目标页被删除时按阅读进度定位。窗口保留打开时的书库版本，收到其他窗口的修订切换通知时不会更改编辑会话的写入目标。即使新旧修订的内容相同，旧窗口也不能向新修订写入。工具栏可切换绘制后端。文件编辑使用 PDF 内的批注和书库批注快照。译稿底本预览按已核对的版本只读打开，不创建编辑器，也不提供写回和批注同步。

宿主和独立阅读器使用 MVG Metal 绘制正文和缩略图。已安装页面驱动时，绘制失败不会切换到系统 PDF 栅格器。PDFCore 独立使用时，将自研页面程序的路径、字形和图像回放到调用方提供的 CGContext。Quartz 页面绘制只用于测试对照，见 [ReferencePage.swift](../MVG/Tests/PDFCoreTests/ReferencePage.swift)。

交互显示根据页面缩放比例计算可选内容。带 NoZoom 和 NoRotate 的 Text 便签使用已有的普通外观，保持左上角锚点与屏幕点尺寸，抵消页面旋转。颜色数组和外观字典均为空的透明链接仅参与命中。未知混合、可选内容与无法安全解析的外观仍报错，不能通过省略批注来显示页面。打印、原生遮盖、导出及直接指定后端的测试不走显示兼容逻辑。

验收覆盖混合透明组 PDF 的单页重试、邻页恢复、取消及无效请求、便签旋转和缩放。三本标准样书共 352 页在 macOS 和 iPad 真机均逐页完成 MVG 和 Quartz 绘制。六页批注样书的第 4、6 页由 MVG 绘制，其余页走 Quartz。该结果仅证明交互显示可用，不能据此推断所有字形轮廓、打印或原生遮盖都受支持。

独立阅读器支持书库进度、书签增删和跳转，以及继续阅读请求。宿主先核对文件摘要，再核对增量文件开头是否完整保留选定版本的字节。通过验证后，[页面映射](Sources/PDFCore/Editing.swift) 使用原页面对象编号和代次，双向换算当前页序与书库页序。撤销、重做和保存重开都会重建映射。书库进度和读完状态沿用选定版本的页数，编辑本身不提交新进度。新增空白页、复制页以及无法核实来源的重写文件不写入书库进度，也不能添加书库书签。跳转到已删除的页面会提示该页不可用。页内位置取视口与纸面交集的中心，经裁切和旋转的逆变换还原到 PDF 用户坐标。书签、继续阅读和首次打开按该点定位，窗口缩放和同页编辑尽量保留当前焦点。目标点超出裁切框时按页定位。只有确认目标区域进入视口后才回报页内位置，同页滚动也会更新进度。

独立阅读器打开文件时，ReaderLibrary 以校验过的磁盘字节为基础，在内存中合入书库批注。原生批注沿用已有外观，书库新增的标记写入对应页面。查看和关闭不写文件。保存时校验打开时的磁盘内容、修订标识和书库批注版本，另存副本包含当前显示的批注。保存 PDF 本身不会修改书库批注。重开时，若书库版本未变化，保留文件中修改后的备注和删除结果。发生书库更新时按页面标识合入新版本。无法核实来源或无法安全合入批注时，查看器提示用户，保留原文件阅读和副本导出，关闭原位保存。

保存后可单独选择“更新书库批注”。确认后，ReaderLibrary 核对磁盘内容、当前修订、批注清单和书库版本，按原页对象匹配稳定的页面标识。支持同步已有批注的备注、移动和删除，以及独立编辑器创建的便签、文字标记、文本框、图形和手绘。新增图章和回复只保留在文件内。插入页、复制页不参与同步，移除整页不会删除对应书库记录。识别到批注标识冲突或受保护的清单条目时停止更新。更新后重新读取快照，防止后续保存沿用旧版本。

直接打开时，宿主通过 PDFViewerFileAccess 提供读取和写入方法。在 Synomancer 中，“保存”提交当前草稿并直接写回。“另存为”在 macOS 使用保存面板，在 iPad 使用文件选择器。写出成功后打开新文件，普通单文档窗口关闭来源，分屏保留原会话。“导出 PDF 副本”不切换窗口，也不清除来源的未保存状态。独立 PDFViewer 的覆盖按钮仍要求确认。ReaderLibrary 在协调写入期间校验来源、修订、上次保存的摘要和当前磁盘内容，文件已改变时拒绝覆盖，保留编辑会话。首次保存会保留原件供书库定位与引用继续使用，保存记录同时标明来源修订。独立阅读器重开同一修订时读取上次写出的版本。切换到其他修订时读取对应的不可变文件，独立编辑器拒绝覆盖另一分支的输出，可另存副本。旧保存记录按未选修订处理。独立编辑器内再调整页序后，不会将这些变更写入书库修订的页面标识表。另存副本通过系统文件选择器完成。从原阅读器弹出的副本编辑器不提供覆盖原文件的操作。运行 `bash Tests/run-reader-library-tests.sh --pdf-save output/pdf/*.pdf` 检查样书修订的连续写入、重开和切换保护。

[引用原文预览](../../Applications/Synomancer/Reader/ReaderCitedPDFView.swift) 使用 MVG 显示只读快照。打开前校验文件指纹、书库版本、页标识和复制权限。文本引用按 UTF-16 范围映射到独立引擎的字形簇，保留连字、组合字符和隐藏 OCR 层的四角坐标。扫描区域和纯位置引用从 PDF 用户空间变换到裁剪、旋转后的页面。首个目标区域进入视口且该页图像准备好后才显示内容。纯位置引用不增加高亮。

非加密 PDF 的整书摘要正文和对照表按页取证通过 [ReaderCitedPDFSource](../../Applications/Synomancer/Reader/ReaderCitedPDFResolution.swift) 生成引用。快照读取前核对文件指纹和物理页标识，按 UTF-16 保存范围，回读文字及可见四边形后才接收证据。摘要分段失败时保留已核验片段并降低覆盖等级，无法解析正文时仍可提供已核验的 OCR 区域。旧窗口的选区、加密会话和依赖原有搜索索引的取证仍使用 PDFKit。运行 `bash Tests/run-reader-library-tests.sh --pdf-summary-citations output/pdf/*.pdf` 检查逐页摘要、对照表保存和引用重开。

[旧引用校验](../../Applications/Synomancer/Reader/ReaderCitedPDFResolution.swift) 优先使用原页原范围。只有单页单范围且校验失败时，才在受限窗口内核对旧分隔符、脚注和连字规则。移动后的片段须通过文本摘要检查并在同页唯一。无法确认时报告原文不可用。校验不改写正文或既有引用。运行 `bash Tests/run-reader-library-tests.sh --pdf-confirmed-navigation` 验证预览定位，使用 `bash Tests/run-reader-library-tests.sh --pdf-citation-books output/pdf/*.pdf` 逐页生成旧引用并对比文字和选区位置。

笔记摘录保存、写作来源复核、原文提取与跨版本重新定位共用 PDFReadingSnapshot，按字节数和指纹校验同一份数据。同步事务内独占阅读快照，异步阅读器在 actor 内持有同样的实现。重新定位按新版本的 UTF-16 页内范围记录候选，跨页保留有限的前文。OCR 缺页中断检索，已识别为空的页可跨过。重复文字由读者选择。运行 `bash Tests/run-reader-library-tests.sh --pdf-excerpt` 检查摘录保存、重新分页、重复内容与扫描页。

云端修订安装与备份恢复在写入书库前用 PDFCatalogSource 检查页数和嵌入批注清单。按页标识还原物理页号，从 Annots 读取 NM，要求清单中的每个名称只出现一次且位于指定页，批注类型和矩形必须有效。检查不修改页面，也不从文件中删除批注。运行 `bash Tests/run-reader-library-tests.sh --pdf-annotation-snapshots` 核对批注的版本、删除顺序和恢复结果。

笔记内嵌 PDF 页以原始版本或指定修订的页标识绑定。PDFCatalogSource 检查页数、加密与复制权限。预览在阅读租约内读取已核验的文件快照，按旋转后的裁切区调用 PDFMetalDocument 输出 PNG。返回前复核书库分区、笔记状态、文件标识和页序。下载历史页时只接受绑定版本。运行 `bash Tests/run-reader-library-tests.sh --pdf-embeds` 验证裁切旋转、权限、替换文件、重排与备份恢复。运行 `bash Tests/run-reader-library-tests.sh --pdf-embed-books output/pdf/*.pdf` 核对样书首页、中间页和末页在重开后生成相同的图片。

整书翻译的目录、正文和原文定位使用 PDFReadingDocument 和 PDFPageRef。ReadingLines 依据字形和 ActualText 聚合行片段，按裁切区过滤，在栏间留白处拆分，逆变换回未旋转的 PDF 用户坐标。宿主再按栏分组、匹配题注。没有可用正文时才使用 OCR 缓存或 Vision。原阅读器的选区翻译和翻译结果显示仍有 PDFKit 依赖。运行 `bash Tests/run-reader-library-tests.sh --pdf-translation-books output/pdf/*.pdf` 可检查有文字的整书样本。

独立阅读器可用 Identity-H、ToUnicode 和字体描述符读取未嵌入字形的 CIDFontType2 隐藏 OCR 层。不可见文字参与搜索与选择，绘制时仅推进文字矩阵。缺失轮廓的可见文字仍报告错误。

独立阅读器的“识别当前页”使用 MVG 生成不含批注的页面位图，按当前修订的原生词框去重。[OCR 写入器](Sources/PDFCore/OCRTextLayer.swift) 按未旋转的 PDF 坐标追加隐藏文字，保留原有资源和批注。重开验证后才进入撤销记录。加密只读会话不提供写入。

阅读器的 OCR 通过 PDFReadingSnapshot 打开文件并检查复制权限。加密文档只在解锁会话中识别。独立解析器按字形位置和词间距提取原生词框，供 Vision 区域结果去重。遇到无法解释的页面时保留识别结果，可能与原生文字重复。OCR 输入位图由 PDFMetalDocument 绘制。缓存版本 4 保留旧版读取能力，按页与区域刷新。运行 `bash Tests/run-reader-library-tests.sh --pdf-recognition` 验证真实 Vision 识别、缓存升级和加密文档权限。

[全文搜索](../../Applications/Synomancer/Reader/ReaderPDFSearch.swift) 使用 PDFReadingSnapshot 提取原生文字。索引版本升为 4，旧偏移不会用于新查询。行和词携带原页的 UTF-16 区间，覆盖重复文字、跨行 ActualText 和补充平面字符。分栏投影保留不连续片段，阻止跨栏误匹配。曲线文字的跨页搜索只在带结构树的文件中扫描轮廓页。带字宽、描述符和 ToUnicode 的内嵌 Type 1 字体可以独立提取文字，显示可见字形仍需可用轮廓。

书内 AI 和知识库使用独立页面核对原文、页标识、指纹和复制权限，生成带区域的引用。旧阅读窗口仍使用 PDFSelection 显示选区，如果两个引擎的页文字仅有空白差异，按非空白字符顺序映射。多栏页面内容顺序不同时，在同页匹配原文，再用独立引擎的首字形中心核对候选选区。没有唯一命中时拒绝跳转。跨行引用保存去除排版间隙后的原始区间，重开时核对文字摘要。运行 `bash Tests/run-reader-library-tests.sh --pdf-search-pages` 验证换行、分栏、跨页和旧窗口定位，使用 `--pdf-citation-books output/pdf/*.pdf` 逐页核对样书的搜索命中、上下文、引用重开和旧引用兼容性。

书库知识索引和书内 AI 搜索共用 PDFDocumentRef 的 OCR 缓存读取路径。读取前检查复制权限、加密状态、页数及页标识唯一性。按原始用户坐标过滤不属于当前页或超出裁切框的文字，只在确定阅读顺序时使用页面旋转角。知识库引用重新核对文字、区域及修订后直接使用 OCR 坐标。原生文字选区和旧窗口显示仍依赖 PDFKit。运行 `bash Tests/run-reader-library-tests.sh --pdf-cached-ocr output/pdf/*.pdf` 验证四种旋转、偏移裁切框、无效页映射、知识库引用和样书逐页模拟缓存。真实识别另由 `--pdf-recognition` 检查。

[PDFCatalogCore](Sources/PDFCatalogCore/PDFCatalogSource.swift) 是独立的 SwiftPM 产品，通过 PDFCore 使用 PDFObjectStore。书库和独立阅读器共享[文档检查](Sources/PDFCore/NativeFields.swift)。书库检查元数据、加密状态、封面权限与逐页批注类型。只有链接或静态控件的普通 PDF 可直接完成批注检查。书库导入原生批注、补录旧版几何数据和将修订替换为原件时，使用同一个 PDFDocumentRef读取批注。

[原生批注导入](Sources/PDFCore/PDFCatalogAnnotation.swift) 在过滤控件、链接、锁定条目和审阅回复前，统计整页 Annots 数组中的 NM。唯一且非空的名称作为标识，其余使用原始数组下标。导入保留未旋转 PDF 用户坐标，按回复链的时间和原始下标选取最新审阅状态。未支持的条目不转换为书库标记。宿主读取文字标记、便签、墨迹、图形、文字框、引线及印章，保留已有记录与删除历史。替换原件时先按修订清单匹配，再按旧物理页和原始标识查找来源。文字框仅从 DA 和 DS 恢复基础字体、大小和颜色，缺少字体时可能和原作者设置不同。旧阅读窗口的批注对象和导出仍使用 PDFKit。

运行 `bash Tests/run-reader-library-tests.sh --pdf-native-import` 核对混合批注、重复名称、编辑删除与回复，`--pdf-version-management` 检查版本替换。独立目录客户端也会重新打开样书批注副本并检查八类标记。

检查同时遍历 AcroForm 字段树与页面控件的父链，识别无可见控件的签名字段和未登记的控件。只读取动作字典，不执行动作。签名标记、XFA、无法解析的计算顺序、未支持的脚本、表单提交或导入等会使独立阅读器进入只读状态，书库不将其标记为已迁移。循环、损坏或超过遍历预算的字段也按只读处理。检查不验证数字签名。旧阅读器仍保留受限表单计算、引用创建、朗读和打印等 PDFKit 路径。运行 `bash Tests/run-reader-library-tests.sh --pdf-calculated-form` 核对导入、保护和旧计算路径。

[计算表单](Sources/PDFCore/FormTransaction.swift) 支持最多 64 步 CO 计算，要求每个具名顶层文本字段只有一个页面控件。可使用合并控件或单独的子控件。检查字段与页面的对应关系，确认字段名称唯一、公式引用存在、所有计算动作都在 CO 中。仅运行应用内置的 [PDFFormula 解析器](Sources/PDFCore/PDFFormula.swift)，将 PDF 中的表达式作为数据传入。支持受限算术、字段引用、汇总函数、定点格式和两位小数输入检查。其他动作、密码控件、共享控件及复杂层级的计算表单保持只读。

计算表单只允许填写输入字段。保存前按 CO 顺序更新结果和外观，重新读取并核对字段位置、公式和全部字段值，成功后发布单次可撤销修订。编辑器拒绝直接修改结果、旋转、页面重组、正文纠错和 OCR 写入。普通表单保留原有编辑能力。

书库的 `.saveForm` 在入队和重放时使用独立目录检查，只有保存表单允许通过受支持的计算规则。重放直接复制已核对的输入，保留增量历史、字段外观和原始字节。旧窗口从具名、无重名的文本控件收集值，在没有待分离的快照批注时用独立引擎打开已核对身份的源文件，写入变化的输入字段，重开并比对全部值。混合控件、已有快照批注和不支持的文本外观仍可能使用 PDFKit 生成输入，复杂样式的书库批注合并仍使用 PDFKit。`--pdf-calculated-form` 验证两次增量保存、受保护文档拒绝和合计值，`--pdf-insertion` 同时验证按钮快照在队列重放前后逐字节一致。

[批量脚本](../../Applications/Synomancer/Reader/ReaderPDFScript.swift) 通过独立编辑器读取可见文本字段、写权限和页面方向。仅用户主动运行的脚本获得独立上下文。预览生成候选文件，导出复用已核对的字节，源文件保持不变。脚本不接收隐藏控件和密码值。增量副本仍包含历史字节。运行 `bash Tests/run-pdf-independent.sh` 通过独立脚本客户端核对两次填写、预览、导出和链接依赖，宿主的 `--pdf-calculated-form` 同时验证旧阅读器的互操作性。

独立阅读器的书库选区可保存到笔记或发送到收件箱。调用 [摘录校验](../../Applications/Synomancer/Reader/ReaderCitedPDFResolution.swift) 时，将当前物理页映射回打开时的版本。书库重新核对文件、版本和不可变前缀，逐页比对全文，再把 UTF-8 字节范围换算为 UTF-16 引用范围。引用须在原版本中解析出同一段文字和可见高亮区域。没有原页的插页、无法定位的重写文件、选中页正文变化、加密或禁止复制的文档不创建文字摘录。直接打开文件和译稿底本不提供此书库操作。旧窗口的 PDFKit 选区转换集中在 [ReaderPDFKitSelection](../../Applications/Synomancer/Reader/ReaderPDFKitSelection.swift)，共享 OCR 和段落排序无需导入 PDFKit 或 SwiftTextPDF。

独立阅读器按当前修订向宿主提供查找、跳页、高亮、朗读、撤销、重做、保存和另存命令。分栏只发布活动窗格的菜单命令，关闭检查则保留各标签两侧的编辑状态。关闭标签、替换对照页或通过接力阅读替换主文档前检查受影响的修订。正在编辑批注或写入时阻止关闭。仅有一个修改且能写回时可以保存并关闭，写入失败、账户或修订变化时保留视图。多个修改需逐一保存或明确放弃。文件离线时保留未保存的页面以便导出。macOS 关窗和退出时检查窗口内所有标签和分栏。若有未保存的修改或正在执行的操作，取消关闭并允许返回对应标签。保存和放弃仍通过标签页的修订检查执行。

[独立阅读器朗读](../../Applications/Synomancer/Reader/ReaderPDFNarration.swift) 从当前修订按页提取正文和已写入的 OCR 文字。禁止复制的文档不开放朗读。可从本页连续朗读，或只朗读当前选区。跨页选区按页裁剪，跳过没有文字的页面。SwiftText 按句子或段落分段，按语言切分。选区的 UTF-8 字节范围转换到朗读流的 UTF-16 位置，字形位置使用页面左上角坐标，横排和旋转文字分别合并相邻字框。宿主负责播放、暂停、继续和停止。独立窗口单独绘制朗读高亮，离开窗口或修改修订会停止该会话。当前按内容流顺序阅读，未套用旧窗口的图表和重复页眉过滤。运行 `bash Tests/run-reader-library-tests.sh --pdf-independent-narration output/pdf/*.pdf` 检查中文样书的文字与高亮位置。窗口检查模拟播放状态，验证跟随和清除高亮。

[独立阅读器打印](../MVG/Sources/PDFViewer/ViewerPrinting.swift) 使用当前修订，包括未保存的编辑。Mac 工具栏与文件菜单共享活动标签页的命令。普通文档在内存中把带有打印标记且未隐藏的静态批注外观合并进页面内容，保留页面矢量指令。合并后的内部数据含旧版本，只对系统打印上下文绘制指定页，不把原始字节交给打印服务。无法生成所需外观或无法安全合并时报告错误。

只读文档（包括加密或受保护的表单）先检查打印权限，允许打印时使用 MVG 逐页生成最高 150 dpi 的图像，长边最多 4096 像素，每页最多约 1200 万像素。打印用的 PDF 缓存在内存中，按页检查 256 MiB 上限。屏幕、打印和识别的批注规则分别参与 MVG 缓存匹配。禁止打印时不提供命令，准备阶段也会拒绝。

[外部批注外观](Sources/PDFCore/GeneratedAppearance.swift) 优先读取作者提供的 AP。没有 AP 时，按 PDF 用户空间中的矩形、端点、顶点、四边形或墨迹路径生成矢量指令。支持常用几何批注、便签、文字标记、简单链接边框和左对齐的普通文字框。文字框从 DA 提取字号和颜色，使用 HB 系统字体生成轮廓。便签使用统一图标，字体与图标可能和原应用不同。屏幕与打印复用相同指令，编辑批注时写入标准 AP/N 外观流。只读打开不修改文件。富文本、测量、特殊线端、混合模式、无外观的签章等仍可能报告不支持。

普通 AcroForm 文本框和复选框缺少 AP 时也能显示和打印。文本框沿 Parent 链查找字段值、标志、字号、颜色与对齐方式，DA 和 Q 可以使用 AcroForm 默认值。使用 HB 系统字体生成轮廓，支持 MK 背景和边框。密码框不提供明文值或备注，也不从密码生成轮廓。增量保存保留源字节，不能用于删除原文件中的敏感信息。

填写支持合并控件或仅有一个子控件的直接父字段。文本值写入字段 V，外观写入控件 AP/N。复选框保留原有状态流，缺少 AP 时生成 Off 和选中两种状态，优先沿用已有导出名，未知时使用 Yes。字段 V 和控件 AS 一起更新。只读、密码、带动作的控件以及共享或多层父字段拒绝填写。单选组、组合框、复杂富文本和旋转控件仍有外观生成限制。

宿主书库保存修订时对已复制的文件检查页标识、页数、签名、加密和表单保护。旋转、分组移动、缩略图重排和插入空白页按页标识解析为物理页序，使用独立编辑器追加一次增量更新，保留原对象与旧字节。正文、图片、位移和尺寸命令在入队时已写入快照，恢复时直接复制。发布前通过 CGPDF 重新核对页数、可编辑性及批注清单。旧窗口的内容编辑工具、表单和其它结构变更还没有全部迁移。运行 `bash Tests/run-reader-library-tests.sh --pdf-journal output/pdf/*.pdf` 检查样书旋转、逆序后的逐页文字与标签、空白页、链接、批注、恢复、写入失败和重复提交。

重排时只替换每个父节点的 Kids 数组一次，保留页对象和内部跳转目标。跨分支移动时将原页继承的页面框、旋转和资源写入页字典。页码标签按原页顺序映射到新位置。某些旧快照中的链接同时包含有效的 Dest 和以名称代替目标页对象的 GoTo 数组。重排时仅在 Dest 指向保留页且两种视图类型一致时，用 Dest 修复该间接批注的 GoTo 目标。书库插入的空白页沿用前一页的 MediaBox 和旋转角度，以编辑操作 ID 标识新页。带结构树的文档可通过保留页集合导出或删除其他页面。单页导入空白文档时沿用原页的结构树和语言。

带标签文档可在首尾和页间插入，按插入点两侧分别保留各自的结构元素顺序。导入元素的顶层父引用指向宿主结构树，原文档语言下移到未指定语言的导入顶层元素。合并 ParentTree 时重新编号导入页面、表单流和批注的父键，保留流内 MCID。ClassMap 重名时为导入样式分配独立名称并更新结构元素中的 C。仅一方有标签时保留已有结构并将 MarkInfo 的 Marked 设为 false。

合并 RoleMap 前分别在两份文档中解析别名链，同时检查结构元素直接使用的角色。两边同名异义，或一方的别名占用另一方的最终角色时，给冲突的别名分配新名称，并更新所属结构元素的 S。链接动作的 S 和批注颜色 C 保留原值。读取遇到循环映射时放弃标签顺序并保留页面文字，合并时拒绝循环或超过 64 层的映射。

[页间插入](Sources/PDFObjectStore/StructureSplice.swift) 按页面归属拆分跨界的结构节点，更新子元素的 P 引用和跨页段落中标记内容及批注的反向索引。含 ActualText 或 Alt 的跨页节点保留整棵子树，插入内容在结构顺序上排在该节点之后，原有页面的物理顺序不变。原结构元素仍直接拥有原页内容时，沿用宿主 ParentTree 的分支，按新键范围追加导入的叶节点，避免展开稀疏数组。

结构元素同时有 ActualText 和 Alt 时优先取 ActualText，外层描述覆盖内层描述。连续朗读在遇到该元素的首个可见文字片段时读一次描述，定位区域使用该页对应的字形。从后续页面重新开始朗读可再次读出描述。选区朗读、查找和复制使用页面文字。部分导出或删除页使元素丢失部分内容引用时，清除不再适用于剩余内容的整段描述。带 MCID 和结构描述的图片通过 narrationRuns 进入朗读序列，使用页面变换、矩形裁剪和 Form 边界定位高亮，跳过装饰图片。图片没有可选文字范围，纯图片页的描述也不会写入页面文字或 taggedRuns。非矩形裁剪只取外接框，未对透明像素进行轮廓分析。

[结构元素 ID](Sources/PDFObjectStore/StructureIDs.swift) 按字节比较，十六进制和字面量写法可以指向相同的 ID。合并时保留宿主 ID，导入元素重名时分配新 ID，同步改写表格属性中的 Headers。拆分跨页元素时原 ID 留在前半段，后半段使用新 ID。按保留的结构元素重建 IDTree，每个叶节点最多 128 项，分支边界按 ID 字节序写入。

[页面裁剪](Sources/PDFObjectStore/PageRemoval.swift) 按原顺序保留结构元素、标记内容引用和批注引用，按原 MCID 重建 ParentTree，编号空位写为 null。对带交叉引用 Ref 的结构树拒绝裁剪。分离部分页面为独立副本时保留链接外观，去除链接的 JavaScript 主动作，避免副本执行针对源文档的导航脚本。原文档删除页时继续拒绝残留脚本。

书库的删除页和仅保留选中页通过 [PageRemoval](Sources/PDFObjectStore/PageRemoval.swift) 一次提交一个增量修订。保留页延续原来的页对象、页标识和标签，清单只保留仍在文档中的批注。移除指向已删页的打开动作、命名目标、内部链接和目录叶项，有保留子项的目录标题保留层级并取消失效跳转。重开后遍历当前目录可达对象，发现仍指向已删页或其批注的引用时拒绝发布。删除含表单控件、页面动作或文章线程的页面暂不支持。增量修订保留原始字节，不能用作脱敏或安全删除。独立窗口的单页删除仍采用较严格的拒绝悬空引用策略。

[书库批注快照](Sources/PDFCore/AnnotationSnapshot.swift)在入队时按页标识和 NM 名称核对上次修订，等待同步的批注沿用原对象。已有删除记录时移除旧对象的页面引用，其余批注按书库顺序写入。保存后核对页对象、批注数量、名称、作者、内容和外观，发布前再检查清单。锁定、重名、跨页错配和带关联回复的条目拒绝直接移除。增量删除不擦除历史字节。

便签、四种文字标记、固定及可变宽度笔迹和手写签名、文字及图片印章、键入及图像签名、矩形、椭圆、箭头、折线和多边形、普通及带样式的文本框、行内便签和引线批注使用独立写入器。页面旋转、移序、插入、保留、删除、目录和链接编辑在无表单且可核对原生批注来源时直接使用已核对身份的源文件。图形和笔迹复用阅读器的矢量路径生成外观流，另存端点、顶点、线宽、虚线、云线和填充色等标准字段。变宽笔迹保留中心线和标称宽度，其他软件重新生成外观时可能丢失宽度变化和图案。批注合并由独立写入器完成。无法安全解析或匹配的编辑会停止入队。运行 `bash Tests/run-reader-library-tests.sh --pdf-annotation-snapshots` 验证两种阅读器的重开结果、版本冲突和删除。独立样书测试还会新增和删除便签、保存重开虚线填充椭圆，保存重开透明签名，并核对已有链接及正文。

[原生批注合并](Sources/PDFCore/AnnotationSnapshot.swift) 首次保存时核对原文件指纹、长度、导入版本和页序，按原始 Annots 下标匹配已导入记录，包括无名、同名批注。复核类型、标志、名称、矩形和正文后，为当前页生成引用原有 AP 与资源的新批注字典，保留未知字段和数组位置。只修改备注或平移时沿用原始图案，并同步移动原生几何。后续修订用清单标识和版本复用未改动的对象。只删除有明确删除记录的原生批注。链接、锁定项和等待同步的记录不参与替换。缩放图章时修改 Rect 并复用原始 AP。手绘和图形修改线宽、颜色或几何时重新生成外观，沿用当前页分配的批注对象引用，保留弹窗及讨论关系。旧窗口交付的快照若已移除书库图章，按校验过的原书、页标识和批注身份查找外观，复制所需资源并重新编号。对于旧窗口遗漏 Length 的未压缩 FontFile2 字体流，使用 Length1 后必须能在相应位置验证流及对象的结束标识。运行 `bash Tests/run-reader-library-tests.sh --pdf-original-drawings` 检查带签名的图章、手绘和窗口快照。

外部 FreeText 改字和缺少 AP 时共用[外观生成器](Sources/PDFCore/GeneratedAppearance.swift)。只解析 DA 中的字体、字号及灰度、RGB、CMYK 颜色指令，按系统字体匹配，无法保证还原嵌入字体。支持 Q 对齐、直角旋转、RD 边距、虚线边框及 CL 两点或三点引线，箭头可为空、开放或闭合。改字后使用 HB 生成文字轮廓，保留其他字典字段。独立编辑器遇到 RC 富文本或 DS 样式会拒绝重建，书库也会阻止无法重建的文本编辑。

[带样式文本框](Sources/PDFCore/StyledText.swift) 使用 HarfBuzz 排版多行文字。行内便签按裁剪框和旋转方向计算尺寸。引线保存标准的 IT、CL、LE、RD 和 BS 字段，Rect 包围文字、折点、箭头和线宽。移动时同步平移 Rect 和 CL，保留相对边距。独立编辑器重新打开本应用写入的批注后，使用保存的字体、字号、旋转角度、前景色、背景色及边框透明度重新生成矢量外观。批注内使用统一文字样式，未解析外部 RC 富文本。窗口提供字号、旋转、文字和底色选项，按可用边距选择引线朝向。样书测试保存、重开、移动、改字后再次保存并核对批注标识和正文。

[矢量印章](Sources/PDFCore/VectorStamp.swift) 通过 HarfBuzz 排版文字并按字形轮廓边界缩放，保存标准名称和矢量外观。支持普通印章、勾叉符号、标签、修订日期、键入签名和四分之一圈旋转。独立窗口新建的自定义文字章和键入签名将标签放在 Contents，使用 SynomancerStampAngle 记录相对 PDF 用户空间的角度，重开改字时同时更新外观。标准章、书库快照和其他阅读器生成的印章将备注与外观分开，编辑备注不覆盖原有图案。字形轮廓不计入页面正文，字库缺失可能影响重新编辑时的字形。

[图片印章和图像签名](Sources/PDFCore/StampImage.swift) 使用 Stamp 批注、Form 外观和 Flate 压缩的 RGB 图像。透明度单独写入同尺寸的 8 位灰度 SMask。MVG 解析 Decode 后将颜色预乘，拒绝嵌套蒙版、Matte 和不同尺寸的蒙版。签名图像按比例居中，保留透明背景、着色及四分之一圈旋转。此功能只添加可见签名图案，不创建证书签名。独立阅读器的工具菜单可在当前页插入图片或签名，随后进入移动模式。PDFViewer 通过 GraphicsCore 的 ImageDecoder 调用 CImageCodec，支持 PNG、JPEG、TIFF、GIF、BMP、WebP、JP2 和 J2K，暂不支持 HEIC。文件上限为 32 MiB，首帧按方向校正并缩至最长边不超过 2048 像素，直接从预乘 sRGB RGBA8 拆出 RGB 和软蒙版。

书库的[链接编辑](Sources/PDFCore/LinkEditing.swift)在恢复队列时按稳定页标识、PDF 用户空间矩形和同位置序号找到原链接。新建页内链接按目标页旋转方向和裁切框左上角写入 XYZ，网址只接受不带凭据的 HTTP 或 HTTPS。改写目标时保留批注位置和层叠次序，移动或缩放同步调整 Rect 与 QuadPoints，保持原始动作和命名目标。锁定、隐藏、带附加动作或结构树关联的链接拒绝修改。无需分离批注或保存表单时，窗口直接提交已核对身份的源文件。运行 `bash Tests/run-reader-library-tests.sh --pdf-editing-gaps` 核对重叠链接，`bash Tests/run-pdf-independent.sh` 逐页核对样书链接和重开结果。

书库的[目录编辑](Sources/PDFCore/OutlineEditing.swift)使用编辑前的路径、预期标题和插入位置，支持同级插入、改名、删除子树、指定目标页或位置、上移、下移、缩进、减少缩进和跨层拖放。原始对象保留命名目标、动作、显示参数和样式，内嵌目录项在需要引用时分配对象编号。写入时重建父子和兄弟引用，按展开状态计算可见条目数，保存重开后核对页对象、标题、目录结构和目标字段。拒绝过期路径、循环引用、将节点拖入自身子树，以及深度超过 128 或总数超过 50,000 的目录。删除保留历史字节。

所有书库编辑命令的重放已脱离 PDFKit。ReaderLibrary 的入队批注合并已移除 PDFKit。旧窗口交付输入文件和部分内容编辑仍依赖旧实现。运行 `bash Tests/run-reader-library-tests.sh --pdf-outline output/pdf/*.pdf` 检查目录编辑、队列恢复和两个阅读器的重开结果。独立样书检查还会对原文件追加目录并改名，逐项核对原目录。

书库合并导出由 [PDFEditingDocument.merging](Sources/PDFCore/PageInsertion.swift) 完成。按选定修订读取各书的批注快照，核对页序、权限和清单，再按顺序追加页面。每本书的目录归到同名分组，分组跳转到对应的首页。导入目录与链接共享页面映射，同名目标按来源文档解析，保留嵌套结构、折叠状态和视图参数。首本文档提供目录以外的主文档设置。导出时从当前 Root、Info 和 ID 遍历对象并重新编号，写入全新的交叉引用表，排除旧修订和不可达对象。仍被引用的元数据及附件会保留，合并不提供脱敏保证。合并沿用插页的对象及资源限制，不支持的文档或批注快照会明确报错。

审阅状态通过指向批注的 IRT 回复保存。替换批注时将原审阅链合并为最新状态，保留审阅者和时间，删除批注时同步移除审阅链。未修改的云端快照继续保留原回复，普通讨论回复和弹窗按页维护。

[关联批注](Sources/PDFCore/AnnotationMove.swift) 按当前页的 Annots 下标追踪 IRT、Popup 和 Parent。独立查看器可回复、继续回复、修改备注和移动批注。回复写入 Text 批注并附带关闭的 Popup。列表展示被回复的内容，弹窗本身不参与点击命中。编辑或书库保存时复制受影响的整组对象，重连引用，其他页共享的原对象保持不变。明确删除父项时一并移除弹窗和审阅状态，普通回复成为独立批注，其子回复保持原有层级。底层快照调用默认拒绝分离回复，调用方须显式开启。遇到锁定关联、循环引用、弹窗双向引用不一致或需要拆散分组时停止写入。

运行 `bash Tests/run-pdf-independent.sh` 验证样书合并、重开后逐页文字和目录分组，运行 `bash Tests/run-reader-library-tests.sh --pdf-journal output/pdf/*.pdf` 检查修订选择和合并期间的版本变更。

[纸张尺寸调整](Sources/PDFCore/PageResize.swift) 接收旋转后显示的宽高，单位为点，每边限制在 1 至 14400 点。独立窗口可调整当前页或全部页面，书库队列按稳定页标识选择任意多页。写入器保留页面对象、旋转和原内容流，通过前后两个流等比缩放、居中并裁切到原可见范围。新媒体框与裁切框一致，移除页面原有的 TrimBox、BleedBox 和 ArtBox。同步变换批注矩形、标记四边形、顶点、引线、内边距和墨迹点。外观流由新矩形定位。根据目标页的变换更新批注链接、目录、打开动作和命名目标中的 XYZ、FitH、FitBH、FitV、FitBV、FitR 坐标，保留未指定的坐标及缩放倍率。即使链接位于未选页面也会更新目标位置。远程跳转不参与变换。独立窗口点击链接和目录时将目标页的用户坐标映射到视口，矩形目标取中心，未指定的轴按显示页左上角定位。窗口沿用当前缩放倍率。遇到共享批注、非标准页面单位、测量标记或不支持的视口时拒绝修改。导出后再次校验页序和尺寸，整个操作只生成一次撤销记录。运行 bash Tests/run-reader-library-tests.sh --pdf-grid-library output/pdf/*.pdf 检查链接、原始文件、未选页面和旋转裁切。

书库的跨文档插页使用 [PageInsertion](Sources/PDFObjectStore/PageInsertion.swift) 复制另一份文档的全部页面和引用对象。先为页面保留编号，再按引用复制资源、批注和表单，循环引用与共享资源沿用同一份编号映射。流数据按声明的长度原样复制，支持间接长度。导入页保留自己的继承属性，命名目标转换为指向新页面的显式跳转，重建组合页码标签。表单根字段同名时为导入字段分配独立名称。保留宿主目录和打开动作，不导入另一份文档的目录和打开动作。不同表单的默认资源冲突尚未全面处理。不兼容的结构树、文章线程和外部文件流仍会限制插入。旧窗口的剪贴板仍有 PDFKit 路径。运行 `bash Tests/run-reader-library-tests.sh --pdf-insertion output/pdf/*.pdf` 检查样书、链接参数、标签、表单和队列重开。

[PDFEditingDocument](Sources/PDFCore/Editing.swift) 要求调用方提供当前修订 ID。写入先通过 [PDFObjectStore](Sources/PDFObjectStore/ObjectStore.swift) 解析交叉引用和页树，按对象追加修改，再用对象解析器和 CGPDF 重开校验。验证成功才发布新修订。撤销和重做复用增量数据，导出通过系统文件选择器保存副本。

- 支持高亮、下划线、波浪下划线、删除线、便签、墨迹、矩形、椭圆、直线、箭头、折线、多边形、可见文字框，以及有限的文本字段和复选框。文字外观使用 HB 字形轮廓，语义文字保留在批注内容或字段值中。修改文字框不会替换原页面正文。
- 图形工具支持拖画椭圆、直线和开放箭头。折线与多边形逐点绘制，可撤回末点或取消，确认后生成一条批注。保存时同时写入标准几何字段和矢量外观流，批注可添加说明、移动、删除和打印。带有自定义路径或测量数据的批注不支持平移。
- 链接工具显示已有链接边框，拖动空白区域可建立链接，点击链接可修改目标或删除。书内目标输入物理页序，写入页面对象引用，重排后仍指向原页。网址限 HTTP 和 HTTPS，禁止用户信息和密码，只有主动点击才打开。锁定链接、带附加动作或结构树关联的链接不支持修改。
- 移动工具按批注叠放顺序命中，拖动范围限制在可见页面内。保存时把屏幕位移转换到 PDF 用户空间，同步平移矩形、标记四边形、墨迹路径、引线、线段端点和多边形或折线的顶点，保留原有外观流。锁定批注、关联弹窗和表单控件不能拖动。
- [正文纠错](Sources/PDFCore/Correction.swift) 处理页面顶层 Tj 和 TJ 指令，替换前检查字符数、字形可用性与字宽，重开后逐字核对文字和四角坐标。跳过由 ActualText 覆盖的文字、隐藏文字及共享 Form 内的文字。标准西文字体通过 HarfBuzz 和系统 PostScript 名称匹配，未提供字宽时使用本机字体度量。
- 支持旋转、相邻移动、插入空白页、复制简单页面和受限删除。跨分支移动保留页对象标识并固定继承的资源、页面框和方向。遇到可能悬空的目录、表单或链接等引用时拒绝删除。
- [对象索引](Sources/PDFObjectStore/ObjectStore.swift) 支持混合交叉引用。按修订从新到旧读取，同一修订内用 `/XRefStm` 指向的补充流覆盖传统表的占位记录，再沿传统表尾的 `/Prev` 读取历史。新增修订使用传统表保存修改过的对象，避免旧流覆盖新的批注。拒绝补充流的嵌套索引、加密声明和冲突的根引用。
- 增量保存保留旧字节。删除不提供安全擦除或脱敏。加密、签名、XFA、复杂表单和未支持的编码会限制编辑。页面内容和字体仍受解释器支持范围约束，尚未实现 P3 的独立内容解码。

在仓库根目录运行 `bash Tests/run-pdf-independent.sh`。脚本读取 `output/pdf` 中的样书，在 `.build` 中创建副本并校验页序、目录、搜索、选择、批注、OCR、打印稿尺寸和重开结果，运行 qpdf 结构检查及 macOS 窗口像素测试。链接和符号审计覆盖独立书目、阅读命令行程序与窗口测试客户端。使用 `bash Tests/run-reader-library-tests.sh --pdf-catalog output/pdf/*.pdf` 和 `--pdf-save` 分别检验书库导入与保存。样书测试不替代宿主集成、逐页绘制对照或完整 PDF 兼容性验证。

### P0 与 P1 的实现边界

[PDF 包](Package.swift) 提供 PDFCore、PDFCatalogCore、PDFLabelCore 和旧阅读器使用的 PDF 产品。PDFObjectStore 是包内目标。PDFCore 的独立调用方只需检出 PDF 和 GraphicsCore 两个包。运行 `bash Tests/run-pdf-core.sh` 可在隔离目录验证这一依赖关系、保存重开和 PDFKit 链接检查。

[PDFRenderer](../MVG/Package.swift) 是 MVG 包的可选渲染产品。它通过 PDFRendering SPI 访问页面命令缓存、批注模式和打印操作。PDFCore 通过 PDFObjectStore 读取页面和嵌套资源流，页面入口统一使用 PDFPageRef。受限词法器逐条检查操作符。页面命令、字形定位和带 MCID 或 ActualText 原始字节的标记区间可独立检查。嵌入式 WinAnsi 或 MacRoman TrueType、Identity-H CIDFontType2 和样书使用的 CIDFontType0C 通过 GraphicsCoreHB 按字形编号读取轮廓。普通 JPEG 和 JPEG 2000 均通过 GraphicsCore 解码。未指定 Decode 的 8 位 ICC 灰度与 RGB 图像可直接转换为 sRGB 上传到 MVG。图像 Intent 优先于图形状态中的 ri。图像和画笔共享页内 ICC 缓存和预算。独立阅读器提供页面标签、链接和批注编辑，旧阅读器的交互仍依赖 PDFKit。

PDFMetalDocument 按修订持有文档，按页码、裁切框、旋转和输出像素尺寸缓存最近一页的编译结果。MVG 直接栅格化路径与源图像。两个库 target 都不导入 PDFKit 或 Core Text。旧 PDF 包仍可单独构建。旧阅读器曾默认使用 Quartz。旧阅读器选择 MVG 后，PDFView 保留布局、手势和命中，原生瓦片暂停正文绘制。视口的所有页完成后一起提交，跨页边界或大范围跳转可能短暂显示底色。不支持的指令、字体或设备错误会显示诊断并提供手动切回 Quartz 的按钮。动态表单、复杂透明组、竖排字体、Type 3、加密文件解锁和全部交互高亮尚未达到替换原路径的条件。

### P1 初版离屏基线与实测

在项目根目录运行 `bash Tests/run-pdf-replay.sh`，或追加逗号分隔的页码。脚本在本地 .build/PDFReplayQA 中保存每本书的源文件 SHA-256、Quartz BGRA、系统文字、MVG BGRA 和逐页日志。运行 `swift test --package-path Libraries/MVG -c release --filter PDFCoreTests` 检查合成页和 Metal 分块。GPU 不可用时不能计为通过。

本次使用 macOS arm64 Release，依赖快照 dc43b5f8 加本次改动。《如何阅读一本书》160 页、《怎样记好笔记》77 页和《打造第二大脑》115 页均按 CropBox、原始旋转、白底和 sRGB 输出。样书无须绘制额外批注外观。每本书、倍率、后端单独启动进程。首绘包含本页准备和绘制，进程初始化单列。热绘取随后三次的中位数。MVG 计到 GPU 完成，排除测试读回与文件写入。下表按每倍率 352 页汇总，RSS 取三个进程中的最大值，包含测试缓冲。MVG 自管 GPU 峰值与 RSS 不相加。

| 倍率 | 后端 | 首绘 P50 / P95 毫秒 | 热绘 P50 / P95 毫秒 | 峰值 RSS MiB | MVG GPU 峰值 MiB |
| --- | --- | --- | --- | --- | --- |
| 1× | Quartz | 5.33 / 11.74 | 2.66 / 3.71 | 90.3 | — |
| 1× | MVG | 16.51 / 24.91 | 5.33 / 9.77 | 334.0 | 220.1 |
| 2× | Quartz | 5.14 / 13.44 | 3.10 / 3.96 | 191.1 | — |
| 2× | MVG | 15.81 / 21.39 | 5.74 / 9.21 | 365.2 | 127.4 |

704 组对照全部生成，拒绝 0 页。以 Quartz 为参考，1×、2× 的逐页平均 RGB 通道绝对误差分别为 6.96 和 6.12（满量程 255）。任一通道差值大于 32 的像素分别占 8.43% 和 7.17%。1× 最差为《怎样记好笔记》第 24 页，平均绝对误差 11.69。抽查正文可见 MVG 的部分中文笔画更细。这些数值用于比较输出差异，不能证明两者视觉等价，也不代表阅读器屏幕帧率。

### MVG 文字精度与缓存复测

PDFCore 保留原始文本矩阵和字符码。屏幕绘制单独生成定位字形，使用整页物理像素计算水平与垂直采样格，瓦片沿用整页相位。对正向水平、每 em 不超过 64 个物理像素的 CID CFF 文字，HarfBuzz 以独立绘制实例做 0.013 em 的笔画补偿。旋转、斜切与高倍率轮廓保留原始位置。该参数来自样书对照，其他字体的显示效果仍需验证。

页面复杂度和 GPU 资源分开计量。解释器沿整页和嵌套 Form 共享计数，所有操作合计最多 60 万条。路径构造按 200 万个单位计量，矩形占 5 个单位，其他构造指令各占 1 个。没有待生效裁剪的 n 直接丢弃当前路径并归还对应额度。固定大小的线型、灰度、RGB 和文本定位等状态更新只计入总数。其余操作另受 20 万条上限约束，诊断仍按原始操作顺序编号。零边框链接不生成外观，显式 BS 优先于 Border。允许一位模板冗余声明 DeviceGray。拼接渐变支持以采样流为子函数，沿子区间映射 Encode 和 Range。

屏幕绘制遇到超过 16 Mi 像素的无蒙版、最近邻、8 位 Flate 图像时，先读取原始分量，再按设备尺寸和剩余预算选取样本，最后进行调色板展开或 ICC 转换。源图上限为 64 Mi 像素。[图片流读取](Sources/PDFCore/PageImageSource.swift) 按文档修订延迟建立对象索引。未加密页面直接引用的 8 位 Flate 图像达到 65,536 像素且无需预测器时，可从原始数据按行解压。每批使用至多 256 KiB 的行缓冲，超大图直接按目标采样位置写入输出，仍校验完整流和解压长度。嵌套 Form、继承资源和其他过滤器保留原有解码路径，可能需要容纳完整源分量。整页 RGBA 图像总预算仍为 64 MiB。无目标尺寸的语义导出不缩减原图。

局部屏幕重放可向 [PageProgram](Sources/PDFCore/Program.swift) 提供整页设备像素坐标中的可见窗口。窗口向外保留两个设备像素，再换算到页面坐标。解释器仍解析内容流、计入操作预算、执行状态与裁剪，页级绘制路径用已变换的控制点包围盒判断，描边按笔宽、连接限制和仿射矩阵投影保守外扩。确定不相交时跳过路径转换和录制。普通图片 XObject 按变换后单位方框判断，在解码前排除，拼接页保留图框参与整页对齐判定。

普通 [Form](Sources/PDFCore/XObject.swift) 先合成调用位置与 Matrix，再以变换后的 BBox 外接矩形判断是否需要读取内容流。相交时把页面窗口传入下一层，保留原始裁剪。带 Group 的 Form、图案单元、Type 3 字形、软蒙版和挖空组内绘制、带裁剪操作的路径、零宽或自动调整描边及批注沿用原路径。打印、语义读取和整页导出不依赖屏幕窗口。

[解释器](Sources/PDFCore/Interpreter.swift)先处理字符码、字距、词距、竖排原点、TJ 位移和文本矩阵推进，再按实际字形轮廓的控制点包围盒排除不可见填充。简单字体和具有独立子字体矩阵的字形按实际变换即时查询。整页仍按原批次并行取得 CID 轮廓。描边文字、文字裁剪和位图字形保留原逻辑。

局部 CID 填充使用[窗口字形查询](Sources/PDFCore/Font.swift)。对同一字节串内的首次缺失，从当前字符起最多读取 64 个编码，按解析后的 CID 和加粗状态去重。macOS 复用整页的并行轮廓读取，iOS 局部短批次留在调用线程上，避免每行都要等待工作线程汇合。两端共享不可变的 HarfBuzz 绘图回调表，字形路径互相独立。预读使用独立游标，不推进 PDF 文本矩阵，也不越过 TJ 数字项。工作线程仅读取不可变字面，解释器按原顺序判断可见性并写入缓存。

对于带 CID 字符集的 CFF 字体，局部批次先通过 [GraphicsCoreHB](../GraphicsCore/Sources/GraphicsCoreHB/HBFonts.swift) 查询实际绘制字面的字形范围。普通字面与加粗字面各自缓存查询函数。若存在 glyf、CFF2、VARC、位图或彩色表，或范围缺失、退化、出现饱和值，沿用轮廓查询。简单字体、独立子字体矩阵和整页批次不走此筛选。不能根据 PDF 字宽、字体描述符或字形原点排除越界笔画。

HarfBuzz 的纵轴取反，在各侧留两个字体单位的整数取整余量，再按实际文字变换投影。首次不相交时仅保存保守范围。后续相交时若缺少轮廓，读取完整路径并用控制点范围复核，原位替换边界，不重复计费。未通过复核的路径不进入跨窗口缓存。测试统计在创建 Swift 轮廓前排除的首次查询次数，不把后续边界缓存命中计入。

控制点范围直接从轮廓点求得，避免为每个字形创建 CGPath。边界使用字形局部坐标，每次绘制时重新投影。跨窗口缓存按字面归属，边界按每项 96 字节计，与可见轮廓共用 1 MiB 记账上限。临时批次和字典实际分配量另计。命中不可见边界时跳过轮廓查询，平移进入窗口时重新取得缺失的轮廓。空轮廓与位图不作为不可见边界缓存。

[内联图片](Sources/PDFCore/StencilImage.swift)必须正确定位下一条操作。[流读取](Sources/PDFCore/InlineFilter.swift)对不可见普通图片按长度跳过原始样本，单层无预测 Flate 以至多 64 KiB 缓冲流式校验长度和校验和，直接 JPEG 按原分辨率读行并只保留一个样本。其他滤镜链保留常规解码校验，跳过 RGBA 展开及上传。源像素和滤镜预算仍然有效，不搜索二进制数据中的 EI。

屏幕目标明确时，[图片解释器](Sources/PDFCore/XObject.swift)对页级单名称 DCTDecode 和 FlateDecode 的 8 位灰度或 RGB 最近邻图像优先做精确取样。要求无蒙版、无特殊色彩空间、轴对齐且原点与跨度落在设备像素网格上。源图至少 512 × 512 个像素，每轴至多 16384，目标每轴取源尺寸与绘制跨度的较小值，总面积不超过原图一半和 16 Mi 像素。每轴按 ⌊((2i+1)N−1)/(2D)⌋ 从源长度 N 选出目标长度 D 的第 i 个样本，与 Metal 在交界处取低侧的规则一致。语义导出、插值、分数平移和旋转沿用原路径。

JPEG 按原分辨率逐行解码，仅暂存一行和目标分量，读到流尾再校验。超过 16 Mi 像素的多扫描 JPEG 可能分配完整系数面，拒绝进入该路径。可直接访问的 Flate 流按 256 KiB 行块解压并校验，无法直接取得压缩流时系统可能先解开全部原始分量。两条路径均在目标网格上展开 RGBA，源像素总预算仍按原尺寸扣减。

MVG 为每个 PDF 绘制批次记录 GPU 返回的溢出阶段。重试时仅扩容该批次的对应区域。命令列表和混合栈共用一个错误位，各自用 GPU 计数器确定所需空间。资源池在提交前核对预留总量，预留量不等同于进程 RSS，也不等同于页面输出纹理大小。

MVG 用 Metal Compute 生成字形图集，大幅放大的字形走 MVG 矢量路径。每个文档最多缓存 8 个嵌入字体、16 MiB 字体数据，每个字体至多保留约 2 MiB 常用轮廓。页间清除编译缓存与图集，保留 Metal 管线。相同视口复用准备结果，每次仍提交 GPU 并生成新纹理。切换文档时销毁对应缓存。

使用 7051120b 的独立依赖快照，先测原版，再仅加入本次改动，复用相同的 Quartz 参考像素。三本书两个倍率共 704 组，全部完成。下表沿用 P1 的离屏口径，误差为 RGB 平均绝对误差，超差为任一通道差值大于 32 的像素比例。

| 倍率 | 后端 | 误差 | 超差 | 首绘 P50 / P95 毫秒 | 热绘 P50 / P95 毫秒 | RSS 峰值 MiB | MVG GPU 峰值 MiB |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1× | Quartz | — | — | 5.30 / 13.75 | 2.65 / 3.83 | 89.9 | — |
| 1× | 初版 MVG | 6.962 | 8.432% | 16.37 / 25.59 | 5.61 / 9.81 | 327.3 | 220.1 |
| 1× | 优化后 MVG | 0.761 | 0.259% | 8.23 / 14.82 | 1.12 / 5.83 | 123.8 | 35.0 |
| 2× | Quartz | — | — | 5.33 / 15.02 | 3.07 / 4.15 | 190.7 | — |
| 2× | 初版 MVG | 6.118 | 7.173% | 15.97 / 21.32 | 5.80 / 8.64 | 364.7 | 127.4 |
| 2× | 优化后 MVG | 0.580 | 0.104% | 8.75 / 16.30 | 1.93 / 6.30 | 145.0 | 52.6 |

测试工具额外累加各 RGB 通道与白色的差值，用于检查墨量。以《如何阅读一本书》第 44 页为例，1× 墨量由 Quartz 的 78.28% 提升至 99.72%，2× 由 77.44% 提升至 99.48%。该页另测 0.75×、1.25×、1.5×、1.75×、2.25×、2.5×、3×、3.5× 和 4×，平均通道误差均低于 1.11。整页墨量包含图像和线条。全书 1× 误差最高的页面为《打造第二大脑》第 59 页，平均误差 3.85。首绘和热绘 P95 仍有优化空间，保持 Quartz 默认设置。

### PDF 页内字形图集与首绘复测

PDF 为每页创建独立字体作用域，复用同一视口时由文档持有已准备的绘制任务。页内图集先按字形、线性变换和实际亚像素相位去重，再分批并行细分轮廓，按原槽位顺序交给 Metal 计算覆盖率。纹理按实际装箱尺寸分配。跨页的 EPUB 图集保留原有缓存策略。PDF 内容流在有效期内直接读取字节，默认 Decode 的 8 位灰度与 RGB 图像直接展开到 RGBA。

在 cd580a87 的独立依赖快照上对照三本样书，共 352 页，每页测 1× 和 2×。首绘记录各页第一次绘制，热绘取随后三次的中位数。MVG 计时到 GPU 完成，不含像素读回。峰值取三次分书进程中的最大值，GPU 一栏为 MVG 资源计数。Quartz 仅提供独立基准和参考像素。

| 倍率 | 后端 | 首绘 P50 / P95 毫秒 | 热绘 P50 / P95 毫秒 | RSS 峰值 MiB | MVG GPU 峰值 MiB |
| --- | --- | --- | --- | --- | --- |
| 1× | Quartz | 5.08 / 12.25 | 2.65 / 3.65 | 90.3 | — |
| 1× | 上版 MVG | 8.36 / 14.82 | 1.14 / 5.78 | 126.2 | 35.0 |
| 1× | 页内图集 MVG | 5.64 / 13.02 | 1.15 / 5.62 | 125.1 | 18.0 |
| 2× | Quartz | 5.03 / 13.83 | 3.03 / 3.96 | 191.7 | — |
| 2× | 上版 MVG | 8.66 / 15.92 | 1.96 / 6.56 | 143.2 | 52.6 |
| 2× | 页内图集 MVG | 6.10 / 13.71 | 1.95 / 6.39 | 138.0 | 36.8 |

704 组 BGRA 读回均与上版逐字节相同，另跑每页只绘一次的检查，首绘均与热绘一致。相对 Quartz 的 RGB 平均绝对误差为 0.761 和 0.580，任一通道差值超过 32 的像素占比为 0.259% 和 0.104%。

本次 1× 有 105 页、2× 有 92 页首绘快于 Quartz，两个倍率的中位数仍慢于 Quartz。文档初始化另计，MVG 为 32–41 毫秒。六次进程首次绘制第一页耗时 34–58 毫秒，Quartz 为 14–24 毫秒。系统着色器缓存状态未固定，不能据此推算全冷启动耗时。

### Metal 启动与首次提交

PDFMetalDocument 解析文档后异步创建设备和队列，首个页面可以同步解释和记录内容，编译显示列表时才等待设备。无效或加密文档仍由构造器拒绝。设备或队列创建错误通过 render 抛出，无法创建驱动时 usage 返回零，不自动切换绘制后端。

[经典 Type 1 字体](Sources/PDFCore/ClassicType1.swift) 支持有字宽、ToUnicode 和内置编码的二进制 FontFile 子集。仅解析千单位矩阵的填充字形，将直线、三次曲线和边距转换为 CFF，由 HarfBuzz 读取轮廓。保留 PDF 字宽和 Unicode 映射。不执行 PostScript。遇到子程序调用、复合字形或不支持的矩阵时仍可读取文本度量，可见绘制会报告缺少轮廓。

普通 JPEG 图像对象和内联图像共用 GraphicsCore 的 `ImageDecoder.jpegSamples`。图像对象在解码时校验尺寸、位深和分量数，按 DCT 过滤器的 `ColorTransform` 读取样本。随后沿用原始样本的 PDF 处理流程，应用 `Decode`、色彩配置和蒙版。RGB 和灰度 JPEG 也支持反向映射。

[JPEG 2000 图像](Sources/PDFCore/XObject.swift) 支持不透明图像对象和独立的 DeviceGray 软蒙版。`/JPXDecode` 可以是单一名称，也可以是滤镜数组的最后一项。PDFCore 解开前置传输编码后，将压缩数据交给 OpenJPEG，无需 ImageIO。位深取自码流，不应用 PDF 的 `/Decode` 数组。省略 `/ColorSpace` 时使用图像内嵌的 RGB、灰度或 CMYK 色彩空间。解码前核对像素尺寸和图像预算。GraphicsCore 的 OpenJPEG 适配层处理 JP2 和 J2K。若 PDF 指定色彩空间，返回归一化的八位分量供 PDF 使用，否则根据内嵌色彩空间生成 sRGB。暂不支持内嵌透明度、颜色键、索引调色板或带 Matte 的 JPEG 2000 图像。

每个文档使用独立队列，以一个 1×1 空字形和清屏预热计算与渲染。进程内分别缓存最近设备的字形和矢量管线，按设备对象身份匹配，文档不会共享页内容、图集或输出纹理。MVG 自有的 PDF sRGB 矢量输出直接写入 BGRA 纹理，外部目标保留原来的转换流程。无蒙版的 PDF 原始图像为不透明 RGBA，JPEG 解码已预乘，上传时都可以跳过逐像素预乘和临时缓冲。

在 51ed2b39 依赖快照上分别运行 Quartz、上版和本版，三本样书每个倍率各 352 页。新旧 MVG 在两个倍率交替执行顺序。使用独立进程，复用系统常规着色器缓存，未清空驱动缓存。首张为三本书的初始化加第一页绘制耗时中位数，不含文件读取、公共 PDF 打开和页面几何查询。逐页首绘含每页首次提交到 GPU 完成，热绘取其后三次的中位数，读回在计时外。GPU 峰值为 MVG 资源计数，不含驱动内部管线缓存。

Quartz 测一轮。两个 MVG 版本各测两轮，第二轮反转先后顺序，汇总两轮样本后取分位数和峰值。耗时单位为毫秒，内存单位为 MiB。

| 倍率 | 后端 | 首张 | 逐页首绘 P50 / P95 | 热绘 P50 / P95 | RSS 峰值 | MVG GPU 峰值 |
| --- | --- | --- | --- | --- | --- | --- |
| 1× | Quartz | 16.83 | 5.07 / 11.69 | 2.62 / 3.61 | 90.5 | — |
| 1× | 上版 MVG | 82.69 | 5.69 / 13.36 | 1.15 / 6.52 | 123.3 | 18.0 |
| 1× | 本版 MVG | 50.13 | 5.58 / 9.97 | 1.09 / 1.66 | 110.3 | 15.8 |
| 2× | Quartz | 23.60 | 5.16 / 13.60 | 3.07 / 4.04 | 190.7 | — |
| 2× | 上版 MVG | 90.33 | 6.21 / 14.49 | 1.94 / 6.98 | 140.4 | 36.8 |
| 2× | 本版 MVG | 48.65 | 6.30 / 11.60 | 1.84 / 2.66 | 131.1 | 28.7 |

首张耗时下降约 39% 和 46%。逐页首绘 P95 均快于 Quartz，首张与逐页中位数仍慢于 Quartz。2× 首绘 P50 第一轮比上版慢 0.23 毫秒，反序复测快 0.06 毫秒，合并后慢 0.09 毫秒。新旧版本的 704 组输出逐字节相同，另用 97c7a11b 的绘制依赖只读回首绘，704 组同样一致。相对 Quartz 的 RGB 平均绝对误差为 0.761 和 0.580，任一通道差值大于 32 的像素占比为 0.259% 和 0.104%。

### 提前准备设备与 2× 首绘

阅读器仅在选择 MVG 且确认打开 PDF 时提前请求设备。已知标签页格式时可与资料库查询并行，直接打开时可与文件读取并行。进程内复用 Metal 设备及管线，最多保留一个未绑定文档的待用渲染器。每个文档独占自己的命令队列、字体、图集和页面资源。设备不可用时仍通过 render 报错，保留手动切换选项。

屏幕绘制按页去重 CID 字形，分批并行提取未缓存的 HB 轮廓，每次出现都计入原轮廓预算。空轮廓保留文本位移。每个字体的跨页轮廓缓存从 2 MiB 降至 1 MiB。较小的文字页按绘制顺序筛选可见内容，省去空间树构建。封面分块预留计入图像和装饰层，PDF 矢量线段首次按较小容量分配，溢出仍可重试。

在 2848636d 的独立依赖快照上对比三本共 352 页。1× 跑一轮，2× 反转新旧 MVG 执行顺序再跑一轮，汇总两轮取分位数和峰值。首张为文档初始化加第一页绘制的中位数。设置 PDF_BENCH_PREWARM=1 可测设备和管线就绪后的等待时间，并独立打印预热开销。耗时单位为毫秒，峰值单位为 MiB，GPU 为 MVG 资源计数。

| 倍率 | 后端 | 首张 | 逐页首绘 P50 / P95 | 热绘 P50 / P95 | RSS 峰值 | GPU 峰值 |
| --- | --- | --- | --- | --- | --- | --- |
| 1× | Quartz | 16.66 | 5.01 / 11.77 | 2.66 / 3.64 | 89.9 | — |
| 1× | 上版 MVG | 48.45 | 5.43 / 9.77 | 1.06 / 1.54 | 112.4 | 15.80 |
| 1× | 本版 MVG 预热后 | 16.00 | 4.53 / 8.89 | 1.05 / 1.58 | 106.5 | 15.81 |
| 2× | Quartz | 23.25 | 5.13 / 13.92 | 3.05 / 4.01 | 191.2 | — |
| 2× | 上版 MVG | 50.67 | 6.02 / 10.45 | 1.82 / 2.41 | 126.0 | 28.70 |
| 2× | 本版 MVG 预热后 | 15.61 | 5.10 / 9.57 | 1.81 / 2.37 | 128.1 | 23.77 |

预热本身中位数为 36.55 / 39.74 毫秒。若串行等待全部预热再打开，首张总耗时为 55.79 / 55.52 毫秒。不提前准备的独立进程实测为 43.69 / 48.10 毫秒，仍慢于 Quartz。实际阅读器不会阻塞等待预热，收益随文件准备和设备初始化的重叠程度变化。没有清空系统着色器缓存。2× 逐页首绘两轮分别为 4.96 / 5.24 毫秒，Quartz 为 5.01 / 5.26 毫秒，两者中位数接近。2× GPU 峰值降低约 17%，但 RSS 峰值增加约 2.2 MiB。

704 组页面与上版 BGRA 逐字节一致。另用 c0ae329a 的绘制依赖单独读回首绘，704 组也全部一致。相对 Quartz 的 RGB 平均绝对误差为 0.761 / 0.580，任一通道差值大于 32 的像素占比为 0.259% / 0.104%。

### 单设备冷启动与整页合成

macOS 下仅在枚举到唯一一块支持显示输出且不可移除的 Metal 设备时直接使用它。其他配置仍由系统选择默认设备。进程内复用设备和不可变管线，文档各自持有队列和缓存。矢量管线创建与首次小尺寸 GPU 提交重叠。底层 MVG 接口保留设备或管线错误。页面兼容重试只在 PDFViewer 的交互显示入口生效。

带页眉横线等矢量内容的页面仍走 MVG 矢量合成。如果两层外部裁剪和不透明白纸恰好覆盖整个像素画布，内部裁剪栈独立闭合，则用白色背景代替这三次覆盖计算。分数边界、局部裁剪和非白纸张保留原绘制顺序。页内字形图集用独立页标识和有序坐标数组复用纹理，不再为每张图集保留跨页散列表。文档字体缓存按最近使用顺序淘汰，轮廓按数组容量计费。JPEG 转换后释放解码缓存。

以 6bc03d91 为基线，Release 离屏测试使用三本 PDF 共 352 页。每本书、倍率和后端独立进程，关闭应用预热，保留系统着色器缓存。冷首张单独重复五次，统计每个倍率 15 次初始化加第一页绘制时间，不含文件读取、像素读回或屏幕呈现。逐页首绘统计每页第一次绘制，热绘取随后三次的中位数。表中时间单位为毫秒，内存为 MiB。RSS 包含基准程序的读回和比对开销，GPU 列为 MVG 自身的资源峰值。

| 倍率 | 后端 | 冷首张 P50 | 逐页首绘 P50 / P95 | 热绘 P50 / P95 | RSS 峰值 | GPU 峰值 |
| --- | --- | --- | --- | --- | --- | --- |
| 1× | Quartz | 21.10 | 7.29 / 20.74 | 2.92 / 6.10 | 89.67 | — |
| 1× | 上版 MVG | 58.30 | 5.66 / 12.25 | 1.17 / 2.15 | 110.52 | 15.81 |
| 1× | 本版 MVG | 28.67 | 5.36 / 13.90 | 1.06 / 2.56 | 109.48 | 15.78 |
| 2× | Quartz | 26.18 | 6.50 / 18.99 | 3.22 / 5.93 | 191.33 | — |
| 2× | 上版 MVG | 57.72 | 5.79 / 12.35 | 1.91 / 3.26 | 136.59 | 28.32 |
| 2× | 本版 MVG | 27.13 | 5.60 / 12.16 | 1.68 / 2.90 | 131.63 | 28.53 |

1× 合并两轮，2× 合并四轮并交替后端顺序。第一组全书测试与测试包编译部分重叠。2× 四轮首绘 P50 分别为 6.81、5.87、5.34、4.95，Quartz 分别为 8.93、7.62、5.61、5.02。逐页配对有 799 / 1408 次快于 Quartz。单独统计编译结束后两轮，首绘 P50 为 5.15，接近上版 5.14，Quartz 为 5.30。两轮 RSS 峰值为 131.63，上版为 122.19。全部轮次最高 RSS 有所降低，但不能认定内存稳定改善。冷首张仍未稳定领先 Quartz，1× 首绘 P95 较上版回升。

独立读回首次绘制，704 组 BGRA 与上版逐字节相同，所有轮次热绘也一致。1× / 2× 相对 Quartz 的 RGB 平均绝对误差为 0.761 / 0.580，任一通道差值大于 32 的像素占比为 0.259% / 0.104%。所有样书页面均由 MVG 绘制，无拒绝或自动切换。
