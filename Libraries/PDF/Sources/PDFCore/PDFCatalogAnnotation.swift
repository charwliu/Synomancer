import PDFObjectStore
import Foundation

/// Import uses unrotated PDF user space. Keep source array positions even
/// when links, widgets or protected entries are not editable library marks.
public struct PDFCatalogAnnotation: Sendable {
    public let index: Int
    public let identity: String
    public let name: String?
    public let subtype: String
    public let bounds: CGRect
    public let flags: Int
    public let contents: String
    public let author: String?
    public let created: Date?
    public let modified: Date?
    public let reviewHistory: [Review]
    public var review: Review? { reviewHistory.last }

    public struct Review: Codable, Equatable, Sendable {
        public enum State: String, Codable, CaseIterable, Sendable {
            case accepted = "Accepted"
            case rejected = "Rejected"
            case cancelled = "Cancelled"
            case completed = "Completed"
            case reset = "None"
        }

        public let state: State
        public var completed: Bool { state == .completed }
        public let author: String?
        public let date: Date?

        public init(completed: Bool, author: String?, date: Date?) {
            self.init(state: completed ? .completed : .reset, author: author, date: date)
        }

        public init(state: State, author: String?, date: Date?) {
            self.state = state
            self.author = author
            self.date = date
        }
    }

    public static let snapshotSubtypes: Set<String> = [
        "Highlight", "Underline", "Squiggly", "StrikeOut", "Redact", "Text", "Ink", "Square",
        "Circle", "Line", "FreeText", "Stamp", "PolyLine", "Polygon"
    ]

    package static func string(_ key: String, in entry: PDFObjectRef, limit: Int = 65536) -> String? {
        guard let bytes = try? entry[key]?.stringBytes(limit: limit) else { return nil }
        return try? PageSpan.decodePDFString(bytes)
    }

    static func read(_ entry: PDFObjectRef, index: Int, name: String?, unique: Bool, history: [Review]) -> Self? {
        guard let fields = entry.value.dictionary, let subtype = entry["Subtype"]?.name,
              snapshotSubtypes.contains(subtype), fields["A"] == nil, fields["AA"] == nil,
              let flags = fields["F"] == nil ? 0 : entry["F"]?.integer,
              flags >= 0, flags & 0x2C0 == 0,
              let r = try? entry.coordinates("Rect", count: 4), r.allSatisfy({ abs($0) <= 10_000_000 }) else { return nil }
        let bounds = CGRect(x: r[0], y: r[1], width: r[2] - r[0], height: r[3] - r[1]).standardized
        guard !bounds.isEmpty else { return nil }
        let contents = string("Contents", in: entry)
        guard contents != nil || fields["Contents"] == nil,
              (contents?.utf8.count ?? 0) <= 32768 else { return nil }
        let identity: String
        if let name, !name.isEmpty, unique { identity = "name:\(name)" }
        else { identity = "index:\(index)" }
        return Self(index: index, identity: identity, name: name, subtype: subtype, bounds: bounds, flags: flags,
                    contents: contents ?? "", author: string("T", in: entry, limit: 1024),
                    created: entry.date("CreationDate"), modified: entry.date("M"), reviewHistory: history)
    }

    public static func reviewReplies(in dictionary: PDFObjectRef) -> (parents: [Int: Int], states: [Int: Review]) {
        let result = reviewThreads(in: dictionary)
        return (result.parents, result.history.compactMapValues { $0.last })
    }

    public static func reviewHistory(in dictionary: PDFObjectRef) -> [Int: [Review]] {
        reviewThreads(in: dictionary).history
    }

    static func reviewThreads(in dictionary: PDFObjectRef) -> (parents: [Int: Int], history: [Int: [Review]]) {
        guard let records = dictionary["Annots"], let count = records.value.array?.count,
              count <= 1_000_000 else { return ([:], [:]) }
        var indices = [ResourceDict: Int]()
        for i in 0..<count {
            if let entry = records[i] { indices[.stored(entry)] = i }
        }
        return PDFPageRef.reviews(indices)
    }

    package static func reviewThreads(targets: [Int: Int], states: [Int: Review])
        -> (parents: [Int: Int], history: [Int: [Review]]) {
        sortedThreads(resolve(targets: targets, states: states))
    }

    private static func sortedThreads(_ records: (parents: [Int: Int], states: [Int: Review]))
        -> (parents: [Int: Int], history: [Int: [Review]]) {
        let indices = records.parents.keys.sorted {
            (records.states[$0]?.date ?? .distantPast, $0) < (records.states[$1]?.date ?? .distantPast, $1)
        }
        var history = [Int: [Review]]()
        for i in indices {
            if let parent = records.parents[i], let review = records.states[i] {
                history[parent, default: []].append(review)
            }
        }
        return (records.parents, history)
    }

    private static func resolve(targets: [Int: Int], states: [Int: Review])
        -> (parents: [Int: Int], states: [Int: Review]) {
        var parents: [Int: Int] = [:]
        var invalid = Set<Int>()
        for index in states.keys {
            var chain = Set<Int>()
            var target = index
            // A subsequent review can reply to the previous review instead of the original mark.
            while let next = targets[target], !invalid.contains(target) {
                guard chain.insert(target).inserted else { break }
                target = parents[target] ?? next
            }
            guard targets[target] == nil else { invalid.formUnion(chain); continue }
            for reply in chain { parents[reply] = target }
        }
        return (parents, states)
    }

}

extension PDFPageRef {
    package func catalogAnnotations(inspectName: ((String) throws -> Void)?,
                                    _ body: (PDFCatalogAnnotation, PDFObjectRef) throws -> Void) throws {
        try Task.checkCancellation()
        guard let items = dictionary["Annots"], items.kind != .null else { return }
        guard let count = items.value.array?.count, count <= 1_000_000 else { throw CocoaError(.fileReadCorruptFile) }
        var entries = [(PDFObjectRef, String?)]()
        var indices = [ResourceDict: Int]()
        var counts = [String: Int]()
        var remaining = 32 << 20
        for i in 0..<count {
            if i.isMultiple(of: 256) { try Task.checkCancellation() }
            guard let item = items[i], item.value.dictionary != nil else { throw CocoaError(.fileReadCorruptFile) }
            let name = PDFCatalogAnnotation.string("NM", in: item)
            if let name {
                try inspectName?(name)
                remaining -= name.utf8.count
                guard remaining >= 0 else { throw CocoaError(.fileReadCorruptFile) }
                counts[name, default: 0] += 1
            }
            indices[.stored(item)] = i
            entries.append((item, name))
        }
        let replies = Self.reviews(indices)
        for (i, entry) in entries.enumerated() {
            try Task.checkCancellation()
            guard replies.parents[i] == nil,
                  let record = PDFCatalogAnnotation.read(entry.0, index: i, name: entry.1,
                      unique: entry.1.flatMap { counts[$0] } == 1, history: replies.history[i] ?? []) else { continue }
            try body(record, entry.0)
        }
    }
}

extension PDFDocumentRef {
    /// A locked file may be cataloged, but never inspected using an unauthenticated index.
    package static func catalogReference(_ data: Data) throws -> (document: PDFDocumentRef?, encrypted: Bool) {
        do {
            return (try PDFDocumentRef(data: data), false)
        } catch PDFObjectError.protectedDocument {
            guard PDFProtection.specialMode(data) != nil else { throw PDFUnsupported("unsupported protection") }
            return ((try? PDFReadingSnapshot(data: data))?.documentRef, true)
        }
    }
}
