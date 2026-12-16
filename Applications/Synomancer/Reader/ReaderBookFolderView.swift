import SwiftUI
import UniformTypeIdentifiers

struct ReaderBookFolderView: View {
    let library: ReaderLibrary
    let query: String
    let formatFilter: String
    let open: (ReaderBook) -> Void

    @State private var listing: ReaderBookFolder.Listing?
    @Environment(\.scenePhase) private var scenePhase
    @State private var unavailable = false
    @State private var choosingFolder = false
    @State private var writable = false
    @State private var explainInbox = false
    @State private var inboxOnly = false
    @State private var selection = Set<String>()
    @State private var work: Task<Void, Never>?
    @State private var opening: String?
    @State private var error: String?

    private var entries: [ReaderBookFolder.Entry] {
        (listing?.entries ?? []).filter {
            (!inboxOnly || $0.inInbox) && (query.isEmpty || $0.relativePath.localizedStandardContains(query)) &&
                (formatFilter.isEmpty || $0.format.rawValue == formatFilter)
        }
    }

    var body: some View {
        Group {
            if let listing {
                VStack(spacing: 0) {
                    HStack {
                        Label(listing.name, systemImage: "folder")
                            .font(.headline)
                            .lineLimit(1)
                        Spacer()
                        Button("Refresh Books", systemImage: "arrow.clockwise") { run { try await refresh() } }
                            .labelStyle(.iconOnly)
                            .help("Refresh Books")
                        Menu("Book Folder", systemImage: "ellipsis.circle") {
                            Button("设置收书目录…", systemImage: "tray.and.arrow.down") { explainInbox = true }
                            Button("选择只读目录…", systemImage: "folder") { writable = false; choosingFolder = true }
                            Button("Disconnect Folder", systemImage: "link.badge.minus") {
                                run {
                                    try await library.unlinkBookFolder()
                                    try await refresh()
                                }
                            }
                        }
                        .labelStyle(.iconOnly)
                    }
                    .padding()
                    .disabled(work != nil)
                    if listing.writable {
                        HStack {
                            Toggle("只看 Inbox", isOn: $inboxOnly)
                            Spacer()
                            Button("登记所选（\(selection.count)）") { registerSelected() }
                                .disabled(selection.isEmpty)
                        }
                        .padding(.horizontal).disabled(work != nil)
                        Text("导入到书库的外部文件将复制到此目录的 Inbox。打开待登记书籍也会完成登记。")
                            .font(.caption).foregroundStyle(.secondary).padding(.horizontal).padding(.bottom, 8)
                    }
                    if entries.isEmpty {
                        ContentUnavailableView(query.isEmpty && formatFilter.isEmpty ? "No Books in This Folder" : "No Matching Books",
                                               systemImage: "books.vertical")
                    } else {
                        List(entries) { entry in
                            HStack {
                                if listing.writable && entry.inInbox && !entry.registered {
                                    Button {
                                        if !selection.insert(entry.id).inserted { selection.remove(entry.id) }
                                    } label: {
                                        Image(systemName: selection.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                                    }
                                    .accessibilityLabel("选择待登记书籍")
                                    .buttonStyle(.plain)
                                }
                                Button {
                                    run {
                                        opening = entry.id
                                        defer { opening = nil }
                                        let book = try await library.openBookFolderEntry(entry)
                                        try Task.checkCancellation()
                                        open(book)
                                        try await refresh()
                                    }
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: entry.format == .pdf ? "doc.richtext" : "book.closed")
                                            .foregroundStyle(.secondary)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(entry.title).lineLimit(2)
                                            if !entry.parent.isEmpty {
                                                Text(entry.parent).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                            }
                                        }
                                        Spacer()
                                        if listing.writable && entry.inInbox {
                                            Text(entry.registered ? "已登记" : "待登记").font(.caption)
                                        }
                                        if opening == entry.id {
                                            ProgressView().controlSize(.small).accessibilityLabel("Opening book")
                                        } else {
                                            Text(entry.format.rawValue.uppercased()).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    .contentShape(.rect)
                                }
                                .buttonStyle(.plain)
                            }
                            .disabled(work != nil)
                        }
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("Book Folder", systemImage: "folder")
                } description: {
                    Text("设置可写目录收书，或选择只读目录原地阅读。")
                } actions: {
                    Button("设置收书目录…") { explainInbox = true }.disabled(work != nil)
                    Button("选择只读目录…") { writable = false; choosingFolder = true }.disabled(work != nil)
                    if unavailable {
                        Button("断开不可用目录") {
                            run {
                                try await library.unlinkBookFolder()
                                try await refresh()
                            }
                        }.disabled(work != nil)
                    }
                }
            }
        }
        .confirmationDialog("设置收书目录", isPresented: $explainInbox, titleVisibility: .visible) {
            Button("选择可写目录…") { writable = true; choosingFolder = true }
        } message: {
            Text("将创建 Inbox。以后从外部导入书库的文件会复制到这里，保留原件。目录内的书直接登记。更换目录将断开原书架的文件关联。")
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            do {
                let access = ReaderImportSource(try result.get())
                run {
                    defer { withExtendedLifetime(access) {} }
                    try await library.linkBookFolder(access.url, writable: writable)
                    inboxOnly = writable
                    try await refresh()
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
        .onChange(of: query) { selection.removeAll() }
        .onChange(of: formatFilter) { selection.removeAll() }
        .onAppear { run { try await refresh() } }
        .onChange(of: scenePhase) {
            if scenePhase == .active && listing?.writable == true { run { try await refresh() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerLibraryChanged)) { _ in
            run { try await refresh() }
        }
        .onDisappear { work?.cancel() }
        .alert("Book Folder", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func registerSelected() {
        let chosen = entries.filter { selection.contains($0.id) && $0.inInbox && !$0.registered }
        run {
            var failures = [String]()
            for entry in chosen {
                try Task.checkCancellation()
                do { _ = try await library.openBookFolderEntry(entry) }
                catch is CancellationError { throw CancellationError() }
                catch { failures.append(entry.filename + " · " + error.localizedDescription) }
            }
            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
            ReaderCloudController.shared.requestSync()
            try await refresh()
            if !failures.isEmpty { error = failures.joined(separator: "\n") }
        }
    }

    private func refresh() async throws {
        let updated: ReaderBookFolder.Listing?
        do { updated = try await library.bookFolderListing() }
        catch {
            if !Task.isCancelled { listing = nil; unavailable = true }
            throw error
        }
        try Task.checkCancellation()
        unavailable = false
        selection.removeAll()
        if updated?.writable != true { inboxOnly = false }
        listing = updated
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        work = Task {
            defer { work = nil }
            do { try await action() }
            catch is CancellationError {}
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

struct ReaderImportPreview: View {
    let plan: ReaderBookFolder.Plan
    let opening: Bool
    let confirm: ([UUID: String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var batch = ""
    @State private var overrides = [UUID: String]()

    private func destination(_ item: ReaderBookFolder.Plan.Item) -> ReaderBookFolder.Location? {
        item.inPlace ?? plan.locations.first { $0.id == (overrides[item.id] ?? batch) }
    }

    @ViewBuilder private var choices: some View {
        if !plan.locations.contains(where: { $0.id.isEmpty }) { Text("请选择目录").tag("") }
        ForEach(plan.locations) { location in
            Text(verbatim: location.name + (location.url == nil ? "（不可用）" : "")).tag(location.id)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("确认收书").font(.title2.bold())
            if plan.items.count > 1 {
                Picker("默认分类", selection: $batch) { choices }
            }
            Text("保留来源文件。重复书籍复用已登记的原件，同名异版自动改名。")
                .font(.caption).foregroundStyle(.secondary)
            List(plan.items) { item in
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: item.source.url.lastPathComponent).font(.headline)
                    if item.inPlace != nil {
                        Text("原地登记").foregroundStyle(.secondary)
                        Text(verbatim: item.source.url.path).font(.caption).textSelection(.enabled)
                    } else {
                        Picker("存储位置", selection: Binding(get: { overrides[item.id] ?? (plan.items.count > 1 ? "default" : batch) },
                                                           set: { overrides[item.id] = $0 == "default" ? nil : $0 })) {
                            if plan.items.count > 1 { Text("跟随默认分类").tag("default") }
                            choices
                        }
                        if let path = destination(item)?.destination?.path {
                            Text(verbatim: path).font(.caption).textSelection(.enabled)
                        } else {
                            Text("请选择可用目录或在设置中恢复授权。").foregroundStyle(.orange)
                        }
                    }
                }.padding(.vertical, 5)
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(opening ? "收入并打开" : "确认导入") {
                    confirm(Dictionary(uniqueKeysWithValues: plan.items.map { ($0.id, overrides[$0.id] ?? batch) }))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(plan.items.contains { destination($0)?.url == nil })
            }
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: 490, idealWidth: 580, minHeight: 350, idealHeight: 460)
        #endif
    }
}
