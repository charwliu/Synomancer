import EBookSystemRenderer
import EBookLayout
import CoreGraphics
import CryptoKit
import FileProvider
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ReaderFormat: String, Codable, CaseIterable, Sendable {
    case pdf, epub, azw3, mobi

    var contentType: UTType {
        switch self {
        case .pdf: .pdf
        case .epub: .epub
        case .azw3: UTType(importedAs: "xyz.vixal.kindle-azw3", conformingTo: .data)
        case .mobi: UTType(importedAs: "xyz.vixal.mobipocket", conformingTo: .data)
        }
    }
}

enum ReaderStatus: String, Codable, CaseIterable, Identifiable, Sendable {
    case unread, wantToRead, reading, finished

    var id: Self { self }

    var name: String {
        switch self {
        case .unread: String(appLocalized: "Not Started")
        case .wantToRead: String(appLocalized: "Want to Read")
        case .reading: String(appLocalized: "Reading")
        case .finished: String(appLocalized: "Finished")
        }
    }

    var readingProgressOrder: Int {
        switch self {
        case .unread: 0
        case .wantToRead: 1
        case .reading: 2
        case .finished: 3
        }
    }
}

struct ReaderManualStatusRevision: Codable, Comparable, Sendable {
    let sequence: Int64
    let id: UUID

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.sequence, lhs.id.uuidString) < (rhs.sequence, rhs.id.uuidString)
    }
}

struct ReaderStatusObservation: Equatable, Sendable {
    let manualRevision: ReaderManualStatusRevision?
}

struct ReaderLocation: Codable, Equatable, Sendable {
    var schemaVersion = 1
    var pageIndex: Int?
    var pdfPageID: String?
    var selector: String?
    var resource: String?
    var spineID: String?
    var chapterPath: String?
    var selectorVersion: Int?
    var publicationRevision: String?
    var quote: String?
    var quoteExtent: ReaderQuoteExtent?
    var prefix: String?
    var suffix: String?
    var progression: Double?
    var sectionProgression: Double?
    var reachedPublicationEnd: Bool?
    var pagePoint: ReaderPagePoint?
    var kf8Source: KF8SourceRange?
    var epubRangeEnd: EPUBRangeEnd?
    var pdfPagePoint: ReaderPDFPagePoint?
    var epubPanel: EBookPanelAnchor?

    func matchesLocationFromOlderReader(_ older: Self) -> Bool {
        var comparable = self
        if older.epubPanel == nil { comparable.epubPanel = nil }
        return comparable == older
    }

    var mayHaveTruncatedQuote: Bool {
        guard let quote else { return false }
        let count = quote.utf16.count
        // Before quoteExtent, a selection stored at most 768 UTF-16 units.
        return quoteExtent.map { $0.length > count } ?? (count == 768)
    }
}

struct EBookPanelAnchor: Codable, Equatable, Sendable {
    let locator: EBookPanelLocator
    let detailed: Bool
}

struct EPUBRangeEnd: Codable, Equatable, Sendable {
    let selector: String
    let resource: String
    let spineID: String
    let textDigest: String
    var kf8Source: KF8SourcePoint? = nil
}

struct ReaderQuoteExtent: Codable, Equatable, Sendable {
    let length: Int
    let tail: String
    let checksum: UInt32
}

typealias ReaderPagePoint = LayoutPagePoint

struct ReaderPDFPagePoint: Codable, Equatable, Sendable {
    let x: Double
    let y: Double
    let displayBox: Int
}

struct ReaderPositionRequest: Equatable {
    let id = UUID()
    let location: ReaderLocation
}

struct ReaderPositionVersion: Codable, Equatable, Sendable {
    let deviceID: String
    let sequence: Int64

    var isValid: Bool { Self.validDevice(deviceID) && sequence > 0 }

    static func validDevice(_ value: String) -> Bool {
        if UUID(uuidString: value)?.uuidString == value { return true }
        return value.hasPrefix("legacy-") && ReaderCloudMerge.isFingerprint(String(value.dropFirst(7)))
    }
}

struct ReaderPositionRevision: Codable, Equatable, Sendable {
    let version: ReaderPositionVersion
    let basedOn: ReaderPositionVersion?
    let observed: [String: Int64]

    var isValid: Bool {
        version.isValid &&
            observed.allSatisfy { ReaderPositionVersion.validDevice($0.key) && $0.value > 0 } &&
            observed[version.deviceID, default: 0] < version.sequence &&
            (basedOn.map { $0.isValid && observed[$0.deviceID, default: 0] >= $0.sequence } ?? true)
    }
}

struct ReaderPositionCandidate: Codable, Equatable, Sendable {
    let location: ReaderLocation
    let lastReadAt: Date?
    let revision: ReaderPositionRevision?

    func version() throws -> ReaderPositionVersion {
        if let revision { return revision.version }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let fingerprint = SHA256.hash(data: try encoder.encode(self)).map { String(format: "%02x", $0) }.joined()
        return ReaderPositionVersion(deviceID: "legacy-\(fingerprint)", sequence: 1)
    }

    func observe(in versions: inout [String: Int64]) throws {
        versions.merge(revision?.observed ?? [:], uniquingKeysWith: max)
        let version = try version()
        versions[version.deviceID] = max(versions[version.deviceID, default: 0], version.sequence)
    }

    static func reconcile(_ candidates: [Self]) throws -> [Self] {
        let stamped = try candidates.map { ($0, try $0.version()) }
        let remaining = stamped.filter { item in
            !stamped.contains { other in
                guard item.1 != other.1 else { return false }
                return (item.1.deviceID == other.1.deviceID && item.1.sequence < other.1.sequence) ||
                    (other.0.revision?.observed[item.1.deviceID] ?? 0) >= item.1.sequence
            }
        }.sorted { left, right in
            let lhs = left.0.lastReadAt ?? .distantPast
            let rhs = right.0.lastReadAt ?? .distantPast
            if lhs != rhs { return lhs > rhs }
            return (left.1.deviceID, left.1.sequence) > (right.1.deviceID, right.1.sequence)
        }
        guard candidates.isEmpty || !remaining.isEmpty else { throw ReaderFailure.invalidCloudData }
        var result: [Self] = []
        for (candidate, version) in remaining {
            if candidate.location.epubPanel == nil, remaining.contains(where: { other, otherVersion in
                otherVersion == version && other.location.epubPanel != nil &&
                    other.location.matchesLocationFromOlderReader(candidate.location)
            }) { continue }
            if !result.contains(where: { $0.location == candidate.location }) {
                result.append(candidate)
                if result.count == 2 { break }
            }
        }
        return result
    }
}

struct ReaderPositionBasis: Equatable, Sendable {
    var current: ReaderPositionCandidate?
    var resolving: ReaderPositionCandidate?
}

struct ReaderPublicationMetadata: Sendable {
    static let maximumCoverBytes = 48 * 1024
    static let maximumCoverSize = CGSize(width: 144, height: 320)

    static func fittedCoverSize(_ size: CGSize) -> CGSize {
        let scale = min(maximumCoverSize.width / size.width, maximumCoverSize.height / size.height)
        return CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
    }

    static func isDisplayableCover(_ data: Data) -> Bool {
        guard data.count <= maximumCoverBytes, let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              let dimensions = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = dimensions[kCGImagePropertyPixelWidth] as? Int,
              let height = dimensions[kCGImagePropertyPixelHeight] as? Int else { return false }
        return (1...Int(maximumCoverSize.width)).contains(width) && (1...Int(maximumCoverSize.height)).contains(height)
    }

    static func makeCoverPreview(_ data: Data) -> Data? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawWidth = properties[kCGImagePropertyPixelWidth] as? Int,
              let rawHeight = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...32_768).contains(rawWidth), (1...32_768).contains(rawHeight),
              rawWidth * rawHeight <= 32_000_000 else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let swapsAxes = (5...8).contains(orientation)
        let size = fittedCoverSize(CGSize(width: swapsAxes ? rawHeight : rawWidth, height: swapsAxes ? rawWidth : rawHeight))
        let targetWidth = Int(size.width)
        let targetHeight = Int(size.height)
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(targetWidth, targetHeight)
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options),
              let canvas = CGContext(data: nil, width: targetWidth, height: targetHeight, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
        canvas.setFillColor(CGColor(gray: 1, alpha: 1))
        canvas.fill(bounds)
        canvas.draw(image, in: bounds)
        guard let cover = canvas.makeImage() else { return nil }
        return encodeCoverPreview(cover)
    }

    static func encodeCoverPreview(_ cover: CGImage) -> Data? {
        guard (1...Int(maximumCoverSize.width)).contains(cover.width),
              (1...Int(maximumCoverSize.height)).contains(cover.height) else { return nil }
        let buffer = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(buffer, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cover, [kCGImageDestinationLossyCompressionQuality: 0.70] as CFDictionary)
        guard CGImageDestinationFinalize(destination), buffer.length <= ReaderPublicationMetadata.maximumCoverBytes else {
            return nil
        }
        return buffer as Data
    }

    let title: String?
    let author: String?
    let language: String?
    let coverPreview: Data?

    init(title: String?, author: String?, language: String? = nil, coverPreview: Data? = nil) {
        self.title = title
        self.author = author
        self.language = language
        self.coverPreview = coverPreview
    }

    init(title: String?, author: String?, language: String?, encodedCover: String?) {
        let cover = encodedCover.flatMap { encoded in
            encoded.utf8.count <= Self.maximumCoverBytes / 3 * 4 ? Data(base64Encoded: encoded) : nil
        }
        self.init(title: title, author: author, language: language, coverPreview: cover)
    }
}

struct ReaderDerivedEPUB: Codable, Equatable, Identifiable, Sendable {
    static let directory = "Derived EPUBs"
    let id: String
    let bookID: String
    let file: ReaderFileIdentity
    let converter: String
    var folderBacked: Bool?
    let createdAt: Date
    let libraryGeneration: Int?
    var restoredCitationSources: [ReaderRestoredBookSource]? = nil
    var details: ReaderRevisionDetails?
    var generation: ReaderBookGeneration { .init(bookID: bookID, number: libraryGeneration ?? 0) }
}

struct ReaderRevisionDetails: Codable, Equatable, Sendable {
    let title: String
    let note: String

    init(title: String, note: String) {
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isValid: Bool { title.utf8.count <= 256 && note.utf8.count <= 2_048 }
    var customTitle: String? { title.isEmpty ? nil : title }
}

struct ReaderBook: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let format: ReaderFormat
    let bytes: Int64
    let addedAt: Date
    var title: String
    var author: String
    var originalTitle: String?
    var pdfImportName: String?
    var originalAuthor: String?
    var language: String?
    var status: ReaderStatus = .unread
    var manualStatusRevision: ReaderManualStatusRevision?
    var lastReadAt: Date?
    var location: ReaderLocation?
    var alternateLocation: ReaderLocation?
    var positionRevision: ReaderPositionRevision?
    var alternatePositionRevision: ReaderPositionRevision?
    var alternateLastReadAt: Date?
    var removedAt: Date?
    var requiresPassword = false
    // Encryption also applies to PDFs that open without a user password.
    var pdfEncrypted: Bool?
    var coverPreview: Data?
    var metadataEdited: Bool?
    // A missing value is a record written by clients that uploaded before publishing the book.
    var originalFileUploaded: Bool?
    var pdfRevisionID: String?
    var supersededByPDFOriginal: String?
    var previousPDFOriginal: ReaderBookGeneration?
    var promotedPDFRevisionID: String?
    // Selecting the original explicitly survives updates from clients that omit this field.
    var preferredEditionID: String?
    var epubRevisionID: String? { preferredEditionID == id ? nil : preferredEditionID }
    var libraryGeneration: Int?
    var restoredCitationSources: [ReaderRestoredBookSource]?
    var nativePDFAnnotationVersion: Int?
    var nativePDFDrawingAnnotationsAdopted: Bool?
    var nativePDFInkGeometryAdopted: Bool?
    var nativePDFShapeGeometryAdopted: Bool?

    mutating func markStatus(_ status: ReaderStatus, after previous: ReaderManualStatusRevision? = nil) throws {
        let latest = max(manualStatusRevision?.sequence ?? 0, previous?.sequence ?? 0)
        guard latest < Int64.max else { throw ReaderFailure.invalidCloudData }
        self.status = status
        manualStatusRevision = .init(sequence: latest + 1, id: UUID())
    }

    mutating func applyPublicationMetadata(_ metadata: ReaderPublicationMetadata) {
        if let title = metadata.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            let original = String(title.prefix(512))
            originalTitle = original
            if metadataEdited != true { self.title = original }
        }
        if let author = metadata.author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
            let original = String(author.prefix(512))
            originalAuthor = original
            if metadataEdited != true { self.author = original }
        }
        if let language = metadata.language, !language.isEmpty, language.utf8.count <= 128 { self.language = language }
        if pdfEncrypted != true, let cover = metadata.coverPreview, !cover.isEmpty,
           cover.count <= ReaderPublicationMetadata.maximumCoverBytes {
            coverPreview = cover
        }
    }

    mutating func recordPDFEncryption() {
        pdfEncrypted = true
        coverPreview = nil
    }

    var generation: ReaderBookGeneration { .init(bookID: id, number: libraryGeneration ?? 0) }

    var allowsPersistentAIHistory: Bool { !requiresPassword && pdfEncrypted != true }

    var primaryPosition: ReaderPositionCandidate? {
        location.map { .init(location: $0, lastReadAt: lastReadAt, revision: positionRevision) }
    }

    var alternatePosition: ReaderPositionCandidate? {
        alternateLocation.map { .init(location: $0, lastReadAt: alternateLastReadAt, revision: alternatePositionRevision) }
    }

    var readingPositions: [ReaderPositionCandidate] { [primaryPosition, alternatePosition].compactMap { $0 } }

    mutating func setReadingPositions(_ positions: [ReaderPositionCandidate]) {
        let primary = positions.first
        let alternate = positions.dropFirst().first
        location = primary?.location
        positionRevision = primary?.revision
        lastReadAt = primary?.lastReadAt
        alternateLocation = alternate?.location
        alternatePositionRevision = alternate?.revision
        alternateLastReadAt = alternate?.lastReadAt
    }
}

struct ReaderCollection: Codable, Identifiable, Equatable, Sendable {
    var id = UUID().uuidString
    var name: String
}

struct ReaderCollectionEntry: Codable, Identifiable, Equatable, Sendable {
    let collectionID: String
    let bookID: String
    var order: Double
    var libraryGeneration: Int?
    var orderKey: Data?

    var position: Data { orderKey ?? ReaderCollectionOrder.legacyKey(for: self) }
    var hasValidOrderKey: Bool {
        guard let orderKey else { return true }
        return orderKey.count > bookID.utf8.count + 1 && orderKey.last == 128
            && orderKey.dropLast().suffix(bookID.utf8.count).elementsEqual(bookID.utf8)
    }

    mutating func place(between lower: Self?, and upper: Self?) {
        orderKey = ReaderCollectionOrder.key(between: lower?.position, and: upper?.position, bookID: bookID)
        order = ReaderCollectionOrder.legacyOrder(between: lower?.order, and: upper?.order)
    }

    static func comesBefore(_ first: Self, _ second: Self) -> Bool {
        let left = first.position
        let right = second.position
        return left == right ? first.id < second.id : left.lexicographicallyPrecedes(right)
    }

    var id: String {
        let legacy = "\(collectionID):\(bookID)"
        return (libraryGeneration ?? 0) > 0 ? "\(legacy):\(libraryGeneration ?? 0)" : legacy
    }
}

struct ReaderBookmark: Codable, Identifiable, Equatable, Sendable {
    var id = UUID().uuidString
    let bookID: String
    let location: ReaderLocation
    var title: String
    var createdAt = Date()
    var libraryGeneration: Int?
    var hasCustomTitle: Bool?
}

/// Rebuild only when the book's bookmark list changes. PDF page IDs survive reordering.
struct ReaderBookmarkList: Sendable {
    let items: [ReaderBookmark]
    let pdfIDsByPage: [String: Set<String>]

    init(_ items: [ReaderBookmark]) {
        self.items = items
        var ids: [String: Set<String>] = [:]
        for bookmark in items {
            if let page = ReaderPDFAnchor.pageID(for: bookmark.location) {
                ids[page, default: []].insert(bookmark.id)
            }
        }
        pdfIDsByPage = ids
    }
}

struct ReaderPDFEditHistory {
    enum Entry {
        case revision(String?)
        case annotationDeletion([ReaderPDFMarkEdit])

        func annotationEdits(undo: Bool) -> [ReaderPDFMarkEdit]? {
            guard case .annotationDeletion(let edits) = self else { return nil }
            return undo ? edits.reversed().map(\.inverse) : edits
        }
    }

    private(set) var undo: [Entry] = []
    private(set) var redo: [Entry] = []

    func next(undoing: Bool) -> Entry? { undoing ? undo.last : redo.last }

    mutating func record(_ entry: Entry) {
        undo.append(entry)
        redo.removeAll()
    }

    mutating func complete(undoing: Bool, reverse: Entry) {
        if undoing {
            undo.removeLast()
            redo.append(reverse)
        } else {
            redo.removeLast()
            undo.append(reverse)
        }
    }

    mutating func discardRedo(for edits: [ReaderPDFMarkEdit]) {
        let changed = Set(edits.compactMap { ($0.after ?? $0.before)?.id })
        if redo.contains(where: {
            guard case .annotationDeletion(let operations) = $0 else { return false }
            return operations.contains { edit in
                guard let id = (edit.before ?? edit.after)?.id else { return false }
                return changed.contains(id)
            }
        }) { redo.removeAll() }
    }
}

struct ReaderTextMark: Codable, Identifiable, Equatable, Sendable {
    typealias Style = LayoutDecoration.Style
    typealias Color = LayoutDecoration.Color
    static var underlineInk: CGColor { LayoutDecoration.underlineInk.systemColor }

    var id = UUID().uuidString
    let bookID: String
    var location: ReaderLocation
    var color: Color
    var note = ""
    var createdAt = Date()
    var libraryGeneration: Int?
    var style: Style?
}

struct ReaderLibrarySnapshot: Sendable {
    private(set) var listRevision = UUID()
    private(set) var availabilityRevision = UUID()
    var books: [ReaderBook] = [] {
        didSet {
            listRevision = UUID()
            bookIndex = BookIndex()
        }
    }
    var collections: [ReaderCollection] = []
    var entries: [ReaderCollectionEntry] = [] { didSet { listRevision = UUID() } }
    var bookmarks: [ReaderBookmark] = []
    var localBooks: Set<String> = [] { didSet { availabilityRevision = UUID() } }
    var localOriginals: Set<String> = []
    var linkedOriginals: Set<String> = []
    var booksWithRemovableFiles: Set<String> = []
    var cloudBooks: Set<String> = []
    var hasRecoveredNotes = false

    // Snapshot copies share offsets until their books diverge. Never retain a
    // second copy of each book or build the index just to render a folder list.
    final class BookIndex: Sendable {
        @MainActor fileprivate var offsets: [String: Int]?
    }
    private(set) var bookIndex = BookIndex()

    @MainActor
    func book(id: String) -> ReaderBook? {
        if bookIndex.offsets == nil {
            var offsets = [String: Int](minimumCapacity: books.count)
            // Match the previous first-wins behavior for duplicate IDs.
            for i in books.indices.reversed() { offsets[books[i].id] = i }
            bookIndex.offsets = offsets
        }
        guard let offset = bookIndex.offsets?[id] else { return nil }
        return books[offset]
    }
}

// One result per window. Toolbar, grid, inspector and selection must agree on book order.
@MainActor
final class ReaderBookList {
    enum Shelf: Hashable {
        case all, reading, ebooks, pdf, wantToRead, finished, downloaded, deleted, notes, knowledge, para, collection(String)
        case myFiles, bookFolder(String?)
        case syncFolder(ReaderBookFolder.ListingScope)

        var bookFolderSelection: (location: String?, scope: ReaderBookFolder.ListingScope)? {
            switch self {
            case .bookFolder(let location): (location, .all)
            case .syncFolder(let scope): ("", scope)
            default: nil
            }
        }

        var isBookFolder: Bool { bookFolderSelection != nil }
    }

    enum Sort: String, CaseIterable {
        case recent, added, title, author, manual

        var name: String {
            switch self {
            case .recent: String(appLocalized: "Recently Read")
            case .added: String(appLocalized: "Recently Added")
            case .title: String(appLocalized: "Title")
            case .author: String(appLocalized: "Author")
            case .manual: String(appLocalized: "Manual")
            }
        }
    }

    final class Result {
        let books: [ReaderBook]
        let ids: [String]

        init(_ books: [ReaderBook]) {
            self.books = books
            ids = books.map(\.id)
        }
    }

    private struct Key: Equatable {
        let revision: UUID
        let availability: UUID?
        let filter: Shelf?
        let sort: Sort
        let query: String
        let format: String
        let locale: Locale
    }

    private var cached: (key: Key, result: Result)?

    func visible(in snapshot: ReaderLibrarySnapshot, filter: Shelf?, sort: Sort, query: String,
                 formatFilter: String, downloadedOnly: Bool) -> Result {
        guard filter?.isBookFolder != true, filter != .knowledge, filter != .para, filter != .myFiles else {
            cached = nil
            return Result([])
        }
        // File monitoring changes availability independently of book metadata.
        let needsAvailability = downloadedOnly || filter == .downloaded
        let key = Key(revision: snapshot.listRevision,
                      availability: needsAvailability ? snapshot.availabilityRevision : nil,
                      filter: filter, sort: sort, query: query, format: formatFilter, locale: .current)
        if let cached, cached.key == key { return cached.result }
        var members: [String: Data] = [:]
        if case .collection(let collection) = filter {
            for entry in snapshot.entries where entry.collectionID == collection {
                members[entry.bookID] = entry.position
            }
        }
        let books = snapshot.books.filter { book in
            guard (book.removedAt != nil) == (filter == .deleted),
                  formatFilter.isEmpty || book.format.rawValue == formatFilter,
                  !needsAvailability || snapshot.localBooks.contains(book.id),
                  query.isEmpty || book.title.localizedStandardContains(query)
                    || book.author.localizedStandardContains(query) else { return false }
            switch filter {
            case .reading: return book.status == .reading
            case .ebooks: return book.format != .pdf
            case .pdf: return book.format == .pdf
            case .wantToRead: return book.status == .wantToRead
            case .finished: return book.status == .finished
            case .collection: return members[book.id] != nil
            default: return true
            }
        }.sorted { lhs, rhs in
            switch sort {
            case .recent: return (lhs.lastReadAt ?? lhs.addedAt, lhs.id) > (rhs.lastReadAt ?? rhs.addedAt, rhs.id)
            case .added: return (lhs.addedAt, lhs.id) > (rhs.addedAt, rhs.id)
            case .title: return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            case .author: return lhs.author.localizedStandardCompare(rhs.author) == .orderedAscending
            case .manual:
                let left = members[lhs.id] ?? Data()
                let right = members[rhs.id] ?? Data()
                return left == right ? lhs.id < rhs.id : left.lexicographicallyPrecedes(right)
            }
        }
        let result = Result(books)
        cached = (key, result)
        return result
    }
}

struct ReaderCloudProgress: Equatable, Sendable {
    let pendingRecords: Int
    let pendingFiles: Int
    let cleanupPending: Bool
    let lastSuccess: Date?
}

enum ReaderCloudRecordStage: String, CaseIterable, Sendable {
    case upload, incoming, known
}

struct ReaderCloudRecordSummary: Identifiable, Sendable {
    struct Key: Hashable, Sendable {
        let kind: ReaderRecordKind
        let recordID: String
        let version: String
    }

    let id: Key
    let bookTitle: String?
    let revisionTitle: String?
    let cloudVersion: String?
    let bytes: Int?
    let validationError: String?
}

struct ReaderCloudRecordIssue: Identifiable, Sendable {
    let id = UUID()
    let date = Date()
    let stage: ReaderCloudRecordStage
    let recordName: String
    let version: String?
    let message: String
}

enum ReaderFailure: LocalizedError {
    case invalidFormat
    case damagedKindleBook
    case unsupportedKindleVersion
    case unsupportedKindleEncoding
    case unsupportedKindleCompression
    case unsupportedFixedLayout(page: Int)
    case protectedBook
    case oversizedBook
    case insufficientStorage
    case importPermissionDenied
    case importSourceUnavailable
    case publicationResourceLimit
    case missingBook
    case externalBookChanged
    case invalidCloudData
    case unavailableCloudAccount
    case cloudFileNotReady
    case bookOpenForReading
    case cloudBookGenerationClosed
    case cloudAccountChanged
    case recoveredNoteLocationUnavailable
    case pdfRevisionChanged
    case pdfEditPending
    case pdfMarkChanged
    case pdfTextBoxOverflow
    case unsupportedPDFBodyText
    case invalidEdition
    case editionChanged
    case unsupportedPDFEdit
    case storage(String)

    static func importFailure(from error: Error) -> Error {
        let failure = error as NSError
        switch (failure.domain, failure.code) {
        case (NSCocoaErrorDomain, CocoaError.fileWriteOutOfSpace.rawValue),
             (NSPOSIXErrorDomain, Int(POSIXErrorCode.ENOSPC.rawValue)),
             (NSPOSIXErrorDomain, Int(POSIXErrorCode.EDQUOT.rawValue)):
            return Self.insufficientStorage
        case (NSCocoaErrorDomain, CocoaError.fileReadNoPermission.rawValue),
             (NSCocoaErrorDomain, CocoaError.fileWriteNoPermission.rawValue),
             (NSPOSIXErrorDomain, Int(POSIXErrorCode.EACCES.rawValue)),
             (NSPOSIXErrorDomain, Int(POSIXErrorCode.EPERM.rawValue)):
            return Self.importPermissionDenied
        case (NSFileProviderErrorDomain, NSFileProviderError.Code.serverUnreachable.rawValue),
             (NSFileProviderErrorDomain, NSFileProviderError.Code.notAuthenticated.rawValue),
             (NSCocoaErrorDomain, CocoaError.ubiquitousFileUnavailable.rawValue),
             (NSURLErrorDomain, NSURLErrorNotConnectedToInternet),
             (NSURLErrorDomain, NSURLErrorCannotConnectToHost),
             (NSURLErrorDomain, NSURLErrorTimedOut),
             (NSURLErrorDomain, NSURLErrorNetworkConnectionLost):
            return Self.importSourceUnavailable
        default:
            guard let underlying = failure.userInfo[NSUnderlyingErrorKey] as? Error,
                  let mapped = importFailure(from: underlying) as? Self else { return error }
            return mapped
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidFormat:
            String(appLocalized: "This file is not a supported PDF, EPUB, AZW3, or MOBI book.")
        case .damagedKindleBook:
            String(appLocalized: "This Kindle book contains incomplete or invalid records.")
        case .unsupportedKindleVersion:
            String(appLocalized: "This Kindle book uses an unsupported format version.")
        case .unsupportedKindleEncoding:
            String(appLocalized: "This Kindle book uses an unsupported text encoding.")
        case .unsupportedKindleCompression:
            String(appLocalized: "This Kindle book uses an unsupported compression method.")
        case .unsupportedFixedLayout(let page):
            String(appLocalized: "The fixed layout on page \(page) is unsupported.")
        case .protectedBook:
            String(appLocalized: "This book is protected by DRM. Choose a DRM-free copy.")
        case .oversizedBook:
            String(appLocalized: "This book exceeds the supported file size.")
        case .insufficientStorage:
            String(appLocalized: "There is not enough storage. Free up space and try again.")
        case .importPermissionDenied:
            String(appLocalized: "Permission to read this book or write to the library was denied.")
        case .importSourceUnavailable:
            String(appLocalized: "The file provider could not make this book available. Reconnect or sign in to the provider and retry.")
        case .publicationResourceLimit:
            String(appLocalized: "This book contains more or larger resources than the reader can open.")
        case .missingBook:
            String(appLocalized: "The book file is unavailable on this device.")
        case .externalBookChanged:
            String(appLocalized: "The original book file has changed. Close this tab and open the file again.")
        case .invalidCloudData:
            String(appLocalized: "A record or file received from iCloud could not be verified.")
        case .unavailableCloudAccount:
            String(appLocalized: "Sign in to iCloud on this device to sync your library.")
        case .cloudFileNotReady:
            String(appLocalized: "This book has not finished uploading to iCloud.")
        case .bookOpenForReading:
            String(appLocalized: "Close every reading tab or pane showing this book before removing its download.")
        case .cloudBookGenerationClosed:
            String(appLocalized: "This copy of the book has been permanently deleted.")
        case .cloudAccountChanged:
            String(appLocalized: "The iCloud account changed. Open the library to resume syncing.")
        case .recoveredNoteLocationUnavailable:
            String(appLocalized: "The original page is unavailable in this version. You can export the recovered note.")
        case .pdfRevisionChanged:
            String(appLocalized: "This PDF changed in another window or device. Reopen the latest revision before editing.")
        case .pdfEditPending:
            String(appLocalized: "Finish or discard the pending PDF edit before making another edit.")
        case .pdfMarkChanged:
            String(appLocalized: "An annotation changed in another window or device. Try again with the latest annotations.")
        case .pdfTextBoxOverflow:
            String(appLocalized: "Use a larger text box or shorten the text.")
        case .unsupportedPDFBodyText:
            String(appLocalized: "This text cannot be edited directly. You can add new page text in an empty area.")
        case .invalidEdition: String(appLocalized: "Choose a valid EPUB and enter the converter name and version.")
        case .editionChanged: String(appLocalized: "The reading edition changed. Reopen the edition list and try again.")
        case .unsupportedPDFEdit:
            String(appLocalized: "This PDF cannot be rewritten with the requested changes.")
        case .storage(let message):
            message
        }
    }
}

extension ReaderTextMark.Color {
    var name: String {
        switch self {
        case .yellow: String(appLocalized: "Yellow")
        case .green: String(appLocalized: "Green")
        case .blue: String(appLocalized: "Blue")
        case .pink: String(appLocalized: "Pink")
        case .purple: String(appLocalized: "Purple")
        }
    }
}
