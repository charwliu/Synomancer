/**
 * @file Sheet.swift
 * @brief CSS 样式表解析、规则与 `@font-face` 模型、元素树协议以及 `@import` 展开实现。
 */

import Foundation
import GraphicsCore

/**
 * @brief 标识 CSS 引擎所针对的文档宿主配置。
 */
public enum CSSProfile: Sendable {
    /// @brief XHTML 文档配置（如 EPUB 正文文档）。
    case xhtml
    /// @brief SVG 矢量图形文档配置。
    case svg
}

/**
 * @brief 标识 CSS 样式表的层叠来源（Origin）。
 */
public enum CSSOrigin: Sendable {
    /// @brief 用户代理默认样式表来源。
    case userAgent
    /// @brief 用户自定义样式表来源。
    case user
    /// @brief 文档作者样式表来源。
    case author
}

/**
 * @brief 为选择器匹配与样式层叠提供只读 DOM 元素树访问接口的协议。
 */
public protocol CSSElementTree: Sendable {
    /// @brief 元素节点的唯一标识符类型。
    associatedtype ID: Hashable & Sendable

    /**
     * @brief 返回指定元素的命名空间 URI 与本地标签名。
     *
     * @param id 元素节点标识符。
     * @return 元组 `(namespace, local)`，分别为可选命名空间 URI 与本地元素名。
     */
    func name(_ id: ID) -> (namespace: String?, local: String)

    /**
     * @brief 查询指定元素上匹配本地名与命名空间的属性值。
     *
     * @param local 属性本地名。
     * @param namespace 属性命名空间 URI，无命名空间时为 `nil`。
     * @param id 元素节点标识符。
     * @return 属性字符串值；不存在该属性时返回 `nil`。
     */
    func attribute(_ local: String, namespace: String?, of id: ID) -> String?

    /**
     * @brief 返回指定元素的父元素标识符。
     *
     * @param id 元素节点标识符。
     * @return 父元素标识符；若为根元素则返回 `nil`。
     */
    func parent(_ id: ID) -> ID?

    /**
     * @brief 返回指定元素的直接子元素标识符列表（按文档顺序）。
     *
     * @param id 元素节点标识符。
     * @return 直接子元素标识符数组。
     */
    func children(_ id: ID) -> [ID]

    /**
     * @brief 返回指定元素的表现属性映射（如 SVG 表现属性或 HTML 遗留表现提示）。
     *
     * @param id 元素节点标识符。
     * @return 属性名到属性值的字典。
     */
    func presentation(_ id: ID) -> [String: String]

    /// Current document state supplied by the host, including hovered ancestors.
    func interaction(_ id: ID) -> CSSInteraction
}

public struct CSSInteraction: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let visited = Self(rawValue: 1)
    public static let hover = Self(rawValue: 2)
    public static let active = Self(rawValue: 4)
}

public extension CSSElementTree {
    func interaction(_ id: ID) -> CSSInteraction { [] }
}

/**
 * @brief 表示 `@font-face` 规则 `src` 描述符中的单个字体资源来源。
 */
public enum CSSFontSource: Sendable {
    /// @brief 本地已安装字体名称，对应 `local(...)`。
    case local(String)
    /// @brief 外部字体 URL 引用，包含相对/绝对地址 `reference`、所属样式表基准路径 `base` 及可选格式提示 `format`。
    case url(reference: String, base: String, format: String?)
}

/**
 * @brief 表示已解析的 CSS `@font-face` 字体声明规则。
 */
public struct CSSFontFaceRule: Sendable {
    /// @brief 声明的字体族名称（已去除外层引号）。
    public let family: String
    /// @brief 按声明顺序排列的可用字体资源来源列表。
    public let sources: [CSSFontSource]
    /// @brief 全部非 `!important` 描述符键值对（如 `font-weight`、`font-style`、`src` 等）。
    public let descriptors: [String: String]

    /**
     * @brief 从 `@font-face` 块内的声明列表构造字体规则。
     *
     * @param declarations 规则块内解析得到的声明数组（`!important` 声明会被忽略）。
     * @param source 该规则所在样式表的来源标识，用作相对 URL 的基准路径。
     * @return 当缺少有效 `font-family` 或无法解析出任何有效 `src` 来源时返回 `nil`。
     */
    init?(_ declarations: [CSSSyntax.Declaration], source: String) {
        var fields: [String: String] = [:]
        for item in declarations where !item.important { fields[item.name] = item.value }
        guard let name = fields["font-family"], let src = fields["src"] else { return nil }
        family = Self.unquote(name[...])
        descriptors = fields
        sources = CSSSyntax.components(src[...], separatedBy: ",").compactMap { item -> CSSFontSource? in
            let part = item.drop(while: CSSSyntax.isCSSWhitespace)
            if part.prefix(6).lowercased() == "local(", let body = Self.argument(part.dropFirst(6)) {
                return .local(body)
            }
            guard let address = CSSSyntax.address(part, quoted: false) else { return nil }
            var format: String?
            if !address.rest.isEmpty {
                guard address.rest.prefix(7).lowercased() == "format(",
                      let value = Self.argument(address.rest.dropFirst(7)) else { return nil }
                format = value
            }
            return .url(reference: address.url, base: source, format: format)
        }
        guard !family.isEmpty, !sources.isEmpty else { return nil }
    }

    /**
     * @brief 提取 `local(...)` 或 `format(...)` 函数括号内的单个非空参数并去除外层引号。
     *
     * @param text 紧跟在左括号 `(` 之后的子串。
     * @return 解码且非空的参数字符串；括号未闭合、尾随非空白或参数为空时返回 `nil`。
     */
    private static func argument(_ text: Substring) -> String? {
        guard let end = CSSSyntax.endOfFunction(text),
              text[text.index(after: end)...].allSatisfy(CSSSyntax.isCSSWhitespace) else { return nil }
        let value = unquote(text[..<end])
        return value.isEmpty ? nil : value
    }

    /**
     * @brief 去除文本首尾空白，并在其整体为合法 CSS 引号字符串时解码去引号。
     *
     * @param text 待处理的原始子串。
     * @return 去除空白并按需去引号后的字符串。
     */
    private static func unquote(_ text: Substring) -> String {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let (value, rest) = CSSSyntax.quotedCSSString(clean[...]), rest.isEmpty { return value }
        return clean
    }
}

/**
 * @brief 表示一份已解析的 CSS 样式表，包含样式规则、`@import` 引用、媒体条件与诊断信息。
 */
public struct CSSSheet: Sendable {
    /**
     * @brief 样式表内部存储的单条规则记录（普通样式规则或 `@font-face` 规则）。
     */
    struct Rule: Sendable {
        /// @brief 该规则所属样式表的来源路径或标识。
        let source: String
        /// @brief 规则匹配的选择器列表（`@font-face` 规则为空）。
        let selectors: [CSSSyntax.Selector]
        /// @brief 规则块内解析得到的有效声明列表。
        let declarations: [CSSSyntax.Declaration]
        /// @brief 若为 `@font-face` 规则则保存对应模型，否则为 `nil`。
        let face: CSSFontFaceRule?
        /// @brief 包裹该规则的全部媒体查询条件列表（需全部满足才生效）。
        let media: [String]
    }

    /**
     * @brief 样式表按源码顺序保存的顶层条目类型。
     */
    private enum Entry: Sendable {
        /// @brief `@import` 外部样式表引用（目标 URL、媒体查询字符串、UTF-8 字节偏移量）。
        case include(String, String, Int)
        /// @brief 已解析的样式规则或 `@font-face` 规则。
        case rule(Rule)
    }

    /// @brief 当前样式表的来源路径或名称标识。
    private let source: String
    /// @brief 当前样式表的层叠来源（用户代理、用户或作者）。
    let origin: CSSOrigin
    /// @brief 按声明顺序保存的 `@import` 与规则条目列表。
    private var entries: [Entry] = []
    /// @brief 解析或展开导入过程中收集的诊断信息（上限 256 条）。
    private var messages: [String] = []
    /// @brief 样式表原始文本的 UTF-8 字节总数（展开导入后为累计值）。
    private var byteCount: Int
    /// @brief 已扫描的顶层语句与规则计数（用于安全上限控制）。
    private var count = 0
    /// @brief 解析及导入展开期间产生的诊断警告与错误消息列表。
    public var diagnostics: [String] { messages }
    /// @brief 样式表中按顺序出现的所有未展开 `@import` 引用列表。
    public var imports: [(reference: String, media: String, byteOffset: Int)] {
        entries.compactMap {
            if case let .include(url, query, offset) = $0 { return (url, query, offset) }
            return nil
        }
    }

    /**
     * @brief 解析 CSS 源码文本并构建样式表对象。
     *
     * @param text CSS 样式表源码文本（上限 2 MiB）。
     * @param source 样式表来源路径或标识（UTF-8 上限 4096 字节），用于诊断定位与相对 URL 解析。
     * @param origin 样式表层叠来源，默认为 `.author`。
     * @throws CSSError.limitExceeded 当源码大小、来源长度、括号嵌套深度、媒体嵌套深度、选择器长度或语句数超过安全上限时抛出。
     * @throws CancellationError 当当前并发任务被取消时抛出。
     */
    public init(_ text: String, source: String, origin: CSSOrigin = .author) throws {
        try Task.checkCancellation()
        self.source = source
        self.origin = origin
        byteCount = text.utf8.count
        guard byteCount <= 2_097_152, source.utf8.count <= 4096 else { throw CSSError.limitExceeded }
        let clean = CSSSyntax.withoutComments(text)
        try Self.checkDepth(clean)
        try read(clean[...], media: [], namespaces: [:])
        try Task.checkCancellation()
    }

    /**
     * @brief 检查已去注释 CSS 文本中的括号与大括号最大嵌套深度（忽略字符串与转义字符）。
     *
     * @param text 已移除注释的 CSS 文本。
     * @throws CSSError.limitExceeded 当 `(`、`{`、`[` 嵌套深度超过 64 层时抛出。
     * @throws CancellationError 当当前并发任务被取消时抛出。
     */
    static func checkDepth(_ text: String) throws {
        var quote: Character?
        var depth = 0
        var escaped = false
        for (i, ch) in text.enumerated() {
            if i.isMultiple(of: 4096) { try Task.checkCancellation() }
            if escaped { escaped = false; continue }
            if ch == "\\" { escaped = true; continue }
            if let active = quote {
                if ch == active { quote = nil }
            } else if ch == "'" || ch == "\"" { quote = ch }
            else if "({[".contains(ch) {
                depth += 1
                if depth > 64 { throw CSSError.limitExceeded }
            } else if ")}]".contains(ch) { depth = max(0, depth - 1) }
        }
    }

    /**
     * @brief 记录一条带来源与字节偏移的解析诊断消息（超过 256 条后静默忽略）。
     *
     * @param offset 触发诊断的 UTF-8 字节偏移量。
     * @param reason 诊断原因描述。
     */
    private mutating func diagnose(_ offset: Int, _ reason: String) {
        if messages.count < 256 { messages.append("\(source):\(offset): \(reason)") }
    }

    /**
     * @brief 递归解析样式表或 `@media` 块内的语句、命名空间声明、导入与样式规则。
     *
     * @param input 待解析的 CSS 子串（已去除注释）。
     * @param media 当前生效的外层媒体查询条件栈。
     * @param initial 继承自外层作用域的 `@namespace` 前缀到 URI 映射表。
     * @throws CSSError.limitExceeded 当媒体嵌套层数超过 16、语句总数超过 4096 或选择器头超过 16 KiB 时抛出。
     * @throws CancellationError 当当前并发任务被取消时抛出。
     */
    private mutating func read(_ input: Substring, media: [String], namespaces initial: [String: String]) throws {
        guard media.count <= 16 else { throw CSSError.limitExceeded }
        var namespaces = initial
        var canImport = media.isEmpty
        var canDeclare = media.isEmpty
        var rest = input
        while !rest.isEmpty {
            try Task.checkCancellation()
            rest = rest.drop(while: CSSSyntax.isCSSWhitespace)
            if rest.isEmpty { break }
            count += 1
            guard count <= 4096 else { throw CSSError.limitExceeded }
            let offset = input.base.utf8.distance(from: input.base.startIndex, to: rest.startIndex)
            // An unterminated attribute selector must not consume subsequent rule blocks.
            let end = CSSSyntax.boundaries(in: rest, for: [";", "{", "}"])
                .first(where: { _ in true }) ?? rest.endIndex
            let header = rest[..<end]
            let delimiter = end == rest.endIndex ? nil : rest[end]
            rest = rest[(delimiter == nil ? end : rest.index(after: end))...]
            let keyword = header.prefix { CSSSyntax.isIdentifierCharacter($0) || $0 == "@" }.lowercased()
            let argument = header.dropFirst(keyword.count).trimmingCharacters(in: .whitespacesAndNewlines)
            // The stylesheet's end terminates an import just like a semicolon.
            if (delimiter == ";" || delimiter == nil), keyword == "@import", canImport,
               let url = CSSSyntax.address(argument[...]) {
                entries.append(.include(url.url, String(url.rest), offset))
                continue
            }
            guard let delimiter else { diagnose(offset, "unfinished rule"); break }
            if delimiter != "{" {
                if delimiter == ";", keyword == "@charset", offset == 0 { continue }
                canImport = false
                if delimiter == ";", keyword == "@namespace", canDeclare {
                    var index = argument.startIndex
                    let prefix = CSSSyntax.identifier(argument[...], at: &index)
                    let address = CSSSyntax.address(argument[...])
                    if let uri = address ?? CSSSyntax.address(argument[index...]), uri.rest.isEmpty {
                        namespaces[address == nil ? prefix ?? "" : ""] = uri.url
                        continue
                    }
                }
                diagnose(offset, "invalid or unsupported statement \(header.prefix(64))")
                continue
            }
            canImport = false
            canDeclare = false
            guard let close = CSSSyntax.endOfBlock(rest) else { diagnose(offset, "unfinished block"); break }
            let block = rest[..<close]
            rest = rest[rest.index(after: close)...]
            if keyword == "@media", !argument.isEmpty {
                try read(block, media: media + [argument], namespaces: namespaces)
                continue
            }
            let font = keyword == "@font-face" && argument.isEmpty
            var selectors: [CSSSyntax.Selector] = []
            if !font {
                guard !header.hasPrefix("@") else { diagnose(offset, "unsupported \(keyword.prefix(64))"); continue }
                guard header.utf8.count <= 16_384 else { throw CSSError.limitExceeded }
                guard let list = CSSSyntax.Selector.list(header, namespaces: namespaces, depth: 0), !list.isEmpty else {
                    diagnose(offset, "invalid selector \(header.prefix(64))")
                    continue
                }
                selectors = list
            }
            let declarations = CSSSyntax.declarations(block, offset: offset + header.utf8.count + 1) {
                diagnose($0, "invalid declaration")
            }
            let face = font ? CSSFontFaceRule(declarations, source: source) : nil
            if font && face == nil { diagnose(offset, "invalid font face"); continue }
            if !declarations.isEmpty {
                entries.append(.rule(Rule(source: source, selectors: selectors, declarations: declarations,
                                          face: face, media: media)))
            }
        }
    }

    /**
     * @brief 递归展开样式表中的所有 `@import` 引用，合并导入规则并继承导入语句附带的媒体条件。
     *
     * @param resolve 外部样式表解析回调，接收当前样式表 `source` 与被导入的 URL 引用，返回对应的 `CSSSheet`（缺失时返回 `nil`）。
     * @return 展开全部 `@import` 后的新 `CSSSheet` 实例（包含合并后的规则与诊断信息）。
     * @throws CSSError.limitExceeded 当导入链上的样式表超过 16 份（含根表）、导入次数超过 256、累计大小超过 8 MiB 或累计扫描的语句数超过 16384 时抛出。
     * @throws Error 透传 `resolve` 回调抛出的错误或任务取消错误 `CancellationError`。
     * @note 自动检测循环导入与缺失目标，并将其记录至返回样式表的 `diagnostics` 中。
     */
    public func expandingImports(_ resolve: (String, String) throws -> CSSSheet?) throws -> CSSSheet {
        var result = self
        result.entries = []
        result.messages = []
        result.byteCount = 0
        result.count = 0
        var active = Set<String>()
        var imports = 0
        func visit(_ sheet: CSSSheet, _ conditions: [String]) throws {
            try Task.checkCancellation()
            guard active.insert(sheet.source).inserted else { return }
            defer { active.remove(sheet.source) }
            result.byteCount += sheet.byteCount
            result.count += sheet.count
            guard active.count <= 16, result.byteCount <= 8_388_608, result.count <= 16_384 else {
                throw CSSError.limitExceeded
            }
            result.messages += sheet.messages.prefix(256 - result.messages.count)
            for entry in sheet.entries {
                try Task.checkCancellation()
                switch entry {
                case let .include(url, query, offset):
                    imports += 1
                    guard imports <= 256 else { throw CSSError.limitExceeded }
                    guard let child = try resolve(sheet.source, url), !active.contains(child.source) else {
                        if result.messages.count < 256 {
                            result.messages.append("\(sheet.source):\(offset): missing or cyclic import \(url.prefix(128))")
                        }
                        continue
                    }
                    try visit(child, query.isEmpty ? conditions : conditions + [query])
                case let .rule(rule):
                    result.entries.append(.rule(Rule(source: rule.source, selectors: rule.selectors,
                        declarations: rule.declarations, face: rule.face, media: conditions + rule.media)))
                }
            }
        }
        try visit(self, [])
        return result
    }

    /**
     * @brief 按给定视口尺寸筛选当前生效的样式规则并依次回调输出。
     *
     * @param viewport 用于评估媒体查询的视口尺寸，为 `nil` 时按未知视口求值。
     * @param emit 对每条生效规则调用的回调，依次传入选择器列表、声明列表及可选 `@font-face` 规则。
     */
    @_spi(Parsing) public func visitRules(viewport: Size2D?,
        _ emit: ([CSSSyntax.Selector], [CSSSyntax.Declaration], CSSFontFaceRule?) -> Void) {
        active(.init(viewport: viewport)) { rule in
            let elements = rule.selectors.filter { !$0.firstLetter }
            if !elements.isEmpty || rule.face != nil { emit(elements, rule.declarations, rule.face) }
        }
    }

    /**
     * @brief 遍历样式表中满足指定媒体环境的所有规则。
     *
     * @param media 用于匹配规则 `media` 条件列表的媒体查询上下文。
     * @param emit 对每条匹配规则调用的回调闭包。
     * @throws Error 透传 `emit` 闭包抛出的任意错误。
     */
    func active(_ media: CSSSyntax.Media, _ emit: (Rule) throws -> Void) rethrows {
        for case let .rule(rule) in entries where rule.media.allSatisfy({ media.matches($0) }) {
            try emit(rule)
        }
    }
}
