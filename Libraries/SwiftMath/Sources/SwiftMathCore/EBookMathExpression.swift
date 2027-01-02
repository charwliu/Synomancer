import Foundation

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

    public struct CellStyle: Sendable {
        public enum Alignment: String, Sendable {
            case left, center, right
        }

        public let alignment: Alignment
        public let columnSpan: Int

        public init(alignment: Alignment = .center, columnSpan: Int = 1) {
            self.alignment = alignment
            self.columnSpan = min(64, max(1, columnSpan))
        }
    }

    /// @brief 叶子词元节点，包含文本与排版样式（对应 `mi`/`mn`/`mo`/`mtext`/`ms`）。
    case token(String, TokenStyle)
    /// @brief 顺序水平排列的子表达式组合（对应 `math`/`mrow`/`mstyle`/`mtd` 等）。
    case group([Self])
    /// @brief 分数节点，包含分子、分母、分数线相对粗细与分式风格（对应 `mfrac`）。
    case fraction(Self, Self, rule: Double, style: FractionStyle = .automatic)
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
    case matrix([[Self]], cellStyles: [[CellStyle]] = [])
    /// @brief 显式水平空白间距节点，单位为 `em`（对应 `mspace`）。
    case space(Double)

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
        case .matrix(let rows, _):
            return "[" + rows.map { "[" + $0.map(\.linearText).joined(separator: ", ") + "]" }.joined(separator: "; ") + "]"
        case .space: return " "
        }
    }
}
