import GraphicsCore
import Foundation

package enum BookBlend {
    case normal, multiply, screen, overlay, darken, lighten, colorDodge, colorBurn, hardLight
    case softLight, difference, exclusion, hue, saturation, color, luminosity, plusLighter
    case sourceIn, sourceOut, sourceAtop, xor
}

package enum BookInterpolation { case none, low, high }

/// A synchronous gradient sampler. The renderer retains it for the lifetime of
/// the destination shading (including deferred PDF drawing).
package struct BookShading {
    package typealias Sample = (Double) -> SIMD4<Double>
    package let space: RGBColor.Space
    package let start, end: Point2D
    package let radii: (Double, Double)?
    package let sample: Sample
    package let extendStart, extendEnd: Bool

    init?(axialSpace space: RGBColor.Space, start: Point2D, end: Point2D,
          function: @escaping Sample, extendStart: Bool, extendEnd: Bool) {
        self.space = space
        self.start = start
        self.end = end
        radii = nil
        sample = function
        self.extendStart = extendStart
        self.extendEnd = extendEnd
    }

    init?(radialSpace space: RGBColor.Space, start: Point2D, startRadius: Double, end: Point2D, endRadius: Double,
          function: @escaping Sample, extendStart: Bool, extendEnd: Bool) {
        guard startRadius >= 0, endRadius >= 0 else { return nil }
        self.space = space
        self.start = start
        self.end = end
        radii = (startRadius, endRadius)
        sample = function
        self.extendStart = extendStart
        self.extendEnd = extendEnd
    }
}

/// Drawing operations required by publication artwork. No platform objects are
/// stored by the layout. Bitmap workspaces are owned by the active renderer.
package protocol BookCanvas: AnyObject {
    var width: Int { get }
    var data: UnsafeMutableRawPointer? { get }
    var bytesPerRow: Int { get }
    var bookClip: Rect2D { get }
    var bookDevice: Affine2D { get }
    var bookMatrix: Affine2D { get }
    var interpolationQuality: BookInterpolation { get set }
    func saveGState()
    func restoreGState()
    func translateBy(x: Double, y: Double)
    func scaleBy(x: Double, y: Double)
    func concatenate(_ transform: Affine2D)
    func beginPath()
    func addPath(_ elements: [PathElement2D])
    func clip(using rule: FillRule)
    func clip(to rect: Rect2D)
    func clip(to rect: Rect2D, mask: RasterPixels)
    func fill(_ rect: Rect2D)
    func fill(_ rects: [Rect2D])
    func clear(_ rect: Rect2D)
    func fillPath(using rule: FillRule)
    func setFillColor(_ color: RGBColor)
    func setStrokeColor(_ color: RGBColor)
    func setLineWidth(_ value: Double)
    func roundJoins()
    func move(to point: Point2D)
    func addLine(to point: Point2D)
    func strokePath()
    func setShouldAntialias(_ enabled: Bool)
    func setAlpha(_ value: Double)
    func setBlendMode(_ mode: BookBlend)
    func beginTransparencyLayer(in rect: Rect2D)
    func endTransparencyLayer()
    func draw(_ image: RasterPixels, in rect: Rect2D, byTiling: Bool)
    func drawShading(_ shading: BookShading)
    func makeImage() -> RasterPixels?
}

extension BookCanvas {
    func addPath(_ path: BookPath) { addPath(path.elements) }
    func clip() { clip(using: .nonZero) }
    func fillPath() { fillPath(using: .nonZero) }
    func draw(_ image: RasterPixels, in rect: Rect2D) { draw(image, in: rect, byTiling: false) }
}

package enum BookSurfaces {
    package typealias Factory = @Sendable (Int, Int, RGBColor.Space) -> (any BookCanvas)?
    @TaskLocal package static var factory: Factory?
    static func bitmap(_ width: Int, _ height: Int, space: RGBColor.Space = .sRGB) -> (any BookCanvas)? {
        factory?(width, height, space)
    }
}

extension RGBColor {
    init(_ ink: SRGBA) {
        let c = ink.components
        self.init(red: c.x, green: c.y, blue: c.z, alpha: c.w)
    }
}
extension RGBColor.Space {
    init(_ linear: Bool) { self = linear ? .linearSRGB : .sRGB }
}
