import Foundation
import PDFCore
import SwiftText
import SwiftTextPDF

enum ReaderFailure: Error { case unsupportedPDFEdit, pdfRevisionChanged }

@main struct PDFTextCheck {
    @MainActor static func checkTaggedOrder(_ path: String) async throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let rich = try DocumentText.pdf(data: data, identity: path, revision: "1")
        let body = try await rich.fullText()
        precondition(body == "Body\nCaption")
        let chunks = try await rich.chunks(in: 0, maxUTF8Bytes: 512)
        for chunk in chunks {
            let resolved = try await rich.resolve(chunk.anchor)
            precondition(resolved == chunk.text)
        }
        let reader = try PDFReadingDocument(data: data)
        let speech = try ReaderPDFNarration(document: reader, page: 1, selection: nil, wholeParagraphs: true).stream()
        guard let first = try await speech.load(speech.position), let second = try await speech.load(first.end),
              let a = first.pageRegions.first, let b = second.pageRegions.first else { fatalError("Missing tagged passages") }
        precondition(first.text == "Body" && second.text == "Caption" && a.midY > b.midY)
        let done = try await speech.load(second.end)
        precondition(done == nil)
        let page = try await reader.text(1)
        let range = (page.text as NSString).range(of: "ody")
        let fragments = try page.passage(utf16: [range.location..<NSMaxRange(range)])
        let selected = try ReaderPDFNarration(document: reader, page: 1, selection: fragments, wholeParagraphs: true).stream()
        let segment = try await selected.load(selected.position)
        precondition(segment?.text == "ody" && segment?.pageRegions.first?.midY == a.midY)
        print("Verified tagged extraction, speech order and selection geometry")
    }

    @MainActor static func checkDescriptions(_ url: URL) async throws {
        let reader = try PDFReadingDocument(data: Data(contentsOf: url))
        let stream = try ReaderPDFNarration(document: reader, page: 1, selection: nil, wholeParagraphs: true).stream()
        guard let first = try await stream.load(stream.position), let middle = try await stream.load(first.end) else {
            fatalError("Missing structural descriptions")
        }
        precondition(first.text == "Whole description" && !first.pageRegions.isEmpty)
        precondition(middle.text == "Middle description" && !middle.pageRegions.isEmpty)
        let done = try await stream.load(middle.end)
        precondition(done == nil)
        let restart = try ReaderPDFNarration(document: reader, page: 3, selection: nil, wholeParagraphs: true).stream()
        let tail = try await restart.load(restart.position)
        precondition(tail?.text == "Whole description")
        let page = try await reader.text(3)
        let range = (page.text as NSString).range(of: "igh")
        let fragments = try page.passage(utf16: [range.location..<NSMaxRange(range)])
        let selected = try ReaderPDFNarration(document: reader, page: 3, selection: fragments, wholeParagraphs: true).stream()
        let segment = try await selected.load(selected.position)
        precondition(segment?.text == "igh" && segment?.pageRegions.isEmpty == false)
        print("Verified structural descriptions, restart and selection speech")
    }

    @MainActor static func checkImageDescriptions(_ url: URL) async throws {
        let reader = try PDFReadingDocument(data: Data(contentsOf: url))
        let speech = try ReaderPDFNarration(document: reader, page: 1, selection: nil, wholeParagraphs: true).stream()
        var position = speech.position
        let expected = ["Clipped image", "Nested image", "Body", "Inline image"]
        for (i, text) in expected.enumerated() {
            guard let part = try await speech.load(position) else { fatalError("Missing tagged image at \(i)") }
            precondition(part.text == text && part.start.section == (i == 0 ? 0 : 1), "Unexpected speech: \(part)")
            precondition(!part.pageRegions.isEmpty)
            if i == 0 { precondition(part.pageRegions == [CGRect(x: 8, y: 36, width: 12, height: 9)]) }
            if i == 1 { precondition(part.pageRegions == [CGRect(x: 24, y: 32, width: 20, height: 20)]) }
            if i == 3 { precondition(part.pageRegions == [CGRect(x: 45, y: 52, width: 12, height: 8)]) }
            position = part.end
        }
        let done = try await speech.load(position)
        precondition(done == nil)
        let page = try await reader.text(2)
        let selected = try ReaderPDFNarration(document: reader, page: 2, selection: page.passage(utf16: [0..<4]),
                                              wholeParagraphs: true).stream()
        let segment = try await selected.load(selected.position)
        precondition(segment?.text == "Body")
        print("Verified tagged image speech, clipping, mixed reading order and selection")
    }

    static func main() async throws {
        try await checkTaggedOrder(CommandLine.arguments[1])
        let directory = URL(fileURLWithPath: CommandLine.arguments[1]).deletingLastPathComponent()
        try await checkDescriptions(directory.appendingPathComponent("tagged-description.pdf"))
        try await checkImageDescriptions(directory.appendingPathComponent("tagged-images.pdf"))
        for path in CommandLine.arguments.dropFirst(2) {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let rich = try DocumentText.pdf(data: data, identity: path, revision: "1")
            let plain = try DocumentText.pdf(data: data, identity: path, revision: "1", formatting: false)
            var bytes = 0
            for index in 0..<rich.count {
                let unit = try await rich.unit(at: index)
                let text = try await plain.unit(at: index).content
                let formatted = try String(unit.attributedContent.characters)
                let chunks = try await plain.chunks(in: index, maxUTF8Bytes: 512)
                let rebuilt = chunks.map { $0.separatorBefore + $0.text }.joined()
                precondition(formatted == text && text == rebuilt, "\(path) page \(index + 1)")
                if let chunk = chunks.first {
                    let resolved = try await rich.resolve(chunk.anchor)
                    precondition(resolved == chunk.text)
                }
                bytes += text.utf8.count
            }
            precondition(bytes > 0)
            print("SwiftTextPDF \(path) pages=\(rich.count) bytes=\(bytes)")
        }
    }
}
