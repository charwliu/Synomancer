import CoreGraphics
import GraphicsCore

public enum PDFPaintBlend: String, Sendable {
    case normal = "Normal", multiply = "Multiply", screen = "Screen"
    case overlay = "Overlay", darken = "Darken", lighten = "Lighten"

    var cgMode: CGBlendMode {
        switch self {
        case .normal: .normal
        case .multiply: .multiply
        case .screen: .screen
        case .overlay: .overlay
        case .darken: .darken
        case .lighten: .lighten
        }
    }

    init(_ fields: Dict) throws {
        var selected = name(fields, "BM")
        if let modes = list(fields, "BM") {
            // Use the first entry only. An unsupported standard PDF blend must
            // not silently change to Normal on a rendering or export path.
            var raw: UnsafePointer<CChar>?
            guard CGPDFArrayGetName(modes, 0, &raw), let raw else { throw PDFUnsupported("blend array") }
            selected = String(cString: raw)
        }
        let mode = try require(selected, "blend mode")
        self = try mode == "Compatible" ? .normal : require(Self(rawValue: mode), "blend mode")
    }
}

private func flag(_ fields: Dict, _ key: String, default value: Bool = false) throws -> Bool {
    guard has(fields, key) else { return value }
    var bit: CGPDFBoolean = 0
    guard CGPDFDictionaryGetBoolean(fields, key, &bit) else { throw PDFUnsupported("transparency flag") }
    return bit != 0
}

extension State {
    mutating func transparency(_ fields: Dict) throws -> Int {
        var count = 0
        if has(fields, "BM") {
            blend = try PDFPaintBlend(fields)
            count += 1
        }
        if has(fields, "SMask") {
            guard name(fields, "SMask") == "None" else { throw PDFUnsupported("graphics soft mask") }
            count += 1
        }
        for key in ["AIS", "TK", "OP", "op"] where has(fields, key) {
            guard try flag(fields, key) == (key == "TK") else { throw PDFUnsupported("transparency state") }
            count += 1
        }
        if has(fields, "OPM") {
            guard try integer(fields, "OPM") <= 1 else { throw PDFUnsupported("overprint mode") }
            count += 1
        }
        return count
    }

    // The invocation's nonstroking alpha and blend apply to the composite.
    // Both alpha constants start at one inside the transparency group.
    mutating func resetGroupPaint() throws {
        func opaque(_ brush: Brush) throws -> Brush {
            guard case .solid(let color) = brush else { throw PDFUnsupported("group color") }
            let v = color.components
            return .solid(try SRGBA(v.x, v.y, v.z))
        }
        fill = try opaque(fill)
        stroke = try opaque(stroke)
        blend = .normal
    }
}

extension Interpreter {
    /// Non-isolated source-over groups can be flattened at unit opacity.
    /// With partial opacity isolation is equivalent only for normal blending.
    func beginTransparency(_ container: Dict, resources: Dict?, pageGroup: Bool) throws -> Bool {
        guard has(container, "Group") else { return false }
        let group = try require(dict(container, "Group"), "group dictionary")
        guard name(group, "S") == "Transparency", try !flag(group, "K") else {
            throw PDFUnsupported("unsupported group or knockout")
        }
        if has(group, "CS") {
            let space: PaintSpace
            if let key = name(group, "CS") {
                space = try paintSpace(key, resources: resources)
            } else {
                var tag: UnsafePointer<CChar>?
                var profile: Stream?
                guard let array = list(group, "CS"), CGPDFArrayGetCount(array) == 2,
                      CGPDFArrayGetName(array, 0, &tag), let tag, strcmp(tag, "ICCBased") == 0,
                      CGPDFArrayGetStream(array, 1, &profile), let profile else {
                    throw PDFUnsupported("group color space")
                }
                space = .profile(try iccProfile(profile))
            }
            switch space {
            case .rgb: break
            case .profile(let profile) where profile.model == .rgb: break
            default: throw PDFUnsupported("group blending color space")
            }
        }
        let isolated = try flag(group, "I") || pageGroup
        guard case .solid(let color) = state.fill else { throw PDFUnsupported("group opacity") }
        let opacity = color.components.w
        let blend = state.blend
        let layer = isolated || opacity != 1 || blend != .normal
        if layer {
            guard !needsBackdrop || blend == .normal else { throw PDFUnsupported("group backdrop blend") }
            commands.append(.beginTransparency(opacity, blend))
            needsBackdrop = !isolated
        }
        try state.resetGroupPaint()
        return layer
    }

    func appendPaint(_ command: PageCommand, opacity: Double = 1) throws {
        guard state.blend != .normal || opacity != 1 else {
            commands.append(command)
            return
        }
        guard !needsBackdrop || state.blend == .normal else { throw PDFUnsupported("non-isolated backdrop blend") }
        commands.append(.beginTransparency(opacity, state.blend))
        commands.append(command)
        commands.append(.endTransparency)
    }
}
