import Foundation
import UniformTypeIdentifiers

enum ReaderFormat: String, Codable, CaseIterable, Sendable {
    case pdf, epub, azw3

    var contentType: UTType {
        switch self {
        case .pdf: .pdf
        case .epub: .epub
        case .azw3: UTType(importedAs: "xyz.vixal.kindle-azw3", conformingTo: .data)
        }
    }
}

enum ReaderStatus: String, Codable, CaseIterable, Identifiable, Sendable {
    case unread, wantToRead, reading, finished

    var id: Self { self }

    var name: String {
        switch self {
        case .unread: String(localized: "Not Started")
        case .wantToRead: String(localized: "Want to Read")
        case .reading: String(localized: "Reading")
        case .finished: String(localized: "Finished")
        }
    }
}

struct ReaderLocation: Codable, Equatable, Sendable {
    var schemaVersion = 1
    var pageIndex: Int?
    var pdfPageID: String?
    var selector: String?
    var resource: String?
    var quote: String?
    var prefix: String?
    var suffix: String?
    var progression: Double?
}

struct ReaderBook: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let format: ReaderFormat
    let bytes: Int64
    let addedAt: Date
    var title: String
    var author: String
    var status: ReaderStatus = .unread
    var lastReadAt: Date?
    var location: ReaderLocation?
    var alternateLocation: ReaderLocation?
    var removedAt: Date?
    var requiresPassword = false
    var coverPreview: Data?
    var metadataEdited: Bool?
    var pdfRevisionID: String?
    var libraryGeneration: Int?

    var generation: ReaderBookGeneration { .init(bookID: id, number: libraryGeneration ?? 0) }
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

    var id: String {
        let legacy = "\(collectionID):\(bookID)"
        return (libraryGeneration ?? 0) > 0 ? "\(legacy):\(libraryGeneration ?? 0)" : legacy
    }
}

struct ReaderBookmark: Codable, Identifiable, Equatable, Sendable {
    var id = UUID().uuidString
    let bookID: String
    let location: ReaderLocation
    let title: String
    var createdAt = Date()
    var libraryGeneration: Int?
}

struct ReaderPDFMark: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Identifiable, Sendable {
        case highlight, underline, strikeOut, note, ink, rectangle, ellipse, arrow, textBox, signature

        var id: Self { self }

        var name: String {
            switch self {
            case .highlight: String(localized: "Highlight")
            case .underline: String(localized: "Underline")
            case .strikeOut: String(localized: "Strikethrough")
            case .note: String(localized: "Note")
            case .ink: String(localized: "Freehand")
            case .rectangle: String(localized: "Rectangle")
            case .ellipse: String(localized: "Oval")
            case .arrow: String(localized: "Arrow")
            case .textBox: String(localized: "Text Box")
            case .signature: String(localized: "Handwritten Signature")
            }
        }

        var hasEditableText: Bool { self == .note || self == .textBox }
    }

    enum Color: String, Codable, CaseIterable, Identifiable, Sendable {
        case black, blue, red, green

        var id: Self { self }

        var name: String {
            switch self {
            case .black: String(localized: "Black")
            case .blue: String(localized: "Blue")
            case .red: String(localized: "Red")
            case .green: String(localized: "Green")
            }
        }
    }

    var id = UUID().uuidString
    let bookID: String
    let pageIndex: Int
    var pageID: String?
    let bounds: CGRect
    let kind: Kind
    var contents: String
    var color: Color?
    var paths: [[CGPoint]]?
    var fontSize: CGFloat?
    var createdAt = Date()
    var libraryGeneration: Int?

    static let maximumPathPoints = 2_048

    var hasValidGeometry: Bool {
        guard !bounds.isNull, !bounds.isEmpty,
              [bounds.minX, bounds.minY, bounds.width, bounds.height].allSatisfy({
                  $0.isFinite && abs($0) <= 10_000_000
              }), fontSize.map({ kind == .textBox && (8...13).contains($0) }) ?? true else { return false }
        switch kind {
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
}

struct ReaderPDFMarkEdit: Sendable {
    let before: ReaderPDFMark?
    let after: ReaderPDFMark?

    var inverse: Self { Self(before: after, after: before) }
}

struct ReaderTextMark: Codable, Identifiable, Equatable, Sendable {
    enum Color: String, Codable, CaseIterable, Identifiable, Sendable {
        case yellow, green, blue, pink

        var id: Self { self }

        var name: String {
            switch self {
            case .yellow: String(localized: "Yellow")
            case .green: String(localized: "Green")
            case .blue: String(localized: "Blue")
            case .pink: String(localized: "Pink")
            }
        }
    }

    var id = UUID().uuidString
    let bookID: String
    var location: ReaderLocation
    var color: Color
    var note = ""
    var createdAt = Date()
    var libraryGeneration: Int?
}

struct ReaderLibrarySnapshot: Sendable {
    var books: [ReaderBook] = []
    var collections: [ReaderCollection] = []
    var entries: [ReaderCollectionEntry] = []
    var bookmarks: [ReaderBookmark] = []
    var localBooks: Set<String> = []
    var localOriginals: Set<String> = []
    var cloudBooks: Set<String> = []
}

enum ReaderFailure: LocalizedError {
    case invalidFormat
    case protectedBook
    case oversizedBook
    case missingBook
    case invalidCloudData
    case unavailableCloudAccount
    case cloudFileNotReady
    case cloudAccountChanged
    case pdfRevisionChanged
    case pdfMarkChanged
    case pdfTextBoxOverflow
    case unsupportedPDFEdit
    case storage(String)

    var errorDescription: String? {
        switch self {
        case .invalidFormat:
            String(localized: "This file is not a supported PDF, EPUB, or KF8 book.")
        case .protectedBook:
            String(localized: "This book is protected by DRM. Choose a DRM-free copy.")
        case .oversizedBook:
            String(localized: "This book exceeds the supported file size.")
        case .missingBook:
            String(localized: "The book file is unavailable on this device.")
        case .invalidCloudData:
            String(localized: "A record or file received from iCloud could not be verified.")
        case .unavailableCloudAccount:
            String(localized: "Sign in to iCloud on this device to sync your library.")
        case .cloudFileNotReady:
            String(localized: "This book has not finished uploading to iCloud.")
        case .cloudAccountChanged:
            String(localized: "The iCloud account changed. Open the library to resume syncing.")
        case .pdfRevisionChanged:
            String(localized: "This PDF changed in another window or device. Reopen the latest revision before editing.")
        case .pdfMarkChanged:
            String(localized: "An annotation changed in another window or device. Try again with the latest annotations.")
        case .pdfTextBoxOverflow:
            String(localized: "Use a larger text box or shorten the text.")
        case .unsupportedPDFEdit:
            String(localized: "This PDF cannot be rewritten with the requested changes.")
        case .storage(let message):
            message
        }
    }
}
