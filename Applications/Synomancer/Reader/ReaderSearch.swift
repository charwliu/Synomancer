import Foundation
import NaturalLanguage
import Observation

struct ReaderSearchDocument: Sendable {
    let bookID: String
    let fingerprint: String
    let format: ReaderFormat
    var generation = 0
    var textVersion: Int?
    var languagePreferences: [String] = []

    // Advance the affected formats when passage boundaries or normalization change.
    var key: String {
        let languages = languagePreferences.isEmpty ? "" : "@\(languagePreferences.joined(separator: ","))"
        return "\(textVersion ?? (format == .pdf ? 3 : 2))\(languages):\(keySuffix)"
    }
    var matchingVersions: String { "*:\(keySuffix)" }

    private var keySuffix: String {
        let source = "\(format.rawValue):\(bookID):\(fingerprint)"
        return generation == 0 ? source : "\(source):\(generation)"
    }
}

struct ReaderSearchPassage: Sendable {
    let text: String
    var layoutRemovals: [Range<Int>] = []
    var pdfGeometry: ReaderPDFSearchGeometry? = nil
}

struct ReaderPDFSearchGeometry: Codable, Sendable {
    struct Span: Codable, Sendable {
        let local: Range<Int>
        let page: Range<Int>
        let followsInterleaving: Bool
    }

    var spans: [Span] = []
    var breaks: [Int] = []
}

struct ReaderPDFSearchFragment: Sendable {
    let range: Range<Int>
    let text: String
}

struct ReaderSearchHit: Identifiable, Sendable {
    struct ID: Hashable {
        let unit: Int
        let passage: Int
        let offset: Int
    }

    let unit: Int
    let passage: Int
    let range: NSRange
    let match: String
    let excerpt: String
    var excerptRange: NSRange? = nil
    var normalizedMatch: String? = nil
    var pdfFragments: [ReaderPDFSearchFragment] = []

    var id: ID { .init(unit: unit, passage: passage, offset: range.location) }
}

// Keep one jump target per page even after the preview list reaches its limit.
struct ReaderPDFMatchSummary<Key: Hashable & Sendable, Hit: Sendable>: Sendable {
    private(set) var counts: [Key: Int] = [:]
    private(set) var first: [Key: Hit] = [:]

    mutating func record(_ hit: Hit, on page: Key) {
        counts[page, default: 0] += 1
        if first[page] == nil { first[page] = hit }
    }
}

struct ReaderSearchOptions: Sendable {
    var caseSensitiveQuery: String?
    var wholeWords = false

    // Tokenize the entire passage. Restricting enumeration to the match would
    // turn a prefix (such as "book" in "bookcase") into a standalone word.
    static func wordInteriors(in text: NSString) -> IndexSet {
        var interiors = IndexSet()
        text.enumerateSubstrings(in: NSRange(location: 0, length: text.length),
                                 options: [.byWords, .substringNotRequired]) { _, word, _, _ in
            if word.length > 1 { interiors.insert(integersIn: (word.location + 1)..<NSMaxRange(word)) }
        }
        return interiors
    }
}

enum ReaderSearchText {
    private static let foldingLocale = Locale(identifier: "en_US_POSIX")

    static func normalize(_ value: String) -> String {
        normalize(value, removingLayout: [])
    }

    static func normalize(_ value: String, removingLayout layout: [Range<Int>]) -> String {
        transform(value, removingLayout: layout, recordingOffsets: false).text
    }

    static func hits(in original: String, normalizedQuery: String, unit: Int, passage: Int,
                     limit: Int, removingLayout layout: [Range<Int>] = [],
                     pdfGeometry: ReaderPDFSearchGeometry? = nil,
                     options: ReaderSearchOptions = .init(),
                     including: (ReaderSearchHit) -> Bool = { _ in true }) -> [ReaderSearchHit] {
        guard !normalizedQuery.isEmpty, limit > 0 else { return [] }
        let needle = options.caseSensitiveQuery.map {
            transform($0, removingLayout: [], recordingOffsets: false, matchCase: true).text
        } ?? normalizedQuery
        guard !needle.isEmpty else { return [] }
        let index = transform(original, removingLayout: layout, recordingOffsets: true,
                              matchCase: options.caseSensitiveQuery != nil)
        let text = index.text as NSString
        let original = original as NSString
        var cursor = 0
        var hits: [ReaderSearchHit] = []
        let interiors = options.wholeWords ? ReaderSearchOptions.wordInteriors(in: text) : IndexSet()
        var previous: NSRange?
        while cursor < text.length && hits.count < limit {
            let next = text.range(of: needle, options: .literal,
                                  range: NSRange(location: cursor, length: text.length - cursor))
            guard next.location != NSNotFound else { break }
            let start = index.offsets[next.location].location
            let end = NSMaxRange(index.offsets[NSMaxRange(next) - 1])
            let sourceRange = NSRange(location: start, length: end - start)
            defer { cursor = NSMaxRange(next) }
            guard sourceRange != previous else { continue }
            if interiors.contains(next.location) || interiors.contains(NSMaxRange(next)) { continue }
            previous = sourceRange
            if pdfGeometry?.breaks.contains(where: { start < $0 && $0 < end }) == true { continue }
            let fragments: [ReaderPDFSearchFragment]
            if let spans = pdfGeometry?.spans, !spans.isEmpty {
                let matching = spans.filter { $0.local.overlaps(start..<end) }
                // Hits within uninterrupted source text are already in the page's main passage.
                guard matching.dropFirst().contains(where: \.followsInterleaving) else { continue }
                fragments = matching.map { span in
                    let local = span.local.clamped(to: start..<end)
                    let sourceStart = span.page.lowerBound + local.lowerBound - span.local.lowerBound
                    return ReaderPDFSearchFragment(range: sourceStart..<(sourceStart + local.count),
                                                   text: original.substring(with: NSRange(local)))
                }
            } else {
                fragments = []
            }
            let snippet = preview(original, around: sourceRange, removingLayout: layout)
            let hit = ReaderSearchHit(unit: unit, passage: passage, range: sourceRange,
                                      match: original.substring(with: sourceRange),
                                      excerpt: snippet.text, excerptRange: snippet.range,
                                      normalizedMatch: layout.contains { $0.overlaps(start..<end) } ? normalizedQuery : nil,
                                      pdfFragments: fragments)
            if including(hit) { hits.append(hit) }
        }
        return hits
    }

    static func quotedFTS(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    static func preview(_ text: NSString, around match: NSRange,
                        removingLayout layout: [Range<Int>] = []) -> (text: String, range: NSRange) {
        let start = max(0, match.location - 46)
        let end = min(text.length, NSMaxRange(match) + 62)
        let range = text.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
        let snippet = NSMutableString(string: text.substring(with: range))
        var local = NSRange(location: match.location - range.location, length: match.length)
        for removed in layout.reversed() {
            let clipped = NSIntersectionRange(range, NSRange(removed))
            if clipped.length > 0 {
                local.location -= NSIntersectionRange(NSRange(location: 0, length: match.location), clipped).length
                local.length -= NSIntersectionRange(match, clipped).length
                snippet.deleteCharacters(in: NSRange(location: clipped.location - range.location, length: clipped.length))
            }
        }
        func compact(_ value: String) -> String {
            value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let prefix = range.location > 0 ? "…" : ""
        let body = prefix + compact(snippet as String) + (NSMaxRange(range) < text.length ? "…" : "")
        let endOffset = prefix.utf16.count + compact(snippet.substring(to: NSMaxRange(local))).utf16.count
        let length = compact(snippet.substring(with: local)).utf16.count
        return (body, NSRange(location: endOffset - length, length: length))
    }

    private static func transform(_ value: String, removingLayout layout: [Range<Int>],
                                  recordingOffsets: Bool, matchCase: Bool = false) -> (text: String, offsets: [NSRange]) {
        var result = ""
        result.reserveCapacity(value.utf8.count)
        var offsets: [NSRange] = []
        if recordingOffsets { offsets.reserveCapacity(value.utf16.count) }
        var position = 0
        var whitespace: NSRange?
        var removal = layout.startIndex
        for character in value {
            let length = character.utf16.count
            let source = NSRange(location: position, length: length)
            position += length
            while removal < layout.endIndex, layout[removal].upperBound <= source.location { removal += 1 }
            if removal < layout.endIndex, layout[removal].lowerBound <= source.location,
               position <= layout[removal].upperBound { continue }
            if character.isWhitespace || character == "\0" {
                if let previous = whitespace { whitespace = NSUnionRange(previous, source) }
                else if !result.isEmpty { whitespace = source }
                continue
            }
            if let whitespace {
                result.append(" ")
                if recordingOffsets { offsets.append(whitespace) }
            }
            whitespace = nil
            if let ascii = character.asciiValue {
                let lowered = !matchCase && (65...90).contains(ascii) ? ascii + 32 : ascii
                result.unicodeScalars.append(Unicode.Scalar(lowered))
                if recordingOffsets { offsets.append(source) }
            } else {
                let piece = String(character).folding(options: matchCase ? [.diacriticInsensitive] : [.caseInsensitive, .diacriticInsensitive],
                                                      locale: foldingLocale).precomposedStringWithCanonicalMapping
                result.append(piece)
                if recordingOffsets {
                    offsets.append(contentsOf: repeatElement(source, count: piece.utf16.count))
                }
            }
        }
        return (result, offsets)
    }
}

enum ReaderAIBookSearch {
    static let maximumPassages = 4
    static let passageCharacters = 1_400

    enum Failure: LocalizedError {
        case unavailable, preparing(indexed: Int, total: Int), noMatches

        var errorDescription: String? {
            switch self {
            case .unavailable:
                String(appLocalized: "Book search is unavailable for this version.")
            case .preparing(let indexed, let total):
                String(appLocalized: "Preparing book search (\(indexed) of \(total) pages or sections).")
            case .noMatches:
                String(appLocalized: "No passages matched. Try a more specific word or phrase from the book.")
            }
        }
    }

    private static let questionWords: Set<String> = [
        "about", "according", "an", "and", "are", "as", "at", "be", "book", "by", "can", "chapter", "chapters",
        "compare", "could", "describe", "discuss", "do", "does", "find", "for", "from", "has", "have", "how",
        "in", "into", "is", "it", "its", "mean", "of", "on", "or", "page", "pages", "say", "section", "show", "summarize",
        "tell", "that", "the", "their", "there", "this", "through", "to", "was", "were", "what", "when", "where",
        "which", "who", "why", "will", "with", "would", "you", "作者", "什么", "哪些", "哪一", "如何", "哪里",
        "书中", "这本", "这一", "章节", "比较", "总结", "解释", "提到", "告诉", "讨论",
    ]

    static func terms(in question: String) -> [String] {
        let text = String(question.prefix(1_024))
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var terms: [String] = []
        var seen: Set<String> = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let term = ReaderSearchText.normalize(String(text[range]))
            if (2...80).contains(term.count), !questionWords.contains(term),
               term.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains), seen.insert(term).inserted {
                terms.append(term)
            }
            return terms.count < 12
        }
        return terms
    }

    static func hits(for question: String, in document: ReaderSearchDocument, library: ReaderLibrary,
                     recognizedPDFText: [Int: [String]] = [:]) async throws -> [ReaderSearchHit] {
        struct Candidate {
            let hit: ReaderSearchHit
            var score: Int
        }
        struct PassageKey: Hashable {
            let index: Int
            var ocr = false
        }
        var byPassage: [Int: [PassageKey: Candidate]] = [:]
        let terms = terms(in: question)
        for term in terms {
            try Task.checkCancellation()
            let matches = try await library.searchIndexedText(term, in: document, unit: nil, limit: 80, firstInPassage: true)
            for hit in matches {
                let key = PassageKey(index: hit.passage)
                if byPassage[hit.unit]?[key] != nil {
                    byPassage[hit.unit]?[key]?.score += 1
                } else {
                    byPassage[hit.unit, default: [:]][key] = Candidate(hit: hit, score: 1)
                }
            }
        }
        if document.format == .pdf {
            // Passage zero is the native text of the page. OCR passages live only in this request.
            for (unit, texts) in recognizedPDFText {
                try Task.checkCancellation()
                for (offset, text) in texts.enumerated() {
                    let normalized = ReaderSearchText.normalize(text)
                    let matching = terms.filter { normalized.contains($0) }
                    guard let term = matching.first,
                          let hit = ReaderSearchText.hits(in: text, normalizedQuery: term, unit: unit, passage: offset + 1,
                                                          limit: 1).first else { continue }
                    byPassage[unit, default: [:]][PassageKey(index: hit.passage, ocr: true)] = Candidate(hit: hit, score: matching.count)
                }
            }
        }
        let ranked = byPassage.values.flatMap(\.values).sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.hit.unit == $1.hit.unit, $0.hit.passage == $1.hit.passage {
                return !$0.hit.pdfFragments.isEmpty && $1.hit.pdfFragments.isEmpty
            }
            return ($0.hit.unit, $0.hit.passage) < ($1.hit.unit, $1.hit.passage)
        }
        var units: Set<Int> = []
        var leaders: [ReaderSearchHit] = []
        var remaining: [ReaderSearchHit] = []
        for candidate in ranked {
            if units.insert(candidate.hit.unit).inserted { leaders.append(candidate.hit) }
            else { remaining.append(candidate.hit) }
        }
        return Array((leaders + remaining).prefix(maximumPassages * 2))
    }
}

@MainActor
@Observable
final class ReaderSearchSession {
    struct Source {
        let document: ReaderSearchDocument
        let unitCount: Int
        let library: ReaderLibrary
        let load: @MainActor (Int) async throws -> [ReaderSearchPassage]

        init(document: ReaderSearchDocument, unitCount: Int, library: ReaderLibrary,
             load: @escaping @MainActor (Int) async throws -> [String]) {
            self.init(document: document, unitCount: unitCount, library: library, mapped: { index in
                try await load(index).map { ReaderSearchPassage(text: $0) }
            })
        }

        private init(document: ReaderSearchDocument, unitCount: Int, library: ReaderLibrary,
                     mapped: @escaping @MainActor (Int) async throws -> [ReaderSearchPassage]) {
            self.document = document
            self.unitCount = unitCount
            self.library = library
            load = mapped
        }

        static func mapped(document: ReaderSearchDocument, unitCount: Int, library: ReaderLibrary,
                           load: @escaping @MainActor (Int) async throws -> [ReaderSearchPassage]) -> Self {
            Self(document: document, unitCount: unitCount, library: library, mapped: load)
        }
    }

    static let resultLimit = 500
    private(set) var matches: [ReaderSearchHit] = []
    private(set) var indexedUnits = 0
    private(set) var unitCount = 0
    private(set) var isWorking = false
    private(set) var wasLimited = false
    private(set) var pdfPages = ReaderPDFMatchSummary<Int, ReaderSearchHit>()
    private(set) var error: String?
    private var query = ""
    private var searchOptions = ReaderSearchOptions()
    private var source: Source?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()

    func open(_ source: Source) {
        stop()
        self.source = source
        unitCount = source.unitCount
        run()
    }

    func search(_ query: String, options: ReaderSearchOptions = .init()) {
        self.query = query
        searchOptions = options
        run()
    }

    func rebuild() { run(rebuilding: true) }

    func clearIndex() { run(rebuilding: true, resume: false) }

    func clearMatches() {
        cancel()
        query = ""
        matches = []
        wasLimited = false
        pdfPages = .init()
    }

    func cancel() {
        generation = UUID()
        task?.cancel()
        task = nil
        isWorking = false
    }

    func stop() {
        cancel()
        source = nil
        query = ""
        indexedUnits = 0
        unitCount = 0
        matches = []
        wasLimited = false
        pdfPages = .init()
        error = nil
    }

    func aiBookHits(for question: String, recognizedPDFText: [Int: [String]] = [:]) async throws -> [ReaderSearchHit] {
        guard let source, source.unitCount > 0 else { throw ReaderAIBookSearch.Failure.unavailable }
        let ticket = generation
        let indexed = try await source.library.indexedSearchUnits(for: source.document)
        try Task.checkCancellation()
        guard ticket == generation else { throw CancellationError() }
        let count = indexed.filter { (0..<source.unitCount).contains($0) }.count
        guard count == source.unitCount else {
            if !isWorking { run() }
            throw ReaderAIBookSearch.Failure.preparing(indexed: count, total: source.unitCount)
        }
        let hits = try await ReaderAIBookSearch.hits(for: question, in: source.document, library: source.library,
                                                    recognizedPDFText: recognizedPDFText)
        try Task.checkCancellation()
        guard ticket == generation else { throw CancellationError() }
        guard !hits.isEmpty else { throw ReaderAIBookSearch.Failure.noMatches }
        return hits
    }

    private func run(rebuilding: Bool = false, resume: Bool = true) {
        cancel()
        guard let source else { return }
        let generation = generation
        let query = ReaderSearchText.normalize(query)
        let options = searchOptions
        matches = []
        error = nil
        wasLimited = false
        pdfPages = .init()
        isWorking = true
        task = Task { [weak self] in
            defer {
                if self?.generation == generation {
                    self?.isWorking = false
                    self?.task = nil
                }
            }
            do {
                let library = source.library
                let document = source.document
                if rebuilding { try await library.clearSearchIndex(for: document) }
                let cached = try await library.indexedSearchUnits(for: document)
                try Task.checkCancellation()
                guard self?.generation == generation else { return }
                self?.indexedUnits = cached.count
                guard resume else { return }
                if !query.isEmpty {
                    let found = try await library.searchIndexedText(query, in: document, unit: nil,
                                                                    limit: Self.resultLimit + 1, options: options)
                    try Task.checkCancellation()
                    self?.include(found)
                }
                for unit in 0..<source.unitCount where !cached.contains(unit) {
                    try Task.checkCancellation()
                    let passages: [ReaderSearchPassage]
                    do { passages = try await source.load(unit) }
                    catch is CancellationError { throw CancellationError() }
                    catch { continue }
                    try Task.checkCancellation()
                    try await library.indexSearchUnit(unit, mappedPassages: passages, in: document)
                    try Task.checkCancellation()
                    self?.indexedUnits += 1
                    if !query.isEmpty {
                        let found = try await library.searchIndexedText(query, in: document, unit: unit,
                                                                        limit: Self.resultLimit + 1, options: options)
                        try Task.checkCancellation()
                        self?.include(found)
                    }
                }
                let finished = try await library.indexedSearchUnits(for: document)
                try Task.checkCancellation()
                self?.indexedUnits = finished.count
                if document.format == .pdf, self?.wasLimited == true {
                    let pages = try await library.pdfSearchPages(query, in: document, options: options)
                    try Task.checkCancellation()
                    guard self?.generation == generation else { return }
                    self?.pdfPages = pages
                }
            } catch is CancellationError {
                return
            } catch {
                if self?.generation == generation { self?.error = error.localizedDescription }
            }
        }
    }

    private func include(_ found: [ReaderSearchHit]) {
        guard !found.isEmpty else { return }
        var seen = Set<ReaderSearchHit.ID>()
        let combined = (matches + found).filter { seen.insert($0.id).inserted }.sorted {
            ($0.unit, $0.passage, $0.range.location) < ($1.unit, $1.passage, $1.range.location)
        }
        wasLimited = wasLimited || combined.count > Self.resultLimit
        matches = Array(combined.prefix(Self.resultLimit))
    }
}
