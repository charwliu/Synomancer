import Foundation

enum ReaderEPUBAnchor {
    private static let fullLimit = 4096
    private static let legacyLimit = 768
    private static let checksumBase: UInt32 = 16_777_619

    static func location(in chapter: ReaderEPUBChapter, range: Range<Int>, revision: String, spineID: String,
                         sectionCount: Int, reachedEnd: Bool = false) -> ReaderLocation? {
        let range = chapter.expandingFormulas(in: range)
        guard let selector = chapter.selector(for: range) else { return nil }
        let text = chapter.text.string as NSString
        let length = text.length
        let offset = range.lowerBound
        let progress = length == 0 ? 0 : Double(offset) / Double(length)
        var result = ReaderLocation(selector: selector, resource: chapter.reference.path, spineID: spineID,
                                    selectorVersion: 1, publicationRevision: revision)
        result.kf8Source = chapter.sourceRange(for: range, spineID: spineID)
        if range.isEmpty {
            let end = min(length, offset + min(1024, length - offset))
            result.quote = slice(normalize(text.substring(with: NSRange(offset..<end))) as NSString, 0..<200)
            result.progression = reachedEnd ? 1 : (Double(chapter.spineIndex) + progress) / Double(max(1, sectionCount))
            result.sectionProgression = progress
            result.reachedPublicationEnd = reachedEnd
        } else {
            guard setQuote(text.substring(with: NSRange(range)), on: &result) else { return nil }
            result.prefix = slice(text, max(0, offset - 72)..<offset)
            result.suffix = slice(text, range.upperBound..<min(length, range.upperBound + 72))
        }
        return result
    }

    @discardableResult
    static func setQuote(_ value: String, on location: inout ReaderLocation) -> Bool {
        let quote = normalize(value)
        let units = quote.utf16.count
        guard units > 0 else { return false }
        location.quote = slice(quote as NSString, 0..<fullLimit)
        if units > fullLimit || units == legacyLimit {
            location.quoteExtent = .init(length: units, tail: slice(quote as NSString, max(0, units - 96)..<units),
                                         checksum: checksum(quote.utf16))
        }
        return true
    }

    static func resolve(_ anchor: ReaderLocation, in chapter: ReaderEPUBChapter, revision: String,
                        requiringExactAnchor: Bool = false) -> Range<Int>? {
        guard anchor.epubRangeEnd == nil else { return nil }
        let original = anchor.publicationRevision == nil || anchor.publicationRevision == revision
        let quote = normalize(anchor.quote ?? "")
        let text = chapter.text.string as NSString
        if original {
            let structural: Range<Int>?
            if let source = anchor.kf8Source {
                structural = anchor.publicationRevision == revision
                    ? chapter.logicalRange(for: source, spineID: anchor.spineID) : nil
            } else if anchor.selectorVersion ?? 1 == 1, let selector = anchor.selector {
                structural = chapter.logicalRange(for: selector)
            } else {
                structural = nil
            }
            if let structural, verifies(structural, in: text, anchor: anchor, quote: quote) { return structural }
        }
        guard !requiringExactAnchor, !quote.isEmpty,
              anchor.quoteExtent != nil || anchor.quote?.utf16.count != legacyLimit else { return nil }
        guard let range = uniqueMatch(quote, in: chapter.text.string, anchor: anchor) else { return nil }
        // A saved viewport is a point. Its quote is a hint for finding that point.
        return anchor.progression != nil || anchor.sectionProgression != nil ? range.lowerBound..<range.lowerBound : range
    }

    private static func verifies(_ range: Range<Int>, in text: NSString, anchor: ReaderLocation, quote: String) -> Bool {
        if quote.isEmpty { return anchor.quoteExtent == nil }
        if range.isEmpty {
            let end = min(text.length, range.lowerBound + max(1024, quote.utf16.count))
            return anchor.quoteExtent == nil && normalize(text.substring(with: NSRange(range.lowerBound..<end))).hasPrefix(quote)
        }
        let match = normalize(text.substring(with: NSRange(range)))
        if let extent = anchor.quoteExtent {
            return match.hasPrefix(quote) && match.hasSuffix(extent.tail) && match.utf16.count == extent.length
                && checksum(match.utf16) == extent.checksum
        }
        return match == quote || (quote.utf16.count == legacyLimit && match.hasPrefix(quote))
    }

    static func hasTextContext(_ anchor: ReaderLocation, around range: Range<Int>, in text: NSString) -> Bool {
        let before = normalize(anchor.prefix ?? "")
        let after = normalize(anchor.suffix ?? "")
        if !before.isEmpty {
            let start = max(0, range.lowerBound - max(1024, before.utf16.count))
            if !normalize(slice(text, start..<range.lowerBound)).hasSuffix(before) { return false }
        }
        if !after.isEmpty {
            let end = range.upperBound + min(text.length - range.upperBound, max(1024, after.utf16.count))
            if !normalize(slice(text, range.upperBound..<end)).hasPrefix(after) { return false }
        }
        return true
    }

    static func uniqueMatch(_ quote: String, in text: String, anchor: ReaderLocation,
                            accepting: (Range<Int>) -> Bool = { _ in true }) -> Range<Int>? {
        let canonical = MappedQuote(text)
        let searchable = canonical.string as NSString
        let length = anchor.quoteExtent?.length ?? quote.utf16.count
        guard length >= quote.utf16.count, length <= searchable.length else { return nil }
        let before = normalize(anchor.prefix ?? "") as NSString
        let after = normalize(anchor.suffix ?? "") as NSString
        let tail = (anchor.quoteExtent?.tail ?? "") as NSString
        guard tail.length <= length, anchor.quoteExtent == nil || tail.length > 0 else { return nil }
        var cursor = 0
        var result: Range<Int>?
        var rolling: (start: Int, sum: UInt32)?
        let leading = anchor.quoteExtent == nil ? 0 : power(checksumBase, exponent: length - 1)
        while cursor < searchable.length, !Task.isCancelled {
            let found = searchable.range(of: quote, options: .literal, range: NSRange(cursor..<searchable.length))
            guard found.location != NSNotFound, found.location <= searchable.length - length else { break }
            let start = found.location
            let end = start + length
            cursor = start + 1
            let contextEnd = start > 0 && searchable.character(at: start - 1) == 32 ? start - 1 : start
            let contextStart = end < searchable.length && searchable.character(at: end) == 32 ? end + 1 : end
            guard before.length <= contextEnd, after.length <= searchable.length - contextStart,
                  same(before, at: contextEnd - before.length, in: searchable),
                  same(after, at: contextStart, in: searchable),
                  same(tail, at: end - tail.length, in: searchable) else { continue }
            if let extent = anchor.quoteExtent {
                var sum: UInt32 = 0
                if let previous = rolling, start - previous.start < length {
                    sum = previous.sum
                    for i in previous.start..<start {
                        sum = (sum &- (UInt32(searchable.character(at: i)) &* leading)) &* checksumBase
                            &+ UInt32(searchable.character(at: i + length))
                    }
                } else {
                    for i in start..<end { sum = sum &* checksumBase &+ UInt32(searchable.character(at: i)) }
                }
                rolling = (start, sum)
                if sum != extent.checksum { continue }
            }
            guard let range = canonical.originalRange(start..<end), accepting(range) else { continue }
            guard result == nil else { return nil }
            result = range
        }
        return result
    }

    private static func same(_ needle: NSString, at start: Int, in text: NSString) -> Bool {
        needle.length == 0 || text.substring(with: NSRange(location: start, length: needle.length)) == needle as String
    }

    private static func power(_ value: UInt32, exponent: Int) -> UInt32 {
        var remaining = exponent
        var multiplier = value
        var result: UInt32 = 1
        while remaining > 0 {
            if !remaining.isMultiple(of: 2) { result = result &* multiplier }
            multiplier = multiplier &* multiplier
            remaining /= 2
        }
        return result
    }

    private static func checksum(_ units: String.UTF16View) -> UInt32 {
        units.reduce(0) { $0 &* checksumBase &+ UInt32($1) }
    }

    static func normalize(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.split(whereSeparator: isWhitespace).joined(separator: " ")
    }

    private static func isWhitespace(_ character: Character) -> Bool {
        (character.isWhitespace && character != "\u{0085}") || character == "\u{feff}"
    }

    private static func slice(_ text: NSString, _ range: Range<Int>) -> String {
        var start = min(range.lowerBound, text.length)
        var end = min(range.upperBound, text.length)
        if start < end, (0xdc00...0xdfff).contains(text.character(at: start)) { start += 1 }
        if start < end, (0xd800...0xdbff).contains(text.character(at: end - 1)) { end -= 1 }
        return text.substring(with: NSRange(start..<end))
    }

    private struct MappedQuote {
        private struct Span {
            var logical: Range<Int>
            var original: Range<Int>
        }

        let string: String
        private let spans: [Span]

        init(_ source: String) {
            var text = ""
            var spans: [Span] = []
            var position = 0
            var normalizedPosition = 0
            var whitespace: Range<Int>?
            func append(_ value: String, from range: Range<Int>) {
                let length = value.utf16.count
                let end = normalizedPosition + length
                if let last = spans.indices.last, length == range.count, spans[last].logical.count == spans[last].original.count {
                    spans[last].logical = spans[last].logical.lowerBound..<end
                    spans[last].original = spans[last].original.lowerBound..<range.upperBound
                } else {
                    spans.append(Span(logical: normalizedPosition..<end, original: range))
                }
                text += value
                normalizedPosition = end
            }
            for character in source {
                let end = position + character.utf16.count
                if ReaderEPUBAnchor.isWhitespace(character) {
                    whitespace = (whitespace?.lowerBound ?? position)..<end
                } else {
                    if let space = whitespace { append(" ", from: space) }
                    whitespace = nil
                    append(String(character).precomposedStringWithCanonicalMapping, from: position..<end)
                }
                position = end
            }
            if let space = whitespace { append(" ", from: space) }
            self.string = text
            self.spans = spans
        }

        func originalRange(_ range: Range<Int>) -> Range<Int>? {
            guard let first = span(at: range.lowerBound), let last = span(at: range.upperBound - 1) else { return nil }
            let start = first.logical.count == first.original.count
                ? first.original.lowerBound + range.lowerBound - first.logical.lowerBound : first.original.lowerBound
            let end = last.logical.count == last.original.count
                ? last.original.lowerBound + range.upperBound - last.logical.lowerBound : last.original.upperBound
            return start..<end
        }

        private func span(at offset: Int) -> Span? {
            var start = 0
            var end = spans.count
            while start < end {
                let middle = start + (end - start) / 2
                if spans[middle].logical.upperBound <= offset { start = middle + 1 }
                else { end = middle }
            }
            return spans.indices.contains(start) && spans[start].logical.contains(offset) ? spans[start] : nil
        }
    }
}
