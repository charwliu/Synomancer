import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct ReaderNoteEmbedEnvironment {
    let library: ReaderLibrary
    let revision: ReaderNoteRevision
    let refresh: UUID
    let openNote: (ReaderNoteWikiLink.Destination) -> Void
    let openPDF: (ReaderSourceCitation) -> Void
    let confirm: (ReaderNoteEmbedBinding.Target, ReaderNoteEmbed, ReaderNoteRevision, String) async throws -> Void
}

struct ReaderNoteEmbedView: View {
    let embed: ReaderNoteEmbed
    let origin: ReaderNoteRevision
    let source: String
    let trail: [UUID]
    let environment: ReaderNoteEmbedEnvironment

    @State private var cloud = ReaderCloudController.shared
    @State private var loaded: (input: Input, content: ReaderNoteEmbedContent)?
    @State private var updating = false
    @State private var failure: String?
    @State private var downloadRequest: DownloadRequest?
    @State private var downloadError: String?

    private struct Input: Equatable {
        let revision: UUID
        let embed: ReaderNoteEmbed
        let source: Data
    }

    private struct Request: Equatable {
        let refresh: UUID
        let input: Input
    }

    private struct DownloadRequest: Equatable {
        let input: Input
        let account: UUID
        let page: ReaderNotePDFEmbed
    }

    private var input: Input { .init(revision: origin.id, embed: embed, source: Data(source.utf8)) }

    private func activeDownload(for input: Input) -> DownloadRequest? {
        guard let downloadRequest, downloadRequest.input == input, downloadRequest.account == cloud.libraryRevision
        else { return nil }
        return downloadRequest
    }

    static func height(for embed: ReaderNoteEmbed, width: CGFloat) -> CGFloat {
        embed.isPDF ? max(200, min(450, width * 0.88)) : 226
    }

    var body: some View {
        let input = self.input
        let activeDownload = activeDownload(for: input)
        VStack(alignment: .leading, spacing: 0) {
            switch loaded?.input == input ? loaded?.content : nil {
            case let .note(destination, revision, range):
                let link = ReaderNoteLinkBinding(source: 0..<0, destination: destination, revision: revision)
                let target = link.map { ReaderNoteEmbedBinding.Target.note($0.targetNoteID, $0.targetBlock) }
                header(destination.title, icon: "note.text", target: target) { environment.openNote(destination) }
                Divider()
                ReaderEmbeddedNoteBody(revision: revision, range: range, trail: trail + [revision.noteID], environment: environment)
                    .id(destination.id)
            case let .pdf(title, page, anchor, bytes):
                header(String(appLocalized: "\(title) · Page \(page)"), icon: "doc.richtext", target: .pdf(anchor)) {
                    environment.openPDF(anchor.citation(label: title))
                }
                Divider()
                pdfImage(bytes)
            case let .pdfNeedsDownload(title, page, anchor):
                header(String(appLocalized: "\(title) · Page \(page)"), icon: "doc.richtext", target: nil, open: nil)
                Divider()
                VStack(spacing: 8) {
                    if activeDownload != nil {
                        ProgressView("Downloading")
                    } else if cloud.enabled {
                        Button("Download PDF", systemImage: "icloud.and.arrow.down") {
                            downloadRequest = .init(input: input, account: cloud.libraryRevision, page: anchor)
                        }
                        .accessibilityIdentifier("DownloadEmbeddedPDF")
                    } else {
                        Text("Enable iCloud Library to download this PDF.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .choose(let candidates):
                placeholder("Choose an Embed Target")
                Menu("Choose Target") {
                    ForEach(candidates) { candidate in
                        Button {
                            confirm(candidate.target)
                        } label: {
                            Text(candidate.detail.isEmpty ? candidate.title : "\(candidate.title) · \(candidate.detail)")
                        }
                    }
                }
                .disabled(updating)
                .padding([.horizontal, .bottom], 12)
            case .unavailable: placeholder("Embedded Source Unavailable")
            case .restricted: placeholder("PDF Permissions Prevent Embedding")
            case .cycle: placeholder("Circular Note Embed")
            case .nestingLimit: placeholder("Nested Embed Limit Reached")
            case nil:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background, in: .rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary).allowsHitTesting(false) }
        .task(id: Request(refresh: environment.refresh, input: input)) {
            await load(input)
        }
        .task(id: activeDownload) {
            if let activeDownload { await downloadPDF(activeDownload) }
        }
        .alert("Could Not Associate Embed", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
        .alert("Could Not Download PDF", isPresented: Binding(
            get: { downloadError != nil }, set: { if !$0 { downloadError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(downloadError ?? "")
        }
    }

    private func header(_ title: String, icon: String,
                        target: ReaderNoteEmbedBinding.Target?, open: (() -> Void)?) -> some View {
        HStack(spacing: 8) {
            Label(title, systemImage: icon)
                .font(.callout.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: 4)
            if let target, let occurrence = embed.match.sourceBytes(in: source),
               origin.embedBinding(at: occurrence, in: Data(source.utf8)) == nil {
                Button("Save Embed Target", systemImage: "pin") { confirm(target) }
                    .labelStyle(.iconOnly)
                    .help("Save Embed Target")
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("SaveEmbedTarget")
                    .disabled(updating)
            }
            if let open {
                Button("Open Source", systemImage: "arrow.up.right", action: open)
                    .labelStyle(.iconOnly)
                    .help("Open Source")
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("OpenEmbedSource")
            }
        }
        .padding(10)
    }

    private func placeholder(_ title: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(title, systemImage: "link").font(.callout.weight(.semibold))
            Text(embed.name.isEmpty ? String(appLocalized: "Current Note") : embed.name)
                .foregroundStyle(.secondary)
                .font(.caption)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(12)
    }

    @ViewBuilder private func pdfImage(_ bytes: Data) -> some View {
        #if os(macOS)
        let image = NSImage(data: bytes).map(Image.init(nsImage:))
        #else
        let image = UIImage(data: bytes).map(Image.init(uiImage:))
        #endif
        if let image {
            image.resizable().scaledToFit().padding(6)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel("Embedded PDF Page")
        } else {
            placeholder("Embedded Source Unavailable")
        }
    }

    private func load(_ input: Input) async {
        do {
            let result = try await environment.library.contentForNoteEmbed(embed, from: origin, source: source, trail: trail)
            guard !Task.isCancelled else { return }
            loaded = (input, result)
        } catch {
            if !Task.isCancelled { loaded = (input, .unavailable) }
        }
    }

    private func downloadPDF(_ request: DownloadRequest) async {
        let library = environment.library
        let controller = cloud
        do {
            try await library.downloadPDFForNoteEmbed(request.page) { file in
                try await controller.download(file, library: library, account: request.account)
            }
            guard !Task.isCancelled else { return }
            await load(request.input)
        } catch {
            if !Task.isCancelled { downloadError = error.localizedDescription }
        }
        if !Task.isCancelled { downloadRequest = nil }
    }

    private func confirm(_ target: ReaderNoteEmbedBinding.Target) {
        updating = true
        Task {
            defer { updating = false }
            do { try await environment.confirm(target, embed, origin, source) }
            catch { failure = error.localizedDescription }
        }
    }
}

private struct ReaderEmbeddedNoteBody: View {
    let revision: ReaderNoteRevision
    let range: NSRange
    let trail: [UUID]
    let environment: ReaderNoteEmbedEnvironment

    private enum Item {
        case prose(ReaderMarkdownDocument)
        case embed(ReaderNoteEmbed)
    }

    @State private var items: [Item] = []

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        switch item {
                        case .prose(let document):
                            ReaderMarkdownAnswerView(document: document)
                        case .embed(let embed):
                            ReaderNoteEmbedView(embed: embed, origin: revision, source: revision.markdown,
                                                trail: trail, environment: environment)
                                .frame(height: ReaderNoteEmbedView.height(for: embed, width: geometry.size.width - 20))
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: revision.id) {
            let source = revision.markdown as NSString
            let nested = ReaderNoteEmbed.matches(in: revision.source).filter {
                $0.match.source.location >= range.location && NSMaxRange($0.match.source) <= NSMaxRange(range)
            }
            var result: [Item] = []
            var cursor = range.location
            func appendText(to end: Int) {
                guard cursor < end else { return }
                let text = source.substring(with: NSRange(cursor..<end))
                if !text.allSatisfy(\.isWhitespace) { result.append(.prose(ReaderMarkdownDocument(text))) }
            }
            for embed in nested {
                appendText(to: embed.match.source.location)
                result.append(.embed(embed))
                cursor = NSMaxRange(embed.match.source)
            }
            appendText(to: NSMaxRange(range))
            items = result
        }
    }
}
