/**
 * @file XML.swift
 * @brief SVG XML 元素节点模型、CSS 元素树适配器以及带安全与配额校验的 XML 解析器。
 */

import Foundation
import GraphicsCore
import CSS

/**
 * @brief 表示解析后的单个 SVG XML 元素节点，包含属性、命名空间、预解析几何与文本切分信息。
 */
struct Element: Sendable {
    /// @brief 元素的本地标签名称（如 `svg`、`path`、`g`）。
    let name: String
    /// @brief 元素所属的命名空间 URI，无命名空间时为 `nil`。
    let namespace: String?
    /// @brief 无命名空间前缀的普通属性键值对。
    let attributes: [String: String]
    /// @brief 按命名空间 URI 分组的带前缀限定属性字典（`[namespaceURI: [localName: value]]`）。
    let qualified: [String: [String: String]]
    /// @brief 父元素在文档节点数组中的索引；根元素为 `nil`。
    let parent: Int?
    /// @brief 节点在文档树中的稳定层级路径键（如 `"/0/2/1"`）。
    let key: String
    /// @brief 椭圆弧拆分为多段三次贝塞尔曲线时产生的内部衔接段索引集合（供标记放置等跳过内部顶点）。
    var arcInteriors = Set<Int>()
    /// @brief 视口无关元素的预解析路径几何（`<path>`、`<polygon>`、`<polyline>`）；其他元素为 `nil`。
    var geometry: [PathElement2D]?
    /// @brief 直接子元素在文档节点数组中的索引列表（按文档顺序）。
    var children: [Int] = []
    /// @brief 每个直接子元素出现时在 `text` 中对应的 UTF-8 字节偏移量，用于划分各子元素前后的直属文本片段。
    var childOffsets: [Int] = []
    /// @brief 元素内直接收集到的全部字符数据与 CDATA 拼接文本。
    var text = ""
    // Effective profile on the root only.
    var svg11 = false

    /// @brief 返回元素的引用目标属性，优先读取无前缀 `href`，否则回退至 XLink 命名空间的 `xlink:href`。
    var href: String? { attributes["href"] ?? qualified["http://www.w3.org/1999/xlink"]?["href"] }

    var preservesXMLSpace: Bool? {
        switch qualified["http://www.w3.org/XML/1998/namespace"]?["space"] {
        case "preserve": true
        case "default": false
        default: nil
        }
    }

    // An empty declaration clears the inherited language.
    var languageAttribute: String? {
        (qualified["http://www.w3.org/XML/1998/namespace"]?["lang"] ?? attributes["lang"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/**
 * @brief 将 SVG 节点数组适配为 CSS 引擎所需的只读 `CSSElementTree` 视图。
 */
struct Tree: CSSElementTree {
    let instanceRoot: Int?

    init(nodes: [Element], root: Int = 0) {
        self.nodes = nodes
        instanceRoot = root != 0 && !nodes[0].svg11 ? root : nil
    }

    /// @brief 所属 SVG 文档的全部元素节点数组。
    let nodes: [Element]

    /**
     * @brief 返回指定节点的命名空间 URI 与本地标签名。
     *
     * @param id 元素节点索引。
     * @return 元组 `(namespace, local)`。
     */
    func name(_ id: Int) -> (namespace: String?, local: String) { (nodes[id].namespace, nodes[id].name) }

    /**
     * @brief SVG 2 实例根截断选择器祖先链，SVG 1.1 保留定义树。宿主继承由调用方单独传入。
     *
     * @param id 元素节点索引。
     * @return 父节点索引或 `nil`。
     */
    func parent(_ id: Int) -> Int? { id == instanceRoot ? nil : nodes[id].parent }

    /**
     * @brief 返回指定节点的直接子节点索引列表。
     *
     * @param id 元素节点索引。
     * @return 子节点索引数组。
     */
    func children(_ id: Int) -> [Int] { nodes[id].children }

    /**
     * @brief 查询指定节点上匹配本地名与可选命名空间的属性值。
     *
     * @param local 属性本地名。
     * @param namespace 属性命名空间 URI；为 `nil` 时查询无命名空间属性，为 `"*"` 时按命名空间字典序查找首个匹配属性。
     * @param id 元素节点索引。
     * @return 属性字符串值；不存在时返回 `nil`。
     */
    func attribute(_ local: String, namespace: String?, of id: Int) -> String? {
        guard let namespace else { return nodes[id].attributes[local] }
        if namespace == "*" {
            return nodes[id].qualified.keys.sorted().lazy.compactMap { nodes[id].qualified[$0]?[local] }.first
        }
        return nodes[id].qualified[namespace]?[local]
    }

    /**
     * @brief 返回指定节点上属于 SVG 表现属性白名单的属性字典，供 CSS 层叠作为作者提示使用。
     *
     * @param id 元素节点索引。
     * @return 过滤后的表现属性名到属性值的映射。
     */
    func presentation(_ id: Int) -> [String: String] {
        let node = nodes[id]
        var values = node.attributes.filter { property, _ in
            if let tags = Self.geometryProperties[property] { return tags.contains(node.name) }
            return Self.properties.contains(property)
        }
        // Map the numeric SVG attribute at presentation priority. The CSS
        // property also participates in the sibling path style cache key.
        if let raw = node.attributes["pathLength"],
           let number = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           number.isFinite, number >= 0 {
            values["path-length"] = raw
        }
        return values
    }

    private static let geometryProperties: [String: Set<String>] = {
        let viewportElements: Set<String> = ["svg", "symbol", "use", "rect", "image", "foreignObject"]
        return [
            "x": viewportElements, "y": viewportElements, "width": viewportElements, "height": viewportElements,
            "rx": ["rect", "ellipse"], "ry": ["rect", "ellipse"],
            "r": ["circle"], "cx": ["circle", "ellipse"], "cy": ["circle", "ellipse"]
        ]
    }()

    /// @brief 可参与 CSS 层叠的 SVG 表现属性名称集合。
    private static let properties: Set<String> = [
        "display", "visibility", "pointer-events", "z-index", "color", "opacity", "fill", "fill-opacity", "fill-rule",
        "stroke", "stroke-width", "stroke-opacity", "stroke-linejoin", "stroke-linecap", "stroke-miterlimit",
        "stroke-dasharray", "stroke-dashoffset", "vector-effect", "transform", "transform-origin", "transform-box", "font-size", "font-family",
        "white-space", "writing-mode", "text-orientation", "inline-size", "font", "font-weight", "font-style", "font-stretch", "font-variation-settings",
        "font-variant", "font-kerning", "font-size-adjust", "line-height", "letter-spacing", "word-spacing", "kerning", "direction", "unicode-bidi", "text-anchor",
        "alignment-baseline", "dominant-baseline", "baseline-shift", "glyph-orientation-vertical",
        "text-decoration", "text-decoration-line", "text-decoration-style", "text-decoration-color",
        "text-decoration-thickness", "text-underline-offset", "mask", "filter", "clip-path", "marker-start", "marker-mid",
        "clip-rule", "mask-type", "overflow", "flood-color", "flood-opacity", "lighting-color", "stop-color", "stop-opacity", "offset", "color-interpolation", "color-interpolation-filters",
        "marker-end", "paint-order", "enable-background", "image-rendering"
    ]
}

// Aggregate diagnostics only. Never retain malformed attribute strings here.
package struct SVGRecovery: Sendable {
    package internal(set) var truncatedPaths = 0
    package internal(set) var duplicateIDs = 0
    package internal(set) var foreignSubtrees = 0
}

/**
 * @brief 基于 Foundation `XMLParser` 的受限 SVG XML 解析器，负责安全过滤、命名空间绑定与节点树构建。
 */
final class XMLReader: NSObject, XMLParserDelegate {
    /// @brief 解析过程中强制执行的大小、深度与节点数配额。
    private let limits: SVGLimits
    /// @brief 整个文档允许累积的预解析路径段剩余预算（初始 500,000）。
    private var segments: Int
    /// @brief 当前打开元素的祖先索引栈。
    private var stack: [Int] = []
    private var skippedDepth = 0
    private var inertDefinition = false
    private(set) var styleReferences: [String] = []
    private var textIDs = Set<String>()
    private var capture: (depth: Int, id: String)?
    private(set) var foreignText: [String: String] = [:]
    private var visits = 0
    private(set) var recovery = SVGRecovery()
    /// @brief 命名空间前缀到作用域 URI 栈的映射（默认预置 `xml` 前缀）。
    private var bindings: [String: [String]] = ["xml": ["http://www.w3.org/XML/1998/namespace"]]
    /// @brief 解析中途主动中止时记录的首个错误。
    private var failure: Error?
    /// @brief 解析完成后生成的扁平先序元素节点数组。
    private(set) var nodes: [Element] = []
    /// @brief 解析过程中建立的唯一 `id` 属性到节点索引映射表。
    private(set) var ids: [String: Int] = [:]

    /**
     * @brief 使用指定的安全配额初始化 XML 解析器。
     *
     * @param limits 解析配额限制。
     */
    init(_ limits: SVGLimits) { self.limits = limits; segments = limits.pathElements }

    /**
     * @brief 规范化 SVG 文字编码并构建内部节点树与 `id` 索引。
     *
     * @param data 待解析的原始 XML 字节数据。
     * @throws SVGError.limitExceeded 当输入字节数、元素深度、节点数、属性数或路径段总数超出限制时抛出。
     * @throws SVGError.invalidDocument 当编码、实体声明、XML 语法或根元素不受支持时抛出。
     * @throws SVGError.forbiddenResource 当遇到脚本、动画、`foreignObject`、`on*` 事件属性或处理指令时抛出。
     * @throws SVGError.unsupported 当元素属于不受支持的命名空间时抛出。
     * @throws CancellationError 当当前并发任务被取消时抛出。
     */
    func read(_ data: Data, defaultSVG11: Bool = false) throws {
        try Task.checkCancellation()
        let parser = XMLParser(data: try SVGXMLInput.prepare(data, limits: limits, textIDs: &textIDs))
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = self
        let success = parser.parse()
        if let failure { throw failure }
        guard success, parser.parserError == nil, stack.isEmpty, skippedDepth == 0, nodes.first?.name == "svg"
        else { throw SVGError.invalidDocument }
        nodes[0].svg11 = nodes[0].attributes["version"].map { $0 == "1.1" } ?? defaultSVG11
    }

    /**
     * @brief 记录首个解析错误并立即中止底层 `XMLParser` 解析流程。
     *
     * @param parser 正在执行的 XML 解析器实例。
     * @param error 触发中止的错误对象。
     */
    private func stop(_ parser: XMLParser, _ error: Error) {
        if failure == nil { failure = error }
        parser.abortParsing()
    }

    /**
     * @brief `XMLParserDelegate` 回调：进入命名空间前缀作用域时将 URI 压入对应前缀栈。
     *
     * @param parser 当前 XML 解析器。
     * @param prefix 命名空间前缀。
     * @param uri 绑定的命名空间 URI。
     */
    func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI uri: String) {
        bindings[prefix, default: []].append(uri)
    }

    /**
     * @brief `XMLParserDelegate` 回调：离开命名空间前缀作用域时弹出对应前缀栈顶 URI。
     *
     * @param parser 当前 XML 解析器。
     * @param prefix 结束作用域的命名空间前缀。
     */
    func parser(_ parser: XMLParser, didEndMappingPrefix prefix: String) {
        _ = bindings[prefix]?.popLast()
    }

    /**
     * @brief `XMLParserDelegate` 回调：处理开始标签，执行安全与配额检查、属性拆分、唯一 `id` 注册及静态路径预解析。
     *
     * @param parser 当前 XML 解析器。
     * @param name 元素本地标签名。
     * @param namespaceURI 元素命名空间 URI。
     * @param qualifiedName 元素限定名。
     * @param attributes 元素上的原始属性字典。
     */
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        if Task.isCancelled { return stop(parser, CancellationError()) }
        guard stack.count + skippedDepth < limits.depth, visits < limits.visits, attributes.count <= 4096
        else { return stop(parser, SVGError.limitExceeded) }
        visits += 1
        let namespace = namespaceURI == "" ? nil : namespaceURI
        // An inert foreignObject under defs may contain a nested SVG text
        // fragment. Never build scene nodes or collect resources from it.
        let definition = name == "foreignObject" && skippedDepth == 0 &&
            stack.last.map { nodes[$0].name == "defs" } == true && namespace == nodes.first?.namespace
        guard name.lowercased() != "foreignobject" || definition,
              !["script", "animate", "animatemotion", "animatecolor", "animatetransform",
                "set", "discard"].contains(name.lowercased()) else { return stop(parser, SVGError.forbiddenResource) }
        var plain = attributes
        var qualified: [String: [String: String]] = [:]
        for (key, value) in attributes {
            // Most SVG attributes are unqualified. Keep the original dictionary
            // until a qualified key actually needs to be moved.
            if !key.utf8.contains(58) {
                guard !key.lowercased().hasPrefix("on") else { return stop(parser, SVGError.forbiddenResource) }
                continue
            }
            let parts = key.split(separator: ":", maxSplits: 1)
            guard let local = parts.last, !local.lowercased().hasPrefix("on") else {
                return stop(parser, SVGError.forbiddenResource)
            }
            if parts.count == 2 {
                guard let uri = parts[0] == "xml" ? "http://www.w3.org/XML/1998/namespace" : bindings[String(parts[0])]?.last else { return stop(parser, SVGError.invalidDocument) }
                plain.removeValue(forKey: key)
                qualified[uri, default: [:]][String(local)] = value
            } else { plain[key] = value }
        }
        // A namespaced SVG may reset xmlns on a child. Do not reinterpret
        // foreign content (including its text or IDs) as part of the SVG.
        let unqualified = namespace == nil && nodes.first?.namespace == nil
        if definition { inertDefinition = true }
        if definition || skippedDepth > 0 || (!unqualified && namespace != "http://www.w3.org/2000/svg") {
            guard !stack.isEmpty else { return stop(parser, SVGError.unsupported(namespace ?? name)) }
            if skippedDepth == 0 { recovery.foreignSubtrees += 1 }
            skippedDepth += 1
            // DTD-declared foreign ID targets expose literal text to tref only.
            // Capture one subtree at a time to keep storage linear.
            let textFragment = inertDefinition && name == "text" && namespace == nodes.first?.namespace
            if capture == nil, textFragment || textIDs.contains(qualifiedName ?? name), let id = plain["id"],
               !id.isEmpty, foreignText[id] == nil {
                capture = (skippedDepth, id)
                foreignText[id] = ""
            }
            return
        }
        let index = nodes.count
        if let id = plain["id"] {
            guard !id.isEmpty, !id.hasPrefix("/") else { return stop(parser, SVGError.invalidDocument) }
            if ids[id] == nil { ids[id] = index }
            else { recovery.duplicateIDs += 1 }
        }
        let path = stack.last.map { nodes[$0].key + "/" + String(nodes[$0].children.count) } ?? "/0"
        var node = Element(name: name, namespace: namespace, attributes: plain, qualified: qualified,
                           parent: stack.last, key: path)
        do {
            node.geometry = try node.fixedPath(limit: segments, recovery: &recovery)
            segments -= node.geometry?.count ?? 0
            guard segments >= 0 else { throw SVGError.limitExceeded }
        } catch { return stop(parser, error) }
        if let parent = stack.last {
            let offset = nodes[parent].text.utf8.count
            nodes[parent].childOffsets.append(offset)
            nodes[parent].children.append(index)
        }
        nodes.append(node)
        stack.append(index)
    }

    /**
     * @brief `XMLParserDelegate` 回调：将元素内的字符数据追加至当前栈顶节点的 `text` 字段。
     *
     * @param parser 当前 XML 解析器。
     * @param string 解析到的字符片段。
     */
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if let capture { foreignText[capture.id, default: ""] += string }
        if skippedDepth == 0, let id = stack.last { nodes[id].text += string }
    }

    /**
     * @brief `XMLParserDelegate` 回调：将 CDATA 区块按 UTF-8 解码后作为普通文本追加至当前栈顶节点。
     *
     * @param parser 当前 XML 解析器。
     * @param data CDATA 原始字节数据。
     */
    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self))
    }

    /**
     * @brief `XMLParserDelegate` 回调：处理结束标签并弹出当前元素索引栈顶。
     *
     * @param parser 当前 XML 解析器。
     * @param name 元素本地标签名。
     * @param namespaceURI 元素命名空间 URI。
     * @param qualifiedName 元素限定名。
     */
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if capture?.depth == skippedDepth { capture = nil }
        if skippedDepth > 0 {
            skippedDepth -= 1
            if skippedDepth == 0 { inertDefinition = false }
            return
        }
        _ = stack.popLast()
    }

    /**
     * @brief `XMLParserDelegate` 回调：拒绝 XML 处理指令（如 `<?xml-stylesheet ...?>`）并中止解析。
     *
     * @param parser 当前 XML 解析器。
     * @param target 处理指令目标名称。
     * @param data 处理指令内容文本。
     */
    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        // Static, explicitly typed local CSS only. Restrict href to characters
        // that can be inserted verbatim in a quoted CSS import.
        guard nodes.isEmpty, target == "xml-stylesheet", let data, data.utf8.count <= 4096,
              styleReferences.count < 256 else { return stop(parser, SVGError.forbiddenResource) }
        let type = #"type\s*=\s*(?:"text/css"|'text/css')"#
        let href = #"href\s*=\s*(["'])([a-zA-Z0-9_./-]+)\1"#
        for pattern in [type + #"\s+"# + href, href + #"\s+"# + type] {
            if let regex = try? NSRegularExpression(pattern: #"^\s*"# + pattern + #"\s*$"#),
               let match = regex.firstMatch(in: data, range: NSRange(data.startIndex..., in: data)),
               let range = Range(match.range(at: 2), in: data) {
                styleReferences.append(String(data[range]))
                return
            }
        }
        stop(parser, SVGError.forbiddenResource)
    }

    func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? {
        stop(parser, SVGError.forbiddenResource)
        return nil
    }
}
