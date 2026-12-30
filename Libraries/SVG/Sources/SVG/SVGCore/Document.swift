/**
 * @file Document.swift
 * @brief SVG 文档模型定义、外部资源引用与样式收集、固有尺寸计算以及场景构建入口。
 */

import Foundation
import GraphicsCore
@_spi(Parsing) @_spi(Values) import CSS

struct SVGTextReference {
    let file: String?
    let fragment: String

    init?(_ href: String) {
        let value = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let separator = value.firstIndex(of: "#") else { return nil }
        let fragment = value[value.index(after: separator)...]
        guard !fragment.isEmpty else { return nil }
        file = separator == value.startIndex ? nil : String(value[..<separator])
        self.fragment = String(fragment)
    }

    // Split the URL before decoding. An encoded # belongs to the ID,
    // and a literal percent in the decoded ID must not start a second pass.
    var useFragment: String { fragment.removingPercentEncoding ?? fragment }

    static func isDataURL(_ href: String) -> Bool {
        href.trimmingCharacters(in: .whitespacesAndNewlines).prefix(5).lowercased() == "data:"
    }

    static func isSVGFile(_ path: String) -> Bool { path.lowercased().hasSuffix(".svg") }
}

/**
 * @brief 表示已解析并验证过的 SVG 文档，封装 DOM 节点树、内嵌样式表、外部引用与固有尺寸。
 */
public struct SVGDocument: Sendable {
    private static let defaultViewport = Size2D(width: 300, height: 150)
    /// @brief 按文档先序存储的 XML 元素节点数组，索引 0 为根 `<svg>` 元素。
    let nodes: [Element]
    package let recovery: SVGRecovery
    /// @brief 元素 `id` 属性到 `nodes` 数组索引的映射表。
    let ids: [String: Int]
    let foreignText: [String: String]
    private let bases: [Int: String]
    func base(for id: Int) -> String { bases[id] ?? source }
    /// @brief 当前 SVG 文档的来源路径或标识，用作相对资源引用的解析基准。
    let source: String
    /// @brief 文档解析与渲染阶段遵循的安全与资源配额限制。
    let limits: SVGLimits
    /// @brief 文档内嵌 `<style>` 元素对应的媒体查询与已解析 CSS 样式表列表。
    let styles: [(media: String?, sheet: CSSSheet)]
    /// @brief 文档中收集到的全部外部相对资源引用（去重后的内部存储）。
    private let links: [SVGReference]
    let hasInlineMarker: Bool
    /// @brief 从根元素 `width`、`height` 与 `viewBox` 推导出的固有尺寸缓存。
    private let intrinsic: Size2D?
    let rootViewBox: Rect2D?
    private let viewBoxSize: Size2D?
    /// @brief 文档中引用的外部相对资源列表，供宿主提前预取。
    public var references: [SVGReference] { links }
    /// @brief 文档可用于布局的正固有尺寸，缺失或根视口为空时为 `nil`。
    public var intrinsicSize: Size2D? { intrinsic }

    /**
     * @brief 从受支持编码的 SVG XML 字节数据解析并初始化 SVG 文档。
     *
     * @param data SVG 文档原始字节数据。
     * @param source 文档来源路径或标识，用作外部引用的基准路径。
     * @param limits 解析与资源收集阶段的安全限制配置。
     * @throws SVGError.invalidDocument 当 XML 语法无效、包含禁止的 DOCTYPE/ENTITY 或根节点非 `<svg>` 时抛出。
     * @throws SVGError.forbiddenResource 当包含禁止的元素/属性、非法外部协议路径或不支持的 `data:` 图像类型时抛出。
     * @throws SVGError.invalidGeometry 当根元素几何尺寸或 `viewBox` 无效时抛出。
     * @throws SVGError.limitExceeded 当输入大小、嵌套深度、节点/样式/引用数量超出限制时抛出。
     * @throws CancellationError 当当前并发任务被取消时抛出。
     */
    public init(data: Data, source: String, limits: SVGLimits) throws {
        try self.init(data: data, source: source, limits: limits, defaultSVG11: false)
    }

    // A conformance profile may supply a default for unversioned documents.
    // Keep the authored attributes intact for selectors and explicit versions.
    @_spi(Testing) public init(data: Data, source: String, limits: SVGLimits, defaultSVG11: Bool) throws {
        guard data.count <= limits.inputBytes else { throw SVGError.limitExceeded }
        let xml = data.starts(with: [31, 139]) ? try inflateSVG(data, limit: limits.inputBytes) : data
        try self.init(xml: xml, source: source, limits: limits, defaultSVG11: defaultSVG11)
    }

    // Embedded images already account for decompression against the shared budget.
    init(xml: Data, source: String, limits: SVGLimits, defaultSVG11: Bool = false, viewID: String? = nil) throws {
        let reader = XMLReader(limits)
        try reader.read(xml, defaultSVG11: defaultSVG11)
        foreignText = reader.foreignText
        self.source = source
        self.limits = limits
        nodes = reader.nodes
        recovery = reader.recovery
        ids = reader.ids
        var links: [SVGReference] = [], styles: [(media: String?, sheet: CSSSheet)] = []
        var seen: Set<String> = []
        var bases: [Int: String] = [:]
        func collect(_ raw: String, relativeTo base: String? = nil) throws {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, !value.hasPrefix("#"), seen.insert((base ?? source) + "\0" + value).inserted else { return }
            guard !value.hasPrefix("/"), !value.contains("\\"), !value.contains(":"),
                  value.unicodeScalars.allSatisfy({ $0.value >= 32 }) else { throw SVGError.forbiddenResource }
            guard links.count < limits.visits else { throw SVGError.limitExceeded }
            links.append(.init(base: base ?? source, reference: value))
        }
        // Discover author URLs for host prefetch only. Quoted strings and comments
        // are not references, and local fragments stay inside this document.
        var inlineMarker = false
        func collectPaint(_ value: String, marker: Bool) throws {
            if marker, embeddedType(value) == "public.svg-image", value.contains("#") {
                inlineMarker = true
                return
            }
            try collect(value)
        }
        func collectCSS(_ css: String) throws {
            let text = CSSSyntax.withoutComments(css)
            var rest = text[...]
            var start = rest.startIndex
            var marker = false
            while let first = rest.first {
                if first == "'" || first == "\"" {
                    rest = rest.dropFirst()
                    while let ch = rest.first {
                        rest = rest.dropFirst()
                        if ch == "\\" { rest = rest.dropFirst() }
                        else if ch == first { break }
                    }
                } else if (first == "u" || first == "U"), let ref = CSSSyntax.address(rest, quoted: false) {
                    try collectPaint(ref.url, marker: marker)
                    rest = ref.rest
                } else {
                    if first == ":" {
                        let property = text[start..<rest.startIndex].trimmingCharacters(in: .whitespacesAndNewlines)
                        marker = ["marker", "marker-start", "marker-mid", "marker-end"].contains(property.lowercased())
                    }
                    rest = rest.dropFirst()
                    if first == ":" { start = rest.startIndex }
                    if first == "{" || first == ";" || first == "}" {
                        start = rest.startIndex
                        marker = false
                    }
                }
            }
        }
        for reference in reader.styleReferences {
            _ = try Self.resourceKey(base: source, reference: reference)
            try collect(reference)
            styles.append((nil, try CSSSheet("@import \"\(reference)\";", source: source)))
        }
        for (index, node) in reader.nodes.enumerated() {
            try Task.checkCancellation()
            var base = node.parent.flatMap { bases[$0] }
            if let path = node.qualified["http://www.w3.org/XML/1998/namespace"]?["base"], !path.isEmpty {
                let directory = path.hasSuffix("/") || [".", ".."].contains(path.split(separator: "/").last ?? "")
                base = try Self.resourceKey(base: base ?? source, reference: path, directoryBase: directory)
            }
            if let base { bases[index] = base }
            if node.name != "a", let href = node.href {
                if node.name == "tref" || node.name == "use" {
                    let inert = node.name == "use" && SVGTextReference.isDataURL(href)
                    if !inert, let file = SVGTextReference(href)?.file, SVGTextReference.isSVGFile(file) {
                        try collect(file, relativeTo: base)
                    } else if !inert, node.name == "use" {
                        try collect(href, relativeTo: base)
                    }
                } else if ["image", "feImage"].contains(node.name), href.prefix(5).lowercased() == "data:" {
                    guard embeddedType(href) != nil else { throw SVGError.forbiddenResource }
                } else if node.name == "image", href.hasPrefix("/") {
                    // A rooted PNG is a host dictionary key only. Never advertise
                    // an absolute path to clients prefetching relative references.
                    let part = String(href.dropFirst())
                    guard part.lowercased().hasSuffix(".png"),
                          try Self.resourceKey(base: "root.svg", reference: part) == part else {
                        throw SVGError.forbiddenResource
                    }
                } else if node.name != "image" || !remoteImage(href) {
                    try collect(href, relativeTo: base)
                }
            }
            if let inline = node.attributes["style"] { try collectCSS(inline) }
            if node.name == "style" {
                let type = node.attributes["type"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                guard type.isEmpty || type == "text/css" else { continue }
                guard styles.count < 256 else { throw SVGError.limitExceeded }
                let sheet = try CSSSheet(node.text, source: source)
                for entry in sheet.imports { try collect(entry.reference) }
                try collectCSS(node.text)
                styles.append((node.attributes["media"], sheet))
            }
            for key in ["fill", "stroke", "clip-path", "mask", "filter", "marker", "marker-start", "marker-mid", "marker-end"] {
                if let value = node.attributes[key], let ref = CSSSyntax.address(value[...], quoted: false) {
                    try collectPaint(ref.url, marker: key.hasPrefix("marker"))
                }
            }
        }
        hasInlineMarker = inlineMarker
        self.bases = bases
        self.styles = styles
        self.links = links
        let a = reader.nodes[0].attributes
        // Empty viewBoxes supply no intrinsic aspect ratio. Keep the outer
        // viewport dimensions and let scene traversal suppress the content.
        // An image fragment selects a view without changing root attributes seen by CSS.
        let view = viewID.flatMap { reader.ids[$0] }.map { reader.nodes[$0] }
        let override = view?.name == "view" ? view?.attributes["viewBox"] : nil
        rootViewBox = try svgViewBox(override ?? a["viewBox"])
        let extent = rootViewBox?.size
        let box = extent?.isEmptyViewBox == true ? nil : extent
        viewBoxSize = box
        let base = box ?? Self.defaultViewport
        func absolute(_ value: String?, _ basis: Double) throws -> Double? {
            guard let value, !value.contains("%"), value.lowercased() != "auto" else { return nil }
            if let number = Double(value), number.isFinite { return number }
            // Only count context-independent dimensions as intrinsic hints. In
            // particular, a viewport unit must not feed its own resolved size.
            if let length = CSSNumeric(value, allowsViewportUnits: true),
               !length.fontUnits.isEmpty || CSSNumeric(value) == nil { return nil }
            return try svgLength(value, basis: basis, viewport: base)
        }
        intrinsic = try Self.rootSize(width: absolute(a["width"], base.width),
                                      height: absolute(a["height"], base.height), viewBox: box)
    }

    private static func rootSize(width: Double?, height: Double?, viewBox: Size2D?) throws -> Size2D? {
        guard width.map({ $0 > 0 }) ?? true, height.map({ $0 > 0 }) ?? true else { return nil }
        guard let box = viewBox else {
            guard width != nil || height != nil else { return nil }
            return try Size2D(width: width ?? defaultViewport.width, height: height ?? defaultViewport.height).checked()
        }
        return try Size2D(width: width ?? (height ?? box.height) * (box.width / box.height),
                          height: height ?? (width ?? box.width) * (box.height / box.width)).checked()
    }

    /**
     * @brief 在指定视口、外部样式表、继承样式及资源映射下构建可渲染的 SVG 场景。
     *
     * @param viewport 宿主提供的目标视口尺寸；为 `nil` 时按级联后的根尺寸、`viewBox` 和默认 `300×150` 求值。
     * @param sheets 额外参与层叠的外部 CSS 样式表列表（优先级位于文档内嵌样式表之前）。
     * @param inherited 可选的宿主继承计算样式。
     * @param resources 已预取的外部资源表（按相对引用路径索引）。
     * @param text 可选的文本排版提供器，用于布局 `<text>`/`<tspan>` 等文本内容。
     * @return 构建完成的 `SVGScene` 渲染场景对象。
     * @throws SVGError.invalidGeometry 当视口尺寸或场景构建中的几何数值非法时抛出。
     * @throws SVGError.limitExceeded 当样式表总数、CSS 层叠或资源展开超出配额限制时抛出。
     * @throws CancellationError 当当前并发任务被取消时抛出。
     */
    public func scene(viewport: Size2D? = nil, sheets: [CSSSheet] = [],
        inherited: CSSComputedStyle? = nil, resources: [String: SVGResource] = [:],
        text: (any SVGTextProvider)? = nil) throws -> SVGScene {
        try scene(viewport: viewport, sheets: sheets, inherited: inherited, resources: resources, text: text,
                  preferredLanguages: Locale.preferredLanguages)
    }

    /// Allows a reproducible language environment for reference image comparisons.
    @_spi(Testing) public func scene(viewport: Size2D? = nil, sheets: [CSSSheet] = [],
        inherited: CSSComputedStyle? = nil, resources: [String: SVGResource] = [:],
        text: (any SVGTextProvider)? = nil, preferredLanguages: [String]) throws -> SVGScene {
        try Task.checkCancellation()
        let size = try (viewport ?? intrinsic ?? Self.defaultViewport).checked()
        do {
            return try builder(size, useRootSize: viewport == nil, sheets: sheets, inherited: inherited,
                               resources: resources, text: text,
                               conditions: SVGConditions(languages: preferredLanguages, basicText: text != nil)).build()
        } catch CSSError.limitExceeded { throw SVGError.limitExceeded }
        catch ResourceError.limitExceeded { throw SVGError.limitExceeded }
        catch is GraphicsValueError { throw SVGError.invalidGeometry }
    }

    func builder(_ size: Size2D, useRootSize: Bool = false, sheets: [CSSSheet] = [], inherited: CSSComputedStyle? = nil,
                 resources: [String: SVGResource] = [:], text: (any SVGTextProvider)?,
                 conditions: SVGConditions) throws -> SceneBuilder {
        guard sheets.count <= 256 - styles.count else { throw SVGError.limitExceeded }
        let media = CSSSyntax.Media(viewport: size)
        let active = styles.filter { media.matches($0.media) }.map(\.sheet)
        let resolved = try resolvedSheets(sheets + active, resources: resources)
        let cascade = try CSSCascade(sheets: resolved, profile: .svg, viewport: size)
        // Avoid a second selector pass for documents without stacking rules.
        var hasStackRules = false
        for sheet in resolved where !hasStackRules {
            sheet.visitRules(viewport: size) { _, declarations, _ in
                if declarations.contains(where: { $0.name == "z-index" }) { hasStackRules = true }
            }
        }
        let rootStyle = try cascade.svgStyle(for: 0, in: Tree(nodes: nodes), inheriting: inherited)
        var fontLengths: ShapeFontLengths?
        func rootLength(_ key: String, basis: Double) throws -> (used: Double?, intrinsic: Double?) {
            func resolve(_ token: String?) throws -> (Double?, Double?) {
                guard let token, token.lowercased() != "auto" else { return (nil, nil) }
                let value = try svgLength(token, basis: basis, viewport: size,
                                          verticalInlineAxis: rootStyle.verticalViewportInlineAxis) { units, basis in
                    let lengths = try fontLengths ?? ShapeFontLengths(styles: [rootStyle], viewport: size,
                                                                      shaper: text as? any SVGTextShaper)
                    fontLengths = lengths
                    return try lengths.context(for: units, basis: basis, viewport: size,
                                               verticalInlineAxis: rootStyle.verticalViewportInlineAxis)
                }
                return (value, token.contains("%") ? nil : value)
            }
            do { return try resolve(rootStyle[key]?.tokens) }
            catch SVGError.invalidGeometry { return try resolve(nodes[0].attributes[key]) }
            catch CSSError.invalidEnvironment { return try resolve(nodes[0].attributes[key]) }
        }
        let width = try rootLength("width", basis: size.width)
        let height = try rootLength("height", basis: size.height)
        let rootIsEmpty = width.used.map { $0 <= 0 } == true || height.used.map { $0 <= 0 } == true
        let layoutSize: Size2D
        if useRootSize && !rootIsEmpty {
            layoutSize = try Self.rootSize(width: width.intrinsic, height: height.intrinsic,
                                           viewBox: viewBoxSize) ?? Self.defaultViewport
        } else {
            layoutSize = size
        }
        return SceneBuilder(document: self, cascade: cascade, viewport: layoutSize, inherited: inherited,
                            rootStyle: rootStyle, rootIsEmpty: rootIsEmpty,
                            text: text, resources: resources, hasSheets: !resolved.isEmpty,
                            hasStackRules: hasStackRules, conditions: conditions)
    }
}
