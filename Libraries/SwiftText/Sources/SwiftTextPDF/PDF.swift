import Foundation
import PDFKit
import SwiftText

private actor PDFReader {
    let document: PDFDocument
    nonisolated let count: Int

    init(data: Data) throws {
        guard let pdf = PDFDocument(data: data) else { throw TextExtractionError.invalidDocument }
        guard !pdf.isLocked, pdf.allowsCopying else { throw TextExtractionError.protectedDocument }
        count = pdf.pageCount
        document = pdf
    }

    func text(at index: Int) throws -> TextUnit {
        try Task.checkCancellation()
        guard let page = document.page(at: index) else { throw TextExtractionError.invalidUnit }
        return try PageLine.extract(page)
    }
}

extension DocumentText {
    public static func pdf(data: Data, identity: String, revision: String,
                           ocr: (@Sendable (Int) async throws -> String?)? = nil) throws -> Self {
        let reader = try PDFReader(data: data)
        return try Self(identity: identity, revision: revision, count: reader.count) { index in
            let raw = try await reader.text(at: index)
            if let ocr, raw.content.allSatisfy(\.isWhitespace) {
                try Task.checkCancellation()
                if let recognized = try await ocr(index) {
                    return try TextUnit(recognized, origin: .ocr)
                }
            }
            return raw
        }
    }
}
