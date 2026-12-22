# SwiftEBook 设计草案

**范围**　将 EPUB 2/3、Kindle KF8（含 AZW3 和混合 MOBI 的 KF8 部分）、传统 MOBI6 纳入同一个 Swift Package。各格式只负责解析、资源和原文映射，共用出版物会话、样式、排版、分页、交互几何和绘制。保留现有 Core Text 系统路径，随后以同一份布局对照 SwiftMVG。按格式与绘制后端分别验收和回退。

**状态**　当前只有设计文档，在 Xcode 的 Libraries → SwiftEBook 下维护。尚未创建 Package.swift、迁移应用代码或冻结 API。首版覆盖现有无保护内容，受保护书籍返回 protectedBook。KFX、PDF 和 DRM 处理不在范围内。

**SwiftMVG 结论**　[SwiftMVG V1](../SwiftMVG/DESIGN.md) 足以描述普通正文的已定位字形、图片、裁剪和分层重放。复杂 SVG 效果、实际字体资源对接、跨章交互和动态图层仍需适配或保留原路径。无需为此修改 V1。当前 [SwiftMVG 产品](../SwiftMVG/README.md) 提供 Scene 和 VectorRenderer，尚不能直接运行本文的 V1 适配器。

## 1. 包与依赖方向

首版面向 Swift 6、macOS 14 和 iOS 17。模块名表示职责，以下每行只列直接依赖。依赖沿箭头方向，禁止反向导入。

```text
Synomancer → SwiftEBook, EBookRendering
Synomancer → EBookMVG, SwiftMVG                         [可选]
SwiftEBook → PublicationCore, EPUBCore, KindleKF8, KindleMOBI, EBookLayout
SwiftEBook → KindleCore, EBookStyles
EBookRendering → SwiftEBook, EBookLayout, PublicationCore
EBookMVG → SwiftEBook, EBookLayout, PublicationCore, SwiftMVG  [可选]
EBookLayout → EBookStyles, PublicationCore
EBookStyles → PublicationCore
EPUBCore → PublicationCore
KindleKF8 → KindleCore, PublicationCore
KindleMOBI → KindleCore, PublicationCore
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
| EBookRendering | 将片段按原顺序绘入 CGContext | 同步使用宿主上下文，禁止跨并发域持有 |
| EBookMVG | 将同一批片段和资源快照录为 MVGPage | 不重新断行，不持有窗口、阅读历史或设备队列 |
| SwiftEBook | 识别文件、选择适配器、管理章节任务、缓存与会话 | 组合入口，宿主无需按格式选择布局或渲染器 |

SwiftPM 提供组合产品 SwiftEBook 与两个绘制产品，按需暴露可独立读取元数据的格式产品。组合产品通过显式类型别名或包装公开下层类型。只定义一份页面模型，包内用 package 可见性共享绘制片段。基础产品无需链接 Metal。第五阶段加入 EBookMVG 后，SwiftPM 仍需解析清单中的 SwiftMVG 路径。若要完全独立分发桥接包，应先定义可跨包访问的片段协议。

**宿主所有权**　[ReaderEPUBSession](../../Applications/Synomancer/Reader/ReaderEPUBSession.swift) 持有书库身份、文件授权、同步、Handoff、AI、朗读、搜索索引、标记持久化和阅读历史。[ReaderEPUBPageView](../../Applications/Synomancer/Reader/ReaderEPUBPageView.swift) 与阅读窗口处理手势、视口变换、单双页选择、卷页、页眉及书签按钮。包输出正文、链接、书签叶位置、无障碍语义和选择几何。宿主决定呈现、保存和交互，不能把 SwiftUI、SwiftData、ReaderBook 或应用主题传入包内。

### 现有共享依赖的拆法

- [现有格式分发](../../Applications/Synomancer/Reader/ReaderEPUBPackage.swift) 中的 openReflow、openKindle 移入 SwiftEBook。宿主只处理授权、书库记录与错误展示。将 ReaderReflowPublication 的书脊、资源与导航类型从 ReaderEPUBPackage 解嵌到 PublicationCore。KF8 和 MOBI6 直接实现统一的源协议。
- [ReaderEPUBArchive](../../Applications/Synomancer/Reader/ReaderEPUBArchive.swift) 中的 ReaderDeflate 同时供 PDF 文本层和 KF8 使用。先将通用解压下沉到无格式依赖的共享模块或保留各消费者的薄 zlib 封装，禁止 PDF 导入 EBookLayout。OCF 路径与校验留在 EPUBCore。
- [ReaderEPUBLayout](../../Applications/Synomancer/Reader/ReaderEPUBLayout.swift) 中的 ReaderWebAppearance 转成纯值配置，ReaderTextMark 转成按源范围描述的装饰，ReaderPagePoint 转成页内坐标。针对具体出版物类型的分支改为能力查询。保留固定页放大、章节从左页起排、跨章插图和区域聚焦等输入。移除具体类型检查前逐条建立等价样例。
- [章节加载器](../../Applications/Synomancer/Reader/ReaderEPUBChapterLoader.swift) 的去重语义下沉至文档会话。应用的主线程只处理状态发布。编译脚本按文件名直接收录 Reader 源文件，迁移时同步更新 [书库测试](../../Tests/run-reader-library-tests.sh) 和 [性能测试](../../Tests/run-reader-native-performance.py)，避免同一类型既链接包又编译源码。

### 三种格式如何接入同一出版物

1. **识别与选版**　依内容识别 OCF 或 BOOKMOBI，扩展名仅作提示。沿用 [ReaderKindleFile](../../Applications/Synomancer/Reader/ReaderKindleFile.swift) 的记录边界与头校验。独立版本 8 选 KF8。旧头声明次头时校验记录序号、版本和正文范围，选 KF8 正文并保留主头的资源起点。无次头的受支持旧版选 MOBI6。显式损坏的次头报错，不能静默换版。同一混合文件只暴露一套书脊。
2. **统一输入**　PublicationCore 定义包内 PublicationSource。适配器返回只读描述、按序书脊、导航和按需章节。章节输入包含规范化节点、语言、样式引用、固有视口、版式、跨页约束和双向源映射。非线性条目可直接导航，顺读时按书脊规则跳过。MOBI6 缺少原生书脊时，按原分页边界生成可重复的条目标识。固定页与重排页允许混排。
3. **资源边界**　源协议提供相对引用解析、受限字节读取、字体读取、链接解析及源位置双向转换。资源键含内容修订、所选版本、来源条目与规范资源 ID。EPUB 使用包内路径，KF8 使用流或资源记录，MOBI6 使用图片记录。布局器只看资源类型、尺寸和不透明键。导航与正文链接都转换为同一目标模型，外部 URL 单独交回宿主。
4. **统一输出**　源适配器 → 样式化章节 → 排版快照 → 系统或 MVG 绘制。标记树节点与章节逻辑 UTF-16 之间建立投影，合成分隔符、插图和空白折叠保留亲和性。格式层负责恢复原文位置。布局与绘制均不解析文件偏移、Kindle 引用或 CFI。

## 2. 公开调用契约

以下 Swift 代码是可单独检查的最小协议草案，按产品边界展示。正式实现由 SwiftEBook 提供遵循 EBookOpening 的默认入口 EBookDocument。宿主可注入其他实现。节选只覆盖打开、按需读取、定位和分页，未列全样式选项或内部布局结构。

```swift
import Foundation
import CoreGraphics

public enum EBookError: Error, Sendable {
    case unsupportedFormat, invalidArchive, invalidPackage, damagedKindleBook
    case protectedBook, resourceLimit
    case missingResource, invalidIndex, invalidConfiguration, invalidLocator
    case staleRevision, closed, unsupportedFeature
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
}

public struct EBookConfiguration: Sendable {
    public var viewport: CGSize
    public var columns: Int
    public var fontSize: CGFloat
    public var lineSpacing: CGFloat
    public var leftPageSection: Int?
    public init(viewport: CGSize, columns: Int = 1, fontSize: CGFloat = 18,
                lineSpacing: CGFloat = 0, leftPageSection: Int? = nil) {
        self.viewport = viewport
        self.columns = columns
        self.fontSize = fontSize
        self.lineSpacing = lineSpacing
        self.leftPageSection = leftPageSection
    }
}

public protocol EBookPage: Sendable {
    var id: UUID { get }
    var bounds: CGRect { get }
    var spans: [EBookSpan] { get }
    func hitTest(_ point: CGPoint) -> EBookLocation?
    func selectionRects(for span: EBookSpan) -> [CGRect]
}

public protocol EBookPagination: Sendable {
    var id: UUID { get }
    var pageCount: Int { get }
    func page(at index: Int) throws -> any EBookPage
    func pageIndex(containing location: EBookLocation) -> Int?
}

public protocol EBookChapter: Sendable {
    var spineIndex: Int { get }
    var logicalText: String { get }
    func paginate(_ configuration: EBookConfiguration) async throws -> any EBookPagination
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

public protocol EBookPublication: Sendable {
    var revision: String { get }
    var container: EBookContainerKind { get }
    var rendition: EBookRendition { get }
    var title: String? { get }
    var language: String? { get }
    var direction: EBookDirection { get }
    var spine: [EBookSpineItem] { get }
    func navigation() async throws -> [EBookNavigationEntry]
    func chapter(at index: Int) async throws -> any EBookChapter
    func locator(for location: EBookLocation) async throws -> EBookLocator
    func resolve(_ locator: EBookLocator) async throws -> EBookLocation
    func target(for href: String, from spine: Int) async throws -> EBookTarget
    func close() async
}

public protocol EBookOpening {
    static func open(_ file: URL) async throws -> any EBookPublication
}
```

其余产品的最小入口按下表约束，具体类型在对应阶段单独评审。

| 产品 | 拟公开入口 | 调用约束 |
| --- | --- | --- |
| KindleCore | `KindleContainer.open(_:) async throws -> KindleContainer`、`close() async` | 只读头、所选版本和资源目录。KF8 与 MOBI6 的适配器共享同一受限记录源 |
| EPUBCore | `EPUBContainer.open(_:) async throws -> EPUBContainer`、`data(for:limit:) async throws -> Data`、`close() async` | 暴露只读元数据、书脊和受限资源引用。资源引用由当前容器解析并校验，不接受任意系统路径 |
| SwiftEBook | `EBookDocument.open(_:) async throws -> any EBookPublication` | 默认实现选择 EPUBCore、KindleKF8 或 KindleMOBI。只需元数据时直接打开容器，不初始化布局 |
| EBookRendering | `draw(_:in:) throws` | 输入 any EBookPage 和 CGContext。调用前由宿主将上下文设为逻辑页坐标，绘制器保存并恢复图形状态，包括异常退出 |
| EBookMVG | `EBookPageRecording.makePage(_:) async throws -> any MVGPage` | 输入与系统路径相同的页面，返回对该代资源的稳定引用，调用示例见第 4 节 |

**构造规则**　索引从零开始。EBookLocator 的公开构造器检查格式和坐标。合成的 Codable 解码不会调用该构造器，resolve 必须复查相同条件，并检查版本、条目身份与实际内容边界。导航节点可由外部适配器构造，解析相对链接时需保留来源文档路径。协议用于表达调用边界，独立实现不能假定任意 EBookPage 都包含包内绘制片段。绘制器收到外部页面须检查支持的片段提供能力，缺失时抛 unsupportedFeature。

**分页语义**　open 不对整书预分页。EPUB 按需解析章节。Kindle 允许为重建书脊和 filepos 预扫压缩记录或建立索引，分别计量索引、解码与首章开销。viewport 为扣除应用界面后的完整阅读区域，使用逻辑点，列数为 1 或 2。拒绝非有限值、非正尺寸和字号、负行距及越界章节。pageCount 仅属于这次章节布局，允许为零，无全书计算前置条件。布局可有限读取相邻章节以完成续排，不得回溯全书。相邻分页由同一会话记录已消费的前缀和配对，按阅读顺序枚举时每个片段只出现一次。直接跳转也能还原所属页面，重新打开时允许指定当前章节从左页起排。

**定位语义**　文本使用章节逻辑字符串的 UTF-16 半开区间。保留 [CFI](../../Applications/Synomancer/Reader/ReaderEPUBCFI.swift) 所需的原始节点、空白折叠、断字符、附件和排版偏移映射。插入点按亲和性落在有效字素边界。一个页面可有零到多个不同章节的 span，同一章节允许不连续片段。固定页归一化坐标相对固有页面，左上为原点，取值 0 到 1。视觉缩放不改锚点。链接、图片、注音和脚注另外提供有序命中目标，不能仅凭矩形恢复语义。

### 持久化定位与兼容

EBookLocation 用于当前布局，EBookLocator 用于跨会话存储。schemaVersion 首版取 1。文本位置必须有逻辑偏移和亲和性，固定页位置使用 normalized，两者互斥。source 可为空，存在时必须与 rendition 一致。书签保存一点，选区和高亮分别保存起止点，允许跨章节。条目 ID 在同一修订和版本内稳定且唯一，重复 href 不能合并。

| 版本 | 原始位置与校验 |
| --- | --- |
| EPUB | 保留合法 CFI 或片段 ID。校验节点、文本断言和条目身份，不能用当前页码反推 |
| KF8 | [重建章节](../../Applications/Synomancer/Reader/ReaderKF8Publication.swift) 与 [文本映射](../../Applications/Synomancer/Reader/ReaderKF8TextSource.swift) 保留解压后、插入片段前的 originalByte、fragmentID 与 byteInPart。fragmentID 为空表示骨架。还原时验证部件边界与字节一致性 |
| MOBI6 | [传统标记索引](../../Applications/Synomancer/Reader/ReaderMOBI6Markup.swift) 在字符解码前解析 filepos，单位是解压正文流字节。保留原始目标及其对齐后的可见边界。不可逆的合成内容只存逻辑位置，不冒充有效 filepos |

宿主先校验书籍身份，文档再校验 schemaVersion、修订、版本、条目和范围。匹配时先用可验证的原始位置，再用同修订的逻辑位置或固定页坐标。文件修订或版本不匹配返回 staleRevision，禁止把旧字节直接套到新书。按 [现有锚点恢复](../../Applications/Synomancer/Reader/ReaderEPUBAnchor.swift) 由宿主对引文与上下文作唯一匹配，明确重建后再签发新 Locator。遇到歧义保留旧值，不重置到首页。保留旧 selector、KF8 源区间、引文及 Handoff 字段，转换失败不覆盖原记录。

## 3. 生命周期和资源预算

- open 使用宿主已授权的本地文件，宿主维持访问至 close 返回。修订键覆盖内容变化，路径或文件名不能作为唯一键。禁止跨文档复用可变解析器、字体作用域和缓存条目。
- 延续 OCF 现有限制，最多 20,000 条目、单资源 48 MiB、累计声明展开量 1,536 MiB。读取再校验实际长度、CRC、路径和调用方上限，防止目录越界、循环引用和超额解压。解码像素、字体、样式递归和缓存字节另设上限。默认不执行脚本、不联网、不跟随包外文件引用。外部链接仅交给宿主确认。
- Kindle 沿用单记录 48 MiB、MOBI6 正文 48 MiB、KF8 展开正文 1,536 MiB 的硬上限，已有较小的单项限制继续生效。检查记录表、索引、字典引用、展开累计长度及部件拼接边界。限制是拒绝阈值，不能按最大值预分配。
- 按文档修订、所选版本、书脊条目和解析选项合并同一章节的并发请求。取消一个等待者只结束其自身，最后一个退出才取消无其他消费者的工作。close 幂等，阻止新读取，取消在途任务，等待读取结束并释放文件。取消抛 CancellationError，关闭后新调用抛 closed。已发布的不可变页面可继续命中和绘制，必须提前持有需要的数据或独立资源租约。
- 章节布局键包括解析版本、视口、字号、字体回退度量、写作方向、行距、边距、列数、左页起章、续排边界和图片尺寸代次。图片从 pending 变成 measured 后按锚点重新布局。仅改色更新 appearance，选区与朗读仅更新 overlay。若主题影响度量则提升 layout。连续滚动的视口平移只改变呈现请求。
- CPU 章节、解码图片和绘制列表分别按实际字节与最近使用情况淘汰，优先保留当前页和动画持有页。GPU 预算由宿主与 SwiftMVG 统一记账。低内存先取消预取、释放未引用资源，再缩小工作集，禁止回收 GPU 尚在读取的资源。

## 4. 统一渲染接口与 SwiftMVG V1 适配核查

两个绘制产品消费同一个 EBookPage。系统绘制器和 MVG 适配器使用相同的逻辑边界、图层顺序与资源快照，禁止根据文件后缀选择绘制代码。两种结果的生命周期不同，系统路径同步绘制，MVG 返回异步可重放的页面。宿主按页面能力选择后端，失败时复用原快照。

下列协议属于 EBookRendering。

```swift
import CoreGraphics
import SwiftEBook

public protocol EBookPageDrawing {
    func draw(_ snapshot: any EBookPage, in context: CGContext) throws
}
```


核查基线为 [冻结声明](../SwiftMVG/DESIGN.md) 的第 2 至 5 节与第 7 节。第 6 节的 ReaderPageSnapshot 是宿主示例。下表判断接口表达能力，不代表现有代码已具备相应后端。

| 共享页面场景 | V1 对应能力 | 对接结论与处理 |
| --- | --- | --- |
| 按需章节、双页、连续滚动 | MVGPage.bounds、displayList()，RenderOptions 的页面到像素变换和区域 | 单页即可接入。MVGDocument 要求已知页数，仅用于已完成的稳定分页。双页分别取页，宿主原子提交同代组合 |
| 正文、竖排、双向文字、注音、路径文字 | CoreTextLayoutAdapter.extract、GlyphRun、drawGlyphs | 保留 CTLine 的断行和实际字体。字号、逐字变换、行原点与坐标翻转各应用一次。按 run 分配画刷，装饰线单独绘制。不能将 TextLayoutEngine 当作 EPUB 分页器 |
| 内嵌字体、系统回退、彩色字形 | FontProvider.register/resolve、MVGResources.outline/bitmap | 需共享字体作用域。公开接口没有直接从任意 CTFont 取得 FontID 的保证。提取器与资源提供者必须共用实际字体映射，验证字体面、可变轴、合成样式和位图。不能只按字体名重建 |
| 图片、渐变、表格、普通固定页 | ImageID、drawImage、Brush、clip、concat、draw(child) | 可表达基础操作。按布局片段顺序记录，优先复用子列表。finish 前固定资源，不能在同步资源回调中等待异步读取 |
| SVG 图层、蒙版、滤镜和 CSS 阴影 | LayerOptions、MaskID、线性和径向等画刷 | 可表达的混合与蒙版需核对色彩及组语义。V1 没有通用滤镜图，也不能直接描述任意双圆焦点渐变。可隔离且分辨率足够时先离屏生成图片，涉及背景采样或无法保证等价时整页使用系统路径 |
| 跨章续排、选区、朗读和无障碍 | GlyphCluster、CaretStop、run ID，宿主自有交互映射 | 单一 chapterID 和范围无法表达续排。每个片段保存书脊条目、源范围、变换、裁剪、插入点和文档阅读顺序。纯图片页不制造文字范围。MVG 不保存 CFI |
| 编译、缓存、提交 | compile、prepare、encode、EncodedRender、RenderedTile | 由宿主管理设备与提交。普通 render 可直接消费列表，复用 CompiledScene 走 prepare 和 encode。取消、丢弃、失败及 GPU 完成遵守 V1 票据规则，不能提前发布 |

### 适配器边界

以下代码属于独立的 EBookMVG 模块。import SwiftMVG 指包含冻结 V1 的未来产品。宿主注入与资源提供者匹配的记录器与文字提取器，适配器返回可按需录制的页面。SwiftEBook 的基础调用方不需要导入 Metal。

```swift
import SwiftEBook
import SwiftMVG

public protocol EBookPageRecording: Sendable {
    func makePage(_ snapshot: any EBookPage) async throws -> any MVGPage
}

public func compilePage(_ snapshot: any EBookPage,
                        adapter: any EBookPageRecording,
                        renderer: any MVGRendering) async throws -> CompiledScene {
    let page = try await adapter.makePage(snapshot)
    let list = try await page.displayList()
    return try await renderer.compile(list)
}
```

1. 布局在自己的隔离域内提取 CTFrame、CTLine 和 CTRun 的不可变数据。CoreTextLayoutAdapter 本身没有 Sendable 要求，不跨任务传递。以页面逻辑点为统一空间，视口裁剪、列及双页偏移进入宿主变换，命中走逆变换。只在一次明确的坐标转换中处理 Core Text 的 Y 轴。
2. 普通页按背景及浮图、选区与高亮、正文及附件、跨栏图、注音搜索结果分段。表格先画背景网格，再画高亮和单元格正文。固定页按原始图层与 SVG、变形后选区、搜索结果顺序。动态层应插入原绘制位置。禁止直接把所有高亮盖在正文上。compilePage 示例只演示静态记录，实际组合按片段复用。
3. 对页面 ID、文档修订、layout、appearance 和 overlay 做发布校验。静态缓存键不含 overlay。选区变化只更新旧范围与新范围的联合脏区。卷页锁定起止快照，取消或重排后丢弃迟到结果。画面、命中映射和无障碍数据同代替换。
4. 区分不可表达效果、资源或字体缺失、预算不足和 GPU 失败。记录原因、页类型和回退次数。无效资源及缺字禁止静默跳过。可恢复故障按 V1 有限重试，取消不触发重试。无法完整呈现时保留上一帧，切换同一布局的完整系统绘制结果。若两条路径都失败则报告错误。

## 5. 迁移次序与验收

每阶段先在原实现上产生基准，再以相同输入执行候选路径。旧路径保留到当前阶段验收通过。阶段一至四以原阅读器为基准，阶段五至六以使用新布局的系统绘制为基准。切换仅影响新会话，不重写书籍、书签或续读数据。

| 阶段 | 变更 | 进入下一阶段的条件 |
| --- | --- | --- |
| 一 | 抽取 PublicationCore、EPUBCore、KindleCore 和文件访问边界 | 正常样本的书脊顺序、元数据、导航目标、资源字节及 CFI 节点定位一致。损坏 ZIP、CRC 错误、受保护内容、越界路径和超限输入得到预期错误。PDF、KF8 解压回归通过 |
| 二 | 接入 KindleKF8、KindleMOBI，抽取共享标记、CSS、章节与缓存 | 对照逻辑文本、计算样式、资源解析和 CFI 往返。并发读取同一章节只解析一次。取消一个请求不影响其他请求，关闭时无悬挂等待者。相同路径替换文件不得命中旧修订 |
| 三 | 抽取 EBookLayout | 同系统、字体、尺寸和配置下逐页比较断行、每个片段的书脊及 UTF-16 边界，要求完全一致。无跳字、重复或空白占位误选。固定页、插图续排和表格命中误差不超过 1 个设备像素 |
| 四 | 宿主接入 SwiftEBook 和 EBookRendering | 原阅读位置、旧书签、高亮笔记和 Handoff 双向往返均恢复相同原文。横竖屏切换、从左页重开、连续滚动、卷页取消和多窗口不串页。EPUB、KF8、MOBI6 及 PDF 共享依赖回归全部通过 |
| 五 | 引入 EBookMVG，按页面能力对照 | 同一页面只布局一次。普通正文、图片和表格样例强制走 MVG，回退不得计为成功。固定版式按能力清单逐项验证。页界与命中不变，无缺字、错色、图层错序或页角漂移。已知不支持的样例必须走预期回退且记录原因 |
| 六 | 性能、内存和上线 | 两平台分别通过下列门槛后才调整对应页面类型的默认路径。未达标类型保留系统绘制。保留宿主开关，可独立撤回 MVG 或包接入 |

### 可重复的验证方案

- **构建**　包落地后以 Swift 6 分别构建 macOS 和 iOS Release，独立客户端仅导入 SwiftEBook 完成读取、分页、命中与定位。另测 EBookRendering 和 EBookMVG。检查无 GPU 的解析路径不创建 Metal 设备。先验证独立包，再运行宿主书库、窗口和原生性能测试。
- **Kindle 专项**　对照 [书库测试](../../Tests/ReaderLibraryTests.swift) 的 checkKF8TextSource、checkNativeKF8Fonts、checkNativeFixedKindle、checkNativeLegacyFixedMOBI 和 checkMOBIPublications。覆盖独立 AZW3、混合 MOBI、传统 MOBI6、三种压缩方式、固定页、嵌入字体、多字节文本、分片边界及目录跳转。无效次头、截断记录、受保护内容和超限输入均应明确失败。混合本只出现一套目录，图片来自正确的记录基址。
- **跨格式一致性**　EPUB、KF8、MOBI6 按版本独立统计。各自与旧实现比对原文、链接、范围与固定坐标往返。在等价的规范化输入、字体、样式和视口下，三种来源应得到相同的断行、选择几何和绘制顺序。不同排版原书不要求页码相等。每种格式都需验证系统和 MVG 后端，缺少任一组不能以其他组代替。
- **样本**　包含 EPUB 2/3、NCX 与导航文档、重复 href、中英混排、竖排、RTL、组合字、连字、Ruby、字体回退、彩色字形、长表格、公式、浮图、跨章续排、SVG 滤镜和固定跨页。保留合成样本与预期定位数据。实书在授权设备本地运行，记录匿名样本 ID、修订、字体与尺寸。缺少设备、书籍或字体应标记未验证。
- **视觉**　同设备、同缩放抓取稳定帧，对照文字区域、细线、颜色、透明边界和逐帧换页。确定性同后端样本像素相同。跨后端按相同色彩空间生成差异图，逐项审查抗锯齿差异，未解释的差异阻止切换。不得仅比较整页平均误差。
- **性能**　Mac 与 iPad 真机分别固定屏幕刷新设置、窗口、系统版本与电源条件。每个样本冷开和热开各至少 30 次，交错运行基准与候选。冷开清除应用级缓存并重启进程，热开保留已解析缓存。计时从发起打开到目标锚点正文及命中可用，封面不计首屏。另记章节解析、分页、字形提取、列表编译、GPU 完成与实际呈现，区分各阶段等待和执行。
- **建议门槛**　各设备、样本和冷热状态分别比较 P50/P95。正文首屏、重排和输入到目标页呈现的 P95 不超过基准的 1.05 倍。连续滚动、快翻及反向翻页各 30 秒，重复三轮，按实际刷新周期统计漏帧率，较基准增加不超过 1 个百分点。进程内存峰值与 GPU 资源峰值分别不超过基准的 1.10 倍且满足宿主预算。基准 GPU 用量为零时仅用事先约定的绝对预算。退出会话后在途请求与资源租约归零，共享池回落至配置上限。以上为待验证的迁移目标。
- **记录和回退**　报告包含版本、设备、样本、路径、成功与跳过数、回退原因、各指标的原始样本和分位数。任何位置丢失、崩溃、错误发布或未授权文件访问都阻止切换。只关闭发生问题的阶段，重新打开后继续使用同一原文锚点。

## 6. 冻结 SwiftEBook 前的决定

1. 以三套真实适配器验证 PublicationSource 的最小能力、资源租约、版本识别和源位置双向映射，再确定哪些包内协议需要对外开放。
2. 从现有应用外观设置逐项推导可序列化配置和布局缓存键，补齐导航、链接、范围选择、无障碍片段与固定跨页的完整公共类型。确定持久化 Locator 的版本和旧数据迁移样本。
3. SwiftEBook 核心协议可先独立冻结。绘制桥冻结前，在 SwiftMVG V1 实现可用后，以真实字体和复杂 SVG 做最小录制验证。若仅靠共享资源提供者无法保留实际字体身份，优先增加可选适配协议。只有跨格式通用且验证必要的能力才提议修改 SwiftMVG。

## 7. 本次设计核查范围

在 arm64 macOS 14 和 iOS 17 目标上用 Swift 6 将第 2 节代码独立编译成声明模块。外部客户端只导入该模块和 Foundation，检查打开、章节读取、分页、命中、锚点往返、选区和关闭的调用签名。第 4 节将系统绘制协议单独编译，MVG 桥另行加入从 SwiftMVG 设计文档提取的冻结声明模块，校验适配协议和编译调用。声明模块仅供验证，正式产品无此额外依赖。

上述检查未执行具体方法，未验证真实文件解析、跨章重排、Core Text 字体映射、Metal 输出或真机性能。第 5 节验收结果应随实现逐阶段记录。
