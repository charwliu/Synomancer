import Foundation

@main
struct BookTeXTests {
    static func reject<T>(line: UInt = #line, _ action: () throws -> T) {
        do { _ = try action(); fatalError("unexpected success", line: line) } catch {}
    }

    static func main() throws {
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
        let job = BookTeX.Request(id: UUID(), compiler: compiler, input: try .load(root))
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

        let provider = BookVersionFixture()
        let target = root.appending(path: "PDF-fixture")
        let kind = BookPublication.Kind.pdf(sourceSHA256: job.input.digest)
        let preview = try BookPublication.Preview.load(target, kind: kind, provider: provider)!
        let stale = preview.confirmReplacement()
        provider.editElsewhere()
        reject { try BookTeXPublication.publish(result, job: job, directory: root, replacing: stale) { true } }
        let wrongSource = try BookPublication.Preview.load(target, kind: .pdf(sourceSHA256: "changed"), provider: provider)!
        reject { try BookTeXPublication.publish(result, job: job, directory: root, replacing: wrongSource.confirmReplacement()) { true } }
        let approval = try BookPublication.Preview.load(target, kind: kind, provider: provider)!.confirmReplacement()
        reject { try BookTeXPublication.publish(result, job: job, directory: root, replacing: approval) { false } }
        precondition(provider.saved == nil)
        let replaced = try BookTeXPublication.publish(result, job: job, directory: root, replacing: approval) { true }
        precondition(replaced == target.appending(path: "main.pdf") && provider.saved?.files["main.pdf"] == original)
        reject { try BookTeXPublication.publish(result, job: job, directory: root, replacing: approval) { true } }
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
