import Foundation
import SwiftText
import SwiftTextPDF

@main struct PDFTextCheck {
    static func main() async throws {
        for path in CommandLine.arguments.dropFirst() {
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
