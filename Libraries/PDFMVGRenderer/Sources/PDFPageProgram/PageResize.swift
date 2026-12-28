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
        var fits = [PDFObjectReference: PaperFit]()
        for number in pages {
            try Task.checkCancellation()
            let geometry = try PageGeometry(require(document.page(at: number)))
            let target = geometry.rotation % 180 == 0 ? size : CGSize(width: size.height, height: size.width)
            fits[store.pages[number - 1]] = PaperFit(crop: geometry.userBounds, size: target)
        }
        let navigation = PaperNavigation(store: store, fits: fits)
        try navigation.catalog()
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
            let annotations = try navigation.annotations(items, page: ref)
            if let fit = fits[ref] {
                try fit.write(fields, page: ref, annotations: annotations, store: store)
            } else if let annotations {
                try store.replace(ref, with: PDFObjectStore.encode(fields, replacing: ["Annots": annotations]))
            }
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

    func write(_ fields: PDFDictionary, page: PDFObjectReference, annotations: Data?,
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
        if let annotations { patch["Annots"] = annotations }
        let kept = fields.filter { !["TrimBox", "BleedBox", "ArtBox"].contains($0.key) }
        try store.replace(page, with: PDFObjectStore.encode(kept, replacing: patch))
    }

    // Normal appearance streams use their own coordinates and fit the new Rect.
    func annotation(_ fields: PDFDictionary, store: PDFObjectStore, patch initial: [String: Data]) throws -> Data {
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
        var patch = initial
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

/// Destination coordinates belong to the target, even when the source page
/// is outside the resize selection. Never reinterpret remote GoToR actions.
private final class PaperNavigation {
    typealias Ref = PDFObjectReference
    let store: PDFObjectStore
    let fits: [Ref: PaperFit]
    private var visited = Set<Ref>()
    private var budget = 1_000_000
    private var written = Set<Ref>()

    init(store: PDFObjectStore, fits: [Ref: PaperFit]) {
        self.store = store
        self.fits = fits
    }

    private func step(_ count: Int = 1) throws {
        try Task.checkCancellation()
        budget -= count
        guard budget >= 0 else { throw PDFUnsupported("destination count") }
    }

    private func destination(_ value: PDFValue, wrapped: Bool = true) throws -> Data? {
        try step()
        let resolved = try store.resolve(value)
        if wrapped, let fields = resolved.dictionary, let d = fields["D"] {
            if let action = fields["S"], try store.resolve(action).name != "GoTo" { return nil }
            guard let updated = try destination(d, wrapped: false) else { return nil }
            return try PDFObjectStore.encode(fields, replacing: ["D": updated])
        }
        guard let items = resolved.array, items.count >= 2, let ref = items[0].reference,
              let fit = fits[ref], let mode = try store.resolve(items[1]).name else { return nil }
        let shifts: [CGFloat]
        switch mode {
        case "XYZ": shifts = [fit.dx, fit.dy]
        case "FitH", "FitBH": shifts = [fit.dy]
        case "FitV", "FitBV": shifts = [fit.dx]
        case "FitR": shifts = [fit.dx, fit.dy, fit.dx, fit.dy]
        default: return nil
        }
        guard items.count == shifts.count + 2 + (mode == "XYZ" ? 1 : 0) else {
            throw PDFUnsupported("destination arity")
        }
        var parts = items.map(\.raw)
        var changed = false
        for (i, shift) in shifts.enumerated() {
            let raw = try store.resolve(items[i + 2]).raw
            if raw == Data("null".utf8) && mode != "FitR" { continue }
            let number = try require(Double(String(decoding: raw, as: UTF8.self)))
            parts[i + 2] = Data(try numberString(CGFloat(number) * fit.scale + shift).utf8)
            changed = true
        }
        return changed ? try array(parts) : nil
    }

    private func array(_ entries: [Data]) throws -> Data {
        var bytes = Data("[".utf8)
        for entry in entries {
            guard entry.count < (32 << 20) - bytes.count else { throw PDFUnsupported("destination size") }
            bytes.append(entry)
            bytes.append(32)
        }
        bytes.append(93)
        return bytes
    }

    private func links(_ fields: PDFDictionary) throws -> [String: Data] {
        var patch = [String: Data]()
        if let dest = fields["Dest"] { patch["Dest"] = try destination(dest) }
        if let action = fields["A"] { patch["A"] = try destination(action) }
        return patch
    }

    func annotations(_ values: [PDFValue], page: Ref) throws -> Data? {
        guard !values.isEmpty else { return nil }
        var result = [Data]()
        var changed = false
        for item in values {
            try step()
            let fields = try store.dictionary(item)
            let patch = try links(fields)
            let update: Data
            if let fit = fits[page] {
                guard fields["P"] == nil || fields["P"]?.reference == page else { throw PDFUnsupported("annotation page") }
                update = try fit.annotation(fields, store: store, patch: patch)
            } else if !patch.isEmpty {
                update = try PDFObjectStore.encode(fields, replacing: patch)
            } else {
                result.append(item.raw)
                continue
            }
            if let id = item.reference {
                if written.insert(id).inserted { try store.replace(id, with: update) }
                result.append(item.raw)
            } else {
                changed = true
                result.append(update)
            }
        }
        return changed ? try array(result) : nil
    }

    func catalog() throws {
        let root = try require(store.catalogReference)
        let fields = try store.dictionary(root.value)
        var patch = [String: Data]()
        if let opening = fields["OpenAction"] { patch["OpenAction"] = try destination(opening) }
        if let legacy = fields["Dests"] {
            let table = try store.dictionary(legacy)
            var changes = [String: Data]()
            for (name, value) in table { changes[name] = try destination(value) }
            if !changes.isEmpty { patch["Dests"] = try PDFObjectStore.encode(table, replacing: changes) }
        }
        if let names = fields["Names"] {
            let dictionary = try store.dictionary(names)
            if let tree = dictionary["Dests"], let updated = try nameTree(tree, depth: 0) {
                patch["Names"] = try PDFObjectStore.encode(dictionary, replacing: ["Dests": updated])
            }
        }
        if !patch.isEmpty { try store.replace(root, with: PDFObjectStore.encode(fields, replacing: patch)) }
        if let outlines = fields["Outlines"], let first = try store.dictionary(outlines)["First"] {
            var pending = [first]
            while let item = pending.popLast() {
                try step()
                let id = try require(item.reference)
                guard visited.insert(id).inserted else { throw PDFUnsupported("outline cycle") }
                let node = try store.dictionary(item)
                let updated = try links(node)
                if !updated.isEmpty { try store.replace(id, with: PDFObjectStore.encode(node, replacing: updated)) }
                if let next = node["Next"] { pending.append(next) }
                if let child = node["First"] { pending.append(child) }
            }
        }
    }

    private func nameTree(_ value: PDFValue, depth: Int) throws -> Data? {
        try step()
        guard depth < 64 else { throw PDFUnsupported("name tree depth") }
        if let ref = value.reference, !visited.insert(ref).inserted { throw PDFUnsupported("name tree cycle") }
        let fields = try store.dictionary(value)
        guard fields["Kids"] == nil || fields["Names"] == nil else { throw PDFUnsupported("name tree node") }
        let key = fields["Kids"] == nil ? "Names" : "Kids"
        guard let list = fields[key] else { return nil }
        let entries = try require(store.resolve(list).array)
        let stride = key == "Names" ? 2 : 1
        guard entries.count.isMultiple(of: stride) else { throw PDFUnsupported("name pairs") }
        var parts = entries.map(\.raw)
        var changed = false
        for index in Swift.stride(from: stride - 1, to: entries.count, by: stride) {
            let item = entries[index]
            if let result = try stride == 2 ? destination(item) : nameTree(item, depth: depth + 1) {
                parts[index] = result
                changed = true
            }
        }
        guard changed else { return nil }
        let updated = try PDFObjectStore.encode(fields, replacing: [key: array(parts)])
        if let ref = value.reference {
            try store.replace(ref, with: updated)
            return nil
        }
        return updated
    }
}
