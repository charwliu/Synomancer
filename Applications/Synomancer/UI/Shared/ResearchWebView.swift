import SwiftUI

struct ResearchWebView: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var sources: [ResearchRun.Source]
    var suggestion = ""
    @State private var query = ""
    @State private var address = ""
    @State private var links: [URL] = []
    @State private var page: ResearchWeb.Page?
    @State private var chunk = 0
    @State private var request: Request?
    @State private var work: Task<Void, Never>?
    @State private var error: String?

    private struct Request: Identifiable {
        let id = UUID()
        let url: URL
        let search: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("公开网页取材", systemImage: "globe").font(.headline)
                Spacer()
                if let work {
                    ProgressView().controlSize(.small)
                    Button("停止") { work.cancel() }
                }
                Button("完成") { dismiss() }
            }
            #if os(macOS)
            Text("每次访问单独确认。只发送下方的检索词或地址，不发送研究目标、知识库和对话。不会跟随重定向。")
                .foregroundStyle(.secondary)
            HStack {
                TextField("中文维基百科检索词", text: $query)
                Button("预览检索请求") { prepare(true) }
            }.disabled(work != nil)
            if !links.isEmpty {
                List(links, id: \.self) { url in
                    Button(url.lastPathComponent) { address = url.absoluteString; page = nil; links = [] }
                }.frame(height: 130)
            }
            #else
            Text("每次访问单独确认。只发送下方的网址。")
                .foregroundStyle(.secondary)
            #endif
            HStack {
                TextField("https://…", text: $address)
                Button("预览网页请求") { prepare(false) }
            }.disabled(work != nil)
            if let error { Text(error).foregroundStyle(.orange) }
            if let page {
                preview(page)
            } else {
                Spacer()
            }
        }
        .padding(20)
        #if os(macOS)
        .frame(width: 680, height: 540)
        #endif
        .onDisappear { work?.cancel() }
        .sheet(item: $request) { item in
            VStack(alignment: .leading, spacing: 14) {
                Text(item.search ? "允许发送此检索词？" : "允许读取此页面？").font(.title3.bold())
                Text("目标域名  " + (item.url.host ?? ""))
                ScrollView { Text(verbatim: item.url.absoluteString).textSelection(.enabled) }
                HStack {
                    Spacer()
                    Button("取消") { request = nil }
                    Button("仅允许这一次") { request = nil; load(item) }.buttonStyle(.borderedProminent)
                }
            }.padding()
            #if os(macOS)
            .frame(width: 540, height: 280)
            #endif
        }
        .onAppear { query = suggestion }
    }

    private func prepare(_ search: Bool) {
        do {
            error = nil
            request = try Request(url: search ? ResearchWeb.searchURL(query) : ResearchWeb.publicURL(address), search: search)
        } catch { self.error = error.localizedDescription }
    }

    private func load(_ request: Request) {
        page = nil
        links = []
        work = Task {
            defer { work = nil }
            do {
                let result = try await ResearchWeb.fetch(request.url, search: request.search)
                try Task.checkCancellation()
                if request.search {
                    links = try ResearchWeb.searchResults(result.text)
                    if links.isEmpty { error = "未找到结果。" }
                } else {
                    chunk = 0
                    page = result
                }
            } catch is CancellationError {}
            catch { self.error = error.localizedDescription }
        }
    }

    private func preview(_ page: ResearchWeb.Page) -> some View {
        let count = max(1, (page.text.count + 3999) / 4000)
        let start = page.text.index(page.text.startIndex, offsetBy: chunk * 4000)
        let text = String(page.text[start...].prefix(4000))
        return VStack(alignment: .leading) {
            Text(verbatim: page.url.absoluteString).lineLimit(2).textSelection(.enabled)
            ScrollView { Text(verbatim: text).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
            HStack {
                Stepper("片段 \(chunk + 1) / \(count)", value: $chunk, in: 0...(count - 1))
                Spacer()
                Button("保存此片段到研究") {
                    let origin = ResearchRun.WebOrigin(url: page.url, fetched: page.fetched,
                        pageDigest: ResearchRun.digest(Data(page.text.utf8)), offset: page.text[..<start].utf8.count)
                    let source = ResearchRun.Source(title: (page.url.host ?? "") + " · 片段 \(chunk + 1)", text: text, web: origin)
                    if let i = sources.firstIndex(where: { $0.text.isEmpty && $0.title.isEmpty }) { sources[i] = source }
                    else { sources.append(source) }
                    dismiss()
                }.disabled(!ResearchRun.valid(text, 24000) || sources.contains { $0.text == text }
                    || (sources.count >= 8 && !sources.contains { $0.text.isEmpty && $0.title.isEmpty }))
            }
        }
    }
}
