# SwiftPDF · 固定版面与交互

**首版接口**　[八包接口契约](../GraphicsContracts.md) · Swift 6 · macOS 14 / iOS 17

目标是逐步承接现有 Reader 的 PDF 能力。SwiftPDF 内部分 PDFCore、PDFDocument、PDFLayout、PDFText、PDFSearch、PDFAnnotation、PDFEditing。原生解码通过内部 Apple 适配层完成。PDFRenderer 定义帧请求，PDFMetalRenderer 承接现有 Metal 路径。PDFKitInteraction 只负责原生交互。后续 PDFMVGRenderer 的内容流解释和录制另行评审，本次不承诺任意 PDF 能转换为 DisplayList。

## 文档与坐标

```swift
// Module: SwiftPDF
import SwiftGraphicsCore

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
public struct PDFPageText: Sendable {
    public let key: PDFPageKey
    public let source: TextIndexMap
    public let paragraphs: [TextRange]
    public func matches(_ query: String) throws -> [TextRange] { fatalError() }
    public func selection(_ range: TextRange) throws -> [TextSelectionGeometry] { fatalError() }
    public func hitTest(_ point: Point2D) throws -> TextRange? { fatalError() }
}
public enum PDFChange: Sendable {
    case mark(PDFPageKey, contours: [[Point2D]], paint: Paint)
    case remove(PDFPageKey, annotationID: String)
    case rotate(PDFPageKey, quarterTurns: Int)
}
public struct PDFSnapshot: Sendable {
    public let identity, revision: String
    public let count: Int
    public func page(at index: Int) throws -> PDFPageInfo { fatalError() }
    public func annotationIDs(on key: PDFPageKey) throws -> [String] { fatalError() }
    public func text(on key: PDFPageKey) async throws -> PDFPageText { fatalError() }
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
- apply 仅接受同会话当前版本，按顺序验证权限、页键、批注身份、路径和预算后一次生成新修订。mark 使用页坐标闭合轮廓和纯色，删除只作用于指定页的唯一标识。保留未修改的原始批注。失败不改变原快照，原文件从不就地写入。export 受独立字节上限约束；宿主负责原子落盘、版本关联、书库和同步。正文改写、签名与合并等扩展另行设计。

## 帧提交和原生交互

```swift
// Module: PDFRenderer
import SwiftPDF
import SwiftGraphicsCore

public struct PDFFrameRequest: Sendable {
    public let snapshot: PDFSnapshot
    public let viewport: PDFViewport
    public let overlayRevision: UInt64
    public let overlays: [PDFChange]
    public init(snapshot: PDFSnapshot, viewport: PDFViewport, overlayRevision: UInt64,
                overlays: [PDFChange]) throws { fatalError() }
}
public enum PDFOutcome: Sendable { case presented, superseded, dropped }
public protocol PDFPresenter: Sendable {
    func present(_ request: PDFFrameRequest) async throws -> PDFOutcome
    func trim() async
}
```

```swift
// Module: PDFMetalRenderer
import PDFRenderer
import Metal
import QuartzCore

public final class PDFMetalCanvas: PDFPresenter {
    @MainActor public init(layer: CAMetalLayer, device: any MTLDevice,
                           maxBytes: Int, maxInFlight: Int) throws { fatalError() }
    public func present(_ request: PDFFrameRequest) async throws -> PDFOutcome { fatalError() }
    public func trim() async {}
}
```

```swift
// Module: PDFKitInteraction
import PDFKit
import SwiftPDF

@MainActor public protocol PDFInteractionHost: AnyObject {
    func synchronize(_ viewport: PDFViewport, with view: PDFView) throws
    func clearSelection(in view: PDFView)
}
```

- 请求验证所有放置来自同一快照，临时叠层只允许可见页 mark，更新独立修订号。交互宿主在主线程同步同版 PDFView 的选区和坐标，原生对象不跨 actor。Metal 使用常驻 CAMetalLayer 作为输出目标，不新增 Core Animation 或 PDFKit 渲染回退。设备不可用显式失败。
- 每画布比较代次和叠层修订，过期任务返回 superseded。已提交的旧帧完成不得覆盖新状态。两页正文和批注齐备才整组交换。presented 以实际呈现回调为准，丢帧或无法取得 drawable 有限重试后返回 dropped；取消抛 CancellationError，所有路径只完成一次。不得等待主线程或强制 GPU 回读。
- 预算为正，会话核算解码与索引，画布核算光栅缓存、纹理、暂存和在途分配，按实际分配去重并在提交前预留。分别记录系统 drawable 与自管峰值。trim 只释放无租约资源。按文档、修订、页、变换、裁切、质量、色域和批注版本隔离缓存。连续滚动按速度和历史渲染耗时前向准备，换向保留最近组。中间页允许低分辨率，停止后优先目标及邻页；键盘翻页直接准备最终质量。

## 迁移验收

先迁移 ReaderPDFPageLayout、页标识、文字与定位，再迁移 ReaderPDFRendering、ReaderPDFPageBuffer 和 Metal 画布，最后迁移编辑、批注与搜索。用混合方向、偏移裁切、奇数页、密集批注及重复字形样本验证坐标往返、单像素页缝、双页反向翻页、拖动及保存后重开。覆盖旧代次晚到、取消、图层卸载、内存压力与多窗口。两端分别记录预渲染整组命中率、实际呈现间隔、丢帧、首帧 P50/P95 和在途峰值；不能用提交速度替代屏幕帧率。
