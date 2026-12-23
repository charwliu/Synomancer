# SwiftEBook · 共享核心迁移设计

**当前目标**　下一主版本直接采用 [共享文本与定位接口](SHARED-API.md)。统一 TextRange、TextAffinity、TextMapping 和字形快照。保留 EPUB、Kindle 格式自身的原文坐标与已有用户数据。旧公开接口、重载、协议适配和别名均退出目标产品，所有调用方同步更新。新设计尚未冻结。

### 共享基础包接入计划（增量依赖，尚未实施）

以下按现有模块列新增依赖。详见[共用颜色、几何和平台转换](../SwiftGraphicsCore/DESIGN.md)。

| Target | 新增直接依赖 | 交接边界 |
| --- | --- | --- |
| SwiftEBook、PublicationCore | SwiftGraphicsCore | 使用共享位置、范围和亲和性，不持有设备 |
| EBookStyles | SwiftCSS、SwiftGraphicsCore | 以原始标记树提供元素视图，注入阅读偏好、样式来源和书内资源。通用解析与层叠交给 [SwiftCSS](../SwiftCSS/DESIGN.md) |
| EBookLayout | SwiftGraphicsCore、SwiftGraphicsCoreCT、SwiftCSS、SwiftSVG | 提供百分比基准、字体服务、书页及内嵌视口。保留分栏、表格冲突、分页和原文定位。保存 [SVGScene](../SwiftSVG/DESIGN.md) 及节点到出版物的映射 |
| EBookSystemRenderer | SVGSystemRenderer、SwiftGraphicsCore、SwiftGraphicsCoreCG、SwiftGraphicsCoreCT | 按片段次序同步绘制，共用平台转换，保持上下文所有权 |
| EBookMVGRenderer | SwiftSVG、SwiftGraphicsCore | 将相同场景交给 SwiftMVG 录制，禁止重新解析或重新塑形 |

PublicationCore 与格式解码器不导入绘制后端。EBookRenderer 保留原依赖和回退决策。现有 Core Text 及公开 CG 入口通过平台适配文件衔接，迁移中的 EBookLayout 若直接转换 CG 值也须声明 SwiftGraphicsCoreCG。场景不得反向持有会话、书包或排版器。

### 共享字体与文字接入

- **打开与匹配**　每次打开创建一个 SwiftGraphicsCoreCT 注册表，供正文、固定页和书内 SVG 共享。EBookStyles 将 CSS 字体规则与原始资源来源传给布局服务。宿主校验书包权限、解混淆及字节预算后按面注册，禁止全局注册。系统字体回退按实际 CTRun 分段。私有字体在不同书中即使同名也不得互换。
- **排版与提取**　EBookLayout 继续控制段落、分页、Ruby、双向顺序、[竖排与原文映射](docs/Typography.md)。从已排 CTLine 一次提取共享 GlyphRun，保留簇、行原点及命中数据，完整布局域内冻结字体。包内绘制片段组合 TextSnapshot 与 Paint。不同画刷沿原有绘制边界分段，不能拆散连字或重塑文本。CSS 文本装饰和书内高亮仍按原层次插入。
- **绘制**　直接向系统后端与 SwiftMVG 交付共享 TextSnapshot 和 Paint。后端切换复用布局，不保留旧接口实现。
- **失效与迁移**　切换字体、轴、语言、字号或实际回退面时，重新计算受影响的行和后续分页。单改前景色复用定位，描边改变时复核墨迹边界与命中。未改变原文的样式切换不改写 CFI、批注和续读数据。会话关闭后已发布快照保留字体租约，最后一帧完成再回收。先双路径对照字形、页界、命中、颜色和资源释放，再按页面类型启用。

### 第四至五阶段之间的共享包验收

依次对照颜色和几何、计算样式和来源、SVG 场景和命中、系统与 MVG 绘制。旧版本仅作外部对照。复用[样式](docs/CSS.md)和[书内 SVG](docs/SVG.md)专题中的选择器、媒体、可见性、链接、图案和滤镜基准。独立文档、内联树和书包图片分别验收。未覆盖的效果按新系统绘制契约处理。书内样式或字体变动须使相关布局与搜索索引失效，纯绘制倍率变化不得改动页界、CFI 或命中位置。

## 历史基线 · SwiftEBook V1

以下各节仅记录已有实现、测试与迁移前合同。旧声明、冻结指纹和源码兼容承诺仅适用于历史版本。新接口验收使用上方设计和共享核心，旧验证脚本不能证明新接口可用。

**状态**　V1 源码接口已重新冻结。冻结范围包含第 1 节的四个公开模块名，以及第 2 至 4 节的公开 Swift 声明、默认入口、数据格式和行为约定。SwiftEBook、EBookSystemRenderer、EBookMVGRenderer、EBookRenderer 分别提供基础、系统绘制、可选矢量绘制和统一协调接口。下层 Target 拆分、格式解码器、存储结构、调度算法和性能参数属于实现细节。第 5 节定义后续迁移验收。

**范围**　将 EPUB 2/3、Kindle KF8（含 AZW3 和混合 MOBI 的 KF8 部分）、传统 MOBI6 纳入同一个 Swift Package。各格式只负责解析、资源和原文映射，共用出版物会话、样式、排版、分页、交互几何和绘制。保留现有 Core Text 系统路径，随后以同一份布局对照 SwiftMVG。按格式与绘制后端分别验收和回退。

**交付状态**　[独立包](Package.swift) 已实现第 2 节从 EBookError 到 PublicationSource 的基础声明和 EPUB、Kindle 底层解析。第二阶段已迁入 Kindle 章节重建、共享标记、原文映射、CSS、章节组装与缓存。第三阶段已迁入 EBookLayout。第四阶段已拆分系统绘制和渲染协调，接入 Mac 与 iPad 阅读器。Reader 通过过渡接口完成打开分发、视图呈现和交互，其余冻结接口按第 5 节逐步实现。首版覆盖现有无保护内容，受保护书籍返回 protectedBook。KFX、PDF 和 DRM 处理不在范围内。

**SwiftMVG 结论**　[SwiftMVG V1](../SwiftMVG/DESIGN.md) 足以描述普通正文的已定位字形、图片、裁剪和分层重放。复杂 SVG 效果、实际字体资源对接、跨章交互和动态图层仍需适配或保留原路径。本轮通过独立细化协议补充双后端共享输入。当前 [SwiftMVG 产品](../SwiftMVG/README.md) 已提供 MVGRecorder、DisplayList 和整页 MVGRenderer。EBookMVGRenderer 接入仍需实际字体桥、共享片段载荷和后续提交能力。

## 1. 包与依赖方向

首版面向 Swift 6、macOS 14 和 iOS 17。模块名表示职责，以下每行只列直接依赖。依赖沿箭头方向，禁止反向导入。

```text
Synomancer → SwiftEBook, EBookSystemRenderer, EBookRenderer
EBookRenderer → SwiftEBook
Synomancer → EBookMVGRenderer, SwiftMVG                         [可选]
SwiftEBook → PublicationCore, EPUBCore, KindleKF8, KindleMOBI, EBookLayout
SwiftEBook → KindleCore, EBookStyles
EBookSystemRenderer → SwiftEBook, EBookLayout, PublicationCore
EBookMVGRenderer → SwiftEBook, EBookLayout, PublicationCore, SwiftMVG  [可选]
EBookLayout → EBookStyles, PublicationCore
EBookStyles → PublicationCore
EPUBCore → PublicationCore, BookCompression, EBookStyles
KindleKF8 → KindleCore, PublicationCore, BookCompression, EBookStyles
KindleMOBI → KindleCore, PublicationCore, EBookStyles
KindleCore → PublicationCore
```

| Target | 负责 | 边界 |
| --- | --- | --- |
| PublicationCore | 出版物身份、元数据、书脊、导航、资源键、规范化标记树、原文映射与源适配协议 | 仅系统基础类型，无格式解析器、视图或设备 |
| EPUBCore | OCF/ZIP、OPF、导航与 NCX、字体解混淆、XHTML、CFI 解析 | 保留节点路径、锚点与字符边界，使用 zlib 和 CryptoKit |
| KindleCore | PalmDB 记录表、MOBI/EXTH 头、版本选择、未压缩、PalmDOC 和 HUFF/CDIC 解码、索引及有界资源读取 | 选定头与资源基址共享给两个 Kindle 适配器。禁止依赖 EPUBCore |
| KindleKF8 | 骨架、片段、流、嵌入资源、目录和固定页重建 | 生成带原始字节映射的标记树，解析 kindle:pos、embed 和 flow 引用 |
| KindleMOBI | 传统标记、分页符、filepos、图片记录和目录 | 转换旧式标签与展示属性，保留原文位置及固定页信息 |
| EBookStyles | 样式表、层叠、继承、字体声明和样式化章节 | 所有资源经过源适配器。视口相关计算延迟至布局 |
| EBookLayout | Core Text、Core Graphics、ImageIO，分栏、Ruby、表格、Flex/Grid、公式、固定版式和跨章续排 | 输出不可变页面、几何、阅读顺序与包内绘制片段，仅按能力和版式分支 |
| EBookSystemRenderer | 将片段按原顺序绘入 CGContext | 同步使用宿主上下文，禁止跨并发域持有 |
| EBookMVGRenderer | 将同一批片段和资源快照录为 MVGPage | 不重新断行，不持有窗口、阅读历史或设备队列 |
| SwiftEBook | 识别文件、选择适配器、管理章节任务、缓存与会话 | 组合入口，宿主无需按格式选择布局或渲染器 |
| EBookRenderer | 注入后端、按显示单元回退、协调输出缓存 | 仅依赖 SwiftEBook，不要求 Metal，两个后端均可独立使用 |

SwiftPM 提供组合产品 SwiftEBook、两个绘制产品和统一入口，格式产品暂不单独公开。组合产品通过显式类型别名或包装公开下层类型。只定义一份页面模型，包内用 package 可见性共享绘制片段。基础产品无需链接 Metal。第五阶段加入 EBookMVGRenderer 后，SwiftPM 仍需解析清单中的 SwiftMVG 路径。若要完全独立分发桥接包，应先定义可跨包访问的片段协议。

**宿主所有权**　[EBookSession](../../Applications/Synomancer/Reader/EBookSession.swift) 持有书库身份、文件授权、同步、Handoff、AI、朗读、搜索索引、标记持久化和阅读历史。[EBookPageView](../../Applications/Synomancer/Reader/EBookPageView.swift) 与阅读窗口处理手势、视口变换、单双页选择、卷页、页眉及书签按钮。包输出正文、链接、书签叶位置、无障碍语义和选择几何。宿主决定呈现、保存和交互，不能把 SwiftUI、SwiftData、ReaderBook 或应用主题传入包内。

### 专题规范

下表细化包的行为约束。公开 Swift 声明、存储兼容和依赖方向以本文为准。专题中的设备记录来自原 Synomancer 阅读器，表示需要复现的行为。书库与文件授权、窗口交互、历史提交、索引存储和同步仍由宿主负责。专题中涉及这些行为的用例作为集成验收条件。

| 专题 | 内容 |
| --- | --- |
| [出版物与原文映射](docs/PublicationCore.md) | 统一输入、资源隔离与逻辑文本边界 |
| [EPUB 容器与导航](docs/EPUB.md) | 独立补齐导航列表，验证书脊资源和替代链 |
| [Kindle 与 MOBI 原件](docs/Kindle.md) | 选择正文分支、字节映射和固定版式 |
| [样式与层叠](docs/CSS.md) | 选择器、媒体条件、继承和固定页可见性 |
| [分页与连续阅读](docs/Layout.md) | 按阅读方向续排、跨章拼接、表格和浮图 |
| [文字与注音](docs/Typography.md) | 竖排、基字与读音映射、跨章选区 |
| [数学公式与嵌入对象](docs/MathML.md) | 行内度量、整块分页与完整对象浏览 |
| [固定版式](docs/FixedLayout.md) | 表格网格、定位盒、层叠和图形锚点 |
| [书内 SVG](docs/SVG.md) | 图形与文字解析、合成效果和命中几何 |
| [原文定位与区域导览](docs/Navigation.md) | 定位单位、引文恢复、面板路线和配对目标 |
| [页面绘制与命中](docs/Rendering.md) | 快照、裁切、图层顺序和后端验收 |
| [迁移与回归验收](docs/Validation.md) | 基准样本、异常输入、平台差异与切换条件 |

### 第二阶段实现边界

- KindleCore 提供[标记扫描](Sources/KindleCore/MarkupScanner.swift)。KindleKF8 和 KindleMOBI 负责各自的章节重建及原文字节映射。[EPUB 章节入口](Sources/EPUBCore/EPUBChapter.swift) 从归档按需读取资源。三条路径共用 EBookStyles 的[章节模型](Sources/EBookStyles/ChapterModel.swift)、CSS 层叠、文本映射和章节构建器。
- [ChapterResources 和 ChapterStyleSupport](Sources/EBookStyles/ChapterResources.swift) 隔离资源读取和绘制能力判断。第三阶段将属性与 SVG 支持判断移到 EBookLayout，Reader 只提供本地化公式替代文字。包内不持有宿主视图。过渡 SPI 使用 ParsedChapter 和 TextAffinity，保留既有定位语义，冻结的 V1 接口不变。
- 每次打开分别持有章节和样式缓存。章节加载器合并同章读取，按等待者取消，最后一位取消才中断任务。关闭时唤醒全部等待者，迟到结果按任务身份丢弃。重新打开相同路径也创建新实例，路径不能充当修订身份。

### 第三阶段实现边界

- [排版引擎](Sources/EBookLayout/EBookLayout.swift) 只依赖 PublicationCore、EBookStyles 和系统框架。Core Text 排版、竖排注音、图文续排、表格、公式、Flex/Grid、固定页、SVG 以及选择和命中几何共用同一份页面结果。排版模块保留依赖私有排版数据的片段操作，整页绘制顺序由系统后端决定。
- [LayoutPublication](Sources/EBookLayout/LayoutPublication.swift) 提供章节和资源。ChapterFlowPublication 额外提供每次打开独立的章节起始栏和插图缓存。EPUB 启用跨章续排，重新打开时以指定章节为左页边界。MOBI6 适配器额外识别没有定位样式的整页图片。两种 Kindle 适配器共用宿主错误转换与资源转发。格式模块无需导入布局模块。
- [LayoutValues](Sources/EBookLayout/LayoutValues.swift) 定义外观、原文装饰、归一化页内坐标、选择端点和阅读进度。Reader 保留 Codable 字段、枚举原始值和已有数据的读写方式。书库身份、用户设置存储、手势、同步、标注和朗读仍属于宿主。
- 应用通过 SwiftEBook 产品接入内部排版 Target。宿主在迁移期间直接导入 EBookLayout，兼容接口不属于第 2 至 4 节的冻结声明。独立测试通过 [布局用例](Tests/SwiftEBookTests/LayoutTests.swift) 验证能力接口，[验收规范](docs/Validation.md) 记录两端的对照范围。

### 第四阶段实现边界

- SwiftEBook 提供[视口、交互图、请求与快照协议](Sources/SwiftEBook/RenderRequest.swift)。宿主通过[同步页面输入](Sources/SwiftEBook/NativeDrawing.swift)借用原生布局，Core Text 行和视图上下文均留在当前执行域。
- EBookSystemRenderer 负责[页面合成](Sources/EBookSystemRenderer/SystemDrawing.swift)和[系统快照重放](Sources/EBookSystemRenderer/SystemPageRenderer.swift)。EBookRenderer 只依赖 SwiftEBook，通过注入的后端完成[同步显示单元绘制](Sources/EBookRenderer/DisplayRenderer.swift)或[异步结果协调](Sources/EBookRenderer/RenderCoordinator.swift)。
- 阅读器的普通页、表格和卷页使用同步入口。视图仍掌握屏幕比例、手势、动画时机和阅读状态。异步入口支持按类型回退，当前未启用 MVG，尚未把原生布局转换为跨后端可重放的资源快照。详见[页面绘制](docs/Rendering.md)及[验收范围](docs/Validation.md)。

### 后续共享依赖的拆法

- [现有格式分发](../../Applications/Synomancer/Reader/EPUBPackage.swift) 中的 openReflow、openKindle 移入 SwiftEBook。宿主只处理授权、书库记录与错误展示。将 ReaderReflowPublication 的书脊、资源与导航类型从 EPUBPackage 解嵌到 PublicationCore。KF8 和 MOBI6 直接实现统一的源协议。
- [EPUBArchive](Sources/EPUBCore/EPUBArchive.swift) 负责 OCF 目录、按需读取和校验。[BookCompression](Sources/BookCompression/BookDeflate.swift) 仅依赖 Foundation 与 zlib，供 OCF、KF8 和 PDF 文本层共用。宿主暂时通过 [Reader 适配层](../../Applications/Synomancer/Reader/EPUBArchive.swift) 保持原有调用，PDF 无需依赖电子书排版。
- [章节加载器](Sources/EBookStyles/ChapterLoader.swift) 已在包内实现去重，后续由文档会话统一持有。应用的主线程只处理状态发布。编译脚本按文件名直接收录 Reader 源文件，迁移时同步更新 [书库测试](../../Tests/run-reader-library-tests.sh) 和 [性能测试](../../Tests/run-reader-native-performance.py)，避免同一类型既链接包又编译源码。

### 三种格式如何接入同一出版物

1. **识别与选版**　依内容识别 OCF 或 BOOKMOBI，扩展名仅作提示。沿用 [KindleFile](Sources/KindleCore/KindleFile.swift) 的记录边界与头校验。独立版本 8 选 KF8。旧头声明次头时校验记录序号、版本和正文范围，选 KF8 正文并保留主头的资源起点。无次头的受支持旧版选 MOBI6。显式损坏的次头报错，不能静默换版。同一混合文件只暴露一套书脊。
2. **统一输入**　PublicationCore 定义包内原始输入协议。适配器返回只读描述、按序书脊、导航和按需章节。章节输入包含规范化节点、语言、样式引用、固有视口、版式、跨页约束和双向源映射。非线性条目可直接导航，顺读时按书脊规则跳过。MOBI6 缺少原生书脊时，按原分页边界生成可重复的条目标识。固定页与重排页允许混排。
3. **资源边界**　源协议提供相对引用解析、受限字节读取、字体读取、链接解析及源位置双向转换。资源键含内容修订、所选版本、来源条目与规范资源 ID。EPUB 使用包内路径，KF8 使用流或资源记录，MOBI6 使用图片记录。布局器只看资源类型、尺寸和不透明键。导航与正文链接都转换为同一目标模型，外部 URL 单独交回宿主。
4. **统一输出**　源适配器 → 样式化章节 → 排版快照 → 系统或 MVG 绘制。标记树节点与章节逻辑 UTF-16 之间建立投影，合成分隔符、插图和空白折叠保留亲和性。格式层负责恢复原文位置。布局与绘制均不解析文件偏移、Kindle 引用或 CFI。

## 2. 公开调用契约

### 2.1 Core · 统一出版物与定位

第 2、3 节的声明合并为 SwiftEBook 的公开表面。阅读器只需导入 SwiftEBook 即可访问出版物和布局。Core 只读协议不依赖 SwiftUI、Metal 或布局类型。

```swift
// Module: SwiftEBook
import Foundation
import CoreGraphics

public enum EBookError: Error, Sendable {
    case unsupportedFormat, invalidArchive, invalidPackage, damagedKindleBook
    case protectedBook, resourceLimit
    case missingResource, invalidIndex, invalidConfiguration, invalidLocator
    case staleRevision, closed, unsupportedFeature, unsupportedVersion
    case anchorNotFound, ambiguousAnchor
}

public enum EBookContainerKind: String, Codable, Sendable {
    case ocf, kindle, hybridKindle
}

public enum EBookRendition: String, Codable, Sendable {
    case epub, kf8, mobi6
}

public enum EBookLayoutMode: Sendable { case reflowable, fixed }
public enum EBookDirection: Sendable { case leftToRight, rightToLeft, automatic }

public struct EBookSpineItem: Sendable {
    public let id: String
    public let linear: Bool
    public let layout: EBookLayoutMode
    public let intrinsicSize: CGSize?
    public init(id: String, linear: Bool, layout: EBookLayoutMode,
                intrinsicSize: CGSize? = nil) {
        self.id = id
        self.linear = linear
        self.layout = layout
        self.intrinsicSize = intrinsicSize
    }
}

public enum EBookSourcePoint: Codable, Hashable, Sendable {
    case epub(cfi: String?, fragment: String?)
    case kf8(originalByte: Int, fragmentID: Int?, byteInPart: Int)
    case mobi6(filepos: Int)
}

public enum EBookAffinity: Sendable { case upstream, downstream }

public enum EBookLocation: Sendable {
    case text(spine: Int, utf16: Int, affinity: EBookAffinity)
    case fixed(spine: Int, normalized: CGPoint)
}

public struct EBookSpan: Sendable {
    public let spine: Int
    public let utf16: Range<Int>
    public init(spine: Int, utf16: Range<Int>) {
        self.spine = spine
        self.utf16 = utf16
    }
}

public struct EBookLocator: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let revision: String
    public let rendition: EBookRendition
    public let spineID: String
    public let spine: Int
    public let source: EBookSourcePoint?
    public let utf16: Int?
    public let downstream: Bool?
    public let normalized: CGPoint?

    public init(revision: String, rendition: EBookRendition, spineID: String,
                location: EBookLocation, source: EBookSourcePoint? = nil) throws {
        guard !revision.isEmpty, !spineID.isEmpty else { throw EBookError.invalidLocator }
        switch source {
        case nil: break
        case let .epub(cfi, fragment):
            guard rendition == .epub, cfi?.isEmpty == false || fragment?.isEmpty == false
            else { throw EBookError.invalidLocator }
        case let .kf8(byte, fragment, offset):
            guard rendition == .kf8, byte >= 0, (fragment ?? 0) >= 0, offset >= 0
            else { throw EBookError.invalidLocator }
        case let .mobi6(filepos):
            guard rendition == .mobi6, filepos >= 0 else { throw EBookError.invalidLocator }
        }
        self.schemaVersion = 1
        self.revision = revision
        self.rendition = rendition
        self.spineID = spineID
        self.source = source
        switch location {
        case let .text(index, offset, affinity):
            guard index >= 0, offset >= 0 else { throw EBookError.invalidLocator }
            spine = index
            utf16 = offset
            downstream = affinity == .downstream
            normalized = nil
        case let .fixed(index, point):
            guard index >= 0, (0...1).contains(point.x), (0...1).contains(point.y)
            else { throw EBookError.invalidLocator }
            spine = index
            utf16 = nil
            downstream = nil
            normalized = point
        }
    }
    private enum CodingKeys: String, CodingKey {
        case schemaVersion, revision, rendition, spineID, spine, source
        case utf16, downstream, normalized
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(Int.self, forKey: .schemaVersion) == 1 else {
            throw EBookError.unsupportedVersion
        }
        let index = try c.decode(Int.self, forKey: .spine)
        let location: EBookLocation
        if let point = try c.decodeIfPresent(CGPoint.self, forKey: .normalized) {
            guard !c.contains(.utf16), !c.contains(.downstream) else {
                throw EBookError.invalidLocator
            }
            location = .fixed(spine: index, normalized: point)
        } else {
            guard !c.contains(.normalized) else { throw EBookError.invalidLocator }
            let offset = try c.decode(Int.self, forKey: .utf16)
            let downstream = try c.decode(Bool.self, forKey: .downstream)
            location = .text(spine: index, utf16: offset,
                             affinity: downstream ? .downstream : .upstream)
        }
        try self.init(revision: c.decode(String.self, forKey: .revision),
                      rendition: c.decode(EBookRendition.self, forKey: .rendition),
                      spineID: c.decode(String.self, forKey: .spineID),
                      location: location,
                      source: c.decodeIfPresent(EBookSourcePoint.self, forKey: .source))
    }
}

public struct EBookRange: Codable, Hashable, Sendable {
    public let start: EBookLocator
    public let end: EBookLocator
    public init(start: EBookLocator, end: EBookLocator) throws {
        guard start.revision == end.revision, start.rendition == end.rendition,
              let a = start.utf16, let b = end.utf16,
              (start.spine < end.spine && start.spineID != end.spineID) ||
              (start.spine == end.spine && start.spineID == end.spineID && a <= b)
        else { throw EBookError.invalidLocator }
        self.start = start
        self.end = end
    }
    private enum CodingKeys: String, CodingKey { case start, end }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(start: c.decode(EBookLocator.self, forKey: .start),
                      end: c.decode(EBookLocator.self, forKey: .end))
    }
}

public struct EBookQuote: Codable, Hashable, Sendable {
    public let exact: String
    public let prefix: String
    public let suffix: String
    public init(exact: String, prefix: String = "", suffix: String = "") {
        self.exact = exact
        self.prefix = prefix
        self.suffix = suffix
    }
}

public enum EBookTarget: Sendable {
    case internalLocation(EBookLocator)
    case externalURL(URL)
}

public struct EBookNavigationEntry: Sendable {
    public let title: String
    public let target: EBookTarget?
    public let children: [EBookNavigationEntry]
    public init(title: String, target: EBookTarget?, children: [EBookNavigationEntry] = []) {
        self.title = title
        self.target = target
        self.children = children
    }
}

public enum PublicationNavigation: Sendable { case contents, landmarks, pageList }
public enum PublicationCapability: Hashable, Sendable {
    case fixedSpreads, reflow, sourceMapping, embeddedFonts, footnotes, endnotes
}
public enum ResourceKind: Sendable { case image, font, stylesheet, markup, other }

public struct PublicationResourceID: Hashable, Sendable {
    public let scope: UUID
    public let key: String
    public init(scope: UUID, key: String) { self.scope = scope; self.key = key }
}

public struct PublicationResource: Sendable {
    public let id: PublicationResourceID
    public let kind: ResourceKind
    public let mediaType: String
    public init(id: PublicationResourceID, kind: ResourceKind, mediaType: String) {
        self.id = id
        self.kind = kind
        self.mediaType = mediaType
    }
}

public struct PublicationMetadata: Sendable {
    public var title: String?
    public var authors: [String] = []
    public var publisher: String?
    public var isbn: String?
    public var publicationDate: String?
    public var language: String?
    public var cover: PublicationResource?
    public init() {}
}

public protocol PublicationSource: Sendable {
    var scope: UUID { get }
    var revision: String { get }
    var container: EBookContainerKind { get }
    var rendition: EBookRendition { get }
    var metadata: PublicationMetadata { get }
    var capabilities: Set<PublicationCapability> { get }
    var direction: EBookDirection { get }
    var spine: [EBookSpineItem] { get }
    func navigation(_ kind: PublicationNavigation) async throws -> [EBookNavigationEntry]
    func target(for href: String, from spine: Int) async throws -> EBookTarget
    func resource(for href: String, relativeTo base: PublicationResourceID)
        async throws -> PublicationResource
    func content(at spine: Int) async throws -> PublicationResource
    func data(for id: PublicationResourceID, limit: Int) async throws -> Data
    func locator(for location: EBookLocation) async throws -> EBookLocator
    func resolve(_ locator: EBookLocator) async throws -> EBookLocation
    func close() async
}

public protocol EBookPublication: PublicationSource {
    func chapter(at index: Int) async throws -> any EBookChapter
    func text(in range: EBookRange) async throws -> String
    func reanchor(_ range: EBookRange, using quote: EBookQuote) async throws -> EBookRange
    func search(_ text: String, in spine: Int) async throws -> [EBookRange]
    func pagination(_ configuration: EBookLayoutConfiguration) async throws
        -> any EBookPaginationSession
    var cache: any EBookCache { get }
}

public protocol EBookOpening {
    static func open(_ file: URL) async throws -> any EBookPublication
}
```

**产品边界**　正式入口为 `SwiftEBook.EBookDocument.open(_:) async throws -> any EBookPublication`，由无实例的公开枚举遵循 EBookOpening。上面的协议用于客户端注入和验证。SwiftEBook 显式导出本节类型。PublicationSource 表示已打开的只读视图，EBookPublication 补足章节和排版能力。三种格式在包内实现原始输入协议，主机不负责构造规范化标记树。首版只保证文件入口和只读消费协议，第三方解码器注册、裸容器入口和自定义片段生产不在 V1 内。应用可提供自己的 EBookOpening 与成套绘制器。

**原始输入边界**　格式层交付稳定目录、受限资源和章节节点，不能依赖 EBookLayout。原始字节与节点的映射属于格式层，节点与逻辑文本的映射由章节构建器补齐。会话组合二者实现 locator 与 resolve。content(at:) 返回条目的正文资源，合成章节可使用虚拟资源。样式表内的相对路径必须以该表的资源 ID 为基准。scope 在每次打开时唯一，资源键不能为空，不跨打开复用。data 的正数 limit 与格式硬上限取小值，超限不返回截断字节。解混淆与格式解压均在格式层完成。

**读取语义**　书目日期保留源精度，ISBN 按字符串存储。缺失的可选元数据为 nil，缺少某类导航返回空数组。目录的印刷页标签与动态页码分离。空目标表示分组。保留所有非线性条目供脚注、尾注和直达链接访问。search 只在指定章节的逻辑字符串执行非空、区分大小写的字面匹配，按源顺序返回不重叠范围。整书索引、分词与排序由宿主负责。text 按书脊顺序拼接半开范围，不额外插入字符，长度为零返回空串。跨章范围逐项验证全部书脊身份，选择产生的非连续片段可分别取文。

**V1 存储**　使用 UTF-8 JSON。Locator 的键名以 CodingKeys 为准，枚举使用声明中的原始值。source 是单键对象，键为 epub、kf8 或 mobi6，值为具名参数对象。固定坐标编码为 [x,y]，可选空字段省略。未知版本返回 unsupportedVersion。缺键或类型错误抛 DecodingError。文本和固定位置字段互斥。CFI 和片段至少一个非空，解码及构造共享结构校验，文档再验证语法、节点、字素、资源与边界。EBookRange 两端均为文本位置，必须同版、同修订、顺序有效。空范围表示插入点，固定区域使用独立定位点。不同书籍可能有相同修订，宿主必须额外绑定书籍身份。

**定位恢复**　严格 resolve 不做模糊匹配。旧记录通过宿主适配器保留 selector、CFI、KF8 部件、引文、旧进度与修订。无修订时不得用当前版本补写旧偏移。reanchor 只在宿主确认同一本书后按非空 exact 和相邻 prefix、suffix 唯一匹配，未命中或多解分别抛 anchorNotFound、ambiguousAnchor。结果用当前修订重新签发。截断旧引文不能直接当完整引文。失败保留原始数据，禁止静默回到首页或改写 Handoff。

### 2.2 Layout · 分页、交互和无障碍

```swift
// Module: SwiftEBook
public struct EBookLayoutConfiguration: Codable, Hashable, Sendable {
    public enum Flow: String, Codable, Sendable { case paginated, continuous }
    public enum Writing: String, Codable, Sendable { case publication, horizontal, verticalRL, verticalLR }
    public enum Columns: String, Codable, Sendable { case automatic, single, double }
    public enum Font: Codable, Hashable, Sendable { case publication, serif, sansSerif, named(String) }
    public var size: CGSize
    public var flow: Flow = .paginated
    public var writing: Writing = .publication
    public var columns: Columns = .automatic
    public var font: Font = .publication
    public var fallbackFamilies: [String] = []
    public var textScale: Double = 1
    public var lineSpacing: Double?
    public var letterSpacing: Double?
    public var margin: Double?
    public var usesPublisherStyles = true
    public var start: EBookLocator?
    public var leftPageSection: Int?
    public init(size: CGSize) { self.size = size }
}

public struct EBookViewport: Codable, Hashable, Sendable {
    public enum Fit: String, Codable, Sendable { case page, width, actualSize }
    public var crop: CGRect
    public var fit: Fit = .page
    public var zoom: Double = 1
    public var pixelsPerPoint: Double = 1
    public var focusedRegion: CGRect?
    public init(crop: CGRect) { self.crop = crop }
}

public struct EBookAppearance: Codable, Hashable, Sendable {
    public enum Theme: String, Codable, Sendable { case light, paper, dark }
    public var theme: Theme = .light
    public var foregroundRGBA: UInt32?
    public var backgroundRGBA: UInt32?
    public var usesPublisherColors = true
    public init() {}
}

public typealias EBookPageID = UUID
public enum EBookSelectionUnit: Sendable { case character, word, sentence, paragraph }
public enum EBookHitResult: Sendable {
    case text(EBookLocation)
    case link(EBookTarget), footnote(EBookTarget), endnote(EBookTarget)
    case image(PublicationResourceID), formula(UUID), table(UUID), ruby(EBookSpan)
    case annotation(UUID)
}

public struct EBookCaret: Sendable {
    public let location: EBookLocation
    public let rect: CGRect
    public init(location: EBookLocation, rect: CGRect) {
        self.location = location
        self.rect = rect
    }
}

public enum EBookAccessibilityRole: Sendable {
    case heading, text, link, image, table, formula, note
}

public protocol EBookAccessibilityElement: Sendable {
    var role: EBookAccessibilityRole { get }
    var label: String { get }
    var frames: [CGRect] { get }
    var target: EBookTarget? { get }
}

public protocol EBookTextCluster: Sendable {
    var span: EBookSpan { get }
    var rects: [CGRect] { get }
    var carets: [EBookCaret] { get }
}

public protocol EBookBookmarkLeaf: Sendable {
    var bounds: CGRect { get }
    var anchor: EBookLocator { get }
}

public protocol EBookInteractionMap: Sendable {
    var clusters: [any EBookTextCluster] { get }
    var accessibility: [any EBookAccessibilityElement] { get }
    var leaves: [any EBookBookmarkLeaf] { get }
    func hits(at point: CGPoint) -> [EBookHitResult]
    func caret(at point: CGPoint) -> EBookCaret?
    func selectionRects(for span: EBookSpan) -> [CGRect]
}

public protocol EBookPage: Sendable {
    var id: EBookPageID { get }
    var sessionID: UUID { get }
    var contentRevision: String { get }
    var layoutID: UUID { get }
    var bounds: CGRect { get }
    var spans: [EBookSpan] { get }
    var interaction: any EBookInteractionMap { get }
}

public protocol EBookPagination: EBookSnapshotPreparing {
    var id: UUID { get }
    var pageCount: Int { get }
    func page(at index: Int) throws -> any EBookPage
    func pageIndex(containing location: EBookLocation) -> Int?
}

public protocol EBookChapter: Sendable {
    var spineIndex: Int { get }
    var logicalText: String { get }
    func paginate(_ configuration: EBookLayoutConfiguration) async throws -> any EBookPagination
}

public enum EBookPaginationProgress: Sendable {
    case partial(knownPages: Int, indexedSections: Int)
    case complete(totalPages: Int)
}

public protocol EBookSelection: Sendable {
    var ranges: [EBookRange] { get }
    var text: String { get }
    func spans(on page: EBookPageID) async throws -> [EBookSpan]
}

public protocol EBookPaginationSession: EBookSnapshotPreparing {
    var id: UUID { get }
    var layoutID: UUID { get async }
    func page(containing location: EBookLocation) async throws -> any EBookPage
    func nextPage(after page: EBookPageID) async throws -> (any EBookPage)?
    func previousPage(before page: EBookPageID) async throws -> (any EBookPage)?
    func select(at location: EBookLocation, unit: EBookSelectionUnit) async throws -> any EBookSelection
    func select(_ range: EBookRange) async throws -> any EBookSelection
    func progress() async throws -> EBookPaginationProgress
    func indexRemaining() async throws
    func reflow(_ configuration: EBookLayoutConfiguration, preserving anchor: EBookLocator)
        async throws -> any EBookPage
    func close() async
}
```

**配置映射**　[外观配置](Sources/EBookLayout/LayoutValues.swift) 的百分比除以 100 得到 textScale。间距与边距按逻辑点指定，nil 表示沿用书籍或宿主默认度量，字距可为负但必须能形成有效推进。字号缩放、尺寸、像素密度与倍率必须有限且为正。行距与边距非负且需保留可排区域。固定页面按固有尺寸布局，缩放、裁切和区域聚焦只调整显示。关闭原书样式仍保留结构与可访问性。主题改变度量时显式变更布局配置。配置 Codable 仅用于同版偏好，缓存按字段规范化比较，禁止持久化 Swift hashValue。

**页面身份**　size 是扣除宿主界面后的完整阅读区域。每个 EBookPage 是一次显示单元，可包含两张书叶。单栏一叶，双栏至多两叶，每叶独立保留锚点和几何。automatic 由布局按可用宽度、书写方向和跨页规则确定，同一输入必须可重复。书写方向决定顺读顺序，previous 与 next 始终按阅读顺序。连续模式使用有序、可拼接的显示单元，宿主按 bounds 布置，平移不重排。空白叶不生成虚构书签。

**局部与全书**　单章 paginate 仅在本章内计算，不消费相邻章节前缀，页数只属于返回值。全书分页由每窗口独立的 session 负责，不能将单章页数相加。start 建立初始排版边界，leftPageSection 禁止对应章节接入前一章末页。二者冲突抛 invalidConfiguration。进度按已确认的唯一非空显示单元计数，只有完成顺序索引才发布总数。indexRemaining 可取消，取消保留已确认边界。非线性条目可直接访问，顺读略过，边界返回 nil。空章节不阻塞遍历。

**续排不变量**　同一布局内对相同位置的直接跳转、前进再后退及并发查询必须返回相同页面 ID。A 末页若含 B[0,k)，这段归 A 的显示单元，B 的下一单元从 k 开始。k 处由亲和性消歧，零长度附件按节点与版式位置处理。共享索引记录续排边界与所属叶。缺失边界时从最近已知断点按需补算，禁止猜测归属。可使用显式起章策略避免首次打开等待全书。跨页范围按原文顺序拆分，不能重复选择已消费前缀。

**重排与交互**　reflow 先解析锚点再提交新 layoutID，失败或取消保留旧布局。并发重排仅最后仍有效的请求可发布。图片度量改变遵循同一换代规则。旧页面仍可独立读图，跨会话与过期 ID 查询抛 staleRevision。交互几何采用页面左上原点、向右向下的逻辑点。hits 按前景到背景排列，路径变换与裁剪参与命中。caret 按亲和性选择合法字素边界。逻辑簇可对应多段视觉几何，选择按字素、词、句或段落扩展。跨章选择保留多个片段，重排后用 ranges 重建。无障碍数组保持文档阅读顺序。固定页无文本时以书叶坐标定位，文字选择抛 unsupportedFeature。

**定位语义**　文本使用章节逻辑字符串的 UTF-16 半开区间。保留 [CFI](Sources/EBookStyles/EPUBCFI.swift) 所需的原始节点、空白折叠、断字符、附件和排版偏移映射。插入点按亲和性落在有效字素边界。一个页面可有零到多个不同章节的 span，同一章节允许不连续片段。固定页归一化坐标相对固有页面，左上为原点，取值 0 到 1。视觉缩放不改锚点。链接、图片、注音和脚注另外提供有序命中目标，不能仅凭矩形恢复语义。

### 2.3 显示单元和视口

新增细化协议，已有 EBookPage 和 EBookBookmarkLeaf 的实现无需增加成员。默认布局输出符合 EBookDisplayUnit。readingLeaves 只含实际书叶，按原文阅读顺序排列，RTL 时首叶可在右侧。其 bounds 已含列偏移，位于页面坐标中。interaction.leaves 与之逐项同序同锚点，页面 spans 是逐叶 spans 的顺序拼接。无文字的固定叶可有空 spans。旧页面缺少逐叶范围时使用整页接口，禁止按页宽猜测书脊归属。

```swift
// Module: SwiftEBook
public protocol EBookLeaf: EBookBookmarkLeaf {
    var spans: [EBookSpan] { get }
}

public protocol EBookDisplayUnit: EBookPage {
    var readingLeaves: [any EBookLeaf] { get }
}

public extension EBookRenderRequest {
    var viewportSize: CGSize { options.targetSize ?? page.bounds.size }

    func viewportTransform() throws -> CGAffineTransform {
        let v = options.viewport
        let size = viewportSize
        func valid(_ rect: CGRect) -> Bool {
            rect.size.width > 0 && rect.size.height > 0 && !rect.isInfinite &&
            [rect.minX, rect.maxX, rect.minY, rect.maxY].allSatisfy { $0.isFinite }
        }
        func validPixels(_ length: CGFloat) -> Bool {
            let pixels = (length * v.pixelsPerPoint).rounded(.up)
            return pixels > 0 && Int(exactly: pixels) != nil
        }
        guard valid(page.bounds), valid(v.crop), valid(CGRect(origin: .zero, size: size)),
              validPixels(size.width), validPixels(size.height),
              v.focusedRegion.map(valid) ?? true else { throw EBookError.invalidConfiguration }
        let clip = page.bounds.intersection(v.crop)
        let source = clip.intersection(v.focusedRegion ?? clip)
        guard valid(source) else { throw EBookError.invalidConfiguration }
        let fit: CGFloat
        switch v.fit {
        case .page: fit = min(size.width / source.width, size.height / source.height)
        case .width: fit = size.width / source.width
        case .actualSize: fit = 1
        }
        let scale = fit * CGFloat(v.zoom)
        let x = size.width / 2 - source.midX * scale
        let y = v.fit == .width ? -source.minY * scale : size.height / 2 - source.midY * scale
        let pixels = scale * CGFloat(v.pixelsPerPoint)
        guard scale > 0, pixels > 0,
              [scale, scale * scale, 1 / (scale * scale), pixels, x, y, x / scale, y / scale,
               x * v.pixelsPerPoint, y * v.pixelsPerPoint].allSatisfy({ $0.isFinite })
        else { throw EBookError.invalidConfiguration }
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: x, ty: y)
    }
}
```

出版物原始坐标经格式层和布局层一次性转换为左上原点、向右向下的页面逻辑点。prepare 必须调用 viewportTransform() 并将结果写入 pageToViewport。targetSize 是目标视口逻辑点尺寸，省略时等于页面尺寸。页面与 crop 的交集为硬裁切，focusedRegion 只选取交集内的拟合基准。适页取两轴较小比例，适宽顶部对齐，原尺寸为 1，随后乘 zoom。水平方向居中，除适宽外垂直居中。空交集、非有限值、不可逆变换和像素溢出抛 invalidConfiguration。固定页缩放无需重排。

系统上下文的初始变换已包含设备像素比例。MVG 使用 pageToPixels = Scale(pixelsPerPoint) × pageToViewport，平移项也乘一次。canvas 为视口尺寸乘像素比例后向上取整，转换为 Int 前校验范围。脏区先扩展效果边界再变换，最小端向下、最大端向上取整，与 canvas 相交。命中时减去宿主窗口偏移，逆变换一次并检查裁切，禁止再次减去列偏移或重复乘屏幕比例。

### 2.4 导览、嵌入对象与可见原文

以下细化协议按能力转换，不增加既有协议的必选成员。默认实现支持对应内容时必须提供能力，缺失时宿主可继续使用原阅读路径，不得把缺失误判为空目录或空正文。导览和文本投影由出版物提供，定位与对象查询由窗口分页会话提供。

```swift
// Module: SwiftEBook
public struct EBookRegionAddress: Hashable, Sendable, Codable {
    public enum Mode: String, Codable, Sendable { case panel, detail }
    public let revision: String
    public let document: String
    public let path: [Int]
    public let mode: Mode

    public init(revision: String, document: String, path: [Int], mode: Mode) throws {
        guard !revision.isEmpty, !document.isEmpty, path.count >= 2,
              path.allSatisfy({ $0 >= 0 }) else { throw EBookError.invalidLocator }
        self.revision = revision
        self.document = document
        self.path = path
        self.mode = mode
    }

    private enum CodingKeys: String, CodingKey { case revision, document, path, mode }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(revision: c.decode(String.self, forKey: .revision),
                      document: c.decode(String.self, forKey: .document),
                      path: c.decode([Int].self, forKey: .path),
                      mode: c.decode(Mode.self, forKey: .mode))
    }
}

public struct EBookRegionTarget: Sendable {
    public let anchor: EBookLocator
    public let normalizedBounds: CGRect
    public init(anchor: EBookLocator, normalizedBounds rect: CGRect) throws {
        guard anchor.normalized != nil,
              rect.size.width > 0, rect.size.height > 0,
              rect.minX >= 0, rect.minY >= 0, rect.maxX <= 1, rect.maxY <= 1
        else { throw EBookError.invalidLocator }
        self.anchor = anchor
        self.normalizedBounds = rect
    }
}

public struct EBookRegionDestination: Sendable {
    public let primary: EBookRegionTarget
    public let companion: EBookRegionTarget?
    public init(primary: EBookRegionTarget, companion: EBookRegionTarget? = nil) throws {
        if let other = companion?.anchor {
            let first = primary.anchor
            guard first.revision == other.revision, first.rendition == other.rendition,
                  first.spineID != other.spineID, abs(first.spine - other.spine) == 1
            else { throw EBookError.invalidLocator }
        }
        self.primary = primary
        self.companion = companion
    }
}

public protocol EBookRegionNode: Sendable {
    var title: String { get }
    var address: EBookRegionAddress? { get }
    var children: [any EBookRegionNode] { get }
}

public protocol EBookRegionNavigating: EBookPublication {
    func region(in list: PublicationNavigation, at path: [Int]) async throws -> EBookRegionDestination?
    func regionRoutes() async throws -> [any EBookRegionNode]
    func destination(at address: EBookRegionAddress) async throws -> EBookRegionDestination
    func region(for href: String, from spine: Int) async throws -> EBookRegionDestination?
}

public protocol EBookRegionPaging: EBookPaginationSession {
    func region(at point: CGPoint, on page: EBookPageID, layout: UUID) async throws -> EBookRegionDestination?
    func displayUnit(for destination: EBookRegionDestination) async throws -> any EBookDisplayUnit
}

public enum EBookObjectKind: Sendable { case formula, table }
public protocol EBookEmbeddedObject: Sendable {
    var id: UUID { get }
    var kind: EBookObjectKind { get }
    var anchor: EBookLocator { get }
    var ranges: [EBookRange] { get }
    var alternativeText: String? { get }
    var page: any EBookPage { get }
}

public protocol EBookObjectProviding: EBookPaginationSession {
    func object(id: UUID, on page: EBookPageID, layout: UUID) async throws -> any EBookEmbeddedObject
}

public enum EBookTextRole: Sendable { case body, ruby, alternative }
public protocol EBookTextFragment: Sendable {
    var role: EBookTextRole { get }
    var text: String { get }
    var ranges: [EBookRange] { get }
}

public protocol EBookTextProjection: EBookPublication {
    func fragments(in range: EBookRange) async throws -> [any EBookTextFragment]
}

public protocol EBookVisiblePositioning: EBookPaginationSession {
    func visibleAnchor(on page: EBookPageID, layout: UUID, in visibleRect: CGRect,
                       preferredSpine: Int?) async throws -> EBookLocator?
}
```

**导览**　[路线树](docs/Navigation.md)按书稿顺序返回，每条路线的根及纯分组没有地址。path 由零基路线序号和至少一级原始条目序号组成，保留失效项的序号。panel 使用顶层顺序，detail 使用同一路线最深可选项的深度优先顺序。模式是恢复状态，宿主按进入方式构造地址。document 是规范化包内文档标识，禁止用作文件系统路径。解码后仍须按当前书、修订和路线重验。修订不同抛 staleRevision，无效条目抛 anchorNotFound，直接访问失败不移动，顺读有界跳过。地址作为宿主独立扩展字段保存，Locator V1 的键及编码不变。

**区域与书叶**　非区域链接返回 nil，无效区域抛 invalidLocator。矩形、圆、多边形和图形引用先在原页求可见交集，空交集无效。目标只公开裁切后的归一化外接框，精确命中沿用原图形。配对要求同版相邻固定书脊项，displayUnit 复核文件身份与左右页声明，单页偏好下也可临时组合，查询不改变常规分页索引。将两框分别映射到对应书叶后取并集作为 focusedRegion，两者可见才确认跳转。目录与页码项的原始区域通过 region(in:at:) 按返回导航树中的零基下标路径查询，路径越界抛 invalidIndex。正文点击经 region(at:on:layout:) 按页面逻辑点查询，未命中返回 nil。

**对象与文本**　[公式](docs/MathML.md)和表格的命中 UUID 只在签发页面与布局内有效。返回对象的 page.bounds 是完整逻辑尺寸，使用同一会话 prepare。对象页不计入顺读页数，重复表头映射到同一原文。对象不存在抛 anchorNotFound。文本片段按原文顺序返回，读音和替代文本指回相应基字或对象，空读音保留占位。仅正文参与默认字面检索，宿主可独立索引读音并按 ranges 定位。

**连续定位**　[布局](docs/Layout.md)按实际可见页面局部矩形查询，排除页外和被遮挡内容。重排页返回首个可见正文的合法字素，竖排沿列顺序，裁切脚注以实际可见字素为准。固定页取可见视口中心对应叶，落在中缝时优先保持仍可见的 preferredSpine，否则按可见面积及阅读顺序破同分，关注点裁至叶内。无可见内容返回 nil。无效几何抛 invalidConfiguration。所有会话查询拒绝过期布局与外来页，重排后必须重新查询。宿主只在可见性确认后提交历史与续读。

### 持久化定位与兼容

EBookLocation 用于当前布局，EBookLocator 用于跨会话存储。schemaVersion 首版取 1。文本位置必须有逻辑偏移和亲和性，固定页位置使用 normalized，两者互斥。source 可为空，存在时必须与 rendition 一致。书签保存一点，选区和高亮分别保存起止点，允许跨章节。条目 ID 在同一修订和版本内稳定且唯一，重复 href 不能合并。

| 版本 | 原始位置与校验 |
| --- | --- |
| EPUB | 保留合法 CFI 或片段 ID。校验节点、文本断言和条目身份，不能用当前页码反推 |
| KF8 | [重建章节](Sources/KindleKF8/KF8Publication.swift) 与 [文本映射](Sources/KindleKF8/KF8TextSource.swift) 保留解压后、插入片段前的 originalByte、fragmentID 与 byteInPart。fragmentID 为空表示骨架。还原时验证部件边界与字节一致性 |
| MOBI6 | [传统标记索引](Sources/KindleMOBI/MOBI6Markup.swift) 在字符解码前解析 filepos，单位是解压正文流字节。保留原始目标及其对齐后的可见边界。不可逆的合成内容只存逻辑位置，不冒充有效 filepos |

宿主先校验书籍身份，文档再校验 schemaVersion、修订、版本、条目和范围。匹配时先用可验证的原始位置，再用同修订的逻辑位置或固定页坐标。文件修订或版本不匹配返回 staleRevision，禁止把旧字节直接套到新书。按 [现有锚点恢复](../../Applications/Synomancer/Reader/EBookAnchor.swift) 由宿主对引文与上下文作唯一匹配，明确重建后再签发新 Locator。遇到歧义保留旧值，不重置到首页。保留旧 selector、KF8 源区间、引文及 Handoff 字段，转换失败不覆盖原记录。

## 3. 生命周期和资源预算

- open 使用宿主已授权的本地文件，宿主维持访问至 close 返回。修订键覆盖内容变化，路径或文件名不能作为唯一键。禁止跨文档复用可变解析器、字体作用域和缓存条目。
- 延续 OCF 现有限制，最多 20,000 条目、单资源 48 MiB、累计声明展开量 1,536 MiB。读取再校验实际长度、CRC、路径和调用方上限，防止目录越界、循环引用和超额解压。解码像素、字体、样式递归和缓存字节另设上限。默认不执行脚本、不联网、不跟随包外文件引用。外部链接仅交给宿主确认。
- Kindle 沿用单记录 48 MiB、MOBI6 正文 48 MiB、KF8 展开正文 1,536 MiB 的硬上限，已有较小的单项限制继续生效。检查记录表、索引、字典引用、展开累计长度及部件拼接边界。限制是拒绝阈值，不能按最大值预分配。
- 按文档修订、所选版本、书脊条目和解析选项合并同一章节的并发请求。取消一个等待者只结束其自身，最后一个退出才取消无其他消费者的工作。close 幂等，阻止新读取，取消在途任务，等待读取结束并释放文件。取消抛 CancellationError，关闭后新调用抛 closed。已发布的不可变页面可继续命中，已签发快照可继续绘制，必须提前持有需要的数据或独立资源租约。
- 章节布局键包括解析版本、视口、字号、字体回退度量、写作方向、行距、边距、列数、左页起章、续排边界和图片尺寸代次。图片从 pending 变成 measured 后按锚点重新布局。仅改色更新 appearance，选区与朗读仅更新 overlay。若主题影响度量则提升 layout。连续滚动的视口平移只改变呈现请求。
- CPU 章节、解码图片和绘制列表分别按实际字节与最近使用情况淘汰，优先保留当前页和动画持有页。GPU 预算由宿主与 SwiftMVG 统一记账。低内存先取消预取、释放未引用资源，再缩小工作集，禁止回收 GPU 尚在读取的资源。

### 3.1 预算与调度

```swift
// Module: SwiftEBook
public enum EBookPriority: Int, Sendable { case background, adjacent, visible }
public enum EBookPressure: Sendable { case warning, critical }

public struct EBookBudget: Sendable {
    public let bytes: Int
    public let maxInFlight: Int
    public init(bytes: Int, maxInFlight: Int) throws {
        guard bytes > 0, maxInFlight > 0 else { throw EBookError.invalidConfiguration }
        self.bytes = bytes
        self.maxInFlight = maxInFlight
    }
}

public protocol EBookStatistics: Sendable {
    var residentBytes: Int { get }
    var peakBytes: Int { get }
    var pinnedBytes: Int { get }
    var inFlight: Int { get }
    var hits: UInt64 { get }
    var misses: UInt64 { get }
    var parseTime: Duration { get }
    var layoutTime: Duration { get }
    var recordingTime: Duration { get }
}

public protocol EBookCache: Sendable {
    func configure(_ budget: EBookBudget) async throws
    func prefetch(_ sections: [Int], priority: EBookPriority) async throws
    func trim(_ pressure: EBookPressure) async
    func statistics() async -> any EBookStatistics
}
```

预算覆盖文档拥有的解析、解码、布局和快照输入资源，不包括后端独立持有的绘制列表、编译场景和最终输出，按分配身份去重。会话共享不可变资源，不共享翻页状态。显式预算前使用有界平台默认值。分配前预留，超额先淘汰无租约项，仍不足抛 resourceLimit。新预算小于已固定用量时拒绝变更并保留旧值。临时满载排队，合并请求继承最高优先级，同级先进先出。prefetch 预热章节，不能改变可见页面或阻塞前台依赖。warning 回收冷资源，critical 另取消纯预取并释放无租约项。statistics 是自打开起的累计快照，时间按实际任务计算。GPU 字节与呈现时间由 SwiftMVG 及宿主单独上报。

### 3.2 SwiftEBook 共享绘制输入

```swift
// Module: SwiftEBook
public struct EBookRevision: Hashable, Sendable {
    public let content: String
    public let layout: UUID
    public let appearance: UInt64
    public let overlay: UInt64
    public init(content: String, layout: UUID, appearance: UInt64, overlay: UInt64) {
        self.content = content
        self.layout = layout
        self.appearance = appearance
        self.overlay = overlay
    }
}

public enum EBookOverlayKind: Sendable {
    case highlight, underline, wavyUnderline, selection, search, speech, note
}
public enum EBookOverlayGeometry: Sendable {
    case text(EBookSpan), region(CGRect)
}
public struct EBookOverlay: Sendable {
    public let id: UUID
    public let kind: EBookOverlayKind
    public let geometry: EBookOverlayGeometry
    public let rgba: UInt32
    public init(id: UUID, kind: EBookOverlayKind, geometry: EBookOverlayGeometry, rgba: UInt32) {
        self.id = id
        self.kind = kind
        self.geometry = geometry
        self.rgba = rgba
    }
}

public struct EBookRenderOptions: Sendable {
    public var viewport: EBookViewport
    public var appearance: EBookAppearance
    public var targetSize: CGSize? = nil
    public var fillsPaper = true
    public var priority: EBookPriority = .visible
    public var dirtyRects: [CGRect]?
    public init(viewport: EBookViewport, appearance: EBookAppearance = .init()) {
        self.viewport = viewport
        self.appearance = appearance
    }
}

public struct EBookRenderRequest: Sendable {
    public let page: any EBookPage
    public let revision: EBookRevision
    public let options: EBookRenderOptions
    public let overlays: [EBookOverlay]
    public init(page: any EBookPage, revision: EBookRevision,
                options: EBookRenderOptions, overlays: [EBookOverlay] = []) throws {
        guard page.layoutID == revision.layout, page.contentRevision == revision.content
        else { throw EBookError.staleRevision }
        let v = options.viewport
        guard v.zoom.isFinite, v.zoom > 0, v.pixelsPerPoint.isFinite, v.pixelsPerPoint > 0,
              v.crop.minX.isFinite, v.crop.minY.isFinite, v.crop.maxX.isFinite, v.crop.maxY.isFinite,
              v.crop.size.width > 0, v.crop.size.height > 0, !v.crop.isInfinite, v.crop.intersects(page.bounds)
        else { throw EBookError.invalidConfiguration }
        self.page = page
        self.revision = revision
        self.options = options
        self.overlays = overlays
    }
}

public protocol EBookPageSnapshot: Sendable {
    var request: EBookRenderRequest { get }
    var interaction: any EBookInteractionMap { get }
    var pageToViewport: CGAffineTransform { get }
}

public protocol EBookDrawingFragment: Sendable {
    var id: UUID { get }
    var resourceScope: UUID { get }
    var inkBounds: CGRect { get }
    var overlayIDs: [UUID] { get }
}

public protocol EBookFragmentSnapshot: EBookPageSnapshot {
    var resourceScope: UUID { get }
    var fragments: [any EBookDrawingFragment] { get }
}

public extension EBookFragmentSnapshot {
    func validateFragments() throws {
        let page = request.page
        guard page.layoutID == request.revision.layout,
              page.contentRevision == request.revision.content else { throw EBookError.staleRevision }
        guard pageToViewport == (try request.viewportTransform()) else {
            throw EBookError.invalidConfiguration
        }
        let ids = Set(request.overlays.map(\.id))
        guard ids.count == request.overlays.count else { throw EBookError.invalidConfiguration }
        var placements = Set<UUID>()
        for fragment in fragments {
            let rect = fragment.inkBounds
            guard fragment.resourceScope == resourceScope,
                  placements.insert(fragment.id).inserted,
                  !rect.isInfinite, rect.size.width >= 0, rect.size.height >= 0,
                  [rect.minX, rect.minY, rect.maxX, rect.maxY].allSatisfy({ $0.isFinite }),
                  fragment.overlayIDs.allSatisfy(ids.contains)
            else { throw EBookError.invalidConfiguration }
        }
    }
}

public protocol EBookSnapshotPreparing: Sendable {
    func prepare(_ request: EBookRenderRequest) async throws -> any EBookPageSnapshot
}
```

**发布与持有**　单章分页和跨章会话均提供 prepare，仅接受自身签发的页面，页面的 sessionID 等于所属分页对象的 id。调用方传入当前页面的 contentRevision 和 layoutID，按窗口维护 appearance、overlay 单调代次。prepare 复核会话与页面归属、全部有限几何、资源身份和源范围，生成带动态命中的不可变快照。选择实际字号或布局改变时不得仅递增外观代次。静态片段键至少含文档 scope、内容、会话、布局、页面和有效外观，纹理另含裁切、比例与设备。overlay 不进入静态键。提交完成后核对所有代次及最新视口请求，迟到结果不得发布。页面、快照、绘制列表和 GPU 消费者分别持有资源至最后一次读取完成。close 后不能重新 prepare，但已签发快照必须能独立绘制，不能再访问已关闭文件。

**双后端共享片段**　EBookFragmentSnapshot 细化 EBookPageSnapshot。prepare 在布局所属执行域生成一份覆盖整个显示单元的有序片段序列及同代交互图。resourceScope 是本次打开的不可变资源域，与 SwiftMVG 冻结器的 scopeID 一致。片段 id 标识一次放置及其内容版本，复用同一底层资源的不同放置使用不同 id。inkBounds 为页面坐标下包含描边和效果的保守范围。overlayIDs 依实际绘制次序列出该片段使用的标记，空数组代表静态内容。同一标记可以跨多个片段，视口外和无可见墨迹的标记无需产生片段。

公开协议供两个后端核对身份、顺序和依赖。包内具体片段还强持有[绘制载荷与资源租约](docs/Rendering.md)，外部只实现元数据无法获得绘制能力。validateFragments 检查元数据，发行方另查会话、来源、可用载荷和交互几何。两个后端在写入前检查完整序列，未知载荷返回 unsupportedFeature，禁止跳过。现有 EBookPageSnapshot 遵循者无需增加成员，系统专用快照仍走原路径。两条路径都支持的快照只提取一次，后端不得重复分页、塑形或读取已关闭的文档。

**背压与回退**　MVG 适配层按 [SwiftMVG 预算准入](../SwiftMVG/DESIGN.md) 区分独立可完成的等待和必须由宿主释放的资源。后者收到 resourceBusy 时先释放非可见占用或调整计划。没有进展来源时，托管绘制将预算冲突映射为 EBookFallbackReason.budget，整组用同一快照回退一次。外部提交仍由宿主先处理未提交的缓冲区。取消、过期和非法提交禁止转成预算回退。旧画面直到替代结果及其交互图能够一起发布才释放。

**局部更新**　颜色为直通 sRGB 0xRRGGBBAA。脏矩形为页面坐标，nil 表示整页，空数组表示无更新。移动或删除标记时合并新旧区域并扩展描边与阴影边界。首次绘制、视口变化或缺少同代底图时强制整页。脏区只约束本次输出，不能截断可复用列表。同层按数组顺序绘制，文本跨度按页面可见片段裁剪，固定页区域沿用原文变换。交互图与画面原子替换。宿主用 pageToViewport 及其逆矩阵在本地视口与逻辑点之间转换，像素密度和窗口偏移分别只应用一次。

## 4. 统一渲染接口与 SwiftMVG V1 适配核查

两个绘制产品消费同一个 EBookPageSnapshot。系统绘制器和 MVG 适配器使用相同的逻辑边界、图层顺序与资源快照，禁止根据文件后缀选择绘制代码。两种结果的生命周期不同，系统路径同步绘制，MVG 返回异步可重放的页面。宿主可直接使用单个后端，或由统一入口按页面能力选择并在回退时复用原快照。

下列协议属于 EBookSystemRenderer。默认实现为公开结构体 SystemPageRenderer，提供 public init()。同步 draw 前宿主设置视口逻辑点上下文，绘制器应用 pageToViewport 并在成功或失败时恢复图形状态。传入不支持的外部快照时抛 unsupportedFeature。

```swift
// Module: EBookSystemRenderer
import CoreGraphics
import SwiftEBook

public protocol EBookPageDrawing {
    func draw(_ snapshot: any EBookPageSnapshot, in context: CGContext) throws
}
```


核查基线为 [冻结声明](../SwiftMVG/DESIGN.md) 的第 2 至 5 节与第 7 节。第 6 节的 ReaderPageSnapshot 是宿主示例。下表判断接口表达能力，不代表现有代码已具备相应后端。

| 共享页面场景 | V1 对应能力 | 对接结论与处理 |
| --- | --- | --- |
| 按需章节、双页、连续滚动 | MVGPage.bounds、displayList()，RenderOptions 的页面到像素变换和区域 | 单页即可接入。MVGDocument 要求已知页数，仅用于已完成的稳定分页。双页取一个显示单元，两叶共用一份快照并原子提交 |
| 正文、竖排、双向文字、注音、路径文字 | CoreTextLayoutAdapter.extract、GlyphRun、drawGlyphs | 保留 CTLine 的断行和实际字体。字号、逐字变换、行原点与坐标翻转各应用一次。按 run 分配画刷，装饰线单独绘制。不能将 TextLayoutEngine 当作 EPUB 分页器 |
| 内嵌字体、系统回退、彩色字形 | FontProvider.register/resolve、MVGResources.outline/bitmap | 通过 CoreTextFontBridge 由同一对象提供提取器与记录资源，在布局域按实际 CTFont 取得 FontID，验证字体面、可变轴、合成样式和位图。不能只按字体名重建 |
| 图片、渐变、表格、普通固定页 | ImageID、drawImage、Brush、clip、concat、draw(child) | 可表达基础操作。按布局片段顺序记录，优先复用子列表。finish 前固定资源，不能在同步资源回调中等待异步读取 |
| SVG 图层、蒙版、滤镜和 CSS 阴影 | LayerOptions、MaskID、线性和径向等画刷 | 可表达的混合与蒙版需核对色彩及组语义。V1 没有通用滤镜图，也不能直接描述任意双圆焦点渐变。可隔离且分辨率足够时先离屏生成图片，涉及背景采样或无法保证等价时整页使用系统路径 |
| 跨章续排、选区、朗读和无障碍 | GlyphCluster、CaretStop、run ID，宿主自有交互映射 | 单一 chapterID 和范围无法表达续排。每个片段保存书脊条目、源范围、变换、裁剪、插入点和文档阅读顺序。纯图片页不制造文字范围。MVG 不保存 CFI |
| 编译、缓存、提交 | compile、prepare、encode、EncodedRender、RenderedTile | 由宿主管理设备与提交。普通 render 可直接消费列表，复用 CompiledScene 走 prepare 和 encode。取消、丢弃、失败及 GPU 完成遵守 V1 票据规则，不能提前发布 |

### 适配器边界

以下代码属于独立的 EBookMVGRenderer 模块。默认实现为公开结构体 MVGPageRecorder，提供 public init()，内部负责资源域和记录器配对。MVGPage 使用逻辑页面边界，宿主编码时再应用 pageToViewport 和像素密度。import SwiftMVG 指包含冻结 V1 的未来产品。适配器返回可按需录制的页面。SwiftEBook 的基础调用方不需要导入 Metal。

```swift
// Module: EBookMVGRenderer
import SwiftEBook
import SwiftMVG

public protocol EBookPageRecording: Sendable {
    func makePage(_ snapshot: any EBookPageSnapshot) async throws -> any MVGPage
}

public func compilePage(_ snapshot: any EBookPageSnapshot,
                        adapter: any EBookPageRecording,
                        renderer: any MVGRendering) async throws -> CompiledScene {
    let page = try await adapter.makePage(snapshot)
    let list = try await page.displayList()
    return try await renderer.compile(list)
}
```

1. 每次打开按 scope 分配 CoreTextFontBridge，由包内布局集成层在提取前接入。基础模块不导入 SwiftMVG，集成层只向布局请求同步访问实际 run，快照保留不可变字形和资源租约。若使用已发布的旧快照且无法恢复实际字体，回退系统路径。布局在自己的隔离域内提取 CTFrame、CTLine 和 CTRun 的不可变数据。CoreTextLayoutAdapter 本身没有 Sendable 要求，不跨任务传递。以页面逻辑点为统一空间，视口裁剪、列及双页偏移进入宿主变换，命中走逆变换。只在一次明确的坐标转换中处理 Core Text 的 Y 轴。
2. 普通页按背景及浮图、选区与高亮、正文及附件、跨栏图、注音搜索结果分段。表格先画背景网格，再画高亮和单元格正文。固定页按原始图层与 SVG、变形后选区、搜索结果顺序。动态层应插入原绘制位置。禁止直接把所有高亮盖在正文上。compilePage 录制完整快照，内部按静态和动态片段复用。
3. 对页面 ID、文档修订、layout、appearance 和 overlay 做发布校验。静态缓存键不含 overlay。选区变化只更新旧范围与新范围的联合脏区。卷页锁定起止快照，取消或重排后丢弃迟到结果。画面、命中映射和无障碍数据同代替换。
4. 区分不可表达效果、资源或字体缺失、预算不足和 GPU 失败。记录原因、页类型和回退次数。无效资源及缺字禁止静默跳过。可恢复故障按 V1 有限重试，取消不触发重试。无法完整呈现时保留上一帧，切换同一布局的完整系统绘制结果。若两条路径都失败则报告错误。

### 4.1 统一渲染入口

EBookRenderer 提供独立的协调入口。宿主注入一个必需的系统绘制操作和可选的 MVG 操作，共用同一快照及输出类型。没有 MVG 依赖时可以单独使用。每次调用对应一个完整显示单元。下列方法只返回可供发布的结果，发布权属于宿主。

```swift
// Module: EBookRenderer
import SwiftEBook

public enum EBookFallbackReason: Error, Sendable {
    case unsupported, missingResource, budget, gpu
}

public enum EBookRenderPath: Sendable {
    case system, mvg, fallback(EBookFallbackReason)
}

public typealias EBookDrawOperation<Output: Sendable> =
    @Sendable (any EBookPageSnapshot) async throws -> Output

public struct EBookRenderCoordinator<Output: Sendable>: Sendable {
    private let system: EBookDrawOperation<Output>
    private let mvg: EBookDrawOperation<Output>?

    public init(system: @escaping EBookDrawOperation<Output>,
                mvg: EBookDrawOperation<Output>? = nil) {
        self.system = system
        self.mvg = mvg
    }

    public func render(_ snapshot: any EBookPageSnapshot) async throws
        -> (output: Output, path: EBookRenderPath) {
        try Task.checkCancellation()
        var path = EBookRenderPath.system
        if let mvg {
            do {
                let result = try await mvg(snapshot)
                try Task.checkCancellation()
                return (result, .mvg)
            } catch let reason as EBookFallbackReason {
                try Task.checkCancellation()
                path = .fallback(reason)
            }
        }
        let result = try await system(snapshot)
        try Task.checkCancellation()
        return (result, path)
    }
}
```

仅适配层把明确可恢复的错误转换为 EBookFallbackReason。无法等价表达、字体或图像不可用、预算耗尽和 GPU 提交失败分别映射到四个原因。设备不匹配、无效几何、过期结果、取消与命令缓冲区违约直接向上传递。MVG 内部容量重试受 maxRetries 限制，统一入口只允许整页回退一次。系统失败保持上一完整帧并报告。后端不能直接发布。系统操作在任务内创建并使用 CGContext，输出独立的不可变图像或资源租约。MVG 操作只能在 GPU 票据成功后返回，取消后已提交资源仍由票据保护到终态。

### 4.2 缓存、调度与发布

| 所有者 | 缓存及回收边界 |
| --- | --- |
| SwiftEBook | 每次打开的章节、样式、布局、交互和快照依赖。关闭时拒绝新任务，已签发的快照保留读取租约 |
| EBookSystemRenderer | 上下文内的中间绘制资源，用完释放，不保存最终页面 |
| EBookMVGRenderer | 按资源域、布局和片段复用静态子列表，动态标记另录，根列表保留实际顺序 |
| SwiftMVG | 编译场景、图集、设备资源和在途票据。启用上层缓存时关闭内部完成纹理缓存 |
| EBookRenderer | 组合层按窗口协调可见、相邻和后台请求，管理最终输出缓存及分项预算。协调器本身无状态，缓存和统计由注入操作共享的会话持有 |
| Synomancer | 接收结果租约，按窗口和显示槽发布。仅保留当前画面和动画需要的租约 |

最终输出键还需包含实际后端、有效颜色、纸张填充、动态标记内容或窗口内代次、裁切与变换、画布尺寸、设备、像素格式和抗锯齿模式。系统回退结果不能计为 MVG 命中。脏区是更新范围，合成前核验底图来源。相同不可变请求共享任务，最后一个等待者退出才取消，后台预取不得挤占可见页名额。分配按实际存储唯一记账，共享租约不重复计费，峰值取同一时刻各活跃分配之和。压力下先撤预取，再逐出无租约结果，仍不足时报告预算错误。记录分层字节、命中、等待、回退原因及提交到实际呈现时间。

每个窗口的每个显示槽维护独立请求令牌。发布时在同一宿主隔离域内同时校验最新令牌、会话、页面、内容、布局、外观、标记和视口。仅成功结果可连同交互及无障碍映射原子替换。换向或关闭使旧令牌失效。并发预取只能填充缓存，不能替换前台。

## 5. 迁移次序与验收

每阶段先在原实现上产生基准，再以相同输入执行候选路径。旧路径保留到当前阶段验收通过。阶段一至四以原阅读器为基准，阶段五至六以使用新布局的系统绘制为基准。切换仅影响新会话，不重写书籍、书签或续读数据。

| 阶段 | 变更 | 进入下一阶段的条件 |
| --- | --- | --- |
| 一 | 抽取 PublicationCore、EPUBCore、KindleCore 和文件访问边界 | 正常样本的书脊顺序、元数据、导航目标、资源字节及 CFI 节点定位一致。损坏 ZIP、CRC 错误、受保护内容、越界路径和超限输入得到预期错误。PDF、KF8 解压回归通过 |
| 二 | 接入 KindleKF8、KindleMOBI，抽取共享标记、CSS、章节与缓存 | 对照逻辑文本、计算样式、资源解析和 CFI 往返。并发读取同一章节只解析一次。取消一个请求不影响其他请求，关闭时无悬挂等待者。相同路径替换文件不得命中旧修订 |
| 三 | 抽取 EBookLayout | 同系统、字体、尺寸和配置下逐页比较断行、每个片段的书脊及 UTF-16 边界，要求完全一致。无跳字、重复或空白占位误选。固定页、插图续排和表格命中误差不超过 1 个设备像素 |
| 四 | 宿主接入 SwiftEBook、EBookRenderer 和 EBookSystemRenderer | 原阅读位置、旧书签、高亮笔记和 Handoff 双向往返均恢复相同原文。横竖屏切换、从左页重开、连续滚动、卷页取消和多窗口不串页。EPUB、KF8、MOBI6 及 PDF 共享依赖回归全部通过 |
| 五 | 引入 EBookMVGRenderer，按页面能力对照 | 同一页面只布局一次。普通正文、图片和表格样例强制走 MVG，回退不得计为成功。固定版式按能力清单逐项验证。页界与命中不变，无缺字、错色、图层错序或页角漂移。已知不支持的样例必须走预期回退且记录原因 |
| 六 | 性能、内存和上线 | 两平台分别通过下列门槛后才调整对应页面类型的默认路径。未达标类型保留系统绘制。保留宿主开关，可独立撤回 MVG 或包接入 |

### 可重复的验证方案

- **构建**　包落地后以 Swift 6 分别构建 macOS 和 iOS Release，独立客户端仅导入 SwiftEBook 完成读取、分页、命中与定位。另测 EBookSystemRenderer 和 EBookMVGRenderer。检查无 GPU 的解析路径不创建 Metal 设备。先验证独立包，再运行宿主书库、窗口和原生性能测试。
- **Kindle 专项**　对照 [书库测试](../../Tests/ReaderLibraryTests.swift) 的 checkKF8TextSource、checkNativeKF8Fonts、checkNativeFixedKindle、checkNativeLegacyFixedMOBI 和 checkMOBIPublications。覆盖独立 AZW3、混合 MOBI、传统 MOBI6、三种压缩方式、固定页、嵌入字体、多字节文本、分片边界及目录跳转。无效次头、截断记录、受保护内容和超限输入均应明确失败。混合本只出现一套目录，图片来自正确的记录基址。
- **跨格式一致性**　EPUB、KF8、MOBI6 按版本独立统计。各自与旧实现比对原文、链接、范围与固定坐标往返。在等价的规范化输入、字体、样式和视口下，三种来源应得到相同的断行、选择几何和绘制顺序。不同排版原书不要求页码相等。每种格式都需验证系统和 MVG 后端，缺少任一组不能以其他组代替。
- **样本**　包含 EPUB 2/3、NCX 与导航文档、重复 href、中英混排、竖排、RTL、组合字、连字、Ruby、字体回退、彩色字形、长表格、公式、浮图、跨章续排、SVG 滤镜和固定跨页。保留合成样本与预期定位数据。实书在授权设备本地运行，记录匿名样本 ID、修订、字体与尺寸。缺少设备、书籍或字体应标记未验证。
- **视觉**　同设备、同缩放抓取稳定帧，对照文字区域、细线、颜色、透明边界和逐帧换页。确定性同后端样本像素相同。跨后端按相同色彩空间生成差异图，逐项审查抗锯齿差异，未解释的差异阻止切换。不得仅比较整页平均误差。
- **性能**　Mac 与 iPad 真机分别固定屏幕刷新设置、窗口、系统版本与电源条件。每个样本冷开和热开各至少 30 次，交错运行基准与候选。冷开清除应用级缓存并重启进程，热开保留已解析缓存。计时从发起打开到目标锚点正文及命中可用，封面不计首屏。另记章节解析、分页、字形提取、列表编译、GPU 完成与实际呈现，区分各阶段等待和执行。
- **建议门槛**　各设备、样本和冷热状态分别比较 P50/P95。正文首屏、重排和输入到目标页呈现的 P95 不超过基准的 1.05 倍。连续滚动、快翻及反向翻页各 30 秒，重复三轮，按实际刷新周期统计漏帧率，较基准增加不超过 1 个百分点。进程内存峰值与 GPU 资源峰值分别不超过基准的 1.10 倍且满足宿主预算。基准 GPU 用量为零时仅用事先约定的绝对预算。退出会话后在途请求与资源租约归零，共享池回落至配置上限。以上为待验证的迁移目标。
- **记录和回退**　报告包含版本、设备、样本、路径、成功与跳过数、回退原因、各指标的原始样本和分位数。任何位置丢失、崩溃、错误发布或未授权文件访问都阻止切换。只关闭发生问题的阶段，重新打开后继续使用同一原文锚点。

## 6. 版本与冻结验证

**快照迁移**　此次首发前修订将原绘制快照协议统一命名为 EBookPageSnapshot。旧稿调用方与遵循者必须同步替换类型名，不提供兼容别名。它代表完整显示单元，保留 request、interaction 和 pageToViewport。新增的书叶协议与字体桥接为可选细化，原 Locator 数据无需迁移。

**更名迁移**　本次在首个包发布前重新冻结模块名。使用旧稿的调用方需同步更新产品依赖、import 和模块限定名，系统绘制使用 EBookSystemRenderer，矢量绘制使用 EBookMVGRenderer。两个后端的产品更名本身不改变绘制行为与 Locator V1 编码，不提供旧模块别名。

**兼容策略**　V1 保证源码和 Locator V1 读写兼容，未承诺二进制 ABI。公开类型与成员、参数标签和默认行为、协议实现方义务、坐标和资源所有权均受保护。新增能力优先使用独立细化协议或带默认实现的扩展。会破坏既有调用、穷举分支或第三方遵循关系的变更需要新主版本与迁移说明。持久化结构升级必须保留旧版读取器和迁移样本。SwiftMVG V1 仍按其独立基线演进。

**声明基线**　按文档顺序提取所有 Swift 围栏内的 UTF-8 文本，包含标明所属模块的首行注释，保留块尾换行，以一个 LF 连接。SHA-256 为 `0da34e4390c0bb47510230d8fc5742b5337de23aaaf18bdf1fd2ba2f93eb3402`。文本变化需复核，不能以更新指纹代替兼容性审查。

**复核方法**　在仓库根目录运行 `python3 Tests/verify-swiftebook-v1.py`。使用 Swift 6 分别编译基础模块、统一协调入口、系统绘制协议和对接冻结 SwiftMVG 声明的桥接模块。外部客户端验证两端调用，macOS 另执行定位、范围、预算和请求反例。检查使用提取的声明和测试替身，未安装应用。默认实现的具体类型及入口须在实现落地时以相同客户端验收。

**基线复核**　本轮新增 EBookDrawingFragment、EBookFragmentSnapshot 与元数据校验扩展。原快照协议、系统绘制、矢量适配与协调器入口保持兼容。既有枚举、遵循者义务及 Locator V1 数据格式保持不变。

**本轮冻结复核**　共享片段细化协议与 SwiftMVG 的资源域、清单、预算规则一起校验。运行测试使用合成快照与合成资源，原快照遵循者继续单独编译。运行时接入和 GPU 压力验收见[验收规范](docs/Validation.md)。

**冻结验证记录**　Swift 6 严格编译通过，警告视为错误。arm64 macOS 14 和 iOS 17 两个目标均通过基础模块、单独导入系统后端、单独导入 MVG 后端和同时导入两个后端的外部客户端类型检查，覆盖单章和跨章分页、快照准备及两条绘制接口。macOS 运行验证通过，覆盖固定 JSON 样本、5 组定位往返、4 组非法构造、6 组非法解码、跨章范围往返与 4 组非法范围、非法预算、双章节标记以及过期布局、无限裁切和零缩放。新增测试覆盖 RTL 双叶内的跨章续排片段、图片叶、三种拟合模式、聚焦、逆变换与像素平移、空目标、像素尺寸溢出和越界聚焦。使用测试操作验证系统直达、MVG 成功、预算回退、过期拒绝和回退前取消。两端均编译宿主示例和从快照到 Metal 编码票据的调用，未提交 GPU 工作。

**专题迁移复验**　联合脚本检查 12 份专题的索引、宿主引用和本地链接。两个平台的外部客户端编译了路线树、目录区域和正文命中查询、跨页显示单元、可见位置、文本投影及完整对象快照调用。macOS 另验证导览地址编码与非法路径拒绝，区分整幅与细读模式，检查反向相邻配对及同页、跨版、跨修订、非相邻、越界和非固定目标。第 2.4 节的协议声明与地址值类型已验证，解析器与设备行为按[迁移矩阵](docs/Validation.md)另行验收。

**实施门槛**　三套真实适配器、旧记录迁移、章节换代与并发、资源回收、真实字体和 SVG 差异、Metal 输出及真机性能仍按第 5 节逐项验收。未达标时保留宿主原路径。任何实现缺口都不能靠静默丢弃定位、图层或交互数据规避。
