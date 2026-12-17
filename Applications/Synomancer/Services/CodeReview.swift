import Foundation
import CryptoKit

struct CodeReview: Codable, Sendable {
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

        var markdown: String {
            """
            # \(goal)
            \(run) · \(base) · \(path)
            \(environment)

            ## 研究交接
            \(evidence.isEmpty ? "直接编码" : evidence)

            ## 冻结检查
            \(checks.joined(separator: "\n"))
            """
        }

        static func allowed(_ path: String) -> Bool {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            return path.utf8.count < 512 && parts.allSatisfy({ $0.wholeMatch(of: /[a-zA-Z0-9_][a-zA-Z0-9_.-]*/) != nil }) &&
                  ["swift","py","js","ts","cpp","h","c","rs","md","json","txt"].contains((path as NSString).pathExtension)
        }

        func validate() throws {
            guard environment.utf8.count <= 512, base.wholeMatch(of: /[0-9a-f]{40}/) != nil, Self.allowed(path),
                  !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  goal.utf8.count < 4096, evidence.utf8.count < 32768, !environment.isEmpty,
                  Self.validSource(original), (1...16).contains(checks.count),
                  checks.allSatisfy({ ($0.first == "+" || $0.first == "-") && $0.utf8.count <= 512 &&
                      !$0.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                      !$0.contains(where: { $0.isNewline || $0 == "\0" }) })
            else { throw Failure("需指定单个受支持的源码路径、基线、目标和 1–16 条 +必须包含 / -禁止包含 检查。") }
        }

        static func validSource(_ text: String) -> Bool {
            !text.isEmpty && text.utf8.count <= 256 * 1024 && !text.contains("\0") &&
                !text.utf8.contains(13) && text.hasSuffix("\n") && text.utf8.filter({ $0 == 10 }).count <= 10000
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

        func validate() throws {
            try plan.validate()
            guard (1...3).contains(attempt), Plan.validSource(candidate), !candidate.utf8.elementsEqual(plan.original.utf8) else {
                throw Failure("候选必须修改原文，使用 LF 并以换行结尾，单次计划最多三次检查。")
            }
        }

        // One full-file hunk. Preserve byte-distinct Unicode and empty lines.
        var patch: String {
            let old = plan.original.dropLast().split(separator: "\n", omittingEmptySubsequences: false)
            let new = candidate.dropLast().split(separator: "\n", omittingEmptySubsequences: false)
            return "--- a/\(plan.path)\n+++ b/\(plan.path)\n@@ -1,\(old.count) +1,\(new.count) @@\n" +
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

    static func record(_ request: Request, codes: [Int32], elapsed: Int) throws -> Self {
        try request.validate()
        let log = codes.enumerated().map { "grep -F -q -f check-\($0.offset) candidate · exit \($0.element)" }.joined(separator: "\n")
        let report = Report(version: 1, binding: digest(try bytes(request)), patchDigest: digest(Data(request.patch.utf8)),
                            codes: codes, elapsedMS: elapsed, logDigest: digest(Data(log.utf8)))
        return .init(request: request, report: report, log: log)
    }

    func validate() throws {
        try request.validate()
        let codes = Self.expectedCodes(request)
        let rebuilt = try Self.record(request, codes: codes, elapsed: report.elapsedMS)
        guard (0...30000).contains(report.elapsedMS), report.version == 1,
              try Self.bytes(report) == Self.bytes(rebuilt.report), log == rebuilt.log else {
            throw Failure("报告、候选、环境或检查记录不匹配。")
        }
    }

    var passed: Bool {
        guard (try? validate()) != nil else { return false }
        return zip(request.plan.checks, report.codes).allSatisfy { $0.first == "+" ? $1 == 0 : $1 == 1 }
    }

    func files() throws -> [String: Data] {
        try validate()
        return ["code_plan.md": Data(request.plan.markdown.utf8), "changes.patch": Data(request.patch.utf8),
                "verify_report.json": try Self.bytes(report), "last_verify.log": Data(log.utf8),
                "review.json": try Self.bytes(self)]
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
