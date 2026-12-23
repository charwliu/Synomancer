/**
 * @file SVGRendering/Images.swift
 * @brief 定义 SVG 图像解码协议并实现 `<image>` 元素的资源加载、比例映射与场景发射。
 */

import Foundation
import GraphicsCore
import CSS

/**
 * @brief 由宿主或平台渲染器实现的 SVG 光栅图像解码协议。
 */
package protocol SVGImageDecoder {
    /// @brief 当前解码器生成的 `ImageID` 所属资源作用域标识。
    var imageScope: SIMD2<UInt64> { get }

    /**
     * @brief 解码原始图像字节数据为 `ImageResource`。
     *
     * @param bytes 原始编码图像字节数据。
     * @param type 可选的显式 UTI 类型提示（如 `public.png` 或 `public.jpeg`）。
     * @param id 为该图像分配的唯一资源标识符。
     * @param maxPixels 允许解码的最大像素总数上限。
     * @return 解码后的图像资源对象。
     * @throws 当格式不支持、解码失败或像素数超限时抛出错误。
     */
    func decode(_ bytes: Data, type: String?, id: ImageID, maxPixels: Int) throws -> ImageResource
}

/**
 * @brief 检测 `data:` URI 前缀是否声明了受支持的内联 Base64 图像格式。
 *
 * @param href `<image>` 元素的 `href` 字符串。
 * @return 支持的 UTI 类型字符串（`public.png` 或 `public.jpeg`）；非内联或不受支持时返回 `nil`。
 */
func embeddedType(_ href: String) -> String? {
    switch href.prefix(32).prefix(while: { $0 != "," }).lowercased() {
    case "data:image/png;base64": return "public.png"
    case "data:image/jpeg;base64": return "public.jpeg"
    default: return nil
    }
}

extension SceneBuilder {
    /**
     * @brief 按 `href` 解析、缓存并解码 SVG 引用的内联或外部供给图像资源。
     *
     * @param href 图像引用地址（支持内联 Base64 `data:` URI 或已供给的本地相对资源键）。
     * @return 解码并记入像素与字节预算后的 `ImageResource`。
     * @throws 当解码器缺失、资源不存在、Base64 无效或输入字节/像素预算超限时抛出错误。
     */
    private func resource(_ href: String) throws -> ImageResource {
        let type = embeddedType(href)
        let key: String
        let payload: String?
        if let type {
            guard let comma = href.firstIndex(of: ",") else { throw SVGError.invalidDocument }
            let encoded = href[href.index(after: comma)...].filter { !$0.isWhitespace }
            // Normalize wrapping and MIME case, but keep the declared format in the
            // key so a cache hit cannot bypass the decoder's type check.
            key = "data:\(type):\(encoded)"
            payload = encoded
        } else {
            key = try document.resourceKey(base: document.source, reference: href)
            payload = nil
        }
        if let cached = images[key] { return cached }
        guard let decoder = text as? any SVGImageDecoder else { throw SVGError.unsupported("image decoder") }
        let bytes: Data, revision: String
        if let payload {
            guard let data = Data(base64Encoded: payload) else { throw SVGError.invalidDocument }
            bytes = data
            revision = ""
        } else {
            guard let input = supplied[key] else { throw SVGError.missingResource(key) }
            bytes = input.bytes
            revision = input.revision
        }
        guard bytes.count <= encodedRemaining, revision.utf8.count <= 4096 else { throw SVGError.limitExceeded }
        encodedRemaining -= bytes.count
        var hash = Hasher()
        hash.combine(bytes)
        hash.combine(revision)
        let version = UInt64(truncatingIfNeeded: hash.finalize())
        let id = try ImageID(scope: decoder.imageScope, key: type == nil ? key : "data:\(version)", revision: version)
        let result = try decoder.decode(bytes, type: type, id: id, maxPixels: remainingPixels)
        guard result.width <= remainingPixels / result.height else { throw SVGError.limitExceeded }
        remainingPixels -= result.width * result.height
        images[key] = result
        return result
    }

    /**
     * @brief 解析并绘制 `<image>` 元素，生成图像命令、必要时的裁剪组、命中区域与无障碍标签。
     *
     * @param id `<image>` 元素在文档中的节点索引。
     * @param shapes 当前元素的几何与长度解析器。
     * @param world 当前元素到输出空间的累计仿射变换。
     * @param instance 当前元素对应的场景实例标识。
     * @param link 若元素位于 `<a>` 内则为其链接地址，否则为 `nil`。
     * @return 图像的目标布局矩形；若宽或高为 0 而跳过绘制则返回 `nil`。
     * @throws 当处于裁剪路径上下文、缺少 `href`、尺寸非法或图像解码/预算检查失败时抛出错误。
     */
    func image(_ id: Int, _ shapes: Shapes, world: Affine2D, instance: SVGInstance, link: String?) throws -> Rect2D? {
        guard !output.clipping else { throw SVGError.unsupported("image clip") }
        let node = shapes.node
        guard let href = node.href else { throw SVGError.missingResource("href") }
        func dimension(_ key: String) throws -> Double? {
            guard let token = shapes.style[key]?.tokens ?? node.attributes[key], token != "auto" else { return nil }
            let value = try key == "width" ? shapes.x(key) : shapes.y(key)
            guard value >= 0 else { throw SVGError.invalidGeometry }
            return value
        }
        let w = try dimension("width"), h = try dimension("height")
        guard w != 0, h != 0 else { return nil }
        let image = try nodeImages[id] ?? resource(href)
        nodeImages[id] = image
        let size = Size2D(width: Double(image.width), height: Double(image.height))
        let ratio = size.width / size.height
        let width = w ?? h.map { $0 * ratio } ?? size.width
        let height = h ?? (width / ratio)
        let target = try Rect2D(origin: Point2D(shapes.x("x"), shapes.y("y")),
                                size: Size2D(width: width, height: height).checked())
        let source = Rect2D(origin: .zero, size: size)
        let map = try svgMapping(source, target.size, node.attributes["preserveAspectRatio"])
        let frame = Rect2D(origin: target.origin + map.map(.zero),
                           size: Size2D(width: size.width * map.a, height: size.height * map.d))
        let cmd = SVGCommand.image(image.id, frame: frame)
        let slice = frame.size.width > width + 1e-8 || frame.size.height > height + 1e-8
        if slice {
            try reserve(target, in: world)
            output.commands += try cropped([cmd], to: target)
        } else { output.commands.append(cmd) }
        if shapes.style["pointer-events"]?.tokens != "none" {
            let measure = try PathMeasure((slice ? target : frame).outline, tolerance: 0.05)
            output.regions.append(try Region(inverse: Geometry64.inverse(world), measure: measure, rule: .nonZero,
                                             hit: SVGHit(instance: instance, link: link, text: nil)))
        }
        let title = node.children.first { document.nodes[$0].name == "title" }
        if let label = node.attributes["aria-label"] ?? title.map({ document.nodes[$0].text }) {
            output.labels.append(try .init(instance: instance, label: label, role: node.attributes["role"] ?? "img",
                                           bounds: world.enclosing(target)))
        }
        return target
    }
}
