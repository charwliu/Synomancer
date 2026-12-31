import GraphicsCore
import Foundation
import PDFObjectStore

// Apply metadata, geometry and navigation in one replacement of the
// original annotation. Unchanged fields retain their authored encoding.
struct PDFLinkPatch: Sendable {
    var fields = [String: Data]()
    var replacementAction: String?
    var removeContents = false
    var preserveBounds = false
}

/// Link quadrilaterals normalized to their annotation rectangle, in authored vertex order.
struct PDFLinkQuadPoints {
    static let maximumCoordinates = 32768
    let points: [Point2D]
    let regions: [PDFMarkupQuad]

    init?(_ coordinates: [Double], in rect: Rect2D) {
        guard !rect.isEmpty, (8...Self.maximumCoordinates).contains(coordinates.count),
              coordinates.count.isMultiple(of: 8) else { return nil }
        let points = stride(from: 0, to: coordinates.count, by: 2).map { offset in
            Point2D(x: (coordinates[offset] - rect.minX) / rect.width,
                    y: (coordinates[offset + 1] - rect.minY) / rect.height)
        }
        guard points.allSatisfy({ (0...1).contains($0.x) && (0...1).contains($0.y) }) else { return nil }
        let regions = stride(from: 0, to: points.count, by: 4).compactMap { i in
            PDFMarkupQuad(points[i], points[i + 1], points[i + 2], points[i + 3])
        }
        guard regions.count * 4 == points.count else { return nil }
        self.points = points
        self.regions = regions
    }

    func encoded(in rect: Rect2D) throws -> Data {
        let values = try points.map {
            try pointString(Point2D(x: rect.minX + $0.x * rect.width, y: rect.minY + $0.y * rect.height))
        }
        return Data(("[" + values.joined(separator: " ") + "]").utf8)
    }
}

extension PDFReadingLink {
    @_spi(PDFRendering) public static func allowed(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "")
            && url.host?.isEmpty == false && url.user == nil && url.password == nil
            && url.baseURL == nil && url.absoluteString.utf8.count <= 8192
    }

    func destination(in store: PDFObjectStore, landing: Point2D? = nil, zoom: Double = 0) throws -> (String, String) {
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
    func create(in store: PDFObjectStore, on page: PDFObjectReference, box: Rect2D,
                geometry: PageGeometry, target: (String, String)) throws -> Data {
        guard !box.isEmpty, Rect2D(origin: .zero, size: geometry.pageSize).contains(box) else {
            throw PDFUnsupported("link rectangle")
        }
        let rect = box.applying(geometry.pageTransform.inverted())
        let bounds = try pointString(rect.origin) + " " + pointString(Point2D(x: rect.maxX, y: rect.maxY))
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
        var kept = store.linkFieldsForWriting(fields)
        kept.removeValue(forKey: "A")
        kept.removeValue(forKey: "Dest")
        return try PDFObjectStore.encode(kept, replacing: [key: Data(target.utf8)])
    }
}

extension PDFObjectStore {
    fileprivate func linkFieldsForWriting(_ fields: PDFDictionary) -> PDFDictionary {
        var kept = fields
        if let quads = fields["QuadPoints"], (try? resolve(quads))?.array?.isEmpty == true {
            kept.removeValue(forKey: "QuadPoints")
        }
        return kept
    }

    private func linkCoordinates(_ value: PDFValue, count: ClosedRange<Int>) throws -> [Double]? {
        guard let items = try resolve(value).array, count.contains(items.count) else { return nil }
        let coordinates = try items.compactMap { item in
            Double(String(decoding: try resolve(item).raw, as: UTF8.self))
        }
        return coordinates.count == items.count ? coordinates : nil
    }

    func reshapeLink(_ fields: PDFDictionary, box: Rect2D, geometry: PageGeometry,
                     target: PDFReadingLink?, landing: Point2D?, zoom: Double = 0, changes: PDFLinkPatch) throws -> Data {
        var patch = changes.fields
        var kept = linkFieldsForWriting(fields)
        if changes.removeContents { kept.removeValue(forKey: "Contents") }
        if patch["BS"] != nil { kept.removeValue(forKey: "Border") }
        if patch["C"] != nil || patch["BS"] != nil, fields["AP"] != nil {
            throw PDFUnsupported("custom link appearance")
        }
        let rect = box.applying(geometry.pageTransform.inverted())
        if !changes.preserveBounds {
            guard !box.isEmpty, Rect2D(origin: .zero, size: geometry.pageSize).contains(box) else {
                throw PDFUnsupported("link rectangle")
            }
            let bounds = try pointString(rect.origin) + " " + pointString(Point2D(x: rect.maxX, y: rect.maxY))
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
        if !changes.preserveBounds, let quads = kept.removeValue(forKey: "QuadPoints"),
           let coordinates = try? linkCoordinates(quads, count: 8...PDFLinkQuadPoints.maximumCoordinates),
           let oldRect = fields["Rect"], let old = try? linkCoordinates(oldRect, count: 4...4) {
            let previous = Rect2D(x: old[0], y: old[1], width: old[2] - old[0], height: old[3] - old[1])
            if let points = PDFLinkQuadPoints(coordinates, in: previous) {
                patch["QuadPoints"] = try points.encoded(in: rect)
            }
        }
        return try Self.encode(kept, replacing: patch)
    }
}

extension PDFEditingDocument {
    /// Journal regions are in PDF user space. Pages are one-based, occurrences zero-based.
    public static func editingLinks(_ data: Data, regions: [(page: Int, bounds: Rect2D)],
                                    target: PDFReadingLink?, replacing: (page: Int, bounds: Rect2D, occurrence: Int)?,
                                    preserveDestination: Bool = false) throws -> Data {
        let data = data.startIndex == 0 ? data : Data(data)
        let document = try open(data)
        guard regions.count <= 512, try document.permitsEditing() else { throw PDFReadOnly() }
        func page(_ n: Int) throws -> PDFPageRef {
            guard (1...document.numberOfPages).contains(n) else { throw PDFUnsupported("link page") }
            return try require(document.page(at: n))
        }
        func clipped(_ region: (page: Int, bounds: Rect2D)) throws -> Rect2D {
            let geometry = try PageGeometry(page(region.page))
            let b = region.bounds
            let rect = geometry.bounds2D.intersection(b)
            guard [b.minX, b.minY, b.width, b.height].allSatisfy({ $0.isFinite && abs($0) <= 1e7 }),
                  !b.isEmpty, rect.width >= 1, rect.height >= 1 else { throw PDFUnsupported("link bounds") }
            return rect.applying(geometry.pageTransform)
        }
        let edits: [PDFEdit]
        if let previous = replacing {
            let entries = try require(page(previous.page).dictionary["Annots"])
            guard let count = entries.value.array?.count, count <= 4096, previous.occurrence >= 0 else {
                throw PDFUnsupported("link occurrence")
            }
            var skip = previous.occurrence
            var index: Int?
            for i in 0..<count {
                guard let item = entries[i], item["Subtype"]?.name == "Link" else { continue }
                let r = try numbers(list(.stored(item), "Rect"), 4)
                let bounds = Rect2D(x: r[0], y: r[1], width: r[2] - r[0], height: r[3] - r[1]).standardized
                guard bounds == previous.bounds else { continue }
                if skip == 0 {
                    index = i
                    break
                }
                skip -= 1
            }
            let i = try require(index)
            if preserveDestination || target != nil {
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
        var landing: Point2D?
        if !preserveDestination, case .page(let n) = target {
            landing = try Point2D.zero.applying(PageGeometry(page(n)).pageTransform.inverted())
        }
        return try applying(edits, to: data, calculation: nil, linkLanding: landing)
    }
}
