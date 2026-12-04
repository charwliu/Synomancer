import Foundation
import Observation

struct ReaderSearchDocument: Sendable {
    let bookID: String
    let fingerprint: String
    let format: ReaderFormat
    var generation = 0
    var textVersion: Int?

    // Advance the affected formats when passage boundaries or normalization change.
    var key: String { "\(textVersion ?? (format == .pdf ? 1 : 2)):\(keySuffix)" }
    var matchingVersions: String { "*:\(keySuffix)" }

    private var keySuffix: String {
        let source = "\(format.rawValue):\(bookID):\(fingerprint)"
        return generation == 0 ? source : "\(source):\(generation)"
    }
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

    var id: ID { .init(unit: unit, passage: passage, offset: range.location) }
}

enum ReaderSearchText {
    private static let foldingLocale = Locale(identifier: "en_US_POSIX")

    static func normalize(_ value: String) -> String {
        transform(value, recordingOffsets: false).text
    }

    static func hits(in original: String, normalizedQuery: String, unit: Int, passage: Int,
                     limit: Int) -> [ReaderSearchHit] {
        guard !normalizedQuery.isEmpty, limit > 0 else { return [] }
        let index = transform(original, recordingOffsets: true)
        let text = index.text as NSString
        let original = original as NSString
        var cursor = 0
        var hits: [ReaderSearchHit] = []
        var previous: NSRange?
        while cursor < text.length && hits.count < limit {
            let next = text.range(of: normalizedQuery, options: .literal,
                                  range: NSRange(location: cursor, length: text.length - cursor))
            guard next.location != NSNotFound else { break }
            let start = index.offsets[next.location].location
            let end = NSMaxRange(index.offsets[NSMaxRange(next) - 1])
            let sourceRange = NSRange(location: start, length: end - start)
            if sourceRange != previous {
                let excerpt = preview(original, around: sourceRange)
                hits.append(.init(unit: unit, passage: passage, range: sourceRange,
                                  match: original.substring(with: sourceRange), excerpt: excerpt))
            }
            previous = sourceRange
            cursor = NSMaxRange(next)
        }
        return hits
    }

    static func quotedFTS(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func preview(_ text: NSString, around match: NSRange) -> String {
        let start = max(0, match.location - 46)
        let end = min(text.length, NSMaxRange(match) + 62)
        let range = text.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
        let body = text.substring(with: range).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (range.location > 0 ? "…" : "") + body + (NSMaxRange(range) < text.length ? "…" : "")
    }

    private static func transform(_ value: String, recordingOffsets: Bool) -> (text: String, offsets: [NSRange]) {
        var result = ""
        result.reserveCapacity(value.utf8.count)
        var offsets: [NSRange] = []
        if recordingOffsets { offsets.reserveCapacity(value.utf16.count) }
        var position = 0
        var whitespace: NSRange?
        for character in value {
            let length = character.utf16.count
            let source = NSRange(location: position, length: length)
            position += length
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
                let lowered = (65...90).contains(ascii) ? ascii + 32 : ascii
                result.unicodeScalars.append(Unicode.Scalar(lowered))
                if recordingOffsets { offsets.append(source) }
            } else {
                let piece = String(character).folding(options: [.caseInsensitive, .diacriticInsensitive],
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

@MainActor
@Observable
final class ReaderSearchSession {
    struct Source {
        let document: ReaderSearchDocument
        let unitCount: Int
        let library: ReaderLibrary
        let load: @MainActor (Int) async throws -> [String]
    }

    static let resultLimit = 500
    private(set) var matches: [ReaderSearchHit] = []
    private(set) var indexedUnits = 0
    private(set) var unitCount = 0
    private(set) var isWorking = false
    private(set) var wasLimited = false
    private(set) var error: String?
    private var query = ""
    private var source: Source?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()

    func open(_ source: Source) {
        stop()
        self.source = source
        unitCount = source.unitCount
        run()
    }

    func search(_ query: String) {
        self.query = query
        run()
    }

    func rebuild() { run(rebuilding: true) }

    func clearIndex() { run(rebuilding: true, resume: false) }

    func clearMatches() {
        cancel()
        query = ""
        matches = []
        wasLimited = false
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
        error = nil
    }

    private func run(rebuilding: Bool = false, resume: Bool = true) {
        cancel()
        guard let source else { return }
        let generation = generation
        let query = ReaderSearchText.normalize(query)
        matches = []
        error = nil
        wasLimited = false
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
                                                                    limit: Self.resultLimit + 1)
                    try Task.checkCancellation()
                    self?.include(found)
                }
                for unit in 0..<source.unitCount where !cached.contains(unit) {
                    try Task.checkCancellation()
                    let passages: [String]
                    do { passages = try await source.load(unit) }
                    catch is CancellationError { throw CancellationError() }
                    catch { continue }
                    try Task.checkCancellation()
                    try await library.indexSearchUnit(unit, passages: passages, in: document)
                    try Task.checkCancellation()
                    self?.indexedUnits += 1
                    if !query.isEmpty {
                        let found = try await library.searchIndexedText(query, in: document, unit: unit,
                                                                        limit: Self.resultLimit + 1)
                        try Task.checkCancellation()
                        self?.include(found)
                    }
                }
                let finished = try await library.indexedSearchUnits(for: document)
                try Task.checkCancellation()
                self?.indexedUnits = finished.count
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
