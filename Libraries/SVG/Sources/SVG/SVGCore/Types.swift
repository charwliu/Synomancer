import Foundation
import GraphicsCore
import CSS

public enum SVGError: Error {
    case invalidDocument, invalidGeometry, forbiddenResource, cyclicReference
    case missingResource(String), unsupported(String), limitExceeded
}
public struct SVGResource: Sendable {
    public let bytes: Data
    public let revision: String
    public init(bytes: Data, revision: String) { self.bytes = bytes; self.revision = revision }
}
public struct SVGLimits: Sendable {
    let inputBytes, depth, visits, decodedPixels, surfaceBytes: Int

    public init(inputBytes: Int = 16777216, depth: Int = 96, visits: Int = 100000,
        decodedPixels: Int = 16777216, surfaceBytes: Int = 67108864) throws {
        guard inputBytes > 0, (1...256).contains(depth), visits > 0, decodedPixels >= 0, surfaceBytes >= 0
        else { throw SVGError.limitExceeded }
        self.inputBytes = inputBytes
        self.depth = depth
        self.visits = visits
        self.decodedPixels = decodedPixels
        self.surfaceBytes = surfaceBytes
    }
}
public struct SVGReference: Sendable {
    public let base, reference: String
}
public protocol SVGTextProvider: Sendable {
    func layout(_ request: SVGTextRequest) throws -> SVGTextLayout
}
public struct SVGTextLayout: Sendable {
    var next: Point2D?
    public let text: TextSnapshot
    public let geometry: any TextGeometry
    public init(text: TextSnapshot, geometry: any TextGeometry) throws {
        let other = geometry.mapping
        guard let mapping = text.mapping, mapping.coverage == other.coverage,
              mapping.clusters.elementsEqual(other.clusters, by: {
                  $0.source == $1.source && $0.runIndex == $1.runIndex && $0.glyphRange == $1.glyphRange
              }), mapping.carets.elementsEqual(other.carets, by: {
                  $0.point == $1.point && $0.affinity == $1.affinity && $0.position == $1.position
              }), mapping.runs.elementsEqual(other.runs, by: { a, b in
                  a.font == b.font && a.fontSize == b.fontSize && a.orientation == b.orientation &&
                  a.runToUser == b.runToUser && a.glyphs.elementsEqual(b.glyphs, by: {
                      $0.id == $1.id && $0.position == $1.position && $0.advance == $1.advance && $0.transform == $1.transform
                  })
              }) else { throw SVGError.invalidGeometry }
        self.text = text
        self.geometry = geometry
    }
}
public enum SVGTextAnchor: Sendable { case start, middle, end }
public struct SVGTextPlacement: Sendable {
    public let point: GraphicsCore.TextRange
    public let x, y, dx, dy, radians: Double?
}
public struct SVGTextRequest: Sendable {
    package let font: FontRequest
    public let input: GraphicsCore.TextRange
    public let style: CSSComputedStyle
    public let positions: [SVGTextPlacement]
    public let baseline: Double
    public let anchor: SVGTextAnchor
    public let path: PathMeasure?
    public let startOffset: Double
}
public struct SVGInstance: Hashable, Sendable {
    public let source, node: String
    public let useChain: [String]
}
public struct SVGHit: Sendable {
    public let instance: SVGInstance
    public let link: String?
    public let text: TextHit?
}
public struct SVGAccessibleNode: Sendable {
    public let instance: SVGInstance
    public let label, role: String
    public let bounds: Rect2D
}
public enum SVGFilter: Sendable {
    case blur(x: Double, y: Double)
    case offset(Point2D)
    case colorMatrix([Double])
    case blend(input: Int, mode: String)
}
public enum SVGMaskMode: Sendable { case alpha, luminance }
public struct SVGGroup: Sendable {
    public let opacity: Double
    public let clip, mask: SVGInstance?
    public let maskMode: SVGMaskMode
    public let filters: [SVGFilter]
    public let region: Rect2D
}
public enum SVGCommand: Sendable {
    case push(SVGInstance, Affine2D), pop
    case beginGroup(SVGGroup), endGroup
    case path([PathElement2D], paint: Paint, nonScalingStroke: Bool)
    case pattern([PathElement2D], rule: FillRule, content: SVGInstance, tile: Rect2D, toUser: Affine2D)
    case glyphs(SVGTextLayout, paint: Paint)
    case image(ImageID, frame: Rect2D)
}
