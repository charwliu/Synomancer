#if os(macOS)
import SwiftUI

/// Subscription state is account-local and never becomes model chat history.
struct ChatTranslationLinks: View {
    let conversation: UUID
    private typealias Link = BookTranslationStore.ChatLink
    @State private var links = [Link]()
    @State private var store: BookTranslationStore?
    @State private var detail: Link?
    @State private var scope: UUID?
    @State private var detached = Set<UUID>()
    @State private var reload = UUID()
    @State private var error: String?

    var body: some View {
        VStack(spacing: 4) {
            if let detail {
                ScrollView {
                    BookTranslationView(initial: nil, focusedJob: detail.job.id, onClose: { self.detail = nil })
                }.frame(maxHeight: 340)
            } else if !links.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(links) { link in
                            let job = link.job
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Label { Text(verbatim: job.title).lineLimit(1) }
                                        icon: { Image(systemName: "character.book.closed") }
                                    Spacer()
                                    Button("管理") { detail = link }
                                    Button("取消跟踪") { detach(link) }
                                        .help("仅解除本对话的订阅，译书和其他对话继续运行。")
                                }
                                Text("\(job.phase.rawValue) · \(job.completed)/\(job.total) 段 · 待核对 \(job.issues) 项")
                                ProgressView(value: Double(job.completed), total: Double(max(1, job.total)))
                                if let execution = job.execution { LiveTranslationStatus(execution: execution).id(execution) }
                                if job.phase == .draft, let store { TranslationSteps(job: job, store: store) }
                                if let reason = job.reason { Text(verbatim: reason).foregroundStyle(.orange) }
                                if job.completed > 0, let store, let scope {
                                    TranslationDraftReader(job: job, store: store, scope: scope)
                                }
                            }.padding(8).background(.quaternary, in: .rect(cornerRadius: 10))
                        }
                    }
                }.frame(maxHeight: links.count == 1 ? 300 : 340)
                .scrollBounceBehavior(.basedOnSize)
            }
            if let error { Text(verbatim: error).foregroundStyle(.orange) }
        }
        .frame(maxWidth: 780)
        .padding(.horizontal)
        .task(id: reload) { await monitor() }
        .onReceive(NotificationCenter.default.publisher(for: ReaderLibrary.partitionChanged).receive(on: RunLoop.main)) { _ in
            links = []
            scope = nil
            store = nil
            detail = nil
            detached = []
            reload = UUID()
        }
    }

    private func detach(_ link: Link) {
        guard let store else { return }
        Task {
            do {
                try await store.detach(link.id)
                detached.insert(link.id)
                links.removeAll { $0.id == link.id }
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }

    private func monitor() async {
        do {
            let location = try await ReaderLibrary.shared.researchLocation()
            let db = try BookTranslationStore(url: location.url)
            try Task.checkCancellation()
            scope = location.scope
            store = db
            var sources = [UUID: TranslationSource]()
            while !Task.isCancelled {
                let latest = try await db.chatLinks(conversation)
                var valid = [Link]()
                var next = [UUID: TranslationSource]()
                for link in latest {
                    let config = link.job.config
                    do {
                        let source: TranslationSource
                        if let cached = sources[link.id] { source = cached }
                        else {
                            source = try await TranslationSource.open(config.book, generation: config.generation, scope: location.scope)
                        }
                        guard source.document.key == config.revision else { continue }
                        try await source.validate()
                        next[link.id] = source
                        valid.append(link)
                    } catch is CancellationError { return }
                    catch { continue }
                }
                sources = next
                guard try await ReaderLibrary.shared.researchLocation().scope == location.scope else {
                    throw ReaderFailure.cloudAccountChanged
                }
                try Task.checkCancellation()
                let visible = valid.filter { !detached.contains($0.id) }
                if !links.elementsEqual(visible, by: { $0.id == $1.id && $0.job.revision == $1.job.revision }) {
                    links = visible
                    if let detail, !visible.contains(where: { $0.id == detail.id }) { self.detail = nil }
                }
                try await Task.sleep(for: .seconds(1))
            }
        } catch is CancellationError {} catch {
            guard !Task.isCancelled else { return }
            links = []
            detail = nil
            self.error = error.localizedDescription
        }
    }
}
#endif
