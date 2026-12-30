import Foundation
import GraphicsCore

/// Source adapters for clients passing platform coordinates. Edits store only GraphicsCore values.
extension PDFPageEdit {
    @_disfavoredOverload public static func ink(paths: [[CGPoint]], width: Double, color: PDFInkColor) -> Self {
        .ink(paths: paths.map { $0.map(Point2D.init) }, width: width, color: color)
    }
    @_disfavoredOverload public static func square(_ rect: CGRect, width: Double, color: PDFInkColor) -> Self {
        .square(Rect2D(rect), width: width, color: color)
    }
    @_disfavoredOverload public static func ellipse(_ rect: CGRect, width: Double, color: PDFInkColor) -> Self {
        .ellipse(Rect2D(rect), width: width, color: color)
    }
    @_disfavoredOverload public static func line(from: CGPoint, to: CGPoint, arrow: Bool, width: Double, color: PDFInkColor) -> Self {
        .line(from: Point2D(from), to: Point2D(to), arrow: arrow, width: width, color: color)
    }
    @_disfavoredOverload public static func polyline(points: [CGPoint], closed: Bool, width: Double, color: PDFInkColor) -> Self {
        .polyline(points: points.map(Point2D.init), closed: closed, width: width, color: color)
    }
    @_disfavoredOverload public static func note(at: CGPoint, text: String, color: PDFInkColor) -> Self {
        .note(at: Point2D(at), text: text, color: color)
    }
    @_disfavoredOverload public static func vectorStamp(in rect: CGRect, stamp: PDFVectorStamp) -> Self {
        .vectorStamp(in: Rect2D(rect), stamp: stamp)
    }
    @_disfavoredOverload public static func imageStamp(in rect: CGRect, image: PDFStampImage, signature: Bool, rotation: Int) -> Self {
        .imageStamp(in: Rect2D(rect), image: image, signature: signature, rotation: rotation)
    }
    @_disfavoredOverload public static func styledText(in rect: CGRect, text: String, style: PDFTextBoxStyle) -> Self {
        .styledText(in: Rect2D(rect), text: text, style: style)
    }
    @_disfavoredOverload public static func freeText(in rect: CGRect, text: String, size: Double, color: PDFInkColor) -> Self {
        .freeText(in: Rect2D(rect), text: text, size: size, color: color)
    }
    @_disfavoredOverload public static func link(in rect: CGRect, to: PDFReadingLink) -> Self {
        .link(in: Rect2D(rect), to: to)
    }
    @_disfavoredOverload public static func reshapeLink(index: Int, in rect: CGRect, to: PDFReadingLink?) -> Self {
        .reshapeLink(index: index, in: Rect2D(rect), to: to)
    }
    @_disfavoredOverload public static func move(index: Int, by: CGSize) -> Self {
        .move(index: index, by: Size2D(by))
    }
}

func pointString(_ p: CGPoint) throws -> String { try pointString(Point2D(p)) }
func ellipsePath(_ bounds: CGRect) throws -> String { try ellipsePath(Rect2D(bounds)) }
@_spi(PDFRendering) public func arrowWings(from start: CGPoint, to end: CGPoint, width: Double) -> [CGPoint] {
    arrowWings(from: Point2D(start), to: Point2D(end), width: width).map(\.platform)
}

extension PDFEditingDocument {
    @_disfavoredOverload
    public static func editingLinks(_ data: Data, regions: [(page: Int, bounds: CGRect)],
                                    target: PDFReadingLink?, replacing: (page: Int, bounds: CGRect, occurrence: Int)?,
                                    preserveDestination: Bool = false) throws -> Data {
        try editingLinks(data, regions: regions.map { ($0.page, Rect2D($0.bounds)) }, target: target,
                         replacing: replacing.map { ($0.page, Rect2D($0.bounds), $0.occurrence) },
                         preserveDestination: preserveDestination)
    }
}
