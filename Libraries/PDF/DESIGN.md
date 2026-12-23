# PDF · 固定版面与交互

**首版接口**　[九包接口契约](../GraphicsContracts.md) · Swift 6 · macOS 14 / iOS 17

目标是逐步承接现有 Reader 的 PDF 能力。PDF 内部分 PDFCore、PDFDocument、PDFLayout、PDFText、PDFSearch、PDFAnnotation、PDFEditing。原生解码通过内部 Apple 适配层完成。PDFRenderer 定义帧请求，PDFMetalRenderer 承接现有 Metal 路径。PDFKitInteraction 只负责原生交互。后续 PDFMVGRenderer 的内容流解释和录制另行评审，本次不承诺任意 PDF 能转换为 DisplayList。

[从文档修订到显示帧](#从文档修订到显示帧) · [冻结接口](#冻结接口) · [迁移验收](#迁移验收) · [实施进展](#实施进展)

## 从文档修订到显示帧

会话串行管理原件与变更，快照固定修订、页面身份、原生文本投影和批注数据。布局先按裁切盒与旋转得到显示尺寸，再组合单页或双页。每页各自保留 PDF 用户空间到页组、页组到视口的变换。混排时两页共用缩放基准，短页垂直居中。页缝在设备空间确定一次，不能由左右两页独立舍入。命中按相反顺序变换，页缝和页外背景不投影到最近一页。

### 预渲染与换向

将页内容、批注外观和瞬时交互分开管理。底页复用需要核对文档、页身份、内容修订、裁切、旋转、有效像素尺寸及颜色环境。批注层额外检查外观修订，移动时同时失效旧框与新框。编辑器和选择手柄由原生交互层管理，重放时避免重复画出同一标记。保存或替换页面后重新核对文本、搜索和批注索引，不能只按页码命中。

可见组优先。按速度与渲染耗时估计前方所需覆盖距离，再用缓存和在途预算限制预热页数。保留最近反向组，换向时先撤销远端预取。快速滚动的中间页可使用预览，停稳后按最终质量重建。键盘与跳转直接要求最终质量。双页中只有一页就绪时不能把另一页的旧纹理拼入新组。相同请求合并，单个等待者取消不能释放其他消费者仍在使用的资源。

### 画布与资源回收

准备、编码、提交、GPU 完成和实际显示分别计时。提交前校验请求与画布，提交后即使被新请求取代也保留在途资源。显示回调再核对代次，过期结果只完成回收。只有当前组确认呈现后才更新可见状态。无法取得 drawable 时避免忙等，画布卸载和取消均须结束请求。Metal 负责页面显示，PDFKit 承接原生交互，不并行显示第二份正文。

内存压力下先释放无租约预热项，仍不足时减少新工作。共享纹理按实际分配计一次。将滚动帧间隔与间歇翻页延迟分开报告，附设备、刷新率、页面倍率、窗口数和缓存状态。120 Hz 下 8.33 ms 是连续呈现的参考间隔，不能据单页解码时间推断屏幕刷新率。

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
// Module: PDFRenderer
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
import PDFRenderer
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

以已迁入的 [页组布局](Sources/PDF/PDFPageLayout.swift)、[渲染调度](Sources/PDF/PDFRendering.swift) 和 [翻页缓冲](Sources/PDF/PDFPageBuffer.swift) 为基础，先接入快照、页键和文字定位，再拆分帧请求、Metal 呈现与原生交互产品，最后接入编辑、批注与搜索。用混合方向、偏移裁切、奇数页、密集批注及重复字形样本验证坐标往返、单像素页缝、双页反向翻页、拖动及保存后重开。覆盖旧代次晚到、取消、图层卸载、内存压力与多窗口。两端分别记录预渲染整组命中率、实际呈现间隔、丢帧、首帧 P50/P95 和在途峰值；不能用提交速度替代屏幕帧率。

## 实施进展

[PDF](Package.swift) 承接 Reader 的页组、视口、渲染调度、Metal 呈现、翻页缓冲、标签与结构化选区，以及 PDF 表单计算。保留原有平台编译条件。Reader 负责书库、窗口、导航、编辑会话和错误映射。表单计算只处理 PDF 字段表达式，与数学公式排版分开。冻结声明描述目标分层，现有包尚未完成全部产品拆分。
