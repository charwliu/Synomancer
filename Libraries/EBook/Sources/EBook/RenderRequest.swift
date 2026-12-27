/**
 * @file RenderRequest.swift
 * @brief 定义电子书视口、外观、交互命中映射、覆盖层、渲染请求与页面快照契约。
 */

import Foundation
import GraphicsCore

/**
 * @brief 描述页面到输出视口的裁切、适配与缩放配置。
 */
public struct EBookViewport: Codable, Hashable, Sendable {
    /**
     * @brief 页面在视口内的基础缩放适配模式。
     */
    public enum Fit: String, Codable, Sendable {
        /// @brief 完整适配视口宽高，保持页面比例居中显示。
        case page
        /// @brief 按视口宽度等比缩放，纵向顶部对齐。
        case width
        /// @brief 保持 1:1 逻辑点原始尺寸，不额外按视口缩放。
        case actualSize
    }

    /// @brief 页面坐标系下的可见裁切区域。
    public var crop: Rect2D
    /// @brief 基础适配模式，默认为 `.page`。
    public var fit: Fit = .page
    /// @brief 在基础适配比例之上额外叠加的缩放倍率，须为有限正数，默认为 `1`。
    public var zoom: Double = 1
    /// @brief 每个逻辑点对应的设备像素数（如 Retina 缩放因子），须为有限正数，默认为 `1`。
    public var pixelsPerPoint: Double = 1
    /// @brief 可选的页面局部聚焦区域；非空时先与 `crop` 求交再计算适配变换。
    public var focusedRegion: Rect2D?

    /**
     * @brief 使用指定的页面裁切矩形初始化视口配置。
     *
     * @param crop 页面坐标系下的裁切矩形。
     */
    public init(crop: Rect2D) { self.crop = crop }

    // Preserve the original [[x,y],[width,height]] viewport representation.
    private enum CodingKeys: CodingKey { case crop, fit, zoom, pixelsPerPoint, focusedRegion }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func rect(_ key: CodingKeys) throws -> Rect2D {
            let pair = try c.decode([[Double]].self, forKey: key)
            guard pair.count == 2, pair.allSatisfy({ $0.count == 2 }) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: c, debugDescription: "Expected origin and size")
            }
            return Rect2D(x: pair[0][0], y: pair[0][1], width: pair[1][0], height: pair[1][1])
        }
        crop = try rect(.crop)
        fit = try c.decode(Fit.self, forKey: .fit)
        zoom = try c.decode(Double.self, forKey: .zoom)
        pixelsPerPoint = try c.decode(Double.self, forKey: .pixelsPerPoint)
        if c.contains(.focusedRegion), try !c.decodeNil(forKey: .focusedRegion) {
            focusedRegion = try rect(.focusedRegion)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        func pair(_ r: Rect2D) -> [[Double]] { [[r.minX, r.minY], [r.width, r.height]] }
        try c.encode(pair(crop), forKey: .crop)
        try c.encode(fit, forKey: .fit)
        try c.encode(zoom, forKey: .zoom)
        try c.encode(pixelsPerPoint, forKey: .pixelsPerPoint)
        try c.encodeIfPresent(focusedRegion.map(pair), forKey: .focusedRegion)
    }
}

/**
 * @brief 描述页面渲染使用的主题与配色外观。
 */
public struct EBookAppearance: Codable, Hashable, Sendable {
    /**
     * @brief 内置阅读主题模式。
     */
    public enum Theme: String, Codable, Sendable {
        /// @brief 亮色主题。
        case light
        /// @brief 暖色纸张主题。
        case paper
        /// @brief 暗色主题。
        case dark
    }

    /// @brief 当前选用的阅读主题，默认为 `.light`。
    public var theme: Theme = .light
    /// @brief 可选的自定义前景色（打包为 RGBA `UInt32`）。
    public var foregroundRGBA: UInt32?
    /// @brief 可选的自定义背景色（打包为 RGBA `UInt32`）。
    public var backgroundRGBA: UInt32?
    /// @brief 是否保留出版商在书籍样式中声明的颜色，默认为 `true`。
    public var usesPublisherColors = true

    /**
     * @brief 创建默认外观配置（亮色主题且沿用出版商配色）。
     */
    public init() {}
}

/// @brief 渲染页面的稳定唯一标识符类型别名。
public typealias EBookPageID = UUID

/**
 * @brief 文本选择扩展时使用的粒度单位。
 */
public enum EBookSelectionUnit: Sendable {
    /// @brief 按字符选择。
    case character
    /// @brief 按词选择。
    case word
    /// @brief 按句选择。
    case sentence
    /// @brief 按段落选择。
    case paragraph
}

/**
 * @brief 页面坐标点命中测试返回的目标元素类型。
 */
public enum EBookHitResult: Sendable {
    /// @brief 命中普通正文文本，附带对应的文本位置。
    case text(EBookLocation)
    /// @brief 命中超链接，附带跳转目标。
    case link(EBookTarget)
    /// @brief 命中脚注链接，附带跳转目标。
    case footnote(EBookTarget)
    /// @brief 命中尾注链接，附带跳转目标。
    case endnote(EBookTarget)
    /// @brief 命中插图或图像元素，附带出版物资源标识。
    case image(PublicationResourceID)
    /// @brief 命中数学公式，附带公式标识。
    case formula(UUID)
    /// @brief 命中表格，附带表格标识。
    case table(UUID)
    /// @brief 命中带注音（Ruby）的文本范围。
    case ruby(EBookSpan)
    /// @brief 命中批注或高亮，附带批注标识。
    case annotation(UUID)
}

/**
 * @brief 文本插入点（光标）在页面中的位置与视觉几何。
 */
public struct EBookCaret: Sendable {
    /// @brief 光标对应的逻辑文档位置。
    public let location: EBookLocation
    /// @brief 光标在页面坐标系下的绘制矩形。
    public let rect: Rect2D

    /**
     * @brief 创建文本光标几何信息。
     *
     * @param location 光标对应的逻辑文档位置。
     * @param rect 光标在页面坐标系下的矩形范围。
     */
    public init(location: EBookLocation, rect: Rect2D) {
        self.location = location
        self.rect = rect
    }
}

/**
 * @brief 无障碍元素的语义角色分类。
 */
public enum EBookAccessibilityRole: Sendable {
    /// @brief 章节或段落标题。
    case heading
    /// @brief 普通正文文本。
    case text
    /// @brief 可跳转链接。
    case link
    /// @brief 插图或图像。
    case image
    /// @brief 表格。
    case table
    /// @brief 数学公式。
    case formula
    /// @brief 脚注、尾注或批注说明。
    case note
}

/**
 * @brief 页面内单个可供辅助功能（如 VoiceOver）朗读与聚焦的无障碍元素协议。
 */
public protocol EBookAccessibilityElement: Sendable {
    /// @brief 元素的无障碍语义角色。
    var role: EBookAccessibilityRole { get }
    /// @brief 面向辅助功能朗读的文本标签。
    var label: String { get }
    /// @brief 元素在页面坐标系下占据的一个或多个矩形区域。
    var frames: [Rect2D] { get }
    /// @brief 元素关联的可选跳转目标（如链接或脚注目标）。
    var target: EBookTarget? { get }
}

/**
 * @brief 页面中一段连续文本的排版几何与光标映射协议。
 */
public protocol EBookTextCluster: Sendable {
    /// @brief 该文本簇对应的书脊与 UTF-16 原文范围。
    var span: EBookSpan { get }
    /// @brief 该文本簇在页面坐标系下的行框或字形矩形集合。
    var rects: [Rect2D] { get }
    /// @brief 该文本簇内部各字符边界对应的光标位置集合。
    var carets: [EBookCaret] { get }
}

/**
 * @brief 支持书签与续读定位的页面叶单元协议。
 */
public protocol EBookBookmarkLeaf: Sendable {
    /// @brief 该叶单元在显示坐标中的边界矩形。
    var bounds: Rect2D { get }
    /// @brief 用于持久化书签或续读位置的稳定定位锚点。
    var anchor: EBookLocator { get }
}

/**
 * @brief 页面级交互与无障碍几何映射协议。
 *
 * 提供坐标命中测试、光标解析、选区矩形计算以及无障碍元素和书签叶信息。
 */
public protocol EBookInteractionMap: Sendable {
    /// @brief 页面内所有可交互文本簇列表。
    var clusters: [any EBookTextCluster] { get }
    /// @brief 页面内按阅读顺序组织的无障碍元素列表。
    var accessibility: [any EBookAccessibilityElement] { get }
    /// @brief 页面包含的书签叶单元列表。
    var leaves: [any EBookBookmarkLeaf] { get }

    /**
     * @brief 查询页面指定坐标点命中的所有交互元素。
     *
     * @param point 页面坐标系下的测试点。
     * @return 按命中优先级排列的命中结果列表；未命中时返回空数组。
     */
    func hits(at point: Point2D) -> [EBookHitResult]

    /**
     * @brief 查找距离页面指定坐标点最近的文本光标。
     *
     * @param point 页面坐标系下的测试点。
     * @return 对应的光标信息；若该位置无可用文本光标则返回 `nil`。
     */
    func caret(at point: Point2D) -> EBookCaret?

    /**
     * @brief 计算指定原文范围在当前页面内的选区高亮矩形集合。
     *
     * @param span 需要查询的书脊与 UTF-16 文本范围。
     * @return 页面坐标系下覆盖该范围的矩形数组。
     */
    func selectionRects(for span: EBookSpan) -> [Rect2D]
}

/**
 * @brief 已完成排版且可参与渲染与交互的不可变页面抽象协议。
 */
public protocol EBookPage: Sendable {
    /// @brief 页面唯一标识符。
    var id: EBookPageID { get }
    /// @brief 所属阅读或排版会话的唯一标识符。
    var sessionID: UUID { get }
    /// @brief 对应的书籍内容修订标识，用于检测内容是否过期。
    var contentRevision: String { get }
    /// @brief 生成本页的排版布局批次标识，用于校验渲染请求的修订一致性。
    var layoutID: UUID { get }
    /// @brief 页面在页面坐标系下的逻辑边界矩形。
    var bounds: Rect2D { get }
    /// @brief 本页涵盖的书脊与原文范围集合。
    var spans: [EBookSpan] { get }
    /// @brief 本页对应的交互命中与无障碍映射。
    var interaction: any EBookInteractionMap { get }
}

/**
 * @brief 单个逻辑阅读页（如对开页中的左页或右页）协议。
 */
public protocol EBookLeaf: EBookBookmarkLeaf {
    /// @brief 该阅读页包含的书脊与原文范围集合。
    var spans: [EBookSpan] { get }
}

/**
 * @brief 由一个或多个阅读页组成的统一显示单元协议（如单页或双页对开）。
 */
public protocol EBookDisplayUnit: EBookPage {
    /// @brief 按阅读顺序排列的组成阅读页列表。
    var readingLeaves: [any EBookLeaf] { get }
}

/**
 * @brief 渲染任务的调度优先级。
 */
public enum EBookPriority: Int, Sendable {
    /// @brief 后台低优先级预取或缓存渲染。
    case background
    /// @brief 紧邻当前视口的相邻页预渲染。
    case adjacent
    /// @brief 当前可见视口的最高优先级渲染。
    case visible
}

/**
 * @brief 标识一次渲染所依赖的完整状态修订指纹。
 *
 * 用于校验页面排版、内容版本、外观主题与覆盖层是否匹配，防止旧结果覆盖新状态。
 */
public struct EBookRevision: Hashable, Sendable {
    /// @brief 文档内容修订标识。
    public let content: String
    /// @brief 排版布局标识。
    public let layout: UUID
    /// @brief 外观配置的哈希或版本号。
    public let appearance: UInt64
    /// @brief 覆盖层集合的哈希或版本号。
    public let overlay: UInt64

    /**
     * @brief 创建完整的渲染修订指纹。
     *
     * @param content 文档内容修订标识。
     * @param layout 排版布局标识。
     * @param appearance 外观配置版本值。
     * @param overlay 覆盖层状态版本值。
     */
    public init(content: String, layout: UUID, appearance: UInt64, overlay: UInt64) {
        self.content = content
        self.layout = layout
        self.appearance = appearance
        self.overlay = overlay
    }
}

/**
 * @brief 叠加在页面正文之上的视觉覆盖层类型。
 */
public enum EBookOverlayKind: Sendable {
    /// @brief 常规荧光高亮。
    case highlight
    /// @brief 直线下划线标记。
    case underline
    /// @brief 波浪下划线标记。
    case wavyUnderline
    /// @brief 当前用户文本选区。
    case selection
    /// @brief 搜索命中高亮。
    case search
    /// @brief 朗读当前句/词跟随高亮。
    case speech
    /// @brief 笔记或批注关联标记。
    case note
}

/**
 * @brief 覆盖层在页面上的定位几何描述。
 */
public enum EBookOverlayGeometry: Sendable {
    /// @brief 绑定到指定书脊和 UTF-16 文本范围的覆盖层。
    case text(EBookSpan)
    /// @brief 绑定到页面坐标系下固定矩形区域的覆盖层。
    case region(Rect2D)
}

/**
 * @brief 描述单条待渲染的页面覆盖层（如高亮、选区、搜索或朗读标记）。
 */
public struct EBookOverlay: Sendable {
    /// @brief 覆盖层的唯一标识符。
    public let id: UUID
    /// @brief 覆盖层的视觉与语义类型。
    public let kind: EBookOverlayKind
    /// @brief 覆盖层对应的文本范围或矩形区域。
    public let geometry: EBookOverlayGeometry
    /// @brief 覆盖层的绘制颜色（打包为 RGBA `UInt32`）。
    public let rgba: UInt32

    /**
     * @brief 创建单条页面覆盖层描述。
     *
     * @param id 覆盖层唯一标识符。
     * @param kind 覆盖层类型。
     * @param geometry 覆盖层的文本或区域几何信息。
     * @param rgba 覆盖层的 RGBA 颜色值。
     */
    public init(id: UUID, kind: EBookOverlayKind, geometry: EBookOverlayGeometry, rgba: UInt32) {
        self.id = id
        self.kind = kind
        self.geometry = geometry
        self.rgba = rgba
    }
}

/**
 * @brief 封装单次页面渲染的视口、外观、尺寸与增量脏区选项。
 */
public struct EBookRenderOptions: Sendable {
    /// @brief 视口裁切、适配模式与缩放配置。
    public var viewport: EBookViewport
    /// @brief 主题与前景/背景配色设置。
    public var appearance: EBookAppearance
    /// @brief 可选的目标输出逻辑尺寸；为 `nil` 时默认沿用页面自身逻辑尺寸。
    public var targetSize: Size2D? = nil
    /// @brief 是否填充纸张背景色，默认为 `true`。
    public var fillsPaper = true
    /// @brief 本次渲染的调度优先级，默认为 `.visible`。
    public var priority: EBookPriority = .visible
    /// @brief 可选的页面坐标系脏区列表；为 `nil` 表示完整绘制，空数组表示无须重绘。
    public var dirtyRects: [Rect2D]?

    /**
     * @brief 使用指定的视口和外观初始化渲染选项。
     *
     * @param viewport 视口裁切与缩放配置。
     * @param appearance 主题与配色外观，默认使用 `EBookAppearance()`。
     */
    public init(viewport: EBookViewport, appearance: EBookAppearance = .init()) {
        self.viewport = viewport
        self.appearance = appearance
    }
}

/**
 * @brief 经过修订与几何参数校验的不可变页面渲染请求。
 */
public struct EBookRenderRequest: Sendable {
    /// @brief 待渲染的目标页面对象。
    public let page: any EBookPage
    /// @brief 本次请求期望匹配的完整修订指纹。
    public let revision: EBookRevision
    /// @brief 渲染视口、外观与调度选项。
    public let options: EBookRenderOptions
    /// @brief 需要叠加绘制的覆盖层列表。
    public let overlays: [EBookOverlay]

    /**
     * @brief 校验页面修订一致性及视口几何合法性，并创建渲染请求。
     *
     * @param page 待渲染页面。
     * @param revision 与页面对应的修订指纹，须匹配 `page.layoutID` 与 `page.contentRevision`。
     * @param options 视口、外观与脏区等渲染选项。
     * @param overlays 需要叠加的覆盖层列表，默认为空数组。
     * @throws `EBookError.staleRevision` 当 `page` 的布局或内容修订与 `revision` 不一致时抛出。
     * @throws `EBookError.invalidConfiguration` 当缩放、像素密度非法，或裁切矩形无效/未与页面相交时抛出。
     */
    public init(page: any EBookPage, revision: EBookRevision,
                options: EBookRenderOptions, overlays: [EBookOverlay] = []) throws {
        guard page.layoutID == revision.layout, page.contentRevision == revision.content
        else { throw EBookError.staleRevision }
        let v = options.viewport
        guard v.zoom.isFinite, v.zoom > 0, v.pixelsPerPoint.isFinite, v.pixelsPerPoint > 0,
              v.crop.minX.isFinite, v.crop.minY.isFinite, v.crop.maxX.isFinite, v.crop.maxY.isFinite,
              v.crop.size.width > 0, v.crop.size.height > 0, !v.crop.intersection(page.bounds).isEmpty
        else { throw EBookError.invalidConfiguration }
        self.page = page
        self.revision = revision
        self.options = options
        self.overlays = overlays
    }
}

/**
 * @brief 与活动布局解耦、可跨线程发送并交由渲染后端重放的不可变页面快照协议。
 */
public protocol EBookPageSnapshot: Sendable {
    /// @brief 生成本快照所使用的原始渲染请求。
    var request: EBookRenderRequest { get }
    /// @brief 与本快照几何一致的交互命中和无障碍映射。
    var interaction: any EBookInteractionMap { get }
    /// @brief 从页面逻辑坐标映射到目标视口逻辑坐标的仿射变换矩阵。
    var pageToViewport: Affine2D { get }
}

/**
 * @brief 将渲染请求异步准备为可重放页面快照的协议。
 */
public protocol EBookSnapshotPreparing: Sendable {
    /**
     * @brief 根据渲染请求提取并冻结当前页面的不可变快照。
     *
     * @param request 经过校验的页面渲染请求。
     * @return 可交由系统或矢量渲染后端消费的页面快照。
     * @throws 准备过程中发生取消、修订过期或配置/资源异常时抛出错误。
     */
    func prepare(_ request: EBookRenderRequest) async throws -> any EBookPageSnapshot
}

public extension EBookRenderRequest {
    /**
     * @brief 本次渲染的实际目标视口逻辑尺寸。
     *
     * 优先返回 `options.targetSize`；未指定时回退为 `page.bounds.size`。
     */
    var viewportSize: Size2D { options.targetSize ?? page.bounds.size }

    /**
     * @brief 计算从页面逻辑坐标到目标视口逻辑坐标的仿射变换矩阵。
     *
     * 计算流程如下：
     * 1. 校验页面边界、裁切区、目标视口尺寸、向上取整后的目标像素尺寸及可选聚焦区均有限且为正；
     * 2. 取 `page.bounds`、`viewport.crop` 与 `viewport.focusedRegion`（若提供）的交集作为源区域；
     * 3. 按 `viewport.fit` 计算基础适配系数并乘以 `viewport.zoom` 得到最终比例；
     * 4. 水平方向居中对齐；纵向在 `.width` 模式下顶边对齐，其余模式居中对齐；
     * 5. 校验变换比例、平方及像素坐标偏移均未溢出为非有限数。
     *
     * @return 页面坐标到视口坐标的 `Affine2D`。
     * @throws `EBookError.invalidConfiguration` 当几何区域无效、像素维度溢出或变换结果包含非有限值时抛出。
     */
    func viewportTransform() throws -> Affine2D {
        let v = options.viewport
        let size = viewportSize
        func valid(_ rect: Rect2D) -> Bool {
            rect.size.width > 0 && rect.size.height > 0 &&
            [rect.minX, rect.maxX, rect.minY, rect.maxY].allSatisfy { $0.isFinite }
        }
        func validPixels(_ length: Double) -> Bool {
            let pixels = (length * v.pixelsPerPoint).rounded(.up)
            return pixels > 0 && Int(exactly: pixels) != nil
        }
        guard valid(page.bounds), valid(v.crop), valid(Rect2D(origin: .zero, size: size)),
              validPixels(size.width), validPixels(size.height),
              v.focusedRegion.map(valid) ?? true else { throw EBookError.invalidConfiguration }
        let clip = page.bounds.intersection(v.crop)
        let source = clip.intersection(v.focusedRegion ?? clip)
        guard valid(source) else { throw EBookError.invalidConfiguration }
        let fit: Double
        switch v.fit {
        case .page: fit = min(size.width / source.width, size.height / source.height)
        case .width: fit = size.width / source.width
        case .actualSize: fit = 1
        }
        let scale = fit * v.zoom
        let x = size.width / 2 - source.midX * scale
        let y = v.fit == .width ? -source.minY * scale : size.height / 2 - source.midY * scale
        let pixels = scale * v.pixelsPerPoint
        guard scale > 0, pixels > 0,
              [scale, scale * scale, 1 / (scale * scale), pixels, x, y, x / scale, y / scale,
               x * v.pixelsPerPoint, y * v.pixelsPerPoint].allSatisfy({ $0.isFinite })
        else { throw EBookError.invalidConfiguration }
        return Affine2D(a: scale, b: 0, c: 0, d: scale, tx: x, ty: y)
    }
}
