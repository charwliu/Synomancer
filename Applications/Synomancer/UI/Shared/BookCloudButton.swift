#if os(macOS) || os(iOS)
import SwiftUI
import UniformTypeIdentifiers

struct BookCloudButton: View {
    let filename: String
    let prepare: @MainActor () async throws -> BookPublication
    @State private var showing = false

    var body: some View {
        Button("网盘…") { showing = true }
            .sheet(isPresented: $showing) {
                BookCloudSheet(filename: filename, prepare: prepare)
            }
    }
}

private struct BookCloudSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var filename: String
    let prepare: @MainActor () async throws -> BookPublication
    @State private var preview: BookPublication.Preview?
    @State private var prepared: BookCloudArchive?
    @State private var service: BookICloud?
    @State private var operation: Task<Void, Never>?
    @State private var status = ""
    @State private var usePrivate = false
    @State private var picking = false
    @State private var downloading = false

    var body: some View {
        Group {
            #if os(iOS)
            ScrollView { content }
            #else
            content.frame(width: 560)
            #endif
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            do { save(try result.get()) } catch { status = error.localizedDescription }
        }
        .interactiveDismissDisabled(operation != nil)
        .onDisappear { operation?.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: ReaderLibrary.partitionChanged).receive(on: RunLoop.main)) { _ in
            operation?.cancel()
            dismiss()
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("发布 ZIP 归档").font(.title2.bold())
                Spacer()
                if operation != nil { ProgressView().controlSize(.small) }
                Button("关闭") { dismiss() }.disabled(operation != nil)
            }
            Picker("位置", selection: $usePrivate) {
                Text("网盘目录").tag(false)
                Text("iCloud 私有归档").tag(true)
            }.pickerStyle(.segmented).disabled(operation != nil || prepared != nil)
            if usePrivate {
                Text("使用当前 iCloud 账户的 Synomancer 私有空间，与 iCloud Drive 分开。输入相同文件名可查询、取回或更新归档。")
            } else {
                Text("请选择 iCloud Drive、OneDrive、Google Drive 或百度网盘的可写目录。需客户端提供目录访问或同步文件夹。重名自动另存，同步进度请在网盘客户端查看。")
            }
            TextField("文件名", text: $filename)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .disabled(operation != nil || prepared != nil)
            Text("文件名限英文、数字、短横线和下划线，加 .zip 后缀。仅在有权分享全部文件时继续。")
                .font(.caption).foregroundStyle(.secondary)
            if let preview {
                Text("iCloud 中的版本").bold()
                Text(verbatim: preview.version.summary).font(.caption).textSelection(.enabled)
            }
            if let prepared {
                Text("本次归档 · \(prepared.archive.count) 字节 · \(prepared.package.files.count) 个文件").bold()
                Text(verbatim: "SHA-256 " + prepared.hash).font(.caption).textSelection(.enabled)
                ScrollView {
                    Text(verbatim: prepared.package.files.keys.sorted().joined(separator: "\n"))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 100)
            }
            if !status.isEmpty { Text(verbatim: status).textSelection(.enabled) }
            HStack {
                if prepared != nil {
                    Button("修改") { clear() }
                    Spacer()
                    if let preview, let service {
                        let fresh = preview.version.token == BookICloud.newVersion
                        if !fresh {
                            Button("取回原版…") { downloading = true; picking = true }
                        }
                        Button(fresh ? "确认新建" : "确认覆盖所示版本") {
                            run {
                                let current = try await prepare()
                                _ = try await current.replace(in: service.target.deletingLastPathComponent(),
                                                              approval: preview.confirmReplacement())
                                clear()
                                status = "已提交到 iCloud 私有归档。"
                            }
                        }.buttonStyle(.borderedProminent)
                    } else {
                        Button("选择目录并另存…") { downloading = false; picking = true }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    Button(usePrivate ? "查询并预览" : "预览归档") { lookup() }.disabled(filename.isEmpty)
                    Button("换名另存") {
                        filename = "Synomancer-" + UUID().uuidString + ".zip"
                        status = "已换名，请预览新目标。"
                    }
                }
            }.disabled(operation != nil)
        }.padding(20)
    }

    private func clear() {
        prepared = nil
        preview = nil
        service = nil
        status = ""
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        status = ""
        operation = Task {
            defer { operation = nil }
            do { try await action() }
            catch { clear(); status = error.localizedDescription }
        }
    }

    private func lookup() {
        run {
            let archive = try await BookCloudArchive.prepare(name: filename, package: prepare())
            if usePrivate {
                try ReaderCloudController.shared.checkEntitlement()
                let cloud = try await BookICloud(source: archive, identifier: ReaderCloudController.containerIdentifier)
                guard let existing = try await BookPublication.Preview.load(cloud.target, kind: archive.package.kind, provider: cloud)
                else { throw BookCloudArchive.Failure.lookup }
                service = cloud
                preview = existing
            }
            prepared = archive
        }
    }

    private func save(_ folder: URL) {
        guard let prepared else { return }
        run {
            let bytes: Data
            if downloading {
                guard let preview, let service else { throw BookCloudArchive.Failure.changed }
                bytes = try await service.download(preview)
            } else {
                guard try await prepare() == prepared.package else { throw BookCloudArchive.Failure.changed }
                bytes = prepared.archive
            }
            let file = try await BookCloudArchive.save(bytes, name: prepared.name, in: folder)
            clear()
            status = "已另存 " + file.lastPathComponent
        }
    }
}
#endif
