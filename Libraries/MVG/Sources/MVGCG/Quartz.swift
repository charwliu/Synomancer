import MVG
import CoreGraphics
import Foundation
import Metal

extension VectorRenderer {
    /// Copies a completed texture returned by render(). For display via Metal,
    /// sample the returned texture directly instead of reading it back.
    public static func snapshot(_ texture: MTLTexture) throws -> CGImage {
        let data = try snapshotBytes(texture)
        let w = texture.width, h = texture.height
        guard let provider = CGDataProvider(data: data as CFData),
            let space = CGColorSpace(name: CGColorSpace.sRGB),
            let image = CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw VectorError.allocation }
        return image
    }
}

extension VectorPath {
    /// Copy a Quartz path without rasterizing it.
    public init(_ path: CGPath) {
        self.init()
        path.applyWithBlock { element in
            let e = element.pointee
            func point(_ i: Int) -> Point { Point(Float(e.points[i].x), Float(e.points[i].y)) }
            switch e.type {
            case .moveToPoint: move(to: point(0))
            case .addLineToPoint: line(to: point(0))
            case .addQuadCurveToPoint: quad(to: point(1), control: point(0))
            case .addCurveToPoint: cubic(to: point(2), control1: point(0), control2: point(1))
            case .closeSubpath: close()
            @unknown default: break
            }
        }
    }
}
