/**
 * @file Publication.swift
 * @brief 定义电子书出版物的错误类型、容器与渲染形式、定位与选区模型、导航目录、资源标识及统一数据源协议。
 */

import Foundation
import GraphicsCore

/**
 * @brief 电子书加载、解析、定位与渲染过程中的统一错误类型。
 */
public enum EBookError: Error, Sendable {
    /// @brief 不受支持的电子书文件格式。
    case unsupportedFormat
    /// @brief 底层归档容器损坏或结构无效。
    case invalidArchive
    /// @brief 出版物包描述、清单或章节内容无效。
    case invalidPackage
    /// @brief Kindle 容器记录、索引或内容流损坏。
    case damagedKindleBook
    /// @brief 书籍受 DRM 或加密保护，无法打开。
    case protectedBook
    /// @brief 资源大小、条目数量或解析规模超出安全限制。
    case resourceLimit
    /// @brief 引用的内部资源不存在于出版物中。
    case missingResource
    /// @brief 书脊或页面索引越界。
    case invalidIndex
    /// @brief 渲染视口、缩放或排版配置参数非法。
    case invalidConfiguration
    /// @brief 定位器或定位范围字段缺失、越界或与渲染形式不匹配。
    case invalidLocator
    /// @brief 请求的文档内容或布局修订号已过期。
    case staleRevision
    /// @brief 出版物数据源或会话已关闭，无法继续操作。
    case closed
    /// @brief 请求了当前出版物或引擎不支持的功能特性。
    case unsupportedFeature
    /// @brief 持久化的定位器或数据模式版本不受支持。
    case unsupportedVersion
    /// @brief 在目标文档中未找到指定的片段锚点。
    case anchorNotFound
    /// @brief 匹配到多个候选锚点，无法唯一消歧。
    case ambiguousAnchor
}

/**
 * @brief 电子书的底层打包容器类别。
 */
public enum EBookContainerKind: String, Codable, Sendable {
    /// @brief EPUB OCF（ZIP）容器。
    case ocf
    /// @brief 单一格式的 Kindle（PalmDB/MOBI/KF8）容器。
    case kindle
    /// @brief 同时包含 MOBI6 与 KF8 两个版本的混合 Kindle 容器。
    case hybridKindle
}

/**
 * @brief 出版物实际解析使用的内容渲染版本格式。
 */
public enum EBookRendition: String, Codable, Sendable {
    /// @brief EPUB 渲染版本。
    case epub
    /// @brief Kindle Format 8（AZW3/KF8）渲染版本。
    case kf8
    /// @brief 传统 MOBI 6（PalmDOC）渲染版本。
    case mobi6
}

/**
 * @brief 书脊项目的版面布局模式。
 */
public enum EBookLayoutMode: Sendable {
    /// @brief 可随视口与字号动态重排的流式版面。
    case reflowable
    /// @brief 具有固有页面尺寸的固定版式。
    case fixed
}

/**
 * @brief 出版物的整体翻页与阅读行进方向。
 */
public enum EBookDirection: Sendable {
    /// @brief 从左到右（LTR）翻页。
    case leftToRight
    /// @brief 从右到左（RTL）翻页。
    case rightToLeft
    /// @brief 未显式指定，由阅读器按内容或界面环境自动决定。
    case automatic
}

/**
 * @brief 出版物书脊（spine）中的单个阅读顺序条目描述。
 */
public struct EBookSpineItem: Sendable {
    /// @brief 书脊条目在清单中的稳定标识符。
    public let id: String
    /// @brief 是否属于主线性阅读流；为 `false` 时表示辅助或非线性内容。
    public let linear: Bool
    /// @brief 该书脊条目的版面布局模式（流式或固定版式）。
    public let layout: EBookLayoutMode
    /// @brief 固定版式页面声明的固有逻辑尺寸；流式或未声明时为 `nil`。
    public let intrinsicSize: Size2D?

    /**
     * @brief 创建一个书脊条目描述。
     *
     * @param id 条目的稳定标识符。
     * @param linear 是否位于主线性阅读流中。
     * @param layout 条目的版面布局模式。
     * @param intrinsicSize 可选的固定版式固有尺寸，默认为 `nil`。
     */
    public init(id: String, linear: Bool, layout: EBookLayoutMode,
                intrinsicSize: Size2D? = nil) {
        self.id = id
        self.linear = linear
        self.layout = layout
        self.intrinsicSize = intrinsicSize
    }
}

/**
 * @brief 指向原始出版物格式内部位置的原生源定位信息。
 */
public enum EBookSourcePoint: Codable, Hashable, Sendable {
    /// @brief EPUB 源定位点，可携带规范 CFI 路径和/或文档片段 ID。
    case epub(cfi: String?, fragment: String?)
    /// @brief KF8 源定位点，记录原始字节偏移、可选片段 ID 与分片内字节偏移。
    case kf8(originalByte: Int, fragmentID: Int?, byteInPart: Int)
    /// @brief MOBI6 源定位点，记录解压文本流中的 `filepos` 字节位置。
    case mobi6(filepos: Int)
}

/**
 * @brief 文本光标位于分页或换行边界时的行/页归属亲和方向。
 */
public enum EBookAffinity: Sendable {
    /// @brief 偏向边界之前的上游内容（行尾/上一页末尾）。
    case upstream
    /// @brief 偏向边界之后的下游内容（行首/下一页开头）。
    case downstream
}

/**
 * @brief 出版物内的逻辑阅读位置（区分流式文本偏移与固定版式归一化坐标）。
 */
public enum EBookLocation: Sendable {
    /// @brief 流式文本位置，包含书脊索引、UTF-16 字符偏移以及边界亲和方向。
    case text(spine: Int, utf16: Int, affinity: EBookAffinity)
    /// @brief 固定版式页面位置，包含书脊索引及 `[0, 1]` 归一化坐标点。
    case fixed(spine: Int, normalized: Point2D)
}

/**
 * @brief 单个书脊条目内的连续 UTF-16 文本范围。
 */
public struct EBookSpan: Sendable {
    /// @brief 目标书脊条目的零基索引。
    public let spine: Int
    /// @brief 目标书脊正文内的 UTF-16 码元半开区间。
    public let utf16: Range<Int>

    /**
     * @brief 创建一个书脊内文本范围。
     *
     * @param spine 书脊条目索引。
     * @param utf16 正文 UTF-16 码元范围。
     */
    public init(spine: Int, utf16: Range<Int>) {
        self.spine = spine
        self.utf16 = utf16
    }
}

/**
 * @brief 可序列化持久化的稳定电子书定位器，用于书签、阅读进度与批注锚定。
 */
public struct EBookLocator: Codable, Hashable, Sendable {
    /// @brief 定位器持久化结构版本号（当前固定为 `1`）。
    public let schemaVersion: Int
    /// @brief 出版物内容修订指纹，用于跨打开会话校验一致性。
    public let revision: String
    /// @brief 生成该定位器的出版物渲染版本格式。
    public let rendition: EBookRendition
    /// @brief 目标书脊条目的稳定字符串标识。
    public let spineID: String
    /// @brief 目标书脊条目的零基索引。
    public let spine: Int
    /// @brief 可选的格式原生源定位点（如 EPUB CFI、KF8 偏移或 MOBI6 `filepos`）。
    public let source: EBookSourcePoint?
    /// @brief 流式文本位置的 UTF-16 码元偏移；固定版式定位器为 `nil`。
    public let utf16: Int?
    /// @brief 流式文本位置的亲和方向标记（`true` 表示 `.downstream`，`false` 表示 `.upstream`）；固定版式为 `nil`。
    public let downstream: Bool?
    /// @brief 固定版式页面的 `[0, 1]` 归一化坐标点；流式定位器为 `nil`。
    public let normalized: Point2D?

    /**
     * @brief 校验字段合法性与格式一致性后，创建一个电子书定位器。
     *
     * @param revision 出版物内容修订标识，不可为空。
     * @param rendition 出版物渲染版本格式。
     * @param spineID 目标书脊条目标识符，不可为空。
     * @param location 逻辑阅读位置（文本偏移或固定版式归一化坐标）。
     * @param source 可选的格式原生源定位点，须与 `rendition` 匹配，默认为 `nil`。
     * @throws `EBookError.invalidLocator` 当修订/书脊 ID 为空、索引或偏移为负、归一化坐标越界或 `source` 与 `rendition` 不匹配时抛出。
     */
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
    /// @brief `EBookLocator` 编解码键集合。
    private enum CodingKeys: String, CodingKey {
        /// @brief 定位器架构版本号键。
        case schemaVersion
        /// @brief 出版物内容修订标识键。
        case revision
        /// @brief 正文呈现分支键。
        case rendition
        /// @brief 书脊条目标识键。
        case spineID
        /// @brief 书脊零基索引键。
        case spine
        /// @brief 格式原生定位点键。
        case source
        /// @brief 流式文本 UTF-16 偏移键。
        case utf16
        /// @brief 文本亲和方向标志键。
        case downstream
        /// @brief 固定版式归一化坐标键。
        case normalized
    }

    /// Keep the version-one unkeyed coordinate pair used by existing bookmarks.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(revision, forKey: .revision)
        try c.encode(rendition, forKey: .rendition)
        try c.encode(spineID, forKey: .spineID)
        try c.encode(spine, forKey: .spine)
        try c.encodeIfPresent(source, forKey: .source)
        try c.encodeIfPresent(utf16, forKey: .utf16)
        try c.encodeIfPresent(downstream, forKey: .downstream)
        if let normalized {
            try c.encode([normalized.x, normalized.y], forKey: .normalized)
        }
    }

    /**
     * @brief 从解码器反序列化定位器并执行版本与互斥字段校验。
     *
     * @param decoder 用于读取序列化数据的解码器。
     * @throws `EBookError.unsupportedVersion` 当 `schemaVersion` 不为 `1` 时抛出。
     * @throws `EBookError.invalidLocator` 当流式与固定版式字段混用或字段校验失败时抛出。
     */
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(Int.self, forKey: .schemaVersion) == 1 else {
            throw EBookError.unsupportedVersion
        }
        let index = try c.decode(Int.self, forKey: .spine)
        let location: EBookLocation
        if let coordinates = try c.decodeIfPresent([Double].self, forKey: .normalized) {
            guard coordinates.count == 2 else { throw EBookError.invalidLocator }
            let point = Point2D(x: coordinates[0], y: coordinates[1])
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

/**
 * @brief 表示出版物内由起止文本定位器界定的有序范围（可跨书脊条目）。
 */
public struct EBookRange: Codable, Hashable, Sendable {
    /// @brief 范围起始文本定位器。
    public let start: EBookLocator
    /// @brief 范围结束文本定位器。
    public let end: EBookLocator

    /**
     * @brief 校验起止定位器属于同一修订与渲染版本且顺序合法后，创建定位范围。
     *
     * @param start 起始流式文本定位器。
     * @param end 结束流式文本定位器。
     * @throws `EBookError.invalidLocator` 当修订或渲染版本不一致、非文本定位器或起止顺序倒置时抛出。
     */
    public init(start: EBookLocator, end: EBookLocator) throws {
        guard start.revision == end.revision, start.rendition == end.rendition,
              let a = start.utf16, let b = end.utf16,
              (start.spine < end.spine && start.spineID != end.spineID) ||
              (start.spine == end.spine && start.spineID == end.spineID && a <= b)
        else { throw EBookError.invalidLocator }
        self.start = start
        self.end = end
    }
    /// @brief `EBookRange` 编解码键集合。
    private enum CodingKeys: String, CodingKey { case start, end }

    /**
     * @brief 从解码器反序列化定位范围并重新校验起止顺序约束。
     *
     * @param decoder 用于读取序列化数据的解码器。
     * @throws `EBookError.invalidLocator` 或底层的解码错误。
     */
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(start: c.decode(EBookLocator.self, forKey: .start),
                      end: c.decode(EBookLocator.self, forKey: .end))
    }
}

/**
 * @brief 用于基于上下文模糊重定位的引用文本片段（目标文本及其前后文）。
 */
public struct EBookQuote: Codable, Hashable, Sendable {
    /// @brief 精确选中的目标正文文本。
    public let exact: String
    /// @brief 目标文本之前紧邻的前缀上下文。
    public let prefix: String
    /// @brief 目标文本之后紧邻的后缀上下文。
    public let suffix: String

    /**
     * @brief 创建一个带上下文的文本引用描述。
     *
     * @param exact 目标精确文本。
     * @param prefix 前缀上下文，默认为空字符串。
     * @param suffix 后缀上下文，默认为空字符串。
     */
    public init(exact: String, prefix: String = "", suffix: String = "") {
        self.exact = exact
        self.prefix = prefix
        self.suffix = suffix
    }
}

/**
 * @brief 超链接或导航条目的跳转目标类型。
 */
public enum EBookTarget: Sendable {
    /// @brief 指向当前出版物内部某个位置的定位器。
    case internalLocation(EBookLocator)
    /// @brief 指向外部网页或应用的 URL。
    case externalURL(URL)
}

/**
 * @brief 树形导航目录（目录、地标或页码列表）中的单个条目。
 */
public struct EBookNavigationEntry: Sendable {
    /// @brief 导航条目的展示标题。
    public let title: String
    /// @brief 条目对应的可选跳转目标；仅作分组标题时可为 `nil`。
    public let target: EBookTarget?
    /// @brief 嵌套的下级导航子条目列表。
    public let children: [EBookNavigationEntry]

    /**
     * @brief 创建一个导航目录条目。
     *
     * @param title 展示标题。
     * @param target 可选的跳转目标。
     * @param children 子条目数组，默认为空数组。
     */
    public init(title: String, target: EBookTarget?, children: [EBookNavigationEntry] = []) {
        self.title = title
        self.target = target
        self.children = children
    }
}

/**
 * @brief 出版物提供的标准导航集合类别。
 */
public enum PublicationNavigation: Sendable {
    /// @brief 章节目录（Table of Contents）。
    case contents
    /// @brief 结构地标（如封面、正文起始、版权页等）。
    case landmarks
    /// @brief 对应印刷版页码的页码列表（Page List）。
    case pageList
}

/**
 * @brief 描述出版物数据源支持的格式与阅读能力特性。
 */
public enum PublicationCapability: Hashable, Sendable {
    /// @brief 支持固定版式跨页/对开展示。
    case fixedSpreads
    /// @brief 支持可重排流式文本排版。
    case reflow
    /// @brief 支持逻辑位置与原生源定位点之间的双向映射。
    case sourceMapping
    /// @brief 包含或支持加载出版物内嵌字体。
    case embeddedFonts
    /// @brief 支持脚注识别与弹出/跳转。
    case footnotes
    /// @brief 支持尾注识别与跳转。
    case endnotes
}

/**
 * @brief 出版物内部资源的语义类别。
 */
public enum ResourceKind: Sendable {
    /// @brief 位图或矢量图像资源。
    case image
    /// @brief 内嵌字体文件资源。
    case font
    /// @brief CSS 样式表资源。
    case stylesheet
    /// @brief HTML/XHTML/SVG 等章节标记文档资源。
    case markup
    /// @brief 其他未归类的附属资源。
    case other
}

/**
 * @brief 出版物内部资源的全局作用域唯一标识符。
 */
public struct PublicationResourceID: Hashable, Sendable {
    /// @brief 所属出版物实例的作用域 UUID，避免跨书籍资源键冲突。
    public let scope: UUID
    /// @brief 资源在当前出版物内部的规范键名（如归档相对路径）。
    public let key: String

    /**
     * @brief 创建一个出版物资源唯一标识符。
     *
     * @param scope 所属出版物的作用域 UUID。
     * @param key 出版物内部的资源键名。
     */
    public init(scope: UUID, key: String) { self.scope = scope; self.key = key }
}

/**
 * @brief 描述出版物内单个资源的标识、类别与 MIME 媒体类型。
 */
public struct PublicationResource: Sendable {
    /// @brief 资源的唯一标识符。
    public let id: PublicationResourceID
    /// @brief 资源的语义分类。
    public let kind: ResourceKind
    /// @brief 资源的 MIME 媒体类型（如 `"application/xhtml+xml"`、`"image/jpeg"`）。
    public let mediaType: String

    /**
     * @brief 创建一个出版物资源描述。
     *
     * @param id 资源唯一标识符。
     * @param kind 资源语义类别。
     * @param mediaType MIME 媒体类型。
     */
    public init(id: PublicationResourceID, kind: ResourceKind, mediaType: String) {
        self.id = id
        self.kind = kind
        self.mediaType = mediaType
    }
}

/**
 * @brief 出版物的书目元数据摘要。
 */
public struct PublicationMetadata: Sendable {
    /// @brief 书名。
    public var title: String?
    /// @brief 作者或创作者姓名列表。
    public var authors: [String] = []
    /// @brief 出版商名称。
    public var publisher: String?
    /// @brief 国际标准书号（ISBN）或主标识符。
    public var isbn: String?
    /// @brief 出版日期字符串。
    public var publicationDate: String?
    /// @brief 出版物主语言标签（BCP 47）。
    public var language: String?
    /// @brief 封面图像资源描述；无封面时为 `nil`。
    public var cover: PublicationResource?

    /**
     * @brief 创建一个空的出版物元数据实例。
     */
    public init() {}
}

/**
 * @brief 统一的电子书出版物只读数据源协议。
 *
 * 屏蔽 EPUB、KF8、MOBI6 等底层格式差异，向上层排版、导航与渲染模块提供一致的元数据、书脊、资源读取和定位解析接口。
 */
public protocol PublicationSource: Sendable {
    /// @brief 当前出版物实例的唯一作用域 UUID。
    var scope: UUID { get }
    /// @brief 出版物内容修订指纹。
    var revision: String { get }
    /// @brief 底层打包容器类别。
    var container: EBookContainerKind { get }
    /// @brief 当前激活的内容渲染版本格式。
    var rendition: EBookRendition { get }
    /// @brief 出版物书目元数据。
    var metadata: PublicationMetadata { get }
    /// @brief 当前出版物支持的能力特性集合。
    var capabilities: Set<PublicationCapability> { get }
    /// @brief 出版物声明的整体翻页方向。
    var direction: EBookDirection { get }
    /// @brief 按阅读顺序排列的书脊条目列表。
    var spine: [EBookSpineItem] { get }

    /**
     * @brief 加载指定类别的树形导航目录。
     *
     * @param kind 请求的导航类别（目录、地标或页码列表）。
     * @return 顶层导航条目数组。
     * @throws 读取或解析导航文档失败时抛出错误。
     */
    func navigation(_ kind: PublicationNavigation) async throws -> [EBookNavigationEntry]

    /**
     * @brief 将章节内超链接 `href` 解析为内部定位目标或外部 URL。
     *
     * @param href 链接目标字符串（相对路径、片段或外部 URL）。
     * @param spine 发起解析的源书脊索引。
     * @return 解析得到的内部定位器或外部链接目标。
     * @throws 目标资源缺失、锚点未找到或源已关闭时抛出错误。
     */
    func target(for href: String, from spine: Int) async throws -> EBookTarget

    /**
     * @brief 相对于指定基准资源解析相对链接 `href` 对应的出版物内部资源。
     *
     * @param href 目标资源的相对引用路径。
     * @param base 相对路径解析所基于的基准资源标识。
     * @return 解析得到的目标资源描述。
     * @throws 基准作用域不匹配、资源不存在或源已关闭时抛出错误。
     */
    func resource(for href: String, relativeTo base: PublicationResourceID)
        async throws -> PublicationResource

    /**
     * @brief 获取指定书脊索引对应的主内容资源描述。
     *
     * @param spine 书脊条目零基索引。
     * @return 对应章节的主标记或图像资源描述。
     * @throws 索引越界或源已关闭时抛出错误。
     */
    func content(at spine: Int) async throws -> PublicationResource

    /**
     * @brief 按字节上限读取指定内部资源的原始二进制数据。
     *
     * @param id 待读取的资源唯一标识符。
     * @param limit 允许读取的最大字节数上限。
     * @return 资源的原始字节数据。
     * @throws 资源缺失、体积超限、校验失败或源已关闭时抛出错误。
     */
    func data(for id: PublicationResourceID, limit: Int) async throws -> Data

    /**
     * @brief 将逻辑阅读位置转换为可持久化的稳定定位器。
     *
     * @param location 待转换的逻辑阅读位置。
     * @return 附带修订信息与可选格式原生源定位点的 `EBookLocator`。
     * @throws 位置非法或源已关闭时抛出错误。
     */
    func locator(for location: EBookLocation) async throws -> EBookLocator

    /**
     * @brief 将持久化定位器解析回当前出版物内的逻辑阅读位置。
     *
     * @param locator 待解析的持久化定位器。
     * @return 对应的逻辑阅读位置。
     * @throws 定位器无效、修订不匹配、锚点缺失或源已关闭时抛出错误。
     */
    func resolve(_ locator: EBookLocator) async throws -> EBookLocation

    /**
     * @brief 关闭数据源并释放其持有的文件句柄与内部缓存资源。
     */
    func close() async
}
