#if os(macOS)
import SwiftUI

struct BookProofView: View {
    let job: BookTranslation
    let blocks: [BookTranslation.Block]
    let scope: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var store: BookProofStore?
    @State private var rows = [Int: BookProof.Row]()
    @State private var budget = BookProof.Budget()
    @State private var cap = 50000
    @State private var index = 0
    @State private var choices = [ResearchRemote.Option]()
    @State private var selected = ""
    @State private var lookups = [BookProof.Lookup]()
    @State private var approval: BookProof.Preview?
    @State private var editing: BookProof.Row?
    @State private var text = ""
    @State private var message: String?
    @State private var busy = false
    @State private var sending = false
    @State private var reviewing = false

    private var block: BookTranslation.Block { blocks[index] }
    private var row: BookProof.Row { rows[index] ?? .init(id: index) }
    private var option: ResearchRemote.Option? { choices.first { $0.id == selected } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("校对与修订").font(.title2.bold())
                Text(verbatim: job.title).lineLimit(1)
                Spacer()
                if busy || sending { ProgressView().controlSize(.small) }
                Button("全书核对") { reviewing = true }
                    .sheet(isPresented: $reviewing) {
                        TranslationCoverageView(job: job, blocks: blocks, scope: scope, revisions: rows, edit: { index = $0 })
                    }
                Button("刷新") { perform { try await refresh() } }
                Button("关闭") { dismiss() }
            }
            HStack {
                Picker("OpenAI", selection: $selected) {
                    Text("不使用远程校对").tag("")
                    ForEach(choices) { choice in
                        Text(verbatim: choice.service.name + " · " + choice.model).tag(choice.id)
                    }
                }
                Stepper("全书上限 \(cap) 词元", value: $cap, in: 5000...1000000, step: 5000)
            }
            Text("已使用 \(budget.used) · 在途及待确认 \(budget.reserved) · 仅在批准本段时应用上限。每次只发送一段及术语表。")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("上一段") { index -= 1 }.disabled(index == 0)
                Button("下一段") { index += 1 }.disabled(index + 1 >= blocks.count)
                Stepper("第 \(index + 1) / \(blocks.count) 段", value: $index, in: 0...(blocks.count - 1))
                    .fixedSize()
                Button("下一待审段") {
                    if let next = (1...blocks.count).map({ (index + $0) % blocks.count }).first(where: {
                        guard let status = rows[$0]?.phase else { return false }
                        return [.review, .invalid, .pending, .unknown].contains(status)
                    }) { index = next }
                    else { message = "暂无待审回包。" }
                }
                TranslationPassageButtons(job: job, blocks: blocks, block: block, scope: scope)
                Spacer()
                Text(block.fixed ? "保留原件" : row.phase.rawValue).bold()
                Text("已确认 \(rows.values.filter { $0.phase == .accepted }.count) 段")
            }
            if let cell = block.structure?.cell?.placement {
                Text(verbatim: cell.description).font(.caption).foregroundStyle(.secondary)
            }
            HStack(alignment: .top, spacing: 12) {
                column("原文", block.originalText)
                column("本机译稿", block.draftText)
                if let bytes = block.structure?.png, let image = NSImage(data: bytes) {
                    Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 220)
                        .accessibilityLabel(Text(verbatim: block.originalText))
                } else {
                    column("校对建议", block.fixed ? "不发送至远程模型。" :
                        (row.phase == .pending ? "已暂存，继续后可审核。" : row.suggestion ?? "暂无建议"))
                }
            }
            if let edited = row.edited {
                Text("当前修订稿").bold()
                ScrollView { Text(verbatim: edited).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                    .frame(maxHeight: 84)
            }
            if let issue = block.issue { Text(verbatim: issue).foregroundStyle(.orange) }
            if row.phase != .pending, let warning = row.warning {
                ScrollView { Text(verbatim: warning).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                    .frame(maxHeight: 50).foregroundStyle(.orange)
            }
            if row.awaiting {
                Text("暂停会暂存回包。取消只丢弃本段结果，已发出的请求仍可能计费。").font(.caption)
            }
            if let message { Text(verbatim: message).foregroundStyle(.orange).lineLimit(3) }
            controls
        }
        .padding(18).frame(width: 900, height: 640)
        .disabled(busy)
        .onChange(of: index) { message = nil }
        .task { await setup() }
        .sheet(item: $approval) { preview in approvalSheet(preview) }
        .sheet(item: $editing) { snapshot in
            VStack(alignment: .leading) {
                Text("人工修订 · 第 \(snapshot.id + 1) 段").font(.headline)
                Text("保存后原有建议失效，迟到的回包只结算用量。")
                TextEditor(text: $text).font(.body)
                HStack {
                    Button("取消") { editing = nil }
                    Spacer()
                    Button("保存修改") {
                        editing = nil
                        change(snapshot, .edit(text))
                    }.disabled(!ResearchRun.valid(text, 16000))
                }
            }.padding().frame(width: 540, height: 390)
        }
        .onReceive(NotificationCenter.default.publisher(for: ReaderLibrary.partitionChanged).receive(on: RunLoop.main)) { _ in
            approval = nil
            editing = nil
            dismiss()
        }
    }

    private func column(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading) {
            Text(verbatim: title).bold()
            ScrollView {
                Text(verbatim: body).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        }.frame(maxWidth: .infinity)
    }

    private func preview(_ option: ResearchRemote.Option, allowLookup: Bool) {
        guard let store else { return }
        let n = index
        perform {
            try await validate()
            let target = BookProofRemote.target(option)
            try BookProofRemote.check(target)
            approval = try await store.preview(n, target: target, limit: cap, allowLookup: allowLookup)
        }
    }

    private func recover(_ item: BookProof.Lookup) {
        guard let store else { return }
        perform {
            guard try await ReaderLibrary.shared.researchLocation().scope == scope else { throw ReaderFailure.cloudAccountChanged }
            try await BookProofRemote.lookup(item, store: store, validate: validate)
            try await refresh()
            message = "已核对本次用量。仅有效的当前建议可供审核。"
        }
    }

    private var controls: some View {
        HStack {
            if row.canSend && block.translation != nil {
                if let option, BookProofRemote.target(option).supportsLookup {
                    Menu("预览本段发送") {
                        Button("默认 · 不存储响应") { preview(option, allowLookup: false) }
                        Button("允许 OpenAI 存储本段响应以便补查…") { preview(option, allowLookup: true) }
                    }.fixedSize().disabled(sending)
                } else {
                    Button("预览本段发送") {
                        if let option { preview(option, allowLookup: false) }
                    }.disabled(option == nil || sending)
                }
            }
            let pending = lookups.filter { $0.block == index }
            if !pending.isEmpty {
                Menu("补查回执") {
                    ForEach(pending) { item in
                        Button("\(item.id == row.attempt && row.phase == .unknown ? "查建议与用量" : "仅对账") · \(item.model) · \(item.id.uuidString.prefix(8))") {
                            recover(item)
                        }
                    }
                }.fixedSize().disabled(sending)
                .help("仅向 OpenAI 查询已有响应，不重新发送原文或译稿。")
            } else if row.phase == .unknown {
                Text("无可查回执，保留预留。").font(.caption)
            }
            if row.phase == .sending { Button("暂停") { change(row, .pause) } }
            if row.phase == .paused || row.phase == .pending { Button("继续") { change(row, .resume) } }
            if row.phase == .review {
                Button("接受建议") { change(row, .accept) }
                    .disabled(BookProof.structuralIssue(source: block.source, candidate: row.suggestion ?? ""))
            }
            if row.awaiting || row.phase == .unknown || row.phase == .pending || row.phase == .review {
                Button("取消本段校对", role: .destructive) { change(row, .cancel) }
            }
            if block.translation != nil {
                Button("人工修订") {
                    text = (row.phase == .review ? row.suggestion : nil) ?? row.edited ?? block.translation ?? ""
                    editing = row
                }
            }
            Spacer()
            BookCloudButton(filename: "Revision-\(job.id).zip") {
                try await validate()
                try await refresh()
                let edition = try BookProof.edition(blocks, rows: rows)
                let source = try await TranslationSource.open(job.config.book, generation: job.config.generation, scope: scope)
                return try await source.cloudPackage(job, blocks: edition.blocks, edition: edition.label, digest: edition.digest)
            }
            Button("另存修订稿") { perform { try await export() } }
        }.disabled(store == nil)
    }

    private func approvalSheet(_ preview: BookProof.Preview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("第 \(preview.block + 1) 段 · OpenAI 对照校对").font(.title2.bold())
            Text(verbatim: preview.target.model + " · " + preview.target.endpoint.absoluteString)
            Text("预算 \(preview.budget.limit)，剩余 \(preview.budget.remaining)，本段预留 \(preview.estimate) 个词元。仅在有权外发时批准。")
            if preview.allowLookup {
                Text("批准后允许 OpenAI 存储本段请求和响应，包括原文、译稿和术语表，并关联随机尝试 ID。中断后可手动补查，能否取回取决于服务保留策略。仅适用于本次发送。")
                    .foregroundStyle(.orange)
            }
            if let retry = preview.retry {
                Text("尚无法确认尝试 \(retry.uuidString) 的用量。重试可能重复计费，旧预留继续占用预算。")
                    .foregroundStyle(.orange)
            }
            ScrollView {
                Text(verbatim: BookProof.instruction + "\n\n" + preview.prompt)
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            HStack {
                Button("不发送") { approval = nil }
                Spacer()
                Button(preview.retry == nil ? "批准本段" : "确认可能重复计费并重试") {
                    approval = nil
                    send(preview)
                }.buttonStyle(.borderedProminent).disabled(preview.estimate > preview.budget.remaining)
            }
        }.padding().frame(width: 650, height: 540)
    }

    private func validate() async throws {
        let source = try await TranslationSource.open(job.config.book, generation: job.config.generation, scope: scope)
        guard source.document.key == job.config.revision else { throw ReaderFailure.externalBookChanged }
        try await source.validate()
    }

    private func setup() async {
        do {
            let location = try await ReaderLibrary.shared.researchLocation()
            guard scope == location.scope else { throw ReaderFailure.cloudAccountChanged }
            store = try BookProofStore(url: location.url, job: job)
            try await refresh()
            cap = budget.limit
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(1))
                if sending || rows.values.contains(where: { $0.awaiting }) { try await refresh() }
            }
        } catch is CancellationError {} catch { message = error.localizedDescription }
    }

    private func refresh() async throws {
        guard let store, try await ReaderLibrary.shared.researchLocation().scope == scope else { throw ReaderFailure.cloudAccountChanged }
        let snapshot = try await store.snapshot()
        lookups = snapshot.lookups
        rows = snapshot.rows
        budget = snapshot.budget
        choices = (try? ResearchRemote.choices()) ?? []
        if option == nil { selected = "" }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do { try await operation() }
            catch { message = error.localizedDescription; try? await refresh() }
        }
    }

    private func change(_ snapshot: BookProof.Row, _ action: BookProof.Action) {
        guard let store else { return }
        perform {
            switch action {
            case .cancel, .pause: break
            default: try await validate()
            }
            switch action {
            case .resume, .accept:
                guard let target = snapshot.target else { throw TranslationFailure("缺少校对服务。") }
                try BookProofRemote.check(target)
            default: break
            }
            try await store.change(snapshot, action)
            try await refresh()
        }
    }

    private func send(_ request: BookProof.Preview) {
        guard let store, !sending else { return }
        sending = true
        message = nil
        Task {
            defer { sending = false }
            do {
                try await BookProofRemote.send(request, retry: request.retry, store: store, validate: validate)
            } catch { message = error.localizedDescription }
            try? await refresh()
        }
    }

    private func export() async throws {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard await panel.begin() == .OK, let folder = panel.url else { return }
        try await validate()
        try await refresh()
        let edition = try BookProof.edition(blocks, rows: rows)
        let source = try await TranslationSource.open(job.config.book, generation: job.config.generation, scope: scope)
        let folderURL = try await source.export(job, blocks: edition.blocks, parent: folder,
                                               edition: edition.label, digest: edition.digest)
        message = "已导出 " + folderURL.lastPathComponent + " · 核对结果见 review.txt"
    }
}
#endif
