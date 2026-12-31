# EBook · 共享核心设计

> 当前 EPUB 阅读器统一使用 HarfBuzz，默认 Metal，可切换 Core Graphics。下文双排版后端的实测数据仅记录历史版本，当前产品与验证命令见 [README](README.md)。

**首版接口**　声明范围、验证命令及模块指纹见[九包接口契约](../GraphicsContracts.md)。

**目标**　直接采用 [共享文本与定位接口](#冻结接口)。统一 TextRange、TextAffinity、TextMapping 和文本绘制对象。保留 EPUB、Kindle 格式自身的原文坐标与已有用户数据。

**屏幕呈现**　[EPUB 与 PDF 共享 Metal 呈现](../MVG/DESIGN.md#shared-metal-presentation) 记录统一的三缓冲直接合成、页面请求、缓存预算、失效规则和双端 Release 实书验证。

## 从原件到书页

打开原件后，会话固定出版物身份、修订和资源域。格式前端选择书脊与正文分支，按需提供标记树、原文坐标和资源。样式层在原树上完成层叠，布局层再把可见内容投影成带来源的段落、内嵌对象及固定页。两个分支在页面片段处汇合。输出同时包含绘制顺序、文字映射与交互几何。翻页只改变可见组合，重排才会重建页界。

例如向右页续排下一章时，两章的资源都可能叫 `images/cover.jpg`。各片段按所属章节解析引用，以书包身份和规范化地址查找字节。命中先从显示槽逆变换到叶，再落到片段和所属章。保存的是章内原文锚点。换字号重开时先恢复该锚点，再用新页界组装双页。朗读、选区与搜索都沿用这条映射链。

**阅读导航**　[模块依赖](#模块依赖) · [冻结接口](#冻结接口) · [缓存与发布](#缓存调度与发布) · [行为规范](#行为规范) · [实施进展](#实施进展)

## 模块依赖

以下按模块列出迁移目标。当前 [包清单](Package.swift) 中 EBookStyles 和 EBookLayout 直接依赖 SwiftMathCore 和 CSS。EBookLayout 通过 GraphicsCoreHB 排版，使用 GraphicsCore、GraphicsCoreCG 和 SVG 将书内图形转换为场景，EBookSystemRenderer 已接入 MVGCG，详见[书内 SVG](#书内-svg)。[CSS 第三阶段](../CSS/DESIGN.md) 统一解析颜色、数值、声明、媒体查询和选择器，负责规则匹配、排序、语言范围与自定义属性展开。EBookStyles 通过原文 CFI 提供可见和隐藏节点、实例根及作者 URL，保留书内导入、资源授权、属性校验、简写扩展及布局特有的继承处理。布局层复用 CSS 的背景、圆角、边框、字体和文字装饰简写、字体特性解析与渐变色标分配。逻辑位置按阅读方向校验，平台颜色、原生字体、度量和绘制策略留在适配层。MathML 仍由 EBookStyles 解析。待公式解析迁入 SwiftMath 后，由布局层提交原文范围。详见[共用颜色、几何和平台转换](../GraphicsCore/DESIGN.md)。

| Target | 共享依赖 | 交接边界 |
| --- | --- | --- |
| EBook | GraphicsCore、SVG、SwiftMath | 公开会话、布局和页面输入 |
| PublicationCore | GraphicsCore | 使用共享位置、范围和亲和性，不持有设备 |
| EBookStyles | CSS、GraphicsCore | 以原始标记树提供元素视图，注入阅读偏好、样式来源和书内资源。通用解析与层叠交给 [CSS](../CSS/DESIGN.md) |
| EBookLayout | GraphicsCore、GraphicsCoreCG、GraphicsCoreHB、CSS、SVG、SwiftMathCore | 提供百分比基准、字体服务、书页及内嵌视口。保留分栏、表格冲突、分页和原文定位。保存 [SVGScene](../SVG/DESIGN.md) 及节点到出版物的映射 |
| EBookRendering | EBook | 协调整组页面请求和取消，不导入具体后端 |
| EBookSystemRenderer | EBook、EBookRendering、MathSystemRenderer、MVGCG、GraphicsCore、GraphicsCoreCG、GraphicsCoreHB | 按片段次序同步绘制，共用平台转换，保持上下文所有权 |
| EBookRenderer | EBook、EBookRendering、MathMVGRenderer、SVG、GraphicsCore、MVG、MVGPresentation、SVGRenderer | 将相同场景交给 MVG 录制，禁止重新解析或重新塑形 |

PublicationCore 与格式解码器不导入绘制后端。EBookRendering 协调整组绘制。排版通过 GraphicsCoreHB 读取字形和度量，平台几何转换通过 GraphicsCoreCG 完成。场景不得反向持有会话、书包或排版器。

## 共享字体与文字接入

- **打开与匹配**　通过 HBSystemFonts 选择系统字面并载入书内字体，供正文、固定页和书内 SVG 共享。EBookStyles 将 CSS 字体规则与原始资源来源传给布局服务。宿主校验书包权限、解混淆及字节预算后按面加载，禁止全局注册。字体回退按字素匹配后按字面分段。私有字体在不同书中即使同名也不得互换。
- **排版与提取**　EBookLayout 继续控制段落、分页、Ruby、双向顺序、[竖排与原文映射](#文字与注音)。从 HBLine 的 TextBlob 读取共享 GlyphRun，保留簇、行原点及命中数据，完整布局域内冻结字体。包内绘制片段组合 TextBlob 与 Paint。不同画刷沿原有绘制边界分段，不能拆散连字或重塑文本。CSS 文本装饰和书内高亮仍按原层次插入。
- **绘制**　直接向系统后端与 MVG 交付共享 TextBlob 和 `GraphicsCore.Paint`。书内 SVG 场景使用 `GraphicsCore.Gradient`，布局层无需构造设备色带。后端切换复用布局。
- **失效与释放**　切换字体、轴、语言、字号或实际回退面时，重新计算受影响的行和后续分页。单改前景色复用定位，描边改变时复核墨迹边界与命中。未改变原文的样式切换不改写 CFI、批注和续读数据。会话关闭后已发布快照保留字体租约，最后一帧完成再回收。先双路径对照字形、页界、命中、颜色和资源释放，再按页面类型启用。

EBook 组合 PublicationCore、EPUBCore、KindleCore、KindleKF8、KindleMOBI、EBookStyles 和 EBookLayout。格式解码器只向下读取受限书包资源。系统绘制和 MVG 绘制各自依赖 EBook，EBookRendering 仅依赖 EBook，后端由客户端注入。格式、布局和系统产品不导入 Metal 或 MVG。宿主持有文件授权、同步、持久化、主题与窗口。EBook 管理会话、缓存、布局和命中。

## 文字消费

[SwiftTextEBook](../SwiftText/DESIGN.md) 按书脊获取逻辑正文及来源投影。出版物层以书脊索引、资源版本和正文范围定位，按元素继承语言和显式样式。排除不可见节点，公式使用 MathBox.expression.accessibleText，替代文字整体回指原式。书页重排不改变正文身份。出版物层不依赖消费者。

## 冻结接口

本节规定文本、命中与绘制输入。所有调用方直接依赖[共享核心](../GraphicsCore/DESIGN.md)。出版物层负责文档身份和原文投影，排版层生成 TextBlob，系统与 [MVG](../MVG/DESIGN.md#冻结接口) 后端使用同一份结果。运行时源码接口与磁盘记录分开版本化。

```swift
// Module: EBook
import GraphicsCore
import SVG
import SwiftMath

public struct EBookSpan: Sendable {
    public let spine: Int
    public let range: GraphicsCore.TextRange
    public init(spine: Int, range: GraphicsCore.TextRange) throws { fatalError() }
}
public enum EBookLocation: Sendable {
    case text(point: EBookSpan, affinity: TextAffinity)
    case fixed(spine: Int, normalized: Point2D)
}
public struct EBookSelection: Sendable {
    public let spans: [EBookSpan]
    public init(spans: [EBookSpan]) throws { fatalError() }
}
public struct EBookTextFragment: Sendable {
    public let text: TextBlob
    public let paint: Paint
    public let geometry: any TextGeometry
    public let toPage: Affine2D
    public init(text: TextBlob, paint: Paint, geometry: any TextGeometry, toPage: Affine2D) throws { fatalError() }
}
public enum ReadingHit: Sendable {
    case text(EBookLocation)
    case link(String)
    case note(BookLocator)
    case attachment(String)
}
public protocol EBookTextProjection: Sendable {
    var projections: [TextProjection] { get }
    func selection(_ selection: EBookSelection) throws -> [TextSelectionGeometry]
    func logicalRanges(for layoutRange: GraphicsCore.TextRange) throws -> [EBookSpan]
    func layoutRanges(for span: EBookSpan) throws -> [GraphicsCore.TextRange]
    func hitTest(_ pagePoint: Point2D) throws -> ReadingHit?
}
public enum EBookError: Error {
    case invalidPublication, unsupported, protectedContent, invalidLocation, staleRevision
    case ambiguousAnchor, missingResource, budgetExceeded, closed, invalidLayout
}
public enum BookFormat: String, Codable, Sendable { case epub, kf8, mobi6 }
public enum BookAnchor: Codable, Sendable {
    case epub(cfi: String)
    case kf8(fragment: Int, byte: Int)
    case mobi6(filepos: Int)
}
public enum StoredPosition: Codable, Sendable {
    case text(utf8: Int, downstream: Bool)
    case fixed(x: Double, y: Double)
}
public struct BookLocator: Codable, Sendable {
    public let schemaVersion: Int
    public let publication, revision, spineID: String
    public let format: BookFormat
    public let position: StoredPosition
    public let anchor: BookAnchor?
    public let quote: String?
}
public struct SavedSelection: Codable, Sendable {
    public let start, end: BookLocator
    public init(start: BookLocator, end: BookLocator) throws { fatalError() }
}
public protocol BookSource: Sendable {
    var identity: String { get }
    var revision: String { get }
    var byteCount: Int { get }
    func read(_ range: Range<Int>) async throws -> [UInt8]
}
public struct ReadingLayout: Sendable {
    public let viewport: Size2D
    public let columns: Int
    public let font: FontRequest
    public let styleRevision: UInt64
    public init(viewport: Size2D, columns: Int, font: FontRequest, styleRevision: UInt64) throws { fatalError() }
}
public struct BookChapter: Sendable {
    public let id, title: String
    public let fixed: Bool
}
public struct BookNavigation: Sendable {
    public let title: String
    public let location: BookLocator
    public let children: [BookNavigation]
}
public enum PageContent: Sendable {
    case text(EBookTextFragment)
    case image(ImageID, Rect2D)
    case vector(SVGScene, Affine2D)
    case formula(MathBox, Affine2D)
    case path([PathElement2D], Paint)
    case push(Affine2D, clip: Rect2D?)
    case pop
}
public struct BookPage: Sendable {
    public let bounds: Rect2D
    public let content: [PageContent]
    public let placements: [UInt64]
    public let spans: [EBookSpan]
    public let projection: any EBookTextProjection
    public let resources: ResourceTable
}
public struct PageSpread: Sendable {
    public let pages: [BookPage]
    public let bounds: Rect2D
    public let pageToSpread: [Affine2D]
    public let generation: UInt64
    public let previous, next: BookLocator?
    public let overlayRevision: UInt64
}
public actor BookSession {
    private init() {}
    public static func open(_ source: any BookSource, maxResidentBytes: Int) async throws -> BookSession { fatalError() }
    public var identity: String { fatalError() }
    public var revision: String { fatalError() }
    public var chapters: [BookChapter] { fatalError() }
    public var navigation: [BookNavigation] { fatalError() }
    public func text(in spine: Int) async throws -> TextIndexMap { fatalError() }
    public func projections(in spine: Int) async throws -> [TextProjection] { fatalError() }
    public func locate(_ point: EBookLocation) throws -> BookLocator { fatalError() }
    public func resolve(_ locator: BookLocator) async throws -> EBookLocation { fatalError() }
    public func restore(_ selection: SavedSelection) async throws -> EBookSelection { fatalError() }
    public func display(at locator: BookLocator?, layout: ReadingLayout,
        highlights: [EBookSelection], overlayRevision: UInt64) async throws -> PageSpread { fatalError() }
    public func search(_ query: String) async throws -> [SavedSelection] { fatalError() }
    public func close() { fatalError() }
}
```

### 会话与渲染约定

- 只读源由宿主授权，identity 区分出版物，revision 绑定不可变字节。越界、短读、压缩炸弹、加密保护和解析失败不能提交部分结果。混合 Kindle 只选择一个分支。打开先建立书脊与导航，按请求解析和分页。缓存按修订、资源、排版和可见性分层。内存上限包含解码、页面及未释放租约，超限先逐出可回收项，仍不足报 budgetExceeded。共享任务只有最后一位订阅者离开才取消。close 幂等，取消未完成任务，拒绝新请求，已发布快照可重放。
- identity、revision 取自当前只读源。chapters 与书脊一一对应。projections 按原始资源分别投影到 text(in:) 的同一逻辑域，禁止跨缓存代次拼接。
- nil 定位到书首。每次 display 取得单调代次，按阅读序交付一或两叶。pageToSpread 与 pages 长度相等，命中按逆变换定位。重排前保存逻辑锚点，再以新视口恢复；正文、图片、装饰、选区及叠层按 content 次序绘制。placements 与 content 等长，每项标识一次放置，在同一文档修订内未变放置保持稳定。overlayRevision 独立更新，不能改变页界。仅当前代次与叠层均匹配时原子发布。previous、next 在书界为 nil，不依赖全书预分页。
- 格式层将可寻址的解码范围交给 TextProjection。书脊映射多对多，附件按几何独立命中。页面几何返回片段内真实插入点及旋转轮廓，发布文字与几何必须绑定同一 TextMapping。搜索结果按逻辑阅读顺序返回。空查询不产生匹配。

### 后端产品

```swift
// Module: EBookRendering
import EBook

public enum DrawingFailure: Error { case unsupported, capacity, device, invalidSnapshot }
public protocol SpreadBackend: Sendable {
    associatedtype Output: Sendable
    func render(_ spread: PageSpread) async throws -> Output
}
public enum RenderChoice<Primary: Sendable, Secondary: Sendable>: Sendable {
    case primary(Primary)
    case secondary(Secondary, DrawingFailure)
}
public enum SpreadRenderer {
    public static func render<A: SpreadBackend, B: SpreadBackend>(_ spread: PageSpread,
        primary: A, secondary: B) async throws -> RenderChoice<A.Output, B.Output> { fatalError() }
}
```

```swift
// Module: EBookSystemRenderer
import EBook
import EBookRendering
import GraphicsCore
import CoreGraphics
import MathSystemRenderer

public struct SystemBackend: SpreadBackend {
    public init(scale: Double, maxBytes: Int) throws { fatalError() }
    public func draw(_ spread: PageSpread, in context: CGContext) throws { fatalError() }
    public func render(_ spread: PageSpread) async throws -> ImageResource { fatalError() }
}
```

```swift
// Module: EBookRenderer
import EBook
import EBookRendering
import GraphicsCore
import MVG
import SVGRenderer
import MathMVGRenderer

public struct VectorBackend: SpreadBackend {
    public init(renderer: MVGRenderer, request: RenderRequest) { fatalError() }
    public func record(_ spread: PageSpread) throws -> CompiledInput { fatalError() }
    public func render(_ spread: PageSpread) async throws -> RenderedTile { fatalError() }
}
public struct CompiledInput: Sendable {
    public let pages: [DisplayList]
    public let spread: DisplayList
}
```

阅读页使用 `EBookMetalSurface` 输出的不可变纹理。macOS 和 iPad 与 PDF 共用 [MVGPresentation 的三缓冲直接合成](../MVG/DESIGN.md#shared-metal-presentation)。正文、已合成的高亮和动画补丁按画序覆盖，视口外的补丁不提交。挂载和视口变化按需更新，重挂载拒绝旧回调。缺少纹理或呈现失败仍可显示已有位图。

**分页正文的快照前查询**　按不可变章节布局作用域、章内页号、完整页框和输出比例查询现有纹理。仅允许静态单页或同一布局的静态双页正文命中。可见命中推进代次并更新最近使用顺序，预取查询不改变顺序或可见代次。布局实例变化后即使章号和页号相同也要重新构建。命中前不保留另一份快照。选区、批注、链接交互、图片、表格、动画及跨章组合页仍走原有核验。章末使用已排版的下一章入口；首栏由上章承接时不能再独立请求该栏。

独立 Release 宿主用 `earlyLookup` 与普通查询交替各运行五轮，按 0、1、2、1、0 顺序取正文页。下表取每本书十个倒翻样本的中位数，单位 ms。准备时间从创建页面上下文前到快照准备好或提前查到纹理，呈现时间从同一起点到首个有效的 presentedTime。没有计入物理输入事件与 SwiftUI 传播。

| 设备与正文 | 准备，原路径 → 提前查找 | 呈现，原路径 → 提前查找 |
| --- | ---: | ---: |
| Mac 英文 | 1.031 → 0.017 | 23.855 → 23.456 |
| Mac 中文 | 0.950 → 0.013 | 23.484 → 23.392 |
| iPad Pro M5 英文 | 1.196 → 0.012 | 23.983 → 23.194 |
| iPad Pro M5 中文 | 0.860 → 0.019 | 23.352 → 23.455 |

两端英文第 3 页含插图，提前查找组的准备中位数仍为 9.35 和 10.02 ms。首次提交时间戳为零的启动次数分别为 Mac 10/10、iPad 9/10（提前查找组），均由重试恢复。每组另跑独立补丁读回，对比整张 5,242,880 字节 BGRA 和前一版的图像摘要。静态命中的 CPU 收益不能直接换算为等量上屏收益。

**独立分页与双页呈现**　重排 EPUB 以线性章为断行单元，按阅读方向把连续的实体页组成双页。章末只有一栏时，下一章的第一栏由前一章的末幅呈现。顺翻从下一章未展示的页开始，整章已经展示时跳过该章。倒翻、目录跳转和恢复阅读位置使用同一份开篇栏位与宿主记录。冷跳转时若还没有前章信息，需从已知前缀补算到目标章以确定左右位置。页码索引使用版本 4，段距和列表缩进改变后重新分页，共享的页片只计一次。已有逻辑位置和批注继续使用原书偏移。

双页正文中的普通强制分页进入下一实体页。指定左右页的分页、定位锚点、封面、固定跨页和显式 `column-span:all` 保留边界。仅凭图片原始尺寸大于单栏不再推断为跨页。相邻独立插图优先按比例放在尾段下方，留 8 点间距，放不下则整图移至下一栏。插图和前文同栏时保留正文书签，直接跳到已吸纳的图片返回实际承载页。图后正文可在剩余栏位接续。

**物理页缓存**　静态双栏正文用不可变布局作用域、源页索引、源栏索引、单页尺寸和像素倍率标识物理页。裁剪仍采用原排版坐标，目标左右位置和邻页不参与单页身份。布局重建后作用域变化，不能跨字号、主题或不同书籍误用。窗口通过 `displayCachedFacing` 直接拼接已有纹理，通过 `captureFacing` 请求新的配对。A+B 换成 B+C 时可复用 B，C+B 可直接调换两张纹理的摆放位置。窗口最多保留 4 个静态正文快照，每个最多 4096 条绘制指令，最多 6 项纹理共享 144 MiB 预算。内存压力和窗口释放时清空。

跨章双页分别记录两章的字体与图像资源。对每章各一栏的纯文字页，先按原整幅原点合成，再通过 GPU 拷贝拆分为两张独立纹理，避免各自填纸和裁剪曾引入的舍入差异。两栏使用不同光栅化路径的原始双页也沿用共同合成后拆分。若拆分资源不可用则保留整幅。选区、高亮、表格、插图、带边框的标题及非整数像素切分继续走整幅路径。显示层仍用 MVGPresentation 合成。

**横排正文**　未绘制背景和边框的普通段落也读取上下外边距及 `margin-block`。相邻同级正外边距取较大值，后段只向排版器传入超出前段底边距的部分。未指定外边距的普通正文保留原有段后间距。横排从左到右的有序列表按列表作用域处理 `start`、`reversed` 和条目 `value`，同一列表按最长编号预留悬挂缩进。编号仅插入排版字符串，选区和 CFI 仍使用原文偏移。支持十进制、补零十进制、圆点、空心圆、方块及取消标记，单值 `list-style` 可指定这些类型。

中文实书第三、四章在 1.618em 的正文行高下放大标题至 2.5em。重排标题继承的固定行高小于放大后的字号时，按字体正常度量排版。标题显式行高、无单位倍率及固定版式保持原规则。带虚线下边框的章首页需要矢量合成，独立检查标题换行、边框、首段位置和全页像素。无装饰正文页另验 HarfBuzz 字形批量绘制。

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

**系统楷体与黑体**　EPUB 优先使用书内匹配的字体。常见楷体与黑体别名根据语言映射到 Kaiti SC／TC 与 Heiti SC／TC，显式指定 SC 或 TC 时保留指定地区。系统字面缺字或不可用时，在书中声明的字体族之后尝试对应地区的思源字体。简体中文的默认回退沿用 Georgia 与思源宋体。Core Text 负责字面访问，HarfBuzz 塑形并由 Metal 上屏。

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

**插图预取**　按原有解码请求提前准备静态海报的像素数组，和解码图共享生命周期。12 MiB 以上或动画资源不保留第二份数组。缓存预先计入两份像素成本。测试用 `leaves nativeSize prewarm` 显式提前准备英文第一幅，和未准备交替三轮。iPad 真机全屏的 Snapshot 中位数为 11.51 → 3.30 ms，请求至上屏为 44.88 → 36.74 ms。Mac 同尺寸 Snapshot 为 12.92 → 4.01 ms，请求至上屏为 88.56 → 75.52 ms。提前准备本身在 iPad、Mac 分别耗时 8.17、9.18 ms，未算入上述可见请求。无预取机会时仍需支付这部分成本。预取后两端各另跑 8 幅整图比较，差异为 0。Mac Release 定向测试 19 项通过。翻页着色器在 Mac 单独以红绿纹理验证单页和双页采样。独立宿主不覆盖正式应用的完整翻页手势。

流式与固定版式的 SVG 统一由 SVGRecorder 录制。导出和预览保留同步接口，由 MVGCG 在独立队列生成 sRGB 预乘位图，按设备裁剪区域和预算预检，最后在调用线程写入 CGContext。无 Metal 设备时无法执行此 SVG 重放。

系统同步入口由调用方保存目标和线程所有权，异步入口输出独立图片。向量后端每叶记录独立列表，嵌套进整组列表，借助 SVGRecorder 处理矢量子树。两后端使用相同的逻辑框和设备缩放。协调器仅对 unsupported、capacity 或 device 用同一份完整快照调用次选一次，保留原因。无效快照、取消和过期结果直接终止，禁止左右叶拼用不同代次。系统单独调用不需要加载 Metal。

### 映射链

1. 文档会话按出版物修订、版本和书脊项管理逻辑 TextIndexMap。每个 EBookSpan 必须绑定该项当前的逻辑域。位置用空范围，非空选区按书脊、逻辑偏移排序，跨章分段。跨单位先精确换算，跨域必须走投影；错误修订不能复用索引。固定页归一化位置验证在单位方框内。
2. 格式层在解码实体、折叠空白和重组节点时保存双向投影，见[原文坐标](#出版物与原文映射)。章节逻辑域与带属性排版域可不同。排版层仅对同一文本换算单位。增删、正规化、注音、附件及合成断字需要单独的多段投影。合成字形定位到真实源锚点，不增加正文长度。CFI、KF8 和 MOBI 原始位置不可直接作为逻辑偏移。
3. GraphicsCoreHB 通过 TextIndexMap 在原文和布局单位间换算。宿主传入排版字符串的完整映射，切片与整行分别核对基准。输出 caret、cluster 和 coverage 的单位由请求确定。跨字体连字、竖排、RTL 和同一字素跨样式均保留实际位置。显示片段强持有字体租约，交互片段必须有 mapping。
4. 点击时逆变换到文字坐标，先找实际插入点或字形簇，再投影到章节，按字素与亲和性消歧。拖选按逻辑序向外扩到完整字素。高亮反向投影到所有相交片段，经 clusters 取可见几何，不能将不连续命中合成一个包围盒。朗读、搜索、复制和无障碍共用投影。视觉顺序不能决定选区端点。
5. EBookRenderer 直接将片段的 toPage、text、paint 交给 MVGContext，变换只应用一次。系统路径保持独立，后端能力不足时按完整显示单元切换系统绘制。

### 存储与验收

新定位记录保存 schemaVersion、出版物修订与版本、spineID、原文锚点、逻辑域起算规则、单位、偏移和亲和性。固定页保存归一化点。禁止序列化映射对象、进程标识和字形序号。加载时先验证修订和书脊身份，再在同一逻辑文本上构造范围。不同修订按原文锚点和引文重新定位，歧义或失效须显式报告。

schemaVersion 为 1。以 UTF-8 JSON 编码 BookLocator 与 SavedSelection，字段和枚举使用上述 Codable 声明，逻辑文本在书脊项内按未正规化 UTF-8 字节从零计数。存储单位由 StoredPosition.text 的 utf8 标签明确，运行时仍接受三种单位。解码验证版本、非空身份、格式与锚点匹配、范围、固定点及有限值，未知版本拒绝。resolve 再验证字素边界及唯一性。跨章选择按两端之间的完整逻辑顺序恢复。以空章、重复引文、补充平面字符及固定双页验证往返。

## 资源预算

- 延续 OCF 现有限制，最多 20,000 条目、单资源 48 MiB、累计声明展开量 1,536 MiB。读取再校验实际长度、CRC、路径和调用方上限，防止目录越界、循环引用和超额解压。解码像素、字体、样式递归和缓存字节另设上限。默认不执行脚本、不联网、不跟随包外文件引用。外部链接仅交给宿主确认。
- Kindle 沿用单记录 48 MiB、MOBI6 正文 48 MiB、KF8 展开正文 1,536 MiB 的硬上限，已有较小的单项限制继续生效。检查记录表、索引、字典引用、展开累计长度及部件拼接边界。限制是拒绝阈值，不能按最大值预分配。

会话按修订、正文分支、书脊条目和解析选项合并章节请求。解析器和可变缓存按每次打开隔离。关闭时唤醒等待者，按任务身份拒绝迟到结果。已交付页面只能通过持有的不可变资源继续重放。打开同一路径不能继承上次请求的发布资格。

章节布局键包括解析版本、视口、字号、字体回退度量、写作方向、行距、边距、列数、左页起章、续排边界和图片尺寸代次。图片从 pending 变成 measured 后按锚点重新布局。仅改色更新 appearance，选区与朗读仅更新 overlay。若主题影响度量则提升 layout。连续滚动的视口平移只改变呈现请求。

## 缓存、调度与发布

| 所有者 | 缓存及回收边界 |
| --- | --- |
| EBook | 每次打开的章节、样式、布局、交互和快照依赖。关闭时拒绝新任务，已签发的快照保留读取租约 |
| EBookSystemRenderer | 上下文内的中间绘制资源，用完释放，不保存最终页面 |
| EBookRenderer | 按资源域、布局和片段复用静态子列表，动态标记另录，根列表保留实际顺序 |
| MVG | 编译场景、图集、设备资源和在途票据。启用上层缓存时关闭内部完成纹理缓存 |
| EBookRendering | 组合层按窗口协调可见、相邻和后台请求，管理最终输出缓存及分项预算。协调器本身无状态，缓存和统计由注入操作共享的会话持有 |
| Synomancer | 接收结果租约，按窗口和显示槽发布。仅保留当前画面和动画需要的租约 |

最终输出键还需包含实际后端、有效颜色、纸张填充、动态标记内容或窗口内代次、裁切与变换、画布尺寸、设备、像素格式和抗锯齿模式。系统回退结果不能计为 MVG 命中。脏区是更新范围，合成前核验底图来源。相同不可变请求共享任务，最后一个等待者退出才取消，后台预取不得挤占可见页名额。分配按实际存储唯一记账，共享租约不重复计费，峰值取同一时刻各活跃分配之和。压力下先撤预取，再逐出无租约结果，仍不足时报告预算错误。记录分层字节、命中、等待、回退原因及提交到实际呈现时间。

每个窗口的每个显示槽维护独立请求令牌。发布时在同一宿主隔离域内同时校验最新令牌、会话、页面、内容、布局、外观、标记和视口。仅成功结果可连同交互及无障碍映射原子替换。换向或关闭使旧令牌失效。并发预取只能填充缓存，不能替换前台。

## 行为规范

下表细化包的行为约束。公开 Swift 声明、持久化语义和依赖方向以本文为准。专题中的设备记录只提供场景，不构成发布条件。书库与文件授权、窗口交互、历史提交、索引存储和同步仍由宿主负责。专题中涉及这些行为的用例作为集成验收条件。

| 专题 | 内容 |
| --- | --- |
| [出版物与原文映射](#出版物与原文映射) | 统一输入、资源隔离与逻辑文本边界 |
| [EPUB 容器与导航](#epub-容器与导航) | 独立补齐导航列表，验证书脊资源和替代链 |
| [Kindle 与 MOBI 原件](#kindle-与-mobi-原件) | 选择正文分支、字节映射和固定版式 |
| [样式与层叠](#样式与层叠) | 选择器、媒体条件、继承和固定页可见性 |
| [分页与连续阅读](#分页与连续阅读) | 按阅读方向续排、跨章拼接、表格和浮图 |
| [文字与注音](#文字与注音) | 竖排、基字与读音映射、跨章选区 |
| [数学公式与嵌入对象](#数学公式与嵌入对象) | 行内度量、整块分页与完整对象浏览 |
| [固定版式](#固定版式) | 表格网格、定位盒、层叠和图形锚点 |
| [书内 SVG](#书内-svg) | 图形与文字解析、合成效果和命中几何 |
| [原文定位与区域导览](#原文定位与区域导览) | 定位单位、引文恢复、面板路线和配对目标 |
| [页面绘制与命中](#页面绘制与命中) | 快照、裁切、图层顺序和后端验收 |
| [功能验收](#功能验收) | 基准样本、异常输入、平台差异与切换条件 |

## 出版物与原文映射

1. **识别与选版**　依内容识别 OCF 或 BOOKMOBI，扩展名仅作提示。沿用 [KindleFile](Sources/KindleCore/KindleFile.swift) 的记录边界与头校验。独立版本 8 选 KF8。旧头声明次头时校验记录序号、版本和正文范围，选 KF8 正文并保留主头的资源起点。无次头的受支持旧版选 MOBI6。显式损坏的次头报错，不能静默换版。同一混合文件只暴露一套书脊。
2. **统一输入**　PublicationCore 定义包内原始输入协议。适配器返回只读描述、按序书脊、导航和按需章节。章节输入包含规范化节点、语言、样式引用、固有视口、版式、跨页约束和双向源映射。非线性条目可直接导航，顺读时按书脊规则跳过。MOBI6 缺少原生书脊时，按原分页边界生成可重复的条目标识。固定页与重排页允许混排。
3. **资源边界**　源协议提供相对引用解析、受限字节读取、字体读取、链接解析及源位置双向转换。资源键含内容修订、所选版本、来源条目与规范资源 ID。EPUB 使用包内路径，KF8 使用流或资源记录，MOBI6 使用图片记录。布局器只看资源类型、尺寸和不透明键。导航与正文链接都转换为同一目标模型，外部 URL 单独交回宿主。

### 格式适配器的交付物

| 原件 | 共享解析层的输入与输出 |
| --- | --- |
| EPUB 2/3 | 从 ZIP 读取 container、OPF、manifest、spine 及 NCX 或导航文档。按阅读顺序解析 XHTML、CSS 和书内资源，保留原始节点路径、文本偏移、链接目标、语言与书写方向。 |
| MOBI6 | 从 Palm 数据库记录读取头部、编码、压缩方式、正文和图像。解压后按原始字节建立章节及 `filepos` 映射，再解码文字。保留源码字节到文本范围的对应关系。 |
| AZW3/KF8 及混合 MOBI | 在原件内验证并固定正文分支，从 KF8 索引、骨架与片段重建章节，保留节、片段标识和原文偏移。资源按书内记录读取。两端共享 PalmDOC 和 HUFF/CDIC 等受支持解压路径与限额。 |

解析结果包含有序章节、文本段落、样式、图片、表格、注音、脚注和原文范围。Swift 样式解析处理继承、书内字体、段落间距、书写方向及用户排版设置。正文、目录、索引和 AI 引用使用同一份内容与位置映射。章节按需加载，取消打开或切书时释放相关任务与缓存。

### 资源隔离

- EPUB、MOBI 与 AZW3 只读取当前书已校验的本地资源。ZIP 条目和 Palm 记录均校验边界、数量、解压大小与并行读取预算，拒绝路径越界、重复规范化路径和符号链接。
- Swift 解析器只将静态文档内容转换为排版元素。禁用外部实体、书内脚本、事件处理器、表单提交与远程子资源。CSS、SVG 和字体中的引用也经过同一资源检查。外链经用户操作后交系统浏览器。

文件授权和打开外部链接由宿主处理。所有格式适配器、样式表、字体和图形资源共用同一受限解析器。归一化后再次检查作用域，嵌套引用继承剩余预算。具体上限见[资源预算](#资源预算)。

### 双向映射

**坐标约定**　[共享文本与定位](#冻结接口) 使用带域和单位的 TextRange。[索引与字形簇](../GraphicsCore/DESIGN.md) 负责同一逻辑字符串内部的精确换算。下文中的 UTF-16 是既有章节实现、CFI 及存量数据的坐标，不能直接套用到其他域。对所有新调用显式传递单位与来源。

**从原文到屏幕，再回到原文。** 共享解析层为每段正文维护格式源位置与带域和单位的逻辑文本范围的双向映射，包括实体解码、空白折叠及跨节点文本。排版层保留带属性文本到该范围的映射。点击或拖选时结合行位置、书写方向和字形簇确定逻辑字符边界，涉及连字、组合字符、代理对或双向文字时按原文阅读顺序保存起点和终点。排版插入的断字、注音标记和装饰字符不能改变正文偏移。单独检索注音时记录注音节点自身的位置。

**定位单位与边界。** 解析输出须标明偏移的单位和起算位置。EPUB 文本偏移在 CFI 指向的源文本节点内计 UTF-16 单元。MOBI6 在解压后的正文流中计字节，跨记录解码时保留文字首尾对应的字节边界。KF8 在指定骨架或片段内计源位置，重组次序由原书决定。举例，UTF-8 文本片段 `甲🙂乙` 中，「乙」的起点距片段开头 7 字节，在解码文本中为 UTF-16 偏移 3。序列化与反序列化必须经格式映射往返，不能直接互用这两个数值。

HBLine 命中得到的是当前排版字符串中的位置。布局层先将触点逆变换到对应栏和行，确认排版字符串的索引基准。若输入是段落切片，将命中索引加上切片在逻辑段落内的起点。若输入是整段，直接使用段内索引。随后用映射表还原源边界。实体展开、空白折叠或 Unicode 组合可能产生多对一映射，须同时保存覆盖的源区间。选区按逻辑阅读顺序采用含起点、不含终点的范围。点击视觉换行和双向文字交界处时保存边界亲和性，即归属前一字符末端还是后一字符起端。遇到自动断字等没有原文的字形，取相邻的真实源边界。重画高亮时按本机行和文字方向分别生成可见片段。[HarfBuzz 行内命中接口](https://developer.apple.com/documentation/coretext/ctlinegetstringindexforposition%28_%3A_%3A%29)

### 搜索结果与可见性

- EPUB、AZW3 和 MOBI 的搜索跳转用当前渲染页核对命中文字。原生阅读器只在匹配范围进入视口后写入位置和跳转历史。宽表需要核对表格内层的横向位置，注音结果需要核对注音本身。上一结果尚在等待视口确认时改选另一结果，只有新结果可以确认。返回时回到发起搜索跳转的原文位置。带注音的正文按连续文字检索，注音单独检索。高亮仅覆盖实际命中的文字。固定版式的命中标记和文本批注随页面一起缩放。
- 固定版式 SVG 中的无障碍标题、说明和元数据保留在原文映射中。正文索引跳过这些没有绘制字形的内容，命中词仍按原有原文偏移跳转。旧索引会按新版规则重建。 [SVG 描述性元素](https://www.w3.org/TR/SVG2/struct.html#DescriptionAndTitleElements)

## EPUB 容器与导航

### 导航与损坏隔离

EPUB 分别从导航文档和 NCX 读取目录与原书页码表。两种来源都有同一类列表时使用导航文档，缺失的列表由 NCX 补齐。一个导航文件损坏时，仍可使用另一个文件提供的列表。两个导航文件都无法读取时，正文仍可按书脊顺序翻页。

### 固定页资源与替代链

书脊直接引用的独立 SVG 和替代资源链解析出的独立 SVG 都以原生图形页显示。即使全书默认重排或该书脊项声明重排，SVG 的图形、文字和链接仍共用原作坐标。页框优先采用 `viewBox`、完整的显式尺寸或书包视口。缺少原稿尺寸时，缺失的宽、高分别取 300 和 150 个 CSS 像素。续读仍绑定原书脊项和实际内容资源。 [EPUB SVG 内容文档](https://www.w3.org/TR/epub-33/#sec-svg) · [EPUB 清单替代资源](https://www.w3.org/TR/epub-33/#sec-manifest-fallbacks)

书脊项有可用的清单替代项时，原生阅读器先核对首选资源能否解码或排版。损坏的位图、无法解析的文档或原生固定页无法绘制的内容沿作者指定的顺序换用下一项。回到已检查的资源时终止解析。同一资源重复出现在书脊时，各次出现的布局声明和视口分别生效，选择器保留原书脊路径。 [EPUB 阅读系统的替代资源规则](https://www.w3.org/TR/epub-rs-33/)

目录、印刷页码和正文链接优先匹配书脊原资源或当前绘制的资源。目标路径只出现在清单替代链时，沿该链找到书脊项，再用实际打开的页面核对目标片段。路径对应多处时，正文链接优先留在发起链接的书脊项，无法确定目标的链接保留当前视口。来自同一版本的文字续读点可沿替代链找到页面，再以保存的引文核对原文位置。 [EPUB 书脊与替代资源](https://www.w3.org/TR/epub-33/#sec-spine-plane)

### 区域导览入口

按文档分别处理导航列表。优先使用可用的 data-nav 区域路线，普通导航文件补缺。NCX 仅补目录与印刷页码。详见[定位与导览](#原文定位与区域导览)。

## Kindle 与 MOBI 原件

### 内容识别与错误边界

| 文件内容 | 书库识别及阅读行为 |
| --- | --- |
| 独立 MOBI6 | 识别无 DRM 的重排型旧版正文，格式显示为 MOBI，由 MOBI6 解析器加载文字、插图及书内链接。 |
| MOBI6/KF8 混合文件 | 作为一本 MOBI 入库。验证旧版头、EXTH 记录 121 指向的第二个头、KF8 版本和两部分的保护标志。优先读取有效 KF8 部分，只建立一份目录、位置和搜索索引。显式声明的第二个头越界或损坏时报告文件损坏。 |
| 单独 KF8，扩展名为 `.mobi` | 按内容走既有 AZW3/KF8 路径，与字节相同的 `.azw3` 共用书目、续读和批注。 |
| 受保护、损坏或不支持的文件 | 加密标志有效时提示受保护。截断、记录越界与不支持的版本、编码或压缩方式分别说明原因。仅改名为 `.mobi` 的非书籍及缺少 MOBI 头的 PalmDOC 不纳入本格式。失败后清理临时文件，批量导入继续处理下一本。 |

### 解码与章节定位

- **MOBI6 解码。** 按头部声明解码字符与压缩记录。按记录解压并累计实际字节数，跨记录续接解码状态，受内存预算约束的缓冲区供分章及随机访问使用。导入允许取消，资源超限时释放缓冲区并报告原因。书内 HTML、图片和外链沿用[内容隔离规则](#出版物与原文映射)。旧版目录和脚注的 `filepos` 在当前正文分支内校验目标后跳转，插图从原件的资源记录读取。缺图时保留正文，失效链接保留当前视口。搜索与可见页使用相同的解码与分章结果，核对跨文本记录、多字节文字的命中位置。

MOBI6 适配器须向阅读层提供每节在解压后、字符解码前的起始字节位置。节标识由该起始字节位置确定。读者停在没有 `filepos` 链接的普通段落，也应保存节起点、可见文本的结构选择器、引文和章内进度。书中已有的 `filepos` 用于解析作者设置的链接。续读锚点绑定书目代次、原件指纹、正文分支和选择器版本。恢复时先核对原件指纹与正文分支，再解析结构位置。解析器升级后节序号即使相同，也须核对引文。

### KF8 与 MOBI6 固定页

固定版式 KF8 可以从 AZW3 原件或混合 MOBI 的 KF8 分支进入原生固定页。原生阅读器优先使用页面的 viewport，其次使用书内默认分辨率，并按书的阅读方向和指定的左右页面组成对开页。可选文本以原件字节位置保存书签与批注。旧阅读器保存的整页图像位置可在原件指纹和页序匹配时按归一化坐标恢复。[Kindle 固定版式指南](https://kdp.amazon.com/en_US/help/topic/GEGU359TQLKDJZZH)

声明为固定版式的旧版 MOBI6 也使用原生固定页合成，包括 SVG 绘制。阅读器按 `mbp:pagebreak` 分页，共用书内样式，优先使用每页声明的 viewport，其次使用书内默认分辨率。单图页缺少这两种尺寸时取图片本身的尺寸，未显式定位的单图在画布内等比居中。`filepos` 跳转和续读保留原件字节位置，首尾仅由分隔符产生的空段从页码和进度条中省略，书中间的空白页计入页数。 [Mobipocket 格式说明](https://www.loc.gov/preservation/digital/formats/fdd/fdd000472.shtml)

## 样式与层叠

共享实现的目标边界见 [CSS 设计](../CSS/DESIGN.md)。本专题保留书内语义和验收样本。

### 选择器与级联

XHTML 与 SVG 样式可通过属性是否存在、值相等、词项、语言前缀或子字符串选择元素。属性选择器可与类型、类名、子元素和后代条件组合，并参与样式优先级计算。每张样式表独立解析 `@namespace` 的属性前缀，例如 `[epub|type~=footnote]`。SVG 链接与固定版式图形的命中区域按应用样式后的几何计算。 [CSS 属性选择器](https://www.w3.org/TR/selectors-4/#attribute-selectors)

重排 XHTML 与固定 SVG 样式支持相邻元素 `+` 和后续元素 `~`，例如 `h2 + p` 仅对紧接标题的段落应用缩进。两种关系按同一父元素下的原始元素顺序匹配，文本与注释不占元素位置。跳过绘制的元素仍可参与匹配。SVG `use` 只在复用子树内匹配其内部的元素关系。绘制、链接命中和原文位置沿用对应版式的原生坐标。新规则改变 SVG 文字的可见性时，已有书库在下次检索时更新全文索引。 [CSS 元素关系](https://www.w3.org/TR/selectors-4/#combinators) · [SVG 复用子树的样式](https://www.w3.org/TR/SVG2/struct.html#UseStyleInheritance)

原生样式表可按宽度、高度、宽高比和横竖方向匹配 `@media`、`<style media>`、`<link media>` 与带媒体条件的 `@import`。条件规则保留原来的层叠次序和资源相对地址。重排正文使用阅读视口，固定页使用原书页框，作为图像嵌入的 SVG 使用分配给图像的独立视口。改变显示缩放时，固定页原有文字位置和链接继续按同一个书页坐标换算。 [CSS 媒体查询](https://www.w3.org/TR/mediaqueries-4/)

原生 XHTML 样式可按原文中的元素顺序选择首个、末个、唯一或第 N 个子元素，支持正向和倒序的 `An+B`。一段内设为块级的诗行分别应用自己的段落样式。`text-indent` 的长度值用于首行，换行后的正文从段落起边续排。缩进随重排字号或固定页缩放而变化，搜索和批注仍使用原文范围。 [CSS 结构选择器](https://www.w3.org/TR/selectors-4/#tree-structural-pseudo-classes) · [CSS 文本缩进](https://www.w3.org/TR/css-text-3/#text-indent-property)

重排 XHTML 和固定 SVG 支持 `:first-of-type`、`:last-of-type`、`:only-of-type`、`:nth-of-type(An+B)` 和 `:nth-last-of-type(An+B)`。在同一父元素下按标签名及命名空间计数，隐藏的同类元素仍占原有位置。SVG `use` 中的同类计数以复用子树为准。绘制、链接和原文锚点沿用各自版式的坐标。全文索引随文字提取版本更新，重新检索时排除经此规则隐藏的 SVG 字句。 [CSS 同类元素选择器](https://www.w3.org/TR/selectors-4/#typed-child-index)

重排 XHTML 和固定 SVG 支持 `:is()`、`:where()` 和 `:not()`，参数可组合已有的元素、属性和元素关系。逻辑选择器最多嵌套 16 层。`:is()` 和 `:where()` 保留参数中可解析的分支。`:not()` 要求每个分支有效，并在所有分支均不匹配时选中元素。`:is()` 和 `:not()` 按参数中最高的选择器优先级参与层叠，`:where()` 的优先级为零。SVG `use` 的参数匹配沿用复用子树范围。全文索引随文字提取版本刷新，检索结果跟随样式控制的文字可见性。 [CSS 逻辑选择器](https://www.w3.org/TR/selectors-4/#logical-combination) · [CSS 选择器优先级](https://www.w3.org/TR/selectors-4/#specificity)

重排 XHTML 与固定 SVG 支持 `:nth-child(An+B of S)` 和 `:nth-last-child(An+B of S)`。先用选择器列表 `S` 筛选同一父元素下的原文元素，再按正向或倒序计算位置。匹配条件的隐藏元素仍计入位置。列表中任一分支无效时整条选择器失效。层叠优先级由位置伪类加上列表中优先级最高的分支计算。SVG `use` 沿用复用子树的匹配范围。重新索引时按样式更新可搜索文字。 [CSS 子元素位置选择器](https://www.w3.org/TR/selectors-4/#the-nth-child-pseudo) · [CSS 选择器优先级](https://www.w3.org/TR/selectors-4/#specificity)

原生重排 XHTML、固定 XHTML 和固定 SVG 可按 `:lang()` 应用书籍的分语言样式。元素采用最近的 `xml:lang` 或 `lang`，均未声明时沿用书籍语言。同一元素同时声明时优先使用 `xml:lang`，显式空值终止继承。语言范围支持列表、引号内通配符及 BCP 47 旧标签和扩展语言写法。`"*"` 可匹配声明为 `und` 的元素，`""` 匹配未指定语言的元素。层叠按一个伪类计入优先级。样式控制的可见性会反映在固定版式的全文索引中，原文定位继续使用源坐标。 [CSS 语言选择器](https://www.w3.org/TR/selectors-4/#lang-pseudo) · [BCP 47 扩展匹配](https://www.rfc-editor.org/rfc/rfc4647.html#section-3.3.2)

### 空白、隐藏内容与文本投影

固定版式 XHTML 在整理源文字时采用层叠后的 `white-space`。页内及书包内样式表、行内声明、继承、变量和按书页尺寸匹配的媒体查询均可指定空白处理。`pre-wrap` 等保留空白的模式保留连空格和换行，`pre-line` 折叠空格并保留换行，`normal` 也可覆盖 `<pre>` 的默认空白处理。绘制、选区、复制和检索使用同一份整理后的文字，CFI 继续记录原书节点的 UTF-16 偏移。 [CSS 空白与换行](https://www.w3.org/TR/css-text-3/#white-space-property)

固定版式 XHTML 按层叠后的 `display:none` 省略整段备用内容。隐藏分支中的 XHTML 文字、换行、注音和公式退出正文、选区、搜索及朗读。元素保留原书的结构路径和同级次序，后续可见内容的样式匹配及 CFI 沿用原文。被隐藏的 XHTML 不参与绘制能力判定，可见元素仍按原生绘制条件校验。备用分支内的 SVG 定义仍可用于分支之外的可见实例，链接命中按该实例的绘制位置计算。 [CSS 渲染树](https://www.w3.org/TR/css-display-3/#box-generation)

## 分页与连续阅读

### 分页和相邻章节

**重排与固定版式。** Swift 排版层将段落转换为带属性文本，由 GraphicsCoreHB 生成行和字形，并将行分配到栏、页或连续滚动区域。图片和表格由布局层测量并预留区域，表格单元格、图注和固定页文本框沿用同一排版后端。HB 使用栏位减去浮动排斥区域后的路径排版，并将局部字形位置映射回章节 UTF-16 索引。固定版式 EPUB 按原书 viewport 组合文字框、图片和静态矢量图形，再整体缩放。实现须覆盖[文字规范](#文字与注音)中的中文竖排、注音、双向文字、嵌入字体和跨章脚注。对未识别的样式保留可读正文与原文位置。[HarfBuzz 排版](../GraphicsCore/DESIGN.md#graphicscorehb-富文本)

**连续滚动。** 原生重排阅读器预排相邻线性章节，在同一滚动区域中双向接续。每章末页只保留有内容的区域和页边距。横排沿纵向滚动，竖排沿列的阅读方向横向滚动。续读记录视口中主要可见页的首个可见正文位置。重新打开、按锚点跳转或重排时，将对应的正文行定位到阅读方向的视口起始边。相邻章节异步载入时，按实际绘制的页面坐标校准位置，用户开始滚动后交还位置控制。找不到正文行的图像或表格位置沿用页级定位。滚到全书最后一个线性章节的实际末端才记为已读，竖排从右向左时书末位于视口左侧。

竖排正文中的横排脚注在沿行裁切时，保存第一处实际可见的字素。竖排回归分别覆盖左起和右起竖排，保存被裁切脚注的可见位置，再以较窄视口和 150% 字号确认该字可见。Mac Release 另用竖排样本实测调至 120% 字号、改为单栏、缩窄窗口和关签重开，记录的原文选择器、引文和阅读版本保持一致。 iPad 模拟器用左起竖排样本从目录打开横排脚注，改字号并在横竖方向间切换，核对脚注原文仍位于阅读视口。

连续阅读按视口两端可见的章节准备前后相邻章节。几章正文不足以填满首屏时，继续向后准备；向任一方向滚动时，已就绪的章节按阅读顺序接入，已显示的正文保持视口位置。预载本身不会更新续读位置。

### 混合版式与滚动范围

混合版式 EPUB 选择连续滚动后，固定页与重排章节按书脊顺序进入同一滚动视口。固定页保留原稿比例。滚过固定页时，以纸面可见范围的中心作为页内关注点。应用从固定页恢复连续阅读时，优先采用之前最近的线性重排章节的书写方向，无前章则采用之后最近的线性重排章节。恢复到保存的页内位置后，可继续向前或向后滚过章界。

在连续滚动中，固定页沿滚动方向只占原稿页框的长度。竖向滚动去掉适页画布在原稿外补出的上下留白，横向滚动对应左右留白。原稿内的边距、比例和垂直于滚动方向的居中位置均保留。续读、链接和选区沿用原稿页坐标。

### 表格、插图与续排

**表格、图片与固定页。** 表格先确定跨行、跨列和最小列宽，再在单元格内排字。宽表在自身区域横向浏览。长表通常按行分页。单行比一页还高时，按单元格内行边界续排并保留源单元格标识，每个续页至少消费一段新内容。跨页重复的表头只对应一个源节点。重排插图按原始比例分配空间，浮动图为相邻文字留出环绕区域，图注按源阅读顺序保留。图片尺寸已知时先按比例留位，尺寸迟到时从受影响段落重新排版，沿用用户最近一次主动导航的位置。固定页逐页保存原始 viewport 和所属 spine 项。绘制时组合本页缩放、平移和单／双页摆放，命中时按相反顺序逆变换，文字范围和图片书签按[定位规范](#原文定位与区域导览)记录。

跨栏插图、图注或内嵌表格占用页内空间后，浮动插图及其图注会一起移到最先能放下它们的栏。剩余空间不足时，保留浮动图的原文位置供下一栏排版。相邻插图即使在提取的正文中共用一个偏移，也按书稿元素顺序放置。图注选区、图片链接和后续正文继续使用各自的原文位置。

横排重排正文支持用 CSS `clear` 结束左侧、右侧或两侧的浮动环绕，另一侧仍可按剩余宽度排字。空块可以结束环绕，浮动插图也可要求从前一幅图的下方开始。当前栏放不下段落时，文字接到下一栏或下一页。用于避让的留白只影响排版，复制、搜索和续读仍使用原文字符位置。 [CSS 浮动环绕](https://www.w3.org/TR/CSS22/visuren.html#flow-control)

浮动插图和带图注的浮动图组使用书稿设置的四边外边距。百分比以当前栏宽计算，环绕和 `clear` 使用外边距框，图片链接用实际图像范围。负外边距让图片与正文重叠时，正文绘制在图片上方，点选可见文字仍定位到原文。 [CSS 浮动框](https://www.w3.org/TR/CSS22/visuren.html#floats)

重排竖排表格沿竖直行内方向布列，沿正文的阅读方向横向续排行。短表可与正文同页。长表保留原表头和单元格身份，按横向空间分段，超长单元格在文字列的边界续排。若行内尺寸超过视口，表格内部可上下滚动。记录和恢复针对实际可见的原文位置，调字号、改变视口或重开时将该位置滚入表格的可见区域。 [CSS 书写模式](https://www.w3.org/TR/css-writing-modes-3/#flow-relative) · [CSS 表格分页](https://www.w3.org/TR/css-tables-3/#fragmentation)

## 文字与注音

### 书写方向和 Ruby

**竖排、注音和跨章选区。** 段落的书写模式决定行内及列间顺序，书包声明的翻页方向单独决定前后页。Swift 保留 ruby 基字与注音节点的配对，布局时按书中样式为注音留位。换列优先按作者标记的基字与读音配对移动，多字共用一条注音时保留原组关系。注音自身的命中范围与宿主基字范围分别映射到源节点。跨章拖选时按 spine 顺序延伸选区，可在页边缘触发翻页或在连续模式滚入下一章。向前或向后拖选都按原书阅读顺序保存端点。下一章尚未载入时保留待选范围，只有两端均就绪、且用户确认时才提交一条批注。取消后丢弃该次选区的迟到回调。绘制按章分段，共享同一批注 ID。[CSS 书写模式](https://www.w3.org/TR/css-writing-modes-3/)

成组注音中，连续的 `rb` 基字单元与后续 `rt` 按书稿顺序配对，空 `rt` 占用对应基字的位置，后续读音保持自己的配对。旧式 `rbc` 与 `rtc` 中的单层注音支持 `rbspan` 横跨多个基字单元。书稿用于缩进的节点间空白不进入正文检索，基字的 CFI 及注音源节点保留原书路径。已有正文索引在下次检索时重建。 [HTML Ruby 配对规则](https://www.w3.org/TR/html-ruby-extensions/#ruby-segmentation-and-pairing) · [XHTML Ruby 标记](https://www.w3.org/TR/ruby/)

固定版式 XHTML 按盒的 `writing-mode` 排版，支持 `vertical-rl`、`vertical-lr` 及 EPUB 旧前缀，并可在同一页混排横排标题与竖排段落。段内从上向下排字，相邻段落按作者指定的方向推进。绝对定位继续使用原书的物理坐标，`inline-size` 与 `block-size` 按书写方向映射到宽高。正文绘制、注音、横排数字组、选择、书内链接和原文锚点共用已经排出的行。SVG 继续由原生图形层绘制，`foreignObject` 内的 XHTML 使用自身文字框的书写方向。[CSS 书写模式](https://www.w3.org/TR/css-writing-modes-3/#writing-mode)

### 检索与朗读

读音命中应回到基字的原文范围，引用、选择与复制不重复计入注音或合成断字符。保留空读音占位。通过 [EBookTextProjection](#冻结接口) 读取带源范围的注音与替代文本，语音队列和索引由宿主维护。

## 数学公式与嵌入对象

### 数学结构与替代内容

**书中公式。** EBookLayout 将 EPUB 3 的 Presentation MathML 原文范围交给 [SwiftMath](../SwiftMath/DESIGN.md)，保存表达式到出版物源节点的映射。PageContent.formula 保存 MathBox 和到页的变换，两种后端复用同一组字形、路径和基线。行内公式计入行高，独立公式能装入一页时按整块分页。宽度或高度超过整个视口时，为公式保留一个可打开的原生缩放视图，可平移到全部内容，正文中的占位只参加一次分页。公式保留所属资源和原始节点位置，整式可作为选择范围的一部分。复制及朗读整式时优先用作者提供的可读替代文本，否则按数学结构生成能区分分子、分母及上下标的线性表示。VoiceOver 按原文顺序单独聚焦公式，同一公式只读一次。可放大的公式可从该焦点打开。公式外的原书链接仍可操作，表格中的公式同时沿用单元格的表头关系。原书以 SVG 或图片提供的公式沿用其资源和替代文本。遇到尚未支持的数学结构，优先采用书内提供的静态替代内容，其次显示替代文本，再无替代时留下可定位的占位提示。[宿主产品设计](../../docs/Product%20Design.md)第 8 节的 Markdown 笔记继续保存 LaTeX 源码。[EPUB 3.3 数学内容规范](https://www.w3.org/TR/epub-33/#sec-mathml)

### 对象访问

公式和表格的命中 ID 在当前布局内有效。宿主按当前布局中的对象身份读取完整对象、固有尺寸、原文范围与辅助文本。重复表头共享原文身份。宿主用完整对象快照进行缩放和平移，关闭详情后回到原页和原锚点，不能把对象内部滚动计入全书进度。表格续排见[布局](#分页与连续阅读)。

## 固定版式

### 表格与边框

固定版式 XHTML 表格在原书页坐标中计算行列，保留表题、合并行列、行和单元格的背景及作者指定的宽高。单元格内的文字、图片、原生公式和链接随整页缩放。选区、书内链接和续读位置继续指向原书的文字或图像坐标。 [CSS 表格布局规范](https://www.w3.org/TR/CSS22/tables.html#model)

固定版式表格沿行内方向布列，沿块方向布行。`vertical-rl` 的行从右向左，`vertical-lr` 的行从左向右，`direction: rtl` 将首列放在下侧。跨行和跨列仍使用原表的逻辑序号，再把单元格、表题、背景和边框映射到原书页坐标。物理宽高、逻辑尺寸、独立边框间距和合并边框的获胜边都参与定位，跨度内部保留完整单元格。表题位于网格之外，竖排表格的宽度和背景以网格为准。单元格的竖排、选区、注音和书内链接沿用正文的原文锚点。 [CSS 表格方向规则](https://www.w3.org/TR/css-writing-modes-3/#flow-relative)

固定表格支持合并与独立边框。合并模式按每段共享边的隐藏状态、宽度、线型和来源优先级选边，合并单元格内部的网格线消失。排版给单元格保留获胜边框的一半宽度。独立模式保留作者设定的横纵间距，边框占各自盒内的宽度。两种模式的边框随原书页缩放。 [CSS 表格边框规则](https://www.w3.org/TR/CSS22/tables.html#borders)

固定版式 XHTML 书页复用同一套 MathML 排版。行内公式随正文基线排列，`display="block"` 的独立公式占用自己的布局盒。公式绘制、选区和链接均采用书页坐标，切换适页、适宽或原尺寸时一起缩放，选区仍指向原 MathML 节点。超出书页尺寸的公式可打开原生缩放视图。 [MathML 根元素规范](https://www.w3.org/TR/mathml-core/#the-top-level-math-element)

固定版式 XHTML 的块级元素、绝对定位元素、图片和整张表格可使用 CSS 二维平移、旋转、缩放、错切和矩阵。以元素实际布局盒计算百分比和变换原点，支持嵌套变换和旧书使用的 `-webkit-transform`。元素先按原文档流排版，再连同背景、文字、图片和裁剪一起变换。选区与链接命中使用绘制后的坐标，并保留原文位置。 [CSS 二维变换](https://www.w3.org/TR/css-transforms-1/#transform-rendering)

固定版式 XHTML 与 SVG 支持独立声明二维 `translate`、`rotate` 和 `scale`。阅读器在同一参考框和变换原点合成平移、旋转、缩放与既有 `transform` 列表。图形裁剪、链接热区、图形位置和文字选区沿用同一个合成结果。SVG 文字元素的 `rotate` 属性继续指定逐字字形角度。 [CSS 独立变换属性](https://www.w3.org/TR/css-transforms-2/#individual-transforms) · [组合顺序](https://www.w3.org/TR/css-transforms-2/#ctm)

### 定位与网格

固定版式 XHTML 的独立布局盒按作者指定的边框、内边距和盒尺寸排版。四边可使用不同的线宽、颜色和线型，四角可用独立的水平和垂直半径。背景、溢出内容和图片按相应的边框盒、内边距盒或内容盒裁剪，裁掉的图片区域无法触发书内链接。 [CSS 边框与圆角](https://www.w3.org/TR/css-backgrounds-3/#corners)

固定版式的 XHTML 插图和 SVG 图片遵循作者指定的 `object-fit` 与 `object-position`。支持拉伸填满、等比适配、等比铺满、使用原尺寸和只缩小。位置的百分比按布局盒与缩放后图片之间的可用空间计算，也可用关键字或边缘偏移。XHTML 图片按内容盒和圆角裁切。SVG 先计算 CSS 图片尺寸和位置，再按 `preserveAspectRatio` 和 `overflow` 绘制。图片预览入口、书内链接和图形书签使用实际可见区域。 [CSS 图片尺寸](https://www.w3.org/TR/css-images-3/#the-object-fit) · [SVG 图片放置](https://www.w3.org/TR/SVG2/embedded.html#ImageElement)

固定版式 XHTML 支持 CSS 内外盒阴影，包括多层阴影、偏移、模糊、正负扩展量及继承的文字颜色。外阴影绕边框外缘绘制，内阴影沿内边距裁剪。阴影随元素和页面一起变换与缩放，图片链接、选区和图形书签按原有内容区域定位。 [CSS 盒阴影规范](https://www.w3.org/TR/css-backgrounds-3/#box-shadow)

固定版式 XHTML 可叠放背景色、书包内图像和 CSS 渐变。每层独立解析定位、尺寸、重复和裁剪，按作者指定的顺序绘制。内嵌与外部样式表的图像引用按声明文件解析。背景可按元素布局盒或固定页视口定位，圆角和变换沿用固定页的原生绘制。可点击的背景图片按实际图块命中，图块间隙保留页面原有点击行为。 [CSS 背景规范](https://www.w3.org/TR/css-backgrounds-3/#backgrounds)

固定版式 XHTML 按 CSS 层叠上下文绘制。绝对定位和相对定位的子元素将可参与外层排序的内容交给最近的层叠上下文，位置与溢出裁剪沿用其布局盒。显式 `z-index`、组透明度、变换、混合、隔离、滤镜、裁剪路径和蒙版按各自的层级整体合成。绘制依次应用画布、负层级、普通流内容及非负定位层级，同层级按文档顺序。书内链接、图片预览和指针取字采用实际的叠放顺序，检索及朗读沿用原书文本顺序。 [CSS 层叠顺序](https://www.w3.org/TR/CSS22/zindex.html#painting-order) · [CSS 变换与层叠上下文](https://www.w3.org/TR/css-transforms-1/#transform-rendering)

固定版式 XHTML 的 `position: fixed` 以书稿的原始视口定位。祖先有变换或滤镜时，以最近的这类祖先的内边距盒为准。支持四个方向的偏移、`inset` 简写、百分比和长度算式。固定元素不占普通流空间，并建立自己的层叠上下文。普通祖先的溢出裁剪随包含块关系生效。图文及其链接和原文锚点与书页一起缩放和平移。SVG 的 `foreignObject` 内以嵌入框为初始视口。 [CSS 固定定位](https://www.w3.org/TR/css-position-3/#fixed-positioning) · [CSS 变换与包含块](https://www.w3.org/TR/css-transforms-1/#transform-rendering)

固定版式 XHTML 的块级 Flexbox 沿书稿的书写方向排列图文。行向和列向均支持反向、自动换行、间距、伸缩、尺寸限制与自动外边距。视觉次序使用 `order`，选区和书内引用继续按原文范围定位。链接及批注使用书页最终的图文坐标，并与书页一起缩放和平移。 [CSS Flexbox](https://www.w3.org/TR/css-flexbox-1/#layout-algorithm)

固定版式 XHTML 的块级 CSS Grid 沿书稿的行内轴和块轴布置图文。支持固定长度、百分比、比例轨道、内在尺寸、`minmax()`、`fit-content()`、`grid` 简写和 `repeat()`。在确定尺寸的轴上，`auto-fill` 按原书内容盒可容纳的轨道数重复，`auto-fit` 在摆放完成后收起空轨道并保留网格线编号。网格线与命名区域可跨行跨列，自动摆放可沿行或列推进并填补空位。绝对定位的网格子项可使用所属容器的网格区域定位。SVG、图片和文字使用网格内的最终书页坐标绘制，适页与原尺寸使用同一布局，文字选择和书内链接保留原文位置。 [CSS Grid 规范](https://www.w3.org/TR/css-grid-1/)

绝对定位网格子项的起止边各自解析到对应网格线。声明为 `auto` 或落在已有网格之外的边取容器对应的内边距边缘，子项不创建轨道。跨距可按线名计数。网格线沿书写方向换算，`top`、`right`、`bottom`、`left` 及百分比偏移按子项定位区域的物理坐标计算。绝对定位链接的纯色背景沿绘制边界响应点击，文字仍能按原文位置选取。 [CSS Grid 绝对定位](https://www.w3.org/TR/css-grid-1/#abspos-items)

固定版式 XHTML 的横排与左右两种竖排正文都可在行内放置图片、`inline-block`、`inline-flex` 和 `inline-grid` 盒。竖排沿列方向换列，图片和 SVG 保持直立，盒内可另设书写方向。行内盒与周围文字一起断行，按作者的 `vertical-align` 和外边距定位。普通空白在每个行内盒边界各自合并，保留有明示空格的一侧和不可断行空格。行内网格按自身轨道的内在尺寸和正文可用空间决定行内尺寸，整盒参与换行或换列。 含行内盒的行或列按所选字形段的度量绘制选区和书内高亮。跨过行内盒时继续按原文范围选取，盒内可选文字使用自身绘制位置。默认使用网格的首基线，也可用 `baseline-source: last` 选择末基线。网格内图文随书页缩放，书内链接与选区使用最终坐标，原文引用仍使用原来的字符范围。 [行内盒基线](https://www.w3.org/TR/css-inline-3/#baseline-source) · [网格基线](https://www.w3.org/TR/css-grid-1/#grid-baselines)

固定页的 SVG 图形、文字、渐变和滤镜，以及 XHTML 的前景色、背景、边框和阴影共用颜色解析。支持 148 个 CSS 命名色、带透明度的十六进制、传统和空格分隔的 RGB 与 HSL、HWB，以及 `color()` 的 sRGB、Display P3 和各自的线性空间。实色保留原色彩空间，由 Core Graphics 按输出设备转换。渐变和滤镜继续在各自指定的工作色彩空间内处理。绘制时按属性的继承结果解析 `currentColor`。 [CSS Color 4](https://www.w3.org/TR/css-color-4/)

### 页内定位与可见性

固定版式 EPUB 以页面左上角为坐标原点，水平与垂直坐标各归一化为 0 到 1。图像页书签和续读保存视口关注点，文字选区同时保存其页内位置。双页放大平移时，视口中心落在哪一页便保存该页的坐标，中心落在中缝或留白时沿用当前可见页。整页可见时保留该关注点，切回可滚动的缩放比例后用它恢复阅读区域。捏合缩放、切换适页和调整视口只更新显示。用户平移结束且视口实际移动后，才按新位置记录续读。书内跳转历史也保留页内位置。

固定版式的书内链接和目录可以指向 SVG 图形、无文字的图形组、图片和有绘制内容的图形锚点。定位使用图形变换和裁剪后的可见边界中心，按原页面坐标换算，放大或切到双页时恢复同一点。目标图形不可见时保留当前页、续读位置和历史。文本片段仍按原文解析。

添加固定版式书签时，若当前视口已经因用户平移而移动，直接用点按时可见的页面与页内关注点，即使这次平移尚未结束。书签使用当前呈现的视口坐标，翻页或重排前的测量结果随之失效。添加书签不主动提交续读位置。

固定页的当前原文点没有可绘字形时（例如独立 SVG 书页从供辅助技术使用的标题开始），位置书签保存具体书脊项和归一化视口关注点。已有书签同时包含原文定位和页内坐标时，能解析到可绘字形便恢复该字形。旧视口书签的原件指纹、资源和原文点均核对成功且没有可绘字形时，使用已保存的页内坐标。文本选区的两个端点继续独立校验。

固定版式的末组双页只有在最后一张线性页面获得阅读焦点且实际可见，或其页面中心已进入视口时，才按读完保存。放大后停在倒数第二页或只露出末页边缘时，继续按倒数第二页保存位置和进度。适页显示整个末组双页时可正常标记读完。原生回归覆盖从左到右和从右到左阅读、末页只露边、适页和单页续读。Mac 阅读窗口使用合成滚轮事件，iPad 模拟器使用自动化拖动，两端均核对平移前后保存的位置和书库状态。

## 书内 SVG

共享实现的目标边界见 [SVG 设计](../SVG/DESIGN.md)。本专题保留书内语义和验收样本。

### 第八阶段接入范围

[页面适配](Sources/EBookLayout/EBookSVGReplay.swift) 在独立固定页与 XHTML 内联 SVG 完成布局后转换可见图形。普通路径共用 SVGDocument 的扫描器。需要 marker 切线或错误截断恢复时仍交给书内解析器，输入上限 256 KiB。每页最多保留 500,000 个转换后的路径元素。纯色填充和已展开的描边共享原图层顺序及填充规则。图层包含图案、渐变、标记或特殊抗锯齿时，整个图层保留原绘制。宿主继续管理分组、裁剪、滤镜、文字、链接与命中。绘制场景中的实例记录文档、节点和 use 链，交互仍通过原图层反查 CFI。

[书包图片](Sources/EBookLayout/EBookSVGImages.swift) 由出版物资源管理器读取并校验，单文件限制 4 MiB。自包含图形从相同字节构造 SVGDocument，不在场景内发起 I/O。普通图片按引用与视口宽高缓存至多 16 条场景结果，包含需要改用书内绘制的结果。每个图片管理器独立持有缓存，绘制位置和设备倍率不进入键。片段视图、SVG image 的拉伸、条件选择、文字及嵌套图片留在书内路径。

[系统绘制](Sources/EBookSystemRenderer/SystemDrawing.swift) 在单次页面或表格绘制期间提供重放入口。系统后端先完成绘制计划，准备失败时允许原图层绘制一次，取消时停止该图形的绘制。页面外的独立预览可继续使用书内绘制。两端[行为测试](Tests/EBookTests/LayoutTests.swift) 同时核对实际提交的场景、像素、文字定位、实例来源、片段视图和同名资源隔离。

### 文档、资源与文字定位

**原生 SVG 绘制。** Mac 与 iPad 共用 Swift SVG 解析和绘制逻辑。SVG 层可直接处理独立 SVG 书页、XHTML 内嵌 SVG 和书包内的 SVG 资源，解释图元、坐标系、变换、引用和绘制顺序。Core Graphics 按解析后的几何绘制路径、填充、描边和渐变，并合成裁剪、透明度分组及蒙版。HarfBuzz 处理 `text`、`tspan` 和 `textPath` 的字体匹配、双向文字和字形塑形。SVG 层根据作者指定的坐标、基线、路径和变换摆放这些字形。普通实色文字在定位后可交由系统绘字，渐变、图案、描边及裁剪使用定位后的字形轮廓，通过同一套 SVG 图形绘制规则处理。绘制与命中共用最终几何，文字保留原文范围，可搜索、选择、朗读和批注。 [SVG 文字规范](https://www.w3.org/TR/SVG2/text.html) · [SVG 绘制规范](https://www.w3.org/TR/SVG2/painting.html)

独立 SVG 作为书页时，XML 根元素前的 `xml-stylesheet` 可关联书包内的 CSS。按声明顺序载入默认样式，再处理页内样式。CSS 的相对地址以样式表所在文件为基准，可引用同书内嵌字体和其他样式表。打印样式、备选样式和书包外地址跳过。处理指令不进入正文，也不改变 CFI 节点路径。原书的空白规则参与正文提取，已有索引在下次检索时重新生成。 [XML 样式表规范](https://www.w3.org/TR/xml-stylesheet/)

SVG 的逐字坐标按空白折叠后的字符归属应用。相邻 `tspan` 之间只显示一个可折叠空格时，该空格沿用最先提供它的原文节点。下一段的首字从该段的第一个 `x`、`y` 或相对位移开始排版。选区和 CFI 保持原文位置。 [SVG 文字排版规范](https://www.w3.org/TR/SVG2/text.html)

在 Mac 阅读窗口用《Sous le vent》书稿第 11 页对照改动前后。修复了 `communale.` 和后续正文因行末空格造成的词内断裂和字母错位。原生绘制使用原书逐字坐标，截图的可读文本与系统浏览器绘制的参考页一致。

同一个 SVG 文字段内，单独指定 `x` 或 `y` 的字符可以开始新的定位片段。连字跨越这一边界时按片段重新塑形，组合重音仍与原字一起绘制。选区、点击命中和 CFI 继续指向原文。 [SVG 文字中的连字](https://www.w3.org/TR/SVG2/text.html#Typography)

《Sous le vent》两版第 2 页和第 5 页的书稿保留了 `Thierry` 的原文字符，`x` 坐标却按字体中的 `Th` 连字分配。原生绘制在简单横排文字的坐标数、词内塑形和连字后的位置均吻合时，按字形簇使用整段坐标。第 5 页的两端对齐词距直接取自书稿坐标，下一词从自己的首字坐标继续核对。选区和 CFI 继续指向原字符。一般的逐字及部分坐标列表沿用 SVG 定位规则。第 11 页首行保留书稿指定的宽词距。 [EPUB 3 社区样书](https://idpf.github.io/epub3-samples/30/samples.html) · [SVG 文字规范](https://www.w3.org/TR/SVG2/text.html)

含声明式动画的独立 SVG 书页、XHTML 内嵌图形和书包内插图按原稿的静态属性绘制。动画节点及其内容不参与绘制、文字索引或 `switch` 图形分支选择。有效的相邻图形、文字及链接继续可用，CFI 路径仍按原件中的节点次序计数。 [SVG 静态处理模式](https://www.w3.org/TR/SVG/latest/conform.html#static-mode)

独立 SVG 固定书页按 `viewBox` 的宽高确定原尺寸，并以其原点换算图形、文字和书签坐标。同一份 SVG 作为插图时按图片自身的固有尺寸与比例绘制。遇到缺少可用页内尺寸的旧固定版式 EPUB，阅读器可使用书包中 `rendition:viewport` 的数值宽高，先取对应书脊项的声明，再取整本书的默认值。单页和对开页使用同一套书页尺寸。 [EPUB 固定版式书页尺寸](https://www.w3.org/TR/epub-33/#sec-fxl-content-dimensions) · [旧版 EPUB 视口元数据](https://idpf.org/epub/301/spec/epub-publications-20140626.html#property-viewport)

书包内的 SVG 插图可以用 `图.svg#局部名` 选择作者定义的 `view`，也可以用 `svgView(...)` 指定视图盒、宽高比与变换。XHTML 插图、CSS 背景、SVG 图片和图片预览沿用同一个原生视图。不同片段分别解析、测量和缓存，同一资源的多个视图可同时显示。遇到无法解析的片段时，使用图形原有的完整视图。 [SVG 视图规范](https://www.w3.org/TR/SVG2/linking.html#SVGFragmentIdentifiers)

固定书页的 CSS 蒙版和 SVG 滤镜 `feImage` 可使用书包内 SVG 的命名视图或 `svgView(...)`。图像蒙版按选定视图的尺寸和作者指定的透明度或亮度模式合成，滤镜输入按选定视图和参考框绘制。直接指向 `mask` 元素或可绘制图形的链接沿用既有定义，无法定位的资源显示为透明。 [CSS 图像蒙版](https://www.w3.org/TR/css-masking-1/#the-mask-image) · [SVG 滤镜图像输入](https://www.w3.org/TR/filter-effects-1/#feImageElement)

SVG 竖排文字按原书的 `writing-mode` 和 `text-orientation` 布置，支持常见旧式 `tb` 和 `tb-rl` 写法。混排时保留汉字和标点的竖排字形，拉丁文字可侧转，也可显式设为直立。逐字坐标和偏移使用书页物理坐标，锚点和 `textLength` 沿文字前进方向计算。路径文字以曲线切线为基准，填充、描边、裁剪和选区沿用同一字形位置。 [SVG 文字排版规范](https://www.w3.org/TR/SVG2/text.html#TextLayoutAlgorithm) · [CSS 竖排字形方向](https://www.w3.org/TR/css-writing-modes-3/#text-orientation)

固定版式 SVG 按文档内和书包内样式表的 `white-space` 规则处理空格及显式换行，并支持旧书的 `xml:space`。保留的换行在横排中向下推进，在竖排中沿作者指定的列方向推进，按 `line-height` 设置间距。每行独立应用文字对齐，逐字坐标、路径文字和裁剪共用原生字形。书内定位和选取保留对应字符的原文偏移。 [SVG 多行文字](https://www.w3.org/TR/SVG2/text.html#TextLayoutPreFormatted) · [CSS 空白处理](https://www.w3.org/TR/css-text-3/#white-space-property)

### 字距、排版与形状

SVG 与 XHTML 的 `word-spacing` 按原文元素的样式为普通空格和不换行空格增减宽度，与字距叠加。词距和字距可使用 CSS 长度算式，`em` 按元素字号解析，`initial` 恢复默认间距。折叠空格沿用提供该空格的原文样式。词距参与横排和竖排的断行，并保留 SVG 指定的绝对字符坐标。竖排字形的选区按实际定位的字形计算。 [CSS 词距](https://www.w3.org/TR/css-text-3/#word-spacing-property) · [CSS 长度算式](https://www.w3.org/TR/css-values-4/#calc-func)

`font-kerning: none` 关闭字体自带的字偶间距调整。`normal` 和 `auto` 恢复系统字体的调整。字距与词距仍可独立叠加，SVG 逐字指定的绝对坐标仍由原书决定。 [CSS 字偶距](https://www.w3.org/TR/css-fonts-4/#font-kerning-prop)

SVG 和 XHTML 的 `font-variant-ligatures` 支持普通、可选、历史连字及上下文替代字形。关闭可选连字时仍由字体塑形保留书写系统所需的连字。`font-feature-settings` 可指定字体中的 OpenType 特性，例如比例数字。字形按字体内默认设置、`@font-face` 声明、连字属性及显式特性的顺序解析。文字仍保留源字符范围，字形变化后的宽度用于绘制、选区和书内定位。 [CSS 字体特性优先级](https://www.w3.org/TR/css-fonts-4/#feature-precedence) · [CSS 连字属性](https://www.w3.org/TR/css-fonts-4/#font-variant-ligatures-prop)

SVG 和 XHTML 按书稿的 `font-family` 顺序为缺字选择可覆盖整字素的字体，先尝试作者指定的内嵌或系统字体，再使用系统回退。内嵌衬线字体缺少国际音标及语音扩展字形时，若书稿所列字体也未覆盖，优先采用可用的衬线字形。《Sous le vent》将小型大写姓名编码在这些区段。正文绘制使用回退字形的度量，SVG 的绝对定位沿用原稿坐标，选区和 CFI 继续指向原文字素。 [CSS 字体匹配](https://www.w3.org/TR/css-fonts-4/#font-matching-algorithm) · [OpenType OS/2 字体分类](https://learn.microsoft.com/en-us/typography/opentype/spec/os2#panose)

书内同一字体族的 `@font-face` 可以用 `unicode-range` 为不同文字提供分包字库。支持单个码位、闭区间、末尾通配符及逗号分隔的并集。每个字库只用于声明范围与实际字形覆盖的交集，同样式有重叠时优先用后声明且能绘制该字素的字库。缺字沿字体列表继续查找。Mac 回归用拉丁字母与希腊字母混排验证了重排 XHTML、固定 SVG，以及固定页的逐字坐标、选区和 CFI。M5 iPad 模拟器上的字体诊断核对了同一组分包字库的使用顺序。 [CSS 字符范围与复合字体](https://www.w3.org/TR/css-fonts-4/#unicode-range-desc)

固定版式 SVG 的文字可按作者指定的 `inline-size` 自动折行。百分比在横排中以视口宽度为准，在竖排中以视口高度为准。SVG 层按 `white-space`、`word-break`、`overflow-wrap` 和实际字形的进宽安排换行，并逐行应用对齐及作者指定的行高。启用溢出裁剪时，字形、文字选区和命中区域共用裁剪后的几何。折行前后的书内文字定位共用原文偏移。 [SVG 自动折行](https://www.w3.org/TR/SVG2/text.html#TextLayoutAutoWrapped)

书页声明 `text-overflow: ellipsis` 时，原生绘制在溢出行的阅读方向末端留出省略号的位置。横排依双向文字的实际显示顺序决定保留哪些字形，竖排使用纵向的省略号。省略号沿用文字元素的字体、填色和描边。选区仍对应绘制出的原文字，搜索和朗读使用完整原文。被省略字词的搜索结果和书内位置跳转到对应行的省略号。 [SVG 文字溢出规范](https://www.w3.org/TR/SVG2/text.html#TextOverflowProperty)

固定版式 SVG 的 `shape-inside` 可用圆、椭圆、多边形和 SVG 图形指定排版区域。图形可位于本页或 EPUB 书包内，按声明顺序接续正文。每行按形状内的可用区间折行，绕开路径镂空和 `shape-subtract` 排除区，并应用 `shape-padding` 和 `shape-margin`。横排遵循实际文字方向，竖排支持两种列推进方向。绘制、链接和选字使用同一裁剪路径，全文搜索和朗读继续使用原文。 [SVG 2 候选推荐规范的形状排版](https://www.w3.org/TR/2018/CR-SVG2-20180807/text.html#ShapeInsideProperty)

旧版 Inkscape 的 `flowRoot` 使用同一套原生形状排版。阅读器按顺序处理 `flowRegion` 的轮廓以及局部和全局排除区，保留 `flowPara` 段落、空段落、`flowSpan` 行内样式，以及 `flowLine` 和 `flowRegionBreak` 指定的换行与换区。区域轮廓沿用 Inkscape 的排版用途。选字、搜索和书内定位以原 SVG 的节点与字偏移为准。 [SVG 1.2 流式文字草案](https://www.w3.org/TR/2004/WD-SVG12-20041027/flow.html) · [Inkscape 旧版流式文字实现](https://sources.debian.org/src/inkscape/0.47.0-2/src/sp-flowtext.cpp)

矩形和椭圆的百分比半径按当前 SVG 视口的对应轴计算。`auto` 使用另一轴已解析的长度，显式零半径使矩形保持直角或使椭圆为空。图形绘制、裁剪和链接命中使用同一条路径。 [SVG 几何属性](https://www.w3.org/TR/SVG2/geometry.html#RxProperty)

SVG 路径支持紧凑数字、指数和相邻弧标志。路径数据遇到语法错误时，绘制截至错误前的最后一段完整线段，后续图形和正文继续显示。空路径不绘制。书页、书包内 SVG、裁剪、路径文字和点按命中共用解析出的几何。CSS `path(...)` 继续要求完整有效的路径。 [SVG 路径解析与错误处理](https://www.w3.org/TR/SVG2/paths.html#PathDataErrorHandling)

### 路径、基线与路径文字

固定版式 SVG 的 `d` 几何可由行内样式或书包内样式表指定。有效的 `path(...)` 或路径字符串按 CSS 层叠覆盖原属性，支持自定义属性、显式继承和 `none`。声明语法无效时沿用层叠中优先级较低的有效几何。变量展开后仍无效的几何按初始值处理。引用实例、裁剪、路径文字和书内链接共用计算后的图形。 [SVG d 几何属性](https://www.w3.org/TR/SVG2/paths.html#TheDProperty) · [CSS d 属性](https://developer.mozilla.org/en-US/docs/Web/CSS/Reference/Properties/d)

固定版式 SVG 的 `foreignObject` 在指定矩形内使用原生 XHTML 排版。段落、图片、表格、公式和内嵌 SVG 随外层图形一起变换和裁剪。选区、链接命中和图形位置使用相同的变换，文字保留原书的位置和 CSS 颜色。书包中作为图片使用的 SVG 也绘制其内嵌的静态 XHTML 文字。 [SVG 内嵌内容规范](https://www.w3.org/TR/SVG2/embedded.html#ForeignObjectElement)

固定版式书页和书包内独立 SVG 支持 `switch` 条件分支。阅读器按文档顺序选取符合系统语言和所需扩展的第一个图形分支。语言支持区域和文字子标签匹配，扩展支持静态 XHTML 与 MathML。绘制、选区、链接和正文检索共用选中的分支，保留该分支在原件中的 CFI 路径。重启后系统语言发生变化时，阅读器按当前语言重新建立正文索引。 [SVG 条件处理](https://www.w3.org/TR/SVG2/struct.html#ConditionalProcessing)

固定版式 EPUB 的原生阅读器支持 SVG `text` 和 `tspan` 的基线坐标、文字对齐、字体、填色和图形变换，以及逐字 `x`、`y`、`dx`、`dy` 和 `rotate` 列表。列表按 Unicode 码点及嵌套关系应用，组合字符和连字保留 HarfBuzz 的塑形结果。绘制、选字、书内链接和高亮共用坐标变换，固定页缩放后仍能用原 CFI 返回同一段文字。 [SVG 文字规范](https://www.w3.org/TR/SVG2/text.html)

固定页横排 SVG 使用 `dominant-baseline` 与 `alignment-baseline` 指定字母、居中、悬挂、表意文字和数学基线，以及文字顶边或底边。HarfBuzz 提供字形与字体基线度量，旧版 SVG 的 `text-before-edge` 和 `text-after-edge` 分别对齐文字顶边和底边。`baseline-shift` 支持上标、下标、长度与基于行高的百分比。嵌套偏移相加，后续文字沿用各自的基线。路径文字沿曲线法线应用偏移，绘制、裁剪、选区和链接共用位移后的字形几何。 [SVG 基线规则](https://www.w3.org/TR/SVG2/text.html#DominantBaselineProperty) · [CSS 基线偏移](https://www.w3.org/TR/css-inline-3/#baseline-shift-property)

`textLength` 按作者指定的长度调整固定页文字。默认的 `spacing` 调节字形间距，`spacingAndGlyphs` 同时沿行进方向缩放字形。嵌套片段先计算自己的长度，再作为整体参与外层调整。排版使用字形簇的前进距离，重音和连字保留原有塑形。调整后的几何用于文字对齐、路径排字、字形裁剪、选区和链接命中。Mac 适页与原尺寸回归核对了两种调整方式、嵌套片段、从右到左的文字、组合重音及 CFI。iPad 模拟器从书库打开样书，按截图核对字形和裁剪，并长按调整后的文字打开选区菜单。 [SVG 文字长度与定位](https://www.w3.org/TR/SVG2/text.html#TextElement)

SVG 文字的填色和描边支持实色、渐变及重复图案，各自应用透明度。HarfBuzz 提供塑形后的字形及原文范围，SVG 层沿用图形的渐变、图案和描边规则绘制定位后的字形轮廓。`objectBoundingBox` 使用整个 `text` 元素的字形盒，单独定位的 `tspan` 和 `textPath` 也共用这个坐标系。渐变和图案可引用当前文档或 EPUB 书包内的定义，来自样式表的相对引用按样式表位置解析。失效引用沿用作者指定的后备颜色，无后备时保留文字几何。`paint-order` 决定描边位于填色上方或下方，线宽、接角、虚线和 `non-scaling-stroke` 沿用图形的描边计算。选区、链接及 CFI 继续采用字形对应的原文范围。 [SVG 文字绘制](https://www.w3.org/TR/SVG2/text.html#TextRenderingOrder) · [字形包围盒](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes)

原生 `textPath` 的对齐排版支持内联路径，也支持引用同页或书包内独立 SVG 的路径及基本图形。引用形状按文字所在视口解释长度和百分比，应用形状自身的变换。独立 SVG 资源以静态方式解析，使用该文件内嵌的样式，只提取被引用形状的几何。按路径长度计算起始偏移，以字形中心处的切线和法线确定位置和朝向，支持反向行进、单闭合路径绕行及开放路径裁切。同一个字形变换用于绘制、命中、选区、高亮和书内链接。路径定义可放在 `defs` 内，局部几何可通过 `use` 实例化。 [SVG 路径文字规范](https://www.w3.org/TR/SVG2/text.html#TextPathElement)

`textPath method="stretch"` 取 HarfBuzz 塑形后的字形轮廓，将轮廓各点沿路径的法线重新定位，再交给绘制后端填充。选区底色、高亮、文字命中、裁剪和蒙版复用同一套曲线映射，书内链接与批注继续使用原文字范围。一个字形组没有可用轮廓时沿用切线定位。 [SVG 拉伸排版规则](https://www.w3.org/TR/SVG2/text.html#TextPathElementMethodAttribute)

### 图像、实例和嵌套视口

固定页中的 SVG 位图先在其自身坐标系内按 `preserveAspectRatio` 裁切、等比对齐或拉伸，再应用旋转、镜像和页面缩放。点击时将触点反向映射到实际画出的区域，链接热区与位图同幅变化。 [SVG 图片规范](https://www.w3.org/TR/SVG2/embedded.html#ImageElement)

SVG `image` 的 `transform-box: fill-box` 和 `stroke-box` 都以 `x`、`y`、`width`、`height` 确定的图片定位矩形为参考。省略一项尺寸时可按资源比例推算。百分比位移和变换原点基于定位矩形，图片在矩形内的对齐、裁切或留白再随变换一起绘制。位图、外部 SVG 和缺图时的替代文字沿用相同坐标，图片链接和书签使用变换后的绘制区域。 [CSS 变换参考框](https://www.w3.org/TR/css-transforms-1/#transform-box) · [SVG 嵌入内容定位](https://www.w3.org/TR/SVG2/embedded.html#Placement)

旧版原生预检会拒绝带图片变换参考框的样书。Mac 适页和原尺寸回归核对了旋转位图、按固有比例确定高度的 SVG 图片、图片留白、图形书签和缺图替代文字。iPadOS 27.2 的 M5 模拟器使用 Release 阅读器从系统文件入口打开样书，截图确认了两幅图片的显示比例。点按留白留在第 1 页，点按实际画出的位图进入第 2 页。入库 EPUB 与输入文件的 SHA-256 一致。

原生 SVG `use` 可复用同页的图形、图形组、符号和嵌套 SVG，也可指向书包内独立 SVG 的片段或根元素。每个实例独立应用位置、变换、视口尺寸、纵横比及裁剪，符号可用 `refX` 和 `refY` 指定定位点。子元素继承引用处的样式，并在定义所在文档内匹配样式表。跨文件传入的渐变和图案沿用原声明所在文档的引用。缺失、循环和书包外引用按空图形处理。实例内的装饰文字随图形绘制，正文按原有范围选取。书内链接和图形定位使用裁剪后的实例几何。 [SVG 图形复用规范](https://www.w3.org/TR/SVG2/struct.html#UseElement)

固定版式 SVG 的 `image` 和 XHTML 的 `img` 可以显示书包内独立的 SVG 图片。阅读器优先识别 EPUB 清单中的媒体类型，给图片分配独立视口，以原生路径绘制图形、文字、渐变和局部裁剪。SVG `image` 按父元素指定的对齐、裁切和变换放置，XHTML `img` 使用图片自身的视口比例设置。图片以静态资源绘制，内部文字、链接和外部资源不进入宿主书页的阅读顺序或点击流程。原有图片预览复用同一绘制过程。 [EPUB 媒体类型](https://www.w3.org/TR/epub-33/#sec-core-media-types) · [SVG 图片处理模式](https://www.w3.org/TR/SVG2/conform.html#processing-modes-for-svg-sub-resource-documents)

固定版式书页的 XHTML `object` 可以显示书包内可解码的静态 SVG 或位图，沿用插图尺寸、裁剪、图片详情和书内链接。图片成功读取时，替代内容退出绘制和正文索引。图片缺失、损坏或类型无法显示时，使用书中原有的替代内容，保留原文锚点。远程资源和活动文档由原书的替代内容承接。 [HTML object 元素](https://html.spec.whatwg.org/multipage/iframe-embed-object.html#the-object-element)

SVG 插图可以引用同一书包内的位图和其他 SVG，包括 `foreignObject` 中的 XHTML 图片和 CSS 背景图。相对路径按声明所在文件解析。内层图片沿用各自的尺寸、纵横比、裁剪和变换。同一子图可在多个位置独立绘制。缺失资源沿用原有替代内容规则，循环引用停止在重复的分支。书页与图片详情共用这套绘制逻辑。 [SVG 图片引用](https://www.w3.org/TR/SVG2/embedded.html#ImageElement)

图像引用中的 `data:` 地址可携带 Base64 或百分号编码的图片字节。SVG 图片、XHTML 插图、CSS 背景与蒙版及 SVG 滤镜的图片输入复用原生图片读取。内嵌 SVG 拥有自己的视口和局部片段，内部图像也可直接使用数据地址。位图按实际格式和像素上限校验，内嵌 SVG 和位图的解码字节上限分别为 4 MiB 和 16 MiB。损坏或不支持的图片沿用宿主的替代内容。普通书内链接继续按原件的章节和锚点定位。 [EPUB 数据地址](https://www.w3.org/TR/epub-33/#sec-data-urls) · [RFC 2397](https://www.rfc-editor.org/rfc/rfc2397.html)

嵌套 `svg` 先在父级用户坐标中确定视口的位置与尺寸，再以自己的 `viewBox` 和 `preserveAspectRatio` 映射子元素。各层子元素的百分比以最近的视口为基准。默认裁切跟随视口的旋转或其他仿射变换，并与 `clipPath` 取交集。可见溢出沿用外层裁切。绘制、链接命中、文字选区与图形定位共用这些几何。蒙版内容以及书包内嵌入的 SVG 图片也采用这套视口变换。 [SVG 嵌套视口](https://www.w3.org/TR/SVG2/coords.html#EstablishingANewSVGViewport) · [SVG 溢出规则](https://www.w3.org/TR/SVG2/render.html#OverflowAndClipProperties)

### 变换参考盒与图像采样

原生 SVG 支持样式表和行内 CSS 声明的二维平移、旋转、缩放、错切及矩阵列表。百分比平移和 `transform-origin` 以最近的 SVG 视口为基准。对于基础图元，作者可用 `transform-box: fill-box` 或 `stroke-box` 指定填充盒或描边盒。XHTML 中最外层 SVG 的 CSS 旋转使用其布局盒确定默认中心和裁切位置。变换同时作用于图形、文字、路径文字、裁剪及实例，绘制、选区、书内链接和图形书签共用变换后的坐标。 [CSS 二维变换](https://www.w3.org/TR/css-transforms-1/#transform-property) · [CSS 变换原点与参考盒](https://www.w3.org/TR/css-transforms-1/#transform-origin-property)

SVG 文字的 `fill-box` 取排版后字形格的整体包围盒，`stroke-box` 还计入字形的描边范围。虚线图样和描边透明度不改变参考框。百分比位移和旋转原点按同一文字元素的参考框计算，绘制、原文选区、书内链接及作为裁剪素材的字形按相同变换定位。 [SVG 包围盒规范](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes) · [CSS 变换参考框](https://www.w3.org/TR/css-transforms-1/#transform-box)

SVG 图组 `g` 和链接容器 `a` 的 `fill-box` 使用子元素变换后的几何边界，`stroke-box` 还计入完整描边。子组、`use` 实例和嵌套 SVG 的几何先换算到组内坐标。裁剪改变可见区域及命中范围，参考框依旧取裁剪前的几何。`display: none` 的子元素不参与计算。 [SVG 容器包围盒](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes) · [CSS 变换参考框](https://www.w3.org/TR/css-transforms-1/#transform-box)

SVG `use` 实例可指定自己的 `fill-box` 或 `stroke-box`。先按 `x`、`y` 和实例视口定位引用内容，再以实际图形及完整描边的边界计算百分比位移和旋转原点。引用书包内文件时，使用该文件的样式以及实例传入的 CSS 变量。实例上的裁剪、书内链接和书签沿用最终绘制坐标。 [SVG 实例定位](https://www.w3.org/TR/SVG2/struct.html#UseElement) · [SVG 包围盒](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes)

固定页的 SVG 矢量图形由 Core Graphics 绘制。`path` 的椭圆弧按端点、半径、旋转与弧长和扫向标记计算，支持相对坐标、紧凑标记及半径修正。矢量路径的填充、描边、书内链接热区和图形书签使用同一份变换后的几何。[SVG 路径规范](https://www.w3.org/TR/SVG2/paths.html#PathDataEllipticalArcCommands)

固定书页内的 SVG 图元、嵌套视口、嵌入内容和 `use` 定位可用 `calc()`、`min()`、`max()` 和 `clamp()` 计算尺寸。百分比按 SVG 视口的宽、高或归一化对角线解析。绘制、裁剪和书内链接使用相同的计算结果。 [SVG 几何属性](https://www.w3.org/TR/SVG2/geometry.html) · [CSS 数学函数](https://www.w3.org/TR/css-values-4/#math)

SVG 图形按继承后的 `shape-rendering` 提示绘制填充和描边。`crispEdges` 和 `optimizeSpeed` 关闭这些路径边缘的抗锯齿，`geometricPrecision` 开启抗锯齿，`auto` 沿用系统绘制设置。提示在绘制时作用于各图形，书页坐标、书内链接热区和文字选区沿用原版几何。 [SVG 图形渲染提示](https://www.w3.org/TR/SVG2/painting.html#ShapeRendering)

固定页中 SVG `image` 元素加载位图时，按 SVG 属性和 CSS 层叠结果应用 `image-rendering`，包括继承、CSS 变量及旧稿使用的 `optimizeSpeed`、`optimizeQuality`。`crisp-edges` 使用最近邻，`smooth` 和 `high-quality` 使用不同的平滑采样设置，`auto` 沿用绘制环境的采样。`pixelated` 根据各轴的实际设备像素选择最近的整数倍，在整数倍上保留像素边缘，非整数倍再作一次轻度平滑。中间缓冲区超过 4,194,304 像素时直接使用最近邻。嵌套 SVG 保留独立样式，由内部的位图元素决定采样。链接及裁剪继续使用元素的原版几何。 [SVG 图像绘制提示](https://www.w3.org/TR/SVG2/painting.html#ImageRendering) · [CSS 图像缩放](https://www.w3.org/TR/css-images-3/#the-image-rendering)

固定页按 SVG 的绘制顺序和元素计算后的 `pointer-events` 确定书内链接、图片预览和指针取字的目标。`none` 允许点按穿过装饰，其他模式可按填充、描边或图形包围盒响应，使用同一几何变换和裁剪。未绘制的路径也可按作者指定的模式作为热区，透明度独立用于绘制，`visibility` 只限制要求可见的命中模式。文字按字格命中，禁止指针交互的可见文字仍可从原文搜索或用书内位置找回。 [SVG 点击区域规范](https://www.w3.org/TR/SVG2/interact.html#PointerEventsProperty)

### 文字、描边与标记

固定版式的 SVG 文字在 `display:none` 的图形组或 XHTML 容器内时，从搜索、无障碍正文和朗读中跳过。SVG `visibility:hidden` 同样排除这些文字，并保留字形的排版空间。子段显式设为 `visibility:visible` 时可绘制、选取、搜索和朗读。原文范围和 CFI 保持一致，已有索引在下次书内搜索时更新。 [SVG 渲染树与可见性](https://www.w3.org/TR/SVG2/render.html#VisibilityControl)

固定页在解析 SVG 文字时遵循样式级联。设为 `display:none` 的内联文字及其子元素退出字形排版，后续可见字符继续使用该文字元素的坐标列表。复用文字生成的裁剪轮廓也按可见排版生成。可见字符的 CFI 沿用原书节点路径和节点内偏移。 [SVG 文字排版与可见性](https://www.w3.org/TR/SVG2/render.html#VisibilityControl)

描边先在图形自己的坐标系中应用线宽、端点、接角和虚线样式，再把描边轮廓变换到页面坐标系。绘制、书内链接命中和图形定位共用轮廓。回归覆盖非等比变换、虚线空隙、路径长度校准及填充和描边透明度。

SVG 图形的 `paint-order` 可指定填充、描边和路径标记的先后顺序，省略的操作按默认次序补到末尾。图形的整体透明度、裁剪和滤镜应用于绘制完成的组合。`vector-effect="non-scaling-stroke"` 在 SVG 外层视口中计算线宽、端点、接角和虚线，因此书内的非等比缩放和错切保持线宽。使用描边宽度作为单位的标记也在该视口设置尺寸。描边的渐变继续使用原图形的坐标，点击采用实际的描边轮廓。阅读器的适页和放大仍整体缩放固定书页。 [SVG 绘制顺序](https://www.w3.org/TR/SVG2/painting.html#PaintOrder) · [SVG 矢量效果](https://www.w3.org/TR/SVG2/painting.html#VectorEffects)

SVG 描边的线宽、虚线段长度和起始偏移支持 `calc()`、`min()` 等 CSS 计算。虚线列表可用空格或逗号分隔，函数内部的空格和逗号仍参与计算。百分比按 SVG 视口的归一化对角线解析，`pathLength` 继续校准虚线及偏移。图形显示、点击区域和按线宽缩放的路径标记共用计算结果。Mac 适页与原尺寸回归均核对了虚线及间隙的像素、书内链接命中、标记尺寸和字形描边。 [SVG 描边与虚线](https://www.w3.org/TR/SVG2/painting.html#StrokeProperties) · [CSS 计算](https://www.w3.org/TR/css-values-4/#calc-notation)

SVG 图表的 `marker-start`、`marker-mid` 和 `marker-end` 按原路径顶点绘制起点、接点及终点标记。自动方向由相邻曲线切线确定，起点可反向，也可指定固定角度。椭圆弧转成 Core Graphics 曲线后，标记仍只落在作者声明的顶点。标记可继承自父图形，可引用同文档或书包内 SVG 定义，按线宽或用户坐标设置尺寸，并应用独立视口、参考点和默认裁剪。标记内图形的 `context-fill` 和 `context-stroke` 使用引用图形的填充或描边，渐变沿用该图形的坐标。标记作为装饰绘制，正文选区、图形书签和链接命中继续使用原图形。 [SVG 标记规范](https://www.w3.org/TR/SVG2/painting.html#Markers)

### 渐变与颜色插值

图形填充和描边可直接引用同一文档或书包内独立 SVG 的线性与径向渐变，本页的渐变也可引用书包内的模板。CSS 相对路径基于声明所在的样式表，纯片段仍在当前文档查找。Swift 在各定义所属文档内解析色标样式，继承的色标从使用模板的渐变取得 `currentColor`。外部 SVG 按静态资源解析，允许其模板继续引用同文件中的定义。无效的画笔地址使用作者指定的后备颜色，省略后备颜色时保留透明。Core Graphics 按引用处元素的包围盒或 SVG 用户坐标绘制，并将渐变裁在填充或描边轮廓内。线性渐变和焦圆位于终止圆内的径向渐变支持延伸、重复及镜像延伸。焦圆越界时，径向重复和镜像也按原始圆的位置与半径绘制，锥形着色区或等半径条带之外保持透明。焦圆内切时，Swift 根据通过切点的圆直接计算重复或镜像的渐变位置。切线外侧及重复周期小于采样间距的区域使用色标按区间长度加权后的平均色，沿用作者指定的插值色彩空间和透明度。 [SVG 渐变规范](https://www.w3.org/TR/SVG2/pservers.html#RadialGradients) · [CSS 相对 URL](https://www.w3.org/TR/css-values-4/#relative-urls)

焦圆越界另用合成固定版式 EPUB 回归，覆盖扩张锥形、收缩锥形和沿轴平移的等半径圆，核对周期前后的色值、锥外透明、圆完全覆盖时的空白以及图形内链接。iPad 模拟器从书库打开样书，截图复核了重复填充、镜像描边和锥形区域之外的底色。

焦圆内切样书在 Mac 的适页和原尺寸回归中检验了切线两侧、带旋转的镜像描边、线性 sRGB 平均色、透明度和原图形链接。iPad 模拟器从书库打开同一份样书并对照实际页面色值。

图形填充和描边支持引用同一文档或书包内独立 SVG 的 `pattern`。图案按 `patternUnits` 计算起点和单元尺寸，按 `patternContentUnits` 或 `viewBox` 排布单元内的图形，并应用 `patternTransform`。图案可继承模板，独立 SVG 内的样式和引用按该文件解析。Core Graphics 按绘制密度生成单个图案单元，再重复绘制并裁在填充或描边轮廓内。单元内的图形、文字和图片按原绘制顺序合成，装饰文字不进入书页的可选正文。无效或循环引用沿用作者提供的后备颜色。 [SVG 图案规范](https://www.w3.org/TR/SVG2/pservers.html#Patterns)

固定页支持引用同一文档或 EPUB 书包内独立 SVG 的 `clipPath`。裁剪以引用处的 SVG 坐标或目标图形及图形组的未裁剪包围盒计算。CSS 相对地址基于声明所在的样式表。独立 SVG 以静态方式解析，形状与裁剪文字使用定义所在文件的内嵌样式，其内部引用在同文件内解析。引用失效时绘制原图形。裁剪定义内的形状、文字和直连 `use` 实例按各自填充规则求并集，嵌套裁剪按交集生效。文字轮廓沿用原生排版的字体、逐字变换和 `textPath`，并按 `use` 实例的样式继承规则排版。裁剪使用字形轮廓，文字的填色、描边和透明度不参与计算。正文绘制、图文链接、图片预览、文字选区和图形书签使用同一裁剪路径。字形的镂空处没有墨迹，也没有链接热区。完全不可见的图形没有可跳转位置。对于彩色 Emoji 等仅含位图的字形，阅读器从字形位图覆盖率提取裁剪轮廓。采样按字形自身尺寸进行，适用于 `objectBoundingBox`、`use` 和沿路径拉伸的文字。位图中的镂空保留为透明区域，绘制、链接命中与图形锚点共用同一轮廓。 [SVG 裁剪规则](https://www.w3.org/TR/css-masking-1/#svg-clipping-paths) · [SVG 静态资源](https://www.w3.org/TR/SVG2/linking.html#processingSubresourceDocument)

### 裁剪与引用

固定 SVG 图形和有独立布局盒的 XHTML 元素支持 CSS `clip-path` 的 `circle()`、`ellipse()`、`inset()`、`polygon()`、`path()`、`rect()`、`xywh()` 和 `shape()`。圆角可指定各角的水平及垂直半径，路径及多边形可使用不同的填充规则。百分比及常用长度单位按选定的参考框解析。固定 XHTML 使用排出的盒模型，SVG 使用填充边界、描边边界或最近 `viewBox` 的坐标。裁剪随元素变换并与父级裁剪取交集，绘制、点击、选区和图形定位共用结果。 [CSS 裁剪属性](https://www.w3.org/TR/css-masking-1/#the-clip-path) · [CSS 基本形状](https://www.w3.org/TR/css-shapes-1/#basic-shapes)

书页裁剪定义内的 `use` 可直连本页或书包内 SVG 的基本图形和文字。实例沿用引用处的字体及 CSS 变量，并按定义文件解析图形自身的样式、变换和局部裁剪。指向图形组、另一个实例或缺失目标时，忽略该裁剪定义并保留书页。循环中的裁剪定义按失效引用处理。环外的裁剪引用环内定义时，仍使用自身轮廓。裁剪素材不加入选区或阅读顺序。 [SVG 裁剪定义](https://www.w3.org/TR/css-masking-1/#ClipPathElement) · [SVG 循环引用](https://www.w3.org/TR/SVG2/linking.html)

裁剪声明先通过语法检查，再参与层叠。无效声明让有效的样式表、行内声明或 SVG 呈现属性继续生效，其相对路径仍按原声明所在文件解析。层叠选中的声明在变量代换后才失效时，采用初始值 `none`。SVG 的无效呈现属性也按无裁剪处理，书页仍可正常打开。显式 `inherit` 取父元素的计算值，在当前元素的参考框内绘制。 [CSS 语法错误处理](https://www.w3.org/TR/css-syntax-3/#error-handling) · [CSS 变量代换](https://www.w3.org/TR/css-variables-1/#invalid-variables)

`shape()` 支持移动、直线、水平线、垂直线、二次与三次贝塞尔曲线、平滑续接、椭圆弧和闭合，支持绝对位置及相对前一端点的位移。曲线控制点可相对参考框、曲线起点或终点，多个子路径可形成镂空。裁剪尺寸、位置、半径、路径坐标和弧的旋转角支持嵌套的 CSS 数学表达式。长度与百分比按裁剪参考框计算，同类型值的比值得到数值，角度在计算时统一为弧度。除 `calc()`、`min()`、`max()`、`clamp()` 外，还支持步进取整与取余、三角与反三角函数、幂与对数、平方根、向量长度、绝对值及符号。裁剪轮廓、文字选区和链接命中使用同一计算结果。 [CSS 参数化路径](https://www.w3.org/TR/css-shapes-1/#shape-function) · [CSS 数学表达式](https://www.w3.org/TR/css-values-4/#math)

固定页裁剪中的 `vw`、`vh`、`vi`、`vb`、`vmin`、`vmax` 及其 `sv`、`lv`、`dv` 变体统一取书页原始视口尺寸。百分比按所选裁剪参考框计算，例如嵌套图形的 `viewBox` 或元素包围盒。横排固定页的绝对裁剪位置支持逻辑起点与终点，水平方向随 `direction` 或 `dir` 改变，`shape()` 的相对位移仍按物理坐标计算。XHTML 和 SVG 的绘制与链接命中共用解析后的裁剪路径。 [CSS 视口单位](https://www.w3.org/TR/css-values-4/#viewport-relative-lengths) · [CSS 位置关键字](https://drafts.csswg.org/css-values-5/#position)

原生电子书样式先按层叠规则计算 CSS 自定义属性，再将结果用于 `var()` 所在的属性。变量名区分大小写，支持 `:root`、继承、局部覆盖、嵌套备用值和循环检测。父元素先展开自己的变量，子元素继承展开后的值。SVG `use` 实例从引用处继承变量。裁剪、填色、图形尺寸和文字样式使用展开后的值，包含变量的蒙版与路径标记简写在展开后分解。变量里的相对资源地址按照使用该变量的样式表位置解析。单个值最多展开 64 KiB，超限时按无效值处理。 [CSS 自定义属性规范](https://www.w3.org/TR/css-variables-1/)

裁剪文字按字形段应用 `visibility`。隐藏文字保留字形进宽，子段显式恢复可见时，其轮廓参与裁剪和链接命中。直接文字和 `use` 引用的文字遵循同一规则。 [SVG 可见性](https://www.w3.org/TR/SVG2/render.html#VisibilityControl) · [SVG 裁剪规则](https://www.w3.org/TR/css-masking-1/#svg-clipping-paths)

### 透明度与蒙版

固定页的 SVG 对象和组、固定 XHTML 独立布局盒支持数值及百分比 `opacity`。Core Graphics 先合成背景、图形、图片、文字及子元素，再应用裁剪和整体透明度。SVG 的填充和描边在同一个透明层内合成，各自保留绘制透明度。嵌套组保留独立的作用范围，明确指定 `inherit` 时使用父元素的计算值。图形几何、正文选区和书内链接沿用原有坐标。 [SVG 对象和组的透明度](https://www.w3.org/TR/SVG2/render.html#ObjectAndGroupOpacity) · [CSS 透明度](https://www.w3.org/TR/css-color-4/#propdef-opacity)

透明度支持数值或百分比的 `calc()`、`min()`、`max()` 和 `clamp()`。百分比使用数值标量乘除，计算结果映射到 0–1 后参与合成。SVG 填充、描边、渐变色标、滤镜填色及 CSS `opacity()` 滤镜复用这套解析。 [CSS 数学表达式类型](https://www.w3.org/TR/css-values-4/#calc-type-checking)

固定页的 SVG 图形、文字和组，以及 XHTML 布局盒支持 `mix-blend-mode` 和 `isolation`。每个混合对象先绘制自身内容，再按绘制顺序与所属组内已绘制的内容混合。滤镜、裁剪、蒙版与整组透明度沿用原生合成，`isolation: isolate` 内的混合从透明背景开始。SVG 的二维变换与单独裁剪保留组外背景。按需隔离书页和作为图片使用的独立 SVG，使阅读器纸张和图片宿主留在合成范围之外。XHTML 多层背景支持 `background-blend-mode`，按原列表位置配对并重复较短的模式列表，在同一个盒子的背景色和图层之间混合。链接、书签和选区使用原有图形与文字几何。 [CSS 合成与混合](https://www.w3.org/TR/compositing-1/)

固定页支持引用同一文档或 EPUB 书包内独立 SVG 的 `mask`。蒙版范围和内容可分别使用目标图形的包围盒或引用处的 SVG 坐标。CSS 相对路径基于声明所在的样式表。独立 SVG 以静态方式解析，内部渐变、裁剪、图形引用与嵌套蒙版在同一文件中解析，引用失效的蒙版按全透明覆盖率合成。Core Graphics 复用原生图形、渐变、图片、排版后的文字和嵌套组合绘制蒙版，再按透明度或亮度计算覆盖率。亮度支持 sRGB 与线性 RGB，`mask-mode` 可覆盖源蒙版的 `mask-type`。覆盖率在目标组已合成后应用，绘制时按可见范围及设备像素生成蒙版。蒙版文字按定义文件的内嵌样式排版，支持逐字旋转与 `textPath`，并保存在独立绘制文本中。正文阅读顺序、搜索和选区使用书页原文。图形书签和链接保留原有几何，裁剪路径继续限制点击。[SVG 蒙版规则](https://www.w3.org/TR/css-masking-1/#svg-masks) · [蒙版覆盖率计算](https://www.w3.org/TR/css-masking-1/#mask-processing)

CSS 可通过 `mask` 或 `mask-image` 为固定页图形或独立排版的 XHTML 元素指定多个书内蒙版，SVG `mask` 引用和位图可在同一个列表里使用。各层先按 `mask-mode` 转成覆盖率，再从最底层向上合成，支持 `add`、`subtract`、`intersect` 和 `exclude`。整组覆盖率一次性用于正文。列表中的 `none` 和失效引用视为透明层，单独的 `none` 关闭蒙版。逐层解析 CSS 相对地址，并限制引用展开量、离屏分辨率和像素处理量。 [CSS 蒙版图层合成规则](https://www.w3.org/TR/css-masking-1/#the-mask-composite)

CSS 位图、渐变图像和独立 SVG 图片默认用透明度作为覆盖率，可指定亮度模式。三者支持 `mask-position`、`mask-size`、`mask-repeat`、`mask-origin` 和 `mask-clip`。SVG 元素上的定位和裁切以填充、描边边界或 SVG 视口为基准，再随图形一起变换。固定 XHTML 使用实际排出的盒子和内边距。铺排支持单轴及双轴重复、等距间隔和整张平铺缩放。 [CSS 蒙版图像及定位规则](https://www.w3.org/TR/css-masking-1/#positioned-masks)

引用整个 SVG 文件作蒙版时，阅读器在独立视口内按文件自身的样式和 `preserveAspectRatio` 绘制。尺寸使用固有宽高及比例，缺少固有宽高时由 `viewBox` 比例和定位框决定。读取沿用书包内的静态 SVG 图片规则，图片中的文字、链接和脚本留在资源内部，外部图像和样式表引用不会加载。指向 `mask` 元素的片段地址沿用 SVG 蒙版规则。 [SVG 固有尺寸](https://www.w3.org/TR/SVG2/coords.html#IntrinsicSizing) · [SVG 静态资源模式](https://www.w3.org/TR/SVG2/conform.html#processing-modes)

CSS 渐变蒙版支持线性、径向、锥形及其重复形式，可与位图、独立 SVG 图片和 SVG `mask` 叠加。渐变使用实际图块尺寸，支持隐式色标位置、同色双位置和过渡提示。固定版式背景和蒙版共用插值与透明度计算，支持显式 sRGB、线性 sRGB、Display P3、线性 Display P3、Oklab 和 OkLCh。OkLCh 支持较短、较长、递增和递减的色相路径，色相独立于预乘透明度计算。Oklab 和 OkLCh 色标可在相邻色标之间补齐缺失分量。线性与径向通过 Core Graphics 着色，锥形在受像素预算约束的缓冲区内按角度采样。未指定插值空间时沿用 sRGB。 [CSS 渐变](https://www.w3.org/TR/css-images-4/#gradients) · [CSS 颜色插值](https://www.w3.org/TR/css-color-4/#interpolation)

### 滤镜与离屏绘制

固定页 SVG 可通过 `filter` 属性或 CSS 引用本文件里的滤镜定义，支持高斯模糊、偏移、纯色填充、Porter–Duff 合成、按顺序合并图层和投影。滤镜保留 `SourceGraphic`、`SourceAlpha` 和前序命名结果，在元素自己的坐标中应用 `filterUnits`、`primitiveUnits` 和各步骤的裁切范围。Accelerate 分别处理横纵模糊，Core Graphics 按 sRGB 或线性 sRGB 合成后再应用裁剪、蒙版和整组透明度。离屏图像按设备像素生成并限制像素预算。链接和文字选区继续以原图形和字形的几何为准。 [SVG Filter Effects](https://www.w3.org/TR/filter-effects-1/)

SVG 高斯模糊的 `edgeMode` 支持透明延伸、复制同侧像素和环绕到相反边缘。取样边界以输入步骤的区域为准，绘制仍受当前步骤和滤镜区域裁剪。横纵强度独立计算，小半径用离散高斯权重，大半径用三次盒式卷积。两轴均为零时保留原图。横纵取样复用预乘色值及步骤色彩空间，书内链接仍以原图形为准。 [SVG 高斯模糊规范](https://www.w3.org/TR/filter-effects-1/#feGaussianBlurElement)

颜色滤镜支持 `feColorMatrix` 的自定义矩阵、饱和度、色相旋转和亮度转透明度，也支持 `feComponentTransfer` 对 RGBA 各通道分别使用查表、阶梯、线性和伽马函数。颜色矩阵和通道函数在解除预乘后计算，再按输出透明度预乘。`feBlend` 按命名输入合成，支持正片叠底、滤色及其他 SVG 混合模式。`feComposite` 的算术运算直接使用预乘通道，并将输出色值限制在输出透明度内。每一步可独立指定 sRGB 或线性 sRGB，后一步按自身色彩空间读取前一步输出。 [SVG 颜色矩阵、通道与混合规范](https://www.w3.org/TR/filter-effects-1/#FilterPrimitives)

固定页支持形态滤镜 `feMorphology` 和位移贴图 `feDisplacementMap`。形态滤镜沿矩形范围分别扩张或收缩预乘 RGBA 各通道，横纵半径按 `primitiveUnits` 映射到当前像素网格。位移滤镜从第二输入读取指定的 RGBA 通道，颜色通道先解除预乘，再按位移量反向采样原图。原图保留自身色彩空间，亚像素位置以双线性插值采样。两类滤镜都可引用前序步骤，受滤镜区域与步骤裁切限制。图形链接及文字选区沿用原始几何。 [SVG 形态滤镜](https://www.w3.org/TR/filter-effects-1/#feMorphologyElement) · [SVG 位移贴图](https://www.w3.org/TR/filter-effects-1/#feDisplacementMapElement)

固定页原生支持 `feConvolveMatrix`，用于锐化、浮雕和自定义图像卷积。按书稿指定的矩阵、中心、除数及偏置计算，可在输入边沿复制、环绕或采样透明色。指定 `kernelUnitLength` 时按滤镜坐标计算采样间隔，并在设备像素网格上双线性采样。可保留原透明度，或让卷积同时处理预乘 RGBA。矩阵最多 256 项，绘制分辨率按有效系数数量受限。非法矩阵保留输入供后续步骤使用。滤镜延伸绘制区域时，书内链接仍沿用原图形几何。 [SVG 卷积滤镜](https://www.w3.org/TR/filter-effects-1/#feConvolveMatrixElement)

固定页的 `feImage` 可将书包内位图、独立 SVG 或 SVG 元素片段用作滤镜输入。独立图片按步骤视口和 `preserveAspectRatio` 放置，相对地址按滤镜定义所在文件解析。图形片段在 `primitiveUnits` 坐标中绘制，带独立视口的符号按步骤的尺寸放置。输入图像按滤镜的像素预算栅格化到 sRGB，输出受步骤区域及整个滤镜区域裁剪，可作为命名结果交给后续步骤。后续步骤各自使用指定的工作色彩空间。失效、网络及循环引用按透明输入处理。滤镜图像中的正文和链接留在素材内，点击仍对应原图形。 [SVG 图像滤镜](https://www.w3.org/TR/filter-effects-1/#feImageElement)

固定页原生支持 `feDiffuseLighting` 和 `feSpecularLighting`。以输入 alpha 作为表面高度，用 SVG Sobel 核计算边角和内部的法线，再按远光、点光或聚光的方向与强度计算颜色。`lighting-color` 和 `currentColor` 在步骤的工作色彩空间转换。采样间隔与光源位置遵循 `primitiveUnits`。漫反射为不透明图像，镜面反射的 alpha 取三个颜色通道的最大值。结果继续受滤镜区域裁剪，并可通过命名结果与原图合成。 [SVG 光照滤镜](https://www.w3.org/TR/filter-effects-1/#feDiffuseLightingElement)

固定页可用 `feTurbulence` 生成可复现的分形噪声或湍流纹理。种子、横纵基础频率、倍频层数和工作色彩空间取自书稿，`primitiveUnits` 决定纹理采用用户坐标还是对象包围盒。平铺接缝模式按参考图块调整横纵频率。滤镜像素预算按倍频层数分配，逐像素累计最多 12 层，以适配 8 位滤镜缓冲区。 `feTile` 按 SVG 坐标和输入步骤的起点、尺寸逐像素重复图块，保留图块中的透明部分。像素网格按比例缩放时，相邻的不透明图块仍连续。纹理结果可交给位移贴图等后续步骤。 [SVG 湍流纹理](https://www.w3.org/TR/filter-effects-1/#feTurbulenceElement) · [SVG 滤镜图块](https://www.w3.org/TR/filter-effects-1/#feTileElement)

SVG 图形和已有独立布局盒的固定 XHTML 元素都可以使用 CSS `filter`。原生支持模糊、亮度、对比度、投影、灰度、色相旋转、反色、透明度、棕褐色及饱和度。列表按书稿顺序执行，支持在 CSS 函数之间穿插同一文档的 SVG `url(#id)` 引用。CSS 函数使用 sRGB 计算，SVG 引用按定义使用自身的工作色彩空间，并把上一步的绘制结果用作 `SourceGraphic`。投影色可继承 `currentColor`，偏移随作者字体单位解析。固定 XHTML 的滤镜盒为绝对定位子元素提供定位基准，并将背景、文字和子元素一起合成。 [CSS Filter Effects](https://www.w3.org/TR/filter-effects-1/#FilterProperty)

滤镜列表也可引用书包内独立 SVG 的 `filter`。外部样式表中的相对地址按声明所在文件解析，纯片段仍指向当前书页。独立 SVG 使用自身的内嵌样式，以静态模式解析。旧式 `href` 和 `xlink:href` 模板可补齐滤镜区域、坐标单位及缺少的滤镜步骤。模板内的步骤沿用定义文件的样式，几何以使用滤镜的对象和视口为准。独立资源内的模板引用限于该文件。目标缺失、类型不符或模板循环时忽略整条滤镜列表，显示原图形。 [CSS 滤镜引用](https://www.w3.org/TR/filter-effects-1/#FilterProperty) · [SVG 1.1 滤镜模板](https://www.w3.org/TR/SVG11/filters.html#FilterElementXLinkHrefAttribute)

## 原文定位与区域导览

### 格式锚点

| 格式 | 存储方式 | 恢复规则 |
| --- | --- | --- |
| 重排 EPUB | 包文档中的 spine 项位置（同一资源可出现多次）、相对包根规范化的资源路径、EPUB CFI（Canonical Fragment Identifier）以及选区原文和前后文。续读附带章内与全书比例。 | 通过规范化内容树解析 CFI 并核对引文。排版变化时从相同文字位置重新分页。换版或结构地址失效时执行引文回退。 |
| 固定版式 EPUB | spine 条目标识、规范化资源路径和页内归一化坐标。有文本时附带 CFI 和引文。 | 先找对应资源和区域。缩放从归一化坐标重新计算。 |
| AZW3 | 以原件指纹、KF8 选择器版本和原书内容位置记录锚点。骨架与片段拼接时保留每段文字所属的原始记录或片段及段内偏移，偏移单位由选择器版本固定，同时保存引文。 | 两端按同一原件的结构位置恢复。解析器升级导致结构位置失效时，按唯一引文回退。 |
| MOBI | 锚点绑定原件指纹与实际使用的正文分支。混合文件的 KF8 分支复用 KF8 选择器。MOBI6 使用解压后正文中的章节起始字节位置、章内结构选区及引文上下文。 | 书内 `filepos` 按原正文的字节偏移解析，再映射到显示文字。两端重新排版后按原分支定位，失效时按唯一引文回退，无法唯一定位则保留原书签或批注。 |

### 恢复层次

下述恢复策略由宿主组织。包内 resolve 只执行严格校验，reanchor 只接受唯一匹配。目录、旧版摘要、进度近似恢复与持久化写入保留在宿主。

**续读、书签和批注的恢复。** 用户完成一次翻页或滚动后，续读记录按阅读顺序获取活动视口内首个可见正文行的可见原文起点，附短引文。跨页续读落在新布局中包含该起点的页面即可。位置书签保存创建时的原文点，文字批注保存两个完整源端点。跨段或跨资源范围分别记录两个端点所属的阅读顺序项、资源与位置。只有两端点都可还原、顺序有效，且两端点之间的完整原文通过引文校验，才能精确恢复该批注。纯图像固定页使用资源 ID 和书页内归一化坐标。接收端校验书目代次、原件指纹及正文分支，把锚点还原为本机的行范围或图像区域，文字选区核对首尾及引文后才绘制高亮。页号、像素和 HarfBuzz 字形索引只用于本机呈现。

同一原件、同一正文分支内，结构地址有效且引文吻合时，即使同一句在别处重复，也优先采用该地址。只有结构地址失效才按引文回退。解析器升级导致章节标识变化时，可在同一原件内按唯一的目录标题路径定位章节。引文回退优先在同一资源或已映射的章节中，将原文及前后文按同一 Unicode NFC 和空白折叠规则匹配。回退匹配需保留规范化字符到源区间的映射，并结合阅读顺序项、前后文和完整范围消歧。只有唯一匹配时才自动重定位。匹配有歧义或章节缺失时保留笔记和原锚点，提示用户重新定位。精确续读定位失败时，先在已映射的章节内按原来的相对位置打开；章节无法映射或旧记录缺少章内比例时，再按全书进度打开。近似续读保留原候选，书签和批注仍要求精确定位。重排 EPUB、AZW3 和 MOBI 以最后一个线性章节的末页或滚动末端作为自动读完的条件，固定版式以最后一张线性页面为准。

近似续读只有在已确认章节且章内比例有效时才采用该比例。按全书进度恢复时沿用进度条的线性阅读顺序。若进度落在脚注等非线性资源中，进入下一线性章的开头，书末则落在最后一个线性章的末尾。估算的文字位置落在完整字素的边界。仅凭全书进度推算的章节不会被标记为精确恢复。Mac 阅读窗口实测跳过非线性脚注。iPad 模拟器用缺少章内比例的旧记录恢复到全书进度对应章节，旋转后仍可见。两端核对原位置、位置版本和阅读状态均保持原值。

原生阅读器为续读和单资源文字选区保存可唯一识别的完整目录标题路径，并读取旧版已保存的同格式路径。同一原件内结构地址失效时，用该路径确定章节，再按原文及上下文核对引文。同级同名目录指向不同章节时保留原记录。相同末级标题仍可通过不同上级标题区分。Mac 阅读窗口和 iPad 模拟器均用两章同名、引文相同的样书核对了续读、书签和批注都到达指定章节。完整路径也重名时，显示定位失败并保留当前视口。

切换到另一份 EPUB 阅读版本时，按仍可唯一确定的原资源路径核对引文。OPF 清单 ID 和 CFI 包路径仅在生成它们的版本内解析。原生阅读器可使用唯一对应的完整目录路径查找已更名的资源。若章目或引文有歧义，保留书签和批注。固定图像页的坐标仅在保存它的版本中恢复。原生阅读器无法验证跨章批注的完整范围时，保留已保存的摘录。同一资源在原版阅读顺序中多次出现时，原生阅读器按 CFI 指向的具体条目恢复。目录、印刷页码和正文链接可用指向当前 OPF 的 EPUB CFI 指定书脊项与页内位置。固定页的图形目标按绘制后的坐标定位。只指向资源的链接在资源重复出现时须有明确来源，同页内部链接留在用户点按的那一处。含糊的目录和跨页链接保留当前视口与历史。原生阅读器在目标条目实际呈现后，只写入一次由书签或批注触发的续读位置。

带前后文断言的 EPUB CFI 先用解码后的源文核对 UTF-16 位置。比较按文档顺序读取字符，忽略元素边界并合并 XML 空白。若旧路径或偏移已失效，仅在原 CFI 指向的资源内有唯一匹配时恢复，且目标须能映射到可阅读文字。无匹配或有歧义时，链接保留当前阅读位置。选区两端分别核对。 [EPUB CFI 文字断言](https://w3c.github.io/epub-specs/epub33/epubcfi/)

### 固定页目标与面板路线

固定版式电子书的目录或印刷页码指向同页多个图形时，按页内阅读焦点与绘制后的锚点位置匹配当前条目，选中状态绑定条目 ID。跳转、后退和页内平移均更新同一状态。

固定版式 EPUB 的 CFI 也能用书脊项及结构路径定位无 `id` 的 XHTML 插图和 SVG 图形。目录和印刷页码为指定目标收集经过变换及裁剪的绘制边界，正文链接在跳转时按需收集。续读位置使用可见边界的中心。无法取得图形的绘制边界时，保留当前视口和跳转历史。

固定页的书内链接、目录和印刷页码可用 `#xywh` 指定像素或百分比区域。超出页边的像素矩形裁到页内，坐标无效时保持当前位置。固定页视图按可用视口适配目标矩形，经视口确认后才写入续读和跳转历史。后退恢复来源位置，离开区域后沿用常规缩放设置。前进按当前视口适配同一区域。跨端续读保存原书页和区域中心。混合版式连续滚动沿用当前比例并定位区域中心。包含 `region-based` 列表的 EPUB 在目录侧栏显示「面板」分组，按书稿顶层顺序提供可单独打开的区域。 [EPUB 区域导航](https://idpf.org/epub/renditions/region-nav/) · [媒体片段坐标](https://www.w3.org/TR/media-frags/)

从目录的「面板」分组打开条目后，翻页按钮、方向键和横向手势按书稿顶层面板顺序前后移动，可在同一页内移动，也可跨页。实体方向沿用书籍的翻页方向。到达列表边界时停止，遇到无法定位的条目时跳过。翻页过渡预览目标面板，完整进入视口后才写续读。面板间翻动沿用普通翻页的历史规则。外观菜单中的「退出面板阅读」恢复常规页面布局和所选的缩放预设。从普通目录或书内链接跳转时也回到对应的常规阅读位置。 [EPUB 区域导航](https://idpf.org/epub/renditions/region-nav/)

区域链接也可使用 `#xyr` 指定圆形、`#xyn` 指定多边形，或用 `#id=` 引用固定页中的 SVG 图形。圆形半径的百分比以原书页宽为基准，坐标则分别随页宽、页高换算。圆形与多边形使用页内可见部分的外接矩形适配视口。SVG 区域沿用原生绘制已应用变换和裁切的图形范围。找不到图形或区域完全落在页外时保持原位。 [EPUB 区域定义](https://idpf.org/epub/renditions/region-nav/)

目录保留「面板」下的作者层级。点顶层面板按整幅面板顺序翻动，点子区域则按各个最细区域的书稿顺序翻动。两条路径都可在同一页内移动或跨页。作者可在子区域列表中再次指定父面板的范围，使整幅画面成为细读中的独立一步。无目标的分组仍保留其子项，指向固定页且未指定片段的条目适配整页。后退及前进恢复对应区域和当时的翻页顺序。 [EPUB 嵌套区域导航](https://idpf.org/epub/renditions/region-nav/)

书稿提供多条区域导览时，目录在「面板」下按书稿顺序显示各条路线及其标题。第一条可用路线为默认路线。优先使用单独的 `data-nav` 资源，缺少可用路线时可以使用常规目录文档里的区域列表。点选任一路线中的区域后，翻页限制在该路线内。即使两条路线引用同一个区域，目录也会标记当前路线中的条目。后退和前进恢复当时的路线与细读层级。 [EPUB 导览路线](https://idpf.org/epub/renditions/region-nav/)

一条导览可用含两个链接的 `span` 指定相邻固定页上的跨页画面。阅读器按书稿的左右页声明摆放，未声明时沿阅读方向摆放。两页无缝拼合，按两个目标的共同外接范围适配视口。普通单页布局下也可显示这组跨页画面，窄视口会缩放整组。两个目标均可见后才更新续读。该画面在导览中只占一步，跳转历史保留两个目标，前进时按当前视口重新适配。缺页、非相邻页或区域无法定位时，直接点选保留当前位置，顺序翻页跳过该条。 [EPUB 跨页区域](https://idpf.org/epub/renditions/region-nav/)

导览续读在原书页和页内锚点之外，保存当前书稿修订、导览文档路径、作者列表中的条目位置，以及整幅面板或细读状态。Mac 和 iPad 通过原有续读记录同步这些信息。重开同一修订时核对导览条目及其对应的书页，再按当前视口重新适配单页或跨页区域。设备收到的导览定位无法核实时，按已有的页内锚点或进度恢复。旧版客户端回写同一续读事件的书目资料时，保留已有的导览位置。主动退出导览后，在常规书页进入视口时保存退出后的续读位置。

### 长引文和跨章范围

重排 EPUB、AZW3 和 MOBI 保存续读位置时，按段落和显式换行边界提取当前视口的引文，与原件重新排版后的正文使用相同规则匹配。引文及其前后文按 UTF-16 长度截取，截断处保留完整的 Unicode 字符。

跨段高亮按正文段落与换行边界采集引文。超过 4096 个规范化 UTF-16 单元的选区保存开头、结尾、完整长度与全文校验值，换版时用这些信息核对高亮的完整范围。旧笔记的引文若可能因旧版 768 单元上限而被截断，保留已保存的引文和笔记，并提示重新选取原文。

跨章高亮的结构地址失效时，可在同一原件中已确认的首尾资源之间按引文恢复。仅接受同时通过完整范围摘要校验的唯一结果，并核对 Kindle 记录中保存的原文流位置。书库回归故意移动两个结构地址，核对跨章高亮重开和重排后的首尾范围，以及导出中的完整引文。替换选区中段后，保留原批注待重新定位。Mac 阅读窗口与 iPad 模拟器均核对了首尾章的高亮边界，以及从批注侧栏返回选区起点。iPad 模拟器切换到竖屏并重新分页后，起点高亮仍覆盖同一段文字。

## 页面绘制与命中

### 一份布局，两条路径

系统和向量后端共用 [PageSpread](#冻结接口)。书内 CSS、SVG 引用、原文字节和字体匹配由解析与布局阶段解决。每个 BookPage 保存有序内容、资源和投影。平台绘制直接使用相同的 TextBlob、Paint 和变换。

### 系统与向量输出

普通页按一叶提交。连续滚动由宿主按可见单元调度。表格局部原点只减一次视口偏移，双页和卷页先对齐设备像素，再按 pageToSpread 放置。SystemBackend.draw 只同步使用 CGContext，render 创建独立图片。VectorBackend 在每叶内按顺序录制，SVG 通过 [SVGRecorder](../MVG/DESIGN.md#冻结接口) 封存子列表。SpreadRenderer 只对明确可恢复的 DrawingFailure 切换一次完整显示单元。

### Quartz 正文字形批量绘制

系统位图重放优先取正文快照中与轮廓命令逐项对应的定位字形串。GraphicsCoreHB 只提供字体数据和排版结果，GraphicsCoreHBCG 负责同字面的 CGFont 桥接。系统绘制器逐串校验字形编号与变换，翻转纵坐标后以 `showGlyphs` 一次绘制整串，随后恢复图形状态、文字矩阵和文字位置。图片仍使用原始资源域，装饰线、裁切、透明组和标注保持命令顺序。

可变字体、合成字重、逐字形变换或缺少精确字面时，保留原轮廓。不可用 PDF 隐形文字层的基准字面替代可见字面。批量路径加速已封存快照的重绘，快照构建仍保存独立轮廓用于回退与对照。两条路径的抗锯齿允许存在实测差异，按同一 RGBA 门限和透明裁切的 Alpha 总量检查。

### 共享绘制输入

1. **提取**　布局任务在页面与资源仍有效时读取实际字体、字形位置、基线、逐字形变换、画刷和原文簇。包内片段以不可变值保存有序绘制操作，包括路径、图片、定位字形、附件、裁剪、图层和变换。坐标统一为页面逻辑点，设备比例留给输出。片段可共享不可变载荷，禁止保存活动 CGContext、CTLine、CTFrame、可变章节或延迟文件读取。只能由系统等价表达的操作保留自持的系统表示并标记能力限制。
2. **持有**　两个适配器通过包内具体类型读取相同载荷。字体与图像引用指向本次打开的资源域，片段保留实际字体数据和解码资源或可独立解码的数据。系统直接消费，矢量适配器直接使用同域共享 ID。finish 冻结清单，关闭会话后快照和子列表各自保持可重放。基础模块不依赖 Metal 或 MVG。
3. **更新**　静态片段与动态片段按原顺序交错。只更新标记时沿用未变正文的放置 ID、载荷及字形簇。标记变化产生新片段 ID，旧新墨迹范围取并集。不可分割的混合组重放整个组。系统和矢量后端各自从相同输入生成输出，禁止让一个后端反解另一个的像素。
4. **发布**　先核验所有片段与资源。任意一叶不支持时丢弃整组矢量输出，用原快照从头系统绘制，保持纸张、裁切、标记和交互图一致。失败、取消和窗口换代时不替换现有结果。第一张替代画面不得依赖宿主先释放仍在显示的纹理。

### 绘制顺序

| 页面 | 从底至顶 | 命中约束 |
| --- | --- | --- |
| 正文 | 纸张、底图、浮图、高亮、选区、正文与附件、跨栏图、读音搜索 | 布局簇映射回书脊与原文 |
| 表格 | 背景、网格、高亮、选区、单元格、读音搜索 | 单元格偏移与局部滚动各计算一次 |
| 固定页 | 作者图层及 SVG、变形后高亮与选区、读音搜索 | 使用实际裁切和可见几何，中缝不命中 |

### 模式与失效

以整个显示单元为输出单位。出现不支持的滤镜、蒙版或缺字时按[统一渲染入口](#冻结接口)回退完整快照，记录实际路径。固定页缩放沿用布局，正文视口宽度改变重新排版。测试在相同裁切和比例下比对像素及逆变换后的命中，保持当前结果直至同代快照可发布。

## 跨包验收

依次对照颜色和几何、计算样式和来源、SVG 场景和命中、系统与 MVG 绘制。复用[样式](#样式与层叠)和[书内 SVG](#书内-svg)专题中的选择器、媒体、可见性、链接、图案和滤镜基准。独立文档、内联树和书包图片分别验收。未覆盖的效果按新系统绘制契约处理。书内样式或字体变动须使相关布局与搜索索引失效，纯绘制倍率变化不得改动页界、CFI 或命中位置。

## 功能验收

### 独立样本

按制书时记录的原文、版式和交互预期验收。覆盖 EPUB、AZW3、MOBI6、混合 MOBI、固定页、跨页表格与竖排注音。单栏 480 × 640 点及双栏 960 × 640 点分别检查字符覆盖、投影、页界与命中。比较同份快照在系统和向量路径的像素与几何。取消或预算不足不能发布部分页面。以下设备观测仅为样本说明，验收须记录实际版本、设备和结果。

### 格式与能力矩阵

| 用例 | 操作 | 判定 |
| --- | --- | --- |
| EPUB 导航 | 分别损坏 nav、NCX 及二者，混合目录与页码来源 | 缺项独立补齐，仍能按书脊阅读 |
| Kindle | 同一 KF8 改后缀、混合次头损坏、跨记录多字节 filepos | 正文分支唯一，损坏拒绝，普通段落无链接也能重开 |
| 隔离 | 重复规范路径、符号链接、外部实体、远程字体、循环 SVG 与超限记录 | 禁止越权请求，失败释放资源 |
| 面板 | 复用同一几何的多路线、两页配对及缺失次页 | 路线不串，整组可见才确认，直接失败不跳转，顺读跳过 |
| 连续模式 | 两种竖排、裁切脚注、重排跨章和图像叶 | 首个可见字素可复现，空白不误命中 |
| 对象 | 超宽矩阵、表头重复、多段注音 | 可读取完整对象，旧布局 ID 失效，读音与正文定位一致 |
| 绘制 | 适页和原尺寸对照系统与 MVG，强制预算不足和取消 | 对照像素、命中与资源归还，回退单列 |

### 中文排版、数学与复杂 EPUB

以下七项均在 M4 Max Mac 和 M5 iPad 运行，使用相同 SHA-256 的自制 EPUB 原件。制书时先记录预期阅读顺序、基字与注音配对、源选区、公式结构、表格网格及固定页坐标，并保存带标记的参考页。[定位规范](#原文定位与区域导览)的原文范围用于验收定位，截图用于核对版式。重排书允许两端行数和页数不同。

Mac 分别使用宽窗双栏和打开侧栏后的窄窗，以鼠标、键盘或触控板操作。iPad 分别使用竖屏单栏和横屏，在触控选区仍生效时旋转设备。每项都检查默认及放大字号。固定版式改测适页与放大。涉及续读、书签和批注的操作分别从 Mac 发往 iPad、从 iPad 发往 Mac，接收端重开原件核对。

| 场景 | 样本与操作 | 通过条件 |
| --- | --- | --- |
| 中文竖排 | 在正文写入连续编号的三列文字，声明 vertical-rl 和从右向左翻页。夹入直排标点、按原书合排的两位数字和一段横排脚注。翻过页界，跳到脚注，返回后改变窗口宽度。 | 每列从上到下、各列从右到左，编号顺序连续。数字在指定的一个字框内横排，标点和脚注方向符合样本。返回后原句可见，箭头、手势各推进正确的一页。 |
| 注音 | 一节将「重」分别标作 chóng 与 zhòng，另一节使用带声调的竖排注音符号。让一个基字组恰好落在行末或列末。搜索基字、单独搜索读音，再跨两个基字添加高亮。 | 放大或旋转后注音跟随对应基字，声调符号可见，组间不重叠。正文搜索、高亮和复制准确命中基字。按读音搜索只指向对应注音。另一端打开该高亮仍是相同的两个基字。 |
| 跨章高亮 | 在两个相邻 XHTML 文件的交界设置唯一句，并在下一章后部安排同样首尾、不同中段的干扰句。Mac 鼠标从前章末拖到后章首，iPad 长按后拖动选柄跨页，分别测试分页与连续滚动。同步后编辑批注文字，再导出摘录。 | 侧栏只有同一个批注 ID，起止端点分别命中预标的两个 spine 项，完整摘录逐字一致。两章都只绘制实际选中的范围，修改回传后仍是一条记录。取消拖选时无残留。 |
| 数学公式 | 正文并列放置行内上下标、行末分式、含根号的独立公式、带负号的 2×2 矩阵，以及一幅有替代文字的公式图。另设含未支持结构及静态替代内容的公式。离线换字号，将书签放在公式段，并高亮前文至公式后的短句。 | 上下标归属、分子分母、根号覆盖范围和四个矩阵元素位置均与样本一致。行内公式没有碰到上下行，分页不会漏掉分母或矩阵行。替代内容可读。换端后书签回到同一段，高亮完整跨过同一公式节点。 |
| 表格 | 制作含两层表头、跨行及跨列单元格、长中文和数字的多页宽表。在窄窗或竖屏移到最右列，选取含同一数字的第二个单元格，再翻到续页核对表头。 | 表头对应正确行列，合并单元格边界正确。最右列可达，横向查看表格时不误翻书页。续页表头可辨，复制或全文搜索不会多出重复表头。换端高亮仍在第二个单元格。 |
| 图文混排 | 组合页边浮动图、环绕正文、图注、跨栏大图和图后脚注链接，把图注放在分页边缘。缩窄视口、放大字体，在图注加书签，再打开脚注并返回。另测一幅无资源但有替代文字的插图。 | 图片比例正确，正文不被图片遮挡。分页后的图片和图注顺序与原书一致，图后正文连续。缺图时可读替代文字和后文，脚注返回及跨端书签均命中原图注。 |
| 固定版式 | 用 1000×1500 的固定页叠加背景图、矢量标记和可选文字，在图上预标 (250, 900)。另设一张纯图页。适页、放大并平移后点标记、选字，在纯图页相同位置设书签，再跨设备恢复。 | 页面保持 2∶3，字号调整不重排固定页。各层在缩放后仍对齐，标记及文字均可命中。纯图页书签属于同一 spine 项，保存的归一化位置为 (0.25, 0.60)，恢复后该点可见。 |

### 边界与失败用例

| 场景 | 操作与判定 |
| --- | --- |
| 竖排的列序与翻页方向 | 用内容和竖排样式完全相同的两份样书，分别声明从左向右、从右向左翻页。字号放大到预标短句恰好换列，检查该样本指定的行首行尾禁则（逗号不出现在列首、开引号不落在列尾）及合排数字。两书的列内编号和复制结果应相同，向前翻页的物理方向应相反。在第二列停读，换端后须回到该原句。 |
| 一对多注音与命中 | 同一页放置逐字注音、多字共用一条注音、无注音的相邻正文，并在另一处重复同音字。缩窄视口使长注音组移到下一列。分别点基字、搜索读音、复制整句并用 VoiceOver 浏览。读音结果应指向该组的注音节点，正文选区与复制结果仅含预标基字。读屏顺序保持组内对应关系，不能将读音附到下一组。 |
| 反向跨章和延迟载入 | 从第三章倒拖至第一章，完整覆盖第二章。推迟第一章载入，先取消一次，再完成一次。同步后在另一端删除该高亮再回传。取消时即使章节随后载入也没有记录。完成时只生成一个 ID，起止按原书顺序，第二章原文完整且只出现一次。删除后两端三章的可见标记均清除。 |
| 超大公式和替代内容 | 让宽矩阵超过列宽、高公式超过整页，再准备不受支持但有替代文字、以及无替代文字的两个节点。用触控或触控板查看右下角的预标元素，关闭放大视图并翻到下一段。记录矩阵右下角值、公式节点 ID、复制及 VoiceOver 结果。所有元素可达，节点在正文只出现一次，翻页可前进。后两节点依次显示作者替代文字和可定位提示，后续段落仍可选择。 |
| 超高表格行和重复表头 | 令带合并单元格的一行高于整个视口，在各单元格每行文字加唯一编号，续页显示重复表头。逐页前进再后退，横向滚动后从第二个同值单元格创建批注。逐格拼接各页可见的正文编号应与源数据完全一致，最后一行可达。另一端的选区属于原单元格，搜索及整表复制各只计一次源表头。VoiceOver 可为单元格读出对应表头，续页表头副本不额外占一个导航位置。 |
| 迟到的浮动图 | 保持书已离线下载，延迟解码一幅未声明尺寸的浮动图。在图注选中文字，再跳到后文的唯一句，随后让解码完成。检查环绕区结束后正文恢复整栏、图注仍属于原图。当前视口及同步续读都应保留用户最后跳到的句子。重开图注批注，选中文字仍与源端点一致。 |
| 固定版式双页命中 | 用左右页背景相似、同一归一化坐标放不同链接的对开页，另设单独封面。Mac 双页和 iPad 横屏分别在右页放大平移后命中链接并加书签，再改单页、旋转及跨端恢复。核对链接目标、左右页 spine 项和归一化坐标。点两页中缝或适页留下的空白不能命中邻页。用程序投放的基准点做正反坐标变换，往返误差最多一个设备像素。手动操作另验实际命中的源目标。 |

样书随附独立的期望清单，至少记录难例所在源节点、预期全文或逐格编号，以及固定页基准点和目标链接。两端各自对照清单，分别记录排版、命中或复制、跨端恢复的通过情况。任一方向失败都保留对应样本与步骤，双端结果分别列出。

每次记录设备与系统版本、原件指纹、视口、字号或缩放、选区操作和实际源端点。报告按场景分别给出版式与定位结果，附两端截图及期望与实际的差异。[宿主产品设计](../../docs/Product%20Design.md)第 9 节「公式保存与同步验收」用等价的 MathML 和 LaTeX 表达式对照电子书与笔记的显示效果，并核对 AI 回答新建或追加后的源码。

### 验证分层

| 层次 | 可重复检查 | 证据边界 |
| --- | --- | --- |
| 声明与数据 | 仓库根目录执行 `python3 Tests/verify-shared-contracts.py` | 两端编译接口模型和外部客户端，检查负例与指纹。未运行真实渲染 |
| 格式与排版 | 在包内导出书脊、原文范围、页界、可见几何与错误结果 | 对相同字体、配置与视口逐项核对。任一定位错误或误命中阻止该类型切换 |
| 宿主与设备 | Mac 与 iPad 真机分别跑冷开、热开、转屏或调整窗口、前后翻页、跨端重开 | 按[宿主验收](../../docs/Product%20Design.md)第 7 节记录设备结果。单独记录时延、峰值和实际绘制路径 |

### 记录与准入

按[跨包验收](#跨包验收)逐平台、逐类型比较样本预期，保留原始样本与失败原因。实书和合成书各自记录来源、版本、设备和后端。复用[宿主回归入口](../../Tests/run-reader-library-tests.sh)及[原生性能测试](../../Tests/run-reader-native-performance.py)。无设备数据时不得标记真机通过。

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

以下按功能归集历史观测。设备与版本仅描述当次环境，重新验收使用[功能验收](#功能验收)中的条件。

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
