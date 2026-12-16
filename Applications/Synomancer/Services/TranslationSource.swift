#if os(macOS) || os(iOS)
import Foundation
import PDFKit

struct TranslationSource: Sendable {
    let library: ReaderLibrary
    let book: ReaderBook
    let document: ReaderSearchDocument
    let url: URL
    let pages: [String]?
    let lease: ReaderReadingLease
    let scope: UUID
    let modified: Date
    let size: Int

    static func open(_ id: String, generation: Int, scope: UUID, library: ReaderLibrary = .shared) async throws -> Self {
        let source = try await library.translationSource(id, generation: generation, scope: scope)
        let values = try source.url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        guard let date = values.contentModificationDate, let size = values.fileSize else { throw ReaderFailure.missingBook }
        return Self(library: library, book: source.book, document: source.document, url: source.url, pages: source.pages,
                    lease: source.lease, scope: scope, modified: date, size: size)
    }

    func validate() async throws {
        try Task.checkCancellation()
        try await library.checkTranslationSource(book, scope: scope)
        let values = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        guard values.contentModificationDate == modified, values.fileSize == size else { throw ReaderFailure.externalBookChanged }
    }

    @concurrent func blocks() async throws -> [BookTranslation.Block] {
        var units = [[String]]()
        if document.format == .pdf {
            let languages = UserDefaults.standard.string(forKey: "readerPDFRecognitionLanguages") ?? ""
            let profile = ReaderPDFRecognition.profile(for: languages.split(separator: ",").map(String.init))
            let cache = try await library.cachedPDFRecognition(document.fingerprint, profile: profile)
            guard let pdf = PDFDocument(url: url), !pdf.isEncrypted, !pdf.isLocked, pdf.allowsCopying else {
                throw ReaderFailure.missingBook
            }
            let ids = pages ?? ReaderPDFAnchor.originalPages(count: pdf.pageCount)
            guard ids.count == pdf.pageCount else { throw ReaderFailure.externalBookChanged }
            for index in ids.indices {
                try Task.checkCancellation()
                guard let page = pdf.page(at: index) else { units.append([]); continue }
                var lines = ReaderPDFTranslation.readingLines(on: page, pageIndex: index)
                if lines.isEmpty {
                    let target = ReaderPDFRecognitionTarget(pageID: ids[index], index: index, region: nil)
                    let recognized = cache[ids[index]] ?? (try? ReaderPDFRecognition.recognize(source: url, target: target, profile: profile)) ?? []
                    lines = ReaderPDFTranslation.recognitionLines(recognized, page: index, rotation: page.rotation)
                }
                units.append(ReaderPDFTranslation.readingParagraphs(lines).map { ReaderPDFTranslation.text(from: $0) })
            }
        } else {
            let package = try ReaderEPUBPackage.openReflow(file: url, format: document.format)
            for index in package.spine.indices {
                try Task.checkCancellation()
                do {
                    let text = try package.chapter(at: index).text.string
                    units.append(text.components(separatedBy: .newlines))
                } catch is CancellationError { throw CancellationError() }
                catch { units.append([]) }
            }
        }
        try await validate()
        return try BookTranslation.Block.split(units)
    }
}
#endif
