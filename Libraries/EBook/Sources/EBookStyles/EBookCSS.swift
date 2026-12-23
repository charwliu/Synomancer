/**
 * @file EBookCSS.swift
 * @brief 实现原生电子书排版引擎的 CSS 样式表加载、媒体查询求值、选择器匹配、层叠与自定义属性解析。
 */

import PublicationCore
import CoreGraphics
import Foundation
import os

/**
 * @brief 解析并应用原生排版引擎所支持的 CSS 排版与绘图样式声明。
 *
 * 样式规则与资源 URL 均以纯数据形式处理，支持选择器匹配、媒体查询、
 * `@font-face` 字体注册、CSS 自定义属性（`var()`）展开、SVG 表现属性及外部样式表缓存。
 */
public struct EBookCSS {
    /**
     * @brief 从 `@font-face` 规则解析得到的自定义字体声明。
     */
    public struct FontFace: Sendable {
        /// @brief 字体族名称。
        public let family: String
        /// @brief 是否匹配粗体字重（`bold` 或数值不小于 600）。
        public let bold: Bool
        /// @brief 是否匹配斜体字形（`italic` 或 `oblique`）。
        public let italic: Bool
        /// @brief 按声明顺序排列的字体资源引用列表（最多保留 16 项）。
        public let sources: [EBookReference]
        /// @brief 关联的 OpenType 字体特性开关表（如 `liga`、`kern` 等）。
        public let features: [String: Int]
        /// @brief 可选的 `unicode-range` 字符覆盖集合；未声明时表示覆盖全部字符。
        public let unicodeRange: CharacterSet?
    }

    /**
     * @brief 单条已解析的 CSS 属性声明及其来源元数据。
     */
    private struct Declaration: Sendable {
        /// @brief 声明值字符串（若包含 `var()`，则保留原始未展开表达式）。
        let value: String
        /// @brief 是否带有 `!important` 优先级标记。
        let important: Bool
        // Shared rules remember the presence of var(), never its element-specific value.
        /// @brief 标记该声明是否在元素求值阶段需要展开 `var()` 自定义属性或延迟简写展开。
        var needsExpansion = false
        /// @brief 声明所在样式表的出版物路径，用于解析相对 URL。
        let path: String
        /// @brief 若声明源自延迟展开的简写属性（如 `margin`、`mask`），记录原简写属性名。
        var shorthand: String? = nil
    }

    /**
     * @brief CSS 属性选择器（`[attr]`、`[ns|attr=val i]` 等）的解析与匹配实现。
     */
    private struct AttributeSelector {
        /**
         * @brief 属性选择器前缀声明的命名空间限定方式。
         */
        enum Namespace {
            /// @brief 无命名空间前缀，匹配无命名空间的本地属性。
            case none
            /// @brief 通配命名空间（`*|attr`），匹配任意命名空间及无命名空间属性。
            case any
            /// @brief 指定命名空间 URI（通过 `@namespace` 解析得到）。
            case named(String)
        }

        /**
         * @brief 属性值比较操作符。
         */
        enum Comparison: String {
            /// @brief 精确相等（`=`）。
            case equal = "="
            /// @brief 空白分隔词列表包含（`~=`）。
            case word = "~="
            /// @brief 语言前缀匹配：完全相等或后接连字符（`|=`）。
            case language = "|="
            /// @brief 前缀匹配（`^=`）。
            case prefix = "^="
            /// @brief 后缀匹配（`$=`）。
            case suffix = "$="
            /// @brief 子串包含匹配（`*=`）。
            case substring = "*="
        }

        /// @brief 属性本地名。
        let name: String
        /// @brief 属性命名空间限定方式。
        let namespace: Namespace
        /// @brief 可选的值比较操作符；为 `nil` 时仅检查属性是否存在。
        let comparison: Comparison?
        /// @brief 期望比较的目标值（忽略大小写模式下已预转为 ASCII 小写）。
        let value: String
        /// @brief 是否启用 ASCII 大小写不敏感匹配（`i` 修饰符）。
        let caseInsensitive: Bool

        /**
         * @brief 从方括号内部的子串解析属性选择器。
         *
         * @param source 去掉外层 `[` 与 `]` 后的选择器文本。
         * @param namespaces 当前样式表通过 `@namespace` 声明的前缀到 URI 映射表。
         */
        init?(_ source: Substring, namespaces: [String: String]) {
            var text = source.drop(while: \.isWhitespace)
            let head = text.first == "*" ? text.prefix(1) : text.prefix(while: EBookCSS.isIdentifierCharacter)
            text = text.dropFirst(head.count)
            if text.first == "|", !text.hasPrefix("|=") {
                switch head {
                case "": namespace = .none
                case "*": namespace = .any
                default:
                    guard let uri = namespaces[String(head)] else { return nil }
                    namespace = .named(uri)
                }
                text = text.dropFirst()
                let local = text.prefix(while: EBookCSS.isIdentifierCharacter)
                guard !local.isEmpty else { return nil }
                name = String(local)
                text = text.dropFirst(local.count)
            } else {
                guard !head.isEmpty, head != "*" else { return nil }
                name = String(head)
                namespace = .none
            }
            text = text.drop(while: \.isWhitespace)
            if text.isEmpty {
                comparison = nil
                value = ""
                caseInsensitive = false
                return
            }
            let width = text.first == "=" ? 1 : 2
            guard let operation = Comparison(rawValue: String(text.prefix(width))) else { return nil }
            text = text.dropFirst(width).drop(while: \.isWhitespace)
            let expected: String
            let modifier: String
            if let (quoted, remainder) = EBookCSS.quotedCSSString(text) {
                expected = quoted
                modifier = remainder.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            } else {
                let identifier = text.prefix(while: EBookCSS.isIdentifierCharacter)
                guard !identifier.isEmpty else { return nil }
                expected = String(identifier)
                modifier = text.dropFirst(identifier.count).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            guard modifier.isEmpty || modifier == "i" || modifier == "s" else { return nil }
            comparison = operation
            caseInsensitive = modifier == "i"
            value = caseInsensitive ? Self.asciiLowercase(expected) : expected
        }

        /**
         * @brief 判断指定章节元素是否满足该属性选择器。
         *
         * @param element 待匹配的章节元素。
         * @return 匹配成功时返回 `true`。
         */
        func matches(_ element: EBookChapter.Element) -> Bool {
            let attributes = EBookChapter.Element.urlAttributes.contains(name.lowercased())
                ? element.selectorURLAttributes : element.attributes
            switch namespace {
            case .none: return attributes[name].map(matchesValue) ?? false
            case .named(let uri): return attributes["{\(uri)}\(name)"].map(matchesValue) ?? false
            case .any:
                return attributes[name].map(matchesValue) == true || attributes.contains { key, value in
                    key.hasPrefix("{") && key.hasSuffix("}\(name)") && matchesValue(value)
                }
            }
        }

        /**
         * @brief 按当前比较操作符和大小写规则判断原始属性值是否匹配。
         *
         * @param raw 元素上实际的原始属性值。
         * @return 匹配时返回 `true`。
         */
        private func matchesValue(_ raw: String) -> Bool {
            guard let comparison else { return true }
            let candidate = caseInsensitive ? Self.asciiLowercase(raw) : raw
            switch comparison {
            case .equal: return candidate == value
            case .word:
                return !value.isEmpty && candidate.split(whereSeparator: EBookCSS.isCSSWhitespace).contains(Substring(value))
            case .language: return candidate == value || candidate.hasPrefix(value + "-")
            case .prefix: return !value.isEmpty && candidate.hasPrefix(value)
            case .suffix: return !value.isEmpty && candidate.hasSuffix(value)
            case .substring: return !value.isEmpty && candidate.contains(value)
            }
        }

        /**
         * @brief 仅将字符串中的 ASCII 大写字母转换为小写，遵循 CSS 选择器大小写折叠规范。
         *
         * @param value 输入字符串。
         * @return ASCII 小写化后的字符串。
         */
        private static func asciiLowercase(_ value: String) -> String {
            String(decoding: value.utf8.map { (65...90).contains($0) ? $0 + 32 : $0 }, as: UTF8.self)
        }
    }

    /**
     * @brief CSS `:lang(...)` 伪类选择器，支持逗号分隔的扩展语言范围过滤（RFC 4647）。
     */
    private struct LanguageSelector {
        /// @brief 解析后的扩展语言范围子标签序列集合。
        private let ranges: [[Substring]]
        /// @brief 是否包含空语言范围，从而允许匹配未声明语言的元素。
        private let matchesUnknown: Bool

        /**
         * @brief 从 `:lang(...)` 的括号参数解析语言范围列表。
         *
         * @param argument 括号内的原始参数子串。
         */
        init?(_ argument: Substring) {
            var ranges: [[Substring]] = []
            var matchesUnknown = false
            for part in EBookCSS.components(argument, separatedBy: ",") {
                let source = part.trimmingCharacters(in: .whitespacesAndNewlines)
                let range: String
                if let (quoted, remainder) = EBookCSS.quotedCSSString(source[...]) {
                    guard remainder.allSatisfy(EBookCSS.isCSSWhitespace) else { return nil }
                    range = quoted
                } else {
                    guard let first = source.first, first.isLetter || first == "_" || first == "-",
                          !(first == "-" && source.dropFirst().first?.isNumber == true),
                          source.allSatisfy(EBookCSS.isIdentifierCharacter) else { return nil }
                    range = source
                }
                if range.isEmpty { matchesUnknown = true }
                else if let subtags = EBookLanguage.subtags(range, asRange: true) { ranges.append(subtags) }
            }
            self.ranges = ranges
            self.matchesUnknown = matchesUnknown
        }

        /**
         * @brief 判断元素的语言标签是否匹配任一扩展语言范围。
         *
         * @param language 元素自身或继承得到的语言标签。
         * @param context 包含语言解析缓存的匹配上下文。
         * @return 匹配成功时返回 `true`。
         */
        func matches(_ language: String?, in context: SelectorMatch) -> Bool {
            guard let language, !language.isEmpty else { return matchesUnknown }
            let key = language as NSString
            let canonical: ContentLanguage
            if let cached = context.languages.object(forKey: key) {
                canonical = cached
            } else {
                canonical = ContentLanguage(EBookLanguage.subtags(language, asRange: false))
                context.languages.setObject(canonical, forKey: key)
            }
            guard let tag = canonical.subtags else { return false }
            return ranges.contains { range in
                guard range[0] == "*" || range[0] == tag[0] else { return false }
                var next = 1
                // Extended filtering can skip subtags, but cannot skip an extension or private-use singleton.
                for expected in range.dropFirst() where expected != "*" {
                    while next < tag.count, tag[next] != expected {
                        if tag[next].utf8.count == 1 { return false }
                        next += 1
                    }
                    guard next < tag.count else { return false }
                    next += 1
                }
                return true
            }
        }
    }

    /**
     * @brief 供 `NSCache` 缓存已拆分子标签的规范化内容语言包装类。
     */
    private final class ContentLanguage {
        /// @brief 规范化拆分后的 BCP 47 语言子标签数组；非法标签为 `nil`。
        let subtags: [Substring]?

        /**
         * @brief 使用拆分后的语言子标签数组初始化缓存项。
         *
         * @param subtags 语言子标签数组，可为 `nil`。
         */
        init(_ subtags: [Substring]?) { self.subtags = subtags }
    }

    /**
     * @brief 结构性子元素位置伪类（`:first-child`、`:last-of-type`、`:nth-child(An+B of S)` 等）。
     */
    private struct ChildPosition: Sendable {
        /**
         * @brief 子元素计数方向。
         */
        enum Direction {
            /// @brief 从前向后计数（如 `:first-child`、`:nth-child`）。
            case forward
            /// @brief 从后向前计数（如 `:last-child`、`:nth-last-child`）。
            case reverse
            /// @brief 要求为唯一兄弟元素（如 `:only-child`、`:only-of-type`）。
            case only
        }

        /// @brief 位置计数方向。
        let direction: Direction
        /// @brief `An+B` 公式中的步长 `A`。
        let step: Int
        /// @brief `An+B` 公式中的常数偏移 `B`。
        let offset: Int
        /// @brief 是否仅在同类型兄弟元素间计数（`*-of-type`）。
        let ofType: Bool
        /// @brief 可选的 `of S` 兄弟选择器过滤器（仅 `:nth-child` / `:nth-last-child` 支持）。
        private let filter: SiblingFilter?

        /// @brief 当前位置伪类的选择器优先级（含可选 `of S` 过滤器的最高优先级）。
        var specificity: Specificity {
            .init(classes: 1) + (filter?.specificity ?? .init())
        }

        /**
         * @brief 根据伪类名称和可选括号参数解析子元素位置伪类。
         *
         * @param name 小写伪类名称（不含前导冒号）。
         * @param argument 括号内的 `An+B [of S]` 参数子串；无括号伪类为 `nil`。
         * @param namespaces 当前样式表的命名空间映射。
         * @param depth 递归解析嵌套选择器时的深度计数（限制最大深度为 16）。
         */
        init?(_ name: String, argument: Substring?, namespaces: [String: String], depth: Int) {
            let suffix = name.hasSuffix("-of-type") ? "-of-type" : "-child"
            guard name.hasSuffix(suffix) else { return nil }
            ofType = suffix == "-of-type"
            let position = name.dropLast(suffix.count)
            switch position {
            case "first", "last", "only":
                guard argument == nil else { return nil }
                direction = position == "first" ? .forward : position == "last" ? .reverse : .only
                step = 0
                offset = 1
                filter = nil
            case "nth", "nth-last":
                guard let argument else { return nil }
                let (expression, selectors) = Self.splitFormula(argument)
                guard let (step, offset) = Self.formula(expression) else { return nil }
                if let selectors {
                    guard !ofType, depth < 16,
                          let list = Selector.list(selectors, namespaces: namespaces, depth: depth + 1) else { return nil }
                    filter = SiblingFilter(selectors: list)
                } else { filter = nil }
                direction = position == "nth" ? .forward : .reverse
                self.step = step
                self.offset = offset
            default: return nil
            }
        }

        /// @brief 匹配 `An+B` 线性公式的正则表达式。
        private static let progression = try! NSRegularExpression(pattern: #"^([+-]?[0-9]*)n(?:\s*([+-])\s*([0-9]+))?$"#)

        /**
         * @brief 将 `:nth-child()` 参数拆分为 `An+B` 表达式部分与可选的 `of <selector-list>` 部分。
         *
         * @param argument 原始参数子串。
         * @return 元组 `(formula, selectors)`；无 `of` 子句时第二项为 `nil`。
         */
        private static func splitFormula(_ argument: Substring) -> (Substring, Substring?) {
            for separator in argument.indices where EBookCSS.isCSSWhitespace(argument[separator]) {
                let suffix = argument[argument.index(after: separator)...]
                guard suffix.first == "o" || suffix.first == "O" else { continue }
                let word = suffix.prefix(while: EBookCSS.isIdentifierCharacter)
                if word.lowercased() == "of" { return (argument[..<separator], suffix[word.endIndex...]) }
            }
            return (argument, nil)
        }

        /**
         * @brief 解析 `odd`、`even`、整数或 `An+B` 微语法为 `(step, offset)`。
         *
         * @param source 公式子串。
         * @return 步长与偏移二元组；语法非法或溢出 32 位整数时返回 `nil`。
         */
        private static func formula(_ source: Substring) -> (Int, Int)? {
            let value = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if value == "odd" { return (2, 1) }
            if value == "even" { return (2, 0) }
            if let offset = Int32(value) { return (0, Int(offset)) }
            let text = value as NSString
            let whole = NSRange(location: 0, length: text.length)
            guard let match = progression.firstMatch(in: value, range: whole), match.range == whole else { return nil }
            let coefficient = text.substring(with: match.range(at: 1))
            let step: Int
            switch coefficient {
            case "", "+": step = 1
            case "-": step = -1
            default:
                guard let value = Int32(coefficient) else { return nil }
                step = Int(value)
            }
            guard match.range(at: 2).location != NSNotFound else { return (step, 0) }
            let signed = text.substring(with: match.range(at: 2)) + text.substring(with: match.range(at: 3))
            guard let offset = Int32(signed) else { return nil }
            return (step, Int(offset))
        }

        /**
         * @brief 判断指定元素在其兄弟集合中的位置是否满足该结构伪类。
         *
         * @param element 待匹配的章节元素。
         * @param context 选择器匹配上下文。
         * @return 满足条件时返回 `true`。
         */
        func matches(_ element: EBookChapter.Element, in context: SelectorMatch) -> Bool {
            if let filter {
                guard let position = filter.position(of: element, in: context) else { return false }
                let index = direction == .forward ? position.index : position.count - position.index + 1
                return matches(index: index)
            }
            // Structural steps count authored element siblings, even when a sibling has no layout object.
            // The root of a reused SVG subtree has no siblings in the instance.
            let isRoot = element.path.isEmpty || element.path == context.instanceRoot
            let forward = if isRoot { 1 }
                else if ofType { element.typePosition.index }
                else { element.path.last.map { $0 / 2 } ?? 1 }
            let index: Int
            if direction == .forward { index = forward }
            else {
                let count: Int? = if isRoot {
                    1
                } else if ofType {
                    element.typePosition.count
                } else {
                    context.chapter.selectorElement(at: Array(element.path.dropLast()))?.childElementCount
                }
                guard let count, count >= forward else { return false }
                if direction == .only { return count == 1 }
                index = count - forward + 1
            }
            return matches(index: index)
        }

        /**
         * @brief 判断 1 基位置索引 `index` 是否满足 `step * n + offset`（其中 `n >= 0`）。
         *
         * @param index 1 基位置序号。
         * @return 存在非负整数 `n` 使等式成立时返回 `true`。
         */
        private func matches(index: Int) -> Bool {
            if step == 0 { return index == offset }
            let difference = index - offset
            return (step > 0 ? difference >= 0 : difference <= 0) && difference.isMultiple(of: step)
        }
    }

    /**
     * @brief 单次元素选择器匹配过程中共享的章节视图、实例根路径与临时缓存上下文。
     */
    private struct SelectorMatch {
        /// @brief 当前匹配所属的章节。
        let chapter: EBookChapter
        /// @brief 当匹配 SVG `<use>` 实例化子树时的实例根路径；普通文档为 `nil`。
        let instanceRoot: [Int]?
        /// @brief `of S` 兄弟过滤器位置计算结果缓存。
        let siblingPositions: NSCache<NSString, FilteredSiblingPositions>
        /// @brief 规范化语言标签拆分结果缓存。
        let languages: NSCache<NSString, ContentLanguage>
    }

    /**
     * @brief 缓存某父节点下经 `of S` 过滤后的兄弟 CFI 步骤到 1 基序号映射的包装类。
     */
    private final class FilteredSiblingPositions {
        /// @brief 兄弟元素 CFI 步骤号到过滤后 1 基位置的字典。
        let indices: [Int: Int]

        /**
         * @brief 使用计算好的兄弟位置映射初始化缓存项。
         *
         * @param indices CFI 步骤号到 1 基序号的映射字典。
         */
        init(indices: [Int: Int]) { self.indices = indices }
    }

    /**
     * @brief `:nth-child(An+B of S)` 与 `:nth-last-child(An+B of S)` 中的兄弟选择器过滤器。
     */
    private struct SiblingFilter: Sendable {
        /// @brief 唯一过滤器标识，用于构造缓存键避免跨规则冲突。
        private let id = UUID()
        /// @brief `of` 子句中的选择器列表。
        let selectors: [Selector]

        /// @brief 过滤器中所有选择器的最大优先级。
        var specificity: Specificity { selectors.map(\.specificity).max() ?? .init() }

        /**
         * @brief 计算元素在同父且匹配 `selectors` 的兄弟子集中的 1 基序号与总数。
         *
         * @param element 目标元素。
         * @param context 选择器匹配上下文。
         * @return 元组 `(index, count)`；若元素本身不匹配过滤器或父节点不可达则返回 `nil`。
         */
        func position(of element: EBookChapter.Element, in context: SelectorMatch) -> (index: Int, count: Int)? {
            if element.path == context.instanceRoot || element.path.isEmpty {
                return selectors.contains { $0.matches(element, in: context) } ? (1, 1) : nil
            }
            guard let step = element.path.last else { return nil }
            let parent = Array(element.path.dropLast())
            let parentKey = parent.map(String.init).joined(separator: "/")
            let scopeKey = context.instanceRoot?.map(String.init).joined(separator: "/") ?? "document"
            let key = "\(id)|\(parentKey)|\(scopeKey)" as NSString
            if let positions = context.siblingPositions.object(forKey: key)?.indices {
                return positions[step].map { ($0, positions.count) }
            }
            guard let parentElement = context.chapter.selectorElement(at: parent) else { return nil }
            var positions: [Int: Int] = [:]
            var path = parent + [0]
            for index in 0..<parentElement.childElementCount {
                let siblingStep = (index + 1) * 2
                path[path.count - 1] = siblingStep
                // CFI steps include hidden and otherwise omitted authored siblings.
                if let sibling = context.chapter.selectorElement(at: path),
                   selectors.contains(where: { $0.matches(sibling, in: context) }) {
                    positions[siblingStep] = positions.count + 1
                }
            }
            context.siblingPositions.setObject(.init(indices: positions), forKey: key,
                                               cost: positions.count * 32 + key.length * 2)
            return positions[step].map { ($0, positions.count) }
        }
    }

    /**
     * @brief CSS 选择器优先级三元组 `(ID, 类/属性/伪类, 类型)`。
     */
    private struct Specificity: Comparable {
        /// @brief ID 选择器数量。
        var ids = 0
        /// @brief 类、属性与伪类选择器数量。
        var classes = 0
        /// @brief 类型（标签）选择器数量。
        var types = 0

        /**
         * @brief 将两个优先级分量分别相加。
         *
         * @param lhs 左侧优先级。
         * @param rhs 右侧优先级。
         * @return 累加后的优先级。
         */
        static func + (lhs: Self, rhs: Self) -> Self {
            .init(ids: lhs.ids + rhs.ids, classes: lhs.classes + rhs.classes, types: lhs.types + rhs.types)
        }

        /**
         * @brief 按 `(ids, classes, types)` 字典序比较两个优先级。
         *
         * @param lhs 左侧优先级。
         * @param rhs 右侧优先级。
         * @return 当 `lhs` 低于 `rhs` 时返回 `true`。
         */
        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.ids, lhs.classes, lhs.types) < (rhs.ids, rhs.classes, rhs.types)
        }
    }

    /**
     * @brief 逻辑组合伪类选择器（`:is()`、`:not()`、`:where()`）。
     */
    private struct LogicalSelector: Sendable {
        /**
         * @brief 逻辑组合伪类的具体语义类型。
         */
        private enum Kind: String {
            /// @brief `:is(...)`，宽容解析且取内部最高优先级。
            case any = "is"
            /// @brief `:not(...)`，严格解析并取反，取内部最高优先级。
            case none = "not"
            /// @brief `:where(...)`，宽容解析且优先级恒为零。
            case zeroSpecificity = "where"
        }

        /// @brief 伪类种类。
        private let kind: Kind
        /// @brief 内部嵌套的完整选择器列表。
        private let selectors: [Selector]

        /// @brief 该逻辑伪类贡献的优先级（`:where()` 恒为零，其余取内部最大值）。
        var specificity: Specificity {
            kind == .zeroSpecificity ? .init() : selectors.map(\.specificity).max() ?? .init()
        }

        /**
         * @brief 解析 `:is()`/`:not()`/`:where()` 逻辑伪类。
         *
         * @param name 小写伪类名称。
         * @param argument 括号内选择器列表文本。
         * @param namespaces 当前样式表的命名空间映射。
         * @param depth 递归嵌套深度。
         */
        init?(_ name: String, argument: Substring?, namespaces: [String: String], depth: Int) {
            guard let kind = Kind(rawValue: name), let argument, depth < 16,
                  let selectors = Selector.list(argument, namespaces: namespaces, depth: depth + 1,
                                                forgiving: kind != .none) else { return nil }
            self.kind = kind
            self.selectors = selectors
        }

        /**
         * @brief 评估指定元素是否满足该逻辑组合伪类。
         *
         * @param element 待匹配的章节元素。
         * @param context 选择器匹配上下文。
         * @return 匹配时返回 `true`。
         */
        func matches(_ element: EBookChapter.Element, in context: SelectorMatch) -> Bool {
            let found = selectors.contains { $0.matches(element, in: context) }
            return kind == .none ? !found : found
        }
    }

    /**
     * @brief 单个复合选择器（不包含组合器，可同时含标签、ID、类、属性与各类伪类）。
     */
    private struct Compound: Sendable {
        /// @brief 可选的小写标签名；通配或省略标签时为 `nil`。
        let tag: String?
        /// @brief 所有 `#id` 选择器名称列表。
        let ids: [String]
        /// @brief 所有 `.class` 选择器名称列表。
        let classes: [String]
        /// @brief 属性选择器列表。
        let attributes: [AttributeSelector]
        /// @brief 结构性位置伪类列表。
        let positions: [ChildPosition]
        /// @brief 逻辑组合伪类列表。
        let logicalSelectors: [LogicalSelector]
        /// @brief 语言伪类列表。
        let languageSelectors: [LanguageSelector]
        /// @brief `:root` 伪类出现次数（影响优先级）。
        let rootCount: Int

        /// @brief 规则索引桶键：按 ID、类名、标签名、通配符的优先级选取最具选择性的桶键。
        var key: String { ids.first.map { "#\($0)" } ?? classes.first.map { ".\($0)" } ?? tag ?? "*" }
        /// @brief 当前复合选择器的总优先级。
        var specificity: Specificity {
            let base = Specificity(ids: ids.count, classes: classes.count + attributes.count + languageSelectors.count + rootCount,
                                   types: tag == nil ? 0 : 1)
            let structural = positions.reduce(base) { $0 + $1.specificity }
            return logicalSelectors.reduce(structural) { $0 + $1.specificity }
        }

        /**
         * @brief 解析单个复合选择器文本。
         *
         * @param source 复合选择器源码子串。
         * @param namespaces 当前样式表的命名空间映射。
         * @param depth 嵌套选择器递归深度。
         */
        init?(_ source: Substring, namespaces: [String: String], depth: Int) {
            var tag: String?
            var ids: [String] = []
            var classes: [String] = []
            var attributes: [AttributeSelector] = []
            var positions: [ChildPosition] = []
            var logicalSelectors: [LogicalSelector] = []
            var languageSelectors: [LanguageSelector] = []
            var rootCount = 0
            var index = source.startIndex
            if source.first == "*" { source.formIndex(after: &index) }
            while index < source.endIndex {
                let prefix = source[index]
                if prefix == "[" {
                    let body = source[source.index(after: index)...]
                    guard let end = EBookCSS.boundaries(in: body, for: ["]"]).first(where: { _ in true }),
                          let attribute = AttributeSelector(body[..<end], namespaces: namespaces) else { return nil }
                    attributes.append(attribute)
                    index = source.index(after: end)
                    continue
                }
                if prefix == ":" {
                    let name = source[source.index(after: index)...].prefix(while: EBookCSS.isIdentifierCharacter)
                    let key = name.lowercased()
                    index = name.endIndex
                    var argument: Substring?
                    if index < source.endIndex, source[index] == "(" {
                        let body = source[source.index(after: index)...]
                        guard let end = EBookCSS.endOfFunction(body) else { return nil }
                        argument = body[..<end]
                        index = source.index(after: end)
                    }
                    if key == "root", argument == nil {
                        rootCount += 1
                    } else if key == "lang", let argument, let selector = LanguageSelector(argument) {
                        languageSelectors.append(selector)
                    } else if let position = ChildPosition(key, argument: argument, namespaces: namespaces, depth: depth) {
                        positions.append(position)
                    } else if let logical = LogicalSelector(key, argument: argument, namespaces: namespaces, depth: depth) {
                        logicalSelectors.append(logical)
                    } else {
                        return nil
                    }
                    continue
                }
                let explicit = prefix == "." || prefix == "#"
                let start = explicit ? source.index(after: index) : index
                let token = source[start...].prefix(while: EBookCSS.isIdentifierCharacter)
                guard !token.isEmpty else { return nil }
                if prefix == "." { classes.append(String(token)) }
                else if prefix == "#" { ids.append(String(token)) }
                else if !explicit, index == source.startIndex { tag = token.lowercased() }
                else { return nil }
                index = token.endIndex
            }
            self.tag = tag
            self.ids = ids
            self.classes = classes
            self.attributes = attributes
            self.positions = positions
            self.logicalSelectors = logicalSelectors
            self.languageSelectors = languageSelectors
            self.rootCount = rootCount
        }

        /**
         * @brief 判断章节元素是否满足当前复合选择器的所有条件。
         *
         * @param element 待匹配的章节元素。
         * @param context 选择器匹配上下文。
         * @param classTokens 可选的已预拆分 `class` 词元列表，用于避免重复切分。
         * @return 全部条件满足时返回 `true`。
         */
        func matches(_ element: EBookChapter.Element, in context: SelectorMatch,
                     classTokens: [Substring]? = nil) -> Bool {
            guard rootCount == 0 || element.path.isEmpty, tag == nil || tag == element.name,
                  ids.allSatisfy({ $0 == element.id }),
                  attributes.allSatisfy({ $0.matches(element) }) else { return false }
            if !classes.isEmpty {
                let tokens = classTokens ?? element.attributes["class"]?.split(whereSeparator: \.isWhitespace) ?? []
                guard classes.allSatisfy({ tokens.contains(Substring($0)) }) else { return false }
            }
            return positions.allSatisfy { $0.matches(element, in: context) }
                && logicalSelectors.allSatisfy { $0.matches(element, in: context) }
                && languageSelectors.allSatisfy { $0.matches(element.language, in: context) }
        }
    }

    /**
     * @brief 由一个或多个复合选择器及关系组合器构成的完整复杂 CSS 选择器。
     */
    private struct Selector: Sendable {
        /**
         * @brief 相邻复合选择器之间的树关系组合器。
         */
        private enum Relation: Character {
            /// @brief 后代组合器（空白）。
            case descendant = " "
            /// @brief 直接子代组合器（`>`）。
            case child = ">"
            /// @brief 相邻后续兄弟组合器（`+`）。
            case adjacentSibling = "+"
            /// @brief 通用后续兄弟组合器（`~`）。
            case precedingSibling = "~"
        }

        /// @brief 从左到右排列的复合选择器序列（最多 16 项）。
        let terms: [Compound]
        /// @brief 连接相邻复合选择器的组合器数组（数量为 `terms.count - 1`）。
        private let relations: [Relation]
        /// @brief 整个复杂选择器的累计优先级。
        let specificity: Specificity

        /**
         * @brief 从选择器源码解析单个复杂选择器。
         *
         * @param source 单个选择器子串（不含顶层逗号）。
         * @param namespaces 当前样式表的命名空间映射。
         * @param depth 递归解析嵌套选择器时的深度计数。
         */
        init?(_ source: Substring, namespaces: [String: String], depth: Int = 0) {
            var terms: [Compound] = []
            var relations: [Relation] = []
            var pendingRelation: Relation?
            var start = source.startIndex
            func append(_ part: Substring) -> Bool {
                if !part.isEmpty {
                    guard terms.count < 16, let term = Compound(part, namespaces: namespaces, depth: depth) else { return false }
                    if !terms.isEmpty { relations.append(pendingRelation ?? .descendant) }
                    terms.append(term)
                    pendingRelation = nil
                }
                return true
            }
            for index in EBookCSS.boundaries(in: source, for: [">", "+", "~", " ", "\t", "\n", "\r", "\r\n", "\u{c}"], skippingBrackets: true) {
                guard append(source[start..<index]) else { return nil }
                if let relation = Relation(rawValue: source[index]), relation != .descendant {
                    guard !terms.isEmpty, pendingRelation == nil else { return nil }
                    pendingRelation = relation
                }
                start = source.index(after: index)
            }
            guard append(source[start...]), !terms.isEmpty, pendingRelation == nil else { return nil }
            self.terms = terms
            self.relations = relations
            specificity = terms.reduce(.init()) { $0 + $1.specificity }
        }

        /**
         * @brief 解析以逗号分隔的 CSS 选择器列表。
         *
         * @param source 选择器列表子串。
         * @param namespaces 当前样式表的命名空间映射。
         * @param depth 嵌套深度计数。
         * @param forgiving 是否采用宽容解析（忽略无效项，如 `:is()`/`:where()`），默认为 `false`。
         * @return 解析得到的选择器数组；严格模式下遇到无效选择器时返回 `nil`。
         */
        static func list(_ source: Substring, namespaces: [String: String], depth: Int,
                         forgiving: Bool = false) -> [Self]? {
            var selectors: [Self] = []
            for part in EBookCSS.components(source, separatedBy: ",", skippingBrackets: true) {
                if let selector = Self(part, namespaces: namespaces, depth: depth) {
                    selectors.append(selector)
                } else if !forgiving { return nil }
            }
            return selectors
        }

        /**
         * @brief 自右向左匹配复杂选择器，沿祖先或前序兄弟路径回溯验证所有组合器。
         *
         * @param element 待匹配的章节元素。
         * @param context 选择器匹配上下文。
         * @param classTokens 目标元素已预拆分的 `class` 词元列表。
         * @return 匹配成功时返回 `true`。
         */
        func matches(_ element: EBookChapter.Element, in context: SelectorMatch,
                     classTokens: [Substring]? = nil) -> Bool {
            guard let last = terms.last, last.matches(element, in: context, classTokens: classTokens) else { return false }
            if relations.isEmpty { return true }
            var candidates = [element.path]
            for termIndex in relations.indices.reversed() {
                let relation = relations[termIndex]
                var next: [[Int]] = []
                var examined: Set<[Int]> = []
                for candidate in candidates {
                    var path = candidate
                    walk: while path != context.instanceRoot, let step = path.last {
                        switch relation {
                        case .child, .descendant:
                            path.removeLast()
                        case .adjacentSibling, .precedingSibling:
                            // Even CFI steps retain authored sibling order, including omitted nodes.
                            guard step > 2 else { break walk }
                            path[path.count - 1] = step - 2
                        }
                        guard examined.insert(path).inserted else { break }
                        if let relative = context.chapter.selectorElement(at: path),
                           terms[termIndex].matches(relative, in: context) {
                            if termIndex == 0 { return true }
                            next.append(path)
                        }
                        if relation == .child || relation == .adjacentSibling { break }
                    }
                }
                guard !next.isEmpty else { return false }
                candidates = next
            }
            return true
        }
    }

    /**
     * @brief 绑定单一选择器、已解析声明表及源顺序编号的样式规则。
     */
    private struct Rule: Sendable {
        /// @brief 规则对应的匹配选择器。
        let selector: Selector
        /// @brief 规则体中解析出的有效声明字典。
        let declarations: [String: Declaration]
        /// @brief 规则在样式表加载顺序中的单调递增序号，用于同优先级决胜。
        let order: Int
    }

    /// @brief 原生排版与 SVG/布局渲染引擎支持解析的标准 CSS 属性白名单集合。
    private static let properties = Set(["font-family", "font-size", "font-style", "font-weight", "font-kerning",
        "font-feature-settings", "font-variant-ligatures", "direction",
        "writing-mode", "-epub-writing-mode", "-webkit-writing-mode", "text-orientation", "glyph-orientation-vertical",
        "line-height", "letter-spacing", "word-spacing", "text-align", "text-indent", "vertical-align", "baseline-source",
        "text-combine-upright", "-epub-text-combine", "-webkit-text-combine",
        "text-decoration", "text-decoration-line", "color", "position", "inset", "top", "right", "bottom", "left", "width", "min-width",
        "max-width", "height", "min-height", "max-height", "min-inline-size", "column-span",
        "object-fit", "object-position",
        "display", "visibility", "margin", "margin-top", "margin-right", "margin-bottom", "margin-left",
        "padding", "padding-top", "padding-right", "padding-bottom", "padding-left", "z-index", "box-sizing",
        "background", "background-color", "background-image", "background-size", "background-position", "background-repeat",
        "background-origin", "background-clip", "background-attachment", "background-blend-mode", "box-shadow",
        "d", "fill", "stroke", "stroke-width", "fill-rule", "marker", "marker-start", "marker-mid", "marker-end",
        "stroke-linecap", "stroke-linejoin", "stroke-miterlimit", "stroke-dasharray", "stroke-dashoffset",
        "paint-order", "vector-effect", "shape-rendering", "image-rendering", "pointer-events",
        "transform", "transform-origin", "transform-box", "translate", "rotate", "scale",
        "float", "clear", "clip-path", "filter", "opacity", "overflow",
        "mix-blend-mode", "isolation",
        "text-anchor", "fill-opacity", "stroke-opacity", "dominant-baseline", "alignment-baseline", "baseline-shift",
        "stop-color", "stop-opacity", "color-interpolation", "color-interpolation-filters", "flood-color", "flood-opacity", "lighting-color",
        "clip-rule", "mask", "mask-image", "mask-mode", "mask-type", "mask-composite",
        "mask-position", "mask-size", "mask-repeat", "mask-origin", "mask-clip",
        "inline-size", "block-size", "shape-inside", "shape-subtract", "shape-padding", "shape-margin", "white-space",
        "text-overflow", "overflow-wrap", "word-wrap", "word-break", "x", "y", "cx", "cy", "r", "rx", "ry", "dx", "dy",
        "border-collapse", "border-spacing", "caption-side"])

    /// @brief 当前章节关联的样式支持能力提供者类型。
    private var support: any ChapterStyleSupport.Type { chapter.support }
    /// @brief 样式表所绑定的目标章节。
    private let chapter: EBookChapter
    /// @brief 可选的出版物资源提供者，用于解析外部背景图与样式资源。
    private let publication: (any ChapterResources)?
    /// @brief 内联 `data:` 图像 URL 缓存。
    private let inlineImages = EBookInlineImageCache()
    /// @brief 按最右侧复合选择器桶键（`#id`/`.class`/`tag`/`*`）分桶索引的规则表。
    private let indexed: [String: [Rule]]
    /// @brief 指示当前样式或章节内联样式是否声明了任何 `--*` 自定义属性。
    private let hasCustomProperties: Bool
    /// @brief 元素路径到已计算 CSS 自定义属性表的缓存。
    private let variableCache: VariableCache
    /// @brief 语言标签子标签拆分缓存。
    private let languages: NSCache<NSString, ContentLanguage> = {
        let cache = NSCache<NSString, ContentLanguage>()
        cache.countLimit = 256
        return cache
    }()
    /// @brief `of S` 兄弟位置过滤结果缓存。
    private let siblingPositions: NSCache<NSString, FilteredSiblingPositions> = {
        let entries = NSCache<NSString, FilteredSiblingPositions>()
        entries.countLimit = 256
        entries.totalCostLimit = 1024 * 1024
        return entries
    }()
    /// @brief 从样式表 `@font-face` 规则提取出的所有有效字体声明列表。
    public let fontFaces: [FontFace]

    /// @brief 元素级 CSS 自定义属性（`--*`）名称到计算值的映射表类型别名。
    public typealias Variables = [String: String]

    /**
     * @brief 管理单个章节内已计算 CSS 自定义属性映射的 `NSCache` 封装。
     */
    private final class VariableCache {
        /**
         * @brief 供 `NSCache` 持有的自定义属性字典引用包装。
         */
        final class Entry {
            /// @brief 元素计算得到的自定义属性表。
            let values: Variables

            /**
             * @brief 使用已计算自定义属性表初始化缓存项。
             *
             * @param values 自定义属性字典。
             */
            init(_ values: Variables) { self.values = values }
        }

        /// @brief 底层 `NSCache`（最多 512 项，总成本上限 8 MiB）。
        let entries: NSCache<NSString, Entry>

        /**
         * @brief 创建带容量和成本限制的变量缓存实例。
         */
        init() {
            entries = NSCache()
            entries.countLimit = 512
            entries.totalCostLimit = 8 * 1024 * 1024
        }
    }

    /**
     * @brief 跨章节可安全共享的不可变已编译样式表规则产物。
     */
    private struct Compiled: Sendable {
        /// @brief 分桶索引后的规则表。
        let indexed: [String: [Rule]]
        /// @brief 已提取的 `@font-face` 声明列表。
        let faces: [FontFace]
        /// @brief 编译规则中是否包含 `--*` 自定义属性声明。
        let hasCustomProperties: Bool
    }

    /**
     * @brief 出版物级外部样式表编译结果线程安全缓存。
     *
     * 每本出版物独立持有自己的规则缓存；绝不跨文档共享章节元素、已解析变量或选择器匹配缓存。
     */
    public final class RuleCache: Sendable {
        /**
         * @brief 创建一个空的外部样式表规则缓存。
         */
        public init() {}

        /**
         * @brief 绑定样式表列表与视口尺寸的缓存条目。
         */
        private struct Entry: Sendable {
            /// @brief 章节引用的外部样式表有序列表。
            let sheets: [EBookChapter.Stylesheet]
            /// @brief 编译时用于求值 `@media` 查询的视口尺寸。
            let viewport: CGSize?
            /// @brief 对应的已编译样式规则。
            let rules: Compiled
        }

        /// @brief 受自旋锁保护的近期缓存条目数组（最多保留 2 项）。
        private let entries = OSAllocatedUnfairLock(initialState: [Entry]())

        /**
         * @brief 加载并缓存仅包含外部样式表的章节 `EBookCSS`。
         *
         * I/O 与解析操作在锁外执行，避免后台分页计数与前台排版并发请求同一样式表时互相阻塞。
         *
         * @param chapter 目标章节。
         * @param publication 出版物资源提供者。
         * @param viewport 用于求值媒体查询的视口尺寸。
         * @return 绑定到 `chapter` 的 `EBookCSS` 实例。
         */
        fileprivate func load(_ chapter: EBookChapter, publication: any ChapterResources, viewport: CGSize?) -> EBookCSS {
            let sheets = chapter.stylesheets
            let matches: @Sendable (Entry) -> Bool = { $0.viewport == viewport && $0.sheets == sheets }
            if let rules = entries.withLock({ $0.first(where: matches)?.rules }) {
                return EBookCSS(chapter: chapter, publication: publication, compiled: rules)
            }
            // Do I/O and parsing outside the lock: background page counting
            // and foreground layout can request the same stylesheet.
            let media = Media(viewport: viewport)
            var loader = Stylesheets(publication: publication, media: media)
            let rules = EBookCSS.compile(chapter.support, loader.read(chapter), publication: publication, media: media)
            if loader.complete, !Task.isCancelled {
                entries.withLock { entries in
                    guard !entries.contains(where: matches) else { return }
                    // Keep the chapter parser and most recent layout viewport.
                    if entries.count >= 2 { entries.removeFirst() }
                    entries.append(Entry(sheets: sheets, viewport: viewport, rules: rules))
                }
            }
            return EBookCSS(chapter: chapter, publication: publication, compiled: rules)
        }
    }

    /**
     * @brief 为指定章节加载并编译全部样式表（含外部样式与内联 `<style>`），可复用出版物级 `RuleCache`。
     *
     * @param chapter 目标章节。
     * @param publication 提供外部样式表与资源解析能力的出版物对象。
     * @param viewport 可选的视口尺寸；为 `nil` 时对固定版面章节自动推断作者声明视口。
     */
    public init(chapter: EBookChapter, publication: any ChapterResources, viewport: CGSize? = nil) {
        let media = Media(viewport: viewport ?? Self.authoredViewport(for: chapter))
        if let cache = publication.externalStyleCache, !chapter.stylesheets.isEmpty,
           chapter.stylesheets.count <= Stylesheets.limit, chapter.stylesheets.allSatisfy(\.isExternal) {
            self = cache.load(chapter, publication: publication, viewport: media.viewport)
            return
        }
        var loader = Stylesheets(publication: publication, media: media)
        self.init(chapter: chapter, publication: publication,
                  compiled: Self.compile(chapter.support, loader.read(chapter), publication: publication, media: media))
    }

    /**
     * @brief 为独立的嵌入式 SVG 文档构建样式解析器（不访问外部出版物资源）。
     *
     * @param chapter 封装嵌入式 SVG 标记树的章节对象。
     * @param viewport 可选的视口尺寸；为 `nil` 时自动按嵌入 SVG 规则推导视口。
     */
    public init(embeddedSVG chapter: EBookChapter, viewport: CGSize? = nil) {
        let media = Media(viewport: viewport ?? Self.authoredViewport(for: chapter, embeddedSVG: true))
        var loader = Stylesheets(publication: nil, media: media)
        self.init(chapter: chapter, publication: nil,
                  compiled: Self.compile(chapter.support, loader.read(chapter), publication: nil, media: media))
    }

    /**
     * @brief 直接从给定的 CSS 源码字符串列表构建样式解析器（常用于测试或自定义样式注入）。
     *
     * @param sources 按层叠顺序排列的 CSS 源码字符串数组。
     * @param chapter 目标章节。
     * @param paths 与 `sources` 一一对应的虚拟或实际样式表路径，不足时回退到 `chapter.reference.path`。
     * @param publication 可选的出版物资源提供者。
     */
    public init(sources: [String], chapter: EBookChapter, paths: [String] = [], publication: (any ChapterResources)? = nil) {
        let media = Media(viewport: Self.authoredViewport(for: chapter))
        let sheets = sources.indices.map { (css: sources[$0], path: $0 < paths.count ? paths[$0] : chapter.reference.path) }
        self.init(chapter: chapter, publication: publication,
                  compiled: Self.compile(chapter.support, sheets, publication: publication, media: media))
    }

    /**
     * @brief 为固定版面章节或嵌入式 SVG 推导作者声明的逻辑视口尺寸。
     *
     * @param chapter 目标章节。
     * @param embeddedSVG 是否按嵌入式 SVG 模式推导，默认为 `false`。
     * @return 固定版面视口尺寸；流式章节返回 `nil`。
     */
    private static func authoredViewport(for chapter: EBookChapter, embeddedSVG: Bool = false) -> CGSize? {
        guard chapter.fixedMarkup else { return nil }
        return chapter.support.viewport(chapter, embeddedSVG: embeddedSVG)
    }

    /**
     * @brief 使用已编译规则产物初始化章节绑定的 `EBookCSS` 实例。
     *
     * @param chapter 目标章节。
     * @param publication 可选的出版物资源提供者。
     * @param compiled 已编译样式规则与字体声明。
     */
    private init(chapter: EBookChapter, publication: (any ChapterResources)?, compiled: Compiled) {
        self.chapter = chapter
        self.publication = publication
        indexed = compiled.indexed
        fontFaces = compiled.faces
        hasCustomProperties = compiled.hasCustomProperties || chapter.elements.contains { $0.attributes["style"]?.contains("--") == true }
        variableCache = VariableCache()
    }

    /**
     * @brief 将一组 CSS 源码与路径编译为分桶规则索引与 `@font-face` 声明集合。
     *
     * 支持 `@namespace`、`@media` 嵌套求值、`@font-face` 解析，并限制总规则数（4096）与字体数（256）。
     *
     * @param support 样式支持能力类型。
     * @param sheets 待编译的 `(css, path)` 样式表序列。
     * @param publication 可选出版物资源提供者。
     * @param media 媒体查询求值器。
     * @return 编译产物 `Compiled`。
     */
    private static func compile(_ support: any ChapterStyleSupport.Type, _ sheets: [(css: String, path: String)], publication: (any ChapterResources)?,
                                media: Media) -> Compiled {
        var indexed: [String: [Rule]] = [:]
        var faces: [FontFace] = []
        var order = 0
        for (source, path) in sheets {
            var namespaces: [String: String] = [:]
            var beforeFirstRule = true
            func readRules(_ source: Substring, depth: Int = 0) {
                var remainder = source
                while order < 4096, !Task.isCancelled,
                      let opening = Self.boundaries(in: remainder, for: ["{"]).first(where: { _ in true }) {
                    let selectors = remainder[..<opening]
                    remainder = remainder[remainder.index(after: opening)...]
                    guard let closing = Self.endOfBlock(remainder) else { break }
                    let declarations = remainder[..<closing]
                    remainder = remainder[remainder.index(after: closing)...]
                    // Statements before the first rule may declare prefixes local to this stylesheet.
                    var start = selectors.startIndex
                    for end in Self.boundaries(in: selectors, for: [";"], skippingBrackets: true) {
                        if depth == 0, beforeFirstRule, let (prefix, uri) = Self.attributeNamespace(selectors[start..<end]) {
                            namespaces[prefix] = uri
                        }
                        start = selectors.index(after: end)
                    }
                    beforeFirstRule = false
                    let selectorList = selectors[start...].drop(while: Self.isCSSWhitespace)
                    if selectorList.prefix(6).lowercased() == "@media", let next = selectorList.dropFirst(6).first,
                       Self.isCSSWhitespace(next) || next == "(" {
                        let query = String(selectorList.dropFirst(6))
                        if depth < 16, media.matches(query) { readRules(declarations, depth: depth + 1) }
                        continue
                    }
                    if selectorList.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "@font-face" {
                        if faces.count < 256, let face = Self.fontFace(support, declarations, path: path, publication: publication) { faces.append(face) }
                        continue
                    }
                    guard !selectorList.hasPrefix("@") else { continue }
                    let values = Self.parse(support, declarations, path: path)
                    guard !values.isEmpty else { continue }
                    for part in Self.components(selectorList, separatedBy: ",", skippingBrackets: true) where order < 4096 {
                        guard let selector = Selector(part, namespaces: namespaces), let last = selector.terms.last else { continue }
                        indexed[last.key, default: []].append(Rule(selector: selector, declarations: values, order: order))
                        order += 1
                    }
                }
            }
            readRules(Self.withoutComments(source)[...])
        }
        let hasCustomProperties = indexed.values.contains { rules in
            rules.contains { $0.declarations.keys.contains(where: Self.isCustomProperty) }
        }
        return Compiled(indexed: indexed, faces: faces, hasCustomProperties: hasCustomProperties)
    }

    /**
     * @brief CSS `@media` 与样式表 `media` 属性媒体查询求值器。
     *
     * 支持 `all`/`screen` 媒体类型、`not`/`only`/`and`/`or` 逻辑组合，以及基于视口的
     * `width`、`height`、`aspect-ratio`、`orientation` 与区间比较语法（Media Queries Level 4）。
     */
    private struct Media {
        /// @brief 当前视口逻辑尺寸；流式无固定视口时为 `nil`。
        let viewport: CGSize?

        /**
         * @brief 判断逗号分隔的媒体查询列表是否至少有一项匹配当前视口。
         *
         * @param expression 媒体查询表达式字符串；为 `nil` 或空白时视为匹配。
         * @return 匹配时返回 `true`。
         */
        func matches(_ expression: String?) -> Bool {
            guard let expression else { return true }
            let query = expression.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if query.isEmpty { return true }
            return EBookCSS.components(query[...], separatedBy: ",").contains { item in
                evaluate(EBookCSS.words(in: item)) == true
            }
        }

        /**
         * @brief 评估单条媒体查询词元序列的三值逻辑结果（真、假或未知 `nil`）。
         *
         * @param words 已按空白拆分的查询词元数组。
         * @return 求值结果；语法无法识别或特性未知时返回 `nil`。
         */
        private func evaluate(_ words: [Substring]) -> Bool? {
            guard let first = words.first else { return nil }
            if first.hasPrefix("(") || (first == "not" && words.dropFirst().first?.hasPrefix("(") == true) {
                return condition(words, depth: 0)
            }
            let qualified = first == "not" || first == "only"
            let media = Array(words.dropFirst(qualified ? 1 : 0))
            guard let type = media.first, type.allSatisfy(EBookCSS.isIdentifierCharacter) else { return nil }
            if media.count > 1, media[1] != "and" || media.count < 3 { return nil }
            let applies = type == "all" || type == "screen"
            let result = if !applies { Optional(false) }
                         else if media.count == 1 { Optional(true) }
                         else { condition(Array(media.dropFirst(2)), depth: 0, allowsOr: false) }
            return first == "not" ? result.map { !$0 } : result
        }

        /**
         * @brief 递归求值媒体条件表达式（支持 `not`、`and`、`or` 及括号分组）。
         *
         * @param words 媒体条件词元序列。
         * @param depth 当前递归深度（限制最大 16 层）。
         * @param allowsOr 是否允许顶层出现 `or`（跟在媒体类型 `and` 后按规范不允许）。
         * @return 三值逻辑结果；未知或语法非法返回 `nil`。
         */
        private func condition(_ words: [Substring], depth: Int, allowsOr: Bool = true) -> Bool? {
            guard depth < 16, let first = words.first else { return nil }
            if first == "not" {
                guard words.count == 2 else { return nil }
                return inParentheses(words[1], depth: depth).map { !$0 }
            }
            guard !words.count.isMultiple(of: 2) else { return nil }
            if words.count == 1 { return inParentheses(first, depth: depth) }
            let join = words[1]
            guard join == "and" || join == "or" && allowsOr,
                  stride(from: 1, to: words.count, by: 2).allSatisfy({ words[$0] == join }) else { return nil }
            let decisive = join == "or"
            var unknown = false
            for index in stride(from: 0, to: words.count, by: 2) {
                guard words[index].first == "(" else { return nil }
                if let result = inParentheses(words[index], depth: depth) {
                    if result == decisive { return result }
                } else { unknown = true }
            }
            return unknown ? nil : !decisive
        }

        /**
         * @brief 求值括号包裹的嵌套媒体条件或单个媒体特性表达式。
         *
         * @param text 以 `(` 开头的括号表达式子串。
         * @param depth 当前递归深度。
         * @return 三值逻辑求值结果。
         */
        private func inParentheses(_ text: Substring, depth: Int) -> Bool? {
            guard text.first == "(" else { return nil }
            let rest = text.dropFirst()
            guard let end = EBookCSS.endOfFunction(rest), rest.index(after: end) == rest.endIndex else { return nil }
            let inner = rest[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            let words = EBookCSS.words(in: inner[...])
            if words.first?.hasPrefix("(") == true || words.first == "not" {
                return condition(words, depth: depth + 1)
            }
            return feature(inner[...])
        }

        /**
         * @brief 求值单个媒体特性表达式（如 `min-width: 600px`、`orientation: landscape` 或区间比较）。
         *
         * @param text 去掉外层括号后的媒体特性子串。
         * @return 特性求值结果；不受支持或视口缺失时返回 `nil`。
         */
        private func feature(_ text: Substring) -> Bool? {
            let parts = EBookCSS.components(text, separatedBy: ":")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if parts.count == 2 {
                let name = parts[0]
                let value = parts[1]
                if name == "orientation", let viewport {
                    guard value == "portrait" || value == "landscape" else { return nil }
                    return (viewport.width > viewport.height) == (value == "landscape")
                }
                let hasBound = name.hasPrefix("min-") || name.hasPrefix("max-")
                let key = hasBound ? String(name.dropFirst(4)) : name
                guard let actual = measure(key), let expected = threshold(value, for: key) else { return nil }
                if name.hasPrefix("min-") { return actual >= expected }
                if name.hasPrefix("max-") { return actual <= expected }
                return actual == expected
            }
            guard parts.count == 1 else { return nil }
            if parts[0] == "orientation" { return viewport.map { _ in true } }
            if let actual = measure(parts[0]) { return actual > 0 }
            return range(text)
        }

        /**
         * @brief 读取当前视口对应媒体特性的实际数值。
         *
         * @param name 特性名（支持 `width`、`height`、`aspect-ratio`）。
         * @return 对应的度量值；视口缺失或特性不支持时返回 `nil`。
         */
        private func measure(_ name: String) -> CGFloat? {
            guard let viewport, viewport.width.isFinite, viewport.height.isFinite,
                  viewport.width > 0, viewport.height > 0 else { return nil }
            switch name {
            case "width": return viewport.width
            case "height": return viewport.height
            case "aspect-ratio": return viewport.width / viewport.height
            default: return nil
            }
        }

        /**
         * @brief 将媒体查询中声明的阈值字符串解析为与 `measure(_:)` 同量纲的数值。
         *
         * @param input 阈值字符串（长度或宽高比分数）。
         * @param name 对应媒体特性名。
         * @return 解析得到的阈值；语法非法时返回 `nil`。
         */
        private func threshold(_ input: String, for name: String) -> CGFloat? {
            if name == "aspect-ratio" {
                let parts = input.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count <= 2, let first = parts.first,
                      let width = Double(first.trimmingCharacters(in: .whitespaces)), width.isFinite, width >= 0 else { return nil }
                if parts.count == 1 { return CGFloat(width) }
                guard let height = Double(parts[1].trimmingCharacters(in: .whitespaces)), height.isFinite, height > 0 else { return nil }
                return CGFloat(width / height)
            }
            guard !input.contains("%") else { return nil }
            return EBookCSSMeasurement(input, dimension: .length, allowsViewportUnits: true)?
                .resolve(relative: 0, em: 16, viewport: viewport)
        }

        /**
         * @brief 求值媒体查询区间语法（如 `400px <= width <= 800px`）。
         *
         * @param text 区间表达式子串。
         * @return 比较结果；表达式非法或特性不可度量时返回 `nil`。
         */
        private func range(_ text: Substring) -> Bool? {
            var values: [String] = []
            var operators: [String] = []
            var start = text.startIndex
            for index in EBookCSS.boundaries(in: text, for: ["<", ">", "="]) where index >= start {
                guard operators.count < 2 else { return nil }
                var end = text.index(after: index)
                if text[index] != "=", end < text.endIndex, text[end] == "=" { text.formIndex(after: &end) }
                values.append(text[start..<index].trimmingCharacters(in: .whitespacesAndNewlines))
                operators.append(String(text[index..<end]))
                start = end
            }
            values.append(text[start...].trimmingCharacters(in: .whitespacesAndNewlines))
            guard !operators.isEmpty, let axis = values.firstIndex(where: { measure($0) != nil }),
                  let actual = measure(values[axis]) else { return nil }
            if operators.count == 2 {
                guard axis == 1, operators[0].first == operators[1].first, operators[0] != "=" else { return nil }
            }
            let limits = values.enumerated().compactMap { index, value in index == axis ? actual : threshold(value, for: values[axis]) }
            guard limits.count == values.count else { return nil }
            return operators.enumerated().allSatisfy { index, op in
                let left = limits[index]
                let right = limits[index + 1]
                switch op {
                case "=": return left == right
                case "<": return left < right
                case ">": return left > right
                case "<=": return left <= right
                default: return left >= right
                }
            }
        }
    }

    /**
     * @brief 带容量、数量、循环引用与深度限制的章节样式表及 `@import` 递归加载器。
     */
    private struct Stylesheets {
        /// @brief 可选出版物资源提供者。
        let publication: (any ChapterResources)?
        /// @brief 媒体查询求值器，用于过滤不匹配的样式表与 `@import`。
        let media: Media
        /// @brief 按层叠顺序收集的 `(css, path)` 列表。
        private var sheets: [(css: String, path: String)] = []
        /// @brief 当前正在递归加载的资源路径集合，用于检测 `@import` 环路。
        private var active: Set<String> = []
        /// @brief 标记全部外部样式表是否均成功读取（若存在失败则不写入 `RuleCache`）。
        private(set) var complete = true
        /// @brief 允许读取的剩余总字节预算（初始 2 MiB）。
        private var remainingBytes = 2 * 1024 * 1024
        /// @brief 单章节最多允许加载的样式表总数上限（128）。
        static let limit = 128
        /// @brief 剩余可加载样式表计数。
        private var remainingSheets = Self.limit
        /// @brief 指示预算充足且当前任务未被取消。
        private var available: Bool { remainingSheets > 0 && remainingBytes > 0 && !Task.isCancelled }
        /// @brief 单份样式表的字节读取上限（不超过 512 KiB 且不超过剩余总预算）。
        private var sheetLimit: Int { min(remainingBytes, 512 * 1024) }

        /**
         * @brief 初始化样式表加载器。
         *
         * @param publication 可选出版物资源提供者。
         * @param media 媒体查询求值器。
         */
        init(publication: (any ChapterResources)?, media: Media) {
            self.publication = publication
            self.media = media
        }

        /**
         * @brief 按顺序读取章节声明的全部匹配样式表及其递归 `@import` 依赖。
         *
         * @param chapter 目标章节。
         * @return 展开后的 `(css, path)` 样式表序列。
         */
        mutating func read(_ chapter: EBookChapter) -> [(css: String, path: String)] {
            for sheet in chapter.stylesheets where available {
                switch sheet {
                case let .embedded(css, condition) where media.matches(condition):
                    remainingSheets -= 1
                    add(css, path: chapter.reference.path, depth: 0)
                case let .resource(reference, condition) where media.matches(condition):
                    addResource(reference, depth: 0)
                default: break
                }
            }
            return sheets
        }

        /**
         * @brief 读取单份外部样式表资源并递归处理其中的 `@import`。
         *
         * @param reference 外部样式表资源引用。
         * @param depth 当前 `@import` 递归深度（最大 16 层）。
         */
        private mutating func addResource(_ reference: EBookReference, depth: Int) {
            guard let publication, available, depth <= 16, active.insert(reference.path).inserted else { return }
            defer { active.remove(reference.path) }
            remainingSheets -= 1
            guard let css = try? publication.stylesheet(for: reference, limit: sheetLimit) else {
                complete = false
                return
            }
            add(css, path: reference.path, depth: depth)
        }

        /**
         * @brief 扣减字节预算，先加载前置 `@import` 样式表，再追加当前样式表正文。
         *
         * @param css 样式表源码。
         * @param path 样式表所在出版物路径。
         * @param depth 当前 `@import` 递归深度。
         */
        private mutating func add(_ css: String, path: String, depth: Int) {
            let size = css.utf8.count
            guard size <= sheetLimit else { return }
            remainingBytes -= size
            let leading = EBookCSS.imports(in: EBookCSS.withoutComments(css), media: media)
            for item in leading.references where available {
                if let reference = publication?.styleResource(item, from: path) { addResource(reference, depth: depth + 1) }
            }
            sheets.append((leading.body, path))
        }
    }

    /**
     * @brief 解析样式表开头连续的 `@charset` 与 `@import` 规则，返回满足当前媒体查询的导入地址及剩余主体。
     *
     * @param css 已去除注释的 CSS 源码。
     * @param media 媒体查询求值器。
     * @return 元组 `(references, body)`，包含符合条件的导入 URL 列表与剩余规则体。
     */
    private static func imports(in css: String, media: Media) -> (references: [String], body: String) {
        var text = css.drop(while: { $0.isWhitespace || $0 == "\u{feff}" })
        var references: [String] = []
        while true {
            let prefix = text.prefix(8).lowercased()
            let keyword = prefix == "@charset" ? "@charset" : "@import"
            guard prefix.hasPrefix(keyword) else { break }
            let value = text.dropFirst(keyword.count)
            guard let first = value.first, first.isWhitespace || first == "\"" || first == "'",
                  let end = boundaries(in: value, for: [";", "{", "}"]).first(where: { _ in true }), value[end] == ";" else { break }
            let statement = value[..<end]
            text = value[value.index(after: end)...].drop(while: \.isWhitespace)
            if keyword == "@import", references.count < 128, let address = address(in: statement, allowQuoted: true),
               media.matches(String(address.rest)) {
                references.append(address.url)
            }
        }
        return (references, String(text))
    }

    /**
     * @brief 移除 CSS 源码中的块注释（`/* ... */`）。
     *
     * @param css 原始 CSS 字符串。
     * @return 移除注释后的 CSS 字符串。
     */
    private static func withoutComments(_ css: String) -> String {
        css.replacingOccurrences(of: #"(?s)/\*.*?\*/"#, with: "", options: .regularExpression)
    }

    /**
     * @brief 解析样式表头部的命名 `@namespace prefix "uri";` 或 `@namespace prefix url(...);` 语句。
     *
     * @param statement 单条不带末尾分号的语句子串。
     * @return 解析成功时返回 `(prefix, uri)` 元组；非有效命名空间声明时返回 `nil`。
     */
    private static func attributeNamespace(_ statement: Substring) -> (String, String)? {
        let text = statement.drop(while: isCSSWhitespace)
        let keyword = "@namespace"
        guard text.prefix(keyword.count).lowercased() == keyword else { return nil }
        let afterKeyword = text.dropFirst(keyword.count)
        guard let separator = afterKeyword.first, isCSSWhitespace(separator) else { return nil }
        let declaration = afterKeyword.drop(while: isCSSWhitespace)
        let prefix = declaration.prefix(while: isIdentifierCharacter)
        let afterPrefix = declaration.dropFirst(prefix.count)
        guard !prefix.isEmpty, let separator = afterPrefix.first, isCSSWhitespace(separator) else { return nil }
        let resource = afterPrefix.drop(while: isCSSWhitespace)
        if let (uri, rest) = quotedCSSString(resource), rest.allSatisfy(isCSSWhitespace), !uri.isEmpty {
            return (String(prefix), uri)
        }
        guard let address = address(in: resource), address.rest.allSatisfy(isCSSWhitespace) else { return nil }
        return (String(prefix), address.url)
    }

    /**
     * @brief 计算并返回指定章节元素层叠与变量展开后的所有 CSS 声明值。
     *
     * @param element 目标章节元素。
     * @param instanceRoot 可选的 SVG `<use>` 实例根路径；普通文档匹配传 `nil`。
     * @return 属性名到最终声明值字符串的字典。
     */
    public func declarations(for element: EBookChapter.Element, instanceRoot: [Int]? = nil) -> [String: String] {
        resolved(for: element, instanceRoot: instanceRoot).mapValues(\.value)
    }

    /**
     * @brief 指示当前样式表或章节内联属性中是否存在任何 `display` 或 `visibility` 声明。
     *
     * 可用于在不存在相关规则时快速跳过固定版面可见性全树扫描。
     */
    public var hasDisplayOrVisibilityStyles: Bool {
        indexed.values.contains { rules in
            rules.contains { $0.declarations["display"] != nil || $0.declarations["visibility"] != nil }
        } || chapter.elements.contains { element in
            element.attributes["display"] != nil || element.attributes["visibility"] != nil
                || element.attributes["style"]?.localizedCaseInsensitiveContains("display") == true
                || element.attributes["style"]?.localizedCaseInsensitiveContains("visibility") == true
        }
    }

    /**
     * @brief 指示当前样式表或章节内联样式中是否存在任何 `white-space` 声明。
     */
    public var hasWhitespaceStyles: Bool {
        indexed.values.contains { rules in rules.contains { $0.declarations["white-space"] != nil } }
            || chapter.elements.contains { $0.attributes["style"]?.localizedCaseInsensitiveContains("white-space") == true }
    }

    /**
     * @brief 计算 SVG 元素最终生效的 CSS 与表现属性声明。
     *
     * 在常规层叠和 `var()` 展开的基础上，进一步处理：
     * - SVG 表现属性与 `clip-path`/`d` 的 `inherit` 回溯；
     * - 独立变换属性（`translate`/`rotate`/`scale`）与 `transform` 的合成；
     * - 外部样式表中 `fill`、`stroke`、`clip-path`、`mask-image`、`marker-*`、`shape-*`、`filter` 相对 URL 的路径重定基。
     *
     * @param element 目标 SVG 元素。
     * @param instanceRoot 若处于 `<use>` 实例化子树中，则为实例根路径；否则为 `nil`。
     * @param instanceVariables 从 `<use>` 宿主继承的自定义属性表。
     * @param instancePathData 从 `<use>` 宿主继承的 SVG `d` 路径数据（用于 `d: inherit`）。
     * @return 规范化后的 SVG 样式属性字典。
     */
    public func svgDeclarations(for element: EBookChapter.Element, instanceRoot: [Int]? = nil,
                         instanceVariables: Variables = [:], instancePathData: String? = nil) -> [String: String] {
        let isSVG = element.namespace == EBookMarkup.svgNamespace
        var declarations = resolved(for: element, instanceRoot: instanceRoot, instanceVariables: instanceVariables,
                                    includePresentationAttributes: isSVG)
        if declarations["clip-path"]?.value == "inherit" {
            declarations["clip-path"] = inheritedClipDeclaration(for: element, instanceRoot: instanceRoot,
                                                               instanceVariables: instanceVariables)
                ?? Declaration(value: "none", important: false, path: chapter.reference.path)
        }
        var values = declarations.mapValues(\.value)
        let transforms = Self.individualTransforms.compactMap { property -> String? in
            guard let specified = values.removeValue(forKey: property),
                  let value = nonInheritedValue(specified, for: property, at: element),
                  !Self.transformKeywords.contains(value.lowercased()) else { return nil }
            return Self.transformFunction(value, property: property)
        }
        if !transforms.isEmpty {
            let base = values["transform"] ?? (isSVG ? element.attributes["transform"] : nil)
            let list = base.flatMap { nonInheritedValue($0, for: "transform", at: element) }
            let functions = list.flatMap { Self.transformKeywords.contains($0.lowercased()) ? nil : $0 }
            values["transform"] = (transforms + (functions.map { [$0] } ?? [])).joined(separator: " ")
        }
        // In SVG markup, rotate assigns angles to individual glyphs.
        if isSVG, let rotation = element.attributes["rotate"], Self.mayUseVariables(rotation) {
            let variables = computedVariables(for: element, instanceRoot: instanceRoot, instanceVariables: instanceVariables)
            let expanded = Self.expandVariables(rotation) { variables[$0] }
            values["rotate"] = expanded.flatMap { $0.isEmpty ? nil : $0 } ?? "0"
        }
        if values["d"] == "inherit" {
            values["d"] = inheritedSVGPathData(for: element, instanceRoot: instanceRoot,
                                               instanceVariables: instanceVariables, instancePathData: instancePathData)
        }
        func rebase(_ value: Substring, from path: String, acceptsImageData: Bool = false) -> String {
            guard let address = Self.address(in: value), !address.url.hasPrefix("#") else { return String(value) }
            if acceptsImageData, EBookReference.isDataURL(address.url) { return String(value) }
            if let reference = EBookReference(href: address.url, from: path) {
                let directoryDepth = chapter.reference.path.split(separator: "/").dropLast().count
                let encodedPath = reference.path.split(separator: "/").map { Self.encodeURLComponent(String($0)) }.joined(separator: "/")
                let path = String(repeating: "../", count: directoryDepth) + encodedPath
                let fragment = reference.fragment.map { "#" + Self.encodeURLComponent($0) } ?? ""
                return "url(\"\(path)\(fragment)\")\(address.rest)"
            } else {
                if publication?.styleResource(address.url, from: path) != nil { return String(value) }
                // Keep a resource that could not be resolved against the stylesheet invalid in the reading document.
                let fragment = address.url.contains("#") ? "#resource" : ""
                return "url(\"about:invalid\(fragment)\")\(address.rest)"
            }
        }
        for key in ["fill", "stroke", "clip-path", "mask-image"] + ["marker-start", "marker-mid", "marker-end"] {
            guard let declaration = declarations[key], declaration.path != chapter.reference.path else { continue }
            let value = declaration.value[...]
            if key == "mask-image" {
                values[key] = Self.components(value, separatedBy: ",")
                    .map { rebase($0, from: declaration.path, acceptsImageData: true) }.joined(separator: ",")
            } else {
                values[key] = rebase(value, from: declaration.path)
            }
        }
        for key in ["shape-inside", "shape-subtract"] {
            guard let declaration = declarations[key], declaration.path != chapter.reference.path else { continue }
            values[key] = Self.components(declaration.value[...], separatedBy: ",").map { component in
                Self.words(in: component).map { rebase($0, from: declaration.path) }.joined(separator: " ")
            }.joined(separator: ", ")
        }
        if let filter = declarations["filter"], filter.path != chapter.reference.path, filter.value.utf8.count <= 16_384 {
            var rest = filter.value.drop(while: \.isWhitespace)
            var tokens: [String] = []
            while !rest.isEmpty, tokens.count < 16 {
                if let address = Self.address(in: rest) {
                    tokens.append(rebase(rest[..<address.rest.startIndex], from: filter.path))
                    rest = address.rest
                } else if let function = Self.filterFunction(in: rest) {
                    tokens.append(String(rest[..<function.rest.startIndex]))
                    rest = function.rest
                } else { break }
                rest = rest.drop(while: \.isWhitespace)
            }
            if rest.isEmpty { values["filter"] = tokens.joined(separator: " ") }
        }
        return values
    }

    /**
     * @brief 沿祖先链向上解析 SVG 元素 `clip-path: inherit` 对应的非继承声明。
     *
     * @param element 当前 SVG 元素。
     * @param instanceRoot `<use>` 实例根路径。
     * @param instanceVariables 实例继承的自定义属性表。
     * @return 首个非 `inherit` 的 `clip-path` 声明；到达根部仍未找到时返回 `nil`。
     */
    private func inheritedClipDeclaration(for element: EBookChapter.Element, instanceRoot: [Int]?,
                                          instanceVariables: Variables) -> Declaration? {
        var path = element.path
        while !path.isEmpty, path != instanceRoot {
            path.removeLast()
            guard let parent = chapter.element(at: path) else { return nil }
            let clip = resolved(for: parent, instanceRoot: instanceRoot, instanceVariables: instanceVariables,
                                includePresentationAttributes: parent.namespace == EBookMarkup.svgNamespace)["clip-path"]
            if clip?.value != "inherit" { return clip }
        }
        return nil
    }

    /**
     * @brief 沿祖先链向上解析 SVG 元素 `d: inherit` 对应的路径数据字符串。
     *
     * @param element 当前 SVG 元素。
     * @param instanceRoot `<use>` 实例根路径。
     * @param instanceVariables 实例继承的自定义属性表。
     * @param instancePathData 实例宿主传入的继承路径数据。
     * @return 解析得到的 SVG 路径数据字符串；无可用路径时返回空串。
     */
    private func inheritedSVGPathData(for element: EBookChapter.Element, instanceRoot: [Int]?,
                                      instanceVariables: Variables, instancePathData: String?) -> String {
        var path = element.path
        while true {
            if path == instanceRoot { return instancePathData ?? "" }
            guard !path.isEmpty else { return "" }
            path.removeLast()
            guard let parent = chapter.element(at: path) else { return "" }
            let style = resolved(for: parent, instanceRoot: instanceRoot, instanceVariables: instanceVariables,
                                 includePresentationAttributes: parent.namespace == EBookMarkup.svgNamespace)
            guard let value = style["d"]?.value else { return parent.attributes["d"] ?? "" }
            if value != "inherit" { return value }
        }
    }

    /**
     * @brief 解析 CSS 函数调用形式（如 `blur(4px)`、`path("...")`），返回小写函数名、括号内参数与后续文本。
     *
     * @param text 以函数名开头的 CSS 子串。
     * @return 元组 `(name, arguments, rest)`；括号不匹配或缺少函数名时返回 `nil`。
     */
    public static func filterFunction(in text: Substring) -> (name: String, arguments: Substring, rest: Substring)? {
        guard let open = text.firstIndex(of: "("), open != text.startIndex else { return nil }
        let name = text[..<open].lowercased()
        let start = text.index(after: open)
        var depth = 1
        for index in text[start...].indices {
            if text[index] == "(" { depth += 1 }
            if text[index] == ")" { depth -= 1 }
            if depth == 0 { return (name, text[start..<index], text[text.index(after: index)...]) }
        }
        return nil
    }

    /**
     * @brief 对 URL 路径段或片段标识执行 RFC 3986 非保留字符集百分号编码。
     *
     * @param value 待编码的路径段或片段字符串。
     * @return 百分号编码后的字符串。
     */
    private static func encodeURLComponent(_ value: String) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }

    /**
     * @brief 解析元素背景相关 CSS 声明，并在其来源样式表路径下提供背景图像资源解析器。
     *
     * @param element 目标章节元素。
     * @param make 接收样式字典与相对地址解析闭包并构造调用方所需背景对象的回调。
     * @return 回调 `make` 返回的结果。
     */
    public func backgrounds<Result>(for element: EBookChapter.Element, make: ([String: String], (String) -> EBookReference?) -> Result) -> Result {
        let values = resolved(for: element)
        let path = values["background-image"]?.path ?? chapter.reference.path
        var style = values.mapValues(\.value)
        style["background-blend-mode"] = nonInheritedValue(style["background-blend-mode"], for: "background-blend-mode", at: element)
        return make(style) { address in
            if EBookReference.isDataURL(address) { return inlineImages.reference(for: address) }
            return Self.reference(address, from: path, publication: publication)
        }
    }

    /**
     * @brief 对非默认继承的 CSS 属性处理显式 `inherit` 关键字，沿祖先元素链查找实际指定值。
     *
     * @param specified 当前元素上的属性值。
     * @param property CSS 属性名。
     * @param element 当前章节元素。
     * @return 解析后的属性值；若非 `inherit` 则原样返回，若直至根部仍无有效值则返回 `nil`。
     */
    public func nonInheritedValue(_ specified: String?, for property: String, at element: EBookChapter.Element) -> String? {
        guard specified?.lowercased() == "inherit" else { return specified }
        for depth in (0..<element.path.count).reversed() {
            guard let ancestor = chapter.element(at: Array(element.path.prefix(depth))) else { continue }
            let value = declarations(for: ancestor)[property]
            if value?.lowercased() != "inherit" { return value }
        }
        return nil
    }

    /**
     * @brief 将 CSS 混合模式名称映射为 Core Graphics 的 `CGBlendMode`。
     *
     * @param value CSS 混合模式关键字（大小写不敏感）。
     * @return 对应的 `CGBlendMode`；不受支持或为 `nil` 时返回 `nil`。
     */
    public static func blendMode(_ value: String?) -> CGBlendMode? {
        value.flatMap { blendModes[$0.lowercased()] }
    }

    /// @brief CSS 混合模式关键字到 `CGBlendMode` 的静态映射表。
    private static let blendModes: [String: CGBlendMode] = [
        "normal": .normal, "multiply": .multiply, "screen": .screen, "overlay": .overlay,
        "darken": .darken, "lighten": .lighten, "color-dodge": .colorDodge, "color-burn": .colorBurn,
        "hard-light": .hardLight, "soft-light": .softLight, "difference": .difference, "exclusion": .exclusion,
        "hue": .hue, "saturation": .saturation, "color": .color, "luminosity": .luminosity, "plus-lighter": .plusLighter
    ]

    /**
     * @brief 校验 `mix-blend-mode` 或 `isolation` 属性值是否合法。
     *
     * @param value 声明值。
     * @param property 属性名（`isolation` 或 `mix-blend-mode`）。
     * @return 合法时返回 `true`。
     */
    private static func validCompositingValue(_ value: String, property: String) -> Bool {
        let normalized = value.lowercased()
        if ["initial", "inherit", "unset", "revert", "revert-layer"].contains(normalized) { return true }
        if property == "isolation" { return normalized == "auto" || normalized == "isolate" }
        return blendMode(normalized) != nil
    }

    /**
     * @brief 对指定元素执行选择器匹配、优先级与源序排序、规则合并及内联 `style` 覆盖。
     *
     * @param element 目标章节元素。
     * @param instanceRoot 可选的 `<use>` 实例根路径。
     * @return 层叠完成但尚未展开 `var()` 的声明字典。
     */
    private func cascaded(for element: EBookChapter.Element, instanceRoot: [Int]?) -> [String: Declaration] {
        guard !indexed.isEmpty else {
            return element.attributes["style"].map { Self.parse(support, $0[...], path: chapter.reference.path) } ?? [:]
        }
        let context = SelectorMatch(chapter: chapter, instanceRoot: instanceRoot, siblingPositions: siblingPositions,
                                    languages: languages)
        let tokens = element.attributes["class"]?.split(whereSeparator: \.isWhitespace) ?? []
        var matching: [Rule] = []
        func collect(_ key: String) {
            guard let rules = indexed[key] else { return }
            // Only the rightmost term matches this element. Relatives use their own classes.
            for rule in rules where rule.selector.matches(element, in: context, classTokens: tokens) {
                matching.append(rule)
            }
        }
        collect("*")
        collect(element.name)
        if let id = element.id { collect("#\(id)") }
        if tokens.count == 1 {
            collect(".\(tokens[0])")
        } else if !tokens.isEmpty {
            for token in Set(tokens) { collect(".\(token)") }
        }
        matching.sort {
            ($0.selector.specificity, $0.order) < ($1.selector.specificity, $1.order)
        }
        var result = matching.first?.declarations ?? [:]
        for rule in matching.dropFirst() { result.merge(rule.declarations, uniquingKeysWith: Self.preferred) }
        if let style = element.attributes["style"] {
            result.merge(Self.parse(support, style[...], path: chapter.reference.path), uniquingKeysWith: Self.preferred)
        }
        return result
    }

    /**
     * @brief 计算并返回指定元素生效的全部 CSS 自定义属性（`--*`）映射表（含继承与循环依赖检测）。
     *
     * 普通文档元素的结果会缓存在 `variableCache` 中以加速深层子树求值。
     *
     * @param element 目标章节元素。
     * @param instanceRoot 可选的 `<use>` 实例根路径。
     * @param instanceVariables 从 `<use>` 宿主继承的自定义属性表。
     * @return 自定义属性名到计算值的字典。
     */
    public func computedVariables(for element: EBookChapter.Element, instanceRoot: [Int]? = nil,
                           instanceVariables: Variables = [:]) -> Variables {
        if !hasCustomProperties { return instanceVariables }
        let cacheKey = instanceRoot == nil ? element.path.map(String.init).joined(separator: "/") as NSString : nil
        if let cacheKey, let cached = variableCache.entries.object(forKey: cacheKey) { return cached.values }
        let local = cascaded(for: element, instanceRoot: instanceRoot)
        let values = computedVariables(for: element, local: local, instanceRoot: instanceRoot, instanceVariables: instanceVariables)
        if let cacheKey {
            let cost = values.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count + 32 }
            variableCache.entries.setObject(VariableCache.Entry(values), forKey: cacheKey, cost: cost)
        }
        return values
    }

    /**
     * @brief 结合父元素继承变量与当前元素的本地自定义属性声明解析最终变量表。
     *
     * @param element 目标元素。
     * @param local 元素已层叠的本地声明字典。
     * @param instanceRoot 可选 `<use>` 实例根路径。
     * @param instanceVariables 宿主实例继承的自定义属性表。
     * @return 解析完成的自定义属性表。
     */
    private func computedVariables(for element: EBookChapter.Element, local: [String: Declaration],
                                   instanceRoot: [Int]?, instanceVariables: Variables) -> Variables {
        let inherited: Variables
        if element.path == instanceRoot || element.path.isEmpty {
            inherited = instanceVariables
        } else if let parent = chapter.element(at: Array(element.path.dropLast())) {
            inherited = computedVariables(for: parent, instanceRoot: instanceRoot, instanceVariables: instanceVariables)
        } else { inherited = instanceVariables }
        let custom = local.filter { Self.isCustomProperty($0.key) }.mapValues(\.value)
        guard !custom.isEmpty else { return inherited }
        return VariableResolver(declarations: custom, inherited: inherited).values()
    }

    /**
     * @brief 执行完整的元素声明求解流程：层叠、合并 SVG 表现属性、展开 `var()`、延迟简写展开及展开后合法性回退。
     *
     * @param element 目标元素。
     * @param instanceRoot 可选 `<use>` 实例根路径。
     * @param instanceVariables 宿主实例继承的自定义属性表。
     * @param includePresentationAttributes 是否将 SVG 元素属性作为表现属性参与变量展开与求值。
     * @return 剔除 `--*` 声明后的最终属性声明字典。
     */
    private func resolved(for element: EBookChapter.Element, instanceRoot: [Int]? = nil,
                          instanceVariables: Variables = [:], includePresentationAttributes: Bool = false) -> [String: Declaration] {
        let local = cascaded(for: element, instanceRoot: instanceRoot)
        var output = local
        if includePresentationAttributes {
            if output["clip-path"] == nil, let value = element.attributes["clip-path"], !Self.mayUseVariables(value) {
                output["clip-path"] = Declaration(value: support.clipValue(value) ?? "none",
                                                  important: false, path: chapter.reference.path)
            }
            for (property, value) in element.attributes where (Self.properties.contains(property) || support.additionalProperties.contains(property))
                && !Self.individualTransforms.contains(property) && Self.mayUseVariables(value) {
                let shorthand = property == "marker" || property == "mask" ? property : nil
                for key in support.expand(property, value: value, pending: Self.mayUseVariables(value)).keys
                    where output[key] == nil && (shorthand == nil || element.attributes[key] == nil) {
                    output[key] = Declaration(value: value, important: false, needsExpansion: true,
                                              path: chapter.reference.path, shorthand: shorthand)
                }
            }
        }
        var variables: Variables?
        for (key, declaration) in output {
            if Self.isCustomProperty(key) {
                output.removeValue(forKey: key)
                continue
            }
            guard declaration.needsExpansion else { continue }
            if variables == nil {
                variables = hasCustomProperties
                    ? computedVariables(for: element, local: local, instanceRoot: instanceRoot, instanceVariables: instanceVariables)
                    : instanceVariables
            }
            var value = Self.expandVariables(declaration.value) { variables?[$0] }
            if value?.isEmpty == true { value = nil }
            if let shorthand = declaration.shorthand {
                value = value.flatMap { support.expand(shorthand, value: $0, pending: Self.mayUseVariables($0))[key] }
                if shorthand == "inset", value == nil { value = "auto" }
                if shorthand == "margin", value == nil { value = "0" }
            }
            if key == "paint-order", let candidate = value, !Self.validPaintOrder(support, candidate) { value = nil }
            if key == "shape-rendering", value.map(Self.validShapeRendering) != true { value = "unset" }
            if key == "image-rendering", value.map(support.supportsSampling) != true { value = "unset" }
            if key == "pointer-events", value.map({ Self.validPointerEvents(support, $0) }) != true { value = "unset" }
            if Self.fontFeatureProperties.contains(key),
               value.map({ Self.validFontFeatures($0, property: key) }) != true { value = "unset" }
            if ["object-fit", "object-position"].contains(key),
               value.map({ Self.validObjectPlacement(support, $0, property: key) }) != true { value = "initial" }
            if key == "z-index", value.map(Self.validZIndex) != true { value = "auto" }
            if key == "clip-path" { value = value.flatMap(support.clipValue) ?? "none" }
            if key == "d" { value = value.flatMap { Self.svgPathDeclaration(support, $0) } ?? "" }
            if value == nil, includePresentationAttributes, !Self.individualTransforms.contains(key),
               element.attributes[key] != nil || declaration.shorthand.map({ element.attributes[$0] != nil }) == true {
                value = Self.invalidPresentationValue(key)
            }
            output[key] = value.map { Declaration(value: $0, important: declaration.important, path: declaration.path) }
        }
        if let display = output["display"], display.value != "none", display.value.lowercased() == "none" {
            output["display"] = Declaration(value: "none", important: display.important, path: display.path)
        }
        return output
    }

    /**
     * @brief 返回 SVG 表现属性在 `var()` 展开失效时应使用的规范初始/回退值。
     *
     * @param property SVG 表现属性名。
     * @return 对应的回退值字符串；无特定回退值时返回 `nil`。
     */
    private static func invalidPresentationValue(_ property: String) -> String? {
        switch property {
        case "fill", "stroke": return "unset"
        case "clip-path", "mask-image", "filter", "marker-start", "marker-mid", "marker-end": return "none"
        case "opacity", "fill-opacity", "stroke-opacity": return "1"
        case "x", "y", "cx", "cy", "r", "dx", "dy", "rotate", "baseline-shift": return "0"
        case "width", "height", "rx", "ry", "dominant-baseline", "alignment-baseline": return "auto"
        case "visibility": return "visible"
        case "display": return "inline"
        case "paint-order": return "initial"
        default: return nil
        }
    }

    /**
     * @brief 解析 CSS `font-family` 列表，去除首尾空白与引号并过滤空项。
     *
     * @param source `font-family` 属性值字符串。
     * @return 按优先级顺序排列的字体族名称数组。
     */
    public static func families(_ source: String) -> [String] {
        components(source[...], separatedBy: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
        }.filter { !$0.isEmpty }
    }

    /// @brief 支持解析为 OpenType 特性表的字体特性 CSS 属性集合。
    private static let fontFeatureProperties: Set<String> = ["font-feature-settings", "font-variant-ligatures"]
    /// @brief `font-variant-ligatures` 关键字到对应 OpenType 连字标签的映射表。
    private static let ligatureTags = [
        "common-ligatures": ["liga", "clig"], "discretionary-ligatures": ["dlig"],
        "historical-ligatures": ["hlig"], "contextual": ["calt"]
    ]

    /**
     * @brief 将 `font-feature-settings` 或 `font-variant-ligatures` 声明解析为 OpenType 四字符标签开关字典。
     *
     * @param source 属性值字符串。
     * @param property 属性名（`font-feature-settings` 或 `font-variant-ligatures`）。
     * @return 4 字节 ASCII 标签到整型值（`0`/`1`/索引）的映射表；语法非法时返回 `nil`。
     */
    public static func fontFeatures(_ source: String, property: String) -> [String: Int]? {
        let value = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyword = value.lowercased()
        if keyword == "normal" || keyword == "initial" { return [:] }
        if property == "font-variant-ligatures" {
            if keyword == "none" {
                return Dictionary(uniqueKeysWithValues: ligatureTags.values.joined().map { ($0, 0) })
            }
            var features: [String: Int] = [:]
            for word in words(in: value[...]) {
                let token = word.lowercased()
                let disabled = token.hasPrefix("no-")
                let name = disabled ? String(token.dropFirst(3)) : token
                guard let tags = ligatureTags[name], tags.allSatisfy({ features[$0] == nil }) else { return nil }
                for tag in tags { features[tag] = disabled ? 0 : 1 }
            }
            return features.isEmpty ? nil : features
        }
        var features: [String: Int] = [:]
        for component in components(value[...], separatedBy: ",") {
            let item = component.drop(while: \.isWhitespace)
            guard let (tag, remainder) = quotedCSSString(item), tag.utf8.count == 4,
                  tag.utf8.allSatisfy({ (0x20...0x7e).contains($0) }) else { return nil }
            let setting = remainder.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch setting {
            case "", "on": features[tag] = 1
            case "off": features[tag] = 0
            default:
                guard let index = Int(setting), index >= 0 else { return nil }
                features[tag] = index
            }
        }
        return features
    }

    /**
     * @brief 校验字体特性属性值是否为 CSS 全局关键字或合法的 OpenType 特性声明。
     *
     * @param value 属性值字符串。
     * @param property 属性名。
     * @return 合法时返回 `true`。
     */
    private static func validFontFeatures(_ value: String, property: String) -> Bool {
        ["inherit", "unset", "revert", "revert-layer"].contains(value.lowercased()) || fontFeatures(value, property: property) != nil
    }

    /**
     * @brief 解析 `@font-face` 声明块并构建 `FontFace` 描述。
     *
     * @param support 样式支持能力类型。
     * @param source `@font-face` 大括号内部的声明文本。
     * @param path 样式表所在出版物路径。
     * @param publication 可选出版物资源提供者。
     * @return 有效的 `FontFace` 实例；缺少 `font-family` 或有效 `src` 时返回 `nil`。
     */
    private static func fontFace(_ support: any ChapterStyleSupport.Type, _ source: Substring, path: String, publication: (any ChapterResources)?) -> FontFace? {
        let declarations = parse(support, source, path: path,
                                 allowing: ["font-family", "font-style", "font-weight", "src", "font-feature-settings", "unicode-range"])
        guard let name = declarations["font-family"]?.value, let family = families(name).first,
              let src = declarations["src"]?.value else { return nil }
        let sources = components(src[...], separatedBy: ",").prefix(16).compactMap { component -> EBookReference? in
            guard let address = address(in: component) else { return nil }
            return reference(address.url, from: path, publication: publication)
        }
        guard !sources.isEmpty else { return nil }
        let weight = declarations["font-weight"]?.value.lowercased() ?? "normal"
        let slant = declarations["font-style"]?.value.lowercased() ?? "normal"
        let features = declarations["font-feature-settings"].flatMap { fontFeatures($0.value, property: "font-feature-settings") } ?? [:]
        return FontFace(family: family, bold: weight == "bold" || (Int(weight) ?? 400) >= 600,
                        italic: slant == "italic" || slant.hasPrefix("oblique"), sources: sources, features: features,
                        unicodeRange: declarations["unicode-range"].flatMap { unicodeRange($0.value) })
    }

    /**
     * @brief 解析 `@font-face` 的 `unicode-range` 列表（支持单码点、区间 `U+A-B` 与通配符 `U+4??`）。
     *
     * 自动跳过 UTF-16 代理项码位区间 `0xD800...0xDFFF`。
     *
     * @param value `unicode-range` 属性值字符串。
     * @return 解析得到的 `CharacterSet`；存在语法错误或非法码点范围时返回 `nil`。
     */
    private static func unicodeRange(_ value: String) -> CharacterSet? {
        func codePoint(_ text: Substring) -> UInt32? {
            guard (1...6).contains(text.utf8.count), text.utf8.allSatisfy({
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
            }) else { return nil }
            return UInt32(text, radix: 16)
        }
        var coverage = CharacterSet()
        for token in value.split(separator: ",", omittingEmptySubsequences: false) {
            let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard token.hasPrefix("U+") || token.hasPrefix("u+") else { return nil }
            let payload = token.dropFirst(2)
            let lower: UInt32
            let upper: UInt32
            if let wildcard = payload.firstIndex(of: "?") {
                let digits = payload[..<wildcard]
                let suffix = payload[wildcard...]
                guard payload.utf8.count <= 6, suffix.allSatisfy({ $0 == "?" }),
                      let prefix = digits.isEmpty ? 0 : codePoint(digits) else { return nil }
                let shift = suffix.utf8.count * 4
                lower = prefix << shift
                upper = lower + (1 << shift) - 1
            } else {
                let bounds = payload.split(separator: "-", omittingEmptySubsequences: false)
                guard (1...2).contains(bounds.count), let first = codePoint(bounds[0]),
                      let last = codePoint(bounds[bounds.count - 1]) else { return nil }
                lower = first
                upper = last
            }
            guard lower <= upper, upper <= 0x10ffff else { return nil }
            // Surrogate code points have no Unicode scalar, even inside a valid authored interval.
            for block: ClosedRange<UInt32> in [0...0xd7ff, 0xe000...0x10ffff] {
                let start = max(lower, block.lowerBound)
                let end = min(upper, block.upperBound)
                if start <= end, let first = Unicode.Scalar(start), let last = Unicode.Scalar(end) {
                    coverage.insert(charactersIn: first...last)
                }
            }
        }
        return coverage
    }

    /**
     * @brief 基于样式表所在路径将 CSS 资源 URL 解析为 `EBookReference`。
     *
     * @param url 原始 URL 字符串。
     * @param path 来源样式表的出版物路径。
     * @param publication 可选出版物资源提供者。
     * @return 解析得到的资源引用；无效地址时返回 `nil`。
     */
    private static func reference(_ url: String, from path: String, publication: (any ChapterResources)?) -> EBookReference? {
        if let publication { return publication.styleResource(url, from: path) }
        return EBookReference(href: url, from: path)
    }

    /**
     * @brief 从 CSS 词法片段开头提取 `url(...)` 或（当 `allowQuoted` 为 `true` 时）裸引号字符串地址。
     *
     * @param source 输入 CSS 子串。
     * @param allowQuoted 是否允许无 `url()` 包裹的纯引号字符串（如 `@import "..."`），默认为 `false`。
     * @return 元组 `(url, rest)`，分别为提取出的非空 URL 与紧随其后的剩余子串；不匹配时返回 `nil`。
     */
    public static func address(in source: Substring, allowQuoted: Bool = false) -> (url: String, rest: Substring)? {
        var text = source.drop(while: \.isWhitespace)
        let wrapped = text.prefix(4).lowercased() == "url("
        if wrapped { text = text.dropFirst(4).drop(while: \.isWhitespace) }
        let quoted = text.first == "\"" || text.first == "'"
        guard wrapped || (allowQuoted && quoted) else { return nil }
        let delimiter = quoted ? text.removeFirst() : ")"
        guard let end = text.firstIndex(of: delimiter), end != text.startIndex else { return nil }
        let url = text[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        var rest = text[text.index(after: end)...]
        if wrapped, quoted {
            rest = rest.drop(while: \.isWhitespace)
            guard rest.first == ")" else { return nil }
            rest = rest.dropFirst()
        }
        return url.isEmpty ? nil : (url, rest)
    }

    /**
     * @brief 判断属性名是否为合法的 CSS 自定义属性（以 `--` 开头且后续均为标识符字符）。
     *
     * @param name 属性名。
     * @return 合法自定义属性返回 `true`。
     */
    private static func isCustomProperty(_ name: String) -> Bool {
        name.hasPrefix("--") && name.count > 2 && name.allSatisfy(isIdentifierCharacter)
    }

    /**
     * @brief 判断字符是否可出现在 CSS 标识符中（字母、数字、`-` 或 `_`）。
     *
     * @param character 待检测字符。
     * @return 合法标识符字符返回 `true`。
     */
    private static func isIdentifierCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "-" || character == "_"
    }

    /**
     * @brief 快速检测属性值字符串中是否可能包含 `var(` 引用（大小写不敏感）。
     *
     * @param value 属性值字符串。
     * @return 包含 `var(` 时返回 `true`。
     */
    private static func mayUseVariables(_ value: String) -> Bool {
        value.range(of: "var(", options: .caseInsensitive) != nil
    }

    /**
     * @brief 描述属性值中单次顶层 `var(--name[, fallback])` 函数调用的位置与参数。
     */
    private struct VariableCall {
        /// @brief 整个 `var(...)` 在原字符串中的范围。
        let range: Range<String.Index>
        /// @brief 被引用的自定义属性名称。
        let name: String
        /// @brief 可选的逗号后回退值子串。
        let fallback: Substring?
    }

    /**
     * @brief 扫描属性值子串并提取全部顶层 `var(...)` 调用，自动跳过字符串字面量与 `url(...)`。
     *
     * @param source 待扫描的属性值子串。
     * @return 提取出的 `VariableCall` 列表；括号未闭合、变量名非法或调用数达上限（1024）时返回 `nil`。
     */
    private static func variableCalls(in source: Substring) -> [VariableCall]? {
        var result: [VariableCall] = []
        var index = source.startIndex
        var quote: Character?
        var escaped = false
        while index < source.endIndex {
            let start = index
            let character = source[index]
            source.formIndex(after: &index)
            if escaped { escaped = false; continue }
            if character == "\\" { escaped = true; continue }
            if let active = quote {
                if character == active { quote = nil }
                continue
            }
            if character == "'" || character == "\"" { quote = character; continue }
            guard character == "v" || character == "V" || character == "u" || character == "U",
                  start == source.startIndex || !isIdentifierCharacter(source[source.index(before: start)]) else { continue }
            let prefix = source[start...].prefix(4).lowercased()
            guard prefix == "var(" || prefix == "url(",
                  let body = source.index(start, offsetBy: 4, limitedBy: source.endIndex) else { continue }
            guard let end = endOfFunction(source[body...]) else { return nil }
            index = source.index(after: end)
            if prefix == "url(" { continue }
            let argument = source[body..<end]
            let comma = boundaries(in: argument, for: [","]).first(where: { _ in true })
            let name = argument[..<(comma ?? argument.endIndex)].trimmingCharacters(in: .whitespacesAndNewlines)
            guard isCustomProperty(name), result.count < 1024 else { return nil }
            result.append(VariableCall(range: start..<index, name: name, fallback: comma.map { argument[argument.index(after: $0)...] }))
        }
        return result
    }

    /**
     * @brief 查找函数参数体中与起始 `(` 匹配的右括号 `)` 索引（忽略引号及转义字符）。
     *
     * @param source 紧跟在左括号 `(` 之后的子串。
     * @return 匹配的右括号 `)` 索引；未找到时返回 `nil`。
     */
    private static func endOfFunction(_ source: Substring) -> String.Index? {
        var depth = 1
        var quote: Character?
        var escaped = false
        for index in source.indices {
            let character = source[index]
            if escaped { escaped = false; continue }
            if character == "\\" { escaped = true; continue }
            if let active = quote {
                if character == active { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "(" { depth += 1 }
            else if character == ")" {
                depth -= 1
                if depth == 0 { return index }
            }
        }
        return nil
    }

    /// @brief 单次变量展开结果的 UTF-8 字节长度上限（64 KiB），防止指数级展开攻击。
    private static let variableLengthLimit = 64 * 1024
    /// @brief 嵌套 `var()` 展开与回退的最大递归深度上限（64 层）。
    private static let variableDepthLimit = 64

    /**
     * @brief 递归展开属性值中的所有 `var()` 引用，并在缺失时尝试展开回退表达式。
     *
     * @param value 待展开的原始属性值。
     * @param depth 当前递归深度。
     * @param lookup 按变量名查找已解析值的闭包。
     * @return 展开并去除首尾空白后的字符串；超出深度/长度限制或任一引用无有效值且无有效回退时返回 `nil`。
     */
    private static func expandVariables(_ value: String, depth: Int = 0, lookup: (String) -> String?) -> String? {
        guard depth < variableDepthLimit, value.utf8.count <= variableLengthLimit,
              let calls = variableCalls(in: value[...]) else { return nil }
        if calls.isEmpty { return value }
        var output = ""
        var length = 0
        var cursor = value.startIndex
        for call in calls {
            let literal = value[cursor..<call.range.lowerBound]
            guard let replacement = lookup(call.name) ?? call.fallback.flatMap({
                expandVariables(String($0), depth: depth + 1, lookup: lookup)
            }) else { return nil }
            length += literal.utf8.count + replacement.utf8.count + 2
            guard length <= variableLengthLimit else { return nil }
            output += literal
            // Substitution operates on tokens. Keep adjacent literals from becoming new dimensions or identifiers.
            output += " " + replacement + " "
            cursor = call.range.upperBound
        }
        let tail = value[cursor...]
        guard length + tail.utf8.count <= variableLengthLimit else { return nil }
        output += tail
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /**
     * @brief 单个元素范围内 CSS 自定义属性的依赖环检测与求值求解器。
     */
    private final class VariableResolver {
        /// @brief 当前元素本地声明的自定义属性表。
        private let declarations: Variables
        /// @brief 从父元素或 `<use>` 宿主继承的自定义属性表。
        private let inherited: Variables
        /// @brief 已完成求值的自定义属性缓存。
        private var complete: Variables = [:]
        /// @brief 因环路、深度超限或求值失败而被标记为无效的变量名集合。
        private var invalid = Set<String>()

        /**
         * @brief 使用本地声明与继承变量初始化求解器。
         *
         * @param declarations 当前元素本地声明的 `--*` 变量。
         * @param inherited 继承的 `--*` 变量。
         */
        init(declarations: Variables, inherited: Variables) {
            self.declarations = declarations
            self.inherited = inherited
        }

        /**
         * @brief 递归提取变量值及其回退表达式中引用的全部自定义属性名。
         *
         * @param value 变量声明值子串。
         * @param depth 当前递归深度。
         * @return 依赖的自定义属性名列表。
         */
        private func dependencies(_ value: Substring, depth: Int = 0) -> [String] {
            guard depth < variableDepthLimit, value.utf8.count <= variableLengthLimit,
                  let calls = variableCalls(in: value) else { return [] }
            return calls.flatMap { call in [call.name] + (call.fallback.map { dependencies($0, depth: depth + 1) } ?? []) }
        }

        /**
         * @brief 执行有向依赖图环检测并计算元素最终全部自定义属性的值。
         *
         * @return 合并继承与本地求值结果后的变量字典（无效变量会被移除）。
         */
        func values() -> Variables {
            var stack: [String] = []
            var positions: [String: Int] = [:]
            var visited = Set<String>()
            func detectCycles(_ name: String) {
                if let position = positions[name] {
                    invalid.formUnion(stack[position...])
                    return
                }
                guard let value = declarations[name], visited.insert(name).inserted else { return }
                guard stack.count < variableDepthLimit else { invalid.insert(name); return }
                positions[name] = stack.count
                stack.append(name)
                for dependency in dependencies(value[...]) { detectCycles(dependency) }
                stack.removeLast()
                positions.removeValue(forKey: name)
            }
            let names = declarations.keys.sorted()
            for name in names { detectCycles(name) }
            var result = inherited
            for name in names { result[name] = value(for: name, depth: 0) }
            return result
        }

        /**
         * @brief 按需递归求值单个自定义属性并缓存结果（支持 `initial`/`inherit`/`unset`/`revert`）。
         *
         * @param name 自定义属性名。
         * @param depth 当前递归深度。
         * @return 计算得到的字符串值；无效或为 `initial` 时返回 `nil`。
         */
        private func value(for name: String, depth: Int) -> String? {
            if let value = complete[name] { return value }
            guard !invalid.contains(name), depth < variableDepthLimit else { return nil }
            guard let raw = declarations[name] else { return inherited[name] }
            let value: String?
            switch raw.lowercased() {
            case "initial": value = nil
            case "inherit", "unset", "revert", "revert-layer": value = inherited[name]
            default:
                value = expandVariables(raw, depth: depth) { [self] in self.value(for: $0, depth: depth + 1) }
            }
            if let value { complete[name] = value }
            else { invalid.insert(name) }
            return value
        }
    }

    /**
     * @brief 解析 CSS `d` 属性值（`path("...")`、引号路径串或 `none`/`inherit` 关键字）并校验路径有效性。
     *
     * @param support 样式支持能力类型。
     * @param value `d` 属性原始声明值。
     * @return 规范化后的路径数据、`"inherit"` 或 `""`；语法或路径非法时返回 `nil`。
     */
    private static func svgPathDeclaration(_ support: any ChapterStyleSupport.Type, _ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch value.lowercased() {
        case "inherit": return "inherit"
        case "none", "initial", "unset", "revert", "revert-layer": return ""
        default: break
        }
        let argument: Substring
        if let first = value.first, first == "\"" || first == "'" {
            argument = value[...]
        } else {
            guard let function = filterFunction(in: value[...]), function.name == "path", function.rest.isEmpty else { return nil }
            argument = function.arguments
        }
        let quoted = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        guard support.supportsPathSize(quoted),
              let (data, rest) = quotedCSSString(quoted[...]), rest.isEmpty,
              support.supportsPath(data) else { return nil }
        return data
    }

    /**
     * @brief 解析 CSS 单引号或双引号字符串字面量，处理换行续行与十六进制 Unicode 转义序列。
     *
     * @param value 以引号开头的 CSS 子串。
     * @return 元组 `(decoded, rest)`，分别为解码后的字符串内容与闭合引号后的剩余文本；格式非法时返回 `nil`。
     */
    private static func quotedCSSString(_ value: Substring) -> (String, String)? {
        guard let quote = value.unicodeScalars.first, quote == "\"" || quote == "'" else { return nil }
        var rest = value.unicodeScalars.dropFirst()
        var data = String.UnicodeScalarView()
        let newlines: Set<Unicode.Scalar> = ["\n", "\r", "\u{c}"]
        while let scalar = rest.popFirst() {
            if scalar == quote { return (String(data), String(rest)) }
            if newlines.contains(scalar) { return nil }
            guard scalar == "\\" else {
                data.append(scalar)
                continue
            }
            guard let escaped = rest.first else { return nil }
            if newlines.contains(escaped) {
                rest.removeFirst()
                if escaped == "\r", rest.first == "\n" { rest.removeFirst() }
                continue
            }
            let hex = rest.prefix(6).prefix(while: { "0123456789abcdefABCDEF".unicodeScalars.contains($0) })
            if hex.isEmpty {
                data.append(rest.removeFirst())
            } else {
                rest.removeFirst(hex.count)
                guard let codePoint = UInt32(String(hex), radix: 16), codePoint != 0,
                      let decoded = Unicode.Scalar(codePoint) else { return nil }
                if let next = rest.first, next == " " || next == "\t" || newlines.contains(next) {
                    rest.removeFirst()
                    if next == "\r", rest.first == "\n" { rest.removeFirst() }
                }
                data.append(decoded)
            }
        }
        return nil
    }

    /**
     * @brief 校验 SVG `paint-order` 属性值是否有效。
     *
     * @param support 样式支持能力类型。
     * @param value 属性值。
     * @return 有效时返回 `true`。
     */
    private static func validPaintOrder(_ support: any ChapterStyleSupport.Type, _ value: String) -> Bool {
        ["inherit", "initial", "unset", "revert"].contains(value) || support.supportsPaintOrder(value)
    }

    /**
     * @brief 校验 SVG `shape-rendering` 属性值是否有效。
     *
     * @param value 属性值。
     * @return 有效时返回 `true`。
     */
    private static func validShapeRendering(_ value: String) -> Bool {
        ["auto", "optimizespeed", "crispedges", "geometricprecision",
         "inherit", "initial", "unset", "revert", "revert-layer"].contains(value.lowercased())
    }

    /**
     * @brief 校验 `pointer-events` 属性值是否有效。
     *
     * @param support 样式支持能力类型。
     * @param value 属性值。
     * @return 有效时返回 `true`。
     */
    private static func validPointerEvents(_ support: any ChapterStyleSupport.Type, _ value: String) -> Bool {
        let value = value.lowercased()
        return support.supportsPointerEvents(value)
            || ["inherit", "initial", "unset", "revert", "revert-layer"].contains(value)
    }

    /**
     * @brief 校验 `object-fit` 或 `object-position` 属性值是否有效。
     *
     * @param support 样式支持能力类型。
     * @param value 属性值。
     * @param property 属性名。
     * @return 有效时返回 `true`。
     */
    private static func validObjectPlacement(_ support: any ChapterStyleSupport.Type, _ value: String, property: String) -> Bool {
        if ["initial", "inherit", "unset", "revert", "revert-layer"].contains(value.lowercased()) { return true }
        return support.supportsObjectPlacement(value, property: property)
    }

    /**
     * @brief 校验 `z-index` 属性值是否为整数或合法 CSS 关键字。
     *
     * @param value 属性值。
     * @return 有效时返回 `true`。
     */
    private static func validZIndex(_ value: String) -> Bool {
        Int(value) != nil || ["auto", "inherit", "initial", "unset", "revert", "revert-layer"].contains(value.lowercased())
    }

    // CSS composes these properties before the existing transform function list.
    /// @brief 按 CSS 规范合成顺序排列的独立变换属性列表（先于 `transform` 生效）。
    private static let individualTransforms = ["translate", "rotate", "scale"]
    /// @brief 独立变换与 `transform` 属性中的无变换/全局关键字集合。
    private static let transformKeywords: Set<String> = ["none", "inherit", "initial", "unset", "revert", "revert-layer"]

    /**
     * @brief 将独立 CSS 变换属性（`translate`、`rotate`、`scale`）转换为等效的标准 `transform` 函数调用文本。
     *
     * @param value 独立变换属性值。
     * @param property 属性名（`translate`/`rotate`/`scale`）。
     * @return 等效变换函数字符串（如 `translate(...)`、`rotate3d(...)`、`scale(...)`）；非法时返回 `nil`。
     */
    private static func transformFunction(_ value: String, property: String) -> String? {
        guard value.utf8.count <= 16_384 else { return nil }
        let parts = words(in: value[...])
        switch property {
        case "translate":
            guard (1...3).contains(parts.count),
                  parts.allSatisfy({ EBookCSSMeasurement(String($0), allowsViewportUnits: true) != nil }),
                  parts.count != 3 || !parts[2].contains("%") else { return nil }
            let function = parts.count == 3 ? "translate3d" : "translate"
            return "\(function)(\(parts.joined(separator: ", ")))"
        case "rotate":
            func angle(_ part: Substring) -> CGFloat? {
                if Double(part) == 0 { return 0 }
                return EBookCSSMeasurement(String(part), dimension: .angle)?.resolve(relative: 0, em: 0)
            }
            func rotation(_ axis: ArraySlice<Substring>, by radians: CGFloat) -> String? {
                if axis.isEmpty { return "rotate(\(radians)rad)" }
                if axis.count == 1, let keyword = axis.first?.lowercased(), ["x", "y", "z"].contains(keyword) {
                    return "rotate\(keyword)(\(radians)rad)"
                }
                let vector = axis.compactMap { EBookCSSMeasurement(String($0), dimension: .number)?.resolve(relative: 0, em: 0) }
                guard axis.count == 3, vector.count == 3 else { return nil }
                if vector[0] == 0, vector[1] == 0 {
                    let turn = vector[2] == 0 ? 0 : vector[2] < 0 ? -radians : radians
                    return "rotate(\(turn)rad)"
                }
                return "rotate3d(\(vector[0]), \(vector[1]), \(vector[2]), \(radians)rad)"
            }
            guard [1, 2, 4].contains(parts.count) else { return nil }
            return parts.last.flatMap(angle).flatMap { rotation(parts.dropLast(), by: $0) }
                ?? parts.first.flatMap(angle).flatMap { rotation(parts.dropFirst(), by: $0) }
        case "scale":
            let values = parts.compactMap { EBookCSSMeasurement.numberOrPercentage(String($0)) }
            guard (1...3).contains(parts.count), values.count == parts.count else { return nil }
            if values.count == 3, values[2] != 1 { return "scale3d(\(values[0]), \(values[1]), \(values[2]))" }
            return "scale(\(values[0]), \(values[values.count == 1 ? 0 : 1]))"
        default:
            return nil
        }
    }

    /**
     * @brief 解析 CSS 声明块（规则体或内联 `style` 属性），完成厂商前缀规范化、合法性校验与简写展开。
     *
     * @param support 样式支持能力类型。
     * @param source 分号分隔的声明文本子串。
     * @param path 来源样式表的出版物路径。
     * @param allowed 可选属性名白名单；为 `nil` 时使用默认受支持属性集与 `support.additionalProperties`。
     * @return 解析并按 `!important` 与后写优先合并后的声明字典。
     */
    private static func parse(_ support: any ChapterStyleSupport.Type, _ source: Substring, path: String, allowing allowed: Set<String>? = nil) -> [String: Declaration] {
        var result: [String: Declaration] = [:]
        for entry in components(source, separatedBy: ";") {
            let pair = entry.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            let name = pair[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let custom = isCustomProperty(name)
            let property = switch custom ? name : name.lowercased() {
            case "-webkit-transform": "transform"
            case "-webkit-transform-origin": "transform-origin"
            case "-webkit-box-shadow": "box-shadow"
            case let prefixed where prefixed.hasPrefix("-webkit-")
                && support.isFlexProperty(String(prefixed.dropFirst("-webkit-".count))):
                String(prefixed.dropFirst("-webkit-".count))
            case let standard: standard
            }
            guard custom || (allowed?.contains(property) ?? (properties.contains(property) || support.additionalProperties.contains(property))) else { continue }
            var value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            let important = value.lowercased().hasSuffix("!important")
            if important { value = value.dropLast("!important".count).trimmingCharacters(in: .whitespacesAndNewlines) }
            guard custom || !value.isEmpty else { continue }
            let usesVariables = mayUseVariables(value)
            if property == "d", !usesVariables {
                guard let pathData = svgPathDeclaration(support, value) else { continue }
                value = pathData
            }
            if property == "clip-path", !usesVariables {
                guard let clip = support.clipValue(value) else { continue }
                value = clip
            }
            if property == "paint-order", !usesVariables, !validPaintOrder(support, value) { continue }
            if property == "shape-rendering", !usesVariables, !validShapeRendering(value) { continue }
            if property == "image-rendering", !usesVariables, !support.supportsSampling(value) { continue }
            if property == "pointer-events", !usesVariables, !validPointerEvents(support, value) { continue }
            if property == "unicode-range", unicodeRange(value) == nil { continue }
            if fontFeatureProperties.contains(property), !usesVariables, !validFontFeatures(value, property: property) { continue }
            if ["object-fit", "object-position"].contains(property), !usesVariables,
               !validObjectPlacement(support, value, property: property) { continue }
            if property == "z-index", !usesVariables, !validZIndex(value) { continue }
            if individualTransforms.contains(property), !usesVariables,
               !transformKeywords.contains(value.lowercased()), transformFunction(value, property: property) == nil { continue }
            if property == "box-shadow", !usesVariables, !support.supportsShadow(value) { continue }
            if ["mix-blend-mode", "isolation"].contains(property), !usesVariables,
               !validCompositingValue(value, property: property) { continue }
            if property.hasPrefix("background-"), !usesVariables, !support.supportsBackground(property, value) { continue }
            if ["margin-top", "margin-right", "margin-bottom", "margin-left"].contains(property), !usesVariables,
               !["auto", "inherit", "initial", "unset", "revert", "revert-layer"].contains(value.lowercased()),
               EBookCSSMeasurement(value, allowsViewportUnits: true) == nil { continue }
            let pending = usesVariables && (property == "mask" || property == "marker" || property == "inset" || property == "margin"
                || property == "border-radius" || property == "background" || support.isShorthand(property))
            for (key, component) in support.expand(property, value: value, pending: usesVariables) {
                let needsExpansion = pending || (component == value ? usesVariables : mayUseVariables(component))
                let declaration = Declaration(value: pending ? value : component, important: important,
                                              needsExpansion: needsExpansion, path: path, shorthand: pending ? property : nil)
                result[key] = result[key].map { preferred($0, declaration) } ?? declaration
            }
        }
        return result
    }

    /**
     * @brief 按顶层分隔符拆分 CSS 子串，自动忽略引号、转义、圆括号（及可选方括号）内部的分隔符。
     *
     * @param source 待拆分的 CSS 子串。
     * @param separator 顶层分隔字符（如 `,`、`;`、`:`）。
     * @param skippingBrackets 是否跳过方括号 `[...]` 内部内容，默认为 `false`。
     * @return 拆分得到的子串数组。
     */
    public static func components(_ source: Substring, separatedBy separator: Character, skippingBrackets: Bool = false) -> [Substring] {
        var start = source.startIndex
        var components: [Substring] = []
        for index in boundaries(in: source, for: [separator], skippingBrackets: skippingBrackets) {
            components.append(source[start..<index])
            start = source.index(after: index)
        }
        components.append(source[start...])
        return components
    }

    /**
     * @brief 按顶层 CSS 空白字符拆分非空词元，自动保持引号与圆括号内的表达式完整。
     *
     * @param source 待拆分的 CSS 子串。
     * @return 拆分出的非空词元子串数组。
     */
    public static func words(in source: Substring) -> [Substring] {
        var start = source.startIndex
        var words: [Substring] = []
        for index in boundaries(in: source, for: [" ", "\t", "\r", "\n", "\r\n", "\u{000C}"]) {
            if start < index { words.append(source[start..<index]) }
            start = source.index(after: index)
        }
        if start < source.endIndex { words.append(source[start...]) }
        return words
    }

    /**
     * @brief 判断字符是否属于 CSS 语法定义的空白字符（空格、制表、换行、回车、换页）。
     *
     * @param character 待检测字符。
     * @return 为 CSS 空白字符时返回 `true`。
     */
    private static func isCSSWhitespace(_ character: Character) -> Bool {
        switch character {
        case " ", "\t", "\n", "\r", "\r\n", "\u{c}": return true
        default: return false
        }
    }

    /**
     * @brief 生成 CSS 子串中所有位于顶层（非引号、非转义、非圆括号及可选非方括号内）的分隔符索引序列。
     *
     * @param source 待扫描子串。
     * @param separators 目标分隔字符集合。
     * @param skippingBrackets 是否追踪方括号嵌套深度，默认为 `false`。
     * @return 满足条件的顶层字符索引懒序列。
     */
    private static func boundaries(in source: Substring, for separators: Set<Character>,
                                   skippingBrackets: Bool = false) -> some Sequence<String.Index> {
        var depth = 0
        var bracketDepth = 0
        var quote: Character?
        var escaped = false
        var iterator = source.indices.makeIterator()
        return AnyIterator {
            while let index = iterator.next() {
                let character = source[index]
                if escaped { escaped = false; continue }
                if character == "\\" { escaped = true; continue }
                if let active = quote {
                    if character == active { quote = nil }
                } else if character == "\"" || character == "'" {
                    quote = character
                } else if character == "(" {
                    depth += 1
                } else if character == ")" {
                    depth = max(0, depth - 1)
                } else if skippingBrackets, character == "[" {
                    bracketDepth += 1
                } else if skippingBrackets, character == "]" {
                    bracketDepth = max(0, bracketDepth - 1)
                } else if depth == 0, bracketDepth == 0, separators.contains(character) {
                    return index
                }
            }
            return nil
        }
    }

    /**
     * @brief 比较先后两条同名声明，依据 `!important` 与后声明覆盖原则返回胜出者。
     *
     * @param first 先前的声明。
     * @param second 随后的声明。
     * @return 层叠胜出的声明。
     */
    private static func preferred(_ first: Declaration, _ second: Declaration) -> Declaration {
        first.important && !second.important ? first : second
    }

    /**
     * @brief 查找规则块内与起始 `{` 匹配的闭合 `}` 索引（自动忽略引号、转义与嵌套 `{}`）。
     *
     * @param text 紧跟在开大括号 `{` 之后的子串。
     * @return 匹配的闭大括号 `}` 索引；块未闭合时返回 `nil`。
     */
    private static func endOfBlock(_ text: Substring) -> String.Index? {
        var depth = 1
        var quote: Character?
        var escaped = false
        for index in text.indices {
            let character = text[index]
            if escaped { escaped = false; continue }
            if character == "\\" { escaped = true; continue }
            if let active = quote {
                if character == active { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 { return index }
            }
        }
        return nil
    }
}
