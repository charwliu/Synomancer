import Foundation

struct BookTranslationCoverage: Sendable {
    enum Category: String, CaseIterable, Sendable {
        case missing = "缺项"
        case repeated = "疑似重复"
        case terminology = "术语"
        case review = "其他待核对"
    }

    struct Finding: Sendable {
        let category: Category
        let reason: String
    }

    private(set) var findings = [Int: [Finding]]()
    private(set) var notices = [String]()
    private(set) var statuses = [String]()
    private(set) var translated = 0
    private(set) var fixed = 0
    private(set) var missing = 0
    private(set) var units = 0
    private(set) var entries = 0
    private(set) var terms = 0
    private(set) var verified = false
    var needsReview: Bool { !findings.isEmpty || !notices.isEmpty }

    var summary: String {
        "\(units) 页或节 · \(entries) 个目录目标 · 已译 \(translated) · 原件 \(fixed) · 缺项 \(missing) · 待核对 \(findings.count) 段"
    }

    private struct Term {
        let source: String
        let target: String

        // Latin terms must not match inside longer words, e.g. AI in trial.
        func matches(_ source: String, in text: String, options: String.CompareOptions = []) -> Bool {
            func word(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber || c == "_") }
            var start = text.startIndex
            while start < text.endIndex, let range = text.range(of: source, options: options,
                                                                range: start..<text.endIndex) {
                let left = range.lowerBound == text.startIndex || !word(source.first!) ||
                    !word(text[text.index(before: range.lowerBound)])
                let right = range.upperBound == text.endIndex || !word(source.last!) || !word(text[range.upperBound])
                if left && right { return true }
                start = range.upperBound
            }
            return false
        }
    }

    private mutating func glossary(_ value: String) -> [Term] {
        var pairs = [String: Set<String>]()
        var skipped = 0
        for line in value.split(whereSeparator: \.isNewline) {
            let pieces = line.components(separatedBy: "=").map { $0.trimmingCharacters(in: .whitespaces) }
            guard pieces.count == 2, !pieces[0].isEmpty, !pieces[1].isEmpty else { skipped += 1; continue }
            pairs[pieces[0].lowercased(), default: []].insert(pieces[1])
        }
        if skipped > 0 { notices.append("\(skipped) 行术语未按「原词=译词」填写，仅供模型参考。") }
        var result = [Term]()
        for key in pairs.keys.sorted() {
            guard let values = pairs[key], values.count == 1, let target = values.first else {
                notices.append("同一术语有多个译法，未自动比对 · " + key)
                continue
            }
            result.append(Term(source: key, target: target))
        }
        terms = result.count
        return result
    }

    private static func normalized(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    init(job: BookTranslation, blocks: [BookTranslation.Block], catalog: BookTranslation.Catalog? = nil) throws {
        guard job.phase == .draft, !blocks.isEmpty, blocks.count == job.total,
              blocks.enumerated().allSatisfy({ $0.offset == $0.element.id }) else {
            throw TranslationFailure("段落清单存在漏段、重复编号或顺序错误。")
        }
        if let hash = job.sourceHash {
            guard hash == (try TranslationTransfer.hash(blocks)) else {
                throw TranslationFailure("底本段落、图表或引用与取文记录不一致。")
            }
            verified = true
        }
        entries = catalog?.entries ?? 0
        notices = catalog?.unresolved ?? []
        let rules = glossary(job.config.glossary)
        var originals = [String: Int]()
        var translations = [String: Int]()
        var lastUnit = -1
        for block in blocks {
            try Task.checkCancellation()
            let id = block.id
            guard block.unit >= 0, block.unit == lastUnit || block.unit == lastUnit + 1 else {
                throw TranslationFailure("第 \(id + 1) 段的页或章节缺失、跳号或逆序。")
            }
            lastUnit = block.unit
            for ref in block.structure?.references ?? [] {
                guard blocks.indices.contains(ref.target), !ref.footnote ||
                    (blocks[ref.target].structure?.kind == .note && block.structure?.kind == .paragraph) else {
                    throw TranslationFailure("第 \(id + 1) 段的书内引用目标无效。")
                }
            }
            var issues = [Finding]()
            let status: String
            let text = block.translation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let source = Self.normalized(block.source)
            if block.fixed {
                if block.structure?.formula == nil && block.structure?.png == nil {
                    status = "缺少图或公式"
                    missing += 1
                    issues.append(.init(category: .missing, reason: block.issue ?? "缺少插图或公式。"))
                } else {
                    status = "保留原件"
                    fixed += 1
                }
            } else if text.isEmpty || source.isEmpty {
                status = source.isEmpty ? "缺少原文" : "缺少译文"
                missing += 1
                issues.append(.init(category: .missing, reason: block.issue ?? (source.isEmpty ? "缺少原文。" : "缺少译文。")))
            } else {
                status = "已译"
                translated += 1
                let output = Self.normalized(text)
                if source.count >= 12, let first = originals[source] {
                    issues.append(.init(category: .repeated, reason: "原文与第 \(first + 1) 段重复，请核对。"))
                } else if output.count >= 8, let first = translations[output],
                          source != Self.normalized(blocks[first].source) {
                    issues.append(.init(category: .repeated, reason: "原文不同，译文与第 \(first + 1) 段相同。"))
                }
                if source.count >= 12 { originals[source] = originals[source] ?? id }
                if output.count >= 8 { translations[output] = translations[output] ?? id }
                for term in rules where term.matches(term.source, in: block.source, options: .caseInsensitive) &&
                    !term.matches(term.target, in: text) {
                    issues.append(.init(category: .terminology, reason: "未找到约定译法 · \(term.source) → \(term.target)"))
                }
            }
            if let reason = block.issue, !issues.contains(where: { $0.reason == reason }) {
                issues.append(.init(category: .review, reason: reason))
            }
            statuses.append(status)
            if !issues.isEmpty { findings[id] = issues }
        }
        units = lastUnit + 1
        if let catalog, units != catalog.units {
            throw TranslationFailure("底本有 \(catalog.units) 页或节，译稿覆盖 \(units) 页或节，请核对缺章。")
        }
    }

    func manifest(_ blocks: [BookTranslation.Block]) -> String {
        var output = "页或节\t段号\t状态\t核对提示数\t引用目标段号\n"
        for block in blocks {
            let refs = (block.structure?.references ?? []).map { String($0.target + 1) }.joined(separator: ",")
            output += "\(block.unit + 1)\t\(block.id + 1)\t\(statuses[block.id])\t\(findings[block.id]?.count ?? 0)\t\(refs)\n"
        }
        return output
    }

    func checklist(_ blocks: [BookTranslation.Block]) -> [String] {
        var lines = [summary, "比对术语 \(terms) 条 · " + (verified ? "已核对取文摘要" : "旧任务无取文摘要")]
        lines += notices
        for block in blocks {
            for issue in findings[block.id] ?? [] {
                lines.append("unit-\(block.unit + 1).tex · 段 \(block.id + 1) · \(issue.category.rawValue) · \(issue.reason)")
            }
        }
        return lines
    }
}
