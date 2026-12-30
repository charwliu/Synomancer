import CoreGraphics
import Foundation
import PDFCatalogCore
import struct GraphicsCore.Point2D

public typealias PDFAnnotationReview = PDFCatalogAnnotation.Review
public typealias PDFReviewState = PDFAnnotationReview.State

/// Actions are inert data. Only an explicit user gesture may follow a link.
public enum PDFReadingLink: Sendable, Equatable {
    case page(Int)
    case web(URL)
}

public struct PDFChoiceField: Sendable, Equatable {
    public struct Option: Sendable, Equatable {
        public let value: String
        public let label: String
        let explicitExport: Bool
    }
    public let options: [Option]
    public let isCombo: Bool
    public let isEditable: Bool
    public let allowsMultiple: Bool
    public private(set) var indices: [Int]
    public private(set) var customText: String?
    private(set) var top: Int
    public var labels: [String] { customText.map { [$0] } ?? indices.map { options[$0].label } }
    var values: [String] { customText.map { [$0] } ?? indices.map { options[$0].value } }

    init(flags: Int, valueKey: String = "V", owner: (String) -> Dict?) throws {
        try self.init(flags: flags, valueKey: valueKey, field: { owner($0).map(FieldNode.borrowed) })
    }

    init(flags: Int, valueKey: String, field owner: (String) -> FieldNode?) throws {
        isCombo = flags & 131072 != 0
        isEditable = isCombo && flags & 262144 != 0
        allowsMultiple = flags & 2097152 != 0
        guard !isCombo || !allowsMultiple else { throw PDFUnsupported("multi-select combo") }
        var budget = 1 << 20
        func text(_ items: FieldList, _ i: Int) throws -> String {
            try items.text(i, budget: &budget)
        }
        var entries = [Option]()
        if let source = owner("Opt") {
            let items = try require(source.array("Opt"))
            guard items.count <= 4096 else { throw PDFUnsupported("choice count") }
            for i in 0..<items.count {
                if let pair = items.array(i) {
                    guard pair.count == 2 else { throw PDFUnsupported("choice pair") }
                    entries.append(try Option(value: text(pair, 0), label: text(pair, 1), explicitExport: true))
                } else {
                    let title = try text(items, i)
                    entries.append(Option(value: title, label: title, explicitExport: false))
                }
            }
        }
        options = entries
        top = try owner("TI").map { try $0.unsigned("TI") } ?? 0
        guard top == 0 || entries.indices.contains(top) else { throw PDFUnsupported("choice top index") }
        var current = [String]()
        if let source = owner(valueKey) {
            if let items = source.array(valueKey) {
                guard items.count <= entries.count else { throw PDFUnsupported("choice values") }
                current = try (0..<items.count).map { try text(items, $0) }
            } else { current = [try require(source.text(valueKey, limit: 8192))] }
        }
        indices = []
        if valueKey == "V", let source = owner("I") {
            let items = try require(source.array("I"))
            guard items.count <= entries.count else { throw PDFUnsupported("choice indices") }
            for i in 0..<items.count {
                guard let index = items.index(i), entries.indices.contains(index),
                      index > (indices.last ?? -1) else { throw PDFUnsupported("choice index") }
                indices.append(index)
            }
            guard current.isEmpty || current == indices.map({ entries[$0].value }) else {
                throw PDFUnsupported("inconsistent choice values")
            }
        } else {
            var used = Set<Int>()
            for value in current {
                if let i = entries.indices.first(where: { !used.contains($0) && entries[$0].value == value }) {
                    indices.append(i)
                    used.insert(i)
                } else if isEditable && current.count == 1 { customText = value }
                else if !value.isEmpty { throw PDFUnsupported("unknown choice value") }
            }
            indices.sort()
        }
        guard allowsMultiple || indices.count <= 1 else { throw PDFUnsupported("multiple choices") }
    }

    func updating(_ selected: [Int]?, text: String?) throws -> Self {
        var result = self
        if let selected {
            guard selected.count <= options.count, allowsMultiple || selected.count <= 1,
                  Set(selected).count == selected.count, selected.allSatisfy(options.indices.contains)
            else { throw PDFUnsupported("invalid choice selection") }
            result.indices = selected.sorted()
            result.customText = nil
        } else {
            guard isEditable, let text, text.utf8.count <= 8192, !text.contains("\u{0}"),
                  !text.contains(where: \.isNewline) else { throw PDFUnsupported("custom choice text") }
            result.indices = []
            result.customText = text
        }
        result.top = isCombo ? 0 : (result.indices.first ?? 0)
        return result
    }
}

public struct PDFReadingField: Sendable {
    public let name: String
    public let type: String
    public let value: String?
    public let readOnly: Bool
    public let password: Bool
    public let choice: PDFChoiceField?
    public let isCheckbox: Bool
    public let isRadioButton: Bool
    public let isSelected: Bool
    public let allowsDeselect: Bool
}

public struct PDFReadingAnnotation: Sendable, Identifiable {
    static let editableKinds: Set<String> = [
        "Text", "Highlight", "Underline", "StrikeOut", "Squiggly", "Redact", "Ink", "Square", "FreeText",
        "Circle", "Line", "PolyLine", "Polygon", "Stamp"
    ]
    @_spi(PDFRendering) public var supportsEditing: Bool { !isLocked && Self.editableKinds.contains(kind) }

    /// Stable only in this document revision and page.
    public let id: Int
    public let kind: String
    public let annotationColor: PDFInkColor?
    public let annotationOpacity: Double?
    public let annotationStroke: PDFAnnotationStroke?
    public let penStyle: PDFPenStyle?
    public let hasCustomAppearance: Bool
    @_spi(PDFRendering) public let textFrame: CGRect?
    @_spi(PDFRendering) public let textStyle: PDFTextBoxStyle?
    @_spi(PDFRendering) public let taperedInk: Bool
    @_spi(PDFRendering) public let signaturePaths: [[CGPoint]]
    @_spi(PDFRendering) public let isHandwrittenSignature: Bool
    @_spi(PDFRendering) public let stampName: String?
    /// Visible page coordinates after applying the crop and rotation.
    public let markupQuadrilaterals: [PDFMarkupQuad]
    @_spi(PDFRendering) public var markupRegions: [CGRect] {
        markupQuadrilaterals.map { region in
            let b = region.bounds
            return CGRect(x: b.origin.x, y: b.origin.y, width: b.size.width, height: b.size.height)
        }
    }
    @_spi(PDFRendering) public let hasStampAppearance: Bool
    @_spi(PDFRendering) public let stampRotation: Int?
    @_spi(PDFRendering) public let stampColor: PDFInkColor?
    /// Line endpoints, original polygon vertices or opposing shape corners in page space.
    @_spi(PDFRendering) public let shapePoints: [CGPoint]
    public let interiorColor: PDFInkColor?
    public let interiorOpacity: Double?
    @_spi(PDFRendering) public let noteSize: Int?
    @_spi(PDFRendering) public let noteStyle: Int?
    public let noteIcon: PDFTextAnnotationIconType?
    public let bounds: CGRect
    public let contents: String?
    /// Persistent /NM identity, distinct from the revision-local index.
    public let identifier: String?
    public let author: String?
    @_spi(PDFRendering) public let modificationDate: Date?
    public let isLocked: Bool
    /// Parent index in the same revision's /Annots array.
    public let replyTo: Int?
    public let reviewHistory: [PDFAnnotationReview]
    public var review: PDFAnnotationReview? { reviewHistory.last }
    public let popupBounds: CGRect?
    public let popupIsOpen: Bool
    public let field: PDFReadingField?
    public let link: PDFReadingLink?
    /// Unrotated PDF user coordinates on the destination page.
    public let destinationPoint: CGPoint?
}

func annotationDate(_ annotation: Dict, _ key: String) -> Date? {
    var value: CGPDFStringRef?
    guard CGPDFDictionaryGetString(annotation, key, &value), let value,
          CGPDFStringGetLength(value) <= 128 else { return nil }
    return CGPDFStringCopyDate(value) as Date?
}

func string(_ d: Dict, _ key: String, limit: Int = 1 << 20) -> String? {
    var item: CGPDFStringRef?
    guard CGPDFDictionaryGetString(d, key, &item), let item, CGPDFStringGetLength(item) <= limit,
        let value = CGPDFStringCopyTextString(item)
    else { return nil }
    return value as String
}

struct WidgetInfo {
    let metadataReadOnly: Bool
    let field: PDFReadingField
    let flags: Int
    let hierarchy: [ResourceDict]
    let maximumLength: Int
    let defaultString: String?

    func source(_ key: String, defaults: ResourceDict?) -> ResourceDict? {
        hierarchy.first { has($0, key) } ?? defaults
    }

    init(_ item: Dict) throws { try self.init(.borrowed(item)) }

    init(_ item: ResourceDict) throws {
        var chain = [ResourceDict]()
        var node: ResourceDict? = item
        while let current = node {
            guard chain.count < 64, !chain.contains(current) else { throw PDFUnsupported("field hierarchy") }
            chain.append(current)
            node = try has(current, "Parent") ? require(dict(current, "Parent")) : nil
        }
        try self.init(chain: chain.map {
            switch $0 {
            case .stored(let node): FieldNode.native(node)
            case .borrowed(let d): FieldNode.borrowed(d)
            }
        }, hierarchy: chain)
    }

    init(chain: [FieldNode], hierarchy: [ResourceDict] = []) throws {
        self.hierarchy = hierarchy
        let item = try require(chain.first, "field")
        func owner(_ key: String) -> FieldNode? { chain.first { $0.contains(key) } }
        let type = try require(owner("FT")?.token("FT"), "field type")
        flags = try owner("Ff")?.unsigned("Ff", limit: Int.max) ?? 0
        let password = type == "Tx" && flags & 8192 != 0
        maximumLength = (try? owner("MaxLen")?.unsigned("MaxLen")) ?? 0
        let fallback = password ? nil : owner("DV")
        defaultString = fallback?.text("DV") ?? fallback?.token("DV")
        let checkbox = type == "Btn" && flags & (32768 | 65536) == 0
        let radio = type == "Btn" && flags & (32768 | 65536) == 32768
        var value: String?
        if !password {
            if let d = owner("V") {
                if checkbox {
                    // Legacy PDFKit checkboxes can store a string instead of a name and omit /AS.
                    value = try require(d.token("V") ?? d.text("V", limit: 4096))
                } else if type == "Tx" { value = try require(d.text("V")) }
                else { value = d.text("V") ?? d.token("V") }
            } else if checkbox { value = item.token("AS") }
        }
        let choice = type == "Ch" ? try? PDFChoiceField(flags: flags, valueKey: "V", field: owner) : nil
        if let choice { value = choice.values.first }
        let names = chain.reversed().compactMap { $0.text("T") }
        let pushButton = type == "Btn" && flags & 65536 != 0
        let locked = chain.enumerated().contains { index, node in
            node.contains("AA") || (node.contains("A") && !(index == 0 && pushButton && node.safeButton))
        }
        let annotationFlags = try item.contains("F") ? item.unsigned("F") : 0
        metadataReadOnly = locked || flags & 1 != 0 || annotationFlags & 0x2c3 != 0
        field = .init(name: names.joined(separator: "."), type: type, value: value,
                      readOnly: metadataReadOnly || annotationFlags & 32 != 0,
                      password: password, choice: choice, isCheckbox: checkbox, isRadioButton: radio,
                      isSelected: radio ? (item.token("AS") ?? "Off") != "Off" : checkbox && (value ?? "Off") != "Off",
                      allowsDeselect: checkbox || (radio && flags & 16384 == 0))
    }
}

// Reading snapshots need a concrete, clipped landing. The Swift destination
// also needs the original XYZ operands, including individually omitted axes.
typealias ResolvedTarget = (link: PDFReadingLink, point: CGPoint?, zoom: CGFloat, xyz: Point2D?)

extension PDFReadingSnapshot {
    func target(_ d: Dict) -> ResolvedTarget? {
        let target: List?
        if let action = dict(d, "A") {
            switch name(action, "S") {
            case "URI":
                guard let text = string(action, "URI"), let url = URL(string: text),
                    PDFReadingLink.allowed(url)
                else { return nil }
                return (.web(url), nil, 0, nil)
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
                if let key = document?.page(at: n)?.dictionary { result[key] = n }
            }
            pageNumbers = result
        }
        guard let page = pageNumbers?[destination] else { return nil }
        var kind: UnsafePointer<CChar>?
        var zoom = kPDFDestinationUnspecifiedValue
        var xyz: Point2D?
        if CGPDFArrayGetCount(target) >= 5, CGPDFArrayGetName(target, 1, &kind), let kind,
           String(cString: kind) == "XYZ" {
            xyz = try? Point2D(x: destinationCoordinate(target, 2), y: destinationCoordinate(target, 3))
            if let value = try? number(target, 4), value >= 0 { zoom = value }
        }
        return (.page(page), landing(target, page: page), zoom, xyz)
    }

    private func landing(_ target: List, page: Int) -> CGPoint? {
        var kind: UnsafePointer<CChar>?
        guard CGPDFArrayGetCount(target) >= 3, CGPDFArrayGetName(target, 1, &kind), let kind,
              let geometry = try? geometry(page) else { return nil }
        return Self.landing(String(cString: kind), geometry: geometry) { try? number(target, $0) }
    }

    static func landing(_ kind: String, geometry: PageGeometry, operand: (Int) -> Double?) -> CGPoint? {
        let bounds = geometry.userBounds
        let origin = CGPoint.zero.applying(geometry.userToPage.inverted())
        let x = operand(2)
        let y = operand(3)
        let point: CGPoint
        switch kind {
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
            guard let x, let y, let right = operand(4), let top = operand(5) else { return nil }
            point = CGPoint(x: (x + right) / 2, y: (y + top) / 2)
        default: return nil
        }
        return CGPoint(x: min(bounds.maxX, max(bounds.minX, point.x)), y: min(bounds.maxY, max(bounds.minY, point.y)))
    }

}

extension PDFReadingDocument {
    public func annotations(_ number: Int) throws -> [PDFReadingAnnotation] {
        try annotations(number, displayWidth: nil)
    }

    @_spi(PDFRendering) public func annotations(_ number: Int, displayWidth: CGFloat?) throws -> [PDFReadingAnnotation] {
        let native = snapshot.documentRef?.page(at: number)
        if let native, let marks = try native.readAnnotations() { return marks }
        let page = try source(number)
        let geometry = try geometry(number)
        guard let pageDict = page.dictionary, let annotations = list(pageDict, "Annots") else { return [] }
        let count = CGPDFArrayGetCount(annotations)
        guard count <= 4096 else { throw PDFUnsupported("annotation count") }
        let layers = PageLayers(page, displayZoom: displayWidth.map { $0 / geometry.size.width })
        var indices = [Dict: Int]()
        for index in 0..<count {
            var entry: Dict?
            if CGPDFArrayGetDictionary(annotations, index, &entry), let entry { indices[entry] = index }
        }
        let reviews = PDFCatalogAnnotation.reviewHistory(in: pageDict)
        var result = [PDFReadingAnnotation]()
        for index in 0..<count {
            try Task.checkCancellation()
            var annotation: Dict?
            guard CGPDFArrayGetDictionary(annotations, index, &annotation), let annotation,
                let kind = name(annotation, "Subtype")
            else { throw PDFUnsupported("annotation") }
            let flags = has(annotation, "F") ? try integer(annotation, "F") : 0
            if kind == "Popup" || flags & 0x22 != 0 { continue }
            guard try layers.allows(annotation) else { continue }
            let rect = try numbers(list(annotation, "Rect"), 4)
            let bounds = CGRect(x: rect[0], y: rect[1], width: rect[2] - rect[0], height: rect[3] - rect[1])
                .standardized.applying(geometry.userToPage)
            let record = native?.dictionary["Annots"]?[index]
            if let record, record["Subtype"]?.name != kind { throw PDFUnsupported("annotation subtype mismatch") }
            let field = kind == "Widget" ? try (record?.field() ?? WidgetInfo(annotation).field) : nil
            var popupBounds: CGRect?
            var popupOpen: CGPDFBoolean = 0
            if let popup = dict(annotation, "Popup"), name(popup, "Subtype") == "Popup",
               dict(popup, "Parent") == annotation, try layers.allows(popup), let r = try? numbers(list(popup, "Rect"), 4) {
                CGPDFDictionaryGetBoolean(popup, "Open", &popupOpen)
                popupBounds = CGRect(x: r[0], y: r[1], width: r[2] - r[0], height: r[3] - r[1])
                    .standardized.applying(geometry.userToPage)
            }
            let destination = kind == "Link" ? snapshot.target(annotation) : nil
            func opacity(_ key: String, default fallback: Double) -> Double? {
                guard has(annotation, key) else { return fallback }
                var value: CGFloat = 0
                guard CGPDFDictionaryGetNumber(annotation, key, &value), (0...1).contains(value) else { return nil }
                return value
            }
            let ink: PDFInkColor?
            let validBorder = !has(annotation, "BE") || (try? PDFAnnotationStroke.read(annotation, kind: kind)) != nil
            var brush = kind == "Ink" ? try? PDFPenStyle.read(annotation, width: 1) : nil
            let editableInk = kind != "Ink" || brush != nil
            let custom = has(annotation, "SynomancerAppearance")
            if !custom, editableInk, validBorder, PDFInkColor.supportsColor(kind), !["AS", "Rotate", "RC", "A", "AA", "Path", "Measure", "BM", "LL", "Cap"]
                .contains(where: { has(annotation, $0) }) {
                if has(annotation, "C") {
                    if PDFAnnotationStroke.isClosed(kind), let values = list(annotation, "C"), CGPDFArrayGetCount(values) == 0 {
                        ink = .defaultInk(kind)
                    } else {
                        ink = try? PDFInkColor.read(annotation, key: "C")
                    }
                } else {
                    ink = .defaultInk(kind)
                }
            } else { ink = nil }
            let stroke = ink != nil && PDFAnnotationStroke.supports(kind)
                ? try? PDFAnnotationStroke.read(annotation, kind: kind) : nil
            if let stroke { brush?.width = Double(stroke.width) } else { brush = nil }
            func editablePoints() throws -> [CGPoint] {
                guard let stroke else { return [] }
                if kind == "Square" || kind == "Circle" {
                    let offsets = try has(annotation, "RD") ? numbers(list(annotation, "RD"), 4)
                        : Array(repeating: Double(stroke.width / 2), count: 4)
                    let inner = CGRect(x: min(rect[0], rect[2]) + offsets[0], y: min(rect[1], rect[3]) + offsets[1],
                                       width: abs(rect[2] - rect[0]) - offsets[0] - offsets[2],
                                       height: abs(rect[3] - rect[1]) - offsets[1] - offsets[3])
                    guard inner.size.width > 0, inner.size.height > 0 else { return [] }
                    let box = inner.applying(geometry.userToPage)
                    return [box.origin, CGPoint(x: box.maxX, y: box.maxY)]
                }
                guard ["Line", "Polygon", "PolyLine"].contains(kind),
                      let values = list(annotation, kind == "Line" ? "L" : "Vertices") else { return [] }
                let count = CGPDFArrayGetCount(values)
                guard count.isMultiple(of: 2), (4...16384).contains(count), kind != "Line" || count == 4 else { return [] }
                let coordinates = try numbers(values, count)
                return stride(from: 0, to: count, by: 2).map {
                    CGPoint(x: coordinates[$0], y: coordinates[$0 + 1]).applying(geometry.userToPage)
                }
            }
            let signature = isSignatureAnnotation(annotation)
            let signatureInk = kind == "Ink" && signature
            func signaturePaths() throws -> [[CGPoint]] {
                guard signatureInk, let strokes = list(annotation, "InkList") else { return [] }
                var budget = 131072
                let count = CGPDFArrayGetCount(strokes)
                guard count <= 4096 else { throw PDFUnsupported("signature strokes") }
                return try (0..<count).map { index in
                    var path: List?
                    guard CGPDFArrayGetArray(strokes, index, &path), let path else { throw PDFUnsupported("signature") }
                    let n = CGPDFArrayGetCount(path)
                    guard n.isMultiple(of: 2), n <= budget else { throw PDFUnsupported("signature points") }
                    budget -= n
                    let coordinates = try numbers(path, n)
                    return stride(from: 0, to: n, by: 2).map {
                        CGPoint(x: coordinates[$0], y: coordinates[$0 + 1]).applying(geometry.userToPage)
                    }
                }
            }
            let alpha = ink == nil ? nil : opacity("CA", default: kind == "Highlight" ? 0.32 : 1)
            let fill = PDFInteriorEdit.supported(kind) ? try? PDFInkColor.read(annotation, key: "IC") : nil
            let fillAlpha = fill == nil ? nil : opacity("ca", default: alpha ?? 1)
            let styled = kind == "FreeText"
                ? try? StyledText.read(annotation, pageMap: geometry.userToPage) : nil
            result.append(
                .init(
                    id: index, kind: kind,
                    annotationColor: ink, annotationOpacity: alpha, annotationStroke: stroke, penStyle: brush,
                    hasCustomAppearance: custom, textFrame: styled?.0, textStyle: styled?.1,
                    taperedInk: brush?.tip == .fountain,
                    signaturePaths: (try? signaturePaths()) ?? [],
                    isHandwrittenSignature: signature,
                    stampName: kind == "Stamp" ? name(annotation, "Name") :
                        (signatureInk ? "Signature" : nil),
                    markupQuadrilaterals: PDFMarkupStyle(rawValue: kind) == nil ? [] : markupQuads(annotation, geometry: geometry),
                    hasStampAppearance: kind == "Stamp" && dict(annotation, "AP").flatMap { stream($0, "N") } != nil,
                    stampRotation: try? integer(annotation, "SynomancerDesignRotation"),
                    stampColor: !custom && kind == "Stamp" ? try? PDFInkColor.read(annotation, key: "C") : nil,
                    shapePoints: (try? editablePoints()) ?? [],
                    interiorColor: fill, interiorOpacity: fillAlpha,
                    noteSize: try? integer(annotation, "SynomancerNoteSize"),
                    noteStyle: try? integer(annotation, "SynomancerNoteStyle"),
                    noteIcon: kind == "Text" ? PDFTextAnnotationIconType(name: name(annotation, "Name") ?? "Note") : nil,
                    bounds: bounds,
                    contents: field?.password == true ? nil : string(annotation, "Contents"),
                    identifier: string(annotation, "NM", limit: 1024), author: string(annotation, "T", limit: 4096),
                    modificationDate: annotationDate(annotation, "M") ?? annotationDate(annotation, "CreationDate"),
                    isLocked: flags & 0x2c0 != 0 || has(annotation, "StateModel") || has(annotation, "StructParent"),
                    replyTo: dict(annotation, "IRT").flatMap { indices[$0] }, reviewHistory: reviews[index] ?? [],
                    popupBounds: popupBounds, popupIsOpen: popupOpen != 0,
                    field: field,
                    link: destination?.link, destinationPoint: destination?.point))
        }
        return result
    }
}

extension PDFReadingDocument {
    /// Decode only an explicitly selected authoring image, never all stamps during hit testing.
    @_spi(PDFRendering) public func stampImage(page number: Int, index: Int) throws -> CGImage? {
        let page = try source(number)
        guard let data = try StampSamples.read(page: page, index: index) else { return nil }
        let (width, height, rgb, mask) = (data.width, data.height, data.rgb, data.mask)
        let count = width * height
        var rgba = [UInt8](repeating: 255, count: count * 4)
        for i in 0..<count {
            if i.isMultiple(of: 16384) { try Task.checkCancellation() }
            for c in 0..<3 { rgba[4 * i + c] = rgb[3 * i + c] }
            rgba[4 * i + 3] = mask?[i] ?? 255
        }
        let provider = try require(CGDataProvider(data: Data(rgba) as CFData))
        return try require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider,
            decode: nil, shouldInterpolate: true, intent: .defaultIntent))
    }
}

struct StampSamples {
    let width, height: Int
    let rgb: [UInt8]
    let mask: [UInt8]?

    static func read(page: CGPDFPage, index: Int) throws -> Self? {
        var entry: Dict?
        guard let dictionary = page.dictionary, let items = list(dictionary, "Annots"),
              (0..<CGPDFArrayGetCount(items)).contains(index), CGPDFArrayGetDictionary(items, index, &entry),
              let entry, name(entry, "Subtype") == "Stamp", let ap = dict(entry, "SynomancerBaseAppearance") ?? dict(entry, "AP"),
              let form = stream(ap, "N"), let fields = CGPDFStreamGetDictionary(form),
              let resources = dict(fields, "Resources"), let objects = dict(resources, "XObject"),
              let image = stream(objects, "StampImage"), let spec = CGPDFStreamGetDictionary(image) else { return nil }
        let width = try integer(spec, "Width"), height = try integer(spec, "Height")
        guard (1...4096).contains(width), (1...4096).contains(height), width * height <= 4_194_304,
              name(spec, "ColorSpace") == "DeviceRGB", try integer(spec, "BitsPerComponent") == 8 else {
            throw PDFUnsupported("stamp image")
        }
        let rgb = [UInt8](try decoded(image))
        let mask = try stream(spec, "SMask").map { [UInt8](try decoded($0)) }
        let count = width * height
        guard rgb.count == count * 3, mask == nil || mask?.count == count else { throw PDFUnsupported("stamp samples") }
        return Self(width: width, height: height, rgb: rgb, mask: mask)
    }
}

// Keep the stored subtype and /Name intact. PDF Expert and the classic
// reader also encode handwritten signatures as ordinary rubber stamps.
func isSignatureAnnotation(_ item: Dict) -> Bool {
    guard let kind = name(item, "Subtype"), kind == "Stamp" || kind == "Ink" else { return false }
    func marked(_ key: String) -> Bool {
        var type: CGPDFReal = 0
        return CGPDFDictionaryGetNumber(item, key, &type) && type == 1
    }
    if marked("SynoSignType") || marked("SignType") { return true }
    if kind == "Ink" { return marked("SynomancerSignature") }
    return name(item, "Name") == "Signature" || marked("ReaddleSignType")
}
