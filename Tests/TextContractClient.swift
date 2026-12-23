// Compile the actual SwiftText core against the planned format APIs, without Reader.
import SwiftGraphicsCore
import SwiftEBook
import SwiftPDF
import SwiftText

func publicationText(_ book: BookSession, identity: String, revision: String) async throws -> DocumentText {
    let count = await book.chapters.count
    return try DocumentText(identity: identity, revision: revision, count: count) { spine in
        let source = try await book.text(in: spine)
        return try TextUnit(source.text, origin: .chapter)
    }
}

func pdfText(_ pdf: PDFSnapshot) throws -> DocumentText {
    try DocumentText(identity: pdf.identity, revision: pdf.revision, count: pdf.count) { index in
        let page = try await pdf.text(on: pdf.page(at: index).key)
        return try TextUnit(page.source.text, origin: .pdfPage)
    }
}

func citation(_ anchor: TextAnchor, in pdf: PDFSnapshot) async throws -> [TextSelectionGeometry] {
    guard anchor.document == pdf.identity, anchor.revision == pdf.revision, anchor.origin == .pdfPage
    else { throw TextExtractionError.invalidDocument }
    let page = try await pdf.text(on: pdf.page(at: anchor.unit).key)
    return try page.selection(page.source.range(anchor.utf8, in: .utf8))
}
