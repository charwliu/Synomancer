import GraphicsCore
import Foundation
import PDFLabelCore
import PDFObjectStore

/// A resolved value in a single immutable PDF revision. Follows indirect
/// references on demand, without recursively expanding cyclic object graphs.
public struct PDFObjectRef {
    let store: PDFObjectStore
    let value: PDFValue
    let reference: PDFObjectReference?

    let owner: PDFObjectReference?
    init(_ store: PDFObjectStore, _ item: PDFValue, owner: PDFObjectReference? = nil) throws {
        self.owner = item.reference ?? owner
        self.store = store
        reference = item.reference
        value = try store.resolve(item)
    }

    fileprivate init(copy node: PDFObjectRef, store: PDFObjectStore) {
        self.store = store
        value = node.value
        owner = node.owner
        reference = node.reference
    }

    public subscript(key: String) -> PDFObjectRef? {
        guard let child = value.dictionary?[key] else { return nil }
        return try? Self(store, child, owner: owner)
    }

    public subscript(index: Int) -> PDFObjectRef? {
        guard let elements = value.array, elements.indices.contains(index) else { return nil }
        return try? Self(store, elements[index], owner: owner)
    }

    public var count: Int? { value.array?.count ?? value.dictionary?.count }
    public var keys: [String]? { value.dictionary?.keys.sorted() }
    public var integer: Int? { value.integer }
    public var name: String? { value.name }
    func stringBytes(limit: Int) throws -> Data { try store.stringBytes(value, owner: owner, limit: limit) }
    public var text: String? { try? PageSpan.decodePDFString(stringBytes(limit: 1 << 20)) }
    public var number: Double? {
        if let integer { return Double(integer) }
        guard case .scalar = value.kind, value.raw.count <= 64,
              let n = Double(String(decoding: value.raw, as: UTF8.self)), n.isFinite else { return nil }
        return n
    }

    private var rectangle: Rect2D? {
        guard value.array?.count == 4, let x = self[0]?.number, let y = self[1]?.number,
              let right = self[2]?.number, let top = self[3]?.number,
              [x, y, right, top].allSatisfy({ abs($0) < 1e8 }) else { return nil }
        return Rect2D(x: x, y: y, width: right - x, height: top - y).standardized
    }

    fileprivate func box(_ key: String) -> Rect2D? { self[key]?.rectangle }
}

/// Immutable structural snapshot. Page numbers are one-based, as in a PDF
/// page tree. A retained reference keeps its original revision after edits.
public final class PDFDocumentRef {
    public let catalog: PDFObjectRef
    public let info: PDFObjectRef?
    public let majorVersion: Int
    public let minorVersion: Int
    public var numberOfPages: Int { records.count }
    private var records = [Record]()
    private lazy var pageNumbers = Dictionary(uniqueKeysWithValues: records.enumerated().map { ($1.ref, $0 + 1) })

    func pageNumber(_ node: PDFObjectRef) -> Int? {
        guard node.store === catalog.store, let reference = node.reference else { return nil }
        return pageNumbers[reference]
    }
    private final class WeakPage { weak var value: PDFPageRef? }
    private var cache = [Int: WeakPage]()
    struct Record {
        let ref: PDFObjectReference
        let media: Rect2D
        let crop: Rect2D
        let rotation: Int32
    }

    @_spi(PDFRendering) public var accessPermissions: PDFAccessPermissions {
        catalog.store.authenticatedProtection.map(PDFAccessPermissions.init(protection:)) ?? .unrestricted
    }
    @_spi(PDFRendering) public var allowsPrinting: Bool { accessPermissions.includes(.allowsLowQualityPrinting) }

    init(renderingCopy original: PDFDocumentRef) {
        let store = PDFObjectStore(readingCopy: original.catalog.store)
        catalog = PDFObjectRef(copy: original.catalog, store: store)
        info = original.info.map { PDFObjectRef(copy: $0, store: store) }
        majorVersion = original.majorVersion
        minorVersion = original.minorVersion
        records = original.records
    }

    public convenience init(data: Data) throws {
        try self.init(store: PDFObjectStore.reading(data))
    }

    init(store: PDFObjectStore) throws {
        let bytes = store.source
        guard bytes.count >= 8, bytes[6] == 46, (48...57).contains(bytes[5]), (48...57).contains(bytes[7]),
              let root = store.trailer["Root"] else { throw PDFUnsupported("document header") }
        majorVersion = Int(bytes[5]) - 48
        minorVersion = Int(bytes[7]) - 48
        catalog = try PDFObjectRef(store, root)
        info = store.trailer["Info"].flatMap { try? PDFObjectRef(store, $0) }
        guard let tree = catalog.value.dictionary?["Pages"] else { throw PDFUnsupported("page tree") }
        var visited = Set<PDFObjectReference>()
        func visit(_ item: PDFValue, depth: Int, media: Rect2D?, crop: Rect2D?, angle: Int32) throws {
            guard depth < 64, visited.count < 100_000, let id = item.reference,
                  visited.insert(id).inserted else { throw PDFUnsupported("page tree cycle or limit") }
            let node = try PDFObjectRef(store, item)
            let media = node.box("MediaBox") ?? media
            let crop = node.box("CropBox") ?? crop
            let rotation = node["Rotate"]?.integer.map { Int32($0 % 360) } ?? angle
            switch node["Type"]?.name {
            case "Pages":
                guard let children = node["Kids"]?.value.array else { throw PDFUnsupported("page children") }
                let before = records.count
                for child in children { try visit(child, depth: depth + 1, media: media, crop: crop, angle: rotation) }
                guard node["Count"]?.integer == records.count - before else { throw PDFUnsupported("page count") }
            case "Page":
                let paper = media ?? Rect2D(x: 0, y: 0, width: 612, height: 792)
                records.append(Record(ref: id, media: paper, crop: crop ?? paper, rotation: rotation))
            default: throw PDFUnsupported("page type")
            }
        }
        try visit(tree, depth: 0, media: nil, crop: nil, angle: 0)
        guard !records.isEmpty else { throw PDFUnsupported("empty document") }
    }

    public func page(at number: Int) -> PDFPageRef? {
        guard number > 0, number <= records.count else { return nil }
        if let page = cache[number]?.value { return page }
        let record = records[number - 1]
        guard let fields = try? PDFObjectRef(catalog.store, record.ref.value) else { return nil }
        let page = PDFPageRef(document: self, number: number, fields: fields, record: record)
        let entry = WeakPage()
        entry.value = page
        cache[number] = entry
        return page
    }

    public private(set) lazy var pageLabels: [String] = (try? readLabels()) ?? []

    public var isEncrypted: Bool { catalog.store.authenticatedProtection != nil }
    public var allowsCopying: Bool { accessPermissions.includes(.allowsContentCopying) }

    func permitsEditing() throws -> Bool {
        try PDFReadingSnapshot(reference: self).editAccess().allowsEditing
    }

    private func readLabels() throws -> [String] {
        try PDFPageLabels.display(pageCount: records.count, ranges: labelRanges())
    }

    @_spi(PDFRendering) public func labelRanges() throws -> [PDFPageLabels.LabelRange] {
        guard let root = catalog["PageLabels"] else { return [] }
        var pending = [root], visited = Set<PDFObjectReference>()
        var ranges = [Int: PDFPageLabels.Rule]()
        var remaining = 100_000, prefixBudget = 8 << 20
        while let node = pending.popLast() {
            if let ref = node.reference, !visited.insert(ref).inserted { throw PDFUnsupported("page label cycle") }
            if let kids = node["Kids"], let children = kids.value.array {
                remaining -= children.count
                guard remaining >= 0 else { throw PDFUnsupported("page label limit") }
                for i in children.indices { pending.append(try require(kids[i], "page label child")) }
            }
            guard let nums = node["Nums"], let items = nums.value.array else { continue }
            guard items.count.isMultiple(of: 2) else { throw PDFUnsupported("page labels") }
            for i in stride(from: 0, to: items.count, by: 2) {
                guard let n = nums[i]?.integer, records.indices.contains(n),
                      ranges[n] == nil else { throw PDFUnsupported("page label index") }
                let rule = try require(nums[i + 1], "page label rule")
                let style = rule["S"]?.name
                let start = rule["St"]?.integer ?? 1
                guard start > 0, style.map({ ["D", "R", "r", "A", "a"].contains($0) }) ?? true else {
                    throw PDFUnsupported("page label style")
                }
                let prefix = try rule["P"]?.stringBytes(limit: 16386)
                prefixBudget -= prefix?.count ?? 0
                guard prefixBudget >= 0, (prefix?.count ?? 0) <= 4096 else { throw PDFUnsupported("page label length") }
                ranges[n] = .init(text: try prefix.map(PageSpan.decodePDFString), style: style, prefix: prefix, start: start)
            }
        }
        return ranges.map { ($0.key, $0.value) }.sorted { $0.0 < $1.0 }
    }
}

public final class PDFPageRef {
    public let document: PDFDocumentRef
    public let pageNumber: Int
    public let dictionary: PDFObjectRef
    private let record: PDFDocumentRef.Record
    public var rotationAngle: Int32 { (record.rotation + 360) % 360 }

    fileprivate init(document: PDFDocumentRef, number: Int, fields: PDFObjectRef, record: PDFDocumentRef.Record) {
        self.document = document
        pageNumber = number
        dictionary = fields
        self.record = record
    }

    public func getBoxRect(_ box: PDFDisplayBox) -> CGRect { bounds2D(box).platform }

    public func bounds2D(_ box: PDFDisplayBox) -> Rect2D {
        switch box {
        case .mediaBox: record.media
        case .cropBox: record.crop
        case .trimBox: dictionary.box("TrimBox") ?? record.crop
        case .bleedBox: dictionary.box("BleedBox") ?? record.crop
        case .artBox: dictionary.box("ArtBox") ?? record.crop
        }
    }
}

extension PDFDocumentRef {
    convenience init(protected bytes: Data, password: String?) throws {
        try self.init(store: PDFObjectStore.authenticatedIndex(bytes, credential: PDFCredential(password ?? "")))
    }

    var usesZoom: Bool {
        guard let rules = catalog["OCProperties"]?["D"]?["AS"] else { return false }
        for i in 0..<min(rules.count ?? 0, 4096) {
            guard let rule = rules[i], rule["Event"]?.name == "View", let keys = rule["Category"] else { continue }
            for j in 0..<min(keys.count ?? 0, 32) where keys[j]?.name == "Zoom" { return true }
        }
        return false
    }
}

extension PDFObjectRef: Hashable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.owner == rhs.owner && lhs.value.range == rhs.value.range
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(store))
        hasher.combine(owner)
        hasher.combine(value.range)
    }
}

@_spi(PDFRendering) extension PDFObjectRef {
    public enum Kind { case null, boolean, integer, real, name, string, array, dictionary, stream, invalid }

    public var kind: Kind {
        if value.isStream { return .stream }
        if value.dictionary != nil { return .dictionary }
        if value.array != nil { return .array }
        if value.name != nil { return .name }
        if value.integer != nil { return .integer }
        if value.raw.first == 40 || value.raw.first == 60 { return .string }
        if value.raw == Data("null".utf8) { return .null }
        if boolean != nil { return .boolean }
        return number == nil ? .invalid : .real
    }

    public var flag: Bool? { boolean }

    private func checkCopyAccess() throws {
        if let protection = store.authenticatedProtection,
           !PDFAccessPermissions(protection: protection).includes(.allowsContentCopying) {
            throw PDFUnsupported("copy denied")
        }
    }

    public func stringData() throws -> Data {
        try checkCopyAccess()
        return try stringBytes(limit: 32 << 20)
    }

    public func streamData(format: inout ImagePayloadFormat) throws -> Data {
        try checkCopyAccess()
        guard kind == .stream else { throw PDFUnsupported("expected stream") }
        format = .raw
        return try imagePayload(format: &format)
    }
}

@_spi(PDFRendering) extension PDFPageRef {
    public func contentData() throws -> Data {
        guard document.allowsCopying else { throw PDFUnsupported("copy denied") }
        return try dictionary.pageContent()
    }

    public func resources(named name: String) -> PDFObjectRef? {
        var node: PDFObjectRef? = dictionary
        for _ in 0..<64 {
            guard let current = node else { return nil }
            if let resources = current["Resources"] { return resources[name] }
            node = current["Parent"]
        }
        return nil
    }
}

extension PDFPageLabels {
    public static func read(pageCount: Int, pageAt: (Int) -> PDFPageRef?) throws(LabelError) -> [LabelRange] {
        var sources = [ObjectIdentifier: (PDFDocumentRef, [LabelRange])]()
        return try combine(pageCount: pageCount) { index throws(LabelError) in
            guard let page = pageAt(index) else { return nil }
            let key = ObjectIdentifier(page.document)
            if sources[key] == nil {
                do { sources[key] = (page.document, try page.document.labelRanges()) }
                catch { throw LabelError.unsupportedPDFEdit }
            }
            return (page.pageNumber - 1, sources[key]?.1 ?? [])
        }
    }

    public static func display(in source: PDFDocumentRef) throws(LabelError) -> [String] {
        do { return try display(pageCount: source.numberOfPages, ranges: source.labelRanges()) }
        catch { throw LabelError.unsupportedPDFEdit }
    }
}
