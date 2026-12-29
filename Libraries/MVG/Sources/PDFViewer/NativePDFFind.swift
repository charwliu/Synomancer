import Foundation
import PDFCore

/// Page-local UTF-16 ranges keep a search independent from the document's
/// delegate-driven find session and avoid retaining selections for every hit.
@_spi(PDFRendering) @MainActor public final class PDFViewSearch {
    public enum Mode { case contains, prefix, wholeWord }

    private struct Group {
        let page: PDFPage
        let first: Int
        let ranges: [NSRange]
    }

    private var groups = [Group]()
    private var indices = [ObjectIdentifier: Int]()
    public private(set) var count = 0
    public private(set) var index = NSNotFound

    public init() {}

    public static func ranges(in text: String, query: String, options: NSString.CompareOptions,
                              mode: Mode) -> [NSRange] {
        guard !query.isEmpty else { return [] }
        let source = text as NSString
        var remaining = NSRange(location: 0, length: source.length)
        var starts = Set<Int>()
        var ends = Set<Int>()
        if mode != .contains {
            source.enumerateSubstrings(in: remaining, options: [.byWords, .substringNotRequired]) { _, word, _, _ in
                starts.insert(word.location)
                if mode == .wholeWord { ends.insert(NSMaxRange(word)) }
            }
        }
        var results = [NSRange]()
        let flags = options.subtracting([.backwards, .anchored])
        while remaining.length > 0 {
            let hit = source.range(of: query, options: flags, range: remaining)
            guard hit.location != NSNotFound, hit.length > 0 else { break }
            let end = NSMaxRange(hit)
            if mode == .contains || (starts.contains(hit.location) && (mode == .prefix || ends.contains(end))) {
                results.append(hit)
            }
            remaining = NSRange(location: end, length: source.length - end)
        }
        return results
    }

    public func append(_ page: PDFPage, query: String, options: NSString.CompareOptions, mode: Mode) {
        guard page.document?.allowsCopying == true, indices[ObjectIdentifier(page)] == nil,
              let text = page.string else { return }
        let hits = Self.ranges(in: text, query: query, options: options, mode: mode)
        guard !hits.isEmpty else { return }
        indices[ObjectIdentifier(page)] = groups.count
        groups.append(Group(page: page, first: count, ranges: hits))
        count += hits.count
    }

    public func advance(backwards: Bool) -> PDFSelection? {
        guard count > 0 else { return nil }
        if index == NSNotFound { index = backwards ? count - 1 : 0 }
        else { index = (index + (backwards ? count - 1 : 1)) % count }
        guard let group = groups.last(where: { $0.first <= index }) else { return nil }
        return group.page.selection(for: group.ranges[index - group.first])
    }

    public func highlights(on page: PDFPage) -> [PDFSelection] {
        guard let position = indices[ObjectIdentifier(page)] else { return [] }
        let group = groups[position]
        return group.ranges.enumerated().compactMap { offset, range in
            let result = page.selection(for: range)
            let active = group.first + offset == index
            result?.color = (active ? PDFAnnotationColor.systemOrange : .systemYellow).withAlphaComponent(active ? 0.65 : 0.35)
            return result
        }
    }
}

#if os(iOS)
import UIKit

extension PDFView: UIFindInteractionDelegate {
    public func findInteraction(_ interaction: UIFindInteraction, sessionFor view: UIView) -> UIFindSession? {
        guard view === self, isFindInteractionEnabled, interaction === findInteraction else { return nil }
        searchSession?.invalidateFoundResults()
        let session = PDFViewFindSession(owner: self)
        searchSession = session
        return session
    }

    @objc(findInteraction:didEndFindSession:)
    public func findInteraction(_ interaction: UIFindInteraction, didEnd session: UIFindSession) {
        guard searchSession === session else { return }
        session.invalidateFoundResults()
        searchSession = nil
    }
}

final class PDFViewFindSession: UIFindSession {
    private weak var owner: PDFView?
    private var scan: Task<Void, Never>?
    private(set) var results = PDFViewSearch()
    override var resultCount: Int { results.count }
    override var highlightedResultIndex: Int { results.index }

    init(owner: PDFView) {
        self.owner = owner
        super.init()
    }

    override func performSearch(query: String, options: UITextSearchOptions?) {
        invalidateFoundResults()
        guard !query.isEmpty, let document = owner?.document, document.allowsCopying else { return }
        let mode: PDFViewSearch.Mode
        switch options?.wordMatchMethod {
        case .fullWord: mode = .wholeWord
        case .startsWith: mode = .prefix
        default: mode = .contains
        }
        let flags = options?.stringCompareOptions ?? [.caseInsensitive]
        scan = Task { @MainActor [weak self, weak document] in
            guard let document else { return }
            for i in 0..<document.pageCount {
                await Task.yield()
                guard !Task.isCancelled, let self, let owner = self.owner, owner.document === document,
                      owner.searchSession === self else { return }
                guard let page = document.page(at: i) else { continue }
                let previous = results.count
                results.append(page, query: query, options: flags, mode: mode)
                if previous != results.count {
                    if previous == 0 { highlightNextResult(in: .forward) }
                    else { owner.refreshSearch(on: page) }
                }
            }
        }
    }

    override func highlightNextResult(in direction: UITextStorageDirection) {
        guard let selection = results.advance(backwards: direction == .backward) else { return }
        owner?.go(to: selection)
        owner?.refreshSearch()
    }

    override func invalidateFoundResults() {
        scan?.cancel()
        scan = nil
        results = PDFViewSearch()
        owner?.refreshSearch()
    }
}
#endif
