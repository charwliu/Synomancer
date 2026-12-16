import CoreGraphics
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

    private static func math(_ expression: BookTranslation.Formula) -> String {
        func group(_ value: BookTranslation.Formula) -> String { "{" + math(value) + "}" }
        func scripts(_ lower: BookTranslation.Formula?, _ upper: BookTranslation.Formula?) -> String {
            (lower.map { "_" + group($0) } ?? "") + (upper.map { "^" + group($0) } ?? "")
        }
        switch expression {
        case .atom(let value):
            let symbols = ["−": "-", "×": "\\times ", "÷": "\\div ", "≤": "\\leq ", "≥": "\\geq ",
                           "≠": "\\neq ", "∞": "\\infty ", "π": "\\pi ", "∑": "\\sum ", "∫": "\\int "]
            if let symbol = symbols[value] { return symbol }
            if value.wholeMatch(of: /[A-Za-z0-9.,+=()<>:\/-]+/) != nil { return value }
            return "\\text{" + escape(value) + "}"
        case .space: return "\\,"
        case .group(let values): return values.map(math).joined()
        case let .fraction(a, b, line):
            return (line ? "\\frac" : "\\genfrac{}{}{0pt}{}") + group(a) + group(b)
        case let .radical(value, index):
            return "\\sqrt" + (index.map { "[" + group($0) + "]" } ?? "") + group(value)
        case .overline(let value): return "\\overline" + group(value)
        case let .script(value, lower, upper): return group(value) + scripts(lower, upper)
        case let .limits(value, lower, upper): return "\\mathop" + group(value) + "\\limits" + scripts(lower, upper)
        case .matrix(let rows):
            let body = rows.map { $0.map(math).joined(separator: " & ") }.joined(separator: " \\\\ ")
            // amsmath's matrix environment defaults to ten columns.
            if let width = rows.map(\.count).max(), width > 10 {
                return "\\begin{array}{" + String(repeating: "c", count: width) + "}" + body + "\\end{array}"
            }
            return "\\begin{matrix}" + body + "\\end{matrix}"
        }
    }

    private static func render(_ block: BookTranslation.Block, stage: URL) throws -> String {
        let text = escape(block.translation ?? "【缺少正文】")
        guard let layout = block.structure else { return text }
        switch layout.kind {
        case .paragraph: return text
        case .heading: return "\\subsection*{" + text + "}"
        case .listItem: return "\\hangindent=1.5em\\textbullet{}\\quad " + text
        case .caption: return "{\\small\\textbf{图表说明}\\quad " + text + "}"
        case .note: return "{\\footnotesize\\textbf{原注}\\quad " + text + "}"
        case .tableCell: return "\\textbf{表格单元}\\quad " + text
        case .figure, .equation:
            if let formula = layout.formula {
                let value = math(formula)
                return layout.inline ? "\\(" + value + "\\)" : "\\[" + value + "\\]"
            }
            if let data = layout.png {
                let name = "assets/figure-\(block.id + 1).png"
                try data.write(to: stage.appending(path: name), options: .withoutOverwriting)
                let graphics = "\\includegraphics[width=0.82\\linewidth,height=0.55\\textheight,keepaspectratio]{" + name + "}"
                return "\\begin{center}" + graphics + "\\end{center}"
            }
            return escape(block.originalText + "（待核对）")
        }
    }

    private static func table(_ blocks: ArraySlice<BookTranslation.Block>, columns: Int,
                              layout: BookTranslation.Structure.Cell.Placement,
                              destinations: Set<Int>, links: (BookTranslation.Block) -> String) throws -> String {
        var grid = Array(repeating: Array(repeating: "", count: columns), count: layout.rows)
        var keep = Set<Int>()
        var notes = ""
        var repeatRows = layout.headerRows
        for block in blocks {
            try Task.checkCancellation()
            guard let structure = block.structure, let p = structure.cell?.placement else { throw TranslationFailure("缺少表格坐标。") }
            let target = destinations.contains(block.id)
            // A repeated PDF destination would make a cross-reference ambiguous.
            if target && p.row < layout.headerRows { repeatRows = 0 }
            let anchor = target ? "\\hypertarget{block\(block.id)}{}" : ""
            let content = escape(block.translation ?? "【缺少正文】")
            let style = p.header ? "l,font=\\bfseries" : "l"
            let command = "\\SetCell[r=\(p.rowSpan),c=\(p.columnSpan)]{\(style)}"
            grid[p.row][p.column] = command + " {" + anchor + content + links(block) + "}"
            for row in p.row..<(p.row + p.rowSpan - 1) { keep.insert(row) }
            notes += "% block \(block.id) sha256 \(block.digest) utf16=\(structure.offset) row=\(p.row + 1) column=\(p.column + 1)\n"
        }
        let spec = String(repeating: "X[l]", count: columns)
        var output = notes + "\\begin{longtblr}[entry=none,label=none]{colspec={\(spec)},hlines,vlines,rowhead=\(repeatRows)}\n"
        for (row, entries) in grid.enumerated() {
            output += entries.joined(separator: " & ") + (keep.contains(row) ? " \\\\*\n" : " \\\\\n")
        }
        return output + "\\end{longtblr}\n"
    }

    static func publish(_ job: BookTranslation, blocks: [BookTranslation.Block], parent: URL,
                        edition requested: String = "未校对稿", digest: String? = nil,
                        catalog: BookTranslation.Catalog? = nil) throws -> URL {
        let coverage = try BookTranslationCoverage(job: job, blocks: blocks, catalog: catalog)
        let edition = requested == "校对稿" && coverage.needsReview ? "修订稿 · 待核对" : requested
        guard job.phase == .draft, blocks.count == job.total, blocks.enumerated().allSatisfy({
            $0.offset == $0.element.id && $0.element.unit >= 0 && ($0.element.fixed || $0.element.translation != nil || $0.element.issue != nil)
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
        // Only generated numeric destinations reach TeX. Model output and book URLs
        // never supply a command, filename or destination name.
        var destinations = Set<Int>()
        for block in blocks {
            for ref in block.structure?.references ?? [] {
                destinations.insert(ref.target)
            }
        }
        var printedNotes = Set<Int>()
        func links(_ block: BookTranslation.Block) -> String {
            var result = ""
            for ref in block.structure?.references ?? [] {
                let target = blocks[ref.target]
                let label = ref.footnote ? "原注" : (target.structure?.kind == .figure ? "原图" : "见第 \(target.unit + 1) 节")
                let jump = "\\hyperlink{block\(ref.target)}{" + label + "}"
                if ref.footnote && printedNotes.insert(ref.target).inserted {
                    result += "\\footnote{" + jump + " " + escape(target.draftText) + "}"
                } else {
                    result += "\\textsuperscript{[" + jump + "]}"
                }
            }
            return result
        }
        let tables = blocks.contains { $0.structure?.cell?.placement != nil }
        var main = #"""
        \documentclass[UTF8,oneside,a4paper,fontset=fandol]{ctexbook}
        \usepackage{graphicx,amsmath,longtable}
        \#(tables ? "\\usepackage{tabularray}\n\\renewcommand{\\tblrcontheadname}{（续表）}\n\\renewcommand{\\tblrcontfootname}{下页续表}" : "")
        \#(destinations.isEmpty ? "" : "\\usepackage[hidelinks]{hyperref}")
        \title{\#(escape(job.title))}
        \author{本机翻译 · \#(escape(edition))}
        \date{}
        \begin{document}
        \maketitle
        \pagestyle{plain}
        \tableofcontents
        \clearpage
        """# + "\n"
        let checklist = [edition + "。图表、公式、脚注和版式请对照底本核实。"] + coverage.checklist(blocks)
        for (unit, group) in Dictionary(grouping: blocks, by: \.unit).sorted(by: { $0.key < $1.key }) {
            let file = "unit-\(unit + 1).tex"
            main += "\\input{\(file)}\n"
            var body = "\\section*{原书第 \(unit + 1) 页或节}\n\\addcontentsline{toc}{section}{第 \(unit + 1) 单元}\n"
            var continuing = false
            for (i, block) in group.enumerated() {
                try Task.checkCancellation()
                if let cell = block.structure?.cell, let layout = cell.placement {
                    if cell.position == 0 {
                        body += try table(group[i..<(i + cell.count)], columns: cell.columns,
                                          layout: layout, destinations: destinations, links: links)
                    }
                    continue
                }
                let offset = block.structure.map { layout in
                    if let rect = layout.pdfRegion {
                        return " pdf=\(rect.minX),\(rect.minY),\(rect.width),\(rect.height) kind=\(layout.kind.rawValue)"
                    }
                    return " utf16=\(layout.offset) kind=\(layout.kind.rawValue)"
                } ?? ""
                body += "% block \(block.id) sha256 \(block.digest)\(offset)\n"
                let anchor = destinations.contains(block.id) ? "\\hypertarget{block\(block.id)}{}" : ""
                if let cell = block.structure?.cell, (1...4).contains(cell.columns) {
                    if cell.position == 0 {
                        let width = ["", "0.90", "0.43", "0.28", "0.20"][cell.columns]
                        let columns = String(repeating: "p{" + width + "\\linewidth}", count: cell.columns)
                        body += "\\begin{longtable}{" + columns + "}\\hline\n"
                    }
                    body += "{" + anchor + escape(block.translation ?? "【缺少正文】") + links(block) + "}"
                    body += (cell.position + 1) % cell.columns == 0 ? #" \\ \hline"# + "\n" : " & "
                    if cell.position + 1 == cell.count { body += "\\end{longtable}\n" }
                    continue
                }
                let value = try render(block, stage: stage)
                let inline = block.structure?.inline == true && block.structure?.formula != nil
                let following = i + 1 < group.count ? group[i + 1].structure : nil
                let sameParagraph = block.structure?.paragraph != nil && block.structure?.paragraph == following?.paragraph
                let join = sameParagraph && ((inline && following?.kind == .paragraph) ||
                    (block.structure?.kind == .paragraph && following?.inline == true && following?.formula != nil))
                let standalone = block.fixed && !inline || block.structure?.kind == .heading
                if !continuing && !standalone { body += "\\noindent{}" }
                body += anchor + value + links(block) + (join ? " " : "\\par\n")
                continuing = join
            }
            try write(file, body)
        }
        try write("main.tex", main + "\\end{document}\n")
        try write("glossary.txt", job.config.glossary)
        try write("coverage.txt", coverage.manifest(blocks))
        try write("review.txt", checklist.joined(separator: "\n"))
        if let digest { try write("revision.txt", "SHA-256 · 修订稿段落清单\n" + digest + "\n") }
        try write("README.txt", "\(edition) · 任务 \(job.id) · 修订 \(job.revision)\n以 XeLaTeX 编译 main.tex 两次，禁用 shell escape。需要 ctexbook 和 Fandol。\(tables ? "表格还需要 tabularray。" : "")\n")
        try Task.checkCancellation()
        let target = parent.appending(path: "Translation-\(job.id)-\(UUID().uuidString.prefix(8))")
        try fm.moveItem(at: stage, to: target)
        return target
    }
}
