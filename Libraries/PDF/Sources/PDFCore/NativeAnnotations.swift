import Foundation
import PDFObjectStore

extension PDFObjectRef {
    func coordinates(_ key: String, count: Int) throws -> [Double] {
        guard let array = self[key], array.value.array?.count == count else { throw PDFUnsupported(key) }
        return try (0..<count).map { i in
            guard let number = array[i]?.number, abs(number) < 1e8 else { throw PDFUnsupported(key) }
            return number
        }
    }

    @_spi(PDFRendering) public func date(_ key: String) -> Date? {
        guard let data = try? self[key]?.stringBytes(limit: 514), data.count <= 128 else { return nil }
        return PDFInfo.date(String(decoding: data, as: UTF8.self))
    }

    var modified: Date? { date("M") ?? date("CreationDate") }

    func bounds(in geometry: PageGeometry) throws -> CGRect {
        let r = try coordinates("Rect", count: 4)
        return CGRect(x: r[0], y: r[1], width: r[2] - r[0], height: r[3] - r[1])
            .standardized.applying(geometry.userToPage)
    }
}

extension PDFPageRef {
    // Leave appearance-specific properties and layer visibility to the resource
    // reader. Never combine array offsets from two differently resolved trees.
    func readAnnotations() throws -> [PDFReadingAnnotation]? {
        try Task.checkCancellation()
        guard dictionary.value.dictionary?["Annots"] != nil else { return [] }
        guard let list = dictionary["Annots"], let count = list.value.array?.count else { return nil }
        guard count <= 4096 else { throw PDFUnsupported("annotation count") }
        var entries = [PDFObjectRef](), indices = [PDFObjectReference: Int]()
        for i in 0..<count {
            guard let item = list[i], let keys = item.value.dictionary, let kind = item["Subtype"]?.name else {
                throw PDFUnsupported("annotation")
            }
            guard ["Widget", "Link", "Text", "Popup", "Redact"].contains(kind) || PDFMarkupStyle(rawValue: kind) != nil,
                  keys["OC"] == nil, keys["BE"] == nil, keys["StateModel"] == nil else { return nil }
            if let id = item.reference { indices[id] = i }
            entries.append(item)
        }
        let geometry = try PageGeometry(self)
        var result = [PDFReadingAnnotation]()
        var names: [Data: PDFObjectRef]?
        for (i, item) in entries.enumerated() {
            try Task.checkCancellation()
            let kind = try require(item["Subtype"]?.name)
            let node = FieldNode(item)
            let flags = try node.contains("F") ? node.unsigned("F") : 0
            if kind == "Popup" || flags & 0x22 != 0 { continue }
            let field = kind == "Widget" ? try item.field() : nil
            let target = kind == "Link" ? document.target(item, names: &names) : nil
            var popupBounds: CGRect?, open = false
            if let popup = item["Popup"], popup["Subtype"]?.name == "Popup",
               let ref = item.reference, popup["Parent"]?.reference == ref {
                guard popup["OC"] == nil else { return nil }
                popupBounds = try? popup.bounds(in: geometry)
                open = popup["Open"]?.value.raw == Data("true".utf8)
            }
            let custom = node.contains("SynomancerAppearance")
            var ink: PDFInkColor?, alpha: Double?
            if !custom, PDFInkColor.supportsColor(kind),
               !["AS", "Rotate", "RC", "A", "AA", "Path", "Measure", "BM", "LL", "Cap"].contains(where: node.contains) {
                if !node.contains("C") { ink = .defaultInk(kind) }
                else if let n = item["C"]?.value.array?.count, [1, 3, 4].contains(n) {
                    ink = try? PDFInkColor.fromComponents(item.coordinates("C", count: n))
                }
                if ink != nil {
                    if !node.contains("CA") { alpha = kind == "Highlight" ? 0.32 : 1 }
                    else if let a = item["CA"]?.number, (0...1).contains(a) { alpha = a }
                }
            }
            var quads = [PDFMarkupQuad]()
            if PDFMarkupStyle(rawValue: kind) != nil, let n = item["QuadPoints"]?.value.array?.count,
               n <= 65536, n.isMultiple(of: 8), let coordinates = try? item.coordinates("QuadPoints", count: n) {
                quads = markupQuads(coordinates, geometry: geometry)
            }
            result.append(.init(id: i, kind: kind, annotationColor: ink, annotationOpacity: alpha,
                annotationStroke: nil, penStyle: nil, hasCustomAppearance: custom, textFrame: nil, textStyle: nil,
                taperedInk: false, signaturePaths: [], isHandwrittenSignature: false, stampName: nil,
                markupQuadrilaterals: quads, hasStampAppearance: false,
                stampRotation: try? node.unsigned("SynomancerDesignRotation"), stampColor: nil, shapePoints: [],
                interiorColor: nil, interiorOpacity: nil, noteSize: try? node.unsigned("SynomancerNoteSize"),
                noteStyle: try? node.unsigned("SynomancerNoteStyle"),
                noteIcon: kind == "Text" ? PDFTextAnnotationIconType(name: node.token("Name") ?? "Note") : nil,
                bounds: try item.bounds(in: geometry), contents: field?.password == true ? nil : node.text("Contents"),
                identifier: node.text("NM", limit: 1024), author: node.text("T", limit: 4096),
                modificationDate: item.modified, isLocked: flags & 0x2c0 != 0 || node.contains("StructParent"),
                replyTo: item["IRT"]?.reference.flatMap { indices[$0] }, reviewHistory: [],
                popupBounds: popupBounds, popupIsOpen: open, field: field,
                link: target?.link, destinationPoint: target?.point))
        }
        return result
    }
}
