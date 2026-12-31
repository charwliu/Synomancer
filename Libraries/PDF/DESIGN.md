# PDF · 固定版面与交互

**首版接口**　[九包接口契约](../GraphicsContracts.md) · Swift 6 · macOS 14 / iOS 17

**屏幕呈现**　[EPUB 与 PDF 共享 Metal 呈现](../MVG/DESIGN.md#shared-metal-presentation) 定义三缓冲直接合成、页面请求、缓存预算和失效规则。双端 Release 实书结果见[共享呈现实施记录](../MVG/IMPLEMENTATION.md#共享呈现实施记录)。

当前设计目标是与系统 PDFKit 的 Swift 公开接口保持源码兼容。宿主已采用 PDFViewer、PDFRenderer 和 PDFCore。旧版模块拆分、绘制路径和阶段编号供查阅历史设计，当前优先级以接口核查为准。

[Swift 公开接口兼容](#swift-公开接口兼容) · [从文档修订到显示帧](#从文档修订到显示帧) · [独立 PDF 引擎与 MVG 绘制](#独立-pdf-引擎与-mvg-绘制) · [分阶段验收](#分阶段验收) · [冻结接口](#冻结接口) · [迁移验收](#迁移验收) · [实施进展](IMPLEMENTATION.md#实施进展)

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

见[迁移验证记录](IMPLEMENTATION.md#迁移验证记录)。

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

见[独立绘制问题记录](IMPLEMENTATION.md#独立绘制问题记录)。

### PDF Swift 源码兼容接口

在 SwiftPM 中添加本地包 `Libraries/PDF`，在调用方目标的 `dependencies` 中声明 `.product(name: "PDFCore", package: "PDF")`。阅读、批注和保存只需该产品。绘制页面时引入 `Libraries/MVG` 包的 `PDFRenderer` 产品。SwiftUI 阅读器使用同一个包里的 `PDFViewer` 产品。

在仅使用下列接口的 Swift 文件中，把 `import PDFKit` 改为 `import PDFCore`。同时链接两个模块时，用 `PDFKit.PDFDocument` 或 `PDFCore.PDFDocument` 指定类型。自研模块没有系统 PDFKit 的二进制或 Objective-C 类身份。

```swift
import Foundation
import PDFCore

func highlight(_ query: String, in input: URL, savingTo output: URL) -> Bool {
    guard let document = PDFDocument(url: input), document.allowsDocumentChanges,
          let hit = document.findString(query, withOptions: [.caseInsensitive]).first else {
        return false
    }
    for line in hit.selectionsByLine() {
        guard let page = line.pages.first else { return false }
        let mark = PDFAnnotation(bounds: line.bounds(for: page), forType: .highlight, withProperties: nil)
        mark.contents = query
        page.addAnnotation(mark)
    }
    return document.write(to: output)
}
```

#### 调用约定

- 文档、页面、选区和批注在同一隔离域内同步使用。通过 `page(at:)` 和 `index(for:)` 使用从零开始的页索引。保留文档以维持页面与文档之间的关系。加密文件可通过 `unlock(withPassword:)` 解锁阅读，当前编辑器拒绝写入加密文件的修改。
- `PDFPage` 的点和矩形使用未旋转的 PDF 用户空间。字符位置和 `NSRange` 按 UTF-16 计数。选区按页面对象身份匹配。字符、单词、行和矩形选择均使用原生文字层。跨页选择支持字符索引和坐标两种形式。
- `PDFPage.rotation` 可读写。角度按顺时针设置，接受 90 度的整数倍，负数和多圈角度归一到 0、90、180、270。无效角度或只读文档保留原值，使用 `try page.setRotation(angle)` 可取得错误。旋转后页面、选区和批注仍使用原页面对象，绘制与缩略图采用新角度。恢复所有页面的原始角度不会额外写入旋转记录。
- `PDFPage.transform(for:)` 和 `transform(_:for:)` 将 PDF 用户空间映射到指定页面框的旋转后坐标。调用 `draw(with:to:)` 时无需预先应用此变换。绘制会裁切到页面框，保留背景和调用方图形状态。`thumbnail(of:for:)` 按比例生成白底缩略图。
- `displaysAnnotations` 默认为真，绘制时包含当前页可序列化的未保存批注。若无法生成批注外观，绘制仅保留页面正文。预览不会写入文件。以上接口使用 Core Graphics，Metal 绘制继续使用独立的 `PDFRenderer`。
- `PDFReadingPage.taggedRuns` 按结构树顺序返回本页的段落标识和原始 UTF-16 范围。读取时区分页面与 Form 内的同名 MCID，跳过明确标记的 Artifact。结构缺失、标识冲突或正文映射不完整时返回 `nil`，仍可按几何行读取。独立阅读器按页朗读，跨页仍沿用物理页序。
- `PDFPage.attributedString` 和 `PDFSelection.attributedString` 按 UTF-16 范围提供字体和允许打开的链接。跨页选区用 U+000C 分隔。缺少本机字体时使用系统字体，并尝试保留粗体、斜体和字号。SwiftTextPDF 从 PDFCore 提取原生行，独立样书测试逐页核对纯文本、富文本、分块和锚点。
- `PDFSelection(document:)` 创建空选区。用 `add(_:)` 合并同文档选区，重叠和相邻范围合并，间隔保留。支持 `copy()`、`color`、`extend(atStart:)`、`extend(atEnd:)` 和 `extendForLineBoundaries()`。正数可跨页扩选，负数按已选 UTF-16 单元缩选。全文选择使用 `selectionForEntireDocument`。
- 选区的 `string` 在不同页之间插入换行符，`attributedString` 使用换页符 U+000C，暂未还原字体、字号或颜色属性。
- 读取文字时，若同一组可见字形连续叠印以模拟粗体，`PDFCore` 按文字、变换矩阵和位置合并重复项。单次匹配最多检查 128 个字形。搜索、复制和选区共用合并后的文本位置，原始绘制指令保持不变。不同位置的同名标签、不可见 OCR 层和 `ActualText` 替代文本保留独立内容。系统 PDFKit 的字符偏移可能不同，跨引擎定位需结合页面坐标核对。
- Type 0 字体支持 `Identity-H`、`Identity-V` 和嵌入的横排、竖排 CMap。嵌入式映射可用 `begincidchar`、`begincidrange` 描述无歧义的 1 至 4 字节编码。允许不同码长共用首字节，但较短的完整编码不能是较长编码的前缀。编码空间按区间保存，编码映射和 Unicode 映射各最多 262144 项。读取和搜索通过原字符码查询 `ToUnicode`，字宽和字形通过 CID 查询，正文替换会按目标字符码的实际字节数写回。不完整的编码及未映射字符仍会报错。
- 字体 CMap 支持 `beginnotdefchar` 和 `beginnotdefrange`。缺字区间内的字符共用一个替代 CID，普通 CID 和 Identity 映射优先。子表可以覆盖父表的部分缺字区间。字符码落在声明的编码范围内且没有普通映射和显式缺字映射时，使用后代字体的 CID 0。只有编码范围的映射表也按此规则处理。空表、截断的多字节字符和范围外的编码仍会报错。每张表合并后最多保留 262144 个缺字区间，四字节范围不会逐码展开。横排字宽和竖排度量按实际选中的 CID 读取，文字提取仍按原始字符码查询 `ToUnicode`。编辑保存时会把继承的缺字区间写入独立映射表。
- 正文编辑和对象移动支持顶层的 `Tj`、`TJ`、单引号和双引号指令。修改引号指令时，先按原行距换行，再显示或移动文字。双引号指令的词距、字符间距按原始数值写回，即使删空该段文字，后续文字仍沿用这些间距。
- 三、四字节混合编码写回时保留原始码长和前导零。编辑使用内嵌或继承 CMap 的正文时，对三、四字节编码以及去掉前导零后与其他码长发生文字冲突的短编码，在单条文字显示指令外写入 UTF-16BE `ActualText`。同页共用该字体的其他可编辑指令也会按需补充替代文字，保留原指令字节和字距，重复保存不会嵌套已有标记。PDFCore 仅在带有 `SynomancerText` 标记的替代文字与逐字解码结果完全一致时恢复逐字选区和编辑范围。移动已核对的文字对象时，位移和复位指令放在标记范围之外，保留内部的单条文字指令。保存重开后仍可逐字选择和再次编辑。作者提供的普通替代文字仍按整体处理。
- 对于混合码长及继承 UTF-8 映射的两个回归样例，Poppler 能提取修改后的“😀ECBA”和“文𠂇”，仍会报告宽字符 `ToUnicode` 映射警告。当前测试环境中系统 PDFKit 对这两份文件均返回空字符串。
- `ToUnicode` 支持覆盖整个基本多文种平面或按 256 个码位分块的双字节恒等映射。单独的 UTF-16 代理码位不生成字符，显式映射仍须提供有效的 UTF-16 序列。
- 页面正文、Form 和图像 XObject 支持默认可选内容配置（`OCProperties/D`）下的图层。按 OCG 引用应用 `BaseState`、`ON`、`OFF`，支持 OCMD 的四种组合策略和嵌套 `VE` 表达式。隐藏内容仍执行图形状态变更和文字推进，不参与绘制、提取、搜索和正文对象选择。跨越隐藏内容的 `ActualText` 改用可见字形提取。普通正文修改保留原图层和隐藏内容，隐藏不能代替永久涂黑。配置和图层的 `Intent` 均支持单个名称或名称数组，省略时按 `View` 处理。仅用途与配置有交集的图层参与可见性判断。配置的 `Intent` 为空数组时，所有图层内容均可见。参见 [ISO 32000-1 第 8.11 节](https://opensource.adobe.com/dc-acrobat-sdk-docs/standards/pdfstandards/pdf/PDF32000_2008.pdf#page=233)。
- 隐藏图层中 `Tr` 为 4 到 7 的文字仍会更新裁剪区域。轮廓字体和位图字体的裁剪在 `ET` 时与同一文字对象内的其他字形一起生效。隐藏字形不直接着色，也不加入可搜索文字。原生涂黑会移除与选区相交的整个裁剪字形，避免保留部分轮廓。
- 默认配置中的 `AS` 规则支持 `View`、`Print` 事件及 `View`、`Print`、`Zoom`、`Export`、`Language` 类别。同一事件中，图层满足所有适用条件才显示。省略 `OCGs` 时规则不影响任何图层。用户身份等其他类别暂不支持。
- `Language` 按应用首选语言判断，进程内使用同一语言以保持页面和文字缓存一致。每条规则独立选择所有完整匹配的图层，忽略标签大小写。没有完整匹配时，只选主语言相同且 `Preferred` 为 `ON` 的候选图层。未声明语言的图层不受该类别影响。参见 [ISO 32000-1 第 8.11.4.4 节](https://opensource.adobe.com/dc-acrobat-sdk-docs/standards/pdfstandards/pdf/PDF32000_2008.pdf#page=242)。
- 阅读器用页面显示宽度（点）除以旋转后裁切框宽度计算缩放比例，包含 `min` 下限，排除 `max` 上限。正文、批注显示与命中、搜索、选词和拖选使用同一比例，设备像素密度不参与判断。打印使用打印规则，正文编辑和未指定显示宽度的读取接口按 1 倍处理。保存时保留图层规则和隐藏内容。
- Quartz 绘制分层页面时使用临时解析的矢量页面。打印正文依赖图层的文档时会将文字转成轮廓，打印文件不保留原文字层。普通保存仍保留文字、原始图层和规则。受保护文档仅在获准打印时按权限输出位图。分层页面的位图打印支持顶层及隔离透明组内的轴向和径向亮度渐变软蒙版，按打印像素网格为可见区域生成灰度遮罩，不创建未加密的中间 PDF。页面长边上限 4096 像素，每页遮罩累计不超过 256 × 1024² 像素。
- 字体编码和 `ToUnicode` 可通过 `/UseCMap` 继承文档内嵌的映射流。先读取父映射，子映射可覆盖同一字符码。子表用 `usecmap` 重复引用父表时，优先核对父流字典里的 `/CMapName`。若字典未命名，也识别流正文中的 `/CMapName /名称 def`。名称只用于核对，字符映射仍取自父流。`ToUnicode` 还可通过字典中的 `/UseCMap` 或流中的 `usecmap` 引用随包提供的 `Adobe-GB1-UCS2`、`Adobe-CNS1-UCS2`、`Adobe-Japan1-UCS2` 和 `Adobe-Korea1-UCS2`，按双字节源字符码查表。对于复合字体，也接受直接将上述四个名称写入 `/ToUnicode` 的文件，包括只有度量信息的不可见 OCR 文字层。编辑正文后会为修改过的字体嵌入独立的 Unicode 映射流。正文替换时优先使用本页同一字体已用过的唯一字符码。若已用过多个字符码表示同一字符，则拒绝将其他字符替换为该字符。字体编码还可用 `Identity-H`、`Identity-V` 和下列预定义编码作为命名基表。未内嵌且未随包提供的其他命名资源无法解析。继承链最多 8 层，解码后的映射流总计最多 4 MiB。循环引用、同层重复映射或基表名称冲突均会报错。单次或批量替换正文时，仅为目标页中参与编辑的字体展开继承映射。保存时把连续的字符码和目标值合并成范围，保留单独覆盖项、连字和代理对。每份展开后的映射仍限制在 4 MiB 以内。同页 `/Font` 字典中指向该间接字体对象的多个名称共用一份展开结果。其他页面保留原始映射，`/ExtGState` 中的字体绑定独立处理。
- PDFCore 随包提供 138 张 Adobe 编码表，清单见 `Libraries/PDF/Sources/PDFCore/CMaps/Encodings.json`。覆盖 GB1、CNS1、Japan1 和 Korea1 的横排、竖排及部分单字节编码，包括 GBK2K、HKscs-B5、UniJIS2004 和 KSCms-UHC。GBK2K 可在同一字符串内混用单、双和四字节字符。支持直接命名及内嵌映射的 `usecmap` 继承。显式 `ToUnicode` 优先。缺少该表时，UCS2 和 UTF 系列按源字符码解码，其他编码可按 Adobe 的 GB1、CNS1、Japan1 和 Korea1 字符集从 CID 查找 Unicode。编辑继承 Unicode 编码的正文时，展开基表并写出对应的 `ToUnicode`，以保留自定义 CID 对应的源字符。字体仍须提供可用的字形才能绘制可见正文。资源及版权声明位于 `Libraries/PDF/Sources/PDFCore/CMaps`，可用 `Libraries/PDF/Tools/import_adobe_cmaps.py` 从本地 poppler-data 的 cMap 目录重新打包。
- 复合字体的 `ToUnicode` 只覆盖部分字符时，保留每条显式映射。缺项在已知 Unicode 编码中按原始字节解码，其他受支持的 Adobe 字符集按实际 CID 补全。不会根据缺字替代项、隐式 CID 0 或未知字符集推测正文。编辑时把读取到的缺项写入页面字体的本地映射。继承 Unicode 编码的字体在展开映射时也保留未使用的普通字符码。
- 竖排识别 `WMode 1`，按 `DW2`、`W2` 计算每个字形的原点和纵向位移。搜索和选区沿列定位。替换较短的竖排正文会保留后续文字位置，超出原列长度的替换会被拒绝。移动竖排文字对象时，若同一行混排造成游标同时偏离两轴，无法安全恢复行矩阵时会拒绝写入。
- 简单字体缺少对应的 `ToUnicode` 映射时，支持按 [Adobe 字形名规则](https://github.com/adobe-type-tools/agl-specification)解析 `Differences` 和内嵌字形名。识别点号后缀、下划线组合、`uni00660069` 这类连续的 BMP 码位和 `u1F600` 这类补充平面字符。保留单个 `uniXXXX` 的小写十六进制兼容性，以及专家字体中数字、小型大写等已有的文字映射。多字符字形在选区中保持完整。绘制 Type 3 字形时继续使用原始名称查找绘制程序。
- `PDFCore/CMaps/glyphlist.txt` 随包提供 [Adobe Glyph List 2.0](https://github.com/adobe-type-tools/agl-aglfn)，共 4281 条。数据取自 TeX Live 2026 的原始文件，版权声明保留在文件头，许可全文见同目录 `Apache-2.0.txt`。
- 内嵌简单 TrueType 省略 `Encoding` 或描述符设置符号标志时，先查字体内的 Windows 符号子表 (3, 0)，其次查 Macintosh Roman 子表 (1, 0)。支持 cmap 格式 0、2、4、6、8、10、12 和 13。对[格式 8](https://learn.microsoft.com/en-us/typography/opentype/spec/cmap#format-8-mixed-16-bit-and-32-bit-coverage)，简单字体只查找独立的 16 位字符码，跳过 `is32` 标为 32 位字符起始字的值。符号字体存在上述字节表时，即使另有已知基础编码或 `Differences`，仍按字节表选择字形。Windows 符号表按声明字宽的覆盖情况选择 00、F0、F1 或 F2 前缀，Macintosh 表直接使用原始字节。即使有 Unicode 子表，绘制也按选定的字形编号取轮廓。提取时优先使用 `ToUnicode`，缺失时尝试字形名。两种字节表都不存在时，符号字体保留已有的显式基础编码，没有基础编码时沿用 HarfBuzz 默认映射。
- 内嵌简单 TrueType 和标准 Helvetica、Times、Courier 系列支持编码字典中的 `BaseEncoding` 和 `Differences`。已知字形名可通过 Unicode 字符表定位轮廓，内嵌字体还可按原始字形名查找。提取文字优先使用 `ToUnicode`，绘制时独立解析字形。TrueType 编码字典未指定基础编码时，仅解码显式映射的字符，不推测其余字符的编码。
- 非标准的 Type 1 和 TrueType 简单字体未嵌入字体程序时，PDFCore 可通过 HBSystemFonts 按 PostScript 名匹配已安装字体。要求提供字体描述符、明确的基础编码和完整的字宽范围。字形使用本机轮廓，字符映射采用 PDF 的编码和 `Differences`，推进采用 PDF 字宽。编辑保存保留原字体引用，不把本机字体嵌入文件。跨设备显示仍取决于字体是否安装。仅有家族名、描述符名称冲突或嵌入程序损坏时不走此路径。
- Type 1 和 TrueType 简单字体中，字符码超出宽度表范围时使用字体描述符的 `MissingWidth`，未提供时按 0 推进。文字定位、绘制和正文编辑使用同一宽度。字形仍须能通过原字体编码解析。符号字体的表外字形沿用同一映射区段。复合字体仍使用 `W` 和 `DW`。
- 对于不可见 OCR 文字（`3 Tr`），`CIDFontType0` 和 `CIDFontType2` 可以只使用字符映射、字宽、竖排度量和字体描述符。缺少内嵌字体，或提供了 `ToUnicode` 但内嵌轮廓无法加载时，仍可搜索、选择和复制文字。可见文字或文字裁剪仍需有效轮廓。
- 支持 `FontFile3` 中带 TrueType 或 CFF1 轮廓的 OpenType 字体，也支持裸 `Type1C` 和 `CIDFontType0C`。CID 字体按内嵌字符集查找字形。简单 CFF 字体可按 Standard、WinAnsi、MacRoman、PDF 指定的 `MacExpertEncoding`、字体内置的 `ExpertEncoding`、自定义编码和 PDF `Differences` 查找字形。提取文字时优先使用 `ToUnicode`，缺失时按已知字形名解码。裸 CFF1 的顶层 `FontMatrix` 可指定缩放、斜切、旋转和平移。绘制与文字裁剪共享这项变换，字距和选区继续使用 PDF 声明的字宽和字体度量。`ExpertEncoding` 的 165 个编码项均按原字形名选取轮廓。缺少 `ToUnicode` 时，小型大写字母和旧式数字提取为对应的大写字母和数字。裸 `CIDFontType0C` 支持 `FDArray` 子字体矩阵和格式 0、3 的 `FDSelect`。先把 CID 映射为字形索引，再按索引选择子字体。缺少子字体矩阵时继承顶层矩阵。两层都指定矩阵时先应用子字体矩阵，再应用顶层矩阵。混用不同矩阵时保持连续坐标，不对整行统一做像素对齐或笔画加粗。
- 对 PDF 声明为 TrueType 或 CIDFontType2、实际内嵌 OpenType CFF1 的字体，按 PDF 声明解析编码。简单字体使用字符映射和 Differences，复合字体使用显式 CIDToGIDMap 或直接字形索引，不再套用 CFF 的 CID 字符集。要求 maxp 字形数与 CharStrings 条目数一致。正文编辑保留内嵌字体程序。对于明确指定基础编码的非符号简单字体，若 CFF1 按名称组织，且字宽表和 Differences 中的所有编码按名称与按原映射得到相同的非零字形索引，编辑页会将字体声明修正为 Type1。遇到未声明字宽的字符或名称冲突时保留原声明。
- 兼容声明为 `CIDFontType0`、实际内嵌按名称组织的 OpenType CFF1 的文件。这类字体的 charset 存放字符串编号。读取时先核对 `maxp` 和 `CharStrings` 的字形数，再按显式 `CIDToGIDMap` 或直接索引选字。拒绝越界索引和截断映射。真正按 CID 组织的字体仍按 charset 选字。
- 正文编辑保存时，按名称组织的 OpenType CFF1 复合字体若直接按索引选字，可在编辑页修正为 `CIDFontType0`。带显式映射的 Adobe Identity 横排字体可将 `CIDToGIDMap` 转入独立编码 CMap，按新索引重排字宽，保留原字体程序、字符码和 `ToUnicode`。该转换要求 `Identity-H`、映射覆盖所有声明的文字与字宽、字形索引有效、共用同一字形的字宽一致且非默认字宽为整数。遇到不满足条件的映射保留原声明。
- 内嵌 OpenType CFF2 字体使用 HarfBuzz 绘制默认轴值的字形。简单字体优先按名称查找，缺少字形名时按单个 Unicode 标量查找。复合字体使用显式 `CIDToGIDMap` 或直接字形索引。正文编辑保留原始字体程序。对使用 Type1 声明、`post` 格式为 3 且编码名称可唯一映射的 CFF2 简单字体，编辑页使用补上字形名的 OpenType 副本。其他页面保留原字体。当多个编码名称（例如 `/A` 与 `/uni0041`）对应相同 Unicode 标量及字形索引时，统一编辑页的 `Differences` 名称，保留原 `ToUnicode` 和字符码。带 DSIG、超过 32511 个字形或不同标量的名称冲突时保留原绑定。
- 为兼容无法显示部分 CFF2 复合字体的阅读器，编辑正文时可为当前页生成默认轴值的静态 OpenType CFF1 副本。增量保存保留原 CFF2 字体。副本沿用原字形顺序、字符映射和水平度量。简单字体沿用已核对的字形名，复合字体按上面的索引映射规则处理。每个字形的轮廓均由 HarfBuzz 读取并在转换后逐项核对。
- 静态转换仅处理每 em 1000 单位、2 至 8192 个字形、输入和输出各不超过 16 MiB 的字体。字形程序总计最多 8 MiB。拒绝转换带 DSIG、嵌入标志不适用、字形名冲突、度量表不完整或轮廓不一致的字体。不能转换时，复合字体保持原绑定，简单字体仍可使用带名称的可变字体副本。此类文件在其他阅读器中仍可能出现字体警告或缺字。
- `MacExpertEncoding` 与 CFF 内置的 `ExpertEncoding` 使用不同的码位排列。Type 3 字体也支持直接指定 `/MacExpertEncoding` 或通过 `/BaseEncoding` 配合 `/Differences` 指定字形。
- Type 3 字体可通过 `CharProcs` 绘制彩色字形（`d0`）和继承文字颜色的模板字形（`d1`）。支持可逆的 `FontMatrix`，包括旋转、镜像、倾斜和平移，以及路径、局部资源和一位图像模板。字形绘制和选区使用完整矩阵，文字只按字宽的水平投影推进。字宽投影为零时仍校验原始宽度。反向推进的正文替换可调整水平缩放并补偿后续位置。部分阅读器忽略字体矩阵的平移分量。编辑正文时，PDFCore 在目标页创建局部字体副本，把平移换算到字形空间，写在每个 `d0` 或 `d1` 之后，并同步移动字体和模板边界。当 `FontBBox` 四项全为零时，保存保留全零值，搜索和选区使用各字形的有效 `d1` 边界。没有逐字边界的 `d0` 字形仍按常规文字度量估算选区。字体边界有效时，原始选区几何保存在 `SynomancerType3Cell`，重开时与新边界核对。其他页面继续引用原字体。字体边界退化且非全零、字形程序超过 256 个、无法完整解析或超出转换预算时保留原绑定。可搜索、选择和替换有字符映射的文字。保存正文编辑前会重建目标页绘图指令，拒绝无法绘制的替换字形。字形指令可嵌套文字、其他 Type 3 字形及标记内容。内部文字和标记只用于绘图，搜索、选择、正文编辑和页面标记范围使用外层字符。嵌套字形计入页面的 50,000 字形预算，循环引用会报错。
- 图像 XObject 支持 DeviceGray、DeviceRGB、DeviceCMYK 的 1、2、4、8、16 位分量，以及以这些颜色空间为基础的 1、2、4、8 位 Indexed 图像。颜色表可为字符串或流。数组形式的 `Mask` 在解码映射和查表前匹配原始样本。显式硬遮罩流支持 1 位 ImageMask 和反转 Decode，DeviceGray 软遮罩支持上述五种位深。主图与遮罩分辨率可以不同，合成时按各自的 Interpolate 采样。SMask 优先于 Mask。DeviceGray、DeviceRGB、DeviceCMYK 和 ICCBased 主图支持等尺寸软遮罩的 Matte 去底色。CMYK 和 ICCBased 在源颜色空间中还原分量，再转换至 sRGB 并预乘透明度。
- `Separation` 单色专色支持路径、文字、图像 XObject 和引用命名颜色空间的内联图像。按 PDF 的替代颜色空间合成显示，支持设备灰度、RGB、CMYK、CalGray、CalRGB 和 ICCBased。初始墨量为 1，图像先按原始位深和 Decode 计算墨量，再转换成替代色。色调函数复用渐变的 Type 0、2、3、4 解析器和采样预算，非线性结果采用分段线性近似。正文编辑保留原专色定义，原生涂黑副本使用转换后的颜色。`/Separation /None` 使对应填充、描边、模板图像或专色图像不着墨，仍保留路径与文字裁切、文字位移和普通图像的不透明度。暂不支持多色 DeviceN 或独立印版输出。
- 路径和文字可通过 `cs/CS` 选择命名的 Indexed 调色板，分别通过 `sc/scn` 和 `SC/SCN` 设置填充、描边索引。初始索引为 0，输入取最近整数并限制到调色板范围。底色支持 DeviceGray、DeviceRGB、DeviceCMYK、CalGray、CalRGB 和 ICCBased，查表数据可用字符串或流表示。选择颜色时使用当前透明度和渲染意图。渐变和透明组的工作空间不接受 Indexed。
- Indexed 图像 XObject 的底色可直接使用 CalGray、CalRGB 或 ICCBased 数组。内联图像可以引用资源字典中的上述颜色空间和 Indexed 调色板，也可以在直接写入的 Indexed 数组中引用命名底色。调色板按底色的分量范围展开，再按渲染意图转换为 sRGB。图像的 Decode 只调整索引，透明色仍按原始样本匹配。
- 内联图像 `BI … ID … EI` 支持 DeviceGray、DeviceRGB、DeviceCMYK 的 1、2、4、8、16 位分量，以及以这三种颜色空间为基础、直接提供颜色表的 1、2、4、8 位 Indexed。支持原始字节、最多 8 层 Flate、ASCIIHex、ASCII85 或 RunLength 串联解码，按行长或过滤器结束位置读取，保留 `Decode` 和插值设置。顶层内联图像可移动、替换或删除。Flate 支持 TIFF 水平差分和 PNG 预测器，过滤器数组中的参数按顺序匹配，允许用 null 占位。每页过滤器累计输出上限为 256 MiB。内联图像支持以 DCTDecode 结束的过滤器链，JPEG 限 8 位灰度、RGB 或 CMYK，单个压缩流最多 32 MiB。按 JPEG 解码器实际消耗的字节定位后续指令，拒绝截断数据。
- 8 位 DeviceCMYK 外部图像对象支持原始样本和 JPEG。内联和外部 CMYK 图像先应用 PDF 的 `Decode`，再按设备 CMYK 色彩空间转换至 sRGB。黑色分量参与颜色转换，透明度由绘图状态或独立软遮罩控制。
- 一位图像模板支持外部 XObject 和内联 `BI … ID … EI`。内联模板与普通内联图像共用过滤器和预测器，按行补齐字节并遵循 `Decode` 反向设置。原生涂黑根据绘图范围整字移除 Type 3 的路径、图像和嵌套文字轮廓。无法取得嵌套文字轮廓时，原生涂黑会报错。
- 字形没有可用轮廓时，GraphicsCoreHB 支持从 OpenType 的 `EBLC` 和 `EBDT` 表读取 1、2、4、8 位灰度字形。也支持使用相同布局的第 2 版 `bloc` 和 `bdat` 表。优先选择含该字形的 `EBLC` 记录，复合字形始终使用同组索引表、数据表和字号。支持图像格式 1、2、5、6、7、8、9，按目标像素数选择包含该字形的字号。复合字形只引用同一字号内的部件，单个字形最多访问 1024 个节点、嵌套 16 层，重叠部件取较高覆盖率。MVG 按文字填充色显示遮罩，打印与原生涂黑使用相同的着色和定位。混合字体优先使用已有矢量轮廓。
- EBDT、bdat 和 CBDT 的原始位图格式 1、2、6、7 支持仅含度量信息的空字形。宽或高为零且记录恰好在度量信息后结束时，保留字符和 PDF 指定的前进宽度。空字形不产生可见笔画，也不扩大文字裁切范围。非空字形缺少像素时仍报错。
- 轮廓字体支持 `Tr` 0 至 7 的填充、描边、隐藏、裁切及组合模式。文字裁切在 `ET` 时统一生效，合并同一文字对象内多次显示的字形。仅裁切的文字仍可搜索和编辑。描边宽度按页面变换计算。内嵌 `sbix` 支持 JPEG 和单页 TIFF 位图字形及其 `dupe` 引用，按目标像素大小选择字形并应用其原点偏移。内嵌 `CBDT` 支持 PNG 格式 17、18、19 和未压缩格式 1、2、5、6、7、8、9，支持 `CBLC` 索引格式 1 至 5。32 位预乘 BGRA 保留原色，1、2、4、8 位覆盖率采用文字填充色。组合字形在同一字号内按有符号偏移放置，彩色分量按记录顺序叠加。若某一字号缺少目标字形，PNG、JPEG、TIFF 均优先使用含该字形且不小于目标的最小字号，否则使用含该字形的最大字号。内嵌 PNG 位图字形支持非隔行和 Adam7 隔行扫描，支持 1、2、4、8 位索引色、1 至 16 位标准灰度位深以及 8、16 位 RGB 和带透明度的灰度或 RGB。透明色按原始位深比较，再转换成预乘 RGBA8。位图字形按峰值透明度的一半确定轮廓，描边和裁切共用该轮廓。原生涂黑会整字删除命中的字形，包括只用于裁切的字形。描边命中也会移除对应的裁切轮廓。
- `gs` 可通过 `ExtGState` 设置线宽、线帽、连接样式、斜接限制、虚线、渲染意图及字体与字号。平坦度提示与 `i` 指令一样校验范围。`SM` 校验 0 到 1 的平滑度提示，MVG 沿用固定精度。支持 `TR`、`TR2` 的 `Identity` 及四通道恒等数组，支持 `TR2`、`BG2`、`UCR2` 和 `HT` 的 `Default`。新旧字段同时存在时优先使用带 2 的版本。自定义输出函数和半色调仍会报错。支持 `SA true` 和 `SA false`，可通过 `q`、`Q` 保存和恢复。启用自动描边调整时，MVG 按整页设备像素网格分别取整笔宽的水平和垂直投影，最小为一像素。直线子路径中的水平和竖直边会调整中心线位置。含曲线的子路径保留原中心线。虚线间距按原用户坐标计算，填充、裁剪与原生涂黑导出保留原几何。通过 `gs` 选取的字体与 `Tf` 共用缓存和编辑逻辑。编辑继承映射的字体时保留图形状态中的其他参数及未编辑的共享引用。
- 路径和文字描边支持非等比缩放与斜切。MVG 在描边时的用户坐标系中计算虚线和线宽。零宽线（`0 w`）按输出设备的一像素宽绘制，虚线间距仍由用户坐标决定。原生涂黑副本保留未命中的零宽线，命中的文字整字移除。零宽路径支持矩形裁切和多个重叠遮罩。局部切除前先按原用户坐标展开虚线，保留的各段仍是零宽线。曲线按控制点范围细分，边界处无法确定归属且不超过 0.0001 点的小段会舍弃。超出细分预算或输出器未保留预期的描边数量时拒绝导出。
- MVG 可在同一行绘制矢量轮廓和 HarfBuzz 能读取的 PNG 位图字形。原生涂黑按页面点大小选择字体内的 PNG 字形，保留其像素尺寸和颜色。遮罩碰到字形位图或描边时整字移除，保留的相邻矢量字形继续使用轮廓。
- Type 0 采样函数默认使用线性插值。`Order 3` 使用 Catmull-Rom 三次样条，端点外重复最近样本。每个输入维度独立处理，不足四个样本的维度保持线性。所有维度插值完成后再应用 `Decode` 和 `Range`。轴向和径向渐变在每个采样区间内自适应细分，单分量与线性近似的偏差控制在 1/1024 以内，仍受色标预算限制。
- MVG 可绘制 `sh` 指令引用的轴向渐变和径向渐变，支持反向半径、端点延伸、边界框及仿射变换。单输入采样函数支持线性和三次样条插值，可读取 1、2、4、8、12、16、24 和 32 位采样值，可独立设置渐变与函数的定义域，并支持反向 `Encode`、分量 `Decode` 和 `Range` 截断。正指数函数和由指数函数拼接的分段渐变支持独立定义域、分量限幅及嵌套拼接。每段 `Encode` 可正向、反向、截取子区间或固定到单点。每棵函数树最多 12 层、1024 个节点，每层单个拼接函数最多 256 段。颜色转换到 sRGB 后插值，非线性指数段用 256 个区间近似。单个渐变至多 16384 个色标。两圆严格嵌套时使用矢量渐变。相交、相切或分离时按原始绘制方向求解每个像素的交点，选择符合半径和延伸条件的最后一个交点。此时与网格渐变共用局部图像预算，CPU 按目标尺寸采样后由 MVG 合成。未指定输出尺寸时（含原生涂黑）每点采样 2 像素。
- `sh` 支持 Type 4 自由三角网格、Type 5 规则三角网格、Type 6 Coons 曲面和 Type 7 张量积曲面。曲面按目标像素尺度与控制点偏移量细分，每边最多 128 段，连续复用边的曲面共享细分密度。当前在 CPU 上按目标像素网格插值，MVG 合成局部图像。未指定尺寸时（含原生涂黑）每点生成 2 像素，导出后放大网格可能看到像素。每页最多 262144 个顶点，局部图像与其他图像共享 64 MiB 预算。网格可直接指定 DeviceGray、DeviceRGB、DeviceCMYK 或 ICCBased 颜色，也可先插值单个参数再应用颜色函数或函数数组。ICC 转换在插值和函数求值后按 8 位分量分批执行。
- 路径和文字的填充与描边、渐变、图像 XObject 及亮度遮罩支持 `CalGray` 和 `CalRGB`。按白点、黑点、伽马和 RGB 矩阵转换至 sRGB，普通透明组支持 CalRGB 工作空间，仍在 sRGB 中合成。对轴向和径向渐变，在源分量空间按每步不超过 1/128 的变化量补采样，再转换颜色。每个页面解释器最多缓存 64 个校准颜色空间。
- 灰度、RGB、CMYK 的 ICCBased 配置支持每分量在 `[0 1]` 内的自定义 `Range`。普通绘色和渐变在转换前限幅。1、2、4、8、16 位 ICCBased 图像 XObject 支持颜色键和显式遮罩，JPEG 限 8 位。未指定 `Decode` 时，按配置的 `Range` 映射样本。显式指定时先按 `Decode` 映射再限幅，支持反向映射。
- 渐变可通过 `/Function` 数组为每个颜色分量指定一个单输出函数。支持混用上述采样、指数、拼接函数和下述计算器函数。各分量在原颜色空间合并，保留各自的分段边界和突变，再进行颜色转换。
- `sh` 支持 Type 1 二维函数着色。按 `Matrix` 和页面变换定位函数域，支持 `BBox`、每分量独立函数、Type 4 双输入计算器及 Type 0 双线性和双三次采样。采样支持 1、2、4、8、12、16、24、32 位，横向样本优先排列，支持两轴反向 `Encode`、分量 `Decode` 和 `Range`。与网格渐变共用局部图像预算和采样尺寸，原生涂黑按每点 2 像素生成局部图像。
- 轴向和径向渐变支持单输入 Type 4 计算器函数，支持算术、逻辑、栈操作及 `if`、`ifelse` 条件分支。结果按 `Range` 截断。绘制时以 256 个区间为基础，按中点误差最多再细分 12 层，极窄的色带可能无法采到。每个函数最多 64 KiB、4096 条指令、32 层过程和 100 个栈元素，整页共享求值预算。
- 页面和 Form XObject 可使用透明度组。MVG 以 RGB 合成，支持 DeviceRGB、RGB ICC 配置和继承的颜色空间。源颜色转换到 sRGB 后再混合，使用其他 RGB 工作空间时可能与原稿有色差。支持 Normal、Multiply、Screen、Overlay、Darken、Lighten、ColorDodge、ColorBurn、HardLight、SoftLight、Difference、Exclusion、Hue、Saturation、Color 和 Luminosity。混合模式数组按声明顺序选择第一个可识别的名称。数组为空、含非名称对象或没有可识别的模式时会报错。组透明度只作用于合成结果，组内填充和描边的初始透明度均为 1。图像支持非描边透明度。
- RGB 合成预览接受描边套印 `OP`、填充套印 `op` 和套印模式 `OPM`（0 或 1），不模拟印刷分色。图像的 `SMask` 支持 8 位 DeviceGray JPEG，按蒙版自身的尺寸解码后应用 `Decode`。
- 简单字体的 `ToUnicode` 映射允许单字节源编码带一个前导零字节。归一化后仍会拒绝重复映射，复合字体保留原有编码宽度规则。
- MVG 支持图形状态软蒙版的 Alpha 和 Luminosity 模式。蒙版坐标在执行 `gs` 时固定，可作用于文字、路径、图像及透明组。蒙版中的文字不计入正文。亮度蒙版需指定颜色空间，支持灰度、RGB 和 RGB ICC 背景色（`BC`），默认黑色。嵌套最多 8 层。
- 软蒙版合成后对覆盖率应用 `TR`。支持 Identity、单通道 Type 2 正指数函数、Type 0 线性和三次样条采样函数、Type 3 分段函数和单输入单输出的 Type 4 计算函数。Type 4 可以用作分段函数的子函数，必须提供输出范围。采样支持 1、2、4、8、12、16、24、32 位及自定义 `Encode` 和 `Decode`，包括反向映射。每页最多解析 4096 个函数节点，采样数据与计算函数代码合计不超过 16 MiB，嵌套最多 8 层。计算函数与渐变共享页面指令预算。
- 顶层输入输出限定于 [0, 1]。蒙版边界外的 Alpha 初值为零，亮度初值来自背景色。MVG 在绘制前验证全部 256 个覆盖率输入并查表。原生涂黑对恒定区域按实际覆盖率求值，对连续亮度渐变按下文的采样规则重建，不复制原函数。计算出错时停止导出。
- 原生涂黑在重建透明组时仍会裁除遮罩覆盖的图形，命中的文字整字删除。页面或 Form 的挖空组（`/K true`）支持正常混合的不透明纯色路径、文字和不透明图像，组外仍可整体设置透明度。纯色路径和文字共用同一透明度时，在组上统一应用一次透明度。不同透明度的纯色填充和描边按裁剪后的形状挖空下层，虚线和描边在画笔坐标系中展开，完全透明的填充也会挖空。混合透明度的轮廓文字支持填充、描边、文字裁剪及其组合。原生涂黑先移除命中的完整字形，再计算挖空区域，以免背景留有字形轮廓。MVG 按完整页面的输出像素网格处理混合透明度下的发丝线和自动对齐描边，分块时沿用同一网格。原生涂黑没有像素网格，遇到需要展开为轮廓的混合透明度发丝线仍会报错。挖空组内的单个纯色路径或文字可使用软蒙版。蒙版只改变不透明度，完全透明的部分也会按裁剪后的轮廓挖空下层。普通混合模式下，嵌套透明组按子对象裁剪后轮廓的并集挖空背景，保留组内叠加顺序，组透明度和软蒙版各应用一次。挖空组内的图像支持混合透明度。软蒙版图像按整幅图像的裁剪范围挖空，最近邻采样的二值硬遮罩只按可见像素挖空。原生涂黑保存时会清除被后续挖空操作完全裁掉的图像样本。隔离挖空组的直接子对象以透明背景混合，普通子组内仍保留正片叠底、滤色等混合效果。非隔离挖空组在调用时使用普通混合、外层不需要重建背景时，可按裁剪后的轮廓分开子对象，将组透明度和组软蒙版分别应用到各子对象，再与原背景混合。子对象重置自己的蒙版不会清除组蒙版。色键遮罩、显式硬遮罩和模板图像在直接绘制或共用同一透明度时保留插值边缘。模板图像在画笔完全透明时仍保留原始覆盖范围。原生涂黑副本对插值图像和从中分离的灰度软蒙版同时启用插值，透明像素的颜色仍清零。不同读取器在透明边缘的颜色可能略有差异。不同透明度叠加且需要按插值边缘挖空下层的硬遮罩、叠印及其余需要重建外部背景的组内混合仍会报错。
- 页面解释器支持标记点 `MP` 和 `DP`、平坦度提示 `i` 和嵌套的 `BX`、`EX` 兼容区段。兼容区段允许跳过未知扩展指令。已知但未实现的绘制操作、错误参数和未闭合区段仍会报错。
- `findString` 逐页搜索。`findString(_:fromSelection:withOptions:)` 从已选范围之后查找首个匹配，指定 `.backwards` 时从范围之前向前查找。需要跨页匹配、异步读取或流式检索时使用 `PDFReadingDocument`。底层阅读和编辑接口使用从一开始的页码，页面显示坐标原点在左上角。
- `PDFPage.annotations` 包含暂存的修改。`dataRepresentation()` 和 `write(to:)` 合并批注后生成增量更新。旋转页面或修改已有表单字段后，重新获取 `pageRef` 和 `documentRef` 即可读取新版本。普通批注和目录改动在序列化时合并。增量保存保留历史字节，不适用于安全涂黑。
- 支持新建文本便签、自由文本、矩形、圆形、直线、手写笔迹及高亮、下划线、删除线和波浪线。已有可编辑批注支持修改备注、平移和移除，受原文件权限及关联对象限制。平移会同步更新页面坐标中的顶点和笔迹，可同时修改 `contents`。文字标记、直线、矩形和圆形还支持修改 `bounds` 尺寸和 `color`。保存时重建标准外观并保留批注标识、作者、弹窗和回复。移出页面、修改受保护批注或重绘不支持的复杂样式时，序列化失败。需要详细错误时使用 `try document.serialized()`。
- 批注自身的 `/OC` 可引用图层或图层组合。屏幕与打印分别检查批注标志、图层状态及外观流的图层条件。`PDFPage.annotations` 保留隐藏批注，`shouldDisplay` 仍反映 NoView 位。`annotation(at:)` 和阅读器交互列表跳过隐藏图层中的批注、链接及表单控件，保留可见项的原始索引。移动或修改已有批注后保留原图层引用。
- 批注、链接和表单控件支持独立设置 `shouldDisplay` 和 `shouldPrint`。新建时默认两者均为真，可通过 `PDFAnnotationKey.flags` 指定初值。读取未提供 `/F` 的批注时默认显示、不打印。两个开关只改变 NoView 和 Print 位，保留锁定等标志。关闭显示后仍能从 `annotations` 读取并恢复显示，`annotation(at:)` 会跳过该批注。
- 通过 `PDFAnnotation.popup` 关联 `.popup` 批注，用它的 `bounds`、`isOpen` 保存位置及开关状态。页面列表和父批注共用弹窗对象。将 `popup` 设为 `nil` 或单独移除弹窗会保留父批注及回复。编辑外部文件时，仅当页面列表与外部引用中的两份父子字典字段完全一致且配对唯一时，才会修正重复引用。
- 使用 `PDFAnnotation(bounds:forType:withProperties:)` 和 `.stamp` 创建印章。`stampName` 可以带前导斜杠，写入时按 PDF 名称转义，重开后如 `/Approved`。也能读取外部文件用字符串保存的印章名。名称限 1 至 127 个 UTF-8 字节，不能含控制字符。新建印章未指定名称时使用 Draft。自研命名印章改名时重绘矢量标签，`contents` 单独保存备注。外部印章改名时保留原有外观流，避免覆盖自定义图片或签名。
- 普通标记批注通过 `userName` 和 `modificationDate` 读写作者与修改时间。新建时也可用 `PDFAnnotationKey.textLabel` 和 `.date` 传入字符串和 `Date`。默认不填入系统用户名或当前时间。作者最多 1024 个 UTF-8 字节，写入日期使用 UTC，精确到秒。设为 `nil` 可删除已读取的相应字段。仅修改这两个字段会保留原有外观、创建时间与回复。链接和表单控件仅支持修改时间，控件的 `/T` 仍由 `fieldName` 表示。
- 文字标记可通过 `PDFAnnotation.markupType` 切换 `.highlight`、`.underline` 和 `.strikeOut`。扩展属性 `markupStyle` 还支持 `.squiggly`。与系统枚举一致，读取波浪线的 `markupType` 得到 `.highlight`，需要区分时读取 `markupStyle`。仅对已有文字标记提供转换。设置 `.redact` 后保存会报错，永久删除内容请使用涂黑功能。
- 阅读器可修改文字标记、便签、手绘、矩形、椭圆、直线、折线和多边形的颜色。`PDFReadingAnnotation.annotationColor` 给出可供编辑的 RGB 颜色，灰度与 CMYK 在读取时转换。使用 `PDFEdit` 的 `.comment` 操作设置 `annotationColor`，可以在一次保存中同时修改评论和颜色。单独换色保留原来的不透明度和图形内部填充色，重新生成标准外观。自定义外观中的额外装饰可能不会保留。
- 用 `PDFReadingAnnotation.annotationOpacity` 读取批注不透明度，用 `interiorColor` 和 `interiorOpacity` 读取填充。阅读器可分别调整描边与填充的不透明度，也能为矩形、椭圆和多边形添加或移除填充。对已有填充的线端也可以调色。
- 对 `.comment` 编辑设置 `PDFEdit.annotationOpacity`，范围为 0 到 1，显式值优先于标记切换的默认值。用 `edit.interior = .fill(color: .yellow, opacity: 0.25)` 添加填充，传入 `nil` 颜色可保留已有灰度、RGB 或 CMYK 分量，`.clear` 移除填充。若原填充继承描边不透明度，单独调整描边时会把原值显式写入 `/ca`，同步更新标准外观。
- 通过 `PDFReadingAnnotation.annotationStroke` 读取手绘、直线、折线、多边形、矩形和椭圆的线型。对 `.comment` 编辑设置 `PDFEdit.annotationStroke` 可一次更新线宽、虚线数组和端点。空数组表示实线。阅读器提供虚线、点线和恢复导入图案的选项。
- 直线和折线各端可选无装饰、方形、圆形、菱形、开放或闭合箭头。增粗或添加端点时按需扩展批注边界及外观流边界。矩形和椭圆相应调整内缩值，保持原来的描边中心线。缩小线宽时保留已有边界。
- 在批注编辑面板选择审核状态，可选填审阅者。用 `PDFPageEdit.review(index:state:author:)` 追加一条隐藏的标准审核回复，支持接受、拒绝、取消、完成和重置。审阅者上限为 512 个 UTF-8 字节，省略时不写入用户名。审核时间使用当前 UTC 时间。单独审核不会更改原评论、作者或外观。可以与评论、样式或普通回复一起提交并撤销。
- `PDFReadingAnnotation.reviewHistory` 汇总直接或链式审核回复，按修改时间排序，同一秒内按页面批注顺序排列。`review` 是最新状态。重置会追加一条 `None` 记录。删除批注会同时移除其审核记录，普通回复保留并解除关联。书库通过 `reviewHistory` 保存和导出各次审核的状态、作者与时间，只有最新状态为 `Completed` 时显示已完成。旧书库仍可读取完成标记。切换完成标记时会追加 `Completed` 或 `None`，保留既有历史。
- 阅读器编辑标记时可同时切换样式和修改评论。仅切换样式会保留原选区的坐标顺序、标识符、作者和讨论关系，重新生成外观。转为高亮时不透明度最高为 0.32，默认高亮转为线条时恢复不透明。带动作、旋转或复杂外观状态的批注可能拒绝转换。
- 便签（`.text`）的 `iconType` 支持 `.comment`、`.key`、`.note`、`.help`、`.newParagraph`、`.paragraph` 和 `.insert`，默认值为 `.note`。可在初始化时传入 `[PDFAnnotationKey.iconName: PDFAnnotationTextIconType.help]`。阅读器可在新建和编辑便签时选择图标，保存时同步写入 `/Name` 和矢量外观。只改备注会保留已有外观。导入的自定义图标不提供标准图标选择器。
- 直线批注使用 `.line`。相对批注矩形左下角设置 `startPoint` 和 `endPoint`，两个端点须在矩形内且不能重合。用 `startLineStyle` 和 `endLineStyle` 分别设置 `PDFLineStyle` 的 `.none`、`.square`、`.circle`、`.diamond`、`.openArrow` 或 `.closedArrow`。可调用 `PDFAnnotation.name(for:)` 和 `PDFAnnotation.lineStyle(fromName:)` 转换带斜杠的名称。线端外观受批注矩形裁剪，请为装饰留出空间。暂不支持重绘带引线、测量或说明文字的复杂直线。
- 矩形、圆形和直线的封闭线端可以读写 `interiorColor`。设为 `nil` 清除填充，填充与描边可分别指定透明度。已有的灰度、RGB 和 CMYK 填充在只修改边框时保留原颜色数组。写出时同步更新 `/IC`、透明度和标准外观。
- 手写、直线、矩形、圆形和链接批注可通过 `border` 读写 `PDFBorder`。支持 `lineWidth`、`style` 和 `dashPattern`，可以原地修改。实线与虚线均可保存，其他样式会报错。线宽范围为 0.01 至 100 点，链接、矩形和圆形另允许 0 点隐藏边框。虚线接受 1 至 32 个正数，每段 0.01 至 10000 点。读取时兼容普通 `/Border` 数组与 `/BS` 字典。
- 手写批注使用 `.ink`、`paths`、`add(_:)` 和 `remove(_:)`。macOS 接受 `NSBezierPath`，iOS 接受 `UIBezierPath`，坐标相对批注矩形左下角。可原地修改路径、移除单笔、调整颜色和备注。保存时按 0.025 点容差把曲线转成 `/InkList` 折线，每个子路径单独成笔，同时更新外观。重绘要求路径落在批注范围内，最多 2048 笔、65536 个点。删除整条批注请调用 `page.removeAnnotation(_:)`，空笔迹不能保存。
- 新建文字标记时可设置 `PDFAnnotation.quadrilateralPoints`。每组四个 `NSValue` 按左上、右上、左下、右下排列，坐标相对批注矩形左下角。未设置时使用整个矩形。重新打开后可读取和改写各行顶点。仅改变批注矩形大小或位置时相对坐标不变，要改变每行形状需显式设置新顶点。
- 可通过 `PDFDocument.outlineRoot` 读取或替换目录，用 `PDFOutline` 编辑标题、折叠状态和子节点。移动时先调用 `removeFromParent()`，再调用 `insertChild(_:at:)`。目录根节点作为容器使用。目录项和链接批注支持 `PDFDestination(page:at:)`、`PDFActionGoTo` 和 `PDFActionURL`。目标页须属于当前文档，网址限无凭据的 HTTP 和 HTTPS。
- `.link` 批注支持新增、调整矩形、更换目标、移除。可同时更新链接目标、矩形、颜色和备注，设为 `contents = nil` 可删除备注。新链接默认无边框，只设置颜色时创建 1 点边框。已有链接保留边框样式和宽度，改色不会显示原本隐藏的边框。只改备注保留原有点击区域和外观，带自定义外观的链接不支持改色或修改边框。保留未改动的命名目标和适配模式，显式设置新坐标时写入 XYZ 目标。读取时缺省坐标按页面显示原点推算。
- `PDFDisplayMode` 的四个枚举值与系统一致。SwiftUI 端使用 `PDFViewer.displayMode($mode).displaysAsBook($cover)` 绑定单页、双页、连续滚动及封面选项。默认单页连续滚动。双页模式下前后翻页按页组移动，跳转和编辑仍按物理页定位。
- 视图层继续使用 SwiftUI 的 `PDFViewer`。当前公开接口尚未覆盖系统的 `PDFView`、缩略图视图、完整表单、委托、通知和所有批注属性。页面重排、正文修改、历史管理等操作由 `PDFEditingDocument` 提供。

#### 通过 PDFAnnotation 填写已有表单

从 `page.annotations` 读取已有的 Widget。可使用 `fieldName`、`widgetFieldType`、`widgetControlType`、`isReadOnly`、`isPasswordField`、`isMultiline`、`hasComb`、`maximumLength`、`widgetDefaultStringValue`、`isListChoice`、`choices`、`values`、`buttonWidgetStateString`、`allowsToggleToOff` 和 `radiosInUnison` 查询属性。对已有控件，这些元数据在当前实现中只读。

```swift
if let page = document.page(at: 0) {
    for widget in page.annotations where widget.fieldName == "Amount" {
        if widget.widgetFieldType == .text && !widget.isReadOnly {
            widget.widgetStringValue = "15"
        }
    }
}
```

`widgetStringValue` 可写普通文本、可编辑下拉框的自定义值和单个选项。选择字段优先匹配显示名，其次匹配导出值。多选时请通过 `PDFReadingField.choice` 读取全部索引。`buttonWidgetState` 可切换复选框和单选按钮。每次成功修改会创建一份内存增量版本，跨页控件、计算结果、页面预览、`dataRepresentation()` 和 `write(to:)` 共用这个版本。校验失败时属性保持原值。批量修改、需要错误信息或指定重名选项索引时，请使用 `PDFEditingDocument.apply(_:expected:)`。已有控件的字段结构属性仍为只读，暂不支持设置签名。

#### 新建表单控件

```swift
let item = PDFAnnotation(bounds: CGRect(x: 20, y: 130, width: 160, height: 24),
                         forType: .widget, withProperties: nil)
item.widgetFieldType = .text
item.fieldName = "City"
item.maximumLength = 32
item.widgetStringValue = "上海"
page.addAnnotation(item)
```

保存前可设置新控件的字段名、类型、只读状态、文本长度及多行标记、选项与导出值、按钮类型及选中状态。支持文本框、复选框、单选按钮、单选列表和下拉框。相同字段名的单选按钮组成同一组，可分布在多个页面。用 `buttonWidgetStateString` 指定各自的选项名。每组只选中一个选项，除非开启同值联动。

新字段使用不含句点的非空名称，不能与已有根字段重名。新增控件会写入页面批注和 AcroForm 字段树，并保存可独立绘制的正常外观。无效名称、冲突选项、超长文字或不支持的控件会使 `serialized()` 抛出错误。暂不支持新建签名、密码、推送按钮和脚本控件。

#### 删除表单控件

对已保存的文本框、复选框、单选按钮和选择框调用 `page.removeAnnotation(item)`，保存时会同步更新页面批注和 AcroForm 字段树。跨页共享字段保留其余控件，删除单选项时同步裁剪选项列表。若剩余控件不再提供原选项，对应的当前值或默认值会改为 `/Off`。删除最后一个字段后移除空表单。

只读、密码、签名、脚本控件以及带 XFA 或计算顺序的表单不支持此操作。请检查 `serialized()` 抛出的错误或 `write(to:)` 的返回值。增量保存会保留旧版本中的数据，删除控件不能用于保密涂黑。

#### 跨页共享表单字段

`PDFEditingDocument.apply(_:expected:)` 的 `setText` 和 `setChecked` 可从任意一个控件修改同一终端字段。按父字段的 `Kids` 关联控件，支持嵌套字段继承。父字段只保存一份值，各页文本框按自身尺寸和对齐方式生成外观，复选框同步选中状态。整个操作对应一次撤销或重做。

单个字段最多支持 4096 个间接引用的控件。共享控件必须可编辑，复选框的选中导出名必须一致。重复控件、同一批多次写入同一字段、冲突状态和受保护控件会使整批修改失败。通过公式检查的计算表单支持多页共享输入和结果控件。按名称编辑时使用页面顺序中的第一个控件，直接编辑可指定任一输入控件。每次事务按计算顺序求值，各结果同步到全部控件。缺失、重复、隐藏或附带额外动作的共享控件会使计算表单保持只读。

#### 批量整理页面

在独立阅读器的缩略图面板中选择多页，输入移动后第一张选中页的物理页码即可移动。可以按印刷页码筛选并追加选择。切换筛选条件会保留之前的选择。批量旋转或删除也作用于全部已选页面。删除前需要确认，至少保留一页。

```swift
func movePages(in editor: PDFEditingDocument) async throws {
    let revision = await editor.revision
    try await editor.organize(.move(to: 1), pages: [2, 4], expected: revision)
}
```

在四页文档中，上例生成的顺序为 2、4、1、3。页码从 1 开始，选中页保持原有顺序。每批变更产生一个可撤销修订。目标顺序未变时不产生修订。过期修订、无效页码和删除全部页面会被拒绝。删除会清理指向被删除页的导航，文件历史仍可能包含原内容。

单选组通过 `PDFReadingField.isRadioButton`、`isSelected` 和 `allowsDeselect` 读取当前控件状态。阅读器与 `setChecked(index:value:)` 共用同一条写入路径。选中一个控件时更新父字段 `/V` 及各页控件的 `/AS`，保留已有的开关外观和选项名。缺少外观时生成空心圆和实心圆点，优先保留已有的非 Off 状态名，其余按 `/Kids` 的零基索引命名。支持禁止取消（NoToggleToOff）和相同导出名联动（RadiosInUnison）。仅允许取消当前选中的选项。

#### 下拉框与列表框

`PDFReadingField.choice` 可读取选项的导出值、显示名、零基选中索引和自定义文本。阅读器与 `setChoice(index:indices:)` 支持单选、多选和清空。可编辑下拉框还可以用 `setText(index:value:)` 输入自定义文字。共享控件按各自的尺寸重建外观。索引排序后写入 `/I`，相应导出值写入 `/V`，以区分导出值相同的选项。列表用 `/TI` 指定起始行，选中项显示蓝底白字。

每个字段最多 4096 个选项，单个字符串最多 8192 字节，选项及数组值的解码输入合计最多 1 MiB。列表最多绘制 256 个可见行。选项和索引不一致时不提供选择编辑。

#### 插入文件与导出选页

在独立阅读器的页面整理菜单中选择“在此页后插入 PDF”，将所选文件的全部页面插入当前页后。对应的 `PDFEditingDocument.insertPages(from:after:expected:)` 接收 PDF 数据、从 1 开始的物理页码和当前修订。整次插入可一次撤销。输入文档的目录不会覆盖当前目录。

在缩略图面板选择页面后，使用编辑菜单导出。对应的 `exportPages(_:expected:)` 按文档顺序生成独立文件，不改变编辑会话或原文件的保存状态。选中第 2 页或之后的单个页面，可以在该页之前拆分。`split(before:expected:)` 使用从 1 开始的物理页码，按同一版本生成前后两份副本。拆分与选页导出会移除已丢弃页面的表单控件。如果单选组的当前值或默认值只对应已移除的按钮，该值会重置为 `/Off`。裁减页面时，若保留的文本或选择控件、祖先字段和 AcroForm 都没有 `/DA`，会在表单默认资源中补充 Helvetica（WinAnsi），使用自动字号和黑色。已有字体和默认外观保留。此默认字体不覆盖中文等 WinAnsi 以外的字符。

拆分和选页导出（含全选）时，普通文本框若包含 WinAnsi 以外的字符且没有 `/AP`，会用 HarfBuzz 生成独立的字形轮廓外观，并保留原有的可编辑字段值。轮廓不会添加页面文字层。密码框、XFA、已有外观和无法生成外观的复杂字段保持原状。

导出会重建可达对象并去除增量历史，仍可能保留共享资源和元数据，不适用于安全涂黑。受保护的文档或无法安全重写的页面结构可能拒绝插入或导出。

#### 涂黑与擦除副本

独立阅读器的选区菜单可生成涂黑或擦除副本。导出前逐页核对遮罩，特别是斜体、组合附标、扫描件和定位不准的 OCR 文字。遮罩按选中文字的几何区域计算。文档中其他位置的相同内容不会自动处理。

`PDFRedactedCopy` 接受从 1 开始的物理页码和原 PDF 用户空间中的矩形。各模式都先合并可见批注外观，再新建文档。输出不保留原文字层、链接、表单、可编辑批注或增量历史。文件达到 512 MiB 时拒绝导出。

独立阅读器和 PDFRedactedCopy 默认使用 Native，对应 `resolution: .native`。导出按页面绘制指令重建，不设整页 DPI。遮罩向外扩 0.01 点，碰到遮罩的字形整体删除，其余文字转为矢量轮廓，无法搜索或复制。实色路径与遮罩外区域求交，描边先转成轮廓。位图按原像素尺寸解码，清除命中像素的颜色和透明度，再重新编码。支持嵌套路径和文字裁剪，按保留的轮廓对实色路径求交，并清除裁剪范围外完全不可见的图像采样。轴向和嵌套圆径向渐变按裁剪、扣除遮罩后的可见区域重建。只保留影响可见区域的色标及边界插值，隐藏区间用相邻的可见颜色重新插值。保留的区域仍使用矢量渐变，重新采样可能产生细微色差。遇到无法分解的软遮罩、斜切图像、非矩形裁剪下的零宽描边或超出复杂度限制的路径时，整份原生导出失败。此时可以手动选择位图模式。

原生模式可以将实色路径、描边、轮廓文字和图像组成的 Alpha 或亮度软遮罩拆成互不重叠的等透明度区域。支持嵌套的矢量软遮罩和隔离透明度组内的 16 种 PDF 混合模式。组内对象先合成，组透明度只应用一次。Alpha 遮罩只取合成后的透明度。亮度遮罩在混色时保留预乘 RGB，合成结束后再计算亮度并应用传递函数。遮罩下的路径、图像和渐变按区域分别重建。亮度遮罩中的文字命中涂黑范围时，整字边界框会从可见区域中扣除，避免删除暗色字形后露出下方内容。遮罩图像按最近邻采样，将相同遮罩采样值的连续像素合并为矩形（涉及混色的亮度遮罩按 RGBA 区分），扣除涂黑区域后仅输出可见部分，不复制遮罩原图。每张图像最多允许 256 种采样组合和 50,000 个合并矩形，仍受整页复杂度限制。开启插值时仅支持遮罩采样值恒定的图像。软遮罩内的 Type 3 和 PNG 位图字形按整字处理。只要涂黑区域与该字形绘制内容的联合边界框相交，导出时就移除整组绘制指令，包括填充、描边和内部透明度组。保留的字形沿用遮罩的图像采样和复杂度限制。遮罩内使用文字裁切时，原生导出会在 ET 处合并同一文字对象保留的字形，再与已有裁切相交。命中描边也会删除对应裁切轮廓。全部字形被删除时，后续绘制受空裁切约束，直到恢复图形状态。

原生涂黑支持 Alpha 遮罩内透明度恒定的轴向和嵌套径向渐变。亮度遮罩支持恒亮度渐变和分段恒亮度的阶梯渐变，涉及非普通混合时要求每段 RGB 恒定。按轴向分界线或径向分界圆拆分可见区域，保留变换、延伸范围及裁切，不复制原渐变函数。单独使用一条连续亮度渐变时，先从裁切区域扣除涂黑范围，再用可见区间的亮度值重建灰度矢量软遮罩。导出前会替换临时遮罩并压实文件，不保留临时图像、原始颜色表或历史版本。遮罩内部允许连续亮度渐变与恒定覆盖区域相乘，支持外层 Alpha 或亮度遮罩、隔离组透明度及裁切。每个区域最多含一个连续变化因子，最多 256 个区域，每条渐变最多 256 个有效分段。页面可在隔离透明组内使用连续渐变遮罩，也可以对整组应用遮罩。组内对象先合成，重叠部分只应用一次组遮罩。父子组各自的遮罩可逐层生效，导出时递归检查各层资源并重建灰度渐变。同一遮罩内部仍不支持多个连续渐变相乘或在连续渐变上叠画。依赖非隔离组外部背景的混合和遮罩中的零宽描边仍会拒绝原生导出。

原生涂黑和受限位图打印支持连续亮度渐变上的传递函数。先把组透明度和渐变透明度计入亮度，再对每段按不大于 1/256 的亮度间隔采样，保留原渐变的跳变点。仅当所有中间采样点的覆盖率与直线插值相差不超过 1/2048 时才合并分段。采样点之间的尖峰或突变可能被平滑。渐变外的零输入单独求值，因此反相函数可以使原本透明的区域可见。

原生模式保留连续的轮廓坐标，不把屏幕字形的加粗和像素对齐写入文件。阅读器对路径和字体的抗锯齿处理可能不同，小字号在屏幕上可能显得偏细。逐字写入轮廓也会增大文件体积。

手动选择位图模式时可按 300、600、1200 DPI 或自定义正整数 DPI 输出。预览根据视口宽度、屏幕倍率和缩放比例重新渲染，超过整页预览预算时按可见区域分块细化，导出独立计算。按同一像素网格分块处理，每块长边最多 2048 像素，遮罩在分块前统一向外取整并外扩一个像素。单页超过 256 × 1024² 像素时拒绝导出。全部页面都会失去矢量内容。

宿主提供识别服务时，原生和位图两种模式都可勾选 OCR 搜索层，默认关闭。导入 `PDFViewer` 后调用 `copy.searchableData(backend:using:progress:)`，识别器只接收已清除内容的副本渲染图和空的原文列表。写入前排除包围框与遮罩相交的整行，倾斜文字和相邻行也可能被排除。无可用文字或识别出错时不导出搜索版，可关闭 OCR 导出普通副本。OCR 可能误识别，分享前请重新打开副本核对搜索和复制结果。

涂黑副本与原件分开保存。原件、书库历史、缓存和已有备份仍可能包含原文。普通矩形批注、删除页面、增量保存和导出选页都不能替代涂黑。对外提供文件前应检查生成的副本。

#### 打印

macOS 客户端可以在主线程调用 `document.printOperation(for: info, scalingMode: .pageScaleDownToFit, autoRotate: true)`。返回的 `NSPrintOperation` 使用创建任务时的批注快照。它按裁剪框和页面旋转绘制，忽略隐藏或未设打印标志的批注。`.pageScaleNone` 保留原尺寸，超出可打印区域的内容会被裁剪。`.pageScaleToFit` 允许放大或缩小，`.pageScaleDownToFit` 只缩小。

文档锁定、禁止打印或无法构建打印外观时，上述接口返回 `nil`。已解锁的加密文档可按权限逐页栅格化打印。加密页含需打印的批注时，直接调用上述接口返回 `nil`，请使用独立阅读器的打印入口绘制批注。普通文档的只读预览也使用矢量打印。独立阅读器对受保护的未加密表单使用 300 DPI 位图，避免把表单对象传给打印系统。对已解锁且允许打印的加密文件，阅读器从原文件核对标准安全处理程序的打印权限。允许高质量打印时按 300 DPI 生成位图，仅允许低质量打印或无法确认质量时按 150 DPI 生成。宿主使用所有者权限打开时按 300 DPI 生成。位图长边最多 4096 像素，大幅面页面的实际分辨率可能更低。打印中间数据可能含有历史内容，只能用于绘制，不能作为导出或涂黑副本。

#### 书库编辑队列

`ReaderPDFCommands.swift` 定义书库持久化命令和页面操作。`ReaderPDFEditing.organize` 根据稳定页标识解析页码，调用 PDFCore 处理旋转、移动、重排、保留、删除、插入空白页、目录和链接。插入空白页时使用编辑记录的 UUID 作为新页标识，重复标识会导致操作失败。提取与拆分使用 `exportPages`。正文、图片和旧版平移命令的内容已在入队时生成，恢复时直接使用快照，避免重复应用。宿主仍负责文件身份核验、插入外部文档、事务和版本管理。

`ReaderPDFContentWriter.swift` 在书库工作副本上写入正文、图片和组合对象的修改。它使用 PDFCore 读取文字、检查页面与修改权限，通过 BookCompression 解码内联图片。写入前先重开候选数据，检查文字或对象位置，再原子替换工作副本。正文排字仍使用 Core Text。该增量写入器要求传统交叉引用表，保留历史内容，不能用于安全涂黑。旧阅读器的页面对象适配、拖拽预览与系统序列化修复仍在 `ReaderPDFTextLayer.swift` 中。

#### 书库批注回写

独立阅读器从打开时的书库快照生成可编辑副本。保存文件和把批注更新到书库是两步操作。回写前，宿主核对保存文件、书籍版本和批注版本，再由 `ReaderPDFAnnotationChanges` 按原始页标识与批注名称比较记录。页面重排后批注跟随原页，删除整页不会删除书库中的批注。文件中仍有同名条目却无法读取、名称重复或新标识已被占用时，宿主拒绝回写。

`ReaderPDFMarks`、`ReaderPDFAnnotations` 和 `ReaderPDFAnnotationChanges` 这三个源文件可以独立于系统 PDFKit 编译。旧阅读器使用的系统批注对象和页面适配保留在 `ReaderPDFKitAnnotations.swift`。这些旧适配文件仅供系统对照测试，应用目标通过 `Configurations/App.xcconfig` 排除它们。

#### 宿主集成

macOS 和 iPad 应用的阅读标签、分屏和翻译预览统一使用 `PDFViewer`。原来的阅读器切换设置不再生效。正文、缩略图、书库封面、OCR、图片编辑和指定 DPI 的涂黑副本统一使用 MVG Metal。旧绘制偏好不再生效。页面绘制失败会报告错误，后续页仍可独立绘制。阅读器按批注左上角定位，独立处理 `NoZoom` 和 `NoRotate`，支持已有外观流和自动生成的外观。页面缓存区分阅读缩放比例和输出像素尺寸。指定 DPI 的 `PDFRedactedCopy` 初始化方法由 `PDFRenderer` 提供，原生矢量涂黑仍可单独使用 `PDFCore`。每个标签的两个窗格共用一个 `PDFViewerComparison`。启用同步后，聚焦窗格发送物理页码、旋转后裁切框内的相对中心和绘制比例。另一侧将位置映射回自身页面，页码超出范围时停在最后一页，缩放受本窗格的 50% 至 400% 限制。标签关闭由宿主统一核对两个窗格的未保存编辑，翻译预览仍可单独关闭。

Metal 屏幕预览支持路径的渐变图案和有色平铺图案填充，按路径填充规则裁剪，并分别绘制描边。每页最多展开 4096 个图块。旧书库修订的批注带有 `/SynomancerHatch /weave`，且同时缺失 `/CS2` 与 `/P1` 时，按原有 24 点编织单元、旋转角度和 RGB 操作数恢复矢量纹理。原始 PDF 保持不变。独立预览没有视图缩放值时按 100% 定位固定大小的便签。批注外观引用缺失的图案资源时，屏幕预览会略过这一处填充，保留其余图形和文字。正文、打印和原生编辑仍严格检查图案资源。

SwiftPM 的 `PDF` 产品保留页码、侧栏布局、目录读取和绘制调度等共享功能。原来依赖 PDFKit 的页面缓冲、选区适配和布局扩展仅参与独立对照测试。调用方可通过 `PDFPageLabels.read(pageCount:pageAt:)` 传入 Core Graphics 页面。系统阅读器专用的接口不在该产品中。

#### 验证

构建后执行 `bash Tests/check-pdf-host.sh path/to/Synomancer.app`。脚本递归扫描应用包内所有 Mach-O 文件的各个架构，包括主程序、调试动态库、内嵌框架、辅助进程、扩展和 XPC 服务，检查直接链接与未解析符号。可在应用路径之后传入对应应用目标的一个或多个 `Synomancer.SwiftFileList`。脚本会按 Xcode 的编译清单核对独立阅读器入口，并在发现 PDFKit 导入时退出失败。请使用与产物对应的构建目录，保留 Xcode 生成的 Swift 源文件。该检查不涵盖系统框架内部依赖、动态加载和运行时交互。

在 macOS 项目根目录执行 `bash Tests/run-pdf-core.sh`，用仅包含 PDF 和 GraphicsCore 两个包的客户端验证选区、搜索、批注和目录保存重开。执行 `bash Tests/run-pdf-independent.sh` 可继续验证渲染器和样书。脚本需要本地 `output/pdf/*.pdf`、Metal 和 qpdf。它将 `Tests/PDFAPIClient.swift` 分别与系统 PDFKit 和独立模块编译，比较相同调用的结果，并让双方读取、修改和删除对方写入的高亮批注。目录与链接使用独立模块写入，再由两个客户端分别检查层级、跳转坐标及网址。本机系统 PDFKit 在测试文件中未保存新建目录，未将系统写入目录列为通过项。独立客户端还会接受链接库与未解析符号检查。测试只覆盖实际执行的调用，不保证其他系统接口可直接替换。

`Tests/PDFLibraryMarksCheck.swift` 由独立测试脚本编译并检查链接。它使用三本测试书中写入的高亮、便签、墨迹、文本框、椭圆、箭头、折线和多边形，验证导入、编码、保存重开、审阅状态和冲突处理。另从每本样书提取前三页，重放编辑命令，保存后重开并核对重排后的目录与链接目标，再拆分文档。数据库事务及书库重开另由 `Tests/run-reader-library-tests.sh` 的 `--pdf-native-import`、`--pdf-annotation-snapshots` 和 `--pdf-save` 用例验证。

`Tests/PDFContentWriterCheck.swift` 在独立客户端里对三份重排后的副本执行正文插入、中文替换、图片插入、图文组合移动和图片删除。测试重开每个阶段的结果，检查坐标、文字和图片像素尺寸，并验证过期的文字替换和移动请求不会改写文件。测试使用各副本新增的空白页，不代表每种原始页面都支持改写。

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

阶段记录、验证结果和复测入口见[PDF 实施文档](IMPLEMENTATION.md)。
