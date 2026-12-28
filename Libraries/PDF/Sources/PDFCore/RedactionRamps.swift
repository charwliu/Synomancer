import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG
import PDFObjectStore

/// Quartz drops varying alpha on PDF gradients. Reserve a soft-mask form
/// through the PDF context, then replace its entire contents with a vector
/// shading. Only the compacted, verified document can leave the exporter.
struct RedactionRamps {
    private var forms = [Int: Data]()

    mutating func install(_ ramp: Gradient, opacity: Double, on output: CGContext, paper: CGRect) throws {
        guard forms.count < 4096 else { throw PDFUnsupported("gradient mask count") }
        // The width identifies the generated form even if the writer
        // reorders the page's graphics state dictionary.
        let width = forms.count + 2
        let bytes = Data(repeating: 127, count: width * 2)
        let provider = try require(CGDataProvider(data: bytes as CFData))
        let image = try require(CGImage(maskWidth: width, height: 2, bitsPerComponent: 8, bitsPerPixel: 8,
            bytesPerRow: width, provider: provider, decode: nil, shouldInterpolate: false))
        forms[width] = try Self.form(ramp, opacity: opacity, paper: paper)
        output.clip(to: paper, mask: image)
    }

    func finalize(_ sanitized: Data) throws -> Data {
        guard !forms.isEmpty else { return sanitized }
        let store = try PDFObjectStore(sanitized)
        var installed = [Int: PDFObjectReference]()
        // Quartz places a transparency layer's graphics states in the
        // generated Form XObject, potentially several levels below the page.
        var visited = Set<PDFObjectReference>()
        var resolved = Set<PDFObjectReference>()
        func inspect(_ owner: PDFObjectReference, depth: Int) throws {
            try Task.checkCancellation()
            guard visited.insert(owner).inserted else { return }
            guard depth <= 64 else { throw PDFUnsupported("gradient resource depth") }
            let fields = try require(store.object(owner).dictionary)
            guard let resources = fields["Resources"] else { return }
            let entries = try store.dictionary(resources)
            if let objects = entries["XObject"] {
                for entry in try store.dictionary(objects).values {
                    guard let ref = entry.reference, !visited.contains(ref),
                          try store.object(ref).dictionary?["Subtype"]?.name == "Form" else { continue }
                    try inspect(ref, depth: depth + 1)
                }
            }
            guard let states = entries["ExtGState"] else { return }
            for state in try store.dictionary(states).values {
                guard let mask = try store.dictionary(state)["SMask"], mask.name != "None" else { continue }
                let info = try store.dictionary(mask)
                guard info["S"]?.name == "Luminosity", let ref = info["G"]?.reference else {
                    throw PDFUnsupported("generated gradient mask")
                }
                guard resolved.insert(ref).inserted else { continue }
                guard let resources = try store.object(ref).dictionary?["Resources"],
                      let objects = try store.dictionary(resources)["XObject"] else {
                    throw PDFUnsupported("generated gradient mask")
                }
                let images = try store.dictionary(objects)
                let image = try store.dictionary(require(images.values.first))
                guard images.count == 1, image["Subtype"]?.name == "Image", image["Height"]?.integer == 2,
                      let width = image["Width"]?.integer, let form = forms[width] else {
                    throw PDFUnsupported("gradient mask identifier")
                }
                guard installed[width] == nil else { throw PDFUnsupported("duplicate gradient mask") }
                try store.replace(ref, with: form)
                installed[width] = ref
            }
        }
        for page in store.pages { try inspect(page, depth: 0) }
        guard installed.count == forms.count else { throw PDFUnsupported("missing gradient mask") }
        return try PDFObjectStore(store.export()).mergedCopy()
    }

    private static func form(_ ramp: Gradient, opacity: Double, paper: CGRect) throws -> Data {
        func numbers(_ values: [Double]) throws -> String {
            try values.map { try numberString($0) }.joined(separator: " ")
        }
        func light(_ stop: ColorStop) throws -> String {
            let v = stop.color.channels
            return try numberString((0.30 * v.x + 0.59 * v.y + 0.11 * v.z) * v.w * opacity)
        }
        let type: Int, coords: [Double]
        switch ramp.geometry {
        case .linear(let a, let b):
            type = 2
            coords = [a.x, a.y, b.x, b.y]
        case .radial(let b, let outer, let a, let inner):
            type = 3
            coords = [a.x, a.y, inner, b.x, b.y, outer]
        case .sweep: throw PDFUnsupported("sweep mask")
        }
        var parts = [String](), bounds = [String]()
        for (a, b) in zip(ramp.stops, ramp.stops.dropFirst()) where a.offset < b.offset {
            // Clipping can project an edge a few ulps inside a stop.
            // Never serialize duplicate Bounds in the stitching function.
            let lo = String(format: "%.12f", a.offset)
            let hi = String(format: "%.12f", b.offset)
            if lo == hi { continue }
            guard parts.count < 256 else { throw PDFUnsupported("gradient mask intervals") }
            if !parts.isEmpty { bounds.append(lo) }
            parts.append(try "<< /FunctionType 2 /Domain [0 1] /C0 [\(light(a))] /C1 [\(light(b))] /N 1 >>")
        }
        var function = try require(parts.first)
        if parts.count > 1 {
            function = """
            << /FunctionType 3 /Domain [0 1] /Functions [\(parts.joined(separator: " "))]
            /Bounds [\(bounds.joined(separator: " "))] /Encode [\(String(repeating: "0 1 ", count: parts.count))] >>
            """
        }
        let flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: paper.height)
        let t = try GraphicsCG.transform(ramp.toUser).concatenating(flip)
        let body = try "\(numbers([t.a, t.b, t.c, t.d, t.tx, t.ty])) cm /Ramp sh"
        return try Data("""
            << /Type /XObject /Subtype /Form /BBox [0 0 \(numbers([paper.width, paper.height]))]
            /Group << /S /Transparency /I true /CS /DeviceGray >>
            /Resources << /Shading << /Ramp << /ShadingType \(type) /ColorSpace /DeviceGray
            /Coords [\(numbers(coords))] /Extend [true true] /Function \(function) >> >> >>
            /Length \(body.utf8.count) >>
            stream
            \(body)
            endstream
            """.utf8)
    }
}
