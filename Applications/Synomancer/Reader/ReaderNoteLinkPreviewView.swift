import SwiftUI

struct ReaderNoteLinkPreviewPresentation {
    let preview: ReaderNoteLinkPreview
    let open: (ReaderNoteWikiLink.Destination) -> Void
}

struct ReaderNoteLinkPreviewView: View {
    static let size = CGSize(width: 400, height: 290)

    let preview: ReaderNoteLinkPreview
    let close: () -> Void
    let open: (ReaderNoteWikiLink.Destination) -> Void

    @State private var selection: ReaderNoteLinkPreview.Target?

    private var target: ReaderNoteLinkPreview.Target? {
        selection ?? (preview.targets.count == 1 ? preview.targets.first : nil)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(target?.destination.title ?? String(appLocalized: "Linked Note Preview"))
                        .font(.headline)
                        .lineLimit(2)
                        .accessibilityIdentifier("NoteLinkPreviewTitle")
                    if let target {
                        subtitle(target.destination)
                    }
                }
                Spacer()
                Button("Close Preview", systemImage: "xmark", action: close)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("CloseNoteLinkPreview")
            }
            .padding(12)
            Divider()
            if let target {
                ReaderNoteLinkExcerptView(target: target)
                    .id(target.id)
                Divider()
                HStack {
                    if preview.targets.count > 1 {
                        Button("Other Targets") { selection = nil }
                    }
                    Spacer()
                    Button("Open Linked Note") { open(target.destination) }
                        .accessibilityIdentifier("OpenPreviewedNote")
                }
                .buttonStyle(.borderless)
                .padding(12)
            } else if preview.targets.isEmpty {
                ContentUnavailableView("Linked Note Unavailable", systemImage: "link")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Choose a Link Target")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.bottom, 8)
                        ForEach(preview.targets) { candidate in
                            Button { selection = candidate } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(candidate.destination.title).font(.callout.weight(.medium))
                                    subtitle(candidate.destination)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 7)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("NoteLinkPreviewTarget")
                        }
                    }
                    .padding(12)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func subtitle(_ destination: ReaderNoteWikiLink.Destination) -> some View {
        let duplicate = preview.targets.contains {
            $0.destination.noteID != destination.noteID &&
            $0.destination.title == destination.title && $0.destination.notebook == destination.notebook
        }
        return HStack(spacing: 4) {
            Text(destination.notebook)
            if let line = destination.line { Text("· Line \(line)") }
            if duplicate { Text(destination.noteID.uuidString.prefix(8)) }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}

private struct ReaderNoteLinkExcerptView: View {
    let target: ReaderNoteLinkPreview.Target
    @State private var document: ReaderMarkdownDocument?
    @State private var truncated = false

    var body: some View {
        Group {
            if let document, !document.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ReaderMarkdownAnswerView(document: document)
                        if truncated { Text("…").foregroundStyle(.secondary) }
                    }
                    .padding(12)
                }
            } else if document != nil {
                ContentUnavailableView("Empty Note", systemImage: "note.text")
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: target.id) {
            let excerpt = target.excerpt()
            document = ReaderMarkdownDocument(excerpt.markdown)
            truncated = excerpt.truncated
        }
    }
}
