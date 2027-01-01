// External client compiled only against the real PDF renderer and viewer.
import Foundation
import PDFCore
import PDFRenderer
import PDFViewer

func renderFirstPage(of data: Data, size: CGSize) async throws -> PDFReplayTile {
    let renderer = try PDFMetalDocument(data: data)
    return try await renderer.render(page: 1, box: .cropBox, pixels: size)
}

@MainActor
func pdfView(for document: PDFDocument, query: String) -> PDFView {
    let view = PDFView(frame: .zero)
    view.document = document
    view.displayBox = .cropBox
    view.highlightedSelections = document.findString(query)
    if let match = view.highlightedSelections?.first {
        view.go(to: match)
        view.setCurrentSelection(match, animate: false)
    }
    return view
}
