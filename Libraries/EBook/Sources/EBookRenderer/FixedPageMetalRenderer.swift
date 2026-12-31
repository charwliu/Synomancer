import Foundation
import GraphicsCore
import Metal
@_spi(Reader) import MVGPresentation
import os
@_spi(EBook) import MVG
import SVGRenderer
@_spi(Reader) import EBookRendering
@_spi(Reader) import EBookLayout
@_spi(Reader) import EBook

/// Retains immutable MVG output. A complete page can be sampled directly
/// by a Metal consumer. Incremental scrolling may span multiple tiles.
@_spi(Reader) public final class EBookMetalFrame: EBookRasterFrame {
    public let width: Int
    public let height: Int
    public let posterInset: Int
    public var bytesPerRow: Int { width * 4 }
    public var texture: (any MTLTexture)? { tile?.texture }
    public let presentationID = UUID()
    public var presentationTile: RenderedTile? { tile }
    public let leaves: [EBookMetalFrame]
    public var hasTiles: Bool { tile != nil || !leaves.isEmpty }
    fileprivate let tile: RenderedTile?
    private let pixels: Data?
    private let cached = OSAllocatedUnfairLock<Data?>(initialState: nil)
    private let readback: @Sendable (Double) -> Void

    fileprivate init(width: Int, height: Int, tile: RenderedTile? = nil,
                     pixels: Data? = nil, posterInset: Int = 0, readback: @escaping @Sendable (Double) -> Void = { _ in }) {
        self.leaves = []
        self.width = width
        self.height = height
        self.posterInset = posterInset
        self.tile = tile
        self.pixels = pixels
        self.readback = readback
    }

    // Retain the two page textures, never a third full-width texture.
    fileprivate init(left: EBookMetalFrame, right: EBookMetalFrame) {
        leaves = [left, right]
        width = left.width + right.width
        height = left.height
        posterInset = 0
        tile = nil
        pixels = nil
        readback = { _ in }
    }

    fileprivate static func shared(_ texture: any MTLTexture) -> Bool {
        guard let buffer = texture.buffer else { return false }
        return buffer.storageMode == .shared && texture.pixelFormat == .bgra8Unorm
            && texture.bufferOffset == 0 && texture.bufferBytesPerRow >= texture.width * 4
            && buffer.length == texture.bufferBytesPerRow * texture.height
    }

    public var isShared: Bool { texture.map(Self.shared) ?? false }

    public func presentationBytes() throws -> (data: NSData, stride: Int) {
        if let tile, let texture, Self.shared(texture), let buffer = texture.buffer {
            let data = NSData(bytesNoCopy: buffer.contents(), length: buffer.length) { _, _ in
                withExtendedLifetime(tile) {}
            }
            return (data, texture.bufferBytesPerRow)
        }
        return (try bgraBytes(), bytesPerRow)
    }

    public func bgraBytes() throws -> NSData {
        if let pixels { return pixels as NSData }
        if !leaves.isEmpty {
            // Export and compatibility readback only. Screen presentation uses placements.
            var data = Data(count: bytesPerRow * height)
            try data.withUnsafeMutableBytes { (dest: UnsafeMutableRawBufferPointer) in
                var x = 0
                for leaf in leaves {
                    let source = try leaf.presentationBytes()
                    for y in 0..<height {
                        memcpy(dest.baseAddress! + y * bytesPerRow + x,
                               source.data.bytes + y * source.stride, leaf.bytesPerRow)
                    }
                    x += leaf.bytesPerRow
                }
            }
            return data as NSData
        }
        guard let texture, texture.width == width, texture.height == height,
              texture.pixelFormat == .bgra8Unorm else { throw EBookFallbackReason.gpu }
        if Self.shared(texture), texture.bufferBytesPerRow == bytesPerRow {
            return try presentationBytes().data
        }
        return try cached.withLockUnchecked { stored in
            if let stored { return stored as NSData }
            try Task.checkCancellation()
            let start = CFAbsoluteTimeGetCurrent()
            var bytes = Data(count: bytesPerRow * height)
            bytes.withUnsafeMutableBytes { raw in
                texture.getBytes(raw.baseAddress!, bytesPerRow: bytesPerRow,
                                 from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
            readback(CFAbsoluteTimeGetCurrent() - start)
            try Task.checkCancellation()
            stored = bytes
            return bytes as NSData
        }
    }
}

@_spi(Reader) public struct EBookMetalPageRenderer: EBookPageFrames {
    fileprivate let renderer: MVGRenderer
    private let quantizeHB: Bool
    fileprivate var animatedBounds: Rect2D?
    fileprivate var patch: (rect: Rect2D, pixels: [EBookDecodedImages.Request: RasterPixels],
                            scene: OSAllocatedUnfairLock<CompiledScene?>)?

    private let cache: BodyCache
    public var statistics: Statistics { cache.state.withLock { $0.stats } }

    public struct Statistics: Sendable {
        public fileprivate(set) var hits = 0, misses = 0, bytes = 0, peakBytes = 0
        public fileprivate(set) var sharedImages = 0
        public fileprivate(set) var readbacks = 0
        public fileprivate(set) var readbackSeconds = 0.0
    }

    private struct BodyCache: Sendable {
        struct Key: Hashable {
            let scope: SIMD2<UInt64>
            let leaf: Int?
            let baselines: [Double]
            let atlas: Bool
            let page: Int
            let tableOnly: Bool
            let offset: Double?
            let column: Int?
        }
        struct State {
            var entries: [(key: Key, list: DisplayList, bytes: Int)] = []
            var stats = Statistics()
            var generation: UInt64 = 0
        }
        let state = OSAllocatedUnfairLock(initialState: State())
        let limit: Int

        func resolve(_ key: Key, cost: () -> Int, build: () throws -> DisplayList) throws -> DisplayList {
            let (hit, generation) = state.withLock { state -> (DisplayList?, UInt64) in
                if let i = state.entries.firstIndex(where: { $0.key == key }) {
                    let entry = state.entries.remove(at: i)
                    state.entries.append(entry)
                    state.stats.hits += 1
                    return (entry.list, state.generation)
                }
                state.stats.misses += 1
                return (nil, state.generation)
            }
            if let hit { return hit }
            let bytes = cost()
            let list = try build()
            try Task.checkCancellation()
            if bytes <= limit {
                state.withLock { state in
                    guard generation == state.generation, !state.entries.contains(where: { $0.key == key }) else { return }
                    while state.stats.bytes > limit - bytes || state.entries.count >= 24 {
                        state.stats.bytes -= state.entries.removeFirst().bytes
                    }
                    state.entries.append((key, list, bytes))
                    state.stats.bytes += bytes
                    state.stats.peakBytes = max(state.stats.peakBytes, state.stats.bytes)
                }
            }
            return list
        }
    }

    public func usage() async -> MVGUsage { await renderer.usage() }

    public func trim() async {
        cache.state.withLock {
            $0.entries.removeAll()
            $0.stats.bytes = 0
            $0.generation &+= 1
        }
        await renderer.trim()
    }

    public static func preparedForOpening() throws -> Self {
        let engine = try makeDefault()
        try engine.renderer.prepareOutlineQueue()
        return engine
    }

    public static func makeDefault() throws -> Self {
        try makeDefault(quantizeHB: true)
    }

    public static func makeDefault(quantizeHB: Bool) throws -> Self {
        guard let device = MTLCreateSystemDefaultDevice() else { throw EBookFallbackReason.gpu }
        return try Self(renderer: MVGRenderer(device: device), quantizeHB: quantizeHB)
    }

    public init(renderer: MVGRenderer, listBudget: Int = 8 << 20, quantizeHB: Bool = true) {
        self.quantizeHB = quantizeHB
        cache = BodyCache(limit: max(0, listBudget))
        self.renderer = renderer
    }

    private enum GlyphMode {
        case paths, outlines

        static func replay(_ surface: EBookArtworkSurface) -> Self {
            surface.artwork.hbAtlas == nil ? .paths : .outlines
        }
    }

    public func frame(_ snapshot: EBookFixedPageSnapshot) async throws -> EBookMetalFrame {
        try await render(viewport: snapshot.surface.viewport, mode: .paths) { try record(snapshot.surface) }
    }

    public func frame(_ snapshot: EBookDetailSnapshot) async throws -> EBookMetalFrame {
        let surface = snapshot.surface
        return try await render(viewport: surface.viewport, mode: .replay(surface)) {
            try record(surface, atlas: surface.artwork.hbAtlas)
        }
    }

    public func frame(_ snapshot: EBookTextPageSnapshot) async throws -> EBookMetalFrame {
        try await pageOutput(snapshot).image
    }

    public func frame(_ snapshot: EBookTextSpreadSnapshot) async throws -> EBookMetalFrame {
        try await spreadOutput(snapshot).image
    }

    fileprivate func spreadOutput(_ snapshot: EBookTextSpreadSnapshot) async throws -> Output {
        let modes = [GlyphMode.replay(snapshot.leading.surface), .replay(snapshot.following.surface)]
        return try await output(viewport: snapshot.viewport, mode: modes.first { $0 != .paths } ?? .paths) {
            // Keep each chapter's font and image scope on its own list. Submit exactly one output.
            let root = try viewportRecorder(crop: snapshot.pageCrop)
            let identity = identityMatrix
            try root.draw(list: record(snapshot.leading.surface, atlas: snapshot.leading.surface.artwork.hbAtlas), transform: identity, opacity: 1)
            try root.draw(list: record(snapshot.following.surface, atlas: snapshot.following.surface.artwork.hbAtlas), transform: identity, opacity: 1)
            return try root.finish()
        }
    }

    public func frame(_ snapshot: EBookFixedViewportSnapshot) async throws -> EBookMetalFrame {
        try await render(viewport: snapshot.viewport, mode: .paths) {
            let root = try viewportRecorder(crop: snapshot.viewport.crop)
            for item in snapshot.placements {
                let placement = Affine2D(a: 1, b: 0, c: 0, d: 1, tx: item.anchor.x - item.page.pageCrop.minX,
                                                  ty: item.anchor.y - item.page.pageCrop.minY)
                try root.draw(list: record(item.page.surface), transform: placement, opacity: 1)
            }
            return try root.finish()
        }
    }

    public func frame(_ snapshot: EBookTextViewportSnapshot) async throws -> EBookMetalFrame {
        try await scrollOutput(snapshot, update: nil).image
    }

    fileprivate func scrollOutput(_ snapshot: EBookTextViewportSnapshot,
                                  update: ScrollFrame.Update?) async throws -> Output {
        if let exact = update?.exact { return Output(image: exact.image, tile: nil, scroll: exact) }
        let mode = snapshot.fragments.lazy.map { GlyphMode.replay($0.placement.page.surface) }.first { $0 != .paths }
        // Animated sheets deliberately bypass static scroll history. Bound
        // their full-canvas working set just as for a turning animated page.
        let animated = patch == nil && update == nil && snapshot.fragments.contains {
            !$0.placement.page.surface.artwork.animations.isEmpty
        }
        return try await output(viewport: snapshot.viewport, mode: mode ?? .paths, update: update, banded: animated) {
            let root = try viewportRecorder(crop: snapshot.viewport.crop)
            for fragment in snapshot.fragments {
                let origin = fragment.originInViewport
                let translation = Affine2D(a: 1, b: 0, c: 0, d: 1, tx: origin.x, ty: origin.y)
                try root.draw(list: record(fragment.placement.page.surface, atlas: fragment.placement.page.surface.artwork.hbAtlas),
                              transform: translation, opacity: 1)
            }
            return try root.finish()
        }
    }

    private func viewportRecorder(crop: Rect2D) throws -> MVGRecorder {
        let resources = try ResourceTable(scope: .zero, images: [], fonts: nil, maxImageBytes: 0)
        let root = try MVGRecorder(bounds: coreRect(crop), resources: resources)
        try root.clip(rectanglePath(crop), rule: .nonZero)
        return root
    }

    private func record(_ snapshot: EBookArtworkSurface, atlas: EBookPageArtwork.HBAtlas? = nil) throws -> DisplayList {
        let base = atlas?.resources ?? snapshot.artwork.resources
        let resources = try patch.map { try snapshot.artwork.updating(base, with: $0.pixels) } ?? base
        let pageCommands = atlas?.commands ?? snapshot.artwork.commands
        let recorder = try MVGRecorder(bounds: coreRect(snapshot.artwork.bounds),
                                       resources: resources)
        try recorder.clip(rectanglePath(snapshot.crop), rule: .nonZero)
        let art = snapshot.artwork
        guard let body = art.body, !body.range.isEmpty else {
            try replay(pageCommands[...], into: recorder)
            return try recorder.finish()
        }

        func drawStatic(_ range: Range<Int>, column: Int?) throws {
            let commands = pageCommands[range]
            let key = BodyCache.Key(scope: body.layoutScope, leaf: body.leaf, baselines: body.baselines, atlas: atlas != nil, page: body.page,
                                    tableOnly: body.tableOnly, offset: body.offset, column: column)
            let list = try cache.resolve(key, cost: { Self.listCost(commands) }) {
                let inner = try MVGRecorder(bounds: coreRect(art.bounds), resources: resources)
                try replay(commands, into: inner)
                return try inner.finish()
            }
            try recorder.draw(list: list, transform: identityMatrix, opacity: 1)
        }

        // Image IDs are local to a capture and SVG scenes can change independently
        // of layout. Leave them and the live clip/overlay state in the parent.
        let mixed = pageCommands[body.range].contains {
            switch $0 {
            case .image, .svg: true
            default: false
            }
        }
        if mixed {
            var cursor = pageCommands.startIndex
            for (column, ink) in body.columnInk.enumerated() where !ink.isEmpty {
                try replay(pageCommands[cursor..<ink.lowerBound], into: recorder)
                try drawStatic(ink, column: column)
                cursor = ink.upperBound
            }
            try replay(pageCommands[cursor...], into: recorder)
        } else {
            try replay(pageCommands[..<body.range.lowerBound], into: recorder)
            try drawStatic(body.range, column: nil)
            try replay(pageCommands[body.range.upperBound...], into: recorder)
        }
        return try recorder.finish()
    }

    private static func listCost(_ commands: ArraySlice<EBookPageArtwork.Command>) -> Int {
        var bytes = 512 + commands.count * MemoryLayout<EBookPageArtwork.Command>.stride
        for command in commands {
            switch command {
            case .text(let blob, _):
                for run in blob.runs { bytes += 256 + run.glyphs.count * MemoryLayout<PositionedGlyph>.stride }
            case .clip(let path), .fillPath(_, let path): bytes += path.count * MemoryLayout<PathElement2D>.stride
            default: break
            }
        }
        return bytes
    }

    private func replay(_ commands: ArraySlice<EBookPageArtwork.Command>, into recorder: MVGRecorder) throws {
        for command in commands {
            try Task.checkCancellation()
            switch command {
            case .beginGroup(let bounds, let opacity, let mode):
                let blend: MVGBlend = switch mode {
                case .normal: .normal
                case .multiply: .multiply
                case .screen: .screen
                case .overlay: .overlay
                case .darken: .darken
                case .lighten: .lighten
                default: throw EBookFallbackReason.unsupported
                }
                try recorder.beginLayer(MVGLayer(bounds: coreRect(bounds), opacity: Double(opacity), blend: blend))
            case .endGroup: try recorder.endLayer()
            case .save: try recorder.save()
            case .restore: try recorder.restore()
            case .clip(let path): try recorder.clip(path, rule: .nonZero)
            case .transform(let transform): try recorder.concat(transform)
            case .fill(let color, let rect):
                try recorder.draw(path: rectanglePath(rect),
                                  paint: GraphicsCore.Paint(fill: .solid(color)))
            case .fillPath(let color, let path):
                try recorder.draw(path: path, paint: GraphicsCore.Paint(fill: .solid(color)))
            case .text(let text, let color):
                try recorder.draw(text: text, paint: GraphicsCore.Paint(fill: .solid(color)))
            case .svg(let scene):
                try recorder.draw(list: SVGRecorder.record(scene),
                                  transform: identityMatrix, opacity: 1)
            case .image(let id, let rect): try recorder.draw(image: id, in: coreRect(rect))
            }
        }
    }

    fileprivate struct Output: Sendable {
        let image: EBookMetalFrame
        let tile: RenderedTile?
        var scroll: ScrollFrame?
        var sharesImageStorage = false
    }

    // A fractional column clip can force only one side through the vector
    // compositor. In a whole spread that choice applies to both sides. Keep
    // the same rounding for the entire spread without recapturing the text.
    fileprivate func joinedOutput(_ pair: EBookMetalSurface.Facing) async throws -> Output {
        let bounds = pair.left.pageCrop.union(pair.right.pageCrop)
        let viewport = try EBookArtworkSurface.Viewport(bounds: bounds, crop: nil, pixelsPerPoint: pair.left.pixelsPerPoint)
        return try await output(viewport: viewport, mode: .outlines) {
            let root = try viewportRecorder(crop: bounds)
            for leaf in [pair.left, pair.right] {
                let list = try record(leaf.surface, atlas: leaf.surface.artwork.hbAtlas)
                try root.draw(list: list, transform: identityMatrix, opacity: 1)
            }
            return try root.finish()
        }
    }

    // When the two columns need a common rasterization mode, keep the
    // original pixel grid and split the finished BGRA tile entirely on GPU.
    fileprivate func split(_ output: Output) async throws -> Output {
        guard let tile = output.tile, output.image.width.isMultiple(of: 2) else { return output }
        let width = output.image.width / 2, height = output.image.height
        func copy(_ x: Int) async throws -> EBookMetalFrame? {
            let source = try PixelRegion(x: x, y: 0, width: width, height: height)
            guard let part = try await renderer.stitch(width: width, height: height, parts: [(tile, source, 0, 0)])
            else { return nil }
            return EBookMetalFrame(width: width, height: height, tile: part) { [cache] elapsed in
                cache.state.withLock { $0.stats.readbacks += 1; $0.stats.readbackSeconds += elapsed }
            }
        }
        guard let left = try await copy(0), let right = try await copy(width) else { return output }
        return Output(image: EBookMetalFrame(left: left, right: right), tile: nil,
                      sharesImageStorage: left.isShared && right.isShared)
    }

    fileprivate func pageOutput(_ page: EBookTextPageSnapshot, window: Bool = false) async throws -> Output {
        let atlas = page.surface.artwork.hbAtlas
        let mode: GlyphMode = atlas == nil ? .replay(page.surface) : .outlines
        let animated = window && patch == nil && !page.surface.artwork.animations.isEmpty
        return try await output(viewport: page.surface.viewport, mode: mode, banded: animated) {
            try record(page.surface, atlas: atlas)
        }
    }

    private func render(viewport: EBookArtworkSurface.Viewport, mode: GlyphMode,
                        record: () throws -> DisplayList) async throws -> EBookMetalFrame {
        try await output(viewport: viewport, mode: mode, record: record).image
    }

    private func output(viewport: EBookArtworkSurface.Viewport, mode: GlyphMode,
                        update: ScrollFrame.Update? = nil, banded: Bool = false,
                        record: () throws -> DisplayList) async throws -> Output {
        do {
            try Task.checkCancellation()
            let width = viewport.pixelWidth, height = viewport.pixelHeight
            let scale = Double(viewport.pixelsPerPoint)
            let matrix = Affine2D(a: scale, b: 0, c: 0, d: scale,
                                              tx: -viewport.crop.minX * scale, ty: -viewport.crop.minY * scale)
            let strip = patch?.rect ?? update?.exposed ?? Rect2D(x: 0, y: 0, width: Double(width), height: Double(height))
            let region = try PixelRegion(x: Int(strip.minX), y: Int(strip.minY),
                                         width: Int(strip.width), height: Int(strip.height))
            let request: RenderRequest
            switch mode {
            case .outlines:
                request = try RenderRequest.outlinePage(pageToPixels: matrix, region: region, quantize: quantizeHB)
            case .paths:
                request = try RenderRequest(pageToPixels: matrix, region: region)
            }
            let trace = MVGFrameTrace.current
            trace?.mark(.dispatch)
            if mode == .outlines, update == nil { renderer.startOutlineQueue() }
            let compiled: CompiledScene
            if let cached = patch?.scene.withLock({ $0 }) {
                compiled = cached
            } else {
                let list = try record()
                trace?.mark(.record)
                compiled = try await renderer.compile(list)
                patch?.scene.withLock { $0 = compiled }
            }
            trace?.mark(.compile)
            // Two posters can overlap at a turn. Limit transient work on the
            // incoming leaf without changing its resolution or patch size.
            let bandPixels = 1 << 20
            var bands = [RenderRequest]()
            if banded, width * height > bandPixels, width * height <= 16 << 20 {
                let rows = max(1, bandPixels / width)
                for y in stride(from: 0, to: height, by: rows) {
                    let part = try PixelRegion(x: 0, y: y, width: width, height: min(rows, height - y))
                    switch mode {
                    case .outlines:
                        bands.append(try .outlinePage(pageToPixels: matrix, region: part, quantize: quantizeHB))
                    case .paths:
                        bands.append(try RenderRequest(pageToPixels: matrix, region: part))
                    }
                }
            } else if banded || patch != nil || update?.retained.isEmpty == true {
                bands.append(request)
            }
            // Never sacrifice a live patch destination to compact a poster.
            // A nonuniform row makes MVG discard this attempt and render full width.
            let margin = width * 3 / 8
            var compact: RenderedTile?
            if banded, bands.count > 1, let bounds = animatedBounds,
               bounds.minX > Double(margin), bounds.maxX < Double(width - margin) {
                compact = try await renderer.renderShared(compiled, bands: bands, repeatingMargin: margin)
            }
            let tile: RenderedTile
            if let compact {
                tile = compact
            } else if !bands.isEmpty, let shared = try await renderer.renderShared(compiled, bands: bands) {
                tile = shared
            } else if bands.count > 1 {
                var bytes = Data(count: width * height * 4)
                for band in bands {
                    let part = try await renderer.render(compiled, request: band)
                    let region = band.region
                    guard part.texture.pixelFormat == .bgra8Unorm else { throw EBookFallbackReason.gpu }
                    bytes.withUnsafeMutableBytes { data in
                        part.texture.getBytes(data.baseAddress!.advanced(by: region.y * width * 4),
                            bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, region.height), mipmapLevel: 0)
                    }
                    cache.state.withLock { $0.stats.readbacks += 1 }
                }
                trace?.mark(.wait)
                return Output(image: EBookMetalFrame(width: width, height: height, pixels: bytes), tile: nil)
            } else {
                tile = try await renderer.render(compiled, request: request)
            }
            trace?.mark(.wait)
            try Task.checkCancellation()
            var slices = update?.retained ?? []
            var composed: RenderedTile? = tile
            if !slices.isEmpty {
                slices.append(.init(tile: tile, source: Rect2D(origin: .zero, size: strip.size), origin: strip.origin))
                composed = try await renderer.stitch(width: width, height: height, parts: slices.map {
                    let r = $0.source
                    return ($0.tile, try PixelRegion(x: Int(r.minX), y: Int(r.minY),
                        width: Int(r.width), height: Int(r.height)), Int($0.origin.x), Int($0.origin.y))
                })
            }
            if let tile = composed {
                let shared = EBookMetalFrame.shared(tile.texture)
                if shared { cache.state.withLock { $0.stats.sharedImages += 1 } }
                let image = EBookMetalFrame(width: tile.texture.width, height: tile.texture.height, tile: tile,
                                            posterInset: compact == nil ? 0 : margin) { [cache] elapsed in
                    cache.state.withLock { $0.stats.readbacks += 1; $0.stats.readbackSeconds += elapsed }
                }
                trace?.mark(.image)
                let scroll = update.map {
                    ScrollFrame(geometry: $0.geometry, slices: [.init(tile: tile, source: $0.geometry.bounds,
                                                                      origin: .zero)], image: image)
                }
                return Output(image: image, tile: tile, scroll: scroll, sharesImageStorage: shared)
            }
            var pixels = Data(count: width * height * 4)
            trace?.mark(.pixels)
            let start = CFAbsoluteTimeGetCurrent()
            try pixels.withUnsafeMutableBytes { buffer in
                for slice in slices {
                    try Task.checkCancellation()
                    slice.read(into: buffer.baseAddress!, stride: width * 4)
                }
            }
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            trace?.mark(.readback)
            cache.state.withLock { $0.stats.readbacks += 1; $0.stats.readbackSeconds += elapsed }
            let image = EBookMetalFrame(width: width, height: height, pixels: pixels)
            try Task.checkCancellation()
            trace?.mark(.image)
            let scroll = update.map { ScrollFrame(geometry: $0.geometry, slices: slices, image: image) }
            return Output(image: image, tile: tile, scroll: scroll)
        } catch let error as MVGError {
            try Task.checkCancellation()
            switch error {
            case .unsupportedFeature, .invalidGeometry, .invalidState:
                throw EBookFallbackReason.unsupported
            case .invalidResource, .staleResource, .missingGlyph:
                throw EBookFallbackReason.missingResource
            case .capacityExceeded, .busy:
                throw EBookFallbackReason.budget
            case .deviceMismatch, .invalidTarget, .invalidSubmission, .abandoned, .gpuFailure:
                throw EBookFallbackReason.gpu
            }
        }
    }
}

@_spi(Reader) public typealias FixedPageMetalRenderer = EBookMetalPageRenderer

/// One owner per reader window. Only immutable captures cross into the render task.
@_spi(Reader) @MainActor public final class EBookMetalSurface: EBookWindowFrames {
    /// A column in an immutable pagination. The destination slot and its
    /// neighbour are deliberately absent from this address.
    public struct PhysicalPage {
        fileprivate let page: EBookNativePage
        fileprivate let column: Int
        fileprivate let crop: Rect2D

        public init?(_ page: EBookNativePage, column: Int) {
            guard page.isValid, page.layout.configuration.independentChapters,
                  page.layout.configuration.columnCount == 2 else { return nil }
            let sheet = page.layout.pages[page.index]
            guard (1...2).contains(sheet.columns.count), sheet.columns.indices.contains(column) else { return nil }
            let size = sheet.artworkSize
            let half = size.width / 2
            let bounds = sheet.columns[column].bounds
            guard bounds.maxX <= half || bounds.minX >= half else { return nil }
            self.page = page
            self.column = column
            crop = Rect2D(x: bounds.minX >= half ? half : 0, y: 0, width: half, height: size.height)
        }

        fileprivate func eligible(_ scale: Double) -> Bool {
            guard (crop.width * scale).rounded() == crop.width * scale,
                  (crop.height * scale).rounded() == crop.height * scale else { return false }
            return Key(plain: page, scale: scale, allowSeam: true) != nil
        }

        fileprivate static func seam(_ page: EBookNativePage, _ following: EBookNativePage,
                                     scale: Double) -> (Self, Self)? {
            guard page.layout.configuration.pairsChapterLeaves,
                  let a = Self(page, column: 0), let b = Self(following, column: 0),
                  page.layout.pages[page.index].columns.count == 1,
                  following.layout.pages[following.index].columns.count == 1,
                  following.index == 0, page.layout.pages[page.index].continuation?.layout === following.layout,
                  a.crop.size == b.crop.size, a.crop.minX != b.crop.minX,
                  a.eligible(scale), b.eligible(scale) else { return nil }
            return a.crop.minX < b.crop.minX ? (a, b) : (b, a)
        }

        fileprivate static func pair(_ page: EBookNativePage) -> (Self, Self)? {
            guard let a = Self(page, column: 0), let b = Self(page, column: 1),
                  a.crop.minX != b.crop.minX else { return nil }
            return a.crop.minX < b.crop.minX ? (a, b) : (b, a)
        }
    }

    public struct Facing: Sendable {
        public let left, right: EBookTextPageSnapshot

        fileprivate init?(_ page: EBookNativePage, scale: Double, cached: [EBookTextPageSnapshot] = []) throws {
            guard let (a, b) = PhysicalPage.pair(page) else { return nil }
            try self.init(a, b, scale: scale, cached: cached)
        }

        fileprivate init?(_ first: PhysicalPage, _ second: PhysicalPage, scale: Double,
                          cached: [EBookTextPageSnapshot]) throws {
            try Task.checkCancellation()
            guard first.crop.size == second.crop.size, first.eligible(scale), second.eligible(scale) else { return nil }
            func capture(_ leaf: PhysicalPage) throws -> EBookTextPageSnapshot? {
                let page = leaf.page
                if let hit = cached.first(where: {
                    let body = $0.surface.artwork.body
                    return body?.layoutScope == page.layout.artworkScope && body?.leaf == leaf.column
                        && $0.pageIndex == page.index && $0.pixelsPerPoint == scale
                }) { return hit }
                return try EBookTextPageSnapshot(page, crop: leaf.crop, pixelsPerPoint: scale,
                                                 pairedChapter: false, spreadOrigin: .zero, leafIndex: leaf.column)
            }
            guard let a = try capture(first), let b = try capture(second),
                  a.staticPaper, b.staticPaper, a.surface.artwork.hbAtlas != nil, b.surface.artwork.hbAtlas != nil,
                  a.surface.artwork.resources.imageBytes == 0,
                  b.surface.artwork.resources.imageBytes == 0 else { return nil }
            left = a
            right = b
        }
    }

    public enum Frame: Sendable {
        case facing(Facing)

        public static func paged(_ page: EBookNativePage, pixelsPerPoint scale: Double) throws -> Self? {
            if page.layout.configuration.independentChapters,
               let pair = try Facing(page, scale: scale) { return .facing(pair) }
            return try EBookTextPageSnapshot(page, pixelsPerPoint: scale).map(Self.page)
        }

        case page(EBookTextPageSnapshot)
        case spread(EBookTextSpreadSnapshot)
        case viewport(EBookTextViewportSnapshot)
        case fixed(EBookFixedViewportSnapshot)

        fileprivate func draw(_ renderer: EBookMetalPageRenderer, update: ScrollFrame.Update?,
                              cached: (Output?, Output?) = (nil, nil)) async throws -> EBookMetalPageRenderer.Output {
            switch self {
            case .facing(let pair):
                @Sendable func render(_ page: EBookTextPageSnapshot, _ hit: Output?) async throws -> Output {
                    if let hit { return hit }
                    return try await renderer.pageOutput(page, window: true)
                }
                async let left = render(pair.left, cached.0)
                async let right = render(pair.right, cached.1)
                let (a, b) = try await (left, right)
                guard let first = a.tile, let second = b.tile, a.image.height == b.image.height else {
                    throw EBookFallbackReason.budget
                }
                if pair.left.surface.artwork.body?.layoutScope == pair.right.surface.artwork.body?.layoutScope,
                   pair.left.pageIndex == pair.right.pageIndex, pair.left.pageCrop.maxX == pair.right.pageCrop.minX,
                   first.texture.usage.contains(.renderTarget) != second.texture.usage.contains(.renderTarget) {
                    return try await renderer.split(renderer.joinedOutput(pair))
                }
                return .init(image: EBookMetalFrame(left: a.image, right: b.image), tile: nil,
                             sharesImageStorage: a.sharesImageStorage && b.sharesImageStorage)
            case .page(let page): return try await renderer.pageOutput(page, window: true)
            case .spread(let spread):
                let result = try await renderer.spreadOutput(spread)
                guard spread.physicalLeadingOnLeft != nil else { return result }
                return try await renderer.split(result)
            case .viewport(let viewport): return try await renderer.scrollOutput(viewport, update: update)
            case .fixed(let viewport): return .init(image: try await renderer.frame(viewport), tile: nil)
            }
        }
    }

    // Scope belongs to one immutable layout (including paper, typography and book).
    // Bitmap IDs alone are local to a capture. Compare the actual decoded pixels.
    struct Key: Equatable, Sendable {
        private let leading: LeafKey
        private let following: LeafKey?
        private let crop: Rect2D
        var imageBytes: Int { leading.imageBytes + (following?.imageBytes ?? 0) }

        // Probe the existing full-page entry before capturing the page. A layout
        // scope identifies one chapter at one pagination, even across book changes.
        init?(plain page: EBookNativePage, scale: Double, allowSeam: Bool = false) {
            guard page.isValid, page.fillsPaper, !page.tableOnly, page.tableViewport == nil,
                  page.selection == nil, page.highlights.isEmpty, page.rubyMatch == nil,
                  page.linkState == .init(), scale.isFinite, scale > 0 else { return nil }
            let layout = page.layout
            let leaf = layout.pages[page.index]
            guard allowSeam || (leaf.continuation == nil && (page.index != 0 || layout.openingLeaf == nil)),
                  layout.configuration.appearance.flow == .paginated,
                  !layout.containsTableOrInlineArtwork(onPage: page.index) else { return nil }
            crop = Rect2D(origin: .zero, size: leaf.artworkSize)
            leading = LeafKey(scope: layout.artworkScope, index: page.index, crop: crop, scale: scale)
            following = nil
        }

        var parts: (Key, Key)? {
            guard let following, leading.column != nil, following.column != nil else { return nil }
            return (Key(leading: leading, following: nil, crop: leading.crop),
                    Key(leading: following, following: nil, crop: following.crop))
        }

        init?(left: PhysicalPage, right: PhysicalPage, scale: Double) {
            guard left.crop.size == right.crop.size, left.eligible(scale), right.eligible(scale) else { return nil }
            func leaf(_ source: PhysicalPage) -> LeafKey {
                LeafKey(scope: source.page.layout.artworkScope, index: source.page.index,
                        crop: Rect2D(origin: .zero, size: source.crop.size), scale: scale, column: source.column)
            }
            leading = leaf(left)
            following = leaf(right)
            crop = Rect2D(x: 0, y: 0, width: left.crop.width * 2, height: left.crop.height)
        }

        private init(leading: LeafKey, following: LeafKey?, crop: Rect2D) {
            self.leading = leading
            self.following = following
            self.crop = crop
        }

        init?(_ frame: Frame, continuous: Bool = false) {
            switch frame {
            case .facing(let pair):
                guard let left = LeafKey(pair.left), let right = LeafKey(pair.right) else { return nil }
                leading = left
                following = right
                crop = Rect2D(x: 0, y: 0, width: left.crop.width * 2, height: left.crop.height)
            case .page(let page):
                guard continuous || page.staticPaper, let leaf = LeafKey(page) else { return nil }
                leading = leaf
                following = nil
                crop = page.pageCrop
            case .spread(let pair):
                // Only the leading leaf paints paper. Never reuse transient markup,
                // table offsets or animated resources from either chapter.
                guard pair.leading.staticPaper, pair.following.staticCompanion,
                      let left = LeafKey(pair.leading), let right = LeafKey(pair.following, companion: true)
                else { return nil }
                if let onLeft = pair.physicalLeadingOnLeft {
                    let half = Rect2D(x: 0, y: 0, width: pair.pageCrop.width / 2, height: pair.pageCrop.height)
                    func physical(_ leaf: LeafKey) -> LeafKey {
                        LeafKey(scope: leaf.scope, index: leaf.index, crop: half, scale: leaf.scale, column: 0)
                    }
                    leading = physical(onLeft ? left : right)
                    following = physical(onLeft ? right : left)
                } else {
                    leading = left
                    following = right
                }
                crop = pair.pageCrop
            default: return nil
            }
        }
    }

    private struct LeafKey: Equatable, Sendable {
        struct Bitmap: Equatable, Sendable {
            let rect: Rect2D
            let width, height: Int
            let bytes: [UInt8]
        }
        let scope: SIMD2<UInt64>
        let column: Int?
        let index: Int
        let crop: Rect2D
        let scale: Double
        let imageBytes: Int
        let bitmaps: [Bitmap]

        let capture: UUID?
        let tableOrigin: Point2D?

        init(scope: SIMD2<UInt64>, index: Int, crop: Rect2D, scale: Double, column: Int? = nil) {
            self.column = column
            self.scope = scope
            self.index = index
            self.crop = crop
            self.scale = scale
            imageBytes = 0
            bitmaps = []
            capture = nil
            tableOrigin = nil
        }

        init?(_ page: EBookTextPageSnapshot, companion: Bool = false) {
            // An animated poster belongs to its live player. Retaining the
            // backing tile in the neighbor cache duplicates the working set.
            guard page.surface.artwork.animations.isEmpty else { return nil }
            capture = page.staticContent || companion ? nil : page.captureID
            tableOrigin = page.tableViewport?.contentOrigin
            let art = page.surface.artwork
            scope = art.body?.layoutScope ?? art.resources.scope
            index = page.pageIndex
            column = art.body?.leaf
            crop = column == nil ? page.pageCrop : Rect2D(origin: .zero, size: page.pageCrop.size)
            scale = page.pixelsPerPoint
            imageBytes = art.resources.imageBytes
            var images = [Bitmap]()
            for command in art.commands {
                switch command {
                case .svg: return nil
                case .image(let id, let rect):
                    guard let image = art.resources.images[id] else { return nil }
                    images.append(Bitmap(rect: rect, width: image.width, height: image.height, bytes: image.bytes))
                default: break
                }
            }
            bitmaps = images
        }
    }

    fileprivate typealias Output = EBookMetalPageRenderer.Output
    private typealias Job = Task<Output, Error>
    private var engine: EBookMetalPageRenderer?
    private var pending: Job?
    private var speculative: (key: Key, job: Job)?
    private var active: [UUID: Job] = [:]
    private var pressure: MVGCachePressure?
    private let limit: Int
    private typealias Entries = MVGTextureCache<Key, (output: Output, extra: Int)>
    private var entries: Entries
    private var paired = false
    private var snapshots: [EBookTextPageSnapshot] = []
    private let history: MVGTextureCache<ObjectIdentifier, ScrollFrame>
    public var cachedBytes: Int { entries.bytes + history.bytes }
    public private(set) var pageHits = 0
    public private(set) var prefetches = 0
    public private(set) var promotions = 0
    public private(set) var reusedPixels = 0

    @discardableResult
    private func store(_ output: Output, for key: Key, adjacent: Bool) -> Bool {
        guard output.image.hasTiles else { return false }
        if paired, let (left, right) = key.parts, output.image.leaves.count == 2 {
            func leaf(_ index: Int) -> Output {
                let image = output.image.leaves[index]
                return Output(image: image, tile: image.tile, sharesImageStorage: output.sharesImageStorage)
            }
            let a = store(leaf(0), for: left, adjacent: adjacent)
            let b = store(leaf(1), for: right, adjacent: adjacent)
            return (a || b) && entries.peek(left) != nil && entries.peek(right) != nil
        }
        let imageBytes = output.image.bytesPerRow * output.image.height
        var allocation = MVGTextureBudget()
        if let tile = output.tile { allocation.include(tile.texture) }
        for leaf in output.image.leaves {
            if let tile = leaf.tile { allocation.include(tile.texture) }
        }
        let extra = output.sharesImageStorage ? max(0, imageBytes - allocation.bytes) : imageBytes
        return entries.store((output, extra + key.imageBytes), for: key, prefetch: adjacent)
    }

    private func purge() {
        history.removeAll()
        entries.removeAll()
        snapshots.removeAll()
    }

    private func submit(_ frame: Frame, on renderer: EBookMetalPageRenderer,
                        priority: TaskPriority? = nil, update: ScrollFrame.Update? = nil) -> Job {
        let id = UUID()
        var hits: (Output?, Output?) = (nil, nil)
        if paired, case .facing = frame, let (a, b) = Key(frame)?.parts {
            hits = (entries.peek(a)?.output, entries.peek(b)?.output)
        }
        let task = Task(priority: priority) { [weak self, hits] in
            defer { self?.active[id] = nil }
            try Task.checkCancellation()
            return try await frame.draw(renderer, update: update, cached: hits)
        }
        active[id] = task
        return task
    }
    public private(set) var generation: UInt64 = 0
    public private(set) var path = EBookRenderPath.system

    public init(renderer: EBookMetalPageRenderer? = nil, pageBudget: Int = 144 << 20) {
        engine = renderer
        limit = max(0, pageBudget)
        entries = Self.makeEntries(pageBudget, capacity: 3)
        history = MVGTextureCache(limit: pageBudget, capacity: 2) { frame, budget in
            frame.account(in: &budget)
        }
        pressure = MVGCachePressure { [weak self] in self?.trimCache() }
    }

    private static func makeEntries(_ limit: Int, capacity: Int) -> Entries {
        Entries(limit: limit, capacity: capacity) { entry, budget in
            if let tile = entry.output.tile { budget.include(tile.texture) }
            for leaf in entry.output.image.leaves {
                if let tile = leaf.tile { budget.include(tile.texture) }
            }
            budget.include(bytes: entry.extra)
        }
    }

    func trimCache() {
        speculative?.job.cancel()
        speculative = nil
        purge()
    }

    public func adoptIfIdle(_ prepared: EBookMetalPageRenderer) {
        if engine == nil { engine = prepared }
    }

    public func invalidate() {
        generation &+= 1
        pending?.cancel()
        pending = nil
        speculative?.job.cancel()
        speculative = nil
        path = .system
    }

    /// Detach immediately so a reopened book can start with a fresh renderer.
    /// The returned barrier completes after all work on the previous renderer drains.
    @discardableResult
    public func releaseResources() -> Task<Void, Never> {
        invalidate()
        purge()
        let old = engine
        engine = nil
        let outstanding = Array(active.values)
        active.removeAll()
        return Task {
            for request in outstanding { _ = await request.result }
            await old?.trim()
        }
    }

    #if os(iOS)
    /// A pressed palette button can be cancelled. Never evict a visible or adjacent page
    /// for this work, and discard results if the window changed while drawing.
    public func prepareHighlight(_ frame: Frame) async throws -> EBookMetalFrame {
        guard pending == nil, let engine else { throw CancellationError() }
        let token = generation
        let job = submit(frame, on: engine, priority: .userInitiated)
        let result = try await withTaskCancellationHandler {
            try await job.value
        } onCancel: { job.cancel() }
        try Task.checkCancellation()
        guard token == generation else { throw CancellationError() }
        return result.image
    }
    #endif

    /// Cache only static column captures. A chapter seam retains separate
    /// resource scopes, and interactive spreads keep the original clip stack.
    public func capturePage(_ page: EBookNativePage, following: EBookNativePage? = nil,
                            pixelsPerPoint scale: Double) throws -> Frame? {
        guard page.layout.configuration.pairsChapterLeaves else {
            if let following {
                return try EBookTextSpreadSnapshot(leading: page, following: following, pixelsPerPoint: scale).map(Frame.spread)
            }
            return try Frame.paged(page, pixelsPerPoint: scale)
        }
        if let following {
            guard var spread = try EBookTextSpreadSnapshot(leading: page, following: following,
                                                          pixelsPerPoint: scale) else { return nil }
            if let (left, _) = PhysicalPage.seam(page, following, scale: scale),
               spread.leading.staticPaper, spread.following.staticCompanion {
                enableLeafCache()
                spread.physicalLeadingOnLeft = left.page.layout === page.layout
            }
            return .spread(spread)
        }
        guard let pair = try Facing(page, scale: scale, cached: snapshots) else {
            return try EBookTextPageSnapshot(page, pixelsPerPoint: scale).map(Frame.page)
        }
        return remember(pair)
    }

    public func captureFacing(left: PhysicalPage, right: PhysicalPage, pixelsPerPoint scale: Double) throws -> Frame? {
        guard let pair = try Facing(left, right, scale: scale, cached: snapshots) else { return nil }
        return remember(pair)
    }

    private func enableLeafCache() {
        if !paired {
            entries = Self.makeEntries(limit, capacity: 6)
            paired = true
        }
    }

    private func remember(_ pair: Facing) -> Frame {
        enableLeafCache()
        if limit >= 16 << 20 {
            for snapshot in [pair.left, pair.right] where snapshot.surface.artwork.commands.count <= 4096 {
                snapshots.removeAll { $0.captureID == snapshot.captureID }
                snapshots.append(snapshot)
            }
            if snapshots.count > 4 { snapshots.removeFirst(snapshots.count - 4) }
        }
        return .facing(pair)
    }

    private func cachedImage(_ key: Key) -> EBookMetalFrame? {
        if let hit = entries.promote(key) { return hit.output.image }
        guard paired, let (a, b) = key.parts, entries.peek(a) != nil, entries.peek(b) != nil,
              let left = entries.promote(a), let right = entries.promote(b) else { return nil }
        return EBookMetalFrame(left: left.output.image, right: right.output.image)
    }

    private func canPrefetch(_ key: Key) -> Bool {
        guard entries.canPrefetch(key, pending: speculative?.key) else { return false }
        guard paired, let (a, b) = key.parts else { return true }
        return entries.peek(a) == nil || entries.peek(b) == nil
    }

    /// A speculative lookup must not promote an entry or cancel a visible request.
    public func needsPageCaptureForPrefetch(_ page: EBookNativePage, pixelsPerPoint: Double) -> Bool {
        guard limit > 0, engine != nil, pending == nil, history.isEmpty, !Task.isCancelled else { return false }
        guard let key = Key(plain: page, scale: pixelsPerPoint) else { return true }
        guard canPrefetch(key) else { return false }
        guard let (left, right) = PhysicalPage.pair(page),
              let facing = Key(left: left, right: right, scale: pixelsPerPoint) else { return true }
        return canPrefetch(facing)
    }

    /// Only a completed, static texture can skip capture. In-flight pages
    /// still use displayFrame so cancellation and promotion stay together.
    public func displayCachedPage(_ page: EBookNativePage, following: EBookNativePage? = nil,
                                  pixelsPerPoint: Double) -> EBookMetalFrame? {
        if let following {
            guard let (left, right) = PhysicalPage.seam(page, following, scale: pixelsPerPoint) else { return nil }
            return displayCachedFacing(left: left, right: right, pixelsPerPoint: pixelsPerPoint)
        }
        guard !Task.isCancelled, entries.bytes > 0, let key = Key(plain: page, scale: pixelsPerPoint) else { return nil }
        if let hit = cachedImage(key) { return displayHit(hit) }
        guard let (left, right) = PhysicalPage.pair(page) else { return nil }
        return displayCachedFacing(left: left, right: right, pixelsPerPoint: pixelsPerPoint)
    }

    public func displayCachedFacing(left: PhysicalPage, right: PhysicalPage, pixelsPerPoint: Double) -> EBookMetalFrame? {
        guard !Task.isCancelled, entries.bytes > 0, let key = Key(left: left, right: right, scale: pixelsPerPoint),
              let hit = cachedImage(key) else { return nil }
        return displayHit(hit)
    }

    private func displayHit(_ hit: EBookMetalFrame) -> EBookMetalFrame {
        invalidate()
        reusedPixels = 0
        pageHits += 1
        path = .mvg
        return hit
    }

    public func prefetch(_ frame: Frame) {
        guard let engine, pending == nil, history.isEmpty, let key = Key(frame),
              canPrefetch(key) else { return }
        speculative?.job.cancel()
        let token = generation
        let task = submit(frame, on: engine, priority: .utility)
        speculative = (key, task)
        Task { [weak self] in
            let result = await task.result
            guard let self, self.generation == token, self.speculative?.job == task else { return }
            self.speculative = nil
            if case .success(let output) = result, self.store(output, for: key, adjacent: true) {
                self.prefetches += 1
            }
        }
    }

    /// Promote an exact neighbor request. All other speculative work is superseded.
    public func displayFrame(_ frame: Frame) async throws -> EBookMetalFrame {
        try await displayFrame(frame, compactingFor: nil)
    }

    public func displayFrame(_ frame: Frame, compactingFor player: EBookImagePlayback?) async throws -> EBookMetalFrame {
        try Task.checkCancellation()
        reusedPixels = 0
        var update: ScrollFrame.Update?
        if case .viewport(let viewport) = frame, limit > 0 {
            if !entries.isEmpty { purge() }
            if let geometry = ScrollFrame.Geometry(viewport) {
                update = ScrollFrame.Update(geometry, history: history.values)
            }
        } else if !history.isEmpty { purge() }
        let key = limit > 0 ? Key(frame) : nil
        if case .page(let page) = frame, !page.surface.artwork.animations.isEmpty {
            // Static neighbors cannot supply an animated poster.
            if !entries.isEmpty { purge() }
            speculative?.job.cancel()
            speculative = nil
        }
        var promoted: Job?
        if let key, speculative?.key == key {
            promotions += 1
            promoted = speculative?.job
            speculative = nil
        }
        invalidate()
        let token = generation
        defer { if token == generation { pending = nil } }
        if let key, let hit = cachedImage(key) {
            pageHits += 1
            path = .mvg
            return hit
        }
        do {
            var renderer = try engine ?? EBookMetalPageRenderer.makeDefault()
            engine = renderer
            if let player, player.hasAnimations {
                renderer.animatedBounds = try animation(frame, player: player).pixelBounds
            }
            func run(_ task: Job) async throws -> Output {
                pending = task
                let output = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: { task.cancel() }
                try Task.checkCancellation()
                guard generation == token else { throw CancellationError() }
                return output
            }
            let output: Output
            do {
                output = try await run(promoted ?? submit(frame, on: renderer, update: update))
            } catch EBookFallbackReason.budget where generation == token && cachedBytes > 0 {
                try Task.checkCancellation()
                update = nil
                purge()
                output = try await run(submit(frame, on: renderer))
            }
            if let scroll = output.scroll, let update {
                let bounds = scroll.geometry.bounds
                reusedPixels = Int(bounds.width * bounds.height - update.exposed.width * update.exposed.height)
                history.store(scroll, for: ObjectIdentifier(scroll.image))
            }
            if let key { store(output, for: key, adjacent: false) }
            path = .mvg
            return output.image
        } catch {
            guard token == generation, !Task.isCancelled, !(error is CancellationError) else {
                throw CancellationError()
            }
            path = .fallback(error as? EBookFallbackReason ?? .gpu)
            throw error
        }
    }
}

private let identityMatrix = Affine2D(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)

private func coreRect(_ rect: Rect2D) throws -> Rect2D {
    guard rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite,
          rect.width >= 0, rect.height >= 0 else { throw EBookFallbackReason.unsupported }
    return rect
}

private func rectanglePath(_ rect: Rect2D) throws -> [PathElement2D] {
    _ = try coreRect(rect)
    return [.move(.init(x: rect.minX, y: rect.minY)), .line(.init(x: rect.maxX, y: rect.minY)),
            .line(.init(x: rect.maxX, y: rect.maxY)), .line(.init(x: rect.minX, y: rect.maxY)), .close]
}

@_spi(Reader) public extension EBookMetalSurface {
    struct Animation: Sendable {
        public struct Patch: Sendable {
            public let index, x, y: Int
            public let image: EBookMetalFrame
        }

        fileprivate let frame: Frame
        fileprivate let renderer: EBookMetalPageRenderer
        fileprivate let player: EBookImagePlayback
        fileprivate struct Region: Sendable {
            var rect: Rect2D
            var keys: Set<EBookDecodedImages.Request>
        }
        fileprivate let regions: [Region]

        // The plan owns immutable geometry, clipping and foreground content.
        // Only reuse patches from this plan and compare composited pixels,
        // not indices (disposal and loop boundaries can change the result).
        private struct Entry: Sendable {
            let pixels: [EBookDecodedImages.Request: RasterPixels]
            let patch: Patch

            func matches(_ inputs: [EBookDecodedImages.Request: RasterPixels]) -> Bool {
                pixels.count == inputs.count && pixels.allSatisfy { key, old in
                    guard let new = inputs[key] else { return false }
                    return old === new || (old.width == new.width && old.height == new.height
                        && old.bytesPerRow == new.bytesPerRow && old.bytes == new.bytes)
                }
            }
        }

        private let recent = OSAllocatedUnfairLock(initialState: [Int: [Entry]]())

        /// All potential changes, including animations that have not advanced yet.
        /// Keep the partition stable across frame delays and finite loops.
        public var pixelBounds: Rect2D? {
            guard let first = regions.first else { return nil }
            return regions.dropFirst().reduce(first.rect) { $0.union($1.rect) }
        }

        /// Keep one column of each horizontally constant margin. Different
        /// rows can have different paper colors, transparency or page seams.
        /// Inspect the completed shared allocation in place. Never read back
        /// a private texture or trim a future animation destination.
        @concurrent public func compactPoster(_ image: EBookMetalFrame) async throws
            -> (image: EBookMetalFrame, inset: Int)? {
            guard image.isShared, let tile = image.tile, let buffer = tile.texture.buffer,
                  image.width * image.height >= 1 << 20, let bounds = pixelBounds else { return nil }
            let width = image.width, height = image.height
            let stride = tile.texture.bufferBytesPerRow
            let base = UnsafeRawPointer(buffer.contents())
            var inset = 0
            candidates: for margin in [width * 3 / 8, width / 4, width / 8] where margin > 0 {
                guard bounds.minX > Double(margin), bounds.maxX < Double(width - margin) else { continue }
                for y in 0..<height {
                    if y.isMultiple(of: 256) { try Task.checkCancellation() }
                    let left = base.advanced(by: y * stride)
                    let right = left.advanced(by: (width - margin - 1) * 4)
                    // Equality with a one-pixel shift proves that every pixel,
                    // including the retained boundary column, is identical.
                    if memcmp(left, left + 4, margin * 4) != 0 || memcmp(right, right + 4, margin * 4) != 0 {
                        continue candidates
                    }
                }
                inset = margin
                break
            }
            guard inset > 0 else { return nil }
            let center = try PixelRegion(x: inset, y: 0, width: width - 2 * inset, height: height)
            guard let cropped = try await renderer.renderer.stitch(width: center.width, height: height,
                    parts: [(tile, center, 0, 0)]) else { return nil }
            return (EBookMetalFrame(width: center.width, height: height, tile: cropped), inset)
        }

        // Replay in the original coordinate system so that antialiasing, paper,
        // transparent disposal and overlays agree with a full frame.
        @concurrent public func draw() async throws -> [Patch] {
            var result = [Patch]()
            var local = renderer
            // Only the pixel region changes within this tick. Share the exact
            // captured resources across tiles, never across player advances.
            let scene = OSAllocatedUnfairLock<CompiledScene?>(initialState: nil)
            let updates = player.snapshotUpdates()
            let budget = (16 << 20) / max(1, regions.count) / 2
            for (index, region) in regions.enumerated() where !updates.changed.isDisjoint(with: region.keys) {
                let rect = region.rect
                try Task.checkCancellation()
                let inputs = updates.pixels.filter { region.keys.contains($0.key) }
                let bytes = inputs.values.reduce(0) { $0 + $1.bytes.count }
                if bytes <= budget, let hit = recent.withLock({ $0[index] })?.first(where: { $0.matches(inputs) }) {
                    result.append(hit.patch)
                    continue
                }
                local.patch = (rect, updates.pixels, scene)
                let image = try await frame.draw(local, update: nil).image
                let patch = Patch(index: index, x: Int(rect.minX), y: Int(rect.minY), image: image)
                // Bound retained pixel and texture storage across all regions.
                if let texture = image.texture, bytes + (texture.buffer?.allocatedSize ?? texture.allocatedSize) <= budget {
                    let entry = Entry(pixels: inputs, patch: patch)
                    recent.withLock { cache in
                        cache[index] = [entry] + (cache[index]?.prefix(1) ?? [])
                    }
                }
                result.append(patch)
            }
            return result
        }
    }

    func animation(_ frame: Frame, player: EBookImagePlayback) throws -> Animation {
        guard let engine else { throw EBookFallbackReason.gpu }
        var regions = [Animation.Region]()
        func collect(_ surface: EBookArtworkSurface, in viewport: EBookArtworkSurface.Viewport,
                     dx: Double = 0, dy: Double = 0) throws {
            let art = surface.artwork
            guard !art.animations.isEmpty else { return }
            let scale = viewport.pixelsPerPoint
            var matrix = identityMatrix
            var stack = [Affine2D]()
            for command in art.commands {
                switch command {
                case .save: stack.append(matrix)
                case .restore: matrix = stack.removeLast()
                case .transform(let t): matrix = try Geometry64.compose(matrix, t)
                case .image(let id, let r):
                    guard let key = art.animations[id] else { continue }
                    let visible = r.applying(matrix)
                        .intersection(surface.crop).offsetBy(dx: dx, dy: dy).intersection(viewport.crop)
                    guard !visible.isEmpty else { continue }
                    // One pixel of guard space for fractional coverage at image edges.
                    let left = max(0, floor((visible.minX - viewport.crop.minX) * scale) - 1)
                    let top = max(0, floor((visible.minY - viewport.crop.minY) * scale) - 1)
                    let right = min(Double(viewport.pixelWidth), ceil((visible.maxX - viewport.crop.minX) * scale) + 1)
                    let bottom = min(Double(viewport.pixelHeight), ceil((visible.maxY - viewport.crop.minY) * scale) + 1)
                    var box = Rect2D(x: left, y: top, width: right - left, height: bottom - top)
                    var keys: Set = [key]
                    while let i = regions.firstIndex(where: { $0.rect.intersects(box) }) {
                        let other = regions.remove(at: i)
                        box = box.union(other.rect)
                        keys.formUnion(other.keys)
                    }
                    regions.append(.init(rect: box, keys: keys))
                default: break
                }
            }
        }
        switch frame {
        case .facing: break // static leaves only
        case .page(let page): try collect(page.surface, in: page.surface.viewport)
        case .spread(let spread):
            try collect(spread.leading.surface, in: spread.viewport)
            try collect(spread.following.surface, in: spread.viewport)
        case .viewport(let view):
            for item in view.fragments {
                try collect(item.placement.page.surface, in: view.viewport,
                            dx: item.originInViewport.x, dy: item.originInViewport.y)
            }
        case .fixed(let view):
            for item in view.placements {
                try collect(item.page.surface, in: view.viewport, dx: item.anchor.x - item.page.pageCrop.minX,
                            dy: item.anchor.y - item.page.pageCrop.minY)
            }
        }
        return Animation(frame: frame, renderer: engine, player: player, regions: regions)
    }
}
