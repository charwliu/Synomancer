#if os(macOS) || os(iOS)
import SwiftUI
import UniformTypeIdentifiers

struct MacTaskTransferView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var packet: MacTaskTransfer?
    @State private var importing = false
    @State private var exporting = false
    @State private var exportFile: TaskFile?
    @State private var filename = ""
    @State private var issue: String?
    @State private var work: Task<Void, Never>?
    #if os(macOS)
    @State private var models = [String]()
    @State private var model = ""
    @State private var output: MacTaskTransfer?
    @State private var reviewingCode = false
    @State private var compiling = false
    @State private var translating = false
    #else
    @State private var kind = MacTaskTransfer.Kind.completion
    @State private var input = ""
    @State private var instruction = ""
    @State private var choosingProject = false
    @State private var openingCodeArchive = false
    #endif

    var body: some View {
        NavigationStack {
            Form {
                platformContent
                if let issue {
                    Text(verbatim: issue).foregroundStyle(.orange).textSelection(.enabled)
                }
            }
            .disabled(work != nil)
            .navigationTitle("Mac 任务接力")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if let work {
                        Button("停止") { work.cancel() }
                    } else {
                        Button("关闭") { dismiss() }
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 560, idealWidth: 680, minHeight: 420, idealHeight: 540)
        .task {
            models = (try? await LocalChatService.shared.models(cache: SpeechCacheAccess.configuration()).map(\.id)) ?? []
            model = models.first ?? ""
        }
        .sheet(isPresented: $reviewingCode) {
            if let text = packet?.text { CodeReviewView(initialGoal: text) }
        }
        .sheet(isPresented: $compiling) {
            if let project = packet?.project { BookTeXView(receivedInput: project) }
        }
        .sheet(isPresented: $translating) { BookTranslationView(initial: nil) }
        #else
        .sheet(isPresented: $openingCodeArchive) { CodeReviewView() }
        #endif
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            perform {
                let received = try await MacTaskTransfer.read(result.get())
                try Task.checkCancellation()
                #if os(macOS)
                guard received.kind != .completionResult else { throw MacTaskTransfer.Failure.wrongDirection }
                output = nil
                #else
                guard received.kind == .completionResult else { throw MacTaskTransfer.Failure.wrongDirection }
                #endif
                packet = received
            }
        }
        .fileExporter(isPresented: $exporting, document: exportFile, contentTypes: [.json], defaultFilename: filename) { result in
            exportFile = nil
            if case .failure(let error) = result { issue = error.localizedDescription }
        } onCancellation: { exportFile = nil }
        .interactiveDismissDisabled(work != nil)
        .onDisappear { work?.cancel() }
    }

    #if os(macOS)
    private var platformContent: some View {
        Group {
            Section("接收") {
                Button("打开 iPad 请求…") { importing = true }
                Button("接收整书翻译请求…") { translating = true }
            }
            if let packet {
                Section {
                    requestDetails(packet)
                } header: {
                    Text(verbatim: packet.kind.title)
                }
            }
        }
    }

    @ViewBuilder private func requestDetails(_ request: MacTaskTransfer) -> some View {
        if let text = request.text {
            Text(verbatim: text).textSelection(.enabled)
        }
        switch request.kind {
        case .completion:
            if let instruction = request.instruction { Text(verbatim: instruction).textSelection(.enabled) }
            if models.isEmpty {
                Text("请在 Mac 设置中选择含本地模型的目录，再重新打开接力窗口。")
            } else {
                Picker("本地模型", selection: $model) {
                    ForEach(models, id: \.self) { Text(verbatim: $0).tag($0) }
                }
                Button("运行补全") { complete(request) }
            }
            if let output, let text = output.text {
                Text(verbatim: text).textSelection(.enabled)
                Button("导出补全结果…") { perform { try export(output) } }
            }
        case .codeReview:
            Button("在代码任务中打开草稿") { reviewingCode = true }
        case .bookTeX:
            if let project = request.project {
                Text("源文件 \(project.files.count) 个（含插图）")
                Text(verbatim: project.digest).font(.caption.monospaced()).textSelection(.enabled)
                Button("打开排版编译…") { compiling = true }
            }
        case .completionResult:
            EmptyView()
        }
    }

    private func complete(_ request: MacTaskTransfer) {
        guard let text = request.text, let instruction = request.instruction, !model.isEmpty else { return }
        let selectedModel = model
        output = nil
        perform {
            let result = try await LocalChatService.shared.generate(
                modelID: selectedModel,
                messages: [.init(role: "system", content: instruction), .init(role: "user", content: text)],
                cache: SpeechCacheAccess.configuration(), onUpdate: { _, _ in }
            )
            try Task.checkCancellation()
            let response = MacTaskTransfer(id: request.id, kind: .completionResult, text: result.text)
            try response.validate()
            output = response
        }
    }
    #else
    private var platformContent: some View {
        Group {
            Section("发给 Mac") {
                Text("把请求保存到两台设备都能访问的文件夹，再到 Mac 的「Mac 任务接力」打开请求。")
                Picker("任务", selection: $kind) {
                    ForEach([MacTaskTransfer.Kind.completion, .codeReview, .bookTeX]) {
                        Text(verbatim: $0.title).tag($0)
                    }
                }
                outgoingFields
            }
            Section("接收") {
                Button("打开补全结果…") { importing = true }
                Button("打开代码任务归档…") { openingCodeArchive = true }
                if let text = packet?.text { Text(verbatim: text).textSelection(.enabled) }
            }
            Section("整书翻译") {
                Text("在书库打开该书的「译成中文书」，导出请求到 Mac。Mac 完成后可在同一处接收译稿和 PDF。")
            }
        }
    }

    @ViewBuilder private var outgoingFields: some View {
        if kind == .bookTeX {
            Button("选择并导出译书工程…") { choosingProject = true }
                .fileImporter(isPresented: $choosingProject, allowedContentTypes: [.folder]) { result in
                    perform {
                        let project = try await Self.loadProject(result.get())
                        try Task.checkCancellation()
                        try export(.init(id: UUID(), kind: .bookTeX, project: project))
                    }
                }
        } else {
            if kind == .completion {
                TextField("补全指令", text: $instruction, axis: .vertical).lineLimit(2...5)
            }
            TextField(kind == .completion ? "原文" : "审阅目标", text: $input, axis: .vertical)
                .lineLimit(4...10)
            if input.utf8.count > MacTaskTransfer.textLimit ||
                (kind == .completion && instruction.utf8.count > MacTaskTransfer.textLimit) {
                Text("每个文本字段最多 64 KiB。").foregroundStyle(.orange)
            }
            Button("导出请求…") {
                let request = MacTaskTransfer(id: UUID(), kind: kind, text: input,
                                              instruction: kind == .completion ? instruction : nil)
                perform { try export(request) }
            }
            .disabled(!MacTaskTransfer.valid(input) || (kind == .completion && !MacTaskTransfer.valid(instruction)))
        }
    }

    @concurrent private static func loadProject(_ url: URL) async throws -> BookTeX.Input {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return try BookTeX.Input.load(url)
    }
    #endif

    private func export(_ packet: MacTaskTransfer) throws {
        exportFile = TaskFile(data: try packet.encoded())
        filename = "Synomancer-\(packet.kind.rawValue)-\(packet.id.uuidString)"
        exporting = true
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        issue = nil
        work = Task {
            defer { work = nil }
            do { try await action() }
            catch is CancellationError {}
            catch { issue = error.localizedDescription }
        }
    }

    private struct TaskFile: FileDocument {
        static var readableContentTypes: [UTType] { [.json] }
        let data: Data

        init(data: Data) { self.data = data }
        init(configuration: ReadConfiguration) throws { throw MacTaskTransfer.Failure.invalid }
        func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
            FileWrapper(regularFileWithContents: data)
        }
    }
}
#endif
