import Foundation
import GraphicsCore
import GraphicsCoreCG

/// Wave dimensions in unrotated PDF user units. The period is fitted to whole cycles per quad.
public struct PDFUnderlineStyle: Equatable, Sendable {
    public var amplitude: Double
    public var wavelength: Double
    public var lineWidth: Double

    public init(amplitude: Double = 0.75, wavelength: Double = 6, lineWidth: Double = 0.6) {
        self.amplitude = amplitude
        self.wavelength = wavelength
        self.lineWidth = lineWidth
    }

    static let key = "SynomancerUnderlineStyle"

    static func read(_ item: Dict) throws -> Self? {
        try read(.borrowed(item))
    }

    static func read(_ item: ResourceDict) throws -> Self? {
        guard has(item, key) else { return nil }
        let v = try numbers(list(item, key), 3)
        let style = Self(amplitude: v[0], wavelength: v[1], lineWidth: v[2])
        try style.validate()
        return style
    }

    func validate() throws {
        guard (0.01...100).contains(amplitude), (0.01...10000).contains(wavelength),
              (0.01...100).contains(lineWidth) else { throw PDFUnsupported("wave dimensions") }
    }

    func token() throws -> String {
        try validate()
        return try "[" + [amplitude, wavelength, lineWidth].map { try numberString($0) }.joined(separator: " ") + "]"
    }

    // Both PDF perimeter order and the common paired-edge order occur in imported QuadPoints.
    func path(_ first: Point2D, _ second: Point2D, _ third: Point2D, _ fourth: Point2D,
              remaining: inout Int) throws -> String {
        let paired = PDFMarkupQuad.paired(first, second, third, fourth)
        return try path(from: paired ? third : first, to: paired ? fourth : second,
                        upper: paired ? first : fourth, remaining: &remaining)
    }

    // Work along the lower edge, including slanted and vertical text. Keep round caps inside the quad.
    func path(from a: Point2D, to b: Point2D, upper: Point2D, remaining: inout Int) throws -> String {
        try validate()
        let dx = b.x - a.x, dy = b.y - a.y
        let length = hypot(dx, dy)
        guard length > lineWidth, length < 1e6 else { throw PDFUnsupported("wave length") }
        let x = dx / length, y = dy / length
        let height = (upper.y - a.y) * x - (upper.x - a.x) * y
        guard abs(height) >= lineWidth + 2 * amplitude else { throw PDFUnsupported("wave height") }
        let span = length - lineWidth
        let count = max(1, Int((span / wavelength).rounded())) * 2
        guard count <= remaining else { throw PDFUnsupported("squiggle budget") }
        remaining -= count
        let half = span / Double(count)
        func point(_ t: Double, _ peak: Double = 0) throws -> String {
            let along = lineWidth / 2 + half * t
            let offset = (height < 0 ? -1.0 : 1.0) * (lineWidth / 2 + amplitude + peak)
            let p = Point2D(x: a.x + along * x - offset * y, y: a.y + along * y + offset * x)
            return try pointString(GraphicsCG.point(p))
        }
        var result = try numberString(lineWidth) + " w 1 J 1 j " + point(0) + " m "
        for i in 0..<count {
            if i.isMultiple(of: 256) { try Task.checkCancellation() }
            let peak = (i.isMultiple(of: 2) ? 1.0 : -1.0) * amplitude * 4 / 3
            let t = Double(i)
            result += try point(t + 1 / 3, peak) + " " + point(t + 2 / 3, peak) + " " + point(t + 1) + " c "
        }
        return result
    }
}
