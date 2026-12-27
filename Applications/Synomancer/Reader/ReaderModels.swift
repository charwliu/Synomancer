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

struct ReaderPDFMark: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Identifiable, Sendable {
        case highlight, underline, squiggly, strikeOut, note, ink, rectangle, ellipse, arrow, textBox, stamp, signature

        var id: Self { self }

        var name: String {
            switch self {
            case .highlight: String(appLocalized: "Highlight")
            case .underline: String(appLocalized: "Underline")
            case .squiggly: String(appLocalized: "Squiggly")
            case .strikeOut: String(appLocalized: "Strikethrough")
            case .note: String(appLocalized: "Note")
            case .ink: String(appLocalized: "Freehand")
            case .rectangle: String(appLocalized: "Rectangle")
            case .ellipse: String(appLocalized: "Oval")
            case .arrow: String(appLocalized: "Arrow")
            case .textBox: String(appLocalized: "Text Box")
            case .stamp: String(appLocalized: "Stamp")
            case .signature: String(appLocalized: "Handwritten Signature")
            }
        }

        var hasEditableText: Bool { self == .note || self == .textBox }

        var isShape: Bool { self == .rectangle || self == .ellipse || self == .arrow }

        var hasDrawingHandles: Bool { isShape || self == .ink || self == .stamp || self == .signature }

        var isTextMarkup: Bool {
            switch self {
            case .highlight, .underline, .squiggly, .strikeOut: true
            default: false
            }
        }
    }

    enum Color: String, Codable, CaseIterable, Identifiable, Sendable {
        case black, blue, red, green

        var id: Self { self }

        var name: String {
            switch self {
            case .black: String(appLocalized: "Black")
            case .blue: String(appLocalized: "Blue")
            case .red: String(appLocalized: "Red")
            case .green: String(appLocalized: "Green")
            }
        }
    }

    var id = UUID().uuidString
    let bookID: String
    let pageIndex: Int
    var pageID: String?
    var bounds: CGRect
    var kind: Kind
    var contents: String
    var color: Color?
    var paths: [[CGPoint]]?
    var fontSize: CGFloat?
    var createdAt = Date()
    var libraryGeneration: Int?
    var nativeOriginID: String?
    var nativeStyle: ReaderPDFAnnotationStyle?
    var quadrilateralPoints: [CGPoint]?
    var textStyle: ReaderPDFTextStyle?
    var callout: ReaderPDFCallout?
    var vertexShape: ReaderPDFVertexShape?
    var markupColor: ReaderPDFAnnotationStyle.Color?
    var shapeStyle: ReaderPDFShapeStyle?
    var penStyle: ReaderPDFPenStyle?
    var noteStyle: ReaderPDFNoteStyle?
    var stamp: ReaderPDFStamp?
    var signatureAppearance: ReaderPDFSignatureAppearance?
    var nativeStampName: String?
    var nativeStampSignature: Bool?
    var stackOrder: Int64? = nil
    var signatureRotation: Int? = nil
    var signatureColor: ReaderPDFAnnotationStyle.Color? = nil
    var author: String? = nil
    var completed: Bool? = nil
    var modifiedAt: Date? = nil
    var reviewer: String? = nil
    var reviewedAt: Date? = nil

    static let maximumPathPoints = 2_048
    static func stacksBefore(_ lhs: Self, _ rhs: Self) -> Bool {
        let a = lhs.stackOrder ?? 0
        let b = rhs.stackOrder ?? 0
        if a != b { return a < b }
        return lhs.id < rhs.id
    }
    var hasEditableText: Bool { kind.hasEditableText || (nativeStyle != nil && kind != .stamp && kind != .signature) }
    var hasDrawingHandles: Bool { kind.hasDrawingHandles || callout != nil }
    var displayKindName: String {
        if callout != nil { return String(appLocalized: "Callout") }
        if vertexShape?.isFreeformCloud == true { return String(appLocalized: "Cloud") }
        if let vertexShape { return vertexShape.closed ? String(appLocalized: "Polygon") : String(appLocalized: "Polyline") }
        if shapeStyle?.cloud != nil, shapeStyle?.line == .scalloped { return String(appLocalized: "Cloud") }
        return kind.name
    }
    var isHandwrittenSignature: Bool { kind == .signature || nativeStampSignature == true }
    var isInlineNote: Bool { kind == .note && nativeOriginID == nil && textStyle != nil && noteStyle == nil }
    var isStickyNote: Bool { kind == .note && !isInlineNote }

    var effectiveNoteStyle: ReaderPDFNoteStyle {
        if let noteStyle { return noteStyle }
        if let color = nativeStyle?.color { return ReaderPDFNoteStyle(color: color) }
        return ReaderPDFNoteStyle()
    }
    var displayAuthor: String? {
        let name = (author ?? nativeStyle?.author)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return name?.isEmpty == false ? name : nil
    }
    var displayDate: Date? { modifiedAt ?? (createdAt == Date(timeIntervalSince1970: 0) ? nil : createdAt) }

    func navigationRegion(in pageBox: CGRect) -> CGRect? {
        guard hasValidGeometry else { return nil }
        guard let points = quadrilateralPoints else {
            let region = bounds.intersection(pageBox)
            return region.isEmpty ? nil : region
        }
        for start in stride(from: 0, to: points.count, by: 4) {
            let quad = points[start..<(start + 4)]
            let x = quad.map(\.x)
            let y = quad.map(\.y)
            guard let left = x.min(), let right = x.max(), let bottom = y.min(), let top = y.max() else { continue }
            let region = CGRect(x: left, y: bottom, width: right - left, height: top - bottom).intersection(pageBox)
            if !region.isEmpty { return region }
        }
        return nil
    }

    static func originalIdentity(pageID: String, annotation: String) -> String {
        SHA256.hash(data: Data("\(pageID)\u{0}\(annotation)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func nativeID(_ origin: String, for scope: ReaderBookGeneration) -> String {
        let seed = "\(scope.key)\u{0}\(origin)"
        return SHA256.hash(data: Data(seed.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    var hasValidGeometry: Bool {
        guard !bounds.isNull, !bounds.isEmpty,
              [bounds.minX, bounds.minY, bounds.width, bounds.height].allSatisfy({
                  $0.isFinite && abs($0) <= 10_000_000
              }), fontSize.map({ kind == .textBox && (8...13).contains($0) }) ?? true,
              nativeStyle?.isValid ?? true, (author?.utf8.count ?? 0) <= 512, (reviewer?.utf8.count ?? 0) <= 512,
              textStyle.map({ (kind == .textBox || isInlineNote) && $0.isValid }) ?? true,
              callout.map({ kind == .textBox && $0.isValid }) ?? true,
              vertexShape.map({ kind == .rectangle && $0.isValid }) ?? true,
              markupColor.map({ kind.isTextMarkup && $0.isValid }) ?? true,
              shapeStyle.map({ kind.isShape && $0.isValid }) ?? true,
              penStyle.map({ (kind == .ink || kind == .signature) && $0.isValid }) ?? true,
              signatureAppearance.map({ kind == .signature && paths == nil && $0.isValid }) ?? true,
              signatureRotation.map({ signatureAppearance != nil && [0, 90, 180, 270].contains($0) }) ?? true,
              signatureColor.map({ isHandwrittenSignature && $0.isValid }) ?? true,
              noteStyle.map({ kind == .note && $0.isValid }) ?? true,
              kind == .stamp ? stamp?.isValid == true : stamp == nil,
              nativeStampName.map({ kind == .stamp && nativeOriginID != nil && !$0.isEmpty && $0.utf8.count <= 128 }) ?? true,
              nativeStampSignature != true || nativeStampName != nil else { return false }
        if let points = quadrilateralPoints {
            guard kind.isTextMarkup,
                  !points.isEmpty, points.count.isMultiple(of: 4), points.count <= Self.maximumPathPoints,
                  points.allSatisfy({ $0.x.isFinite && $0.y.isFinite && abs($0.x) <= 10_000_000 && abs($0.y) <= 10_000_000 })
            else { return false }
        }
        switch kind {
        case .signature where signatureAppearance != nil:
            return true
        case .ink, .signature, .arrow:
            guard let paths, !paths.isEmpty, paths.count <= 64 else { return false }
            if kind == .arrow, paths.count != 1 || paths[0].count != 2 { return false }
            let pointCount = paths.reduce(0) { $0 + $1.count }
            guard pointCount <= Self.maximumPathPoints else { return false }
            return paths.allSatisfy { path in
                path.count >= 2 && path.allSatisfy { point in
                    point.x.isFinite && point.y.isFinite && abs(point.x) <= 10_000_000 && abs(point.y) <= 10_000_000
                        && point.x >= bounds.minX && point.x <= bounds.maxX
                        && point.y >= bounds.minY && point.y <= bounds.maxY
                }
            }
        default:
            return paths == nil
        }
    }

    var hasValidNativeIdentity: Bool {
        guard let nativeOriginID else { return true }
        return ReaderCloudMerge.isFingerprint(nativeOriginID)
            && pageID == ReaderPDFAnchor.originalID(at: pageIndex)
            && id == Self.nativeID(nativeOriginID, for: .init(bookID: bookID, number: libraryGeneration ?? 0))
    }
}

enum ReaderPDFSignatureAppearance: Codable, Equatable, Sendable {
    case typed(String)
    case image(Data)

    static let maximumNameLength = 80
    static let maximumInputBytes = 16 * 1024 * 1024
    private static let maximumImageBytes = 128 * 1024
    private static let maximumImageSide = 640

    var isValid: Bool {
        switch self {
        case .typed(let name):
            return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && name.utf8.count <= 1_024 && name.count <= Self.maximumNameLength
                && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        case .image(let data):
            return Self.imageSource(for: data) != nil
        }
    }

    func image() -> CGImage? {
        guard case .image(let data) = self, let source = Self.imageSource(for: data) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    static func importingImage(_ data: Data) -> Self? {
        guard data.count <= maximumInputBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to: .image) == true,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...20_000).contains(width), (1...20_000).contains(height),
              width * height <= 80_000_000 else { return nil }
        for size in [maximumImageSide, 480, 320, 240, 160] {
            let options = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: size
            ] as CFDictionary
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(destination, image, nil)
            if CGImageDestinationFinalize(destination), data.length <= maximumImageBytes {
                return .image(data as Data)
            }
        }
        return nil
    }

    private static func imageSource(for data: Data) -> CGImageSource? {
        guard data.count <= maximumImageBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...maximumImageSide).contains(width), (1...maximumImageSide).contains(height) else { return nil }
        return source
    }
}

struct ReaderPDFStamp: Codable, Equatable, Identifiable, Sendable {
    enum Timestamp: String, Codable, CaseIterable, Identifiable, Sendable {
        case date, time, dateAndTime

        var id: Self { self }

        var title: LocalizedStringResource {
            switch self {
            case .date: "Date"
            case .time: "Time"
            case .dateAndTime: "Date and Time"
            }
        }
    }

    enum Standard: String, CaseIterable, Codable, Sendable {
        case approved = "Approved"
        case rejected = "NotApproved"
        case draft = "Draft"
        case final = "Final"
        case void = "Void"
        case forComment = "ForComment"
        case completed = "Completed"
        case confidential = "Confidential"
        case forPublicRelease = "ForPublicRelease"
        case notForPublicRelease = "NotForPublicRelease"
        case preliminary = "PreliminaryResults"
        case information = "ForInformation"
        case check = "Check"
        case cross = "Cross"
        case blackCheck = "BlackCheck"
        case blackCross = "BlackCross"
        case witness = "Witness"
        case initialHere = "InitialHere"
        case signHere = "SignHere"
        case revised = "Revised"

        var label: String {
            switch self {
            case .rejected: "NOT APPROVED"
            case .forComment: "FOR COMMENT"
            case .forPublicRelease: "FOR PUBLIC RELEASE"
            case .notForPublicRelease: "NOT FOR PUBLIC RELEASE"
            case .preliminary: "PRELIMINARY RESULTS"
            case .information: "INFORMATION ONLY"
            case .signHere: "SIGN HERE"
            case .initialHere: "INITIAL HERE"
            case .check, .blackCheck: "✓"
            case .cross, .blackCross: "✕"
            default: rawValue.uppercased()
            }
        }

        var color: ReaderPDFAnnotationStyle.Color {
            switch self {
            case .approved, .final, .completed, .check: .init(red: 0.24, green: 0.42, blue: 0.16, alpha: 1)
            case .rejected, .void, .signHere, .cross: .init(red: 0.67, green: 0.19, blue: 0.14, alpha: 1)
            case .blackCheck, .blackCross: .init(red: 0, green: 0, blue: 0, alpha: 1)
            case .witness: .init(red: 0.52, green: 0.33, blue: 0.09, alpha: 1)
            case .initialHere: .init(red: 0.36, green: 0.28, blue: 0.65, alpha: 1)
            default: .init(red: 0.21, green: 0.30, blue: 0.58, alpha: 1)
            }
        }
    }

    let text: String
    let standard: Standard?
    let color: ReaderPDFAnnotationStyle.Color
    var revisionLine: String? = nil
    var image: ReaderPDFSignatureAppearance? = nil
    var rotation: Int? = nil
    var timestamp: Timestamp? = nil

    static let standardStamps = Standard.allCases.map { Self(text: $0.label, standard: $0, color: $0.color) }
    var id: String { standard?.rawValue ?? text }
    var accessibleName: String {
        switch standard {
        case .check: String(appLocalized: "Green Checkmark")
        case .cross: String(appLocalized: "Red Cross")
        case .blackCheck: String(appLocalized: "Black Checkmark")
        case .blackCross: String(appLocalized: "Black Cross")
        default: text
        }
    }
    var annotationContents: String {
        revisionLine.map { "\(text)\n\($0)" } ?? text
    }
    var nominalSize: CGSize {
        if let image = image?.image() {
            let scale = min(144 / CGFloat(image.width), 84 / CGFloat(image.height))
            return CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        }
        if timestamp != nil { return CGSize(width: min(228, max(128, CGFloat(text.count) * 9)), height: 52) }
        return switch standard {
        case .check, .cross, .blackCheck, .blackCross: CGSize(width: 42, height: 42)
        case .witness, .initialHere, .signHere: CGSize(width: 127, height: 34)
        case .revised: CGSize(width: 110, height: 52)
        default: CGSize(width: min(228, max(86, CGFloat(text.count) * 9)), height: 36)
        }
    }

    var isValid: Bool {
        Self.isValidLabel(text) && color.isValid
            && (timestamp == nil || (standard == nil && image == nil))
            && (revisionLine.map { (standard == .revised || timestamp != nil) && Self.isValidLabel($0) } ?? true)
            && hasValidImage
            && (rotation.map { [0, 90, 180, 270].contains($0) } ?? true)
    }

    private var hasValidImage: Bool {
        guard let image else { return true }
        guard case .image = image else { return false }
        return standard == nil && revisionLine == nil && image.isValid
    }

    func applied(at date: Date = .now, timeZone: TimeZone = .current) -> Self {
        guard revisionLine == nil, standard == .revised || timestamp != nil else { return self }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = switch timestamp {
        case .date: "MMM d, yyyy"
        case .time: "HH:mm"
        case .dateAndTime, nil: "HH:mm, MMM d, yyyy"
        }
        var stamp = self
        stamp.revisionLine = formatter.string(from: date)
        return stamp
    }

    private static func isValidLabel(_ label: String) -> Bool {
        !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && label.unicodeScalars.count <= 64
            && !label.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}

struct ReaderPDFNoteStyle: Codable, Equatable, Sendable {
    enum Weight: String, CaseIterable, Codable, Identifiable {
        case regular, medium, bold, italic
        var id: Self { self }
    }

    var color: ReaderPDFAnnotationStyle.Color? = .init(red: 1, green: 0.94, blue: 0, alpha: 1)
    var size: CGFloat = 12
    var weight = Weight.regular

    var isValid: Bool { (6...48).contains(size) && (color?.isValid ?? true) }
}

struct ReaderPDFPenStyle: Codable, Equatable, Sendable {
    var width: CGFloat = 3
    var opacity: CGFloat = 1
    var variableWidth = false
    var color: ReaderPDFAnnotationStyle.Color? = .init(red: 1, green: 0, blue: 0, alpha: 1)

    var isValid: Bool {
        (0.5...24).contains(width) && (0...1).contains(opacity) && (color?.isValid ?? true)
    }
}

struct ReaderPDFCallout: Codable, Equatable, Sendable {
    enum Ending: String, CaseIterable, Identifiable, Codable, Sendable {
        case none = "None", openArrow = "OpenArrow", closedArrow = "ClosedArrow"

        var id: Self { self }
    }

    var tip: CGPoint
    var knee: CGPoint
    var attachment: CGPoint
    var width: CGFloat = 1.5
    var ending: Ending = .openArrow
    var borderColor: ReaderPDFAnnotationStyle.Color?
    var borderLine: ReaderPDFShapeStyle.Line?

    var points: [CGPoint] { [tip, knee, attachment] }
    func textHorizontalInset(imported: Bool) -> CGFloat {
        // Imported /RD bounds already define the border centerline. Extra
        // authoring padding can push the last word onto a second line.
        width / 2 + (imported ? 0 : 2)
    }

    func attached(to bounds: CGRect) -> Self {
        var geometry = self
        geometry.attachment.x = bounds.minX
        geometry.attachment.y = min(bounds.maxY, max(bounds.minY, attachment.y))
        return geometry
    }

    var isValid: Bool {
        (0...24).contains(width) && (borderColor?.isValid ?? true) && borderLine != .scalloped && points.allSatisfy {
            abs($0.x) <= 10_000_000 && abs($0.y) <= 10_000_000
        }
    }

    mutating func movePoint(_ index: Int, to point: CGPoint) {
        switch index {
        case 0: tip = point
        case 1: knee = point
        case 2: attachment = point
        default: break
        }
    }
}

struct ReaderPDFVertexShape: Codable, Equatable, Sendable {
    var points: [CGPoint]
    var closed: Bool
    var isFreeformCloud: Bool?

    var isValid: Bool {
        (isFreeformCloud != true || closed) && ((closed ? 3 : 2)...ReaderPDFMark.maximumPathPoints).contains(points.count) && points.allSatisfy {
            abs($0.x) <= 10_000_000 && abs($0.y) <= 10_000_000
        }
    }
}

struct ReaderPDFCloudBorder: Codable, Equatable, Sendable {
    var intensity: CGFloat = 2
    var insets: [CGFloat]?

    var isValid: Bool {
        (0...2).contains(intensity) && (insets.map { $0.count == 4 && $0.allSatisfy { (0...10_000_000).contains($0) } } ?? true)
    }
}

struct ReaderPDFShapeStyle: Codable, Equatable, Sendable {
    enum Ends: String, Codable, CaseIterable { case none, arrow, doubleArrow }
    enum Line: String, Codable, CaseIterable {
        case solid, dotted, dashed, longDash, dashDot, scalloped

        var dashes: [CGFloat] {
            switch self {
            case .solid, .scalloped: []
            case .dotted: [1, 3]
            case .dashed: [4, 3]
            case .longDash: [9, 4]
            case .dashDot: [7, 3, 1, 3]
            }
        }
    }
    enum Pattern: String, Codable, CaseIterable { case none, grid, dots, diagonal, crosshatch, stipple, weave }

    var width: CGFloat = 3
    var line = Line.solid
    var ends = Ends.arrow
    var pattern = Pattern.none
    var opacity: CGFloat = 1
    var stroke: ReaderPDFAnnotationStyle.Color? = .init(red: 1, green: 0, blue: 0, alpha: 1)
    var fill: ReaderPDFAnnotationStyle.Color?
    var cloud: ReaderPDFCloudBorder?
    var patternRotation: Int?

    var isValid: Bool {
        (0.5...24).contains(width) && (0...1).contains(opacity)
            && (stroke?.isValid ?? true) && (fill?.isValid ?? true) && (cloud?.isValid ?? true)
            && (patternRotation.map { [0, 45, 90, 135].contains($0) } ?? true)
    }
}

struct ReaderPDFTextStyle: Codable, Equatable, Sendable {
    var fontName: String?
    var size: CGFloat = 13
    var foreground: ReaderPDFAnnotationStyle.Color?
    var background: ReaderPDFAnnotationStyle.Color?
    var rotation = 0

    var isValid: Bool {
        (4...144).contains(size) && (fontName?.utf8.count ?? 0) <= 128
            && (foreground?.isValid ?? true) && (background?.isValid ?? true)
            && [0, 90, 180, 270].contains(rotation)
    }
}

struct ReaderPDFAnnotationStyle: Codable, Equatable, Sendable {
    struct Color: Codable, Equatable, Sendable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        var isValid: Bool { [red, green, blue, alpha].allSatisfy { (0...1).contains($0) } }
        var cgColor: CGColor { CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha) }
    }

    var color: Color?
    var interiorColor: Color?
    var fontColor: Color?
    var fontName: String?
    var fontSize: CGFloat?
    var alignment: Int?
    var author: String?
    var displayed: Bool
    var printed: Bool
    var noteIcon: Int?
    var startLine: Int?
    var endLine: Int?
    var lineWidth: CGFloat?
    var borderStyle: Int?
    var dashPattern: [CGFloat]?

    var isValid: Bool {
        [color, interiorColor, fontColor].compactMap { $0 }.allSatisfy(\.isValid)
            && (fontName?.utf8.count ?? 0) <= 128 && (author?.utf8.count ?? 0) <= 512
            && (fontSize.map { (1...300).contains($0) } ?? true)
            && (lineWidth.map { (0...512).contains($0) } ?? true)
            && (dashPattern.map { $0.count <= 32 && $0.allSatisfy { (0...1024).contains($0) } } ?? true)
    }
}

struct ReaderPDFMarkEdit: Sendable {
    let before: ReaderPDFMark?
    let after: ReaderPDFMark?

    // A pending drag must never mask a newer revision of the annotation.
    func geometryPreview(for stored: ReaderPDFMark) -> ReaderPDFMark? {
        guard let before, let after, before.id == stored.id, before == stored,
              before.id == after.id, before.pageID == after.pageID, before.pageIndex == after.pageIndex,
              before.bounds != after.bounds || before.paths != after.paths ||
              before.vertexShape != after.vertexShape || before.callout != after.callout else { return nil }
        return after
    }

    var inverse: Self { Self(before: after, after: before) }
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
