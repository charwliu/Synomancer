import Foundation
import CryptoKit
#if os(macOS)
import Darwin
#endif

/// Each account has its own bookmark. Active block rows contain layout and
/// warnings. The pre-migration snapshot stays separate from live Markdown.
struct TranslationWorkspace {
    typealias Job = BookTranslation
    typealias Block = Job.Block
    typealias Value = AgentRunDatabase.Value

    struct Index: Codable {
        let version: Int
        let id: UUID
        let title: String
        let book: String
        let generation: Int
        let revision: String
        let model: String
        let sourceHash: String
        let chapters: [Page]
    }

    struct Page: Codable {
        let name: String
        let start: Int
        let end: Int
        let checksum: Data
        let assets: [Int: String]
    }

    let db: AgentRunDatabase
    let job: Job
    var key: Value { .text(job.id.uuidString) }
    static let conflict = TranslationFailure("翻译工作目录文件缺失、段落标记损坏或文件已被修改。已保留原文件，请检查后重试。")

    static func setup(_ db: AgentRunDatabase) throws {
        try db.write("CREATE TABLE IF NOT EXISTS translation_root(id INTEGER PRIMARY KEY, path TEXT, bookmark BLOB)", [])
        try db.write("CREATE TABLE IF NOT EXISTS translation_books(job TEXT PRIMARY KEY, folder TEXT, pages BLOB)", [])
        try db.write("CREATE TABLE IF NOT EXISTS translation_pending(job TEXT, path TEXT, previous BLOB, content BLOB, PRIMARY KEY(job,path))", [])
        try db.write("CREATE TABLE IF NOT EXISTS translation_backup(job TEXT, n INTEGER, block BLOB, PRIMARY KEY(job,n))", [])
    }

    static func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    private static func assetName(_ png: Data) -> String {
        digest(png).map { String(format: "%02x", $0) }.joined()
    }

    static func root(_ db: AgentRunDatabase) throws -> URL? {
        try db.read("SELECT path,bookmark FROM translation_root WHERE id=1", []) { row -> URL in
            if let bookmark = row.blob(1) {
                var stale = false
                #if os(macOS)
                let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
                #else
                let options: URL.BookmarkResolutionOptions = [.withoutUI]
                #endif
                return try URL(resolvingBookmarkData: bookmark, options: options, bookmarkDataIsStale: &stale)
            }
            guard let path = row.text(0) else { throw conflict }
            return URL(fileURLWithPath: path, isDirectory: true)
        }.first
    }

    static func safeName(_ title: String) -> String {
        let parts = title.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters))
        let text = parts.joined(separator: "-").trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        var result = ""
        for c in text {
            if result.utf8.count + c.utf8.count > 120 { break }
            result.append(c)
        }
        return result.isEmpty ? "Book" : result
    }

    static func file(_ directory: URL, _ path: String) throws -> URL {
        let url = directory.appendingPathComponent(path)
        guard url.resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().appendingPathComponent(path).path,
              (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
              !path.split(separator: "/").contains("..") else { throw conflict }
        return url
    }

    func access<T>(_ body: (URL, [Page]) throws -> T) throws -> T? {
        guard let root = try Self.root(db) else { return nil }
        let scope = root.startAccessingSecurityScopedResource()
        defer { if scope { root.stopAccessingSecurityScopedResource() } }
        guard let (name, pages) = try db.read("SELECT folder,pages FROM translation_books WHERE job=?", [key], map: {
            ($0.text(0) ?? "", try JSONDecoder().decode([Page].self, from: $0.blob(1) ?? Data()))
        }).first, !name.isEmpty else { throw Self.conflict }
        let directory = try Self.file(root, name)
        return try body(directory, pages)
    }

    // Reserve whole marker lines. Escape a literal marker (including a literal
    // escape prefix) so imported prose cannot create new paragraph IDs.
    static func render(_ values: [Int: String], page: Page) -> Data {
        var result = ""
        for id in values.keys.sorted() {
            let value = values[id]!.replacingOccurrences(of: "<!--", with: "<!--~")
            result += "<!-- block:\(id + 1) -->\n"
            if let asset = page.assets[id] { result += "![](../assets/\(asset).png)\n" }
            result += value + "\n\n"
        }
        return Data(result.utf8)
    }

    static func parse(_ data: Data, page: Page) throws -> [Int: String] {
        guard let text = String(data: data, encoding: .utf8) else { throw conflict }
        var values = [Int: String]()
        var last = page.start - 1
        var rest = text[...]
        while !rest.isEmpty {
            guard rest.hasPrefix("<!-- block:"), let line = rest.firstIndex(of: "\n"),
                  let id = Int(rest[..<line].dropFirst(11).dropLast(4)), id > 0,
                  id - 1 > last, id <= page.end, rest[..<line] == "<!-- block:\(id) -->" else { throw conflict }
            last = id - 1
            rest = rest[rest.index(after: line)...]
            if let asset = page.assets[last] {
                let link = "![](../assets/\(asset).png)\n"
                guard rest.hasPrefix(link) else { throw conflict }
                rest = rest.dropFirst(link.count)
            }
            let end = rest.range(of: "<!-- block:")?.lowerBound ?? rest.endIndex
            var value = rest[..<end]
            if value.hasSuffix("\n\n") { value = value.dropLast(2) }
            else if value.hasSuffix("\n") { value = value.dropLast() }
            values[last] = value.replacingOccurrences(of: "<!--~", with: "<!--")
            rest = rest[end...]
        }
        return values
    }

    func create(root: URL, rows: [Block], catalog: Job.Catalog?, archive: Bool) throws {
        let fm = FileManager.default
        let scope = root.startAccessingSecurityScopedResource()
        defer { if scope { root.stopAccessingSecurityScopedResource() } }
        let stage = root.appendingPathComponent(".migration-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        for sub in ["original", "translated", "reviewed", "assets"] {
            try fm.createDirectory(at: stage.appendingPathComponent(sub), withIntermediateDirectories: false)
        }
        func store(_ data: Data, _ path: String) throws {
            let url = stage.appendingPathComponent(path)
            try data.write(to: url, options: .withoutOverwriting)
            guard try Data(contentsOf: url) == data else { throw Self.conflict }
        }
        let hash = try TranslationTransfer.hash(rows)
        guard job.sourceHash == nil || job.sourceHash == hash, (0...rows.count).contains(job.completed) else { throw Self.conflict }
        try store(Data(job.config.glossary.utf8), "glossary.md")
        var reviewed = [Int: String]()
        if try !db.read("SELECT name FROM sqlite_master WHERE type='table' AND name='proof_rows'", [], map: { $0.text(0) }).isEmpty {
            for data in try db.read("SELECT data FROM proof_rows WHERE job=?", [key], map: { $0.blob(0) ?? Data() }) {
                struct Edit: Decodable { let id: Int; let edited: String? }
                let edit = try JSONDecoder().decode(Edit.self, from: data)
                guard rows.indices.contains(edit.id) else { throw Self.conflict }
                reviewed[edit.id] = edit.edited
            }
        }
        if archive {
            try db.write("INSERT INTO translation_backup SELECT * FROM translation_blocks WHERE job=?", [key])
            try db.write("DELETE FROM translation_blocks WHERE job=?", [key])
        }
        var pages = [Page]()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func chapter(_ row: Block) -> Int { catalog?.chapter(of: row) ?? row.unit }
        var start = 0
        while start < rows.count {
            try Task.checkCancellation()
            let number = chapter(rows[start])
            let end = rows[start...].firstIndex { chapter($0) != number } ?? rows.count
            let slice = rows[start..<end]
            let heading = slice.first { $0.structure?.kind == .heading }?.source ?? "Chapter \(number)"
            let name = String(format: "%02d-", pages.count) + Self.safeName(heading) + ".md"
            var assets = [Int: String]()
            var source = [Int: String](), draft = [Int: String](), edits = [Int: String]()
            for row in slice {
                source[row.id] = row.source
                if row.id < job.completed {
                    guard row.source.isEmpty || row.translation != nil else { throw Self.conflict }
                    draft[row.id] = row.translation ?? ""
                } else if row.translation != nil { throw Self.conflict }
                edits[row.id] = reviewed[row.id]
                var layout = row.structure
                if let png = layout?.png {
                    let asset = Self.assetName(png)
                    let path = "assets/" + asset + ".png"
                    if !fm.fileExists(atPath: stage.appendingPathComponent(path).path) { try store(png, path) }
                    assets[row.id] = asset
                    layout?.png = nil
                }
                let metadata = Block(id: row.id, unit: row.unit, source: "", issue: row.issue, structure: layout)
                try db.write("INSERT INTO translation_blocks VALUES(?,?,?)", [key, .integer(Int64(row.id)), .blob(try encoder.encode(metadata))])
            }
            var page = Page(name: name, start: start, end: end, checksum: Data(), assets: assets)
            for (dir, values) in [("original", source), ("translated", draft), ("reviewed", edits)] where !values.isEmpty {
                let data = Self.render(values, page: page)
                let parsed = try Self.parse(data, page: page)
                guard parsed.count == values.count, values.allSatisfy({ parsed[$0.key]?.utf8.elementsEqual($0.value.utf8) == true }) else { throw Self.conflict }
                try store(data, dir + "/" + name)
                if dir == "original" { page = Page(name: name, start: start, end: end, checksum: Self.digest(data), assets: assets) }
            }
            pages.append(page)
            start = end
        }
        let index = Index(version: 1, id: job.id, title: job.title, book: job.config.book, generation: job.config.generation,
                          revision: job.config.revision, model: job.config.model, sourceHash: hash, chapters: pages)
        try store(encoder.encode(index), "book.json")
        try db.write("INSERT INTO translation_books VALUES(?,?,?)", [key, .text(stage.lastPathComponent), .blob(try encoder.encode(pages))])
        let restored = try read(0..<job.total)
        guard try encoder.encode(restored) == encoder.encode(rows) else { throw Self.conflict }

        // A failed migration of another book may have rolled back the database
        // after this directory was published. Reuse only byte-identical output.
        var folder = Self.safeName(job.title)
        let existing = root.appendingPathComponent(folder)
        if fm.fileExists(atPath: existing.path),
           (try? Data(contentsOf: Self.file(root, folder + "/book.json"))) != (try encoder.encode(index)) {
            folder += " - " + job.id.uuidString
        }
        let destination = try Self.file(root, folder)
        if fm.fileExists(atPath: destination.path) {
            guard fm.contentsEqual(atPath: stage.path, andPath: destination.path) else { throw Self.conflict }
        } else {
            try fm.moveItem(at: stage, to: destination)
        }
        try db.write("UPDATE translation_books SET folder=? WHERE job=?", [.text(folder), key])
    }

    #if os(macOS)
    // Rebuild against the original chapter map, even when one or all Markdown
    // files are missing. A failed validation never touches the current folder.
    func rebuildOriginal(_ blocks: [Block]) throws -> String {
        guard let result = try access({ directory, pages -> String in
            let fm = FileManager.default
            let stage = directory.appendingPathComponent("original-backup-" + UUID().uuidString)
            let original = try Self.file(directory, "original")
            let index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: Self.file(directory, "book.json")))
            guard index.id == job.id, index.sourceHash == (try TranslationTransfer.hash(blocks)),
                  pages.first?.start == 0, pages.last?.end == blocks.count else { throw Self.conflict }
            try fm.createDirectory(at: stage, withIntermediateDirectories: false)
            var published = false
            defer { if !published { try? fm.removeItem(at: stage) } }
            var start = 0
            for page in pages {
                try Task.checkCancellation()
                guard page.start == start, start < page.end, page.end <= blocks.count else { throw Self.conflict }
                let values = Dictionary(uniqueKeysWithValues: blocks[start..<page.end].map { ($0.id, $0.source) })
                let data = Self.render(values, page: page)
                let file = try Self.file(stage, page.name)
                try data.write(to: file, options: .withoutOverwriting)
                guard try Self.digest(Data(contentsOf: file)) == page.checksum else { throw Self.conflict }
                start = page.end
            }
            try Task.checkCancellation()
            if !fm.fileExists(atPath: original.path) {
                try fm.moveItem(at: stage, to: original)
                published = true
                return "已重新提取并恢复原文目录。"
            }
            guard try original.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true,
                  renamex_np(stage.path, original.path, UInt32(RENAME_SWAP)) == 0 else {
                throw TranslationFailure("无法安全替换原文目录，已保留原稿。请检查磁盘权限和文件系统。")
            }
            published = true
            do {
                // External notes and manually modified originals stay together
                // in a visible backup, even when the volume supports Trash.
                let files = try fm.contentsOfDirectory(atPath: stage.path)
                let known = Dictionary(uniqueKeysWithValues: pages.map { ($0.name, $0.checksum) })
                for name in files {
                    guard let checksum = known[name],
                          try Self.digest(Data(contentsOf: Self.file(stage, name))) == checksum else { throw Self.conflict }
                }
                try fm.trashItem(at: stage, resultingItemURL: nil)
                return "原文已重新提取，旧原文已移至废纸篓。"
            } catch {
                return "原文已重新提取。旧目录保留为 " + stage.lastPathComponent
            }
        }) else { throw TranslationFailure("请先设置翻译工作目录。") }
        return result
    }
    #endif

    func read(_ range: Range<Int>) throws -> [Block] {
        let decoder = JSONDecoder()
        var rows = try db.read("SELECT block FROM translation_blocks WHERE job=? AND n>=? AND n<? ORDER BY n",
                               [key, .integer(Int64(range.lowerBound)), .integer(Int64(range.upperBound))]) {
            try decoder.decode(Block.self, from: $0.blob(0) ?? Data())
        }
        guard rows.count == range.count, zip(range, rows).allSatisfy({ $0 == $1.id }) else { throw Self.conflict }
        if range.isEmpty { return [] }
        try access { directory, pages in
            try flush(in: directory)
            // Share verified bytes only within this read. Later reads must detect external edits.
            var images = [String: Data]()
            var count = 0
            for page in pages where range.overlaps(page.start..<page.end) {
                let data = try Data(contentsOf: Self.file(directory, "original/" + page.name))
                guard Self.digest(data) == page.checksum else { throw Self.conflict }
                let original = try Self.parse(data, page: page)
                var draft = [Int: String]()
                if page.start < job.completed {
                    draft = try Self.parse(Data(contentsOf: Self.file(directory, "translated/" + page.name)), page: page)
                    guard draft.count == min(page.end, job.completed) - page.start else { throw Self.conflict }
                }
                for id in range.clamped(to: page.start..<page.end) {
                    let i = id - range.lowerBound
                    let meta = rows[i]
                    guard let source = original[id] else { throw Self.conflict }
                    var row = Block(id: id, unit: meta.unit, source: source, issue: meta.issue, structure: meta.structure)
                    if let asset = page.assets[id] {
                        if images[asset] == nil {
                            let png = try Data(contentsOf: Self.file(directory, "assets/" + asset + ".png"))
                            guard Self.assetName(png) == asset else { throw Self.conflict }
                            images[asset] = png
                        }
                        row.structure?.png = images[asset]
                    }
                    if id < job.completed {
                        guard let text = draft[id] else { throw Self.conflict }
                        if source.isEmpty {
                            guard text.isEmpty else { throw Self.conflict }
                        } else {
                            row = try row.accepting(text, truncated: false)
                        }
                    }
                    rows[i] = row
                    count += 1
                }
            }
            guard count == rows.count else { throw Self.conflict }
        }
        return rows
    }

    func append(_ rows: [Block]) throws {
        guard !rows.isEmpty, job.completed >= 0, job.completed <= job.total,
              rows.count <= job.total - job.completed else { throw Self.conflict }
        let batch = job.completed..<(job.completed + rows.count)
        guard zip(batch, rows).allSatisfy({ $0 == $1.id }) else { throw Self.conflict }
        let managed = try access { directory, pages -> Bool in
            var next = batch.lowerBound
            for page in pages where page.start < batch.upperBound && page.end > batch.lowerBound {
                guard page.start >= 0, page.start < page.end else { throw Self.conflict }
                let overlap = batch.clamped(to: page.start..<page.end)
                guard overlap.lowerBound == next else { throw Self.conflict }
                let path = "translated/" + page.name
                let url = try Self.file(directory, path)
                let old = page.start < job.completed ? try Data(contentsOf: url) : nil
                var values = try old.map { try Self.parse($0, page: page) } ?? [:]
                let prefix = page.start..<next
                guard values.count == prefix.count, values.keys.allSatisfy(prefix.contains) else { throw Self.conflict }
                for id in overlap {
                    values[id] = rows[id - batch.lowerBound].translation ?? ""
                }
                next = overlap.upperBound
                try queue(directory, path, previous: old, content: Self.render(values, page: page))
            }
            guard next == batch.upperBound else { throw Self.conflict }
            return true
        } ?? false
        let encoder = JSONEncoder()
        for row in rows {
            var metadata = row
            if managed {
                metadata = Block(id: row.id, unit: row.unit, source: "", issue: row.issue, structure: row.structure)
                metadata.structure?.png = nil
            }
            try db.write("UPDATE translation_blocks SET block=? WHERE job=? AND n=?",
                         [.blob(try encoder.encode(metadata)), key, .integer(Int64(row.id))])
        }
    }

    func reviewed(ids: Set<Int>) throws -> [Int: String]? {
        guard !ids.isEmpty else { return [:] }
        return try access { directory, pages in
            try flush(in: directory)
            var edits = [Int: String]()
            var pending = ids.sorted()[...]
            for page in pages {
                guard let first = pending.first else { break }
                if first >= page.end { continue }
                guard first >= page.start else { throw Self.conflict }
                let url = try Self.file(directory, "reviewed/" + page.name)
                let values = try Self.parse(Data(contentsOf: url), page: page)
                while let id = pending.first, id < page.end {
                    guard let value = values[id] else { throw Self.conflict }
                    edits[id] = value
                    pending.removeFirst()
                }
            }
            guard ids.count == edits.count else { throw Self.conflict }
            return edits
        }
    }

    func review(_ id: Int, previous: String?, text: String) throws {
        try access { directory, pages in
            try flush(in: directory)
            guard let page = pages.first(where: { ($0.start..<$0.end).contains(id) }) else { throw Self.conflict }
            let path = "reviewed/" + page.name
            let url = try Self.file(directory, path)
            let old = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
            var values = try old.map { try Self.parse($0, page: page) } ?? [:]
            guard values[id].map({ Data($0.utf8) }) == previous.map({ Data($0.utf8) }) else { throw Self.conflict }
            values[id] = text
            try queue(directory, path, previous: old, content: Self.render(values, page: page))
        }
    }

    // Queue within the same SQLite transaction as progress. A crash between
    // COMMIT and rename is replayable without running the model a second time.
    private func queue(_ directory: URL, _ path: String, previous: Data?, content: Data) throws {
        let url = try Self.file(directory, path)
        let current = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
        guard current == previous else { throw Self.conflict }
        try db.write("INSERT INTO translation_pending VALUES(?,?,?,?)", [key, .text(path), .blob(previous.map(Self.digest)), .blob(content)])
    }

    func flush() throws {
        try db.transaction { try access { directory, _ in try flush(in: directory) } }
    }

    private func flush(in directory: URL) throws {
        let writes = try db.read("SELECT path,previous,content FROM translation_pending WHERE job=?", [key]) {
            ($0.text(0) ?? "", $0.blob(1), $0.blob(2) ?? Data())
        }
        for (path, hash, data) in writes {
            let url = try Self.file(directory, path)
            let current = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
            if current != data {
                guard current.map(Self.digest) == hash else { throw Self.conflict }
                try data.write(to: url, options: hash == nil ? .withoutOverwriting : .atomic)
                guard try Data(contentsOf: url) == data else { throw Self.conflict }
            }
            try db.write("DELETE FROM translation_pending WHERE job=? AND path=? AND content=?", [key, .text(path), .blob(data)])
        }
    }
}
