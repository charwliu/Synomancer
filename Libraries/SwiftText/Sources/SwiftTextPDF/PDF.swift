import Foundation
import PDFKit
import SwiftText

/// Bounds use unrotated PDFKit page coordinates.
public struct PDFRecognizedLine: Sendable {
    public let text: String
    public let bounds: CGRect
    public init(text: String, bounds: CGRect) {
        self.text = text
        self.bounds = bounds
    }
}

private actor PDFReader {
    let document: PDFDocument
    nonisolated let count: Int

    init(data: Data) throws {
        guard let pdf = PDFDocument(data: data) else { throw TextExtractionError.invalidDocument }
        guard !pdf.isLocked, pdf.allowsCopying else { throw TextExtractionError.protectedDocument }
        count = pdf.pageCount
        document = pdf
    }

    func text(at index: Int, recognized: [PDFRecognizedLine], formatting: Bool) throws -> TextUnit {
        try Task.checkCancellation()
        guard let page = document.page(at: index) else { throw TextExtractionError.invalidUnit }
        return try PageLine.extract(page, recognized: recognized, formatting: formatting)
    }
}

extension DocumentText {
    public static func pdf(data: Data, identity: String, revision: String,
                           formatting: Bool = true,
                           ocr: (@Sendable (Int) async throws -> String?)? = nil,
                           regions: (@Sendable (Int) async throws -> [PDFRecognizedLine])? = nil) throws -> Self {
        let reader = try PDFReader(data: data)
        return try Self(identity: identity, revision: revision, count: reader.count) { index in
            let lines = try await regions?(index) ?? []
            let raw = try await reader.text(at: index, recognized: lines, formatting: formatting)
            if let ocr, raw.content.allSatisfy(\.isWhitespace) {
                try Task.checkCancellation()
                if let recognized = try await ocr(index) {
                    return try TextUnit(recognized, origin: .ocr, policy: "pdfkit/ocr/1")
                }
            }
            return raw
        }
    }
}
