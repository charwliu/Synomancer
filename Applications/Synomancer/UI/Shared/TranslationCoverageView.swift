#if os(macOS) || os(iOS)
import SwiftUI

extension TranslationSource {
    @concurrent func cloudPackage(_ job: BookTranslation, blocks: [BookTranslation.Block],
                                  edition: String = "未校对稿", digest: String? = nil) async throws -> BookPublication {
        guard document.key == job.config.revision else { throw ReaderFailure.externalBookChanged }
        let contents = try await catalog()
        try await validate()
        return try BookTranslationExport.prepare(job, blocks: blocks, edition: edition, digest: digest, catalog: contents)
    }

    @concurrent func export(_ job: BookTranslation, blocks: [BookTranslation.Block], parent: URL,
                            edition: String = "未校对稿", digest: String? = nil) async throws -> URL {
        guard document.key == job.config.revision else { throw ReaderFailure.externalBookChanged }
        let contents = try await catalog()
        return try BookTranslationExport.publish(job, blocks: blocks, parent: parent, edition: edition,
                                                 digest: digest, catalog: contents)
    }
}

struct TranslationCoverageView: View {
    let job: BookTranslation
    let blocks: [BookTranslation.Block]
    let scope: UUID
    #if os(macOS)
    var revisions: [Int: BookProof.Row]?
    #endif
    var edit: ((Int) -> Void)?

    private struct Result: Sendable {
        let rows: [BookTranslation.Block]
        let report: BookTranslationCoverage
    }
    @Environment(\.dismiss) private var dismiss
    @State private var result: Result?
    @State private var error: String?
    @State private var filter = "全部"
    @State private var unit = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: job.title).font(.headline).lineLimit(1)
                Spacer()
                Button("关闭") { dismiss() }
            }
            if let result {
                Text(verbatim: result.report.summary).font(.subheadline)
                Text(verbatim: (edit == nil ? "未校对稿" : "当前修订稿快照") + " · 比对术语 \(result.report.terms) 条 · " +
                     (result.report.verified ? "已核对取文摘要" : "旧任务无取文摘要"))
                    .font(.caption).foregroundStyle(.secondary)
                if !result.report.notices.isEmpty {
                    DisclosureGroup("目录与术语提醒（\(result.report.notices.count)）") {
                        ScrollView {
                            LazyVStack(alignment: .leading) {
                                ForEach(result.report.notices.indices, id: \.self) { i in
                                    Text(verbatim: result.report.notices[i])
                                }
                            }
                        }.frame(maxHeight: 100)
                    }.foregroundStyle(.orange)
                }
                HStack {
                    Picker("筛选", selection: $filter) {
                        Text("全部").tag("全部")
                        Text("待核对").tag("待核对")
                        ForEach(BookTranslationCoverage.Category.allCases, id: \.self) { item in
                            Text(verbatim: item.rawValue).tag(item.rawValue)
                        }
                    }.pickerStyle(.menu)
                    TextField("页或节编号", text: $unit).textFieldStyle(.roundedBorder).frame(width: 110)
                }
                let shown = result.rows.filter { block in
                    guard unit.isEmpty || Int(unit) == block.unit + 1 else { return false }
                    if filter == "全部" { return true }
                    guard let issues = result.report.findings[block.id] else { return false }
                    return filter == "待核对" || issues.contains { $0.category.rawValue == filter }
                }
                if shown.isEmpty { Text("没有符合条件的段落。").foregroundStyle(.secondary) }
                List(shown) { block in
                    passage(block, in: result)
                }.id([filter, unit])
            } else if let error {
                Text(verbatim: error).foregroundStyle(.orange)
            } else {
                ProgressView("正在核对目录、段落和术语…")
            }
        }
        .padding()
        #if os(macOS)
        .frame(width: 680, height: 570)
        #endif
        .onReceive(NotificationCenter.default.publisher(for: ReaderLibrary.partitionChanged).receive(on: RunLoop.main)) { _ in
            result = nil
            dismiss()
        }
        .task {
            do {
                let source = try await TranslationSource.open(job.config.book, generation: job.config.generation, scope: scope)
                guard source.document.key == job.config.revision else { throw ReaderFailure.externalBookChanged }
                let contents = try await source.catalog()
                let snapshot = try await analyze(contents)
                try await source.validate()
                result = snapshot
            } catch { self.error = error.localizedDescription }
        }
    }

    private func passage(_ block: BookTranslation.Block, in snapshot: Result) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("原书第 \(block.unit + 1) 页或节 · 第 \(block.id + 1) 段").font(.caption)
            HStack {
                Text(verbatim: snapshot.report.statuses[block.id]).font(.caption).foregroundStyle(.secondary)
                TranslationPassageButtons(job: job, blocks: snapshot.rows, block: block, scope: scope)
                if let edit {
                    Button("前往校对") { edit(block.id); dismiss() }.buttonStyle(.borderless)
                }
            }
            if let cell = block.structure?.cell?.placement {
                Text(verbatim: cell.description).font(.caption).foregroundStyle(.secondary)
            }
            if let issues = snapshot.report.findings[block.id] {
                Text(verbatim: issues.map(\.reason).joined(separator: "\n")).foregroundStyle(.orange)
            }
            if let data = block.structure?.png {
                #if os(macOS)
                if let image = NSImage(data: data) {
                    Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 220)
                        .accessibilityLabel(Text(verbatim: block.originalText))
                }
                #else
                if let image = UIImage(data: data) {
                    Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 220)
                        .accessibilityLabel(Text(verbatim: block.originalText))
                }
                #endif
            }
            Text(verbatim: block.originalText).foregroundStyle(.secondary)
            Text(verbatim: block.draftText)
        }.textSelection(.enabled).padding(.vertical, 6)
    }

    @concurrent private static func check(_ job: BookTranslation, _ rows: [BookTranslation.Block],
                                          _ contents: BookTranslation.Catalog) async throws -> Result {
        try Result(rows: rows, report: BookTranslationCoverage(job: job, blocks: rows, catalog: contents))
    }

    private func analyze(_ contents: BookTranslation.Catalog) async throws -> Result {
        #if os(macOS)
        if let revisions {
            let rows = try BookProof.edition(blocks, rows: revisions).blocks
            return try await Self.check(job, rows, contents)
        }
        #endif
        return try await Self.check(job, blocks, contents)
    }
}
#endif
