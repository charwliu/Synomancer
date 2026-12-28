import CoreGraphics
import Foundation
import PDFCatalogCore
import PDFObjectStore

/// A single direct image invocation. Bounds use displayed page points, origin at top left.
public struct PDFPageImage: Identifiable, Sendable {
    public let id: Int
    public let bounds: CGRect
    fileprivate let page: Int
    fileprivate let revision: UUID
}

extension PDFEditingDocument {
    public func pageImages(page: Int) throws -> [PDFPageImage] {
        let (index, _) = try indexed(Self.open(data), page)
        return index.images.enumerated().map { id, item in
            PDFPageImage(id: id, bounds: Self.imageBounds(item.matrix), page: page, revision: revision)
        }
    }

    private static func imageBounds(_ matrix: CGAffineTransform) -> CGRect {
        CGRect(x: 0, y: 0, width: 1, height: 1).applying(matrix)
    }

    public func insertPageImage(_ image: PDFStampImage, page: Int, in frame: CGRect, expected: UUID) throws {
        guard frame.width > 0, frame.height > 0 else { throw PDFUnsupported("image dimensions") }
        let matrix = CGAffineTransform(a: frame.width, b: 0, c: 0, d: -frame.height, tx: frame.minX, ty: frame.maxY)
        try writeImage(page, expected, nil, image, matrix)
    }

    public func updatePageImage(_ item: PDFPageImage, replacement: PDFStampImage? = nil,
                                offset: CGSize = .zero, scale: CGFloat = 1, clockwiseTurns: Int = 0) throws {
        guard scale.isFinite, scale > 0 else { throw PDFUnsupported("image scale") }
        let x = item.bounds.midX, y = item.bounds.midY
        let change = CGAffineTransform(translationX: -x, y: -y)
            .concatenating(.init(scaleX: scale, y: scale))
            .concatenating(.init(rotationAngle: CGFloat(clockwiseTurns % 4) * .pi / 2))
            .concatenating(.init(translationX: x + offset.width, y: y + offset.height))
        try writeImage(item.page, item.revision, item.id, replacement, change)
    }

    public func deletePageImage(_ item: PDFPageImage) throws {
        try writeImage(item.page, item.revision, item.id, nil, nil)
    }

    private func writeImage(_ page: Int, _ expected: UUID, _ id: Int?, _ image: PDFStampImage?,
                            _ change: CGAffineTransform?) throws {
        guard revision == expected, formInputs == nil else { throw PDFUnsupported("stale or protected image") }
        let doc = try Self.open(data)
        guard try PDFCatalogInspection(doc).allowsEditing else { throw PDFReadOnly() }
        let (index, before) = try indexed(doc, page)
        let geometry = try PageGeometry(require(doc.page(at: page)))
        let store = try PDFObjectStore(data)
        guard store.pages.count == doc.numberOfPages else { throw PDFUnsupported("page count") }
        let ref = store.pages[page - 1]
        let fields = try require(store.object(ref).dictionary)
        var patch = [String: Data]()
        var content = index.source
        var draw = Data()
        var base = geometry.userToPage
        var range = content.count..<content.count
        if let id {
            guard index.images.indices.contains(id) else { throw PDFUnsupported("image index") }
            let item = index.images[id]
            base = item.matrix
            range = item.bytes
            draw = content.subdata(in: range)
        }
        if let image {
            // Copy inherited dictionaries onto this page. Never overwrite a shared XObject.
            var owner = fields
            for _ in 0..<64 {
                guard owner["Resources"] == nil, let parent = owner["Parent"] else { break }
                owner = try store.dictionary(parent)
            }
            let resources = try owner["Resources"].map(store.dictionary) ?? [:]
            let objects = try resources["XObject"].map(store.dictionary) ?? [:]
            let key = "SynImage" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
            guard objects[key] == nil else { throw PDFUnsupported("image name collision") }
            let token = try image.write(to: store)
            let updated = try PDFObjectStore.encode(objects, replacing: [key: Data(token.utf8)])
            patch["Resources"] = try PDFObjectStore.encode(resources, replacing: ["XObject": updated])
            draw = Data("/\(key) Do".utf8)
        }
        var desired: CGAffineTransform?
        if let change {
            let target = id == nil ? change : base.concatenating(change)
            let box = Self.imageBounds(target)
            guard abs(base.a * base.d - base.b * base.c) > 1e-10,
                  !box.isEmpty, box.intersects(CGRect(origin: .zero, size: geometry.size))
            else { throw PDFUnsupported("image outside page or singular transform") }
            desired = target
            let t = target.concatenating(base.inverted())
            // An offset in page points may be a repeating fraction in image space.
            // Preserve it through the inverse transform without PDF exponent syntax.
            let values = try [t.a, t.b, t.c, t.d, t.tx, t.ty].map { value in
                guard value.isFinite, abs(value) < 1e7 else { throw PDFUnsupported("image coordinates") }
                return String(format: "%.17f", Double(value))
            }.joined(separator: " ")
            let command = Data("\nq \(values) cm\n".utf8) + draw + Data("\nQ\n".utf8)
            if id == nil {
                content = Data("q\n".utf8) + content + Data("\nQ\n".utf8) + command
            } else {
                content.replaceSubrange(range, with: command)
            }
        } else {
            content.replaceSubrange(range, with: [10])
        }
        let candidate = try store.replacingPageStream(page, content: content, patch: patch)
        let reopened = try Self.open(candidate)
        let (proof, after) = try indexed(reopened, page)
        var matrices = index.images.map(\.matrix)
        let position = id ?? matrices.count
        if id != nil { matrices.remove(at: position) }
        if let desired { matrices.insert(desired, at: position) }
        guard try PDFObjectStore(candidate).pages == store.pages, reopened.numberOfPages == doc.numberOfPages,
              proof.images.count == matrices.count, before.count == after.count,
              zip(before, after).allSatisfy({ $0.text == $1.text && $0.quad == $1.quad })
        else { throw PDFUnsupported("image edit changed page content") }
        for (actual, expected) in zip(proof.images, matrices) {
            let a = actual.matrix, b = expected
            guard [a.a-b.a, a.b-b.b, a.c-b.c, a.d-b.d, a.tx-b.tx, a.ty-b.ty].allSatisfy({ abs($0) < 0.01 })
            else { throw PDFUnsupported("image position verification") }
        }
        try publish(candidate)
    }
}
