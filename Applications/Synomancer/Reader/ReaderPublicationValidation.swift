import Foundation

enum ReaderPublicationValidation {
    static func read(file: URL, format: ReaderFormat) async throws -> ReaderPublicationMetadata {
        try Task.checkCancellation()
        switch format {
        case .epub:
            return try await ReaderEPUBImport.read(file: file)
        case .mobi, .azw3:
            return try await ReaderKindleFile.validateForImport(file: file, format: format)
        case .pdf:
            throw ReaderFailure.invalidFormat
        }
    }
}
