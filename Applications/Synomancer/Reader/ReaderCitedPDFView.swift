import PDFKit
import SwiftUI

@MainActor
struct ReaderCitedPDFView: View {
    private let document: PDFDocument
    private let target: ReaderAIPDFCitation.ViewportTarget
    @State private var result: ReaderPDFNavigationView.ReadingRestoreResult?

    init(document: PDFDocument, fingerprint: String, pages: [String], target: ReaderAICitationTarget) throws {
        guard pages.count == document.pageCount else { throw ReaderAINoteCitationError.invalidFile }
        guard let resolved = ReaderAIPDFCitation.resolveViewport(target, in: document, fingerprint: fingerprint,
                                                                pageIDs: pages, displayBox: .cropBox) else {
            throw ReaderAINoteCitationError.passageUnavailable
        }
        self.document = document
        self.target = resolved
    }

    var body: some View {
        ReaderCitedPDFSurface(document: document, target: target) { result = $0 }
            .opacity(result == .visible ? 1 : 0)
            .allowsHitTesting(result == .visible)
            .accessibilityHidden(result != .visible)
            .overlay {
                if result == nil {
                    ProgressView("Verifying Original Passage")
                } else if result != .visible {
                    ContentUnavailableView("Could Not Open Citation", systemImage: "book.closed",
                        description: Text(ReaderAINoteCitationError.passageUnavailable.localizedDescription))
                }
            }
    }
}

@MainActor
private struct ReaderCitedPDFSurface {
    let document: PDFDocument
    let target: ReaderAIPDFCitation.ViewportTarget
    let finished: (ReaderPDFNavigationView.ReadingRestoreResult) -> Void

    private func makePDFView() -> ReaderPDFNavigationView {
        let view = ReaderPDFNavigationView(frame: .zero)
        view.displayMode = .singlePageContinuous
        view.displayBox = .cropBox
        view.document = document
        view.autoScales = true
        view.restoreReadingPage(target.page, region: target.region) { [weak view] result in
            guard let view else { return }
            if result == .visible { target.showHighlight(in: view) }
            finished(result)
        }
        return view
    }
}

#if os(macOS)
extension ReaderCitedPDFSurface: NSViewRepresentable {
    func makeNSView(context: Context) -> ReaderPDFNavigationView { makePDFView() }
    func updateNSView(_ view: ReaderPDFNavigationView, context: Context) {}
    static func dismantleNSView(_ view: ReaderPDFNavigationView, coordinator: ()) {
        view.cancelReadingRestore(notify: false)
    }
}
#else
extension ReaderCitedPDFSurface: UIViewRepresentable {
    func makeUIView(context: Context) -> ReaderPDFNavigationView { makePDFView() }
    func updateUIView(_ view: ReaderPDFNavigationView, context: Context) {}
    static func dismantleUIView(_ view: ReaderPDFNavigationView, coordinator: ()) {
        view.cancelReadingRestore(notify: false)
    }
}
#endif
