import PDFCatalogCore
import CoreGraphics
import Foundation

/// Compile with the catalog source alone to audit the actual import path
/// separately from legacy annotation migration and Reader UI dependencies.
@main struct PDFCatalogCheck {
    static func main() throws {
        let paths = CommandLine.arguments.dropFirst()
        precondition(!paths.isEmpty)
        for path in paths {
            guard let document = PDFCatalogSource(url: URL(fileURLWithPath: path)),
                  document.pageCount > 0, document.cover != nil else { throw CocoaError(.fileReadCorruptFile) }
            let links = try document.containsOnlyLinks()
            print("catalog pages", document.pageCount, "links only", links)
            if let output = ProcessInfo.processInfo.environment["PDF_READING_OUTPUT"] {
                let copy = URL(fileURLWithPath: output).appending(path: document.url.lastPathComponent)
                let saved = PDFCatalogSource(url: copy)!
                let result = try saved.inspection()
                precondition(result.hasLibraryAnnotations && result.allowsEditing && saved.pageCount == document.pageCount)
                var checked = false
                for page in 1...saved.pageCount {
                    var items = [PDFCatalogAnnotation]()
                    try saved.forEachAnnotation(on: page) { item, _ in items.append(item) }
                    guard items.count >= 8 else { continue }
                    let batch = Array(items.suffix(8))
                    guard batch[1].contents == "复核 ✓" else { continue }
                    precondition(batch.map(\.subtype) == ["Highlight", "Text", "Ink", "FreeText", "Circle",
                                                         "Line", "PolyLine", "Polygon"])
                    precondition(batch[3].contents == "注释 PDF" && Set(batch.map(\.identity)).count == 8)
                    precondition(batch.allSatisfy { !$0.bounds.isEmpty })
                    checked = true
                }
                precondition(checked)
                print("Verified catalog annotation import", document.url.lastPathComponent)
            }
        }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for password in [nil, "", "test-reader"] as [String?] {
            var box = CGRect(x: 0, y: 0, width: 500, height: 700)
            var settings: [CFString: Any] = [kCGPDFContextTitle: "书名", kCGPDFContextAuthor: "Author"]
            if let password {
                settings[kCGPDFContextOwnerPassword] = "test-owner"
                settings[kCGPDFContextUserPassword] = password
            }
            let file = root.appending(path: UUID().uuidString + ".pdf")
            let canvas = CGContext(file as CFURL, mediaBox: &box, settings as CFDictionary)!
            canvas.beginPDFPage(nil)
            canvas.fill(box)
            canvas.setURL(URL(string: "https://example.com")! as CFURL, for: box)
            canvas.endPDFPage()
            canvas.closePDF()
            let source = PDFCatalogSource(url: file)!
            let locked = password?.isEmpty == false
            if let reference = source.documentRef {
                let direct = try PDFCatalogInspection(reference)
                precondition(direct.linksOnly == (password == nil))
            }
            precondition(source.isEncrypted == (password != nil) && source.isLocked == locked)
            precondition(source.permitsUnencryptedCopying == (password == nil))
            precondition(source.pageCount == (locked ? 0 : 1))
            precondition((source.cover == nil) == (password != nil))
            let onlyLinks = try source.containsOnlyLinks()
            precondition(onlyLinks == (password == nil))
            let decision = try source.inspection()
            precondition(decision.allowsEditing == (password == nil) && decision.linksOnly == onlyLinks)
            precondition(source.title == (locked ? nil : "书名"))
            precondition(source.author == (locked ? nil : "Author"))
        }
        print("Independent PDF catalog validation passed")
    }
}
