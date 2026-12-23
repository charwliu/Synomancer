/**
 * @file EBookMarkup.swift
 * @brief 提供电子书 XML/XHTML/SVG 与容错 HTML 文档的解析器及轻量级 DOM 节点表示。
 */

import Foundation
import libxml2

/**
 * @brief 电子书标记文档（XML、XHTML、SVG 与 HTML）的解析器与节点树构建器。
 *
 * 默认通过 `XMLParser` 进行禁用外部实体的安全解析，并在章节媒体类型为 `text/html` 或旧版 XHTML 语法不严格时回退至 libxml2 HTML 流式解析器，同时对节点总数与嵌套深度施加安全上限。
 */
public final class EBookMarkup: NSObject, XMLParserDelegate {
    /// @brief 标准 SVG XML 命名空间 URI。
    public static let svgNamespace = "http://www.w3.org/2000/svg"
    /// @brief SVG 文本根元素名集合（小写）。
    public static let svgTextRoots: Set<String> = ["text", "flowroot"]
    /// @brief SVG 流式文本块级元素名集合（小写）。
    public static let svgFlowBlocks: Set<String> = ["flowdiv", "flowpara", "flowregionbreak"]
    /// @brief SVG 流式文本行内元素名集合（小写）。
    public static let svgFlowSpans: Set<String> = ["flowspan", "flowline"]
    /// @brief SVG 流式文本区域定义元素名集合（小写）。
    public static let svgFlowRegions: Set<String> = ["flowregion", "flowregionexclude"]

    /**
     * @brief 描述 XML 前导处理指令（`<?xml-stylesheet ...?>`）引用的样式表链接。
     */
    public struct StylesheetLink {
        /// @brief 样式表资源的相对或绝对引用路径。
        public let href: String
        /// @brief 可选的 CSS 媒体查询条件。
        public let media: String?
    }

    /**
     * @brief 标记文档树中的单个元素节点。
     */
    public final class Node {
        /**
         * @brief 元素节点的子节点内容项，区分纯文本片段与子元素节点。
         */
        public enum Content {
            /// @brief 连续字符文本片段。
            case text(String)
            /// @brief 嵌套的子元素节点。
            case element(Node)
        }

        /// @brief 元素本地标签名。
        public let name: String
        /// @brief 元素所属的 XML 命名空间 URI；无命名空间或 HTML 解析时为 `nil`。
        public let namespace: String?
        /// @brief 元素属性字典；带命名空间前缀的属性同时以 `{namespaceURI}localName` 形式写入。
        public let attributes: [String: String]
        /// @brief 按文档顺序排列的混合子节点内容（文本与子元素）。
        public var content: [Content] = []
        /// @brief SVG 根节点关联的 XML 前导样式表链接列表。
        public fileprivate(set) var prologStylesheets: [StylesheetLink] = []

        /**
         * @brief 创建一个元素节点。
         *
         * @param name 元素标签名。
         * @param namespace 可选的命名空间 URI。
         * @param attributes 元素属性键值对字典。
         */
        public init(_ name: String, namespace: String?, attributes: [String: String]) {
            self.name = name
            self.namespace = namespace
            self.attributes = attributes
        }

        /// @brief 当前节点下按文档顺序排列的全部直接子元素节点（忽略文本节点）。
        public var children: [Node] {
            content.compactMap { if case let .element(node) = $0 { node } else { nil } }
        }

        /**
         * @brief 向当前节点末尾追加文本内容，若末尾已是文本节点则直接合并。
         *
         * @param value 待追加的文本字符串。
         */
        public func appendText(_ value: String) {
            if case .text = content.last, case .text(var text) = content.removeLast() {
                text += value
                content.append(.text(text))
            } else {
                content.append(.text(value))
            }
        }

        /// @brief 折叠空白后的可读文本标签；若全为空白则返回 `nil`。
        public var label: String? {
            let normalized = rawText.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return normalized.isEmpty ? nil : normalized
        }

        /// @brief 递归收集当前节点及其子树中的原始文本（包含 `img` 元素的 `alt` 文本）。
        public var rawText: String {
            var raw = ""
            appendText(to: &raw)
            return raw
        }

        /**
         * @brief 递归将当前节点子树中的文本内容追加到目标字符串缓冲区。
         *
         * @param text 用于累积结果的可变字符串引用。
         */
        private func appendText(to text: inout String) {
            if name == "img", let alternative = attributes["alt"] {
                text += alternative
                return
            }
            for item in content {
                switch item {
                case .text(let value): text += value
                case .element(let node): node.appendText(to: &text)
                }
            }
        }

        /**
         * @brief 查找首个匹配指定标签名和可选命名空间的直接子元素。
         *
         * @param name 目标子元素的标签名。
         * @param namespace 可选的目标命名空间 URI；为 `nil` 时不限制命名空间。
         * @return 首个匹配的直接子元素；未找到时返回 `nil`。
         */
        public func child(_ name: String, namespace: String? = nil) -> Node? {
            children.first { $0.name == name && (namespace == nil || $0.namespace == namespace) }
        }

        /**
         * @brief 按深度优先前序遍历查找当前节点自身或后代中首个满足谓词的节点。
         *
         * @param predicate 节点匹配判断闭包。
         * @return 首个满足条件的节点；若子树中无匹配项则返回 `nil`。
         */
        public func firstDescendant(where predicate: (Node) -> Bool) -> Node? {
            if predicate(self) { return self }
            for child in children {
                if let match = child.firstDescendant(where: predicate) { return match }
            }
            return nil
        }
    }

    /// @brief 解析得到的文档根节点。
    private var root: Node?
    /// @brief 文档根节点之前收集到的 `xml-stylesheet` 处理指令原始数据。
    private var stylesheetInstructions: [String] = []
    /// @brief 当前处于打开状态的元素节点栈。
    private var stack: [Node] = []
    /// @brief XML 命名空间前缀到作用域 URI 栈的映射。
    private var namespaces: [String: [String]] = [:]
    /// @brief 已创建的元素节点总数，用于执行安全数量上限检查。
    private var count = 0
    /// @brief 标记解析过程中是否触发了节点数或嵌套深度上限。
    private var exceededLimit = false
    /// @brief HTML 流式解析期间持有的 libxml2 解析器上下文指针。
    private var htmlParser: htmlParserCtxtPtr?

    /**
     * @brief 以严格 XML 模式解析字节数据并构建根节点树。
     *
     * 禁用外部实体解析并在遇到实体声明时主动中止，防止 XXE 与实体扩展攻击；
     * 若根节点为 SVG，会将前导 `xml-stylesheet` 指令解析并挂载到 `root.prologStylesheets`。
     *
     * @param data 待解析的 XML 文档字节数据。
     * @return 解析生成的根节点。
     * @throws `PublicationReadError.resourceLimit` 当节点数量超过 100,000 或嵌套深度达到 128 时抛出。
     * @throws `PublicationReadError.invalidPackage` 当 XML 语法错误或缺少根节点时抛出。
     * @throws `CancellationError` 当当前异步任务被取消时抛出。
     */
    public static func read(_ data: Data) throws -> Node {
        let parser = XMLParser(data: data)
        let delegate = EBookMarkup()
        parser.delegate = delegate
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.externalEntityResolvingPolicy = .never
        let success = parser.parse()
        try Task.checkCancellation()
        if delegate.exceededLimit { throw PublicationReadError.resourceLimit }
        guard success, let root = delegate.root else { throw PublicationReadError.invalidPackage }
        if root.name == "svg", root.namespace == nil || root.namespace == svgNamespace {
            // XMLParser cannot parse a second document from within a delegate callback.
            root.prologStylesheets = delegate.stylesheetInstructions.compactMap(stylesheetLink)
        }
        return root
    }

    /**
     * @brief 根据媒体类型解析章节标记文档。
     *
     * 对非 `text/html` 文档优先尝试严格 XML 解析；当媒体类型为 `application/xhtml+xml`
     * 且严格 XML 解析失败时，自动回退至容错 HTML 解析以兼容旧版 EPUB。
     *
     * @param data 章节原始字节数据。
     * @param mediaType 章节声明的 MIME 媒体类型。
     * @return 解析生成的章节根节点。
     * @throws `PublicationReadError.resourceLimit` 当触发节点数或嵌套深度上限时抛出。
     * @throws `PublicationReadError.invalidPackage` 当文档无法解析出有效根节点时抛出。
     * @throws `CancellationError` 当当前异步任务被取消时抛出。
     */
    public static func readChapter(_ data: Data, mediaType: String) throws -> Node {
        if mediaType != "text/html" {
            do { return try read(data) }
            catch PublicationReadError.invalidPackage where mediaType == "application/xhtml+xml" {
                // Older EPUBs can label HTML with unclosed tags or HTML entities as XHTML.
            }
        }
        return try readHTML(data)
    }

    /**
     * @brief 使用 libxml2 的容错 HTML SAX 推送解析器分块解析 HTML 文档。
     *
     * @param data 待解析的 HTML 字节数据。
     * @return 构建完成的 HTML 根节点；若存在 `body` 而缺少 `head` 会自动补齐空 `head` 节点。
     * @throws `PublicationReadError.resourceLimit` 当触发节点数或嵌套深度限制时抛出。
     * @throws `PublicationReadError.invalidPackage` 当解析器初始化失败或未产生根节点时抛出。
     * @throws `CancellationError` 当当前异步任务被取消时抛出。
     */
    private static func readHTML(_ data: Data) throws -> Node {
        let delegate = EBookMarkup()
        var callbacks = htmlSAXHandler()
        callbacks.startElement = { context, name, values in
            guard let context, let name else { return }
            let builder = Unmanaged<EBookMarkup>.fromOpaque(context).takeUnretainedValue()
            var attributes: [String: String] = [:]
            if let values {
                var index = 0
                while let key = values[index] {
                    let attribute = String(cString: key)
                    attributes[attribute] = values[index + 1].map { String(cString: $0) } ?? ""
                    index += 2
                }
            }
            if !builder.start(String(cString: name), namespace: nil, attributes: attributes), let parser = builder.htmlParser {
                xmlStopParser(parser)
            }
        }
        callbacks.endElement = { context, _ in
            guard let context else { return }
            _ = Unmanaged<EBookMarkup>.fromOpaque(context).takeUnretainedValue().stack.popLast()
        }
        callbacks.characters = { context, bytes, count in
            guard let context, let bytes, count > 0 else { return }
            let value = String(decoding: UnsafeBufferPointer(start: bytes, count: Int(count)), as: UTF8.self)
            Unmanaged<EBookMarkup>.fromOpaque(context).takeUnretainedValue().stack.last?.appendText(value)
        }
        callbacks.cdataBlock = callbacks.characters
        let context = Unmanaged.passUnretained(delegate).toOpaque()
        let encoding = String(data: data, encoding: .utf8) == nil ? XML_CHAR_ENCODING_NONE : XML_CHAR_ENCODING_UTF8
        guard let parser = htmlCreatePushParserCtxt(&callbacks, context, nil, 0, nil, encoding) else {
            throw PublicationReadError.invalidPackage
        }
        delegate.htmlParser = parser
        defer {
            delegate.htmlParser = nil
            htmlFreeParserCtxt(parser)
        }
        let options = HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue
        _ = htmlCtxtUseOptions(parser, Int32(options))
        try data.withUnsafeBytes { buffer in
            let bytes = buffer.bindMemory(to: CChar.self)
            for offset in stride(from: 0, to: bytes.count, by: 32 * 1024) {
                try Task.checkCancellation()
                let size = min(32 * 1024, bytes.count - offset)
                _ = htmlParseChunk(parser, bytes.baseAddress?.advanced(by: offset), Int32(size), 0)
                if delegate.exceededLimit { throw PublicationReadError.resourceLimit }
            }
        }
        _ = htmlParseChunk(parser, nil, 0, 1)
        try Task.checkCancellation()
        if delegate.exceededLimit { throw PublicationReadError.resourceLimit }
        guard let root = delegate.root else { throw PublicationReadError.invalidPackage }
        // An HTML DOM has a head even when the source omits it. Keep the old reader's body step.
        if root.name == "html", root.child("body") != nil, root.child("head") == nil {
            root.content.insert(.element(Node("head", namespace: nil, attributes: [:])), at: 0)
        }
        return root
    }

    /**
     * @brief 处理 XML 命名空间前缀映射开始回调，将新 URI 压入对应前缀栈。
     *
     * @param parser 触发回调的 `XMLParser` 实例。
     * @param prefix 命名空间前缀名。
     * @param namespaceURI 前缀映射到的命名空间 URI。
     */
    public func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI namespaceURI: String) {
        namespaces[prefix, default: []].append(namespaceURI)
    }

    /**
     * @brief 处理 XML 命名空间前缀映射结束回调，弹出对应前缀栈顶 URI。
     *
     * @param parser 触发回调的 `XMLParser` 实例。
     * @param prefix 结束作用域的命名空间前缀名。
     */
    public func parser(_ parser: XMLParser, didEndMappingPrefix prefix: String) {
        _ = namespaces[prefix]?.popLast()
    }

    /**
     * @brief 处理 XML 元素开始标签回调，展开带前缀属性的命名空间并构建对应节点。
     *
     * @param parser 触发回调的 `XMLParser` 实例。
     * @param elementName 元素本地标签名。
     * @param namespaceURI 元素命名空间 URI。
     * @param qualifiedName 元素限定名。
     * @param attributeDict 元素原始属性字典。
     */
    public func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes attributeDict: [String: String]) {
        var attributes = attributeDict
        for (key, value) in attributeDict {
            let parts = key.split(separator: ":", maxSplits: 1)
            if parts.count == 2, let namespace = namespaces[String(parts[0])]?.last ?? Self.predefinedNamespaces[String(parts[0])] {
                attributes["{\(namespace)}\(parts[1])"] = value
            }
        }
        if !start(elementName, namespace: namespaceURI, attributes: attributes) { parser.abortParsing() }
    }

    /// @brief 无需显式声明即可使用的 XML 预定义命名空间映射（如 `xml`）。
    private static let predefinedNamespaces = ["xml": "http://www.w3.org/XML/1998/namespace"]

    /**
     * @brief 校验节点数量、嵌套深度与任务取消状态后，将新元素节点接入当前父节点并压栈。
     *
     * @param name 元素标签名。
     * @param namespace 可选的命名空间 URI。
     * @param attributes 元素属性字典。
     * @return 成功创建并压栈时返回 `true`；超限或任务已取消时返回 `false`。
     */
    private func start(_ name: String, namespace: String?, attributes: [String: String]) -> Bool {
        count += 1
        exceededLimit = exceededLimit || count > 100_000 || stack.count >= 128
        guard !exceededLimit, !Task.isCancelled else { return false }
        let node = Node(name, namespace: namespace, attributes: attributes)
        if let parent = stack.last { parent.content.append(.element(node)) } else { root = node }
        stack.append(node)
        return true
    }

    /**
     * @brief 处理 XML 元素结束标签回调，弹出当前栈顶元素。
     *
     * @param parser 触发回调的 `XMLParser` 实例。
     * @param elementName 结束元素的本地标签名。
     * @param namespaceURI 结束元素的命名空间 URI。
     * @param qualifiedName 结束元素的限定名。
     */
    public func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        _ = stack.popLast()
    }

    /**
     * @brief 处理 XML 处理指令回调，仅在根节点出现前安全收集 `xml-stylesheet` 指令数据。
     *
     * @param parser 触发回调的 `XMLParser` 实例。
     * @param target 处理指令目标名。
     * @param data 处理指令附带的伪属性字符串。
     */
    public func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        guard target == "xml-stylesheet", root == nil, stylesheetInstructions.count < 128,
              let data, data.utf8.count <= 8192, !Task.isCancelled else { return }
        stylesheetInstructions.append(data)
    }

    /**
     * @brief 将单条 `xml-stylesheet` 处理指令的伪属性文本解析为样式表链接。
     *
     * 仅接受非备选（`alternate` 未设置或为 `"no"`）且类型省略或为 `text/css` 的样式表。
     *
     * @param data 处理指令的伪属性字符串。
     * @return 有效的 `StylesheetLink`；若指令语法无效、类型不匹配或为备选样式表则返回 `nil`。
     */
    private static func stylesheetLink(_ data: String) -> StylesheetLink? {
        // XML attribute grammar also resolves predefined entities and numeric references.
        guard !data.contains("<"), let instruction = try? read(Data("<stylesheet \(data)/>".utf8)),
              let href = instruction.attributes["href"], !href.isEmpty,
              instruction.attributes["alternate"] == nil || instruction.attributes["alternate"] == "no"
        else { return nil }
        if let type = instruction.attributes["type"] {
            let mime = type.prefix(while: { $0 != ";" }).trimmingCharacters(in: .whitespacesAndNewlines)
            guard mime.lowercased() == "text/css" else { return nil }
        }
        return StylesheetLink(href: href, media: instruction.attributes["media"])
    }

    /**
     * @brief 处理 XML 字符数据回调，将文本追加到当前栈顶元素节点。
     *
     * @param parser 触发回调的 `XMLParser` 实例。
     * @param string 解析到的字符数据。
     */
    public func parser(_ parser: XMLParser, foundCharacters string: String) {
        stack.last?.appendText(string)
    }

    /**
     * @brief 处理 XML CDATA 区块回调，按 UTF-8 解码后追加到当前栈顶元素节点。
     *
     * @param parser 触发回调的 `XMLParser` 实例。
     * @param CDATABlock CDATA 原始字节数据。
     */
    public func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let text = String(data: CDATABlock, encoding: .utf8) { stack.last?.appendText(text) }
    }

    /**
     * @brief 拦截 XML 内部实体声明并立即中止解析，防止实体扩展攻击（如 Billion Laughs）。
     *
     * @param parser 触发回调的 `XMLParser` 实例。
     * @param name 声明的实体名称。
     * @param value 声明的实体值。
     */
    public func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        parser.abortParsing()
    }

    /**
     * @brief 拦截 XML 外部实体声明并立即中止解析，防止 XXE 注入攻击。
     *
     * @param parser 触发回调的 `XMLParser` 实例。
     * @param name 声明的实体名称。
     * @param publicID 外部实体公共标识符。
     * @param systemID 外部实体系统标识符。
     */
    public func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
        parser.abortParsing()
    }
}
