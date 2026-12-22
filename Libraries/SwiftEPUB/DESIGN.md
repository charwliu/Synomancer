# SwiftEPUB 设计草案

**决策**　先把 EPUB 解析和分页从 Synomancer 提取出来，沿用现有 Core Text 排版和绘制。分页结果稳定后，再用同一份布局对照 SwiftMVG。两次切换分别验收、分别回退。本文提出接口，尚未创建可导入的包或冻结 SwiftEPUB API。

**SwiftMVG 结论**　[SwiftMVG V1](../SwiftMVG/DESIGN.md) 足以描述普通正文的已定位字形、图片、裁剪和分层重放。复杂 SVG 效果、实际字体资源对接、跨章交互和动态图层仍需适配或保留原路径。无需为此修改 V1。当前 [SwiftMVG 产品](../SwiftMVG/README.md) 提供 Scene 和 VectorRenderer，尚不能直接运行本文的 V1 适配器。

## 1. 包与依赖方向

首版面向 Swift 6、macOS 14 和 iOS 17。模块名表示职责，以下每行只列直接依赖。依赖沿箭头方向，禁止反向导入。

```text
Synomancer → SwiftEPUB, EPUBRendering
Synomancer → EPUBMVG, SwiftMVG                    [可选]
SwiftEPUB → EPUBCore, EPUBStyles, EPUBLayout
EPUBRendering → EPUBLayout, EPUBCore
EPUBMVG → SwiftEPUB, EPUBLayout, EPUBCore, SwiftMVG           [可选]
EPUBLayout → EPUBStyles, EPUBCore
EPUBStyles → EPUBCore
EPUBCore → Foundation, zlib, CryptoKit, UniformTypeIdentifiers
```

| Target | 负责 | 边界 |
| --- | --- | --- |
| EPUBCore | OCF/ZIP、容器、OPF、书脊、导航与 NCX、资源引用、字体解混淆、XHTML 节点、CFI 语法和源位置 | 提供只读数据源及限制。无需打开窗口、注册全局字体或初始化 GPU |
| EPUBStyles | CSS 解析、层叠、继承、字体声明、样式化章节 | 解析引用时只使用 Core 提供的资源。与视口相关的计算延迟至布局 |
| EPUBLayout | Core Text、Core Graphics、ImageIO，断行、分栏、Ruby、表格、Flex/Grid、公式、固定页和跨章续排 | 同时产出源范围、几何、阅读顺序与包内绘制片段。负责书内跨页配对规则，不决定窗口状态 |
| EPUBRendering | 将片段按现有顺序画入宿主提供的 CGContext | 保留系统绘制作为基准。同步使用上下文，禁止跨并发域持有 |
| EPUBMVG | 将相同片段及资源快照录为 MVGPage，报告不可表示的效果 | 不重复断行，不持有设备队列、窗口或阅读进度 |
| SwiftEPUB | 打开文档、管理章节任务、缓存和会话生命周期 | 仅暴露稳定的值与协议。避免把每个内部节点变成公共 API |

SwiftPM 提供可单独依赖的 EPUBCore、组合产品 SwiftEPUB 和两个绘制产品。SwiftEPUB 对外用显式类型别名或包装暴露下层类型，不依赖隐式再导出。包内绘制片段通过 package 可见性共享。跨绘制模块传递同一 EPUBLayout 页面类型，禁止复制两份布局模型。EPUBMVG 在第五阶段才增加对相邻本地包的依赖。分 Target 可隔离编译和链接，但 SwiftPM 仍需解析清单中的本地包路径。若要单独分发且完全不解析 SwiftMVG，应另建桥接包，并先为片段访问定义稳定的公开协议。

**宿主所有权**　[ReaderEPUBSession](../../Applications/Synomancer/Reader/ReaderEPUBSession.swift) 持有书库身份、文件授权、同步、Handoff、AI、朗读、搜索索引、标记持久化和阅读历史。[ReaderEPUBPageView](../../Applications/Synomancer/Reader/ReaderEPUBPageView.swift) 与阅读窗口处理手势、视口变换、单双页选择、卷页、页眉及书签按钮。包输出正文、链接、书签叶位置、无障碍语义和选择几何。宿主决定呈现、保存和交互，不能把 SwiftUI、SwiftData、ReaderBook 或应用主题传入包内。

### 现有共享依赖的拆法

- [ReaderEPUBPackage](../../Applications/Synomancer/Reader/ReaderEPUBPackage.swift) 中的 openReflow、openKindle 留在宿主。将 ReaderReflowPublication 拆成资源读取、章节来源及可选固定跨页能力。书脊和资源类型脱离 ReaderEPUBPackage 嵌套定义。公共章节输入支持已重建的 XHTML 和源映射，保留 Kindle 字节偏移与原始位置。KF8、MOBI6 经外部适配器使用共享样式与布局，不伪造 EPUB CFI。
- [ReaderEPUBArchive](../../Applications/Synomancer/Reader/ReaderEPUBArchive.swift) 中的 ReaderDeflate 同时供 PDF 文本层和 KF8 使用。先将通用解压下沉到无格式依赖的共享模块或保留各消费者的薄 zlib 封装，禁止 PDF 导入 EPUBLayout。OCF 路径与校验留在 EPUBCore。
- [ReaderEPUBLayout](../../Applications/Synomancer/Reader/ReaderEPUBLayout.swift) 中的 ReaderWebAppearance 转成纯值配置，ReaderTextMark 转成按源范围描述的装饰，ReaderPagePoint 转成页内坐标。针对具体出版物类型的分支改为能力查询。保留固定页放大、章节从左页起排、跨章插图和区域聚焦等输入。移除具体类型检查前逐条建立等价样例。
- [章节加载器](../../Applications/Synomancer/Reader/ReaderEPUBChapterLoader.swift) 的去重语义下沉至文档会话。应用的主线程只处理状态发布。编译脚本按文件名直接收录 Reader 源文件，迁移时同步更新 [书库测试](../../Tests/run-reader-library-tests.sh) 和 [性能测试](../../Tests/run-reader-native-performance.py)，避免同一类型既链接包又编译源码。

## 2. 公开调用契约

以下 Swift 代码是可单独检查的最小协议草案，按产品边界展示。正式实现由 SwiftEPUB 提供遵循 EPUBOpening 的默认入口 EPUBDocument。宿主可注入其他实现。节选只覆盖打开、按需读取、定位和分页，未列全样式选项或内部布局结构。

```swift
import Foundation
import CoreGraphics

public enum EPUBError: Error, Sendable {
    case invalidArchive, invalidPackage, protectedBook, resourceLimit
    case missingResource, invalidIndex, invalidConfiguration, invalidLocator
    case staleRevision, closed, unsupportedFeature
}

public enum EPUBAffinity: Sendable { case upstream, downstream }

public enum EPUBLocation: Sendable {
    case text(spine: Int, utf16: Int, affinity: EPUBAffinity)
    case fixed(spine: Int, normalized: CGPoint)
}

public struct EPUBSpan: Sendable {
    public let spine: Int
    public let utf16: Range<Int>
    public init(spine: Int, utf16: Range<Int>) {
        self.spine = spine
        self.utf16 = utf16
    }
}

public struct EPUBLocator: Codable, Hashable, Sendable {
    public let revision: String
    public let href: String
    public let spine: Int
    public let cfi: String?
    public let fragment: String?
    public let utf16: Int?
    public let downstream: Bool?
    public let normalized: CGPoint?
}

public struct EPUBConfiguration: Sendable {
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

public protocol EPUBPage: Sendable {
    var id: UUID { get }
    var bounds: CGRect { get }
    var spans: [EPUBSpan] { get }
    func hitTest(_ point: CGPoint) -> EPUBLocation?
    func selectionRects(for span: EPUBSpan) -> [CGRect]
}

public protocol EPUBPagination: Sendable {
    var id: UUID { get }
    var pageCount: Int { get }
    func page(at index: Int) throws -> any EPUBPage
    func pageIndex(containing location: EPUBLocation) -> Int?
}

public protocol EPUBChapter: Sendable {
    var spineIndex: Int { get }
    var logicalText: String { get }
    func paginate(_ configuration: EPUBConfiguration) async throws -> any EPUBPagination
}

public struct EPUBNavigationEntry: Sendable {
    public let title: String
    public let href: String
    public let children: [EPUBNavigationEntry]
    public init(title: String, href: String, children: [EPUBNavigationEntry] = []) {
        self.title = title
        self.href = href
        self.children = children
    }
}

public protocol EPUBPublication: Sendable {
    var revision: String { get }
    var title: String? { get }
    var spineCount: Int { get }
    func navigation() async throws -> [EPUBNavigationEntry]
    func chapter(at index: Int) async throws -> any EPUBChapter
    func locator(for location: EPUBLocation) async throws -> EPUBLocator
    func resolve(_ locator: EPUBLocator) async throws -> EPUBLocation
    func resolve(href: String, from spine: Int) async throws -> EPUBLocation
    func close() async
}

public protocol EPUBOpening {
    static func open(_ file: URL) async throws -> any EPUBPublication
}
```

其余产品的最小入口按下表约束，具体类型在对应阶段单独评审。

| 产品 | 拟公开入口 | 调用约束 |
| --- | --- | --- |
| EPUBCore | `EPUBContainer.open(_:) async throws -> EPUBContainer`、`data(for:limit:) async throws -> Data`、`close() async` | 暴露只读元数据、书脊和受限资源引用。资源引用由当前容器解析并校验，不接受任意系统路径 |
| SwiftEPUB | `EPUBDocument.open(_:) async throws -> any EPUBPublication` | 默认实现复用 EPUBCore。只需元数据时直接打开容器，不初始化布局 |
| EPUBRendering | `draw(_:in:) throws` | 输入 any EPUBPage 和 CGContext。调用前由宿主将上下文设为逻辑页坐标，绘制器保存并恢复图形状态，包括异常退出 |
| EPUBMVG | `EPUBPageRecording.makePage(_:) async throws -> any MVGPage` | 输入与系统路径相同的页面，返回对该代资源的稳定引用，调用示例见第 4 节 |

**构造规则**　索引从零开始。EPUBLocator 由文档签发或从存储解码，解码后仍需校验。导航节点可由外部适配器构造，解析相对链接时需保留来源文档路径。协议用于表达调用边界，独立实现不能假定任意 EPUBPage 都包含包内绘制片段。绘制器收到外部页面须检查支持的片段提供能力，缺失时抛 unsupportedFeature。

**分页语义**　open 只索引必要目录及包元数据。章节按需解码。viewport 为扣除应用界面后的完整阅读区域，使用逻辑点，列数为 1 或 2。拒绝非有限值、非正尺寸和字号、负行距及越界章节。pageCount 仅属于这次章节布局，允许为零，无全书计算前置条件。布局可有限读取相邻章节以完成续排，不得回溯全书。相邻分页由同一会话记录已消费的前缀和配对，按阅读顺序枚举时每个片段只出现一次。直接跳转也能还原所属页面，重新打开时允许指定当前章节从左页起排。

**定位语义**　文本使用章节逻辑字符串的 UTF-16 半开区间。保留 [CFI](../../Applications/Synomancer/Reader/ReaderEPUBCFI.swift) 所需的原始节点、空白折叠、断字符、附件和排版偏移映射。插入点按亲和性落在有效字素边界。一个页面可有零到多个不同章节的 span，同一章节允许不连续片段。固定页归一化坐标相对固有页面，左上为原点，取值 0 到 1。视觉缩放不改锚点。链接、图片、注音和脚注另外提供有序命中目标，不能仅凭矩形恢复语义。

**恢复规则**　宿主以书籍标识隔离 Locator。先核对修订及书脊条目，再按可验证 CFI、片段 ID、同修订逻辑位置或固定页坐标恢复。重复 href 需用书脊序号消歧。修订变化时禁止直接复用数字偏移，需显式重新锚定并生成新 Locator，失败返回 staleRevision。旧书签与 Handoff 数据通过双向适配读取，保留未解析原值，不自动覆盖或重置到首页。

## 3. 生命周期和资源预算

- open 使用宿主已授权的本地文件，宿主维持访问至 close 返回。修订键覆盖内容变化，路径或文件名不能作为唯一键。禁止跨文档复用可变解析器、字体作用域和缓存条目。
- 延续 OCF 现有限制，最多 20,000 条目、单资源 48 MiB、累计声明展开量 1,536 MiB。读取再校验实际长度、CRC、路径和调用方上限，防止目录越界、循环引用和超额解压。解码像素、字体、样式递归和缓存字节另设上限。默认不执行脚本、不联网、不跟随包外文件引用。外部链接仅交给宿主确认。
- 按文档修订、书脊条目和解析选项合并同一章节的并发请求。取消一个等待者只结束其自身，最后一个退出才取消无其他消费者的工作。close 幂等，阻止新读取，取消在途任务，等待读取结束并释放文件。取消抛 CancellationError，关闭后新调用抛 closed。已发布的不可变页面可继续命中和绘制，必须提前持有需要的数据或独立资源租约。
- 章节布局键包括解析版本、视口、字号、字体回退度量、写作方向、行距、边距、列数、左页起章、续排边界和图片尺寸代次。图片从 pending 变成 measured 后按锚点重新布局。仅改色更新 appearance，选区与朗读仅更新 overlay。若主题影响度量则提升 layout。连续滚动的视口平移只改变呈现请求。
- CPU 章节、解码图片和绘制列表分别按实际字节与最近使用情况淘汰，优先保留当前页和动画持有页。GPU 预算由宿主与 SwiftMVG 统一记账。低内存先取消预取、释放未引用资源，再缩小工作集，禁止回收 GPU 尚在读取的资源。

## 4. SwiftMVG V1 适配核查

核查基线为 [冻结声明](../SwiftMVG/DESIGN.md) 的第 2 至 5 节与第 7 节。第 6 节的 ReaderPageSnapshot 是宿主示例。下表判断接口表达能力，不代表现有代码已具备相应后端。

| EPUB 场景 | V1 对应能力 | 对接结论与处理 |
| --- | --- | --- |
| 按需章节、双页、连续滚动 | MVGPage.bounds、displayList()，RenderOptions 的页面到像素变换和区域 | 单页即可接入。MVGDocument 要求已知页数，仅用于已完成的稳定分页。双页分别取页，宿主原子提交同代组合 |
| 正文、竖排、双向文字、注音、路径文字 | CoreTextLayoutAdapter.extract、GlyphRun、drawGlyphs | 保留 CTLine 的断行和实际字体。字号、逐字变换、行原点与坐标翻转各应用一次。按 run 分配画刷，装饰线单独绘制。不能将 TextLayoutEngine 当作 EPUB 分页器 |
| 内嵌字体、系统回退、彩色字形 | FontProvider.register/resolve、MVGResources.outline/bitmap | 需共享字体作用域。公开接口没有直接从任意 CTFont 取得 FontID 的保证。提取器与资源提供者必须共用实际字体映射，验证字体面、可变轴、合成样式和位图。不能只按字体名重建 |
| 图片、渐变、表格、普通固定页 | ImageID、drawImage、Brush、clip、concat、draw(child) | 可表达基础操作。按布局片段顺序记录，优先复用子列表。finish 前固定资源，不能在同步资源回调中等待异步读取 |
| SVG 图层、蒙版、滤镜和 CSS 阴影 | LayerOptions、MaskID、线性和径向等画刷 | 可表达的混合与蒙版需核对色彩及组语义。V1 没有通用滤镜图，也不能直接描述任意双圆焦点渐变。可隔离且分辨率足够时先离屏生成图片，涉及背景采样或无法保证等价时整页使用系统路径 |
| 跨章续排、选区、朗读和无障碍 | GlyphCluster、CaretStop、run ID，宿主自有交互映射 | 单一 chapterID 和范围无法表达续排。每个片段保存书脊条目、源范围、变换、裁剪、插入点和文档阅读顺序。纯图片页不制造文字范围。MVG 不保存 CFI |
| 编译、缓存、提交 | compile、prepare、encode、EncodedRender、RenderedTile | 由宿主管理设备与提交。普通 render 可直接消费列表，复用 CompiledScene 走 prepare 和 encode。取消、丢弃、失败及 GPU 完成遵守 V1 票据规则，不能提前发布 |

### 适配器边界

以下代码属于独立的 EPUBMVG 模块。import SwiftMVG 指包含冻结 V1 的未来产品。宿主注入与资源提供者匹配的记录器与文字提取器，适配器返回可按需录制的页面。SwiftEPUB 的基础调用方不需要导入 Metal。

```swift
import SwiftEPUB
import SwiftMVG

public protocol EPUBPageRecording: Sendable {
    func makePage(_ snapshot: any EPUBPage) async throws -> any MVGPage
}

public func compilePage(_ snapshot: any EPUBPage,
                        adapter: any EPUBPageRecording,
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
| 一 | 抽取 EPUBCore 和文件访问边界 | 正常样本的书脊顺序、元数据、导航目标、资源字节及 CFI 节点定位一致。损坏 ZIP、CRC 错误、受保护内容、越界路径和超限输入得到预期错误。PDF、KF8 解压回归通过 |
| 二 | 抽取 XHTML、CSS、章节与缓存 | 对照逻辑文本、计算样式、资源解析和 CFI 往返。并发读取同一章节只解析一次。取消一个请求不影响其他请求，关闭时无悬挂等待者。相同路径替换文件不得命中旧修订 |
| 三 | 抽取 EPUBLayout | 同系统、字体、尺寸和配置下逐页比较断行、每个片段的书脊及 UTF-16 边界，要求完全一致。无跳字、重复或空白占位误选。固定页、插图续排和表格命中误差不超过 1 个设备像素 |
| 四 | 宿主接入 SwiftEPUB 和 EPUBRendering | 原阅读位置、旧书签、高亮笔记和 Handoff 双向往返均恢复相同原文。横竖屏切换、从左页重开、连续滚动、卷页取消和多窗口不串页。EPUB、KF8、MOBI6 及 PDF 共享依赖回归全部通过 |
| 五 | 引入 EPUBMVG，按页面能力对照 | 同一页面只布局一次。普通正文、图片和表格样例强制走 MVG，回退不得计为成功。固定版式按能力清单逐项验证。页界与命中不变，无缺字、错色、图层错序或页角漂移。已知不支持的样例必须走预期回退且记录原因 |
| 六 | 性能、内存和上线 | 两平台分别通过下列门槛后才调整对应页面类型的默认路径。未达标类型保留系统绘制。保留宿主开关，可独立撤回 MVG 或包接入 |

### 可重复的验证方案

- **构建**　包落地后以 Swift 6 分别构建 macOS 和 iOS Release，独立客户端仅导入 SwiftEPUB 完成读取、分页、命中与定位。另测 EPUBRendering 和 EPUBMVG。检查无 GPU 的解析路径不创建 Metal 设备。先验证独立包，再运行宿主书库、窗口和原生性能测试。
- **样本**　包含 EPUB 2/3、NCX 与导航文档、重复 href、中英混排、竖排、RTL、组合字、连字、Ruby、字体回退、彩色字形、长表格、公式、浮图、跨章续排、SVG 滤镜和固定跨页。保留合成样本与预期定位数据。实书在授权设备本地运行，记录匿名样本 ID、修订、字体与尺寸。缺少设备、书籍或字体应标记未验证。
- **视觉**　同设备、同缩放抓取稳定帧，对照文字区域、细线、颜色、透明边界和逐帧换页。确定性同后端样本像素相同。跨后端按相同色彩空间生成差异图，逐项审查抗锯齿差异，未解释的差异阻止切换。不得仅比较整页平均误差。
- **性能**　Mac 与 iPad 真机分别固定屏幕刷新设置、窗口、系统版本与电源条件。每个样本冷开和热开各至少 30 次，交错运行基准与候选。冷开清除应用级缓存并重启进程，热开保留已解析缓存。计时从发起打开到目标锚点正文及命中可用，封面不计首屏。另记章节解析、分页、字形提取、列表编译、GPU 完成与实际呈现，区分各阶段等待和执行。
- **建议门槛**　各设备、样本和冷热状态分别比较 P50/P95。正文首屏、重排和输入到目标页呈现的 P95 不超过基准的 1.05 倍。连续滚动、快翻及反向翻页各 30 秒，重复三轮，按实际刷新周期统计漏帧率，较基准增加不超过 1 个百分点。进程内存峰值与 GPU 资源峰值分别不超过基准的 1.10 倍且满足宿主预算。基准 GPU 用量为零时仅用事先约定的绝对预算。退出会话后在途请求与资源租约归零，共享池回落至配置上限。以上为待验证的迁移目标。
- **记录和回退**　报告包含版本、设备、样本、路径、成功与跳过数、回退原因、各指标的原始样本和分位数。任何位置丢失、崩溃、错误发布或未授权文件访问都阻止切换。只关闭发生问题的阶段，重新打开后继续使用同一原文锚点。

## 6. 冻结 SwiftEPUB 前的决定

1. 为 Kindle 适配器补齐对外章节输入、原始字节映射和资源读取协议，确保外部模块可构造并实际复用布局。
2. 从现有应用外观设置逐项推导可序列化配置和布局缓存键，补齐导航、链接、范围选择、无障碍片段与固定跨页的完整公共类型。确定持久化 Locator 的版本和旧数据迁移样本。
3. SwiftEPUB 核心协议可先独立冻结。绘制桥冻结前，在 SwiftMVG V1 实现可用后，以真实字体和复杂 SVG 做最小录制验证。若仅靠共享资源提供者无法保留实际字体身份，优先增加可选适配协议。只有跨格式通用且验证必要的能力才提议修改 SwiftMVG。

## 7. 本次设计核查范围

在 arm64 macOS 14 和 iOS 17 目标上用 Swift 6 将第 2 节代码独立编译成声明模块。外部客户端只导入该模块和 Foundation，检查打开、章节读取、分页、命中、锚点往返、选区和关闭的调用签名。第 4 节另行加入从 SwiftMVG 设计文档提取的冻结声明模块，校验适配协议和编译调用。声明模块仅供验证，正式产品无此额外依赖。

上述检查未执行具体方法，未验证真实文件解析、跨章重排、Core Text 字体映射、Metal 输出或真机性能。第 5 节验收结果应随实现逐阶段记录。
