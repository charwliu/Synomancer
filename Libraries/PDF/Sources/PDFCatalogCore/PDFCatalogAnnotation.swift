import CoreGraphics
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

    static func string(_ key: String, in entry: CGPDFDictionaryRef, limit: Int = 65536) -> String? {
        var value: CGPDFStringRef?
        guard CGPDFDictionaryGetString(entry, key, &value), let value, CGPDFStringGetLength(value) <= limit else {
            return nil
        }
        return CGPDFStringCopyTextString(value) as String?
    }

    private static func pdfDate(_ key: String, in entry: CGPDFDictionaryRef) -> Date? {
        var value: CGPDFStringRef?
        guard CGPDFDictionaryGetString(entry, key, &value), let value, CGPDFStringGetLength(value) <= 128 else {
            return nil
        }
        return CGPDFStringCopyDate(value) as Date?
    }

    static func read(_ entry: CGPDFDictionaryRef, index: Int, name: String?, unique: Bool, history: [Review]) -> Self? {
        var raw: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(entry, "Subtype", &raw), let raw else { return nil }
        let subtype = String(cString: raw)
        guard PDFCatalogSource.snapshotSubtypes.contains(subtype) else { return nil }
        var flags = 0
        if CGPDFDictionaryGetObject(entry, "F", nil) {
            guard CGPDFDictionaryGetInteger(entry, "F", &flags), flags >= 0 else { return nil }
        }
        guard flags & 0x2C0 == 0, !CGPDFDictionaryGetObject(entry, "A", nil),
              !CGPDFDictionaryGetObject(entry, "AA", nil) else { return nil }
        var rect: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(entry, "Rect", &rect), let rect, CGPDFArrayGetCount(rect) == 4 else { return nil }
        var r = [CGFloat](repeating: 0, count: 4)
        for i in r.indices {
            guard CGPDFArrayGetNumber(rect, i, &r[i]), abs(r[i]) <= 10_000_000 else { return nil }
        }
        let bounds = CGRect(x: r[0], y: r[1], width: r[2] - r[0], height: r[3] - r[1]).standardized
        guard !bounds.isEmpty else { return nil }
        let contents = string("Contents", in: entry)
        guard contents != nil || !CGPDFDictionaryGetObject(entry, "Contents", nil),
              (contents?.utf8.count ?? 0) <= 32768 else { return nil }
        let identity: String
        if let name, !name.isEmpty, unique { identity = "name:\(name)" }
        else { identity = "index:\(index)" }
        return Self(index: index, identity: identity, name: name, subtype: subtype, bounds: bounds, flags: flags,
                    contents: contents ?? "", author: string("T", in: entry, limit: 1024),
                    created: pdfDate("CreationDate", in: entry), modified: pdfDate("M", in: entry), reviewHistory: history)
    }

    public static func reviewReplies(in dictionary: CGPDFDictionaryRef) -> (parents: [Int: Int], states: [Int: Review]) {
        let records = reviewRecords(in: dictionary)
        var latest = [Int: Int]()
        for (index, parent) in records.parents {
            let date = records.states[index]?.date ?? .distantPast
            if let prior = latest[parent], (records.states[prior]?.date ?? .distantPast, prior) > (date, index) { continue }
            latest[parent] = index
        }
        return (records.parents, latest.compactMapValues { records.states[$0] })
    }

    /// Resolve chained status replies once, ignoring cycles. Page array order
    /// breaks ties because ordinary PDF timestamps only have second precision.
    public static func reviewHistory(in dictionary: CGPDFDictionaryRef) -> [Int: [Review]] {
        reviewThreads(in: dictionary).history
    }

    fileprivate static func reviewThreads(in dictionary: CGPDFDictionaryRef) -> (parents: [Int: Int], history: [Int: [Review]]) {
        sortedThreads(reviewRecords(in: dictionary))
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

    private static func reviewRecords(in dictionary: CGPDFDictionaryRef) -> (parents: [Int: Int], states: [Int: Review]) {
        var annotations: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dictionary, "Annots", &annotations), let annotations else { return ([:], [:]) }
        var dictionaries: [CGPDFDictionaryRef: Int] = [:]
        for index in 0..<CGPDFArrayGetCount(annotations) {
            var entry: CGPDFDictionaryRef?
            if CGPDFArrayGetDictionary(annotations, index, &entry), let entry { dictionaries[entry] = index }
        }
        var targets: [Int: Int] = [:]
        var states: [Int: Review] = [:]
        for (entry, index) in dictionaries {
            var parent: CGPDFDictionaryRef?
            var subtype: UnsafePointer<CChar>?
            guard CGPDFDictionaryGetName(entry, "Subtype", &subtype), let subtype, String(cString: subtype) == "Text",
                  string("StateModel", in: entry) == "Review",
                  CGPDFDictionaryGetDictionary(entry, "IRT", &parent), let parent, let target = dictionaries[parent],
                  target != index else { continue }
            targets[index] = target
            let author = string("T", in: entry)
            let state = string("State", in: entry, limit: 64).flatMap(Review.State.init(rawValue:)) ?? .reset
            states[index] = Review(state: state, author: author.flatMap { $0.utf8.count <= 512 ? $0 : nil },
                                   date: pdfDate("M", in: entry) ?? pdfDate("CreationDate", in: entry))
        }
        return resolve(targets: targets, states: states)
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

extension PDFCatalogSource {
    /// The dictionary is borrowed only for the duration of the callback.
    public func forEachAnnotation(on pageNumber: Int,
                                  inspectName: ((String) throws -> Void)? = nil,
                                  _ body: (PDFCatalogAnnotation, CGPDFDictionaryRef) throws -> Void) throws {
        try Task.checkCancellation()
        guard !isLocked, !isEncrypted, let page = document.page(at: pageNumber),
              let dictionary = page.dictionary else { throw CocoaError(.fileReadCorruptFile) }
        defer { withExtendedLifetime(page) {} }
        var items: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dictionary, "Annots", &items), let items else { return }
        let count = CGPDFArrayGetCount(items)
        guard count <= 1_000_000 else { throw CocoaError(.fileReadCorruptFile) }
        var entries = [(CGPDFDictionaryRef, String?)]()
        var counts = [String: Int]()
        var remaining = 32 << 20
        for i in 0..<count {
            if i.isMultiple(of: 256) { try Task.checkCancellation() }
            var item: CGPDFDictionaryRef?
            guard CGPDFArrayGetDictionary(items, i, &item), let item else { throw CocoaError(.fileReadCorruptFile) }
            let name = PDFCatalogAnnotation.string("NM", in: item)
            if let name {
                try inspectName?(name)
                remaining -= name.utf8.count
                guard remaining >= 0 else { throw CocoaError(.fileReadCorruptFile) }
                counts[name, default: 0] += 1
            }
            entries.append((item, name))
        }
        let replies = PDFCatalogAnnotation.reviewThreads(in: dictionary)
        for (i, entry) in entries.enumerated() {
            try Task.checkCancellation()
            guard replies.parents[i] == nil,
                  let record = PDFCatalogAnnotation.read(entry.0, index: i, name: entry.1,
                      unique: entry.1.flatMap { counts[$0] } == 1, history: replies.history[i] ?? []) else { continue }
            try body(record, entry.0)
        }
    }
}
