import Foundation

public enum TextExtractionError: Error, Equatable {
    case staleSource, ambiguousQuote, tokenBudgetExceeded
    case invalidDocument, invalidUnit, invalidRange, invalidLimit, oversizedGrapheme, protectedDocument
}

public enum TextOrigin: String, Sendable, Codable {
    case chapter, pdfPage, ocr, plain, markdown, mixedPDF
}

/// Offsets refer to the unmodified logical text of one unit, never file bytes.
public struct TextAnchor: Sendable, Hashable, Codable {
    public let document: String
    public let revision: String
    public let unit: Int
    public let origin: TextOrigin
    public let utf8: Range<Int>
    public let source: TextSourceIdentity
    public let quote: String
    let prefix, suffix: String
}

public struct TextChunk: Sendable {
    public let text: String
    public let anchor: TextAnchor
    public let separatorBefore: String
    public let language: String?

    /// Map a chunk-local UTF-16 range to its source, expanding partial graphemes.
    public func source(forUTF16 range: NSRange) throws -> TextAnchor {
        let count = text.utf16.count
        guard range.location >= 0, range.location <= count, range.length > 0,
              range.length <= count - range.location else { throw TextExtractionError.invalidRange }
        let expanded = (text as NSString).rangeOfComposedCharacterSequences(for: range)
        guard let slice = Range(expanded, in: text) else { throw TextExtractionError.invalidRange }
        let start = anchor.utf8.lowerBound + text[..<slice.lowerBound].utf8.count
        return TextAnchor(document: anchor.document, revision: anchor.revision, unit: anchor.unit,
                          origin: anchor.origin, source: anchor.source, offset: start, quote: String(text[slice]),
                          prefix: String((anchor.prefix + text[..<slice.lowerBound].suffix(16)).suffix(16)),
                          suffix: String((text[slice.upperBound...].prefix(16) + anchor.suffix).prefix(16)))
    }
}

/// A page or chapter. Only the listed spans are eligible for extraction.
public struct TextUnit: Sendable {
    let text: String
    let origin: TextOrigin
    let spans: [(range: Range<String.Index>, separator: String)]
    let language: String?
    public let source: TextSourceIdentity
    let styles: [TextStyleRun]

    public init(_ text: String, origin: TextOrigin = .plain, language: String? = nil,
                visibleUTF16: [Range<Int>]? = nil, policy: String = "plain/1",
                styles: [TextStyleRun] = []) throws {
        var end = 0
        let lines = try visibleUTF16?.map { offsets -> (Range<Int>, String) in
            guard offsets.lowerBound >= end else { throw TextExtractionError.invalidRange }
            end = offsets.upperBound
            return (offsets, "\n")
        }
        try self.init(text, origin: origin, language: language, lines: lines, policy: policy, styles: styles)
    }

    // PDF reading order may differ from native string order.
    package init(_ text: String, origin: TextOrigin, language: String? = nil,
                 lines: [(Range<Int>, String)]?, policy: String, styles: [TextStyleRun]) throws {
        guard !policy.isEmpty else { throw TextExtractionError.invalidDocument }
        self.styles = styles
        for style in styles { _ = try style.range(in: text) }
        self.text = text
        self.origin = origin
        self.language = language
        if let lines {
            let length = text.utf16.count
            spans = try lines.map { offsets, separator in
                guard offsets.lowerBound >= 0, offsets.upperBound <= length,
                      let span = Range(NSRange(offsets), in: text),
                      span.lowerBound.samePosition(in: text) != nil,
                      span.upperBound.samePosition(in: text) != nil else {
                    throw TextExtractionError.invalidRange
                }
                return (span, separator)
            }
        } else {
            spans = [(text.startIndex..<text.endIndex, "")]
        }
        source = TextSourceIdentity(policy: policy, text: text, spans: spans)
    }

    public var content: String {
        var output = ""
        for (span, separator) in spans where !span.isEmpty {
            if !output.isEmpty { output += separator }
            output += text[span]
        }
        return output
    }
}

public struct DocumentText: Sendable {
    public let identity: String
    public let revision: String
    public let count: Int
    private let load: @Sendable (Int) async throws -> TextUnit

    public init(identity: String, revision: String, count: Int,
                load: @escaping @Sendable (Int) async throws -> TextUnit) throws {
        guard count >= 0, !identity.isEmpty, !revision.isEmpty else { throw TextExtractionError.invalidDocument }
        self.identity = identity
        self.revision = revision
        self.count = count
        self.load = load
    }

    public func unit(at index: Int) async throws -> TextUnit {
        guard (0..<count).contains(index) else { throw TextExtractionError.invalidUnit }
        try Task.checkCancellation()
        let unit = try await load(index)
        try Task.checkCancellation()
        return unit
    }

    /// Resolve a citation against the same revision, even after column reordering.
    public func resolve(_ anchor: TextAnchor) async throws -> String {
        let value = try await checkedUnit(anchor)
        return String(value.text[try value.validated(anchor)])
    }

    /// A form feed separates every pair of units, including empty pages.
    public func fullText(pageBreak: String = "\u{000C}") async throws -> String {
        var result = ""
        for index in 0..<count {
            if index > 0 { result += pageBreak }
            result += try await unit(at: index).content
        }
        return result
    }

    /// Break the visible text of one unit into whole graphemes within a UTF-8 byte budget.
    /// Layout separators are returned separately and do not count toward the budget.
    public func chunks(in index: Int, maxUTF8Bytes limit: Int) async throws -> [TextChunk] {
        guard limit > 0 else { throw TextExtractionError.invalidLimit }
        let unit = try await unit(at: index)
        let text = unit.text
        var result: [TextChunk] = []
        for (span, separator) in unit.spans {
            var prefix = result.isEmpty ? "" : separator
            var start = span.lowerBound
            var cursor = start
            var used = 0
            var checked = 0
            func append(until end: String.Index) {
                if start < end {
                    let anchor = unit.anchor(document: identity, revision: revision, unit: index,
                                             span: span, range: start..<end)
                    result.append(TextChunk(text: anchor.quote, anchor: anchor,
                                            separatorBefore: prefix, language: unit.language))
                    prefix = ""
                }
                start = end
                used = 0
            }
            while cursor < span.upperBound {
                if checked % 256 == 0 { try Task.checkCancellation() }
                checked += 1
                let next = text.index(after: cursor)
                let cost = text[cursor..<next].utf8.count
                guard cost <= limit else { throw TextExtractionError.oversizedGrapheme }
                if cost > limit - used { append(until: cursor) }
                used += cost
                cursor = next
            }
            append(until: cursor)
        }
        try Task.checkCancellation()
        return result
    }
}
