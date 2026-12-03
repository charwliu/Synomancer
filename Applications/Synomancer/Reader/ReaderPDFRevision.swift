import Foundation

struct ReaderPDFRevision: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let bookID: String
    let parentID: String?
    let file: ReaderFileIdentity
    let pages: [String]
    let createdAt: Date
    var libraryGeneration: Int?

    static let maximumPages = 12_000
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

    static func valid(_ value: String) -> Bool {
        if let number = value.split(separator: "-").last, value.hasPrefix("original-"),
           let index = Int(number), index >= 0, index < ReaderPDFRevision.maximumPages,
           value == originalID(at: index) { return true }
        return UUID(uuidString: value) != nil
    }
}
