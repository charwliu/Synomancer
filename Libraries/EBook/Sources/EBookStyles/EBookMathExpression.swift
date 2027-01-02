/**
 * @file EBookMathExpression.swift
 * @brief 定义章节内数学公式载体、MathML 抽象语法树表示及解析器。
 */

import PublicationCore
import Foundation
import SwiftMathCore

/**
 * @brief 描述章节正文中的单个嵌入式或块级数学公式条目。
 */
public struct EBookFormula: Sendable {
    /// @brief 该公式在章节逻辑文本中占据的 UTF-16 范围。
    public let range: Range<Int>
    /// @brief 是否以独立展示块（`display="block"`）模式排版；`false` 表示行内公式。
    public let display: Bool
    /// @brief 解析得到的原生数学表达式语法树；无法解析时为 `nil`。
    public let expression: EBookMathExpression?
    /// @brief 当 MathML 无法渲染时使用的可选回退图像资源引用。
    public let fallbackImage: EBookReference?
    /// @brief 面向无障碍朗读、复制或文本回退的公式线性描述文本。
    public let description: String
}

/// @brief 统一重导出自 `SwiftMathCore` 的数学表达式抽象语法树类型。
public typealias EBookMathExpression = SwiftMathCore.EBookMathExpression

extension EBookMathExpression {
    /**
     * @brief 将 MathML XML 根节点解析为 `EBookMathExpression` 语法树。
     *
     * 解析过程受节点数（2048）、文本量（8192 UTF-16 单元）和递归深度（48）上限保护，并支持协作式任务取消。
     *
     * @param root MathML 标记树的根节点。
     * @return 解析成功的数学表达式；遇到不受支持的标签、结构非法或超出安全上限时返回 `nil`。
     * @throws `CancellationError` 当解析任务被取消时抛出。
     */
    public static func parse(_ root: EBookMarkup.Node) throws -> Self? {
        var parser = Parser()
        return try parser.read(root, depth: 0)
    }

    /**
     * @brief 带资源预算限制的 Presentation MathML 递归解析器。
     */
    private struct Parser {
        /// @brief 剩余允许访问的最大 MathML 节点预算。
        var remainingNodes = 2048
        /// @brief 剩余允许累计的最大词元 UTF-16 字符数预算。
        var remainingText = 8192

        /**
         * @brief 递归解析单个 MathML 节点及其子树。
         *
         * @param node 当前待解析的标记节点。
         * @param depth 当前递归深度（上限 48）。
         * @return 对应的 `EBookMathExpression`；节点不受支持或超限时返回 `nil`。
         * @throws `CancellationError` 当任务被取消时抛出。
         */
        mutating func read(_ node: EBookMarkup.Node, depth: Int) throws -> EBookMathExpression? {
            try Task.checkCancellation()
            remainingNodes -= 1
            guard remainingNodes >= 0, depth <= 48 else { return nil }
            let name = node.name.lowercased()
            let children = node.children
            switch name {
            case "mi", "mn", "mo", "mtext", "ms":
                guard children.isEmpty else { return nil }
                let text = node.rawText.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                remainingText -= text.utf16.count
                guard remainingText >= 0 else { return nil }
                let font: TokenStyle
                switch node.attributes["mathvariant"] {
                case "bold", "bold-italic": font = .bold
                case "italic": font = .italic
                case "normal": font = name == "mo" ? .operation : .text
                default: font = name == "mi" && text.count == 1 ? .identifier : name == "mo" ? .operation : .text
                }
                let value = name == "ms"
                    ? (node.attributes["lquote"] ?? "“") + text + (node.attributes["rquote"] ?? "”") : text
                return .token(value, font)
            case "mspace":
                let width = node.attributes["width"] ?? "0"
                let value = width.hasSuffix("em") ? Double(width.dropLast(2)) : Double(width).map { $0 / 16 }
                let finite = value.flatMap { $0.isFinite ? $0 : nil } ?? 0
                return .space(min(8, max(0, finite)))
            case "semantics":
                guard let presentation = children.first, !["annotation", "annotation-xml"].contains(presentation.name.lowercased()) else { return nil }
                return try read(presentation, depth: depth + 1)
            case "mtable":
                var rows: [[EBookMathExpression]] = []
                var styles: [[CellStyle]] = []
                guard !children.isEmpty else { return nil }
                let tableAlignments = alignments(node)
                for child in children {
                    try Task.checkCancellation()
                    guard child.name.lowercased() == "mtr", !child.children.isEmpty,
                          child.children.allSatisfy({ $0.name.lowercased() == "mtd" }),
                          let row = try parseChildren(child.children, depth: depth + 1) else { return nil }
                    rows.append(row)
                    let rowAlignments = alignments(child)
                    var column = 0
                    styles.append(child.children.map { cell in
                        let alignment = alignments(cell).first ?? rowAlignments.element(for: column)
                            ?? tableAlignments.element(for: column) ?? .center
                        let style = CellStyle(alignment: alignment, columnSpan: Int(cell.attributes["columnspan"] ?? "") ?? 1)
                        column += style.columnSpan
                        return style
                    })
                }
                return .matrix(rows, cellStyles: styles)
            default: break
            }
            guard let contents = try parseChildren(children, depth: depth) else { return nil }
            switch name {
            case "math", "mrow", "mstyle", "mtd": return .group(contents)
            case "mfrac" where contents.count == 2:
                let thickness = node.attributes["linethickness"] ?? "100%"
                let rule: Double
                if thickness.hasSuffix("%"), let value = Double(thickness.dropLast()), value.isFinite {
                    rule = min(4, max(0, value / 100))
                } else { rule = thickness == "0" ? 0 : 1 }
                return .fraction(contents[0], contents[1], rule: rule)
            case "msqrt" where !contents.isEmpty: return .radical(.group(contents), index: nil)
            case "mroot" where contents.count == 2: return .radical(contents[0], index: contents[1])
            case "msub" where contents.count == 2: return .script(contents[0], sub: contents[1], sup: nil)
            case "msup" where contents.count == 2: return .script(contents[0], sub: nil, sup: contents[1])
            case "msubsup" where contents.count == 3: return .script(contents[0], sub: contents[1], sup: contents[2])
            case "munder" where contents.count == 2: return .limits(contents[0], below: contents[1], above: nil)
            case "mover" where contents.count == 2: return .limits(contents[0], below: nil, above: contents[1])
            case "munderover" where contents.count == 3: return .limits(contents[0], below: contents[1], above: contents[2])
            case "mfenced":
                let separators = Array((node.attributes["separators"] ?? ",").filter { !$0.isWhitespace })
                var group: [EBookMathExpression] = []
                for (index, value) in contents.enumerated() {
                    if index > 0, !separators.isEmpty { group.append(.token(String(separators[min(index - 1, separators.count - 1)]), .operation)) }
                    group.append(value)
                }
                return .fenced(.group(group), open: node.attributes["open"] ?? "(", close: node.attributes["close"] ?? ")")
            default: return nil
            }
        }

        private func alignments(_ node: EBookMarkup.Node) -> [CellStyle.Alignment] {
            (node.attributes["columnalign"] ?? "").split(whereSeparator: \.isWhitespace)
                .compactMap { CellStyle.Alignment(rawValue: String($0)) }
        }

        /**
         * @brief 按顺序解析一组子节点，任一子节点解析失败则整体返回 `nil`。
         *
         * @param children 子标记节点数组。
         * @param depth 父节点递归深度。
         * @return 子表达式数组；若任一子节点失败则返回 `nil`。
         * @throws `CancellationError` 当任务被取消时抛出。
         */
        private mutating func parseChildren(_ children: [EBookMarkup.Node], depth: Int) throws -> [EBookMathExpression]? {
            var result: [EBookMathExpression] = []
            for child in children {
                guard let expression = try read(child, depth: depth + 1) else { return nil }
                result.append(expression)
            }
            return result
        }
    }
}

private extension Array where Element == EBookMathExpression.CellStyle.Alignment {
    func element(for column: Int) -> Element? {
        indices.contains(column) ? self[column] : last
    }
}
