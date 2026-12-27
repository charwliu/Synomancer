import Foundation
import PDFPageProgram

/// Compile the production script runner and localization helper without the
/// legacy reader. Use the actual invoice saved by the engine regression.
@main struct PDFScriptCheck {
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let input = root.appending(path: "invoice.pdf")
        let original = try Data(contentsOf: input)
        let runner = ReaderPDFScriptRunner()
        let plan = try await runner.preview(source: input, title: "Invoice", script: """
            if (pdf.getField("Tax").value !== "3.20") throw Error("wrong source");
            pdf.setField("Amount", "17.50");
            """)
        precondition(plan.changes.map(\.name) == ["Amount"])
        precondition(plan.displayedChanges.map(\.name) == ["Amount", "Tax", "Total"])
        let output = try await runner.export(plan)
        let copy = root.appending(path: "scripted-invoice.pdf")
        try output.write(to: copy, options: .atomic)
        let reopened = try await PDFEditingDocument(data: Data(contentsOf: copy)).formSnapshot()
        precondition(reopened.values == ["Amount": "17.50", "Total": "35", "Tax": "1.75"])
        let source = try Data(contentsOf: input)
        precondition(source == original && output.starts(with: original))
        do {
            _ = try await runner.preview(source: input, title: "Invoice", script: #"pdf.setField("Amount", "1.234");"#)
            preconditionFailure("Invalid input accepted")
        } catch ReaderPDFScriptRunner.Failure.invalidField("Amount") {}
        print("Independent PDF script preview and export verified")
        for path in CommandLine.arguments.dropFirst(2) {
            let url = URL(fileURLWithPath: path)
            let bytes = try Data(contentsOf: url)
            let before = try await PDFEditingDocument(data: bytes).formSnapshot()
            let rotation = try await runner.preview(source: url, title: url.lastPathComponent, script: """
                pdf.rotatePage(1, 90);
                if (pdf.pageCount > 1) pdf.rotatePage(pdf.pageCount, -90);
                """)
            var expected = before.rotations
            expected[0] = (expected[0] + 90) % 360
            if expected.count > 1 {
                let last = expected.count - 1
                expected[last] = (expected[last] + 270) % 360
            }
            let rotated = try await runner.export(rotation)
            let destination = root.appending(path: "script-" + url.lastPathComponent)
            try rotated.write(to: destination, options: .atomic)
            let result = try await PDFEditingDocument(data: Data(contentsOf: destination)).formSnapshot()
            precondition(result.rotations == expected && result.values == before.values)
            let unchanged = try Data(contentsOf: url)
            precondition(unchanged == bytes && rotated.starts(with: bytes))
            print("Verified script rotations", expected.count, url.lastPathComponent)
        }
    }
}
