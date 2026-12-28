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

/// Fill and stroke have distinct color spaces in the graphics state.
/// Conversion only produces paint components. MVG still rasterizes the path.
enum PaintSpace {
    case gray, rgb, profile(CGColorSpace)

    var count: Int {
        switch self {
        case .gray: 1
        case .rgb: 3
        case .profile(let space): space.numberOfComponents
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
        case .profile(let space):
            guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
                  let color = CGColor(colorSpace: space, components: v.map { CGFloat($0) } + [1]),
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
        case "DeviceCMYK": return .profile(CGColorSpaceCreateDeviceCMYK())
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

    func iccProfile(_ stream: Stream) throws -> CGColorSpace {
        if let cached = profiles[stream] { return cached }
        guard let fields = CGPDFStreamGetDictionary(stream), !has(fields, "Range") else {
            throw PDFUnsupported("ICC profile range")
        }
        let bytes = try decoded(stream)
        profileBytes += bytes.count
        guard profiles.count < 64, profileBytes <= 16 << 20,
              let space = CGColorSpace(iccData: bytes as CFData),
              [.monochrome, .rgb, .cmyk].contains(space.model),
              try integer(fields, "N") == space.numberOfComponents else {
            throw PDFUnsupported("ICC color space")
        }
        profiles[stream] = space
        return space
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
