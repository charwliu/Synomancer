import CryptoKit
import Foundation

/// A change in source bytes, coverage, reading order or extraction policy invalidates direct offsets.
public struct TextSourceIdentity: Hashable, Codable, Sendable {
    public let policy: String
    public let digest: Data

    init(policy: String, text: String, spans: [(range: Range<String.Index>, separator: String)]) {
        self.policy = policy
        var hash = SHA256()
        func number(_ n: Int) {
            withUnsafeBytes(of: UInt64(n).bigEndian) { hash.update(bufferPointer: $0) }
        }
        number(text.utf8.count)
        hash.update(data: Data(text.utf8))
        for (span, separator) in spans {
            number(text.utf8.distance(from: text.startIndex, to: span.lowerBound))
            number(text.utf8.distance(from: text.startIndex, to: span.upperBound))
            number(separator.utf8.count)
            hash.update(data: Data(separator.utf8))
        }
        digest = Data(hash.finalize())
    }
}

extension TextAnchor {
    init(document: String, revision: String, unit: Int, origin: TextOrigin, source: TextSourceIdentity,
         offset: Int, quote: String, prefix: String, suffix: String) {
        self.document = document
        self.revision = revision
        self.unit = unit
        self.origin = origin
        self.source = source
        self.utf8 = offset..<(offset + quote.utf8.count)
        self.quote = quote
        self.prefix = prefix
        self.suffix = suffix
    }
}

extension TextUnit {
    func anchor(document: String, revision: String, unit: Int, span: Range<String.Index>,
                range: Range<String.Index>) -> TextAnchor {
        TextAnchor(document: document, revision: revision, unit: unit, origin: origin, source: source,
                   offset: text.utf8.distance(from: text.startIndex, to: range.lowerBound),
                   quote: String(text[range]), prefix: String(text[span.lowerBound..<range.lowerBound].suffix(16)),
                   suffix: String(text[range.upperBound..<span.upperBound].prefix(16)))
    }

    func validated(_ anchor: TextAnchor) throws -> Range<String.Index> {
        guard anchor.origin == origin, anchor.source == source else { throw TextExtractionError.staleSource }
        let bytes = text.utf8
        guard !anchor.utf8.isEmpty, anchor.utf8.lowerBound >= 0, anchor.utf8.upperBound <= bytes.count,
              let start = bytes.index(bytes.startIndex, offsetBy: anchor.utf8.lowerBound).samePosition(in: text),
              let end = bytes.index(bytes.startIndex, offsetBy: anchor.utf8.upperBound).samePosition(in: text),
              spans.contains(where: { $0.range.lowerBound <= start && end <= $0.range.upperBound }),
              text[start..<end].utf8.elementsEqual(anchor.quote.utf8)
        else { throw TextExtractionError.invalidRange }
        return start..<end
    }
}

extension DocumentText {
    func checkedUnit(_ anchor: TextAnchor) async throws -> TextUnit {
        guard identity == anchor.document, revision == anchor.revision else {
            throw TextExtractionError.invalidDocument
        }
        return try await unit(at: anchor.unit)
    }

    /// Explicit recovery within one revision and unit. Never pick the nearest duplicate.
    public func relocate(_ old: TextAnchor) async throws -> TextAnchor {
        let value = try await checkedUnit(old)
        guard old.origin == value.origin, !old.quote.isEmpty else { throw TextExtractionError.staleSource }
        if old.source == value.source {
            _ = try value.validated(old)
            return old
        }
        var unique: TextAnchor?
        var contextual: TextAnchor?
        var multiple = false
        for (span, _) in value.spans {
            var cursor = span.lowerBound
            let text = value.text
            while cursor < span.upperBound {
                try Task.checkCancellation()
                guard let match = text.range(of: old.quote, options: .literal, range: cursor..<span.upperBound)
                else { break }
                guard let first = match.lowerBound.samePosition(in: text) else {
                    cursor = text.index(after: cursor)
                    continue
                }
                cursor = text.index(after: first)
                guard match.upperBound.samePosition(in: text) != nil,
                      text[match].utf8.elementsEqual(old.quote.utf8) else { continue }
                let candidate = value.anchor(document: identity, revision: revision, unit: old.unit,
                                             span: span, range: match)
                if unique != nil { multiple = true }
                unique = candidate
                if (!old.prefix.isEmpty || !old.suffix.isEmpty) &&
                    candidate.prefix.utf8.elementsEqual(old.prefix.utf8) &&
                    candidate.suffix.utf8.elementsEqual(old.suffix.utf8) {
                    guard contextual == nil else { throw TextExtractionError.ambiguousQuote }
                    contextual = candidate
                }
            }
        }
        guard let unique else { throw TextExtractionError.staleSource }
        if !multiple { return unique }
        guard let contextual else { throw TextExtractionError.ambiguousQuote }
        return contextual
    }
}
