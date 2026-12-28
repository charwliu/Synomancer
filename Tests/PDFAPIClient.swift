import AppKit
#if REFERENCE_PDFKIT
import PDFKit
#else
import PDFPageProgram
#endif

// Keep all calls below identical for the system and independent clients.
@main struct PDFAPIClient {
    static func fixture() -> Data {
        let text = "BT /F 13 Tf 30 90 Td (Alpha beta) Tj 0 -26 Td (Gamma) Tj ET"
        let other = "BT /F 13 Tf 30 90 Td (Delta) Tj ET"
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Count 2 /Kids [3 0 R 4 0 R] /MediaBox [0 0 200 150] /Resources << /Font << /F 5 0 R >> >> >>",
            "<< /Type /Page /Parent 2 0 R /CropBox [10 15 190 130] /Rotate 90 /Contents 6 0 R >>",
            "<< /Type /Page /Parent 2 0 R /Contents 7 0 R >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "<< /Length \(text.utf8.count) >>\nstream\n\(text)\nendstream",
            "<< /Length \(other.utf8.count) >>\nstream\n\(other)\nendstream"
        ]
        var data = Data("%PDF-1.7\n".utf8)
        var xref = "xref\n0 8\n0000000000 65535 f \n"
        for (i, object) in objects.enumerated() {
            xref += String(format: "%010d 00000 n \n", data.count)
            data.append(Data("\(i + 1) 0 obj\n\(object)\nendobj\n".utf8))
        }
        data.append(Data("\(xref)trailer\n<< /Size 8 /Root 1 0 R >>\nstartxref\n\(data.count)\n%%EOF\n".utf8))
        return data
    }

    static func verify(_ file: URL) {
        let doc = PDFDocument(url: file)!
        let first = doc.page(at: 0)!
        let annotation = first.annotations.first { $0.contents == "Review 复核" }!
        precondition(annotation.page === first && annotation.type == "Highlight")
        precondition(annotation.bounds.contains(CGPoint(x: 44, y: 93)))
        precondition(first.annotation(at: CGPoint(x: 44, y: 93)) != nil)
        annotation.contents = "Updated"
        let edited = PDFDocument(data: doc.dataRepresentation()!)!
        precondition(edited.page(at: 0)!.annotations.contains { $0.contents == "Updated" })
        first.removeAnnotation(annotation)
        let removed = PDFDocument(data: doc.dataRepresentation()!)!
        precondition(removed.page(at: 0)!.annotations.isEmpty)
    }

    static func main() {
        let args = CommandLine.arguments
        let output = URL(fileURLWithPath: args[1])
        if args.count == 3 { verify(output); return }
        let doc = PDFDocument(data: fixture())!
        precondition(doc.pageCount == 2 && !doc.isLocked && doc.allowsCopying)
        let first = doc.page(at: 0)!, last = doc.page(at: 1)!
        precondition(first.document === doc && first === doc.page(at: 0))
        precondition(doc.index(for: first) == 0 && doc.index(for: last) == 1)
        precondition(first.rotation == 90 && first.bounds(for: .cropBox) == CGRect(x: 10, y: 15, width: 180, height: 115))
        let matches = doc.findString("ALPHA", withOptions: [.caseInsensitive])
        precondition(matches.count == 1)
        let hit = matches[0]
        let range = hit.range(at: 0, on: first)
        precondition(hit.string == "Alpha" && range == NSRange(location: 0, length: 5))
        precondition(hit.numberOfTextRanges(on: first) == 1 && hit.pages.first === first)
        let bounds = hit.bounds(for: first)
        precondition(abs(bounds.minX - 30) < 1 && bounds.contains(CGPoint(x: 44, y: 93)))
        let box = first.characterBounds(at: 1)
        let point = CGPoint(x: box.midX, y: box.midY)
        precondition(first.characterIndex(at: point) == 1)
        precondition(first.selectionForWord(at: point)?.string == "Alpha")
        precondition(first.selectionForLine(at: point)?.string?.contains("Alpha beta") == true)
        precondition(first.selection(for: range)?.string == hit.string)
        let full = first.selection(for: first.bounds(for: .cropBox))!
        precondition(full.selectionsByLine().count == 2)
        let across = doc.selection(from: first, atCharacterIndex: 0, to: last, atCharacterIndex: 4)!
        precondition(across.pages.count == 2 && across.string?.contains("Delta") == true)
        let mark = PDFAnnotation(bounds: bounds, forType: .highlight, withProperties: nil)
        mark.color = .yellow
        mark.contents = "Review 复核"
        first.addAnnotation(mark)
        precondition(first.annotations.contains { $0 === mark })
        precondition(doc.write(to: output))
        verify(output)
        print(doc.pageCount, first.rotation, range.location, range.length, hit.string!, full.selectionsByLine().count,
              across.pages.count, mark.contents!)
    }
}
