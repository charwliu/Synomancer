import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG
import PDFObjectStore

extension PDFOutputPage {
    func shade(_ ramp: Gradient, maskOpacity: Double? = nil) throws {
        let opacity = maskOpacity ?? 1
        let space = maskOpacity == nil ? "DeviceRGB" : "DeviceGray"
        let alpha = try require(ramp.stops.first).color.channels.w
        func numbers(_ values: [Double]) throws -> String {
            try values.map { try numberString($0) }.joined(separator: " ")
        }
        func components(_ stop: ColorStop) throws -> String {
            let v = stop.color.channels
            if maskOpacity == nil {
                guard v.w == alpha else { throw PDFUnsupported("variable shading opacity") }
                return try numbers([v.x, v.y, v.z])
            }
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
            if !parts.isEmpty { bounds.append(lo) }
            parts.append(try "<< /FunctionType 2 /Domain [0 1] /C0 [\(components(a))] /C1 [\(components(b))] /N 1 >>")
        }
        // Keep every projected edge, including the extra constant intervals
        // introduced by clipping a sampled curve. The parent maps into each
        // child's original domain, avoiding rounding at the joins.
        func stitch(_ range: Range<Int>) throws -> String {
            let lo = range.lowerBound, hi = range.upperBound
            let start = lo == 0 ? "0" : bounds[lo - 1]
            let end = hi == parts.count ? "1" : bounds[hi - 1]
            var functions = [String](), cuts = [String](), encode = [String]()
            let step = range.count > 256 ? 256 : 1
            for i in stride(from: lo, to: hi, by: step) {
                let next = min(hi, i + step)
                if i > lo { cuts.append(bounds[i - 1]) }
                if next == i + 1 {
                    functions.append(parts[i])
                    encode.append("0 1")
                } else {
                    functions.append(try stitch(i..<next))
                    let a = i == lo ? start : bounds[i - 1]
                    let b = next == hi ? end : bounds[next - 1]
                    encode.append("\(a) \(b)")
                }
            }
            return """
                << /FunctionType 3 /Domain [\(start) \(end)] /Functions [\(functions.joined(separator: " "))]
                /Bounds [\(cuts.joined(separator: " "))] /Encode [\(encode.joined(separator: " "))] >>
                """
        }
        let function = try parts.count > 1 ? stitch(parts.indices) : require(parts.first)
        let t = try GraphicsCG.transform(ramp.toUser)
        let matrix = try numbers([t.a, t.b, t.c, t.d, t.tx, t.ty])
        let shading = try """
            << /ShadingType \(type) /ColorSpace /\(space) /Coords [\(numbers(coords))]
            /Extend [true true] /Function \(function) >>
            """
        if maskOpacity != nil {
            let ref = try writer.stream(Data("\(matrix) cm /Ramp sh".utf8), fields: """
                /Type /XObject /Subtype /Form /BBox [0 0 \(numbers([self.bounds.width, self.bounds.height]))]
                /Group << /S /Transparency /I true /CS /DeviceGray >>
                /Resources << /Shading << /Ramp \(shading) >> >>
                """)
            graphicsState("/SMask << /S /Luminosity /G \(ref) >>")
        } else {
            let name = frame.bind("Shading", try writer.append(Data(shading.utf8)))
            frame.painted = true
            setAlpha(alpha)
            emit("\(matrix) cm /\(name) sh")
        }
    }
}
