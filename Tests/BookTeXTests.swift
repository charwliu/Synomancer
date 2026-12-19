import Foundation

@main
struct BookTeXTests {
    static func reject<T>(line: UInt = #line, _ action: () throws -> T) {
        do { _ = try action(); fatalError("unexpected success", line: line) } catch {}
    }

    private static func checkTaskTransfer(_ input: BookTeX.Input, in directory: URL) async throws {
        let url = directory.appending(path: "handoff.json")
        let id = UUID()
        let packets: [MacTaskTransfer] = [
            .init(id: id, kind: .completion, text: "原文", instruction: "润色"),
            .init(id: id, kind: .completionResult, text: "补全结果"),
            .init(id: id, kind: .codeReview, text: "检查输入验证"),
            .init(id: id, kind: .bookTeX, project: input)
        ]
        for packet in packets {
            try packet.encoded().write(to: url)
            let received = try await MacTaskTransfer.read(url)
            precondition(received.id == id && received.kind == packet.kind)
            precondition(received.text == packet.text && received.instruction == packet.instruction)
            precondition(received.project?.files == packet.project?.files)
        }
        let tampered = String(decoding: try packets[3].encoded(), as: UTF8.self)
            .replacingOccurrences(of: input.digest, with: "changed")
        try Data(tampered.utf8).write(to: url)
        do {
            _ = try await MacTaskTransfer.read(url)
            fatalError("Accepted a TeX request with an invalid digest")
        } catch {}
        reject { try MacTaskTransfer(id: id, kind: .completion, text: "原文").encoded() }
        let oversize = String(repeating: "x", count: MacTaskTransfer.textLimit + 1)
        reject { try MacTaskTransfer(id: id, kind: .codeReview, text: oversize).encoded() }
        try FileManager.default.removeItem(at: url)
        print("PASS Mac task files round trip and reject altered or oversized requests")
    }

    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let main = root.appending(path: "main.tex")
        let chapter = root.appending(path: "unit-1.tex")
        let source = #"\documentclass[a4paper,fontset=fandol]{ctexbook}\begin{document}\tableofcontents\input{unit-1}\end{document}"#
        try Data(source.utf8).write(to: main)
        try fm.createSymbolicLink(at: chapter, withDestinationURL: main)
        reject { try BookTeX.Input.load(root) }
        try fm.removeItem(at: chapter)
        try Data(#"\chapter{验证}中文测试"#.utf8).write(to: chapter)
        reject { try BookTeX.Input(files: ["main.tex": Data([1]), "../unit-1.tex": Data()]) }
        reject { try TeXRunner.register("/bin/echo") }
        let compiler = try TeXRunner.register("/Library/TeX/texbin/xelatex")
        let input = try BookTeX.Input.load(root)
        try await checkTaskTransfer(input, in: root)
        let job = BookTeX.Request(id: UUID(), compiler: compiler, input: input)
        let fake = BookTeX.Compiler(executable: compiler.executable, engineHash: "", driverHash: compiler.driverHash)
        reject { try TeXRunner().compile(.init(id: job.id, compiler: fake, input: job.input)) }
        let tampered = String(decoding: try JSONEncoder().encode(job.input), as: UTF8.self)
            .replacingOccurrences(of: job.input.digest, with: "changed")
        let bad = try JSONDecoder().decode(BookTeX.Input.self, from: Data(tampered.utf8))
        reject { try TeXRunner().compile(.init(id: job.id, compiler: compiler, input: bad)) }
        print("PASS source links, paths, tool pin and digest")

        let cancelled = TeXRunner()
        cancelled.cancel()
        reject { try cancelled.compile(job) }
        let runner = TeXRunner()
        let result = try runner.compile(job)
        precondition(runner.progress == 3 && result.error == nil)
        let url = try BookTeXPublication.publish(result, job: job, directory: root) { true }
        let original = try Data(contentsOf: url)
        precondition(original == result.pdf)
        let duplicate = try BookTeXPublication.publish(result, job: job, directory: root) { true }
        let saved = try Data(contentsOf: duplicate)
        precondition(duplicate != url && saved == original)
        try fm.removeItem(at: duplicate.deletingLastPathComponent())

        let delivery = root.appending(path: "ipad-delivery")
        try fm.createDirectory(at: delivery, withIntermediateDirectories: false)
        reject { try BookTeXPublication.publish(result, job: job, directory: delivery) { true } }
        reject { try BookTeXPublication.publish(result, job: job, directory: delivery, checkDirectorySource: false) { false } }
        let received = try BookTeXPublication.publish(result, job: job, directory: delivery, checkDirectorySource: false) { true }
        let receivedPDF = try Data(contentsOf: received)
        precondition(receivedPDF == original)
        try fm.removeItem(at: delivery)
        print("PASS iPad project delivery verifies PDF and authorization without a local source directory")

        let package = try BookTeXPublication.prepare(result, job: job)
        let confirmation = try BookTeXPublication.prepare(result, job: job)
        precondition(package == confirmation)
        let archive = try await BookCloudArchive.prepare(name: "PDF.zip", package: confirmation)
        let exported = try await BookCloudArchive.save(archive.archive, name: archive.name, in: root)
        let zip = try ReaderEPUBArchive(file: exported)
        for (key, bytes) in package.files {
            let read = try zip.data(for: key)
            precondition(bytes == read)
        }
        try fm.removeItem(at: exported)
        print("PASS deterministic rebuild and archive round trip of real PDF, compiler log and receipt")
        func rejectReplacement(_ approval: BookPublication.Approval, authorized: Bool = true) async {
            do {
                _ = try await package.replace(in: root, approval: approval) {
                    guard authorized else { throw CancellationError() }
                }
                fatalError("Unexpected replacement")
            } catch {}
        }
        let provider = BookVersionFixture()
        let target = root.appending(path: "PDF-fixture")
        let kind = BookPublication.Kind.pdf(sourceSHA256: job.input.digest)
        let preview = try await BookPublication.Preview.load(target, kind: kind, provider: provider)!
        let stale = preview.confirmReplacement()
        provider.editElsewhere()
        await rejectReplacement(stale)
        let wrongSource = try await BookPublication.Preview.load(target, kind: .pdf(sourceSHA256: "changed"), provider: provider)!
        await rejectReplacement(wrongSource.confirmReplacement())
        let approval = try await BookPublication.Preview.load(target, kind: kind, provider: provider)!.confirmReplacement()
        await rejectReplacement(approval, authorized: false)
        precondition(provider.saved == nil)
        let replaced = try await package.replace(in: root, approval: approval)
        precondition(replaced == target && provider.saved?.files["main.pdf"] == original)
        await rejectReplacement(approval)
        print("PASS simulated PDF version conflict, source binding, revocation, confirmed replacement and replay rejection")

        var visits = 0
        reject {
            try BookTeXPublication.publish(result, job: job, directory: root) {
                visits += 1
                if visits == 2 {
                    let stage = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                        .first { $0.lastPathComponent.hasPrefix(".publish-") }!
                    let staged = stage.appending(path: "main.pdf")
                    try fm.removeItem(at: staged)
                    try fm.createSymbolicLink(at: staged, withDestinationURL: url)
                }
                return true
            }
        }
        precondition(visits == 2)
        print("PASS staged PDF symlink rejected even with identical bytes")
        print("PASS actual Chinese XeLaTeX A4, cancellation and exclusive publication")

        let retry = BookTeX.Request(id: UUID(), compiler: compiler, input: job.input)
        reject { try BookTeXPublication.validate(result, job: retry) }
        var copy = result
        copy.id = retry.id
        let second = copy
        reject { try BookTeXPublication.publish(second, job: retry, directory: root) { false } }
        var checks = 0
        reject {
            try BookTeXPublication.publish(second, job: retry, directory: root) {
                checks += 1
                let names = try fm.contentsOfDirectory(atPath: root.path)
                precondition(names.contains { $0.hasPrefix(".publish-") } == (checks == 2))
                return checks == 1
            }
        }
        precondition(checks == 2)
        try Data("changed".utf8).write(to: chapter)
        reject { try BookTeXPublication.publish(second, job: retry, directory: root) { true } }
        func run(_ text: String) throws -> (BookTeX.Request, BookTeX.Response) {
            let input = try BookTeX.Input(files: ["main.tex": Data(text.utf8)])
            let request = BookTeX.Request(id: UUID(), compiler: compiler, input: input)
            return (request, try runner.compile(request))
        }
        // An adjacent file exists but was never authorized as part of this job.
        let probe = #"""
        \documentclass[a4paper]{article}
        \usepackage[a4paper]{geometry}
        \begin{document}
        \ifnum\shellescape>0 \errmessage{Shell escape enabled}\fi
        \newread\probe
        \openin\probe=\#(chapter.path)
        \ifeof\probe Restricted\else\errmessage{Outside file available}\fi
        \end{document}
        """#
        let (isolated, restricted) = try run(probe)
        if restricted.error != nil { print(restricted.log.suffix(1200)) }
        _ = try BookTeXPublication.validate(restricted, job: isolated)
        print("PASS shell escape disabled and non-project file inaccessible")
        let (letter, wrong) = try run(#"\documentclass[letterpaper]{article}\usepackage[letterpaper]{geometry}\begin{document}Letter\end{document}"#)
        precondition(wrong.pdf != nil)
        reject { try BookTeXPublication.validate(wrong, job: letter) }
        let (_, failed) = try run(#"\undefinedcommand"#)
        precondition(failed.error != nil && failed.pdf == nil && !failed.log.isEmpty)
        let after = try Data(contentsOf: url)
        let entries = try fm.contentsOfDirectory(atPath: root.path)
        precondition(after == original && entries.count == 3)
        print("PASS stale reply, revocation, edited source, Letter, compiler failure and old PDF preservation")
    }
}
