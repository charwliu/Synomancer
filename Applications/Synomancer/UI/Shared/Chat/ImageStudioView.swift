import SwiftUI
import UniformTypeIdentifiers

struct ImageStudioView: View {
    @StateObject private var store: ImageStudioStore
    @AppStorage(SpeechCacheAccess.homeKey) private var home = SpeechCacheAccess.defaultPath
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false
    @State private var exporting = false

    @MainActor init(store: ImageStudioStore? = nil) {
        _store = StateObject(wrappedValue: store ?? ImageStudioStore())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("图像生成与编辑", systemImage: "photo.badge.plus").font(.title2.bold())
                Spacer()
                Button("关闭") { dismiss() }.disabled(store.busy)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
            HStack {
                Picker("本地模型", selection: $store.modelID) {
                    ForEach(store.models) { Text($0.id).tag($0.id) }
                }
                .disabled(store.busy)
                Button("刷新") { Task { await store.reload() } }.disabled(store.busy)
            }
            TextEditor(text: $store.prompt)
                .font(.body).frame(height: 90)
                .overlay(alignment: .topLeading) {
                    if store.prompt.isEmpty {
                        Text(store.reference == nil ? "描述想生成的照片…" : "描述对参考照片的修改…")
                            .foregroundStyle(.secondary).padding(6).allowsHitTesting(false)
                    }
                }
                .disabled(store.busy)
                .accessibilityLabel("图片描述或编辑指令")
            if store.selectedFamily.supportsNegativePrompt {
                VStack(alignment: .leading, spacing: 6) {
                    Text("负面提示词（可选）").font(.callout)
                    TextField("不希望出现的内容，例如：模糊、水印、多余手指", text: $store.negativePrompt, axis: .vertical)
                        .lineLimit(1...4)
                        .textFieldStyle(.roundedBorder)
                    if !store.negativePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Stepper("负面 CFG 强度 \(store.trueCFGScale.formatted(.number.precision(.fractionLength(1))))",
                                value: $store.trueCFGScale, in: 1.1...10, step: 0.1)
                        Text("启用后每步增加一次去噪计算；强度过高可能影响画质。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.disabled(store.busy)
            }
            HStack {
                Button("选择参考照片…") { importing = true }
                    .disabled(!store.selectedFamily.supportsReference)
                if store.reference != nil {
                    Button("移除参考照片") { store.reference = nil }
                }
                Spacer()
                Picker("尺寸", selection: $store.width) {
                    ForEach(Array(stride(from: 256, through: 2048, by: 32)), id: \.self) { size in
                        Text(verbatim: String(size)).tag(size)
                    }
                }.frame(width: 100)
                Text("×")
                Picker("高度", selection: $store.height) {
                    ForEach(Array(stride(from: 256, through: 2048, by: 32)), id: \.self) { size in
                        Text(verbatim: String(size)).tag(size)
                    }
                }.labelsHidden().frame(width: 75)
                Stepper("步数 \(store.steps)", value: $store.steps, in: 2...60, step: 1).frame(width: 140)
                TextField("随机种子", text: $store.seed).frame(width: 90)
            }.disabled(store.busy)
            if store.reference != nil { referencePromptOptions }
            upscaleOptions
            HStack(alignment: .top, spacing: 16) {
                if let reference = store.reference { preview(reference, title: "参考照片") }
                if let image = store.displayedPNG {
                    preview(image, title: store.showUpscaled && store.upscaled != nil ? "超分结果" : "生成原图")
                }
                if store.reference == nil && store.result == nil {
                    ContentUnavailableView("本地图像", systemImage: "photo",
                        description: Text("输入描述生成照片，或选择照片并输入编辑指令。"))
                        .frame(maxWidth: .infinity, minHeight: 220)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            if store.busy {
                if store.generating || store.upscaling { ProgressView(value: store.progress) }
                else { ProgressView().controlSize(.small) }
                Text(store.status).font(.callout).foregroundStyle(.secondary)
            } else if let result = store.result {
                Text("耗时 \(result.seconds.formatted(.number.precision(.fractionLength(1)))) 秒 · Seed \(result.seed)")
                    .font(.caption).foregroundStyle(.secondary)
                if store.showUpscaled, let output = store.upscaled {
                    Text("\(output.backend.title) · \(output.width)×\(output.height) · 超分耗时 \(output.seconds.formatted(.number.precision(.fractionLength(1)))) 秒")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let error = store.error {
                Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled)
            }
            HStack {
                Text("\(store.selectedFamily.rawValue) · KernStride · 本地 HF_HOME").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if store.busy {
                    Button(store.stopping ? "正在停止…" : "停止") { store.stop() }.disabled(store.stopping)
                } else {
                    if let image = store.displayedPNG {
                        Button("继续编辑这张图") { store.reference = image; store.prompt = "" }
                            .disabled(!store.selectedFamily.supportsReference)
                        Button("保存 PNG…") { exporting = true }
                    }
                    Button(store.reference == nil ? "生成照片" : "编辑照片") { store.generate() }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.modelID.isEmpty || store.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(20)
#if os(macOS)
        .frame(minWidth: 820, idealWidth: 1000, minHeight: 700, idealHeight: 850)
#endif
        .appleIntelligenceEffect(active: store.busy)
        .task(id: home) { await store.reload() }
        .onReceive(NotificationCenter.default.publisher(for: .hfModelDownloadCompleted)) { _ in
            if !store.busy { Task { await store.reload() } }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image]) { result in
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let data = try Data(contentsOf: url)
                guard Image(data: data) != nil else { throw LocalImageError.invalid("无法读取参考照片。") }
                store.reference = data; store.error = nil
            } catch { store.error = error.localizedDescription }
        }
        .fileExporter(isPresented: $exporting, document: GeneratedPNG(data: store.displayedPNG ?? Data()),
            contentType: .png, defaultFilename: store.showUpscaled && store.upscaled != nil ? "Synomancer-upscaled" : "Synomancer-image") { result in
                if case .failure(let error) = result { store.error = error.localizedDescription }
            }
        .onDisappear {
            store.stop()
        }
    }

    private var referencePromptOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("识图模型", selection: $store.promptModelID) {
                    ForEach(store.promptModels) { Text($0.id).tag($0.id) }
                }
                Button("从参考图生成提示词") { store.describeReference() }
                    .disabled(store.promptModels.isEmpty)
            }.disabled(store.busy)
            Text("使用本地视觉模型描述参考图，先预览后填入；具体修改要求可再补充。")
                .font(.caption).foregroundStyle(.secondary)
            if store.promptModels.isEmpty {
                Text("HF_HOME 中没有可用的视觉模型。请准备支持图片输入的模型后点击刷新。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error = store.promptError {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            if !store.promptDraft.isEmpty {
                ScrollView {
                    Text(store.promptDraft).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 160)
                HStack {
                    Button(store.prompt.isEmpty ? "填入提示词" : "替换当前提示词") { store.usePromptDraft() }
                    Button("丢弃草稿") { store.promptDraft = "" }
                }.disabled(store.busy)
            }
        }
    }

    private var upscaleOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("超分后端", selection: $store.upscaleBackend) {
                    ForEach(ImageUpscaleBackend.allCases) { Text($0.title).tag($0) }
                }.frame(maxWidth: 290)
                Picker("输出尺寸", selection: $store.upscaleSize) {
                    ForEach(ImageUpscaleSize.allCases) { Text($0.title).tag($0) }
                }.frame(maxWidth: 220)
                Button("超分生成图") { store.upscale() }.disabled(store.result == nil || !store.upscaleAvailability.appleReady)
                if store.upscaled != nil { Toggle("显示超分结果", isOn: $store.showUpscaled) }
            }
            if store.upscaleBackend == .apple {
                if !store.upscaleAvailability.appleSupported {
                    Text("当前系统或设备不支持 Apple 图片超分。")
                } else if !store.upscaleAvailability.appleReady {
                    HStack {
                        Text("首次使用需下载 Apple 系统模型；准备完成后在本地处理。")
                        Button("下载 Apple 超分模型") { store.prepareUpscaleModel() }
                    }
                }
            }
            Text("始终从生成原图超分，建议使用 1024 原图。4K 按原比例输出长边 3840 像素；保存 PNG 导出当前显示的版本。")
        }
        .font(.caption)
        .disabled(store.busy)
    }

    private func preview(_ data: Data, title: String) -> some View {
        VStack(spacing: 8) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            if let image = Image(data: data) {
                image.resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 270)
                    .background(.quaternary).clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }.frame(maxWidth: .infinity)
    }
}

private struct GeneratedPNG: FileDocument {
    static var readableContentTypes: [UTType] { [.png] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}
