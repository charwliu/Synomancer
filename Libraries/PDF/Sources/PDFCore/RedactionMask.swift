import CoreGraphics
import GraphicsCore
import GraphicsCoreCG

/// A vector soft mask resolved into disjoint regions of constant coverage.
/// No mask stream, source font or unpainted mask outline goes into the copy.
struct RedactionMask {
    struct Region {
        let path: CGPath
        let opacity: Double
    }

    private var regions = [Region]()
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
        let intensity = luminosity ? 0.30 * v.x + 0.59 * v.y + 0.11 * v.z : 1
        try charge(path)
        try charge(clip)
        let ink = path.normalized(using: rule == .evenOdd ? .evenOdd : .winding).intersection(clip)
        guard !ink.isEmpty else { return }
        // Against a black backdrop, premultiplied luminance and alpha
        // both obey the same source-over recurrence. Black can erase
        // earlier luminance even though its own contribution is zero.
        var next = [Region]()
        var fresh = ink
        let value = intensity * v.w
        func add(_ shape: CGPath, _ opacity: Double) throws {
            guard opacity > 0, !shape.isEmpty else { return }
            try charge(shape)
            guard next.count < 256 else { throw PDFUnsupported("soft mask regions") }
            next.append(Region(path: shape, opacity: min(1, opacity)))
        }
        for region in regions {
            guard region.path.boundingBox.intersects(ink.boundingBox) else {
                next.append(region)
                continue
            }
            try charge(ink)
            try charge(region.path)
            try add(region.path.subtracting(ink), region.opacity)
            if v.w < 1 {
                try charge(fresh)
                try add(region.path.intersection(ink), value + (1 - v.w) * region.opacity)
                fresh = fresh.subtracting(region.path)
            }
        }
        try add(fresh, value)
        regions = next
    }

    mutating func resolve(_ mask: PDFSoftMask, cuts: [CGRect],
                          stroke: (CGPath, StrokeStyle, PDFStrokeSpace?) throws -> CGPath,
                          glyph: (PositionedGlyph, GlyphRun, Paint, PDFStrokeSpace?) throws -> (CGPath, CGPath?, CGRect))
        throws -> (regions: [Region], remaining: Int) {
        guard !mask.hasCompositeGlyphs else { throw PDFUnsupported("composite mask glyphs") }
        var stack = [CGPath]()
        let excluded = CGMutablePath()
        for item in mask.commands {
            try Task.checkCancellation()
            budget -= 1
            guard budget >= 0 else { throw PDFUnsupported("soft mask replay budget") }
            let (command, space) = item.drawing
            guard space?.hairline != true else { throw PDFUnsupported("soft mask hairline") }
            switch command {
            case .save: stack.append(clip)
            case .restore, .endTransparency: clip = try require(stack.popLast())
            case .beginTransparency(let opacity, let blend):
                guard opacity == 1, blend == .normal else { throw PDFUnsupported("soft mask blend") }
                stack.append(clip)
            case .clip(let path, let rule):
                let shape = try GraphicsCG.path(path)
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
                        // Removing a dark glyph from a luminosity mask could
                        // reveal artwork underneath it. Exclude the whole box.
                        if luminosity { excluded.addRect(bounds) }
                        continue
                    }
                    if let fill = paint.fill { try self.paint(path, fill, rule: paint.rule) }
                    if let brush = paint.stroke, let outline { try self.paint(outline, brush, rule: .nonZero) }
                }
            case .beginSoftMask, .endSoftMask, .image, .transformedStroke:
                throw PDFUnsupported("nested or image soft mask")
            }
        }
        guard stack.isEmpty else { throw PDFUnsupported("soft mask stack") }
        // Merge equal coverage before replay to avoid seams where two
        // adjacent opaque shapes meet and to keep the copy compact.
        var combined = [Double: CGPath]()
        for region in regions {
            if let old = combined[region.opacity] {
                try charge(old)
                combined[region.opacity] = old.union(region.path)
            } else {
                combined[region.opacity] = region.path
            }
        }
        var result = [Region]()
        for opacity in combined.keys.sorted() {
            var path = try require(combined[opacity])
            if !excluded.isEmpty {
                try charge(path)
                try charge(excluded)
                path = path.subtracting(excluded)
            }
            if !path.isEmpty { result.append(Region(path: path, opacity: opacity)) }
        }
        return (result, budget)
    }
}
