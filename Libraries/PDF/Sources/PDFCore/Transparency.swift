import CoreGraphics
import GraphicsCore
import GraphicsCoreCG

public enum PDFPaintBlend: String, Sendable {
    case normal = "Normal", multiply = "Multiply", screen = "Screen"
    case overlay = "Overlay", darken = "Darken", lighten = "Lighten"

    case colorDodge = "ColorDodge", colorBurn = "ColorBurn", hardLight = "HardLight", softLight = "SoftLight"
    case difference = "Difference", exclusion = "Exclusion"
    case hue = "Hue", saturation = "Saturation", color = "Color", luminosity = "Luminosity"

    var cgMode: CGBlendMode {
        switch self {
        case .normal: .normal
        case .multiply: .multiply
        case .screen: .screen
        case .overlay: .overlay
        case .darken: .darken
        case .lighten: .lighten
        case .colorDodge: .colorDodge
        case .colorBurn: .colorBurn
        case .hardLight: .hardLight
        case .softLight: .softLight
        case .difference: .difference
        case .exclusion: .exclusion
        case .hue: .hue
        case .saturation: .saturation
        case .color: .color
        case .luminosity: .luminosity
        }
    }

    init(_ fields: Dict) throws {
        func mode(_ key: String) -> Self? {
            key == "Compatible" ? .normal : Self(rawValue: key)
        }
        if let modes = list(fields, "BM") {
            // PDF preference lists may start with a vendor-specific mode.
            // Only use a fallback that the author explicitly provided.
            let count = CGPDFArrayGetCount(modes)
            guard (1...65536).contains(count) else { throw PDFUnsupported("blend array length") }
            var selected: Self?
            for i in 0..<count {
                var raw: UnsafePointer<CChar>?
                guard CGPDFArrayGetName(modes, i, &raw), let raw else { throw PDFUnsupported("blend array") }
                if selected == nil { selected = mode(String(cString: raw)) }
            }
            self = try require(selected, "blend mode")
        } else {
            self = try require(name(fields, "BM").flatMap(mode), "blend mode")
        }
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
        softMask = nil
        blend = .normal
    }
}

extension Interpreter {
    private func groupSpace(_ group: Dict, _ resources: Dict?) throws -> PaintSpace {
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
        return space
    }

    struct TransparencyGroup {
        let layer: Bool
        let masked: Bool
        let knockoutStart: Int?
    }

    /// Non-isolated source-over groups can be flattened at unit opacity.
    /// With partial opacity isolation is equivalent only for normal blending.
    func beginTransparency(_ container: Dict, resources: Dict?, pageGroup: Bool) throws -> TransparencyGroup? {
        guard has(container, "Group") else { return nil }
        let group = try require(dict(container, "Group"), "group dictionary")
        guard name(group, "S") == "Transparency" else { throw PDFUnsupported("unsupported group") }
        let knockout = try flag(group, "K")
        if has(group, "CS") {
            let space = try groupSpace(group, resources)
            switch space {
            case .gray where maskDepth > 0: break
            case .rgb: break
            case .profile(let profile) where profile.space.model == .rgb: break
            default: throw PDFUnsupported("group blending color space")
            }
        }
        let isolated = try flag(group, "I") || pageGroup
        guard case .solid(let color) = state.fill else { throw PDFUnsupported("group opacity") }
        let opacity = color.components.w
        let blend = state.blend
        let layer = isolated || state.softMask != nil || opacity != 1 || blend != .normal
        if layer {
            guard !needsBackdrop || blend == .normal else { throw PDFUnsupported("group backdrop blend") }
            commands.append(.beginTransparency(opacity, blend))
            if let mask = state.softMask { commands.append(.beginSoftMask(mask)) }
            needsBackdrop = !isolated
        }
        // The invocation's opacity and mask apply outside the group.
        let result = TransparencyGroup(layer: layer, masked: state.softMask != nil,
                                       knockoutStart: knockout && !reading ? commands.count : nil)
        try state.resetGroupPaint()
        return result
    }

    func endTransparency(_ group: TransparencyGroup?) throws {
        guard let group else { return }
        if let start = group.knockoutStart {
            try validateKnockout(commands[start...])
        }
        if group.masked { commands.append(.endSoftMask) }
        if group.layer { commands.append(.endTransparency) }
    }

    // With Normal blending and unit opacity, coverage alone determines how
    // much of a previous object survives. Source-over then equals knockout.
    // Inspect the emitted commands including nested Forms and text procedures.
    private func validateKnockout(_ content: ArraySlice<PageCommand>) throws {
        func opaque(_ brush: Brush?) -> Bool {
            guard let brush else { return true }
            guard case .solid(let color) = brush else { return false }
            return color.components.w == 1
        }
        let unsupported = PDFUnsupported("knockout requires opaque normal paint")
        for command in content {
            switch command.drawing.command {
            case .save, .restore, .clip, .endTransparency: break
            case .beginTransparency(let opacity, let blend):
                guard opacity == 1, blend == .normal else { throw unsupported }
            case .path(_, let paint), .text(_, let paint):
                guard opaque(paint.fill), opaque(paint.stroke) else { throw unsupported }
            case .image(let id, _, _):
                if opaqueKnockoutImages.contains(id) { continue }
                guard let index = Int(id.key), images.indices.contains(index) else { throw unsupported }
                let image = images[index]
                guard image.id == id, image.format == .premultipliedRGBA8,
                      image.rowBytes == image.width * 4 else { throw unsupported }
                for row in 0..<image.height {
                    try Task.checkCancellation()
                    let offset = row * image.rowBytes
                    for i in stride(from: offset + 3, to: offset + image.rowBytes, by: 4) {
                        guard image.bytes[i] == 255 else { throw unsupported }
                    }
                }
                opaqueKnockoutImages.insert(id)
            case .beginSoftMask, .endSoftMask, .transformedStroke: throw unsupported
            }
        }
    }

    func appendPaint(_ command: PageCommand, opacity: Double = 1) throws {
        let layer = state.blend != .normal || opacity != 1
        guard !needsBackdrop || state.blend == .normal else { throw PDFUnsupported("non-isolated backdrop blend") }
        if layer { commands.append(.beginTransparency(opacity, state.blend)) }
        if let mask = state.softMask { commands.append(.beginSoftMask(mask)) }
        commands.append(command)
        if state.softMask != nil { commands.append(.endSoftMask) }
        if layer { commands.append(.endTransparency) }
    }
}

public struct PDFSoftMask: Sendable {
    public let commands: [PageCommand]
    public let luminosity: Bool
    @_spi(PDFRendering) public let transfer: PDFMaskTransfer?
    let textClips: [Int: [TextClipGlyph]]
    let procedureRanges: [Int: Int]
}

extension Interpreter {
    /// Freeze the mask in page coordinates at gs, before later cm operators.
    /// Share the page resource table and expansion budgets, but keep the
    /// group's text and procedure indices out of the document body.
    func softMask(_ fields: Dict, _ resources: Dict?, _ depth: Int) throws -> Int? {
        if name(fields, "SMask") == "None" || reading { return nil }
        let mask = try require(dict(fields, "SMask"), "soft mask dictionary")
        let mode = try require(name(mask, "S"), "soft mask mode")
        guard mode == "Alpha" || mode == "Luminosity",
              let form = stream(mask, "G"), let d = CGPDFStreamGetDictionary(form),
              name(d, "Subtype") == "Form", let group = dict(d, "Group"),
              name(group, "S") == "Transparency", maskDepth < 8 else {
            throw PDFUnsupported("soft mask group or transfer")
        }
        let transfer = try PDFMaskTransfer.parse(mask, budget: &transferBudget)
        var background: Brush?
        if mode == "Luminosity" {
            guard has(group, "CS") else { throw PDFUnsupported("luminosity mask color space") }
            if has(mask, "BC") {
                let space = try groupSpace(group, dict(d, "Resources") ?? resources)
                let values = try numbers(list(mask, "BC"), space.count)
                background = try space.brush(values, alpha: 1, intent: state.intent)
            }
        }
        let saved = state, backdrop = needsBackdrop, stencil = type3Stencil
        let first = commands.count, text = glyphs.count, span = spans.count
        let savedClips = textClips
        textClips = [:]
        let savedProcedures = procedureRanges
        procedureRanges = [:]
        maskDepth += 1
        defer {
            maskDepth -= 1
            procedureRanges = savedProcedures
            textClips = savedClips
            state = saved
            needsBackdrop = backdrop
            type3Stencil = stencil
            commands.removeSubrange(first...)
            glyphs.removeSubrange(text...)
            spans.removeSubrange(span...)
        }
        state = State(ctm: saved.ctm)
        needsBackdrop = false
        type3Stencil = nil
        // BC covers the entire mask, including space outside the form BBox.
        if let background {
            let paper = try GraphicsCG.path(CGPath(rect: pageRect, transform: nil))
            commands.append(.path(paper, try Paint(fill: background)))
        }
        try object(form, resources, depth)
        let id = masks.count
        // Mask commands are detached from the parent stream. Keep each
        // composite glyph atomic in the new, zero-based command array.
        let clips = Dictionary(uniqueKeysWithValues: textClips.map { ($0.key - first, $0.value) })
        let ranges = Dictionary(uniqueKeysWithValues: procedureRanges.map { ($0.key - first, $0.value - first) })
        masks.append(PDFSoftMask(commands: Array(commands[first...]), luminosity: mode == "Luminosity",
                                 transfer: transfer, textClips: clips, procedureRanges: ranges))
        return id
    }
}
