import Foundation
import CoreGraphics
import PDFCore

struct ReaderAIPDFOCRPassage: Sendable {
    let text: String
    let regions: [CGRect]
}

enum ReaderAIPDFCitation {
    /// Validate cached regions in the same unrotated user space used by OCR.
    static func cachedPassages(_ cache: [String: [ReaderPDFRecognizedLine]], file: URL,
                               pageIDs: [String]) throws -> [Int: [ReaderAIPDFOCRPassage]] {
        try Task.checkCancellation()
        guard !cache.isEmpty else { return [:] }
        guard let document = try? PDFDocumentRef(data: Data(contentsOf: file, options: .mappedIfSafe)),
              !document.isEncrypted,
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

}
