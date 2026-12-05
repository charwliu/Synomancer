import PDFKit
import SwiftUI

struct ReaderCitedEditionPresentation: Identifiable {
    let id = UUID()
    let prepared: ReaderPreparedBookCitation
    let reference: ReaderSourceCitation
    let library: ReaderLibrary
    let account: UUID

    var edition: ReaderCitedBookEdition { prepared.edition }
}

struct ReaderCitedEditionView: View {
    private enum Content {
        case pdf(ReaderCitedPDFView, ReaderReadingLease)
        case reflow(URL, ReaderEPUBSession, ReaderReadingLease)
        case web(URL, ReaderWebSession)
    }

    let presentation: ReaderCitedEditionPresentation
    @Environment(\.dismiss) private var dismiss
    @State private var content: Content?
    @State private var error: String?
    @State private var retry = UUID()
    @State private var verifiedSpeechID: UUID?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(presentation.edition.book.title).font(.headline).lineLimit(2)
                    if let revision = presentation.edition.revisionID {
                        Text("Version \(revision.prefix(8)) · Read Only")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        Text("Original File · Read Only")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                narrationMenu
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()
            Group {
                if let content {
                    switch content {
                    case .pdf(let view, _): view
                    case .reflow(let file, let session, let lease):
                        let fallback: (() -> Void)? = if case .web = presentation.reference.target.anchor {
                            { openLegacyRenderer(file, replacing: session, lease: lease) }
                        } else { nil }
                        ReaderCitedReflowView(presentation: presentation, file: file, session: session,
                                               legacyFallback: fallback, passageVerified: { verifiedSpeechID = session.speechID })
                    case .web(let file, let session):
                        ReaderCitedReflowView(presentation: presentation, file: file, session: session,
                                               passageVerified: { verifiedSpeechID = session.speechID })
                    }
                } else if let error {
                    ContentUnavailableView {
                        Label("Could Not Open Citation", systemImage: "book.closed")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Try Again") { retry = UUID() }
                    }
                } else {
                    ProgressView("Opening Cited Version")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(macOS)
        .frame(minWidth: 620, idealWidth: 900, minHeight: 440, idealHeight: 760)
        #endif
        .task(id: retry) { await open() }
        .onReceive(NotificationCenter.default.publisher(for: .readerLibraryChanged)) { _ in
            Task {
                if (try? await presentation.library.citedBookEdition(for: presentation.reference)) == nil {
                    dismiss()
                }
            }
        }
    }

    @ViewBuilder
    private var narrationMenu: some View {
        Group {
            switch content {
            case .reflow(_, let session, _) where verifiedSpeechID == session.speechID:
                ReaderReflowSpeechMenu(session: session)
            case .web(_, let session) where verifiedSpeechID == session.speechID:
                ReaderReflowSpeechMenu(session: session)
            default:
                EmptyView()
            }
        }
        .labelStyle(.iconOnly)
        .accessibilityIdentifier("CitedEditionReadAloud")
    }

    private func open() async {
        error = nil
        do {
            let cloud = ReaderCloudController.shared
            let edition = presentation.edition
            let library = presentation.library
            guard cloud.libraryRevision == presentation.account else { throw ReaderFailure.cloudAccountChanged }
            let file = presentation.prepared.file
            let lease = presentation.prepared.lease
            let resolved = try await library.citedBookEdition(for: presentation.reference)
            try Task.checkCancellation()
            guard cloud.libraryRevision == presentation.account else { throw ReaderFailure.cloudAccountChanged }
            guard resolved.matchesVersion(of: edition) else {
                throw ReaderAINoteCitationError.editionUnavailable
            }
            if edition.book.format == .pdf {
                guard let document = PDFDocument(url: file) else { throw ReaderAINoteCitationError.invalidFile }
                let positionOnly = if case .pdfPosition = presentation.reference.target.anchor { true } else { false }
                guard !document.isLocked, positionOnly || (!document.isEncrypted && document.allowsCopying) else {
                    throw ReaderAINoteCitationError.protectedPDF
                }
                let pages: [String]
                if case .pdf(let revision) = edition.content { pages = revision.pages }
                else { pages = ReaderPDFAnchor.originalPages(count: document.pageCount) }
                let view = try ReaderCitedPDFView(document: document, fingerprint: edition.file.fingerprint,
                                                  pages: pages, target: presentation.reference.target)
                content = .pdf(view, lease)
            } else {
                content = .reflow(file, ReaderEPUBSession(library: library, readingLease: lease, readOnly: true), lease)
            }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func openLegacyRenderer(_ file: URL, replacing session: ReaderEPUBSession, lease: ReaderReadingLease) {
        guard case .reflow(_, let current, _) = content, current === session,
              presentation.account == ReaderCloudController.shared.libraryRevision else { return }
        content = .web(file, ReaderWebSession(library: presentation.library, readingLease: lease, readOnly: true))
    }
}

private struct ReaderCitedReflowView<Session: ReaderReflowSession>: View {
    let presentation: ReaderCitedEditionPresentation
    let file: URL
    let session: Session
    var legacyFallback: (() -> Void)? = nil
    let passageVerified: () -> Void
    @State private var verified = false
    @State private var validationFailed = false

    var body: some View {
        Color.clear
            .overlay {
                session.readingSurface(acceptsArrows: verified, pageMode: true)
                    .opacity(verified ? 1 : 0)
                    .allowsHitTesting(verified)
                    .accessibilityHidden(!verified)
            }
            .overlay {
                if let error = session.error {
                    ContentUnavailableView("Could Not Open Citation", systemImage: "book.closed", description: Text(error))
                } else if verified {
                    ReaderPageEdgeControls(rightToLeft: session.progress?.rightToLeft ?? false,
                                           canGoToPrevious: session.canGoToPreviousPage, canGoToNext: session.canGoToNextPage,
                                           turnRight: session.turnFromEdge)
                } else if validationFailed {
                    ContentUnavailableView("Could Not Open Citation", systemImage: "book.closed",
                                           description: Text(ReaderAINoteCitationError.passageUnavailable.localizedDescription))
                } else if !verified {
                    ProgressView("Verifying Original Passage")
                }
            }
            .task {
                session.acceptsPageArrows = false
                guard let location = presentation.reference.target.reflowLocation else { return }
                let source = presentation.edition
                let derived: ReaderDerivedEPUB?
                if case .epub(let edition) = source.content { derived = edition }
                else { derived = nil }
                let appearance = await session.appearanceStore.load(for: source.book.generation)
                guard !Task.isCancelled else { return }
                await session.open(file: file, book: source.book, edition: derived, initialPosition: location,
                                   appearance: appearance, location: { _, _, _ in }, restored: nil, external: { _ in })
            }
            .task(id: session.ready) {
                guard session.ready else { return }
                let opened = await session.openAICitation(presentation.reference.target)
                guard !Task.isCancelled else { return }
                if !opened, let legacyFallback {
                    legacyFallback()
                    return
                }
                verified = opened
                validationFailed = !opened
                session.acceptsPageArrows = opened
                if opened { passageVerified() }
            }
            .task(id: session.error) {
                guard !Task.isCancelled, !verified, session.error != nil else { return }
                legacyFallback?()
            }
            .modifier(ReaderReflowSpeechAlerts(session: session, active: verified))
            .onDisappear { session.stop() }
    }
}
