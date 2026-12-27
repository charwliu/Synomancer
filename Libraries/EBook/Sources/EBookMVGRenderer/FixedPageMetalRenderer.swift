import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG
import Metal
import os
@_spi(EBook) import MVG
import SVGMVGRenderer
import EBookRenderer
import EBookLayout
@_spi(Reader) import EBook

/// Opt-in renderer for supported page snapshots. Pixel readback is used for the same image
/// contract as the system path. No device is created by the default reading path.
@_spi(Reader) public struct EBookMetalPageRenderer: Sendable {
    private let renderer: MVGRenderer

    private let cache: BodyCache
    public var statistics: Statistics { cache.state.withLock { $0.stats } }

    public struct Statistics: Sendable {
        public fileprivate(set) var hits = 0, misses = 0, bytes = 0, peakBytes = 0
        public fileprivate(set) var readbacks = 0
        public fileprivate(set) var readbackSeconds = 0.0
    }

    private struct BodyCache: Sendable {
        struct Key: Hashable {
            let scope: SIMD2<UInt64>
            let page: Int
            let tableOnly: Bool
            let offset: CGFloat?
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

    public static func makeDefault() throws -> Self {
        guard let device = MTLCreateSystemDefaultDevice() else { throw EBookFallbackReason.gpu }
        return try Self(renderer: MVGRenderer(device: device))
    }

    public init(renderer: MVGRenderer, listBudget: Int = 8 << 20) {
        cache = BodyCache(limit: max(0, listBudget))
        self.renderer = renderer
    }

    public func render(_ snapshot: EBookFixedPageSnapshot) async throws -> CGImage {
        try await render(viewport: snapshot.surface.viewport, nativeCoreText: false) { try record(snapshot.surface) }
    }

    public func render(_ snapshot: EBookTextPageSnapshot) async throws -> CGImage {
        try await render(viewport: snapshot.surface.viewport, nativeCoreText: true) { try record(snapshot.surface) }
    }

    public func render(_ snapshot: EBookTextSpreadSnapshot) async throws -> CGImage {
        try await render(viewport: snapshot.viewport, nativeCoreText: true) {
            // Keep each chapter's font and image scope on its own list. Submit exactly one output.
            let root = try viewportRecorder(crop: snapshot.crop)
            let identity = try GraphicsCG.transform(CGAffineTransform.identity)
            try root.draw(list: record(snapshot.leading.surface), transform: identity, opacity: 1)
            try root.draw(list: record(snapshot.following.surface), transform: identity, opacity: 1)
            return try root.finish()
        }
    }

    public func render(_ snapshot: EBookFixedViewportSnapshot) async throws -> CGImage {
        try await render(viewport: snapshot.viewport, nativeCoreText: false) {
            let root = try viewportRecorder(crop: snapshot.viewport.crop)
            for item in snapshot.placements {
                let placement = CGAffineTransform(translationX: item.origin.x - item.page.crop.minX,
                                                  y: item.origin.y - item.page.crop.minY)
                try root.draw(list: record(item.page.surface), transform: GraphicsCG.transform(placement), opacity: 1)
            }
            return try root.finish()
        }
    }

    public func render(_ snapshot: EBookTextViewportSnapshot) async throws -> CGImage {
        try await render(viewport: snapshot.viewport, nativeCoreText: true) {
            let root = try viewportRecorder(crop: snapshot.viewport.crop)
            for fragment in snapshot.fragments {
                let origin = fragment.originInViewport
                let translation = CGAffineTransform(translationX: origin.x, y: origin.y)
                try root.draw(list: record(fragment.placement.page.surface),
                              transform: GraphicsCG.transform(translation), opacity: 1)
            }
            return try root.finish()
        }
    }

    private func viewportRecorder(crop: CGRect) throws -> MVGRecorder {
        let resources = try ResourceTable(scope: .zero, images: [], fonts: nil, maxImageBytes: 0)
        let root = try MVGRecorder(bounds: GraphicsCG.rect(crop), resources: resources)
        try root.clip(GraphicsCG.path(CGPath(rect: crop, transform: nil)), rule: .nonZero)
        return root
    }

    private func record(_ snapshot: EBookArtworkSurface) throws -> DisplayList {
        let recorder = try MVGRecorder(bounds: GraphicsCG.rect(snapshot.artwork.bounds),
                                       resources: snapshot.artwork.resources)
        try recorder.clip(GraphicsCG.path(CGPath(rect: snapshot.crop, transform: nil)), rule: .nonZero)
        let art = snapshot.artwork
        guard let body = art.body, !body.range.isEmpty else {
            try replay(art.commands[...], into: recorder)
            return try recorder.finish()
        }

        func drawStatic(_ range: Range<Int>, column: Int?) throws {
            let commands = art.commands[range]
            let key = BodyCache.Key(scope: art.resources.scope, page: body.page,
                                    tableOnly: body.tableOnly, offset: body.offset, column: column)
            let list = try cache.resolve(key, cost: { Self.listCost(commands) }) {
                let inner = try MVGRecorder(bounds: GraphicsCG.rect(art.bounds), resources: art.resources)
                try replay(commands, into: inner)
                return try inner.finish()
            }
            try recorder.draw(list: list, transform: GraphicsCG.transform(.identity), opacity: 1)
        }

        // Image IDs are local to a capture and SVG scenes can change independently
        // of layout. Leave them and the live clip/overlay state in the parent.
        let mixed = art.commands[body.range].contains {
            switch $0 {
            case .image, .svg: true
            default: false
            }
        }
        if mixed {
            var cursor = art.commands.startIndex
            for (column, ink) in body.columnInk.enumerated() where !ink.isEmpty {
                try replay(art.commands[cursor..<ink.lowerBound], into: recorder)
                try drawStatic(ink, column: column)
                cursor = ink.upperBound
            }
            try replay(art.commands[cursor...], into: recorder)
        } else {
            try replay(art.commands[..<body.range.lowerBound], into: recorder)
            try drawStatic(body.range, column: nil)
            try replay(art.commands[body.range.upperBound...], into: recorder)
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
                try recorder.beginLayer(MVGLayer(bounds: GraphicsCG.rect(bounds), opacity: Double(opacity), blend: blend))
            case .endGroup: try recorder.endLayer()
            case .save: try recorder.save()
            case .restore: try recorder.restore()
            case .clip(let path): try recorder.clip(path, rule: .nonZero)
            case .transform(let transform): try recorder.concat(GraphicsCG.transform(transform))
            case .fill(let color, let rect):
                try recorder.draw(path: GraphicsCG.path(CGPath(rect: rect, transform: nil)),
                                  paint: GraphicsCore.Paint(fill: .solid(color)))
            case .fillPath(let color, let path):
                try recorder.draw(path: path, paint: GraphicsCore.Paint(fill: .solid(color)))
            case .text(let text, let color):
                try recorder.draw(text: text, paint: GraphicsCore.Paint(fill: .solid(color)))
            case .svg(let scene):
                try recorder.draw(list: SVGRecorder.record(scene),
                                  transform: GraphicsCG.transform(CGAffineTransform.identity), opacity: 1)
            case .image(let id, let rect): try recorder.draw(image: id, in: GraphicsCG.rect(rect))
            }
        }
    }

    private func render(viewport: EBookArtworkSurface.Viewport, nativeCoreText: Bool,
                        record: () throws -> DisplayList) async throws -> CGImage {
        do {
            try Task.checkCancellation()
            let width = viewport.pixelWidth, height = viewport.pixelHeight
            let scale = viewport.pixelsPerPoint
            let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                              tx: -viewport.crop.minX * scale, ty: -viewport.crop.minY * scale)
            let matrix = try GraphicsCG.transform(transform)
            let region = try PixelRegion(x: 0, y: 0, width: width, height: height)
            let request = nativeCoreText ? try RenderRequest.coreTextPage(pageToPixels: matrix, region: region)
                : try RenderRequest(pageToPixels: matrix, region: region)
            let trace = MVGFrameTrace.current
            trace?.mark(.dispatch)
            let list = try record()
            trace?.mark(.record)
            let compiled = try await renderer.compile(list)
            trace?.mark(.compile)
            let tile = try await renderer.render(compiled, request: request)
            trace?.mark(.wait)
            try Task.checkCancellation()
            var pixels = Data(count: width * height * 4)
            trace?.mark(.pixels)
            let start = CFAbsoluteTimeGetCurrent()
            pixels.withUnsafeMutableBytes { buffer in
                tile.texture.getBytes(buffer.baseAddress!, bytesPerRow: width * 4,
                                      from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            trace?.mark(.readback)
            cache.state.withLock { $0.stats.readbacks += 1; $0.stats.readbackSeconds += elapsed }
            let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            guard let provider = CGDataProvider(data: pixels as CFData), let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
                  let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                      bytesPerRow: width * 4, space: sRGB, bitmapInfo: .init(rawValue: bitmapInfo),
                                      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            else { throw EBookFallbackReason.gpu }
            try Task.checkCancellation()
            trace?.mark(.image)
            return image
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
@_spi(Reader) @MainActor public final class EBookMetalWindow {
    public enum Frame: Sendable {
        case page(EBookTextPageSnapshot)
        case spread(EBookTextSpreadSnapshot)
        case viewport(EBookTextViewportSnapshot)
        case fixed(EBookFixedViewportSnapshot)

        fileprivate func draw(_ renderer: EBookMetalPageRenderer) async throws -> CGImage {
            switch self {
            case .page(let page): try await renderer.render(page)
            case .spread(let spread): try await renderer.render(spread)
            case .viewport(let viewport): try await renderer.render(viewport)
            case .fixed(let viewport): try await renderer.render(viewport)
            }
        }
    }

    private var engine: EBookMetalPageRenderer?
    private var pending: Task<CGImage, Error>?
    private var speculative: Task<CGImage, Error>?
    // Cancelling a task does not drain the underlying GPU submission.
    // Keep superseded requests until they have actually exited.
    private var active: [UUID: Task<CGImage, Error>] = [:]

    private func submit(_ frame: Frame, on renderer: EBookMetalPageRenderer,
                        priority: TaskPriority? = nil) -> Task<CGImage, Error> {
        let id = UUID()
        let task = Task(priority: priority) { [weak self] in
            defer { self?.active[id] = nil }
            try Task.checkCancellation()
            return try await frame.draw(renderer)
        }
        active[id] = task
        return task
    }
    public private(set) var generation: UInt64 = 0
    public private(set) var path = EBookRenderPath.system

    public init(renderer: EBookMetalPageRenderer? = nil) { engine = renderer }

    public func invalidate() {
        generation &+= 1
        pending?.cancel()
        pending = nil
        speculative?.cancel()
        speculative = nil
        path = .system
    }

    /// Detach immediately so a reopened book can start with a fresh renderer.
    /// The returned barrier completes after all work on the previous renderer drains.
    @discardableResult
    public func releaseResources() -> Task<Void, Never> {
        invalidate()
        let old = engine
        engine = nil
        let outstanding = Array(active.values)
        active.removeAll()
        return Task {
            for request in outstanding { _ = await request.result }
            await old?.trim()
        }
    }

    public func prefetch(_ frame: Frame) {
        speculative?.cancel()
        guard let engine, pending == nil else { return }
        let task = submit(frame, on: engine, priority: .utility)
        speculative = task
        Task { [weak self] in
            _ = await task.result
            if self?.speculative == task { self?.speculative = nil }
        }
    }

    /// The host keeps native content visible until a complete replacement is ready.
    public func display(_ frame: Frame) async throws -> CGImage {
        try Task.checkCancellation()
        invalidate()
        let token = generation
        defer { if token == generation { pending = nil } }
        do {
            let renderer = try engine ?? EBookMetalPageRenderer.makeDefault()
            engine = renderer
            let task = submit(frame, on: renderer)
            pending = task
            let image = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            try Task.checkCancellation()
            guard token == generation else { throw CancellationError() }
            path = .mvg
            return image
        } catch {
            guard token == generation, !Task.isCancelled, !(error is CancellationError) else {
                throw CancellationError()
            }
            path = .fallback(error as? EBookFallbackReason ?? .gpu)
            throw error
        }
    }
}
