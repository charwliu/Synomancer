import CoreGraphics
import GraphicsCore
import GraphicsCoreCG

/// A soft mask resolved into disjoint regions of constant coverage.
/// No mask stream, source font or unpainted mask outline goes into the copy.
struct RedactionMask {
    struct Region {
        let path: CGPath
        let opacity: Double
    }

    struct Resolved {
        let regions: [Region]
        let excluded: CGPath
    }

    // A black mark in a luminosity group contributes zero light but can
    // still cover the entire backdrop. Retain alpha until the group closes.
    private struct Patch {
        let path: CGPath
        let coverage: Double
        let alpha: Double
    }

    private struct Layer {
        let parent: [Patch]
        let clip: CGPath
        let opacity: Double
        let mask: Resolved?
    }

    private var regions = [Patch]()
    private var clip: CGPath
    private var budget: Int
    private let luminosity: Bool

    init(paper: CGRect, luminosity: Bool, budget: Int) {
        clip = CGPath(rect: paper, transform: nil)
        self.luminosity = luminosity
        self.budget = budget
    }

    private mutating func charge(_ path: CGPath) throws {
        var count = 0
        path.applyWithBlock { _ in count += 1 }
        budget -= count + 1
        guard budget >= 0, count <= 250_000 else { throw PDFUnsupported("soft mask geometry budget") }
    }

    private mutating func paint(_ path: CGPath, _ brush: Brush, rule: FillRule) throws {
        guard case .solid(let color) = brush else { throw PDFUnsupported("nonuniform soft mask ink") }
        let v = color.components
        guard v.w > 0 else { return }
        // Preserve exact neutral values. In particular, white should not
        // force an extra transparency group because the weights round down.
        let luma = v.x == v.y && v.y == v.z ? v.x : 0.30 * v.x + 0.59 * v.y + 0.11 * v.z
        let intensity = luminosity ? luma : 1
        try charge(path)
        try charge(clip)
        let ink = path.normalized(using: rule == .evenOdd ? .evenOdd : .winding).intersection(clip)
        try composite(ink, coverage: intensity * v.w, alpha: v.w)
    }

    /// Nearest-neighbor samples cover exact pixel cells. Coalesce equal
    /// horizontal runs vertically before converting them into page geometry.
    /// An interpolated image is equivalent only when its mask is constant.
    private mutating func paintImage(_ image: ImageResource, _ placement: Affine2D, nearest: Bool) throws {
        struct Run: Hashable {
            let start, end, sample: Int
        }
        let width = image.width, height = image.height
        budget -= width * height
        guard budget >= 0, image.format == .premultipliedRGBA8, image.orientation == .up else {
            throw PDFUnsupported("soft mask image budget or format")
        }
        let bytes = image.bytes
        let useLuma = luminosity
        func sample(_ i: Int) -> Int {
            let alpha = Int(bytes[i + 3])
            // RGB is already premultiplied. Preserve alpha separately so a
            // dark sample can still obscure the mask's previous content.
            let light = useLuma ? 30 * Int(bytes[i]) + 59 * Int(bytes[i + 1]) + 11 * Int(bytes[i + 2]) : 100 * alpha
            return alpha << 16 | light
        }
        var paths = [Int: CGMutablePath]()
        var open = [Run: Int]()
        var count = 0
        func close(_ run: Run, from start: Int, to end: Int) throws {
            count += 1
            guard count <= 50_000 else { throw PDFUnsupported("soft mask image complexity") }
            let path = paths[run.sample] ?? CGMutablePath()
            path.addRect(CGRect(x: run.start, y: start, width: run.end - run.start, height: end - start))
            paths[run.sample] = path
            guard paths.count <= 256 else { throw PDFUnsupported("soft mask image levels") }
        }
        let first = sample(0)
        for y in 0..<height {
            try Task.checkCancellation()
            let row = y * image.rowBytes
            var current = [Run: Int]()
            var x = 0
            while x < width {
                let start = x, key = sample(row + 4 * x)
                guard nearest || key == first else { throw PDFUnsupported("interpolated soft mask image") }
                repeat { x += 1 } while x < width && sample(row + 4 * x) == key
                if key >> 16 == 0 { continue }
                let run = Run(start: start, end: x, sample: key)
                current[run] = open.removeValue(forKey: run) ?? y
                guard current.count <= 50_000 else { throw PDFUnsupported("soft mask image row") }
            }
            for (run, start) in open { try close(run, from: start, to: y) }
            open = current
        }
        for (run, start) in open { try close(run, from: start, to: height) }
        var matrix = try GraphicsCG.transform(placement).scaledBy(x: 1 / CGFloat(width), y: 1 / CGFloat(height))
        for key in paths.keys.sorted() {
            let path = try require(paths[key]?.copy(using: &matrix))
            try charge(clip)
            try charge(path)
            let ink = path.normalized(using: .winding).intersection(clip)
            try composite(ink, coverage: Double(key & 65535) / 25500, alpha: Double(key >> 16) / 255)
        }
    }

    private mutating func composite(_ ink: CGPath, coverage: Double, alpha: Double) throws {
        guard alpha > 0, !ink.isEmpty else { return }
        var next = [Patch]()
        var fresh = ink
        func add(_ shape: CGPath, _ value: Double, _ opacity: Double) throws {
            guard opacity > 0, !shape.isEmpty else { return }
            try charge(shape)
            guard next.count < 256 else { throw PDFUnsupported("soft mask regions") }
            next.append(Patch(path: shape, coverage: min(1, value), alpha: min(1, opacity)))
        }
        for region in regions {
            guard region.path.boundingBox.intersects(ink.boundingBox) else {
                next.append(region)
                continue
            }
            try charge(ink)
            try charge(region.path)
            try add(region.path.subtracting(ink), region.coverage, region.alpha)
            if alpha < 1 {
                try charge(fresh)
                try add(region.path.intersection(ink), coverage + (1 - alpha) * region.coverage,
                        alpha + (1 - alpha) * region.alpha)
                fresh = fresh.subtracting(region.path)
            }
        }
        try add(fresh, coverage, alpha)
        guard next.count <= 256 else { throw PDFUnsupported("soft mask regions") }
        regions = next
    }

    private mutating func finish(_ layer: Layer) throws {
        clip = layer.clip
        let group = regions
        regions = layer.parent
        // Apply a mask or constant alpha once to the isolated result,
        // including where several objects inside the group overlap.
        if regions.isEmpty, layer.mask == nil, layer.opacity == 1 {
            regions = group
            return
        }
        for patch in group {
            if let mask = layer.mask {
                for area in mask.regions {
                    try charge(patch.path)
                    try charge(area.path)
                    let shape = patch.path.intersection(area.path)
                    try composite(shape, coverage: patch.coverage * area.opacity, alpha: patch.alpha * area.opacity)
                }
            } else {
                try composite(patch.path, coverage: patch.coverage * layer.opacity, alpha: patch.alpha * layer.opacity)
            }
        }
    }

    mutating func resolve(_ mask: PDFSoftMask, cuts: [CGRect], nested: [Int: Resolved], resources: ResourceTable,
                          stroke: (CGPath, StrokeStyle, PDFStrokeSpace?) throws -> CGPath,
                          glyph: (PositionedGlyph, GlyphRun, Paint, PDFStrokeSpace?) throws -> (CGPath, CGPath?, CGRect),
                          procedureBounds: (ArraySlice<PageCommand>) throws -> CGRect)
        throws -> (mask: Resolved, remaining: Int) {
        var stack = [CGPath]()
        var layers = [Layer]()
        let excluded = CGMutablePath()
        var index = 0
        while index < mask.commands.count {
            try Task.checkCancellation()
            budget -= 1
            guard budget >= 0 else { throw PDFUnsupported("soft mask replay budget") }
            if let end = mask.procedureRanges[index] {
                guard end > index, end <= mask.commands.count else { throw PDFUnsupported("mask glyph range") }
                budget -= end - index + cuts.count
                guard budget >= 0 else { throw PDFUnsupported("mask glyph budget") }
                let bounds = try procedureBounds(mask.commands[index..<end])
                if !bounds.isNull, cuts.contains(where: { $0.intersects(bounds) }) {
                    // Skip the whole balanced sequence, including nested opacity
                    // groups. A surviving dark mask must not reveal the character.
                    excluded.addRect(bounds)
                    index = end
                    continue
                }
            }
            let current = index
            let (command, space) = mask.commands[current].drawing
            index += 1
            guard space?.hairline != true else { throw PDFUnsupported("soft mask hairline") }
            switch command {
            case .save: stack.append(clip)
            case .restore: clip = try require(stack.popLast())
            case .beginTransparency(let opacity, let blend):
                guard blend == .normal else { throw PDFUnsupported("soft mask blend") }
                layers.append(Layer(parent: regions, clip: clip, opacity: opacity, mask: nil))
                regions = []
            case .beginSoftMask(let id):
                let child = try require(nested[id], "nested soft mask")
                if !child.excluded.isEmpty {
                    try charge(child.excluded)
                    excluded.addPath(child.excluded)
                }
                layers.append(Layer(parent: regions, clip: clip, opacity: 1, mask: child))
                regions = []
            case .endTransparency, .endSoftMask:
                try finish(require(layers.popLast()))
            case .clip(let path, let rule):
                let shape: CGPath
                if let glyphs = mask.textClips[current] {
                    // ET installs one clip for the entire text object. Remove
                    // whole glyphs before intersecting with earlier clips.
                    let retained = CGMutablePath()
                    for glyph in glyphs {
                        try Task.checkCancellation()
                        budget -= cuts.count + glyph.path.count + 1
                        guard budget >= 0 else { throw PDFUnsupported("soft mask text clip budget") }
                        let (outline, bounds) = try glyph.geometry(stroke: stroke)
                        if cuts.contains(where: { $0.intersects(bounds) }) {
                            excluded.addRect(bounds)
                        } else {
                            retained.addPath(outline)
                        }
                    }
                    shape = retained
                } else {
                    shape = try GraphicsCG.path(path)
                }
                try charge(shape)
                try charge(clip)
                clip = clip.intersection(shape.normalized(using: rule == .evenOdd ? .evenOdd : .winding))
            case .path(let elements, let paint):
                let path = try GraphicsCG.path(elements)
                if let fill = paint.fill { try self.paint(path, fill, rule: paint.rule) }
                if let brush = paint.stroke, let pen = paint.style {
                    try self.paint(stroke(path, pen, space), brush, rule: .nonZero)
                }
            case .text(let run, let paint):
                for id in run.glyphs {
                    let (path, outline, bounds) = try glyph(id, run, paint, space)
                    budget -= cuts.count + 1
                    guard budget >= 0 else { throw PDFUnsupported("soft mask text budget") }
                    if cuts.contains(where: { $0.intersects(bounds) }) {
                        // Even an alpha mask can modulate dark paint in an
                        // enclosing luminosity mask. Propagate the whole box.
                        excluded.addRect(bounds)
                        continue
                    }
                    if let fill = paint.fill { try self.paint(path, fill, rule: paint.rule) }
                    if let brush = paint.stroke, let outline { try self.paint(outline, brush, rule: .nonZero) }
                }
            case .image(let id, let transform, let nearest):
                try paintImage(resources.image(id), transform, nearest: nearest)
            case .transformedStroke:
                throw PDFUnsupported("nested soft mask stroke")
            }
        }
        guard stack.isEmpty, layers.isEmpty else { throw PDFUnsupported("soft mask stack") }
        // Merge equal coverage before replay to avoid seams where two
        // adjacent opaque shapes meet and to keep the copy compact.
        var combined = [Double: CGPath]()
        // A transfer can make untouched pixels visible, including outside
        // the Form BBox. Resolve the complement before removing redactions.
        if let transfer = mask.transfer, transfer.evaluate(0) > 0 {
            var remaining = clip
            for region in regions {
                try charge(remaining)
                try charge(region.path)
                remaining = remaining.subtracting(region.path)
            }
            if !remaining.isEmpty { combined[transfer.evaluate(0)] = remaining }
        }
        for region in regions {
            let opacity = mask.transfer?.evaluate(region.coverage) ?? region.coverage
            guard opacity > 0 else { continue }
            if let old = combined[opacity] {
                try charge(old)
                combined[opacity] = old.union(region.path)
            } else {
                combined[opacity] = region.path
            }
        }
        var result = [Region]()
        for opacity in combined.keys.sorted() {
            var path = try require(combined[opacity])
            if (luminosity || mask.transfer != nil) && !excluded.isEmpty {
                try charge(path)
                try charge(excluded)
                path = path.subtracting(excluded)
            }
            // Drop completely redacted mask levels before creating PDF
            // transparency groups, including their numeric opacity values.
            budget -= cuts.count
            guard budget >= 0 else { throw PDFUnsupported("soft mask cut budget") }
            for cut in cuts where path.boundingBoxOfPath.intersects(cut) {
                try charge(path)
                path = path.subtracting(CGPath(rect: cut, transform: nil))
            }
            if !path.isEmpty { result.append(Region(path: path, opacity: opacity)) }
        }
        return (Resolved(regions: result, excluded: excluded), budget)
    }
}
