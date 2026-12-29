import Foundation
import PDFCore
import SwiftText

/// Read the current immutable viewer revision, including unsaved edits and OCR.
/// Only the current page's text index is retained between speech requests.
actor ReaderPDFNarration {
    private struct Glyph {
        let range: Range<Int>
        let bounds: CGRect
        let vertical: Bool
    }

    private struct Page {
        let number: Int
        let segmenter: TextSegmenter
        let glyphs: [Glyph]

        init(_ page: PDFReadingPage, geometry: PageGeometry, selection: PDFTextFragment?,
             spoken: inout [Int: Int]) throws {
            number = page.number
            let bytes = Array(page.text.utf8)
            let limits: Range<Int>
            if let selection {
                guard selection.page == number, selection.utf8.lowerBound >= 0, selection.utf8.upperBound <= bytes.count,
                      bytes[selection.utf8].elementsEqual(selection.text.utf8) else { throw ReaderFailure.pdfRevisionChanged }
                let start = String(decoding: bytes[..<selection.utf8.lowerBound], as: UTF8.self).utf16.count
                limits = start..<(start + selection.text.utf16.count)
            } else {
                limits = 0..<page.text.utf16.count
            }

            let crop = CGRect(origin: .zero, size: page.size)
            var result = [Glyph]()
            var cursor = 0
            var offset = 0
            for (index, cluster) in page.clusters.enumerated() {
                if index.isMultiple(of: 256) { try Task.checkCancellation() }
                offset += String(decoding: bytes[cursor..<cluster.utf8.lowerBound], as: UTF8.self).utf16.count
                let start = offset
                offset += String(decoding: bytes[cluster.utf8], as: UTF8.self).utf16.count
                cursor = cluster.utf8.upperBound
                guard (start..<offset).overlaps(limits) else { continue }
                for quad in cluster.quads {
                    let box = quad.points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }.intersection(crop)
                    let vertical = abs(quad.topRight.y - quad.topLeft.y) > abs(quad.topRight.x - quad.topLeft.x)
                    if !box.isEmpty { result.append(.init(range: start..<offset, bounds: box, vertical: vertical)) }
                }
            }
            if let runs = selection == nil ? page.narrationRuns : page.taggedRuns {
                // Speech cursors advance in authored order. Remap each glyph into that
                // domain while keeping the page rectangles in their original positions.
                let raw = page.text as NSString
                var ordered = ""
                var orderedGlyphs = [Glyph]()
                var ranges = [Range<Int>]()
                var alternatives = [Int: Range<Int>]()
                var previous: PDFTaggedRun?
                var length = 0
                for run in runs {
                    try Task.checkCancellation()
                    let source = run.range.clamped(to: limits)
                    guard !source.isEmpty || run.imageBounds != nil else { continue }
                    // A selection always reads exactly the selected page text.
                    // For continuous speech, the first visible run speaks for
                    // the entire element, including its later-page fragments.
                    let alternative = selection == nil ? run.alternative : nil
                    if let alternative {
                        if let earlier = spoken[alternative.group], earlier < number { continue }
                        if alternative.text.isEmpty { continue }
                    }
                    let speech: Range<Int>
                    if let alternative, let existing = alternatives[alternative.group] {
                        speech = existing
                    } else {
                        let continues = previous?.paragraph == run.paragraph
                        let text = alternative?.text ?? raw.substring(with: NSRange(source))
                        if previous != nil, !continues {
                            ordered += "\n"
                            length += 1
                        } else if let previous, previous.range.upperBound != source.lowerBound,
                                  let end = ordered.last, let start = text.first,
                                  !end.isWhitespace, !start.isWhitespace, end != "\u{00AD}",
                                  !ReaderTranslationText.isCJK(end), !ReaderTranslationText.isCJK(start) {
                            ordered += " "
                            length += 1
                        }
                        speech = length..<(length + text.utf16.count)
                        ordered += text
                        length = speech.upperBound
                        if let alternative { alternatives[alternative.group] = speech }
                        if continues, let last = ranges.last {
                            ranges[ranges.count - 1] = last.lowerBound..<length
                        } else {
                            ranges.append(speech)
                        }
                        previous = run
                    }
                    if let bounds = run.imageBounds {
                        orderedGlyphs.append(.init(range: speech, bounds: bounds, vertical: false))
                        continue
                    }
                    let shift = speech.lowerBound - source.lowerBound
                    for item in result[Self.firstGlyph(result, at: source.lowerBound)...] {
                        if item.range.lowerBound >= source.upperBound { break }
                        let clipped = item.range.clamped(to: source)
                        let range = alternative == nil
                            ? (clipped.lowerBound + shift)..<(clipped.upperBound + shift) : speech
                        orderedGlyphs.append(.init(range: range, bounds: item.bounds, vertical: item.vertical))
                    }
                }
                glyphs = orderedGlyphs
                segmenter = try TextSegmenter(TextUnit(ordered, origin: .pdfPage, visibleUTF16: ranges,
                                                       policy: "independent-pdf-tagged-speech/2"))
                for group in alternatives.keys { spoken[group] = number }
                return
            }
            let lines = try page.lines(geometry: geometry)
            var passages = [Range<Int>]()
            var previous: CGRect?
            let text = page.text as NSString
            for line in lines {
                let range = line.range.clamped(to: limits)
                guard !range.isEmpty else { continue }
                let box = line.bounds.applying(geometry.userToPage)
                // Join soft wraps, never a column jump or an omitted text run.
                if let last = passages.last, let prior = previous, last.upperBound <= range.lowerBound,
                   range.lowerBound - last.upperBound <= 4, box.minY > prior.minY,
                   box.minY - prior.maxY <= max(prior.height, box.height) * 0.7,
                   abs(box.minX - prior.minX) <= max(prior.height, box.height) * 1.5,
                   text.substring(with: NSRange(last.upperBound..<range.lowerBound)).allSatisfy(\.isWhitespace) {
                    passages[passages.count - 1] = last.lowerBound..<range.upperBound
                } else {
                    passages.append(range)
                }
                previous = box
            }
            segmenter = try TextSegmenter(TextUnit(page.text, origin: .pdfPage, visibleUTF16: passages,
                                                   policy: "independent-pdf-speech/1"))
            glyphs = result
        }

        private static func firstGlyph(_ glyphs: [Glyph], at offset: Int) -> Int {
            var low = 0
            var high = glyphs.count
            while low < high {
                let mid = (low + high) / 2
                if glyphs[mid].range.upperBound <= offset { low = mid + 1 }
                else { high = mid }
            }
            return low
        }

        func regions(in range: Range<Int>) -> [CGRect] {
            let low = Self.firstGlyph(glyphs, at: range.lowerBound)
            var boxes = [CGRect]()
            var vertical: Bool?
            for glyph in glyphs[low...] {
                guard glyph.range.lowerBound < range.upperBound else { break }
                let box = glyph.bounds
                if let last = boxes.last, vertical == glyph.vertical {
                    let aligned = glyph.vertical
                        ? abs(box.midX - last.midX) < min(box.width, last.width) / 3
                        : abs(box.midY - last.midY) < min(box.height, last.height) / 3
                    let nearby = glyph.vertical ? last.insetBy(dx: 0, dy: -box.width * 0.5)
                                                : last.insetBy(dx: -box.height * 0.5, dy: 0)
                    if aligned && box.intersects(nearby) {
                        boxes[boxes.count - 1] = last.union(box)
                        continue
                    }
                }
                vertical = glyph.vertical
                boxes.append(box)
            }
            return boxes
        }
    }

    private let document: PDFReadingDocument
    private let selected: [Int: PDFTextFragment]?
    private let bySentence: Bool
    private let first: Int
    private let last: Int
    private var firstSpokenPage = [Int: Int]()
    private var cached: Page?

    init(document: PDFReadingDocument, page: Int, selection: [PDFTextFragment]?, wholeParagraphs: Bool) throws {
        guard document.allowsCopying, (1...document.count).contains(page) else { throw ReaderFailure.unsupportedPDFEdit }
        self.document = document
        bySentence = !wholeParagraphs
        if let selection {
            var map = [Int: PDFTextFragment]()
            for part in selection {
                guard (1...document.count).contains(part.page), map.updateValue(part, forKey: part.page) == nil else {
                    throw ReaderFailure.unsupportedPDFEdit
                }
            }
            guard let start = map.keys.min(), let end = map.keys.max() else { throw ReaderFailure.unsupportedPDFEdit }
            selected = map
            first = start
            last = end
        } else {
            selected = nil
            first = page
            last = document.count
        }
    }

    nonisolated func stream() -> SpeechReadingStream {
        SpeechReadingStream(start: .init(section: first - 1, offset: 0)) { position in
            try await self.segment(at: position)
        }
    }

    private func segment(at position: SpeechReadingStream.Position) async throws -> SpeechReadingStream.Segment? {
        var number = position.section + 1
        while number >= first && number <= last {
            try Task.checkCancellation()
            defer { number += 1 }
            if let selected, selected[number] == nil { continue }
            let page: Page
            if let cached, cached.number == number { page = cached }
            else {
                let text = try await document.text(number)
                if text.clusters.isEmpty && text.narrationRuns?.isEmpty != false { continue }
                let geometry = try await document.geometry(number)
                page = try Page(text, geometry: geometry, selection: selected?[number], spoken: &firstSpokenPage)
                cached = page
            }
            let start = position.section == number - 1 ? position.offset : 0
            let end = page.segmenter.bounds.upperBound
            guard start >= 0, start < end, let part = try page.segmenter.next(in: start..<end, bySentence: bySentence,
                render: { $0.text.replacingOccurrences(of: "\u{00AD}", with: "") }) else { continue }
            return .init(text: part.text, language: part.language,
                         start: .init(section: number - 1, offset: part.range.lowerBound),
                         end: .init(section: number - 1, offset: part.range.upperBound),
                         pageRegions: page.regions(in: part.range))
        }
        return nil
    }
}

#if canImport(PDFViewer) && !READER_LIBRARY_TESTS
import PDFRenderer
import PDFViewer
import SwiftUI

struct ReaderNarratedPDF: View {
    let viewer: PDFViewer
    @Environment(\.readerTabIsActive) private var activePane
    @Environment(\.readerPDFPane) private var pane
    @Environment(\.readerPDFTabID) private var tabID
    @ObservedObject private var speech = SpeechSynthesizer.shared
    @State private var session = UUID()
    @State private var message: String?

    var body: some View {
        let active = speech.isReading(for: session)
        let highlight = speech.readingHighlight(for: session).map {
            PDFViewerSpeech.Highlight(page: $0.start.section + 1, regions: $0.pageRegions)
        }
        viewer.narration(.init(playing: active, paused: speech.isReaderPaused,
                               failure: speech.readingError(for: session), highlight: highlight,
                               start: read, pauseOrResume: {
            if speech.isReaderPaused { speech.continueReading(for: session) }
            else { speech.pauseReading(for: session) }
        }, stop: { speech.stopReading(for: session) }, retry: { speech.retryReading(for: session) }))
        .backgroundPreferenceValue(PDFViewerCommandsPreference.self) { commands in
            Color.clear
                .preference(key: ReaderBookCommandsPreference.self, value: bookCommands(commands))
                .preference(key: ReaderPDFEditorsPreference.self, value: editors(commands))
        }
        .alert("Read Aloud", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") { message = nil }
        } message: { Text(verbatim: message ?? "") }
    }

    private func bookCommands(_ commands: PDFViewerCommands?) -> ReaderCommandActions? {
        guard activePane, let commands else { return nil }
        var actions = ReaderCommandActions(owner: commands.revision, exportTitle: "Export PDF Copy")
        actions.modifiedPDF = commands.modified
        actions.supportsPDFHistory = commands.editable
        actions.find = commands[.find]
        actions.goToPage = commands[.pages]
        actions.highlight = commands[.highlight]
        actions.undoPDFEdit = commands[.undo]
        actions.redoPDFEdit = commands[.redo]
        actions.savePDF = commands[.save]
        actions.savePDFAs = commands[.saveAs]
        #if os(macOS)
        actions.desktop[.flattened] = commands[.exportFlattened]
        #endif
        actions.export = commands[.exportCopy]
        if commands[.readPage] != nil || speech.isReading(for: session) {
            actions.reading = ReaderSpeechActions(sessionID: session, readHere: commands[.readPage],
                                                  readSelection: commands[.readSelection])
        }
        return actions
    }

    private func editors(_ commands: PDFViewerCommands?) -> [ReaderPDFEditorHandle] {
        guard let tabID, let commands else { return [] }
        return [.init(tab: tabID, comparison: pane?.side == .comparison, revision: commands.revision,
                      modified: commands.modified, busy: commands.busy, canSave: commands[.save] != nil,
                      canClose: commands.canClose, save: commands.saveForClose,
                      saveBeforeQuit: commands.saveBeforeQuit, canQuitWithoutSaving: commands.canQuitWithoutSaving)]
    }

    private func read(_ document: PDFReadingDocument, page: Int, selection: [PDFTextFragment]?) {
        do {
            let stream = try ReaderPDFSpeech.stream(for: document, page: page, selection: selection,
                                                    wholeParagraphs: speech.readsWholeParagraphs)
            try speech.read(stream, for: session, onEmpty: {
                message = String(appLocalized: "There is no readable text at this position.")
            }, onInterrupted: { message = $0 })
        } catch { message = error.localizedDescription }
    }
}
#endif
