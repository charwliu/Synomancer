import CryptoKit
import Foundation

struct ReaderAIPDFPageRanges: Codable, Equatable, Sendable {
    let pageID: String
    let ranges: [Range<Int>]

    var isValid: Bool {
        ReaderPDFAnchor.valid(pageID) && (1...128).contains(ranges.count)
            && ranges.allSatisfy { !$0.isEmpty && $0.lowerBound >= 0 && $0.upperBound <= 10_000_000 }
    }
}

struct ReaderAICitationTarget: Codable, Equatable, Sendable {
    enum Anchor: Codable, Equatable, Sendable {
        case pdf(fingerprint: String, pages: [ReaderAIPDFPageRanges])
        case reflow(ReaderLocation)
    }

    let label: String
    let anchor: Anchor
    let digest: String

    init(label: String, anchor: Anchor, text: String) {
        self.label = String(label.prefix(120))
        self.anchor = anchor
        digest = Self.digest(text)
    }

    var isValid: Bool {
        guard !label.isEmpty, label.utf8.count <= 512, ReaderCloudMerge.isFingerprint(digest) else { return false }
        switch anchor {
        case .pdf(let fingerprint, let pages):
            return ReaderCloudMerge.isFingerprint(fingerprint) && (1...16).contains(pages.count)
                && pages.allSatisfy(\.isValid) && Set(pages.map(\.pageID)).count == pages.count
        case .reflow(let location):
            return location.publicationRevision.map(ReaderCloudMerge.isFingerprint) == true
                && location.selector.map { !$0.isEmpty && $0.utf8.count <= 8192 } == true
                && location.quote.map { !$0.isEmpty && $0.utf8.count <= 24_576 } == true
        }
    }

    func matches(_ text: String) -> Bool { digest == Self.digest(text) }

    func reflowRange(in chapter: ReaderEPUBChapter, revision: String) -> Range<Int>? {
        guard case .reflow(let location) = anchor,
              location.publicationRevision == revision, location.resource == chapter.reference.path,
              let range = ReaderEPUBAnchor.resolve(location, in: chapter, revision: revision), !range.isEmpty,
              matches((chapter.text.string as NSString).substring(with: NSRange(range))) else { return nil }
        return range
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(ReaderEPUBAnchor.normalize(text).utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct ReaderAITextPassage: Equatable {
    let text: String
    var citation: ReaderAICitationTarget? = nil
}

struct ReaderAICurrentText {
    struct Scope: Codable, Equatable, Sendable {
        let label: String
        let isPartial: Bool

        var isValid: Bool { !label.isEmpty && label.utf8.count <= 512 }
    }

    static let maximumCharacters = 6_000
    let scope: Scope
    let passage: ReaderAITextPassage

    init(label: String, isPartial: Bool, passage: ReaderAITextPassage) {
        scope = Scope(label: String(label.prefix(120)), isPartial: isPartial)
        self.passage = passage
    }

    static func reflow(in chapter: ReaderEPUBChapter, within section: Range<Int>, at offset: Int,
                       revision: String, spineID: String, sectionCount: Int, label: String) -> Self? {
        let source = chapter.text.string as NSString
        guard !section.isEmpty, section.lowerBound >= 0, section.upperBound <= source.length else { return nil }
        let focus = min(max(offset, section.lowerBound), section.upperBound - 1)
        var lower = section.lowerBound
        var upper = section.upperBound
        if section.count > maximumCharacters {
            lower = max(lower, min(focus - maximumCharacters / 3, upper - maximumCharacters))
            upper = lower + maximumCharacters
            // Move a cut inward if it lands inside a composed character.
            let first = source.rangeOfComposedCharacterSequence(at: lower)
            if first.location != lower { lower = NSMaxRange(first) }
            if upper < section.upperBound { upper = source.rangeOfComposedCharacterSequence(at: upper).location }
            guard lower < upper else { return nil }
            if let start = chapter.text.paragraphs.first(where: { $0.lowerBound >= lower && $0.lowerBound <= focus }) {
                lower = start.lowerBound
            }
            if let end = chapter.text.paragraphs.last(where: { $0.upperBound <= upper && $0.upperBound > focus }) {
                upper = end.upperBound
            }
        }
        let range = chapter.expandingFormulas(in: lower..<upper).clamped(to: section)
        let text = source.substring(with: NSRange(range))
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.count <= maximumCharacters else { return nil }
        let target = ReaderEPUBAnchor.location(in: chapter, range: range, revision: revision, spineID: spineID,
                                                sectionCount: sectionCount).map { location in
            ReaderAICitationTarget(label: label, anchor: .reflow(location), text: text)
        }
        let citation = target.flatMap { $0.isValid && $0.reflowRange(in: chapter, revision: revision) == range ? $0 : nil }
        return Self(label: label, isPartial: range != section, passage: .init(text: text, citation: citation))
    }
}

/// An unsupported response marker never becomes a navigation action.
struct ReaderAICitationReview: Codable, Equatable, Sendable {
    static let marker = "[[S1]]"
    private static let references = try! NSRegularExpression(pattern: #"\[\[S[0-9]{1,5}\]\]"#)
    private static let precedingQuote = try! NSRegularExpression(pattern: #"(?:“([^”\n]+)”|「([^」\n]+)」|『([^』\n]+)』|"([^"\n]+)")\s*[.!?。！？]?\s*$"#)

    let verified: ReaderAICitationTarget?
    let hasUnsupportedText: Bool
    let hasMismatchedQuote: Bool

    init(document: ReaderMarkdownDocument, passage: ReaderAITextPassage?) {
        let text = document.text as NSString
        var supported = false
        var unsupported = false
        var mismatch = false
        for block in document.blocks where !block.range.isEmpty {
            switch block.kind {
            case .header, .codeBlock: continue
            default: break
            }
            let references = Self.references.matches(in: document.text, range: NSRange(block.range)).filter { match in
                block.runs.contains {
                    $0.range.lowerBound <= match.range.location && $0.range.upperBound >= NSMaxRange(match.range)
                        && !$0.style.contains(.code) && $0.link == nil && $0.formula == nil
                }
            }
            if references.isEmpty { unsupported = true }
            for reference in references {
                guard text.substring(with: reference.range) == Self.marker, let passage,
                      let target = passage.citation, target.isValid, target.matches(passage.text) else {
                    unsupported = true
                    continue
                }
                let prefix = text.substring(with: NSRange(block.range.lowerBound..<reference.range.location))
                if let quote = Self.quote(in: prefix), !ReaderEPUBAnchor.normalize(passage.text).contains(quote) {
                    mismatch = true
                } else {
                    supported = true
                }
            }
        }
        verified = supported && !mismatch ? passage?.citation : nil
        hasUnsupportedText = unsupported || !supported
        hasMismatchedQuote = mismatch
    }

    func isValid(for markdown: String) -> Bool {
        guard let verified else { return true }
        return !hasMismatchedQuote && verified.isValid && markdown.contains(Self.marker)
    }

    private static func quote(in prefix: String) -> String? {
        let text = prefix as NSString
        guard let match = precedingQuote.firstMatch(in: prefix, range: NSRange(location: 0, length: text.length)) else { return nil }
        for group in 1..<match.numberOfRanges {
            let range = match.range(at: group)
            if range.location != NSNotFound {
                let quote = ReaderEPUBAnchor.normalize(text.substring(with: range))
                return quote.isEmpty ? nil : quote
            }
        }
        return nil
    }
}
