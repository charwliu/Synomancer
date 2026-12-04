import Foundation
import PDFKit

actor ReaderPDFSearchPages {
    private let file: URL
    private var document: PDFDocument?
    private let readingLease: ReaderReadingLease?

    init(file: URL, readingLease: ReaderReadingLease? = nil) {
        self.file = file
        self.readingLease = readingLease
    }

    func passages(on index: Int) throws -> [String] {
        defer { withExtendedLifetime(readingLease) {} }
        try Task.checkCancellation()
        guard let page = try openDocument().page(at: index) else { throw ReaderFailure.missingBook }
        return page.string.map { [$0] } ?? []
    }

    func recognizedPassages(_ cache: [String: [ReaderPDFRecognizedLine]], pageIDs: [String])
        throws -> [Int: [ReaderAIPDFOCRPassage]] {
        defer { withExtendedLifetime(readingLease) {} }
        try Task.checkCancellation()
        guard !cache.isEmpty else { return [:] }
        let source = try openDocument()
        guard pageIDs.count == source.pageCount else { throw ReaderFailure.missingBook }
        var result: [Int: [ReaderAIPDFOCRPassage]] = [:]
        for (index, pageID) in pageIDs.enumerated() {
            try Task.checkCancellation()
            guard let lines = cache[pageID], let page = source.page(at: index) else { continue }
            let passages = ReaderAIPDFCitation.recognizedPassages(lines, on: page, pageID: pageID)
            if !passages.isEmpty { result[index] = passages }
        }
        return result
    }

    func summaryContents(on index: Int, fingerprint: String, pageIDs: [String],
                         recognized: [ReaderPDFRecognizedLine], completedOCR: Bool) throws -> ReaderAIBookSummary.Contents {
        defer { withExtendedLifetime(readingLease) {} }
        return try ReaderAIPDFCitation.summaryContents(in: openDocument(), index: index, fingerprint: fingerprint,
                                                        pageIDs: pageIDs, recognized: recognized, completedOCR: completedOCR)
    }

    private func openDocument() throws -> PDFDocument {
        if let document { return document }
        guard let opened = PDFDocument(url: file), !opened.isEncrypted, opened.allowsCopying else {
            throw ReaderFailure.missingBook
        }
        document = opened
        return opened
    }
}
