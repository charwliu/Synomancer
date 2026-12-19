#if os(macOS)
import SwiftUI

struct BookTeXSettings: View {
    @AppStorage(BookTeXClient.key) private var registration = Data()
    @State private var message = ""
    @State private var busy = false

    var body: some View {
        Section("译书 PDF · 仅此 Mac") {
            Text("选择系统 TeX Live 的 /Library/TeX/texbin/xelatex。登记立即生效，升级后请重新选择。")
            if let compiler = try? PropertyListDecoder().decode(BookTeX.Compiler.self, from: registration) {
                Text(verbatim: "已启用 · \(compiler.executable) · \(compiler.engineHash.prefix(12))")
                    .textSelection(.enabled)
            } else { Text("未启用") }
            HStack {
                Button("选择并启用 XeLaTeX…") {
                    let panel = NSOpenPanel()
                    panel.directoryURL = URL(fileURLWithPath: "/Library/TeX/texbin")
                    panel.resolvesAliases = false
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    busy = true
                    message = ""
                    Task {
                        defer { busy = false }
                        do { registration = try await BookTeXClient().register(url.path) }
                        catch { message = error.localizedDescription }
                    }
                }
                Button("停用") { registration = Data(); message = "" }.disabled(registration.isEmpty)
            }.disabled(busy)
            if !message.isEmpty { Text(verbatim: message).foregroundStyle(.orange) }
        }
    }
}

struct BookTeXView: View {
    var receivedInput: BookTeX.Input?
    @Environment(\.dismiss) private var dismiss
    @AppStorage(BookTeXClient.key) private var registration = Data()
    @State private var directory: URL?
    @State private var preview: BookTeX.Input?
    @State private var operation: Task<Void, Never>?
    @State private var status = ""
    @State private var log = ""
    @State private var output: URL?
    @State private var compiled: (BookTeX.Response, BookTeX.Request, Data)?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("编译译书工程").font(.title2.bold())
                Spacer()
                Button("关闭") { dismiss() }.disabled(operation != nil)
            }
            if receivedInput == nil {
                Text("仅编译 main.tex、unit-编号.tex 和 assets/figure-编号.png。两轮 XeLaTeX 后生成纵向 A4。当前目录未提供版本条件替换，PDF 将写入新目录，重名时自动另存。")
            }
            if registration.isEmpty { Text("TeX 可用，PDF 待编译。请在设置的书库页启用 XeLaTeX。") }
            if let receivedInput {
                Text(verbatim: "iPad 工程 · \(receivedInput.files.count) 个文件\nSHA-256  \(receivedInput.digest)")
                    .font(.caption.monospaced()).textSelection(.enabled)
                Button("选择交付目录并编译…") { chooseDestination(receivedInput) }
                    .disabled(operation != nil || registration.isEmpty)
            } else {
                Button("选择工程目录…", action: choose).disabled(operation != nil)
            }
            if receivedInput == nil, let preview, let directory {
                Text(verbatim: "\(directory.path) · \(preview.files.count) 个文件（含 \(preview.files.keys.filter(BookTeX.Input.asset).count) 张插图）\nSHA-256  \(preview.digest)")
                    .font(.caption.monospaced()).textSelection(.enabled)
                Button("编译并另存 PDF") { compile(preview, directory) }
                    .disabled(operation != nil || registration.isEmpty)
            }
            if let operation {
                HStack {
                    ProgressView().controlSize(.small)
                    Button("取消") { operation.cancel() }
                }
            }
            Text(verbatim: status).textSelection(.enabled)
            if let (result, job, saved) = compiled, let directory, output != nil {
                BookCloudButton(filename: "PDF-\(job.input.digest.prefix(16)).zip") {
                    guard registration == saved else { throw BookCloudArchive.Failure.changed }
                    if receivedInput == nil, try await Self.snapshot(directory).digest != job.input.digest {
                        throw BookCloudArchive.Failure.changed
                    }
                    return try await Self.package(result, job)
                }
            }
            if let output {
                Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([output]) }
            }
            if !log.isEmpty {
                ScrollView { Text(verbatim: log).font(.caption.monospaced()).textSelection(.enabled) }
                    .frame(height: 180)
            }
        }
        .padding(20).frame(width: 640, alignment: .leading)
        .interactiveDismissDisabled(operation != nil)
        .onDisappear { operation?.cancel() }
        .onChange(of: registration) { operation?.cancel() }
    }

    private func chooseDestination(_ input: BookTeX.Input) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        directory = url
        compile(input, url)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        preview = nil
        directory = url
        output = nil
        compiled = nil
        log = ""
        status = "正在读取工程…"
        operation = Task {
            defer { operation = nil }
            do {
                preview = try await Self.snapshot(url)
                status = ""
            } catch { status = error.localizedDescription }
        }
    }

    @concurrent private static func snapshot(_ url: URL) async throws -> BookTeX.Input {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return try BookTeX.Input.load(url)
    }

    private func compile(_ input: BookTeX.Input, _ url: URL) {
        let saved = registration
        log = ""
        output = nil
        compiled = nil
        status = "正在核验输入…"
        operation = Task {
            defer { operation = nil }
            do {
                let compiler = try PropertyListDecoder().decode(BookTeX.Compiler.self, from: saved)
                if receivedInput == nil {
                    guard try await Self.snapshot(url).digest == input.digest else {
                        throw TeXFailure("工程已变化，请重新选择。")
                    }
                } else {
                    try input.verify()
                }
                let client = try BookTeXClient()
                let job = BookTeX.Request(id: UUID(), compiler: compiler, input: input)
                let monitor = Task {
                    while !Task.isCancelled {
                        let step = await client.progress(job.id)
                        guard !Task.isCancelled else { return }
                        status = step == 3 ? "正在生成 PDF…" : step == 0 ? "正在启动编译服务…" : "XeLaTeX 第 \(step)/2 轮"
                        try? await Task.sleep(for: .milliseconds(350))
                    }
                }
                defer { monitor.cancel() }
                let result = try await withTaskCancellationHandler {
                    try await client.compile(job)
                } onCancel: { client.cancel(job.id) }
                monitor.cancel()
                log = result.log
                try Task.checkCancellation()
                status = "正在校验 A4 和源文件…"
                output = try await Self.publish(result, job, url, saved, checkDirectorySource: receivedInput == nil)
                compiled = (result, job, saved)
                status = "已生成 \(output?.deletingLastPathComponent().lastPathComponent ?? "")/main.pdf"
            } catch {
                status = Task.isCancelled ? "已取消，保留原工程和 PDF。" : "TeX 可用，PDF 待编译。\(error.localizedDescription)"
            }
        }
    }

    @concurrent private static func package(_ result: BookTeX.Response, _ job: BookTeX.Request) async throws -> BookPublication {
        try BookTeXPublication.prepare(result, job: job)
    }

    @concurrent private static func publish(_ result: BookTeX.Response, _ job: BookTeX.Request,
                                            _ url: URL, _ saved: Data, checkDirectorySource: Bool) async throws -> URL {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return try BookTeXPublication.publish(result, job: job, directory: url, checkDirectorySource: checkDirectorySource) {
            UserDefaults.standard.data(forKey: BookTeXClient.key) == saved
        }
    }
}
#endif
