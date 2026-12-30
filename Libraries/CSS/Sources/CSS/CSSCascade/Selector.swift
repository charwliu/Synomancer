/**
 * @file Selector.swift
 * @brief 实现 CSS 复杂选择器、属性与伪类选择器、优先级计算及元素匹配引擎。
 */

import Foundation

@_spi(Parsing) extension CSSSyntax {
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
            var cursor = text.startIndex
            let head: String
            if text.first == "*" { head = "*"; text.formIndex(after: &cursor) }
            else { head = CSSSyntax.identifier(text, at: &cursor) ?? "" }
            text = text[cursor...]
            if text.first == "|", !text.hasPrefix("|=") {
                switch head {
                case "": namespace = .none
                case "*": namespace = .any
                default:
                    guard let uri = namespaces[String(head)] else { return nil }
                    namespace = .named(uri)
                }
                text = text.dropFirst()
                cursor = text.startIndex
                guard let local = CSSSyntax.identifier(text, at: &cursor) else { return nil }
                name = local
                text = text[cursor...]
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
            if let (quoted, remainder) = CSSSyntax.quotedCSSString(text) {
                expected = quoted
                modifier = remainder.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            } else {
                cursor = text.startIndex
                guard let identifier = CSSSyntax.identifier(text, at: &cursor) else { return nil }
                expected = identifier
                modifier = text[cursor...].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            guard modifier.isEmpty || modifier == "i" || modifier == "s" else { return nil }
            comparison = operation
            caseInsensitive = modifier == "i"
            value = caseInsensitive ? Self.asciiLowercase(expected) : expected
        }

        /**
         * @brief 判断指定元素是否满足该属性选择器。
         *
         * @param element 待匹配的元素标识。
         * @param context 选择器匹配上下文。
         * @return 匹配成功时返回 `true`。
         */
        func matches<ID>(_ element: ID, in context: Match<ID>) -> Bool {
            switch namespace {
            case .none: return context.attribute(element, name, nil).map(matchesValue) ?? false
            case .named(let uri): return context.attribute(element, name, uri).map(matchesValue) ?? false
            case .any: return context.anyAttribute(element, name).contains(where: matchesValue)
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
                return !value.isEmpty && candidate.split(whereSeparator: CSSSyntax.isCSSWhitespace).contains(Substring(value))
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
            for part in CSSSyntax.components(argument, separatedBy: ",") {
                let source = part.trimmingCharacters(in: .whitespacesAndNewlines)
                let range: String
                if let (quoted, remainder) = CSSSyntax.quotedCSSString(source[...]) {
                    guard remainder.allSatisfy(CSSSyntax.isCSSWhitespace) else { return nil }
                    range = quoted
                } else {
                    guard let first = source.first, first.isLetter || first == "_" || first == "-",
                          !(first == "-" && source.dropFirst().first?.isNumber == true),
                          source.allSatisfy(CSSSyntax.isIdentifierCharacter) else { return nil }
                    range = source
                }
                if range.isEmpty { matchesUnknown = true }
                else if let subtags = CSSLanguage.subtags(range, asRange: true) { ranges.append(subtags) }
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
        func matches<ID>(_ language: String?, in context: Match<ID>) -> Bool {
            guard let language, !language.isEmpty else { return matchesUnknown }
            let key = language as NSString
            let canonical: ContentLanguage
            if let cached = context.cache.languages.object(forKey: key) {
                canonical = cached
            } else {
                canonical = ContentLanguage(CSSLanguage.subtags(language, asRange: false))
                context.cache.languages.setObject(canonical, forKey: key)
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
    fileprivate final class ContentLanguage {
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
            for separator in argument.indices where CSSSyntax.isCSSWhitespace(argument[separator]) {
                let suffix = argument[argument.index(after: separator)...]
                guard suffix.first == "o" || suffix.first == "O" else { continue }
                let word = suffix.prefix(while: CSSSyntax.isIdentifierCharacter)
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
        func matches<ID>(_ element: ID, in context: Match<ID>) -> Bool {
            if let filter {
                guard let position = filter.position(of: element, in: context) else { return false }
                let index = direction == .forward ? position.index : position.count - position.index + 1
                return matches(index: index)
            }
            // Structural steps count authored element siblings, even when a sibling has no layout object.
            guard let place = context.position(element, ofType) else { return false }
            if direction == .only { return place.count == 1 }
            return matches(index: direction == .forward ? place.index : place.count - place.index + 1)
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
     * @brief 选择器匹配期间使用的短生命周期缓存容器，缓存语言子标签解析结果与兄弟过滤位置表。
     */
    public final class Cache<ID: Hashable> {
        /// @brief 原始语言属性字符串到规范化子标签包装对象的缓存。
        fileprivate let languages = NSCache<NSString, ContentLanguage>()
        /// @brief `of <selector-list>` 兄弟过滤器在特定父节点下的匹配序号表缓存。
        fileprivate let positions = NSCache<NSString, Filtered<ID>>()

        /**
         * @brief 初始化选择器匹配缓存并配置条目数与总开销上限。
         */
        public init() {
            languages.countLimit = 256
            positions.countLimit = 256
            positions.totalCostLimit = 1024 * 1024
        }
    }

    /**
     * @brief 供 `NSCache` 存储的兄弟过滤器匹配位置映射包装类。
     */
    fileprivate final class Filtered<ID: Hashable> {
        /// @brief 匹配兄弟元素标识到其 1 基位置序号的映射表。
        let indices: [ID: Int]

        /**
         * @brief 使用位置序号映射表初始化缓存项。
         *
         * @param indices 元素标识到 1 基位置序号的字典。
         */
        init(_ indices: [ID: Int]) { self.indices = indices }
    }

    /**
     * @brief 面向选择器求值的短生命周期宿主元素树访问上下文。
     *
     * 通过闭包按需访问元素树信息与缓存，确保已编译选择器不持有任何元素或文档树引用，
     * 并通过步数预算防止复杂选择器回溯导致性能退化。
     */
    public final class Match<ID: Hashable> {
        let interaction: (ID) -> CSSInteraction
        /// @brief 当前匹配过程共享的语言与兄弟过滤位置缓存。
        let cache: Cache<ID>
        /// @brief 查询元素 `(命名空间 URI, 本地标签名)` 的回调。
        let name: (ID) -> (namespace: String?, local: String)
        /// @brief 查询元素在指定命名空间下属性值的回调。
        let attribute: (ID, String, String?) -> String?
        /// @brief 查询元素在任意命名空间下匹配本地名的所有属性值的回调。
        let anyAttribute: (ID, String) -> [String]
        /// @brief 查询元素父节点标识的回调。
        let parent: (ID) -> ID?
        /// @brief 查询元素前一个兄弟节点标识的回调。
        let previous: (ID) -> ID?
        /// @brief 查询元素所有直接子节点标识列表的回调。
        let children: (ID) -> [ID]
        /// @brief 查询元素在兄弟（或同类型兄弟）中 `(1 基序号, 总数)` 的回调。
        let position: (ID, Bool) -> (index: Int, count: Int)?
        /// @brief 查询元素有效继承语言标签的回调。
        let language: (ID) -> String?
        /// @brief 为父节点生成兄弟过滤缓存键的回调；返回 `nil` 时禁用跨次缓存。
        let cacheKey: (ID) -> String?
        /// @brief 是否在匹配标签名时执行大小写折叠比较。
        let foldNames: Bool
        /// @brief 判断元素是否为文档根节点的回调。
        let root: (ID) -> Bool
        /// @brief 本次匹配上下文剩余允许消耗的操作预算步数。
        var remaining = 100_000

        /**
         * @brief 使用缓存实例与宿主树访问回调初始化选择器匹配上下文。
         *
         * @param cache 语言与兄弟过滤位置缓存容器。
         * @param name 获取元素 `(命名空间, 本地名)` 的回调。
         * @param attribute 获取元素指定命名空间属性值的回调。
         * @param anyAttribute 获取元素在任意命名空间下同名属性值列表的回调。
         * @param parent 获取父元素的回调。
         * @param previous 获取前序兄弟元素的回调。
         * @param children 获取子元素列表的回调。
         * @param position 获取元素在兄弟集合中 1 基位置与总数的回调。
         * @param language 获取元素有效语言标签的回调。
         * @param cacheKey 生成父节点缓存键的回调。
         * @param root 判断元素是否为根节点的回调。
         * @param foldNames 是否对标签名进行大小写不敏感匹配，默认为 `true`。
         */
        public init(cache: Cache<ID>, name: @escaping (ID) -> (String?, String),
                    attribute: @escaping (ID, String, String?) -> String?,
                    anyAttribute: @escaping (ID, String) -> [String],
                    parent: @escaping (ID) -> ID?, previous: @escaping (ID) -> ID?,
                    children: @escaping (ID) -> [ID],
                    position: @escaping (ID, Bool) -> (Int, Int)?,
                    language: @escaping (ID) -> String?, cacheKey: @escaping (ID) -> String?,
                    root: @escaping (ID) -> Bool, foldNames: Bool = true,
                    interaction: @escaping (ID) -> CSSInteraction = { _ in [] }) {
            self.interaction = interaction
            self.foldNames = foldNames
            self.cache = cache
            self.name = name
            self.attribute = attribute
            self.anyAttribute = anyAttribute
            self.parent = parent
            self.previous = previous
            self.children = children
            self.position = position
            self.language = language
            self.cacheKey = cacheKey
            self.root = root
        }

        /**
         * @brief 从按末段键分桶的规则索引中检索并筛选匹配指定元素的所有规则。
         *
         * 统一供公开元素树与阅读器 CFI 适配器复用，按 `(选择器优先级, 源码顺序)` 稳定排序，
         * 避免受元素 `class` 词元书写顺序的影响。
         *
         * @param id 待匹配的元素标识。
         * @param indexed 按 `*`、标签名、`#id`、`.class` 分桶的规则映射表。
         * @param selector 从规则项提取选择器的闭包。
         * @param order 从规则项提取源码顺序号的闭包。
         * @return 按优先级与源码顺序升序排列的匹配规则列表。
         * @throws 当 `class` 属性超过长度上限、匹配预算耗尽或任务被取消时抛出错误。
         */
        public func matching<Rule>(_ id: ID, indexed: [String: [Rule]],
                                   selector: (Rule) -> Selector, order: (Rule) -> Int) throws -> [Rule] {
            let classes = attribute(id, "class", nil) ?? ""
            guard classes.utf8.count <= 65_536 else { throw CSSError.limitExceeded }
            let tokens = classes.split(whereSeparator: CSSSyntax.isCSSWhitespace)
            var result: [Rule] = []
            func collect(_ key: String) throws {
                guard let rules = indexed[key] else { return }
                for rule in rules {
                    if selector(rule).matches(id, in: self, classTokens: tokens) { result.append(rule) }
                    try Task.checkCancellation()
                    guard remaining >= 0 else { throw CSSError.limitExceeded }
                }
            }
            try collect("*")
            try collect(name(id).local.lowercased())
            if let identifier = attribute(id, "id", nil) { try collect("#" + identifier) }
            if tokens.count == 1 {
                try collect("." + tokens[0])
            } else if !tokens.isEmpty {
                for token in Set(tokens) { try collect("." + token) }
            }
            result.sort {
                (selector($0).specificity, order($0)) < (selector($1).specificity, order($1))
            }
            return result
        }

        /**
         * @brief 扣减匹配操作预算并检查任务是否仍可继续执行。
         *
         * @param units 本次操作消耗的预算单位数，默认为 `1`。
         * @return 预算未耗尽且当前任务未被取消时返回 `true`。
         */
        func spend(_ units: Int = 1) -> Bool {
            remaining -= units
            return remaining >= 0 && !Task.isCancelled
        }
    }

    /**
     * @brief `:nth-child(An+B of S)` 与 `:nth-last-child(An+B of S)` 中的兄弟子集选择器过滤器。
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
        func position<ID>(of element: ID, in context: Match<ID>) -> (index: Int, count: Int)? {
            guard let parent = context.parent(element) else {
                return selectors.contains { $0.matches(element, in: context) } ? (1, 1) : nil
            }
            let key = context.cacheKey(parent).map { "\(id)|\($0)" as NSString }
            if let key, let positions = context.cache.positions.object(forKey: key)?.indices {
                return positions[element].map { ($0, positions.count) }
            }
            var positions: [ID: Int] = [:]
            for sibling in context.children(parent) {
                guard context.spend() else { return nil }
                if selectors.contains(where: { $0.matches(sibling, in: context) }) {
                    positions[sibling] = positions.count + 1
                }
            }
            if let key, context.spend() {
                context.cache.positions.setObject(Filtered(positions), forKey: key,
                                                  cost: positions.count * 64 + key.length * 2)
            }
            return positions[element].map { ($0, positions.count) }
        }
    }

    /**
     * @brief CSS 选择器优先级三元组 `(ID, 类/属性/伪类, 类型)`。
     */
    public struct Specificity: Comparable, Sendable {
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
        public static func < (lhs: Self, rhs: Self) -> Bool {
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
        func matches<ID>(_ element: ID, in context: Match<ID>) -> Bool {
            let found = selectors.contains { $0.matches(element, in: context) }
            return kind == .none ? !found : found
        }
    }

    /**
     * @brief 单个复合选择器（不包含组合器，可同时含标签、ID、类、属性与各类伪类）。
     */
    private struct Compound: Sendable {
        /// @brief 元素类型选择器的命名空间限定方式。
        let namespace: AttributeSelector.Namespace
        /// @brief 可选的标签本地名；通配（`*`）或省略标签时为 `nil`。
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
        enum State: String { case link, visited, hover, active, anyLink = "any-link" }
        let states: [State]
        /// @brief `:root` 伪类出现次数（影响优先级）。
        let rootCount: Int

        /// @brief 规则索引桶键：按 ID、类名、标签名、通配符的优先级选取最具选择性的桶键。
        var key: String { ids.first.map { "#\($0)" } ?? classes.first.map { ".\($0)" } ?? tag ?? "*" }
        /// @brief 当前复合选择器的总优先级。
        var specificity: Specificity {
            let base = Specificity(ids: ids.count, classes: classes.count + attributes.count + languageSelectors.count + rootCount + states.count,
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
            let tag: String?
            var ids: [String] = []
            var classes: [String] = []
            var attributes: [AttributeSelector] = []
            var positions: [ChildPosition] = []
            var logicalSelectors: [LogicalSelector] = []
            var languageSelectors: [LanguageSelector] = []
            var states = [State]()
            var rootCount = 0
            var index = source.startIndex
            var scope: AttributeSelector.Namespace = namespaces[""].map { .named($0) } ?? .any
            func identifier() -> String? {
                if index < source.endIndex, source[index] == "*" {
                    source.formIndex(after: &index)
                    return "*"
                }
                return CSSSyntax.identifier(source, at: &index)
            }
            var local = identifier()
            if local == nil, index != source.startIndex { return nil }
            if index < source.endIndex, source[index] == "|" {
                if let local {
                    if local == "*" { scope = .any }
                    else if let uri = namespaces[local] { scope = .named(uri) }
                    else { return nil }
                } else { scope = .none }
                source.formIndex(after: &index)
                guard let suffix = identifier() else { return nil }
                local = suffix
            }
            namespace = scope
            tag = local == "*" ? nil : local
            while index < source.endIndex {
                let prefix = source[index]
                if prefix == "[" {
                    let body = source[source.index(after: index)...]
                    guard let end = CSSSyntax.boundaries(in: body, for: ["]"]).first(where: { _ in true }),
                          let attribute = AttributeSelector(body[..<end], namespaces: namespaces) else { return nil }
                    attributes.append(attribute)
                    index = source.index(after: end)
                    continue
                }
                if prefix == ":" {
                    let name = source[source.index(after: index)...].prefix(while: CSSSyntax.isIdentifierCharacter)
                    let key = name.lowercased()
                    index = name.endIndex
                    var argument: Substring?
                    if index < source.endIndex, source[index] == "(" {
                        let body = source[source.index(after: index)...]
                        guard let end = CSSSyntax.endOfFunction(body) else { return nil }
                        argument = body[..<end]
                        index = source.index(after: end)
                    }
                    if key == "root", argument == nil {
                        rootCount += 1
                    } else if argument == nil, let state = State(rawValue: key) {
                        states.append(state)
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
                guard prefix == "." || prefix == "#" else { return nil }
                source.formIndex(after: &index)
                guard let token = CSSSyntax.identifier(source, at: &index) else { return nil }
                if prefix == "." { classes.append(token) } else { ids.append(token) }
            }
            self.tag = tag
            self.ids = ids
            self.classes = classes
            self.attributes = attributes
            self.positions = positions
            self.logicalSelectors = logicalSelectors
            self.languageSelectors = languageSelectors
            self.states = states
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
        func matches<ID>(_ element: ID, in context: Match<ID>,
                     classTokens: [Substring]? = nil) -> Bool {
            guard context.spend(1 + ids.count + classes.count + attributes.count) else { return false }
            let actual = context.name(element)
            switch namespace {
            case .none: guard actual.namespace == nil else { return false }
            case .named(let uri): guard actual.namespace == uri else { return false }
            case .any: break
            }
            if !states.isEmpty {
                guard context.spend(states.count) else { return false }
                let state = context.interaction(element)
                for test in states {
                    switch test {
                    case .hover: guard state.contains(.hover) else { return false }
                    case .active: guard state.contains(.active) else { return false }
                    case .link, .visited, .anyLink:
                        let name = context.foldNames ? actual.local.lowercased() : actual.local
                        guard name == "a" || name == "area",
                              context.attribute(element, "href", nil) != nil ||
                              context.attribute(element, "href", "http://www.w3.org/1999/xlink") != nil,
                              test == .anyLink || (test == .visited) == state.contains(.visited) else { return false }
                    }
                }
            }
            guard rootCount == 0 || context.root(element), tag == nil || (context.foldNames ? tag?.lowercased() == actual.local.lowercased() : tag == actual.local),
                  ids.allSatisfy({ $0 == context.attribute(element, "id", nil) }),
                  attributes.allSatisfy({ $0.matches(element, in: context) }) else { return false }
            if !classes.isEmpty {
                let tokens = classTokens ?? context.attribute(element, "class", nil)?.split(whereSeparator: \.isWhitespace) ?? []
                guard context.spend(classes.count * tokens.count), classes.allSatisfy({ tokens.contains(Substring($0)) }) else { return false }
            }
            return positions.allSatisfy { $0.matches(element, in: context) }
                && logicalSelectors.allSatisfy { $0.matches(element, in: context) }
                && languageSelectors.allSatisfy { $0.matches(context.language(element), in: context) }
        }
    }

    /**
     * @brief 由一个或多个复合选择器及关系组合器构成的完整复杂 CSS 选择器。
     */
    public struct Selector: Sendable {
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
        private let terms: [Compound]
        private(set) var firstLetter = false
        /// @brief 供规则索引分桶使用的选择器末段键（ID/类名保持原大小写，标签名规范化为小写，其余为 `*`）。
        public var key: String {
            guard let last = terms.last else { return "*" }
            return last.ids.isEmpty && last.classes.isEmpty ? last.key.lowercased() : last.key
        }
        /// @brief 连接相邻复合选择器的组合器数组（数量为 `terms.count - 1`）。
        private let relations: [Relation]
        /// @brief 整个复杂选择器的累计优先级。
        public let specificity: Specificity

        /**
         * @brief 从选择器源码解析单个复杂选择器。
         *
         * @param source 单个选择器子串（不含顶层逗号）。
         * @param namespaces 当前样式表的命名空间映射。
         * @param depth 递归解析嵌套选择器时的深度计数。
         */
        public init?(_ source: Substring, namespaces: [String: String], depth: Int = 0) {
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
            for index in CSSSyntax.boundaries(in: source, for: [">", "+", "~", " ", "\t", "\n", "\r", "\r\n", "\u{c}"], skippingBrackets: true) {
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
            for part in CSSSyntax.components(source, separatedBy: ",", skippingBrackets: true) {
                // Keep the pseudo-element out of ordinary element matching.
                var part = part
                while part.last?.isWhitespace == true { part = part.dropLast() }
                let suffix = "::first-letter"
                let first = depth == 0 && part.suffix(suffix.count).lowercased() == suffix
                let subject = first ? part.dropLast(suffix.count) : part
                if first && subject.last?.isWhitespace == true { return nil }
                if var selector = Self(first && subject.isEmpty ? "*" : subject, namespaces: namespaces, depth: depth) {
                    selector.firstLetter = first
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
        public func matches<ID>(_ element: ID, in context: Match<ID>,
                     classTokens: [Substring]? = nil) -> Bool {
            guard let last = terms.last, last.matches(element, in: context, classTokens: classTokens) else { return false }
            if relations.isEmpty { return true }
            var candidates = [element]
            for termIndex in relations.indices.reversed() {
                let relation = relations[termIndex]
                var next: [ID] = []
                var examined: Set<ID> = []
                let advance = relation == .child || relation == .descendant ? context.parent : context.previous
                for candidate in candidates {
                    var current = candidate
                    while context.spend(), let relative = advance(current) {
                        guard examined.insert(relative).inserted else { break }
                        if terms[termIndex].matches(relative, in: context) {
                            if termIndex == 0 { return true }
                            next.append(relative)
                        }
                        if relation == .child || relation == .adjacentSibling { break }
                        current = relative
                    }
                }
                guard !next.isEmpty else { return false }
                candidates = next
            }
            return true
        }
    }
}
