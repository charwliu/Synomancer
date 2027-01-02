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

struct ReaderAIPDFOCRPageRegions: Codable, Equatable, Sendable {
    let pageID: String
    let regions: [CGRect]

    var isValid: Bool {
        ReaderPDFAnchor.valid(pageID) && (1...ReaderAICitationTarget.maximumOCRRegions).contains(regions.count)
            && regions.allSatisfy { !$0.isEmpty && [$0.minX, $0.minY, $0.maxX, $0.maxY].allSatisfy(\.isFinite) }
    }
}

struct ReaderAICitationTarget: Codable, Equatable, Sendable {
    static let maximumPDFPages = 16
    static let maximumOCRRegions = 64

    enum Anchor: Codable, Equatable, Sendable {
        case pdf(fingerprint: String, pages: [ReaderAIPDFPageRanges])
        case pdfOCR(fingerprint: String, pageID: String, regions: [CGRect])
        case pdfPosition(fingerprint: String, pageID: String, rect: CGRect?)
        case reflow(ReaderLocation)
        case web(ReaderLocation)
        case note(ReaderAINoteAnchor)
    }

    let label: String
    let anchor: Anchor
    let digest: String
    // Keep the first page in the existing anchor so older readers can still open it.
    private(set) var ocrContinuation: [ReaderAIPDFOCRPageRegions]?

    init(label: String, anchor: Anchor, text: String, ocrContinuation: [ReaderAIPDFOCRPageRegions]? = nil) {
        self.label = String(label.prefix(120))
        self.anchor = anchor
        digest = Self.digest(text)
        self.ocrContinuation = ocrContinuation
    }

    func matchesAcrossOCRVersions(_ other: Self) -> Bool {
        guard ocrContinuation == nil || other.ocrContinuation == nil else { return self == other }
        return withoutOCRContinuation == other.withoutOCRContinuation
    }

    var withoutOCRContinuation: Self {
        var target = self
        target.ocrContinuation = nil
        return target
    }

    var ocrPages: [ReaderAIPDFOCRPageRegions]? {
        guard case .pdfOCR(_, let pageID, let regions) = anchor else { return nil }
        return [ReaderAIPDFOCRPageRegions(pageID: pageID, regions: regions)] + (ocrContinuation ?? [])
    }

    var isValid: Bool {
        guard !label.isEmpty, label.utf8.count <= 512, ReaderCloudMerge.isFingerprint(digest) else { return false }
        if ocrContinuation != nil {
            guard case .pdfOCR = anchor else { return false }
        }
        switch anchor {
        case .pdf(let fingerprint, let pages):
            return ReaderCloudMerge.isFingerprint(fingerprint) && (1...Self.maximumPDFPages).contains(pages.count)
                && pages.allSatisfy(\.isValid) && Set(pages.map(\.pageID)).count == pages.count
        case .pdfOCR(let fingerprint, _, _):
            guard let pages = ocrPages else { return false }
            return ReaderCloudMerge.isFingerprint(fingerprint) && (1...Self.maximumPDFPages).contains(pages.count)
                && pages.allSatisfy(\.isValid) && Set(pages.map(\.pageID)).count == pages.count
        case .pdfPosition(let fingerprint, let pageID, let rect):
            return ReaderCloudMerge.isFingerprint(fingerprint) && ReaderPDFAnchor.valid(pageID) && matches("")
                && (rect.map { !$0.isEmpty && [$0.minX, $0.minY, $0.maxX, $0.maxY].allSatisfy(\.isFinite) } ?? true)
        case .reflow(let location):
            return location.publicationRevision.map(ReaderCloudMerge.isFingerprint) == true
                && location.selector.map { !$0.isEmpty && $0.utf8.count <= 8192 } == true
                && location.quote.map { !$0.isEmpty && $0.utf8.count <= 24_576 } == true
        case .web(let location):
            return location.publicationRevision.map(ReaderCloudMerge.isFingerprint) == true
                && location.selectorVersion == 1 && location.epubRangeEnd == nil && location.kf8Source == nil
                && location.resource.map { !$0.isEmpty && $0.utf8.count <= 8192 } == true
                && location.selector.map { $0.hasPrefix("epubcfi(") && $0.utf8.count <= 8192 } == true
                && location.quote.map { !$0.isEmpty && $0.utf8.count <= 24_576 } == true
        case .note(let anchor):
            return anchor.isValid
        }
    }

    func belongs(to source: ReaderAIConversationSource) -> Bool {
        switch (anchor, source) {
        case (.note(let anchor), .note(let id)): anchor.noteID == id
        case (.pdf, .book), (.pdfOCR, .book), (.pdfPosition, .book), (.reflow, .book), (.web, .book): true
        default: false
        }
    }

    func matches(_ text: String) -> Bool { digest == Self.digest(text) }

    var reflowLocation: ReaderLocation? {
        switch anchor {
        case .reflow(let location), .web(let location): location
        default: nil
        }
    }

    func reflowRange(in chapter: EBookChapter, revision: String, requiringExactAnchor: Bool = false,
                     spineID: String? = nil) -> Range<Int>? {
        guard let location = reflowLocation,
              location.publicationRevision == revision, location.resource == chapter.reference.path else { return nil }
        let legacy = if case .web = anchor { true } else { false }
        if legacy {
            guard isValid, let spineID, location.spineID == nil || location.spineID == spineID else { return nil }
        }
        guard let range = EBookAnchor.resolve(location, in: chapter, revision: revision,
                                                   requiringExactAnchor: requiringExactAnchor || legacy),
              !range.isEmpty else { return nil }
        let text = chapter.text.string as NSString
        let matchesSource = matches(text.substring(with: NSRange(range)))
            || (!legacy && chapter.extractedText(in: range).map(matches) == true)
        guard matchesSource,
              !legacy || EBookAnchor.hasTextContext(location, around: range, in: text) else { return nil }
        return range
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(EBookAnchor.normalize(text).utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct ReaderAITextPassage: Codable, Equatable, Sendable {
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

    static func boundedRange(in source: NSString, within section: Range<Int>, at offset: Int, limit: Int) -> Range<Int>? {
        guard limit > 0, !section.isEmpty, section.lowerBound >= 0, section.upperBound <= source.length else { return nil }
        guard section.count > limit else { return section }
        let focus = min(max(offset, section.lowerBound), section.upperBound - 1)
        var lower = max(section.lowerBound, min(focus - limit / 3, section.upperBound - limit))
        var upper = lower + limit
        // Move a cut inward if it lands inside a composed character.
        let first = source.rangeOfComposedCharacterSequence(at: lower)
        if first.location != lower { lower = NSMaxRange(first) }
        if upper < section.upperBound { upper = source.rangeOfComposedCharacterSequence(at: upper).location }
        return lower < upper ? lower..<upper : nil
    }

    static func reflow(in chapter: EBookChapter, within section: Range<Int>, at offset: Int,
                       revision: String, spineID: String, sectionCount: Int, label: String,
                       limit: Int = maximumCharacters) -> Self? {
        let source = chapter.text.string as NSString
        guard let window = boundedRange(in: source, within: section, at: offset, limit: limit) else { return nil }
        let focus = min(max(offset, section.lowerBound), section.upperBound - 1)
        var lower = window.lowerBound
        var upper = window.upperBound
        if window != section {
            if let start = chapter.text.paragraphs.first(where: { $0.lowerBound >= lower && $0.lowerBound <= focus }) {
                lower = start.lowerBound
            }
            if let end = chapter.text.paragraphs.last(where: { $0.upperBound <= upper && $0.upperBound > focus }) {
                upper = end.upperBound
            }
        }
        let range = chapter.expandingFormulas(in: lower..<upper).clamped(to: section)
        guard let text = chapter.extractedText(in: range),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.count <= limit else { return nil }
        let target = EBookAnchor.location(in: chapter, range: range, revision: revision, spineID: spineID,
                                                sectionCount: sectionCount).map { location in
            ReaderAICitationTarget(label: label, anchor: .reflow(location), text: text)
        }
        let citation = target.flatMap { $0.isValid && $0.reflowRange(in: chapter, revision: revision) == range ? $0 : nil }
        return Self(label: label, isPartial: range != section, passage: .init(text: text, citation: citation))
    }
}

/// An unsupported response marker never becomes a navigation action.
struct ReaderAICitationReview: Codable, Equatable, Sendable {
    struct Reference: Codable, Equatable, Identifiable, Sendable {
        let number: Int
        let target: ReaderAICitationTarget
        var id: Int { number }
    }

    static func marker(for number: Int) -> String { "[[S\(number)]]" }

    static func isCitationMarker(_ text: String) -> Bool {
        let range = NSRange(location: 0, length: text.utf16.count)
        return references.firstMatch(in: text, range: range)?.range == range
    }

    static func proseMarkers(in block: ReaderMarkdownDocument.Block, document: ReaderMarkdownDocument) -> [NSTextCheckingResult] {
        switch block.kind {
        case .header, .codeBlock: return []
        default: break
        }
        return references.matches(in: document.text, range: NSRange(block.range)).filter { match in
            block.runs.contains {
                $0.range.lowerBound <= match.range.location && $0.range.upperBound >= NSMaxRange(match.range)
                    && !$0.style.contains(.code) && $0.link == nil && $0.formula == nil
            }
        }
    }

    private static let references = try! NSRegularExpression(pattern: #"\[\[S([0-9]{1,9})\]\]"#)
    private static let maximumReferences = 24
    private static let maximumReferenceNumber = 999_999_999
    private static let precedingQuote = try! NSRegularExpression(pattern: #"(?:“([^”\n]+)”|「([^」\n]+)」|『([^』\n]+)』|"([^"\n]+)")\s*[.!?。！？]?\s*$"#)

    let verified: ReaderAICitationTarget?
    let additional: [Reference]?
    let hasUnsupportedText: Bool
    let hasMismatchedQuote: Bool

    var verifiedReferences: [Reference] {
        (verified.map { [Reference(number: 1, target: $0)] } ?? []) + (additional ?? [])
    }

    init(document: ReaderMarkdownDocument, passage: ReaderAITextPassage?) {
        self.init(document: document, passages: passage.map { [$0] } ?? [])
    }

    init(document: ReaderMarkdownDocument, passages: [ReaderAITextPassage]) {
        let numbered = Dictionary(uniqueKeysWithValues: passages.prefix(Self.maximumReferences).enumerated().map {
            ($0.offset + 1, $0.element)
        })
        self.init(document: document, numberedPassages: numbered)
    }

    init(document: ReaderMarkdownDocument, numberedPassages: [Int: ReaderAITextPassage]) {
        var targets: [Int: ReaderAICitationTarget] = [:]
        var texts: [Int: String] = [:]
        for (number, passage) in numberedPassages where (1...Self.maximumReferenceNumber).contains(number) {
            if let target = passage.citation, target.isValid, target.matches(passage.text) {
                targets[number] = target
                texts[number] = passage.text
            }
        }
        let review = Self.reviewProse(document: document, passages: texts)
        let accepted = review.numbers.compactMap { number in
            targets[number].map { Reference(number: number, target: $0) }
        }
        // Older builds validate the first reference with the aggregate mismatch flag.
        let first = !review.mismatched && accepted.first?.number == 1 ? accepted.first : nil
        verified = first?.target
        let rest = first == nil ? accepted : Array(accepted.dropFirst())
        additional = rest.isEmpty ? nil : rest
        hasUnsupportedText = review.unsupported
        hasMismatchedQuote = review.mismatched
    }

    struct ProseReview: Sendable {
        let numbers: [Int]
        let unsupported: Bool
        let mismatched: Bool
    }

    static func reviewProse(document: ReaderMarkdownDocument, passages: [Int: String]) -> ProseReview {
        let text = document.text as NSString
        let sources = passages.mapValues { EBookAnchor.normalize($0) }
        var supported: Set<Int> = []
        var mismatched: Set<Int> = []
        var unsupported = false
        for block in document.blocks where !block.range.isEmpty {
            switch block.kind {
            case .header, .codeBlock: continue
            default: break
            }
            let references = Self.proseMarkers(in: block, document: document)
            if references.isEmpty { unsupported = true }
            for reference in references {
                guard let number = Int(text.substring(with: reference.range(at: 1))),
                      text.substring(with: reference.range) == Self.marker(for: number),
                      let original = sources[number] else {
                    unsupported = true
                    continue
                }
                let prefix = text.substring(with: NSRange(block.range.lowerBound..<reference.range.location))
                if let quote = Self.quote(in: prefix), !original.contains(quote) {
                    mismatched.insert(number)
                } else {
                    supported.insert(number)
                }
            }
        }
        let valid = supported.subtracting(mismatched)
        let accepted = Array(valid.sorted().prefix(Self.maximumReferences))
        return .init(numbers: accepted, unsupported: unsupported || accepted.isEmpty || valid.count > accepted.count,
                     mismatched: !mismatched.isEmpty)
    }

    func isValid(for markdown: String) -> Bool {
        let citations = verifiedReferences
        let numbers = citations.map(\.number)
        return (verified == nil || !hasMismatchedQuote) && numbers.count <= Self.maximumReferences
            && Set(numbers).count == numbers.count && citations.allSatisfy { reference in
                (1...Self.maximumReferenceNumber).contains(reference.number)
                    && reference.target.isValid && markdown.contains(Self.marker(for: reference.number))
            }
    }

    static func completeQuote(for reference: ReaderAINoteReference, in markdown: String) -> String? {
        let document = ReaderMarkdownDocument(markdown)
        let text = document.text as NSString
        for block in document.blocks {
            for marker in proseMarkers(in: block, document: document) {
                guard text.substring(with: marker.range) == Self.marker(for: reference.number) else { continue }
                let prefix = text.substring(with: NSRange(block.range.lowerBound..<marker.range.location))
                if let quoted = quote(in: prefix), reference.target.matches(quoted) { return quoted }
            }
        }
        return nil
    }

    private static func quote(in prefix: String) -> String? {
        let text = prefix as NSString
        guard let match = precedingQuote.firstMatch(in: prefix, range: NSRange(location: 0, length: text.length)) else { return nil }
        for group in 1..<match.numberOfRanges {
            let range = match.range(at: group)
            if range.location != NSNotFound {
                let quote = EBookAnchor.normalize(text.substring(with: range))
                return quote.isEmpty ? nil : quote
            }
        }
        return nil
    }
}
