/**
 * @file EBookMathExpression.swift
 * @brief 定义章节内数学公式载体、MathML 抽象语法树表示及解析器。
 */

import PublicationCore
import Foundation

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

/**
 * @brief 表示 Presentation MathML 解析后得到的可排版数学表达式语法树。
 */
public indirect enum EBookMathExpression: Sendable {
    /**
     * @brief 数学符号词元的字形与排版样式。
     */
    public enum TokenStyle: Equatable, Sendable {
        /// @brief 常规正体文本或数字。
        case text
        /// @brief 数学变量标识符（通常为斜体）。
        case identifier
        /// @brief 粗体数学符号。
        case bold
        /// @brief 显式斜体数学符号。
        case italic
        /// @brief 数学运算符（附带运算符间距规则）。
        case operation
    }

    /**
     * @brief 分数（`mfrac`）的排版紧凑程度风格。
     */
    public enum FractionStyle: Sendable {
        /// @brief 根据所在行内/块级上下文自动选择分数风格。
        case automatic
        /// @brief 紧凑分式风格。
        case compact
        /// @brief 标准分式风格。
        case standard
        /// @brief 展示级大号分式风格。
        case display
    }

    /// @brief 叶子词元节点，包含文本与排版样式（对应 `mi`/`mn`/`mo`/`mtext`/`ms`）。
    case token(String, TokenStyle)
    /// @brief 顺序水平排列的子表达式组合（对应 `math`/`mrow`/`mstyle`/`mtd` 等）。
    case group([Self])
    /// @brief 分数节点，包含分子、分母、分数线相对粗细与分式风格（对应 `mfrac`）。
    case fraction(Self, Self, rule: CGFloat, style: FractionStyle = .automatic)
    /// @brief 根式节点，包含被开方表达式与可选根指数（对应 `msqrt`/`mroot`）。
    case radical(Self, index: Self?)
    /// @brief 顶部横线修饰节点。
    case overline(Self)
    /// @brief 带有左右定界符括号包裹的表达式节点。
    case fenced(Self, open: String, close: String)
    /// @brief 上下标节点，包含底数及可选下标/上标（对应 `msub`/`msup`/`msubsup`）。
    case script(Self, sub: Self?, sup: Self?)
    /// @brief 上下限节点，包含基项及可选下方/上方标注（对应 `munder`/`mover`/`munderover`）。
    case limits(Self, below: Self?, above: Self?)
    /// @brief 二维矩阵或对齐表节点（对应 `mtable`/`mtr`/`mtd`）。
    case matrix([[Self]])
    /// @brief 显式水平空白间距节点，单位为 `em`（对应 `mspace`）。
    case space(CGFloat)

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
     * @brief 将当前数学表达式树展平为可读的纯文本线性表示。
     *
     * 用于无障碍朗读、全文搜索索引或回退文本生成。
     */
    public var linearText: String {
        switch self {
        case .token(let text, _): return text
        case .group(let children): return children.map(\.linearText).joined()
        case let .fraction(numerator, denominator, _, _): return "(\(numerator.linearText))/(\(denominator.linearText))"
        case let .radical(content, index):
            return index.map { "root(\($0.linearText), \(content.linearText))" } ?? "sqrt(\(content.linearText))"
        case .overline(let content): return "overline(\(content.linearText))"
        case let .fenced(content, open, close): return open + content.linearText + close
        case let .script(base, sub, sup), let .limits(base, sub, sup):
            return base.linearText + (sub.map { "_(\($0.linearText))" } ?? "") + (sup.map { "^(\($0.linearText))" } ?? "")
        case .matrix(let rows):
            return "[" + rows.map { "[" + $0.map(\.linearText).joined(separator: ", ") + "]" }.joined(separator: "; ") + "]"
        case .space: return " "
        }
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
                return .space(CGFloat(min(8, max(0, finite))))
            case "semantics":
                guard let presentation = children.first, !["annotation", "annotation-xml"].contains(presentation.name.lowercased()) else { return nil }
                return try read(presentation, depth: depth + 1)
            case "mtable":
                var rows: [[EBookMathExpression]] = []
                guard !children.isEmpty else { return nil }
                for child in children {
                    try Task.checkCancellation()
                    guard child.name.lowercased() == "mtr", !child.children.isEmpty,
                          child.children.allSatisfy({ $0.name.lowercased() == "mtd" }),
                          let row = try parseChildren(child.children, depth: depth + 1) else { return nil }
                    rows.append(row)
                }
                return .matrix(rows)
            default: break
            }
            guard let contents = try parseChildren(children, depth: depth) else { return nil }
            switch name {
            case "math", "mrow", "mstyle", "mtd": return .group(contents)
            case "mfrac" where contents.count == 2:
                let thickness = node.attributes["linethickness"] ?? "100%"
                let rule: CGFloat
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
                var group: [EBookMathExpression] = [.token(node.attributes["open"] ?? "(", .text)]
                for (index, value) in contents.enumerated() {
                    if index > 0, !separators.isEmpty { group.append(.token(String(separators[min(index - 1, separators.count - 1)]), .operation)) }
                    group.append(value)
                }
                group.append(.token(node.attributes["close"] ?? ")", .text))
                return .group(group)
            default: return nil
            }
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

/// Draws a formula in page coordinates. A box's origin is on its baseline.
