import Foundation
import CryptoKit

struct CodeReview: Codable, Sendable {
    static let verifierEnvironment = ProcessInfo.processInfo.operatingSystemVersionString +
        " · grep -F + JavaScriptCore arithmetic v2 · LC_ALL=C"

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    struct Plan: Codable, Equatable, Sendable {
        let run: UUID
        let base: String
        let path: String
        let goal: String
        let evidence: String
        let checks: [String]
        let environment: String
        let original: String

        var companions: [String: String]?
        var pinned: Bool?
        var vectors: [Vector]?

        var sources: [String: String] { (companions ?? [:]).merging([path: original]) { _, new in new } }
        var commands: [String] {
            checks.indices.map { "/usr/bin/grep -F -q -f check-\($0) candidate/\(path)" } +
                (vectors ?? []).map { "JavaScriptCore · baseline + candidate · \(path) · f(\($0.input)) == \($0.expected)" }
        }

        func matches(_ query: String) -> [String] {
            guard !query.isEmpty else { return [] }
            var hits = [String]()
            for (file, source) in sources.sorted(by: { $0.key < $1.key }) {
                for (index, line) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
                    where line.contains(query) {
                    hits.append("\(file):\(index + 1) \(line.prefix(160))")
                    if hits.count == 50 { return hits }
                }
            }
            return hits
        }

        var markdown: String {
            """
            # \(goal)
            \(run) · \(base) · \(path)
            \(environment)

            ## 研究交接
            \(evidence.isEmpty ? "直接编码" : evidence)

            ## 冻结检查
            \(checks.joined(separator: "\n"))
            """ + (companions == nil ? "" : """


            ## v2 · \(pinned == true ? "固定提交" : "跟踪 HEAD")
            \(sources.keys.sorted().joined(separator: "\n"))
            \(commands.joined(separator: "\n"))
            """)
        }

        static func allowed(_ path: String) -> Bool {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            return path.utf8.count < 512 && parts.allSatisfy({ $0.utf8.count <= 255 && $0.wholeMatch(of: /[a-zA-Z0-9_][a-zA-Z0-9_.-]*/) != nil }) &&
                  ["swift","py","js","ts","cpp","h","c","rs","md","json","txt"].contains((path as NSString).pathExtension)
        }

        func validate() throws {
            let names = Set(sources.keys.map { $0.lowercased() })
            guard names.count == (companions?.count ?? 0) + 1, names.count <= 12,
                  sources.allSatisfy({ Self.allowed($0.key) && Self.validSource($0.value) }),
                  names.allSatisfy({ file in !names.contains { $0.hasPrefix(file + "/") } }),
                  sources.values.reduce(0, { $0 + $1.utf8.count }) <= 524288,
                  (companions == nil ? pinned == nil && vectors == nil : pinned != nil),
                  vectors.map({ path.hasSuffix(".js") && (1...16).contains($0.count) &&
                      Set($0.map(\.input)).count == $0.count }) ?? true
            else { throw Failure("最多 12 个不冲突的源文件，共 512 KiB。数值测试需要 .js 主文件和 1–16 组不同输入。") }
            guard environment.utf8.count <= 512, base.wholeMatch(of: /[0-9a-f]{40}/) != nil, Self.allowed(path),
                  !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  goal.utf8.count < 4096, evidence.utf8.count < 32768, !environment.isEmpty,
                  Self.validSource(original), (1...16).contains(checks.count),
                  checks.allSatisfy({ ($0.first == "+" || $0.first == "-") && $0.utf8.count <= 512 &&
                      !$0.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                      !$0.contains(where: { $0.isNewline || $0 == "\0" }) })
            else { throw Failure("需指定受支持的主文件、基线、目标和 1–16 条 +必须包含 / -禁止包含 检查。") }
        }

        static func validSource(_ text: String) -> Bool {
            !text.isEmpty && text.utf8.count <= 256 * 1024 && !text.contains("\0") &&
                !text.utf8.contains(13) && text.hasSuffix("\n") && text.utf8.filter({ $0 == 10 }).count <= 10000
        }
    }

    struct Vector: Codable, Equatable, Sendable {
        let input: Int32
        let expected: Int32

        static func parse(_ text: String) throws -> [Self]? {
            let rows = text.split(whereSeparator: \.isNewline)
            return rows.isEmpty ? nil : try rows.map { row in
                let parts = row.split(separator: "=", omittingEmptySubsequences: false)
                guard parts.count == 2, let x = Int32(parts[0]), let y = Int32(parts[1])
                else { throw Failure("每行输入一个整数用例，例如 3=9。") }
                return Self(input: x, expected: y)
            }
        }
    }

    struct Edit: Codable, Sendable {
        let find: String
        let replacement: String

        func apply(to input: String) throws -> String {
            let match = Data(find.utf8)
            var bytes = Data(input.utf8)
            guard !match.isEmpty, let range = bytes.range(of: match),
                  range == bytes.range(of: match, options: .backwards),
                  !find.utf8.elementsEqual(replacement.utf8) else {
                throw Failure("候选修改没有唯一匹配，原有内容已保留。")
            }
            bytes.replaceSubrange(range, with: replacement.utf8)
            guard let output = String(data: bytes, encoding: .utf8), Plan.validSource(output) else {
                throw Failure("修改后的文件超出范围或格式不合规。")
            }
            return output
        }
    }

    struct Request: Codable, Sendable {
        let plan: Plan
        let candidate: String
        let approval: UUID
        let attempt: Int
        var edits: [String: String]?
        var files: [String: String] { (edits ?? [:]).merging([plan.path: candidate]) { _, new in new } }
        var changed: [String] {
            let originals = plan.sources
            return files.filter { !($0.value.utf8.elementsEqual((originals[$0.key] ?? "").utf8)) }.keys.sorted()
        }

        func validate() throws {
            try plan.validate()
            guard (1...3).contains(attempt), edits?.keys == plan.companions?.keys,
                  files.values.allSatisfy(Plan.validSource), !changed.isEmpty,
                  files.values.reduce(0, { $0 + $1.utf8.count }) <= 524288,
                  try CodeReview.bytes(self).count <= 3 * 1024 * 1024 else {
                throw Failure("候选必须修改原文，使用 LF 并以换行结尾，单次计划最多三次检查。")
            }
        }

        // One full-file hunk. Preserve byte-distinct Unicode and empty lines.
        var patch: String {
            let before = plan.sources, after = files
            return changed.map { Self.hunk($0, before[$0] ?? "", after[$0] ?? "") }.joined()
        }

        private static func hunk(_ path: String, _ original: String, _ candidate: String) -> String {
            let old = original.dropLast().split(separator: "\n", omittingEmptySubsequences: false)
            let new = candidate.dropLast().split(separator: "\n", omittingEmptySubsequences: false)
            return "--- a/\(path)\n+++ b/\(path)\n@@ -1,\(old.count) +1,\(new.count) @@\n" +
                old.map { "-\($0)\n" }.joined() + new.map { "+\($0)\n" }.joined()
        }
    }

    struct Report: Codable, Sendable {
        let version: Int
        let binding: String
        let patchDigest: String
        let codes: [Int32]
        let elapsedMS: Int
        let logDigest: String
        var baseline: [Int32]?
        var partial: Bool?
    }

    let request: Request
    let report: Report
    let log: String

    static func bytes<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func expectedCodes(_ request: Request) -> [Int32] {
        request.plan.checks.map { rule in
            request.candidate.utf8Contains(String(rule.dropFirst())) ? 0 : 1
        }
    }

    static func record(_ request: Request, codes: [Int32], elapsed: Int, baseline: [Int32]? = nil, partial: Bool = false) throws -> Self {
        try request.validate()
        let legacy = codes.enumerated().map { "grep -F -q -f check-\($0.offset) candidate · exit \($0.element)" }.joined(separator: "\n")
        let modern = request.plan.companions != nil
        let results = zip(request.plan.commands, codes).enumerated().map { index, entry in
            let i = index - request.plan.checks.count
            let reference = i >= 0 && i < (baseline?.count ?? 0) ? " · baseline \(baseline?[i] ?? -1)" : ""
            return "\(entry.0)\(reference) · candidate \(entry.1)"
        }.joined(separator: "\n")
        let log = partial ? "未验证 · 仅供审阅" : (modern ? results : legacy)
        let report = Report(version: modern ? 2 : 1, binding: digest(try bytes(request)), patchDigest: digest(Data(request.patch.utf8)),
                            codes: codes, elapsedMS: elapsed, logDigest: digest(Data(log.utf8)), baseline: baseline, partial: partial ? true : nil)
        return .init(request: request, report: report, log: log)
    }

    func validate() throws {
        try request.validate()
        let partial = report.partial == true
        let count = request.plan.vectors?.count ?? 0
        let text = Self.expectedCodes(request)
        guard partial ? (request.plan.companions != nil && report.codes.isEmpty && report.elapsedMS == 0) :
                (report.codes.count == text.count + count && report.codes.starts(with: text)),
              report.baseline?.count == (partial || count == 0 ? nil : count),
              (report.codes + (report.baseline ?? [])).allSatisfy({ (0...2).contains($0) })
        else { throw Failure("缺少必需检查或检查结果无效。") }
        let rebuilt = try Self.record(request, codes: report.codes, elapsed: report.elapsedMS,
                                      baseline: report.baseline, partial: partial)
        guard (0...30000).contains(report.elapsedMS),
              try Self.bytes(report) == Self.bytes(rebuilt.report), log == rebuilt.log else {
            throw Failure("报告、候选、环境或检查记录不匹配。")
        }
    }

    var passed: Bool {
        guard report.partial != true, (try? validate()) != nil, report.codes.dropFirst(request.plan.checks.count).allSatisfy({ $0 == 0 }) else { return false }
        return zip(request.plan.checks, report.codes).allSatisfy { $0.first == "+" ? $1 == 0 : $1 == 1 }
    }

    func files() throws -> [String: Data] {
        try validate()
        var files = ["code_plan.md": Data(request.plan.markdown.utf8), "changes.patch": Data(request.patch.utf8),
                "verify_report.json": try Self.bytes(report), "last_verify.log": Data(log.utf8),
                "review.json": try Self.bytes(self)]
        if report.version == 2 {
            files["manifest.json"] = try Self.bytes(files.mapValues(Self.digest))
        }
        return files
    }

    func replacing(_ old: Self?) throws -> Self {
        try validate()
        guard let old, old.request.plan.run == request.plan.run else { return self }
        guard try Self.bytes(old.request.plan) == Self.bytes(request.plan),
              old.report.partial == true || report.partial != true,
              request.attempt >= old.request.attempt,
              request.attempt > old.request.attempt || (old.request.patch.utf8.elementsEqual(request.patch.utf8)
                && (old.report.partial == true || (try? Self.bytes(self)) == (try? Self.bytes(old))))
        else { throw Failure("快照过期或冲突，保留原审阅。") }
        return self
    }

    static func inspect(_ files: [String: Data]) throws -> Self {
        guard let data = files["review.json"], data.count < 4 * 1024 * 1024 else { throw Failure("缺少审阅记录。") }
        let review = try JSONDecoder().decode(Self.self, from: data)
        guard try review.files() == files else { throw Failure("归档不完整或文件不配对。") }
        return review
    }
}

private extension String {
    func utf8Contains(_ part: String) -> Bool { Data(utf8).range(of: Data(part.utf8)) != nil }
}

#if os(macOS)
@objc(CodeCheckProtocol)
protocol CodeCheckProtocol {
    func run(_ input: Data, reply: @escaping @Sendable (Data) -> Void)
    func stop()
}
#endif
