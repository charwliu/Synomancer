/**
 * @file EBookSVGImages.swift
 * @brief 以独立视口和样式作用域解析、缓存并绘制作为图像引用的 SVG 文档及其嵌套光栅采样。
 */

import EBookStyles
import CoreGraphics
#if !EBOOK_HB_ONLY
import CoreText
#else
import CoreGraphics
#endif
import Foundation
import SVG

/**
 * @brief 嵌入图像模式下的 SVG 排版与绘制管理器。
 *
 * 作为图像使用的 SVG 拥有独立于阅读页面的视口与样式作用域；本类负责管理其
 * 固定版面布局缓存、嵌套光栅图像尺寸与解码缓存，以及递归绘制与预览生成。
 */
public final class EBookSVGImages {
    /**
     * @brief 单个视口配置下缓存的 SVG 固定页面排版与文本排版器。
     */
    private final class Layout {
        /// @brief 已完成排版的固定页面绘制描述。
        let page: EBookFixedPage
        /// @brief 供文本图层绘制使用的 Core Text 帧排版器。
        let text: NativeFramesetter?

        /**
         * @brief 创建布局缓存项。
         *
         * @param page 固定页面排版结果。
         * @param text 对应的富文本内容。
         */
        init(_ page: EBookFixedPage, text: NSAttributedString?) {
            self.page = page
            #if !EBOOK_HB_ONLY
            self.text = text.map { CTFramesetterCreateWithAttributedString($0) }
            #else
            self.text = nil
            #endif
        }
    }

    /**
     * @brief 封装可选光栅图像尺寸的 `NSCache` 值容器。
     */
    private final class RasterSize {
        /// @brief 解析得到的光栅尺寸；无法读取时为 `nil`。
        let value: CGSize?

        /**
         * @brief 使用可选尺寸初始化缓存容器。
         *
         * @param value 光栅图像尺寸。
         */
        init(_ value: CGSize?) { self.value = value }
    }

    /**
     * @brief 单次 SVG 图像绘制过程中的递归防护与数量配额状态。
     */
    private final class ImageTraversal {
        /// @brief 当前调用栈上正在绘制的 SVG 资源路径集合，用于阻止循环引用。
        var active = Set<String>()
        // A subtree can contain repeated references even when none of its paths form a cycle.
        /// @brief 当前绘制树剩余允许展开的子图像配额，防止无环但指数膨胀的重复引用。
        var remainingImages = 256
    }

    /// @brief 所属出版物抽象接口。
    private let publication: any LayoutPublication
    /// @brief 底层 SVG 静态资源加载与缓存管理器。
    let resources: EBookSVGResources
    /**
     * @brief 供 `NSCache` 持有可选 `SVGScene` 场景缓存结果的引用包装类。
     */
    private final class Artwork {
        /// @brief 缓存的共享 SVG 场景；若该图像需回退至出版物原生绘制则为 `nil`。
        let scene: SVGScene?
        /**
         * @brief 使用可选场景初始化缓存包装器。
         *
         * @param scene 已构建的 `SVGScene` 或 `nil`。
         */
        init(_ scene: SVGScene?) { self.scene = scene }
    }
    /// @brief 仅在当前出版物内按视口与引用缓存的共享 SVG 场景（包含标记为需书内绘制的负缓存）。
    private let artwork = NSCache<NSString, Artwork>()
    /// @brief 按资源路径与目标视口尺寸缓存的固定版式 SVG 渲染结果。
    private let layouts = NSCache<NSString, Layout>()
    /// @brief 按资源路径缓存的嵌套光栅图像尺寸。
    private let rasterSizes = NSCache<NSString, RasterSize>()
    /// @brief 按路径与解码上限缓存的嵌套光栅 `CGImage`。
    private let rasters = NSCache<NSString, CGImage>()

    /**
     * @brief 使用指定出版物初始化 SVG 图像渲染管理器。
     *
     * @param publication 提供资源数据与样式支持的出版物实例。
     */
    private let textBackend: LayoutAppearance.TextBackend

    public init(publication: any LayoutPublication, textBackend: LayoutAppearance.TextBackend = .defaultBackend) {
        self.textBackend = textBackend
        self.publication = publication
        resources = EBookSVGResources(publication: publication)
        layouts.countLimit = 16
        artwork.countLimit = 16
        rasterSizes.countLimit = 256
        rasters.totalCostLimit = 32 * 1024 * 1024
        rasters.countLimit = 32
    }

    /**
     * @brief 检查指定引用是否受当前图像渲染管线支持。
     *
     * @param reference 目标图像资源引用。
     * @return 非 SVG 图像或受支持的 SVG 图像返回 `true`，不受支持的 SVG 返回 `false`。
     */
    func supports(_ reference: EBookReference) -> Bool {
        !publication.isSVGImage(reference) || resources.image(for: reference).supported
    }

    /**
     * @brief 获取 SVG 图像解析后的自然呈现尺寸。
     *
     * @param reference 目标 SVG 资源引用。
     * @return 若资源成功加载为有效 SVG 文档则返回其尺寸，否则返回 `nil`。
     */
    func size(of reference: EBookReference) -> CGSize? {
        guard case .document(_, let size) = resources.image(for: reference) else { return nil }
        return size
    }

    /**
     * @brief 获取 SVG 图像的固有宽高与纵横比信息。
     *
     * @param reference 目标 SVG 资源引用。
     * @return 对应的固有尺寸结构；非 SVG 图像或加载失败时返回 `nil`。
     */
    func intrinsicSize(of reference: EBookReference) -> EBookImageIntrinsicSize? {
        guard publication.isSVGImage(reference), case .document(let document, _) = resources.image(for: reference) else { return nil }
        return document.intrinsicSize
    }

    /**
     * @brief 判断图像引用是否具备可确定的固有纵横比。
     *
     * @param reference 目标图像资源引用。
     * @return 非 SVG 图像或加载失败时默认返回 `true`；有效 SVG 文档返回其 `hasAspectRatio` 标志。
     */
    func hasAspectRatio(_ reference: EBookReference) -> Bool {
        guard publication.isSVGImage(reference), case .document(let document, _) = resources.image(for: reference)
        else { return true }
        return document.hasAspectRatio
    }

    /**
     * @brief 将指定 SVG 图像绘制到目标矩形区域内。
     *
     * @param reference 目标 SVG 资源引用。
     * @param rect 上下文坐标系下的绘制矩形。
     * @param context 目标 Core Graphics 绘制上下文。
     * @param svgImageElement 是否由 SVG `<image>` 元素直接发起绘制（影响视图适配与样式语义）。
     * @return 成功完成绘制返回 `true`；资源无效、不可见或任务取消返回 `false`。
     */
    @discardableResult
    func draw(_ reference: EBookReference, in rect: CGRect, context: CGContext, svgImageElement: Bool) -> Bool {
        drawSVG(reference, in: rect, context: context, svgImageElement: svgImageElement, traversal: ImageTraversal())
    }

    /**
     * @brief 在递归遍历守卫下绘制 SVG 图像及其嵌套子图像。
     *
     * @param reference 目标 SVG 资源引用。
     * @param rect 目标绘制矩形。
     * @param context 目标图形上下文。
     * @param svgImageElement 是否源自 SVG `<image>` 元素。
     * @param traversal 记录活跃调用栈与剩余子图像配额的遍历状态。
     * @return 成功绘制返回 `true`，被循环保护、裁切剔除或加载失败拦截时返回 `false`。
     */
    @discardableResult
    private func drawSVG(_ reference: EBookReference, in rect: CGRect, context: CGContext,
                         svgImageElement: Bool, traversal: ImageTraversal) -> Bool {
        guard !Task.isCancelled, rect.intersects(context.boundingBoxOfClipPath), traversal.active.count < 16,
              traversal.active.insert(reference.path).inserted else { return false }
        defer { traversal.active.remove(reference.path) }
        guard case .document(let document, _) = resources.image(for: reference) else { return false }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        context.translateBy(x: rect.minX, y: rect.minY)
        if EBookSVGReplay.draw != nil, !svgImageElement,
           EBookSVGReplay.replay(sharedArtwork(for: reference, viewport: rect.size), in: context) {
            return true
        }
        guard let layout = layout(for: document, reference: reference, viewport: rect.size,
                                  svgImageElement: svgImageElement) else { return false }
        #if !EBOOK_HB_ONLY
        let drawText: EBookFixedPage.DrawText? = layout.text.map { setter in
            { _, range, rect, mode, canvas in
                EBookFixedPage.drawTextFrame(range, in: rect, mode: mode, using: setter, context: canvas)
            }
        }
        #else
        let drawText: EBookFixedPage.DrawText? = nil
        #endif
        layout.page.draw(in: context, scale: Self.density(in: context), drawText: drawText) { reference, frame, canvas, _, isSVGImageElement, sampling in
            guard !Task.isCancelled, frame.intersects(canvas.boundingBoxOfClipPath),
                  traversal.remainingImages > 0 else { return }
            traversal.remainingImages -= 1
            if self.publication.isSVGImage(reference) {
                self.drawSVG(reference, in: frame, context: canvas, svgImageElement: isSVGImageElement, traversal: traversal)
            } else {
                self.drawRaster(reference, in: frame, context: canvas, sampling: sampling)
            }
        }
        return true
    }

    func sharedArtwork(for reference: EBookReference, viewport: CGSize) -> SVGScene? {
        guard !Task.isCancelled, reference.fragment == nil,
              case .document(let document, _) = resources.image(for: reference), document.view == nil,
              let source = document.artwork else { return nil }
        let key = "\(viewport.width):\(viewport.height):\(reference.imageCacheKey)" as NSString
        if let cached = artwork.object(forKey: key) { return cached.scene }
        let entry = Artwork(try? source.scene(viewport: .init(width: viewport.width, height: viewport.height)))
        guard !Task.isCancelled else { return nil }
        artwork.setObject(entry, forKey: key)
        return entry.scene
    }

    /**
     * @brief 计算图形上下文当前变换矩阵（CTM）下的最大轴向像素密度。
     *
     * @param context Core Graphics 上下文。
     * @return X/Y 两轴基向量长度中的较大值。
     */
    private static func density(in context: CGContext) -> CGFloat {
        let transform = context.ctm
        return max(hypot(transform.a, transform.b), hypot(transform.c, transform.d))
    }

    /**
     * @brief 读取并缓存指定光栅图像资源的原始像素尺寸。
     *
     * @param reference 光栅图像引用（须不含片段标识）。
     * @return 图像尺寸；无效引用、读取失败或任务取消时返回 `nil`。
     */
    private func rasterSize(_ reference: EBookReference) -> CGSize? {
        guard reference.fragment == nil, !Task.isCancelled else { return nil }
        let key = reference.path as NSString
        if let cached = rasterSizes.object(forKey: key) { return cached.value }
        let size = try? EBookLayout.rasterSize(reference, in: publication)
        if !Task.isCancelled { rasterSizes.setObject(RasterSize(size), forKey: key) }
        return size
    }

    /**
     * @brief 按上下文像素密度与采样模式解码并绘制嵌套的光栅图像。
     *
     * @param reference 光栅图像资源引用。
     * @param rect 目标绘制矩形。
     * @param context 目标图形上下文。
     * @param sampling 图像缩放采样策略。
     */
    private func drawRaster(_ reference: EBookReference, in rect: CGRect, context: CGContext,
                            sampling: EBookImageSampling) {
        guard let size = rasterSize(reference) else { return }
        let pixels = max(rect.width, rect.height) * Self.density(in: context)
        guard pixels.isFinite, pixels > 0 else { return }
        let decodeSize = sampling.preservesSourcePixels ? 4096 : max(1, pixels.rounded(.up))
        let maximum = Int(min(max(size.width, size.height), decodeSize, 4096))
        let key = "\(reference.path):\(maximum)" as NSString
        let image: CGImage
        if let cached = rasters.object(forKey: key) {
            image = cached
        } else {
            guard let decoded = EBookLayout.decodedImage(reference, in: publication, maxSize: maximum) else { return }
            image = decoded
            if !Task.isCancelled { rasters.setObject(decoded, forKey: key, cost: decoded.bytesPerRow * decoded.height) }
        }
        sampling.draw(image, in: rect, context: context)
    }

    /**
     * @brief 将指定 SVG 图像渲染为适配给定尺寸上限的离线预览 `CGImage`。
     *
     * @param reference 目标 SVG 资源引用。
     * @param limit 输出位图的最大宽高限制，默认为 `2048 × 2048`。
     * @param background 可选的背景填充色；为 `nil` 时保留透明背景。
     * @return 渲染生成的预览位图；若资源不可用、尺寸非法或任务已取消则返回 `nil`。
     */
    public func preview(_ reference: EBookReference, fitting limit: CGSize = CGSize(width: 2048, height: 2048),
                 background: CGColor? = nil) -> CGImage? {
        guard let size = size(of: reference), size.width > 0, size.height > 0 else { return nil }
        let scale = min(limit.width / size.width, limit.height / size.height)
        guard scale.isFinite, scale > 0 else { return nil }
        let width = max(1, Int(min(limit.width, ceil(size.width * scale))))
        let height = max(1, Int(min(limit.height, ceil(size.height * scale))))
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        if let background {
            bitmap.setFillColor(background)
            bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        bitmap.translateBy(x: 0, y: CGFloat(height))
        bitmap.scaleBy(x: scale, y: -scale)
        guard draw(reference, in: CGRect(origin: .zero, size: size), context: bitmap, svgImageElement: false),
              !Task.isCancelled else { return nil }
        return bitmap.makeImage()
    }

    /**
     * @brief 为给定 SVG 文档与视口尺寸构建或命中缓存的固定页面排版对象。
     *
     * @param document 已解析的 SVG 文档。
     * @param reference 图像资源引用（用于生成缓存键）。
     * @param viewport 目标视口尺寸。
     * @param svgImageElement 是否由 SVG `<image>` 元素发起嵌入。
     * @return 构建或命中的 `Layout` 实例；视口无效、排版失败或任务取消时返回 `nil`。
     */
    private func layout(for document: EBookSVGResources.Document, reference: EBookReference, viewport: CGSize,
                        svgImageElement: Bool) -> Layout? {
        guard viewport.width.isFinite, viewport.height.isFinite, viewport.width > 0, viewport.height > 0,
              !Task.isCancelled else { return nil }
        let key = "\(viewport.width):\(viewport.height):\(svgImageElement):\(reference.imageCacheKey)" as NSString
        if let layout = layouts.object(forKey: key) { return layout }
        var appearance = LayoutAppearance(textBackend: textBackend)
        appearance.restorePublicationTypography()
        appearance.theme = .light
        let css = EBookCSS(embeddedSVG: document.chapter, viewport: viewport)
        var references = Set<String>()
        guard let typography = try? EBookTypography(chapter: document.chapter, stylesheet: css,
                                                          appearance: appearance) else { return nil }
        let hb: EBookHBText?
        if textBackend == .harfBuzz {
            guard let body = try? typography.hbText(typography.attributed, chapter: document.chapter,
                                                   mode: typography.writingMode) else { return nil }
            hb = body
        } else { hb = nil }
        guard let page = try? EBookFixedPage(chapter: document.chapter, css: css,
                text: typography.attributed, hb: hb, definitionText: typography.svgDefinitionText, svgTextInstance: typography.svgTextInstance,
                viewport: viewport, embeddedImage: (viewport, svgImageElement), svgView: document.view, layoutRange: { $0 },
                alternativeText: { typography.imageAlternative($0, at: $1) }, svgImageHasAspectRatio: hasAspectRatio,
                svgIntrinsicSize: intrinsicSize, imageReference: resources.imageReference(_:from:),
                imageSize: { reference in
                    guard references.contains(reference.path) || references.count < 256 else { return nil }
                    references.insert(reference.path)
                    return self.publication.isSVGImage(reference) ? self.size(of: reference) : self.rasterSize(reference)
                }) else { return nil }
        let layout = Layout(page, text: hb == nil ? typography.attributed : nil)
        if !Task.isCancelled { layouts.setObject(layout, forKey: key) }
        return layout
    }
}

/**
 * @brief SVG 图像元素的光栅重采样模式（对应 CSS `image-rendering`），在完成定位与裁切后生效。
 */
enum EBookImageSampling: String {
    /// @brief 使用图形上下文默认的插值质量（`auto`）。
    case auto
    /// @brief 使用平滑低开销插值（`smooth` / `optimizeQuality`）。
    case smooth
    /// @brief 像素化放大策略（`pixelated`），放大时保留块状像素边缘。
    case pixelated
    /// @brief 禁用插值以保持锐利边缘（`crisp-edges` / `optimizeSpeed`）。
    case crispEdges = "crisp-edges"
    /// @brief 使用高质量重采样滤波（`high-quality`）。
    case highQuality = "high-quality"

    /**
     * @brief 判断 CSS `image-rendering` 声明值是否为受接受的关键字。
     *
     * @param value 原始属性值字符串。
     * @return 为已知采样模式或 CSS 全局级联关键字时返回 `true`。
     */
    static func accepts(_ value: String) -> Bool {
        resolve(value) != nil || ["inherit", "unset", "revert", "revert-layer"].contains(value.lowercased())
    }

    /**
     * @brief 将 CSS/SVG `image-rendering` 属性值解析为对应的采样模式枚举。
     *
     * @param value 原始属性值字符串。
     * @return 解析得到的采样模式；无法识别时返回 `nil`。
     */
    static func resolve(_ value: String?) -> Self? {
        guard let value = value?.lowercased() else { return nil }
        switch value {
        case "initial": return .auto
        case "optimizespeed": return .crispEdges
        case "optimizequality": return .smooth
        default: return Self(rawValue: value)
        }
    }

    /// @brief 指示解码光栅图时是否应尽量保留原始像素分辨率（避免降采样破坏像素边界）。
    var preservesSourcePixels: Bool { self == .crispEdges || self == .pixelated }

    /**
     * @brief 按当前采样策略在翻转后的图像坐标系中绘制位图。
     *
     * @param image 待绘制的源 `CGImage`。
     * @param rect 目标绘制矩形（上原点坐标系）。
     * @param context 目标 Core Graphics 上下文。
     */
    func draw(_ image: CGImage, in rect: CGRect, context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        let target = CGRect(origin: .zero, size: rect.size)
        switch self {
        case .auto: break
        case .smooth: context.interpolationQuality = .low
        case .highQuality: context.interpolationQuality = .high
        case .crispEdges: context.interpolationQuality = .none
        case .pixelated:
            drawPixelated(image, in: target, context: context)
            return
        }
        context.draw(image, in: target)
    }

    /**
     * @brief 实现 `pixelated` 模式的两阶段绘制：先以最近邻放大到整数倍中间位图，再平滑缩放到非整数目标尺寸。
     *
     * @param image 待绘制的源位图。
     * @param target 已翻转坐标系下的目标矩形。
     * @param context 目标 Core Graphics 上下文。
     */
    private func drawPixelated(_ image: CGImage, in target: CGRect, context: CGContext) {
        let transform = context.ctm
        let width = target.width * hypot(transform.a, transform.b)
        let height = target.height * hypot(transform.c, transform.d)
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return }
        let stepWidth = max(1, (width / CGFloat(image.width)).rounded()) * CGFloat(image.width)
        let stepHeight = max(1, (height / CGFloat(image.height)).rounded()) * CGFloat(image.height)
        context.interpolationQuality = .none
        // Skip the intermediate at integral enlargement. Bound it for oversized authored images.
        if (abs(stepWidth - width) < 0.001 && abs(stepHeight - height) < 0.001)
            || stepWidth * stepHeight > 4_194_304 {
            context.draw(image, in: target)
            return
        }
        context.interpolationQuality = .low
        if stepWidth == CGFloat(image.width), stepHeight == CGFloat(image.height) {
            context.draw(image, in: target)
            return
        }
        let colorSpace = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let intermediate = CGContext(data: nil, width: Int(stepWidth), height: Int(stepHeight),
            bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            context.interpolationQuality = .none
            context.draw(image, in: target)
            return
        }
        intermediate.interpolationQuality = .none
        intermediate.draw(image, in: CGRect(x: 0, y: 0, width: stepWidth, height: stepHeight))
        context.draw(intermediate.makeImage() ?? image, in: target)
    }
}
