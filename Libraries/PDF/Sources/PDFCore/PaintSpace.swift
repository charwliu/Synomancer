import CoreGraphics
import Foundation
import GraphicsCore

func renderingIntent(_ name: String) -> CGColorRenderingIntent {
    switch name {
    case "AbsoluteColorimetric": .absoluteColorimetric
    case "Perceptual": .perceptual
    case "Saturation": .saturation
    default: .relativeColorimetric
    }
}

/// ICCBased component limits are also the default Decode array for images.
/// Keep the PDF limits with their stream, independent of any shared ICC bytes.
struct PDFColorProfile {
    let space: CGColorSpace
    let limits: [Double]?

    init(_ space: CGColorSpace, limits: [Double]? = nil) {
        self.space = space
        self.limits = limits
    }

    func clipped(_ x: Double, channel: Int) -> Double {
        guard let limits else { return min(1, max(0, x)) }
        return min(limits[2 * channel + 1], max(limits[2 * channel], x))
    }

    func imageSamples(_ input: Data, decode: [Double]) throws -> Data {
        let channels = space.numberOfComponents
        let tables = (0..<channels).map { c in
            let low = decode[2 * c], high = decode[2 * c + 1]
            return (0...255).map { i in
                let x = low + (high - low) * (Double(i) / 255)
                return UInt8((clipped(x, channel: c) * 255).rounded())
            }
        }
        var result = input
        try result.withUnsafeMutableBytes { (ptr: UnsafeMutableRawBufferPointer) in
            for i in ptr.indices {
                if i.isMultiple(of: 65536) { try Task.checkCancellation() }
                ptr[i] = tables[i % channels][Int(ptr[i])]
            }
        }
        return result
    }
}

/// Fill and stroke have distinct color spaces in the graphics state.
/// Conversion only produces paint components. MVG still rasterizes the path.
enum PaintSpace {
    case gray, rgb, profile(PDFColorProfile)

    var count: Int {
        switch self {
        case .gray: 1
        case .rgb: 3
        case .profile(let profile): profile.space.numberOfComponents
        }
    }

    func brush(_ values: [Double], alpha: Double, intent: CGColorRenderingIntent) throws -> Brush {
        guard values.count == count, values.allSatisfy({ (0...1).contains($0) }) else {
            throw PDFUnsupported("color components")
        }
        let v = values
        switch self {
        case .gray: return .solid(try SRGBA(v[0], v[0], v[0], alpha))
        case .rgb: return .solid(try SRGBA(v[0], v[1], v[2], alpha))
        case .profile(let profile):
            let values = v.indices.map { profile.clipped(v[$0], channel: $0) }
            guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
                  let color = CGColor(colorSpace: profile.space, components: values.map { CGFloat($0) } + [1]),
                  let converted = color.converted(to: srgb, intent: intent, options: nil),
                  let components = converted.components, components.count == 4 else {
                throw PDFUnsupported("color conversion")
            }
            return .solid(try SRGBA(components[0], components[1], components[2], alpha))
        }
    }

}

extension Interpreter {
    func paintSpace(_ key: String, resources: Dict?) throws -> PaintSpace {
        let table = resources.flatMap { dict($0, "ColorSpace") }
        switch table.flatMap({ name($0, key) }) ?? key {
        case "DeviceGray": return .gray
        case "DeviceRGB": return .rgb
        case "DeviceCMYK": return .profile(PDFColorProfile(CGColorSpaceCreateDeviceCMYK()))
        default:
            var tag: UnsafePointer<CChar>?
            var stream: Stream?
            guard let table, let values = list(table, key), CGPDFArrayGetCount(values) == 2,
                  CGPDFArrayGetName(values, 0, &tag), let tag, strcmp(tag, "ICCBased") == 0,
                  CGPDFArrayGetStream(values, 1, &stream), let stream else {
                throw PDFUnsupported("paint color space")
            }
            return .profile(try iccProfile(stream))
        }
    }

    func iccProfile(_ stream: Stream) throws -> PDFColorProfile {
        if let cached = profiles[stream] { return cached }
        let fields = try require(CGPDFStreamGetDictionary(stream), "ICC profile dictionary")
        let bytes = try decoded(stream)
        profileBytes += bytes.count
        guard profiles.count < 64, profileBytes <= 16 << 20,
              let space = CGColorSpace(iccData: bytes as CFData),
              [.monochrome, .rgb, .cmyk].contains(space.model),
              try integer(fields, "N") == space.numberOfComponents else {
            throw PDFUnsupported("ICC color space")
        }
        let count = space.numberOfComponents
        let ranges = try has(fields, "Range") ? numbers(list(fields, "Range"), count * 2) : nil
        if let ranges {
            for c in 0..<count {
                let low = ranges[2 * c], high = ranges[2 * c + 1]
                guard low >= 0, low <= high, high <= 1 else { throw PDFUnsupported("ICC profile range") }
            }
        }
        let standard = (0..<count).flatMap { _ in [0.0, 1.0] }
        let profile = PDFColorProfile(space, limits: ranges == standard ? nil : ranges)
        profiles[stream] = profile
        return profile
    }
}

extension State {
    mutating func setPaint(_ space: PaintSpace, values: [Double]?, stroking: Bool) throws {
        guard case .solid(let old) = stroking ? stroke : fill else { throw PDFUnsupported("paint state") }
        let initial = space.count == 4 ? [0.0, 0, 0, 1] : [Double](repeating: 0, count: space.count)
        let value = try space.brush(values ?? initial, alpha: old.components.w, intent: intent)
        if stroking {
            strokeSpace = space
            stroke = value
        } else {
            fillSpace = space
            fill = value
        }
    }
}
