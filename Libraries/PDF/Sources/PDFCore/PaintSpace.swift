import Foundation
import PDFObjectStore
@_spi(PDFRendering) import GraphicsCore

func renderingIntent(_ name: String) -> RasterProfile.Intent {
    switch name {
    case "AbsoluteColorimetric": .absoluteColorimetric
    case "Perceptual": .perceptual
    case "Saturation": .saturation
    default: .relativeColorimetric
    }
}

/// ICCBased component limits are also the default Decode array for images.
/// Keep the PDF limits with their stream, independent of any shared ICC bytes.
struct PDFColorProfile: Sendable {
    let space: RasterProfile
    let limits: [Double]?
    let calibrated: Bool
    private let cmykConverter: PDFColorConversion.CMYKConverter?

    init(_ space: RasterProfile, limits: [Double]? = nil, calibrated: Bool = false,
         cmykConverter: PDFColorConversion.CMYKConverter? = nil) {
        self.space = space
        self.limits = limits
        self.calibrated = calibrated
        self.cmykConverter = cmykConverter
    }

    static var deviceCMYK: Self { Self(.deviceCMYK, cmykConverter: PDFColorConversion.deviceCMYK) }

    func rgba(_ data: Data, intent: RasterProfile.Intent) throws -> [UInt8] {
        if let pixels = try cmykConverter?(data, intent) { return pixels }
        return try space.rgba(data, intent: intent)
    }

    func rgb(_ values: [Double], intent: RasterProfile.Intent) throws -> [Double] {
        if cmykConverter != nil, values.count == 4, values.allSatisfy({ (0...1).contains($0) }) {
            return try rgba(Data(values.map { UInt8(($0 * 255).rounded()) }), intent: intent)
                .prefix(3).map { Double($0) / 255 }
        }
        return try space.rgb(values, intent: intent)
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

private func singleColorant(_ array: ResourceList) -> String? {
    var tag: String?
    var ink: String?
    guard resourceName(array, 0, &tag) else { return nil }
    let count = resourceCount(array)
    if tag == "Separation", count == 4 {
        return resourceName(array, 1, &ink) ? ink : nil
    }
    var names: ResourceList?
    guard tag == "DeviceN", count == 4 || count == 5,
          resourceArray(array, 1, &names), let names, resourceCount(names) == 1,
          resourceName(names, 0, &ink) else { return nil }
    return ink
}

func isNonmarkingColorant(_ array: ResourceList?) -> Bool {
    array.flatMap(singleColorant) == "None"
}

/// Inline Separation and DeviceN arrays can describe the same named alternate
/// and indirect tint function in many independent Form resource dictionaries.
struct CompactFormColorKey: Hashable {
    private let function: PDFObjectReference
    private let alternate: String
    private let tint, alpha: UInt64
    private let intent: Int32

    init?(_ form: CompactForm, resources: ResourceDict, state: State) {
        guard case .solid(let fill) = state.fill,
              let colors = dict(resources, "ColorSpace"), let space = list(colors, form.colorSpace),
              let ink = singleColorant(space), ink != "None",
              let entries = space.storedValue.value.array, let alternate = entries[2].name,
              let function = entries[3].reference else { return nil }
        switch alternate {
        case "DeviceGray", "DeviceRGB", "DeviceCMYK": break
        default: return nil
        }
        self.function = function
        self.alternate = alternate
        tint = form.tint.bitPattern
        alpha = fill.components.w.bitPattern
        intent = state.intent.rawValue
    }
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

    func brush(_ values: [Double], alpha: Double, intent: RasterProfile.Intent) throws -> Brush {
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
            let components = try profile.rgb(values, intent: intent)
            return .solid(try SRGBA(components[0], components[1], components[2], alpha))
        }
    }

}

extension Interpreter {
    func indexedLookup(_ space: ResourceList) throws -> (Int, [UInt8]) {
        var last = 0
        guard resourceCount(space) == 4,
              resourceInteger(space, 2, &last), (0...255).contains(last) else {
            throw PDFUnsupported("indexed color space")
        }
        var stream: ResourceStream?
        let lookup: [UInt8]
        if let bytes = resourceBytes(space, 3, limit: 1024) {
            lookup = Array(bytes)
        } else {
            guard resourceStream(space, 3, &stream), let stream else { throw PDFUnsupported("color palette") }
            let table = try decoded(stream)
            guard table.count <= 1024 else { throw PDFUnsupported("color palette size") }
            lookup = Array(table)
        }
        return (last, lookup)
    }

    private func indexedPaint(_ array: ResourceList) throws -> PaintSpace {
        if let cached = indexedPaints[array] { return cached }
        let (last, lookup) = try indexedLookup(array)
        var name: String?
        var nested: ResourceList?
        let base: PaintSpace
        if resourceName(array, 1, &name), let name {
            base = try paintSpace(name, resources: nil)
        } else if resourceArray(array, 1, &nested), let nested {
            base = .profile(try colorProfile(nested))
        } else { throw PDFUnsupported("indexed base") }
        guard lookup.count == (last + 1) * base.count else { throw PDFUnsupported("indexed palette size") }
        let paint = PaintSpace.indexed(base: base, lookup: lookup)
        if indexedPaints.count < 64 { indexedPaints[array] = paint }
        return paint
    }

    func singleInkTint(_ array: ResourceList) throws -> PDFTint {
        if let cached = tintTransforms[array] { return cached }
        // A single-colorant DeviceN has the same one-input tint transform
        // as Separation when compositing its alternate colors on screen.
        guard let ink = singleColorant(array), ink != "None" else { throw PDFUnsupported("single colorant") }
        var base: String?
        var nested: ResourceList?
        let alternate: PaintSpace
        if resourceName(array, 2, &base), let base {
            alternate = try paintSpace(base, resources: nil)
        } else if resourceArray(array, 2, &nested), let nested {
            alternate = .profile(try colorProfile(nested))
        } else { throw PDFUnsupported("separation alternate") }
        var source: ResourceStream?
        var fields: ResourceDict?
        if !resourceStream(array, 3, &source) { resourceDictionary(array, 3, &fields) }
        let function = try require(fields ?? source.flatMap { resourceDictionary($0) }, "tint function")
        let domain = try numbers(list(function, "Domain"), 2)
        guard domain == [0, 1] else { throw PDFUnsupported("tint domain") }
        let channels = alternate.count
        let ramp: PDFColorRamp
        if let source, let shared = streamTints[source]?[channels] {
            ramp = shared
        } else {
            ramp = try colorRamp(domain: domain, channels: channels) { stop in
                try shadingFunction(function, source: source, domain: domain, channels: channels, stop: stop)
            }
            if let source { streamTints[source, default: [:]][channels] = ramp }
        }
        let tint = PDFTint(alternate: alternate, ramp: ramp)
        tintTransforms[array] = tint
        return tint
    }

    func paintSpace(_ array: ResourceList, allowsIndexed: Bool = false) throws -> PaintSpace {
        var tag: String?
        if resourceName(array, 0, &tag) {
            if allowsIndexed, tag == "Indexed" { return try indexedPaint(array) }
            if tag == "Separation" || tag == "DeviceN" {
                if isNonmarkingColorant(array) { return .nonmarking }
                return .separation(try singleInkTint(array))
            }
        }
        return .profile(try colorProfile(array))
    }

    func paintSpace(_ key: String, resources: ResourceDict?, forPainting: Bool = false) throws -> PaintSpace {
        let table = resources.flatMap { dict($0, "ColorSpace") }
        switch table.flatMap({ name($0, key) }) ?? key {
        case "DeviceGray": return .gray
        case "DeviceRGB": return .rgb
        case "DeviceCMYK": return .profile(.deviceCMYK)
        default:
            let array = try require(table.flatMap { list($0, key) }, "paint color space")
            return try paintSpace(array, allowsIndexed: forPainting)
        }
    }

    /// A parameter dictionary can be shared by CalGray and CalRGB. Cache
    /// the complete color space array, including its family, per interpreter.
    func colorProfile(_ array: ResourceList) throws -> PDFColorProfile {
        if let cached = calibratedProfiles[array] { return cached }
        var tag: String?
        guard resourceCount(array) == 2, resourceName(array, 0, &tag), let tag else {
            throw PDFUnsupported("color space array")
        }
        let family = tag
        if family == "ICCBased" {
            var source: ResourceStream?
            guard resourceStream(array, 1, &source), let source else { throw PDFUnsupported("ICC stream") }
            return try iccProfile(source)
        }
        var parameters: ResourceDict?
        guard family == "CalGray" || family == "CalRGB", calibratedProfiles.count < 64,
              resourceDictionary(array, 1, &parameters), let fields = parameters else {
            throw PDFUnsupported("calibrated color space")
        }
        let white = try numbers(list(fields, "WhitePoint"), 3)
        let black = try has(fields, "BlackPoint") ? numbers(list(fields, "BlackPoint"), 3) : [0, 0, 0]
        guard white[0] > 0, white[1] == 1, white[2] > 0, black.allSatisfy({ $0 >= 0 }) else {
            throw PDFUnsupported("calibrated color points")
        }
        let space: RasterProfile?
        if family == "CalGray" {
            var gamma: Double = 1
            if has(fields, "Gamma") {
                guard resourceNumber(fields, "Gamma", &gamma), gamma > 0, gamma < 1e8 else {
                    throw PDFUnsupported("CalGray gamma")
                }
            }
            space = RasterProfile(white: white, black: black, gamma: [gamma])
        } else {
            let gamma = try has(fields, "Gamma") ? numbers(list(fields, "Gamma"), 3) : [1, 1, 1]
            let matrix = try has(fields, "Matrix") ? numbers(list(fields, "Matrix"), 9) : [1, 0, 0, 0, 1, 0, 0, 0, 1]
            guard gamma.allSatisfy({ $0 > 0 }) else { throw PDFUnsupported("CalRGB gamma") }
            space = RasterProfile(white: white, black: black, gamma: gamma, matrix: matrix)
        }
        let profile = PDFColorProfile(try require(space, "calibrated profile"), calibrated: true)
        calibratedProfiles[array] = profile
        return profile
    }

    func iccProfile(_ stream: ResourceStream) throws -> PDFColorProfile {
        if let cached = profiles[stream] { return cached }
        let fields = try require(resourceDictionary(stream), "ICC profile dictionary")
        let bytes = try decoded(stream)
        profileBytes += bytes.count
        guard profiles.count < 64, profileBytes <= 16 << 20 else {
            throw PDFUnsupported("ICC color space")
        }
        let channels = try integer(fields, "N")
        let space: RasterProfile
        if let embedded = RasterProfile(iccData: bytes, channels: channels) {
            space = embedded
        } else if channels == 3, name(fields, "Alternate") == "DeviceRGB" {
            space = .deviceRGB
        } else {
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
        let converter = count == 4 ? PDFColorConversion.cmyk(iccData: bytes) : nil
        let profile = PDFColorProfile(space, limits: ranges == standard ? nil : ranges, cmykConverter: converter)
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
            strokePattern = nil
            strokeSpace = space
            stroke = value
        } else {
            fillPattern = nil
            fillSpace = space
            fill = value
        }
    }
}
