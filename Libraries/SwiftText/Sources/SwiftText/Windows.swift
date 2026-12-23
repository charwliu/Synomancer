import Foundation

public struct TextWindow: Sendable {
    public let chunks: [TextChunk]
    public let tokens: Int
    public var text: String { chunks.map { $0.separatorBefore + $0.text }.joined() }
}

extension DocumentText {
    /// The tokenizer sees the final, joined prompt body, including layout separators.
    /// Overlap is requested in whole source chunks and reduced when necessary for progress.
    public func windows(in index: Int, contextTokens: Int, reservedTokens: Int,
                        overlapChunks: Int = 0, maxChunkBytes: Int = 1024,
                        countTokens: @Sendable (String) throws -> Int) async throws -> [TextWindow] {
        guard reservedTokens >= 0, contextTokens > reservedTokens, overlapChunks >= 0 else {
            throw TextExtractionError.invalidLimit
        }
        let budget = contextTokens - reservedTokens
        func count(_ text: String) throws -> Int {
            try Task.checkCancellation()
            let tokens = try countTokens(text)
            guard tokens >= 0 else { throw TextExtractionError.invalidLimit }
            return tokens
        }
        var pieces: [TextChunk] = []
        func split(_ chunk: TextChunk) throws {
            if try count(chunk.separatorBefore + chunk.text) <= budget {
                pieces.append(chunk)
                return
            }
            guard chunk.text.count > 1 else { throw TextExtractionError.tokenBudgetExceeded }
            let mid = chunk.text.index(chunk.text.startIndex, offsetBy: chunk.text.count / 2)
            for range in [chunk.text.startIndex..<mid, mid..<chunk.text.endIndex] {
                let anchor = try chunk.source(forUTF16: NSRange(range, in: chunk.text))
                try split(TextChunk(text: anchor.quote, anchor: anchor,
                                    separatorBefore: range.lowerBound == mid ? "" : chunk.separatorBefore,
                                    language: chunk.language))
            }
        }
        for chunk in try await chunks(in: index, for: .llm(maxUTF8Bytes: maxChunkBytes)) {
            try split(chunk)
        }
        var result: [TextWindow] = []
        var start = 0, next = 0
        while next < pieces.count {
            var text = pieces[start...next].map { $0.separatorBefore + $0.text }.joined()
            var tokens = try count(text)
            if tokens > budget {
                guard start < next else { throw TextExtractionError.tokenBudgetExceeded }
                start += 1
                continue
            }
            next += 1
            while next < pieces.count {
                let candidate = text + pieces[next].separatorBefore + pieces[next].text
                let cost = try count(candidate)
                if cost > budget { break }
                text = candidate
                tokens = cost
                next += 1
            }
            result.append(TextWindow(chunks: Array(pieces[start..<next]), tokens: tokens))
            start = max(start + 1, next - overlapChunks)
        }
        return result
    }
}
