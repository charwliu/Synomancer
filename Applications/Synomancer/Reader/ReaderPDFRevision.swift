import Foundation
import class PDFPageProgram.PDFEditingDocument

struct ReaderPDFRevision: Codable, Equatable, Identifiable, Sendable {
    static func resizePages(_ ids: Set<String>, in pageIDs: [String], to size: CGSize, file: URL) throws {
        let data = try Data(contentsOf: file)
        guard !ids.isEmpty, ids.isSubset(of: pageIDs), Set(pageIDs).count == pageIDs.count,
              PDFCatalogSource(url: file, data: data)?.pageCount == pageIDs.count else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        let pages = pageIDs.indices.compactMap { ids.contains(pageIDs[$0]) ? $0 + 1 : nil }
        let updated: Data
        do { updated = try PDFEditingDocument.resizing(data, pages: pages, to: size) }
        catch is CancellationError { throw CancellationError() }
        catch { throw ReaderFailure.unsupportedPDFEdit }
        try Task.checkCancellation()
        try updated.write(to: file, options: .atomic)
    }

    let id: String
    let bookID: String
    let parentID: String?
    let file: ReaderFileIdentity
    let pages: [String]
    let createdAt: Date
    var libraryGeneration: Int?
    var embeddedAnnotations: [ReaderPDFEmbeddedAnnotation]?
    var restoredCitationSources: [ReaderRestoredBookSource]?
    // Absent on legacy records backed by CloudKit file assets.
    var folderBacked: Bool?
    // Keep the immutable file identity available for a reference from an offline device.
    var retired: Bool?
    var details: ReaderRevisionDetails?

    static let maximumPages = 12_000
}

struct ReaderPDFEmbeddedAnnotation: Codable, Hashable, Sendable {
    let id: String
    let pageID: String
    let version: String
    var nativeOriginID: String?
    var embeddedID: String?

    var name: String { embeddedID ?? id }

    var isValid: Bool {
        (UUID(uuidString: id) != nil || ReaderCloudMerge.isFingerprint(id))
            && (UUID(uuidString: name) != nil || ReaderCloudMerge.isFingerprint(name))
            && (nativeOriginID.map(ReaderCloudMerge.isFingerprint) ?? true)
            && ReaderPDFAnnotationVersion.counter(of: version) != nil
    }

    static func valid(_ entries: [Self], on pages: [String]) -> Bool {
        entries.isEmpty || valid(entries, on: ReaderPDFPageOrder(pages))
    }

    static func valid(_ entries: [Self], on order: ReaderPDFPageOrder) -> Bool {
        var ids = Set<String>()
        var names = Set<String>()
        return entries.allSatisfy {
            $0.isValid && order.indices[$0.pageID] != nil &&
                ids.insert($0.id).inserted && names.insert($0.name).inserted
        }
    }
}

enum ReaderPDFAnnotationVersion {
    static func counter(of version: String) -> UInt64? {
        guard version.utf8.count == 54, version.hasPrefix("p"), version.dropFirst(17).first == "-",
              UUID(uuidString: String(version.dropFirst(18))) != nil,
              let count = UInt64(version.dropFirst().prefix(16), radix: 16), count > 0 else { return nil }
        return count
    }

    static func next(after versions: [String]) throws -> String {
        let count = versions.compactMap(counter(of:)).max() ?? 0
        guard count < UInt64.max else { throw ReaderFailure.invalidCloudData }
        return String(format: "p%016llx-", count + 1) + UUID().uuidString
    }
}

struct ReaderPDFAnnotationPresentation: Sendable {
    let marks: [ReaderPDFMark]
    let waitingFor: Set<String>
    let committedWhileWaiting: [ReaderPDFMark]
}

struct ReaderPendingPDFEdit: Codable, Identifiable, Sendable {
    let id: UUID
    let scope: ReaderBookGeneration
    let parentID: String?
    let command: ReaderPDFEditing.Command
    let pages: [String]
    let input: ReaderFileIdentity
    let inserted: ReaderFileIdentity?
    let createdAt: Date
    var embeddedAnnotations: [ReaderPDFEmbeddedAnnotation]?
    var prepared: ReaderPDFRevision?
    var requiresManualRetry: Bool?

    var editsOutline: Bool {
        if case .outline = command { return true }
        return false
    }
    // Local queue only. Never serialize folder authorization into a synced revision.
    var destination: Destination?

    struct Destination: Codable, Equatable, Sendable {
        let location: String?
        let bookmarkDigest: Data?
    }

    static let directory = "Pending PDF Edits"
    static let inputName = "Input.pdf"
    static let insertedName = "Inserted.pdf"
    static let outputName = "Output.pdf"
}

struct ReaderPDFEditResult: Sendable {
    let revision: ReaderPDFRevision
    let selected: Bool
}

struct ReaderFileIdentity: Codable, Equatable, Sendable {
    let fingerprint: String
    let bytes: Int64

    init(fingerprint: String, bytes: Int64) {
        self.fingerprint = fingerprint
        self.bytes = bytes
    }

    init(_ book: ReaderBook) {
        fingerprint = book.id
        bytes = book.bytes
    }

    var isValid: Bool {
        ReaderCloudMerge.isFingerprint(fingerprint) && (1...ReaderLibrary.maximumBookSize).contains(bytes)
    }
}

/// Keep the ordered IDs and their reverse lookup together across revision changes.
struct ReaderPDFPageOrder: Sendable {
    let ids: [String]
    let indices: [String: Int]

    init(_ ids: [String]) {
        self.ids = ids
        indices = Dictionary(ids.enumerated().lazy.map { ($0.element, $0.offset) },
                             uniquingKeysWith: { first, _ in first })
    }

    func index(for location: ReaderLocation) -> Int? {
        ReaderPDFAnchor.pageID(for: location).flatMap { indices[$0] }
    }

    func index(for mark: ReaderPDFMark) -> Int? {
        indices[mark.pageID ?? ReaderPDFAnchor.originalID(at: mark.pageIndex)]
    }
}

enum ReaderPDFAnchor {
    static func originalID(at index: Int) -> String { "original-\(index)" }

    static func originalPages(count: Int) -> [String] {
        (0..<count).map(originalID(at:))
    }

    static func index(in pages: [String], id: String?, legacyIndex: Int?) -> Int? {
        if let id { return pages.firstIndex(of: id) }
        if let legacyIndex { return pages.firstIndex(of: originalID(at: legacyIndex)) }
        return nil
    }

    static func pageID(for location: ReaderLocation) -> String? {
        location.pdfPageID ?? location.pageIndex.map(originalID(at:))
    }

    static func nearbyIndex(in pages: [String], location: ReaderLocation?) -> Int {
        guard !pages.isEmpty, let location else { return 0 }
        if let fraction = location.progression, fraction.isFinite, (0...1).contains(fraction) {
            return max(0, Int(ceil(fraction * Double(pages.count))) - 1)
        }
        return min(max(0, location.pageIndex ?? 0), pages.count - 1)
    }

    static func originalIndex(of value: String) -> Int? {
        if let number = value.split(separator: "-").last, value.hasPrefix("original-"),
           let index = Int(number), index >= 0, index < ReaderPDFRevision.maximumPages,
           value == originalID(at: index) { return index }
        return nil
    }

    static func valid(_ value: String) -> Bool {
        originalIndex(of: value) != nil || UUID(uuidString: value) != nil
    }
}
