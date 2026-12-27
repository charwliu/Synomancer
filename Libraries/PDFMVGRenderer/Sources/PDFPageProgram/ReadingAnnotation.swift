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
}

public struct PDFReadingAnnotation: Sendable, Identifiable {
    package static let editableKinds: Set<String> = [
        "Text", "Highlight", "Underline", "StrikeOut", "Squiggly", "Ink", "Square", "FreeText",
        "Circle", "Line", "PolyLine", "Polygon"
    ]
    package var supportsEditing: Bool { Self.editableKinds.contains(kind) }

    /// Stable only in this document revision and page.
    public let id: Int
    public let kind: String
    public let bounds: CGRect
    public let contents: String?
    public let field: PDFReadingField?
    public let link: PDFReadingLink?
}

func string(_ d: Dict, _ key: String, limit: Int = 1 << 20) -> String? {
    var item: CGPDFStringRef?
    guard CGPDFDictionaryGetString(d, key, &item), let item, CGPDFStringGetLength(item) <= limit,
        let value = CGPDFStringCopyTextString(item)
    else { return nil }
    return value as String
}

private func widget(_ d: Dict) throws -> PDFReadingField {
    var node: Dict? = d
    var seen = Set<Dict>()
    var names = [String]()
    var type: String?
    var value: String?
    var flags: Int?
    while let current = node {
        guard seen.count < 64, seen.insert(current).inserted else { throw PDFUnsupported("field hierarchy") }
        if let part = string(current, "T") { names.append(part) }
        if type == nil { type = name(current, "FT") }
        if flags == nil, has(current, "Ff") {
            var bits: CGPDFInteger = 0
            guard CGPDFDictionaryGetInteger(current, "Ff", &bits), bits >= 0 else {
                throw PDFUnsupported("field flags")
            }
            flags = Int(bits)
        }
        if value == nil, has(current, "V") { value = string(current, "V") ?? name(current, "V") }
        node = dict(current, "Parent")
    }
    let mask = flags ?? 0
    let password = type == "Tx" && mask & (1 << 13) != 0
    return .init(
        name: names.reversed().joined(separator: "."), type: try require(type, "field type"),
        value: password ? nil : value, readOnly: mask & 1 != 0, password: password,
        isCheckbox: type == "Btn" && mask & (32768 | 65536) == 0)
}

extension PDFReadingDocument {
    func target(_ d: Dict) -> PDFReadingLink? {
        let target: List?
        if let action = dict(d, "A") {
            switch name(action, "S") {
            case "URI":
                guard let text = string(action, "URI"), let url = URL(string: text),
                    PDFReadingLink.allowed(url)
                else { return nil }
                return .web(url)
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
        return pageNumbers?[destination].map(PDFReadingLink.page)
    }

    public func annotations(_ number: Int) throws -> [PDFReadingAnnotation] {
        let page = try source(number)
        let geometry = try PageGeometry(page)
        guard let pageDict = page.dictionary, let annotations = list(pageDict, "Annots") else { return [] }
        let count = CGPDFArrayGetCount(annotations)
        guard count <= 4096 else { throw PDFUnsupported("annotation count") }
        var result = [PDFReadingAnnotation]()
        for index in 0..<count {
            try Task.checkCancellation()
            var annotation: Dict?
            guard CGPDFArrayGetDictionary(annotations, index, &annotation), let annotation,
                let kind = name(annotation, "Subtype")
            else { throw PDFUnsupported("annotation") }
            let flags = has(annotation, "F") ? try integer(annotation, "F") : 0
            if flags & 0x22 != 0 { continue }
            let rect = try numbers(list(annotation, "Rect"), 4)
            let bounds = CGRect(x: rect[0], y: rect[1], width: rect[2] - rect[0], height: rect[3] - rect[1])
                .standardized.applying(geometry.userToPage)
            let field = kind == "Widget" ? try widget(annotation) : nil
            result.append(
                .init(
                    id: index, kind: kind, bounds: bounds,
                    contents: field?.password == true ? nil : string(annotation, "Contents"), field: field,
                    link: kind == "Link" ? target(annotation) : nil))
        }
        return result
    }
}
