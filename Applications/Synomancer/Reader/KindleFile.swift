import Foundation
@_spi(Reader) import SwiftEBook

// Keep the library's import diagnostics and metadata policy out of the parser.
func readKindle<T>(_ operation: () throws -> T) throws -> T {
    do {
        return try operation()
    } catch let error as KindleFailure {
        switch error {
        case .damagedKindleBook: throw ReaderFailure.damagedKindleBook
        case .protectedBook: throw ReaderFailure.protectedBook
        case .publicationResourceLimit: throw ReaderFailure.publicationResourceLimit
        case .unsupportedKindleCompression: throw ReaderFailure.unsupportedKindleCompression
        case .unsupportedKindleEncoding: throw ReaderFailure.unsupportedKindleEncoding
        case .unsupportedKindleVersion: throw ReaderFailure.unsupportedKindleVersion
        }
    }
}

struct KindleFile: Sendable {
    typealias Encoding = KindleContainer.Encoding

    let source: KindleContainer
    var format: ReaderFormat { source.container == .kindle && source.usesKF8 ? .azw3 : .mobi }
    var headerRecord: Int { source.headerRecord }
    var usesKF8: Bool { source.usesKF8 }
    var encoding: Encoding { source.encoding }
    var language: String? { source.language }
    var originalResolution: CGSize? { source.originalResolution }
    var isFixedLayout: Bool { source.isFixedLayout }

    init(file: URL) throws {
        source = try readKindle { try KindleContainer(file: file) }
    }

    @concurrent
    static func validateForImport(file: URL, format: ReaderFormat) async throws -> ReaderPublicationMetadata {
        let book = try Self(file: file)
        guard book.format == format else { throw ReaderFailure.damagedKindleBook }
        if book.usesKF8 {
            let publication = try KF8Publication(file: book)
            guard let first = publication.sections.firstIndex(where: \.isLinear) ?? publication.sections.indices.first else {
                throw ReaderFailure.damagedKindleBook
            }
            _ = try readKindle { try publication.chapter(at: first).markup() }
        } else {
            let publication = try MOBI6Publication(file: book)
            _ = try publication.chapter(at: publication.spine.firstIndex(where: \.isLinear) ?? 0)
        }
        try Task.checkCancellation()
        return try book.metadata()
    }

    func metadata() throws -> ReaderPublicationMetadata {
        let cover = try readKindle { try source.coverPreview(using: ReaderPublicationMetadata.makeCoverPreview) }
        return ReaderPublicationMetadata(title: source.title, author: source.authors.joined(separator: ", "),
                                         language: language, coverPreview: cover)
    }

    func readTextRecords(_ consume: (Range<Int>, Data) throws -> Void) throws {
        try readKindle { try source.readTextRecords(consume) }
    }
}

extension KF8Publication {
    init(file: KindleFile) throws {
        self = try readKindle { try Self(file: file.source) }
    }

    static func decodeFontRecord(_ record: Data, limit: Int) throws -> Data? {
        try readKindle { try decodedFont(record, limit: limit) }
    }
}
