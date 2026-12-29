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
    let calibrated: Bool

    init(_ space: CGColorSpace, limits: [Double]? = nil, calibrated: Bool = false) {
        self.space = space
        self.limits = limits
        self.calibrated = calibrated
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

/// Resolve a single ink through its alternate space on composite displays.
/// Keep the function in source components until the current intent is known.
struct PDFTint {
    let alternate: PaintSpace
    let ramp: PDFColorRamp

    func components(_ tint: Double) -> [Double] {
        let sample = ramp.evaluate(tint)
        return (0..<alternate.count).map { min(1, max(0, sample[$0])) }
    }
}

func isNonmarkingSeparation(_ array: List?) -> Bool {
    var tag: UnsafePointer<CChar>?, ink: UnsafePointer<CChar>?
    guard let array, CGPDFArrayGetCount(array) == 4,
          CGPDFArrayGetName(array, 0, &tag), let tag, strcmp(tag, "Separation") == 0,
          CGPDFArrayGetName(array, 1, &ink), let ink else { return false }
    return strcmp(ink, "None") == 0
}

/// Fill and stroke have distinct color spaces in the graphics state.
/// Conversion only produces paint components. MVG still rasterizes the path.
enum PaintSpace {
    case gray, rgb, nonmarking, profile(PDFColorProfile)
    indirect case separation(PDFTint)
    indirect case indexed(base: PaintSpace, lookup: [UInt8])

    var marks: Bool {
        if case .nonmarking = self { return false }
        return true
    }

    var count: Int {
        switch self {
        case .gray, .nonmarking, .indexed, .separation: 1
        case .rgb: 3
        case .profile(let profile): profile.space.numberOfComponents
        }
    }

    func brush(_ values: [Double], alpha: Double, intent: CGColorRenderingIntent) throws -> Brush {
        guard values.count == count, values.allSatisfy({ $0.isFinite }) else {
            throw PDFUnsupported("color components")
        }
        let v = values
        switch self {
        // Ordinary images inherit opacity even when the current ink is /None.
        case .nonmarking: return .solid(try SRGBA(0, 0, 0, alpha))
        case .separation(let tint):
            return try tint.alternate.brush(tint.components(v[0]), alpha: alpha, intent: intent)
        case .indexed(let base, let lookup):
            // Index zero is the initial color. Resolve against the current
            // rendering intent and opacity each time sc/SC selects an entry.
            let channels = base.count
            let last = lookup.count / channels - 1
            let index = Int(min(Double(last), max(0, values[0])).rounded())
            let components = (0..<channels).map { c -> Double in
                let value = Double(lookup[index * channels + c]) / 255
                if case .profile(let profile) = base, let limits = profile.limits {
                    let low = limits[2 * c], high = limits[2 * c + 1]
                    return low + (high - low) * value
                }
                return value
            }
            return try base.brush(components, alpha: alpha, intent: intent)
        case .gray: return .solid(try SRGBA(v[0], v[0], v[0], alpha))
        case .rgb: return .solid(try SRGBA(v[0], v[1], v[2], alpha))
        case .profile(let profile):
            guard v.allSatisfy({ (0...1).contains($0) }) else { throw PDFUnsupported("color components") }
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
    func indexedLookup(_ space: List) throws -> (Int, [UInt8]) {
        var last = 0
        guard CGPDFArrayGetCount(space) == 4,
              CGPDFArrayGetInteger(space, 2, &last), (0...255).contains(last) else {
            throw PDFUnsupported("indexed color space")
        }
        var string: CGPDFStringRef?
        var stream: Stream?
        let lookup: [UInt8]
        if CGPDFArrayGetString(space, 3, &string), let string {
            let length = CGPDFStringGetLength(string)
            guard length <= 1024, let bytes = CGPDFStringGetBytePtr(string) else { throw PDFUnsupported("color palette") }
            lookup = Array(UnsafeBufferPointer(start: bytes, count: length))
        } else {
            guard CGPDFArrayGetStream(space, 3, &stream), let stream else { throw PDFUnsupported("color palette") }
            let table = try decoded(stream)
            guard table.count <= 1024 else { throw PDFUnsupported("color palette size") }
            lookup = Array(table)
        }
        return (last, lookup)
    }

    private func indexedPaint(_ array: List) throws -> PaintSpace {
        if let cached = indexedPaints[array] { return cached }
        let (last, lookup) = try indexedLookup(array)
        var name: UnsafePointer<CChar>?
        var nested: List?
        let base: PaintSpace
        if CGPDFArrayGetName(array, 1, &name), let name {
            base = try paintSpace(String(cString: name), resources: nil)
        } else if CGPDFArrayGetArray(array, 1, &nested), let nested {
            base = .profile(try colorProfile(nested))
        } else { throw PDFUnsupported("indexed base") }
        guard lookup.count == (last + 1) * base.count else { throw PDFUnsupported("indexed palette size") }
        let paint = PaintSpace.indexed(base: base, lookup: lookup)
        if indexedPaints.count < 64 { indexedPaints[array] = paint }
        return paint
    }

    func separation(_ array: List) throws -> PDFTint {
        if let cached = tintTransforms[array] { return cached }
        var ink: UnsafePointer<CChar>?
        guard CGPDFArrayGetCount(array) == 4, CGPDFArrayGetName(array, 1, &ink), let ink,
              strcmp(ink, "None") != 0 else { throw PDFUnsupported("separation ink") }
        var base: UnsafePointer<CChar>?
        var nested: List?
        let alternate: PaintSpace
        if CGPDFArrayGetName(array, 2, &base), let base {
            alternate = try paintSpace(String(cString: base), resources: nil)
        } else if CGPDFArrayGetArray(array, 2, &nested), let nested {
            alternate = .profile(try colorProfile(nested))
        } else { throw PDFUnsupported("separation alternate") }
        var source: Stream?
        var fields: Dict?
        if !CGPDFArrayGetStream(array, 3, &source) { CGPDFArrayGetDictionary(array, 3, &fields) }
        let function = try require(fields ?? source.flatMap { CGPDFStreamGetDictionary($0) }, "tint function")
        let domain = try numbers(list(function, "Domain"), 2)
        guard domain == [0, 1] else { throw PDFUnsupported("tint domain") }
        let ramp = try colorRamp(domain: domain, channels: alternate.count) { stop in
            try shadingFunction(function, source: source, domain: domain, channels: alternate.count, stop: stop)
        }
        let tint = PDFTint(alternate: alternate, ramp: ramp)
        tintTransforms[array] = tint
        return tint
    }

    func paintSpace(_ key: String, resources: Dict?, forPainting: Bool = false) throws -> PaintSpace {
        let table = resources.flatMap { dict($0, "ColorSpace") }
        switch table.flatMap({ name($0, key) }) ?? key {
        case "DeviceGray": return .gray
        case "DeviceRGB": return .rgb
        case "DeviceCMYK": return .profile(PDFColorProfile(CGColorSpaceCreateDeviceCMYK()))
        default:
            let array = try require(table.flatMap { list($0, key) }, "paint color space")
            var tag: UnsafePointer<CChar>?
            if forPainting, CGPDFArrayGetName(array, 0, &tag), let tag {
                if strcmp(tag, "Indexed") == 0 { return try indexedPaint(array) }
                if strcmp(tag, "Separation") == 0 {
                    if isNonmarkingSeparation(array) { return .nonmarking }
                    return .separation(try separation(array))
                }
            }
            return .profile(try colorProfile(array))
        }
    }

    /// A parameter dictionary can be shared by CalGray and CalRGB. Cache
    /// the complete color space array, including its family, per interpreter.
    func colorProfile(_ array: List) throws -> PDFColorProfile {
        if let cached = calibratedProfiles[array] { return cached }
        var tag: UnsafePointer<CChar>?
        guard CGPDFArrayGetCount(array) == 2, CGPDFArrayGetName(array, 0, &tag), let tag else {
            throw PDFUnsupported("color space array")
        }
        let family = String(cString: tag)
        if family == "ICCBased" {
            var source: Stream?
            guard CGPDFArrayGetStream(array, 1, &source), let source else { throw PDFUnsupported("ICC stream") }
            return try iccProfile(source)
        }
        var parameters: Dict?
        guard family == "CalGray" || family == "CalRGB", calibratedProfiles.count < 64,
              CGPDFArrayGetDictionary(array, 1, &parameters), let fields = parameters else {
            throw PDFUnsupported("calibrated color space")
        }
        let white = try numbers(list(fields, "WhitePoint"), 3)
        let black = try has(fields, "BlackPoint") ? numbers(list(fields, "BlackPoint"), 3) : [0, 0, 0]
        guard white[0] > 0, white[1] == 1, white[2] > 0, black.allSatisfy({ $0 >= 0 }) else {
            throw PDFUnsupported("calibrated color points")
        }
        let space: CGColorSpace?
        if family == "CalGray" {
            var gamma: CGFloat = 1
            if has(fields, "Gamma") {
                guard CGPDFDictionaryGetNumber(fields, "Gamma", &gamma), gamma > 0, gamma < 1e8 else {
                    throw PDFUnsupported("CalGray gamma")
                }
            }
            space = CGColorSpace(calibratedGrayWhitePoint: white.map { CGFloat($0) },
                                 blackPoint: black.map { CGFloat($0) }, gamma: gamma)
        } else {
            let gamma = try has(fields, "Gamma") ? numbers(list(fields, "Gamma"), 3) : [1, 1, 1]
            let matrix = try has(fields, "Matrix") ? numbers(list(fields, "Matrix"), 9) : [1, 0, 0, 0, 1, 0, 0, 0, 1]
            guard gamma.allSatisfy({ $0 > 0 }) else { throw PDFUnsupported("CalRGB gamma") }
            space = CGColorSpace(calibratedRGBWhitePoint: white.map { CGFloat($0) },
                                 blackPoint: black.map { CGFloat($0) }, gamma: gamma.map { CGFloat($0) },
                                 matrix: matrix.map { CGFloat($0) })
        }
        let profile = PDFColorProfile(try require(space, "calibrated profile"), calibrated: true)
        calibratedProfiles[array] = profile
        return profile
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
        let initial: [Double]
        if case .separation = space { initial = [1] }
        else { initial = space.count == 4 ? [0.0, 0, 0, 1] : [Double](repeating: 0, count: space.count) }
        let value = try space.brush(values ?? initial, alpha: old.components.w, intent: intent)
        if stroking {
            strokeSpace = space
            stroke = value
        } else {
            fillPattern = nil
            fillSpace = space
            fill = value
        }
    }
}
