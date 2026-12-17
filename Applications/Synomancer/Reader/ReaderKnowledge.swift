import Foundation
import CryptoKit

struct ReaderKnowledgeBase: Codable, Identifiable, Equatable, Sendable {
    enum Member: Hashable, Codable, Sendable {
        case web(UUID)
        case note(UUID)
        case book(String, Int)
    }

    struct Entry: Codable, Identifiable, Equatable, Sendable {
        let id: UUID
        let member: Member
    }

    let id: UUID
    var name: String
    var entries: [Entry]
    var revision: Int
}

struct ReaderKnowledgeReference: Codable, Equatable, Sendable {
    let base: UUID
    let entry: ReaderKnowledgeBase.Entry
    let revision: String
    let unit: Int
    let passage: Int
    let start: Int
    let label: String
}

struct ReaderKnowledgeItem: Identifiable, Sendable {
    let id: ReaderKnowledgeBase.Member
    let title: String
}

struct ReaderKnowledgeHit: Identifiable, Sendable {
    let id = UUID()
    let reference: ReaderKnowledgeReference
    let title: String
    let text: String
    // UTF-16 in the indexed passage. The persisted reference locates the wider excerpt in UTF-8.
    var matchRange: NSRange?
    var normalizedQuery = ""
}

struct ReaderKnowledgeResults: Sendable {
    var names: [ReaderKnowledgeItem] = []
    var hits: [ReaderKnowledgeHit] = []
    var coverage: [String] = []
}

struct ReaderKnowledgeError: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

struct ReaderWebSnapshot: Identifiable, Sendable {
    let id: UUID
    let url: URL
    let title: String
    let text: String
    let captured: Date
    let fetched: Bool
    struct Extract: Codable, Equatable, Sendable {
        let pageDigest: String
        let offset: Int
    }
    var extract: Extract?
    var digest: String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }

    // Paragraphs are selected from the already previewed static text.
    func passages() -> [Range<String.Index>] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            line.allSatisfy(\.isWhitespace) ? nil : line.startIndex..<line.endIndex
        }
    }

    func fragments(_ selection: Set<Int>) throws -> [Self] {
        let ranges = passages()
        guard !selection.isEmpty, selection.count <= 32, selection.allSatisfy(ranges.indices.contains) else {
            throw ReaderKnowledgeError("请选择 1 至 32 个段落。")
        }
        let hash = digest
        return try selection.sorted().map { index in
            let range = ranges[index]
            let raw = String(text[range])
            let value = try Self(address: url.absoluteString, title: title, text: raw, captured: captured, fetched: fetched)
            var result = value
            let leading = raw.utf8.count - raw.drop(while: { $0.isWhitespace }).utf8.count
            result.extract = .init(pageDigest: hash, offset: text[..<range.lowerBound].utf8.count + leading)
            return result
        }
    }

    init(id: UUID = UUID(), address: String, title: String, text: String, captured: Date = .now, fetched: Bool = false) throws {
        self.id = id
        self.url = try Self.publicURL(address.trimmingCharacters(in: .whitespacesAndNewlines))
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.captured = captured
        self.fetched = fetched
        guard !self.title.isEmpty, self.title.utf8.count <= 240,
              !self.title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !self.text.isEmpty, self.text.utf8.count <= 2 * 1024 * 1024,
              !self.text.contains("\0"), !Self.sensitive(self.text), !Self.sensitive(self.title)
        else { throw ReaderKnowledgeError("请检查标题和静态正文，正文上限 2 MiB，不能包含疑似凭据。") }
    }

    static func publicURL(_ raw: String) throws -> URL {
        let bad = ReaderKnowledgeError("仅允许公开 HTTPS 域名、默认端口和不含凭据的地址。")
        guard raw.utf8.count <= 2048, !raw.contains("\\"), !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              var c = URLComponents(string: raw), c.scheme?.lowercased() == "https",
              c.user == nil, c.password == nil, c.port == nil || c.port == 443,
              let host = c.host?.lowercased(), host.utf8.count <= 253,
              host.contains("."), host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }),
              let suffix = host.split(separator: ".").last, suffix.allSatisfy(\.isLetter),
              !["localhost","local","internal","home","lan","invalid","test","onion"].contains(String(suffix)),
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                  (1...63).contains($0.count) && !$0.hasPrefix("-") && !$0.hasSuffix("-")
              }) else { throw bad }
        c.scheme = "https"
        c.host = host
        c.port = nil
        c.fragment = nil
        guard let url = c.url, url.absoluteString.hasPrefix("https://" + host),
              let decoded = url.absoluteString.removingPercentEncoding,
              !decoded.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains), !sensitive(decoded),
              !(c.queryItems ?? []).contains(where: { ["token","key","access_token","api_key","password","signature","auth"].contains($0.name.lowercased()) })
        else { throw bad }
        return url
    }

    static func sensitive(_ value: String) -> Bool {
        value.range(of: #"(?i)(?:sk-[a-z0-9_-]{12,}|-----BEGIN [^-]*PRIVATE KEY|bearer\s+\S+|(?:api[_-]?key|password|secret|access_token|authorization)["']?\s*[:=]\s*\S+|(?:^|[/"'\s])\.env\b)"#,
                    options: .regularExpression) != nil
    }
}

struct ReaderKnowledgeCoverage: Sendable {
    enum State: String, Codable, Sendable, CaseIterable {
        case pending = "待处理", running = "处理中", paused = "已暂停", failed = "失败"
        case ready = "可检索", partial = "部分可检索", empty = "无可检索文字", unavailable = "来源不可用"
    }

    let state: State
    var revision = ""
    var processed = 0
    var searchable = 0
    var total = 0
    var ocrUnavailable = false
    var ocrPages = 0
    var wholeOCRPages = 0

    var canIndex: Bool { total > processed && state != .running }
    var summary: String {
        guard total > 0 else { return state.rawValue }
        let main = "\(state.rawValue) · 已处理 \(processed)/\(total) · 有文字 \(searchable)/\(total)"
        if ocrUnavailable { return main + " · OCR 缓存无法读取" }
        guard ocrPages > 0 else { return main }
        return main + " · OCR 有文字 \(ocrPages) 页，其中整页识别 \(wholeOCRPages) 页"
    }
}

struct ReaderKnowledgeFilter: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable, CaseIterable {
        case book = "书籍", note = "普通笔记", result = "已确认成果", web = "网页快照"
    }

    var kind: Kind?
    var tag: UUID?
    var state: ReaderKnowledgeCoverage.State?
    var ocrOnly = false

    func accepts(_ value: ReaderKnowledgeCoverage.State) -> Bool {
        state == nil || state == value
    }
}
