import SwiftUI

struct ReaderNoteLinksPanel: View {
    let noteID: UUID
    let revision: UUID
    let library: ReaderLibrary
    let close: () -> Void
    let openLink: (ReaderNoteLinks.Outgoing) -> Void
    let openPassage: (ReaderNoteLinks.Passage) -> Void
    let linkMention: (ReaderNoteLinks.Mention, ReaderNoteWikiLink.Destination) async throws -> Void

    @State private var result: ReaderNoteLinks?
    @State private var loadError: String?
    @State private var editError: String?
    @State private var linking: ReaderNoteLinks.Passage.ID?
    @State private var retry = UUID()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Note Links", systemImage: "link").font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Close Note Links", systemImage: "xmark", action: close)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
            .padding(12)
            Divider()
            if let result {
                rows(result)
            } else if let loadError {
                ContentUnavailableView {
                    Label("Could Not Load Note Links", systemImage: "link")
                } description: {
                    Text(loadError)
                } actions: {
                    Button("Retry") { retry = UUID() }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: [noteID, revision, retry]) { await load() }
        .alert("Could Not Link Mention", isPresented: Binding(
            get: { editError != nil }, set: { if !$0 { editError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(editError ?? "")
        }
    }

    private func rows(_ links: ReaderNoteLinks) -> some View {
        List {
            Section("Outgoing Links") {
                if links.outgoing.isEmpty { empty("No Outgoing Links") }
                ForEach(links.outgoing) { link in
                    Button { openLink(link) } label: {
                        let title = link.destinations.count == 1 ? link.destinations[0].title : link.passage.label
                        row(title: title, context: link.passage.context)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("OutgoingNoteLink")
                }
            }
            Section("Backlinks") {
                if links.backlinks.isEmpty { empty("No Backlinks") }
                ForEach(links.backlinks) { passage in
                    Button { openPassage(passage) } label: { row(title: passage.title, context: passage.context) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("NoteBacklink")
                }
            }
            Section("Unlinked Mentions") {
                if links.mentions.isEmpty { empty("No Unlinked Mentions") }
                ForEach(links.mentions) { mention in
                    HStack(alignment: .top) {
                        Button { openPassage(mention.passage) } label: {
                            row(title: mention.passage.title, context: mention.passage.context)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("UnlinkedNoteMention")
                        mentionAction(mention)
                            .disabled(linking != nil)
                            .accessibilityIdentifier("LinkNoteMention")
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    @ViewBuilder
    private func mentionAction(_ mention: ReaderNoteLinks.Mention) -> some View {
        if linking == mention.id {
            ProgressView().controlSize(.small)
        } else if let destination = mention.candidates.first, mention.candidates.count == 1 {
            Button("Link Mention", systemImage: "plus") { link(mention, to: destination) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
        } else if !mention.candidates.isEmpty {
            Menu("Link Mention", systemImage: "plus") {
                ForEach(mention.candidates) { destination in
                    Button { link(mention, to: destination) } label: {
                        let peers = mention.candidates.filter { $0.title == destination.title && $0.notebook == destination.notebook }
                        if peers.count > 1 {
                            Text("\(destination.title) · \(destination.notebook) · \(destination.noteID.uuidString.prefix(8))")
                        } else {
                            Text("\(destination.title) · \(destination.notebook)")
                        }
                    }
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
        }
    }

    private func row(title: String, context: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.callout.weight(.medium)).lineLimit(1)
            Text(context).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
    }

    private func empty(_ label: LocalizedStringKey) -> some View {
        Text(label).font(.caption).foregroundStyle(.secondary)
    }

    private func load() async {
        loadError = nil
        do {
            let snapshot = try await library.personalNoteLinks(for: noteID)
            guard !Task.isCancelled else { return }
            result = snapshot
        } catch {
            guard !Task.isCancelled else { return }
            result = nil
            loadError = error.localizedDescription
        }
    }

    private func link(_ mention: ReaderNoteLinks.Mention, to destination: ReaderNoteWikiLink.Destination) {
        guard linking == nil else { return }
        linking = mention.id
        Task {
            defer { linking = nil }
            do { try await linkMention(mention, destination) }
            catch { editError = error.localizedDescription }
        }
    }
}
