/**
 * @file CSSNumeric.swift
 * @brief 实现带量纲检查的 CSS 长度、角度与数值表达式解析及按使用上下文延迟求值。
 */

import Foundation
import GraphicsCore

/**
 * @brief 带量纲类型的 CSS 数值与数学表达式测量模型。
 *
 * 支持绝对与相对单位、视口单位以及 `calc()`、`min()`、`max()`、`clamp()`、`round()`、
 * 三角函数与指数对数等 CSS Values 4 数学函数；其中的百分比、字体相对项与视口项会在实际使用点延迟求值。
 */
@_spi(Values) public struct CSSNumeric: Sendable {
    private struct Scale {
        let relative, em, rem: Double
        var ex = Double.nan, ch = Double.nan
        let viewport: Size2D?
        var cap: Double? = nil, ic: Double? = nil, lh: Double? = nil, rlh: Double? = nil
        var verticalInlineAxis = false
    }
    /**
     * @brief CSS 表达式的量纲类别，用于在解析期校验运算与函数参数兼容性。
     */
    public enum Dimension: Sendable {
        /// @brief 长度量纲（如 `px`、`em`、`%`、`vw` 等）。
        case length
        /// @brief 角度量纲（如 `deg`、`rad`、`grad`、`turn`）。
        case angle
        /// @brief 无单位纯数值量纲。
        case number
        /// @brief 非长度上下文下的纯百分比量纲（规范化为 `0...1` 比例值）。
        case percentage
    }

    /**
     * @brief 支持的 CSS 长度、百分比、视口与角度单位枚举。
     */
    private enum Unit: String, Sendable {
        /// @brief CSS 像素单位 `px`。
        case px
        /// @brief 印刷点单位 `pt`（`1pt = 4/3px`）。
        case pt
        /// @brief 当前元素字体相对单位 `em`。
        case em
        /// @brief 根元素字体相对单位 `rem`。
        case rem
        /// @brief 字体 x 高度相对单位 `ex`。
        case ex
        /// @brief 字体 `"0"` 字形宽度相对单位 `ch`。
        case ch
        case cap, ic, lh, rlh
        /// @brief 派卡单位 `pc`（`1pc = 16px`）。
        case pc
        /// @brief 英寸单位 `in`（`1in = 96px`）。
        case inch = "in"
        /// @brief 厘米单位 `cm`（`1cm = 96/2.54px`）。
        case cm
        /// @brief 毫米单位 `mm`（`1mm = 96/25.4px`）。
        case mm
        /// @brief 四分之一毫米单位 `q`（`1q = 96/101.6px`）。
        case q
        /// @brief 百分比单位 `%`。
        case percent = "%"
        /// @brief 视口宽度百分比单位 `vw`。
        case vw
        /// @brief 视口高度百分比单位 `vh`。
        case vh
        /// @brief 视口内联轴尺寸百分比单位 `vi`。
        case vi
        /// @brief 视口块轴尺寸百分比单位 `vb`。
        case vb
        /// @brief 视口较短边百分比单位 `vmin`。
        case vmin
        /// @brief 视口较长边百分比单位 `vmax`。
        case vmax
        /// @brief 角度制单位 `deg`。
        case deg
        /// @brief 弧度制单位 `rad`。
        case rad
        /// @brief 百分度制单位 `grad`（`400grad = 2π rad`）。
        case grad
        /// @brief 圈数单位 `turn`（`1turn = 2π rad`）。
        case turn

        /**
         * @brief 将单位标识符解析为 `Unit`，在允许视口单位时兼容 `s`/`l`/`d` 前缀变体（如 `svw`、`dvh`）。
         *
         * @param source 小写单位后缀字符串。
         * @param allowsViewportUnits 是否允许解析视口相关单位。
         * @return 匹配的 `Unit`；不受支持或禁止视口单位时返回 `nil`。
         */
        static func parse(_ source: String, allowsViewportUnits: Bool) -> Unit? {
            let name = allowsViewportUnits && ["s", "l", "d"].contains(String(source.prefix(1))) && source.dropFirst().hasPrefix("v")
                ? String(source.dropFirst()) : source
            guard let unit = Unit(rawValue: name), allowsViewportUnits || !unit.rawValue.hasPrefix("v") else { return nil }
            return unit
        }

        /// @brief 该单位对应的基础量纲（角度单位归为 `.angle`，其余归为 `.length`）。
        var dimension: Dimension {
            switch self {
            case .deg, .rad, .grad, .turn: .angle
            default: .length
            }
        }

        var isFontRelative: Bool {
            switch self {
            case .em, .rem, .ex, .ch, .cap, .ic, .lh, .rlh: true
            default: false
            }
        }

        /// @brief 将单位转换为 CSS 像素或弧度的换算系数。
        func factor(_ scale: Scale) -> Double {
            switch self {
            case .percent: scale.relative / 100
            case .em: scale.em
            case .rem: scale.rem
            case .ex: scale.ex
            case .ch: scale.ch
            case .cap: scale.cap ?? scale.em
            case .ic: scale.ic ?? scale.em
            case .lh: scale.lh ?? 1.2 * scale.em
            case .rlh: scale.rlh ?? 1.2 * scale.rem
            case .pt: 4 / 3
            case .pc: 16
            case .inch: 96
            case .cm: 96 / 2.54
            case .mm: 96 / 25.4
            case .q: 96 / 101.6
            case .vw: scale.viewport.map { $0.width / 100 } ?? .nan
            case .vh: scale.viewport.map { $0.height / 100 } ?? .nan
            case .vi: scale.viewport.map { (scale.verticalInlineAxis ? $0.height : $0.width) / 100 } ?? .nan
            case .vb: scale.viewport.map { (scale.verticalInlineAxis ? $0.width : $0.height) / 100 } ?? .nan
            case .vmin: scale.viewport.map { Double(min($0.width, $0.height)) / 100 } ?? .nan
            case .vmax: scale.viewport.map { Double(max($0.width, $0.height)) / 100 } ?? .nan
            case .deg: .pi / 180
            case .grad: .pi / 200
            case .turn: 2 * .pi
            case .px, .rad: 1
            }
        }
    }

    /**
     * @brief 支持的 CSS 数学内置函数枚举。
     */
    private enum Function: String, Sendable {
        /// @brief 最小值函数 `min()`。
        case min
        /// @brief 最大值函数 `max()`。
        case max
        /// @brief 区间钳制函数 `clamp()`。
        case clamp
        /// @brief 与除数同号的取模函数 `mod()`。
        case mod
        /// @brief 与被除数同号的求余函数 `rem()`。
        case rem
        /// @brief 正弦函数 `sin()`。
        case sin
        /// @brief 余弦函数 `cos()`。
        case cos
        /// @brief 正切函数 `tan()`。
        case tan
        /// @brief 反正弦函数 `asin()`。
        case asin
        /// @brief 反余弦函数 `acos()`。
        case acos
        /// @brief 反正切函数 `atan()`。
        case atan
        /// @brief 双参数反正切函数 `atan2()`。
        case atan2
        /// @brief 幂函数 `pow()`。
        case pow
        /// @brief 平方根函数 `sqrt()`。
        case sqrt
        /// @brief 欧几里得范数函数 `hypot()`。
        case hypot
        /// @brief 对数函数 `log()`（支持自然对数及可选底数）。
        case log
        /// @brief 自然指数函数 `exp()`。
        case exp
        /// @brief 绝对值函数 `abs()`。
        case abs
        /// @brief 符号函数 `sign()`。
        case sign

        /**
         * @brief 校验函数实参数量与量纲一致性，并推导返回值量纲。
         *
         * @param arguments 已解析的实参列表（至少包含一个参数）。
         * @return 合法时返回函数结果的 `Dimension`；参数数量或量纲不合法时返回 `nil`。
         */
        func resultDimension(_ arguments: [Term]) -> Dimension? {
            let first = arguments[0].dimension
            guard arguments.allSatisfy({ $0.dimension == first }) else { return nil }
            let count = arguments.count
            switch self {
            case .min, .max, .hypot: return first
            case .clamp: return count == 3 ? first : nil
            case .mod, .rem: return count == 2 ? first : nil
            case .abs: return count == 1 ? first : nil
            case .sign: return count == 1 ? .number : nil
            case .sin, .cos, .tan: return count == 1 && (first == .number || first == .angle) ? .number : nil
            case .asin, .acos, .atan: return count == 1 && first == .number ? .angle : nil
            case .atan2: return count == 2 ? .angle : nil
            case .pow: return count == 2 && first == .number ? .number : nil
            case .sqrt, .exp: return count == 1 && first == .number ? .number : nil
            case .log: return count <= 2 && first == .number ? .number : nil
            }
        }

        /**
         * @brief 对已求值的浮点参数数组执行对应的 CSS 数学函数运算。
         *
         * 遵循 CSS Values 4 对特殊值（如 `NaN`、无穷大、`mod`/`rem` 符号与 `pow(±1, ∞)`）的语义规定。
         *
         * @param values 已换算到基准单位的参数值数组。
         * @return 运算结果浮点数；非法输入时返回 `.nan`。
         */
        func resolve(_ values: [Double]) -> Double {
            guard !values.contains(where: \.isNaN) else { return .nan }
            let first = values[0]
            switch self {
            case .min: return values.min()!
            case .max: return values.max()!
            case .clamp: return Swift.max(first, Swift.min(values[1], values[2]))
            case .mod, .rem:
                let step = values[1]
                if self == .mod, step.isInfinite, first.sign != step.sign { return .nan }
                if CSSNumeric.isWholeStep(first / step) {
                    return Double(sign: (self == .mod ? step : first).sign, exponent: 0, significand: 0)
                }
                let remainder = first.truncatingRemainder(dividingBy: step)
                if self == .rem { return remainder }
                if remainder == 0 { return Double(sign: step.sign, exponent: 0, significand: 0) }
                return remainder.isFinite && remainder.sign != step.sign ? remainder + step : remainder
            case .sin: return Foundation.sin(first)
            case .cos: return Foundation.cos(first)
            case .tan: return Foundation.tan(first)
            case .asin: return Foundation.asin(first)
            case .acos: return Foundation.acos(first)
            case .atan: return Foundation.atan(first)
            case .atan2: return Foundation.atan2(first, values[1])
            case .pow:
                return Swift.abs(first) == 1 && values[1].isInfinite ? .nan : Foundation.pow(first, values[1])
            case .sqrt: return first.squareRoot()
            case .hypot: return values.reduce(0, Foundation.hypot)
            case .log:
                if values.count == 1 { return Foundation.log(first) }
                let base = values[1]
                guard base > 0, base != 1 else { return .nan }
                return Foundation.log(first) / Foundation.log(base)
            case .exp: return Foundation.exp(first)
            case .abs: return Swift.abs(first)
            case .sign: return first == 0 ? first : (first.sign == .minus ? -1 : 1)
            }
        }
    }

    /**
     * @brief 判断商值是否在浮点 ULP 误差容限内近似为非零整数步长。
     *
     * @param quotient `value / step` 的商。
     * @return 若商为有限数且距离非零整数不超过 `1e-9` 及单 ULP 容差则返回 `true`。
     */
    private static func isWholeStep(_ quotient: Double) -> Bool {
        guard quotient.isFinite else { return false }
        let nearest = quotient.rounded()
        // Converting CSS units to a common scale can shift an exact multiple by one representable value.
        return nearest != 0 && abs(quotient - nearest) <= min(1e-9, max(quotient.ulp, nearest.ulp))
    }

    /**
     * @brief CSS `round()` 函数支持的舍入策略枚举。
     */
    private enum Rounding: String, Sendable {
        /// @brief 舍入到最近的步长整数倍（半步长向正无穷方向进位）。
        case nearest
        /// @brief 向正无穷方向向上舍入到步长整数倍。
        case up
        /// @brief 向负无穷方向向下舍入到步长整数倍。
        case down
        /// @brief 向零方向截断舍入到步长整数倍。
        case toZero = "to-zero"

        /**
         * @brief 按当前舍入策略将数值舍入到给定步长的整数倍。
         *
         * @param value 待舍入的数值。
         * @param step 舍入步长（内部取绝对值）。
         * @return 舍入后的结果，保留零值符号语义；输入非法时返回 `.nan`。
         */
        func resolve(_ value: Double, step: Double) -> Double {
            let step = abs(step)
            guard !value.isNaN, !step.isNaN, step != 0 else { return .nan }
            if value.isInfinite { return step.isInfinite ? .nan : value }
            if value == 0 { return value }
            if step.isInfinite {
                if self == .up, value > 0 { return .infinity }
                if self == .down, value < 0 { return -.infinity }
                return Double(sign: value.sign, exponent: 0, significand: 0)
            }
            let quotient = value / step
            if !quotient.isFinite || CSSNumeric.isWholeStep(quotient) { return value }
            let lower = quotient.rounded(.down)
            let multiple: Double = switch self {
            case .toZero: quotient.rounded(.towardZero)
            case .up: quotient.rounded(.up)
            case .down: lower
            case .nearest:
                quotient - lower >= 0.5 ? lower + 1 : lower
            }
            let rounded = multiple * step
            return rounded == 0 ? Double(sign: value.sign, exponent: 0, significand: 0) : rounded
        }
    }

    /**
     * @brief CSS 数学表达式的递归抽象语法树（AST）节点。
     */
    private indirect enum Value: Sendable {
        /// @brief 带可选单位的数值字面量节点。
        case literal(Double, Unit?)
        /// @brief 四则二元运算节点（`+`、`-`、`*`、`/`）。
        case operation(String, Value, Value)
        /// @brief CSS 内置数学函数调用节点。
        case function(Function, [Value])
        /// @brief CSS `round()` 舍入表达式节点。
        case rounded(Rounding, Value, Value)

        /// @brief 在同一长度环境下递归求值整棵表达式树。
        func resolve(_ scale: Scale) -> Double {
            switch self {
            case let .literal(value, unit):
                return value * (unit?.factor(scale) ?? 1)
            case let .operation(op, left, right):
                let lhs = left.resolve(scale)
                let rhs = right.resolve(scale)
                switch op {
                case "+": return lhs + rhs
                case "-": return lhs - rhs
                case "*": return lhs * rhs
                default: return lhs / rhs
                }
            case let .function(function, children):
                return function.resolve(children.map { $0.resolve(scale) })
            case let .rounded(strategy, value, step):
                return strategy.resolve(value.resolve(scale),
                                        step: step.resolve(scale))
            }
        }
    }

    /**
     * @brief 解析阶段携带量纲信息的表达式项。
     */
    private struct Term {
        /// @brief 表达式抽象语法树节点。
        let value: Value
        /// @brief 该项对应的量纲类别。
        let dimension: Dimension
    }

    /**
     * @brief 词法分析产出的单个词元，记录其文本、可选字面量项及前方是否由空白分隔。
     */
    private struct Token {
        /// @brief 小写规范化后的词元原始文本。
        let text: String
        /// @brief 若词元为数值或带单位字面量，则存放对应的 `Term`；否则为 `nil`。
        let term: Term?
        /// @brief 该词元与前一词元之间是否存在空白字符（用于校验 `+`/`-` 两侧空白规则及函数名紧邻 `(`）。
        let separated: Bool
    }

    /// @brief 用于切分 CSS 数值字面量（含科学计数法与单位）、标识符和运算符的正则表达式。
    private static let tokenPattern = try! NSRegularExpression(
        pattern: #"([+-]?(?:[0-9]*\.[0-9]+|[0-9]+)(?:[eE][+-]?[0-9]+)?)([a-zA-Z]+|%)?|-?[a-zA-Z][a-zA-Z0-9-]*|[-+*/(),]"#)

    /**
     * @brief 递归下降解析器，负责将 CSS 数学词元序列解析为量纲合法的 `Term`。
     */
    private struct Parser {
        /// @brief 输入词元序列。
        let tokens: [Token]
        /// @brief 当前读取游标位置。
        var index = 0

        /// @brief 窥视当前游标处的词元；到达末尾时返回 `nil`。
        var next: Token? { index < tokens.count ? tokens[index] : nil }

        /**
         * @brief 若当前词元文本与期望值匹配则消费它并前进游标。
         *
         * @param text 期望匹配的词元文本。
         * @return 匹配并消费成功返回 `true`，否则返回 `false`。
         */
        mutating func take(_ text: String) -> Bool {
            guard next?.text == text else { return false }
            index += 1
            return true
        }

        /**
         * @brief 解析加减法层级表达式，要求 `+`/`-` 两侧具备空白分隔且操作数量纲一致。
         *
         * @param depth 当前递归嵌套深度。
         * @return 解析得到的表达式项；语法或量纲非法时返回 `nil`。
         */
        mutating func sum(depth: Int) -> Term? {
            guard var lhs = product(depth: depth) else { return nil }
            while let token = next, token.text == "+" || token.text == "-" {
                index += 1
                guard token.separated, next?.separated == true, let rhs = product(depth: depth),
                      lhs.dimension == rhs.dimension else { return nil }
                lhs = Term(value: .operation(token.text, lhs.value, rhs.value), dimension: lhs.dimension)
            }
            return lhs
        }

        /**
         * @brief 解析乘除法层级表达式并执行量纲推导与常量除零检查。
         *
         * @param depth 当前递归嵌套深度。
         * @return 解析得到的表达式项；语法或量纲非法时返回 `nil`。
         */
        mutating func product(depth: Int) -> Term? {
            guard var lhs = primary(depth: depth) else { return nil }
            while let token = next, token.text == "*" || token.text == "/" {
                index += 1
                guard let rhs = primary(depth: depth) else { return nil }
                let dimension: Dimension
                if token.text == "/" {
                    guard rhs.dimension == .number || lhs.dimension == rhs.dimension,
                          rhs.value.resolve(Scale(relative: .nan, em: .nan, rem: .nan, viewport: nil)) != 0 else { return nil }
                    dimension = lhs.dimension == rhs.dimension ? .number : lhs.dimension
                } else {
                    guard lhs.dimension == .number || rhs.dimension == .number else { return nil }
                    dimension = lhs.dimension == .number ? rhs.dimension : lhs.dimension
                }
                lhs = Term(value: .operation(token.text, lhs.value, rhs.value), dimension: dimension)
            }
            return lhs
        }

        /**
         * @brief 解析基本原子项：字面量、括号/嵌套 `calc()`、数学常量（`pi`/`e`/`infinity`/`nan`）以及函数调用。
         *
         * 限制最大嵌套深度为 24 以防止恶意深层嵌套导致栈溢出。
         *
         * @param depth 当前递归嵌套深度。
         * @return 解析得到的表达式项；超出深度或语法非法时返回 `nil`。
         */
        mutating func primary(depth: Int) -> Term? {
            guard depth < 24, let token = next else { return nil }
            index += 1
            if let term = token.term { return term }
            if token.text == "(" || token.text == "calc" {
                if token.text == "calc" {
                    guard next?.separated == false, take("(") else { return nil }
                }
                guard let term = sum(depth: depth + 1), take(")") else { return nil }
                return term
            }
            let constant: Double? = switch token.text {
            case "pi": .pi
            case "e": Foundation.exp(1.0)
            case "infinity": .infinity
            case "-infinity": -.infinity
            case "nan": .nan
            default: nil
            }
            if let constant { return Term(value: .literal(constant, nil), dimension: .number) }
            guard next?.separated == false, take("(") else { return nil }
            if token.text == "round" { return rounded(depth: depth + 1) }
            guard let function = Function(rawValue: token.text), let first = sum(depth: depth + 1) else { return nil }
            var terms = [first]
            while take(",") {
                guard let term = sum(depth: depth + 1) else { return nil }
                terms.append(term)
            }
            guard take(")"), let dimension = function.resultDimension(terms) else { return nil }
            return Term(value: .function(function, terms.map(\.value)), dimension: dimension)
        }

        /**
         * @brief 解析 `round([strategy,] value [, step])` 函数参数列表。
         *
         * 若省略步长参数，则仅允许纯数值量纲并默认步长为 `1`。
         *
         * @param depth 当前递归嵌套深度。
         * @return 舍入表达式项；语法或量纲不匹配时返回 `nil`。
         */
        mutating func rounded(depth: Int) -> Term? {
            var strategy = Rounding.nearest
            if let token = next, let explicit = Rounding(rawValue: token.text) {
                index += 1
                guard take(",") else { return nil }
                strategy = explicit
            }
            guard let value = sum(depth: depth) else { return nil }
            let step: Value
            if take(",") {
                guard let interval = sum(depth: depth), interval.dimension == value.dimension else { return nil }
                step = interval.value
            } else {
                guard value.dimension == .number else { return nil }
                step = .literal(1, nil)
            }
            guard take(")") else { return nil }
            return Term(value: .rounded(strategy, value.value, step), dimension: value.dimension)
        }
    }

    /// @brief 解析完成的表达式抽象语法树根节点。
    private let value: Value
    /// @brief 求值时是否将结果钳制为非负数。
    private let nonnegative: Bool
    /// @brief 长度表达式是否依赖百分比基准值 `CSSLengthContext.basis`。
    private let needsBasis: Bool
    public let fontUnits: Set<String>

    /**
     * @brief 解析单个 CSS 数值字面量或数学函数表达式。
     *
     * 限制源码长度不超过 4096 字节、词元数不超过 256 个、字面量绝对值不超过 1,000,000，
     * 并校验最终结果的量纲与 `dimension` 匹配（在 `.length` 量纲下允许无单位 `0`）。
     *
     * @param source 原始 CSS 属性值字符串。
     * @param dimension 期望的最终量纲，默认为 `.length`。
     * @param nonnegative 是否禁止负数并在求值时钳制下界为 `0`，默认为 `false`。
     * @param allowsViewportUnits 是否允许使用视口单位（如 `vw`/`vh`/`vmin`/`vmax`），默认为 `false`。
     * @param allowsFontMetrics 是否允许除 `em`、`rem` 外的字体相对单位，默认为 `true`。
     */
    public init?(_ source: String, dimension: Dimension = .length, nonnegative: Bool = false, allowsViewportUnits: Bool = false, allowsFontMetrics: Bool = true) {
        guard source.utf8.count <= 4096 else { return nil }
        let text = source as NSString
        let matches = Self.tokenPattern.matches(in: source, range: NSRange(location: 0, length: text.length))
        guard !matches.isEmpty, matches.count <= 256 else { return nil }
        var tokens: [Token] = []
        var fontUnits = Set<String>()
        var end = 0
        for match in matches {
            let gap = text.substring(with: NSRange(end..<match.range.location))
            guard gap.allSatisfy(\.isWhitespace) else { return nil }
            let name = text.substring(with: match.range).lowercased()
            let term: Term?
            if match.range(at: 1).location != NSNotFound {
                guard let number = Double(text.substring(with: match.range(at: 1))), number.isFinite,
                      abs(number) <= 1_000_000 else { return nil }
                let unit: Unit?
                if match.range(at: 2).location == NSNotFound { unit = nil }
                else {
                    guard let parsed = Unit.parse(text.substring(with: match.range(at: 2)).lowercased(),
                                                  allowsViewportUnits: allowsViewportUnits) else { return nil }
                    if parsed.isFontRelative {
                        guard allowsFontMetrics || parsed == .em || parsed == .rem else { return nil }
                        fontUnits.insert(parsed.rawValue)
                    }
                    unit = parsed
                }
                if unit == .percent, dimension != .length {
                    term = Term(value: .literal(number / 100, nil), dimension: .percentage)
                } else {
                    term = Term(value: .literal(number, unit), dimension: unit?.dimension ?? .number)
                }
            } else { term = nil }
            tokens.append(Token(text: name, term: term, separated: !gap.isEmpty))
            end = NSMaxRange(match.range)
        }
        guard text.substring(from: end).allSatisfy(\.isWhitespace) else { return nil }
        if tokens.count == 1, let literal = tokens[0].term {
            guard case let .literal(number, _) = literal.value, !nonnegative || number >= 0,
                  literal.dimension == dimension || (literal.dimension == .number && number == 0 && dimension == .length) else { return nil }
            value = literal.value
        } else {
            guard ["calc", "round"].contains(tokens[0].text) || Function(rawValue: tokens[0].text) != nil else { return nil }
            var parser = Parser(tokens: tokens)
            guard let term = parser.primary(depth: 0), parser.next == nil, term.dimension == dimension else { return nil }
            value = term.value
        }
        self.nonnegative = nonnegative
        self.fontUnits = fontUnits
        needsBasis = dimension == .length && source.contains("%")
    }

    /**
     * @brief 解析 CSS 纯数值或百分比字符串（含数学表达式）并返回规范化后的浮点比例值。
     *
     * 例如 `"50%"` 返回 `0.5`，`"0.8"` 返回 `0.8`。
     *
     * @param source CSS 数值或百分比字符串。
     * @param nonnegative 是否禁止负数，默认为 `false`。
     * @return 解析并规范化后的 `Double`；解析失败时返回 `nil`。
     */
    public static func numberOrPercentage(_ source: String, nonnegative: Bool = false) -> Double? {
        let value = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let percentage = value.hasSuffix("%")
        if let number = Double(percentage ? String(value.dropLast()) : value), number.isFinite {
            guard !nonnegative || number >= 0 else { return nil }
            return Double(number / (percentage ? 100 : 1))
        }
        let amount = Self(value, dimension: .number, nonnegative: nonnegative)
            ?? Self(value, dimension: .percentage, nonnegative: nonnegative)
        return amount?.resolve(relative: 1, em: 0)
    }

    /**
     * @brief 在指定的长度求值上下文中计算表达式结果。
     *
     * 当表达式包含百分比长度但 `context.basis` 为 `nil`，或求值结果不是有限数时抛出错误。
     *
     * @param context 包含百分比基准、字体度量与视口尺寸的求值上下文。
     * @return 求值得到的有限双精度浮点结果。
     * @throws 任务已取消时抛出 `CancellationError`；缺少必要环境参数或结果非有限数时抛出 `CSSError.invalidEnvironment`。
     */
    public func resolve(in context: CSSLengthContext) throws -> Double {
        try Task.checkCancellation()
        guard !needsBasis || context.basis != nil else { throw CSSError.invalidEnvironment }
        let result = value.resolve(Scale(relative: context.basis ?? 0, em: context.em, rem: context.rem,
                                         ex: context.ex, ch: context.ch, viewport: context.viewport,
                                         cap: context.cap, ic: context.ic, lh: context.lh, rlh: context.rlh,
                                         verticalInlineAxis: context.verticalInlineAxis))
        guard result.isFinite else { throw CSSError.invalidEnvironment }
        return result
    }

    /**
     * @brief 按给定参考参数求值表达式，并在阅读器适配边界处将结果钳制到安全范围内。
     *
     * 若求值结果为 `NaN` 则返回 `0`；否则钳制到 `[-1_000_000, 1_000_000]`（当 `nonnegative` 为 `true` 时下界为 `0`）。
     *
     * @param relative 百分比所对应的基准参考值。
     * @param em 当前元素字号（`1em` 对应的像素值）。
     * @param rem 根元素字号（`1rem` 对应的像素值），默认为 `16`。
     * @param viewport 可选视口尺寸，默认为 `nil`。
     * @return 钳制后的双精度浮点结果。
     */
    public func resolve(relative: Double, em: Double, rem: Double = 16, viewport: Size2D? = nil) -> Double {
        // Preserve the existing reader's limits at the adaptation boundary.
        let result = value.resolve(Scale(relative: relative, em: em, rem: rem, viewport: viewport))
        if result.isNaN { return 0 }
        return min(1_000_000, max(nonnegative ? 0 : -1_000_000, result))
    }
}
