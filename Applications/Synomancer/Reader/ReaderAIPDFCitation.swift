import Foundation
import PDFKit

struct ReaderAIPDFOCRPassage: Sendable {
    let text: String
    let regions: [CGRect]
}

enum ReaderAIPDFCitation {
    struct ViewportTarget {
        enum Highlight {
            case text(PDFSelection)
            case ocr([ResolvedOCRPage])
        }

        let page: PDFPage
        let region: CGRect?
        let highlight: Highlight?

        @MainActor
        func showHighlight(in view: ReaderPDFNavigationView) {
            guard let document = view.document, page.document === document else { return }
            switch highlight {
            case .text(let selection):
                view.showCitationText(selection)
            case .ocr(let pages):
                view.setCurrentSelection(nil, animate: false)
                view.showOCRHighlights(pages)
            case nil:
                break
            }
        }
    }

    static func resolveViewport(_ target: ReaderAICitationTarget, in document: PDFDocument, fingerprint: String,
                                pageIDs: [String], displayBox: PDFDisplayBox) -> ViewportTarget? {
        if let position = resolvePosition(target, in: document, fingerprint: fingerprint, pageIDs: pageIDs) {
            return .init(page: position.page, region: position.rect, highlight: nil)
        }
        if let selection = resolve(target, in: document, fingerprint: fingerprint, pageIDs: pageIDs),
           let page = selection.pages.min(by: { document.index(for: $0) < document.index(for: $1) }),
           let firstLine = selection.selectionsByLine().first(where: { $0.pages.contains(where: { $0 === page }) }) {
            let region = firstLine.bounds(for: page).intersection(page.bounds(for: displayBox))
            guard !region.isEmpty else { return nil }
            return .init(page: page, region: region, highlight: .text(selection))
        }
        if let pages = resolveOCR(target, in: document, fingerprint: fingerprint, pageIDs: pageIDs),
           let first = pages.first, let region = first.regions.first {
            return .init(page: first.page, region: region, highlight: .ocr(pages))
        }
        return nil
    }

    static func resolvePosition(_ target: ReaderAICitationTarget, in document: PDFDocument, fingerprint: String,
                                pageIDs: [String]) -> (page: PDFPage, rect: CGRect?)? {
        guard !document.isLocked, target.isValid, case .pdfPosition(let version, let pageID, let rect) = target.anchor,
              version == fingerprint, let index = pageIDs.firstIndex(of: pageID), index < document.pageCount,
              let page = document.page(at: index),
              rect.map({ page.bounds(for: .cropBox).contains($0) }) ?? true else { return nil }
        return (page, rect)
    }

    static func summaryContents(in document: PDFDocument, index: Int, fingerprint: String, pageIDs: [String],
                                recognized: [ReaderPDFRecognizedLine], completedOCR: Bool) throws -> ReaderAIBookSummary.Contents {
        try Task.checkCancellation()
        guard !document.isLocked, document.allowsCopying, pageIDs.indices.contains(index),
              (0..<document.pageCount).contains(index), let page = document.page(at: index) else { return .missing }
        let raw = (page.string ?? "") as NSString
        let ranges = ReaderAIBookSummary.partitions(in: raw).filter {
            !raw.substring(with: NSRange($0)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        var passages: [ReaderAITextPassage] = []
        for range in ranges {
            try Task.checkCancellation()
            if range.upperBound <= page.numberOfCharacters, let selection = page.selection(for: NSRange(range)),
               let passage = capture(selection, in: document, fingerprint: fingerprint, pageIDs: pageIDs) {
                passages.append(passage)
            }
        }
        let nativeComplete = passages.count == ranges.count
        let ocr = recognizedPassages(recognized, on: page, pageID: pageIDs[index])
        let ocrPassages = ocr.compactMap {
            recognizedText([$0], in: document, index: index, fingerprint: fingerprint, pageIDs: pageIDs)
        }
        passages += ocrPassages
        if nativeComplete && ((completedOCR && ocrPassages.count == ocr.count) || (!ranges.isEmpty && ocr.isEmpty)) {
            return .init(coverage: .complete, passages: passages)
        }
        return passages.isEmpty ? .missing : .init(coverage: .partial, passages: passages)
    }

    static func recognizedPassages(_ lines: [ReaderPDFRecognizedLine], on page: PDFPage,
                                   pageID: String) -> [ReaderAIPDFOCRPassage] {
        recognizedPassages(lines, crop: page.bounds(for: .cropBox), rotation: page.rotation, pageID: pageID)
    }

    /// Validate cached regions in the same unrotated user space used by OCR.
    static func cachedPassages(_ cache: [String: [ReaderPDFRecognizedLine]], file: URL,
                               pageIDs: [String]) throws -> [Int: [ReaderAIPDFOCRPassage]] {
        try Task.checkCancellation()
        guard !cache.isEmpty else { return [:] }
        guard let document = CGPDFDocument(file as CFURL), document.isUnlocked, !document.isEncrypted,
              document.allowsCopying, document.numberOfPages == pageIDs.count,
              Set(pageIDs).count == pageIDs.count else { throw ReaderFailure.missingBook }
        var result: [Int: [ReaderAIPDFOCRPassage]] = [:]
        for (index, id) in pageIDs.enumerated() {
            try Task.checkCancellation()
            guard let lines = cache[id], !lines.isEmpty else { continue }
            guard let page = document.page(at: index + 1) else { throw ReaderFailure.missingBook }
            let crop = page.getBoxRect(.cropBox)
            let rotation = Int(ReaderPDFRecognition.normalizedRotation(page.rotationAngle))
            guard !crop.isEmpty, !crop.isInfinite, rotation.isMultiple(of: 90) else { continue }
            let passages = recognizedPassages(lines, crop: crop, rotation: rotation, pageID: id)
            if !passages.isEmpty { result[index] = passages }
        }
        return result
    }

    static func recognizedPassages(_ lines: [ReaderPDFRecognizedLine], crop: CGRect,
                                   rotation: Int, pageID: String) -> [ReaderAIPDFOCRPassage] {
        let valid = lines.filter { $0.pageID == pageID && !$0.bounds.isEmpty && crop.contains($0.bounds) }
        var passages: [ReaderAIPDFOCRPassage] = []
        let limit = ReaderAIBookSearch.passageCharacters
        for paragraph in ReaderPDFTranslation.recognitionParagraphs(valid, rotation: rotation) {
            var text = ""
            var regions: [CGRect] = []
            for line in paragraph {
                let clipped = String(line.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit))
                guard !clipped.isEmpty else { continue }
                var joined = text
                ReaderTranslationText.append(clipped, to: &joined)
                if text.isEmpty {
                    text = clipped
                } else if joined.count <= limit && regions.count < ReaderAICitationTarget.maximumOCRRegions {
                    text = joined
                } else {
                    passages.append(.init(text: text, regions: regions))
                    text = clipped
                    regions.removeAll()
                }
                regions.append(line.bounds)
            }
            if !text.isEmpty { passages.append(.init(text: text, regions: regions)) }
        }
        return passages
    }

    static func recognizedText(_ recognized: [ReaderAIPDFOCRPassage], in document: PDFDocument, index: Int,
                               fingerprint: String, pageIDs: [String]) -> ReaderAITextPassage? {
        guard !document.isLocked, document.allowsCopying, pageIDs.indices.contains(index),
              (0..<document.pageCount).contains(index), let page = document.page(at: index),
              !recognized.isEmpty else { return nil }
        return recognizedText(recognized, crop: page.bounds(for: .cropBox), index: index,
                              fingerprint: fingerprint, pageIDs: pageIDs)
    }

    static func recognizedText(_ recognized: [ReaderAIPDFOCRPassage], crop: CGRect, index: Int,
                               fingerprint: String, pageIDs: [String]) -> ReaderAITextPassage? {
        guard pageIDs.indices.contains(index), !recognized.isEmpty else { return nil }
        var texts: [String] = []
        var regions: [CGRect] = []
        var characters = 0
        for passage in recognized {
            guard !passage.regions.isEmpty, passage.regions.allSatisfy({ !$0.isEmpty && crop.contains($0) }) else { return nil }
            let nextCount = characters + passage.text.count + (texts.isEmpty ? 0 : 1)
            guard nextCount <= ReaderAICurrentText.maximumCharacters,
                  regions.count + passage.regions.count <= ReaderAICitationTarget.maximumOCRRegions else { break }
            texts.append(passage.text)
            regions.append(contentsOf: passage.regions)
            characters = nextCount
        }
        let text = ReaderPDFTranslation.segmentedText(texts, hasOCR: true)
        guard !text.isEmpty else { return nil }
        let label = String(appLocalized: "OCR · Page \(index + 1)")
        let target = ReaderAICitationTarget(label: label, anchor: .pdfOCR(fingerprint: fingerprint, pageID: pageIDs[index],
                                                                       regions: regions), text: text)
        return target.isValid ? ReaderAITextPassage(text: text, citation: target) : nil
    }

    static func captureOCR(_ selection: ReaderPDFOCRSelection, in document: PDFDocument, fingerprint: String,
                           pageIDs: [String]) -> ReaderAITextPassage? {
        guard let target = selection.citation(fingerprint: fingerprint, pageIDs: pageIDs),
              resolveOCR(target, in: document, fingerprint: fingerprint, pageIDs: pageIDs) != nil else { return nil }
        return ReaderAITextPassage(text: selection.extractedText, citation: target)
    }

    struct ResolvedOCRPage {
        let page: PDFPage
        let regions: [CGRect]
    }

    static func resolveOCR(_ target: ReaderAICitationTarget, in document: PDFDocument, fingerprint: String,
                           pageIDs: [String]) -> [ResolvedOCRPage]? {
        guard !document.isLocked, document.allowsCopying, target.isValid,
              case .pdfOCR(let version, _, _) = target.anchor, version == fingerprint,
              let pages = target.ocrPages else { return nil }
        var result: [ResolvedOCRPage] = []
        var previousIndex = -1
        for entry in pages {
            guard let index = pageIDs.firstIndex(of: entry.pageID), index > previousIndex, index < document.pageCount,
                  let page = document.page(at: index),
                  entry.regions.allSatisfy(page.bounds(for: .cropBox).contains) else { return nil }
            result.append(.init(page: page, regions: entry.regions))
            previousIndex = index
        }
        // The file fingerprint identifies the original scan, independent of any local OCR cache.
        return result
    }

    static func bookPassage(for hit: ReaderSearchHit, in document: PDFDocument, fingerprint: String,
                            pageIDs: [String]) -> ReaderAITextPassage? {
        guard !document.isLocked, !document.isEncrypted, document.allowsCopying,
              (0..<document.pageCount).contains(hit.unit), let page = document.page(at: hit.unit) else { return nil }
        let verifiedMatch = hit.normalizedMatch ?? ReaderSearchText.normalize(hit.match)
        if !hit.pdfFragments.isEmpty {
            guard let selection = ReaderPDFNativeSearch.selection(for: hit, on: page),
                  let passage = capture(selection, in: document, fingerprint: fingerprint, pageIDs: pageIDs),
                  passage.citation != nil, passage.text.count <= ReaderAIBookSearch.passageCharacters,
                  ReaderSearchText.normalize(passage.text).contains(verifiedMatch) else { return nil }
            return passage
        }
        guard hit.passage == 0, let source = page.string as NSString?,
              hit.range.location < source.length, hit.range.length > 0,
              hit.range.length <= source.length - hit.range.location,
              source.substring(with: hit.range).utf8.elementsEqual(hit.match.utf8),
              let range = ReaderAICurrentText.boundedRange(in: source, within: 0..<source.length, at: hit.range.location,
                                                           limit: ReaderAIBookSearch.passageCharacters),
              range.upperBound <= page.numberOfCharacters,
              let selection = page.selection(for: NSRange(range)),
              let passage = capture(selection, in: document, fingerprint: fingerprint, pageIDs: pageIDs),
              passage.citation != nil, passage.text.count <= ReaderAIBookSearch.passageCharacters,
              ReaderSearchText.normalize(passage.text).contains(verifiedMatch)
        else { return nil }
        return passage
    }

    static func currentPage(in document: PDFDocument, index: Int, fingerprint: String, pageIDs: [String]) -> ReaderAICurrentText? {
        guard !document.isLocked, document.allowsCopying, (0..<document.pageCount).contains(index),
              let page = document.page(at: index),
              let source = page.string, !source.isEmpty else { return nil }
        let maximum = ReaderAICurrentText.maximumCharacters
        let prefix = source.prefix(maximum)
        let isPartial = prefix.endIndex != source.endIndex
        let length = isPartial ? min(page.numberOfCharacters, prefix.utf16.count) : page.numberOfCharacters
        guard length > 0, let selection = page.selection(for: NSRange(location: 0, length: length)),
              let passage = capture(selection, in: document, fingerprint: fingerprint, pageIDs: pageIDs),
              passage.text.count <= maximum else { return nil }
        return ReaderAICurrentText(label: String(appLocalized: "Page \(index + 1)"),
                                   isPartial: isPartial, passage: passage)
    }

    static func capture(_ selection: PDFSelection, in document: PDFDocument, fingerprint: String,
                        pageIDs: [String]) -> ReaderAITextPassage? {
        guard !document.isLocked, document.allowsCopying else { return nil }
        let text = ReaderPDFTranslation.text(for: selection)
        guard !text.isEmpty else { return nil }
        let unanchored = ReaderAITextPassage(text: text)
        guard (1...ReaderAICitationTarget.maximumPDFPages).contains(selection.pages.count) else { return unanchored }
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
        let label = first == last ? String(appLocalized: "Page \(first + 1)") : String(appLocalized: "Pages \(first + 1)–\(last + 1)")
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
