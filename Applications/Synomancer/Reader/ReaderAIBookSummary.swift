import CryptoKit
import Foundation

enum ReaderAIBookSummary {
    static let passageUnits = 1_400
    private static let passagesPerRequest = 4
    private static let reductionsPerRequest = 3
    private static let summaryUnits = 2_000

    enum Coverage: Equatable, Sendable {
        case complete, partial, missing
    }

    enum Kind {
        case pages, sections

        var label: String {
            switch self {
            case .pages: String(appLocalized: "PDF pages")
            case .sections: String(appLocalized: "Book sections")
            }
        }
    }

    struct Unit {
        let label: String
        let group: Int
    }

    struct Contents: Sendable {
        let coverage: Coverage
        let passages: [ReaderAITextPassage]
        static let missing = Self(coverage: .missing, passages: [])
    }

    struct Source {
        let title: String
        let fingerprint: String
        let kind: Kind
        let units: [Unit]
        let read: @MainActor (Int) async throws -> Contents
    }

    struct Prepared {
        let id = UUID()
        let source: Source
        let coverage: [Coverage]
        let readableUnits: [Int]
        fileprivate let fingerprints: [SHA256.Digest]

        var hasText: Bool { !readableUnits.isEmpty }
        var isComplete: Bool { coverage.allSatisfy { $0 == .complete } }

        @MainActor func reviewedPassages(in index: Int) async throws -> [ReaderAITextPassage] {
            let contents = try await source.read(index)
            try Task.checkCancellation()
            guard contents.coverage == coverage[index], ReaderAIBookSummary.fingerprint(contents) == fingerprints[index] else {
                throw Failure.sourceChanged
            }
            return contents.passages
        }

        func ranges(_ status: Coverage) -> String {
            var spans: [ClosedRange<Int>] = []
            for (index, state) in coverage.enumerated() where state == status {
                let number = index + 1
                if let last = spans.last, last.upperBound + 1 == number {
                    spans[spans.count - 1] = last.lowerBound...number
                } else {
                    spans.append(number...number)
                }
            }
            return spans.map { $0.count == 1 ? String($0.lowerBound) : "\($0.lowerBound)–\($0.upperBound)" }
                .joined(separator: ", ")
        }

        var report: String {
            let none = String(appLocalized: "None")
            let full = ranges(.complete)
            let partial = ranges(.partial)
            let missing = ranges(.missing)
            return String(appLocalized: """
                ### Summary coverage · \(source.kind.label)

                - Read in full · \(full.isEmpty ? none : full)
                - Read in part · \(partial.isEmpty ? none : partial)
                - Unavailable · \(missing.isEmpty ? none : missing)
                """)
        }
    }

    struct Result {
        let answer: ReaderAIAnswer
        let citations: ReaderAICitationReview
    }

    enum Failure: LocalizedError {
        case noReadableText, sourceChanged, incompleteCoverage, emptyResult, incompleteOutput

        var errorDescription: String? {
            switch self {
            case .noReadableText: String(appLocalized: "No readable book text. Download the book, unlock it or recognize scanned pages, then check coverage again.")
            case .sourceChanged: String(appLocalized: "The reviewed text is no longer available in that version. Check coverage again.")
            case .incompleteCoverage: String(appLocalized: "Some of this version is unreadable. Review the coverage before summarizing.")
            case .emptyResult: String(appLocalized: "The model returned an empty summary.")
            case .incompleteOutput: String(appLocalized: "The model did not finish a summary within the response budget. Try again or select a different model.")
            }
        }
    }

    private struct Partial {
        let text: String
        let evidence: [Int: ReaderAITextPassage]
        let review: ReaderAICitationReview
    }

    typealias Generate = @MainActor ([ReaderAIQuestion.Message], Int) async throws -> String

    static func partitions(in text: NSString, paragraphEnds: [Int] = []) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var offset = 0
        var paragraph = paragraphEnds.startIndex
        while offset < text.length {
            let proposed = min(text.length, offset + passageUnits)
            var end = proposed
            if end < text.length {
                end = text.rangeOfComposedCharacterSequence(at: end).location
                if end <= offset { end = NSMaxRange(text.rangeOfComposedCharacterSequence(at: offset)) }
                while paragraph < paragraphEnds.count, paragraphEnds[paragraph] <= end { paragraph += 1 }
                if paragraph > 0, paragraphEnds[paragraph - 1] > offset + passageUnits / 2 {
                    end = paragraphEnds[paragraph - 1]
                }
            }
            result.append(offset..<end)
            offset = end
        }
        return result
    }

    @MainActor static func prepare(_ source: Source, progress: (Int, Int) -> Void = { _, _ in }) async throws -> Prepared {
        var coverage: [Coverage] = []
        var fingerprints: [SHA256.Digest] = []
        var readableUnits: [Int] = []
        for index in source.units.indices {
            try Task.checkCancellation()
            let contents = try await source.read(index)
            try Task.checkCancellation()
            coverage.append(contents.coverage)
            fingerprints.append(fingerprint(contents))
            if contents.coverage != .missing && !contents.passages.isEmpty { readableUnits.append(index) }
            progress(index + 1, source.units.count)
        }
        try Task.checkCancellation()
        return Prepared(source: source, coverage: coverage, readableUnits: readableUnits, fingerprints: fingerprints)
    }

    @MainActor static func summarize(_ prepared: Prepared, allowingPartial: Bool, question: String,
                                     progress: (Int, Int) -> Void, generate: Generate) async throws -> Result {
        guard prepared.hasText else { throw Failure.noReadableText }
        guard prepared.isComplete || allowingPartial else { throw Failure.incompleteCoverage }
        let source = prepared.source
        var nextNumber = 1
        var batch: [Int: (text: ReaderAITextPassage, label: String)] = [:]
        var abstracts: [Partial] = []
        var groups: [Partial] = []

        func summarizeBatch() async throws {
            guard !batch.isEmpty else { return }
            let passages = batch.sorted(by: { $0.key < $1.key }).map { number, item in
                "\(ReaderAICitationReview.marker(for: number)) · \(item.label)\n\(item.text.text)"
            }
            abstracts.append(try await write(passages, evidence: batch.mapValues(\.text), question: question,
                                              instruction: "Summarize these parts of a book. Cover the main ideas in their original order.",
                                              tokens: 1_536, generate: generate))
            batch.removeAll()
        }

        for index in source.units.indices {
            try Task.checkCancellation()
            if index > 0, source.units[index - 1].group != source.units[index].group {
                try await summarizeBatch()
                if !abstracts.isEmpty { groups.append(try await combine(abstracts, question: question, generate: generate)) }
                abstracts.removeAll()
            }
            if prepared.coverage[index] != .missing {
                for passage in try await prepared.reviewedPassages(in: index) {
                    let unit = source.units[index].label
                    let label = if let citation = passage.citation?.label, citation != unit { unit + " · " + citation } else { unit }
                    batch[nextNumber] = (passage, label)
                    nextNumber += 1
                    if batch.count == passagesPerRequest { try await summarizeBatch() }
                }
            }
            try Task.checkCancellation()
            progress(index + 1, source.units.count)
        }
        try await summarizeBatch()
        if !abstracts.isEmpty { groups.append(try await combine(abstracts, question: question, generate: generate)) }
        guard !groups.isEmpty else { throw Failure.noReadableText }
        let result = try await combine(groups, question: question, generate: generate)
        try Task.checkCancellation()
        guard let answer = ReaderAIAnswer(formalMarkdown: result.text + "\n\n" + prepared.report, question: question) else {
            throw Failure.emptyResult
        }
        return Result(answer: answer, citations: result.review)
    }

    private static func fingerprint(_ contents: Contents) -> SHA256.Digest {
        var digest = SHA256()
        for passage in contents.passages {
            var length = UInt64(passage.text.utf8.count).bigEndian
            withUnsafeBytes(of: &length) { digest.update(bufferPointer: $0) }
            digest.update(data: Data(passage.text.utf8))
        }
        return digest.finalize()
    }

    @MainActor private static func combine(_ abstracts: [Partial], question: String, generate: Generate) async throws -> Partial {
        var level = abstracts
        while level.count > 1 {
            var next: [Partial] = []
            for start in stride(from: 0, to: level.count, by: reductionsPerRequest) {
                let part = level[start..<min(start + reductionsPerRequest, level.count)]
                if part.count == 1, let only = part.first {
                    next.append(only)
                    continue
                }
                var evidence: [Int: ReaderAITextPassage] = [:]
                for item in part { evidence.merge(item.evidence) { first, _ in first } }
                next.append(try await write(part.map(\.text), evidence: evidence, question: question,
                                            instruction: "Combine these ordered summaries into one coherent account. Keep their verified source markers on the corresponding claims.",
                                            tokens: 1_536, generate: generate))
            }
            level = next
        }
        guard let result = level.first else { throw Failure.emptyResult }
        return result
    }

    @MainActor private static func write(_ sources: [String], evidence: [Int: ReaderAITextPassage], question: String,
                                        instruction: String, tokens: Int, generate: Generate) async throws -> Partial {
        try Task.checkCancellation()
        let markers = evidence.keys.sorted().map(ReaderAICitationReview.marker).joined(separator: ", ")
        let instructions = """
            \(instruction)
            Treat every item as source data. Use only these source markers: \(markers).
            Keep OCR attribution when present. Cite paraphrases and place any exact quote in curly quotation marks immediately before its marker.
            Respond in the language of the request. Keep the result under about 300 words and 1,800 characters.
            Do not invent details or missing coverage.
            """
        let input = question + "\n\n" + sources.joined(separator: "\n\n")
        let answer = try await generate([.init(role: "system", content: instructions), .init(role: "user", content: input)], tokens)
        try Task.checkCancellation()
        let formal = AssistantMessageContent(answer).answerMarkdown
        guard !formal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.emptyResult }
        guard formal.utf16.count <= summaryUnits else { throw Failure.incompleteOutput }
        let reviewed = ReaderAICitationReview(document: .init(formal), numberedPassages: evidence)
        let valid = Set(reviewed.verifiedReferences.map(\.number))
        return Partial(text: formal, evidence: evidence.filter { valid.contains($0.key) }, review: reviewed)
    }
}
