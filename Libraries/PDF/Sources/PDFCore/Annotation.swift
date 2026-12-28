import CoreGraphics
import Foundation
#if os(macOS)
import AppKit
public typealias PDFAnnotationColor = NSColor
#else
import UIKit
public typealias PDFAnnotationColor = UIColor
#endif

public struct PDFAnnotationSubtype: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let link = Self(rawValue: "/Link")
    public static let text = Self(rawValue: "/Text")
    public static let freeText = Self(rawValue: "/FreeText")
    public static let highlight = Self(rawValue: "/Highlight")
    public static let underline = Self(rawValue: "/Underline")
    public static let strikeOut = Self(rawValue: "/StrikeOut")
    public static let squiggly = Self(rawValue: "/Squiggly")
    public static let square = Self(rawValue: "/Square")
    public static let circle = Self(rawValue: "/Circle")
}

public struct PDFAnnotationKey: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let contents = Self(rawValue: "/Contents")
}

public final class PDFAnnotation {
    public fileprivate(set) weak var page: PDFPage?
    public let type: String?
    public var contents: String?
    public var bounds: CGRect
    /// Top left, top right, bottom left, bottom right in annotation-local coordinates.
    public var quadrilateralPoints: [NSValue]?
    fileprivate var originalPoints: [NSValue]?
    fileprivate var originalOpacity: CGFloat?
    fileprivate var borderWidth: CGFloat = 1
    fileprivate var supportsRedraw = true

    fileprivate static func value(_ point: CGPoint) -> NSValue {
        #if os(macOS)
        NSValue(point: point)
        #else
        NSValue(cgPoint: point)
        #endif
    }

    private func markupPoints() throws -> [CGPoint] {
        guard let quadrilateralPoints else {
            return [CGPoint(x: bounds.minX, y: bounds.maxY), CGPoint(x: bounds.maxX, y: bounds.maxY),
                    CGPoint(x: bounds.minX, y: bounds.minY), CGPoint(x: bounds.maxX, y: bounds.minY)]
        }
        guard (4...32768).contains(quadrilateralPoints.count), quadrilateralPoints.count.isMultiple(of: 4)
        else { throw PDFUnsupported("annotation quad count") }
        let encoding = String(cString: Self.value(.zero).objCType)
        return try quadrilateralPoints.map { value in
            guard String(cString: value.objCType) == encoding else { throw PDFUnsupported("annotation point type") }
            #if os(macOS)
            let point = value.pointValue
            #else
            let point = value.cgPointValue
            #endif
            guard point.x.isFinite, point.y.isFinite else { throw PDFUnsupported("annotation point") }
            return CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y)
        }
    }

    public var color: PDFAnnotationColor = .yellow
    fileprivate let navigation = NavigationAction()
    public var action: PDFAction? {
        get { navigation.action }
        set { navigation.action = newValue }
    }
    public var destination: PDFDestination? {
        get { navigation.destination }
        set { navigation.destination = newValue }
    }
    public var url: URL? {
        get { (action as? PDFActionURL)?.url }
        set { action = newValue.map(PDFActionURL.init(url:)) }
    }

    fileprivate let name = UUID().uuidString
    fileprivate var original: (index: Int, bounds: CGRect, contents: String?, color: PDFAnnotationColor)?

    public init(bounds: CGRect, forType subtype: PDFAnnotationSubtype, withProperties properties: [AnyHashable: Any]?) {
        self.bounds = bounds
        type = String(subtype.rawValue.drop(while: { $0 == "/" }))
        contents = (properties?[PDFAnnotationKey.contents] ?? properties?["/Contents"]) as? String
    }

    fileprivate func snapshot(_ number: Int) throws -> PDFSnapshotAnnotation {
        guard let type, !bounds.isEmpty, !bounds.isInfinite,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let components = color.cgColor.converted(to: space, intent: .defaultIntent, options: nil)?.components,
              components.count == 4 else { throw PDFUnsupported("annotation bounds or color") }
        let ink = PDFInkColor(red: components[0], green: components[1], blue: components[2])
        var alpha = components[3]
        let action: PDFPageEdit
        if let style = PDFMarkupStyle(rawValue: type) {
            action = try PDFSnapshotAnnotation.markup(style, points: markupPoints(), color: ink)
            if style == .highlight { alpha *= 0.32 }
        } else {
            switch type {
            case "Text": action = .note(at: CGPoint(x: bounds.midX, y: bounds.midY), text: contents ?? "", color: ink)
            case "FreeText": action = .freeText(in: bounds, text: contents ?? "", size: 12, color: ink)
            case "Square": action = .square(bounds, width: borderWidth, color: ink)
            case "Circle": action = .ellipse(bounds, width: borderWidth, color: ink)
            default: throw PDFUnsupported("annotation subtype")
            }
        }
        if let originalOpacity, components[3] == 1 { alpha = originalOpacity }
        return PDFSnapshotAnnotation(page: number, name: name, bounds: bounds, contents: contents ?? "",
                                     author: "", modified: nil, opacity: alpha, action: action)
    }
}

extension PDFPage {
    private func loadAnnotations() throws -> [PDFAnnotation] {
        guard let dictionary = pageRef?.dictionary, let entries = list(dictionary, "Annots") else { return [] }
        let count = CGPDFArrayGetCount(entries)
        guard count <= 4096 else { throw PDFUnsupported("annotation count") }
        var result = [PDFAnnotation]()
        for i in 0..<count {
            var item: Dict?
            guard CGPDFArrayGetDictionary(entries, i, &item), let item, let kind = name(item, "Subtype") else {
                throw PDFUnsupported("annotation dictionary")
            }
            let r = try numbers(list(item, "Rect"), 4)
            let box = CGRect(x: r[0], y: r[1], width: r[2] - r[0], height: r[3] - r[1]).standardized
            let mark = PDFAnnotation(bounds: box, forType: .init(rawValue: kind), withProperties: nil)
            mark.page = self
            if PDFMarkupStyle(rawValue: kind) != nil, let array = list(item, "QuadPoints") {
                let count = CGPDFArrayGetCount(array)
                if (8...65536).contains(count), count.isMultiple(of: 8), let values = try? numbers(array, count) {
                    mark.quadrilateralPoints = stride(from: 0, to: count, by: 2).map { offset in
                        PDFAnnotation.value(CGPoint(x: values[offset] - box.minX, y: values[offset + 1] - box.minY))
                    }
                    mark.originalPoints = mark.quadrilateralPoints
                }
            }
            mark.supportsRedraw = PDFMarkupStyle(rawValue: kind) != nil || kind == "Square" || kind == "Circle"
            if has(item, "QuadPoints"), mark.originalPoints == nil { mark.supportsRedraw = false }
            if has(item, "CA") {
                var opacity: CGFloat = 0
                if CGPDFDictionaryGetNumber(item, "CA", &opacity), (0...1).contains(opacity) {
                    mark.originalOpacity = opacity
                } else { mark.supportsRedraw = false }
            }
            if kind == "Square" || kind == "Circle" {
                if has(item, "IC") || has(item, "BE") || has(item, "Border") { mark.supportsRedraw = false }
                if let border = dict(item, "BS") {
                    if (name(border, "S") ?? "S") != "S" || has(border, "D") { mark.supportsRedraw = false }
                    if has(border, "W"), !CGPDFDictionaryGetNumber(border, "W", &mark.borderWidth) {
                        mark.supportsRedraw = false
                    }
                } else if has(item, "BS") { mark.supportsRedraw = false }
            }
            mark.contents = PDFCore.string(item, "Contents")
            if let rgb = try? numbers(list(item, "C"), 3) {
                mark.color = PDFAnnotationColor(red: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
            }
            if kind == "Link", let document {
                try mark.navigation.load(reader.target(item), in: document)
            }
            mark.original = (i, box, mark.contents, mark.color)
            result.append(mark)
        }
        return result
    }

    public var annotations: [PDFAnnotation] {
        if marks == nil { marks = try? loadAnnotations() }
        return marks ?? []
    }

    public func annotation(at point: CGPoint) -> PDFAnnotation? {
        annotations.last { $0.bounds.contains(point) }
    }

    public func addAnnotation(_ annotation: PDFAnnotation) {
        guard annotation.page == nil, document?.allowsDocumentChanges == true else { return }
        _ = annotations
        guard marks != nil else { return }
        annotation.page = self
        annotation.original = nil
        marks?.append(annotation)
    }

    public func removeAnnotation(_ annotation: PDFAnnotation) {
        guard annotation.page === self, document?.allowsDocumentChanges == true,
              let i = marks?.firstIndex(where: { $0 === annotation }) else { return }
        if let original = annotation.original { removed.append(original.index) }
        marks?.remove(at: i)
        annotation.page = nil
    }

    func collect(edits: inout [PDFEdit], added: inout [PDFSnapshotAnnotation]) throws {
        for i in removed { edits.append(.init(page: index + 1, action: .remove(index: i))) }
        for mark in marks ?? [] {
            let changedPoints = mark.quadrilateralPoints != mark.originalPoints
            if changedPoints, mark.quadrilateralPoints == nil || PDFMarkupStyle(rawValue: mark.type ?? "") == nil {
                throw PDFUnsupported("missing or non-markup quads")
            }
            if mark.type == "Link" {
                let target = try mark.navigation.value(in: require(document))
                let changed = target != mark.navigation.original
                let original = mark.original
                guard mark.contents == original?.contents, mark.color == (original?.color ?? .yellow) else {
                    throw PDFUnsupported("link appearance or comment")
                }
                if !changed, original?.bounds == mark.bounds { continue }
                let box = mark.bounds.applying(try reader.geometry(index + 1).userToPage)
                var edit: PDFEdit
                if let original {
                    edit = PDFEdit(page: index + 1, action: .reshapeLink(index: original.index, in: box,
                                                                        to: changed ? try require(target).link : nil))
                } else {
                    edit = PDFEdit(page: index + 1, action: .link(in: box, to: try require(target).link))
                }
                edit.landing = target?.point
                edit.zoom = target?.zoom ?? 0
                edits.append(edit)
                continue
            }
            guard mark.action == nil else { throw PDFUnsupported("action on non-link annotation") }
            if let original = mark.original {
                if changedPoints || mark.bounds.size != original.bounds.size || mark.color != original.color {
                    guard mark.supportsRedraw, try reader.geometry(index + 1).userBounds
                        .insetBy(dx: -0.00001, dy: -0.00001).contains(mark.bounds) else {
                        throw PDFUnsupported("unsupported annotation style or bounds")
                    }
                    var edit = PDFEdit(page: index + 1, action: .comment(index: original.index, text: mark.contents ?? ""))
                    edit.redraw = try mark.snapshot(index + 1)
                    edits.append(edit)
                    continue
                }
                var translation: CGSize?
                if original.bounds.origin != mark.bounds.origin {
                    let transform = try reader.geometry(index + 1).userToPage
                    let dx = mark.bounds.minX - original.bounds.minX
                    let dy = mark.bounds.minY - original.bounds.minY
                    translation = CGSize(width: transform.a * dx + transform.c * dy,
                                         height: transform.b * dx + transform.d * dy)
                }
                if original.contents != mark.contents {
                    var edit = PDFEdit(page: index + 1, action: .comment(index: original.index, text: mark.contents ?? ""))
                    edit.commentTranslation = translation
                    edits.append(edit)
                } else if let translation {
                    edits.append(.init(page: index + 1, action: .move(index: original.index, by: translation)))
                }
            } else {
                added.append(try mark.snapshot(index + 1))
            }
        }
    }
}
