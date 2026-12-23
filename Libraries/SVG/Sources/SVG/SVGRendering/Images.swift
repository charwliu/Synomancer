import Foundation
import GraphicsCore
import CSS

package protocol SVGImageDecoder {
    var imageScope: SIMD2<UInt64> { get }
    func decode(_ bytes: Data, type: String?, id: ImageID, maxPixels: Int) throws -> ImageResource
}

func embeddedType(_ href: String) -> String? {
    switch href.prefix(32).prefix(while: { $0 != "," }).lowercased() {
    case "data:image/png;base64": return "public.png"
    case "data:image/jpeg;base64": return "public.jpeg"
    default: return nil
    }
}

extension SceneBuilder {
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
