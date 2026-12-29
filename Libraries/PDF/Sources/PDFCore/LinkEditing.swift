import CoreGraphics
import Foundation
import PDFObjectStore
import PDFCatalogCore

// Apply metadata, geometry and navigation in one replacement of the
// original annotation. Unchanged fields retain their authored encoding.
struct PDFLinkPatch: Sendable {
    var fields = [String: Data]()
    var replacementAction: String?
    var removeContents = false
    var preserveBounds = false
}

extension PDFReadingLink {
    @_spi(PDFRendering) public static func allowed(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "")
            && url.host?.isEmpty == false && url.user == nil && url.password == nil
            && url.baseURL == nil && url.absoluteString.utf8.count <= 8192
    }

    func destination(in store: PDFObjectStore, landing: CGPoint? = nil, zoom: CGFloat = 0) throws -> (String, String) {
        switch self {
        case .page(let number):
            guard (1...store.pages.count).contains(number) else { throw PDFUnsupported("link target page") }
            if let landing {
                let scale = try zoom == 0 ? "null" : destinationOperand(zoom)
                let xy = try destinationOperand(landing.x) + " " + destinationOperand(landing.y)
                return ("A", "<< /S /GoTo /D [\(store.pages[number - 1].token) /XYZ \(xy) \(scale)] >>")
            }
            return ("Dest", "[\(store.pages[number - 1].token) /Fit]")
        case .web(let url):
            guard Self.allowed(url) else { throw PDFUnsupported("link address") }
            // URI actions contain ASCII bytes, not a UTF-16 PDF text string.
            let bytes = url.absoluteString.utf8
            guard bytes.allSatisfy({ (33...126).contains($0) }) else { throw PDFUnsupported("link encoding") }
            let hex = bytes.map { String(format: "%02X", $0) }.joined()
            return ("A", "<< /S /URI /URI <\(hex)> >>")
        }
    }
}

extension PDFLinkPatch {
    func create(in store: PDFObjectStore, on page: PDFObjectReference, box: CGRect,
                geometry: PageGeometry, target: (String, String)) throws -> Data {
        guard !box.isEmpty, CGRect(origin: .zero, size: geometry.size).contains(box) else {
            throw PDFUnsupported("link rectangle")
        }
        let rect = box.applying(geometry.userToPage.inverted())
        let bounds = try pointString(rect.origin) + " " + pointString(CGPoint(x: rect.maxX, y: rect.maxY))
        let (key, target) = target
        let id = try store.allocate()
        var fields = self.fields
        fields["Type"] = Data("/Annot".utf8)
        fields["Subtype"] = Data("/Link".utf8)
        fields["P"] = page.value.raw
        if fields["NM"] == nil { fields["NM"] = Data("(\(UUID().uuidString))".utf8) }
        fields["Rect"] = Data("[\(bounds)]".utf8)
        if fields["BS"] == nil {
            fields["Border"] = Data((fields["C"] == nil ? "[0 0 0]" : "[0 0 1]").utf8)
        }
        fields[key] = Data(target.utf8)
        try store.replace(id, with: PDFObjectStore.encode([:], replacing: fields))
        return Data(id.token.utf8)
    }
}

extension PDFReadingLink {
    func updating(_ fields: PDFDictionary, store: PDFObjectStore) throws -> Data {
        let (key, target) = try destination(in: store)
        let kept = fields.filter { $0.key != "A" && $0.key != "Dest" }
        return try PDFObjectStore.encode(kept, replacing: [key: Data(target.utf8)])
    }
}

extension PDFObjectStore {
    func reshapeLink(_ fields: PDFDictionary, box: CGRect, geometry: PageGeometry,
                     target: PDFReadingLink?, landing: CGPoint?, zoom: CGFloat = 0, changes: PDFLinkPatch) throws -> Data {
        var patch = changes.fields
        var kept = fields
        if changes.removeContents { kept.removeValue(forKey: "Contents") }
        if patch["BS"] != nil { kept.removeValue(forKey: "Border") }
        if patch["C"] != nil || patch["BS"] != nil, fields["AP"] != nil {
            throw PDFUnsupported("custom link appearance")
        }
        let rect = box.applying(geometry.userToPage.inverted())
        if !changes.preserveBounds {
            guard !box.isEmpty, CGRect(origin: .zero, size: geometry.size).contains(box) else {
                throw PDFUnsupported("link rectangle")
            }
            let bounds = try pointString(rect.origin) + " " + pointString(CGPoint(x: rect.maxX, y: rect.maxY))
            patch["Rect"] = Data("[\(bounds)]".utf8)
        }
        if let replacement = changes.replacementAction {
            kept.removeValue(forKey: "Dest")
            patch["A"] = Data(replacement.utf8)
        } else if let target {
            let (key, action) = try target.destination(in: self, landing: landing, zoom: zoom)
            kept.removeValue(forKey: "Dest")
            kept.removeValue(forKey: "A")
            patch[key] = Data(action.utf8)
        }
        if !changes.preserveBounds, let quads = fields["QuadPoints"] {
            func coords(_ value: PDFValue, stride: Int) throws -> [CGFloat] {
                let items = try require(resolve(value).array)
                guard (stride...32768).contains(items.count), items.count.isMultiple(of: stride) else {
                    throw PDFUnsupported("link points")
                }
                return try items.map { item in
                    CGFloat(try require(Double(String(decoding: resolve(item).raw, as: UTF8.self))))
                }
            }
            let old = try coords(require(fields["Rect"]), stride: 4)
            guard old.count == 4, old[0] != old[2], old[1] != old[3] else { throw PDFUnsupported("link bounds") }
            let values = try coords(quads, stride: 8).enumerated().map { i, value in
                let axis = i % 2
                let lower = min(old[axis], old[axis + 2])
                let fraction = (value - lower) / abs(old[axis] - old[axis + 2])
                return try numberString(axis == 0 ? rect.minX + fraction * rect.width : rect.minY + fraction * rect.height)
            }
            patch["QuadPoints"] = Data(("[" + values.joined(separator: " ") + "]").utf8)
        }
        return try Self.encode(kept, replacing: patch)
    }
}

extension PDFEditingDocument {
    /// Journal regions are in PDF user space. Pages are one-based, occurrences zero-based.
    public static func editingLinks(_ data: Data, regions: [(page: Int, bounds: CGRect)],
                                    target: PDFReadingLink?, replacing: (page: Int, bounds: CGRect, occurrence: Int)?,
                                    preserveDestination: Bool = false) throws -> Data {
        let data = data.startIndex == 0 ? data : Data(data)
        let document = try open(data)
        guard regions.count <= 512, try PDFCatalogInspection(document).allowsEditing else { throw PDFReadOnly() }
        func page(_ n: Int) throws -> CGPDFPage {
            guard (1...document.numberOfPages).contains(n) else { throw PDFUnsupported("link page") }
            return try require(document.page(at: n))
        }
        func clipped(_ region: (page: Int, bounds: CGRect)) throws -> CGRect {
            let geometry = try PageGeometry(page(region.page))
            let b = region.bounds
            let rect = geometry.userBounds.intersection(b)
            guard [b.minX, b.minY, b.width, b.height].allSatisfy({ $0.isFinite && abs($0) <= 1e7 }),
                  !b.isEmpty, rect.width >= 1, rect.height >= 1 else { throw PDFUnsupported("link bounds") }
            return rect.applying(geometry.userToPage)
        }
        let edits: [PDFEdit]
        if let previous = replacing {
            let entries = try require(list(require(page(previous.page).dictionary), "Annots"))
            guard CGPDFArrayGetCount(entries) <= 4096, previous.occurrence >= 0 else {
                throw PDFUnsupported("link occurrence")
            }
            var skip = previous.occurrence
            var index: Int?
            for i in 0..<CGPDFArrayGetCount(entries) {
                var item: Dict?
                guard CGPDFArrayGetDictionary(entries, i, &item), let item, name(item, "Subtype") == "Link" else { continue }
                let r = try numbers(list(item, "Rect"), 4)
                let bounds = CGRect(x: r[0], y: r[1], width: r[2] - r[0], height: r[3] - r[1]).standardized
                guard bounds == previous.bounds else { continue }
                if skip == 0 {
                    index = i
                    break
                }
                skip -= 1
            }
            let i = try require(index)
            if let target {
                guard regions.count == 1, regions[0].page == previous.page else { throw PDFUnsupported("link replacement") }
                edits = [.init(page: previous.page, action: .reshapeLink(index: i, in: try clipped(regions[0]),
                                                                          to: preserveDestination ? nil : target))]
            } else {
                guard regions.isEmpty, !preserveDestination else { throw PDFUnsupported("link deletion") }
                edits = [.init(page: previous.page, action: .remove(index: i))]
            }
        } else {
            guard let target, !regions.isEmpty, !preserveDestination else { throw PDFUnsupported("link creation") }
            edits = try regions.map { .init(page: $0.page, action: .link(in: try clipped($0), to: target)) }
        }
        var landing: CGPoint?
        if !preserveDestination, case .page(let n) = target {
            landing = try CGPoint.zero.applying(PageGeometry(page(n)).userToPage.inverted())
        }
        return try applying(edits, to: data, calculation: nil, linkLanding: landing)
    }
}
