import Foundation

enum BookTranslationExport {
    static func escape(_ text: String) -> String {
        var output = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": output += #"\textbackslash{}"#
            case "^": output += #"\textasciicircum{}"#
            case "~": output += #"\textasciitilde{}"#
            case "{", "}", "%", "$", "#", "_", "&": output += "\\" + String(scalar)
            default: output += CharacterSet.controlCharacters.contains(scalar) ? " " : String(scalar)
            }
        }
        return output
    }

    static func publish(_ job: BookTranslation, blocks: [BookTranslation.Block], parent: URL,
                        edition: String = "未校对稿", digest: String? = nil) throws -> URL {
        guard job.phase == .draft, blocks.count == job.total, blocks.enumerated().allSatisfy({
            $0.offset == $0.element.id && $0.element.unit >= 0 && ($0.element.translation != nil || $0.element.issue != nil)
        }) else { throw TranslationFailure("译书检查点不完整。") }
        let fm = FileManager.default
        let stage = parent.appending(path: ".draft-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        try fm.createDirectory(at: stage.appending(path: "assets"), withIntermediateDirectories: false)
        func write(_ name: String, _ text: String) throws {
            try Task.checkCancellation()
            try Data(text.utf8).write(to: stage.appending(path: name), options: .withoutOverwriting)
        }
        var main = #"""
        \documentclass[UTF8,oneside,a4paper,fontset=fandol]{ctexbook}
        \title{\#(escape(job.title))}
        \author{本机翻译 · \#(escape(edition))}
        \date{}
        \begin{document}
        \maketitle
        \pagestyle{plain}
        \tableofcontents
        \clearpage
        """# + "\n"
        var checklist = [edition + "。图表、公式、脚注和版式请对照底本核实。"]
        for (unit, group) in Dictionary(grouping: blocks, by: \.unit).sorted(by: { $0.key < $1.key }) {
            let file = "unit-\(unit + 1).tex"
            main += "\\input{\(file)}\n"
            var body = "\\section*{原书第 \(unit + 1) 页或节}\n\\addcontentsline{toc}{section}{第 \(unit + 1) 单元}\n"
            for block in group {
                body += "% block \(block.id) sha256 \(block.digest)\n"
                body += "\\noindent{}" + escape(block.translation ?? "【缺少正文】") + "\\par\n"
                if let issue = block.issue { checklist.append("\(file) · 段 \(block.id + 1) · \(issue)") }
            }
            try write(file, body)
        }
        try write("main.tex", main + "\\end{document}\n")
        try write("glossary.txt", job.config.glossary)
        try write("review.txt", checklist.joined(separator: "\n"))
        if let digest { try write("revision.txt", "SHA-256 · 修订稿段落清单\n" + digest + "\n") }
        try write("README.txt", "\(edition) · 任务 \(job.id) · 修订 \(job.revision)\n以 XeLaTeX 编译 main.tex 两次，禁用 shell escape。需要 ctexbook 和 Fandol。\n")
        try Task.checkCancellation()
        let target = parent.appending(path: "Translation-\(job.id)-\(UUID().uuidString.prefix(8))")
        try fm.moveItem(at: stage, to: target)
        return target
    }
}
