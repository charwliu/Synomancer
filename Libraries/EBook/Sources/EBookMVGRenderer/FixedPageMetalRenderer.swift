import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG
import Metal
import MVG
import SVGMVGRenderer
import EBookRenderer
@_spi(Reader) import EBook

/// Opt-in renderer for the first fixed-page phase. Pixel readback is used for the same image
/// contract as the system path. No device is created by the default reading path.
@_spi(Reader) public struct FixedPageMetalRenderer: Sendable {
    private let renderer: MVGRenderer

    public init(renderer: MVGRenderer) {
        self.renderer = renderer
    }

    public func render(_ snapshot: EBookFixedPageSnapshot) async throws -> CGImage {
        do {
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
                case .svg(let scene):
                    try recorder.draw(list: SVGRecorder.record(scene),
                                      transform: GraphicsCG.transform(CGAffineTransform.identity), opacity: 1)
                case .image(let id, let rect): try recorder.draw(image: id, in: GraphicsCG.rect(rect))
                }
            }
            let width = snapshot.pixelWidth, height = snapshot.pixelHeight
            let scale = snapshot.pixelsPerPoint
            let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                              tx: -snapshot.crop.minX * scale, ty: -snapshot.crop.minY * scale)
            let request = try RenderRequest(pageToPixels: GraphicsCG.transform(transform),
                                            region: PixelRegion(x: 0, y: 0, width: width, height: height))
            let compiled = try await renderer.compile(recorder.finish())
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
        } catch MVGError.unsupportedFeature {
            throw EBookFallbackReason.unsupported
        } catch MVGError.capacityExceeded, MVGError.busy {
            throw EBookFallbackReason.budget
        } catch MVGError.deviceMismatch, MVGError.gpuFailure {
            throw EBookFallbackReason.gpu
        } catch MVGError.missingGlyph {
            throw EBookFallbackReason.missingResource
        }
    }
}
