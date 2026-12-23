import Foundation

public enum TextExtractionError: Error, Equatable {
    case invalidDocument, invalidUnit, invalidRange, invalidLimit, oversizedGrapheme, protectedDocument
}

public enum TextPurpose: Sendable {
    case llm(maxUTF8Bytes: Int)
    case speech(maxCharacters: Int)
}

public enum TextOrigin: String, Sendable, Codable {
    case chapter, pdfPage, ocr, plain
}

/// Offsets refer to the unmodified logical text of one unit, never file bytes.
public struct TextAnchor: Sendable, Hashable, Codable {
    public let document: String
    public let revision: String
    public let unit: Int
    public let origin: TextOrigin
    public let utf8: Range<Int>
}

public struct TextChunk: Sendable {
    public let text: String
    public let anchor: TextAnchor
    public let separatorBefore: String
    public let language: String?

    /// Translate an utterance-local speech callback, expanding partial graphemes.
    public func source(forUTF16 range: NSRange) throws -> TextAnchor {
        let count = text.utf16.count
        guard range.location >= 0, range.location <= count, range.length > 0,
              range.length <= count - range.location else { throw TextExtractionError.invalidRange }
        let expanded = (text as NSString).rangeOfComposedCharacterSequences(for: range)
        guard let slice = Range(expanded, in: text) else { throw TextExtractionError.invalidRange }
        let start = anchor.utf8.lowerBound + text[..<slice.lowerBound].utf8.count
        return TextAnchor(document: anchor.document, revision: anchor.revision, unit: anchor.unit,
                          origin: anchor.origin, utf8: start..<(start + text[slice].utf8.count))
    }
}

/// A page or chapter. Only the listed spans are eligible for extraction.
public struct TextUnit: Sendable {
    let text: String
    let origin: TextOrigin
    let spans: [(range: Range<String.Index>, separator: String)]
    let language: String?

    public init(_ text: String, origin: TextOrigin = .plain, language: String? = nil,
                visibleUTF16: [Range<Int>]? = nil) throws {
        var end = 0
        let lines = try visibleUTF16?.map { offsets -> (Range<Int>, String) in
            guard offsets.lowerBound >= end else { throw TextExtractionError.invalidRange }
            end = offsets.upperBound
            return (offsets, "\n")
        }
        try self.init(text, origin: origin, language: language, lines: lines)
    }

    // PDF reading order may differ from native string order.
    package init(_ text: String, origin: TextOrigin, language: String? = nil,
                 lines: [(Range<Int>, String)]?) throws {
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
        guard identity == anchor.document, revision == anchor.revision else {
            throw TextExtractionError.invalidDocument
        }
        let unit = try await unit(at: anchor.unit)
        let bytes = unit.text.utf8
        guard anchor.origin == unit.origin, !anchor.utf8.isEmpty,
              anchor.utf8.lowerBound >= 0, anchor.utf8.upperBound <= bytes.count,
              let start = bytes.index(bytes.startIndex, offsetBy: anchor.utf8.lowerBound).samePosition(in: unit.text),
              let end = bytes.index(bytes.startIndex, offsetBy: anchor.utf8.upperBound).samePosition(in: unit.text),
              unit.spans.contains(where: { $0.range.lowerBound <= start && end <= $0.range.upperBound })
        else { throw TextExtractionError.invalidRange }
        return String(unit.text[start..<end])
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

    /// Explicit pull per unit. An empty result signals no readable text, not end of document.
    public func chunks(in index: Int, for purpose: TextPurpose) async throws -> [TextChunk] {
        let limit: Int
        let speech: Bool
        switch purpose {
        case .llm(let bytes): (limit, speech) = (bytes, false)
        case .speech(let characters): (limit, speech) = (characters, true)
        }
        guard limit > 0 else { throw TextExtractionError.invalidLimit }
        let unit = try await unit(at: index)
        let text = unit.text
        var result: [TextChunk] = []
        for (span, separator) in unit.spans {
            var prefix = speech || result.isEmpty ? "" : separator
            var start = span.lowerBound
            var cursor = start
            var used = 0
            var checked = 0
            func append(until end: String.Index) {
                let slice = text[start..<end]
                if !slice.isEmpty && (!speech || !slice.allSatisfy(\.isWhitespace)) {
                    let lower = text.utf8.distance(from: text.startIndex, to: start)
                    let anchor = TextAnchor(document: identity, revision: revision, unit: index,
                                            origin: unit.origin, utf8: lower..<(lower + slice.utf8.count))
                    result.append(TextChunk(text: String(slice), anchor: anchor,
                                            separatorBefore: prefix, language: unit.language))
                    prefix = ""
                }
                start = end
                used = 0
            }
            while cursor < span.upperBound {
                if checked % 256 == 0 { try Task.checkCancellation() }
                checked += 1
                let character = text[cursor]
                let next = text.index(after: cursor)
                let cost = speech ? 1 : text[cursor..<next].utf8.count
                guard cost <= limit else { throw TextExtractionError.oversizedGrapheme }
                if cost > limit - used { append(until: cursor) }
                used += cost
                cursor = next
                if speech && (character.isNewline || "。！？!?；;".contains(character) ||
                              (character == "." && (cursor == span.upperBound || text[cursor].isWhitespace))) {
                    append(until: cursor)
                }
            }
            append(until: cursor)
        }
        try Task.checkCancellation()
        return result
    }
}
