import CoreGraphics
import GraphicsCore
import GraphicsCoreCG
import SVG

public enum SVGSystemRenderer {
    /// The host supplies a top-left, y-down context. Resolve all fallible work before touching it.
    public static func draw(_ scene: SVGScene, in context: CGContext) throws {
        let bounds = try GraphicsCG.rect(scene.bounds)
        let plan = try Planner(scene).prepare(scene.commands, device: context.ctm)
        try Task.checkCancellation()
        let savedPath = context.path
        context.saveGState()
        defer {
            context.restoreGState()
            context.beginPath()
            if let savedPath { context.addPath(savedPath) }
        }
        context.beginPath()
        context.clip(to: bounds)
        plan(context)
    }
}

typealias Drawing = (CGContext) -> Void

final class Planner {
    let scene: SVGScene
    var remaining: Int
    var remainingStops = 500_000
    private var images: [ImageID: CGImage] = [:]

    init(_ scene: SVGScene) {
        self.scene = scene
        remaining = scene.surfaceLimit
    }

    func definition(_ id: SVGInstance, device: CGAffineTransform, viewport: CGAffineTransform, depth: Int) throws -> Drawing {
        guard let commands = scene.definitions[id] else { throw SVGError.invalidDocument }
        return try prepare(commands, device: device, viewport: viewport, depth: depth + 1)
    }

    func prepare(_ commands: [SVGCommand], device: CGAffineTransform,
                 viewport: CGAffineTransform = .identity, depth: Int = 0) throws -> Drawing {
        var index = 0
        return try stream(commands, index: &index, device: device, viewport: viewport, depth: depth, grouped: false)
    }

    private func stream(_ commands: [SVGCommand], index: inout Int, device: CGAffineTransform,
                        viewport: CGAffineTransform, depth: Int, grouped: Bool) throws -> Drawing {
        guard depth <= 128 else { throw SVGError.limitExceeded }
        var transform = CGAffineTransform.identity
        var stack: [CGAffineTransform] = []
        var operations: [Drawing] = []
        var ended = false
        loop: while index < commands.count {
            try Task.checkCancellation()
            let command = commands[index]
            index += 1
            let local = transform
            let scale = local.concatenating(device)
            let world = local.concatenating(viewport)
            let draw: Drawing
            switch command {
            case .push(_, let t):
                stack.append(local)
                transform = try GraphicsCG.transform(t).concatenating(local)
                continue
            case .pop:
                guard let parent = stack.popLast() else { throw SVGError.invalidDocument }
                transform = parent
                continue
            case .beginGroup(let group):
                let children = try stream(commands, index: &index, device: scale, viewport: world, depth: depth + 1, grouped: true)
                draw = try composite(group, children, device: scale, viewport: world, depth: depth)
            case .endGroup:
                guard grouped else { throw SVGError.invalidDocument }
                ended = true
                break loop
            case .image(let id, let frame):
                if images[id] == nil {
                    let item = try scene.resources.image(id)
                    images[id] = try raster(item.bytes, item.width, item.height, item.rowBytes)
                }
                guard let image = images[id] else { throw SVGError.invalidDocument }
                let rect = try GraphicsCG.rect(frame)
                draw = { blit(image, in: rect, to: $0) }
            case .path(let path, let paint, let fixed):
                draw = try painted(GraphicsCG.path(path), paint, device: scale, fixed: fixed ? world : nil)
            case .glyphs(let layout, let paint):
                draw = try glyphs(layout.text, paint, device: scale)
            case .pattern(let elements, let rule, let id, let tile, let placement):
                let path = try GraphicsCG.path(elements)
                let mapping = try GraphicsCG.transform(placement)
                let tileDevice = mapping.concatenating(scale)
                let content = try definition(id, device: tileDevice, viewport: mapping.concatenating(world), depth: depth)
                let rect = try GraphicsCG.rect(tile)
                let surface = try surface(rect, tileDevice)
                content(surface)
                guard let image = surface.makeImage() else { throw SVGError.limitExceeded }
                draw = { ctx in
                    ctx.addPath(path)
                    ctx.clip(using: rule == .evenOdd ? .evenOdd : .winding)
                    ctx.concatenate(mapping)
                    blit(image, in: rect, to: ctx, tiled: true)
                }
            }
            operations.append { ctx in
                ctx.saveGState()
                ctx.concatenate(local)
                draw(ctx)
                ctx.restoreGState()
            }
        }
        guard stack.isEmpty, ended == grouped else { throw SVGError.invalidDocument }
        return { ctx in for op in operations { op(ctx) } }
    }

    private func glyphs(_ text: TextSnapshot, _ paint: Paint, device: CGAffineTransform) throws -> Drawing {
        var ops: [Drawing] = []
        var path = CGMutablePath()
        func flush() throws {
            guard !path.isEmpty else { return }
            ops.append(try painted(path, paint, device: device))
            path = CGMutablePath()
        }
        for run in text.runs {
            for glyph in run.glyphs {
                try Task.checkCancellation()
                let t = try CGAffineTransform(scaleX: run.fontSize, y: run.fontSize)
                    .concatenating(glyph.transform.map(GraphicsCG.transform) ?? CGAffineTransform.identity)
                    .concatenating(CGAffineTransform(translationX: glyph.position.x, y: glyph.position.y))
                    .concatenating(GraphicsCG.transform(run.runToUser))
                if let outline = try text.fonts.outline(glyph.id, in: run.font) {
                    path.addPath(try GraphicsCG.path(outline), transform: t)
                } else {
                    try flush()
                    let pixels = try text.fonts.bitmap(glyph.id, in: run.font, pixelsPerEm: min(128, run.fontSize))
                    guard pixels.format == .premultipliedSRGBA8 else { throw SVGError.unsupported("alpha glyph") }
                    let image = try raster(pixels.bytes, pixels.width, pixels.height, pixels.width * 4)
                    let frame = try GraphicsCG.rect(pixels.emBounds)
                    ops.append { ctx in
                        ctx.saveGState()
                        ctx.concatenate(t)
                        blit(image, in: frame, to: ctx)
                        ctx.restoreGState()
                    }
                }
            }
        }
        try flush()
        return { ctx in for op in ops { op(ctx) } }
    }
}
