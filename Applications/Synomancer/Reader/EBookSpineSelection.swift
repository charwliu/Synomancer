import EBookLayout
import CryptoKit
import Foundation
import SwiftText

struct EBookSpineSelection {
    typealias Edge = LayoutSelectionEdge

    struct Point: Comparable, Sendable {
        let section: Int
        let offset: Int

        static func < (lhs: Self, rhs: Self) -> Bool { (lhs.section, lhs.offset) < (rhs.section, rhs.offset) }
    }

    struct Bounds: Equatable, Sendable {
        let start: Point
        let end: Point

        init?(_ a: Point, _ b: Point) {
            guard a != b else { return nil }
            start = min(a, b)
            end = max(a, b)
        }

        subscript(edge: Edge) -> Point { edge == .start ? start : end }
    }

    struct Resolved: Sendable {
        struct Fragment: Sendable {
            let section: Int
            let range: Range<Int>
            let text: String
            let language: String?
            let paragraphs: [Range<Int>]
        }

        let start: Point
        let fragments: [Fragment]
        var text: String { fragments.map(\.text).joined(separator: "\n\n") }
        var translationText: String { extractedText { ReaderTranslationText.normalize($0.text) } }

        func extractedText(render: ((TextSegmenter.Fragment) -> String)? = nil) -> String {
            fragments.compactMap {
                guard let unit = try? TextUnit($0.text, visibleUTF16: $0.paragraphs),
                      let segmenter = try? TextSegmenter(unit) else { return nil }
                return try? segmenter.text(in: segmenter.bounds, render: render)
            }
                .filter { !$0.isEmpty }.joined(separator: "\n")
        }

        var bounds: Bounds? {
            guard let last = fragments.last else { return nil }
            return Bounds(start, Point(section: last.section, offset: last.range.upperBound))
        }

        func range(in section: Int) -> Range<Int>? { fragments.first { $0.section == section }?.range }
    }

    static func visibleRange(from first: Point, to second: Point, in chapter: EBookChapter) -> Range<Int>? {
        let start = min(first, second)
        let end = max(first, second)
        let section = chapter.spineIndex
        guard (start.section...end.section).contains(section) else { return nil }
        let lower = section == start.section ? start.offset : 0
        let upper = section == end.section ? end.offset : chapter.text.length
        guard lower < upper else { return nil }
        return chapter.expandingFormulas(in: lower..<upper)
    }

    static func location(from first: Point, to second: Point, in publication: any ReaderReflowPublication, revision: String)
        throws -> (location: ReaderLocation, content: Resolved)? {
        let start = min(first, second)
        let end = max(first, second)
        guard start.section < end.section, publication.spine.indices.contains(start.section),
              publication.spine.indices.contains(end.section) else { return nil }
        let firstChapter = try publication.chapter(at: start.section)
        let lastChapter = try publication.chapter(at: end.section)
        guard firstChapter.text.isScalarBoundary(start.offset), lastChapter.text.isScalarBoundary(end.offset) else { return nil }
        let content = try collect(from: start, to: end, first: firstChapter, last: lastChapter, in: publication)
        guard let first = content.fragments.first, let last = content.fragments.last else { return nil }
        let source = try first.section == start.section ? firstChapter : publication.chapter(at: first.section)
        let startID = publication.spine[first.section].resource.id
        // A page turn can stop exactly on the boundary of a chapter without including any of its text.
        if first.section == last.section {
            guard let location = EBookAnchor.location(in: source, range: first.range, revision: revision,
                                                           spineID: startID, sectionCount: publication.spine.count) else { return nil }
            return (location, content)
        }
        let destination = try last.section == end.section ? lastChapter : publication.chapter(at: last.section)
        let endID = publication.spine[last.section].resource.id
        guard let firstSelector = source.pointSelector(at: first.range.lowerBound, affinity: .after),
              let lastSelector = destination.pointSelector(at: last.range.upperBound, affinity: .before) else { return nil }
        let text = content.text
        var location = ReaderLocation(selector: firstSelector, resource: source.reference.path,
                                      spineID: startID, selectorVersion: 1,
                                      publicationRevision: revision)
        guard EBookAnchor.setQuote(text, on: &location) else { return nil }
        if let point = source.kf8SourcePoint(at: first.range.lowerBound, affinity: .after, spineID: startID) {
            location.kf8Source = KF8SourceRange(start: point, end: nil)
        }
        location.epubRangeEnd = EPUBRangeEnd(selector: lastSelector, resource: destination.reference.path,
                                                 spineID: endID, textDigest: digest(text),
                                                 kf8Source: destination.kf8SourcePoint(at: last.range.upperBound,
                                                                                      affinity: .before, spineID: endID))
        return (location, content)
    }

    static func resolve(_ location: ReaderLocation, in publication: any ReaderReflowPublication, revision: String,
                        requiringExactAnchor: Bool = false) throws -> Resolved? {
        guard location.publicationRevision == revision, location.selectorVersion == 1, let end = location.epubRangeEnd,
              let startID = location.spineID else { return nil }
        let selectedStart = location.selector.flatMap { section(for: $0, spineID: startID, in: publication) }
        let selectedEnd = section(for: end.selector, spineID: end.spineID, in: publication)
        if requiringExactAnchor, selectedStart == nil || selectedEnd == nil { return nil }
        guard let startIndex = selectedStart ?? uniqueSection(spineID: startID, in: publication),
              let endIndex = selectedEnd ?? uniqueSection(spineID: end.spineID, in: publication), startIndex < endIndex else { return nil }
        let first = try publication.chapter(at: startIndex)
        let last = try publication.chapter(at: endIndex)
        guard first.reference.path == location.resource, last.reference.path == end.resource else { return nil }
        func matchesByteAnchors(_ lower: Int, _ upper: Int) -> Bool {
            if let source = location.kf8Source {
                guard source.version == 1, source.end == nil,
                      first.logicalPoint(for: source.start, affinity: .after, spineID: startID) == lower else { return false }
            }
            if let source = end.kf8Source {
                guard last.logicalPoint(for: source, affinity: .before, spineID: end.spineID) == upper else { return false }
            }
            return true
        }
        if selectedStart != nil, selectedEnd != nil, let selector = location.selector,
           let lower = first.logicalPoint(for: selector, affinity: .after),
           let upper = last.logicalPoint(for: end.selector, affinity: .before),
           lower < first.text.length, upper > 0, matchesByteAnchors(lower, upper) {
            let result = try collect(from: .init(section: startIndex, offset: lower), to: .init(section: endIndex, offset: upper),
                                     first: first, last: last, in: publication)
            if digest(result.text) == end.textDigest { return result }
        }

        let quote = EBookAnchor.normalize(location.quote ?? "")
        guard !requiringExactAnchor, !quote.isEmpty else { return nil }
        let scope = try collect(from: .init(section: startIndex, offset: 0), to: .init(section: endIndex, offset: last.text.length),
                                first: first, last: last, in: publication)
        guard scope.fragments.first?.section == startIndex, scope.fragments.last?.section == endIndex else { return nil }
        let text = scope.text
        let source = text as NSString
        let lastStart = source.length - last.text.length
        guard let range = EBookAnchor.uniqueMatch(quote, in: text, anchor: location, accepting: { range in
            range.lowerBound < first.text.length && range.upperBound > lastStart
                && matchesByteAnchors(range.lowerBound, range.upperBound - lastStart)
                && digest(source.substring(with: NSRange(range))) == end.textDigest
        }) else { return nil }
        let result = try collect(from: .init(section: startIndex, offset: range.lowerBound),
                                 to: .init(section: endIndex, offset: range.upperBound - lastStart),
                                 first: first, last: last, in: publication)
        return digest(result.text) == end.textDigest ? result : nil
    }

    private static func section(for selector: String, spineID: String, in publication: any ReaderReflowPublication) -> Int? {
        guard let cfi = EPUBCFI(selector), cfi.end == nil else { return nil }
        return publication.spine.firstIndex { item in
            item.resource.id == spineID && item.cfiSteps.count == cfi.package.count && zip(cfi.package, item.cfiSteps).allSatisfy {
                $0.index == $1.index && ($0.id == nil || $0.id == $1.id)
            }
        }
    }

    private static func uniqueSection(spineID: String, in publication: any ReaderReflowPublication) -> Int? {
        let indices = publication.spine.indices.filter { publication.spine[$0].resource.id == spineID }
        return indices.count == 1 ? indices.first : nil
    }

    private static func collect(from start: Point, to end: Point, first: EBookChapter,
                                last: EBookChapter, in publication: any ReaderReflowPublication) throws -> Resolved {
        var fragments: [Resolved.Fragment] = []
        var size = 0
        for index in start.section...end.section {
            try Task.checkCancellation()
            guard index == start.section || index == end.section || publication.spine[index].isLinear else { continue }
            let chapter = try index == start.section ? first : index == end.section ? last : publication.chapter(at: index)
            guard let range = visibleRange(from: start, to: end, in: chapter) else { continue }
            let value = (chapter.text.string as NSString).substring(with: NSRange(range))
            size += value.utf8.count
            guard size <= EPUBArchive.resourceLimit else { throw EPUBError.resourceLimit }
            let paragraphs = chapter.narrationParagraphs().compactMap { paragraph -> Range<Int>? in
                guard paragraph.overlaps(range) else { return nil }
                let clipped = paragraph.clamped(to: range)
                return (clipped.lowerBound - range.lowerBound)..<(clipped.upperBound - range.lowerBound)
            }
            fragments.append(.init(section: index, range: range, text: value,
                                   language: chapter.elements.first { $0.name == "body" }?.language ?? publication.language,
                                   paragraphs: paragraphs))
        }
        let canonicalStart = fragments.first.map { Point(section: $0.section, offset: $0.range.lowerBound) } ?? start
        return Resolved(start: canonicalStart, fragments: fragments)
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
