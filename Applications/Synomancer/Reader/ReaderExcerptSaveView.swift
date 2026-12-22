import EBookLayout
import SwiftUI

struct ReaderExcerptSaveRequest: Identifiable {
    let id = UUID()
    let draft: ReaderNoteExcerptDraft
    let account: UUID
    let theme: ReaderWebAppearance.Theme?
    let inbox: Bool
}

struct ReaderExcerptSaveView: View {
    let request: ReaderExcerptSaveRequest
    let drafts: ReaderNoteDrafts
    let openNote: (UUID) -> Void
    @State private var saved: UUID?

    @Environment(\.dismiss) private var dismiss
    @State private var library: ReaderLibrary?
    @State private var notes: [ReaderPersonalNote] = []
    @State private var notebooks = [ReaderNotebook.defaultNotebook]
    @State private var notebookID = ReaderNotebook.defaultID
    @State private var existing = false
    @State private var sameBook = false
    @State private var selection: UUID?
    @State private var title = ""
    private enum ReadingMode: String, CaseIterable {
        case basic = "基础"
        case inspection = "检视"
        case analysis = "分析"
        case thematic = "主题"

        var prompts: [String] {
            switch self {
            case .basic: ["这段话说了什么？哪些词还需要弄清？"]
            case .inspection: ["它在目录中属于哪一部分？哪些段落值得回读？"]
            case .analysis: ["主题与结构", "主张与论证", "我的判断", "用途"]
            case .thematic: ["不同作者怎样回答同一问题？可在项目写作中继续主题对照。"]
            }
        }
    }

    @State private var readingMode = ReadingMode.basic
    @State private var comment = ""
    @State private var quoteHeight: CGFloat = 36
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let saved {
                Label("已加入收件箱", systemImage: "checkmark.circle").font(.headline)
                Text(verbatim: title).lineLimit(2)
                HStack {
                    Spacer()
                    Button("查看") {
                        dismiss()
                        if request.account == ReaderCloudController.shared.libraryRevision { openNote(saved) }
                    }
                    Button("继续阅读") { dismiss() }.buttonStyle(.borderedProminent)
                }
            } else {
                form
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(idealWidth: 510)
        .interactiveDismissDisabled(saving)
        .task {
            title = request.draft.bookTitle
            await load()
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(request.inbox ? "加入收件箱" : "Add to Note", systemImage: request.inbox ? "tray.and.arrow.down" : "note.text").font(.headline)
            Text("\(request.draft.bookTitle) · \(request.draft.target.label)").foregroundStyle(.secondary)
            if !request.draft.quote.isEmpty {
                ScrollView {
                    Text(request.draft.quote).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { quoteHeight = $0 }
                }
                .frame(height: min(150, max(1, quoteHeight)))
            }
            if request.draft.quote.isEmpty {
                Text("此处仅保存原文位置和你的感想，不提取受保护的文字。").font(.caption).foregroundStyle(.secondary)
            }
            if !request.inbox {
                Picker("Destination", selection: $existing) {
                    Text("New Note").tag(false)
                    Text("Existing Note").tag(true)
                }
                .pickerStyle(.segmented)
            }
            if existing {
                Toggle("只看本书当前版本的阅读记录", isOn: $sameBook).onChange(of: sameBook) { selection = nil }
                ReaderNoteDestinationPicker(notes: sameBook ? notes.filter { note in
                    note.current.excerpts?.contains { $0.draft.source == request.draft.source } == true
                } : notes, selection: $selection)
            } else {
                TextField("Note Title", text: $title).textFieldStyle(.roundedBorder)
                ReaderNotebookPicker(notebooks: notebooks, selection: $notebookID).disabled(saving)
            }
            if !existing {
                Picker("读法", selection: $readingMode) {
                    ForEach(ReadingMode.allCases, id: \.self) { mode in
                        Text(verbatim: mode.rawValue).tag(mode)
                    }
                }.pickerStyle(.segmented)
                if readingMode == .analysis {
                    ViewThatFits(in: .horizontal) {
                        HStack { analysisHeadings }.fixedSize()
                        Menu("插入分析小标题") { analysisHeadings }
                    }.controlSize(.small)
                } else {
                    Text(verbatim: readingMode.prompts.joined()).font(.caption).foregroundStyle(.secondary)
                }
            }
            Menu("插入阅读记录提纲") {
                Button("阅读目的与问题") { comment += "\n\n阅读目的：\n关键章节：\n待解问题：" }
                Button("提炼与用途") { comment += "\n\n重点：\n个人摘要：\n适用条件：\n用途标签：" }
            }
            TextField("Comment", text: $comment, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(3...6)
            if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.disabled(saving)
                if !existing {
                    Button("加入收件箱", systemImage: "tray.and.arrow.down") { save(inbox: true) }
                        .disabled(library == nil || saving)
                }
                if !request.inbox {
                    Button(existing ? "Append" : "Save") { save(inbox: false) }
                        .buttonStyle(.borderedProminent)
                        .disabled(library == nil || saving || (existing && selection == nil))
                }
            }
        }
        .disabled(saving)
    }

    private var analysisHeadings: some View {
        ForEach(readingMode.prompts, id: \.self) { title in
            Button(title) {
                if !comment.isEmpty { comment += "\n\n" }
                comment += "## \(title)\n\n"
            }
            .accessibilityLabel("插入小标题：\(title)")
        }
    }

    private func load() async {
        do {
            let loaded = try await ReaderLibrary.shared.currentLibrary()
            try await loadShelf(from: loaded)
            library = loaded
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func save(inbox: Bool) {
        guard let library, !saving, !existing || selection != nil else { return }
        let destination = existing ? selection : nil
        let notebookID = notebookID
        let comment = comment
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmedTitle.isEmpty ? String(appLocalized: "Book Excerpt") : trimmedTitle
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                if let destination { try await drafts.flushBeforeAppend(to: destination) }
                guard request.account == ReaderCloudController.shared.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
                let revision = try await library.saveExcerpt(request.draft, comment: comment, to: destination,
                                                  title: title, operation: request.id, notebookID: notebookID, inbox: inbox)
                guard request.account == ReaderCloudController.shared.libraryRevision else { return }
                drafts.didSaveNote()
                if inbox { saved = revision.noteID } else { dismiss() }
            } catch {
                self.error = error.localizedDescription
                if case ReaderNotebookError.unavailable = error { try? await loadShelf(from: library) }
            }
        }
    }

    private func loadShelf(from library: ReaderLibrary) async throws {
        let shelf = try await library.personalNoteShelf()
        guard request.account == ReaderCloudController.shared.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        notes = shelf.notes
        notebooks = shelf.notebooks
        if !notebooks.contains(where: { $0.id == notebookID }) { notebookID = ReaderNotebook.defaultID }
    }
}

struct ReaderNoteDestinationPicker: View {
    let notes: [ReaderPersonalNote]
    @Binding var selection: UUID?
    @State private var query = ""

    private var matches: [ReaderPersonalNote] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return notes.filter {
            search.isEmpty || title(for: $0).localizedCaseInsensitiveContains(search) ||
                (!$0.current.isPrivate && $0.current.markdown.localizedStandardContains(search))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search Notes", text: $query).textFieldStyle(.roundedBorder)
            if matches.isEmpty {
                Text(notes.isEmpty ? "No Notes" : "No Matching Notes").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 100, idealHeight: 144, maxHeight: 180, alignment: .topLeading)
            } else {
                List(matches) { note in
                    Button { selection = note.id } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(title(for: note))
                                if note.versions.count > 1 {
                                    Text("Multiple Versions").font(.caption).foregroundStyle(.secondary)
                                } else {
                                    Text(note.current.modifiedAt, format: .dateTime.day().month().hour().minute())
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if selection == note.id { Image(systemName: "checkmark") }
                        }
                    }
                    .disabled(note.versions.count > 1)
                    .accessibilityAddTraits(selection == note.id ? .isSelected : [])
                }
                .listStyle(.plain)
                .frame(minHeight: 100, idealHeight: 144, maxHeight: 180)
            }
        }
    }

    private func title(for note: ReaderPersonalNote) -> String {
        note.current.title.isEmpty ? String(appLocalized: "Untitled Note") : note.current.title
    }
}
