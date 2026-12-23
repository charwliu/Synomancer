# SwiftEBook · 共享文本与定位接口

本文件规定[主设计](DESIGN.md)的文本、命中与绘制输入。所有调用方直接依赖[共享核心](../SwiftGraphicsCore/DESIGN.md)。出版物层负责文档身份和原文投影，排版层生成 TextSnapshot，系统与 [MVG](../SwiftMVG/SHARED-API.md) 后端使用同一份结果。运行时源码接口与磁盘记录分开版本化。

```swift
// Module: SwiftEBook
import SwiftGraphicsCore
import SwiftSVG
import SwiftMath

public struct EBookSpan: Sendable {
    public let spine: Int
    public let range: SwiftGraphicsCore.TextRange
    public init(spine: Int, range: SwiftGraphicsCore.TextRange) throws { fatalError() }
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
    public let text: TextSnapshot
    public let paint: Paint
    public let geometry: any TextGeometry
    public let toPage: Affine2D
    public init(text: TextSnapshot, paint: Paint, geometry: any TextGeometry, toPage: Affine2D) throws { fatalError() }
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
    func logicalRanges(for layoutRange: SwiftGraphicsCore.TextRange) throws -> [EBookSpan]
    func layoutRanges(for span: EBookSpan) throws -> [SwiftGraphicsCore.TextRange]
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
    public let resources: ResourceSnapshot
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

## 会话与渲染约定

- 只读源由宿主授权，identity 区分出版物，revision 绑定不可变字节。越界、短读、压缩炸弹、加密保护和解析失败不能提交部分结果。混合 Kindle 只选择一个分支。打开先建立书脊与导航，按请求解析和分页。缓存按修订、资源、排版和可见性分层。内存上限包含解码、页面及未释放租约，超限先逐出可回收项，仍不足报 budgetExceeded。共享任务只有最后一位订阅者离开才取消。close 幂等，取消未完成任务，拒绝新请求，已发布快照可重放。
- identity、revision 取自当前只读源。chapters 与书脊一一对应。projections 按原始资源分别投影到 text(in:) 的同一逻辑域，禁止跨缓存代次拼接。
- nil 定位到书首。每次 display 取得单调代次，按阅读序交付一或两叶。pageToSpread 与 pages 长度相等，命中按逆变换定位。重排前保存逻辑锚点，再以新视口恢复；正文、图片、装饰、选区及叠层按 content 次序绘制。placements 与 content 等长，每项标识一次放置，在同一文档修订内未变放置保持稳定。overlayRevision 独立更新，不能改变页界。仅当前代次与叠层均匹配时原子发布。previous、next 在书界为 nil，不依赖全书预分页。
- 格式层将可寻址的解码范围交给 TextProjection。书脊映射多对多，附件按几何独立命中。页面几何返回片段内真实插入点及旋转轮廓，发布文字与几何必须绑定同一 TextMapping。搜索结果按逻辑阅读顺序返回。空查询不产生匹配。

## 后端产品

```swift
// Module: EBookRenderer
import SwiftEBook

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
import SwiftEBook
import EBookRenderer
import SwiftGraphicsCore
import CoreGraphics
import MathSystemRenderer

public struct SystemBackend: SpreadBackend {
    public init(scale: Double, maxBytes: Int) throws { fatalError() }
    public func draw(_ spread: PageSpread, in context: CGContext) throws { fatalError() }
    public func render(_ spread: PageSpread) async throws -> ImageResource { fatalError() }
}
```

```swift
// Module: EBookMVGRenderer
import SwiftEBook
import EBookRenderer
import SwiftGraphicsCore
import SwiftMVG
import SVGMVGRenderer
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

系统同步入口由调用方保存目标和线程所有权，异步入口输出独立图片。向量后端每叶记录独立列表，嵌套进整组列表，借助 SVGRecorder 处理矢量子树。两后端使用相同的逻辑框和设备缩放。协调器仅对 unsupported、capacity 或 device 用同一份完整快照调用次选一次，保留原因。无效快照、取消和过期结果直接终止，禁止左右叶拼用不同代次。系统单独调用不需要加载 Metal。

## 映射链

1. 文档会话按出版物修订、版本和书脊项管理逻辑 TextIndexMap。每个 EBookSpan 必须绑定该项当前的逻辑域。位置用空范围，非空选区按书脊、逻辑偏移排序，跨章分段。跨单位先精确换算，跨域必须走投影；错误修订不能复用索引。固定页归一化位置验证在单位方框内。
2. 格式层在解码实体、折叠空白和重组节点时保存双向投影，见[原文坐标](docs/PublicationCore.md)。章节逻辑域与带属性排版域可不同。排版层仅对同一文本换算单位。增删、正规化、注音、附件及合成断字需要单独的多段投影。合成字形定位到真实源锚点，不增加正文长度。CFI、KF8 和 MOBI 原始位置不可直接作为逻辑偏移。
3. Core Text 只在平台桥内读写原生 UTF-16。宿主传入排版字符串的完整映射，切片与整行分别核对基准。输出 caret、cluster 和 coverage 的单位由请求确定。跨字体连字、竖排、RTL 和同一字素跨样式均保留实际位置。显示片段强持有字体租约，交互片段必须有 mapping。
4. 点击时逆变换到文字坐标，先找实际插入点或字形簇，再投影到章节，按字素与亲和性消歧。拖选按逻辑序向外扩到完整字素。高亮反向投影到所有相交片段，经 clusters 取可见几何，不能将不连续命中合成一个包围盒。朗读、搜索、复制和无障碍共用投影。视觉顺序不能决定选区端点。
5. EBookMVGRenderer 直接将片段的 toPage、text、paint 交给 MVGContext，变换只应用一次。系统路径保持独立，后端能力不足时按完整显示单元切换系统绘制。

## 存储与验收

新定位记录保存 schemaVersion、出版物修订与版本、spineID、原文锚点、逻辑域起算规则、单位、偏移和亲和性。固定页保存归一化点。禁止序列化映射对象、进程标识和字形序号。加载时先验证修订和书脊身份，再在同一逻辑文本上构造范围。不同修订按原文锚点和引文重新定位，歧义或失效须显式报告。

schemaVersion 为 1。以 UTF-8 JSON 编码 BookLocator 与 SavedSelection，字段和枚举使用上述 Codable 声明，逻辑文本在书脊项内按未正规化 UTF-8 字节从零计数。存储单位由 StoredPosition.text 的 utf8 标签明确，运行时仍接受三种单位。解码验证版本、非空身份、格式与锚点匹配、范围、固定点及有限值，未知版本拒绝。resolve 再验证字素边界及唯一性。跨章选择按两端之间的完整逻辑顺序恢复。以空章、重复引文、补充平面字符及固定双页验证往返。
