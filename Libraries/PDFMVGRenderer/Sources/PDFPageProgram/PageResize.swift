import CoreGraphics
import Foundation
import PDFCatalogCore
import PDFObjectStore

extension PDFEditingDocument {
    /// One-based page numbers. Size is the paper as displayed after rotation.
    public func resize(pages: [Int], to size: CGSize, expected: UUID) throws {
        guard revision == expected, formInputs == nil else { throw PDFUnsupported("stale or protected edit") }
        try publish(Self.resizing(data, pages: pages, to: size))
    }

    public static func resizing(_ data: Data, pages: [Int], to size: CGSize) throws -> Data {
        try Task.checkCancellation()
        let document = try open(data)
        guard !pages.isEmpty, pages.count <= document.numberOfPages, Set(pages).count == pages.count,
              pages.allSatisfy({ (1...document.numberOfPages).contains($0) }),
              (1...14_400).contains(size.width), (1...14_400).contains(size.height) else {
            throw PDFUnsupported("paper dimensions or page selection")
        }
        guard try PDFCatalogInspection(document).allowsEditing else { throw PDFReadOnly() }
        let store = try PDFObjectStore(data.startIndex == 0 ? data : Data(data))
        guard store.pages.count == document.numberOfPages else { throw PDFUnsupported("page count") }
        // A reply or popup may refer to an annotation by object number. Preserve
        // that identity, but reject annotations shared with another page.
        var seen = Set<PDFObjectReference>()
        let selected = Set(pages)
        var touched = Set<PDFObjectReference>()
        for (index, ref) in store.pages.enumerated() {
            try Task.checkCancellation()
            let fields = try require(store.object(ref).dictionary)
            let items = try fields["Annots"].map { try require(store.resolve($0).array) } ?? []
            guard items.count <= 4096 else { throw PDFUnsupported("annotation count") }
            let number = index + 1
            for item in items {
                guard let id = item.reference else { continue }
                if !seen.insert(id).inserted && (selected.contains(number) || touched.contains(id)) {
                    throw PDFUnsupported("shared annotation")
                }
                if selected.contains(number) { touched.insert(id) }
            }
            guard selected.contains(number) else { continue }
            let page = try require(document.page(at: number))
            let geometry = try PageGeometry(page)
            let target = geometry.rotation % 180 == 0 ? size : CGSize(width: size.height, height: size.width)
            let fit = PaperFit(crop: geometry.userBounds, size: target)
            try fit.write(fields, page: ref, annotations: items, store: store)
        }
        let result = try store.export()
        let check = try open(result)
        guard check.numberOfPages == document.numberOfPages, try PDFObjectStore(result).pages == store.pages else {
            throw PDFUnsupported("resized page order")
        }
        for number in pages {
            try Task.checkCancellation()
            let page = try require(check.page(at: number))
            let actual = try PageGeometry(page)
            guard abs(actual.size.width - size.width) < 0.001, abs(actual.size.height - size.height) < 0.001,
                  page.rotationAngle == document.page(at: number)?.rotationAngle else {
                throw PDFUnsupported("resized page dimensions")
            }
        }
        return result
    }
}

private struct PaperFit {
    let crop: CGRect
    let size: CGSize
    let scale, dx, dy: CGFloat

    init(crop: CGRect, size: CGSize) {
        self.crop = crop
        self.size = size
        scale = min(size.width / crop.width, size.height / crop.height)
        dx = size.width / 2 - crop.midX * scale
        dy = size.height / 2 - crop.midY * scale
    }

    func write(_ fields: PDFDictionary, page: PDFObjectReference, annotations: [PDFValue],
               store: PDFObjectStore) throws {
        guard fields["UserUnit"] == nil || (try? store.resolve(require(fields["UserUnit"])).integer) == 1,
              fields["VP"] == nil, fields["B"] == nil else { throw PDFUnsupported("page units or viewport") }
        let box = Data("[0 0 \(try numberString(size.width)) \(try numberString(size.height))]".utf8)
        var patch = ["MediaBox": box, "CropBox": box]
        if let contents = fields["Contents"] {
            let pieces = try store.resolve(contents).array ?? [contents]
            guard pieces.count <= 4094 else { throw PDFUnsupported("content streams") }
            func append(_ body: String) throws -> String {
                let ref = try store.allocate()
                let stream = "<< /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream"
                try store.replace(ref, with: Data(stream.utf8))
                return ref.token
            }
            let matrix = try [scale, 0, 0, scale, dx, dy].map(numberString).joined(separator: " ")
            let clip = try [crop.minX, crop.minY, crop.width, crop.height].map(numberString).joined(separator: " ")
            let start = try append("q\n\(matrix) cm\n\(clip) re W n\n")
            let original = try pieces.map { try require($0.reference).token }
            let end = try append("\nQ\n")
            patch["Contents"] = Data(("[" + ([start] + original + [end]).joined(separator: " ") + "]").utf8)
        }
        if !annotations.isEmpty {
            var list = Data("[".utf8)
            for item in annotations {
                try Task.checkCancellation()
                let fields = try store.dictionary(item)
                guard fields["P"] == nil || fields["P"]?.reference == page else { throw PDFUnsupported("annotation page") }
                let updated = try annotation(fields, store: store)
                if let ref = item.reference {
                    try store.replace(ref, with: updated)
                    list.append(item.raw)
                } else {
                    list.append(updated)
                }
                list.append(32)
                guard list.count <= 32 << 20 else { throw PDFUnsupported("annotation size") }
            }
            list.append(93)
            patch["Annots"] = list
        }
        let kept = fields.filter { !["TrimBox", "BleedBox", "ArtBox"].contains($0.key) }
        try store.replace(page, with: PDFObjectStore.encode(kept, replacing: patch))
    }

    // Normal appearance streams use their own coordinates and fit the new Rect.
    private func annotation(_ fields: PDFDictionary, store: PDFObjectStore) throws -> Data {
        guard fields["Path"] == nil, fields["Measure"] == nil, fields["Rect"] != nil else {
            throw PDFUnsupported("annotation geometry")
        }
        var budget = 131_072
        func numbers(_ value: PDFValue, key: String) throws -> String {
            let values = try require(store.resolve(value).array)
            budget -= values.count
            guard budget >= 0, !values.isEmpty, values.count.isMultiple(of: 2),
                  !["Rect", "L", "RD"].contains(key) || values.count == 4,
                  key != "QuadPoints" || values.count.isMultiple(of: 8),
                  key != "CL" || [4, 6].contains(values.count) else { throw PDFUnsupported("annotation coordinates") }
            let parts = try values.enumerated().map { index, coordinate in
                let v = try require(Double(String(decoding: store.resolve(coordinate).raw, as: UTF8.self)))
                let shift = key == "RD" ? 0 : (index.isMultiple(of: 2) ? dx : dy)
                return try numberString(CGFloat(v) * scale + shift)
            }
            return "[" + parts.joined(separator: " ") + "]"
        }
        var patch = [String: Data]()
        for key in ["Rect", "QuadPoints", "Vertices", "L", "CL", "RD"] {
            if let value = fields[key] { patch[key] = Data(try numbers(value, key: key).utf8) }
        }
        if let ink = fields["InkList"] {
            let paths = try require(store.resolve(ink).array)
            guard paths.count <= 4096 else { throw PDFUnsupported("ink paths") }
            let strokes = try paths.map { try numbers($0, key: "InkList") }
            patch["InkList"] = Data(("[" + strokes.joined(separator: " ") + "]").utf8)
        }
        return try PDFObjectStore.encode(fields, replacing: patch)
    }
}
