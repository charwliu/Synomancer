import struct GraphicsCore.Point2D
import struct GraphicsCore.Size2D
import struct GraphicsCore.Rect2D
import struct GraphicsCore.Affine2D
/**
 * @file EBookSVGPatterns.swift
 * @brief 解析 SVG `<pattern>` 重复图案绘制服务器并执行光栅化平铺绘制。
 */

import PublicationCore
import EBookStyles
import CoreGraphics
import Foundation

/**
 * @brief SVG 重复图案（`<pattern>`）绘制服务器解析器。
 *
 * 解析阅读文档及外部资源中的 `<pattern>` 模板继承链、平铺单元几何与样式继承，
 * 而不将图案内部图形加入到阅读顺序中。
 */
final class EBookSVGPatterns {
    /// @brief SVG 资源解析作用域类型别名。
    typealias Scope = EBookSVGResources.Scope
    /// @brief 章节 DOM 元素类型别名。
    typealias Element = EBookChapter.Element

    /**
     * @brief SVG 图案坐标单位模式（用于 `patternUnits` 与 `patternContentUnits`）。
     */
    fileprivate enum Units: String {
        /// @brief 使用宿主用户空间坐标系（`userSpaceOnUse`）。
        case userSpaceOnUse
        /// @brief 使用目标对象归一化边界盒坐标系（`objectBoundingBox`）。
        case objectBoundingBox
    }

    /**
     * @brief 沿 `href` 模板链解析合并后的 `<pattern>` 定义。
     */
    struct Definition {
        /// @brief 解析过程中访问过的引用集合，供后续嵌套绘制防止递归循环。
        let visited: Set<EBookReference>
        /// @brief 实际提供图案图形内容的元素所属作用域。
        let scope: Scope
        /// @brief 实际承载图案子元素的源 `<pattern>` 元素。
        let source: Element
        /// @brief 从引用根元素及其祖先继承的样式属性字典。
        let inherited: [String: String]
        /// @brief 沿模板链合并后的图案几何与变换属性字典。
        let attributes: [String: String]
        /// @brief 可选的 `viewBox` 矩形。
        let viewBox: Rect2D?
        /// @brief 平铺单元格的位置与尺寸单位（`patternUnits`）。
        fileprivate let units: Units
        /// @brief 图案内部图形坐标单位（`patternContentUnits`）。
        fileprivate let contentUnits: Units
        /// @brief 解析后的 `patternTransform` 仿射变换矩阵。
        let transform: Affine2D

        /**
         * @brief 计算图案在指定宿主边界盒和视口下的单个平铺单元几何配置。
         *
         * @param bounds 宿主图形的对象边界矩形。
         * @param viewport 当前 SVG 视口矩形。
         * @return 合法的平铺单元 `Tile`；若宽高非正、边界退化或变换出现非有限值则返回 `nil`。
         */
        func tile(in bounds: Rect2D, viewport: Rect2D) -> Tile? {
            let objectUnits = units == .objectBoundingBox
            let basis = objectUnits ? Rect2D(x: 0, y: 0, width: 1, height: 1) : viewport
            guard !basis.isEmpty, !objectUnits || !bounds.isEmpty,
                  viewBox != nil || contentUnits != .objectBoundingBox || !bounds.isEmpty else { return nil }
            func position(_ key: String, extent: Double, origin: Double) -> Double {
                guard let value = attributes[key] else { return 0 }
                let offset = EBookFixedPage.length(value, relative: extent) ?? 0
                return offset + (value.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("%") ? origin : 0)
            }
            let width = EBookFixedPage.length(attributes["width"], relative: basis.width) ?? 0
            let height = EBookFixedPage.length(attributes["height"], relative: basis.height) ?? 0
            guard width > 0, height > 0 else { return nil }
            let raw = Rect2D(x: position("x", extent: basis.width, origin: basis.minX),
                             y: position("y", extent: basis.height, origin: basis.minY), width: width, height: height)
            let basisTransform = objectUnits
                ? Affine2D(a: bounds.width, b: 0, c: 0, d: bounds.height, tx: bounds.minX, ty: bounds.minY)
                : .identity
            let rect = raw.applying(basisTransform)
            let paint = basisTransform.inverted().concatenating(transform).concatenating(basisTransform)
            guard !rect.isEmpty, [rect.minX, rect.minY, rect.width, rect.height,
                                  paint.a, paint.b, paint.c, paint.d, paint.tx, paint.ty].allSatisfy(\.isFinite) else { return nil }
            let objectContent = contentUnits == .objectBoundingBox
            let contentViewport = viewBox ?? (objectContent ? Rect2D(x: 0, y: 0, width: 1, height: 1) : viewport)
            let contentTransform = viewBox == nil && objectContent
                ? Affine2D(scaleX: bounds.width, y: bounds.height) : .identity
            return Tile(rect: rect, transform: paint, contentViewport: contentViewport, contentTransform: contentTransform)
        }
    }

    /**
     * @brief 单个图案平铺单元格的几何与内容坐标系配置。
     */
    struct Tile {
        /// @brief 图案单元在宿主坐标系下的矩形位置与尺寸。
        let rect: Rect2D
        /// @brief 应用到整个平铺网格的图案变换矩阵。
        let transform: Affine2D
        /// @brief 图案内部内容排版所使用的参考视口。
        let contentViewport: Rect2D
        /// @brief 无 `viewBox` 且内容使用 `objectBoundingBox` 时的内容缩放变换。
        let contentTransform: Affine2D
    }

    /**
     * @brief 已完成图层构建、可直接光栅化并平铺填充的图案绘制对象。
     */
    struct Paint {
        /// @brief 单个平铺单元的逻辑矩形。
        let rect: Rect2D
        /// @brief 从图案局部坐标系映射到目标绘制坐标系的仿射变换。
        let transform: Affine2D
        /// @brief 构成单个图案单元的固定页面绘制图层数组。
        let layers: [EBookFixedPage.Layer]
        /// @brief 应用于平铺填充的整体不透明度。
        let opacity: Double

        /**
         * @brief 将图案单元按当前设备像素密度光栅化并在裁切区域内平铺绘制。
         *
         * @param context 目标 Core Graphics 绘制上下文。
         * @param pixelLimit 可选的离屏单元格位图像素预算上限；未指定时默认上限为 1,048,576 像素。
         * @param drawImage 绘制图案内部嵌入图像时使用的回调闭包。
         */
        func draw(in context: CGContext, pixelLimit: Int?,
                  drawImage: EBookFixedPage.DrawImage?) {
            guard !layers.isEmpty, opacity > 0 else { return }
            let device = transform.concatenating(context.bookDevice)
            let densityX = hypot(device.a, device.b)
            let densityY = hypot(device.c, device.d)
            let targetWidth = max(1, rect.width * densityX)
            let targetHeight = max(1, rect.height * densityY)
            guard densityX.isFinite, densityY.isFinite, densityX > 0, densityY > 0,
                  targetWidth.isFinite, targetHeight.isFinite else { return }
            let limit = max(1, min(pixelLimit ?? 1_048_576, 1_048_576))
            let reduction = min(1, 2048 / targetWidth, 2048 / targetHeight, sqrt(Double(limit) / targetWidth / targetHeight))
            let width = max(1, Int((targetWidth * reduction).rounded(.down)))
            let height = max(1, Int((targetHeight * reduction).rounded(.down)))
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                             | CGBitmapInfo.byteOrder32Big.rawValue) else { return }
            bitmap.translateBy(x: 0, y: Double(height))
            bitmap.scaleBy(x: Double(width) / rect.width, y: -Double(height) / rect.height)
            EBookFixedPage.drawLayers(layers, in: bitmap, scale: max(Double(width) / rect.width, Double(height) / rect.height),
                                          maskPixels: max(1, limit / 2), drawImage: drawImage)
            guard let image = bitmap.makeImage() else { return }
            // Minified cells are averaged along the subpixel axes before tiling.
            let step = Size2D(width: max(rect.width, 1 / densityX), height: max(rect.height, 1 / densityY))
            guard step.width.isFinite, step.height.isFinite else { return }
            context.concatenate(transform)
            context.translateBy(x: rect.minX, y: rect.minY + step.height)
            context.scaleBy(x: 1, y: -1)
            context.setAlpha(opacity)
            fill(with: image, step: step, in: context)
        }

        /**
         * @brief 使用已光栅化的图案单元位图覆盖当前裁切可见区域。
         *
         * 对高密度重复自动合并为像素对齐的图集（atlas）以减少绘制调用，
         * 在极端重复次数下回退为 Core Graphics 原生平铺接口，其余场景按精确坐标逐格绘制以避免累积漂移。
         *
         * @param image 光栅化后的单个图案单元位图。
         * @param step 逻辑坐标系中的水平与垂直重复步长。
         * @param context 已设置图案变换与不透明度的目标上下文。
         */
        private func fill(with image: CGImage, step: Size2D, in context: CGContext) {
            let visible = context.bookClip
            guard !visible.isEmpty, [visible.minX, visible.minY, visible.maxX, visible.maxY].allSatisfy(\.isFinite) else { return }
            var tile = image
            var period = step
            // Batch dense repeats into an atlas. All repeats in the atlas land on whole pixels.
            let columns = visible.width / step.width
            let rows = visible.height / step.height
            if columns * rows > 4096 {
                let across = Int(min(1024, max(1, ceil(columns / 64))))
                let down = Int(min(1024, max(1, ceil(rows / 64))))
                let cellWidth = min(image.width, 1024 / across)
                let cellHeight = min(image.height, 1024 / down)
                let cell = Rect2D(x: 0, y: 0, width: Double(cellWidth), height: Double(cellHeight))
                if let atlas = CGContext(data: nil, width: cellWidth * across, height: cellHeight * down,
                                         bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                             | CGBitmapInfo.byteOrder32Big.rawValue) {
                    atlas.draw(image, in: cell, byTiling: true)
                    if let shelf = atlas.makeImage() {
                        tile = shelf
                        period = Size2D(width: step.width * Double(across), height: step.height * Double(down))
                    }
                }
            }

            let firstX = floor(visible.minX / period.width)
            let firstY = floor(visible.minY / period.height)
            let countX = ceil(visible.maxX / period.width) - firstX
            let countY = ceil(visible.maxY / period.height) - firstY
            guard countX.isFinite, countY.isFinite, countX > 0, countY > 0 else { return }
            if countX * countY > 16_384 {
                // Keep drawing bounded for extreme transforms that expose an unusually large tile grid.
                context.draw(tile, in: Rect2D(origin: Point2D(x: firstX * period.width, y: firstY * period.height),
                                              size: period), byTiling: true)
                return
            }
            context.setShouldAntialias(false)
            // Place each repeat at its authored coordinate so fractional device spacing never accumulates drift.
            for row in 0..<Int(countY) {
                let y = (firstY + Double(row)) * period.height
                for column in 0..<Int(countX) {
                    let x = (firstX + Double(column)) * period.width
                    context.draw(tile, in: Rect2D(origin: Point2D(x: x, y: y), size: period))
                }
            }
        }
    }

    /// @brief 当前页面所属的 SVG 解析作用域。
    private let page: Scope
    /// @brief 可选的外部 SVG 资源加载器。
    private let resources: EBookSVGResources?

    /**
     * @brief 初始化 SVG 图案解析器。
     *
     * @param scope 当前页面的 SVG 作用域。
     * @param resources 可选的外部 SVG 资源加载器。
     */
    init(scope: Scope, resources: EBookSVGResources?) {
        page = scope
        self.resources = resources
    }

    /**
     * @brief 检查绘制属性值中引用的 `<pattern>` 及其外部内容是否受当前渲染管线支持。
     *
     * @param value `fill` 或 `stroke` 绘制属性值。
     * @param viewport 当前 SVG 视口尺寸。
     * @param inheritedKeys 需要沿图案祖先继承的属性名集合。
     * @return 若无需外部校验或图案内容完全受支持则返回 `true`，否则返回 `false`。
     */
    func supportsPaint(_ value: String?, viewport: Size2D, inheritedKeys: Set<String>) -> Bool {
        guard let value, let address = EBookCSS.address(in: value[...]),
              let definition = definition(for: address.url, inheritedKeys: inheritedKeys, chain: []) else { return true }
        guard definition.scope.chapter.reference.path != page.chapter.reference.path else { return true }
        let size = definition.viewBox?.size ?? (definition.contentUnits == .objectBoundingBox
                                                ? Size2D(width: 1, height: 1) : viewport)
        if size.width == 0 || size.height == 0 { return true }
        return EBookFixedPage.supportsMaskContent(in: definition.scope, root: definition.source, viewport: size)
    }

    /**
     * @brief 按给定 URL 解析 `<pattern>` 定义并展开 `href` 模板继承链。
     *
     * @param address 图案元素的 URL 引用地址。
     * @param inheritedKeys 需从调用文档侧继承的样式属性名集合。
     * @param chain 外层已激活的图案引用集合，用于限制嵌套深度和阻断循环。
     * @return 解析成功的图案定义；遇到循环、无效属性、超深嵌套或任务取消时返回 `nil`。
     */
    func definition(for address: String, inheritedKeys: Set<String>, chain: Set<EBookReference>) -> Definition? {
        guard let start = EBookReference(href: address, from: page.chapter.reference.path),
              let (rootScope, root) = target(start) else { return nil }
        var scope = rootScope
        var element = root
        var reference = start
        var visited = chain
        var artwork: (scope: Scope, source: Element)?
        var attributes: [String: String] = [:]
        let keys = ["x", "y", "width", "height", "patternUnits", "patternContentUnits", "patternTransform", "viewBox", "preserveAspectRatio"]
        let initialDepth = chain.count
        while true {
            guard !Task.isCancelled, visited.count < min(32, initialDepth + 16), visited.insert(reference).inserted else { return nil }
            let style = scope.css.declarations(for: element)
            for key in keys where attributes[key] == nil {
                attributes[key] = (key == "patternTransform" ? style["transform"] : nil)
                    ?? element.attributes[key] ?? element.attributes[key.lowercased()]
            }
            if artwork == nil, scope.children[element.path, default: []].contains(where: {
                !["title", "desc", "metadata"].contains($0.name)
            }) {
                artwork = (scope, element)
            }
            guard let href = element.attributes["href"] else { break }
            guard let next = EBookReference(href: href, from: reference.path),
                  reference.path == page.chapter.reference.path || reference.path == next.path,
                  let (nextScope, template) = target(next) else { return nil }
            reference = next
            scope = nextScope
            element = template
        }
        guard let units = Units(rawValue: attributes["patternUnits"] ?? "objectBoundingBox"),
              let contentUnits = Units(rawValue: attributes["patternContentUnits"] ?? "userSpaceOnUse") else { return nil }
        let transform: Affine2D
        if let raw = attributes["patternTransform"], raw != "none" {
            guard let value = EBookFixedPage.affine(raw), value.a * value.d != value.b * value.c else { return nil }
            transform = value
        } else { transform = .identity }
        let viewBox = attributes["viewBox"].flatMap(EBookFixedPage.viewBox)
        guard attributes["viewBox"] == nil || viewBox != nil,
              ["x", "y", "width", "height"].allSatisfy({ key in
                  attributes[key].map { EBookFixedPage.length($0, relative: 1) != nil } ?? true
              }) else { return nil }
        let source = artwork ?? (rootScope, root)
        var inherited = EBookSVGMasks.inheritedPaint(for: root, in: rootScope, keys: inheritedKeys)
        for (key, value) in rootScope.properties(of: root) where inheritedKeys.contains(key) && value != "inherit" {
            inherited[key] = value
        }
        // Resolve inherited paint URLs in the template caller's document before crossing the scope boundary.
        if rootScope.chapter.reference.path != source.scope.chapter.reference.path {
            for key in ["fill", "stroke"] {
                if let value = inherited[key], let address = EBookCSS.address(in: value[...]) {
                    inherited[key] = address.rest.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        return Definition(visited: visited, scope: source.scope, source: source.source, inherited: inherited,
                          attributes: attributes, viewBox: viewBox, units: units, contentUnits: contentUnits, transform: transform)
    }

    /**
     * @brief 根据引用定位当前文档或外部 SVG 资源中的 `<pattern>` 目标元素。
     *
     * @param reference 包含片段标识的目标引用。
     * @return 对应的作用域与 `<pattern>` 元素元组；未找到或元素类型不匹配时返回 `nil`。
     */
    private func target(_ reference: EBookReference) -> (Scope, Element)? {
        guard let fragment = reference.fragment else { return nil }
        let scope: Scope
        if reference.path == page.chapter.reference.path { scope = page }
        else {
            guard let resource = try? resources?.document(for: reference) else { return nil }
            scope = resource.scope
        }
        guard let element = scope.chapter.element(withFragment: fragment),
              element.name == "pattern", element.namespace == EBookMarkup.svgNamespace else { return nil }
        return (scope, element)
    }
}
