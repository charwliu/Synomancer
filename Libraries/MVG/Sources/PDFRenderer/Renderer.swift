import CoreGraphics
import Foundation
import Metal
import os
@_spi(Rendering) import GraphicsCore
import GraphicsCoreCG
@_spi(PDFReplay) @_spi(PDFImage) import MVG
@_exported import PDFCore
@_spi(PDFRendering) import PDFCore

public enum PDFDrawingBackend: String, Sendable { case quartz, mvg }

/// One immutable document revision per renderer. Page numbers start at one.
public actor PDFMetalDocument {
    // Device discovery is serialized on a background worker, never under
    // the handoff lock. A failed discovery can be retried by a later open.
    private static let device = OSAllocatedUnfairLock(initialState: nil as (any MTLDevice)?)
    private static let standby = OSAllocatedUnfairLock(initialState: nil as Task<MVGRenderer, Error>?)

    private static func makeDriver() -> Task<MVGRenderer, Error> {
        Task.detached(priority: .userInitiated) {
            let metal = try device.withLock { cached -> any MTLDevice in
                if let cached { return cached }
                #if os(macOS)
                // Avoid default-device policy discovery only when there is
                // exactly one choice. Respect system policy on multi-GPU Macs.
                let devices = MTLCopyAllDevices()
                if devices.count == 1, !devices[0].isHeadless, !devices[0].isRemovable {
                    cached = devices[0]
                    return devices[0]
                }
                #endif
                guard let found = MTLCreateSystemDefaultDevice() else { throw MVGError.deviceMismatch }
                cached = found
                return found
            }
            try Task.checkCancellation()
            let driver = try MVGRenderer(device: metal)
            driver.startPDFQueue()
            return driver
        }
    }

    /// Start at backend selection, before PDFKit opens the file. Only one
    /// unclaimed renderer may be retained. It has no document or page data.
    public static func prewarm() {
        standby.withLock { if $0 == nil { $0 = makeDriver() } }
    }

    package static func waitForPrewarm() async throws {
        prewarm()
        let task = standby.withLock { $0 }
        if let task { try await task.value.waitForPDFPipelines() }
    }

    let document: CGPDFDocument
    private var startup: Task<MVGRenderer, Error>?
    var startedMetal: Bool { startup != nil }

    private var driverTask: Task<MVGRenderer, Error> {
        if let startup { return startup }
        let task = Self.acquireDriver()
        startup = task
        return task
    }
    private let fonts = PageFontCache()
    private struct Key: Equatable {
        let page: Int
        let box: Int32
        let angle: Int32
        let pixels: CGSize
        let annotations: AnnotationMode
        let displayZoom: CGFloat?
    }
    private var last: (Key, CompiledScene)?
    private var prepared: PreparedScene?
    private var generation: UInt64 = 0

    /// Document errors are synchronous. Metal initialization overlaps the first
    /// page recording and reports device or queue errors through render.
    public init(data: Data, password: String? = nil) throws {
        document = try openReadingSource(data, password: password)
        startup = Self.acquireDriver()
    }

    package init(viewerData: Data, password: String?) throws {
        document = try openReadingSource(viewerData, password: password)
    }

    private static func acquireDriver() -> Task<MVGRenderer, Error> {
        standby.withLock { slot in
            defer { slot = nil }
            return slot ?? Self.makeDriver()
        }
    }

    deinit { startup?.cancel() }

    public func usage() async -> MVGUsage {
        guard let startup, let driver = try? await startup.value else { return .unavailable }
        return await driver.usage()
    }

    /// A read-only page image for previews. Width is in physical pixels.
    public func pageImage(page number: Int, width: CGFloat) async throws -> CGImage {
        guard number > 0, number <= document.numberOfPages, let page = document.page(at: number) else {
            throw PDFUnsupported("page index")
        }
        return try await pageImage(page: number, width: width, size: PageGeometry(page).size, annotations: .screen)
    }

    public func render(
        page number: Int, box: CGPDFBox = .cropBox, rotation: Int32? = nil,
        pixels: CGSize, region: CGRect? = nil, includeAnnotations: Bool = true
    ) async throws -> RenderedTile {
        try await render(page: number, box: box, rotation: rotation, pixels: pixels, region: region,
                         annotations: includeAnnotations ? .screen : .omitted)
    }

    func render(page number: Int, box: CGPDFBox = .cropBox, rotation: Int32? = nil,
                pixels: CGSize, region: CGRect? = nil, annotations: AnnotationMode,
                displayZoom: CGFloat? = nil) async throws -> RenderedTile {
        try Task.checkCancellation()
        guard annotations != .print || document.allowsPrinting else { throw PDFUnsupported("printing denied") }
        guard number > 0, number <= document.numberOfPages, let page = document.page(at: number) else {
            throw PDFUnsupported("page index")
        }
        let geometry = try PageGeometry(page, box: box, rotation: rotation)
        // Identical output pixels can represent different viewport scales.
        // A fixed-size appearance changes even when the page grid is unchanged.
        let zoom = annotations == .screen ? displayZoom : nil
        let key = Key(page: number, box: box.rawValue, angle: rotation ?? page.rotationAngle,
                      pixels: pixels, annotations: annotations, displayZoom: zoom)
        let bounds = CGRect(origin: .zero, size: pixels)
        let rect = region ?? bounds
        guard pixels.width > 0, pixels.height > 0, max(pixels.width, pixels.height) < 1e7,
            bounds.contains(rect), rect == rect.integral, rect.width * rect.height <= 16_000_000
        else { throw PDFUnsupported("pixel region") }
        let request = try RenderRequest.pdfPage(
            pageToPixels: GraphicsCG.transform(
                CGAffineTransform(scaleX: pixels.width / geometry.size.width, y: pixels.height / geometry.size.height)),
            region: PixelRegion(x: Int(rect.minX), y: Int(rect.minY), width: Int(rect.width), height: Int(rect.height)))
        generation &+= 1
        let current = generation
        if last?.0 == key, let prepared, prepared.request.region == request.region {
            return try await submit(prepared)
        }
        prepared = nil
        let scene: CompiledScene
        if let last, last.0 == key {
            scene = last.1
        } else {
            last = nil
            if current != 1 { try await driverTask.value.releasePageResources() }
            try Task.checkCancellation()
            let list = try autoreleasepool {
                try record(PageProgram(page: page, geometry: geometry, cache: fonts, pixels: pixels,
                                       annotations: annotations, displayZoom: zoom), pixels: pixels)
            }
            try Task.checkCancellation()
            scene = try await driverTask.value.compilePDF(list)
            try Task.checkCancellation()
        }
        let work = try await driverTask.value.prepare(scene, request: request)
        try Task.checkCancellation()
        if generation == current {
            last = (key, scene)
            prepared = work
        }
        return try await submit(work)
    }

    private func submit(_ work: PreparedScene) async throws -> PDFReplayTile {
        // Reuse the encoded work, never the previous caller's rendered texture.
        let ticket = try await driverTask.value.submit(work)
        let output = try await withTaskCancellationHandler {
            try await ticket.result()
        } onCancel: {
            ticket.cancel()
        }
        try Task.checkCancellation()
        return output
    }

    // Adjacent antialiased image edges leave a line of paper visible. Only snap
    // complete image mosaics, preserving fractional placement in mixed artwork.
    private func mosaicGrid(_ program: PageProgram, pixels: CGSize) throws -> CGSize? {
        let size = program.geometry.size
        let scale = CGSize(width: pixels.width / size.width, height: pixels.height / size.height)
        var tiles = [CGRect]()
        for command in program.commands {
            switch command {
            case .save, .restore: continue
            case .image(_, let transform, _):
                let t = try GraphicsCG.transform(transform)
                guard t.b == 0, t.c == 0, t.a > 0, t.d > 0,
                      t.a * scale.width >= 1, t.d * scale.height >= 1 else { return nil }
                tiles.append(CGRect(x: t.tx, y: t.ty, width: t.a, height: t.d))
            default: return nil
            }
        }
        guard tiles.count > 1 else { return nil }
        tiles.sort { $0.minY == $1.minY ? $0.minX < $1.minX : $0.minY < $1.minY }
        // Allow only rounding in the PDF writer's decimal coordinates.
        let epsilon: CGFloat = 0.001
        var left: CGFloat = 0, top: CGFloat = 0, bottom: CGFloat = 0
        for tile in tiles {
            if left == 0 { bottom = tile.maxY }
            guard abs(tile.minX - left) < epsilon, abs(tile.minY - top) < epsilon,
                  abs(tile.maxY - bottom) < epsilon else { return nil }
            left = tile.maxX
            if abs(left - size.width) < epsilon {
                left = 0
                top = bottom
            }
        }
        return left == 0 && abs(top - size.height) < epsilon ? scale : nil
    }

    // An MVG clip has its own transparent intermediate surface. Keep the
    // backdrop outside that surface when a PDF blend needs to see it.
    private func orderedClips(_ input: [PageCommand]) throws -> [PageCommand] {
        guard input.contains(where: {
            if case .beginTransparency(_, let mode) = $0 { return mode != .normal }
            return false
        }) else { return input }
        var result = [PageCommand]()
        var clips = [PageCommand]()
        var stack = [Int]()
        var applied = false
        var budget = 1_500_000
        func closeClips() {
            if applied { result.append(.restore); applied = false }
        }
        for item in input {
            switch item {
            case .save: stack.append(clips.count)
            case .beginTransparency, .beginSoftMask:
                closeClips()
                stack.append(clips.count)
                result.append(item)
            case .restore, .endTransparency, .endSoftMask:
                guard let count = stack.popLast(), count <= clips.count else { throw PDFUnsupported("clip stack") }
                if count != clips.count {
                    closeClips()
                    clips.removeSubrange(count...)
                }
                if case .restore = item { continue }
                closeClips()
                result.append(item)
            case .clip:
                closeClips()
                clips.append(item)
            case .path, .text, .image, .transformedStroke:
                if !applied, !clips.isEmpty {
                    result.append(.save)
                    for clip in clips {
                        if case .clip(let path, _) = clip { budget -= 1 + path.count }
                        guard budget >= 0 else { throw PDFUnsupported("blend clip budget") }
                        result.append(clip)
                    }
                    applied = true
                }
                result.append(item)
            }
        }
        closeClips()
        guard stack.isEmpty else { throw PDFUnsupported("unbalanced blend clips") }
        return result
    }

    private func record(_ program: PageProgram, pixels: CGSize) throws -> DisplayList {
        let rect = CGRect(origin: .zero, size: program.geometry.size)
        let recorder = try MVGRecorder(bounds: GraphicsCG.rect(rect), resources: program.resources)
        let paper = try GraphicsCG.path(CGPath(rect: rect, transform: nil))
        try recorder.clip(paper, rule: .nonZero)
        try recorder.draw(path: paper, paint: Paint(fill: .solid(SRGBA(1, 1, 1))))
        // A single mask list can be invoked repeatedly by another mask.
        // Bound the expanded work before allocating any effect surfaces.
        var costs = [Int]()
        func cost(_ commands: [PageCommand]) throws -> Int {
            var total = commands.count
            for case .beginSoftMask(let id) in commands {
                guard costs.indices.contains(id) else { throw PDFUnsupported("soft mask reference") }
                total += costs[id]
                guard total <= 1_500_000 else { throw PDFUnsupported("soft mask replay budget") }
            }
            return total
        }
        for mask in program.masks { costs.append(try cost(mask.commands)) }
        if !costs.isEmpty { _ = try cost(program.commands) }
        var masks = [DisplayList]()
        for mask in program.masks {
            let child = try MVGRecorder(bounds: GraphicsCG.rect(rect), resources: program.resources)
            let raw = try replay(mask.commands, program, pixels, child, masks, grid: nil)
            guard let transfer = mask.transfer else {
                masks.append(raw)
                continue
            }
            // Extract coverage first. TR acts on the final scalar mask, not
            // on unpremultiplied RGB or on each individual object.
            let white = try MVGRecorder(bounds: GraphicsCG.rect(rect), resources: program.resources)
            try white.draw(path: paper, paint: Paint(fill: .solid(SRGBA(1, 1, 1))))
            let coverage = try MVGRecorder(bounds: GraphicsCG.rect(rect), resources: program.resources)
            try coverage.composite(white.finish(), filters: [], clip: nil, mask: raw,
                                   mode: mask.luminosity ? .pdfLuminosity : .alpha, opacity: 1)
            // The PDF sRGB coverage surface is UNorm8. Evaluate every
            // representable input, without interpolating across stitch jumps.
            let function = LayerChannelFunction.table(transfer.coverageTable, discrete: true)
            let mapped = try MVGRecorder(bounds: GraphicsCG.rect(rect), resources: program.resources)
            let filter = LayerFilter.componentTransfer([.identity, .identity, .identity, function], linear: false)
            try mapped.composite(coverage.finish(), filters: [filter], clip: nil, mask: nil, mode: .alpha, opacity: 1)
            masks.append(try mapped.finish())
        }
        return try replay(program.commands, program, pixels, recorder, masks,
                          grid: mosaicGrid(program, pixels: pixels))
    }

    // Align parallel stroke edges to the absolute page grid. Each vertex
    // can receive its x and y from different segments, including the closing
    // edge of a rectangle. Leave curved subpaths continuous.
    private func alignedLines(_ path: [PathElement2D], scale: CGSize, width: CGSize) -> [PathElement2D] {
        var result = path
        func snap(_ value: Double, _ factor: Double, _ width: Double) -> Double {
            let phase = width.truncatingRemainder(dividingBy: 2) * 0.5
            return (floor(value * factor - phase + 0.5 + 1e-9) + phase) / factor
        }
        func vertex(_ item: PathElement2D) -> Point2D? {
            switch item {
            case .move(let p), .line(let p): return p
            default: return nil
            }
        }
        func align(_ i: Int, _ j: Int) {
            guard let a = vertex(path[i]), let b = vertex(path[j]), a != b else { return }
            let vertical = abs(a.x - b.x) < 1e-9
            guard vertical || abs(a.y - b.y) < 1e-9 else { return }
            let x = snap(a.x, scale.width, width.width)
            let y = snap(a.y, scale.height, width.height)
            func update(_ index: Int) {
                guard let old = vertex(result[index]) else { return }
                let point = vertical ? Point2D(x: x, y: old.y) : Point2D(x: old.x, y: y)
                if case .move = result[index] { result[index] = .move(point) }
                else { result[index] = .line(point) }
            }
            update(i)
            update(j)
        }
        var start = 0
        while start < path.count {
            var end = start + 1
            var straight = true
            while end < path.count {
                if case .move = path[end] { break }
                switch path[end] {
                case .quad, .cubic: straight = false
                default: break
                }
                end += 1
            }
            if straight {
                for i in (start + 1)..<end {
                    if case .close = path[i] {
                        if i > start + 2, vertex(path[i - 1]) == vertex(path[start]) {
                            align(i - 2, start)
                            align(i - 1, start + 1)
                        } else { align(i - 1, start) }
                    } else { align(i - 1, i) }
                }
            }
            start = end
        }
        return result
    }

    private func replay(_ commands: [PageCommand], _ program: PageProgram, _ pixels: CGSize,
                        _ root: MVGRecorder, _ masks: [DisplayList], grid: CGSize?) throws -> DisplayList {
        let rect = CGRect(origin: .zero, size: program.geometry.size)
        var recorder = root
        var stack = [(MVGRecorder, Int)]()
        func draw(_ path: [PathElement2D], _ paint: GraphicsCore.Paint, _ space: PDFStrokeSpace?) throws {
            guard let space else { return try recorder.draw(path: path, paint: paint) }
            let toUser = try space.userToPage.inverted()
            guard space.hairline || space.adjust else {
                return try recorder.draw(path: path, paint: paint, userToPen: toUser)
            }
            guard let style = paint.style else { throw PDFUnsupported("missing stroke style") }
            let scale = CGSize(width: pixels.width / rect.width, height: pixels.height / rect.height)
            let device = Affine2D(scaleX: scale.width, y: scale.height)
            if !space.adjust && style.dash.isEmpty {
                return try recorder.draw(path: path, paint: paint, userToPen: device)
            }
            // Fill and dash spacing belong to the original geometry.
            if let fill = paint.fill {
                try recorder.draw(path: path, paint: Paint(fill: fill, rule: paint.rule))
            }
            let t = space.userToPage
            var center = path
            if !style.dash.isEmpty {
                center = try style.dashedPath(path.transformed(by: toUser)).transformed(by: t)
            }
            guard !center.isEmpty else { return }
            var pen = device
            if space.adjust {
                // Project the user-space pen onto both page axes, retaining
                // its shear while rounding each projected diameter separately.
                let x = style.width * hypot(t.a, t.c) * scale.width
                let y = style.width * hypot(t.b, t.d) * scale.height
                let w = space.hairline ? 1 : max(1, x.rounded())
                let h = space.hairline ? 1 : max(1, y.rounded())
                if !space.hairline {
                    let fx = w / x, fy = h / y
                    pen = try Affine2D(a: t.a * fx, b: t.b * fy, c: t.c * fx, d: t.d * fy, tx: 0, ty: 0).inverted()
                }
                center = alignedLines(center, scale: scale, width: CGSize(width: w, height: h))
            }
            let solid = try GraphicsCore.StrokeStyle(width: style.width, join: style.join, startCap: style.startCap,
                                        endCap: style.endCap, miterLimit: style.miterLimit)
            try recorder.draw(path: center, paint: Paint(fill: nil, stroke: paint.stroke, style: solid), userToPen: pen)
        }
        for item in try orderedClips(commands) {
            let (command, space) = item.drawing
            switch command {
            case .transformedStroke: throw PDFUnsupported("nested stroke space")
            case .beginSoftMask(let id):
                guard masks.indices.contains(id) else { throw PDFUnsupported("soft mask reference") }
                stack.append((recorder, id))
                recorder = try MVGRecorder(bounds: GraphicsCG.rect(rect), resources: program.resources)
            case .endSoftMask:
                guard let (parent, id) = stack.popLast() else { throw PDFUnsupported("soft mask stack") }
                try parent.composite(recorder.finish(), filters: [], clip: nil, mask: masks[id],
                                     mode: program.masks[id].luminosity && program.masks[id].transfer == nil ? .pdfLuminosity : .alpha, opacity: 1)
                recorder = parent
            case .beginTransparency(let opacity, let blend):
                let mode: MVG.Blend = switch blend {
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
                // Match the 8-bit alpha used by MVG for solid PDF paints.
                let alpha = (opacity * 255).rounded() / 255
                try recorder.beginLayer(MVGLayer(bounds: GraphicsCG.rect(rect), opacity: alpha), blend: mode)
            case .endTransparency: try recorder.endLayer()
            case .save: try recorder.save()
            case .restore: try recorder.restore()
            case .clip(let path, let rule): try recorder.clip(path, rule: rule)
            case .path(let path, let paint): try draw(path, paint, space)
            case .text(let run, let paint):
                guard let fonts = program.resources.fonts else { throw PDFUnsupported("page fonts") }
                // A magnified glyph may exceed the 1024-pixel atlas slot.
                // Retain vector replay for extreme zoom and oversized artwork.
                let sx = pixels.width / program.geometry.size.width
                let sy = pixels.height / program.geometry.size.height
                // Stroke widths are in transformed page space, independent of
                // the font size and horizontal text scale.
                if paint.stroke != nil || run.glyphs.contains(where: { g in
                    guard let t = g.transform else { return false }
                    return max((abs(t.a) + abs(t.c)) * sx, (abs(t.b) + abs(t.d)) * sy) > 256
                }) {
                    var path = CGMutablePath()
                    func flush() throws {
                        guard !path.isEmpty else { return }
                        try draw(GraphicsCG.path(path), paint, space)
                        path = CGMutablePath()
                    }
                    for glyph in run.glyphs {
                        guard let t = glyph.transform else { throw PDFUnsupported("glyph transform") }
                        guard let outline = try fonts.outline(glyph.id, in: run.font) else {
                            // Color strikes have no path. Keep their order between oversized vector glyphs.
                            try flush()
                            let strike = try GlyphRun(font: run.font, fontSize: run.fontSize, glyphs: [glyph],
                                                      orientation: run.orientation, runToUser: run.runToUser)
                            try recorder.draw(text: TextBlob(drawingOnly: [strike], fonts: fonts), paint: paint)
                            continue
                        }
                        let matrix = CGAffineTransform(
                            a: t.a, b: t.b, c: t.c, d: t.d, tx: glyph.position.x, ty: glyph.position.y)
                        path.addPath(try GraphicsCG.path(outline), transform: matrix)
                    }
                    try flush()
                } else {
                    try recorder.draw(text: TextBlob(drawingOnly: [run], fonts: fonts), paint: paint)
                }
            case .image(let id, let t, let nearest):
                try recorder.save()
                if let grid {
                    let m = try GraphicsCG.transform(t)
                    let x = (m.tx * grid.width).rounded(), y = (m.ty * grid.height).rounded()
                    let w = ((m.tx + m.a) * grid.width).rounded() - x
                    let h = ((m.ty + m.d) * grid.height).rounded() - y
                    try recorder.concat(GraphicsCG.transform(CGAffineTransform(
                        a: w / grid.width, b: 0, c: 0, d: h / grid.height, tx: x / grid.width, ty: y / grid.height)))
                } else {
                    try recorder.concat(t)
                }
                try recorder.draw(
                    image: id, in: GraphicsCG.rect(CGRect(x: 0, y: 0, width: 1, height: 1)), interpolate: !nearest)
                try recorder.restore()
            }
        }
        guard stack.isEmpty else { throw PDFUnsupported("unbalanced soft mask") }
        return try recorder.finish()
    }
}

public typealias PDFReplayTile = RenderedTile

extension PDFMetalDocument {
    package func pageImage(page number: Int, width: CGFloat, size: CGSize, annotations: AnnotationMode,
                           quartzSource: Data? = nil, displayScale: CGFloat? = nil) async throws -> CGImage {
        try Task.checkCancellation()
        guard width.isFinite, width > 0 else { throw PDFUnsupported("image width") }
        let scale = min(
            width / size.width, sqrt(12_000_000 / (size.width * size.height)), 8192 / max(size.width, size.height))
        let rounding: FloatingPointRoundingRule = annotations == .print ? .down : .up
        let w = max(1, Int((size.width * scale).rounded(rounding)))
        let h = max(1, Int((size.height * scale).rounded(rounding)))
        let pixels = CGSize(width: w, height: h)
        return try await pageRegion(page: number, size: size, pixels: pixels,
            region: CGRect(origin: .zero, size: pixels), annotations: annotations, quartzSource: quartzSource,
            displayZoom: displayScale.map { width / size.width / $0 })
    }

    package func pageRegion(page number: Int, size: CGSize, pixels full: CGSize, region: CGRect,
                            annotations: AnnotationMode, quartzSource: Data? = nil, displayZoom: CGFloat? = nil) async throws -> CGImage {
        try Task.checkCancellation()
        guard full.width > 0, full.height > 0, max(full.width, full.height) < 1e7,
              size.width > 0, size.height > 0, !region.isEmpty, region == region.integral,
              CGRect(origin: .zero, size: full).contains(region), region.width * region.height <= 16_000_000,
              region.width <= 8192, region.height <= 8192 else { throw PDFUnsupported("preview pixel region") }
        let w = Int(region.width), h = Int(region.height)
        if let quartzSource {
            guard let page = document.page(at: number), let rgb = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: rgb, bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                                              CGImageAlphaInfo.premultipliedFirst.rawValue) else {
                throw PDFUnsupported("Quartz bitmap")
            }
            context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: w, height: h))
            context.translateBy(x: 0, y: CGFloat(h))
            context.scaleBy(x: 1, y: -1)
            context.translateBy(x: -region.minX, y: -region.minY)
            context.scaleBy(x: full.width / size.width, y: full.height / size.height)
            context.concatenate(try PageGeometry(page).userToPage)
            try drawQuartzPage(number, bytes: quartzSource, document: document, in: context, annotations: annotations,
                               displayZoom: displayZoom)
            try Task.checkCancellation()
            guard let image = context.makeImage() else { throw PDFUnsupported("Quartz pixels") }
            return image
        }
        let tile = try await render(page: number, pixels: full, region: region, annotations: annotations,
                                    displayZoom: displayZoom)
        try Task.checkCancellation()
        var pixels = Data(count: w * h * 4)
        pixels.withUnsafeMutableBytes { raw in
            tile.texture.getBytes(
                raw.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: pixels as CFData), let rgb = CGColorSpace(name: CGColorSpace.sRGB),
            let image = CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                space: rgb,
                bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)],
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else {
            throw PDFUnsupported("display pixels")
        }
        return image
    }
}
