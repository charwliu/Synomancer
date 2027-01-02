import class GraphicsCore.RasterPixels
import struct GraphicsCore.RGBColor
import struct GraphicsCore.Point2D
import struct GraphicsCore.Size2D
/**
 * @file EBookLayout.swift
 * @brief 电子书章节排版引擎，负责分页、图文混排、固定版式、命中测试、选区几何、无障碍块生成与 `BookCanvas` 绘制。
 */

import PublicationCore
import EBookStyles
import Foundation
@_spi(Rendering) import struct GraphicsCore.PathMeasure
import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D
import struct GraphicsCore.FontID
import struct GraphicsCore.SRGBA
import struct GraphicsCore.TextBlob
import struct GraphicsCore.TextRange
import class GraphicsCore.TextIndexMap
import GraphicsCoreHB
import os

/**
 * @brief 在同一本打开的电子书的多个排版实例之间共享已解码插图缓存。
 *
 * 线程安全，内部使用带总内存开销上限（48 MB）的 `NSCache` 缓存位图，
 * 避免翻页或重新排版时重复解码相同尺寸与主题处理的插图。
 */
public final class EBookDecodedImages: Sendable {
    /**
     * @brief 创建一个空的解码插图共享缓存实例。
     */
    public init() {}

    /**
     * @brief 描述单次插图解码请求的参数。
     */
    public struct Request: Sendable, Hashable {
        /// @brief 目标插图在出版物中的资源引用。
        let reference: EBookReference
        /// @brief 解码缩略图允许的最大像素边长。
        let maxSize: Int
        /// @brief 是否将近白背景像素转为透明（常用于暖色纸张主题）。
        let removesWhite: Bool
    }

    /**
     * @brief 封装底层 `NSCache` 存储以在多并发上下文中共享解码图像。
     *
     * @note `NSCache` 本身支持跨线程的查找、插入与自动淘汰。
     */
    private final class Storage: @unchecked Sendable {
        /// @brief 按请求键缓存的 `RasterPixels` 表。
        let images = NSCache<NSString, BookRasterAsset>()

        /**
         * @brief 初始化缓存并设置 48 MB 的总内存开销上限。
         */
        init() {
            images.totalCostLimit = 48 * 1024 * 1024
        }
    }

    /// @brief 底层线程安全缓存容器。
    private let storage = Storage()

    /**
     * @brief 获取或按需解码请求指定的插图位图。
     *
     * 若缓存中已命中则直接返回；否则从出版物解码并按需执行白底透明化处理，
     * 在当前任务未被取消时写入缓存。
     *
     * @param request 插图解码请求（包含资源引用、目标尺寸上限及是否去白底）。
     * @param package 提供原始图像数据的出版物对象。
     * @return 解码后的 `RasterPixels`；若资源不可读或解码失败则返回 `nil`。
     */
    public func image(_ request: Request, in package: any LayoutPublication) -> RasterPixels? {
        let playback = EBookImagePlayback.current
        if let current = playback?.pixels(for: request) { return current }
        guard let asset = asset(request, in: package) else { return nil }
        return playback?.register(asset, request: request) ?? asset.poster
    }

    @_spi(Reader) public func preparePoster(_ request: Request, in package: any LayoutPublication) {
        guard !Task.isCancelled, let asset = asset(request, in: package), !Task.isCancelled else { return }
        _ = asset.posterBytes()
    }

    private func asset(_ request: Request, in package: any LayoutPublication) -> BookRasterAsset? {
        let key = "\(request.reference.imageCacheKey):\(request.maxSize):\(request.removesWhite)" as NSString
        let asset: BookRasterAsset
        if let cached = storage.images.object(forKey: key) {
            asset = cached
        } else {
            guard let bytes = try? package.imageData(for: request.reference),
                  let decoded = BookRasterAsset(bytes: bytes, request: request) else { return nil }
            asset = decoded
            if !Task.isCancelled { storage.images.setObject(asset, forKey: key, cost: asset.cost) }
        }
        return asset
    }

    fileprivate func capture(_ request: Request, in package: any LayoutPublication) -> (RasterPixels, [UInt8]?)? {
        let playback = EBookImagePlayback.current
        if let pixels = playback?.pixels(for: request) { return (pixels, nil) }
        guard let asset = asset(request, in: package) else { return nil }
        let pixels = playback?.register(asset, request: request) ?? asset.poster
        return (pixels, pixels === asset.poster ? asset.posterBytes() : nil)
    }
}

/**
 * @brief 记录各章节在双栏分页模式下的衔接起始栏位，确保跳转与顺序翻页的页面对齐一致。
 *
 * 当章节跨栏衔接或前置独立插图并入上一章尾页时，通过按排版配置缓存各章开篇栏位与插图宿主章，
 * 避免直接跳转至中间章节时与从头翻页产生的分页边界产生偏差。
 */
public final class EBookChapterOpenings: Sendable {
    /**
     * @brief 创建一个空的章节衔接起始栏位缓存实例。
     */
    public init() {}

    /**
     * @brief 描述某章节在上一章尾页中承接开篇内容的栏位信息。
     */
    public struct Opening: Sendable {
        /// @brief 承载该章开篇内容的宿主章节脊柱（spine）索引。
        public let host: Int
        /// @brief 宿主页面中分配给该章开篇内容的栏位矩形区域。
        public let frame: Rect2D
    }

    /**
     * @brief 按标准化排版配置维护的章节衔接计算进度与缓存表。
     */
    private struct Entries: Sendable {
        // Background page counting can fill the prefix independently of resumed reading.
        /// @brief 从书籍开头顺序推进时已计算完成的最后一个章节脊柱索引。
        var lastSection = -1
        /// @brief 从恢复阅读左页边界推进时已计算完成的最后一个章节脊柱索引。
        var lastResumedSection: Int?
        /// @brief 章节脊柱索引到其开篇承接栏位的映射。
        var openings: [Int: Opening] = [:]
        /// @brief 独立插图章节脊柱索引到其宿主章节脊柱索引的映射。
        var illustrationHosts: [Int: Int] = [:]
    }

    private struct Cache: Sendable {
        let configuration: EBookLayout.Configuration
        let state = OSAllocatedUnfairLock(initialState: Entries())
    }

    private let entries = OSAllocatedUnfairLock(initialState: [Cache]())

    private func cache(for configuration: EBookLayout.Configuration) -> Cache {
        var key = configuration
        key.appearance.pageTurnEffect = nil
        return entries.withLock { [key] caches in
            if let cached = caches.first(where: { $0.configuration == key }) { return cached }
            let cache = Cache(configuration: key)
            if caches.count == 2 { caches.removeFirst() }
            caches.append(cache)
            return cache
        }
    }

    // A background count and a foreground turn may race. Only publish the next
    // contiguous section, never roll back a cursor or retain an entire layout.
    private func publish(_ layout: EBookLayout?, section: Int, to cache: Cache) {
        guard !Task.isCancelled else { return }
        let boundary = cache.configuration.leftPageSection ?? 0
        let resumed = boundary > 0 && section >= boundary
        let illustration = layout?.followingIllustrationSection
        let target = layout?.followingContinuation.map { ($0.layout.chapter.spineIndex, $0.frame) }
        cache.state.withLock { state in
            let last = resumed ? (state.lastResumedSection ?? (boundary - 1)) : state.lastSection
            guard last + 1 == section else { return }
            if state.illustrationHosts[section] == nil {
                if let illustration { state.illustrationHosts[illustration] = section }
                if let (next, frame) = target {
                    state.openings[next] = Opening(host: section, frame: frame)
                }
            }
            if resumed { state.lastResumedSection = section }
            else { state.lastSection = section }
        }
    }

    fileprivate func record(_ layout: EBookLayout) {
        publish(layout, section: layout.chapter.spineIndex, to: cache(for: layout.configuration))
    }

    /**
     * @brief 计算或查询指定章节在双栏流式排版中承接自上一章尾页的开篇栏位。
     *
     * @param chapter 待查询的目标章节。
     * @param package 支持跨章续排的出版物对象。
     * @param configuration 当前排版配置。
     * @return 若该章节需承接在上一章的剩余栏位中开篇，则返回对应的 `Opening`；否则返回 `nil`。
     */
    public func opening(for chapter: EBookChapter, in package: any ChapterFlowPublication,
                 configuration: EBookLayout.Configuration) -> Opening? {
        guard configuration.columnCount == 2, chapter.spineIndex > 0 else { return nil }
        if configuration.independentChapters && !configuration.pairsChapterLeaves {
            guard let host = EBookLayout.illustrationHost(for: chapter, in: package, configuration: configuration),
                  let continuation = host.followingContinuation else { return nil }
            return Opening(host: host.chapter.spineIndex, frame: continuation.frame)
        }
        let boundary = configuration.leftPageSection ?? 0
        guard chapter.spineIndex != boundary else { return nil }
        let resumed = boundary > 0 && chapter.spineIndex > boundary
        let cache = cache(for: configuration)
        while !Task.isCancelled {
            let (section, skip, frame) = cache.state.withLock { state in
                let last = resumed ? (state.lastResumedSection ?? (boundary - 1)) : state.lastSection
                let next = last + 1
                return (next, state.illustrationHosts[next] != nil, state.openings[next]?.frame)
            }
            guard section < chapter.spineIndex else { break }
            // Parsing, image I/O and pagination must not block other cache readers.
            var layout: EBookLayout?
            if !skip, package.spine[section].isLinear, let previous = try? package.chapter(at: section),
               !previous.isFixedPage,
               let images = try? EBookLayout.measureImages(EBookLayout.reflowImages(in: previous), in: package) {
                layout = try? EBookLayout(package: package, chapter: previous, configuration: cache.configuration,
                                          imageDimensions: images, previous: nil, openingLeaf: frame, continuesChapters: true)
            }
            publish(layout, section: section, to: cache)
        }
        return cache.state.withLock { $0.openings[chapter.spineIndex] }
    }

    /**
     * @brief 查询将指定独立插图章节吸纳到尾页的宿主章节脊柱索引。
     *
     * @param section 独立插图章节的脊柱索引。
     * @param configuration 当前排版配置。
     * @return 宿主章节的脊柱索引；若尚未吸纳或不存在宿主则返回 `nil`。
     */
    public func illustrationHost(for section: Int, configuration: EBookLayout.Configuration) -> Int? {
        var normalized = configuration
        normalized.appearance.pageTurnEffect = nil
        let cache = entries.withLock { [normalized] configurations in
            configurations.first(where: { $0.configuration == normalized })
        }
        return cache?.state.withLock { $0.illustrationHosts[section] }
    }
}

/**
 * @brief 电子书单章排版结果与交互/渲染核心对象。
 *
 * 负责将章节内容排版为分页或连续滚动页面，支持横排/竖排及混排、表格分页与行内表格、
 * 浮动插图与跨栏插图、数学公式、注音（Ruby）、纵中横（Tate-chu-yoko）及固定版式（Fixed Layout / SVG）。
 * 同时提供坐标命中测试、选区与高亮几何计算、无障碍朗读块构建以及 `BookCanvas` 绘制能力。
 *
 * @note 所有公开几何坐标均以逻辑点（pt）为单位，原点位于页面左上角，Y 轴向下递增。
 */
public final class EBookLayout {
    /**
     * @brief 描述单章排版所需的视口、外观、分栏与锚点配置。
     */
    public struct Configuration: Equatable, Sendable {
        public var textBackend: LayoutAppearance.TextBackend { .harfBuzz }

        /**
         * @brief 指定某一章节中强行开启新页的源文本起始偏移锚点。
         */
        public struct PageStart: Equatable, Sendable {
            /**
             * @brief 创建一个强制分页起始锚点。
             *
             * @param section 目标章节的脊柱索引。
             * @param offset 章节逻辑文本中的 UTF-16 起始偏移。
             */
            public init(section: Int, offset: Int) {
                self.section = section
                self.offset = offset
            }

            /// @brief 目标章节的脊柱索引。
            public var section: Int
            /// @brief 强制从新页开始的源文本 UTF-16 偏移。
            public var offset: Int
        }

        /**
         * @brief 创建一个章节排版配置。
         *
         * @param viewport 目标视口逻辑尺寸。
         * @param appearance 排版外观设置（字号、主题、页边距、栏数、分页/滚动模式等）。
         * @param fixedMagnification 固定版式在预设缩放基础上的附加放大倍率，默认为 `1`。
         * @param fixedScale 可选的固定版式绝对缩放比例，设置后会覆盖预设倍率。
         * @param fixedDocumentViewport 可选的固定版式文档参考视口尺寸。
         * @param singleColumnInPortrait 竖屏（宽小于高）时是否强制降级为单栏，默认为 `false`。
         * @param pageStart 可选的强制新页起始锚点。
         * @param leftPageSection 双栏模式下强制作为左页起点的章节脊柱索引（禁止并入上一章尾页）。
         * @param fixedAnchorPaths 按章节脊柱索引映射的固定版式额外图形锚点元素路径集合。
         * @param focusedRegion 可选的固定版式归一化局部聚焦区域。
         */
        public init(viewport: Size2D, appearance: LayoutAppearance, fixedMagnification: Double = 1,
                    fixedScale: Double? = nil, fixedDocumentViewport: Size2D? = nil,
                    singleColumnInPortrait: Bool = false, pageStart: PageStart? = nil,
                    leftPageSection: Int? = nil, fixedAnchorPaths: [Int: Set<[Int]>] = [:], focusedRegion: Rect2D? = nil) {
            self.viewport = viewport
            self.appearance = appearance
            self.fixedMagnification = fixedMagnification
            self.fixedScale = fixedScale
            self.fixedDocumentViewport = fixedDocumentViewport
            self.singleColumnInPortrait = singleColumnInPortrait
            self.pageStart = pageStart
            self.leftPageSection = leftPageSection
            self.fixedAnchorPaths = fixedAnchorPaths
            self.focusedRegion = focusedRegion
        }

        /// @brief 排版目标视口的逻辑尺寸。
        public var viewport: Size2D
        /// @brief 排版外观与阅读样式配置。
        public var appearance: LayoutAppearance
        /// @brief 固定版式在预设缩放比例之上的附加放大倍率。
        public var fixedMagnification: Double
        /// @brief 固定版式的显式绝对缩放比例；为 `nil` 时按预设缩放与放大倍率计算。
        public var fixedScale: Double?
        /// @brief 固定版式文档解析视口尺寸；为 `nil` 时沿用 `viewport`。
        public var fixedDocumentViewport: Size2D?
        /// @brief 竖屏时是否强制使用单栏布局。
        public var singleColumnInPortrait: Bool
        /// @brief 可选的强制分页起点锚点。
        public var pageStart: PageStart?
        /// @brief 双栏模式下强制从左页开始、不可衔接至上一章尾页的章节脊柱索引。
        public var leftPageSection: Int?
        /// In a reflowable EPUB a new spine item starts its own run of leaves.
        /// Illustration continuations and fixed spreads keep their authored placement.
        @_spi(Reader) public var independentChapters = false
        /// Pair consecutive physical leaves across ordinary page breaks and spine items.
        @_spi(Reader) public var pairsChapterLeaves = false
        /// @brief 固定版式各章节中需要额外记录几何边界的锚点元素路径集合。
        public var fixedAnchorPaths: [Int: Set<[Int]>]
        /// @brief 可选的固定版式归一化聚焦区域矩形（范围 `0...1`）。
        public var focusedRegion: Rect2D?

        /**
         * @brief 判断指定章节是否允许衔接并入上一章节的最后一页。
         *
         * @param section 待判断章节的脊柱索引。
         * @return 若不在双栏模式或该章未被指定为强制左页起点，则返回 `true`。
         */
        public func canJoinPreviousPage(_ section: Int) -> Bool {
            columnCount != 2 || section != leftPageSection
        }

        /// @brief 根据页边距偏好与视口短边上限（13%）计算出的实际页边距（逻辑点）。
        fileprivate var margin: Double {
            let preferred: Double = switch appearance.margins {
            case .narrow: 18
            case .publication, .regular: 32
            case .wide: 56
            }
            return min(preferred, min(viewport.width, viewport.height) * 0.13)
        }

        /// @brief 结合竖屏单栏策略后实际生效的分栏模式设置。
        public var columns: LayoutAppearance.Columns {
            singleColumnInPortrait && viewport.width < viewport.height ? .single : appearance.columns
        }

        /// @brief 当前配置下实际生成的栏数（1 或 2）。
        public var columnCount: Int {
            guard appearance.flow == .paginated else { return 1 }
            switch columns {
            case .single: return 1
            case .double: return viewport.width >= 380 ? 2 : 1
            case .automatic: return viewport.width >= 780 ? 2 : 1
            }
        }
    }

    /**
     * @brief 将子串或行内格式化上下文中的 HarfBuzz 局部索引映射回章节排版索引的投影表。
     */
    struct InlineProjection {
        /**
         * @brief 单个连续的局部索引范围到原始排版索引范围的对应区间。
         */
        struct Span {
            /// @brief 局部 HarfBuzz 字符串中的 UTF-16 范围。
            let local: Range<Int>
            /// @brief 章节排版属性字符串中对应的原始 UTF-16 范围。
            let original: Range<Int>
        }

        /// @brief 按索引单调有序排列的投影区间列表。
        let spans: [Span]

        /**
         * @brief 将局部 HarfBuzz 字符索引映射为原始排版字符串索引。
         *
         * @param index 局部字符串中的 UTF-16 索引。
         * @param affinity 边界亲和方向（向前或向后）。
         * @return 对应的原始排版索引；若落在不可映射的占位符区间内则返回 `nil`。
         */
        func originalIndex(at index: Int, affinity: TextAffinity) -> Int? {
            let start = EBookLayout.lowerBound(spans.count) { spans[$0].local.upperBound >= index }
            for span in spans.dropFirst(start).prefix(2) {
                if affinity == .before, span.local.upperBound == index { return span.original.upperBound }
                if span.local.contains(index) { return span.original.lowerBound + index - span.local.lowerBound }
            }
            return nil
        }

        /**
         * @brief 将原始排版字符串索引映射为局部 HarfBuzz 字符索引。
         *
         * @param index 原始排版字符串中的 UTF-16 索引。
         * @param affinity 边界亲和方向（向前或向后）。
         * @return 对应的局部索引；若不存在对应区间则返回 `nil`。
         */
        func localIndex(at index: Int, affinity: TextAffinity) -> Int? {
            let start = EBookLayout.lowerBound(spans.count) { spans[$0].original.upperBound >= index }
            for span in spans.dropFirst(start).prefix(2) {
                if affinity == .before, span.original.upperBound == index { return span.local.upperBound }
                if span.original.contains(index) { return span.local.lowerBound + index - span.original.lowerBound }
            }
            return nil
        }

        /**
         * @brief 将局部字符范围映射为覆盖的原始排版索引范围。
         *
         * @param range 局部字符串中的 UTF-16 范围。
         * @return 合并后的原始排版索引范围；若无重叠则返回 `nil`。
         */
        func originalRange(for range: Range<Int>) -> Range<Int>? {
            let start = EBookLayout.lowerBound(spans.count) { spans[$0].local.upperBound > range.lowerBound }
            var first: Int?
            var last: Int?
            for span in spans.dropFirst(start) {
                guard span.local.lowerBound < range.upperBound else { break }
                let overlap = range.clamped(to: span.local)
                guard !overlap.isEmpty else { continue }
                first = first ?? span.original.lowerBound + overlap.lowerBound - span.local.lowerBound
                last = span.original.lowerBound + overlap.upperBound - span.local.lowerBound
            }
            guard let first, let last else { return nil }
            return first..<last
        }
    }

    /**
     * @brief 表示单行排版文本的几何边界、基线位置与所选后端的行对象。
     */
    public struct Line {
        /// @brief 该行在栏坐标系下的外接排版边界矩形。
        public let bounds: Rect2D
        /// @brief 该行基线起点在栏坐标系下的位置。
        public let baseline: Point2D
        /// @brief 该行所覆盖的章节排版字符串 UTF-16 范围。
        public let layoutRange: Range<Int>
        /// @brief 该行的书写方向模式（横排、竖排右至左或竖排左至右）。
        public let mode: EBookWritingMode
        fileprivate var hb: HBLine? = nil
        fileprivate var hbCell: EBookHBText.SVGCell? = nil
        public var textBackend: LayoutAppearance.TextBackend { .harfBuzz }
        /// @brief 标记该行是否属于浮动图注（用于在主文本流隐藏图注时仍允许命中与选区）。
        fileprivate var isFloatingCaption = false
        /// @brief 可选的行内局部索引到章节排版索引的投影映射。
        var projection: InlineProjection? = nil

        /**
         * @brief 将章节排版索引转换为该 `HBLine` 内部的局部字符索引。
         *
         * @param index 章节排版字符串索引。
         * @param affinity 边界亲和方向，默认为 `.after`。
         * @return 局部字符串索引；无投影时直接返回 `index`，无法映射时返回 `nil`。
         */
        fileprivate func stringIndex(_ index: Int, affinity: TextAffinity = .after) -> Int? {
            guard let projection else { return index }
            return projection.localIndex(at: index, affinity: affinity)
        }

        /**
         * @brief 计算章节排版索引在该行内沿书写方向上的坐标偏移。
         *
         * @param index 章节排版字符串索引。
         * @param affinity 边界亲和方向，默认为 `.after`。
         * @return 沿行方向的偏移量（逻辑点）；索引不可映射时返回 `nil`。
         */
        fileprivate func inlineOffset(at index: Int, affinity: TextAffinity = .after) -> Double? {
            guard let raw = stringIndex(index, affinity: affinity) else { return nil }
            if let hbCell { return hbCell.stops.first { $0.index == raw }?.offset }
            if let hb {
                let stops = hb.mapping.carets.filter { $0.point.bounds.lowerBound == raw }
                let match = stops.first { $0.affinity == (affinity == .before ? .upstream : .downstream) }
                guard let stop = match ?? stops.first else {
                    return raw == layoutRange.upperBound ? hb.advance : nil
                }
                return mode == .horizontal ? stop.position.x : stop.position.y
            }
            return nil
        }

        /**
         * @brief 返回按指定偏移量平移后的行副本。
         *
         * @param x X 轴平移量。
         * @param y Y 轴平移量。
         * @return 边界与基线均平移后的新 `Line` 实例。
         */
        func translated(x: Double, y: Double) -> Line {
            Line(bounds: bounds.offsetBy(dx: x, dy: y), baseline: Point2D(x: baseline.x + x, y: baseline.y + y),
                 layoutRange: layoutRange, mode: mode, hb: hb, hbCell: hbCell, isFloatingCaption: isFloatingCaption, projection: projection)
        }

        // Snap the shared baseline only, never the advances or individual glyph
        // offsets. Derive every displacement from the original layout coordinates.
        func alignedForScreen(_ pixels: Affine2D?) -> Line {
            guard hb != nil, hbCell == nil, let pixels, pixels.b == 0, pixels.c == 0 else { return self }
            let horizontal = mode == .horizontal
            let scale = horizontal ? pixels.d : pixels.a
            let point = baseline.applying(pixels)
            let value = horizontal ? point.y : point.x
            guard scale.isFinite, scale != 0, value.isFinite else { return self }
            // Resolve half-pixel ties in the same reading-space direction
            // on a flipped system canvas and a top-down Metal surface.
            let target = scale < 0 ? ceil(value - 0.5) : floor(value + 0.5)
            let delta = (target - value) / scale
            guard delta != 0, delta.isFinite else { return self }
            return horizontal ? translated(x: 0, y: delta) : translated(x: delta, y: 0)
        }
    }

    /**
     * @brief 表示页面中的一个文本栏位或固定版式文本层。
     */
    public struct Column {
        /// @brief 栏位在其局部坐标系下的可见边界矩形。
        public let bounds: Rect2D
        /// @brief 栏位内包含的排版行列表。
        public let lines: [Line]
        /// @brief 栏位局部坐标系到页面（或固定版式画布）坐标系的仿射变换。
        fileprivate var transform: Affine2D = .identity
        /// @brief 可选的页面空间矩形裁切区域。
        fileprivate var clipInPage: Rect2D?
        /// @brief 可选的页面空间矢量路径裁切区域（如 SVG `clipPath`）。
        fileprivate var clipPathInPage: BookPath?
        /// @brief 可选的固定版式路径弯曲文本变形器（如 SVG `textPath`）。
        fileprivate var warp: EBookFixedPage.TextWarp?
        /// @brief 弯曲文本对应的页面空间单元轮廓路径，用于快速命中过滤。
        fileprivate var warpedCell: BookPath?
        /// @brief 该栏位在固定版式图层树中的地址路径。
        fileprivate var fixedLayerAddress: [Int]?
        /// @brief 标记该栏位是否源自 SVG 定位文本图层。
        fileprivate var isSVGText = false
        /// @brief 由 `textLength` 缩放的 SVG 字形保留各自的选区单元。
        fileprivate var preservesGlyphSelectionCells = false
        /// @brief 若栏位位于 SVG 容器内，记录该容器在图层树中的地址前缀。
        fileprivate var svgContainerAddress: [Int]?

        /**
         * @brief 判断页面坐标点是否通过该栏位的所有矩形、路径与弯曲轮廓裁切约束。
         *
         * @param pagePoint 页面或固定版式画布坐标系下的测试点。
         * @return 若点未被任何裁切区域排除则返回 `true`。
         */
        fileprivate func admits(_ pagePoint: Point2D) -> Bool {
            clipInPage?.contains(pagePoint) != false && clipPathInPage?.contains(pagePoint) != false
                && warpedCell?.contains(pagePoint) != false
        }
    }

    /**
     * @brief 表示章节排版生成的单个页面及其包含的文本栏、插图、表格与续页信息。
     */
    public struct Page {
        /// @brief 页面的逻辑画布尺寸。
        public let size: Size2D
        /// @brief 页面包含的文本栏与文本层列表。
        public var columns: [Column]
        /// @brief 页面覆盖的章节排版字符串 UTF-16 范围。
        public var layoutRange: Range<Int>
        /// @brief 页面中排版放置的浮动插图列表。
        public var floatingImages: [FloatingImage] = []
        /// @brief 页面中跨越全栏宽度的插图列表。
        public var spanningImages: [SpanningImage] = []
        /// @brief 纯图页（如封面或整页扫描插图）的图像放置信息。
        fileprivate var image: ImagePlacement?
        /// @brief 固定版式（XHTML/SVG）页面的绘制上下文信息。
        fileprivate var fixedDrawing: FixedDrawing?
        /// @brief 独立表格页的表格分片信息；非独立表格页为 `nil`。
        public var table: TablePage?
        /// @brief 随正文排布在当前页内的行内表格列表。
        public var inlineTables: [TablePage] = []
        /// @brief 吸纳自下一独立插图章节并绘制在当前页剩余栏位中的插图。
        fileprivate var followingIllustration: FollowingIllustration?

        package var illustrationBounds: Rect2D {
            (image?.rect ?? .null).union(followingIllustration?.placement.rect ?? .null)
        }
        /// @brief 承接在当前页剩余栏位中的下一章节开篇续排信息。
        public var continuation: Continuation?
        /// @brief 若跨栏插图的图注未在当前页排完，记录该图注在排版字符串中的结束偏移。
        fileprivate var continuedCaption: Int?
    }

    /**
     * @brief 描述承接在当前章尾页剩余栏位中的下一章续排结果。
     */
    public struct Continuation {
        /// @brief 下一章节的完整排版实例（其首页即绘制在 `frame` 栏位内）。
        public let layout: EBookLayout
        /// @brief 当前页面中分配给下一章首页的栏位矩形。
        public let frame: Rect2D
        /// @brief 是否为双栏流式阅读中的常规章节开篇衔接（而非独立插图后的段落衔接）。
        public var isChapterOpening = false
    }

    /**
     * @brief 标识流式排版中插图原始尺寸的测量状态。
     */
    public enum ImageDimensions: Equatable, Sendable {
        /// @brief 尚未完成异步尺寸测量，排版阶段暂以占位或样式声明尺寸估算。
        case pending
        /// @brief 图像资源缺失或无法解码测量。
        case unavailable
        /// @brief 已成功测得图像的固有逻辑尺寸。
        case measured(Size2D)
    }

    /// Geometry shared by page painting, table hits and selection overlays.
    public struct TableViewport: Sendable {
        public let frame: Rect2D
        public let contentOrigin: Point2D
        package let scrollOffset: Double
        public var offset: Double { scrollOffset }

        /// Intersect the outer page exposure with the inner table clip before unscrolling.
        public func contentRect(_ pageRect: Rect2D) -> Rect2D {
            let exposed = pageRect.intersection(frame)
            guard !exposed.isEmpty else { return .null }
            return exposed.offsetBy(dx: -contentOrigin.x, dy: -contentOrigin.y)
        }

        public func pageRect(_ local: Rect2D) -> Rect2D {
            let placed = local.offsetBy(dx: contentOrigin.x, dy: contentOrigin.y)
            return frame.contains(placed) ? placed : placed.intersection(frame)
        }

        public func contentPoint(_ point: Point2D) -> Point2D? {
            guard frame.contains(point) else { return nil }
            return Point2D(x: point.x - contentOrigin.x, y: point.y - contentOrigin.y)
        }
    }

    /**
     * @brief 描述单页中展示的表格分片及其可滚动视口几何。
     */
    public struct TablePage {
        /// @brief 当前页显示的表格分片。
        public let fragment: EBookTableLayout.Fragment
        /// @brief 完整表格排版结果（用于全表预览）。
        public let whole: EBookTableLayout.Fragment
        /// @brief 表格在页面坐标系中的可见框矩形。
        public let frame: Rect2D
        /// @brief 表格分片宽度超出可见框宽度（允许 0.5 pt 误差），需要横向滚动。
        public var needsHorizontalScroll: Bool { fragment.width > frame.width + 0.5 }
        /// @brief 表格分片高度超出可见框高度（允许 0.5 pt 误差），需要纵向滚动。
        public var needsVerticalScroll: Bool { fragment.height > frame.height + 0.5 }
        /// @brief 表格在任一方向上是否需要滚动查看。
        public var needsScroll: Bool { needsHorizontalScroll || needsVerticalScroll }
        /// @brief 主滚动轴上的最大可滚动偏移量（逻辑点）。
        public var maximumScrollOffset: Double {
            max(0, needsVerticalScroll ? fragment.height - frame.height : fragment.width - frame.width)
        }

        fileprivate func centeredOffset(for anchor: Rect2D) -> Double {
            let distance = needsVerticalScroll ? anchor.midY - frame.midY : anchor.midX - frame.midX
            return min(max(0, distance), maximumScrollOffset)
        }

        /// Scroll coordinates are physical, independent of the surrounding column order.
        public func viewport(at offset: Double) -> TableViewport {
            pageViewport(offset: offset)
        }

        package func pageViewport(offset: Double) -> TableViewport {
            let offset = Double(offset)
            let clamped = offset.isFinite ? min(max(0, offset), maximumScrollOffset) : 0
            let delta = displacement(clamped)
            return TableViewport(frame: frame, contentOrigin: Point2D(x: frame.minX - delta.x, y: frame.minY - delta.y),
                                 scrollOffset: clamped)
        }

        /**
         * @brief 从表格局部可见矩形中提取主滚动轴上的当前滚动偏移。
         *
         * @param visible 表格内容坐标系下的当前可见区域。
         * @return 纵向滚动时返回 `visible.minY`，否则返回 `visible.minX`。
         */
        public func contentOffset(_ visible: Rect2D) -> Double {
            needsVerticalScroll ? visible.minY : visible.minX
        }

        /**
         * @brief 将标量滚动偏移转换为二维位移向量。
         *
         * @param offset 主滚动轴上的偏移量。
         * @return 对应主滚动轴的 `Point2D` 位移。
         */
        public func displacement(_ offset: Double) -> Point2D {
            needsVerticalScroll ? Point2D(x: 0, y: offset) : Point2D(x: offset, y: 0)
        }
    }

    /**
     * @brief 封装固定版式页面的绘制模型、缩放映射及文本层索引。
     */
    fileprivate struct FixedDrawing {
        /// @brief 解析并排布后的固定版式页面模型。
        let page: EBookFixedPage
        /// @brief 固定版式纸张在页面画布坐标系下的放置矩形。
        let rect: Rect2D
        /// @brief 固定版式文档坐标到页面画布坐标的等比缩放因子。
        let scale: Double
        /// @brief 图层树地址到对应排版 `Column` 的映射表，供绘制回调按图层顺序渲染文本。
        let textLayers: [[Int]: Column]

        /// @brief 将固定版式作者坐标系变换到页面画布坐标系的仿射变换矩阵。
        var transform: Affine2D {
            Affine2D(translationX: rect.minX, y: rect.minY).scaledBy(x: scale, y: scale)
        }
    }

    /**
     * @brief 描述页面坐标点命中文本或注音后的逻辑位置结果。
     */
    public struct Hit {
        /// @brief 命中的章节逻辑文本 UTF-16 偏移（命中注音时为其基准文本起始偏移）。
        public let logicalOffset: Int
        /// @brief 对应的原始文档源码节点位置。
        public let source: EBookPoint
        /// @brief 光标在字符边界处的亲和方向（前侧或后侧）。
        public let affinity: TextAffinity
        /// @brief 标识本次命中是否落在注音（Ruby）文本上。
        public var isRuby = false
    }

    /**
     * @brief 描述需叠加绘制在页面文本上的高亮或下划线标注。
     */
    public struct Highlight: Equatable {
        fileprivate var usesLineBands: Bool

        /// 朗读沿整行统一背景高度，保留临时蓝色，不参与批注命中。
        public static func readingAloud(_ range: Range<Int>) -> Self {
            var highlight = Self(markID: nil, range: range, color: .blue)
            highlight.usesLineBands = true
            return highlight
        }

        package var ink: RGBColor {
            style == .underline ? LayoutDecoration.underlineInk : color.epubColor(alpha: 0.40)
        }
        /**
         * @brief 创建一个文本高亮标注描述。
         *
         * @param markID 可选的批注/书签唯一标识。
         * @param range 章节逻辑文本中的 UTF-16 范围。
         * @param color 标注颜色主题。
         * @param style 可选的装饰样式（如填充或下划线），为 `nil` 时按默认填充处理。
         */
        public init(markID: String?, range: Range<Int>, color: LayoutDecoration.Color,
                    style: LayoutDecoration.Style? = nil) {
            self.markID = markID
            self.usesLineBands = markID != nil
            self.range = range
            self.color = color
            self.style = style
        }

        /// @brief 可选的标注唯一标识符。
        public let markID: String?
        /// @brief 标注覆盖的章节逻辑文本 UTF-16 范围。
        public let range: Range<Int>
        /// @brief 标注使用的语义配色。
        public let color: LayoutDecoration.Color
        /// @brief 可选的标注绘制样式。
        public var style: LayoutDecoration.Style?
    }

    /**
     * @brief 描述文本选区起止端点处的选择游标竖条与拖拽圆点几何。
     */
    public struct SelectionCaret {
        /// @brief 选区端点游标条的矩形区域。
        public let bar: Rect2D
        /// @brief 游标拖拽手柄圆点的中心坐标。
        public let knob: Point2D

        /**
         * @brief 返回按指定原点偏移平移后的选区游标副本。
         *
         * @param origin 平移偏移量。
         * @return 平移后的 `SelectionCaret`。
         */
        public func translated(by origin: Point2D) -> Self {
            Self(bar: bar.offsetBy(dx: origin.x, dy: origin.y), knob: Point2D(x: knob.x + origin.x, y: knob.y + origin.y))
        }
    }

    /**
     * @brief 表示嵌入在正文或表格中的数学公式及其排版度量。
     */
    public struct EmbeddedFormula: Identifiable {
        /**
         * @brief 数学公式的底层绘制方式。
         */
        enum Drawing {
            /// @brief 使用原生矢量数学排版引擎绘制。
            case math(EBookMathLayout)
            /// @brief 回退使用出版物附带的公式位图/矢量图像资源绘制。
            case image(EBookReference)
        }

        /// @brief 章节中解析出的原始公式元数据。
        public let formula: EBookFormula
        /// @brief 公式占位符在排版属性字符串中的 UTF-16 偏移。
        public var layoutOffset: Int
        /// @brief 公式的具体渲染载体（矢量数学布局或回退图像）。
        let drawing: Drawing
        /// @brief 公式在原始 1:1 比例下的排版宽度。
        public let width: Double
        /// @brief 公式基线以上的升部高度（原始比例）。
        public let ascent: Double
        /// @brief 公式基线以下的降部深度（原始比例）。
        public let descent: Double
        /// @brief 为适配当前栏宽/栏高而施加的页面缩小比例（取值 `(0, 1]`）。
        public let pageScale: Double

        /// @brief 以公式在章节逻辑文本中的起始偏移作为稳定唯一标识。
        public var id: Int { formula.range.lowerBound }
        /// @brief 公式在原始 1:1 比例下的整体尺寸（宽 × (升部 + 降部)）。
        public var size: Size2D { Size2D(width: width, height: ascent + descent) }
        /// @brief 指示该公式因页面空间受限而被缩小，支持用户点开放大查看。
        public var canExpand: Bool { pageScale < 0.999 }
    }

    /**
     * @brief 单个公式在排版行内的具体放置矩形。
     */
    private struct FormulaPlacement {
        /// @brief 对应的嵌入公式模型。
        let item: EmbeddedFormula
        /// @brief 公式在栏坐标系下缩放后的绘制与命中矩形。
        let rect: Rect2D
        let vertical: Bool

        /// 公式局部坐标映射到栏坐标。竖排以右上角为原点，顺时针旋转四分之一圈。
        var transform: Affine2D {
            vertical
                ? Affine2D(a: 0, b: 1, c: -1, d: 0, tx: rect.maxX, ty: rect.minY)
                : Affine2D(translationX: rect.minX, y: rect.minY)
        }
    }

    /**
     * @brief 单个插图资源及其在页面中的目标绘制矩形。
     */
    fileprivate struct ImagePlacement {
        /// @brief 插图资源引用。
        let reference: EBookReference
        /// @brief 插图绘制矩形。
        let rect: Rect2D
    }

    /**
     * @brief 吸纳自下一独立插图章节、并置于当前章尾页的插图记录。
     */
    fileprivate struct FollowingIllustration {
        /// @brief 来源独立插图章节的脊柱索引。
        let section: Int
        /// @brief 插图在当前页中的放置信息。
        let placement: ImagePlacement
        /// @brief 插图的替代文本说明。
        let description: String
        /// @brief 可选的无障碍语音朗读标签。
        let speech: ImageSpeech?
    }

    /**
     * @brief 图像的无障碍朗读标签与对应文档元素路径。
     */
    fileprivate struct ImageSpeech {
        /// @brief 图像元素在章节 DOM 树中的节点路径。
        let path: [Int]
        /// @brief 经空白折叠整理后的朗读标签文本。
        let label: String

        /**
         * @brief 根据 HTML/ARIA 属性与 CSS 可见性提取作者声明的图像无障碍朗读信息。
         *
         * 若元素的 `role` 为 `presentation`/`none`，或其自身/任意祖先声明了 `aria-hidden="true"`、
         * `display: none`，或自身声明了 `visibility: hidden`，则返回 `nil`。
         *
         * @param element 目标图像元素。
         * @param chapter 元素所属章节。
         * @param css 可选的章节 CSS 样式表。
         * @return 有效的 `ImageSpeech`；若该图像不应对辅读技术暴露则返回 `nil`。
         */
        static func authored(for element: EBookChapter.Element, in chapter: EBookChapter, css: EBookCSS? = nil) -> Self? {
            let role = element.attributes["role"]?.split(whereSeparator: \.isWhitespace).first
            guard role != "presentation", role != "none" else { return nil }
            var path = element.path
            while let ancestor = chapter.element(at: path) {
                let style = css?.declarations(for: ancestor)
                guard ancestor.attributes["aria-hidden"]?.lowercased() != "true", style?["display"] != "none",
                      path != element.path || style?["visibility"] != "hidden" else { return nil }
                if path.isEmpty { break }
                path.removeLast()
            }
            let words = (element.attributes["aria-label"] ?? element.attributes["alt"] ?? "")
                .split(whereSeparator: \.isWhitespace)
            return words.isEmpty ? nil : .init(path: element.path, label: words.joined(separator: " "))
        }
    }

    /**
     * @brief 用于全屏插图灯箱预览的图像句柄，支持异步按需解码高分辨率图像。
     */
    public struct ImagePreview: Sendable {
        /// @brief 插图在出版物中的资源引用。
        public let reference: EBookReference
        /// @brief 插图的替代文本或无障碍说明。
        public let description: String
        /// @brief 提供图像原始数据的出版物引用。
        package let package: any LayoutPublication
    }

    /**
     * @brief 将位图中的近白色像素（阈值 ≥ 250/255）替换为全透明，以便与暖色纸张底色融合。
     *
     * @param image 原始位图。
     * @return 处理后的透明背景位图；若未发现近白像素、任务被取消或上下文创建失败则返回原图。
     */
    public nonisolated static func withTransparentWhiteBackground(_ image: RasterPixels) -> RasterPixels {
        let width = image.width
        let height = image.height
        guard !image.isMask else { return image }
        var bytes = image.bytes
        var removedWhite = false
        for row in 0..<height {
            if Task.isCancelled { return image }
            let stride = image.bytesPerRow
            bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                let rowBytes = raw.baseAddress!.advanced(by: row * stride).assumingMemoryBound(to: UInt8.self)
                for column in 0..<width {
                    let pixel = rowBytes.advanced(by: column * 4)
                    let alpha = pixel[3]
                    let white = UInt8((Int(alpha) * 250 + 254) / 255)
                    if alpha > 0, pixel[0] >= white, pixel[1] >= white, pixel[2] >= white {
                        pixel.update(repeating: 0, count: 4)
                        removedWhite = true
                    }
                }
            }
        }
        guard removedWhite else { return image }
        return RasterPixels(width: width, height: height, bytesPerRow: image.bytesPerRow,
                            space: image.space, bytes: bytes) ?? image
    }

    /**
     * @brief 描述页面中允许正文环绕排布的浮动插图及其排斥框。
     */
    public struct FloatingImage {
        /// @brief 浮动插图锚点在排版字符串中的 UTF-16 偏移。
        public let layoutOffset: Int
        /// @brief 插图在出版物中的资源引用。
        public let reference: EBookReference
        /// @brief 插图自身的绘制矩形（页面坐标系）。
        public let rect: Rect2D
        /// @brief 含外边距的文本环绕排斥区域矩形。
        public let exclusion: Rect2D
        /// @brief 插图或外层锚点携带的可选超链接目标。
        public let link: EBookChapter.Link?
        /// @brief 可选的无障碍语音朗读标签。
        fileprivate let speech: ImageSpeech?
    }

    /**
     * @brief 描述横跨整个页面内容宽度的跨栏插图。
     */
    public struct SpanningImage {
        /// @brief 跨栏插图锚点在排版字符串中的 UTF-16 偏移。
        public let layoutOffset: Int
        /// @brief 插图在出版物中的资源引用。
        public let reference: EBookReference
        /// @brief 插图在页面坐标系下的绘制矩形。
        public let rect: Rect2D
        /// @brief 插图或外层锚点携带的可选超链接目标。
        public let link: EBookChapter.Link?
        /// @brief 可选的无障碍语音朗读标签。
        fileprivate let speech: ImageSpeech?
    }

    /**
     * @brief 单个注音（Ruby）在排版行旁的具体定位与缩放信息。
     */
    private struct RubyPlacement {
        /// @brief 注音分组模型（含基准范围与 `HBLine`）。
        let group: EBookTypography.Ruby
        /// @brief 注音文本绘制基线起点。
        let baseline: Point2D
        /// @brief 注音文本的外接边界矩形（用于绘制与命中测试）。
        let bounds: Rect2D
        /// @brief 为适应基准字宽而施加的压缩缩放因子（范围 `[0.55, 1]`）。
        let scale: Double
    }

    /**
     * @brief 竖排中的纵中横（Tate-chu-yoko）组合文本放置信息。
     */
    private struct CombinedPlacement {
        /// @brief 排版文本中的纵中横标记项。
        let item: EBookLayoutText.CombinedMark
        /// @brief 组合文本在竖排行内占据的方框区域。
        let rect: Rect2D

        /// @brief 纵中横文本绘制基线起点。
        var baseline: Point2D { Point2D(x: rect.midX + item.group.origin.x, y: rect.midY + item.group.origin.y) }

        /**
         * @brief 将组合行内的水平偏移映射为栏坐标系下的 X 坐标。
         *
         * @param offset 组合 `HBLine` 内的横向偏移量。
         * @return 缩放并平移后的 X 坐标。
         */
        func x(at offset: Double) -> Double { baseline.x + offset * item.group.scale.width }
    }

    /// @brief 本次排版对应的电子书章节模型。
    public let chapter: EBookChapter
    /// @brief 本次排版使用的配置参数。
    public let configuration: Configuration
    /// @brief 各章节、表格单元格和固定页正文共用的排版后端。
    public var textBackend: LayoutAppearance.TextBackend { configuration.textBackend }
    /// @brief 章节解析后的主导书写模式（横排或竖排）。
    public let writingMode: EBookWritingMode
    /// @brief 排版生成的全部页面数组。
    public let pages: [Page]
    /// @brief 包含独立表格分片的页面索引列表（用于加速偏移量到页码的查找）。
    private let tablePageIndices: [Int]
    /// @brief 各插图资源引用对应的尺寸测量状态表。
    public let imageDimensions: [EBookReference: ImageDimensions]
    /// @brief 若本章承接在上一章尾页的剩余栏位中开篇，记录该开篇栏位矩形。
    public let openingLeaf: Rect2D?
    /// @brief 是否启用双栏流式阅读的跨章衔接续排。
    private let continuesChapters: Bool
    /// @brief 经样式、占位符与索引映射构建后的章节排版文本对象。
    private let text: EBookLayoutText
    package let artworkScope = withUnsafeBytes(of: UUID().uuid) { $0.loadUnaligned(as: SIMD2<UInt64>.self) }
    /// @brief 所属电子书出版物对象。
    private let package: any LayoutPublication
    /// @brief 跨布局共享的解码位图缓存。
    private let imageCache: EBookDecodedImages
    /// @brief SVG 矢量插图解析与渲染管理器。
    private let svgImages: EBookSVGImages
    /// @brief 固定版式或纯图页的作者原始画布尺寸；流式章节为 `nil`。
    private let fixedAuthorSize: Size2D?

    /**
     * @brief 为指定章节创建排版实例。
     *
     * 当 `continuesChapters` 为 `true` 且出版物支持跨章续排时，会自动向 `chapterOpenings`
     * 查询本章是否需要承接在上一章尾页的剩余栏位中开篇。
     *
     * @param package 章节所属的出版物对象。
     * @param chapter 待排版的章节模型。
     * @param configuration 排版视口、外观与分栏配置。
     * @param imageDimensions 预先测得的插图尺寸表，默认为空字典。
     * @param continuesChapters 是否启用跨章尾页续排，默认为 `false`。
     * @throws PublicationReadError 当视口无效、超过排版行数限制或资源读取失败时抛出。
     */
    public convenience init(package: any LayoutPublication, chapter: EBookChapter, configuration: Configuration,
                     imageDimensions: [EBookReference: ImageDimensions] = [:], continuesChapters: Bool = false) throws {
        var opening: Rect2D?
        if continuesChapters, let flowBook = package as? any ChapterFlowPublication {
            opening = flowBook.chapterOpenings.opening(for: chapter, in: flowBook, configuration: configuration)?.frame
        }
        try self.init(package: package, chapter: chapter, configuration: configuration, imageDimensions: imageDimensions,
                      previous: nil, openingLeaf: opening, continuesChapters: continuesChapters)
    }

    /**
     * @brief 构建分页模式下的章节排版，并自动处理独立插图宿主衔接与双栏跨章续排。
     *
     * @param package 章节所属的出版物对象。
     * @param chapter 待排版的章节模型。
     * @param configuration 排版配置。
     * @param imageDimensions 已知插图尺寸表。
     * @return 构建完成的 `EBookLayout` 实例。
     * @throws PublicationReadError 排版或读取资源出错时抛出。
     */
    public static func paginatedSection(package: any LayoutPublication, chapter: EBookChapter,
                                 configuration: Configuration, imageDimensions: [EBookReference: ImageDimensions]) throws -> EBookLayout {
        let continuesChapters = package is any ChapterFlowPublication && configuration.columnCount == 2 && !chapter.isFixedPage
        if !continuesChapters,
           let opening = illustrationHost(for: chapter, in: package, configuration: configuration)?.followingContinuation {
            return opening.layout
        }
        let layout = try EBookLayout(package: package, chapter: chapter, configuration: configuration,
                                     imageDimensions: imageDimensions, continuesChapters: continuesChapters)
        if continuesChapters, (!configuration.independentChapters || configuration.pairsChapterLeaves), let flow = package as? any ChapterFlowPublication,
           flow.spine.indices.contains(chapter.spineIndex), flow.spine[chapter.spineIndex].isLinear,
           reflowImages(in: chapter).allSatisfy({ imageDimensions[$0] != nil && imageDimensions[$0] != .pending }) {
            flow.chapterOpenings.record(layout)
        }
        return layout
    }

    /**
     * @brief 内部主初始化器，支持复用前一次排版结果中未受插图尺寸变更影响的前缀页面。
     *
     * @param package 章节所属出版物对象。
     * @param chapter 待排版章节模型。
     * @param configuration 排版配置。
     * @param imageDimensions 插图尺寸表。
     * @param previous 可选的旧版排版实例，用于增量重排时复用前缀页面与缓存。
     * @param openingLeaf 可选的承接开篇栏位矩形。
     * @param continuesChapters 是否允许在本章尾页继续承接下一章开篇。
     * @throws PublicationReadError 视口尺寸非法、任务取消或资源超限时抛出。
     */
    fileprivate init(package: any LayoutPublication, chapter: EBookChapter, configuration: Configuration,
                     imageDimensions: [EBookReference: ImageDimensions], previous: EBookLayout?,
                     openingLeaf: Rect2D? = nil, continuesChapters: Bool = false) throws {
        let size = configuration.viewport
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            throw PublicationReadError.resourceLimit
        }
        self.chapter = chapter
        self.package = package
        self.configuration = configuration
        let svgImages = previous?.svgImages ?? EBookSVGImages(publication: package)
        self.svgImages = svgImages
        var imageDimensions = imageDimensions
        if let reference = chapter.standaloneIllustration?.image, imageDimensions[reference] == .pending {
            imageDimensions[reference] = (try? Self.imageSize(reference, in: package)).map(ImageDimensions.measured) ?? .unavailable
        }
        self.imageDimensions = imageDimensions
        self.continuesChapters = continuesChapters
        imageCache = (package as? any ChapterFlowPublication)?.decodedImages ?? previous?.imageCache ?? EBookDecodedImages()
        let documentViewport = configuration.fixedDocumentViewport ?? size
        let fixedSize = chapter.fixedMarkup ? EBookFixedPage.dimensions(chapter, viewport: documentViewport) : nil
        let css = EBookCSS(chapter: chapter, publication: package, viewport: .init(width: (fixedSize ?? size).width, height: (fixedSize ?? size).height))
        var appearance = configuration.appearance
        if chapter.fixedMarkup {
            appearance.restorePublicationTypography()
            appearance.theme = .light
        }
        let typography = try EBookTypography(chapter: chapter, stylesheet: css, appearance: appearance, publication: package)
        writingMode = typography.writingMode
        var bounds = Self.columnBounds(configuration, rightToLeft: package.readingDirection == "rtl")
        // A declared image-only cover owns its spread. Keep the publication's
        // two-column configuration for the opening cache and subsequent pages.
        let soloCover = bounds.count == 2 && !chapter.isFixedPage && chapter.text.length == 0
            && chapter.spineIndex == package.spine.firstIndex(where: \.isLinear)
            && package.coverReferences.contains { reference in
                reference.path == chapter.reference.path || chapter.elements.contains { $0.image?.path == reference.path }
            }
        if soloCover {
            var frame = bounds[0].union(bounds[1])
            if let image = chapter.standaloneIllustration?.image,
               case .measured(let natural) = imageDimensions[image], natural.width > 0, natural.height > 0 {
                let width = min(frame.width, frame.height * natural.width / natural.height)
                frame = frame.insetBy(dx: (frame.width - width) / 2, dy: 0)
            }
            bounds = [frame]
        }
        let spanningSize = !chapter.fixedMarkup && writingMode == .horizontal && bounds.count == 2 ? bounds[0].union(bounds[1]).size : nil
        if let reference = chapter.imagePage {
            fixedAuthorSize = try Self.imageSize(reference, in: package)
        } else {
            fixedAuthorSize = fixedSize
        }
        text = try EBookLayoutText(chapter: chapter, typography: typography, css: css, mode: writingMode,
                                       maxAttachmentSize: fixedSize ?? bounds.first?.size ?? size, spanningSize: spanningSize,
                                       explicitSpansOnly: configuration.pairsChapterLeaves, viewport: size, package: package, imageDimensions: imageDimensions)
        let pairLeaves = configuration.pairsChapterLeaves && configuration.columnCount == 2
            && configuration.appearance.flow == .paginated
        let requiresSpread = text.startsOnNewPage && (!pairLeaves || text.sidedOpening)
        let openingLeaf = requiresSpread && configuration.appearance.flow == .paginated ? nil : openingLeaf
        self.openingLeaf = openingLeaf
        if chapter.fixedMarkup {
            var imageSizes: [String: Size2D] = [:]
            let layoutText = text
            let authorPage = try EBookFixedPage(chapter: chapter, css: css, text: text.attributed, hb: text.hb,
                                                     definitionText: typography.svgDefinitionText,
                                                     svgTextInstance: typography.svgTextInstance,
                                                     viewport: documentViewport,
                                                     svgResources: svgImages.resources,
                                                     additionalAnchorPaths: configuration.fixedAnchorPaths[chapter.spineIndex] ?? [],
                                                     legacyPageImage: package.legacyPageImage(in: chapter, css: css),
                                                     layoutRange: layoutText.inclusiveLayoutRange,
                                                     alternativeText: { typography.imageAlternative($0, at: $1) },
                                                     svgImageHasAspectRatio: svgImages.hasAspectRatio,
                                                     svgIntrinsicSize: svgImages.intrinsicSize,
                                                     imageReference: svgImages.resources.imageReference(_:from:)) { reference in
                if package.isSVGImage(reference) { return svgImages.size(of: reference) }
                if let cached = imageSizes[reference.path] { return cached == .zero ? nil : cached }
                let result = try? Self.imageSize(reference, in: package)
                imageSizes[reference.path] = result ?? .zero
                return result
            }
            tablePageIndices = []
            pages = [Self.fixedPage(authorPage, text: text.attributed, configuration: configuration)]
        } else if let reference = chapter.imagePage, let dimensions = fixedAuthorSize {
            let image = Self.imagePage(reference, imageSize: dimensions, configuration: configuration)
            tablePageIndices = []
            pages = [image]
        } else {
            var prefix = previous?.pagesBeforeImageChanges(in: imageDimensions, updatedText: text) ?? []
            let tables = EBookTable.read(chapter)
            let layoutText = text
            let end = layoutText.attributed.length
            let paged = configuration.appearance.flow == .paginated
            let pageStart = configuration.pageStart.flatMap { anchor -> Int? in
                guard paged, anchor.section == chapter.spineIndex, anchor.offset > 0, anchor.offset < chapter.text.length else { return nil }
                let table = tables.first { $0.element.range.contains(anchor.offset) }
                return layoutText.pageBreak(forSource: table?.element.range.lowerBound ?? anchor.offset)
            }
            let authoredBreaks = paged ? layoutText.authoredPageBoundaries.filter { $0 > 0 && $0 < end } : []
            let hb = tables.isEmpty && layoutText.rectangularFlow && end > 0 ? layoutText.hb : nil
            // Only the trailing synthetic height reservation can shrink. Never discard
            // authored text, an intervening block, or scrollable content.
            let trailingEdge = paged && hb != nil && writingMode == .horizontal ? layoutText.boxes.last {
                $0.style.contentHeight > 0 && $0.range.upperBound == end
            }?.closingEdge : nil
            // Let the table paginator fit opening prose, short tables and following text together.
            if hb == nil, let openingLeaf, prefix.isEmpty, text.horizontalBlocks.isEmpty, tables.isEmpty,
               let page = try Self.openingPage(layoutText, in: openingLeaf, viewport: size, mode: writingMode,
                                               before: min(pageStart ?? end, authoredBreaks.first ?? end)) {
                prefix.append(page)
            }
            let start = prefix.last?.layoutRange.upperBound ?? 0
            let continuation = prefix.last?.continuedCaption
            let mixed = tables.isEmpty && !text.horizontalBlocks.isEmpty
            func paginateRange(_ range: Range<Int>, continuedCaption: Int?) throws -> [Page] {
                if let hb {
                    return try Self.paginateHB(hb, bounds: bounds, mode: typography.writingMode, viewport: size,
                                               range: range, opening: range.lowerBound == 0 ? openingLeaf : nil,
                                               trailingEdge: trailingEdge)
                }
                if mixed {
                    return try Self.paginateMixedWritingModes(layoutText, bounds: bounds, mode: typography.writingMode,
                                                              viewport: size, range: range, openingLeaf: openingLeaf)
                }
                if tables.isEmpty {
                    return try Self.paginate(layoutText, bounds: bounds, mode: typography.writingMode, viewport: size,
                                             range: range, continuedCaption: continuedCaption)
                }
                return try Self.paginate(tables, in: chapter, text: layoutText, css: css, bounds: bounds,
                                         mode: typography.writingMode, axes: typography.tableAxes, viewport: size, range: range,
                                         fitColumn: paged || typography.writingMode != .horizontal,
                                         openingLeaf: range.lowerBound == 0 ? openingLeaf : nil,
                                         continuedCaption: continuedCaption)
            }
            var breaks = Set(authoredBreaks.filter { $0 > max(start, continuation ?? start) })
            if !mixed, let pageStart, pageStart > max(start, continuation ?? start), pageStart < end {
                breaks.insert(pageStart)
            }
            var fragments: [Page] = []
            var lower = start
            for upper in breaks.sorted() + [end] {
                if lower < upper || (start == end && prefix.isEmpty) {
                    // A page break already advances to a new physical leaf. Only
                    // sided breaks and explicit navigation anchors force a new spread.
                    if pairLeaves, let hb, lower != pageStart, !layoutText.sidedBreaks.contains(lower),
                       let last = fragments.indices.last, fragments[last].columns.count == 1,
                       fragments[last].columns[0].bounds == bounds[0] {
                        let parts = try Self.paginateHB(hb, bounds: bounds, mode: typography.writingMode,
                                                        viewport: size, range: lower..<upper, opening: bounds[1],
                                                        trailingEdge: trailingEdge)
                        guard let right = parts.first else { throw PublicationReadError.resourceLimit }
                        fragments[last].columns += right.columns
                        fragments[last].layoutRange = fragments[last].layoutRange.lowerBound..<right.layoutRange.upperBound
                        fragments += parts.dropFirst()
                    } else {
                        fragments += try paginateRange(lower..<upper, continuedCaption: lower == start ? continuation : nil)
                    }
                }
                lower = upper
            }
            var rendered = prefix + fragments
            if paged, !soloCover, (!layoutText.endsWithPageBreak || (pairLeaves && !layoutText.sidedBreaks.contains(end))),
               let index = rendered.indices.last,
               openingLeaf == nil || index > 0 {
                // An illustration-only spine item may finish the current leaf,
                // but a forced break must not pack it under the preceding text.
                if writingMode == .horizontal && !layoutText.endsWithPageBreak {
                    Self.appendFollowingIllustration(to: &rendered[index], after: chapter, in: package,
                                                     configuration: configuration, bounds: bounds)
                    rendered[index].continuation = Self.continuation(after: rendered[index], chapter: chapter, in: package,
                                                                     configuration: configuration, bounds: bounds)
                }
                if continuesChapters, (!configuration.independentChapters || configuration.pairsChapterLeaves), rendered[index].continuation == nil {
                    rendered[index].continuation = Self.chapterContinuation(after: rendered[index], chapter: chapter,
                                                                           in: package, configuration: configuration,
                                                                           bounds: bounds, mode: writingMode)
                }
            }
            pages = rendered.isEmpty ? [Page(size: size, columns: [], layoutRange: 0..<0)] : rendered
            // Only dedicated table fragments can override the normal page boundary search.
            // Index the final pages so a reused prefix and a repaginated suffix stay in sync.
            let laidOutPages = pages
            tablePageIndices = tables.isEmpty ? [] : laidOutPages.indices.filter { laidOutPages[$0].table != nil }
        }
    }

    /**
     * @brief 收集流式章节中所有需要预先测量尺寸的非公式插图引用（按文档顺序去重）。
     *
     * @param chapter 目标章节模型。
     * @return 去重后的插图资源引用列表；固定版式章节返回空数组。
     */
    public static func reflowImages(in chapter: EBookChapter) -> [EBookReference] {
        guard !chapter.isFixedPage else { return [] }
        var references: Set<EBookReference> = []
        return chapter.elements.compactMap { element in
            guard !element.isFormula, let reference = element.image, references.insert(reference).inserted else { return nil }
            return reference
        }
    }

    /**
     * @brief 批量测量指定插图列表的固有尺寸，并在每次迭代检查任务取消状态。
     *
     * @param references 待测量的插图资源引用列表。
     * @param package 提供图像数据的出版物对象。
     * @return 插图引用到 `ImageDimensions` 测量结果的字典。
     * @throws CancellationError 当前并发任务被取消时抛出。
     */
    public static func measureImages(_ references: [EBookReference], in package: any LayoutPublication) throws -> [EBookReference: ImageDimensions] {
        var result: [EBookReference: ImageDimensions] = [:]
        for reference in references {
            try Task.checkCancellation()
            let size = try? imageSize(reference, in: package)
            result[reference] = size.map(ImageDimensions.measured) ?? .unavailable
        }
        try Task.checkCancellation()
        return result
    }

    /**
     * @brief 使用新测得的插图尺寸增量重排当前章节，并复用受影响位置之前的页面。
     *
     * @param dimensions 新增或更新的插图尺寸映射表。
     * @return 若尺寸有变化则返回重新排版后的新 `EBookLayout`，否则直接返回 `self`。
     * @throws PublicationReadError 重新排版失败或任务取消时抛出。
     */
    public func updatingImageDimensions(_ dimensions: [EBookReference: ImageDimensions]) throws -> EBookLayout {
        let updated = imageDimensions.merging(dimensions, uniquingKeysWith: { _, measured in measured })
        guard updated != imageDimensions else { return self }
        return try EBookLayout(package: package, chapter: chapter, configuration: configuration,
                                    imageDimensions: updated, previous: self, openingLeaf: openingLeaf,
                                    continuesChapters: continuesChapters)
    }

    /**
     * @brief 找出在首个尺寸发生变化的插图之前、可直接复用的前缀页面列表。
     *
     * 回溯至包含该插图（或其所属 `figure` / 正交横排块）的段落起点，确保前缀页面与新排版文本偏移完全一致。
     *
     * @param dimensions 更新后的插图尺寸表。
     * @param updatedText 使用新尺寸构建的排版文本对象。
     * @return 可安全复用的旧前缀页面数组。
     */
    private func pagesBeforeImageChanges(in dimensions: [EBookReference: ImageDimensions], updatedText: EBookLayoutText) -> [Page] {
        var firstImage = chapter.text.length
        for element in chapter.elements {
            guard let reference = element.image, dimensions[reference] != imageDimensions[reference] else { continue }
            var offset = element.range.lowerBound
            var ancestor = element.path
            while !ancestor.isEmpty {
                ancestor.removeLast()
                if let container = chapter.element(at: ancestor), container.name == "figure" { offset = container.range.lowerBound }
            }
            firstImage = min(firstImage, offset)
        }
        let orthogonal = text.horizontalBlocks.first { $0.style.element.range.contains(firstImage) || $0.style.element.range.upperBound == firstImage }
        let affected = orthogonal?.style.element.range.lowerBound ?? firstImage
        let paragraph = chapter.text.paragraphs.last { $0.lowerBound <= affected }
        let restart = paragraph?.lowerBound ?? 0
        let limit = text.layoutOffset(forSource: restart, affinity: .before)
        guard limit == updatedText.layoutOffset(forSource: restart, affinity: .before) else { return [] }
        var prefix = pages.prefix { $0.layoutRange.upperBound < limit }
        while let captionEnd = prefix.last?.continuedCaption, captionEnd >= limit { prefix = prefix.dropLast() }
        return Array(prefix)
    }

    /**
     * @brief 查找指定位置选择器（如片段 ID 或 CFI 选择器）所在的页码索引。
     *
     * @param selector 章节内的逻辑位置选择器字符串。
     * @return 对应页面的零基索引；选择器无法解析时返回 `nil`。
     */
    public func pageIndex(forSelector selector: String) -> Int? {
        guard let range = chapter.logicalRange(for: selector) else { return nil }
        return pageIndex(forLogicalOffset: range.lowerBound)
    }

    /**
     * @brief 查找章节逻辑文本中指定 UTF-16 偏移量所在的页码索引。
     *
     * 优先检查独立表格分片页，再通过二分查找定位到正文页。
     *
     * @param offset 章节逻辑文本中的 UTF-16 偏移量（范围 `0...chapter.text.length`）。
     * @return 对应页面的零基索引；偏移越界或页面列表为空时返回 `nil`。
     */
    public func pageIndex(forLogicalOffset offset: Int) -> Int? {
        guard (0...chapter.text.length).contains(offset), !pages.isEmpty else { return nil }
        let target = text.layoutOffset(forSource: offset, affinity: .after)
        var tablePage: Int?
        for index in tablePageIndices {
            guard let table = pages[index].table, table.fragment.source.contains(offset) else { continue }
            if table.fragment.readingRanges.contains(where: { $0.contains(target) }) { return index }
            if tablePage == nil { tablePage = index }
        }
        if let tablePage { return tablePage }
        let index = Self.lowerBound(pages.count) { pages[$0].layoutRange.upperBound > target }
        return min(index, pages.count - 1)
    }

    /**
     * @brief 返回指定页面上各有效逻辑页片（单页或双栏中的左右栏）中心点的归一化 X 坐标（范围 `0...1`）。
     *
     * @param index 页面零基索引。
     * @param includesContinuation 是否将承接在当前页的下一章续排栏位计入有效页片，默认为 `true`。
     * @return 各页片中心 X 坐标占页宽比例的数组。
     */
    public func positionPageCenters(onPage index: Int, includesContinuation: Bool = true) -> [Double] {
        positionLeaves(onPage: index, includesContinuation: includesContinuation).map(\.center)
    }

    /// @brief 若本章尾页吸纳了下一章的独立插图，返回该插图章节的脊柱索引。
    public var followingIllustrationSection: Int? { pages.last?.followingIllustration?.section }

    /// @brief 若本章尾页承接了下一章的开篇续排，返回对应的 `Continuation` 信息。
    public var followingContinuation: Continuation? { pages.last?.continuation }

    /**
     * @brief 描述可用于书签角标定位与范围判定的单个逻辑页片（单页或双栏中的一栏）。
     */
    public struct BookmarkLeaf: Hashable {
        /// @brief 该页片内容所属章节的脊柱索引。
        public let section: Int
        /// @brief 该页片覆盖的逻辑文本起始 UTF-16 偏移。
        public let start: Int
        /// @brief 该页片覆盖的逻辑文本结束 UTF-16 偏移。
        public let end: Int
        /// @brief 该页片在页面坐标系下的右边缘 X 坐标（用于放置书签标记）。
        public let right: Double
    }

    /**
     * @brief 计算指定书签页片的右边缘在给定视口裁切矩形内的局部 X 坐标。
     *
     * @param leaf 目标书签页片。
     * @param crop 页面坐标系下的当前可见裁切矩形。
     * @return 若页片右边缘可见，返回其相对于 `crop.minX` 的 X 坐标；否则返回 `nil`。
     */
    public func bookmarkEdge(for leaf: BookmarkLeaf, in crop: Rect2D) -> Double? {
        guard leaf.right > crop.minX, leaf.right <= crop.maxX + configuration.margin + 1 else { return nil }
        return min(leaf.right, crop.maxX) - crop.minX
    }

    /**
     * @brief 枚举指定页面上用于书签匹配与绘制的逻辑页片列表。
     *
     * 在双栏模式下会分别拆出左右栏对应的逻辑范围或吸纳的独立插图章节，排除下一章续排栏位。
     *
     * @param index 页面零基索引。
     * @return 该页对应的 `BookmarkLeaf` 数组。
     */
    public func bookmarkLeaves(onPage index: Int) -> [BookmarkLeaf] {
        let page = pages[index]
        let range = logicalRange(onPage: index) ?? 0..<0
        let section = chapter.spineIndex
        let leaves = positionLeaves(onPage: index)
        if leaves.count == 1, leaves.first?.center == 0.5, page.followingIllustration == nil {
            return [.init(section: section, start: range.lowerBound, end: range.upperBound, right: page.size.width)]
        }
        let secondStart = leaves.dropFirst().first?.firstLine.map { text.sourceOffset(forLayout: $0) }
        return leaves.enumerated().compactMap { order, leaf in
            let x = leaf.center * page.size.width
            let right = x < page.size.width / 2 ? page.size.width / 2 : page.size.width
            if let image = page.followingIllustration, leaf.firstLine == nil, (image.placement.rect.minX...image.placement.rect.maxX).contains(x) {
                return .init(section: image.section, start: 0, end: 0, right: right)
            }
            if range.isEmpty, page.followingIllustration != nil { return nil }
            if page.continuation.map({ ($0.frame.minX...$0.frame.maxX).contains(x) }) == true { return nil }
            let start = order == 1 ? secondStart ?? range.lowerBound : range.lowerBound
            let end = order == 0 ? secondStart ?? range.upperBound : range.upperBound
            return .init(section: section, start: start, end: end, right: right)
        }
    }

    /// @brief 若本章尾页吸纳了后续独立插图，返回该插图在尾页各逻辑页片中的零基序号。
    public var followingIllustrationLeafNumber: Int? {
        guard let page = pages.last, let image = page.followingIllustration else { return nil }
        return positionPageCenters(onPage: pages.count - 1).lastIndex { center in
            (image.placement.rect.minX...image.placement.rect.maxX).contains(center * page.size.width)
        }
    }

    /**
     * @brief 计算指定页面中实际包含内容的逻辑页片（双栏时逐栏检测文本、插图或续排）及其首行排版偏移。
     *
     * @param index 页面零基索引。
     * @param includesContinuation 是否计入续排栏位，默认为 `true`。
     * @return 每项包含页片中心归一化 X 坐标与可选首行排版起始偏移的元组数组。
     */
    private func positionLeaves(onPage index: Int, includesContinuation: Bool = true) -> [(center: Double, firstLine: Int?)] {
        let page = pages[index]
        let bounds = Self.columnBounds(configuration, rightToLeft: package.readingDirection == "rtl")
        guard bounds.count == 2, page.fixedDrawing == nil, page.image == nil,
              page.spanningImages.isEmpty, page.continuedCaption == nil else { return [(0.5, nil)] }
        let leaves: [(center: Double, firstLine: Int?)] = bounds.compactMap { slot in
            let first = page.columns.lazy.flatMap(\.lines).filter {
                slot.contains(Point2D(x: $0.bounds.midX, y: $0.bounds.midY))
            }.map(\.layoutRange.lowerBound).min()
            let image = page.floatingImages.contains { slot.intersects($0.rect) }
                || page.followingIllustration.map { slot.intersects($0.placement.rect) } == true
            let continuation = includesContinuation && page.continuation?.frame.intersects(slot) == true
            let table = page.table.map { slot.intersects($0.frame) } == true
            guard first != nil || image || table || continuation else { return nil }
            return (slot.midX / page.size.width, first)
        }
        return leaves.isEmpty ? [(0.5, nil)] : leaves
    }

    /**
     * @brief 生成用于全书阅读进度计算与页码统计的章节分页摘要。
     *
     * @param titles 本章节内提取的目录标题锚点列表，默认为空。
     * @param includesContinuation 是否在页片计数中包含尾页的下一章续排栏位，默认为 `true`。
     * @return 包含各页结束偏移、页片范围、次栏起点及表格映射的 `LayoutProgress.ChapterPages`。
     */
    public func progressPages(titles: [LayoutProgress.ChapterTitle] = [], includesContinuation: Bool = true) -> LayoutProgress.ChapterPages {
        func sourceBoundary(_ part: Int) -> Int {
            Self.lowerBound(chapter.text.length + 1) {
                text.layoutOffset(forSource: $0, affinity: .after) >= part
            }
        }
        let tables: [LayoutProgress.ChapterPages.Table] = tablePageIndices.compactMap { index in
            guard let fragment = pages[index].table?.fragment else { return nil }
            let ranges = fragment.readingRanges.map { sourceBoundary($0.lowerBound)..<sourceBoundary($0.upperBound) }
            return .init(page: index, source: fragment.source, visibleText: ranges)
        }
        var next = 0
        var leaves: [Range<Int>] = []
        var secondStarts: [Int?] = []
        for index in pages.indices {
            let slots = positionLeaves(onPage: index, includesContinuation: includesContinuation)
            leaves.append(next..<(next + slots.count))
            secondStarts.append(slots.dropFirst().first?.firstLine.map(sourceBoundary))
            next += slots.count
        }
        return .init(length: chapter.text.length, pageEnds: pages.map { sourceBoundary($0.layoutRange.upperBound) },
                     pageLeaves: leaves, secondLeafStarts: secondStarts, tables: tables, titles: titles)
    }

    /**
     * @brief 获取指定页面起始文本位置对应的持久化位置选择器。
     *
     * @param index 页面零基索引。
     * @return 章节选择器字符串；页码越界时返回 `nil`。
     */
    public func startSelector(onPage index: Int) -> String? {
        guard pages.indices.contains(index) else { return nil }
        let start = logicalRange(onPage: index)?.lowerBound ?? 0
        return chapter.selector(for: start..<start)
    }

    /**
     * @brief 提取指定页面当前可见的正文纯文本（不含无障碍附加说明）。
     *
     * @param index 页面零基索引。
     * @return 该页的可见文本字符串；页码无效时返回空字符串。
     */
    public func visibleText(onPage index: Int) -> String {
        guard let range = logicalRange(onPage: index) else { return "" }
        if let table = pages[index].table {
            let string = chapter.text.string as NSString
            let ranges = table.fragment.readingRanges
            var pieces: [String] = []
            var previous: Int?
            for range in ranges {
                let lower = text.sourceOffset(forLayout: range.lowerBound)
                let upper = text.sourceOffset(forLayout: range.upperBound)
                guard lower < upper else { continue }
                if let previous, previous != lower { pieces.append("\n") }
                pieces.append(string.substring(with: NSRange(lower..<upper)))
                previous = upper
            }
            return pieces.joined()
        }
        return (chapter.text.string as NSString).substring(with: NSRange(range))
    }

    /**
     * @brief 提取指定页面用于屏幕阅读器的完整朗读文本（融合注音读法、图片替代文本与表格单元格标题）。
     *
     * @param index 页面零基索引。
     * @return 适合辅读技术朗读的纯文本字符串；页码无效时返回空字符串。
     */
    public func accessibilityText(onPage index: Int) -> String {
        guard pages.indices.contains(index) else { return "" }
        let source = chapter.text.string as NSString
        if let fixed = pages[index].fixedDrawing {
            return fixed.page.accessibilityContent(sourceLength: source.length).map { content in
                switch content {
                case .text(let range):
                    return text.accessibleSourceText(in: range, source: source).trimmingCharacters(in: .whitespacesAndNewlines)
                case .image(let graphic): return graphic.label
                }
            }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
        let page = pages[index]
        if !page.inlineTables.isEmpty, let range = logicalRange(onPage: index) {
            var offset = range.lowerBound
            var pieces: [String] = []
            for table in page.inlineTables {
                let tableRange = table.fragment.source
                if offset < tableRange.lowerBound {
                    pieces.append(text.accessibleSourceText(in: offset..<tableRange.lowerBound, source: source))
                }
                pieces += table.fragment.cells.map(tableCellText).filter { !$0.isEmpty }
                offset = tableRange.upperBound
            }
            if offset < range.upperBound {
                pieces.append(text.accessibleSourceText(in: offset..<range.upperBound, source: source))
            }
            return pieces.filter { !$0.isEmpty }.joined(separator: "\n")
        }
        if !text.hasAccessibilityAdditions { return visibleText(onPage: index) }
        if let table = pages[index].table {
            return table.fragment.readingRanges.map { text.accessibleText(in: $0, source: source) }
                .filter { !$0.isEmpty }.joined(separator: "\n")
        }
        return text.accessibleText(in: pages[index].layoutRange, source: source)
    }

    /**
     * @brief 描述无障碍元素关联的可激活超链接及其触发方式。
     */
    public struct AccessibilityLink {
        /**
         * @brief 链接激活时采用的语义触发类型。
         */
        public enum Activation {
            /// @brief 文本链接，附带对应的文本命中位置信息。
            case text(Hit)
            /// @brief 图形或插图链接。
            case graphic
        }

        /// @brief 超链接指向的目标地址或文档锚点。
        public let destination: EBookChapter.Link
        /// @brief 链接的激活方式（文本命中或图形激活）。
        public let activation: Activation
        /// @brief 固定版式页面中链接的归一化参考点；流式页面通常为 `nil`。
        public let point: LayoutPagePoint?
    }

    /**
     * @brief 描述页面中面向屏幕阅读器与键盘导航暴露的单个无障碍语义块。
     */
    public struct AccessibilityBlock: Identifiable {
        /**
         * @brief 无障碍块的稳定唯一标识，区分文本段、图像、吸纳插图与表格单元格。
         */
        public enum ID: Hashable {
            /// @brief 文本段落或链接/公式片段，以章节逻辑起始偏移作为标识。
            case text(Int)
            /// @brief 正文或固定版式中的图像元素，以 DOM 节点路径作为标识。
            case image([Int])
            /// @brief 尾页吸纳的后续独立插图，以来源章节脊柱索引作为标识。
            case followingIllustration(Int)
            /// @brief 表格单元格或其内部的链接/公式片段。
            case cell(table: Range<Int>, path: [Int], start: Int? = nil)
        }

        /// @brief 无障碍块的稳定唯一标识。
        public let id: ID
        /// @brief 该块对应的章节逻辑文本 UTF-16 范围。
        public let source: Range<Int>
        /// @brief 供屏幕阅读器朗读的标签文本。
        public let label: String
        /// @brief 该块在页面坐标系下与可见视口求交后的外接矩形。
        public let frame: Rect2D
        /// @brief 若该块是 HTML 标题（`h1`–`h6`），记录标题级别 `1...6`；否则为 `nil`。
        public let headingLevel: Int?
        /// @brief 若该块为可点击链接，携带对应的无障碍链接激活信息。
        public var link: AccessibilityLink?
        /// @brief 若该块代表嵌入式数学公式，携带对应的 `EmbeddedFormula`。
        public var formula: EmbeddedFormula?

        /// @brief 指示该无障碍块是否表示图像元素。
        public var isImage: Bool {
            switch id {
            case .image, .followingIllustration: true
            case .cell, .text: false
            }
        }
    }

    /**
     * @brief 构建指定页面在给定可见视口内所有按阅读顺序排列的无障碍语义块。
     *
     * 支持固定版式图层、流式正文、行内表格、插图、超链接、标题级别及数学公式。
     * 独立表格页需由滚动容器单独调用 `accessibilityTableBlocks(_:origin:viewport:)`，本方法对其返回空数组。
     *
     * @param index 页面零基索引。
     * @param viewport 页面坐标系下的当前可见视口矩形。
     * @return 按文档阅读顺序排列的 `AccessibilityBlock` 数组。
     */
    public func accessibilityBlocks(onPage index: Int, in viewport: Rect2D) -> [AccessibilityBlock] {
        guard let visible = logicalRange(onPage: index) else { return [] }
        let page = pages[index]
        let fixed = page.fixedDrawing
        // Dedicated table pages expose their cells in the scroll content's coordinate space.
        guard page.table == nil else { return [] }
        var headings: [Int: Int] = [:]
        for element in chapter.elements where visible.contains(element.range.lowerBound) && !element.range.isEmpty {
            if element.name.utf8.count == 2, element.name.hasPrefix("h"),
               let level = element.name.last?.wholeNumberValue, (1...6).contains(level) {
                headings[element.range.lowerBound] = level
            }
        }
        let source = chapter.text.string as NSString
        let links = chapter.links(overlapping: visible)
        var blocks: [AccessibilityBlock] = []
        func appendParagraphs(in content: Range<Int>) -> Bool {
            for paragraph in chapter.text.paragraphs(endingAfter: content.lowerBound) {
                if paragraph.lowerBound >= content.upperBound { break }
                let paragraphRange = paragraph.clamped(to: content)
                let runs = accessibilityTextRuns(in: paragraphRange, links: links)
                for (range, destination, formula) in runs {
                    let label = (formula?.formula.description ?? text.accessibleSourceText(in: range, source: source))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if label.isEmpty { continue }
                    let rectangles = selectionRects(for: range, onPage: index)
                    let exposed = destination == nil ? [] : rectangles.map { $0.intersection(viewport) }.filter { !$0.isEmpty }
                    var frame = if destination != nil {
                        exposed.reduce(Rect2D.null) { $0.union($1) }
                    } else {
                        rectangles.reduce(Rect2D.null) { $0.union($1) }.intersection(viewport)
                    }
                    if rectangles.isEmpty {
                        if formula != nil {
                            continue
                        } else if let fixed {
                            // SVG page descriptions and elided text may have no selectable glyphs.
                            frame = fixed.rect.intersection(viewport)
                        } else if runs.count == 1 && destination == nil {
                            return false
                        }
                    }
                    if frame.isEmpty { continue }
                    let link = destination.flatMap { destination in
                        accessibilityLink(to: destination, in: range, frames: exposed, onPage: index)
                    }
                    blocks.append(.init(id: .text(range.lowerBound), source: range, label: label, frame: frame,
                                        headingLevel: headings[range.lowerBound], link: link, formula: formula))
                }
            }
            return true
        }
        if let fixed {
            for content in fixed.page.accessibilityContent(sourceLength: source.length) {
                switch content {
                case .text(let range):
                    guard appendParagraphs(in: range) else { return [] }
                case .image(let graphic):
                    let exposed = graphic.bounds.applying(fixed.transform).intersection(viewport)
                    if !exposed.isEmpty {
                        let origin = Point2D(x: exposed.midX, y: exposed.midY)
                        let link = graphic.link.map {
                            AccessibilityLink(destination: $0, activation: .graphic, point: imagePoint(at: origin, onPage: index))
                        }
                        blocks.append(.init(id: .image(graphic.path), source: graphic.source, label: graphic.label,
                                            frame: exposed, headingLevel: nil, link: link))
                    }
                }
            }
        } else {
            var items = accessibilityReflowImages(on: page, in: viewport).map { (source: $0.source, blocks: [$0]) }
            for table in page.inlineTables {
                let cells = accessibilityTableBlocks(table.fragment, origin: table.frame.origin, viewport: viewport.intersection(table.frame))
                items.append((table.fragment.source.clamped(to: visible), cells))
            }
            var offset = visible.lowerBound
            let ordered = items.enumerated().sorted {
                ($0.element.source.lowerBound, $0.offset) < ($1.element.source.lowerBound, $1.offset)
            }
            for (_, item) in ordered {
                let range = item.source.clamped(to: visible)
                if offset < range.lowerBound, !appendParagraphs(in: offset..<range.lowerBound) { return [] }
                blocks += item.blocks
                offset = max(offset, range.upperBound)
            }
            if offset < visible.upperBound, !appendParagraphs(in: offset..<visible.upperBound) { return [] }
        }
        return blocks
    }

    /**
     * @brief 按超链接与嵌入式公式边界将一段逻辑文本拆分为无障碍朗读子片段。
     *
     * @param source 待拆分的章节逻辑文本范围。
     * @param links 与该范围重叠的链接元素列表。
     * @return 拆分后的子范围、所属链接目标及嵌入式公式组成的元组数组。
     */
    private func accessibilityTextRuns(in source: Range<Int>, links: [EBookChapter.Element])
        -> [(range: Range<Int>, destination: EBookChapter.Link?, formula: EmbeddedFormula?)] {
        let enclosing = links.filter { $0.range.overlaps(source) }
        let start = text.layoutOffset(forSource: source.lowerBound, affinity: .before)
        let end = text.layoutOffset(forSource: source.upperBound, affinity: .before)
        let formulas = text.formulas(in: start..<max(start, end)).filter {
            source.lowerBound <= $0.formula.range.lowerBound && $0.formula.range.upperBound <= source.upperBound
        }
        guard !enclosing.isEmpty || !formulas.isEmpty else { return [(source, nil, nil)] }
        var boundaries = Set([source.lowerBound, source.upperBound])
        for link in enclosing {
            let range = link.range.clamped(to: source)
            boundaries.insert(range.lowerBound)
            boundaries.insert(range.upperBound)
        }
        for formula in formulas {
            let range = formula.formula.range
            boundaries.subtract(boundaries.filter { range.lowerBound < $0 && $0 < range.upperBound })
            boundaries.insert(range.lowerBound)
            boundaries.insert(range.upperBound)
        }
        let formulasByStart = Dictionary(uniqueKeysWithValues: formulas.map { ($0.id, $0) })
        let ordered = boundaries.sorted()
        return zip(ordered, ordered.dropFirst()).map { lower, upper in
            (lower..<upper, enclosing.last { $0.range.contains(lower) }?.link, formulasByStart[lower])
        }
    }

    /**
     * @brief 为文本范围对应的超链接构建无障碍链接激活描述。
     *
     * 优先通过对可见矩形中心点做命中测试获取精确 `Hit`，若字形禁用指针事件则回退构造起始偏移处的 `Hit`。
     *
     * @param destination 超链接目标。
     * @param range 链接覆盖的章节逻辑文本范围。
     * @param frames 链接在当前视口内的可见矩形列表。
     * @param index 页面零基索引。
     * @return 构建成功的 `AccessibilityLink`，无法解析源码位置时返回 `nil`。
     */
    private func accessibilityLink(to destination: EBookChapter.Link, in range: Range<Int>, frames: [Rect2D],
                                   onPage index: Int) -> AccessibilityLink? {
        for frame in frames {
            let point = Point2D(x: frame.midX, y: frame.midY)
            if let hit = hit(at: point, onPage: index),
               range.contains(hit.logicalOffset - (hit.affinity == .before ? 1 : 0)),
               chapter.link(at: hit.logicalOffset, affinity: hit.affinity) == destination {
                return .init(destination: destination, activation: .text(hit), point: imagePoint(at: point, onPage: index))
            }
        }
        // A focusable link can contain glyphs whose pointer events are disabled.
        guard let frame = frames.first, let source = chapter.text.sourcePoint(at: range.lowerBound, affinity: .after) else { return nil }
        let hit = Hit(logicalOffset: range.lowerBound, source: source, affinity: .after)
        let point = imagePoint(at: Point2D(x: frame.midX, y: frame.midY), onPage: index)
        return .init(destination: destination, activation: .text(hit), point: point)
    }

    /**
     * @brief 收集流式页面中所有带无障碍标签的图像（浮动图、跨栏图、行内图、图片替代文本、纯图页及吸纳插图）。
     *
     * @param page 目标页面模型。
     * @param viewport 页面坐标系下的可见视口矩形。
     * @return 按排版偏移有序排列的图像无障碍块数组。
     */
    private func accessibilityReflowImages(on page: Page, in viewport: Rect2D) -> [AccessibilityBlock] {
        var images: [(offset: Int, block: AccessibilityBlock)] = []
        func add(_ speech: ImageSpeech?, at offset: Int, frame: Rect2D, label: String? = nil,
                 id: AccessibilityBlock.ID? = nil, destination: EBookChapter.Link? = nil) {
            guard let speech else { return }
            let exposed = frame.intersection(viewport)
            let value = (label ?? speech.label).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !exposed.isEmpty, !value.isEmpty else { return }
            let source = text.sourceOffset(forLayout: offset)
            let link = destination.map { AccessibilityLink(destination: $0, activation: .graphic, point: nil) }
            images.append((offset, .init(id: id ?? .image(speech.path), source: source..<source, label: value,
                                         frame: exposed, headingLevel: nil, link: link)))
        }
        for image in page.floatingImages {
            add(image.speech, at: image.layoutOffset, frame: image.rect, destination: image.link)
        }
        for image in page.spanningImages {
            add(image.speech, at: image.layoutOffset, frame: image.rect, destination: image.link)
        }

        let tableRanges = page.inlineTables.map { text.inclusiveLayoutRange($0.fragment.source) }
        var alternatives: [Int: Rect2D] = [:]
        for column in page.columns {
            let crop = column.clipInPage ?? Rect2D(origin: .zero, size: page.size)
            for line in column.lines {
                for attachment in text.attachments(in: line.layoutRange)
                    where !tableRanges.contains(where: { $0.contains(attachment.layoutOffset) }) {
                    let frame = inlineImageRect(attachment, on: line).intersection(column.bounds)
                        .applying(column.transform).intersection(crop)
                    add(attachment.speech, at: attachment.layoutOffset, frame: frame, destination: attachment.link)
                }
                for alternate in text.alternatives(in: line.layoutRange) where alternate.speech != nil {
                    let range = alternate.layoutRange.clamped(to: line.layoutRange)
                    guard !tableRanges.contains(where: { $0.contains(range.lowerBound) }),
                          let start = line.inlineOffset(at: range.lowerBound),
                          let end = line.inlineOffset(at: range.upperBound, affinity: .before) else { continue }
                    let rect = inlineRect(on: line, start: min(start, end), length: abs(end - start), band: nil)
                        .intersection(column.bounds).applying(column.transform).intersection(crop)
                    let key = alternate.layoutRange.lowerBound
                    alternatives[key, default: .null] = alternatives[key, default: .null].union(rect)
                }
            }
        }
        for alternate in text.alternatives(in: page.layoutRange) {
            guard let frame = alternatives[alternate.layoutRange.lowerBound], let label = alternate.spoken(in: page.layoutRange) else { continue }
            add(alternate.speech, at: max(page.layoutRange.lowerBound, alternate.layoutRange.lowerBound),
                frame: frame, label: label, destination: alternate.link)
        }
        if let image = page.image, let element = chapter.elements.first(where: { $0.image == image.reference }) {
            add(ImageSpeech.authored(for: element, in: chapter), at: page.layoutRange.lowerBound, frame: image.rect)
        }
        if let following = page.followingIllustration {
            add(following.speech, at: page.layoutRange.upperBound, frame: following.placement.rect,
                id: .followingIllustration(following.section))
        }
        return images.enumerated().sorted { ($0.element.offset, $0.offset) < ($1.element.offset, $1.offset) }.map(\.element.block)
    }

    /**
     * @brief 为指定表格分片中的非重复表头单元格生成无障碍语义块。
     *
     * 自动将行列标题前缀拼接至单元格朗读文本，并在单元格内包含链接或公式时进一步拆分可交互子块。
     *
     * @param fragment 目标表格分片。
     * @param origin 表格分片在目标坐标系中的原点偏移（独立表格滚动视图传 `.zero`，行内表格传 `table.frame.origin`）。
     * @param viewport 可选的可见裁切视口矩形。
     * @return 表格单元格的无障碍块数组。
     */
    public func accessibilityTableBlocks(_ fragment: EBookTableLayout.Fragment, origin: Point2D = .zero,
                                  viewport: Rect2D? = nil) -> [AccessibilityBlock] {
        let links = chapter.links(overlapping: fragment.source)
        let string = chapter.text.string as NSString
        return fragment.cells.flatMap { cell -> [AccessibilityBlock] in
            guard !cell.repeatHeading, let first = cell.lines.first, let last = cell.lines.last else { return [] }
            let frame = cell.rect.offsetBy(dx: origin.x, dy: origin.y)
            let exposed = viewport.map { frame.intersection($0) } ?? frame
            guard !exposed.isEmpty else { return [] }
            let content = first.layoutRange.lowerBound..<last.layoutRange.upperBound
            let source = text.sourceOffset(forLayout: content.lowerBound)..<text.sourceOffset(forLayout: content.upperBound)
            let runs = accessibilityTextRuns(in: source, links: links)
            if !runs.contains(where: { $0.destination != nil || $0.formula != nil }) {
                let label = tableCellText(cell)
                guard !label.isEmpty else { return [] }
                return [.init(id: .cell(table: fragment.source, path: cell.source.path), source: source, label: label,
                              frame: exposed, headingLevel: nil)]
            }
            let column = Column(bounds: cell.rect, lines: cell.lines)
            var blocks: [AccessibilityBlock] = []
            for (range, destination, formula) in runs {
                let lower = range.lowerBound == source.lowerBound ? content.lowerBound
                    : text.layoutOffset(forSource: range.lowerBound, affinity: .before)
                let upper = range.upperBound == source.upperBound ? content.upperBound
                    : text.layoutOffset(forSource: range.upperBound, affinity: .before)
                guard lower < upper else { continue }
                let layoutRange = lower..<upper
                let visibleLines = cell.lines.filter { $0.layoutRange.overlaps(layoutRange) }
                let speech = formula?.formula.description ?? visibleLines.map { line in
                    text.accessibleText(in: line.layoutRange.clamped(to: layoutRange), source: string)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }.filter { !$0.isEmpty }.joined(separator: " ")
                guard !speech.isEmpty else { continue }
                let glyphs = selectionRects(for: range, in: [column])
                let frames = glyphs.isEmpty && destination == nil && formula == nil ? visibleLines.map(\.bounds) : glyphs
                let rectangles = frames
                    .map { $0.offsetBy(dx: origin.x, dy: origin.y).intersection(exposed) }
                    .filter { !$0.isEmpty }
                let link: AccessibilityLink?
                if let destination, !rectangles.isEmpty, let start = chapter.text.sourcePoint(at: range.lowerBound, affinity: .after) {
                    let hit = Hit(logicalOffset: range.lowerBound, source: start, affinity: .after)
                    link = .init(destination: destination, activation: .text(hit), point: nil)
                } else {
                    link = nil
                }
                let bounds = rectangles.reduce(Rect2D.null) { $0.union($1) }
                guard !bounds.isEmpty else { continue }
                let label = blocks.isEmpty ? (cell.headings + [speech]).filter { !$0.isEmpty }.joined(separator: ", ") : speech
                blocks.append(.init(id: .cell(table: fragment.source, path: cell.source.path, start: range.lowerBound),
                                    source: range, label: label, frame: bounds, headingLevel: nil, link: link, formula: formula))
            }
            return blocks
        }
    }

    /**
     * @brief 返回指定页面覆盖的章节逻辑文本 UTF-16 范围。
     *
     * @param index 页面零基索引。
     * @return 逻辑文本范围；页码越界时返回 `nil`。
     */
    public func logicalRange(onPage index: Int) -> Range<Int>? {
        guard pages.indices.contains(index) else { return nil }
        let page = pages[index]
        if let table = page.table, let first = table.fragment.readingRanges.first, let last = table.fragment.readingRanges.last {
            return text.sourceOffset(forLayout: first.lowerBound)..<text.sourceOffset(forLayout: last.upperBound)
        }
        let layoutRange = page.layoutRange
        let start = text.sourceOffset(forLayout: layoutRange.lowerBound)
        let end = text.sourceOffset(forLayout: layoutRange.upperBound)
        return start..<end
    }

    /**
     * @brief 计算指定页面在连续滚动模式下应占用的有效内容矩形。
     *
     * 对固定版式去除居中留白以紧凑拼接纸张；对流式章节末页和竖排独立表格分片按实际内容裁剪末尾空白。
     *
     * @param index 页面零基索引。
     * @param mode 当前连续滚动所遵循的书写方向模式。
     * @return 页面局部坐标系下的裁剪后内容帧矩形。
     */
    public func continuousFrame(onPage index: Int, mode: EBookWritingMode) -> Rect2D {
        let page = pages[index]
        let sheet = Rect2D(origin: .zero, size: page.size)
        if chapter.isFixedPage, let paper = fixedPageBounds(onPage: index) {
            // The scroll stack needs the authored paper's extent, without the paged viewport's centering inset.
            // Keep the cross-axis canvas so the paper stays centered and page-local coordinates stay usable.
            if mode == .horizontal {
                return Rect2D(x: sheet.minX, y: paper.minY, width: sheet.width, height: paper.height)
            }
            return Rect2D(x: paper.minX, y: sheet.minY, width: paper.width, height: sheet.height)
        }
        // Stack the visible table frame plus margins, excluding unused sheet space
        // and any offscreen part of an independently scrolling table.
        let trimTable = mode == writingMode && configuration.appearance.flow == .scrolled
            && (page.table != nil || (mode == .horizontal && !page.inlineTables.isEmpty))
        guard index == pages.count - 1 || trimTable, page.fixedDrawing == nil, page.image == nil else { return sheet }
        var content = page.table?.frame ?? .null
        for column in page.columns {
            // A short horizontal line still occupies its entire fitted block in the vertical stack.
            if mode != .horizontal, writingMode == mode, !text.horizontalBlocks.isEmpty,
               column.lines.first?.mode == .horizontal {
                content = content.union(column.bounds.applying(column.transform).intersection(column.clipInPage ?? sheet))
            }
            for line in column.lines {
                let frame = line.bounds.applying(column.transform)
                content = content.union(frame.intersection(column.clipInPage ?? sheet))
            }
        }
        for table in page.inlineTables { content = content.union(table.frame) }
        for image in page.floatingImages { content = content.union(image.rect) }
        for image in page.spanningImages { content = content.union(image.rect) }
        let margin = configuration.margin
        switch mode {
        case .horizontal:
            let end = content.isNull ? margin : content.maxY + margin
            return Rect2D(x: 0, y: 0, width: sheet.width, height: max(1, min(sheet.height, end)))
        case .verticalLeftToRight:
            let end = content.isNull ? margin : content.maxX + margin
            return Rect2D(x: 0, y: 0, width: max(1, min(sheet.width, end)), height: sheet.height)
        case .verticalRightToLeft:
            let start = content.isNull ? sheet.width - margin : content.minX - margin
            let x = max(0, min(sheet.width - 1, start))
            return Rect2D(x: x, y: 0, width: sheet.width - x, height: sheet.height)
        }
    }

    /**
     * @brief 计算固定版式归一化坐标点在连续滚动页面内的主轴前缘偏移。
     *
     * @param point 归一化固定版式页面点。
     * @param index 页面零基索引。
     * @param mode 连续滚动书写模式。
     * @return 距连续滚动页起始边的距离；非固定版式页返回 `nil`。
     */
    public func continuousLeadingOffset(forFixedPoint point: LayoutPagePoint, onPage index: Int, mode: EBookWritingMode) -> Double? {
        guard let paper = fixedPageBounds(onPage: index) else { return nil }
        let frame = continuousFrame(onPage: index, mode: mode)
        switch mode {
        case .horizontal: return paper.minY + paper.height * point.y - frame.minY
        case .verticalLeftToRight: return paper.minX + paper.width * point.x - frame.minX
        case .verticalRightToLeft: return frame.maxX - paper.minX - paper.width * point.x
        }
    }

    /**
     * @brief 计算逻辑文本偏移在连续滚动页面内沿阅读主轴的前缘偏移。
     *
     * @param offset 章节逻辑文本 UTF-16 偏移。
     * @param index 页面零基索引。
     * @param mode 连续滚动书写模式。
     * @return 距连续滚动页起始边的距离；位于页首或无有效锚点矩形时返回 `nil`。
     */
    public func continuousLeadingOffset(forLogicalOffset offset: Int, onPage index: Int, mode: EBookWritingMode) -> Double? {
        guard let range = logicalRange(onPage: index), offset > range.lowerBound || pages[index].table != nil,
              let target = readingAnchorRects(at: offset, onPage: index).first else { return nil }
        return continuousLeadingOffset(of: target, onPage: index, mode: mode)
    }

    /**
     * @brief 计算注音搜索命中项在连续滚动页面内沿阅读主轴的前缘偏移。
     *
     * @param match 注音搜索命中描述。
     * @param index 页面零基索引。
     * @param mode 连续滚动书写模式。
     * @return 距连续滚动页起始边的距离；该页无对应注音命中矩形时返回 `nil`。
     */
    public func continuousLeadingOffset(forRubyMatch match: EBookChapter.RubySearchMatch, onPage index: Int,
                                 mode: EBookWritingMode) -> Double? {
        guard let target = searchTargetRects(.ruby(match), onPage: index).first else { return nil }
        return continuousLeadingOffset(of: target, onPage: index, mode: mode)
    }

    /**
     * @brief 将目标矩形的阅读方向前缘转换为相对于连续滚动帧起点的距离。
     *
     * @param target 页面坐标系下的目标矩形。
     * @param index 页面零基索引。
     * @param mode 连续滚动书写模式。
     * @return 沿主滚动轴的前缘距离。
     */
    private func continuousLeadingOffset(of target: Rect2D, onPage index: Int, mode: EBookWritingMode) -> Double {
        let frame = continuousFrame(onPage: index, mode: mode)
        // The inner scroller will center the target. Restore the outer stack using
        // its position after that pan, even when both scrollers share an axis.
        let target = pages[index].table.map { table -> Rect2D in
            guard table.needsScroll else { return target }
            let delta = table.displacement(table.centeredOffset(for: target))
            return target.offsetBy(dx: -delta.x, dy: -delta.y)
        } ?? target
        switch mode {
        case .horizontal: return target.minY - frame.minY
        case .verticalLeftToRight: return target.minX - frame.minX
        case .verticalRightToLeft: return frame.maxX - target.maxX
        }
    }

    /**
     * @brief 检测指定阅读锚点在给定可见视口区域内是否可见。
     *
     * @param offset 章节逻辑文本 UTF-16 偏移。
     * @param index 页面零基索引。
     * @param visible 页面坐标系下的当前可见区域。
     * @param tableOffset 若目标页为可滚动独立表格页，传入其当前表格滚动偏移。
     * @return 若可见返回 `true`，被裁切/遮挡返回 `false`；若该偏移在页面上无对应锚点几何则返回 `nil`。
     */
    public func readingAnchorVisibility(at offset: Int, onPage index: Int, in visible: Rect2D,
                                 tableOffset: Double? = nil) -> Bool? {
        exposed(readingAnchorRects(at: offset, onPage: index), onPage: index, in: visible, tableOffset: tableOffset)
    }

    /**
     * @brief 判断指定逻辑偏移在给定页面上是否存在可定位的视觉锚点矩形。
     *
     * @param offset 章节逻辑文本 UTF-16 偏移。
     * @param index 页面零基索引。
     * @return 存在至少一个可见锚点几何时返回 `true`。
     */
    public func hasReadingAnchor(at offset: Int, onPage index: Int) -> Bool {
        !readingAnchorRects(at: offset, onPage: index).isEmpty
    }

    /**
     * @brief 检测指定搜索命中目标（正文或注音）在给定可见区域内是否可见。
     *
     * @param target 搜索命中目标。
     * @param index 页面零基索引。
     * @param visible 页面坐标系下的当前可见区域。
     * @param tableOffset 可选的独立表格当前滚动偏移。
     * @return 可见返回 `true`，不可见返回 `false`；页面上无匹配几何时返回 `nil`。
     */
    public func searchTargetVisibility(_ target: EBookChapter.SearchTarget, onPage index: Int, in visible: Rect2D,
                                tableOffset: Double? = nil) -> Bool? {
        exposed(searchTargetRects(target, onPage: index), onPage: index, in: visible, tableOffset: tableOffset)
    }

    /**
     * @brief 判断指定搜索命中目标是否在给定页面上具有可展示的几何区域。
     *
     * @param target 搜索命中目标。
     * @param index 页面零基索引。
     * @return 存在有效几何区域时返回 `true`。
     */
    public func hasSearchTarget(_ target: EBookChapter.SearchTarget, onPage index: Int) -> Bool {
        !searchTargetRects(target, onPage: index).isEmpty
    }

    /**
     * @brief 计算搜索命中目标在页面坐标系下的所有包围矩形。
     *
     * @param target 正文范围或注音搜索目标。
     * @param index 页面零基索引。
     * @return 页面坐标系下的命中矩形数组（表格页已偏移至 `table.frame` 原点）。
     */
    private func searchTargetRects(_ target: EBookChapter.SearchTarget, onPage index: Int) -> [Rect2D] {
        guard pages.indices.contains(index) else { return [] }
        let table = pages[index].table
        let rectangles: [Rect2D]
        switch target {
        case .body(let range):
            rectangles = table == nil ? selectionRects(for: range, onPage: index) : tableSelectionRects(for: range, onPage: index)
            if rectangles.isEmpty, let drawing = pages[index].fixedDrawing {
                return fixedEllipsisRects(for: range, drawing: drawing)
            }
            if rectangles.isEmpty, table == nil, pages[index].fixedDrawing == nil,
               text.alternative(at: text.layoutOffset(forSource: range.lowerBound, affinity: .after)) != nil {
                return readingAnchorRects(at: range.lowerBound, onPage: index)
            }
        case .ruby(let match):
            rectangles = rubySearchRects(for: match, onPage: index)
        }
        guard let table else { return rectangles }
        return rectangles.map { $0.offsetBy(dx: table.frame.minX, dy: table.frame.minY) }
    }

    /**
     * @brief 判断一组目标矩形中是否存在至少一个与当前可见区域（含表格滚动视口）相交。
     *
     * @param rectangles 待检测的目标矩形列表。
     * @param index 页面零基索引。
     * @param visible 页面坐标系下的可见区域。
     * @param tableOffset 可选的独立表格滚动偏移。
     * @return 有相交返回 `true`，无相交返回 `false`；目标矩形列表为空返回 `nil`。
     */
    private func exposed(_ rectangles: [Rect2D], onPage index: Int, in visible: Rect2D, tableOffset: Double?) -> Bool? {
        guard !rectangles.isEmpty else { return nil }
        guard !visible.isEmpty else { return false }
        guard pages.indices.contains(index), let table = pages[index].table else {
            return rectangles.contains { !$0.intersection(visible).isEmpty }
        }
        if table.needsScroll && tableOffset == nil { return false }
        let exposure = table.viewport(at: tableOffset ?? 0).contentRect(visible)
            .offsetBy(dx: table.frame.minX, dy: table.frame.minY)
        return rectangles.contains { !$0.intersection(exposure).isEmpty }
    }

    /**
     * @brief 解析指定逻辑偏移在页面上对应的视觉锚点矩形列表（支持插图、字符簇、图片替代文本及固定版式省略号）。
     *
     * @param offset 章节逻辑文本 UTF-16 偏移。
     * @param index 页面零基索引。
     * @return 页面坐标系下的锚点矩形数组。
     */
    private func readingAnchorRects(at offset: Int, onPage index: Int) -> [Rect2D] {
        guard let range = logicalRange(onPage: index), (range.lowerBound...range.upperBound).contains(offset) else { return [] }
        let page = pages[index]
        let layoutOffset = text.layoutOffset(forSource: offset, affinity: .before)
        let graphics = page.floatingImages.filter { $0.layoutOffset == layoutOffset }.map(\.rect)
            + page.spanningImages.filter { $0.layoutOffset == layoutOffset }.map(\.rect)
        if !graphics.isEmpty { return graphics }

        let source = chapter.text.string as NSString
        // Paragraph separators and the book's terminal position map to the adjacent rendered character.
        let following = source.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted,
                                                range: NSRange(offset..<range.upperBound))
        let character = following.location == NSNotFound
            ? source.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted,
                                      options: .backwards, range: NSRange(range.lowerBound..<offset))
            : following
        if let table = page.table, character.location != NSNotFound {
            let cluster = source.rangeOfComposedCharacterSequence(at: character.location)
            return tableSelectionRects(for: cluster.location..<NSMaxRange(cluster), onPage: index).map {
                $0.offsetBy(dx: table.frame.minX, dy: table.frame.minY)
            }
        }

        let characterRange: Range<Int>? = if character.location == NSNotFound {
            nil
        } else {
            Range(source.rangeOfComposedCharacterSequence(at: character.location))
        }
        let rectangles = page.columns.flatMap { column -> [Rect2D] in
            var rectangles = column.lines.filter { $0.layoutRange.contains(layoutOffset) }.flatMap { line in
                text.attachments(in: line.layoutRange).filter { $0.layoutOffset == layoutOffset }.map {
                    inlineImageRect($0, on: line)
                }
            }
            if rectangles.isEmpty, let characterRange {
                rectangles = selectionRects(for: characterRange, in: [column])
                if rectangles.isEmpty {
                    let offset = text.layoutOffset(forSource: characterRange.lowerBound, affinity: .after)
                    if let alt = text.alternative(at: offset) {
                        rectangles = column.lines.filter { $0.layoutRange.overlaps(alt.layoutRange) }.map(\.bounds)
                    }
                }
            }
            let clip = column.clipInPage ?? Rect2D(origin: .zero, size: page.size)
            return rectangles.map {
                Self.clippedFixedBounds($0, transform: column.transform, clip: clip, pathClip: column.clipPathInPage, warp: column.warp)
            }.filter { !$0.isEmpty }
        }
        if rectangles.isEmpty, let characterRange, let drawing = page.fixedDrawing {
            return fixedEllipsisRects(for: characterRange, drawing: drawing)
        }
        return rectangles
    }

    /**
     * @brief 获取固定版式页面中被 `text-overflow: ellipsis` 截断的源码范围所对应的省略号绘制区域。
     *
     * @param sourceRange 章节逻辑文本范围。
     * @param drawing 固定版式绘制上下文。
     * @return 变换并裁切到纸张区域内的省略号矩形数组。
     */
    private func fixedEllipsisRects(for sourceRange: Range<Int>, drawing: FixedDrawing) -> [Rect2D] {
        drawing.page.ellipsisBounds(for: text.inclusiveLayoutRange(sourceRange)).map {
            $0.applying(drawing.transform).intersection(drawing.rect)
        }.filter { !$0.isEmpty }
    }

    /**
     * @brief 快速查找指定页面在可见矩形内首个暴露出来的正文逻辑文本起始偏移。
     *
     * 当行沿书写方向被裁切、存在路径裁切或弯曲文本时，会自动退回精确字符级的 `firstVisibleTextOffset(onPage:in:tableOffset:)`。
     *
     * @param index 页面零基索引。
     * @param rect 页面坐标系下的可见视口矩形。
     * @return 首个可见逻辑文本偏移；无可见文本行时返回 `nil`。
     */
    public func firstVisibleOffset(onPage index: Int, in rect: Rect2D) -> Int? {
        guard pages.indices.contains(index), !rect.isEmpty else { return nil }
        let page = pages[index]
        let fixed = page.fixedDrawing?.transform ?? .identity
        for column in page.columns {
            let transform = column.transform.concatenating(fixed)
            let clip = column.clipInPage?.applying(fixed) ?? column.bounds.applying(transform)
            let visible = rect.intersection(clip)
            guard !visible.isEmpty else { continue }
            if let cell = column.warpedCell {
                guard cell.boundingBoxOfPath.applying(fixed).intersects(visible) else { continue }
                return firstVisibleTextOffset(onPage: index, in: rect, tableOffset: nil)
            }
            let localVisible = visible.applying(transform.inverted())
            for line in column.lines {
                let exposure = line.bounds.intersection(localVisible)
                guard !exposure.isEmpty else { continue }
                // A horizontal inset can be clipped along the line when the book scrolls sideways.
                let clipped = line.mode == .horizontal ? exposure.width + 0.01 < line.bounds.width
                    : exposure.height + 0.01 < line.bounds.height
                if clipped || column.clipPathInPage != nil {
                    return firstVisibleTextOffset(onPage: index, in: rect, tableOffset: nil)
                }
                return text.sourceOffset(forLayout: line.layoutRange.lowerBound)
            }
        }
        return nil
    }

    /**
     * @brief 按组合字符簇粒度精确查找指定页面（含独立表格与固定版式）在可见区域内首个非空白可见字符的逻辑偏移。
     *
     * @param index 页面零基索引。
     * @param rect 页面坐标系下的可见视口矩形。
     * @param tableOffset 独立表格页的当前滚动偏移；非表格页传 `nil`。
     * @return 最小的可见非空白字符逻辑偏移；无可见字符时返回 `nil`。
     */
    public func firstVisibleTextOffset(onPage index: Int, in rect: Rect2D, tableOffset: Double?) -> Int? {
        guard pages.indices.contains(index), !rect.isEmpty else { return nil }
        let page = pages[index]
        let columns: [Column]
        let visible: Rect2D
        if let table = page.table {
            if table.needsScroll && tableOffset == nil { return nil }
            visible = table.viewport(at: tableOffset ?? 0).contentRect(rect)
            columns = table.fragment.cells.filter { !$0.repeatHeading }.map { Column(bounds: $0.rect, lines: $0.lines) }
        } else {
            visible = rect.intersection(page.fixedDrawing?.rect ?? Rect2D(origin: .zero, size: page.size))
            columns = page.columns
        }
        guard !visible.isEmpty else { return nil }
        let fixedTransform = page.fixedDrawing?.transform ?? .identity
        let source = chapter.text.string as NSString
        var first: Int?
        for column in columns {
            let transform = column.transform.concatenating(fixedTransform)
            let clip = column.clipInPage?.applying(fixedTransform) ?? column.bounds.applying(transform)
            let exposure = visible.intersection(clip)
            guard !exposure.isEmpty else { continue }
            let clipPath = column.clipPathInPage.map { EBookSVGClips.map($0, through: fixedTransform) }
            for line in column.lines where (column.warpedCell?.boundingBoxOfPath ?? line.bounds).applying(transform).intersects(exposure) {
                let start = text.sourceOffset(forLayout: line.layoutRange.lowerBound)
                let end = min(first ?? source.length, text.sourceOffset(forLayout: line.layoutRange.upperBound))
                let singleLine = Column(bounds: column.bounds, lines: [line])
                var offset = start
                while offset < end {
                    let cluster = source.rangeOfComposedCharacterSequence(at: offset)
                    offset = NSMaxRange(cluster)
                    guard !source.substring(with: cluster).allSatisfy(\.isWhitespace) else { continue }
                    let rectangles = selectionRects(for: cluster.location..<NSMaxRange(cluster), in: [singleLine])
                    if rectangles.contains(where: {
                        !Self.clippedFixedBounds($0, transform: transform, clip: exposure, pathClip: clipPath, warp: column.warp).isEmpty
                    }) {
                        first = cluster.location
                        break
                    }
                }
            }
        }
        return first
    }

    /**
     * @brief 计算连续滚动模式下用于保存与恢复阅读进度的页面可见锚点逻辑偏移。
     *
     * 优先返回首个可见文本偏移；若可见区域内仅有插图或固定版式媒体，则回退为该页起始逻辑偏移。
     *
     * @param index 页面零基索引。
     * @param rect 页面坐标系下的可见视口矩形。
     * @param tableOffset 可选的独立表格滚动偏移。
     * @return 可用于进度同步的逻辑文本偏移；该页与可见区域无内容交集时返回 `nil`。
     */
    public func continuousAnchorOffset(onPage index: Int, in rect: Rect2D, tableOffset: Double? = nil) -> Int? {
        guard pages.indices.contains(index), !rect.isEmpty else { return nil }
        let page = pages[index]
        if let table = page.table {
            if let offset = firstVisibleTextOffset(onPage: index, in: rect, tableOffset: tableOffset) { return offset }
            // Without a measured offset or visible glyphs, a scrolling table cannot
            // supply an anchor. Let the next visible page provide it instead.
            if table.needsScroll, configuration.appearance.flow == .scrolled { return nil }
            // A sliver of trailing cell padding must not win over text on the next
            // fragment. A leading edge or repeated header still represents this page.
            if configuration.appearance.flow == .scrolled {
                let visible = rect.intersection(table.frame)
                guard !visible.isEmpty else { return nil }
                let atStart = switch writingMode {
                case .horizontal: visible.minY <= table.frame.minY
                case .verticalRightToLeft: visible.maxX >= table.frame.maxX
                case .verticalLeftToRight: visible.minX <= table.frame.minX
                }
                let local = visible.offsetBy(dx: -table.frame.minX, dy: -table.frame.minY)
                if !atStart && !table.fragment.cells.contains(where: { $0.repeatHeading && $0.rect.intersects(local) }) {
                    return nil
                }
            }
        } else if let offset = firstVisibleOffset(onPage: index, in: rect) { return offset }
        let hasVisibleMedia = [page.table?.frame, page.image?.rect, page.fixedDrawing?.rect]
            .compactMap { $0 }.contains(where: rect.intersects)
            || page.floatingImages.contains { rect.intersects($0.rect) }
            || page.spanningImages.contains { rect.intersects($0.rect) }
        return hasVisibleMedia ? logicalRange(onPage: index)?.lowerBound ?? 0 : nil
    }

    /**
     * @brief 对页面坐标系下的点击或指针位置执行文本、公式与注音命中测试。
     *
     * 自动避开浮动/跨栏插图区域，处理固定版式图层叠放顺序、SVG 指针容器与路径弯曲文本的逆变换。
     *
     * @param point 页面坐标系下的测试点。
     * @param index 页面零基索引。
     * @return 命中结果 `Hit`；未命中任何可选文本、公式或注音时返回 `nil`。
     */
    public func hit(at point: Point2D, onPage index: Int) -> Hit? {
        guard chapter.text.length > 0, pages.indices.contains(index) else { return nil }
        let page = pages[index]
        guard !page.floatingImages.contains(where: { $0.rect.contains(point) && $0.exclusion.contains(point) }),
              !page.spanningImages.contains(where: { $0.rect.contains(point) }) else { return nil }
        if let table = page.table {
            guard table.frame.contains(point) else { return nil }
            return tableHit(at: Point2D(x: point.x - table.frame.minX, y: point.y - table.frame.minY), onPage: index)
        }
        if let fixed = page.fixedDrawing, !fixed.rect.contains(point) { return nil }
        let point = page.fixedDrawing.map { point.applying($0.transform.inverted()) } ?? point
        let target = page.fixedDrawing?.page.pointerTarget(at: point)
        let columns = page.fixedDrawing == nil ? page.columns : Array(page.columns.reversed())
        for column in columns {
            if column.isSVGText, column.fixedLayerAddress != target?.address { continue }
            if let container = column.svgContainerAddress, target?.address.starts(with: container) != true { continue }
            if let target, target.layer.usesPaintOrderForHitTesting, let address = column.fixedLayerAddress,
               address.lexicographicallyPrecedes(target.address) { continue }
            guard column.admits(point) else { continue }
            let point = column.warp?.sourcePoint(at: point) ?? point.applying(column.transform.inverted())
            guard column.bounds.contains(point) else { continue }
            for line in column.lines where line.bounds.contains(point) {
                if let formula = formulaPlacements(on: line).first(where: { $0.rect.contains(point) }) {
                    let along = line.mode == .horizontal ? point.x >= formula.rect.midX : point.y >= formula.rect.midY
                    let affinity: TextAffinity = along ? .before : .after
                    let offset = along ? formula.item.formula.range.upperBound : formula.item.formula.range.lowerBound
                    if let source = chapter.text.sourcePoint(at: offset, affinity: affinity) {
                        return Hit(logicalOffset: offset, source: source, affinity: affinity)
                    }
                }
            }
            for line in column.lines where line.bounds.contains(point) {
                if let hit = rubyHit(at: point, on: line) { return hit }
            }
            for line in column.lines where line.bounds.insetBy(dx: -1, dy: -1).contains(point) {
                if let hit = textHit(at: point, on: line) { return hit }
            }
        }
        return nil
    }

    /**
     * @brief 根据沿行书写方向的局部坐标计算该行内命中的章节排版偏移与边界亲和方向。
     *
     * 会剔除投影行内不可见对象占位符（如内联盒子）所占据的空白区域。
     *
     * @param coordinate 相对于行基线的沿行方向坐标。
     * @param line 目标排版行。
     * @return 排版字符串偏移及可选强制亲和方向；未命中有效正文字符时返回 `nil`。
     */
    private func layoutHit(at coordinate: Double, on line: Line) -> (offset: Int, affinity: TextAffinity?)? {
        if let cell = line.hbCell, let stop = cell.stops.min(by: {
            abs($0.offset - coordinate) < abs($1.offset - coordinate)
        }) {
            let affinity: TextAffinity = stop.index == cell.stops.last?.index ? .before : .after
            if let projection = line.projection {
                return projection.originalIndex(at: stop.index, affinity: affinity).map { ($0, affinity) }
            }
            return (stop.index, affinity)
        }
        if let hb = line.hb {
            let point = line.mode == .horizontal ? Point2D(x: coordinate, y: 0) : Point2D(x: 0, y: coordinate)
            guard let hit = try? hb.hitTest(point, nearest: true) else { return nil }
            let index = hit.caret.point.bounds.lowerBound
            let affinity: TextAffinity = hit.caret.affinity == .upstream ? .before : .after
            if let projection = line.projection {
                for fragment in hb.fragments where fragment.style.attachment != nil {
                    let box = fragment.bounds
                    let start = line.mode == .horizontal ? box.origin.x : box.origin.y
                    if coordinate > start, coordinate < start + (line.mode == .horizontal ? box.size.width : box.size.height) {
                        return nil
                    }
                }
                return projection.originalIndex(at: index, affinity: affinity).map { ($0, affinity) }
            }
            return (index, affinity)
        }
        return nil
    }

    /**
     * @brief 对指定排版行中的纵中横组合文本或常规正文执行坐标命中测试。
     *
     * @param point 栏局部坐标系下的测试点。
     * @param line 目标排版行。
     * @return 对应的 `Hit` 结果；命中图片替代文本或隐藏图注时返回 `nil`。
     */
    private func textHit(at point: Point2D, on line: Line) -> Hit? {
        if let placement = combinedPlacements(on: line).first(where: { $0.rect.contains(point) }) {
            let group = placement.item.group
            let x = (point.x - placement.baseline.x) / group.scale.width
            let result = layoutHit(at: x, on: group.line)
            let index = result?.offset ?? kCFNotFound
            if index != kCFNotFound {
                let local = min(max(0, index), group.source.count)
                let affinity: TextAffinity = local == group.source.count ? .before
                    : result?.affinity ?? Self.caretAffinity(on: group.line, at: local, to: x)
                let offset = scalarBoundary(group.source.lowerBound + local, affinity: affinity)
                if let source = chapter.text.sourcePoint(at: offset, affinity: affinity) {
                    return Hit(logicalOffset: offset, source: source, affinity: affinity)
                }
            }
        }
        let coordinate = inlineCoordinate(point, on: line)
        guard let hit = layoutHit(at: coordinate, on: line) else { return nil }
        let offset = hit.offset
        let ownership = hit.affinity == .before ? max(line.layoutRange.lowerBound, offset - 1) : offset
        guard text.alternative(at: ownership) == nil, line.isFloatingCaption || !text.isConcealedCaption(at: ownership) else { return nil }
        let edge = hit.affinity ?? (offset == line.layoutRange.upperBound ? .before : nil)
        guard let raw = line.stringIndex(offset, affinity: edge ?? .after) else { return nil }
        let affinity = edge ?? Self.caretAffinity(on: line, at: raw, to: coordinate)
        let source = text.sourceOffset(forLayout: offset)
        let logical = scalarBoundary(source, affinity: affinity)
        guard let point = chapter.text.sourcePoint(at: logical, affinity: affinity) else { return nil }
        return Hit(logicalOffset: logical, source: point, affinity: affinity)
    }

    /**
     * @brief 在独立表格页的表格局部坐标系下执行文本与注音命中测试。
     *
     * @param point 独立表格内容坐标系下的测试点。
     * @param index 页面零基索引。
     * @return 命中结果 `Hit`；未命中任何单元格内文本时返回 `nil`。
     */
    public func tableHit(at point: Point2D, onPage index: Int) -> Hit? {
        guard let cell = tableCell(at: point, onPage: index) else { return nil }
        return tableHit(at: point, in: cell)
    }

    /**
     * @brief 在指定表格分片的局部坐标系下执行文本与注音命中测试。
     *
     * @param point 表格分片坐标系下的测试点。
     * @param fragment 目标表格分片。
     * @return 命中结果 `Hit`；未命中时返回 `nil`。
     */
    public func tableHit(at point: Point2D, in fragment: EBookTableLayout.Fragment) -> Hit? {
        guard let cell = fragment.cells.first(where: { $0.rect.contains(point) }) else { return nil }
        return tableHit(at: point, in: cell)
    }

    /**
     * @brief 在单个已排布表格单元格内执行注音与正文命中测试。
     *
     * @param point 表格分片坐标系下的测试点。
     * @param cell 目标单元格。
     * @return 命中结果 `Hit`；未命中时返回 `nil`。
     */
    private func tableHit(at point: Point2D, in cell: EBookTableLayout.PlacedCell) -> Hit? {
        for line in cell.lines where line.bounds.insetBy(dx: -1, dy: -1).contains(point) {
            if let hit = rubyHit(at: point, on: line) ?? textHit(at: point, on: line) { return hit }
        }
        return nil
    }

    /**
     * @brief 定位指定坐标点精确覆盖的源文本组合字符簇（或完整公式）逻辑范围。
     *
     * @param point 页面坐标系（或 `inTableFragment` 为 `true` 时的表格内容坐标系）下的测试点。
     * @param index 页面零基索引。
     * @param inTableFragment 是否在独立表格分片坐标系下测试，默认为 `false`。
     * @return 包含该点的字符簇或公式逻辑范围；未精确落在字形选区框内或命中注音时返回 `nil`。
     */
    public func sourceCharacter(at point: Point2D, onPage index: Int, inTableFragment: Bool = false) -> Range<Int>? {
        let result = inTableFragment ? tableHit(at: point, onPage: index) : hit(at: point, onPage: index)
        guard let hit = result, !hit.isRuby else { return nil }
        let source = chapter.text.string as NSString
        let offset = hit.logicalOffset
        let candidates = hit.affinity == .before ? [offset - 1, offset] : [offset, offset - 1]
        for candidate in candidates where (0..<source.length).contains(candidate) {
            let cluster = source.rangeOfComposedCharacterSequence(at: candidate)
            let range = chapter.expandingFormulas(in: cluster.location..<NSMaxRange(cluster))
            let rectangles = inTableFragment ? tableSelectionRects(for: range, onPage: index) : selectionRects(for: range, onPage: index)
            if rectangles.contains(where: { $0.contains(point) }) { return range }
        }
        return nil
    }

    /**
     * @brief 检测指定坐标点是否命中该行上的任一注音（Ruby）标注。
     *
     * @param point 栏局部坐标系下的测试点。
     * @param line 目标排版行。
     * @return 命中注音时返回 `isRuby == true` 的 `Hit`；否则返回 `nil`。
     */
    private func rubyHit(at point: Point2D, on line: Line) -> Hit? {
        for note in rubyPlacements(on: line) where note.bounds.contains(point) {
            let along = line.mode == .horizontal ? point.x - note.baseline.x : point.y - note.baseline.y
            let offset = layoutHit(at: along / note.scale, on: note.group.line)?.offset ?? kCFNotFound
            if offset != kCFNotFound, let source = note.group.reading.sourcePoint(at: offset, affinity: .after) {
                return Hit(logicalOffset: note.group.base.lowerBound, source: source, affinity: .after, isRuby: true)
            }
        }
        return nil
    }

    /**
     * @brief 查找独立表格页中覆盖指定表格局部坐标点的单元格。
     *
     * @param point 独立表格内容坐标系下的坐标点。
     * @param index 页面零基索引。
     * @return 命中的已排布单元格；非表格页或未命中时返回 `nil`。
     */
    public func tableCell(at point: Point2D, onPage index: Int) -> EBookTableLayout.PlacedCell? {
        guard pages.indices.contains(index) else { return nil }
        return pages[index].table?.fragment.cells.first { $0.rect.contains(point) }
    }

    /**
     * @brief 查找指定坐标点命中的完整表格预览模型（支持独立表格页与行内表格）。
     *
     * @param point 独立表格页使用其滚动内容坐标系，行内表格使用页面坐标系。
     * @param index 页面零基索引。
     * @return 完整表格的 `EBookTableLayout.Fragment`；未命中表格时返回 `nil`。
     */
    public func tablePreview(at point: Point2D, onPage index: Int) -> EBookTableLayout.Fragment? {
        guard pages.indices.contains(index) else { return nil }
        let page = pages[index]
        if let table = page.table {
            let size = Size2D(width: table.fragment.width, height: table.fragment.height)
            return Rect2D(origin: .zero, size: size).contains(point) ? table.whole : nil
        }
        return page.inlineTables.first { $0.frame.contains(point) }?.whole
    }

    /**
     * @brief 查找页面内行内表格中覆盖指定页面坐标点的单元格。
     *
     * @param point 页面坐标系下的坐标点。
     * @param index 页面零基索引。
     * @return 命中的行内表格单元格；未命中时返回 `nil`。
     */
    public func inlineTableCell(at point: Point2D, onPage index: Int) -> EBookTableLayout.PlacedCell? {
        guard pages.indices.contains(index),
              let table = pages[index].inlineTables.first(where: { $0.frame.contains(point) }) else { return nil }
        let local = Point2D(x: point.x - table.frame.minX, y: point.y - table.frame.minY)
        return table.fragment.cells.first { $0.rect.contains(local) }
    }

    /**
     * @brief 拼接表格单元格的关联表头与单元格无障碍朗读文本。
     *
     * @param cell 目标表格单元格。
     * @return 以逗号分隔表头与正文内容的完整可读文本。
     */
    public func tableCellText(_ cell: EBookTableLayout.PlacedCell) -> String {
        let string = chapter.text.string as NSString
        // A soft wrap must not insert a space inside a word or a CJK label.
        var text = ""
        var end: Int?
        for line in cell.lines {
            if let end, end < line.layoutRange.lowerBound { text += " " }
            text += self.text.accessibleText(in: line.layoutRange, source: string)
            end = line.layoutRange.upperBound
        }
        text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (cell.headings + [text]).filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /**
     * @brief 在独立表格页的内容坐标系下查找命中的嵌入式数学公式。
     *
     * @param point 独立表格内容坐标系下的坐标点。
     * @param index 页面零基索引。
     * @return 命中的 `EmbeddedFormula`；未命中时返回 `nil`。
     */
    public func tableFormula(at point: Point2D, onPage index: Int) -> EmbeddedFormula? {
        guard pages.indices.contains(index), let table = pages[index].table else { return nil }
        return tableFormula(at: point, in: table.fragment)
    }

    /**
     * @brief 在指定表格分片的局部坐标系下查找命中的嵌入式数学公式。
     *
     * @param point 表格分片局部坐标系下的坐标点。
     * @param table 目标表格分片。
     * @return 命中的 `EmbeddedFormula`；未命中时返回 `nil`。
     */
    public func tableFormula(at point: Point2D, in table: EBookTableLayout.Fragment) -> EmbeddedFormula? {
        guard let cell = table.cells.first(where: { $0.rect.contains(point) }) else { return nil }
        return cell.lines.lazy.flatMap(formulaPlacements).first { $0.rect.contains(point) }?.item
    }

    /**
     * @brief 计算使指定逻辑偏移或注音搜索命中项尽量居中展示所需的独立表格滚动偏移量。
     *
     * @param offset 章节逻辑文本 UTF-16 偏移。
     * @param index 页面零基索引。
     * @param rubyMatch 可选的注音搜索命中项，非空时优先按注音位置定位。
     * @return 钳制在 `[0, table.maximumScrollOffset]` 范围内的滚动偏移；非表格页或无定位矩形时返回 `nil`。
     */
    public func tableScrollOffset(for offset: Int, onPage index: Int, rubyMatch: EBookChapter.RubySearchMatch? = nil) -> Double? {
        guard pages.indices.contains(index), let table = pages[index].table else { return nil }
        let rectangles = rubyMatch.map { searchTargetRects(.ruby($0), onPage: index) }
            ?? readingAnchorRects(at: offset, onPage: index)
        guard let anchor = rectangles.first else { return nil }
        return table.centeredOffset(for: anchor)
    }

    /**
     * @brief 将固定版式或纯图页上的页面坐标点归一化为纸张比例坐标（范围 `0...1`）。
     *
     * @param point 页面坐标系下的点。
     * @param index 页面零基索引。
     * @return 归一化页面点 `LayoutPagePoint`；非固定版式/纯图页或点落在纸张区域外时返回 `nil`。
     */
    public func imagePoint(at point: Point2D, onPage index: Int) -> LayoutPagePoint? {
        guard let rect = fixedPageBounds(onPage: index),
              rect.contains(point) else { return nil }
        return LayoutPagePoint(x: (point.x - rect.minX) / rect.width, y: (point.y - rect.minY) / rect.height)
    }

    /**
     * @brief 计算固定版式页面在当前可见视口内暴露区域的中心点（归一化纸张坐标）。
     *
     * @param index 页面零基索引。
     * @param visible 页面坐标系下的可见视口矩形。
     * @return 暴露区域中心对应的 `LayoutPagePoint`；无可见交集时返回 `nil`。
     */
    public func visibleFixedPoint(onPage index: Int, in visible: Rect2D) -> LayoutPagePoint? {
        guard let bounds = fixedPageBounds(onPage: index) else { return nil }
        let exposed = bounds.intersection(visible)
        guard !exposed.isEmpty else { return nil }
        return imagePoint(at: Point2D(x: exposed.midX, y: exposed.midY), onPage: index)
    }

    /**
     * @brief 对页面坐标点执行插图命中测试，返回可用于高分辨率灯箱预览的 `ImagePreview`。
     *
     * 依次检查尾页吸纳插图、纯图页、浮动图、跨栏图、固定版式图像/背景图层与行内附着图像。
     *
     * @param point 页面坐标系下的点击点。
     * @param index 页面零基索引。
     * @return 命中的插图预览句柄；未命中插图或被更上层可选文本遮挡时返回 `nil`。
     */
    public func imagePreview(at point: Point2D, onPage index: Int) -> ImagePreview? {
        guard pages.indices.contains(index) else { return nil }
        let page = pages[index]
        func preview(_ reference: EBookReference, description: String? = nil) -> ImagePreview {
            let attributes = chapter.elements.first { $0.image == reference }?.attributes
            let alt = description ?? attributes?["alt"] ?? attributes?["aria-label"] ?? ""
            return ImagePreview(reference: reference, description: alt, package: package)
        }
        if let image = page.followingIllustration, image.placement.rect.contains(point) {
            return preview(image.placement.reference, description: image.description)
        }
        if let image = page.image, image.rect.contains(point) { return preview(image.reference) }
        if let image = page.floatingImages.last(where: { $0.rect.contains(point) }) {
            return hit(at: point, onPage: index) == nil ? preview(image.reference) : nil
        }
        if let image = page.spanningImages.last(where: { $0.rect.contains(point) }) { return preview(image.reference) }
        if let fixed = page.fixedDrawing {
            guard fixed.rect.contains(point) else { return nil }
            let local = point.applying(fixed.transform.inverted())
            if let layer = fixed.page.pointerTarget(at: local)?.layer {
                guard layer.svgVisible else { return nil }
                switch layer.content {
                case .image(let reference, _):
                    if layer.usesPaintOrderForHitTesting, hit(at: point, onPage: index) != nil { return nil }
                    return preview(reference)
                case .positionedImage(let image):
                    return hit(at: point, onPage: index) == nil ? preview(image.reference) : nil
                case .background(let background): return background.source.reference.map { preview($0) }
                default: return nil
                }
            }
        }
        for column in page.columns where column.bounds.contains(point) {
            for line in column.lines where line.bounds.contains(point) {
                if let image = text.attachments(in: line.layoutRange).first(where: { inlineImageRect($0, on: line).contains(point) }) {
                    return preview(image.reference)
                }
            }
        }
        return nil
    }

    /**
     * @brief 计算将固定版式纸张上的归一化坐标点平移至视口指定位置所需的滚动/平移偏移量。
     *
     * @param point 纸张上的归一化目标点。
     * @param index 页面零基索引。
     * @param viewport 容器视口尺寸。
     * @param viewportPoint 希望该点对齐到的视口坐标；为 `nil` 时对齐到视口正中。
     * @return 钳制后的画布平移偏移量；非固定版式页时返回 `nil`。
     */
    public func imagePanOffset(for point: LayoutPagePoint, onPage index: Int, viewport: Size2D, at viewportPoint: Point2D? = nil) -> Point2D? {
        guard let rect = fixedPageBounds(onPage: index) else { return nil }
        return point.panOffset(in: rect, canvas: pages[index].size, viewport: viewport,
                                                 at: viewportPoint ?? Point2D(x: viewport.width / 2, y: viewport.height / 2))
    }

    /**
     * @brief 判断固定版式纸张上的指定归一化坐标点当前是否落在可见矩形内。
     *
     * @param point 归一化纸张坐标点（`x, y ∈ [0, 1]`）。
     * @param index 页面零基索引。
     * @param visible 页面坐标系下的可见视口矩形。
     * @return 点位于纸张有效范围内且落在 `visible` 内时返回 `true`。
     */
    public func showsFixedPoint(_ point: LayoutPagePoint, onPage index: Int, in visible: Rect2D) -> Bool {
        guard let rect = fixedPageBounds(onPage: index), !rect.isEmpty, !visible.isEmpty,
              (0...1).contains(point.x), (0...1).contains(point.y) else { return false }
        let x = rect.minX + rect.width * point.x
        let y = rect.minY + rect.height * point.y
        return (visible.minX...visible.maxX).contains(x) && (visible.minY...visible.maxY).contains(y)
    }

    /**
     * @brief 判断固定版式纸张上的指定归一化区域是否已完整包含在可见矩形内（允许 1 pt 误差）。
     *
     * @param region 归一化目标矩形区域。
     * @param index 页面零基索引。
     * @param visible 页面坐标系下的可见视口矩形。
     * @return 整个目标区域均可见时返回 `true`。
     */
    public func showsFixedRegion(_ region: Rect2D, onPage index: Int, in visible: Rect2D) -> Bool {
        guard let page = fixedPageBounds(onPage: index), !page.isEmpty, !visible.isEmpty else { return false }
        let target = Rect2D(x: page.minX + page.width * region.minX, y: page.minY + page.height * region.minY,
                            width: page.width * region.width, height: page.height * region.height)
        return visible.insetBy(dx: -1, dy: -1).contains(target)
    }

    /**
     * @brief 将 EPUB/SVG 片段标识（如 `svgView`、`xywh` 媒体片段或 SVG 元素 ID）解析为固定版式归一化区域。
     *
     * @param fragment URL 片段字符串。
     * @return 归一化页面区域矩形；非固定版式页或无法解析时返回 `nil`。
     */
    public func fixedRegion(for fragment: String) -> Rect2D? {
        guard let fixedAuthorSize else { return nil }
        if let id = EBookPageRegion.svgElementID(fragment),
           let element = chapter.element(withFragment: id), element.namespace == EBookMarkup.svgNamespace,
           let drawing = pages.first?.fixedDrawing, let bounds = drawing.page.graphicAnchors[element.path] {
            return EBookPageRegion.normalized(bounds, in: drawing.page.size)
        }
        return EBookPageRegion(fragment)?.normalized(in: fixedAuthorSize)
    }

    /// @brief 当启用 `focusedRegion` 聚焦缩放时，返回实际缩放比例相对于基础预设缩放的等效放大倍率。
    public var focusedRegionMagnification: Double? {
        guard configuration.focusedRegion != nil, let fixedAuthorSize,
              let page = fixedPageBounds(onPage: 0) else { return nil }
        return (page.width / fixedAuthorSize.width) / Self.fixedPreset(fixedAuthorSize, configuration: configuration)
    }

    /**
     * @brief 返回指定固定版式页或纯图页的纸张内容在页面画布坐标系下的外接矩形。
     *
     * @param index 页面零基索引。
     * @return 纸张矩形；流式页面或页码越界时返回 `nil`。
     */
    public func fixedPageBounds(onPage index: Int) -> Rect2D? {
        guard pages.indices.contains(index) else { return nil }
        return pages[index].fixedDrawing?.rect ?? pages[index].image?.rect
    }

    /**
     * @brief 查找固定版式页面中指定逻辑文本偏移对应的归一化纸张坐标点。
     *
     * @param offset 章节逻辑文本 UTF-16 偏移。
     * @param index 页面零基索引。
     * @return 对应字符选区框（或省略号框）中心的归一化坐标点；无法定位时返回 `nil`。
     */
    public func fixedTextPoint(for offset: Int, onPage index: Int) -> LayoutPagePoint? {
        guard pages.indices.contains(index), let drawing = pages[index].fixedDrawing, chapter.text.length > 0 else { return nil }
        let start = scalarBoundary(min(offset, chapter.text.length - 1), affinity: .before)
        let end = scalarBoundary(start + 1, affinity: .after)
        let range = start..<end
        guard let rect = selectionRects(for: range, onPage: index).first
            ?? fixedEllipsisRects(for: range, drawing: drawing).first else { return nil }
        return imagePoint(at: Point2D(x: rect.midX, y: rect.midY), onPage: index)
    }

    /**
     * @brief 查找固定版式页面中指定图形锚点元素中心的归一化纸张坐标点。
     *
     * @param element 章节中的图形元素。
     * @return 元素边界中心对应的 `LayoutPagePoint`；无对应图形锚点时返回 `nil`。
     */
    public func fixedGraphicPoint(for element: EBookChapter.Element) -> LayoutPagePoint? {
        guard let drawing = pages.first?.fixedDrawing,
              let rect = drawing.page.graphicAnchors[element.path] else { return nil }
        return LayoutPagePoint(x: rect.midX / drawing.page.size.width, y: rect.midY / drawing.page.size.height)
    }

    /**
     * @brief 对页面坐标点执行图形/插图超链接命中测试（支持浮动图、跨栏图、行内图、图片替代文本及固定版式图形层）。
     *
     * @param point 页面坐标系下的测试点。
     * @param index 页面零基索引。
     * @return 命中的超链接目标；未命中或被上层文本命中拦截时返回 `nil`。
     */
    public func graphicalLink(at point: Point2D, onPage index: Int) -> EBookChapter.Link? {
        guard pages.indices.contains(index) else { return nil }
        let page = pages[index]
        if let image = page.floatingImages.last(where: { $0.rect.contains(point) }) {
            return hit(at: point, onPage: index) == nil ? image.link : nil
        }
        if let image = page.spanningImages.first(where: { $0.rect.contains(point) }) { return image.link }
        if text.hasImageAlternatives || text.hasLinkedInlineImages, page.table == nil, page.fixedDrawing == nil {
            for column in page.columns where column.admits(point) {
                let local = point.applying(column.transform.inverted())
                guard column.bounds.contains(local) else { continue }
                for line in column.lines where line.bounds.contains(local) {
                    if let attachment = text.attachments(in: line.layoutRange).first(where: {
                        inlineImageRect($0, on: line).contains(local)
                    }) {
                        return attachment.link
                    }
                    if text.hasImageAlternatives, let hit = layoutHit(at: inlineCoordinate(local, on: line), on: line),
                       let alternative = text.alternative(at: hit.offset) { return alternative.link }
                }
            }
        }
        guard let fixed = page.fixedDrawing, fixed.rect.contains(point) else { return nil }
        let source = point.applying(fixed.transform.inverted())
        guard let layer = fixed.page.pointerTarget(at: source)?.layer else { return nil }
        if case .positionedText(let positioned) = layer.content {
            guard !layer.svgVisible, let range = positioned.cluster?.range else { return nil }
            return chapter.link(at: text.sourceOffset(forLayout: range.lowerBound), affinity: .after) ?? layer.link
        }
        if layer.usesPaintOrderForHitTesting, hit(at: point, onPage: index) != nil { return nil }
        return layer.link
    }

    /**
     * @brief 筛选出与指定页面文本内容存在重叠的高亮标注列表，并保持原始绘制顺序。
     *
     * 跨页标注会保留完整对象以保证绘制语义一致；固定版式页与独立表格页直接返回原列表。
     *
     * @param highlights 章节内的全部高亮标注列表。
     * @param index 页面零基索引。
     * @return 需要在当前页面参与绘制的 `Highlight` 子集。
     */
    public func pageHighlights(_ highlights: [Highlight], onPage index: Int) -> [Highlight] {
        guard !highlights.isEmpty, pages.indices.contains(index) else { return [] }
        let page = pages[index]
        // Fixed drawings and table fragments have their own selection geometry.
        guard page.fixedDrawing == nil, page.table == nil else { return highlights }

        // Captions can be placed outside the main flow. Use the same line offsets
        // and source mapping as selectionRects, without inspecting individual runs.
        var lower = Int.max
        var upper = Int.min
        for column in page.columns {
            for line in column.lines {
                lower = min(lower, line.layoutRange.lowerBound)
                upper = max(upper, line.layoutRange.upperBound)
            }
        }
        guard lower <= upper else { return [] }
        return highlights.filter { mark in
            guard !mark.range.isEmpty, mark.range.lowerBound >= 0, mark.range.upperBound <= chapter.text.length else {
                return false
            }
            let range = chapter.expandingFormulas(in: mark.range)
            return text.layoutOffset(forSource: range.lowerBound, affinity: .after) < upper
                && text.layoutOffset(forSource: range.upperBound, affinity: .before) > lower
        }
    }

    /**
     * @brief 计算指定章节逻辑文本范围在目标页面上的全部可视化选区矩形（页面坐标系）。
     *
     * 自动适配独立表格页、固定版式页（含仿射变换、路径裁切与文字弯曲变形）以及流式正文页。
     *
     * @param selection 章节逻辑文本的 UTF-16 范围。
     * @param index 页面零基索引。
     * @return 页面坐标系下的非空选区矩形列表。
     */
    public func selectionRects(for selection: Range<Int>, onPage index: Int) -> [Rect2D] {
        guard pages.indices.contains(index), !selection.isEmpty, selection.lowerBound >= 0,
              selection.upperBound <= chapter.text.length else { return [] }
        if let table = pages[index].table {
            return tableSelectionRects(for: selection, onPage: index)
                .map(table.viewport(at: 0).pageRect).filter { !$0.isEmpty }
        }
        let page = pages[index]
        if let fixed = page.fixedDrawing {
            return fixedSelection(selection, columns: page.columns, drawing: fixed, preservesSlopedSVGCells: true).map {
                Self.clippedFixedBounds($0.rect, transform: $0.transform, clip: $0.clip, pathClip: $0.pathClip, warp: $0.warp)
            }.filter { !$0.isEmpty }
        }
        return selectionRects(for: selection, in: page.columns)
    }

    /**
     * @brief 为固定版式页面的文本列计算选区原始矩形及其对应的变换、矩形裁切、路径裁切与文字弯曲上下文。
     *
     * @param selection 章节逻辑文本 UTF-16 范围。
     * @param columns 待处理的固定版式文本列数组。
     * @param drawing 固定版式绘制上下文。
     * @return 包含每段选区几何及绘制/裁切参数的元组数组。
     */
    private func fixedSelection(_ selection: Range<Int>, columns: [Column], drawing: FixedDrawing,
                                rounded: Bool = false, coalescesSVG: Bool = true, preservesSlopedSVGCells: Bool = false)
        -> [(rect: Rect2D, radius: Double, transform: Affine2D, clip: Rect2D, pathClip: BookPath?, warp: EBookFixedPage.TextWarp?)] {
        var result: [(rect: Rect2D, radius: Double, transform: Affine2D, clip: Rect2D,
                      pathClip: BookPath?, warp: EBookFixedPage.TextWarp?)] = []
        var previousSVGRow: TextRange?
        for column in columns {
            let bands = rounded && column.warp == nil
                ? highlightBands(for: selection, columns: [column])
                : selectionRects(for: selection, in: [column]).map { HighlightBand(rect: $0, radius: 0) }
            guard !bands.isEmpty else { continue }
            let transform = column.transform.concatenating(drawing.transform)
            let clip = column.clipInPage.map { $0.applying(drawing.transform).intersection(drawing.rect) } ?? drawing.rect
            let pathClip = column.clipPathInPage.map { EBookSVGClips.map($0, through: drawing.transform) }
            // The enclosing box of joined sloped cells can be centered on a
            // shared edge that neither cell hits. Painting still joins them.
            let x = abs(transform.a), y = abs(transform.b)
            let sloped = min(x, y) > max(x, y) * 1e-12
            let svgRow = coalescesSVG && column.isSVGText && !column.preservesGlyphSelectionCells && column.warp == nil
                && !(preservesSlopedSVGCells && sloped)
                ? column.lines.first?.hbCell?.row.mapping.coverage : nil
            for band in bands {
                let rect = band.rect
                // SVG cells use the shaped inline axis in local coordinates. Merge only
                // touching cells in the same row with the same placement and clipping.
                if let svgRow, let previousSVGRow, svgRow == previousSVGRow, let last = result.last,
                   last.transform == transform, last.clip == clip,
                   last.rect.minY == rect.minY, last.rect.height == rect.height,
                   last.rect.insetBy(dx: -0.01, dy: 0).intersects(rect),
                   last.pathClip === pathClip || last.pathClip?.elements == pathClip?.elements {
                    result[result.count - 1].rect = last.rect.union(rect)
                    result[result.count - 1].radius = max(last.radius, band.radius)
                } else {
                    result.append((rect, band.radius, transform, clip, pathClip, column.warp))
                }
                previousSVGRow = svgRow
            }
        }
        return result
    }

    /**
     * @brief 将固定版式局部选区矩形经变形、仿射变换及矩形/路径裁切后，求取最终页面坐标系外接矩形。
     *
     * @param rect 栏局部坐标系下的选区矩形。
     * @param transform 栏局部坐标到页面坐标的复合仿射变换。
     * @param clip 页面坐标系下的矩形裁切边界。
     * @param pathClip 可选的页面坐标系矢量路径裁切区域。
     * @param warp 可选的路径弯曲文字变形器。
     * @return 裁切后的外接矩形；若完全不可见则返回空或 `.null` 矩形。
     */
    private static func clippedFixedBounds(_ rect: Rect2D, transform: Affine2D,
                                           clip: Rect2D, pathClip: BookPath?, warp: EBookFixedPage.TextWarp? = nil) -> Rect2D {
        if let warp {
            let outline = EBookSVGClips.map(warp.outline(BookPath(rect: rect, transform: nil)), through: transform)
            let bounds = outline.boundingBoxOfPath
            guard bounds.intersects(clip) else { return .null }
            let visible = clip.contains(bounds) ? outline : outline.intersection(BookPath(rect: clip, transform: nil))
            return (pathClip.map { visible.intersection($0) } ?? visible).boundingBoxOfPath
        }
        let bounds = rect.applying(transform).intersection(clip)
        guard !bounds.isEmpty, let pathClip else { return bounds }
        let outline = EBookSVGClips.map(BookPath(rect: rect, transform: nil), through: transform)
        return outline.intersection(pathClip).intersection(BookPath(rect: clip, transform: nil)).boundingBoxOfPath
    }


    #if os(macOS)
    /**
     * @brief 供 macOS 系统查词弹窗（Look Up / Dictionary）使用的带样式词条与基线起点。
     */
    public struct DictionaryPresentation {
        /**
         * @brief 创建一个查词弹窗展示载荷。
         *
         * @param string 按页面实际缩放字号、颜色与字距重建后的属性字符串。
         * @param baseline 词条首字符在页面坐标系下的基线原点。
         */
        public init(string: NSAttributedString, baseline: Point2D, advance: Double? = nil) {
            self.advance = advance
            self.string = string
            self.baseline = baseline
        }

        /// @brief 与当前渲染外观一致的带格式查询词条属性字符串。
        public let string: NSAttributedString
        /// @brief 词条在页面坐标系下的绘制基线起点。
        public let baseline: Point2D
        /// Horizontal advance in page points, including tracking and fixed layout scaling.
        public let advance: Double?
        public fileprivate(set) var resolvedFont: (fonts: HBFonts, id: FontID, size: Double)?

        public var typeface: (families: [String], bold: Bool, italic: Bool)? {
            guard case .hb(let font)? = EBookFont.read(string, at: 0) else { return nil }
            return (font.families, font.bold, font.italic)
        }
    }

    /**
     * @brief 为 macOS 系统词典弹窗提取指定横排单词的缩放字体样式与基线位置。
     *
     * 仅适用于无旋转、无倾斜、无路径弯曲且等比缩放的水平文本行。
     *
     * @param selection 单词对应的章节逻辑文本范围。
     * @param word 待展示的单词文本（需与排版字符串对应子串一致）。
     * @param index 页面零基索引。
     * @param point 触发查词的坐标点（页面坐标系或独立表格内容坐标系）。
     * @param inTableFragment 是否位于独立表格分片内。
     * @return 构造好的 `DictionaryPresentation`；不满足条件时返回 `nil`。
     */
    public func dictionaryPresentation(for selection: Range<Int>, word: String, onPage index: Int,
                                at point: Point2D, inTableFragment: Bool) -> DictionaryPresentation? {
        guard pages.indices.contains(index) else { return nil }
        let page = pages[index]
        let start = text.layoutOffset(forSource: selection.lowerBound, affinity: .after)
        let end = text.layoutOffset(forSource: selection.upperBound, affinity: .before)
        guard start < end, end <= text.attributed.length,
              (text.attributed.string as NSString).substring(with: NSRange(start..<end)) == word else { return nil }

        let columns: [Column]
        if inTableFragment, let table = page.table {
            columns = table.fragment.cells.filter { $0.rect.contains(point) && selection.overlaps($0.source.range) }
                .map { Column(bounds: $0.rect, lines: $0.lines) }
        } else {
            columns = page.fixedDrawing == nil ? page.columns : Array(page.columns.reversed())
        }
        let pageTransform = page.fixedDrawing?.transform ?? .identity
        for column in columns {
            let transform = column.transform.concatenating(pageTransform)
            guard column.warp == nil, transform.a > 0, transform.d > 0, abs(transform.a - transform.d) < 0.001,
                  abs(transform.b) < 0.001, abs(transform.c) < 0.001 else { continue }
            let local = point.applying(transform.inverted())
            guard column.bounds.contains(local),
                  column.admits(point.applying(pageTransform.inverted())),
                  let line = column.lines.first(where: {
                      $0.mode == .horizontal && $0.layoutRange.lowerBound <= start && end <= $0.layoutRange.upperBound
                          && $0.bounds.insetBy(dx: -1, dy: -1).contains(local)
                  }) else { continue }

            guard let leading = line.inlineOffset(at: start), let trailing = line.inlineOffset(at: end, affinity: .before),
                  leading.isFinite, trailing.isFinite, leading != trailing else { continue }
            let styled = text.attributed.attributedSubstring(from: NSRange(start..<end))
            let baseline = Point2D(x: line.baseline.x + min(leading, trailing), y: line.baseline.y).applying(transform)
            var result = DictionaryPresentation(string: styled, baseline: baseline, advance: abs(trailing - leading) * transform.a)
            // Use the shaped run, not the CSS family (possibly a private alias).
            if let hb = line.hb, let lo = line.stringIndex(start), let hi = line.stringIndex(end, affinity: .before),
               lo < hi, let fragment = hb.fragments.first(where: { $0.range.bounds.contains(lo) }),
               hi <= fragment.range.bounds.upperBound, let index = fragment.runIndex, hb.blob.runs.indices.contains(index) {
                let run = hb.blob.runs[index]
                result.resolvedFont = (text.hb.fonts, run.font, run.fontSize * transform.a)
            }
            return result
        }
        return nil
    }
    #endif

    /**
     * @brief 计算流式页面中指定逻辑文本偏移处选区起止端点游标（竖条与拖拽圆点）的几何位置。
     *
     * 支持横排、竖排以及竖排中的纵中横组合文本；独立表格页与固定版式页返回 `nil`。
     *
     * @param offset 章节逻辑文本中的 Unicode 标量边界 UTF-16 偏移。
     * @param edge 选区端点类型（起始 `.start` 或结束 `.end`）。
     * @param index 页面零基索引。
     * @return 对应端点的 `SelectionCaret`；偏移不在该页或无法定位时返回 `nil`。
     */
    public func selectionCaret(at offset: Int, edge: LayoutSelectionEdge, onPage index: Int) -> SelectionCaret? {
        guard pages.indices.contains(index), pages[index].table == nil, pages[index].fixedDrawing == nil,
              chapter.text.isScalarBoundary(offset) else { return nil }
        let target = text.layoutOffset(forSource: offset, affinity: edge.affinity)
        let character = edge == .start ? target : target - 1
        for column in pages[index].columns {
            for line in column.lines where line.layoutRange.contains(character) {
                if !line.isFloatingCaption, text.isConcealedCaption(at: character) { continue }
                if let placement = combinedPlacements(on: line).first(where: {
                    let source = $0.item.group.source
                    return source.lowerBound < offset && offset < source.upperBound
                }) {
                    let group = placement.item.group
                    let local = offset - group.source.lowerBound
                    guard let inline = group.line.inlineOffset(at: local, affinity: edge.affinity) else { continue }
                    let rect = placement.rect.intersection(column.bounds)
                    guard !rect.isEmpty, inline.isFinite else { return nil }
                    let x = min(max(placement.x(at: inline), rect.minX), rect.maxX)
                    let knob = Point2D(x: x, y: edge == .start ? rect.minY - 3 : rect.maxY + 3)
                    return SelectionCaret(bar: Rect2D(x: x - 1, y: rect.minY, width: 2, height: rect.height), knob: knob)
                }
                let inline: Double
                guard let offset = line.inlineOffset(at: target, affinity: edge.affinity) else { continue }
                inline = offset
                guard inline.isFinite else { return nil }
                let visible = line.bounds.intersection(column.bounds)
                guard !visible.isEmpty else { return nil }
                if line.mode == .horizontal {
                    let x = min(max(column.bounds.minX, line.baseline.x + inline), column.bounds.maxX)
                    let y = edge == .start ? visible.minY - 3 : visible.maxY + 3
                    return SelectionCaret(bar: Rect2D(x: x - 1, y: visible.minY, width: 2, height: visible.height),
                                          knob: Point2D(x: x, y: y))
                }
                let y = min(max(column.bounds.minY, line.baseline.y + inline), column.bounds.maxY)
                let right = (edge == .start) == (line.mode == .verticalRightToLeft)
                let x = right ? visible.maxX + 3 : visible.minX - 3
                return SelectionCaret(bar: Rect2D(x: visible.minX, y: y - 1, width: visible.width, height: 2),
                                      knob: Point2D(x: x, y: y))
            }
        }
        return nil
    }

    /**
     * @brief 计算独立表格页中指定逻辑范围在表格局部内容坐标系下的选区或下划线矩形列表。
     *
     * @param selection 章节逻辑文本 UTF-16 范围。
     * @param index 页面零基索引。
     * @param underline 是否仅返回用于下划线标注的细条矩形，默认为 `false`。
     * @return 表格内容坐标系下的矩形数组。
     */
    public func tableSelectionRects(for selection: Range<Int>, onPage index: Int, underline: Bool = false) -> [Rect2D] {
        guard pages.indices.contains(index), let table = pages[index].table else { return [] }
        let columns = table.fragment.cells.filter { selection.overlaps($0.source.range) }
            .map { Column(bounds: $0.rect, lines: $0.lines) }
        return selectionRects(for: selection, in: columns, underline: underline)
    }

    public struct HighlightBand {
        public let rect: Rect2D
        public let radius: Double
    }

    /// Paint geometry only. Keep the original cells for caret placement, links and hit testing.
    public func highlightBands(for range: Range<Int>, onPage index: Int, tableOffset: Double = 0) -> [HighlightBand] {
        guard pages.indices.contains(index), !range.isEmpty, range.lowerBound >= 0,
              range.upperBound <= chapter.text.length else { return [] }
        let page = pages[index]
        return highlightBands(for: range, columns: page.columns, table: page.table,
                              viewport: page.table?.viewport(at: tableOffset))
    }

    private func highlightBands(for range: Range<Int>, columns source: [Column], table: TablePage? = nil,
                                viewport: TableViewport? = nil) -> [HighlightBand] {
        let columns = table?.fragment.cells.filter { range.overlaps($0.source.range) }
            .map { Column(bounds: $0.rect, lines: $0.lines) } ?? source
        var bands = [HighlightBand]()
        _ = selectionRects(for: range, in: columns) { rect, radius in
            let box = viewport?.pageRect(rect) ?? rect
            if !box.isEmpty {
                bands.append(HighlightBand(rect: box, radius: min(radius, box.width / 2, box.height / 2)))
            }
        }
        return bands
    }

    private func paintBands(_ cells: ArraySlice<Rect2D>, in column: Column, row: Int,
                            emit: (Rect2D, Double) -> Void) {
        guard !cells.isEmpty else { return }
        let line = column.lines[row]
        let horizontal = line.mode == .horizontal
        func start(_ r: Rect2D) -> Double { horizontal ? r.minX : r.minY }
        func low(_ r: Rect2D) -> Double { horizontal ? r.minY : r.minX }
        func high(_ r: Rect2D) -> Double { horizontal ? r.maxY : r.maxX }
        let em = line.hb?.fragments.lazy.map { $0.style.font.size }.max() ?? (high(line.bounds) - low(line.bounds))
        var lower = low(line.bounds) - 0.1 * em
        var upper = high(line.bounds) + 0.1 * em
        // Divide available leading between neighbors, leaving a visible gap even
        // when a taller inline font consumes most of the line spacing.
        for neighbor in [row - 1, row + 1] where column.lines.indices.contains(neighbor) {
            let other = column.lines[neighbor]
            guard other.mode == line.mode else { continue }
            let separation = (low(other.bounds) + high(other.bounds) - low(line.bounds) - high(line.bounds)) / 2
            if separation > 0 {
                upper = min(upper, (high(line.bounds) + low(other.bounds)) / 2 - 0.05 * em)
            } else if separation < 0 {
                lower = max(lower, (low(line.bounds) + high(other.bounds)) / 2 + 0.05 * em)
            }
        }
        guard upper > lower else { return }
        var pending: Rect2D?
        for cell in cells.sorted(by: { start($0) < start($1) }) {
            let band = horizontal
                ? Rect2D(x: cell.minX, y: lower, width: cell.width, height: upper - lower)
                : Rect2D(x: lower, y: cell.minY, width: upper - lower, height: cell.height)
            let box = band.intersection(column.bounds)
            guard !box.isEmpty else { continue }
            if let last = pending, last.insetBy(dx: -0.01, dy: -0.01).intersects(box) {
                pending = last.union(box)
            } else {
                if let last = pending { emit(last, em * 0.2) }
                pending = box
            }
        }
        if let pending { emit(pending, em * 0.2) }
    }

    /**
     * @brief 在给定文本栏列表内计算逻辑文本范围（自动向完整公式边界扩展）对应的选区或下划线矩形。
     *
     * @param selection 章节逻辑文本 UTF-16 范围。
     * @param columns 待计算的文本栏数组。
     * @param underline 是否将结果转为下划线细条矩形，默认为 `false`。
     * @return 栏坐标系下的非空矩形数组。
     */
    private func selectionRects(for selection: Range<Int>, in columns: [Column], underline: Bool = false,
                                background: ((Rect2D, Double) -> Void)? = nil) -> [Rect2D] {
        let selection = chapter.expandingFormulas(in: selection)
        let start = text.layoutOffset(forSource: selection.lowerBound, affinity: .after)
        let end = text.layoutOffset(forSource: selection.upperBound, affinity: .before)
        var rectangles: [Rect2D] = []
        for column in columns {
            for (row, line) in column.lines.enumerated() where start < line.layoutRange.upperBound && end > line.layoutRange.lowerBound {
                let firstRect = rectangles.count
                let formulas = formulaPlacements(on: line).filter { selection.overlaps($0.item.formula.range) }
                rectangles += formulas.map { $0.rect.intersection(column.bounds) }.filter { !$0.isEmpty }
                let combinations = combinedPlacements(on: line).filter { selection.overlaps($0.item.group.source) }
                rectangles += combinations.flatMap { combinedSelection(selection, in: $0) }
                    .map { $0.intersection(column.bounds) }.filter { !$0.isEmpty }
                if line.hbCell != nil {
                    let a = line.inlineOffset(at: max(start, line.layoutRange.lowerBound))
                    let b = line.inlineOffset(at: min(end, line.layoutRange.upperBound), affinity: .before)
                    if let a, let b {
                        rectangles.append(Rect2D(x: line.baseline.x + min(a, b), y: line.bounds.minY,
                                                 width: abs(b - a), height: line.bounds.height))
                    } else { rectangles.append(line.bounds) }
                } else if let hb = line.hb {
                    let span = max(start, line.layoutRange.lowerBound)..<min(end, line.layoutRange.upperBound)
                    let local = line.projection.map { projection in
                        projection.spans.compactMap { part -> Range<Int>? in
                            let overlap = part.original.clamped(to: span)
                            guard !overlap.isEmpty else { return nil }
                            let shift = part.local.lowerBound - part.original.lowerBound
                            return (overlap.lowerBound + shift)..<(overlap.upperBound + shift)
                        }
                    } ?? [span]
                    let firstCell = rectangles.count
                    for interval in local {
                        if let query = try? hb.mapping.coverage.source.range(interval, in: .utf16),
                           let selections = try? hb.selection(query) {
                            for cell in selections {
                                let i = line.projection?.originalRange(for: cell.range.bounds)?.lowerBound ?? cell.range.bounds.lowerBound
                                if !line.isFloatingCaption, text.isConcealedCaption(at: i) { continue }
                                if text.alternative(at: i) != nil || formulas.contains(where: { $0.item.layoutOffset == i })
                                    || combinations.contains(where: { $0.item.layoutOffset == i }) { continue }
                                for contour in cell.contours {
                                    let box = contour.reduce(Rect2D.null) { rect, point in
                                        rect.union(Rect2D(x: line.baseline.x + point.x, y: line.baseline.y + point.y,
                                                          width: 0, height: 0))
                                    }.intersection(column.bounds)
                                    guard !box.isEmpty else { continue }
                                    // Keep bidi gaps and attachment boundaries, but coalesce
                                    // adjacent graphemes sharing the same typographic band.
                                    if rectangles.count > firstCell, let last = rectangles.last,
                                       (line.mode == .horizontal
                                            ? last.minY == box.minY && last.height == box.height
                                            : last.minX == box.minX && last.width == box.width),
                                       last.insetBy(dx: -0.01, dy: -0.01).intersects(box) {
                                        rectangles[rectangles.count - 1] = last.union(box)
                                    } else { rectangles.append(box) }
                                }
                            }
                        }
                    }
                }
                if let background {
                    paintBands(rectangles[firstRect...], in: column, row: row, emit: background)
                } else if underline {
                    // A change of font must not move the underline or change its weight.
                    // Keep disjoint visual runs separate, just like filled highlights.
                    var strokes = [Rect2D]()
                    paintBands(rectangles[firstRect...], in: column, row: row) { band, _ in
                        strokes.append(underlineRect(band, mode: line.mode, reflowable: true))
                    }
                    rectangles.replaceSubrange(firstRect..., with: strokes)
                }
            }
        }
        return rectangles
    }

    /**
     * @brief 根据书写方向将整行选区矩形转换为贴合底边（横排）或侧边（竖排）的下划线矩形。
     *
     * @param rect 原始字形选区矩形。
     * @param mode 该行的书写方向模式。
     * @return 厚度不超过 2.5 pt 的下划线矩形。
     */
    private func underlineRect(_ rect: Rect2D, mode: EBookWritingMode, reflowable: Bool = false) -> Rect2D {
        if mode == .horizontal {
            let thickness = reflowable ? min(2, rect.height * 0.14) : min(2.5, rect.height * 0.09)
            return Rect2D(x: rect.minX, y: rect.maxY - thickness, width: rect.width, height: thickness)
        }
        let thickness = min(2.5, rect.width * 0.09)
        let x = mode == .verticalRightToLeft ? rect.maxX - thickness : rect.minX
        return Rect2D(x: x, y: rect.minY, width: thickness, height: rect.height)
    }

    /**
     * @brief 在图形上下文中填充指定逻辑文本范围的高亮或下划线区域。
     *
     * 支持固定版式的变形/路径裁切填充、独立表格局部坐标填充以及流式正文填充。
     *
     * @param range 章节逻辑文本 UTF-16 范围。
     * @param index 页面零基索引。
     * @param table 是否按独立表格局部坐标系填充。
     * @param underline 是否按下划线样式而非整块选区样式填充。
     * @param context 原点位于左上角、Y 轴向下的目标 `BookCanvas` 上下文。
     */
    package func fillRange(_ range: Range<Int>, onPage index: Int, table: Bool, underline: Bool,
                           in context: any BookCanvas) {
        // Selection paths may be warped, clipped or local to a scrollable table.
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= chapter.text.length else { return }
        if let fixed = pages[index].fixedDrawing {
            for selection in fixedSelection(range, columns: pages[index].columns, drawing: fixed,
                                            coalescesSVG: !underline) {
                context.saveGState()
                context.clip(to: selection.clip)
                if let path = selection.pathClip {
                    context.addPath(path)
                    context.clip()
                }
                context.concatenate(selection.transform)
                let rect = underline ? underlineRect(selection.rect, mode: writingMode) : selection.rect
                if let warp = selection.warp {
                    context.addPath(warp.outline(BookPath(rect: rect, transform: nil)))
                    context.fillPath()
                } else {
                    context.fill(rect)
                }
                context.restoreGState()
            }
        } else if table {
            context.fill(tableSelectionRects(for: range, onPage: index, underline: underline))
        } else {
            context.fill(selectionRects(for: range, in: pages[index].columns, underline: underline))
        }
    }

    /**
     * @brief 若目标页为固定版式页，将其全部图层内容绘制到指定图形上下文中。
     *
     * @param index 页面零基索引。
     * @param context 目标 `BookCanvas` 上下文。
     * @return 目标页包含固定版式内容并完成绘制时返回 `true`，否则返回 `false`。
     */
    package func drawFixedContent(onPage index: Int, in context: any BookCanvas) -> Bool {
        guard let fixed = pages[index].fixedDrawing else { return false }
        drawFixed(fixed, in: context)
        return true
    }

    package func fixedArtwork(onPage index: Int, fillsPaper: Bool, selection: Range<Int>?, highlights: [Highlight],
                              rubyMatch: EBookChapter.RubySearchMatch?) throws -> EBookPageArtwork {
        typealias ArtworkError = EBookPageArtwork.ArtworkError
        guard pages.indices.contains(index) else { throw EBookError.invalidIndex }
        let page = pages[index]
        guard page.table == nil, page.inlineTables.isEmpty,
              page.floatingImages.isEmpty, page.spanningImages.isEmpty, page.followingIllustration == nil,
              page.continuation == nil else { throw ArtworkError.unsupported }
        let bounds = Rect2D(origin: .zero, size: page.size)
        var builder = EBookPageArtwork.Builder()
        if fillsPaper { try builder.fill(EBookTypography.background(configuration.appearance.theme), in: bounds) }
        let paper: Rect2D
        if let fixed = page.fixedDrawing {
            paper = fixed.rect
            builder.commands.append(.save)
            try builder.clip(BookPath(rect: paper, transform: nil))
            builder.commands.append(.transform(fixed.transform))
            try builder.fill(RGBColor(gray: 1, alpha: 1), in: Rect2D(origin: .zero, size: fixed.page.size))
            try fixed.page.appendArtwork(to: &builder, pageTransform: fixed.transform, text: { address, output in
                guard let column = fixed.textLayers[address] else { return }
                try output.clip(BookPath(rect: column.bounds, transform: nil))
                for line in column.lines {
                    try Self.appendArtworkLine(line, baseline: line.baseline, scale: Size2D(width: 1, height: 1),
                                               builder: &output)
                }
            }) { reference, rect, svgElement, decodeSize, artwork in
                try appendArtworkImage(.init(reference: reference, rect: rect), to: &artwork,
                                       svgImageElement: svgElement, decodeSize: decodeSize)
            }
            builder.commands.append(.restore)
            func overlay(_ range: Range<Int>, color: RGBColor, underline: Bool, rounded: Bool) throws {
                guard range.lowerBound >= 0, range.upperBound <= chapter.text.length, !range.isEmpty else { return }
                for item in fixedSelection(range, columns: page.columns, drawing: fixed,
                                           rounded: rounded && !underline, coalescesSVG: !underline) {
                    guard !item.clip.isEmpty else { continue }
                    builder.commands.append(.save)
                    try builder.clip(BookPath(rect: item.clip, transform: nil))
                    if let path = item.pathClip { try builder.clip(path) }
                    builder.commands.append(.transform(item.transform))
                    let rect = underline ? underlineRect(item.rect, mode: writingMode) : item.rect
                    if let warp = item.warp {
                        let path = warp.outline(BookPath(rect: rect, transform: nil))
                        builder.commands.append(.fillPath(try EBookPageArtwork.Builder.ink(color), path.elements))
                    } else if item.radius > 0 {
                        try builder.fill(color, in: HighlightBand(rect: rect, radius: item.radius))
                    } else { try builder.fill(color, in: rect) }
                    builder.commands.append(.restore)
                }
            }
            for mark in highlights {
                try overlay(mark.range, color: mark.ink, underline: mark.style == .underline, rounded: mark.usesLineBands)
            }
            if let selection { try overlay(selection, color: LayoutDecoration.selectionInk, underline: false, rounded: true) }
            if let rubyMatch {
                for rect in rubySearchRects(for: rubyMatch, onPage: index) {
                    try builder.fill(LayoutDecoration.selectionInk, in: rect)
                }
            }
        } else if let image = page.image, chapter.isFixedPage {
            paper = image.rect
            try appendArtworkImage(image, to: &builder)
        } else {
            throw ArtworkError.unsupported
        }
        return try builder.finish(bounds: bounds, paper: paper)
    }

    private func appendArtworkImage(_ placement: ImagePlacement, to builder: inout EBookPageArtwork.Builder,
                                    followsTheme: Bool = true, svgImageElement: Bool = false,
                                    decodeSize: Double? = nil, svgAncestors: Set<String> = []) throws {
        try Task.checkCancellation()
        let reference = placement.reference
        let rect = placement.rect
        guard !rect.isEmpty, imageDimensions[reference] != .pending else { throw EBookPageArtwork.ArtworkError.unsupported }
        if package.isSVGImage(reference) {
            guard svgAncestors.count < 16, !svgAncestors.contains(reference.path) else {
                throw EBookPageArtwork.ArtworkError.unsupported
            }
            builder.commands.append(.save)
            try builder.clip(BookPath(rect: rect, transform: nil))
            builder.commands.append(.transform(.init(translationX: rect.minX, y: rect.minY)))
            if !svgImageElement, let scene = svgImages.sharedArtwork(for: reference, viewport: rect.size) {
                builder.commands.append(.svg(scene))
            } else {
                let nested = svgAncestors.union([reference.path])
                try svgImages.appendFlowArtwork(for: reference, viewport: rect.size, svgImageElement: svgImageElement,
                                                to: &builder) { image, frame, svgElement, size, artwork in
                    try appendArtworkImage(.init(reference: image, rect: frame), to: &artwork, followsTheme: false,
                                           svgImageElement: svgElement, decodeSize: size, svgAncestors: nested)
                }
            }
            builder.commands.append(.restore)
            return
        }
        let request = imageRequest(for: reference, in: rect, decodeSize: decodeSize, followsTheme: followsTheme, sampling: .auto)
        guard let (image, bytes) = imageCache.capture(request, in: package) else {
            try Task.checkCancellation()
            throw EBookError.missingResource
        }
        let id = try builder.image(image, request: request, prepared: bytes)
        builder.commands.append(.image(id, rect))
    }

    package func containsTableOrInlineArtwork(onPage index: Int) -> Bool {
        guard pages.indices.contains(index) else { return false }
        let page = pages[index]
        if page.table != nil || !page.inlineTables.isEmpty || page.image != nil || page.followingIllustration != nil
            || !page.floatingImages.isEmpty || !page.spanningImages.isEmpty || !flowBoxFragments(onPage: index).isEmpty {
            return true
        }
        guard text.hasInlineDrawings else { return false }
        return page.columns.contains { column in
            column.lines.contains { line in
                !text.attachments(in: line.layoutRange).isEmpty || !text.formulas(in: line.layoutRange).isEmpty
                    || !text.rubies(in: line.layoutRange).isEmpty
            }
        }
    }

    // Resolve interactive ink without mutating the shared layout or repaginating.
    private func linkPaints(on index: Int, state: EBookCSS.LinkState) throws -> [EBookHBText.LinkPaint] {
        guard state != .init(), let visible = logicalRange(onPage: index) else { return [] }
        let links = chapter.links(overlapping: visible).filter {
            $0.path == state.hoveredPath || $0.path == state.activePath ||
                $0.link.map(state.visited.contains) == true
        }
        guard !links.isEmpty else { return [] }
        let css = EBookCSS(chapter: chapter, publication: package, viewport: configuration.viewport)
        let interactive = css.interacting(state)
        let roots = Set(links.map(\.path))
        var result = [EBookHBText.LinkPaint]()
        var parents = [[Int]: (color: String?, underline: Bool?, visited: Bool)]()
        for element in chapter.elements where element.range.overlaps(visible) {
            let parent = parents[Array(element.path.dropLast())]
            guard roots.contains(element.path) || parent != nil else { continue }
            let values = interactive.declarations(for: element)
            let color = values["color"].flatMap { EBookCSSColor.resolve($0) == nil ? nil : $0 } ?? parent?.color
            var underline = parent?.underline
            if let decoration = values["text-decoration-line"] ?? values["text-decoration"] {
                underline = EBookCSS.words(in: decoration.lowercased()[...]).contains("underline")
            } else if element.name == "u" || element.name == "ins" {
                underline = true
            }
            let visited = parent?.visited ?? (element.link.map(state.visited.contains) == true)
            parents[element.path] = (color, underline, visited)
            let theme = configuration.appearance.theme
            let ink = (theme == .dark ? nil : EBookCSSColor.resolve(color)) ?? EBookTypography.linkColor(theme, visited: visited)
            let range = element.range.clamped(to: visible)
            let start = text.layoutOffset(forSource: range.lowerBound, affinity: .before)
            let end = text.layoutOffset(forSource: range.upperBound, affinity: .before)
            if start < end {
                result.append(.init(range: start..<end, ink: try EBookPageArtwork.Builder.ink(ink), underline: underline))
            }
        }
        return result
    }

    package func textArtwork(onPage index: Int, linkState: EBookCSS.LinkState = .init(), selection: Range<Int>?, highlights: [Highlight],
                             rubyMatch: EBookChapter.RubySearchMatch?, fillsPaper: Bool, pairedChapter: Bool,
                             tableContent region: GraphicsCore.Rect2D?, tableViewport: TableViewport?, screenTransform matrix: Affine2D, leafIndex: Int? = nil) throws
        -> (artwork: EBookPageArtwork, selectedRects: [Rect2D], highlightBoxes: [[Rect2D]]) {
        let tableContent = region
        let screenTransform = matrix
        try Task.checkCancellation()
        typealias ArtworkError = EBookPageArtwork.ArtworkError
        guard pages.indices.contains(index) else { throw EBookError.invalidIndex }
        let page = pages[index]
        let dedicated = page.table.map { table in
            TablePage(fragment: table.fragment, whole: table.whole, frame: tableContent ?? table.frame)
        }
        let tables = dedicated.map { [$0] } ?? page.inlineTables
        // Table cells already have positioned lines. A grid does not change the
        // chapter's writing mode or require a separate page rendering path.
        let verticalProse = writingMode != .horizontal
        let allowsVertical = verticalProse || page.table?.needsVerticalScroll == true
        guard !chapter.isFixedPage, page.fixedDrawing == nil,
              !page.columns.isEmpty || !tables.isEmpty || page.image != nil || page.followingIllustration != nil
                || !page.floatingImages.isEmpty || !page.spanningImages.isEmpty,
              page.continuation == nil || pairedChapter else { throw ArtworkError.unsupported }
        let bounds = tableContent ?? Rect2D(origin: .zero, size: page.size)
        var builder = EBookPageArtwork.Builder()
        // Continuation pages lack the figure itself. Keep its caption on the same
        // outline path across page breaks to preserve fractional glyph positions.
        let continuesCaption = page.continuedCaption != nil || (index > 0 && pages[index - 1].continuedCaption != nil)
        if !pairedChapter, !continuesCaption {
            builder.positionedRuns = [:]
        }
        if fillsPaper { try builder.fill(EBookTypography.background(configuration.appearance.theme), in: bounds) }
        // Preserve native stacking. Box edges are already split by the paginator.
        for fragment in flowBoxFragments(onPage: index) {
            if let background = fragment.background { try builder.fill(background, in: fragment.rect) }
            for (path, color) in fragment.borderPaints {
                builder.commands.append(.fillPath(try EBookPageArtwork.Builder.ink(color), path.elements))
            }
        }
        for table in tables { try appendTableGrid(table, viewport: tableViewport, to: &builder) }
        for image in page.floatingImages {
            try appendArtworkImage(.init(reference: image.reference, rect: image.rect), to: &builder)
        }
        func markupRects(_ range: Range<Int>, underline: Bool = false) -> [Rect2D] {
            guard range.lowerBound >= 0, range.upperBound <= chapter.text.length, !range.isEmpty else { return [] }
            if let table = dedicated {
                let viewport = tableViewport ?? table.viewport(at: 0)
                return tableSelectionRects(for: range, onPage: index, underline: underline)
                    .map(viewport.pageRect).filter { !$0.isEmpty }
            }
            return selectionRects(for: range, in: page.columns, underline: underline)
        }
        var highlightRects = [[Rect2D]]()
        for highlight in highlights {
            if highlight.usesLineBands, highlight.style != .underline {
                let bands = highlightBands(for: highlight.range, columns: page.columns, table: dedicated,
                                           viewport: tableViewport ?? dedicated?.viewport(at: 0))
                let background = highlight.markID == nil ? highlight.ink
                    : highlight.color.highlightBackground(theme: configuration.appearance.theme)
                for band in bands { try builder.fill(background, in: band) }
                highlightRects.append(bands.map(\.rect))
                continue
            }
            let rects = markupRects(highlight.range, underline: highlight.style == .underline)
            for rect in rects {
                if highlight.style == .underline {
                    let radius = min(rect.width, rect.height) / 2
                    try builder.fill(highlight.ink, in: HighlightBand(rect: rect, radius: radius))
                } else {
                    try builder.fill(highlight.ink, in: rect)
                }
            }
            highlightRects.append(rects)
        }
        let selectedRects = selection.map { markupRects($0) } ?? []
        for rect in selectedRects { try builder.fill(LayoutDecoration.selectionInk, in: rect) }
        let bodyStart = builder.commands.count
        let columns: [Column]
        if let table = dedicated {
            builder.commands.append(.save)
            try builder.clip(BookPath(rect: table.frame, transform: nil))
            let origin = tableViewport?.contentOrigin ?? table.frame.origin
            // Inline cells already appear in page.columns. Dedicated pages keep them in fragment coordinates.
            columns = table.fragment.cells.flatMap { cell in
                let frame = cell.rect.offsetBy(dx: origin.x, dy: origin.y)
                return cell.lines.map { Column(bounds: frame, lines: [$0.translated(x: origin.x, y: origin.y)]) }
            }
        } else {
            columns = leafIndex.map { [page.columns[$0]] } ?? page.columns
        }
        let hasInlineObjects = page.image != nil || page.followingIllustration != nil
            || !page.spanningImages.isEmpty || !page.floatingImages.isEmpty
        if let image = page.image { try appendArtworkImage(image, to: &builder) }
        let paints = try linkPaints(on: index, state: linkState)
        let ink = try appendColumns(columns, to: &builder, screenTransform: screenTransform,
                                    allowsVertical: allowsVertical, paints: paints)
        if dedicated != nil { builder.commands.append(.restore) }
        for image in page.spanningImages {
            try appendArtworkImage(.init(reference: image.reference, rect: image.rect), to: &builder)
        }
        if let image = page.followingIllustration { try appendArtworkImage(image.placement, to: &builder) }
        let body = EBookPageArtwork.Body(layoutScope: artworkScope, page: index, leaf: leafIndex, tableOnly: tableContent != nil,
                                         offset: tableViewport?.scrollOffset, range: bodyStart..<builder.commands.count,
                                         baselines: ink.baselines, columnInk: ink.columnInk)
        if let rubyMatch {
            for rect in rubySearchRects(for: rubyMatch, onPage: index) {
                let visible = tableViewport?.pageRect(rect) ?? rect
                if !visible.isEmpty { try builder.fill(LayoutDecoration.selectionInk, in: visible) }
            }
        }
        guard ink.hasContent || hasInlineObjects || !tables.isEmpty else { throw ArtworkError.unsupported }
        let artwork = try builder.finish(bounds: bounds, paper: bounds, fonts: nil, body: paints.isEmpty ? body : nil)
        return (artwork, selectedRects, highlightRects)
    }

    package func tableArtwork(_ table: EBookTableLayout.Fragment, crop: Rect2D, pixels: Affine2D) throws -> EBookPageArtwork {
        var builder = EBookPageArtwork.Builder()
        builder.positionedRuns = [:]
        try builder.fill(EBookTypography.background(configuration.appearance.theme), in: crop)
        let page = TablePage(fragment: table, whole: table, frame: crop)
        let viewport = TableViewport(frame: crop, contentOrigin: .zero, scrollOffset: 0)
        try appendTableGrid(page, viewport: viewport, to: &builder)
        let columns = table.cells.filter { $0.rect.intersects(crop) }.map { Column(bounds: $0.rect, lines: $0.lines) }
        _ = try appendColumns(columns, to: &builder, screenTransform: pixels, allowsVertical: true)
        return try builder.finish(bounds: crop, paper: crop)
    }

    package func formulaArtwork(_ item: EmbeddedFormula) throws -> EBookPageArtwork {
        let bounds = Rect2D(origin: .zero, size: item.size)
        var builder = EBookPageArtwork.Builder()
        try builder.fill(EBookTypography.background(configuration.appearance.theme), in: bounds)
        try appendFormula(item, scale: 1, to: &builder)
        return try builder.finish(bounds: bounds, paper: bounds)
    }

    private func appendFormula(_ item: EmbeddedFormula, scale: Double, to builder: inout EBookPageArtwork.Builder) throws {
        switch item.drawing {
        case .math(let math):
            try math.appendArtwork(to: &builder, baseline: Point2D(x: 0, y: item.ascent * scale), scale: scale)
        case .image(let reference):
            let size = Size2D(width: item.width * scale, height: item.size.height * scale)
            try appendArtworkImage(.init(reference: reference, rect: Rect2D(origin: .zero, size: size)),
                                   to: &builder, followsTheme: false)
        }
    }

    private func appendColumns(_ columns: [Column], to builder: inout EBookPageArtwork.Builder,
                               screenTransform: Affine2D, allowsVertical: Bool, paints: [EBookHBText.LinkPaint] = []) throws
        -> (hasContent: Bool, baselines: [Double], columnInk: [Range<Int>]) {
        typealias ArtworkError = EBookPageArtwork.ArtworkError
        let verticalProse = writingMode != .horizontal
        var hasHBText = false, hasInlineObjects = false
        var columnInk = [Range<Int>]()
        var baselines = [Double]()
        for column in columns {
            guard column.transform.isIdentity, column.clipInPage == nil, column.clipPathInPage == nil,
                  column.warp == nil else { throw ArtworkError.unsupported }
            builder.commands.append(.save)
            try builder.clip(BookPath(rect: column.bounds, transform: nil))
            // Orthogonal blocks occupy their own column. Match drawText's local orientation
            // without changing the chapter direction used for page order and scrolling.
            let columnMode = column.lines.first?.mode ?? writingMode
            if verticalProse, columnMode != writingMode && columnMode != .horizontal {
                throw ArtworkError.unsupported
            }
            let inkStart = builder.commands.count
            var inlineObjects: [(combined: [CombinedPlacement], rubies: [RubyPlacement],
                                 formulas: [FormulaPlacement], images: [ImagePlacement])] = []
            for row in column.lines {
                try Task.checkCancellation()
                let line = row.alignedForScreen(screenTransform)
                let vertical = line.mode != .horizontal
                baselines.append(vertical ? line.baseline.x : line.baseline.y)
                guard !vertical || allowsVertical, !verticalProse || line.mode == columnMode,
                      line.projection == nil else {
                    throw ArtworkError.unsupported
                }
                if text.hasInlineDrawings {
                    let marks = text.rubies(in: line.layoutRange)
                    let rubies = marks.isEmpty ? [] : rubyPlacements(on: line)
                    let groups = text.combinations(in: line.layoutRange)
                    let combined = groups.isEmpty ? [] : combinedPlacements(on: line)
                    guard vertical || groups.isEmpty,
                          marks.count == rubies.count, groups.count == combined.count else { throw ArtworkError.unsupported }
                    let formulas = formulaPlacements(on: line)
                    let attachments = text.attachments(in: line.layoutRange)
                    if !combined.isEmpty || !rubies.isEmpty || !formulas.isEmpty || !attachments.isEmpty {
                        let images = attachments.map { ImagePlacement(reference: $0.reference, rect: inlineImageRect($0, on: line)) }
                        inlineObjects.append((combined, rubies, formulas, images))
                    }
                }
                if let hb = line.hb {
                    try EBookHBText.paint(hb, at: line.baseline, paints: paints, bitmap: { pixels, rect in
                        try builder.strike(pixels, in: rect)
                    }, positioned: { blob, index, origin in
                        builder.position(blob, run: index, at: origin)
                    }) { path, ink in
                        builder.commands.append(.fillPath(ink, path))
                    }
                    hasHBText = true
                } else { throw ArtworkError.unsupported }
            }
            columnInk.append(inkStart..<builder.commands.count)
            // Match native column stacking: all text, then each line's combined text, ruby, formulas and pictures.
            for row in inlineObjects {
                for placement in row.combined {
                    try Task.checkCancellation()
                    let group = placement.item.group
                    // Preserve the independently fitted width and height of the upright horizontal cell.
                    try Self.appendArtworkLine(group.line, baseline: placement.baseline, scale: group.scale, builder: &builder)
                }
                for note in row.rubies {
                    try Task.checkCancellation()
                    try Self.appendArtworkLine(note.group.line, baseline: note.baseline,
                                               scale: Size2D(width: note.scale, height: note.scale), builder: &builder)
                }
                for placement in row.formulas {
                    let item = placement.item
                    builder.commands += [.save, .transform(placement.transform)]
                    try appendFormula(item, scale: item.pageScale, to: &builder)
                    builder.commands.append(.restore)
                }
                for image in row.images { try appendArtworkImage(image, to: &builder) }
            }
            hasInlineObjects = hasInlineObjects || !inlineObjects.isEmpty
            builder.commands.append(.restore)
        }
        return (hasHBText || hasInlineObjects, baselines, columnInk)
    }

    private func appendTableGrid(_ table: TablePage, viewport: TableViewport?, to builder: inout EBookPageArtwork.Builder) throws {
        let frame = table.frame
        let origin = viewport?.contentOrigin ?? frame.origin
        let visible = frame.offsetBy(dx: -origin.x, dy: -origin.y).insetBy(dx: -1, dy: -1)
        builder.commands.append(.save)
        try builder.clip(BookPath(rect: frame, transform: nil))
        builder.commands.append(.transform(.init(a: 1, b: 0, c: 0, d: 1, tx: origin.x, ty: origin.y)))
        try tableGridPaints(table.fragment, visible: visible) { paint in
            try Task.checkCancellation()
            switch paint {
            case .fill(let color, let rect):
                try builder.fill(color, in: rect)
            case .border(let color, let elements):
                builder.commands.append(.fillPath(try EBookPageArtwork.Builder.ink(color), elements))
            }
        }
        builder.commands.append(.restore)
    }

    private static func appendArtworkLine(_ row: Line, baseline: Point2D, scale: Size2D,
                                          builder: inout EBookPageArtwork.Builder) throws {
        typealias ArtworkError = EBookPageArtwork.ArtworkError
        if let hb = row.hb {
            let map = Affine2D(a: scale.width, b: 0, c: 0, d: scale.height, tx: baseline.x, ty: baseline.y)
            try EBookHBText.paint(hb, at: .init(x: 0, y: 0)) { path, ink in
                builder.commands.append(.fillPath(ink, path.placed(by: map)))
            }
            return
        }
        throw ArtworkError.unsupported
    }


    /**
     * @brief 绘制纯图页主图像或页面尾栏吸纳的后续独立插图。
     *
     * @param index 页面零基索引。
     * @param following 为 `true` 时绘制尾页吸纳的后续插图，为 `false` 时绘制纯图页主图像。
     * @param context 目标 `BookCanvas` 上下文。
     */
    package func drawPageImage(onPage index: Int, following: Bool, in context: any BookCanvas) {
        let page = pages[index]
        if let image = following ? page.followingIllustration?.placement : page.image {
            drawImage(image, in: context)
        }
    }

    /**
     * @brief 将指定插图资源绘制到给定的页面矩形区域内。
     *
     * @param reference 插图资源引用。
     * @param rect 目标绘制矩形。
     * @param context 目标 `BookCanvas` 上下文。
     */
    package func drawIllustration(_ reference: EBookReference, in rect: Rect2D, context: any BookCanvas) {
        drawImage(.init(reference: reference, rect: rect), in: context)
    }

    /**
     * @brief 绘制表格分片中与当前裁切区域相交的所有单元格文本、公式、注音与行内插图。
     *
     * @param fragment 待绘制的表格分片。
     * @param context 目标 `BookCanvas` 上下文。
     */
    package func drawTableText(_ fragment: EBookTableLayout.Fragment, in context: any BookCanvas, screen: Bool = false) {
        let visible = context.bookClip
        for cell in fragment.cells where cell.rect.intersects(visible) {
            for line in cell.lines {
                drawColumn(Column(bounds: cell.rect, lines: [line]), pageHeight: fragment.height, in: context, screen: screen)
            }
        }
    }

    /**
     * @brief 计算注音（Ruby）搜索命中范围在指定页面上的高亮包围矩形列表。
     *
     * @note 独立表格页返回表格局部内容坐标系下的矩形，与 `tableSelectionRects` 保持一致。
     * @param match 注音搜索命中描述（含目标元素路径、基准范围与注音内字符范围）。
     * @param index 页面零基索引。
     * @return 对应的非空高亮矩形数组。
     */
    public func rubySearchRects(for match: EBookChapter.RubySearchMatch, onPage index: Int) -> [Rect2D] {
        guard pages.indices.contains(index) else { return [] }
        let page = pages[index]
        let columns = page.table.map { table in
            table.fragment.cells.filter { !$0.repeatHeading && $0.source.range.overlaps(match.base) }
                .map { Column(bounds: $0.rect, lines: $0.lines) }
        } ?? page.columns
        return columns.flatMap { column in
            let fixed = page.fixedDrawing?.transform ?? .identity
            let transform = column.transform.concatenating(fixed)
            let clip = column.clipInPage.map { $0.applying(fixed) } ?? page.fixedDrawing?.rect
            return column.lines.flatMap { line in
                rubyPlacements(on: line).filter { $0.group.source.path == match.path }.flatMap { note in
                    rubySearchRects(for: match.range, in: note, mode: line.mode)
                        .map { $0.intersection(column.bounds) }
                        .filter { !$0.isEmpty }
                        .map { $0.applying(transform) }
                        .map { rect in clip.map { rect.intersection($0) } ?? rect }
                        .filter { !$0.isEmpty }
                }
            }
        }
    }

    struct FlowBoxFragment {
        let rect: Rect2D
        let background: RGBColor?
        let borders: [EBookBoxBorder.Side: EBookBoxBorder]

        var borderPaints: [(path: BookPath, color: RGBColor)] {
            let corners = EBookBoxCorners(horizontal: [0, 0, 0, 0], vertical: [0, 0, 0, 0], size: rect.size)
            return EBookBoxBorder.paints(for: borders, in: rect, corners: corners)
        }
    }

    func flowBoxFragments(onPage index: Int) -> [FlowBoxFragment] {
        guard !text.boxes.isEmpty, pages.indices.contains(index) else { return [] }
        let page = pages[index]
        return text.boxes.filter { $0.range.overlaps(page.layoutRange) }.flatMap { box in
            page.columns.compactMap { column in
                guard let first = column.lines.first, let last = column.lines.last,
                      box.range.overlaps(first.layoutRange.lowerBound..<last.layoutRange.upperBound),
                      let start = column.lines.first(where: { $0.layoutRange.overlaps(box.range) }),
                      let end = column.lines.last(where: { $0.layoutRange.overlaps(box.range) }) else { return nil }
                let opens = start.layoutRange.contains(box.range.lowerBound)
                let closes = end.layoutRange.upperBound >= box.range.upperBound
                let top = opens ? start.bounds.minY + box.style.margin.top : column.bounds.minY
                let bottom = closes ? end.bounds.maxY - box.style.margin.bottom : column.bounds.maxY
                let rect = Rect2D(x: column.bounds.minX + box.style.left, y: top,
                                  width: max(0, column.bounds.width - box.style.left - box.style.right),
                                  height: max(0, bottom - top)).intersection(column.bounds)
                guard !rect.isEmpty else { return nil }
                var borders = box.style.borders
                if !opens { borders.removeValue(forKey: .top) }
                if !closes { borders.removeValue(forKey: .bottom) }
                return FlowBoxFragment(rect: rect, background: box.style.background, borders: borders)
            }
        }
    }

    package func drawFlowBoxes(onPage index: Int, in context: any BookCanvas) {
        for fragment in flowBoxFragments(onPage: index) {
            if let background = fragment.background {
                context.setFillColor(background)
                context.fill(fragment.rect)
            }
            for (path, color) in fragment.borderPaints {
                context.setFillColor(color)
                context.addPath(path)
                context.fillPath()
            }
        }
    }

    /**
     * @brief 绘制单个文本栏的正文以及该栏内全部内联元素（纵中横、注音、数学公式与行内插图）。
     *
     * @param column 待绘制的文本栏。
     * @param pageHeight 所属页面或表格分片的高度（用于 绘制 Y 轴翻转）。
     * @param context 目标 `BookCanvas` 上下文。
     */
    package func drawColumn(_ column: Column, pageHeight: Double, in context: any BookCanvas, screen: Bool = false) {
        let pixels = screen ? context.bookMatrix : nil
        drawText(column, pageHeight: pageHeight, in: context, screenTransform: pixels)
        guard text.hasInlineDrawings else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: column.bounds)
        for row in column.lines {
            let line = row.alignedForScreen(pixels)
            for placement in combinedPlacements(on: line) { drawCombinedText(placement, in: context) }
            for note in rubyPlacements(on: line) { drawRuby(note, mode: line.mode, in: context) }
            for placement in formulaPlacements(on: line) {
                context.saveGState()
                context.concatenate(placement.transform)
                drawFormulaFragment(placement.item, in: context, scale: placement.item.pageScale)
                context.restoreGState()
            }
            for attachment in text.attachments(in: line.layoutRange) {
                let rect = inlineImageRect(attachment, on: line)
                drawImage(.init(reference: attachment.reference, rect: rect), in: context)
            }
        }
    }

    /**
     * @brief 计算行内附着插图在指定排版行中的绘制与命中矩形。
     *
     * @param attachment 行内插图附件记录。
     * @param line 所在排版行。
     * @return 栏局部坐标系下的图像矩形。
     */
    private func inlineImageRect(_ attachment: EBookLayoutText.Attachment, on line: Line) -> Rect2D {
        let a = line.inlineOffset(at: attachment.layoutOffset) ?? 0
        let b = line.inlineOffset(at: attachment.layoutOffset + 1, affinity: .before) ?? a
        let inline = min(a, b)
        let origin = line.mode == .horizontal
            ? Point2D(x: line.baseline.x + inline, y: line.baseline.y - attachment.size.height)
            : Point2D(x: line.baseline.x, y: line.baseline.y + inline)
        return Rect2D(origin: origin, size: attachment.size)
    }

    /**
     * @brief 对页面坐标点执行嵌入式数学公式命中测试（包含行内表格、流式正文与固定版式文本层）。
     *
     * @param point 页面坐标系下的测试点。
     * @param index 页面零基索引。
     * @return 命中的 `EmbeddedFormula`；未命中公式时返回 `nil`。
     */
    public func formula(at point: Point2D, onPage index: Int) -> EmbeddedFormula? {
        guard pages.indices.contains(index) else { return nil }
        let page = pages[index]
        if let table = page.inlineTables.first(where: { $0.frame.contains(point) }) {
            return tableFormula(at: Point2D(x: point.x - table.frame.minX, y: point.y - table.frame.minY),
                                in: table.fragment)
        }
        if let fixed = page.fixedDrawing, !fixed.rect.contains(point) { return nil }
        let point = page.fixedDrawing.map { point.applying($0.transform.inverted()) } ?? point
        let columns = page.fixedDrawing == nil ? page.columns : Array(page.columns.reversed())
        for column in columns where column.admits(point) {
            let point = column.warp?.sourcePoint(at: point) ?? point.applying(column.transform.inverted())
            guard column.bounds.contains(point) else { continue }
            for line in column.lines where line.bounds.contains(point) {
                if let item = formulaPlacements(on: line).first(where: { $0.rect.contains(point) })?.item { return item }
            }
        }
        return nil
    }

    /**
     * @brief 列出指定页面上因页面尺寸受限而被缩小、支持点开放大查看的全部数学公式。
     *
     * @param index 页面零基索引。
     * @return 可放大查看的 `EmbeddedFormula` 列表。
     */
    public func expandableFormulas(onPage index: Int) -> [EmbeddedFormula] {
        guard pages.indices.contains(index) else { return [] }
        if let table = pages[index].table {
            return table.fragment.readingRanges.flatMap { text.formulas(in: $0) }.filter(\.canExpand)
        }
        let page = pages[index]
        return text.formulas(in: page.layoutRange).filter {
            $0.canExpand && (page.fixedDrawing == nil || !selectionRects(for: $0.formula.range, onPage: index).isEmpty)
        }
    }

    /**
     * @brief 计算指定排版行内所有嵌入式数学公式的实际绘制与命中矩形。
     *
     * @param line 目标排版行。
     * @return 该行内的 `FormulaPlacement` 数组。
     */
    private func formulaPlacements(on line: Line) -> [FormulaPlacement] {
        text.formulas(in: line.layoutRange).compactMap { item in
            guard let a = line.inlineOffset(at: item.layoutOffset),
                  let b = line.inlineOffset(at: item.layoutOffset + 1, affinity: .before),
                  a.isFinite, b.isFinite else { return nil }
            let start = min(a, b)
            let scale = item.pageScale
            let rect: Rect2D
            if line.mode == .horizontal {
                rect = Rect2D(x: line.baseline.x + start, y: line.baseline.y - item.ascent * scale,
                              width: item.width * scale, height: item.size.height * scale)
            } else {
                rect = Rect2D(x: line.baseline.x - item.descent * scale, y: line.baseline.y + start,
                              width: item.size.height * scale, height: item.width * scale)
            }
            return FormulaPlacement(item: item, rect: rect, vertical: line.mode != .horizontal)
        }
    }

    /**
     * @brief 按指定缩放比例绘制单个嵌入式公式（原生数学矢量或回退图像），坐标原点位于公式外框左上角。
     *
     * @param item 待绘制的嵌入式公式模型。
     * @param context 已平移旋转就绪的目标 `BookCanvas` 上下文。
     * @param scale 绘制缩放因子。
     */
    package func drawFormulaFragment(_ item: EmbeddedFormula, in context: any BookCanvas, scale: Double) {
        switch item.drawing {
        case .math(let math): math.draw(in: context, baseline: Point2D(x: 0, y: item.ascent * scale), scale: scale)
        case .image(let reference):
            let size = Size2D(width: item.width * scale, height: item.size.height * scale)
            drawImage(.init(reference: reference, rect: Rect2D(origin: .zero, size: size)), in: context, followsTheme: false)
        }
    }

    /**
     * @brief 填充固定版式白纸底色并按作者图层顺序渲染文本层与图像层。
     *
     * @param fixed 固定版式绘制上下文。
     * @param context 目标 `BookCanvas` 上下文。
     */
    private func drawFixed(_ fixed: FixedDrawing, in context: any BookCanvas) {
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: fixed.rect)
        context.concatenate(fixed.transform)
        context.setFillColor(RGBColor(gray: 1, alpha: 1))
        context.fill(Rect2D(origin: .zero, size: fixed.page.size))
        fixed.page.draw(in: context, scale: fixed.scale) { address, _, _, _, context in
            if let column = fixed.textLayers[address] { self.drawColumn(column, pageHeight: fixed.page.size.height, in: context) }
        } drawImage: { reference, rect, context, decodeSize, svgImageElement, sampling in
            self.drawImage(.init(reference: reference, rect: rect), in: context,
                           decodeSize: decodeSize, svgImageElement: svgImageElement, sampling: sampling)
        }
    }

    /**
     * @brief 计算指定排版行中所有注音（Ruby）相对于其基准文字的居中定位、边界框与压缩缩放比例。
     *
     * @param line 目标排版行。
     * @return 该行内的 `RubyPlacement` 数组。
     */
    private func rubyPlacements(on line: Line) -> [RubyPlacement] {
        text.rubies(in: line.layoutRange).compactMap { mark in
            let group = mark.group
            let start = text.layoutOffset(forSource: group.base.lowerBound, affinity: .after)
            let end = min(line.layoutRange.upperBound, text.layoutOffset(forSource: group.base.upperBound, affinity: .before))
            guard start < end, start >= line.layoutRange.lowerBound else { return nil }
            guard let a = line.inlineOffset(at: start), let b = line.inlineOffset(at: end, affinity: .before),
                  a.isFinite, b.isFinite else { return nil }
            var ascent: Double = 0
            var descent: Double = 0
            let width: Double
            if let hb = group.line.hb {
                width = hb.advance
                ascent = line.mode == .horizontal ? hb.ascent : hb.descent
                descent = line.mode == .horizontal ? hb.descent : hb.ascent
            } else { return nil }
            guard width.isFinite, width > 0 else { return nil }
            let scale = min(1, max(0.55, abs(b - a) / width))
            let along = (a + b - width * scale) / 2
            let separation = group.baseAscent + (descent + 1) * scale
            if line.mode == .horizontal {
                let baseline = Point2D(x: line.baseline.x + along, y: line.baseline.y - separation)
                let bounds = Rect2D(x: baseline.x, y: baseline.y - ascent * scale, width: width * scale, height: (ascent + descent) * scale)
                return RubyPlacement(group: group, baseline: baseline, bounds: bounds, scale: scale)
            }
            let baseline = Point2D(x: line.baseline.x + separation, y: line.baseline.y + along)
            let bounds = Rect2D(x: baseline.x - descent * scale, y: baseline.y, width: (ascent + descent) * scale, height: width * scale)
            return RubyPlacement(group: group, baseline: baseline, bounds: bounds, scale: scale)
        }
    }

    /**
     * @brief 计算单个注音布局内指定字符子范围对应的高亮矩形列表。
     *
     * @param range 注音字符串内的 UTF-16 范围。
     * @param note 注音定位与缩放信息。
     * @param mode 所在行的书写方向模式。
     * @return 栏局部坐标系下的注音高亮矩形数组。
     */
    private func rubySearchRects(for range: Range<Int>, in note: RubyPlacement, mode: EBookWritingMode) -> [Rect2D] {
        let row = note.group.line
        guard let a = row.inlineOffset(at: range.lowerBound),
              let b = row.inlineOffset(at: range.upperBound, affinity: .before) else { return [] }
        let offset = min(a, b) * note.scale, width = abs(b - a) * note.scale
        return mode == .horizontal
            ? [Rect2D(x: note.baseline.x + offset, y: note.bounds.minY, width: width, height: note.bounds.height)]
            : [Rect2D(x: note.bounds.minX, y: note.baseline.y + offset, width: note.bounds.width, height: width)]
    }

    /**
     * @brief 计算竖排版行内所有纵中横（Tate-chu-yoko）组合文本的方框放置信息。
     *
     * @param line 目标排版行。
     * @return 该行内的 `CombinedPlacement` 数组。
     */
    private func combinedPlacements(on line: Line) -> [CombinedPlacement] {
        text.combinations(in: line.layoutRange).compactMap { item in
            guard let a = line.inlineOffset(at: item.layoutOffset),
                  let b = line.inlineOffset(at: item.layoutOffset + 1, affinity: .before),
                  a.isFinite, b.isFinite else { return nil }
            let rect = Rect2D(x: line.baseline.x - item.group.descent, y: line.baseline.y + min(a, b),
                              width: item.group.em, height: item.group.em)
            return CombinedPlacement(item: item, rect: rect)
        }
    }

    /**
     * @brief 计算逻辑文本选区与单个纵中横组合文本重叠部分的可视化选区矩形。
     *
     * @param selection 章节逻辑文本 UTF-16 范围。
     * @param placement 纵中横放置信息。
     * @return 重叠范围对应的选区矩形列表。
     */
    private func combinedSelection(_ selection: Range<Int>, in placement: CombinedPlacement) -> [Rect2D] {
        let group = placement.item.group
        let overlap = group.source.clamped(to: selection)
        if overlap == group.source { return [placement.rect] }
        let lower = overlap.lowerBound - group.source.lowerBound
        let upper = overlap.upperBound - group.source.lowerBound
        guard let a = group.line.inlineOffset(at: lower),
              let b = group.line.inlineOffset(at: upper, affinity: .before) else { return [] }
        let left = placement.x(at: min(a, b)), right = placement.x(at: max(a, b))
        return [Rect2D(x: left, y: placement.rect.minY, width: right - left, height: placement.rect.height)
                .intersection(placement.rect)]
    }

    /**
     * @brief 在图形上下文中按纵中横的横向压缩比例绘制组合文本行。
     *
     * @param placement 纵中横定位信息。
     * @param context 目标 `BookCanvas` 上下文。
     */
    private func drawCombinedText(_ placement: CombinedPlacement, in context: any BookCanvas) {
        let group = placement.item.group
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: placement.baseline.x, y: placement.baseline.y)
        context.scaleBy(x: group.scale.width, y: group.scale.height)
        if let hb = group.line.hb { EBookHBText.draw(hb, at: .zero, in: context) }
    }

    /**
     * @brief 在图形上下文中按基线位置、缩放比例及书写方向绘制单个注音（Ruby）。
     *
     * @param note 注音定位与缩放信息。
     * @param mode 所在行的书写方向模式。
     * @param context 目标 `BookCanvas` 上下文。
     */
    private func drawRuby(_ note: RubyPlacement, mode: EBookWritingMode, in context: any BookCanvas) {
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: note.baseline.x, y: note.baseline.y)
        context.scaleBy(x: note.scale, y: note.scale)
        if let hb = note.group.line.hb { EBookHBText.draw(hb, at: .zero, in: context) }
    }

    /**
     * @brief 逐行绘制文本栏中的字形。
     *
     * @param column 待绘制的文本栏。
     * @param pageHeight 所属页面或表格分片的高度。
     * @param context 目标 `BookCanvas` 上下文。
     */
    private func drawText(_ column: Column, pageHeight: Double, in context: any BookCanvas, screenTransform: Affine2D?) {
        if column.lines.first?.hb != nil {
            context.saveGState()
            defer { context.restoreGState() }
            context.clip(to: column.bounds)
            for line in column.lines {
                guard let hb = line.hb else { continue }
                EBookHBText.draw(hb, at: line.alignedForScreen(screenTransform).baseline, in: context)
            }
            return
        }
    }

    /**
     * @brief 绘制单个插图（自动分派 SVG 矢量绘制或带缓存的位图解码绘制，并按纸张主题去白底）。
     *
     * @param placement 插图资源引用与目标绘制矩形。
     * @param context 目标 `BookCanvas` 上下文。
     * @param decodeSize 可选的显式解码参考边长；为 `nil` 时取目标矩形长边。
     * @param followsTheme 是否随纸张主题执行白底透明化处理，默认为 `true`。
     * @param svgImageElement 是否处于 SVG `<image>` 元素语义下绘制，默认为 `false`。
     * @param sampling 位图采样与插值策略，默认为 `.auto`。
     */
    private func drawImage(_ placement: ImagePlacement, in context: any BookCanvas, decodeSize: Double? = nil,
                           followsTheme: Bool = true, svgImageElement: Bool = false,
                           sampling: EBookImageSampling = .auto) {
        guard imageDimensions[placement.reference] != .pending else { return }
        if package.isSVGImage(placement.reference) {
            svgImages.draw(placement.reference, in: placement.rect, context: context, svgImageElement: svgImageElement)
            return
        }
        let request = imageRequest(for: placement.reference, in: placement.rect, decodeSize: decodeSize,
                                   followsTheme: followsTheme, sampling: sampling)
        guard let image = imageCache.image(request, in: package) else { return }
        sampling.draw(image, in: placement.rect, context: context)
    }

    private func imageRequest(for reference: EBookReference, in rect: Rect2D, decodeSize: Double?,
                              followsTheme: Bool, sampling: EBookImageSampling) -> EBookDecodedImages.Request {
        let length = decodeSize ?? max(rect.width, rect.height)
        let maxSize = sampling.preservesSourcePixels ? 4096 : Int(min(4096, max(1, (length * 3).rounded(.up))))
        let removesWhite = followsTheme && !chapter.fixedMarkup && configuration.appearance.theme == .paper
        return EBookDecodedImages.Request(reference: reference, maxSize: maxSize, removesWhite: removesWhite)
    }

    /**
     * @brief 收集指定页面（及尾页续排首页）上所有需要提前解码缓存的非 SVG 光栅插图请求。
     *
     * @param index 页面零基索引。
     * @return 供后台预热 `EBookDecodedImages` 使用的解码请求数组。
     */
    public func illustrationsToDecode(onPage index: Int) -> [EBookDecodedImages.Request] {
        guard pages.indices.contains(index) else { return [] }
        let page = pages[index]
        var illustrations = page.floatingImages.map { ImagePlacement(reference: $0.reference, rect: $0.rect) }
        illustrations += page.spanningImages.map { ImagePlacement(reference: $0.reference, rect: $0.rect) }
        if let image = page.image { illustrations.append(image) }
        if let following = page.followingIllustration { illustrations.append(following.placement) }
        for column in page.columns {
            for line in column.lines {
                illustrations += text.attachments(in: line.layoutRange).map {
                    .init(reference: $0.reference, rect: inlineImageRect($0, on: line))
                }
            }
        }
        let requests = illustrations.filter { !package.isSVGImage($0.reference) }.map { item in
            let size = Int(min(4096, max(1, (max(item.rect.width, item.rect.height) * 3).rounded(.up))))
            return EBookDecodedImages.Request(reference: item.reference, maxSize: size,
                                                   removesWhite: !chapter.fixedMarkup && configuration.appearance.theme == .paper)
        }
        return requests + (page.continuation?.layout.illustrationsToDecode(onPage: 0) ?? [])
    }

    /**
     * @brief 将落在组合字符序列内部的 UTF-16 偏移按亲和方向对齐到合法的字符簇边界。
     *
     * @param offset 待对齐的章节逻辑文本偏移。
     * @param affinity 对齐方向（`.before` 向前取起始边界，`.after` 向后取结束边界）。
     * @return 对齐后的字符簇边界偏移。
     */
    private func scalarBoundary(_ offset: Int, affinity: TextAffinity) -> Int {
        guard offset > 0, offset < chapter.text.length else { return offset }
        let characters = chapter.text.string as NSString
        let cluster = characters.rangeOfComposedCharacterSequence(at: offset)
        guard offset != cluster.location else { return offset }
        return affinity == .before ? cluster.location : NSMaxRange(cluster)
    }

    /**
     * @brief 将栏局部坐标点投影到排版行基线沿书写方向的一维坐标轴上。
     *
     * @param point 栏局部坐标系下的点。
     * @param line 目标排版行。
     * @return 相对行基线的沿行方向坐标（横排取 X 差值，竖排取 Y 差值）。
     */
    private func inlineCoordinate(_ point: Point2D, on line: Line) -> Double {
        line.mode == .horizontal ? point.x - line.baseline.x : point.y - line.baseline.y
    }

    /**
     * @brief 根据沿行方向的起点、长度及可选垂直覆盖带，在指定排版行上构造选区矩形。
     *
     * @param line 目标排版行。
     * @param start 相对行基线的沿行起始偏移。
     * @param length 沿行方向的长度。
     * @param band 可选的垂直选区覆盖带；为 `nil` 时沿用整行边界。
     * @return 栏局部坐标系下的选区矩形。
     */
    private func inlineRect(on line: Line, start: Double, length: Double, band: ClosedRange<Double>?) -> Rect2D {
        if line.mode == .horizontal {
            let top = band.map { line.baseline.y - $0.upperBound } ?? line.bounds.minY
            let bottom = band.map { line.baseline.y - $0.lowerBound } ?? line.bounds.maxY
            return Rect2D(x: line.baseline.x + start, y: top, width: length, height: bottom - top)
        }
        let left = band.map { line.baseline.x + $0.lowerBound } ?? line.bounds.minX
        let right = band.map { line.baseline.x + $0.upperBound } ?? line.bounds.maxX
        return Rect2D(x: left, y: line.baseline.y + start, width: right - left, height: length)
    }

    /**
     * @brief 比较双向文本字符边界处主次光标偏移与目标坐标的距离，判定光标亲和方向。
     *
     * @param line 目标 HarfBuzz 行。
     * @param offset 行内局部字符索引。
     * @param value 目标沿行坐标值。
     * @return 更贴近主偏移时返回 `.after`，否则返回 `.before`。
     */
    private static func caretAffinity(on row: Line, at offset: Int, to value: Double) -> TextAffinity {
        return .after
    }

    /**
     * @brief 根据排版配置的视口尺寸、页边距与分栏模式计算页面各文本栏的矩形区域。
     *
     * @param configuration 排版配置。
     * @param rightToLeft 出版物翻页阅读方向是否为从右到左（双栏时右栏在前）。
     * @return 按阅读先后顺序排列的栏位矩形数组（单栏 1 个，双栏 2 个）。
     */
    private static func columnBounds(_ configuration: Configuration, rightToLeft: Bool) -> [Rect2D] {
        let viewport = configuration.viewport
        let margin = configuration.margin
        let inner = Rect2D(origin: .zero, size: viewport).insetBy(dx: margin, dy: margin)
        guard configuration.columnCount == 2 else { return [inner] }
        let gutter = margin * 0.90
        let width = (inner.width - gutter) / 2
        let left = Rect2D(x: inner.minX, y: inner.minY, width: width, height: inner.height)
        let right = Rect2D(x: inner.midX + gutter / 2, y: inner.minY, width: width, height: inner.height)
        return rightToLeft ? [right, left] : [left, right]
    }

    /**
     * @brief 对包含一个或多个表格的流式文本范围执行分页排布，支持行内小表格混排与跨页独立大表格切片。
     *
     * @param tables 章节中解析出的表格模型列表。
     * @param chapter 所属章节模型。
     * @param text 章节排版文本对象。
     * @param css 章节 CSS 样式表。
     * @param bounds 页面各栏位矩形列表。
     * @param mode 主导书写方向模式。
     * @param axes 各表格 DOM 路径对应的表格书写轴配置。
     * @param viewport 目标页面视口尺寸。
     * @param chapterRange 本次待分页的排版字符串范围。
     * @param fitColumn 是否尽量收窄表格以适应栏宽。横排连续模式保留指定宽度，能放下的表格仍随正文排入。
     * @param continuedCaption 若承接上一页未排完的跨栏图注，传入其结束偏移。
     * @return 生成的页面数组。
     * @throws PublicationReadError 排版超限或任务取消时抛出。
     */
    private static func paginate(_ tables: [EBookTable], in chapter: EBookChapter, text: EBookLayoutText,
                                 css: EBookCSS, bounds: [Rect2D], mode: EBookWritingMode,
                                 axes: [[Int]: EBookTableAxes], viewport: Size2D, range chapterRange: Range<Int>,
                                 fitColumn: Bool, openingLeaf: Rect2D?, continuedCaption: Int?) throws -> [Page] {
        var pages: [Page] = []
        let start = chapterRange.lowerBound
        var offset = start
        let string = text.attributed.string as NSString

        // Only the opening fragment shares the previous chapter's spread.
        var firstSlot: Rect2D { pages.isEmpty ? openingLeaf ?? bounds[0] : bounds[0] }
        var lastBounds: [Rect2D] {
            if pages.count == 1, let openingLeaf { return [openingLeaf] }
            return bounds
        }

        func appendText(endingAt end: Int) throws {
            guard offset < end, !string.substring(with: NSRange(offset..<end)).allSatisfy(\.isWhitespace) else { return }
            let usesMixedModes = text.horizontalBlocks.contains { $0.range.overlaps(offset..<end) }
            if pages.isEmpty, let openingLeaf, !usesMixedModes,
               let opening = try openingPage(text, in: openingLeaf, viewport: viewport, mode: mode, before: end) {
                pages.append(opening)
                offset = opening.layoutRange.upperBound
            }
            if let index = pages.indices.last, !pages[index].inlineTables.isEmpty, !usesMixedModes,
               text.nextSpan(in: offset..<end) == nil {
                let available = remainingTableColumns(in: pages[index], bounds: lastBounds, mode: mode)
                let fitted = try fillColumns(layoutText: text,
                                             range: offset..<end, bounds: available, mode: mode,
                                             pageHeight: viewport.height, allowClippedLine: false)
                if fitted.end > offset {
                    pages[index].columns += fitted.columns
                    pages[index].floatingImages += fitted.floats
                    pages[index].layoutRange = pages[index].layoutRange.lowerBound..<fitted.end
                    offset = fitted.end
                }
            }
            if offset < end {
                if usesMixedModes {
                    pages += try paginateMixedWritingModes(text, bounds: bounds, mode: mode, viewport: viewport, range: offset..<end,
                                                          openingLeaf: pages.isEmpty ? openingLeaf : nil)
                } else {
                    pages += try paginate(text, bounds: bounds, mode: mode, viewport: viewport, range: offset..<end,
                                          continuedCaption: offset == start ? continuedCaption : nil)
                }
            }
        }

        func position(in slot: Rect2D, width: Double) -> Point2D {
            Point2D(x: mode == .verticalRightToLeft ? slot.maxX - width : slot.minX, y: slot.minY)
        }

        func appendInline(_ fragment: EBookTableLayout.Fragment, range: Range<Int>) {
            // Follow the previous text in the current column before advancing to the next.
            if let index = pages.indices.last, pages[index].table == nil, pages[index].continuedCaption == nil,
               let slot = remainingTableColumns(in: pages[index], bounds: lastBounds, mode: mode)
                .first(where: { fragment.height <= $0.height && fragment.width <= $0.width + 0.5 }) {
                placeInlineTable(fragment, at: position(in: slot, width: fragment.width), on: &pages[index])
                pages[index].layoutRange = pages[index].layoutRange.lowerBound..<range.upperBound
            } else {
                var page = Page(size: viewport, columns: [], layoutRange: range)
                placeInlineTable(fragment, at: position(in: firstSlot, width: fragment.width), on: &page)
                pages.append(page)
            }
        }

        for table in tables {
            let range = text.inclusiveLayoutRange(table.element.range)
            if range.lowerBound >= chapterRange.upperBound { break }
            guard !range.isEmpty, range.upperBound > offset else { continue }
            try appendText(endingAt: range.lowerBound)
            let slot = bounds[0]
            let tableAxes = axes[table.element.path] ?? EBookTableAxes(mode: mode, rightToLeft: false)
            let capacity = tableAxes.transpose(slot.size)
            let layout = try EBookTableLayout(table: table, text: text.attributed, chapter: chapter, css: css,
                                                  width: capacity.width, fitColumn: fitColumn, axes: tableAxes, hb: text.hb,
                                                  layoutRange: text.inclusiveLayoutRange)
            let whole = layout.whole
            if whole.width <= slot.width + 0.5, whole.height <= slot.height {
                appendInline(whole, range: range)
                offset = range.upperBound
                continue
            }
            for fragment in try layout.fragments(height: capacity.height) {
                let visible = Size2D(width: min(fragment.width, slot.width), height: min(fragment.height, slot.height))
                let rect = Rect2D(origin: position(in: firstSlot, width: visible.width), size: visible)
                pages.append(Page(size: viewport, columns: [], layoutRange: range,
                                  table: TablePage(fragment: fragment, whole: whole, frame: rect)))
            }
            offset = range.upperBound
        }
        try appendText(endingAt: chapterRange.upperBound)
        return pages
    }

    /**
     * @brief 计算指定页面中尚未被正文行、插图或行内表格占满的剩余可用栏位矩形列表。
     *
     * @param page 目标页面模型。
     * @param bounds 页面标准栏位矩形数组。
     * @param mode 当前书写方向模式，默认为 `.horizontal`。
     * @return 自最后一个已使用栏位起按顺序排列的剩余可用矩形列表。
     */
    private static func remainingTableColumns(in page: Page, bounds: [Rect2D], mode: EBookWritingMode = .horizontal) -> [Rect2D] {
        var content = page.columns.flatMap { $0.lines.map(\.bounds) }
            + page.floatingImages.flatMap { [$0.exclusion, $0.rect] } + page.spanningImages.map(\.rect) + page.inlineTables.map(\.frame)
        if let image = page.followingIllustration { content.append(image.placement.rect) }
        let ends = bounds.map { slot -> Double? in
            let used = content.lazy.filter { $0.intersects(slot) }
            switch mode {
            case .horizontal: return used.map(\.maxY).max()
            case .verticalRightToLeft: return used.map(\.minX).min()
            case .verticalLeftToRight: return used.map(\.maxX).max()
            }
        }
        let first = ends.lastIndex { $0 != nil } ?? bounds.startIndex
        return bounds.indices.dropFirst(first).compactMap { index in
            let slot = bounds[index]
            switch mode {
            case .horizontal:
                let top = ends[index].map { $0 + 8 } ?? slot.minY
                return top < slot.maxY ? Rect2D(x: slot.minX, y: top, width: slot.width, height: slot.maxY - top) : nil
            case .verticalRightToLeft:
                let right = ends[index].map { $0 - 8 } ?? slot.maxX
                return right > slot.minX ? Rect2D(x: slot.minX, y: slot.minY, width: right - slot.minX, height: slot.height) : nil
            case .verticalLeftToRight:
                let left = ends[index].map { $0 + 8 } ?? slot.minX
                return left < slot.maxX ? Rect2D(x: left, y: slot.minY, width: slot.maxX - left, height: slot.height) : nil
            }
        }
    }

    /**
     * @brief 若紧随当前章的下一线性章节为独立插图页且当前尾页存在足够剩余栏位，则将该插图吸纳绘制于当前尾页。
     *
     * @param page 当前章节最后一页（原地写入 `followingIllustration`）。
     * @param chapter 当前章节模型。
     * @param package 所属出版物对象。
     * @param configuration 当前排版配置。
     * @param bounds 页面标准栏位矩形数组。
     */
    private static func appendFollowingIllustration(to page: inout Page, after chapter: EBookChapter,
                                                     in package: any LayoutPublication, configuration: Configuration, bounds: [Rect2D]) {
        guard chapter.text.length > 0, page.table == nil, page.continuedCaption == nil,
              page.followingIllustration == nil, let flowBook = package as? any ChapterFlowPublication,
              let section = flowBook.spine.indices.dropFirst(chapter.spineIndex + 1).first(where: { flowBook.spine[$0].isLinear }),
              configuration.canJoinPreviousPage(section),
              let following = try? flowBook.chapter(at: section), let element = following.standaloneIllustration,
              let reference = element.image, let original = try? imageSize(reference, in: flowBook) else { return }
        let css = EBookCSS(chapter: following, publication: flowBook, viewport: .init(width: configuration.viewport.width, height: configuration.viewport.height))
        if following.elements.contains(where: { candidate in
            guard candidate.path == element.path || element.path.starts(with: candidate.path) else { return false }
            let style = css.declarations(for: candidate)
            return style["column-span"] == "all" ||
                ["page", "always", "left", "right", "recto", "verso"].contains(style["break-before"]?.lowercased() ?? "")
        }) { return }
        let column = bounds[0]
        let scale = min(1, column.width / original.width, column.height / original.height)
        let size = Size2D(width: original.width * scale, height: original.height * scale)
        guard let slot = remainingTableColumns(in: page, bounds: bounds).first(where: { size.height <= $0.height }) else { return }
        let frame = Rect2D(x: slot.midX - size.width / 2, y: slot.minY, width: size.width, height: size.height)
        page.followingIllustration = .init(section: section, placement: .init(reference: reference, rect: frame),
                                           description: element.attributes["alt"] ?? "",
                                           speech: ImageSpeech.authored(for: element, in: following))
    }

    /**
     * @brief 在上一章尾页提供的开篇栏位 `leaf` 内排布当前章节的首页内容。
     *
     * @param text 当前章节的排版文本对象。
     * @param leaf 上一章尾页分配给本章的可用栏位矩形。
     * @param viewport 页面画布总尺寸。
     * @param mode 开篇正文的书写方向，与出版物翻页方向分别处理。
     * @param end 允许排入开篇栏位的排版字符串上限偏移（遇表格、跨栏图或强制分页点截断）。
     * @return 成功排入内容时返回首页 `Page`，否则返回 `nil`。
     * @throws PublicationReadError 排版失败或任务取消时抛出。
     */
    private static func openingPage(_ text: EBookLayoutText, in leaf: Rect2D, viewport: Size2D, mode: EBookWritingMode,
                                    before end: Int) throws -> Page? {
        let limit = text.nextSpan(in: 0..<end)?.offset ?? end
        guard limit > 0 else { return nil }
        let fitted = try fillColumns(layoutText: text,
                                     range: 0..<limit, bounds: [leaf], mode: mode,
                                     pageHeight: viewport.height, allowClippedLine: false)
        guard fitted.end > 0, !fitted.columns.isEmpty else { return nil }
        return Page(size: viewport, columns: fitted.columns, layoutRange: 0..<fitted.end, floatingImages: fitted.floats)
    }

    /**
     * @brief 当尾页包含独立插图（自身或吸纳而来）且下一线性章以正文段落开篇时，尝试在剩余栏位中承接下一章首页。
     *
     * @param page 当前章节最后一页。
     * @param chapter 当前章节模型。
     * @param package 所属出版物对象。
     * @param configuration 排版配置。
     * @param bounds 页面标准栏位矩形数组。
     * @return 成功承接时返回 `Continuation`；条件不满足时返回 `nil`。
     */
    private static func continuation(after page: Page, chapter: EBookChapter, in package: any LayoutPublication,
                                     configuration: Configuration, bounds: [Rect2D]) -> Continuation? {
        let imageSection: Int
        if let image = page.followingIllustration {
            guard bounds[0].contains(image.placement.rect) else { return nil }
            imageSection = image.section
        } else {
            guard chapter.standaloneIllustration != nil, !page.columns.isEmpty else { return nil }
            imageSection = chapter.spineIndex
        }
        guard let leaf = remainingTableColumns(in: page, bounds: bounds).last,
              let section = package.spine.indices.dropFirst(imageSection + 1).first(where: { package.spine[$0].isLinear }),
              configuration.canJoinPreviousPage(section),
              let following = try? package.chapter(at: section), !following.isFixedPage,
              let first = following.elements.first(where: { !$0.range.isEmpty && $0.isBlock && !["html", "body", "section", "div"].contains($0.name) }),
              first.name == "p",
              let images = try? measureImages(reflowImages(in: following), in: package),
              let layout = try? EBookLayout(package: package, chapter: following, configuration: configuration,
                                                 imageDimensions: images, previous: nil, openingLeaf: leaf),
              layout.writingMode == .horizontal, let firstPage = layout.pages.first, firstPage.table == nil,
              !firstPage.columns.isEmpty,
              firstPage.columns.allSatisfy({ leaf.contains($0.bounds) }) else { return nil }
        return Continuation(layout: layout, frame: leaf)
    }

    /**
     * @brief 在双栏流式模式下，当当前章尾页仅占满第一栏时，尝试将下一线性章的开篇承接排入第二栏。
     *
     * @param page 当前章节最后一页。
     * @param chapter 当前章节模型。
     * @param package 所属出版物对象。
     * @param configuration 排版配置。
     * @param bounds 页面标准双栏矩形数组。
     * @param mode 当前章书写方向，下一章方向一致时才承接。
     * @return 成功承接时返回 `isChapterOpening == true` 的 `Continuation`；否则返回 `nil`。
     */
    private static func chapterContinuation(after page: Page, chapter: EBookChapter,
                                            in package: any LayoutPublication, configuration: Configuration,
                                            bounds: [Rect2D], mode: EBookWritingMode) -> Continuation? {
        func fits(_ part: Page, in slot: Rect2D) -> Bool {
            if let table = part.table {
                // A dedicated leaf holds a row fragment or a scrolling viewport.
                return slot.contains(table.frame)
            }
            return !part.columns.isEmpty && part.columns.allSatisfy { slot.contains($0.bounds) }
                && part.inlineTables.allSatisfy { slot.contains($0.frame) }
        }
        guard package is any ChapterFlowPublication, bounds.count == 2,
              page.continuedCaption == nil, page.followingIllustration == nil,
              page.spanningImages.isEmpty, fits(page, in: bounds[0]),
              let leaf = remainingTableColumns(in: page, bounds: bounds, mode: mode).last, leaf == bounds[1],
              let section = package.spine.indices.dropFirst(chapter.spineIndex + 1).first(where: { package.spine[$0].isLinear }),
              configuration.canJoinPreviousPage(section),
              let following = try? package.chapter(at: section), !following.isFixedPage,
              configuration.pairsChapterLeaves || following.standaloneIllustration == nil,
              let images = try? measureImages(reflowImages(in: following), in: package),
              let layout = try? EBookLayout(package: package, chapter: following, configuration: configuration,
                                                 imageDimensions: images, previous: nil, openingLeaf: leaf),
              layout.writingMode == mode, layout.openingLeaf == leaf, let first = layout.pages.first,
              fits(first, in: leaf) else { return nil }
        return Continuation(layout: layout, frame: leaf, isChapterOpening: true)
    }

    /**
     * @brief 查找将指定章节作为插图后继内容承接在尾页的宿主章节排版对象。
     *
     * 用于在直接跳转或单独加载某章节时，识别其开篇是否已被前置独立插图章节（或更早的正文章节）吸纳承接。
     *
     * @param chapter 待查询的章节模型。
     * @param package 所属出版物对象。
     * @param configuration 当前排版配置。
     * @return 承接了 `chapter` 开篇的宿主 `EBookLayout`；无宿主时返回 `nil`。
     */
    public static func illustrationHost(for chapter: EBookChapter, in package: any LayoutPublication,
                                 configuration: Configuration) -> EBookLayout? {
        guard configuration.appearance.flow == .paginated, let flowBook = package as? any ChapterFlowPublication, !chapter.isFixedPage,
              let image = flowBook.spine.indices.prefix(chapter.spineIndex).last(where: { flowBook.spine[$0].isLinear }),
              let imageChapter = try? flowBook.chapter(at: image), imageChapter.standaloneIllustration != nil else { return nil }
        if let previous = flowBook.spine.indices.prefix(image).last(where: { flowBook.spine[$0].isLinear }),
           let preceding = try? flowBook.chapter(at: previous),
           let host = try? EBookLayout(package: flowBook, chapter: preceding, configuration: configuration),
           host.followingIllustrationSection == image {
            return host.followingContinuation?.layout.chapter.spineIndex == chapter.spineIndex ? host : nil
        }
        let host = try? EBookLayout(package: flowBook, chapter: imageChapter, configuration: configuration)
        return host?.followingContinuation?.layout.chapter.spineIndex == chapter.spineIndex ? host : nil
    }

    /**
     * @brief 将可完整放下的表格分片作为行内表格安置在指定页面的原点位置，并将其单元格行同步加入页面栏位列表。
     *
     * @param fragment 完整表格分片。
     * @param origin 表格左上角在页面坐标系中的放置原点。
     * @param page 目标页面（原地追加 `inlineTables` 与对应 `columns`）。
     */
    private static func placeInlineTable(_ fragment: EBookTableLayout.Fragment, at origin: Point2D, on page: inout Page) {
        let frame = Rect2D(origin: origin, size: Size2D(width: fragment.width, height: fragment.height))
        page.inlineTables.append(TablePage(fragment: fragment, whole: fragment, frame: frame))
        for cell in fragment.cells {
            let bounds = cell.rect.offsetBy(dx: origin.x, dy: origin.y)
            for line in cell.lines {
                page.columns.append(Column(bounds: bounds, lines: [line.translated(x: origin.x, y: origin.y)]))
            }
        }
    }

    /**
     * @brief 对竖排文档中嵌入正交横排块（`writing-mode: horizontal-tb`）的混排章节执行分页排版。
     *
     * @param text 章节排版文本对象。
     * @param bounds 页面栏位矩形数组。
     * @param mode 章节主导竖排模式。
     * @param viewport 页面画布尺寸。
     * @param range 待分页的排版字符串范围。
     * @param openingLeaf 跨章开篇时首个片段可用的空闲页，后续片段恢复完整双页。
     * @return 分页生成的 `Page` 数组。
     * @throws PublicationReadError 超出 120,000 行上限、无法推进进度或任务取消时抛出。
     */
    private static func paginateMixedWritingModes(_ text: EBookLayoutText, bounds: [Rect2D], mode: EBookWritingMode,
                                                   viewport: Size2D, range: Range<Int>, openingLeaf: Rect2D? = nil) throws -> [Page] {
        let start = range.lowerBound
        let end = range.upperBound
        let rightToLeft = mode == .verticalRightToLeft
        // The first range alone can share the preceding chapter's last spread.
        // Keep block widths and the exact layout offset when returning to full spreads.
        let firstBounds = openingLeaf.map { [$0] } ?? bounds
        var widths: [Int: Double] = [:]
        var offset = start
        var blockIndex = lowerBound(text.horizontalBlocks.count) { text.horizontalBlocks[$0].range.upperBound > start }
        var lineCount = 0
        var pages: [Page] = []

        func advance(_ rect: Rect2D, past used: Rect2D) -> Rect2D {
            let gap = min(8, rect.height * 0.025)
            if rightToLeft {
                return Rect2D(x: rect.minX, y: rect.minY, width: max(0, used.minX - gap - rect.minX), height: rect.height)
            }
            let left = min(rect.maxX, used.maxX + gap)
            return Rect2D(x: left, y: rect.minY, width: max(0, rect.maxX - left), height: rect.height)
        }

        while offset < end {
            try Task.checkCancellation()
            let pageStart = offset
            var rendered: [Column] = []
            for rect in (pageStart == 0 ? firstBounds : bounds) where offset < end {
                var remaining = rect
                while offset < end, remaining.width > 0.5 {
                    try Task.checkCancellation()
                    let block = text.horizontalBlocks.indices.contains(blockIndex) ? text.horizontalBlocks[blockIndex] : nil
                    let isHorizontal = block?.range.contains(offset) == true
                    var limit = block?.range.lowerBound ?? end
                    var field = remaining
                    if let block, isHorizontal {
                        limit = min(end, block.range.upperBound)
                        let width: Double
                        if let cached = widths[block.range.lowerBound] {
                            width = cached
                        } else {
                            let intrinsic = try text.hb.measure(block.range, extent: rect.width).width
                            width = block.style.fittedWidth(natural: ceil(intrinsic) + 2, available: rect.width)
                            widths[block.range.lowerBound] = width
                        }
                        guard width <= remaining.width + 0.01 else { break }
                        let x = rightToLeft ? remaining.maxX - width : remaining.minX
                        field = Rect2D(x: x, y: remaining.minY, width: width, height: remaining.height)
                    } else { limit = min(end, limit) }

                    let fragment = try fillColumns(layoutText: text,
                        range: offset..<limit, bounds: [field], mode: isHorizontal ? .horizontal : mode,
                        pageHeight: viewport.height, allowClippedLine: remaining == rect)
                    guard fragment.end > offset else { break }
                    rendered += fragment.columns
                    lineCount += fragment.columns.reduce(0) { $0 + $1.lines.count }
                    guard lineCount <= 120_000 else { throw PublicationReadError.resourceLimit }
                    offset = fragment.end

                    if isHorizontal {
                        if offset == limit { blockIndex += 1 }
                        remaining = advance(remaining, past: field)
                    } else {
                        guard offset == limit, block != nil else { break }
                        let used = fragment.columns.lazy.flatMap(\.lines).reduce(Rect2D.null) { $0.union($1.bounds.intersection(remaining)) }
                        guard !used.isNull else { break }
                        remaining = advance(remaining, past: used)
                    }
                }
            }
            guard offset > pageStart else { throw PublicationReadError.resourceLimit }
            pages.append(Page(size: viewport, columns: rendered, layoutRange: pageStart..<offset))
        }
        return pages
    }

    /**
     * @brief 对无表格的常规流式文本范围执行分页排版，支持双栏平衡、浮动插图、跨栏插图与跨页图注续排。
     *
     * @param layoutText 章节排版文本对象。
     * @param bounds 页面各栏位矩形数组。
     * @param mode 书写方向模式。
     * @param viewport 页面画布尺寸。
     * @param range 待分页的排版字符串范围。
     * @param initialCaption 若上一页存在未排完的跨栏图注，传入其排版结束偏移。
     * @return 分页生成的 `Page` 数组。
     * @throws PublicationReadError 超出行数上限、无法推进或任务取消时抛出。
     */
    private static func paginate(_ layoutText: EBookLayoutText, bounds: [Rect2D], mode: EBookWritingMode,
                                 viewport: Size2D, range: Range<Int>, continuedCaption initialCaption: Int?) throws -> [Page] {
        let text = layoutText.attributed
        guard text.length > 0 else { return [Page(size: viewport, columns: [], layoutRange: 0..<0)] }
        let string = text.string as NSString
        let end = range.upperBound
        var offset = range.lowerBound
        var lineCount = 0
        var pages: [Page] = []
        let page = bounds.dropFirst().reduce(bounds[0]) { $0.union($1) }
        let spacing = min(9, page.height * 0.035)
        var continuedCaption = initialCaption

        func finishCaption() {
            continuedCaption = nil
            // The band break already separates the caption from the next paragraph visually.
            if offset < end, string.character(at: offset) == 0x0a { offset += 1 }
        }

        func columns(in band: Rect2D, range: Range<Int>, spanning: Bool = false) throws -> ColumnSet {
            let regions = spanning ? [band] : bounds.map { Rect2D(x: $0.minX, y: band.minY, width: $0.width, height: band.height) }
            return try fillColumns(layoutText: layoutText, range: range, bounds: regions,
                                   mode: mode, pageHeight: viewport.height, allowClippedLine: band == page)
        }

        func balancedPrefix(_ range: Range<Int>, top: Double, bottom: Double) throws -> ColumnSet? {
            guard bottom - top > 1 else { return nil }
            func fit(to y: Double) throws -> ColumnSet {
                try columns(in: Rect2D(x: page.minX, y: top, width: page.width, height: y - top), range: range)
            }
            var fitted = try fit(to: bottom)
            guard fitted.end == range.upperBound, fitted.bottom <= bottom + 0.01 else { return nil }
            var lower = top
            var upper = bottom
            for _ in 0..<6 where upper - lower > 1 {
                let candidate = (lower + upper) / 2
                let prefix = try fit(to: candidate)
                if prefix.end == range.upperBound, prefix.bottom <= candidate + 0.01 { fitted = prefix; upper = candidate }
                else { lower = candidate }
            }
            return fitted
        }

        while offset < end {
            try Task.checkCancellation()
            let start = offset
            var top = page.minY
            var renderedColumns: [Column] = []
            var floatingImages: [FloatingImage] = []
            var spanningImages: [SpanningImage] = []
            func append(_ set: ColumnSet) {
                renderedColumns += set.columns
                floatingImages += set.floats
                offset = set.end
                lineCount += set.columns.reduce(0) { $0 + $1.lines.count }
            }

            func appendBody(_ set: ColumnSet, endingAt limit: Int) {
                // Keep the start of a paragraph together below a spanning figure.
                // A single row across columns is not enough room to start a paragraph
                // that would continue on the next page.
                if top > page.minY, set.end > offset, set.end < limit, set.floats.isEmpty,
                   set.columns.allSatisfy({ $0.lines.count == 1 }),
                   set.end < NSMaxRange(string.paragraphRange(for: NSRange(location: offset, length: 0))) {
                    return
                }
                append(set)
            }

            while offset < end, top < page.maxY {
                try Task.checkCancellation()
                guard lineCount <= 120_000 else { throw PublicationReadError.resourceLimit }
                let remaining = Rect2D(x: page.minX, y: top, width: page.width, height: page.maxY - top)
                if let captionEnd = continuedCaption {
                    let caption = try columns(in: remaining, range: offset..<captionEnd, spanning: true)
                    append(caption)
                    if offset < captionEnd { break }
                    finishCaption()
                    top = caption.bottom + spacing
                    continue
                }

                guard let image = layoutText.nextSpan(in: offset..<end) else {
                    appendBody(try columns(in: remaining, range: offset..<end), endingAt: end)
                    break
                }
                let preceding = offset..<image.offset
                let prefix = preceding.isEmpty ? nil : try columns(in: remaining, range: preceding)
                if let prefix, prefix.end < image.offset {
                    appendBody(prefix, endingAt: image.offset)
                    break
                }
                let plan = try spanningPlan(image, in: page.size, spacing: spacing, end: end,
                                        layoutText: layoutText, string: string)
                if let prefix {
                    guard let balanced = try balancedPrefix(preceding, top: top, bottom: page.maxY - plan.height - spacing) else {
                        append(prefix)
                        break
                    }
                    append(balanced)
                    top = balanced.bottom + spacing
                }
                guard top + plan.height <= page.maxY + 0.01 else { break }
                let x = page.midX - plan.size.width / 2
                let rect = Rect2D(origin: Point2D(x: x, y: top), size: plan.size)
                spanningImages.append(SpanningImage(layoutOffset: image.offset, reference: image.reference,
                                                     rect: rect, link: image.link, speech: image.speech))
                offset = plan.caption.lowerBound
                top = rect.maxY + spacing
                if !plan.caption.isEmpty {
                    let band = Rect2D(x: page.minX, y: top, width: page.width, height: min(plan.captionHeight, page.maxY - top))
                    let caption = try columns(in: band, range: plan.caption, spanning: true)
                    append(caption)
                    if offset < plan.caption.upperBound {
                        continuedCaption = plan.caption.upperBound
                        break
                    }
                    finishCaption()
                    top = caption.bottom + spacing
                }
            }
            guard offset > start, lineCount <= 120_000 else { throw PublicationReadError.resourceLimit }
            pages.append(Page(size: viewport, columns: renderedColumns, layoutRange: start..<offset,
                              floatingImages: floatingImages, spanningImages: spanningImages, continuedCaption: continuedCaption))
        }
        return pages
    }

    /**
     * @brief 单次填充一组栏位后的阶段性排版结果。
     */
    private struct ColumnSet {
        /// @brief 生成的文本栏与浮动图注栏列表。
        let columns: [Column]
        /// @brief 成功排入该组栏位的浮动插图列表。
        let floats: [FloatingImage]
        /// @brief 已消耗到的排版字符串结束偏移。
        let end: Int

        /// @brief 本组栏位中所有文本行与浮动插图/排斥框触及的最大底部 Y 坐标。
        var bottom: Double {
            max(columns.lazy.flatMap(\.lines).map(\.bounds.maxY).max() ?? 0,
                floats.lazy.map { max($0.exclusion.maxY, $0.rect.maxY) }.max() ?? 0)
        }
    }

    /**
     * @brief 记录单个已落位浮动插图（或浮动图组）的排斥框、图像与图注栏信息。
     */
    private struct PlacedFloat {
        /// @brief 含外边距的文本环绕排斥区域矩形。
        let exclusion: Rect2D
        /// @brief 该浮动块包含的一张或多张浮动插图。
        let images: [FloatingImage]
        /// @brief 可选的浮动图注文本栏。
        let caption: Column?
        /// @brief 标记该浮动块是否左浮动（`false` 表示右浮动）。
        let left: Bool
        /// @brief 该浮动块（含隐藏图注）在排版字符串中占据的结束偏移。
        let end: Int
    }

    /**
     * @brief 依次用指定范围的排版文本填充给定栏位矩形列表，处理竖排避头尾、浮动环绕及超大单字形兜底。
     *
     * @param layoutText 章节排版文本对象。
     * @param string 属性字符串底层 `NSString`。
     * @param range 待排版的字符串范围。
     * @param bounds 待依次填充的栏位矩形数组。
     * @param mode 当前书写方向模式。
     * @param pageHeight 页面总高度（用于 绘制坐标系转换）。
     * @param allowClippedLine 当栏位无法放下任何完整行时，是否允许强制消耗首个字符簇并裁切绘制。
     * @return 填充结果 `ColumnSet`。
     * @throws CancellationError 任务被取消时抛出。
     */
    private static func fillColumns(layoutText: EBookLayoutText,
                                    range: Range<Int>, bounds: [Rect2D], mode: EBookWritingMode,
                                    pageHeight: Double, allowClippedLine: Bool) throws -> ColumnSet {
        try fillHB(layoutText.hbFlow, layoutText: layoutText, range: range, bounds: bounds, mode: mode,
                   pageHeight: pageHeight, allowClippedLine: allowClippedLine)
    }

    /**
     * @brief 检测竖排建议断行位置是否违反避头尾标点规则，并返回调整后的合法断行偏移（前移折行或后移悬挂）。
     *
     * @param text 底层 `NSString`。
     * @param start 当前行起始偏移。
     * @param proposed HarfBuzz 给出的原始断行偏移。
     * @param end 当前待排文本段结束偏移。
     * @return 需要修正时返回新的断行偏移；原断行合法或无法改善时返回 `nil`。
     */
    private static func verticalBreak(in text: NSString, after start: Int, at proposed: Int, before end: Int) -> Int? {
        func adjacent(to offset: Int, step: Int) -> Int? {
            var index = step < 0 ? offset - 1 : offset
            while (start..<end).contains(index) {
                switch text.character(at: index) {
                case 0x0a, 0x0d, 0x2028, 0x2029: return nil
                case 0x09, 0x20, 0x2060, 0x3000: index += step
                default: return index
                }
            }
            return nil
        }
        func disallowed(left: Int, right: Int) -> Bool {
            let leading = Unicode.Scalar(text.character(at: left))?.properties.generalCategory
            let trailing = Unicode.Scalar(text.character(at: right))
            return leading == .openPunctuation || leading == .initialPunctuation || trailing.map {
                $0.properties.generalCategory == .closePunctuation || $0.properties.generalCategory == .finalPunctuation
                    || verticalNonStarters.contains($0)
            } == true
        }
        guard let left = adjacent(to: proposed, step: -1), let right = adjacent(to: proposed, step: 1),
              disallowed(left: left, right: right) else { return nil }
        var candidate = text.rangeOfComposedCharacterSequence(at: left).location
        while candidate > start, let earlier = adjacent(to: candidate, step: -1), let later = adjacent(to: candidate, step: 1) {
            if !disallowed(left: earlier, right: later), text.character(at: candidate - 1) != 0x2060,
               text.character(at: candidate) != 0x2060 {
                return candidate
            }
            candidate = text.rangeOfComposedCharacterSequence(at: earlier).location
        }
        // If no earlier break is usable, see whether the following marks can hang in the margin.
        candidate = proposed
        while candidate - proposed < 12, let before = adjacent(to: candidate, step: -1),
              let after = adjacent(to: candidate, step: 1), disallowed(left: before, right: after) {
            candidate = NSMaxRange(text.rangeOfComposedCharacterSequence(at: after))
        }
        if let before = adjacent(to: candidate, step: -1), let after = adjacent(to: candidate, step: 1),
           disallowed(left: before, right: after) { return nil }
        return candidate > proposed ? candidate : nil
    }

    /// @brief 竖排禁则中不可置于行首的常见中文/日文与全角/竖排标点字符集。
    private static let verticalNonStarters = CharacterSet(charactersIn: "、，。．：；！？…⋯｡､︐︑︒︓︔︕︖︙")

    /**
     * @brief 规划跨栏插图及其随附 `figcaption` 图注的缩放尺寸与总占用高度。
     *
     * @param image 跨栏插图附件描述。
     * @param page 页面内容区整体尺寸。
     * @param spacing 插图与图注/正文之间的垂直间距。
     * @param end 当前分页文本段结束偏移。
     * @param layoutText 章节排版文本对象。
     * @param string 底层 `NSString`。
     * @return 缩放后图像尺寸、图注排版范围、图注高度以及整体占用高度。
     */
    private static func spanningPlan(_ image: EBookLayoutText.SpanningAttachment, in page: Size2D, spacing: Double, end: Int,
                                     layoutText: EBookLayoutText, string: NSString) throws
        -> (size: Size2D, caption: Range<Int>, captionHeight: Double, height: Double) {
        let next = layoutText.nextSpan(in: (image.offset + 1)..<end)?.offset ?? end
        let captionEnd = image.caption.map { min(next, layoutText.layoutOffset(forSource: $0.upperBound, affinity: .before)) }
        var offset = image.offset + 1
        while offset < (captionEnd ?? next), string.character(at: offset) == 0x0a { offset += 1 }
        let caption = offset..<max(offset, captionEnd ?? offset)
        guard !caption.isEmpty else { return (image.size, caption, 0, image.size.height) }
        let measure = try layoutText.hb.measure(caption, extent: page.width)
        let needed = ceil(measure.height) + 2
        let available = page.height - spacing
        let captionHeight = min(needed, max(available - image.size.height, available * 0.4))
        let scale = min(1, (available - captionHeight) / image.size.height)
        let size = Size2D(width: image.size.width * scale, height: image.size.height * scale)
        return (size, caption, captionHeight, size.height + spacing + captionHeight)
    }

    /**
     * @brief 在栏位内为单个浮动插图（或含图注的浮动图组）避让已有浮动块并计算其最终排斥框与图注栏。
     *
     * @param item 待放置的浮动附件模型。
     * @param top 期望的最小顶部 Y 坐标。
     * @param bounds 所在栏位矩形。
     * @param placed 当前栏内已放置的较早浮动块列表。
     * @param pageHeight 页面总高度。
     * @return 栏内空间足够时返回 `PlacedFloat`，超出栏底时返回 `nil`。
     */
    private static func placeFloat(_ item: EBookLayoutText.FloatAttachment, top: Double, bounds: Rect2D,
                                   after placed: [PlacedFloat], pageHeight: Double, hb: EBookHBText? = nil) throws -> PlacedFloat? {
        let margin = item.margin
        let x = item.left ? bounds.minX + margin.left : bounds.maxX - margin.right - item.size.width
        let outerX = item.left ? bounds.minX : x - margin.left
        var box = Rect2D(x: outerX, y: top, width: max(0, item.size.width + margin.left + margin.right),
                         height: max(0, item.size.height + margin.top + margin.bottom))
        let minTextWidth = min(60, bounds.width * 0.24)
        for earlier in placed.sorted(by: { $0.exclusion.minY < $1.exclusion.minY })
        where !box.isEmpty && !earlier.exclusion.isEmpty
            && box.insetBy(dx: -minTextWidth, dy: 0).intersects(earlier.exclusion) {
            box = .init(x: box.minX, y: earlier.exclusion.maxY, width: box.width, height: box.height)
        }
        var y = box.minY + margin.top
        guard max(box.maxY, y + item.size.height) <= bounds.maxY + 0.0001 else { return nil }
        let images = item.images.map { image in
            let rect = Rect2D(x: x + (item.size.width - image.size.width) / 2, y: y, width: image.size.width, height: image.size.height)
            y = rect.maxY + item.spacing
            return FloatingImage(layoutOffset: item.offset, reference: image.reference, rect: rect,
                                 exclusion: box, link: image.link, speech: image.speech)
        }
        let caption = try item.caption.map { caption in
            let rect = Rect2D(x: x, y: y, width: item.size.width, height: caption.height)
            if let hb {
                var lines = try hbLines(hb, range: caption.layout, rect: rect, mode: .horizontal)
                for index in lines.indices { lines[index].isFloatingCaption = true }
                return Column(bounds: rect, lines: lines)
            }
            throw PublicationReadError.resourceLimit
        }
        return PlacedFloat(exclusion: box, images: images, caption: caption, left: item.left, end: item.end)
    }

    /**
     * @brief 为行内格式化上下文排出的局部排版行绑定 `InlineProjection`，将其 `layoutRange` 映射回章节排版范围。
     *
     * @param lines 局部 `Line` 数组。
     * @param projection 局部索引到章节排版索引的投影表。
     * @return 绑定投影并更新 `layoutRange` 后的新 `Line` 数组。
     */
    static func inlineLines(_ lines: [Line], projection: InlineProjection) -> [Line] {
        lines.map { line in
            let range = projection.originalRange(for: line.layoutRange) ?? 0..<0
            return Line(bounds: line.bounds, baseline: line.baseline, layoutRange: range, mode: line.mode,
                        hb: line.hb, hbCell: line.hbCell, projection: projection)
        }
    }

    /**
     * @brief 提取排版行列表中指定偏移集合对应的内联占位对象（如行内盒子）基线位置与所在行框。
     *
     * @param lines 待扫描的排版行数组。
     * @param offsets 关注的局部占位符字符偏移集合。
     * @return 每个命中占位符的偏移、基线坐标与所在行边界矩形组成的元组数组。
     */
    static func inlineObjects(_ lines: [Line], offsets: Set<Int>)
        -> [(offset: Int, baseline: Point2D, lineBox: Rect2D)] {
        lines.flatMap { line -> [(Int, Point2D, Rect2D)] in
            if let hb = line.hb {
                return hb.fragments.compactMap { fragment in
                    let offset = fragment.range.bounds.lowerBound
                    guard offsets.contains(offset), fragment.style.attachment != nil else { return nil }
                    let origin = fragment.bounds.origin
                    let point = line.mode == .horizontal
                        ? Point2D(x: line.baseline.x + origin.x, y: line.baseline.y)
                        : Point2D(x: line.baseline.x, y: line.baseline.y + origin.y)
                    return (offset, point, line.bounds)
                }
            }
            return []
        }
    }

    /**
     * @brief 为纯图页（如漫画单页或整页扫描插图）生成居中适配后的单页模型。
     *
     * @param reference 页面图像资源引用。
     * @param imageSize 图像的固有尺寸。
     * @param configuration 排版配置。
     * @return 仅包含图像放置信息的 `Page`。
     */
    private static func imagePage(_ reference: EBookReference, imageSize: Size2D, configuration: Configuration) -> Page {
        let placement = fixedPlacement(imageSize, configuration: configuration)
        return Page(size: placement.canvas, columns: [], layoutRange: 0..<0,
                    image: ImagePlacement(reference: reference, rect: placement.rect))
    }

    /**
     * @brief 将已解析的 `EBookFixedPage` 文本图层与 SVG 定位文本图层实例化为可命中、可选中、可绘制的单页模型。
     *
     * @param page 解析完成的固定版式页面模型。
     * @param text 章节排版属性字符串。
     * @param configuration 排版配置。
     * @return 包含 `FixedDrawing` 与全部文本层的 `Page`。
     */
    private static func fixedPage(_ page: EBookFixedPage, text: NSAttributedString,
                                  configuration: Configuration) -> Page {
        let placement = fixedPlacement(page.size, configuration: configuration)
        var columns: [Column] = []
        var textLayers: [[Int]: Column] = [:]
        EBookFixedPage.forEachLayer(page.layers) { item in
            let layer = item.layer
            if case .positionedText(let text) = layer.content {
                guard item.selectable, layer.svgVisible else { return }
                let line: Line
                if let cluster = text.cluster {
                    line = Line(bounds: cluster.bounds, baseline: text.baseline, layoutRange: cluster.range, mode: .horizontal,
                         hbCell: cluster.hb, projection: cluster.projection)
                } else {
                    return
                }
                let crop = item.clip()
                let transform = text.transform.concatenating(item.transform)
                let warp = text.warp.map { $0.transformed(by: item.transform) }
                let warpedCell = warp.map { _ in EBookSVGClips.map(text.cellOutline.0, through: item.transform) }
                let localBounds = if text.warp != nil {
                    layer.visibleBounds(of: text.cellOutline.0, transform: .identity)
                } else {
                    layer.visibleBounds(of: line.bounds, transform: text.transform)
                }
                guard crop.rect.intersects(localBounds.applying(item.transform)) else { return }
                let column = Column(bounds: line.bounds, lines: [line],
                                    transform: warp == nil ? transform : .identity, clipInPage: crop.rect,
                                    clipPathInPage: crop.path, warp: warp, warpedCell: warpedCell,
                                    fixedLayerAddress: item.address, isSVGText: true,
                                    preservesGlyphSelectionCells: text.scalesGlyphsToTextLength)
                columns.append(column)
                return
            }
            let rect: Rect2D
            let lines: [Line]
            switch layer.content {
            case let .inlineText(shaped, bounds):
                rect = bounds
                lines = shaped
            default: return
            }
            let clip = rect.intersection(layer.clip)
            let crop = item.clip(in: rect)
            guard !clip.isEmpty, !crop.rect.isEmpty else { return }
            guard !lines.isEmpty else { return }
            let column = Column(bounds: clip, lines: lines, transform: item.transform,
                                clipInPage: crop.rect, clipPathInPage: crop.path, fixedLayerAddress: item.address,
                                svgContainerAddress: item.pointerContainer)
            if item.selectable { columns.append(column) }
            textLayers[item.address] = column
        }
        let drawing = FixedDrawing(page: page, rect: placement.rect, scale: placement.scale, textLayers: textLayers)
        return Page(size: placement.canvas, columns: columns, layoutRange: 0..<text.length, fixedDrawing: drawing)
    }

    /**
     * @brief 计算固定版式内容在当前视口与缩放预设（适配整页、适配页宽或原始尺寸）下的基础缩放比例。
     *
     * @param imageSize 固定版式纸张或图像的原始作者尺寸。
     * @param configuration 排版配置。
     * @return 基础缩放因子。
     */
    private static func fixedPreset(_ imageSize: Size2D, configuration: Configuration) -> Double {
        let viewport = configuration.viewport
        return switch configuration.appearance.fixedZoom {
        case .fitPage: min(viewport.width / imageSize.width, viewport.height / imageSize.height)
        case .fitWidth: viewport.width / imageSize.width
        case .actualSize: 1
        }
    }

    /**
     * @brief 计算固定版式纸张或整页图像在当前配置（含 `focusedRegion`、`fixedScale` 与 `fixedMagnification`）下的画布尺寸、居中矩形与最终缩放比例。
     *
     * @param imageSize 原始作者尺寸。
     * @param configuration 排版配置。
     * @return 包含页面画布尺寸 `canvas`、纸张居中矩形 `rect` 与缩放比例 `scale` 的元组。
     */
    private static func fixedPlacement(_ imageSize: Size2D, configuration: Configuration) -> (canvas: Size2D, rect: Rect2D, scale: Double) {
        let viewport = configuration.viewport
        let preset = fixedPreset(imageSize, configuration: configuration)
        let zoom: Double
        if let region = configuration.focusedRegion {
            zoom = min(preset * 8, viewport.width / (imageSize.width * region.width),
                       viewport.height / (imageSize.height * region.height))
        } else {
            zoom = configuration.fixedScale ?? preset * configuration.fixedMagnification
        }
        let size = Size2D(width: imageSize.width * zoom, height: imageSize.height * zoom)
        let canvas = Size2D(width: max(size.width, viewport.width), height: max(size.height, viewport.height))
        let rect = Rect2D(x: (canvas.width - size.width) / 2, y: (canvas.height - size.height) / 2, width: size.width, height: size.height)
        return (canvas, rect, zoom)
    }

    /**
     * @brief 读取指定图像资源（SVG 矢量图或光栅位图）的固有逻辑尺寸，自动考虑 EXIF 旋转方向。
     *
     * @param reference 图像资源引用。
     * @param package 提供图像数据的出版物对象。
     * @return 图像尺寸；无法读取或不符合安全尺寸限制时返回 `nil`。
     * @throws PublicationReadError 读取出版物底层资源失败时抛出。
     */
    public static func imageSize(_ reference: EBookReference, in package: any LayoutPublication) throws -> Size2D? {
        if package.isSVGImage(reference) { return EBookSVGImages(publication: package).size(of: reference) }
        return try rasterSize(reference, in: package)
    }

    /**
     * @brief 读取光栅位图资源的像素尺寸（含 EXIF 方向宽高对调）。
     *
     * @param reference 光栅图像资源引用。
     * @param package 所属出版物对象。
     * @return 校正方向后的像素尺寸；无法解码或超限时返回 `nil`。
     * @throws PublicationReadError 读取底层数据失败时抛出。
     */
    static func rasterSize(_ reference: EBookReference, in package: any LayoutPublication) throws -> Size2D? {
        try package.raster(reference, maxSize: nil)?.size
    }

    /**
     * @brief 查询固定版式章节或纯图页章节的原始作者画布尺寸。
     *
     * @param chapter 目标章节模型。
     * @param package 所属出版物对象。
     * @param viewport 参考视口尺寸（用于解析百分比或视口单位）。
     * @return 原始画布尺寸；流式章节或无法确定时返回 `nil`。
     * @throws PublicationReadError 读取图像资源失败时抛出。
     */
    public static func fixedDimensions(_ chapter: EBookChapter, in package: any LayoutPublication, viewport: Size2D) throws -> Size2D? {
        if let image = chapter.imagePage { return try imageSize(image, in: package) }
        return chapter.fixedMarkup ? EBookFixedPage.dimensions(chapter, viewport: viewport) : nil
    }

    /**
     * @brief 按最大边长限制将出版物中的光栅图像解码为带方向变换的 `RasterPixels` 缩略图。
     *
     * @param reference 图像资源引用。
     * @param package 所属出版物对象。
     * @param maxSize 解码允许的最大像素边长。
     * @return 解码后的 `RasterPixels`；加载或解码失败时返回 `nil`。
     */
    package nonisolated static func decodedImage(_ reference: EBookReference, in package: any LayoutPublication,
                                         maxSize: Int) -> RasterPixels? {
        try? package.raster(reference, maxSize: maxSize)?.pixels
    }

    /**
     * @brief 校验指定引用是否指向一张可被 图像解码器 完整解码且尺寸合规的独立光栅图像。
     *
     * @param reference 待验证的图像资源引用。
     * @param package 所属出版物对象。
     * @return 可正常解码时返回 `true`，否则返回 `false`。
     */
    public static func isDecodableRasterImage(_ reference: EBookReference, in package: any LayoutPublication) -> Bool {
        reference.fragment == nil && (try? package.raster(reference, maxSize: 1)?.pixels) != nil
    }

    /**
     * @brief 检查指定章节是否完全受原生固定版式渲染管线支持（含固定版式标记、CSS 背景与全部 SVG 图像）。
     *
     * @param chapter 待评估的章节模型。
     * @param package 所属出版物对象。
     * @return 若可安全交由固定版式引擎排版渲染则返回 `true`。
     */
    public static func supportsFixedMarkup(_ chapter: EBookChapter, in package: any LayoutPublication) -> Bool {
        let css = EBookCSS(chapter: chapter, publication: package)
        let svgImages = EBookSVGImages(publication: package)
        guard EBookFixedPage.supports(chapter, css: css, svgResources: svgImages.resources) else { return false }
        return chapter.elements.allSatisfy { element in
            (element.image.map(svgImages.supports) ?? true) &&
                css.backgrounds(for: element).layers.compactMap(\.source.reference).allSatisfy(svgImages.supports)
        }
    }

    /**
     * @brief 在 `[0, count)` 范围内二分查找首个满足单调谓词 `predicate` 的下标（即 C++ `std::lower_bound` 语义）。
     *
     * @param count 搜索区间长度。
     * @param predicate 单调布尔谓词。
     * @return 首个使 `predicate(index)` 为 `true` 的下标；若全不满足则返回 `count`。
     */
    static func lowerBound(_ count: Int, predicate: (Int) -> Bool) -> Int {
        var lower = 0
        var upper = count
        while lower < upper {
            let center = lower + (upper - lower) / 2
            if predicate(center) { upper = center } else { lower = center + 1 }
        }
        return lower
    }
}

/**
 * @brief 将章节原始逻辑文本与样式加工为可供 HarfBuzz 排版的属性字符串，并维护源偏移与排版偏移之间的双向映射。
 *
 * 负责向属性字符串插入换行、注音连字符/占位符、行内/浮动/跨栏插图占位符、图片替代文本、
 * 数学公式占位符及纵中横标记，同时隐藏浮动图注以构建主流排版副本 `flowText`。
 */
private struct EBookLayoutText {
    // Pure spacing or a separately painted float, caption or spanning image.
    static let layoutOnly = NSAttributedString.Key("EBookLayoutOnlyMarker")
    /**
     * @brief 随正文流内联排布的插图附件元数据。
     */
    struct Attachment {
        /// @brief 插图在出版物中的资源引用。
        let reference: EBookReference
        /// @brief 插图占位符（`U+FFFC`）在排版字符串中的 UTF-16 偏移。
        let layoutOffset: Int
        /// @brief 按栏尺寸缩放后的逻辑绘制尺寸。
        let size: Size2D
        /// @brief 可选的无障碍语音朗读标签。
        let speech: EBookLayout.ImageSpeech?
        /// @brief 图像或其外层 `<a>` 祖先携带的可选超链接目标。
        let link: EBookChapter.Link?
    }

    /**
     * @brief 对应 CSS `clear` 属性的浮动清除方向。
     */
    enum FloatClearance {
        /// @brief 仅清除左侧浮动块。
        case left
        /// @brief 仅清除右侧浮动块。
        case right
        /// @brief 同时清除左右两侧浮动块。
        case both

        /**
         * @brief 判断该清除规则是否作用于给定侧别的浮动块。
         *
         * @param left 目标浮动块是否位于左侧。
         * @return 应清除时返回 `true`。
         */
        func applies(toLeft left: Bool) -> Bool {
            self == .both || (self == .left) == left
        }
    }

    /**
     * @brief 文本流中按偏移顺序触发的浮动排布或清除浮动事件。
     */
    enum FloatEvent {
        /// @brief 放置一个浮动插图或浮动图组。
        case image(FloatAttachment)
        /// @brief 在指定排版偏移处执行指定方向的浮动清除。
        case clearance(Int, FloatClearance)

        /// @brief 该事件在排版字符串中的触发 UTF-16 偏移。
        var offset: Int {
            switch self {
            case .image(let image): image.offset
            case .clearance(let offset, _): offset
            }
        }
    }

    /**
     * @brief 描述待排布的浮动插图或带图注浮动 `<figure>` 块的尺寸、边距与锚点信息。
     */
    struct FloatAttachment {
        /**
         * @brief 浮动块内的单张图像项。
         */
        struct Image {
            /// @brief 插图资源引用。
            let reference: EBookReference
            /// @brief 缩放后的图像逻辑尺寸。
            let size: Size2D
            /// @brief 可选超链接目标。
            let link: EBookChapter.Link?
            /// @brief 可选无障碍语音朗读标签。
            let speech: EBookLayout.ImageSpeech?
        }

        /**
         * @brief 随浮动 `<figure>` 一起定位的 `<figcaption>` 图注描述。
         */
        struct Caption {
            /// @brief 图注在章节源逻辑文本中的 UTF-16 范围。
            let source: Range<Int>
            /// @brief 预测量得到的图注文本盒高度。
            let height: Double
            /// @brief 图注在完整排版字符串中的 UTF-16 范围。
            var layout: Range<Int> = 0..<0
            /// @brief 图注（含末尾换行）在排版字符串中的结束偏移。
            var end = 0
        }

        /// @brief 浮动块包含的图像列表（按纵向堆叠排布）。
        let images: [Image]
        /// @brief 浮动块内容区总尺寸（含多图间距与图注高度，不含外边距）。
        let size: Size2D
        /// @brief 是否左浮动（`false` 表示右浮动）。
        let left: Bool
        /// @brief 浮动块四周外边距。
        let margin: EBookBoxInsets
        /// @brief 可选的自身前置 `clear` 清除浮动方向。
        var clearance: FloatClearance?
        /// @brief 多图或图像与图注之间的垂直间距。
        var spacing: Double = 0
        /// @brief 可选的浮动图注信息。
        var caption: Caption?
        /// @brief 浮动锚点占位符在排版字符串中的 UTF-16 偏移。
        var offset = 0
        /// @brief 该浮动块所涵盖内容在排版字符串中的结束偏移。
        var end: Int { caption?.end ?? offset + 1 }

        /**
         * @brief 根据栏尺寸计算未显式指定 CSS `margin` 时采用的默认浮动间距。
         *
         * @param column 所在文本栏尺寸。
         * @return 默认外边距（不超过 10 pt）。
         */
        static func gap(in column: Size2D) -> Double { min(10, column.width * 0.04, column.height * 0.08) }

        /**
         * @brief 计算扣除外边距与最小正文环绕宽度后，浮动块内容区允许的最大尺寸。
         *
         * @param column 所在文本栏尺寸。
         * @param margin 浮动块外边距。
         * @return 内容区最大宽高限制。
         */
        static func contentLimit(in column: Size2D, margin: EBookBoxInsets) -> Size2D {
            Size2D(width: column.width - max(0, margin.left + margin.right) - min(60, column.width * 0.24),
                   height: column.height - max(0, margin.top + max(0, margin.bottom)))
        }
    }

    /**
     * @brief 描述需跨越整个页面内容宽度排布的跨栏插图及其可选图注。
     */
    struct SpanningAttachment {
        /// @brief 插图资源引用。
        let reference: EBookReference
        /// @brief 初步按页宽/页高约束计算出的逻辑尺寸。
        let size: Size2D
        /// @brief 可选超链接目标。
        let link: EBookChapter.Link?
        /// @brief 若插图位于单图 `<figure>` 内，记录随附 `<figcaption>` 的源逻辑范围。
        let caption: Range<Int>?
        /// @brief 可选无障碍语音朗读标签。
        let speech: EBookLayout.ImageSpeech?
        /// @brief 跨栏插图零宽占位符在排版字符串中的 UTF-16 偏移。
        var offset = 0
    }

    /**
     * @brief 记录单个注音（Ruby）在排版字符串中的标记偏移。
     */
    struct RubyMark {
        /// @brief 注音分组模型。
        let group: EBookTypography.Ruby
        /// @brief 注音预留升部占位符在排版字符串中的 UTF-16 偏移。
        let layoutOffset: Int
    }

    /**
     * @brief 记录单个竖排纵中横组合文本在排版字符串中的标记偏移。
     */
    struct CombinedMark {
        /// @brief 纵中横文本分组模型。
        let group: EBookTypography.CombinedText
        /// @brief 纵中横占位符在排版字符串中的 UTF-16 偏移。
        let layoutOffset: Int
    }

    /**
     * @brief 记录缺失或无效图像回退显示 `alt` 替代文本时的排版范围与无障碍属性。
     */
    struct ImageAlternative {
        /// @brief 替代文本在排版字符串中的 UTF-16 范围。
        let layoutRange: Range<Int>
        /// @brief 图像或其外层锚点携带的可选超链接目标。
        let link: EBookChapter.Link?
        /// @brief 实际插入到排版字符串中的替代文本（含前后分隔空格或换行）。
        let text: String
        /// @brief 可选的无障碍语音朗读标签。
        let speech: EBookLayout.ImageSpeech?
        /// @brief 标记无障碍朗读标签是否直接与显示文本一致（一致时支持按跨页片段截取朗读）。
        let usesDisplayedLabel: Bool

        /**
         * @brief 提取该图片替代文本在指定排版范围内的无障碍朗读内容。
         *
         * @param range 目标页面或文本段的排版范围。
         * @return 对应的朗读文本；无交集或不可朗读时返回 `nil`。
         */
        func spoken(in range: Range<Int>) -> String? {
            guard let speech, range.overlaps(layoutRange) else { return nil }
            if !usesDisplayedLabel {
                return range.contains(layoutRange.lowerBound) ? speech.label : nil
            }
            let visible = layoutRange.clamped(to: range)
            let relative = NSRange(location: visible.lowerBound - layoutRange.lowerBound, length: visible.count)
            return (text as NSString).substring(with: relative)
        }
    }

    /**
     * @brief 竖排章节中嵌入的正交横排块及其在排版字符串中的起止范围。
     */
    struct HorizontalBlock {
        /// @brief 作者声明的横排块样式与尺寸约束。
        let style: EBookTypography.HorizontalBlock
        /// @brief 该横排块在排版字符串中的 UTF-16 范围。
        let range: Range<Int>
    }

    /**
     * @brief 构建排版属性字符串时需插入或替换的各类合成编辑操作。
     */
    private enum Insertion {
        /// @brief 强制块级换行符（`\n`）。
        case lineBreak
        case pageBoundary(sided: Bool)
        case imageParagraphBoundary(endsParagraph: Bool)
        case listMarker(String)
        case boxEdge(path: [Int], opening: Bool)
        case transformedText(String, Range<Int>)
        /// @brief 防止注音基准字被拆行的词连接符（`U+2060`）。
        case rubyJoiner
        /// @brief 预留注音垂直空间的零宽占位符。
        case rubyMarker(EBookTypography.Ruby)
        /// @brief 行内附着插图占位符。
        case image(EBookReference, Size2D, speech: EBookLayout.ImageSpeech?, link: EBookChapter.Link?, paragraph: AnyObject?)
        /// @brief 替换公式原文本的嵌入式数学公式占位符。
        case formula(EBookLayout.EmbeddedFormula)
        /// @brief 浮动插图或浮动图组的零宽锚点占位符。
        case floatingImage(FloatAttachment)
        /// @brief 不插入字符的 CSS `clear` 浮动清除事件。
        case clearFloat(FloatClearance)
        /// @brief 替换原文本的竖排纵中横占位符。
        case combined(EBookTypography.CombinedText)
        /// @brief 跨栏插图的零宽锚点占位符。
        case spanningImage(SpanningAttachment)
        /// @brief 无法加载图像的 `alt` 替代文本插入。
        case imageAlternative(String, inline: Bool, link: EBookChapter.Link?, speech: EBookLayout.ImageSpeech?, usesDisplayedLabel: Bool)
    }

    /**
     * @brief 绑定到章节源文本偏移的单条排版编辑指令。
     */
    private struct Edit {
        /// @brief 编辑在章节源逻辑文本中的 UTF-16 起始偏移。
        let sourceOffset: Int
        /// @brief 要执行的插入或替换操作。
        let value: Insertion
        /// @brief 可选的局部书写模式覆盖（如竖排中的横排块）。
        var mode: EBookWritingMode? = nil

        /// @brief 该编辑所消耗的章节源文本范围（纯插入为空范围，公式与纵中横为被替换的源范围）。
        var sourceRange: Range<Int> {
            if case .transformedText(_, let range) = value { return range }
            if case .combined(let group) = value { return group.source }
            if case .formula(let item) = value { return item.formula.range }
            return sourceOffset..<sourceOffset
        }
    }

    /**
     * @brief 记录单次编辑引起的源文本范围与排版字符串范围的偏移对应关系。
     */
    private struct OffsetEdit {
        /// @brief 章节源逻辑文本中的 UTF-16 范围。
        let source: Range<Int>
        /// @brief 排版属性字符串中对应的 UTF-16 范围。
        let layout: Range<Int>
    }

    /// @brief 含全部样式与占位符的完整排版属性字符串（浮动图注保持原文以供独立排布）。
    let attributed: NSAttributedString
    /// @brief 主文本流排版用属性字符串（已将浮动图注替换为等长不可见占位符以保持索引对齐）。
    let flowText: NSAttributedString
    /// @brief 竖排章节中所有正交横排块的排版范围列表。
    let horizontalBlocks: [HorizontalBlock]
    /// @brief 按排版偏移有序排列的行内插图附件列表。
    private let attachments: [Attachment]
    /// @brief 标记是否存在带超链接的行内插图。
    let hasLinkedInlineImages: Bool
    /// @brief 按排版偏移有序排列的浮动插图列表。
    private let floatingImages: [FloatAttachment]
    /// @brief 按排版偏移有序排列的浮动插图与清除浮动事件表。
    private let floatEvents: [FloatEvent]
    /// @brief 在主文本流中被隐藏的浮动图注排版范围列表。
    private let concealedCaptions: [Range<Int>]
    let hb: EBookHBText
    let hbFlow: EBookHBText
    var rectangularFlow: Bool {
        horizontalBlocks.isEmpty && floatingImages.isEmpty && spanningImages.isEmpty && concealedCaptions.isEmpty
    }
    /// @brief 指示本章是否存在需要单独排版绘制的浮动图注。
    var hasFloatingCaptions: Bool { !concealedCaptions.isEmpty }
    /// @brief 按排版偏移有序排列的跨栏插图列表。
    private let spanningImages: [SpanningAttachment]
    /// @brief 按排版范围有序排列的图片替代文本列表。
    private let imageAlternatives: [ImageAlternative]
    /// @brief 指示本章是否存在图片替代文本。
    var hasImageAlternatives: Bool { !imageAlternatives.isEmpty }
    /// @brief 按排版偏移有序排列的注音标记列表。
    private let rubyMarks: [RubyMark]
    /// @brief 按基准文本结束偏移排序的注音读法列表（用于无障碍文本拼接）。
    private let readingsByBaseEnd: [EBookChapter.RubyReading]
    /// @brief 指示本章无障碍文本是否包含额外注入的替代文本、图像标签或注音读法。
    var hasAccessibilityAdditions: Bool { hasImageAlternatives || hasImageLabels || !readingsByBaseEnd.isEmpty }
    /// @brief 标记是否存在携带无障碍语音标签的行内插图。
    private let hasImageLabels: Bool
    /// @brief 按排版偏移有序排列的纵中横标记列表。
    private let combinedMarks: [CombinedMark]
    /// @brief 按排版偏移有序排列的嵌入式公式列表。
    private let formulaMarks: [EBookLayout.EmbeddedFormula]
    /// @brief 按顺序记录的源-排版索引映射编辑表。
    private let offsets: [OffsetEdit]
    struct Box {
        let range: Range<Int>
        let style: EBookTypography.FlowBox
        let closingEdge: Int
    }
    let boxes: [Box]
    let authoredPageBoundaries: [Int]
    let startsOnNewPage: Bool
    let sidedBreaks: Set<Int>
    let sidedOpening: Bool
    let endsWithPageBreak: Bool

    /// @brief 指示本章是否存在需要在 正文行 之外额外叠加绘制的内联元素。
    var hasInlineDrawings: Bool {
        !attachments.isEmpty || !rubyMarks.isEmpty || !combinedMarks.isEmpty || !formulaMarks.isEmpty
    }

    /**
     * @brief 基于章节 DOM、字体样式、CSS 与插图尺寸信息构建完整的排版属性字符串与索引映射表。
     *
     * @param chapter 章节模型。
     * @param typography 已解析的字体、段落、注音、纵中横与横排块排版对象。
     * @param css 章节 CSS 样式表。
     * @param mode 章节主导书写方向模式。
     * @param maxAttachmentSize 单栏内联/浮动附件允许的最大逻辑尺寸。
     * @param spanningSize 双栏横排时跨栏插图允许占用的整页内容区尺寸；不支持跨栏时为 `nil`。
     * @param viewport 视口总尺寸（用于解析 CSS 视口单位）。
     * @param package 所属出版物对象。
     * @param imageDimensions 预先测得的插图尺寸表。
     * @throws CancellationError 并发任务取消时抛出。
     */
    init(chapter: EBookChapter, typography: EBookTypography, css: EBookCSS, mode: EBookWritingMode,
         maxAttachmentSize: Size2D, spanningSize: Size2D?, explicitSpansOnly: Bool = false, viewport: Size2D, package: any LayoutPublication,
         imageDimensions: [EBookReference: EBookLayout.ImageDimensions]) throws {
        let attributed = typography.attributed
        let originalText = chapter.text.string as NSString
        let authoredBlocks = typography.horizontalBlocks
        func horizontalBlock(at offset: Int, path: [Int]? = nil) -> EBookTypography.HorizontalBlock? {
            let index = EBookLayout.lowerBound(authoredBlocks.count) { item in
                let upper = authoredBlocks[item].element.range.upperBound
                return path == nil ? upper > offset : upper >= offset
            }
            for item in authoredBlocks.dropFirst(index).prefix(2) {
                let range = item.element.range
                if let path {
                    if offset >= range.lowerBound, offset <= range.upperBound, path.starts(with: item.element.path) { return item }
                } else if range.contains(offset) { return item }
            }
            return nil
        }
        func attachmentLimit(in block: EBookTypography.HorizontalBlock?) -> Size2D {
            guard let block else { return maxAttachmentSize }
            return Size2D(width: block.fittedWidth(natural: maxAttachmentSize.width, available: maxAttachmentSize.width),
                          height: maxAttachmentSize.height)
        }
        var sizes: [String: Size2D] = [:]
        func dimensions(_ element: EBookChapter.Element) -> Size2D {
            guard let reference = element.image else { return .zero }
            switch imageDimensions[reference] {
            case .pending:
                let style = css.declarations(for: element)
                func size(width: String?, height: String?) -> Size2D? {
                    guard let width = EBookFixedPage.length(width, relative: maxAttachmentSize.width), width > 0,
                          let height = EBookFixedPage.length(height, relative: maxAttachmentSize.height), height > 0 else { return nil }
                    return Size2D(width: width, height: height)
                }
                return size(width: element.attributes["width"], height: element.attributes["height"])
                    ?? size(width: style["width"], height: style["height"]) ?? .zero
            case .unavailable: return .zero
            case .measured(let size): return size
            case nil: break
            }
            if let cached = sizes[reference.path] { return cached }
            let size = (try? EBookLayout.imageSize(reference, in: package)) ?? .zero
            sizes[reference.path] = size
            return size
        }
        var edits = typography.authoredBlockBreaks.map { Edit(sourceOffset: $0, value: .lineBreak) }
        var figures: [[Int]: [EBookChapter.Element]] = [:]
        var captions: [[Int]: EBookChapter.Element] = [:]
        var grouped: Set<[Int]> = []
        var floatingFigures: [[Int]: Edit] = [:]
        if !chapter.fixedMarkup, mode == .horizontal {
            for element in chapter.elements {
                if element.name == "img", let figure = Self.figure(for: element, in: chapter) {
                    figures[figure.path, default: []].append(element)
                } else if element.name == "figcaption", !element.range.isEmpty {
                    let owner = Array(element.path.dropLast())
                    if captions[owner] == nil { captions[owner] = element }
                }
            }
            for figure in chapter.elements where figure.name == "figure" {
                try Task.checkCancellation()
                guard let images = figures[figure.path], let first = images.first,
                      let floating = try Self.floatingFigure(figure, images: images, caption: captions[figure.path], column: maxAttachmentSize, viewport: viewport,
                                                         chapter: chapter, typography: typography, css: css, dimensions: dimensions) else { continue }
                grouped.formUnion(images.map(\.path))
                floatingFigures[first.path] = Edit(sourceOffset: floating.caption?.source.lowerBound ?? figure.range.lowerBound,
                                                   value: .floatingImage(floating))
            }
        }
        for group in typography.rubyGroups {
            let base = group.base
            edits.append(Edit(sourceOffset: base.lowerBound, value: .rubyMarker(group)))
            edits.append(Edit(sourceOffset: base.lowerBound, value: .rubyJoiner))
            var offset = NSMaxRange(originalText.rangeOfComposedCharacterSequence(at: base.lowerBound))
            while offset < base.upperBound {
                edits.append(Edit(sourceOffset: offset, value: .rubyJoiner))
                offset = NSMaxRange(originalText.rangeOfComposedCharacterSequence(at: offset))
            }
        }
        var pendingPageBreaks: [EBookChapter.Element] = []
        var pendingBoxes: [EBookChapter.Element] = []
        func finishBoxes(before path: [Int]?) {
            while let box = pendingBoxes.last, path?.starts(with: box.path) != true {
                edits.append(Edit(sourceOffset: box.range.upperBound, value: .boxEdge(path: box.path, opening: false)))
                pendingBoxes.removeLast()
            }
        }
        var pendingImageParagraph: (path: [Int], offset: Int)?
        func finishImageParagraph() {
            guard let pending = pendingImageParagraph else { return }
            edits.append(Edit(sourceOffset: pending.offset, value: .imageParagraphBoundary(endsParagraph: true)))
            pendingImageParagraph = nil
        }
        for element in chapter.elements where !chapter.fixedMarkup {
            try Task.checkCancellation()
            if let pending = pendingImageParagraph, !element.path.starts(with: pending.path) {
                finishImageParagraph()
            }
            finishBoxes(before: element.path)
            while let preceding = pendingPageBreaks.last, !element.path.starts(with: preceding.path) {
                edits.append(Edit(sourceOffset: preceding.range.upperBound, value: .pageBoundary(sided: typography.authoredPageBreaks[preceding.path]?.sidedAfter == true)))
                pendingPageBreaks.removeLast()
            }
            if let rule = typography.authoredPageBreaks[element.path] {
                if rule.before { edits.append(Edit(sourceOffset: element.range.lowerBound, value: .pageBoundary(sided: rule.sidedBefore))) }
                if rule.after { pendingPageBreaks.append(element) }
            }
            if mode == .horizontal, typography.flowBoxes[element.path] != nil {
                edits.append(Edit(sourceOffset: element.range.lowerBound, value: .boxEdge(path: element.path, opening: true)))
                pendingBoxes.append(element)
            }
            if let marker = typography.listMarkers[element.path] {
                edits.append(Edit(sourceOffset: element.range.lowerBound, value: .listMarker(marker)))
            }
            if let clear = typography.floatClearances[element.path] {
                let offset = element.range.lowerBound
                let index = min(offset, attributed.length - 1)
                let style = index >= 0 ? attributed.attributes(at: index, effectiveRange: nil) : [:]
                if let side = Self.floatClearance(clear, element: element, attributes: style) {
                    edits.append(Edit(sourceOffset: offset, value: .clearFloat(side)))
                }
            }
            // Images can share a text offset. Emit grouped and standalone figures in document order.
            if let figure = floatingFigures[element.path] {
                edits.append(figure)
                continue
            }
            guard !grouped.contains(element.path), !element.isFormula,
                  element.image != nil || (element.name == "img" && element.attributes["alt"] != nil) else { continue }
            let original = dimensions(element)
            let sourceOffset = element.range.lowerBound
            let horizontal = horizontalBlock(at: sourceOffset, path: element.path)
            let localMode: EBookWritingMode? = horizontal != nil ? .horizontal : nil
            let limit = attachmentLimit(in: horizontal)
            let parent = chapter.element(at: Array(element.path.dropLast()))
            let linked = parent?.name == "a"
            let container = linked ? parent.flatMap { chapter.element(at: Array($0.path.dropLast())) } : parent
            let path = linked ? parent?.path ?? element.path : element.path
            let nextBlock = path.last.map { step in
                chapter.element(at: Array(path.dropLast()) + [step + 2])?.isBlock == true
            } ?? false
            // An image between two block siblings occupies its own line even when
            // the enclosing div also contains the figure title and source credit.
            let betweenBlocks = nextBlock && path.last.map { step in
                guard let previous = chapter.element(at: Array(path.dropLast()) + [step - 2]) else { return false }
                return previous.isBlock && previous.range.upperBound == sourceOffset
            } == true
            let followsParagraph = sourceOffset < originalText.length && originalText.character(at: sourceOffset) == 0x0a
                && container.map { $0.isBlock && $0.range.lowerBound > sourceOffset } == true
            let style = css.declarations(for: element)
            let speech = EBookLayout.ImageSpeech.authored(for: element, in: chapter, css: css)
            let block = container.map { $0.range.isEmpty && ["p", "figure", "div"].contains($0.name) } == true
                || container?.name == "figure" || style["display"] == "block" || betweenBlocks || (followsParagraph && nextBlock)
            // Before the first source character of a new block, the image can share that
            // character's paragraph, but it must never extend the preceding paragraph.
            let imageParagraph = typography.imageParagraphs[element.path]
            let position = followsParagraph && !block && imageParagraph?.isImageOnly != true ? sourceOffset + 1 : sourceOffset
            let insertion: Insertion
            if let reference = element.image, original.width > 0, original.height > 0 {
                if mode == .horizontal, element.name == "img",
                   let float = Self.floatingImage(element, reference: reference, original: original, column: maxAttachmentSize, viewport: viewport,
                                                 chapter: chapter, css: css, attributes: attributed) {
                    edits.append(Edit(sourceOffset: sourceOffset, value: .floatingImage(float)))
                    continue
                }
                if let spanningSize, element.name == "img" {
                    let figure = Self.figure(for: element, in: chapter)
                    let caption = figure.flatMap { figures[$0.path]?.count == 1 ? captions[$0.path]?.range : nil }.flatMap { range in
                        range.lowerBound >= sourceOffset && originalText.substring(with: NSRange(sourceOffset..<range.lowerBound))
                            .allSatisfy(\.isWhitespace) ? range : nil
                    }
                    let span = style["column-span"] ?? figure.flatMap { css.declarations(for: $0)["column-span"] }
                    if !explicitSpansOnly || span == "all",
                       let image = Self.spanningImage(element, reference: reference, original: original, wholePage: spanningSize,
                                                      column: maxAttachmentSize, block: block, figure: figure, caption: caption,
                                                      chapter: chapter, css: css, attributes: attributed) {
                        edits.append(Edit(sourceOffset: sourceOffset, value: .spanningImage(image)))
                        continue
                    }
                }
                func maximum(_ property: String, relativeTo available: Double) -> Double {
                    guard let value = EBookFixedPage.length(style[property], relative: available), value > 0 else { return available }
                    return min(value, available)
                }
                let scale = min(1, maximum("max-width", relativeTo: limit.width) / original.width,
                                maximum("max-height", relativeTo: limit.height) / original.height)
                let size = Size2D(width: max(1, original.width * scale), height: max(1, original.height * scale))
                insertion = .image(reference, size, speech: speech, link: Self.imageLink(element, in: chapter),
                                   paragraph: imageParagraph?.style)
            } else {
                guard element.name == "img", let alt = element.attributes["alt"] else { continue }
                let value = alt.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                guard !value.isEmpty, style["display"] != "none", style["visibility"] != "hidden" else { continue }
                let before = block && position > 0 && originalText.character(at: position - 1) != 0x0a
                let after = block && position < originalText.length && originalText.character(at: position) != 0x0a
                let display = (before ? "\n" : "") + value + (after ? "\n" : "")
                edits.append(Edit(sourceOffset: position,
                                  value: .imageAlternative(display, inline: !block, link: Self.imageLink(element, in: chapter),
                                                           speech: speech, usesDisplayedLabel: speech?.label == value), mode: localMode))
                continue
            }
            if let imageParagraph, imageParagraph.isImageOnly {
                if pendingImageParagraph?.path != imageParagraph.path {
                    finishImageParagraph()
                    edits.append(Edit(sourceOffset: position, value: .imageParagraphBoundary(endsParagraph: false)))
                }
                edits.append(Edit(sourceOffset: position, value: insertion, mode: localMode))
                pendingImageParagraph = (imageParagraph.path, position)
                continue
            }
            if block, position > 0, originalText.character(at: position - 1) != 0x0a {
                edits.append(Edit(sourceOffset: position, value: .lineBreak, mode: localMode))
            }
            edits.append(Edit(sourceOffset: position, value: insertion, mode: localMode))
            if block, position < originalText.length, originalText.character(at: position) != 0x0a {
                edits.append(Edit(sourceOffset: position, value: .lineBreak, mode: localMode))
            }
        }
        finishImageParagraph()
        finishBoxes(before: nil)
        // Fixed-layout image elements keep their authored boxes in EBookFixedPage.
        let mathElements = chapter.elements.lazy.filter { $0.name == "math" }
        let fixedMathRanges = chapter.fixedMarkup ? Set(mathElements.map(\.range)) : []
        let authoredMathFonts = chapter.fixedMarkup || chapter.formulas.isEmpty ? [] :
            Set(mathElements.filter { css.declarations(for: $0)["font-family"] != nil }.map(\.range))
        for formula in chapter.formulas where !chapter.fixedMarkup || fixedMathRanges.contains(formula.range) {
            try Task.checkCancellation()
            let horizontal = horizontalBlock(at: formula.range.lowerBound)
            let localMode = typography.localTextMode(at: formula.range.lowerBound) ?? (horizontal == nil ? mode : .horizontal)
            let item = Self.formula(formula, in: attributed, mode: localMode, embedded: typography.embeddedFonts,
                                    limit: attachmentLimit(in: horizontal), package: package,
                                    usesBundledMathFonts: !chapter.fixedMarkup && !authoredMathFonts.contains(formula.range))
            edits.append(Edit(sourceOffset: formula.range.lowerBound, value: .formula(item)))
        }
        for element in pendingPageBreaks.reversed() {
            edits.append(Edit(sourceOffset: element.range.upperBound, value: .pageBoundary(sided: typography.authoredPageBreaks[element.path]?.sidedAfter == true)))
        }
        edits += typography.combinedText.map { Edit(sourceOffset: $0.source.lowerBound, value: .combined($0)) }
        edits += typography.flowBoxLineBreaks.map { Edit(sourceOffset: $0, value: .transformedText("\u{2028}", $0..<($0 + 1))) }
        attributed.enumerateAttribute(EBookTypography.uppercaseText, in: NSRange(location: 0, length: attributed.length)) { value, range, _ in
            guard value as? Bool == true else { return }
            let run = originalText.substring(with: range)
            var offset = range.location
            for character in run {
                let size = character.utf16.count
                let uppercase = String(character).uppercased()
                if uppercase != String(character) {
                    edits.append(Edit(sourceOffset: offset, value: .transformedText(uppercase, offset..<(offset + size))))
                }
                offset += size
            }
        }
        let ordered = edits.enumerated().sorted { ($0.element.sourceOffset, $0.offset) < ($1.element.sourceOffset, $1.offset) }.map(\.element)
        let output = NSMutableAttributedString()
        var attachments: [Attachment] = []
        var floatingImages: [FloatAttachment] = []
        var clearances: [FloatEvent] = []
        var spanningImages: [SpanningAttachment] = []
        var imageAlternatives: [ImageAlternative] = []
        var rubyMarks: [RubyMark] = []
        var combinedMarks: [CombinedMark] = []
        var formulaMarks: [EBookLayout.EmbeddedFormula] = []
        var offsets: [OffsetEdit] = []
        var pageBoundaries: [(Int, Bool)] = []
        var boxStarts: [[Int]: Int] = [:]
        var boxes: [Box] = []
        let boxLineFeed = NSAttributedString(string: "\n", attributes: [.ebookHBFont: EBookHBFont(families: ["Helvetica"], size: 1)])
        let blockEnds = Set(authoredBlocks.map(\.element.range.upperBound))
        var trailingImages: [Int: Int] = [:]
        var offset = 0
        for edit in ordered where edit.sourceOffset >= offset {
            output.append(attributed.attributedSubstring(from: NSRange(offset..<edit.sourceOffset)))
            let start = output.length
            let localMode = edit.mode ?? typography.localTextMode(at: edit.sourceOffset)
                ?? (horizontalBlock(at: edit.sourceOffset) == nil ? mode : .horizontal)
            switch edit.value {
            case .pageBoundary(let sided):
                pageBoundaries.append((start, sided))
                offset = edit.sourceOffset
                continue
            case .imageParagraphBoundary(let endsParagraph):
                let sourceHasBreak = edit.sourceOffset == attributed.length
                    || originalText.character(at: edit.sourceOffset) == 0x0a
                if start > 0, output.mutableString.character(at: start - 1) != 0x0a,
                   !endsParagraph || !sourceHasBreak {
                    let key: NSAttributedString.Key = .ebookHBParagraph
                    let attributes = output.attribute(key, at: start - 1, effectiveRange: nil).map { [key: $0] } ?? [:]
                    output.append(NSAttributedString(string: "\n", attributes: attributes))
                }
                if output.length == start {
                    offset = edit.sourceOffset
                    continue
                }
            case .boxEdge(let path, let opening):
                guard let box = typography.flowBoxes[path] else { preconditionFailure("Missing flow box") }
                if start > 0, output.mutableString.character(at: start - 1) != 0x0a { output.append(boxLineFeed) }
                let edge = output.length
                let minimumEdge = 0.5
                var height = opening ? box.topSpace : box.bottomSpace
                // Reserve the unfilled part of a declared content height before the next block.
                if !opening, box.contentHeight > 0, let lower = boxStarts[path], edge > lower + 2 {
                    let content = NSMutableAttributedString(attributedString:
                        output.attributedSubstring(from: NSRange((lower + 2)..<edge)))
                    // Measure to the next block start, including the final paragraph's spacing.
                    content.append(Self.marker(ascent: 1, advance: 0, mode: .horizontal, layoutOnly: true))
                    let measure = try typography.hbText(content, chapter: chapter, mode: .horizontal)
                    let rows = try measure.setter(0..<content.length, extent: max(1, maxAttachmentSize.width)).lines
                    let used = rows.last.map { $0.origin.y - $0.ascent } ?? 0
                    // The synthetic opening line already consumes part of an otherwise empty edge.
                    let extra = max(0, minimumEdge - box.topSpace)
                    height += max(0, min(box.contentHeight, maxAttachmentSize.height) - used - extra)
                }
                // Path-based frames use the run's font size as a minimum line height.
                // A synthetic box edge should reserve only its own height.
                let metrics: [NSAttributedString.Key: Any] = box.contentHeight > 0
                    ? [.ebookHBFont: EBookHBFont(families: ["Helvetica"], size: 1)] : [:]
                output.append(Self.marker(ascent: max(minimumEdge, height), advance: 0, mode: .horizontal,
                                          layoutOnly: true, attributes: metrics))
                if edit.sourceOffset == attributed.length || originalText.character(at: edit.sourceOffset) != 0x0a || opening {
                    output.append(boxLineFeed)
                }
                if opening {
                    boxStarts[path] = edge
                } else if let lower = boxStarts.removeValue(forKey: path) {
                    boxes.append(Box(range: lower..<output.length, style: box, closingEdge: edge))
                }
            case .transformedText(let value, _):
                let attributes = attributed.attributes(at: edit.sourceOffset, effectiveRange: nil)
                output.append(NSAttributedString(string: value, attributes: attributes))
            case .listMarker(let marker):
                let attributes = attributed.attributes(at: edit.sourceOffset, effectiveRange: nil)
                output.append(NSAttributedString(string: marker + "\t", attributes: attributes))
            case .lineBreak, .rubyJoiner:
                let isJoiner = if case .rubyJoiner = edit.value { true } else { false }
                let index = min(max(0, edit.sourceOffset - 1), attributed.length - 1)
                let style = index >= 0 ? attributed.attributes(at: index, effectiveRange: nil) : [:]
                output.append(NSAttributedString(string: isJoiner ? "\u{2060}" : "\n", attributes: style))
            case let .image(reference, size, speech, link, paragraph):
                attachments.append(.init(reference: reference, layoutOffset: output.length, size: size, speech: speech, link: link))
                let ascent = localMode == .horizontal ? size.height : size.width
                let advance = localMode == .horizontal ? size.width : size.height
                let attributes: [NSAttributedString.Key: Any] = paragraph.map {
                    [.ebookHBParagraph: $0]
                } ?? [:]
                output.append(Self.marker(ascent: ascent, advance: advance, mode: localMode, attributes: attributes))
            case .floatingImage(var item):
                item.offset = output.length
                floatingImages.append(item)
                let index = min(edit.sourceOffset, attributed.length - 1)
                let style = index >= 0 ? attributed.attributes(at: index, effectiveRange: nil) : [:]
                output.append(Self.marker(ascent: 0, advance: 0, mode: mode, layoutOnly: true, attributes: style))
            case .clearFloat(let side):
                clearances.append(.clearance(start, side))
                offset = edit.sourceRange.upperBound
                continue
            case .spanningImage(var item):
                item.offset = start
                spanningImages.append(item)
                output.append(Self.marker(ascent: 0, advance: 0, mode: mode, layoutOnly: true))
            case let .imageAlternative(value, inline, link, speech, usesDisplayedLabel):
                let leading = inline && start > 0 && Self.needsSpace(nextTo: output.mutableString.character(at: start - 1))
                let trailing = inline && edit.sourceOffset < originalText.length
                    && Self.needsSpace(nextTo: originalText.character(at: edit.sourceOffset))
                let display = (leading ? " " : "") + value + (trailing ? " " : "")
                let replacement = typography.imageAlternative(display, at: edit.sourceOffset, mode: localMode)
                replacement.addAttribute(Self.imageAlternativeKey, value: true, range: NSRange(location: 0, length: replacement.length))
                output.append(replacement)
                imageAlternatives.append(ImageAlternative(layoutRange: start..<output.length, link: link, text: display,
                                                          speech: speech, usesDisplayedLabel: usesDisplayedLabel))
            case .rubyMarker(let group):
                rubyMarks.append(.init(group: group, layoutOffset: output.length))
                output.append(Self.marker(ascent: group.reservedAscent, advance: 0, mode: localMode))
            case .combined(let group):
                combinedMarks.append(.init(group: group, layoutOffset: start))
                var style = attributed.attributes(at: edit.sourceOffset, effectiveRange: nil)
                style[.init(TextAttribute.underlineColor as String)] = style[.init(TextAttribute.foregroundColor as String)]
                output.append(Self.marker(ascent: group.em - group.descent, descent: group.descent, advance: group.em,
                                          mode: localMode, attributes: style))
            case .formula(var item):
                item.layoutOffset = output.length
                formulaMarks.append(item)
                let attributes = attributed.attributes(at: edit.sourceOffset, effectiveRange: nil)
                output.append(Self.marker(ascent: item.ascent * item.pageScale, descent: item.descent * item.pageScale,
                                          advance: item.width * item.pageScale, mode: localMode, attributes: attributes))
            }
            offsets.append(OffsetEdit(source: edit.sourceRange, layout: start..<output.length))
            if edit.mode == .horizontal, blockEnds.contains(edit.sourceOffset) { trailingImages[edit.sourceOffset] = output.length }
            offset = edit.sourceRange.upperBound
        }
        output.append(attributed.attributedSubstring(from: NSRange(offset..<attributed.length)))
        // Slide through whitespace once. Adjacent markers then share one offset.
        let ink = CharacterSet.whitespacesAndNewlines.inverted
        let laidOutString = output.mutableString
        var boundaries: [Int] = []
        var nextContent = 0
        var sides = Set<Int>()
        for (boundary, sided) in pageBoundaries {
            if boundary < nextContent {
                if sided { sides.insert(nextContent) }
                continue
            }
            let remaining = NSRange(boundary..<output.length)
            let next = laidOutString.rangeOfCharacter(from: ink, options: [], range: remaining).location
            nextContent = next == NSNotFound ? output.length : next
            if sided { sides.insert(nextContent) }
            if boundaries.last != nextContent { boundaries.append(nextContent) }
        }
        let firstContent = laidOutString.rangeOfCharacter(from: ink).location
        let leadingBreak = firstContent != NSNotFound && boundaries.first == firstContent
        startsOnNewPage = leadingBreak
        sidedBreaks = sides
        sidedOpening = sides.contains(firstContent)
        endsWithPageBreak = boundaries.last == output.length
        authoredPageBoundaries = leadingBreak ? Array(boundaries.dropFirst()) : boundaries
        var flowing: NSMutableAttributedString?
        var concealed: [Range<Int>] = []
        for index in floatingImages.indices {
            guard var caption = floatingImages[index].caption else { continue }
            let lower = Self.layoutOffset(forSource: caption.source.lowerBound, affinity: .after, edits: offsets)
            let upper = Self.layoutOffset(forSource: caption.source.upperBound, affinity: .before, edits: offsets)
            caption.layout = lower..<upper
            caption.end = upper < output.length && output.mutableString.character(at: upper) == 0x0a ? upper + 1 : upper
            floatingImages[index].caption = caption
            concealed.append(floatingImages[index].offset..<caption.end)
            if flowing == nil { flowing = NSMutableAttributedString(attributedString: output) }
            // Keep HarfBuzz's indices aligned with the original layout while the caption is drawn in the float.
            let range = lower..<caption.end
            let markerStyle = Self.marker(ascent: 0, advance: 0, mode: mode, layoutOnly: true).attributes(at: 0, effectiveRange: nil)
            let hidden = NSAttributedString(string: String(repeating: "\u{2060}", count: range.count), attributes: markerStyle)
            flowing?.replaceCharacters(in: NSRange(range), with: hidden)
        }
        self.attachments = attachments
        hasLinkedInlineImages = attachments.contains { $0.link != nil }
        hasImageLabels = attachments.contains { $0.speech != nil }
        self.floatingImages = floatingImages
        // At a shared offset clearance comes before the image's layout marker.
        floatEvents = (clearances + floatingImages.map(FloatEvent.image)).sorted { $0.offset < $1.offset }
        concealedCaptions = concealed
        self.spanningImages = spanningImages
        self.imageAlternatives = imageAlternatives
        self.rubyMarks = rubyMarks
        readingsByBaseEnd = chapter.rubyReadings.sorted { $0.base.upperBound < $1.base.upperBound }
        self.combinedMarks = combinedMarks
        self.formulaMarks = formulaMarks
        self.offsets = offsets
        self.boxes = boxes.sorted { $0.range.lowerBound < $1.range.lowerBound }
        var blocks: [HorizontalBlock] = []
        for style in authoredBlocks {
            let source = style.element.range
            let lower = Self.layoutOffset(forSource: source.lowerBound, affinity: .before, edits: offsets)
            var upper = trailingImages[source.upperBound] ?? Self.layoutOffset(forSource: source.upperBound, affinity: .before, edits: offsets)
            if upper < output.length, output.mutableString.character(at: upper) == 0x0a {
                // This separator joins the horizontal frame even when it inherited the vertical body style.
                let forms = NSAttributedString.Key(TextAttribute.verticalForms as String)
                let separator = NSRange(location: upper, length: 1)
                output.addAttribute(forms, value: false, range: separator)
                flowing?.addAttribute(forms, value: false, range: separator)
                upper += 1
            }
            let start = max(lower, blocks.last?.range.upperBound ?? 0)
            if start < upper { blocks.append(.init(style: style, range: start..<upper)) }
        }
        horizontalBlocks = blocks
        self.attributed = NSAttributedString(attributedString: output)
        flowText = flowing.map { NSAttributedString(attributedString: $0) } ?? self.attributed
        hb = try typography.hbText(self.attributed, chapter: chapter, mode: mode)
        hbFlow = flowing != nil
            ? try EBookHBText(flowText, embedded: [], mode: mode, resources: hb.fonts) : hb
    }

    /**
     * @brief 将排版属性字符串中的 UTF-16 偏移量反向映射回章节源逻辑文本偏移量。
     *
     * @param offset 排版字符串中的 UTF-16 偏移。
     * @return 对应的章节源逻辑文本 UTF-16 偏移。
     */
    func sourceOffset(forLayout offset: Int) -> Int {
        let index = EBookLayout.lowerBound(offsets.count) { offsets[$0].layout.upperBound > offset }
        if index < offsets.count, offsets[index].layout.contains(offset) { return offsets[index].source.lowerBound }
        guard index > 0 else { return offset }
        let previous = offsets[index - 1]
        return offset + previous.source.upperBound - previous.layout.upperBound
    }

    /**
     * @brief 将章节源逻辑文本偏移量映射为排版属性字符串中的 UTF-16 偏移量。
     *
     * @param offset 章节源逻辑文本 UTF-16 偏移。
     * @param affinity 边界亲和方向（`.before` 落在同位置插入项之前，`.after` 落在之后）。
     * @return 对应的排版字符串 UTF-16 偏移。
     */
    func layoutOffset(forSource offset: Int, affinity: TextAffinity) -> Int {
        Self.layoutOffset(forSource: offset, affinity: affinity, edits: offsets)
    }

    /**
     * @brief 基于给定的偏移编辑记录数组，通过二分查找将源文本偏移量映射为排版字符串偏移量。
     *
     * @param offset 章节源逻辑文本 UTF-16 偏移。
     * @param affinity 边界亲和方向。
     * @param offsets 按序排列的偏移编辑记录列表。
     * @return 对应的排版字符串 UTF-16 偏移。
     */
    private static func layoutOffset(forSource offset: Int, affinity: TextAffinity, edits offsets: [OffsetEdit]) -> Int {
        let index = EBookLayout.lowerBound(offsets.count) {
            let source = offsets[$0].source
            return source.upperBound > offset || (source.isEmpty && source.lowerBound == offset && affinity == .before)
        }
        if index < offsets.count, offsets[index].source.contains(offset) {
            let edit = offsets[index]
            return offset > edit.source.lowerBound && affinity == .before ? edit.layout.upperBound : edit.layout.lowerBound
        }
        guard index > 0 else { return offset }
        let previous = offsets[index - 1]
        return offset + previous.layout.upperBound - previous.source.upperBound
    }

    /**
     * @brief 查找覆盖指定排版偏移的图片替代文本项。
     *
     * @param offset 排版字符串中的 UTF-16 偏移。
     * @return 匹配的 `ImageAlternative`；未命中时返回 `nil`。
     */
    func alternative(at offset: Int) -> ImageAlternative? {
        let index = EBookLayout.lowerBound(imageAlternatives.count) { imageAlternatives[$0].layoutRange.upperBound > offset }
        guard index < imageAlternatives.count, imageAlternatives[index].layoutRange.contains(offset) else { return nil }
        return imageAlternatives[index]
    }

    /**
     * @brief 查询与指定排版范围重叠的全部图片替代文本切片。
     *
     * @param range 排版字符串 UTF-16 范围。
     * @return 重叠的 `ImageAlternative` 切片。
     */
    func alternatives(in range: Range<Int>) -> ArraySlice<ImageAlternative> {
        let start = EBookLayout.lowerBound(imageAlternatives.count) { imageAlternatives[$0].layoutRange.upperBound > range.lowerBound }
        let end = EBookLayout.lowerBound(imageAlternatives.count) { imageAlternatives[$0].layoutRange.lowerBound >= range.upperBound }
        return imageAlternatives[start..<max(start, end)]
    }

    /**
     * @brief 提取指定排版范围的无障碍朗读文本，融合正文、注音读法、图片替代文本及行内图像语音标签。
     *
     * @param range 排版字符串 UTF-16 范围。
     * @param source 章节原始文本底层 `NSString`。
     * @return 拼接完成的无障碍朗读文本。
     */
    func accessibleText(in range: Range<Int>, source: NSString) -> String {
        var chunks: [String] = []
        var offset = range.lowerBound
        func appendSource(upTo end: Int) {
            let original = sourceOffset(forLayout: offset)..<sourceOffset(forLayout: end)
            if !original.isEmpty { chunks.append(accessibleSourceText(in: original, source: source)) }
        }
        var images = alternatives(in: range).compactMap { alternate in
            alternate.spoken(in: range).map { (range: alternate.layoutRange.clamped(to: range), label: $0) }
        }
        for attachment in attachments(in: range) {
            if let speech = attachment.speech {
                let start = attachment.layoutOffset
                images.append((start..<start + 1, " \(speech.label) "))
            }
        }
        for image in images.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            appendSource(upTo: image.range.lowerBound)
            chunks.append(image.label)
            offset = image.range.upperBound
        }
        appendSource(upTo: range.upperBound)
        return chunks.joined()
    }

    /**
     * @brief 提取章节源逻辑文本范围的无障碍朗读文本，并在每个注音基准文本末尾括注其读音。
     *
     * @param range 章节源逻辑文本 UTF-16 范围。
     * @param source 章节原始文本底层 `NSString`。
     * @return 带注音读法括注的朗读文本。
     */
    func accessibleSourceText(in range: Range<Int>, source: NSString) -> String {
        let start = EBookLayout.lowerBound(readingsByBaseEnd.count) { readingsByBaseEnd[$0].base.upperBound > range.lowerBound }
        var result = ""
        var offset = range.lowerBound
        for reading in readingsByBaseEnd[start...] {
            let end = reading.base.upperBound
            guard end <= range.upperBound else { break }
            // Give the reading to the fragment that contains the group's last base character.
            result += source.substring(with: NSRange(offset..<end))
            result += " (\(reading.text.string))"
            offset = end
        }
        result += source.substring(with: NSRange(offset..<range.upperBound))
        return result
    }

    /// @brief 用于在属性字符串上标记图片替代文本区间的私有属性键。
    private static let imageAlternativeKey = NSAttributedString.Key("ReaderImageAlternative")

    /**
     * @brief 判断行内图片替代文本在相邻 UTF-16 编码单元旁是否需要补充空格分隔。
     *
     * @param unit 相邻字符的 UTF-16 编码单元。
     * @return 非空白换行字符时返回 `true`。
     */
    private static func needsSpace(nextTo unit: UInt16) -> Bool {
        UnicodeScalar(unit).map { !CharacterSet.whitespacesAndNewlines.contains($0) } ?? true
    }

    /**
     * @brief 沿 DOM 祖先链向上查找图像元素自身或其外层锚点携带的超链接目标。
     *
     * @param element 目标图像元素。
     * @param chapter 所属章节模型。
     * @return 最近一层有效的超链接；无链接时返回 `nil`。
     */
    private static func imageLink(_ element: EBookChapter.Element, in chapter: EBookChapter) -> EBookChapter.Link? {
        var current: EBookChapter.Element? = element
        while let node = current {
            if let link = node.link { return link }
            guard !node.path.isEmpty else { break }
            current = chapter.element(at: Array(node.path.dropLast()))
        }
        return nil
    }

    /**
     * @brief 将源逻辑范围映射为包含起始边界插入项的排版字符串范围。
     *
     * @param range 章节源逻辑文本 UTF-16 范围。
     * @return 对应的排版字符串 UTF-16 范围。
     */
    func inclusiveLayoutRange(_ range: Range<Int>) -> Range<Int> {
        layoutOffset(forSource: range.lowerBound, affinity: .before)..<layoutOffset(forSource: range.upperBound, affinity: .before)
    }

    /**
     * @brief 查询落在指定排版范围内的所有行内插图附件切片。
     *
     * @param range 排版字符串 UTF-16 范围。
     * @return 对应的 `Attachment` 切片。
     */
    func attachments(in range: Range<Int>) -> ArraySlice<Attachment> {
        let lower = EBookLayout.lowerBound(attachments.count) { attachments[$0].layoutOffset >= range.lowerBound }
        let upper = EBookLayout.lowerBound(attachments.count) { attachments[$0].layoutOffset >= range.upperBound }
        return attachments[lower..<upper]
    }

    /**
     * @brief 查询落在指定排版范围内的所有浮动插图及清除浮动事件切片。
     *
     * @param range 排版字符串 UTF-16 范围。
     * @return 对应的 `FloatEvent` 切片。
     */
    func floatEvents(in range: Range<Int>) -> ArraySlice<FloatEvent> {
        let lower = EBookLayout.lowerBound(floatEvents.count) { floatEvents[$0].offset >= range.lowerBound }
        let upper = EBookLayout.lowerBound(floatEvents.count) { floatEvents[$0].offset >= range.upperBound }
        return floatEvents[lower..<upper]
    }

    /**
     * @brief 判断指定排版偏移是否位于被主文本流隐藏的浮动图注区间内。
     *
     * @param offset 排版字符串 UTF-16 偏移。
     * @return 位于隐藏图注范围内时返回 `true`。
     */
    func isConcealedCaption(at offset: Int) -> Bool {
        let index = EBookLayout.lowerBound(concealedCaptions.count) { concealedCaptions[$0].upperBound > offset }
        return index < concealedCaptions.count && concealedCaptions[index].contains(offset)
    }

    /**
     * @brief 将强制分页锚点的源偏移转换为安全的排版分页偏移，避免将浮动图组或跨栏图与图注拦腰切断。
     *
     * @param offset 章节源逻辑文本 UTF-16 偏移。
     * @return 调整至所属浮动/跨栏插图起始位置（或对应排版位置）的分页断点偏移。
     */
    func pageBreak(forSource offset: Int) -> Int {
        let position = layoutOffset(forSource: offset, affinity: .before)
        if let image = floatingImages.last(where: { $0.offset < position && position < $0.end }) {
            return image.offset
        }
        if let image = spanningImages.last(where: { $0.offset < position }),
           let caption = image.caption, position < layoutOffset(forSource: caption.upperBound, affinity: .before) {
            return image.offset
        }
        return position
    }

    /**
     * @brief 查找指定排版范围内按顺序出现的首个跨栏插图附件。
     *
     * @param range 排版字符串 UTF-16 范围。
     * @return 首个命中的 `SpanningAttachment`；范围内无跨栏插图时返回 `nil`。
     */
    func nextSpan(in range: Range<Int>) -> SpanningAttachment? {
        let index = EBookLayout.lowerBound(spanningImages.count) { spanningImages[$0].offset >= range.lowerBound }
        guard index < spanningImages.count, range.contains(spanningImages[index].offset) else { return nil }
        return spanningImages[index]
    }

    /**
     * @brief 查找直接包裹给定元素的所属 `<figure>` 祖先元素（允许中间间隔 `a`、`p`、`div`、`span`）。
     *
     * @param element 目标元素。
     * @param chapter 所属章节模型。
     * @return 匹配的 `<figure>` 元素；无合适 `<figure>` 祖先时返回 `nil`。
     */
    private static func figure(for element: EBookChapter.Element, in chapter: EBookChapter) -> EBookChapter.Element? {
        var path = element.path
        while !path.isEmpty {
            path.removeLast()
            guard let parent = chapter.element(at: path) else { break }
            if parent.name == "figure" { return parent }
            if !["a", "p", "div", "span"].contains(parent.name) { break }
        }
        return nil
    }

    /**
     * @brief 评估双栏横排下的块级图像是否应按跨栏插图（`column-span: all` 或自然宽度超出单栏）排布，并计算其尺寸。
     *
     * @param element 图像元素。
     * @param reference 插图资源引用。
     * @param original 图像固有尺寸。
     * @param wholePage 跨双栏的整页内容区尺寸。
     * @param column 单栏尺寸。
     * @param block 该图像是否按块级元素处理。
     * @param figure 可选的所属 `<figure>` 元素。
     * @param caption 可选的随附 `<figcaption>` 源文本范围。
     * @param chapter 所属章节模型。
     * @param css 章节 CSS 样式表。
     * @param attributes 章节排版属性字符串（用于解析 `em` 字号）。
     * @return 符合跨栏条件时返回 `SpanningAttachment`；否则返回 `nil`。
     */
    private static func spanningImage(_ element: EBookChapter.Element, reference: EBookReference, original: Size2D,
                                      wholePage: Size2D, column: Size2D, block: Bool, figure: EBookChapter.Element?,
                                      caption: Range<Int>?, chapter: EBookChapter, css: EBookCSS,
                                      attributes: NSAttributedString) -> SpanningAttachment? {
        let style = css.declarations(for: element)
        guard style["display"] != "none", style["float"] == nil || style["float"] == "none" else { return nil }
        let span = style["column-span"] ?? figure.flatMap { css.declarations(for: $0)["column-span"] }
        let authored = span == "all"
        guard authored || (span == nil && (block || figure != nil || style["display"] == "block")) else { return nil }
        var path = element.path
        while !path.isEmpty {
            path.removeLast()
            if chapter.element(at: path)?.name == "table" { return nil }
        }
        let index = min(element.range.lowerBound, attributes.length - 1)
        let em = EBookFont.read(attributes, at: index)?.size ?? 18
        let widthBase = authored ? wholePage.width : column.width
        let maxWidth = EBookFixedPage.length(style["max-width"], relative: widthBase, em: em) ?? wholePage.width
        let maxHeight = EBookFixedPage.length(style["max-height"], relative: wholePage.height, em: em) ?? wholePage.height
        let width = EBookFixedPage.length(style["width"] ?? element.attributes["width"], relative: widthBase, em: em)
        let height = EBookFixedPage.length(style["height"] ?? element.attributes["height"], relative: wholePage.height, em: em)
        let requested = width ?? height.map { $0 * original.width / original.height } ?? original.width
        let naturalWidth = min(requested, maxWidth, min(maxHeight, wholePage.height) * original.width / original.height, wholePage.width)
        guard naturalWidth > 0, authored || naturalWidth > column.width + 1 else { return nil }
        let size = Size2D(width: naturalWidth, height: naturalWidth * original.height / original.width)
        return SpanningAttachment(reference: reference, size: size, link: Self.imageLink(element, in: chapter),
                                  caption: caption, speech: EBookLayout.ImageSpeech.authored(for: element, in: chapter, css: css))
    }

    /**
     * @brief 查询落在指定排版范围内的所有注音标记切片。
     *
     * @param range 排版字符串 UTF-16 范围。
     * @return 对应的 `RubyMark` 切片。
     */
    func rubies(in range: Range<Int>) -> ArraySlice<RubyMark> {
        let lower = EBookLayout.lowerBound(rubyMarks.count) { rubyMarks[$0].layoutOffset >= range.lowerBound }
        let upper = EBookLayout.lowerBound(rubyMarks.count) { rubyMarks[$0].layoutOffset >= range.upperBound }
        return rubyMarks[lower..<upper]
    }

    /**
     * @brief 查询落在指定排版范围内的所有竖排纵中横标记切片。
     *
     * @param range 排版字符串 UTF-16 范围。
     * @return 对应的 `CombinedMark` 切片。
     */
    func combinations(in range: Range<Int>) -> ArraySlice<CombinedMark> {
        let lower = EBookLayout.lowerBound(combinedMarks.count) { combinedMarks[$0].layoutOffset >= range.lowerBound }
        let upper = EBookLayout.lowerBound(combinedMarks.count) { combinedMarks[$0].layoutOffset >= range.upperBound }
        return combinedMarks[lower..<upper]
    }

    /**
     * @brief 查询落在指定排版范围内的所有嵌入式数学公式切片。
     *
     * @param range 排版字符串 UTF-16 范围。
     * @return 对应的 `EmbeddedFormula` 切片。
     */
    func formulas(in range: Range<Int>) -> ArraySlice<EBookLayout.EmbeddedFormula> {
        let lower = EBookLayout.lowerBound(formulaMarks.count) { formulaMarks[$0].layoutOffset >= range.lowerBound }
        let upper = EBookLayout.lowerBound(formulaMarks.count) { formulaMarks[$0].layoutOffset >= range.upperBound }
        return formulaMarks[lower..<upper]
    }

    /**
     * @brief 解析浮动元素的 CSS 四周外边距，若作者未声明任何边距则使用默认单侧与底部环绕间距。
     *
     * @param style 元素的 CSS 声明字典。
     * @param column 所在文本栏尺寸。
     * @param viewport 视口总尺寸。
     * @param em 当前字体 `em` 基准字号。
     * @param left 是否左浮动。
     * @return 解析得到的 `EBookBoxInsets` 外边距。
     */
    private static func floatMargins(_ style: [String: String], column: Size2D, viewport: Size2D, em: Double,
                                     left: Bool) -> EBookBoxInsets {
        let sides = EBookBoxBorder.Side.allCases.map { style["margin-\($0.rawValue)"] }
        guard sides.contains(where: { $0 != nil }) else {
            let gap = FloatAttachment.gap(in: column)
            return .init(right: left ? gap : 0, bottom: gap, left: left ? 0 : gap)
        }
        let points = sides.map { value in
            value.flatMap { EBookCSSMeasurement($0, allowsViewportUnits: true) }?
                .resolve(relative: column.width, em: em, viewport: viewport) ?? 0
        }
        return .init(top: points[0], right: points[1], bottom: points[2], left: points[3])
    }

    /**
     * @brief 为声明了 `float` 属性的独立 `<img>` 元素构建浮动插图附件模型（排除表格内的图像）。
     *
     * @param element 目标图像元素。
     * @param reference 插图资源引用。
     * @param original 图像固有尺寸。
     * @param column 所在文本栏尺寸。
     * @param viewport 视口总尺寸。
     * @param chapter 所属章节模型。
     * @param css 章节 CSS 样式表。
     * @param attributes 章节属性字符串。
     * @return 符合浮动排布条件时返回 `FloatAttachment`；否则返回 `nil`。
     */
    private static func floatingImage(_ element: EBookChapter.Element, reference: EBookReference, original: Size2D,
                                      column: Size2D, viewport: Size2D, chapter: EBookChapter, css: EBookCSS,
                                      attributes: NSAttributedString) -> FloatAttachment? {
        let declarations = css.declarations(for: element)
        let index = min(element.range.lowerBound, attributes.length - 1)
        let style = index >= 0 ? attributes.attributes(at: index, effectiveRange: nil) : [:]
        guard let left = floatLeft(declarations["float"], element: element, attributes: style) else { return nil }

        var link = element.link
        var path = element.path
        while !path.isEmpty {
            path.removeLast()
            guard let parent = chapter.element(at: path) else { break }
            if parent.name == "table" { return nil }
            link = link ?? parent.link
        }
        let font = EBookFont.read(style)?.size ?? 18
        func dimension(_ value: String?, relative: Double) -> Double? {
            guard let dimension = EBookFixedPage.length(value, relative: relative, em: font), dimension > 0 else { return nil }
            return dimension
        }
        let width = dimension(declarations["width"] ?? element.attributes["width"], relative: column.width)
        let height = dimension(declarations["height"] ?? element.attributes["height"], relative: column.height)
        let maxWidth = dimension(declarations["max-width"], relative: column.width) ?? column.width
        let maxHeight = dimension(declarations["max-height"], relative: column.height) ?? column.height
        let margin = floatMargins(declarations, column: column, viewport: viewport, em: font, left: left)
        let limit = FloatAttachment.contentLimit(in: column, margin: margin)
        let requestedScale = width.map { $0 / original.width } ?? height.map { $0 / original.height } ?? 1
        let scale = min(requestedScale, maxWidth / original.width, maxHeight / original.height,
                        limit.width / original.width, limit.height / original.height)
        guard scale > 0 else { return nil }
        let size = Size2D(width: original.width * scale, height: original.height * scale)
        let speech = EBookLayout.ImageSpeech.authored(for: element, in: chapter, css: css)
        return FloatAttachment(images: [.init(reference: reference, size: size, link: link, speech: speech)], size: size, left: left, margin: margin,
                               clearance: floatClearance(declarations["clear"], element: element, attributes: style))
    }

    /**
     * @brief 解析 CSS `clear` 属性值（含逻辑方向 `inline-start`/`inline-end`）为 `FloatClearance`。
     *
     * @param value CSS `clear` 属性原始值。
     * @param element 目标元素。
     * @param attributes 对应位置的属性字典（用于推断段落基准书写方向）。
     * @return 解析后的浮动清除方向；无效值返回 `nil`。
     */
    private static func floatClearance(_ value: String?, element: EBookChapter.Element,
                                       attributes: [NSAttributedString.Key: Any]) -> FloatClearance? {
        if value?.lowercased() == "both" || value?.lowercased() == "all" { return .both }
        return floatLeft(value, element: element, attributes: attributes).map { $0 ? .left : .right }
    }

    /**
     * @brief 将 CSS `float`/`clear` 方向关键字结合段落 RTL/LTR 书写方向解析为是否靠左。
     *
     * @param value CSS 方向关键字（`left`、`right`、`inline-start`、`inline-end`）。
     * @param element 目标元素。
     * @param attributes 对应位置的属性字典。
     * @return 靠左返回 `true`，靠右返回 `false`，非有效方向返回 `nil`。
     */
    private static func floatLeft(_ value: String?, element: EBookChapter.Element,
                                  attributes: [NSAttributedString.Key: Any]) -> Bool? {
        var direction = ParagraphDirection.natural
        if let paragraph = attributes[.ebookHBParagraph] as? EBookHBParagraph {
            direction = switch paragraph.style.direction {
            case .rightToLeft: .rightToLeft
            case .leftToRight: .leftToRight
            default: .natural
            }
        }
        let rightToLeft = direction == .rightToLeft || (direction == .natural && element.direction == "rtl")
        return switch value?.lowercased() {
        case "left": true
        case "right": false
        case "inline-start": !rightToLeft
        case "inline-end": rightToLeft
        default: nil
        }
    }

    /**
     * @brief 为声明了 `float` 的 `<figure>` 元素（可包含多张图像及可选 `<figcaption>`）构建复合浮动附件模型。
     *
     * 会校验图注不含嵌套图像、公式或注音且完整容纳在单栏剩余高度内，并对所有图像统一等比缩放适配。
     *
     * @param figure `<figure>` 元素。
     * @param images 该 `<figure>` 下收集到的全部 `<img>` 子元素。
     * @param caption 可选的首个 `<figcaption>` 元素。
     * @param column 所在文本栏尺寸。
     * @param viewport 视口总尺寸。
     * @param chapter 所属章节模型。
     * @param typography 章节排版对象。
     * @param css 章节 CSS 样式表。
     * @param dimensions 获取元素固有尺寸的闭包。
     * @return 符合复合浮动条件时返回 `FloatAttachment`；否则返回 `nil`。
     */
    private static func floatingFigure(_ figure: EBookChapter.Element, images: [EBookChapter.Element],
                                       caption: EBookChapter.Element?, column: Size2D, viewport: Size2D, chapter: EBookChapter,
                                       typography: EBookTypography, css: EBookCSS,
                                       dimensions: (EBookChapter.Element) -> Size2D) throws -> FloatAttachment? {
        let style = css.declarations(for: figure)
        let source = chapter.text.string as NSString
        let index = min(caption?.range.lowerBound ?? figure.range.lowerBound, typography.attributed.length - 1)
        let attributes = index >= 0 ? typography.attributed.attributes(at: index, effectiveRange: nil) : [:]
        guard style["display"] != "none", let left = floatLeft(style["float"], element: figure, attributes: attributes) else { return nil }
        var path = figure.path
        while !path.isEmpty {
            path.removeLast()
            if let ancestor = chapter.element(at: path), ["table", "figcaption"].contains(ancestor.name) { return nil }
        }
        if let caption {
            let range = caption.range
            guard figure.range.lowerBound <= range.lowerBound, range.upperBound <= figure.range.upperBound,
                  source.substring(with: NSRange(figure.range.lowerBound..<range.lowerBound)).allSatisfy(\.isWhitespace),
                  source.substring(with: NSRange(range.upperBound..<figure.range.upperBound)).allSatisfy(\.isWhitespace),
                  images.allSatisfy({ $0.range.lowerBound <= range.lowerBound }),
                  !chapter.formulas.contains(where: { $0.range.overlaps(range) }),
                  !typography.rubyGroups.contains(where: { $0.base.overlaps(range) }),
                  !chapter.elements.contains(where: { $0.name == "img" && $0.path.starts(with: caption.path) }) else { return nil }
        } else if !figure.range.isEmpty { return nil }

        let available = images.compactMap { element -> FloatAttachment.Image? in
            guard !element.isFormula, let reference = element.image else { return nil }
            let natural = dimensions(element)
            guard natural.width > 0, natural.height > 0 else { return nil }
            let speech = EBookLayout.ImageSpeech.authored(for: element, in: chapter, css: css)
            return .init(reference: reference, size: natural, link: imageLink(element, in: chapter), speech: speech)
        }
        guard !available.isEmpty, available.count == images.count else { return nil }
        let em = EBookFont.read(attributes)?.size ?? 18
        let margin = floatMargins(style, column: column, viewport: viewport, em: em, left: left)
        let limit = FloatAttachment.contentLimit(in: column, margin: margin)
        let maxWidth = EBookFixedPage.length(style["max-width"], relative: column.width, em: em) ?? column.width
        let chosen = EBookFixedPage.length(style["width"], relative: column.width, em: em) ?? available.map(\.size.width).max()!
        let width = min(chosen, maxWidth, limit.width)
        guard width > 1 else { return nil }
        var label: FloatAttachment.Caption?
        if let sourceRange = caption?.range {
            let text = typography.attributed.attributedSubstring(from: NSRange(sourceRange))
            let rect: Rect2D
            let hb = try EBookHBText(text, embedded: typography.embeddedFonts, mode: .horizontal)
            let size = try hb.measure(0..<text.length, extent: width)
            rect = Rect2D(x: 0, y: 0, width: width, height: ceil(size.height) + 4)
            guard rect.height < limit.height else { return nil }
            label = .init(source: sourceRange, height: rect.height)
        }
        let spacing = FloatAttachment.gap(in: column) / 2
        let spaces = Double(available.count - (label == nil ? 1 : 0)) * spacing
        let heightForImages = limit.height - spaces - (label?.height ?? 0)
        guard heightForImages > 1 else { return nil }
        let widths = available.map { min(1, width / $0.size.width) }
        let naturalHeight = zip(available, widths).reduce(Double(0)) { $0 + $1.0.size.height * $1.1 }
        let fit = min(1, heightForImages / naturalHeight)
        let placed = zip(available, widths).map { item, width in
            let scale = width * fit
            let size = Size2D(width: item.size.width * scale, height: item.size.height * scale)
            return FloatAttachment.Image(reference: item.reference, size: size, link: item.link, speech: item.speech)
        }
        return FloatAttachment(images: placed, size: Size2D(width: width, height: naturalHeight * fit + spaces + (label?.height ?? 0)),
                               left: left, margin: margin, clearance: floatClearance(style["clear"], element: figure, attributes: attributes),
                               spacing: spacing, caption: label)
    }

    /**
     * @brief 为章节中的数学公式构建 `EBookLayout.EmbeddedFormula`（优先采用原生数学排版，无表达式时回退图像）并计算页内缩放比例。
     *
     * @param formula 章节解析出的原始公式模型。
     * @param text 章节属性字符串（用于读取所在位置的字体与前景色）。
     * @param mode 公式所在位置的书写方向模式。
     * @param limit 当前栏位允许的最大尺寸。
     * @param package 所属出版物对象（用于测量回退公式图像尺寸）。
     * @param usesBundledMathFonts 是否为未指定公式字体的 MathML 使用应用内置数学字体。
     * @return 构建完成的 `EmbeddedFormula`。
     */
    private static func formula(_ formula: EBookFormula, in text: NSAttributedString, mode: EBookWritingMode, embedded: [HBFonts],
                                limit: Size2D, package: any LayoutPublication,
                                usesBundledMathFonts: Bool) -> EBookLayout.EmbeddedFormula {
        let attributes = text.attributes(at: formula.range.lowerBound, effectiveRange: nil)
        let font = EBookFont.read(attributes)!
        let color = attributes[.init(TextAttribute.foregroundColor as String)]! as! RGBColor
        let drawing: EBookLayout.EmbeddedFormula.Drawing
        let size: Size2D
        let ascent: Double
        if formula.expression == nil, let image = formula.fallbackImage, let dimensions = try? EBookLayout.imageSize(image, in: package) {
            drawing = .image(image)
            size = dimensions
            ascent = dimensions.height
        } else {
            let math = EBookMathLayout(formula.expression ?? .token(formula.description, .text),
                                       resolvedFont: font, color: color, display: formula.display, embedded: embedded,
                                       usesBundledMathFonts: usesBundledMathFonts && formula.expression != nil)
            drawing = .math(math)
            size = Size2D(width: math.width, height: math.ascent + math.descent)
            ascent = math.ascent
        }
        let inline = mode == .horizontal ? limit.width : limit.height
        let cross = mode == .horizontal ? limit.height : limit.width
        let scale = min(1, max(1, inline - 4) / size.width, max(1, cross - 24) / size.height)
        return EBookLayout.EmbeddedFormula(formula: formula, layoutOffset: 0, drawing: drawing, width: size.width,
                                               ascent: ascent, descent: size.height - ascent, pageScale: scale)
    }

    /**
     * @brief 创建一个带有透明前景色与自定义 `AttachmentMetrics` 排版度量的对象替换字符（`U+FFFC`）属性字符串。
     *
     * @param ascent 占位符基线以上的升部高度。
     * @param descent 占位符基线以下的降部深度，默认为 `0`。
     * @param advance 占位符沿行方向的进距宽度。
     * @param mode 所在书写方向模式（竖排时启用 `TextAttribute.verticalForms`）。
     * @param attributes 继承的附加属性字典，默认为空。
     * @return 长度为 1 的占位符 `NSAttributedString`。
     */
    private static func marker(ascent: Double, descent: Double = 0, advance: Double, mode: EBookWritingMode,
                               layoutOnly: Bool = false,
                               attributes: [NSAttributedString.Key: Any] = [:]) -> NSAttributedString {
        var style = attributes
        style[.init(TextAttribute.foregroundColor as String)] = RGBColor(gray: 0, alpha: 0)
        style[.init(TextAttribute.verticalForms as String)] = mode != .horizontal
        let metrics = AttachmentMetrics(ascent: ascent, descent: descent, advance: advance)
        if layoutOnly { style[Self.layoutOnly] = true }
        style[.ebookAttachmentMetrics] = metrics
        return NSAttributedString(string: "\u{fffc}", attributes: style)
    }
}

/**
 * @brief 保存行内占位符的升部、降部和进距。
 */
final class AttachmentMetrics {
    /// @brief 占位符的升部高度（逻辑点）。
    let ascent: Double
    /// @brief 占位符的降部深度（逻辑点）。
    let descent: Double
    /// @brief 占位符沿行进方向的宽度（逻辑点）。
    let advance: Double

    /**
     * @brief 创建内联附件度量载体。
     *
     * @param ascent 升部高度。
     * @param descent 降部深度。
     * @param advance 沿行进距宽度。
     */
    init(ascent: Double, descent: Double, advance: Double) {
        self.ascent = ascent
        self.descent = descent
        self.advance = advance
    }

}


/**
 * @brief 扩展 `LayoutDecoration` 以提供 EPUB 排版渲染默认使用的装饰墨色。
 */
public extension LayoutDecoration {
    /// @brief 下划线标注默认使用的朱红色墨水 `RGBColor`。
    static var underlineInk: RGBColor { RGBColor(red: 1, green: 59.0 / 255, blue: 51.0 / 255, alpha: 1) }
}

extension LayoutDecoration {
    package static var selectionInk: RGBColor { RGBColor(red: 0.97, green: 0.77, blue: 0.19, alpha: 0.42) }
}

/**
 * @brief 扩展 `LayoutDecoration.Color` 以提供面向 EPUB 渲染的 `RGBColor` 转换。
 */
public extension LayoutDecoration.Color {
    /**
     * @brief 将语义高亮颜色转换为对应 RGB 分量与指定不透明度的 `RGBColor`。
     *
     * @param alpha 颜色不透明度（`0...1`），默认为 `1`。
     * @return 用于高亮或下划线绘制的 `RGBColor`。
     */
    func epubColor(alpha: Double = 1) -> RGBColor {
        // Menu swatches converted from the reference display profile to sRGB.
        let rgb: (Double, Double, Double) = switch self {
        case .yellow: (239, 208, 57)
        case .green: (153, 220, 130)
        case .blue: (149, 185, 255)
        case .pink: (255, 155, 180)
        case .purple: (197, 175, 251)
        }
        return RGBColor(red: rgb.0 / 255, green: rgb.1 / 255, blue: rgb.2 / 255, alpha: alpha)
    }

    /// Reflowable text is painted on top of these bands. Keep pale text legible on dark paper.
    func highlightBackground(theme: LayoutAppearance.Theme) -> RGBColor {
        if theme == .dark { return epubColor(alpha: 0.35) }
        if theme == .paper && self != .green { return epubColor() }
        // Apple Books white-page fills, sampled independently of the menu swatches.
        let rgb: (Double, Double, Double) = switch self {
        case .yellow: (255, 219, 0)
        case .green: (131, 223, 118)
        case .blue: (141, 184, 255)
        case .pink: (255, 147, 180)
        case .purple: (202, 171, 255)
        }
        return RGBColor(red: rgb.0 / 255, green: rgb.1 / 255, blue: rgb.2 / 255, alpha: 1)
    }
}

private extension EBookLayout {
    static func paginateHB(_ chapter: EBookHBText, bounds: [Rect2D], mode: EBookWritingMode,
                           viewport: Size2D, range: Range<Int>, opening: Rect2D?, trailingEdge: Int?) throws -> [Page] {
        guard !range.isEmpty, let first = bounds.first else { return [] }
        let vertical = mode != .horizontal
        let setter = try chapter.setter(range, extent: vertical ? first.height : first.width)
        guard setter.lines.count <= 120_000 else { throw PublicationReadError.resourceLimit }
        var pages: [Page] = []
        var index = 0
        var offset = range.lowerBound
        // The setter belongs to this chapter. Break one physical leaf at
        // a time, then group leaves for the existing spread navigation API.
        // An authored break ends this invocation, including an unpaired leaf.
        var columns: [Column] = []
        var start = offset
        while offset < range.upperBound {
            try Task.checkCancellation()
            let carried = pages.isEmpty ? opening : nil
            let slot = carried ?? bounds[columns.count]
            let frame = try setter.frame(startingAt: index, capacity: vertical ? slot.width : slot.height,
                                         origin: slot.origin)
            var lines = frame.lines
            if lines.isEmpty {
                // A single oversize glyph or attachment must still consume its source.
                guard index < setter.lines.count else { throw PublicationReadError.resourceLimit }
                lines = [setter.lines[index]]
            }
            var rows = lines.map { row -> Line in
                var baseline = row.origin
                if frame.lines.isEmpty {
                    baseline = vertical
                        ? Point2D(x: mode == .verticalRightToLeft ? slot.maxX - row.descent : slot.minX + row.ascent,
                                  y: slot.minY + row.origin.y)
                        : Point2D(x: slot.minX + row.origin.x, y: slot.minY + row.ascent)
                }
                return hbLine(row, baseline: baseline, mode: mode)
            }
            // An empty tail of a fixed-height block must not occupy the next leaf.
            // Consume its layout range so anchors and the closing border stay on this page.
            if let trailingEdge, let last = rows.last, last.layoutRange.upperBound == trailingEdge,
               index + rows.count < setter.lines.count,
               setter.lines[index + rows.count].consumed.bounds == trailingEdge..<range.upperBound {
                let top = min(slot.maxY, last.bounds.maxY)
                rows.append(Line(bounds: Rect2D(x: slot.minX, y: top, width: 1, height: slot.maxY - top),
                                 baseline: Point2D(x: slot.minX, y: slot.maxY),
                                 layoutRange: trailingEdge..<range.upperBound, mode: mode,
                                 hb: setter.lines[index + rows.count]))
            }
            guard let end = rows.last?.layoutRange.upperBound, end > offset else {
                throw PublicationReadError.resourceLimit
            }
            columns.append(Column(bounds: slot, lines: rows))
            index += rows.count
            offset = end
            if carried != nil || columns.count == bounds.count || offset == range.upperBound {
                pages.append(Page(size: viewport, columns: columns, layoutRange: start..<offset))
                columns = []
                start = offset
            }
        }
        return pages
    }
}

extension EBookLayout {
    static func hbLine(_ row: HBLine, baseline: Point2D, mode: EBookWritingMode) -> Line {
        let vertical = mode != .horizontal
        let box = vertical
            ? Rect2D(x: baseline.x - row.ascent, y: baseline.y,
                     width: row.ascent + row.descent, height: max(1, row.advance))
            : Rect2D(x: baseline.x, y: baseline.y - row.ascent,
                     width: max(1, row.advance), height: row.ascent + row.descent)
        return Line(bounds: box, baseline: baseline, layoutRange: row.consumed.bounds, mode: mode,
                    hb: row)
    }

    static func hbLines(_ hb: EBookHBText, range: Range<Int>, rect: Rect2D, mode: EBookWritingMode,
                        alignment: Double? = nil) throws -> [Line] {
        guard !range.isEmpty, !rect.isEmpty else { return [] }
        let vertical = mode != .horizontal
        let setter = try hb.setter(range, extent: vertical ? rect.height : rect.width, mode: mode, alignment: alignment)
        let frame = try setter.frame(capacity: vertical ? rect.width : rect.height, origin: rect.origin)
        return frame.lines.map { hbLine($0, baseline: $0.origin, mode: mode) }
    }

    static func hbCell(_ hb: EBookHBText, range: Range<Int>, extent: Double, mode: EBookWritingMode,
                       alignment: Double) throws -> (lines: [Line], block: Double) {
        guard !range.isEmpty else { return ([], 0) }
        let rows = try hb.setter(range, extent: max(1, extent), mode: mode, alignment: alignment).lines
        let lines = rows.map { hbLine($0, baseline: $0.origin, mode: mode) }
        guard let last = lines.last else { return ([], 0) }
        switch mode {
        case .horizontal: return (lines, last.bounds.maxY)
        case .verticalLeftToRight: return (lines, last.bounds.maxX)
        case .verticalRightToLeft:
            let block = -last.bounds.minX
            return (lines.map { $0.translated(x: block, y: 0) }, block)
        }
    }

    private static func fillHB(_ hb: EBookHBText, layoutText: EBookLayoutText, range: Range<Int>,
                               bounds: [Rect2D], mode: EBookWritingMode, pageHeight: Double,
                               allowClippedLine: Bool) throws -> ColumnSet {
        var offset = range.lowerBound
        var columns: [Column] = []
        var floats: [FloatingImage] = []
        for rect in bounds where offset < range.upperBound && !rect.isEmpty {
            try Task.checkCancellation()
            var placed: [PlacedFloat] = []
            var clearances: [Rect2D] = []
            func fit(to end: Int, adding image: PlacedFloat? = nil) throws -> [Line] {
                guard end > offset else { return [] }
                let holes = placed.map(\.exclusion) + clearances + (image.map { [$0.exclusion] } ?? [])
                return try hb.frame(offset..<end, in: rect, mode: mode,
                                    exclusions: holes).map {
                    hbLine($0, baseline: $0.origin, mode: mode)
                }
            }
            func cleared(_ side: EBookLayoutText.FloatClearance?) -> Double {
                guard let side else { return rect.minY }
                return placed.filter { side.applies(toLeft: $0.left) }.map(\.exclusion.maxY).max() ?? rect.minY
            }
            var lines = try fit(to: range.upperBound)
            for event in layoutText.floatEvents(in: offset..<range.upperBound) {
                let first = event.offset == offset
                let anchor = lines.first { $0.layoutRange.contains(event.offset) }
                guard first || anchor != nil else { break }
                let top = first ? rect.minY : max(rect.minY, anchor?.bounds.minY ?? rect.minY)
                switch event {
                case let .clearance(_, side):
                    let bottom = cleared(side)
                    if bottom > top {
                        clearances.append(Rect2D(x: rect.minX, y: top, width: rect.width, height: bottom - top))
                        lines = try fit(to: range.upperBound)
                    }
                    continue
                case .image(let item):
                    if placed.count < 24, item.end <= range.upperBound,
                       let image = try placeFloat(item, top: max(top, cleared(item.clearance)), bounds: rect,
                            after: placed, pageHeight: pageHeight, hb: layoutText.hb) {
                        let adjusted = try fit(to: range.upperBound, adding: image)
                        if first || (adjusted.last?.layoutRange.upperBound ?? offset) >= item.end {
                            lines = adjusted
                            placed.append(image)
                            continue
                        }
                    }
                    lines = try fit(to: item.offset)
                }
                break
            }
            if lines.isEmpty, placed.isEmpty, allowClippedLine {
                let string = layoutText.flowText.string as NSString
                let end = min(range.upperBound, NSMaxRange(string.rangeOfComposedCharacterSequence(at: offset)))
                if let row = try hb.setter(offset..<end, extent: mode == .horizontal ? rect.width : rect.height,
                                           mode: mode).lines.first {
                    let baseline = mode == .horizontal ? Point2D(x: rect.minX, y: rect.minY + row.ascent)
                        : Point2D(x: mode == .verticalRightToLeft ? rect.maxX - row.descent : rect.minX + row.ascent, y: rect.minY)
                    lines = [hbLine(row, baseline: baseline, mode: mode)]
                }
            }
            if !lines.isEmpty { columns.append(Column(bounds: rect, lines: lines)) }
            columns += placed.compactMap(\.caption)
            floats += placed.flatMap(\.images)
            offset = max(lines.last?.layoutRange.upperBound ?? offset, placed.last?.end ?? offset)
        }
        return ColumnSet(columns: columns, floats: floats, end: offset)
    }
}

extension EBookLayout {
    static func inlineLine(_ value: NSAttributedString, mode: EBookWritingMode, fonts: HBFonts?) throws -> Line {
        guard let fonts else {
            throw PublicationReadError.resourceLimit
        }
        let text = try EBookHBText(value, embedded: [], mode: mode, resources: fonts)
        guard let row = try text.setter(0..<value.length, extent: 1_000_000).lines.first else {
            throw PublicationReadError.resourceLimit
        }
        return hbLine(row, baseline: .zero, mode: mode)
    }
}

extension EBookLayout.Line {
    func horizontalInk() throws -> (Double, Rect2D) {
        guard let hb else { return (0, .null) }
        var bounds = Rect2D.null
        try EBookHBText.paint(hb, at: .init(x: 0, y: 0)) { path, _ in
            let box = try PathMeasure.bounds(of: path, transformedBy: .init(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0))
            bounds = bounds.union(box)
        }
        return (hb.advance, bounds.applying(Affine2D(scaleX: 1, y: -1)))
    }
}

extension EBookLayout.Line {
    func drawEmbeddedText(in context: any BookCanvas) {
        if let hb { EBookHBText.draw(hb, at: baseline, in: context) }
    }
}

private extension EBookPageArtwork.Builder {
    mutating func fill(_ color: RGBColor, in band: EBookLayout.HighlightBand) throws {
        let path = BookPath(roundedRect: band.rect, cornerWidth: band.radius,
                            cornerHeight: band.radius, transform: nil)
        commands.append(.fillPath(try Self.ink(color), path.elements))
    }
}
