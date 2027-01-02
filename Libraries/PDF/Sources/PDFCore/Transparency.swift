import CoreGraphics
@_spi(Rendering) @_spi(PDFRendering) import GraphicsCore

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

    init(_ fields: ResourceDict) throws {
        func mode(_ key: String) -> Self? {
            key == "Compatible" ? .normal : Self(rawValue: key)
        }
        if let modes = list(fields, "BM") {
            // PDF preference lists may start with a vendor-specific mode.
            // Only use a fallback that the author explicitly provided.
            let count = resourceCount(modes)
            guard (1...65536).contains(count) else { throw PDFUnsupported("blend array length") }
            var selected: Self?
            for i in 0..<count {
                var raw: String?
                guard resourceName(modes, i, &raw), let raw else { throw PDFUnsupported("blend array") }
                if selected == nil { selected = mode(raw) }
            }
            self = try require(selected, "blend mode")
        } else {
            self = try require(name(fields, "BM").flatMap(mode), "blend mode")
        }
    }
}

private func flag(_ fields: ResourceDict, _ key: String, default value: Bool = false) throws -> Bool {
    guard has(fields, key) else { return value }
    var bit = false
    guard resourceBoolean(fields, key, &bit) else { throw PDFUnsupported("invalid /\(key) boolean") }
    return bit
}

extension State {
    // Direct children of an isolated knockout group all see its initial
    // transparent backdrop. With zero backdrop alpha, the blend function
    // contributes nothing. Keep the actual BM for graphics state saves.
    var effectiveBlend: PDFPaintBlend { clearKnockoutBackdrop ? .normal : blend }

    mutating func transparency(_ fields: ResourceDict) throws -> Int {
        var count = 0
        if has(fields, "BM") {
            blend = try PDFPaintBlend(fields)
            count += 1
        }
        if has(fields, "SMask") {
            count += 1
        }
        for key in ["AIS", "TK", "OP", "op"] where has(fields, key) {
            let enabled = try flag(fields, key)
            // OP and op control separation plates. Composite RGB preview
            // validates both flags but has no independent plates to preserve.
            if key == "AIS" {
                // Source-over compositing uses the product of shape and opacity.
                // A knockout group also needs the two factors separately.
                if enabled && insideKnockout { throw PDFUnsupported("knockout alpha shape") }
                alphaIsShape = enabled
            }
            if key == "TK" && !enabled {
                throw PDFUnsupported("/\(key) \(enabled)")
            }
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
    private func groupSpace(_ group: ResourceDict, _ resources: ResourceDict?) throws -> PaintSpace {
        if let key = name(group, "CS") { return try paintSpace(key, resources: resources) }
        return .profile(try colorProfile(require(list(group, "CS"), "group color space")))
    }

    // The need to read the external backdrop is known only at group
    // close. Keep balanced slots inside each direct child's blend layer
    // so that moving a mask never invalidates text or redaction indices.
    // Graphics state copies share the slots across q/Q and plain Forms.
    final class KnockoutMask {
        let id: Int
        private var slots = [Int]()

        init(_ id: Int) { self.id = id }

        func reserve(_ commands: inout [PageCommand], opening: Bool) {
            slots.append(commands.count)
            commands.append(opening ? .save : .restore)
        }

        func distribute(_ commands: inout [PageCommand]) {
            for (offset, index) in slots.enumerated() {
                commands[index] = offset.isMultiple(of: 2) ? .beginSoftMask(id) : .endSoftMask
            }
        }
    }

    struct TransparencyGroup {
        let parentMask: KnockoutMask?
        let knockoutMask: KnockoutMask?
        let layerIndex: Int?
        let masked: Bool
        let knockoutStart: Int?
        let resolvesBackdrop: Bool
        let cmykScreenComposite: Bool
    }

    /// Non-isolated source-over groups can be flattened at unit opacity.
    /// With partial opacity isolation is equivalent only for normal blending.
    func beginTransparency(_ container: ResourceDict, resources: ResourceDict?, pageGroup: Bool) throws -> TransparencyGroup? {
        guard has(container, "Group") else { return nil }
        let group = try require(dict(container, "Group"), "group dictionary")
        guard name(group, "S") == "Transparency" else { throw PDFUnsupported("unsupported group") }
        let knockout = try flag(group, "K")
        guard !knockout || !state.alphaIsShape else { throw PDFUnsupported("knockout alpha shape") }
        var cmyk = state.withinCMYKGroup
        if has(group, "CS") {
            let space = try groupSpace(group, resources)
            switch space {
            case .gray where maskDepth > 0: break
            case .profile(let profile) where maskDepth > 0 && profile.space.numberOfComponents == 1: break
            case .rgb: break
            // The screen compositor uses sRGB. Profiled CMYK paints and
            // images already convert to it before entering the group.
            case .profile(let profile) where profile.space.numberOfComponents == 3: break
            case .profile(let profile) where profile.space.numberOfComponents == 4: cmyk = true
            default: throw PDFUnsupported("group blending color space")
            }
        }
        let isolated = try flag(group, "I") || pageGroup || state.clearKnockoutBackdrop
        guard case .solid(let color) = state.fill else { throw PDFUnsupported("group opacity") }
        let opacity = color.components.w
        let blend = state.effectiveBlend
        // A normal invocation can distribute its opacity and mask over
        // disjoint knockout children and let each see the original backdrop.
        let external = knockout && !isolated && !state.insideKnockout && !needsBackdrop
            && blend == .normal
        let parentMask = state.knockoutMask
        state.knockoutMask = external ? state.softMask.map(KnockoutMask.init) : nil
        state.reserveKnockoutImageOpacity = external && opacity != 1
        let layer = isolated || knockout || state.insideKnockout || state.softMask != nil || opacity != 1 || blend != .normal
        let layerIndex = layer ? commands.count : nil
        if layer {
            guard !needsBackdrop || blend == .normal || !state.insideKnockout else {
                throw PDFUnsupported("knockout backdrop blend")
            }
            commands.append(.beginTransparency(opacity, blend))
            parentMask?.reserve(&commands, opening: true)
            if let mask = state.softMask { commands.append(.beginSoftMask(mask)) }
            needsBackdrop = !isolated && !external
        }
        // The invocation's opacity and mask apply outside the group.
        let result = TransparencyGroup(parentMask: parentMask, knockoutMask: state.knockoutMask,
                                       layerIndex: layerIndex, masked: state.softMask != nil,
                                       knockoutStart: knockout && !reading ? commands.count : nil,
                                       resolvesBackdrop: layer && !isolated && !external && !knockout && !state.insideKnockout,
                                       cmykScreenComposite: cmyk && isScreenRender)
        try state.resetGroupPaint()
        state.withinCMYKGroup = cmyk
        // An enclosing knockout group still needs separate outlines and
        // glyph removal before its children contribute to the group shape.
        state.insideKnockout = state.insideKnockout || knockout
        // Normal subgroups accumulate their own backdrop between children.
        state.clearKnockoutBackdrop = knockout && isolated
        return result
    }

    func endTransparency(_ group: TransparencyGroup?) throws {
        guard let group, let layer = group.layerIndex else { return }
        if group.resolvesBackdrop { try resolveBackdropBlend(layer: layer, cmykScreenComposite: group.cmykScreenComposite) }
        var end = PageCommand.endTransparency
        if let start = group.knockoutStart {
            if group.cmykScreenComposite {
                // Keep a bounded screen replay when expanding knockout
                // geometry would exceed the vector subtraction budget.
                let original = Array(commands[layer...])
                do {
                    end = try resolveKnockout(start: start, layer: layer, mask: group.knockoutMask,
                                              deferDifferences: true)
                } catch let error as PDFUnsupported where error.description == Self.knockoutPathComplexity {
                    commands.replaceSubrange(layer..., with: original)
                }
            } else {
                end = try resolveKnockout(start: start, layer: layer, mask: group.knockoutMask)
            }
        }
        if group.masked {
            if case .restore = end { commands.append(.restore) }
            else { commands.append(.endSoftMask) }
        }
        group.parentMask?.reserve(&commands, opening: false)
        commands.append(end)
    }

    // A non-isolated group containing one blended child can apply its own
    // opacity and mask to that child, whose blend still sees the real backdrop.
    // Keep command indices stable for text clips and annotation ranges.
    private func resolveBackdropBlend(layer: Int, cmykScreenComposite: Bool) throws {
        var depth = 0
        var paints = 0
        var child: (start: Int, end: Int?, opacity: Double, blend: PDFPaintBlend)?
        for index in (layer + 1)..<commands.count {
            switch commands[index].drawing.command {
            case .beginTransparency(let opacity, let blend):
                if depth == 0 {
                    paints += 1
                    if blend != .normal { child = (index, nil, opacity, blend) }
                }
                depth += 1
            case .endTransparency:
                depth -= 1
                if depth == 0, child?.end == nil { child?.end = index }
            case .path, .text, .image:
                if depth == 0 { paints += 1 }
            default: break
            }
        }
        guard let child else { return }
        guard paints == 1, let end = child.end,
              case .beginTransparency(let opacity, .normal) = commands[layer] else {
            // For an sRGB preview of a CMYK group, keep the existing
            // composited layer when its internal backdrop cannot be folded
            // into a single paint. The layer retains its opacity and mask.
            if cmykScreenComposite { return }
            throw PDFUnsupported("non-isolated backdrop blend")
        }
        commands[layer] = .beginTransparency(opacity * child.opacity, child.blend)
        commands[child.start] = .save
        commands[end] = .restore
    }

    // Normal knockout replaces previous color in proportion to shape,
    // independently of opacity. If all objects share one alpha, draw them
    // opaque and apply that factor once, preserving antialiased edges.
    private func resolveKnockout(start: Int, layer: Int, mask: KnockoutMask?,
                                 deferDifferences: Bool = false) throws -> PageCommand {
        let unsupported = PDFUnsupported("unsupported knockout paint")
        var alpha: Double?
        var mixed = false
        var grouped = false
        var groupDepth = 0
        var externalBlend = false
        var imageOpacity = 1.0
        func check(_ brush: Brush?) throws {
            guard let brush else { return }
            guard case .solid(let color) = brush else { throw unsupported }
            let value = color.components.w
            if let alpha, alpha != value { mixed = true }
            alpha = value
        }
        for index in start..<commands.count {
            switch commands[index].drawing.command {
            case .save, .restore, .clip: break
            case .endTransparency:
                groupDepth -= 1
                if groupDepth == 0 { imageOpacity = 1 }
            case .beginTransparency(let opacity, let blend):
                // Blends deeper in a subgroup use that subgroup's backdrop.
                if groupDepth == 0, blend != .normal { externalBlend = true }
                groupDepth += 1
                // appendPaint places a single image inside a private clip.
                // Its alpha can be hoisted with the other direct paints.
                // Never hoist a Form's opacity across overlapping children.
                if groupDepth == 1, blend == .normal, index + 5 < commands.count,
                   case .save = commands[index + 1], case .clip = commands[index + 2],
                   case .image(let id, _, _) = commands[index + 3], hardKnockoutImages.contains(id),
                   case .restore = commands[index + 4], case .endTransparency = commands[index + 5] {
                    imageOpacity = opacity
                    continue
                }
                grouped = true
                if opacity != 1 { mixed = true }
            case .path(_, let paint), .text(_, let paint):
                try check(paint.fill)
                try check(paint.stroke)
            case .image(let id, _, _):
                if let alpha, alpha != imageOpacity { mixed = true }
                alpha = imageOpacity
                if hardKnockoutImages.contains(id) { continue }
                if softKnockoutImages.contains(id) {
                    mixed = true
                    continue
                }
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
            case .beginSoftMask, .endSoftMask: mixed = true
            case .transformedStroke: throw unsupported
            }
        }
        if externalBlend {
            guard case .beginTransparency(let opacity, .normal) = commands[layer] else { throw unsupported }
            if let mask {
                commands[layer + 1] = .save
                mask.distribute(&commands)
            }
            try resolveKnockoutFills(start: start, externalOpacity: opacity, deferDifferences: deferDifferences)
            // Preserve command positions used by text clips and redaction.
            commands[layer] = .save
            return .restore
        }
        // Equal child opacities cannot be hoisted across a source-over
        // subgroup: the overlap there must retain both contributions.
        if mixed || (grouped && (alpha ?? 1) < 1) {
            try resolveKnockoutFills(start: start, deferDifferences: deferDifferences)
            return .endTransparency
        }
        guard let alpha, alpha != 1 else { return .endTransparency }
        guard case .beginTransparency(let opacity, let blend) = commands[layer] else { throw unsupported }
        commands[layer] = .beginTransparency(opacity * alpha, blend)
        func opaque(_ brush: Brush?) throws -> Brush? {
            guard case .solid(let color) = brush else { return nil }
            let v = color.components
            return .solid(try SRGBA(v.x, v.y, v.z))
        }
        func paint(_ p: Paint) throws -> Paint {
            try Paint(fill: opaque(p.fill), rule: p.rule, stroke: opaque(p.stroke), style: p.style)
        }
        for i in start..<commands.count {
            let (item, space) = commands[i].drawing
            let result: PageCommand
            switch item {
            case .path(let path, let p): result = .path(path, try paint(p))
            case .text(let run, let p): result = .text(run, try paint(p))
            case .beginTransparency: result = .beginTransparency(1, .normal)
            default: continue
            }
            commands[i] = space.map { .transformedStroke(result, $0) } ?? result
        }
        return .endTransparency
    }

    // Expand dashes and the pen in the same coordinate system as MVG. A
    // nonuniform CTM must not stretch the centerline a second time.
    func strokeOutline(_ path: [PathElement2D], _ style: StrokeStyle,
                       _ space: PDFStrokeSpace?, budget: inout Int) throws -> [PathElement2D] {
        budget -= path.count
        guard budget >= 0 else { throw PDFUnsupported("stroke outline complexity") }
        func transformed(_ points: [PathElement2D], by matrix: Affine2D) throws -> [PathElement2D] {
            return try Geometry64.apply(Geometry64.checked(matrix), to: points)
        }
        var forward = try space.map { try Geometry64.checked($0.userToPage) } ?? .identity
        var center = path
        if let space, space.hairline || space.adjust {
            // Native output has no target pixel grid. Never bake an
            // arbitrary screen resolution into a redacted vector page.
            guard let scale else { throw PDFUnsupported("device-dependent stroke outline") }
            if !style.dash.isEmpty {
                let dashed = try style.dashedPath(transformed(path, by: forward.inverted()))
                center = try transformed(dashed, by: forward)
            }
            let resolved = try space.devicePen(center, width: style.width, scale: scale)
            let inverse = try Geometry64.checked(resolved.pageToPen)
            center = try transformed(resolved.center, by: inverse)
            forward = inverse.inverted()
        } else {
            let local = try space == nil ? path : transformed(path, by: forward.inverted())
            center = try style.dashedPath(local)
        }
        let outline = try style.strokeOutline(center)
        budget -= outline.count
        guard budget >= 0 else { throw PDFUnsupported("stroke outline complexity") }
        if space == nil { return outline }
        return try transformed(outline, by: forward)
    }

    // Only lower text to paths in mixed-opacity groups. The reading and
    // correction interpreters still use the original codes and advances.
    private func knockoutText(_ run: GlyphRun, budget: inout Int) throws -> [PathElement2D] {
        var path = [PathElement2D]()
        for glyph in run.glyphs {
            try Task.checkCancellation()
            guard let outline = outlines.paths[run.font]?[glyph.id], let t = glyph.transform else {
                throw PDFUnsupported("knockout text outline")
            }
            budget -= outline.count
            guard budget >= 0 else { throw PDFUnsupported("knockout text complexity") }
            let transform = Affine2D(a: t.a, b: t.b, c: t.c, d: t.d,
                                              tx: glyph.position.x, ty: glyph.position.y)
            path += try Geometry64.apply(transform, to: outline)
        }
        return path
    }

    // Soft masks modulate opacity over the entire image. A hard mask
    // instead excludes cells from the shape, even at zero group opacity.
    private func knockoutImage(_ id: ImageID, _ placement: Affine2D, nearest: Bool, budget: inout Int) throws -> PDFContour {
        let t = try Geometry64.checked(placement)
        guard hardKnockoutImages.contains(id) else {
            return try PDFContour(rect: Rect2D(x: 0, y: 0, width: 1, height: 1)).transformed(t)
        }
        guard let index = Int(id.key), images.indices.contains(index) else {
            throw PDFUnsupported("knockout image resource")
        }
        let image = images[index]
        // Vector subtraction cannot represent the fractional shape between
        // interpolated cells of different coverage. Never snap that edge.
        if !nearest {
            let first = image.bytes[3]
            for row in 0..<image.height {
                try Task.checkCancellation()
                let offset = row * image.rowBytes
                for i in stride(from: offset + 3, to: offset + image.rowBytes, by: 4) {
                    guard image.bytes[i] == first else { throw PDFUnsupported("interpolated knockout mask") }
                }
            }
            if first == 0 { return PDFContour() }
            guard first == 255 else { throw PDFUnsupported("fractional knockout mask") }
            return try PDFContour(rect: Rect2D(x: 0, y: 0, width: 1, height: 1)).transformed(t)
        }
        let cells = PDFContour()
        let width = Double(image.width), height = Double(image.height)
        let grid = Affine2D(scaleX: 1 / width, y: 1 / height).concatenating(t)
        for row in 0..<image.height {
            try Task.checkCancellation()
            var start: Int?
            for x in 0...image.width {
                let alpha = x == image.width ? 0 : image.bytes[row * image.rowBytes + 4 * x + 3]
                guard alpha == 0 || alpha == 255 else { throw PDFUnsupported("interpolated knockout mask") }
                if alpha == 255 {
                    if start == nil { start = x }
                } else if let left = start {
                    budget -= 5
                    guard budget >= 0 else { throw PDFUnsupported("knockout mask complexity") }
                    cells.addRect(Rect2D(x: Double(left), y: Double(row), width: Double(x - left), height: 1))
                    start = nil
                }
            }
        }
        return try cells.normalized(using: .nonZero).transformed(grid)
    }

    // A translucent fill removes earlier paint even at alpha zero. Collect
    // its clipped shape before walking backwards. Keep command indices stable
    // for editing, mask replay and native redaction.
    private static let knockoutPathBudget = 500_000
    private static let knockoutPathComplexity = "knockout path complexity"

    private struct KnockoutDifference {
        let index: Int
        let original, covered: PDFContour
        let paint: Paint?
    }

    private func resolveKnockoutFills(start: Int, externalOpacity: Double = 1, deferDifferences: Bool) throws {
        var clip = RedactionClip(pageRect)
        var stack = [RedactionClip]()
        var shapes = [Int: PDFContour]()
        var masked = false
        var groups = [Int]()
        var budget = Self.knockoutPathBudget
        func charge(_ path: PDFContour) throws {
            budget -= path.elements.count
            guard budget >= 0 else { throw PDFUnsupported(Self.knockoutPathComplexity) }
        }
        func shape(_ path: [PathElement2D], _ rule: FillRule) throws -> PDFContour {
            budget -= path.count
            guard budget >= 0 else { throw PDFUnsupported(Self.knockoutPathComplexity) }
            return try PDFContour(path).normalized(using: rule)
        }
        for i in start..<commands.count {
            try Task.checkCancellation()
            if !redactionCuts.isEmpty, procedureRanges[i] != nil {
                throw PDFUnsupported("mixed knockout procedure redaction")
            }
            let (item, space) = commands[i].drawing
            var operation = item
            if case .text(let run, let paint) = operation {
                operation = .path(try knockoutText(run, budget: &budget), paint)
                commands[i] = operation
            }
            if case .path(let path, let paint) = operation, let style = paint.style {
                guard paint.fill == nil else { throw PDFUnsupported("combined knockout path") }
                let outline = try strokeOutline(path, style, space, budget: &budget)
                commands[i] = .path(outline, try Paint(fill: paint.stroke))
            }
            switch commands[i] {
            case .beginTransparency(let opacity, let blend):
                if groups.isEmpty, externalOpacity != 1 {
                    commands[i] = .beginTransparency(opacity * externalOpacity, blend)
                }
                groups.append(i)
            case .endTransparency: _ = try require(groups.popLast(), "knockout group")
            case .beginSoftMask: masked = true
            case .endSoftMask: masked = false
            case .save: stack.append(clip)
            case .restore: clip = try require(stack.popLast(), "knockout clip")
            case .clip(let path, let rule):
                let boundary: PDFContour
                if !redactionCuts.isEmpty, let glyphs = textClips[i] {
                    boundary = try TextClipGlyph.retainedPath(glyphs, cuts: redactionCuts, budget: &budget,
                                                             stroke: strokePath)
                } else {
                    boundary = try PDFContour(path)
                }
                try clip.constrain(boundary, rule: rule, budget: &budget)
            case .image(let id, let placement, let nearest):
                if !groups.isEmpty || masked || softKnockoutImages.contains(id) {
                    let ink = try knockoutImage(id, placement, nearest: nearest, budget: &budget)
                    try record(ink, at: i)
                }
            case .path(let path, let paint):
                guard paint.stroke == nil, case .solid(let color) = paint.fill else {
                    throw PDFUnsupported("mixed knockout stroke")
                }
                if groups.isEmpty, externalOpacity != 1 {
                    let v = color.components
                    let scaled = try SRGBA(v.x, v.y, v.z, v.w * externalOpacity)
                    commands[i] = .path(path, try Paint(fill: .solid(scaled), rule: paint.rule))
                }
                // AIS is false. The mask changes opacity only, so even
                // fully masked parts of the shape erase earlier paint.
                if externalOpacity != 1 || !groups.isEmpty || masked || color.components.w < 1 {
                    try record(shape(path, paint.rule), at: i)
                }
            default: throw PDFUnsupported("mixed knockout objects")
            }
        }
        func record(_ ink: PDFContour, at index: Int) throws {
            let clipped = try clip.intersect(ink, rule: .nonZero, budget: &budget)
            try charge(clipped)
            // Defer the union until the reverse walk has passed every
            // child, preserving normal blending inside nested groups.
            let owner = groups.first ?? index
            shapes[owner] = try adding(clipped, to: shapes[owner])
        }
        func adding(_ ink: PDFContour, to previous: PDFContour?) throws -> PDFContour {
            guard let previous else { return ink }
            if ink.isEmpty { return previous }
            try charge(previous)
            let union = try previous.union(ink)
            try charge(union)
            return union
        }
        var covered: PDFContour?
        var pending = [KnockoutDifference]()
        var pendingElements = 0
        func apply(_ cut: KnockoutDifference) throws {
            try Task.checkCancellation()
            let remaining = try cut.original.subtracting(cut.covered)
            try charge(remaining)
            if let paint = cut.paint {
                commands[cut.index] = .path(remaining.elements, try Paint(fill: paint.fill))
            } else {
                commands[cut.index] = .clip(remaining.elements, .nonZero)
            }
        }
        func flushDifferences() throws {
            for cut in pending { try apply(cut) }
            pending.removeAll(keepingCapacity: true)
            pendingElements = 0
        }
        func subtract(_ original: PDFContour, _ covered: PDFContour, at index: Int, paint: Paint? = nil) throws {
            let cut = KnockoutDifference(index: index, original: original, covered: covered, paint: paint)
            // CMYK screen previews already fall back when the budget is
            // exhausted. Pay known coverage costs before producing differences.
            // Each queued cut writes to its own paint or private image clip.
            let count = original.elements.count + covered.elements.count
            if deferDifferences && count <= Self.knockoutPathBudget {
                if count > Self.knockoutPathBudget - pendingElements { try flushDifferences() }
                pending.append(cut)
                pendingElements += count
            } else {
                if deferDifferences { try flushDifferences() }
                try apply(cut)
            }
        }
        for i in (start..<commands.count).reversed() {
            try Task.checkCancellation()
            if let covered, case .path(let path, let paint) = commands[i] {
                let original = try shape(path, paint.rule)
                if original.boundingBox.intersects(covered.boundingBox) {
                    try charge(covered)
                    try subtract(original, covered, at: i, paint: paint)
                }
            }
            if let covered, case .image(_, let placement, _) = commands[i] {
                let bounds = Rect2D(x: 0, y: 0, width: 1, height: 1).applying(try Geometry64.checked(placement))
                if bounds.intersects(covered.boundingBox) {
                    guard i > start, case .clip(let path, let rule) = commands[i - 1] else {
                        throw PDFUnsupported("missing knockout image clip")
                    }
                    try charge(covered)
                    try subtract(shape(path, rule), covered, at: i - 1)
                }
            }
            if let ink = shapes[i], !ink.isEmpty {
                covered = try adding(ink, to: covered)
            }
        }
        try flushDifferences()
    }

    func appendPaint(_ command: PageCommand, opacity: Double = 1) throws {
        let blend = state.effectiveBlend
        var layer = blend != .normal || opacity != 1
        // Unlike paths, images have no color alpha to scale at group close.
        if state.reserveKnockoutImageOpacity, case .image = command { layer = true }
        guard !needsBackdrop || blend == .normal || !state.insideKnockout else {
            throw PDFUnsupported("knockout backdrop blend")
        }
        if layer { commands.append(.beginTransparency(opacity, blend)) }
        state.knockoutMask?.reserve(&commands, opening: true)
        if let mask = state.softMask { commands.append(.beginSoftMask(mask)) }
        if state.insideKnockout, case .image = command {
            // Reserve a private clip before other command indices escape.
            // Native redaction uses the same clip to discard hidden samples.
            commands.append(.save)
            commands.append(.clip(PDFContour(rect: pageRect).elements, .nonZero))
            commands.append(command)
            commands.append(.restore)
        } else {
            commands.append(command)
        }
        if state.softMask != nil { commands.append(.endSoftMask) }
        state.knockoutMask?.reserve(&commands, opening: false)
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
    func softMask(_ fields: ResourceDict, _ resources: ResourceDict?, _ depth: Int) throws -> Int? {
        if name(fields, "SMask") == "None" || reading { return nil }
        let mask = try require(dict(fields, "SMask"), "soft mask dictionary")
        let mode = try require(name(mask, "S"), "soft mask mode")
        guard mode == "Alpha" || mode == "Luminosity",
              let form = stream(mask, "G"), let d = resourceDictionary(form),
              name(d, "Subtype") == "Form", let group = dict(d, "Group"),
              name(group, "S") == "Transparency", maskDepth < 8 else {
            throw PDFUnsupported("soft mask group or transfer")
        }
        let transfer = try PDFMaskTransfer.parse(mask, budget: &transferBudget, calculatorBudget: &calculatorBudget)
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
        state.withinCMYKGroup = saved.withinCMYKGroup
        needsBackdrop = false
        type3Stencil = nil
        // BC covers the entire mask, including space outside the form BBox.
        if let background {
            let paper = PDFContour(rect: pageRect).elements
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
