import Foundation
import PDFKit

enum ReaderAIPDFCitation {
    static func capture(_ selection: PDFSelection, in document: PDFDocument, fingerprint: String,
                        pageIDs: [String]) -> ReaderAITextPassage? {
        guard !document.isLocked, document.allowsCopying else { return nil }
        let text = ReaderPDFTranslation.text(for: selection)
        guard !text.isEmpty else { return nil }
        let unanchored = ReaderAITextPassage(text: text)
        guard (1...16).contains(selection.pages.count) else { return unanchored }
        let ordered = selection.pages.map { (document.index(for: $0), $0) }.sorted { $0.0 < $1.0 }
        var pages: [ReaderAIPDFPageRanges] = []
        for (index, page) in ordered {
            let count = selection.numberOfTextRanges(on: page)
            guard pageIDs.indices.contains(index), (1...128).contains(count) else { return unanchored }
            var ranges: [Range<Int>] = []
            for offset in 0..<count {
                let range = selection.range(at: offset, on: page)
                guard range.location != NSNotFound, range.location <= page.numberOfCharacters,
                      range.length > 0, range.length <= page.numberOfCharacters - range.location else { return unanchored }
                ranges.append(range.location..<NSMaxRange(range))
            }
            pages.append(ReaderAIPDFPageRanges(pageID: pageIDs[index], ranges: ranges))
        }
        guard let first = ordered.first?.0, let last = ordered.last?.0 else { return unanchored }
        let label = first == last ? String(localized: "Page \(first + 1)") : String(localized: "Pages \(first + 1)–\(last + 1)")
        let target = ReaderAICitationTarget(label: label, anchor: .pdf(fingerprint: fingerprint, pages: pages), text: text)
        guard resolve(target, in: document, fingerprint: fingerprint, pageIDs: pageIDs) != nil else { return unanchored }
        return ReaderAITextPassage(text: text, citation: target)
    }

    static func resolve(_ target: ReaderAICitationTarget, in document: PDFDocument, fingerprint: String,
                        pageIDs: [String]) -> PDFSelection? {
        guard !document.isLocked, document.allowsCopying, target.isValid,
              case .pdf(let version, let pages) = target.anchor, fingerprint == version else { return nil }
        let result = PDFSelection(document: document)
        var pieces: [PDFSelection] = []
        for entry in pages {
            guard let index = pageIDs.firstIndex(of: entry.pageID), let page = document.page(at: index) else { return nil }
            for range in entry.ranges {
                guard range.upperBound <= page.numberOfCharacters, let selected = page.selection(for: NSRange(range)) else { return nil }
                pieces.append(selected)
            }
        }
        result.add(pieces)
        return target.matches(ReaderPDFTranslation.text(for: result)) ? result : nil
    }
}
