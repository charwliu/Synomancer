import CoreGraphics
import Foundation

enum ReaderEPUBImport {
    @concurrent
    static func read(file: URL) async throws -> ReaderPublicationMetadata {
        do {
            let package = try ReaderEPUBPackage(file: file)
            // Validate each spine reference, then parse the first linear chapter with the shared reader.
            // Later chapters and optional resources can be read on demand.
            for item in package.spine {
                try Task.checkCancellation()
                guard package.contentResource(for: item) != nil else { throw ReaderEPUBError.invalidPackage }
            }
            _ = try package.chapter(at: package.spine.firstIndex(where: \.isLinear) ?? 0)
            let cover = await coverPreview(in: package)
            try Task.checkCancellation()
            return ReaderPublicationMetadata(title: package.title, author: package.authors.joined(separator: ", "),
                                             language: package.language, coverPreview: cover)
        } catch ReaderEPUBError.invalidArchive, ReaderEPUBError.invalidPackage {
            throw ReaderFailure.invalidFormat
        } catch ReaderEPUBError.protectedBook {
            throw ReaderFailure.protectedBook
        } catch ReaderEPUBError.resourceLimit {
            throw ReaderFailure.publicationResourceLimit
        }
    }

    @concurrent
    static func coverPreview(in package: ReaderEPUBPackage) async -> Data? {
        guard !Task.isCancelled, let reference = package.cover else { return nil }
        if package.isSVGImage(reference) {
            return ReaderEPUBSVGImages(publication: package).preview(reference,
                fitting: ReaderPublicationMetadata.maximumCoverSize, background: CGColor(gray: 1, alpha: 1))
                .flatMap(ReaderPublicationMetadata.encodeCoverPreview)
        }
        return (try? package.data(for: reference, limit: 8 * 1024 * 1024))
            .flatMap(ReaderPublicationMetadata.makeCoverPreview)
    }
}
