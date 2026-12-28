import CoreGraphics
import Foundation

/// Actions are inert data. Only an explicit user gesture may follow a link.
public enum PDFReadingLink: Sendable, Equatable {
    case page(Int)
    case web(URL)
}

public struct PDFReadingField: Sendable {
    public let name: String
    public let type: String
    public let value: String?
    public let readOnly: Bool
    public let password: Bool
    public let isCheckbox: Bool
    public let isRadioButton: Bool
    public let isSelected: Bool
    public let allowsDeselect: Bool
}

public struct PDFReadingAnnotation: Sendable, Identifiable {
    static let editableKinds: Set<String> = [
        "Text", "Highlight", "Underline", "StrikeOut", "Squiggly", "Ink", "Square", "FreeText",
        "Circle", "Line", "PolyLine", "Polygon", "Stamp"
    ]
    @_spi(PDFRendering) public var supportsEditing: Bool { !isLocked && Self.editableKinds.contains(kind) }

    /// Stable only in this document revision and page.
    public let id: Int
    public let kind: String
    public let bounds: CGRect
    public let contents: String?
    /// Persistent /NM identity, distinct from the revision-local index.
    public let identifier: String?
    public let author: String?
    public let isLocked: Bool
    /// Parent index in the same revision's /Annots array.
    public let replyTo: Int?
    public let popupBounds: CGRect?
    public let field: PDFReadingField?
    public let link: PDFReadingLink?
    /// Unrotated PDF user coordinates on the destination page.
    public let destinationPoint: CGPoint?
}

func string(_ d: Dict, _ key: String, limit: Int = 1 << 20) -> String? {
    var item: CGPDFStringRef?
    guard CGPDFDictionaryGetString(d, key, &item), let item, CGPDFStringGetLength(item) <= limit,
        let value = CGPDFStringCopyTextString(item)
    else { return nil }
    return value as String
}

/// The dictionaries are borrowed from the current CGPDFDocument only.
struct WidgetInfo {
    let field: PDFReadingField
    let flags: Int
    let hierarchy: [Dict]

    func source(_ key: String, defaults: Dict?) -> Dict? {
        hierarchy.first { has($0, key) } ?? defaults
    }

    init(_ item: Dict) throws {
        var chain = [Dict]()
        var node: Dict? = item
        while let current = node {
            guard chain.count < 64, !chain.contains(current) else { throw PDFUnsupported("field hierarchy") }
            chain.append(current)
            node = try has(current, "Parent") ? require(dict(current, "Parent")) : nil
        }
        hierarchy = chain
        func owner(_ key: String) -> Dict? { chain.first { has($0, key) } }
        let type = try require(owner("FT").flatMap { name($0, "FT") }, "field type")
        var bits: CGPDFInteger = 0
        if let d = owner("Ff") {
            guard CGPDFDictionaryGetInteger(d, "Ff", &bits), bits >= 0 else { throw PDFUnsupported("field flags") }
        }
        flags = Int(bits)
        let password = type == "Tx" && flags & 8192 != 0
        let checkbox = type == "Btn" && flags & (32768 | 65536) == 0
        let radio = type == "Btn" && flags & (32768 | 65536) == 32768
        var value: String?
        if !password {
            if let d = owner("V") {
                if checkbox { value = try require(name(d, "V")) }
                else if type == "Tx" { value = try require(string(d, "V")) }
                else { value = string(d, "V") ?? name(d, "V") }
            } else if checkbox { value = name(item, "AS") }
        }
        let names = chain.reversed().compactMap { string($0, "T") }
        let locked = chain.contains { has($0, "A") || has($0, "AA") }
        let annotationFlags = try has(item, "F") ? integer(item, "F") : 0
        field = .init(name: names.joined(separator: "."), type: type, value: value,
                      readOnly: locked || flags & 1 != 0 || annotationFlags & 0x2e3 != 0,
                      password: password, isCheckbox: checkbox, isRadioButton: radio,
                      isSelected: radio ? (name(item, "AS") ?? "Off") != "Off" : checkbox && (value ?? "Off") != "Off",
                      allowsDeselect: checkbox || (radio && flags & 16384 == 0))
    }
}

typealias ResolvedTarget = (link: PDFReadingLink, point: CGPoint?, zoom: CGFloat)

extension PDFReadingSnapshot {
    func target(_ d: Dict) -> ResolvedTarget? {
        let target: List?
        if let action = dict(d, "A") {
            switch name(action, "S") {
            case "URI":
                guard let text = string(action, "URI"), let url = URL(string: text),
                    PDFReadingLink.allowed(url)
                else { return nil }
                return (.web(url), nil, 0)
            case "GoTo": target = destination(action, "D")
            default: return nil
            }
        } else {
            target = destination(d, "Dest")
        }
        var destination: Dict?
        guard let target, CGPDFArrayGetDictionary(target, 0, &destination), let destination else { return nil }
        if pageNumbers == nil {
            guard count <= 100_000 else { return nil }
            var result = [Dict: Int]()
            for n in 1...count {
                if Task.isCancelled { return nil }
                if let key = document.page(at: n)?.dictionary { result[key] = n }
            }
            pageNumbers = result
        }
        guard let page = pageNumbers?[destination] else { return nil }
        var kind: UnsafePointer<CChar>?
        var zoom: CGFloat = 0
        if CGPDFArrayGetCount(target) >= 5, CGPDFArrayGetName(target, 1, &kind), let kind,
           String(cString: kind) == "XYZ", let value = try? number(target, 4), value > 0 {
            zoom = value
        }
        return (.page(page), landing(target, page: page), zoom)
    }

    private func landing(_ target: List, page: Int) -> CGPoint? {
        var kind: UnsafePointer<CChar>?
        guard CGPDFArrayGetCount(target) >= 3, CGPDFArrayGetName(target, 1, &kind), let kind,
              let geometry = try? geometry(page) else { return nil }
        let bounds = geometry.userBounds
        let origin = CGPoint.zero.applying(geometry.userToPage.inverted())
        let x = try? number(target, 2)
        let y = try? number(target, 3)
        let point: CGPoint
        switch String(cString: kind) {
        case "XYZ":
            guard x != nil || y != nil else { return nil }
            point = CGPoint(x: x ?? origin.x, y: y ?? origin.y)
        case "FitH", "FitBH":
            guard let x else { return nil }
            point = CGPoint(x: origin.x, y: x)
        case "FitV", "FitBV":
            guard let x else { return nil }
            point = CGPoint(x: x, y: origin.y)
        case "FitR":
            guard let x, let y, let right = try? number(target, 4), let top = try? number(target, 5) else { return nil }
            point = CGPoint(x: (x + right) / 2, y: (y + top) / 2)
        default: return nil
        }
        return CGPoint(x: min(bounds.maxX, max(bounds.minX, point.x)), y: min(bounds.maxY, max(bounds.minY, point.y)))
    }

}

extension PDFReadingDocument {
    public func annotations(_ number: Int) throws -> [PDFReadingAnnotation] {
        let page = try source(number)
        let geometry = try PageGeometry(page)
        guard let pageDict = page.dictionary, let annotations = list(pageDict, "Annots") else { return [] }
        let count = CGPDFArrayGetCount(annotations)
        guard count <= 4096 else { throw PDFUnsupported("annotation count") }
        var indices = [Dict: Int]()
        for index in 0..<count {
            var entry: Dict?
            if CGPDFArrayGetDictionary(annotations, index, &entry), let entry { indices[entry] = index }
        }
        var result = [PDFReadingAnnotation]()
        for index in 0..<count {
            try Task.checkCancellation()
            var annotation: Dict?
            guard CGPDFArrayGetDictionary(annotations, index, &annotation), let annotation,
                let kind = name(annotation, "Subtype")
            else { throw PDFUnsupported("annotation") }
            let flags = has(annotation, "F") ? try integer(annotation, "F") : 0
            if kind == "Popup" || flags & 0x22 != 0 { continue }
            let rect = try numbers(list(annotation, "Rect"), 4)
            let bounds = CGRect(x: rect[0], y: rect[1], width: rect[2] - rect[0], height: rect[3] - rect[1])
                .standardized.applying(geometry.userToPage)
            let field = kind == "Widget" ? try WidgetInfo(annotation).field : nil
            var popupBounds: CGRect?
            if let popup = dict(annotation, "Popup"), name(popup, "Subtype") == "Popup",
               dict(popup, "Parent") == annotation, let r = try? numbers(list(popup, "Rect"), 4) {
                popupBounds = CGRect(x: r[0], y: r[1], width: r[2] - r[0], height: r[3] - r[1])
                    .standardized.applying(geometry.userToPage)
            }
            let destination = kind == "Link" ? snapshot.target(annotation) : nil
            result.append(
                .init(
                    id: index, kind: kind, bounds: bounds,
                    contents: field?.password == true ? nil : string(annotation, "Contents"),
                    identifier: string(annotation, "NM", limit: 1024), author: string(annotation, "T", limit: 4096),
                    isLocked: flags & 0x2c0 != 0 || has(annotation, "StateModel") || has(annotation, "StructParent"),
                    replyTo: dict(annotation, "IRT").flatMap { indices[$0] }, popupBounds: popupBounds,
                    field: field,
                    link: destination?.link, destinationPoint: destination?.point))
        }
        return result
    }
}
