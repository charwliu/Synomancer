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
            let points = [CGPoint(x: bounds.minX, y: bounds.maxY), CGPoint(x: bounds.maxX, y: bounds.maxY),
                          CGPoint(x: bounds.minX, y: bounds.minY), CGPoint(x: bounds.maxX, y: bounds.minY)]
            action = try PDFSnapshotAnnotation.markup(style, points: points, color: ink)
            if style == .highlight { alpha *= 0.32 }
        } else {
            switch type {
            case "Text": action = .note(at: CGPoint(x: bounds.midX, y: bounds.midY), text: contents ?? "", color: ink)
            case "FreeText": action = .freeText(in: bounds, text: contents ?? "", size: 12, color: ink)
            case "Square": action = .square(bounds, width: 1, color: ink)
            case "Circle": action = .ellipse(bounds, width: 1, color: ink)
            default: throw PDFUnsupported("annotation subtype")
            }
        }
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
            mark.contents = PDFPageProgram.string(item, "Contents")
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
                guard mark.bounds == original.bounds, mark.color == original.color else {
                    throw PDFUnsupported("changing imported annotation bounds or color")
                }
                if original.contents != mark.contents {
                    edits.append(.init(page: index + 1, action: .comment(index: original.index, text: mark.contents ?? "")))
                }
            } else {
                added.append(try mark.snapshot(index + 1))
            }
        }
    }
}
