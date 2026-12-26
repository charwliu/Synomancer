import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG
import Metal
@_spi(EBook) import MVG
import SVGMVGRenderer
import EBookRenderer
@_spi(Reader) import EBook

/// Opt-in renderer for supported page snapshots. Pixel readback is used for the same image
/// contract as the system path. No device is created by the default reading path.
@_spi(Reader) public struct EBookMetalPageRenderer: Sendable {
    private let renderer: MVGRenderer

    public init(renderer: MVGRenderer) {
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
        for command in snapshot.artwork.commands {
            try Task.checkCancellation()
            switch command {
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
        return try recorder.finish()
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
            let compiled = try await renderer.compile(record())
            let tile = try await renderer.render(compiled, request: request)
            try Task.checkCancellation()
            var pixels = Data(count: width * height * 4)
            pixels.withUnsafeMutableBytes { buffer in
                tile.texture.getBytes(buffer.baseAddress!, bytesPerRow: width * 4,
                                      from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
            let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            guard let provider = CGDataProvider(data: pixels as CFData), let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
                  let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                      bytesPerRow: width * 4, space: sRGB, bitmapInfo: .init(rawValue: bitmapInfo),
                                      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            else { throw EBookFallbackReason.gpu }
            try Task.checkCancellation()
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
