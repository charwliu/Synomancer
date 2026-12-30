/**
 * @file SVGRendering/Images.swift
 * @brief 定义 SVG 图像解码协议并实现 `<image>` 元素的资源加载、比例映射与场景发射。
 */

import Foundation
@_spi(Rendering) import GraphicsCore
import CSS
import zlib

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
 * @brief 检测 `data:` URI 前缀是否声明了受支持的内联图像格式。
 *
 * @param href `<image>` 元素的 `href` 字符串。
 * @return 支持的 UTI 或自动检测标记；非内联或不受支持时返回 `nil`。
 */
func embeddedType(_ href: String) -> String? {
    switch href.prefix(32).prefix(while: { $0 != "," }).lowercased() {
    case "data:image/png;base64": return "public.png"
    case "data:image/jpeg;base64", "data:image/jpg;base64": return "public.jpeg"
    case "data:image/webp;base64": return "org.webmproject.webp"
    case "data:image/tiff;base64": return "public.tiff"
    case "data:image/gif;base64": return "com.compuserve.gif"
    case "data:image/svg+xml", "data:image/svg+xml;base64": return "public.svg-image"
    case "data:;base64": return "auto"
    default: return nil
    }
}

func remoteImage(_ href: String) -> Bool {
    let prefix = href.prefix(8).lowercased()
    return prefix.hasPrefix("https://") || prefix.hasPrefix("http://")
}

enum ImageContent {
    case raster(ImageResource)
    case vector(SVGDocument)

    var size: Size2D {
        switch self {
        case .raster(let image): return .init(width: Double(image.width), height: Double(image.height))
        case .vector(let doc): return doc.intrinsicSize ?? .init(width: 300, height: 150)
        }
    }
}

struct ImageNodeKey: Hashable {
    let node: Int
    let nearest: Bool
    let target: Size2D?
}

// Accept one complete gzip member. Account for actual output, never trust ISIZE.
func inflateSVG(_ bytes: Data, limit: Int) throws -> Data {
    guard let count = UInt32(exactly: bytes.count) else { throw SVGError.limitExceeded }
    var stream = z_stream()
    guard inflateInit2_(&stream, 31, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
        throw SVGError.invalidDocument
    }
    defer { inflateEnd(&stream) }
    return try bytes.withUnsafeBytes { input in
        stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
        stream.avail_in = count
        var result = Data(), chunk = [UInt8](repeating: 0, count: 16384)
        while true {
            try Task.checkCancellation()
            let status = chunk.withUnsafeMutableBufferPointer { buffer in
                stream.next_out = buffer.baseAddress
                stream.avail_out = UInt32(buffer.count)
                return inflate(&stream, Z_NO_FLUSH)
            }
            let n = chunk.count - Int(stream.avail_out)
            guard n <= limit - result.count else { throw SVGError.limitExceeded }
            result.append(contentsOf: chunk.prefix(n))
            if status == Z_STREAM_END, stream.avail_in == 0 { return result }
            guard status == Z_OK else { throw SVGError.invalidDocument }
        }
    }
}

extension SceneBuilder {
    /**
     * @brief 按 `href` 解析、缓存并解码 SVG 引用的内联或外部供给图像资源。
     *
     * @param href 图像引用地址（支持内联 `data:` URI 或已供给的本地相对资源键）。
     * @param nearest 是否使用最近邻采样。
     * @return 计入资源预算的位图或独立 SVG 文档。
     * @throws 当解码器缺失、资源不存在、Base64 无效或输入字节/像素预算超限时抛出错误。
     */
    func resource(_ href: String, base: String, nearest: Bool, filter: Bool, target: Size2D? = nil) throws -> ImageContent {
        let type = embeddedType(href)
        let key: String
        let svgPrefix = "data:image/svg+xml,"
        let plainSVG = href.prefix(svgPrefix.count).lowercased() == svgPrefix
        var viewID: String?
        let payload: String?
        if let type {
            guard let comma = href.firstIndex(of: ",") else { throw SVGError.invalidDocument }
            let body = href[href.index(after: comma)...]
            // XML whitespace is significant. Only Base64 allows line wrapping.
            let encoded = plainSVG ? String(body) : body.filter { !$0.isWhitespace }
            // Normalize wrapping and MIME case, but keep the declared format in the
            // key so a cache hit cannot bypass the decoder's type check.
            key = plainSVG ? href : "data:\(type):\(encoded)"
            payload = encoded
        } else {
            if href.hasPrefix("/"), !filter {
                guard supplied[href] != nil else { throw SVGError.forbiddenResource }
                key = href
            } else {
                key = try SVGDocument.resourceKey(base: base, reference: href)
            }
            if key == document.source { return .vector(document) }
            payload = nil
        }
        var cacheKey = nearest ? "nearest:" + key : key
        if !filter, let cached = images[cacheKey] { return .raster(cached) }
        if let cached = embeddedDocuments[key] { return .vector(cached) }
        let bytes: Data, revision: String
        if let payload {
            if plainSVG {
                // Split before decoding so %23 in colors or local URLs stays in the XML.
                let parts = payload.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
                if parts.count == 2 { viewID = String(parts[1]).removingPercentEncoding }
                guard let xml = String(parts[0]).removingPercentEncoding else {
                    throw SVGError.invalidDocument
                }
                bytes = Data(xml.utf8)
            } else {
                guard let data = Data(base64Encoded: payload) else { throw SVGError.invalidDocument }
                bytes = data
            }
            revision = ""
        } else {
            guard let input = supplied[key] else { throw SVGError.missingResource(key) }
            bytes = input.bytes
            revision = input.revision
        }
        // A display image and an feImage may use the same URL in either order.
        // Share ordinary images, but keep linear filter samples in a distinct resource.
        let linear = filter && (type == nil || type == "auto" || type == "public.png") &&
            ImageDecoder.isLinearPNG(bytes)
        let reduction = !filter && !nearest && (type == nil || type == "public.png" || type == "auto")
            ? target.flatMap { ReducedPNG(bytes, target: $0) } : nil
        if let reduction { cacheKey = "box:\(reduction.width)x\(reduction.height):" + cacheKey }
        if linear { cacheKey = "linear:" + cacheKey }
        if let cached = images[cacheKey] { return .raster(cached) }
        guard bytes.count <= encodedRemaining, revision.utf8.count <= 4096 else { throw SVGError.limitExceeded }
        encodedRemaining -= bytes.count
        let gzip = bytes.starts(with: [31, 139])
        let autoXML = type == "auto" && (gzip || bytes.starts(with: [239, 187, 191]) ||
            bytes.first(where: { ![9, 10, 13, 32].contains($0) }) == 60)
        let suppliedSVG = type == nil && (key.lowercased().hasSuffix(".svg") || key.lowercased().hasSuffix(".svgz"))
        if type == "public.svg-image" || autoXML || suppliedSVG {
            let xml = gzip ? try inflateSVG(bytes, limit: encodedRemaining) : bytes
            if gzip { encodedRemaining -= xml.count }
            let child = try SVGDocument(xml: xml, source: suppliedSVG ? key : "embedded/\(embeddedDocuments.count)",
                                        limits: document.limits, viewID: viewID)
            guard suppliedSVG || (child.references.isEmpty && !child.hasInlineMarker && !child.nodes.contains(where: { ["image", "feImage"].contains($0.name) }))
            else { throw SVGError.forbiddenResource }
            try gradients.charge(child.nodes.count)
            embeddedDocuments[key] = child
            return .vector(child)
        }
        guard let decoder = text as? any SVGImageDecoder else { throw SVGError.unsupported("image decoder") }
        var hash = Hasher()
        hash.combine(bytes)
        hash.combine(revision)
        hash.combine(nearest)
        if let reduction { hash.combine(reduction) }
        if linear { hash.combine("linearPNG") }
        let version = UInt64(truncatingIfNeeded: hash.finalize())
        let id = try ImageID(scope: decoder.imageScope, key: type == nil ? key : "data:\(version)", revision: version)
        let result: ImageResource
        if let reduction {
            result = try reduction.decode(bytes, id: id, pixels: remainingPixels, work: &remainingPNGWork)
        } else if linear {
            guard let info = ImageDecoder.decode(bytes), max(info.size.width, info.size.height) <= 16384,
                  info.size.width * info.size.height <= Double(remainingPixels) else { throw SVGError.limitExceeded }
            guard let image = try ImageDecoder.linearPNG(bytes, id: id, maxPixels: remainingPixels)
            else { throw SVGError.invalidDocument }
            result = image
        } else {
            result = try decoder.decode(bytes, type: type == "auto" ? nil : type, id: id, maxPixels: remainingPixels)
        }
        guard result.width <= remainingPixels / result.height else { throw SVGError.limitExceeded }
        remainingPixels -= result.width * result.height
        images[cacheKey] = result
        if nearest { nearestImages.insert(id) }
        return .raster(result)
    }

    private func imageResource(_ href: String, at node: Int, style: CSSComputedStyle, target: Size2D? = nil) throws -> ImageContent {
        let hint = style["image-rendering"]?.tokens.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let nearest = hint == "crisp-edges" || hint == "optimizespeed"
        let key = ImageNodeKey(node: node, nearest: nearest, target: target)
        if let cached = nodeImages[key] { return cached }
        let content = try resource(href, base: document.base(for: node), nearest: nearest,
                                   filter: document.nodes[node].name == "feImage", target: target)
        nodeImages[key] = content
        return content
    }

    struct ImageLayout {
        let target: Rect2D
        let content: ImageContent?
    }

    /// Resolve the positioning rectangle before fitting or clipping the image.
    /// Hidden images with explicit dimensions need no resource to contribute bounds.
    func imageLayout(_ id: Int, _ shapes: Shapes, visible: Bool, world: Affine2D) throws -> ImageLayout? {
        let node = shapes.node
        guard let href = node.href else {
            if !visible { return nil }
            throw SVGError.missingResource("href")
        }
        if remoteImage(href) { return nil }
        func dimension(_ key: String) throws -> Double? {
            guard let token = shapes.style[key]?.tokens ?? node.attributes[key], !["auto", "min-content"].contains(token.lowercased()) else { return nil }
            let value = try key == "width" ? shapes.x(key) : shapes.y(key)
            guard value >= 0 else { throw SVGError.invalidGeometry }
            return value
        }
        let w = try dimension("width"), h = try dimension("height")
        guard w != 0, h != 0 else { return nil }
        func targetRect(width: Double, height: Double) throws -> Rect2D {
            try Rect2D(origin: Point2D(shapes.x("x"), shapes.y("y")),
                       size: Size2D(width: width, height: height).checked())
        }
        if !visible, let w, let h {
            return try ImageLayout(target: targetRect(width: w, height: h), content: nil)
        }
        let image: ImageContent
        let placement = try Geometry64.compose(output.toScene, world)
        var projected: Size2D?
        if let w, let h, placement.b == 0, placement.c == 0 {
            projected = Size2D(width: abs(w * placement.a), height: abs(h * placement.d))
        }
        do { image = try imageResource(href, at: id, style: shapes.style, target: projected) }
        catch SVGError.missingResource where !visible || !activeExternalDocuments.isEmpty { return nil }
        catch SVGError.unsupported where !visible { return nil }
        catch SVGError.invalidDocument where !visible { return nil }
        if case .vector(let child) = image, activeExternalDocuments.contains(child.source) { return nil }
        let size = image.size
        let ratio = size.width / size.height
        let width = w ?? h.map { $0 * ratio } ?? size.width
        let height = h ?? (width / ratio)
        return try ImageLayout(target: targetRect(width: width, height: height), content: image)
    }

    /// Hit testing follows the painted area. Accessibility follows the full target.
    func drawImage(_ image: ImageContent, target: Rect2D, shapes: Shapes, world: Affine2D,
                   instance: SVGInstance, link: String?) throws {
        let node = shapes.node
        let (commands, inkBounds) = try imageCommands(image, target: target, node: node, world: world)
        output.commands += commands
        if shapes.style["pointer-events"]?.tokens != "none" {
            let measure = try PathMeasure(inkBounds.outline, tolerance: 0.05)
            output.regions.append(try Region(inverse: Geometry64.inverse(world), measure: measure, rule: .nonZero,
                                             hit: SVGHit(instance: instance, link: link, text: nil)))
        }
        let title = node.children.first { document.nodes[$0].name == "title" }
        if let label = node.attributes["aria-label"] ?? title.map({ document.nodes[$0].text }) {
            output.labels.append(try .init(instance: instance, label: label, role: node.attributes["role"] ?? "img",
                                           bounds: world.enclosing(target)))
        }
    }

    func filterImage(_ id: Int, target: Rect2D, visible: Rect2D, user: Size2D,
                     mapping: Affine2D, world: Affine2D) throws -> (commands: [SVGCommand], clip: Rect2D?) {
        let node = document.nodes[id]
        guard let href = node.href, !href.isEmpty else { return ([], nil) }
        if href.hasPrefix("#") {
            guard let targetID = document.ids[String(href.dropFirst())],
                  !ancestors.contains(targetID) else { return ([], nil) }
            let referenced = document.nodes[targetID]
            guard Self.renderableElements.contains(referenced.name) else { return ([], nil) }
            let content = try expand(targetID, key: key(referenced.key), user: user, mapping: mapping,
                                     placement: world, target: visible)
            return (content.commands, visible)
        }
        let content = try imageResource(href, at: id, style: gradients.style(id))
        let (commands, bounds) = try imageCommands(content, target: target, node: node, world: world)
        // Image placement (including a slice clip) can already bound the input.
        return (commands, intersection(bounds, visible) == bounds ? nil : visible)
    }

    private func imageCommands(_ content: ImageContent, target: Rect2D, node: Element,
                               world: Affine2D) throws -> ([SVGCommand], Rect2D) {
        // A standalone default viewport is not an intrinsic aspect ratio.
        // Resolve percentage geometry against the actual embedding viewport.
        let size: Size2D
        if case .vector(let doc) = content, doc.intrinsicSize == nil {
            size = target.size
        } else {
            size = content.size
        }
        let map = try svgMapping(.init(origin: .zero, size: size), target.size, node.attributes["preserveAspectRatio"])
        let frame = Rect2D(origin: target.origin + map.map(.zero),
                           size: Size2D(width: size.width * map.a, height: size.height * map.d))
        let slice = frame.size.width > target.size.width + 1e-8 || frame.size.height > target.size.height + 1e-8
        let visible = slice ? target : frame
        let commands: [SVGCommand]
        switch content {
        case .raster(let image):
            commands = [.image(image.id, frame: frame)]
            if !slice { return (commands, visible) }
        case .vector(let doc):
            // The child has its own CSS, IDs and viewport. Share remaining work
            // quotas and font leases, but never expose its links or hit regions.
            let local = Affine2D(a: map.a, b: 0, c: 0, d: map.d, tx: frame.origin.x, ty: frame.origin.y)
            guard !activeExternalDocuments.contains(doc.source) else { return ([], visible) }
            let child = try externalBuilder(doc, viewport: size)
            child.output = Output(target: child.viewport, toScene: try Geometry64.compose(output.toScene, Geometry64.compose(world, local)))
            let scene = try child.build(asImage: true)
            try adoptExternal(child)
            commands = [.push(key("image"), local)] + scene.commands + [.pop]
        }
        try reserve(visible, in: world)
        return (try cropped(commands, to: visible), visible)
    }
}
