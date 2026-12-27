import enum GraphicsCore.FillRule
import struct GraphicsCore.Point2D
import struct GraphicsCore.Size2D
import struct GraphicsCore.Rect2D
import struct GraphicsCore.Affine2D
/**
 * @file EBookSVGClips.swift
 * @brief 解析并求值 SVG `<clipPath>` 与 CSS 基本裁切形状（`clip-path`），生成规范化的非零环绕裁切路径。
 */

import PublicationCore
import EBookStyles
import Foundation

/**
 * @brief SVG 与 CSS 裁切路径（`clip-path`）解析与求值器。
 *
 * 负责验证 `clip-path` 声明、解析本地或外部资源文档中的 `<clipPath>` 定义以及
 * CSS 基本形状函数，并将最终裁切轮廓转换为目标坐标系下的 `BookPath`。
 *
 * @note 所有返回的路径均采用非零环绕（nonzero winding）规则；在执行路径并集前会先对
 * 每个子轮廓进行规范化，以确保重叠子图形不会彼此抵消或填充对方的孔洞。
 */
final class EBookSVGClips {
    /// @brief 章节 DOM 元素类型别名。
    typealias Element = EBookChapter.Element
    /// @brief SVG 资源解析作用域类型别名。
    typealias Scope = EBookSVGResources.Scope
    /**
     * @brief 计算 SVG 文本裁切几何轮廓的回调闭包类型。
     *
     * 接收作用域、文本根元素、可选的 `<use>` 实例上下文、合并样式属性及视口尺寸，
     * 返回规范化前的字形轮廓路径、单元格边界路径及可选的参考盒。
     */
    typealias TextGeometry = (Scope, Element, EBookTypography.SVGInstance?, [String: String], Size2D) throws
        -> (outline: BookPath, cells: BookPath, referenceBox: Rect2D?)

    /// @brief 解析后的裁切目标三元组，包含引用标识、所属作用域及对应元素。
    private typealias Target = (reference: EBookReference, scope: Scope, element: Element)
    /**
     * @brief `<clipPath>` 定义的校验状态。
     */
    private enum Status {
        /// @brief 定义合法且受当前渲染管线支持，可生成裁切路径。
        case usable
        /// @brief 定义无效（如存在循环引用或间接 `<use>`），裁切将被忽略。
        case invalid
        /// @brief 包含当前管线不支持的特性或超过嵌套上限，触发整页降级判定。
        case unsupported
    }

    /// @brief `<clipPath>` 内部子元素需从祖先级联继承的属性名列表。
    private static let inheritedKeys = ["clip-rule", "visibility", "text-anchor", "direction", "dominant-baseline"]
    /// @brief 当前阅读页所属的 SVG 解析作用域。
    private let page: Scope
    /// @brief 外部 SVG 资源加载器；无外部资源时为 `nil`。
    private let resources: EBookSVGResources?
    /// @brief 按引用缓存的 `<clipPath>` 校验状态表。
    private var validation: [EBookReference: Status] = [:]

    /**
     * @brief 初始化 SVG 裁切路径解析器。
     *
     * @param chapter 当前章节文档。
     * @param css 当前章节对应的样式表。
     * @param children 章节元素的子节点索引映射表。
     * @param resources 可选的外部 SVG 资源管理器。
     */
    init(chapter: EBookChapter, css: EBookCSS, children: [[Int]: [Element]], resources: EBookSVGResources?) {
        page = Scope(chapter: chapter, css: css, children: children)
        self.resources = resources
    }

    /**
     * @brief 校验 `clip-path` CSS 声明值是否合法，以便决定其能否在级联中覆盖前序候选值。
     *
     * @param source 原始 CSS 声明值字符串。
     * @return 规范化后的合法声明值（如 `"inherit"`、`"none"`、URL 或基本形状字符串）；若语法无效则返回 `nil`。
     */
    static func declarationValue(_ source: String) -> String? {
        let value = source.trimmingCharacters(in: .whitespacesAndNewlines)
        switch value.lowercased() {
        case "inherit": return "inherit"
        case "none", "initial", "unset", "revert", "revert-layer": return "none"
        default:
            return address(value) != nil || EBookBasicClip(value) != nil ? value : nil
        }
    }

    /**
     * @brief 判断指定的 `clip-path` 值是否依赖目标对象的边界盒（`objectBoundingBox` 或非 `view-box` 的参考盒）。
     *
     * @param value `clip-path` 声明值。
     * @return 若求值需要宿主元素边界盒则返回 `true`，否则返回 `false`。
     */
    func usesObjectBounds(_ value: String?) -> Bool {
        if let basic = value.flatMap(EBookBasicClip.init) { return basic.usesObjectBounds }
        return definition(value, in: page).map { units(for: $0.element) == "objectBoundingBox" } ?? false
    }

    /**
     * @brief 检查当前页面作用域下是否支持给定的 `clip-path` 声明值。
     *
     * @param value `clip-path` 声明值。
     * @return 若受支持（含空值、`none`、基本形状或可支持的 `<clipPath>`）则返回 `true`。
     */
    func supports(_ value: String?) -> Bool {
        supports(value, in: page, ancestors: [])
    }

    /**
     * @brief 查找当前章节内的本地可用 `<clipPath>` 元素。
     *
     * @param value `clip-path` 声明值。
     * @return 若引用指向当前章节内且状态为 `.usable` 的 `<clipPath>`，则返回对应元素；否则返回 `nil`。
     */
    func localDefinition(_ value: String?) -> Element? {
        guard let definition = definition(value, in: page), definition.reference.path == page.chapter.reference.path,
              status(of: definition, ancestors: []) == .usable else { return nil }
        return definition.element
    }

    /**
     * @brief 在指定作用域下递归检查 `clip-path` 声明是否受支持。
     *
     * @param value `clip-path` 声明值。
     * @param scope 当前解析作用域。
     * @param ancestors 已访问的祖先 `<clipPath>` 引用栈，用于检测循环与限制递归深度。
     * @return 若该裁切值受支持返回 `true`，否则返回 `false`。
     */
    private func supports(_ value: String?, in scope: Scope, ancestors: [EBookReference]) -> Bool {
        guard let value, value != "none" else { return true }
        if EBookBasicClip(value) != nil { return true }
        guard Self.address(value) != nil else { return false }
        guard let definition = definition(value, in: scope) else { return true }
        return status(of: definition, ancestors: ancestors) != .unsupported
    }

    /**
     * @brief 校验目标 `<clipPath>` 元素及其所有子元素的合法性与支持状态，并缓存结果。
     *
     * @param target 待校验的 `<clipPath>` 目标三元组。
     * @param ancestors 当前解析链上的祖先引用列表。
     * @return 该 `<clipPath>` 的校验状态（`.usable`、`.invalid` 或 `.unsupported`）。
     */
    private func status(of target: Target, ancestors: [EBookReference]) -> Status {
        let (reference, scope, element) = target
        guard !Task.isCancelled else { return .unsupported }
        if let cached = validation[reference] { return cached }
        if let start = ancestors.firstIndex(of: reference) {
            // A definition that only refers to the cycle can still use its own silhouette.
            for member in ancestors[start...] { validation[member] = .invalid }
            return .invalid
        }
        guard ancestors.count < 64 else { return .unsupported }
        let children = scope.children[element.path, default: []]
        // An indirect <use> is an error for the enclosing clipPath, not for the page.
        if children.contains(where: { $0.name == "use" && geometryReference($0, in: scope) == nil }) {
            validation[reference] = .invalid
            return .invalid
        }
        let next = ancestors + [reference]
        let style = scope.properties(of: element)
        let supported = ["userSpaceOnUse", "objectBoundingBox"].contains(units(for: element))
            && EBookFixedPage.supportsSVGTransform(element, style: style)
            && supports(style["clip-path"], in: scope, ancestors: next)
            && children.allSatisfy { child in
                if Self.descriptive(child) { return true }
                let style = scope.properties(of: child)
                guard EBookFixedPage.supportsSVGTransform(child, style: style),
                      supports(style["clip-path"], in: scope, ancestors: next) else { return false }
                if child.name == "use" {
                    guard let (_, targetScope, target) = geometryReference(child, in: scope) else { return false }
                    let variables = scope.css.computedVariables(for: child)
                    let targetStyle = targetScope.properties(of: target, instanceRoot: target.path, instanceVariables: variables,
                                                             instancePathData: style["d"])
                    return EBookFixedPage.supportsSVGTransform(target, style: targetStyle)
                        && supports(targetStyle["clip-path"], in: targetScope, ancestors: next)
                        && supportsGeometry(target, style: targetStyle, in: targetScope, instanceRoot: target.path,
                                            instanceVariables: variables)
                }
                return supportsGeometry(child, style: style, in: scope)
            }
        if let cached = validation[reference] { return cached }
        let result: Status = supported ? .usable : .unsupported
        if supported || ancestors.isEmpty { validation[reference] = result }
        return result
    }

    /**
     * @brief 判断 `<clipPath>` 中的几何子元素（基本图形、路径或文本根元素）是否受支持。
     *
     * @param element 待检查的几何元素。
     * @param style 该元素合并后的样式属性字典。
     * @param scope 元素所在的作用域。
     * @param instanceRoot 通过 `<use>` 实例化时的目标根路径；直接子节点时为 `nil`。
     * @param instanceVariables 通过 `<use>` 传递的 CSS 自定义变量。
     * @return 若该几何元素受支持返回 `true`，否则返回 `false`。
     */
    private func supportsGeometry(_ element: Element, style: [String: String], in scope: Scope,
                                  instanceRoot: [Int]? = nil, instanceVariables: EBookCSS.Variables = [:]) -> Bool {
        guard Self.isGeometry(element) else { return false }
        // The chapter preflight already checks elements from the reading document.
        if scope.chapter.reference.path == page.chapter.reference.path { return true }
        if !EBookMarkup.svgTextRoots.contains(element.name) {
            guard element.name == "path", let data = style["d"] else { return true }
            return EBookFixedPage.supportsPathDataSize(data)
        }
        func supportsText(_ node: Element, style: [String: String]) -> Bool {
            if style["display"]?.lowercased() == "none" { return true }
            guard EBookFixedPage.supportsSVGText(node, properties: style, geometryOnly: true),
                  EBookMarkup.svgTextRoots.contains(node.name) || style["clip-path"].map({ $0 == "none" }) != false,
                  node.name != "textpath" || EBookFixedPage.supportsSVGTextPath(style, in: scope.chapter, css: scope.css),
                  EBookWritingMode.supportsCSS(in: style) else { return false }
            return scope.children[node.path, default: []].allSatisfy { child in
                Self.descriptive(child) || (node.name == "flowroot" && EBookMarkup.svgFlowRegions.contains(child.name))
                    || supportsText(child, style: scope.properties(of: child, instanceRoot: instanceRoot,
                                                                                       instanceVariables: instanceVariables))
            }
        }
        return supportsText(element, style: style)
    }

    /**
     * @brief 为给定的 `clip-path` 值构建最终裁切路径。
     *
     * @param value `clip-path` 属性值。
     * @param bounds 宿主元素的边界矩形。
     * @param viewport 当前参考视口尺寸。
     * @param transform 从元素局部坐标系映射到目标绘制坐标系的仿射变换。
     * @param geometry 可选的 CSS 盒几何模型，供基本形状解析参考盒使用。
     * @param margin 可选的外边距盒（`margin-box`）矩形。
     * @param coordinates 裁切坐标换算上下文（包含页面视口、字号及书写方向）。
     * @param textGeometry 用于提取 SVG 文本轮廓的回调闭包。
     * @return 变换后的非零环绕裁切路径；若无需裁切或定义无效则返回 `nil`。
     * @throws 当任务被取消或文本轮廓计算失败时抛出错误。
     */
    func path(for value: String?, bounds: Rect2D, viewport: Size2D, transform: Affine2D,
              geometry: EBookMaskImage.Geometry? = nil, margin: Rect2D? = nil, coordinates: EBookClipCoordinates,
              textGeometry: TextGeometry) throws -> BookPath? {
        if let basic = value.flatMap(EBookBasicClip.init), let geometry {
            return Self.map(basic.path(in: geometry, margin: margin, coordinates: coordinates), through: transform)
        }
        let view = geometry?.rect(for: .view) ?? Rect2D(origin: .zero, size: viewport)
        return try path(for: value, in: page, bounds: bounds, view: view, transform: transform, visited: [],
                        coordinates: coordinates, textGeometry: textGeometry)
    }

    /**
     * @brief 在指定作用域下递归构建 `<clipPath>` 或基本形状的裁切路径。
     *
     * @param value `clip-path` 声明值。
     * @param scope 当前解析作用域。
     * @param bounds 宿主元素的对象边界矩形。
     * @param view 当前视口参考矩形。
     * @param transform 输出路径需叠加的仿射变换。
     * @param visited 已访问的 `<clipPath>` 引用集合，用于防止循环引用。
     * @param coordinates 裁切坐标换算上下文。
     * @param textGeometry SVG 文本几何提取回调。
     * @return 计算得到的裁切路径；若未命中有效裁切定义则返回 `nil`。
     * @throws 当任务被取消或子轮廓生成失败时抛出错误。
     */
    private func path(for value: String?, in scope: Scope, bounds: Rect2D, view: Rect2D,
                      transform: Affine2D, visited: Set<EBookReference>,
                      coordinates: EBookClipCoordinates, textGeometry: TextGeometry) throws -> BookPath? {
        if let basic = value.flatMap(EBookBasicClip.init) {
            return Self.map(basic.path(in: .svg(fill: bounds, stroke: bounds, viewport: view),
                                       margin: nil, coordinates: coordinates), through: transform)
        }
        guard let definition = definition(value, in: scope),
              visited.count < 64, !visited.contains(definition.reference),
              status(of: definition, ancestors: []) == .usable else { return nil }
        let (reference, scope, element) = definition
        try Task.checkCancellation()
        let objectBounds = units(for: element) == "objectBoundingBox"
        if objectBounds && bounds.isEmpty { return BookPath() }
        let localView = objectBounds ? Rect2D(x: 0, y: 0, width: 1, height: 1) : view
        let unitsTransform = objectBounds
            ? Affine2D(a: bounds.width, b: 0, c: 0, d: bounds.height, tx: bounds.minX, ty: bounds.minY)
            : .identity
        let style = scope.properties(of: element)
        guard let local = affine(element, style: style, view: localView, in: scope, pageViewport: coordinates.pageViewport) else { return BookPath() }
        let map = local.concatenating(unitsTransform).concatenating(transform)
        let next = visited.union([reference])
        let inherited = inheritedProperties(at: element.path, in: scope)
        var outline: BookPath = BookPath()
        var rawBounds: Rect2D = .null
        for child in scope.children[element.path, default: []] where !Self.descriptive(child) {
            try Task.checkCancellation()
            if let shape = try silhouette(of: child, in: scope, view: localView, inherited: inherited, visited: next,
                                          pageViewport: coordinates.pageViewport, textGeometry: textGeometry) {
                rawBounds = rawBounds.union(shape.bounds)
                outline = outline.isEmpty ? shape.path : outline.union(shape.path)
            }
        }
        try clip(&outline, to: style["clip-path"], in: scope, bounds: rawBounds, view: localView, visited: next,
                 pageViewport: coordinates.pageViewport, rightToLeft: Self.rightToLeft(element, style: style, in: scope),
                 textGeometry: textGeometry)
        return Self.map(outline, through: map)
    }

    /**
     * @brief 计算 `<clipPath>` 中单个子元素（图形、文本或 `<use>` 实例）的规范化轮廓与原始边界框。
     *
     * @param element `<clipPath>` 的直接子元素。
     * @param scope 当前作用域。
     * @param view 当前 `<clipPath>` 坐标系下的视口矩形。
     * @param inherited 从 `<clipPath>` 及其祖先继承的样式属性。
     * @param visited 已访问的 `<clipPath>` 引用集合。
     * @param pageViewport 顶层页面视口尺寸。
     * @param textGeometry SVG 文本几何提取回调。
     * @return 包含变换后规范化路径和原始边界框的元组；若元素不可见或无效则返回 `nil`。
     * @throws 当文本轮廓提取或嵌套裁切求值失败时抛出错误。
     */
    private func silhouette(of element: Element, in scope: Scope, view: Rect2D, inherited: [String: String],
                            visited: Set<EBookReference>, pageViewport: Size2D,
                            textGeometry: TextGeometry) throws
        -> (path: BookPath, bounds: Rect2D)? {
        let style = scope.properties(of: element)
        let reference = element.name == "use" ? geometryReference(element, in: scope) : nil
        if element.name == "use", reference == nil { return nil }
        let geometry = reference?.element ?? element
        let geometryScope = reference?.scope ?? scope
        let variables = reference == nil ? [:] : scope.css.computedVariables(for: element)
        let shapeStyle = reference.map {
            $0.scope.properties(of: $0.element, instanceRoot: $0.element.path, instanceVariables: variables,
                                 instancePathData: style["d"])
        } ?? style
        guard style["display"] != "none", shapeStyle["display"] != "none" else { return nil }
        let outline: BookPath
        var raw: BookPath
        let textReferenceBox: Rect2D?
        if EBookMarkup.svgTextRoots.contains(geometry.name) {
            // Visibility can change within a text run. The glyph geometry filters individual layers.
            var values = shapeStyle
            for key in Self.inheritedKeys {
                values[key] = Self.cascaded(key, in: [shapeStyle, style, inherited])
            }
            let instance: EBookTypography.SVGInstance?
            if reference == nil { instance = nil }
            else if geometryScope.chapter.reference.path == scope.chapter.reference.path { instance = .clip(host: element) }
            else {
                let ancestors = (0...element.path.count).compactMap { depth -> EBookTypography.SVGAncestor? in
                    guard let ancestor = scope.chapter.element(at: Array(element.path.prefix(depth))) else { return nil }
                    return (ancestor, scope.css.svgDeclarations(for: ancestor))
                }
                instance = .use(root: geometry.path, ancestors: ancestors, variables: variables)
            }
            let text = try textGeometry(geometryScope, geometry, instance, values, view.size)
            outline = text.outline
            raw = text.cells
            textReferenceBox = text.referenceBox
        } else {
            let visibility = Self.cascaded("visibility", in: [shapeStyle, style, inherited])
            guard EBookFixedPage.svgVisibility(visibility),
                  let shape = EBookFixedPage.svgShape(geometry, viewport: view.size, attributes: shapeStyle) else { return nil }
            outline = shape
            raw = shape
            textReferenceBox = nil
        }
        let rule: FillRule = Self.cascaded("clip-rule", in: [shapeStyle, style, inherited]) == "evenodd" ? .evenOdd : .nonZero
        var result = outline.normalized(using: rule)
        let hostDirection = Self.rightToLeft(element, style: style, in: scope)
        let direction = Self.direction(shapeStyle["direction"] ?? shapeStyle["dir"]) ?? hostDirection
        try clip(&result, to: shapeStyle["clip-path"], in: geometryScope, bounds: raw.boundingBoxOfPath, view: view, visited: visited,
                 pageViewport: pageViewport, rightToLeft: direction, textGeometry: textGeometry)
        guard var map = affine(element, style: style, view: view, in: scope, pageViewport: pageViewport,
                               shape: reference == nil ? raw : nil,
                               referenceBox: reference == nil ? textReferenceBox : nil) else { return nil }
        if reference != nil {
            guard let referenceTransform = affine(geometry, style: shapeStyle, view: view, in: geometryScope,
                                                  pageViewport: pageViewport, shape: raw, referenceBox: textReferenceBox) else { return nil }
            result = Self.map(result, through: referenceTransform)
            raw = Self.map(raw, through: referenceTransform)
            try clip(&result, to: style["clip-path"], in: scope, bounds: raw.boundingBoxOfPath, view: view, visited: visited,
                     pageViewport: pageViewport, rightToLeft: hostDirection, textGeometry: textGeometry)
            let translation = Affine2D(
                translationX: EBookFixedPage.svgGeometryLength(style["x"], relative: view.width) ?? 0,
                y: EBookFixedPage.svgGeometryLength(style["y"], relative: view.height) ?? 0)
            map = translation.concatenating(map)
        }
        return (Self.map(result, through: map), Self.map(raw, through: map).boundingBoxOfPath)
    }

    /**
     * @brief 将嵌套的 `clip-path` 与现有轮廓求交并原地更新。
     *
     * @param outline 待求交并原地更新的轮廓路径。
     * @param value 嵌套的 `clip-path` 属性值。
     * @param scope 当前作用域。
     * @param bounds 轮廓对应的对象边界矩形。
     * @param view 当前视口参考矩形。
     * @param visited 已访问的 `<clipPath>` 引用集合。
     * @param pageViewport 顶层页面视口尺寸。
     * @param rightToLeft 当前元素是否处于从右向左（RTL）文本方向。
     * @param textGeometry SVG 文本几何提取回调。
     * @throws 当嵌套裁切求值失败或任务取消时抛出错误。
     */
    private func clip(_ outline: inout BookPath, to value: String?, in scope: Scope, bounds: Rect2D, view: Rect2D,
                      visited: Set<EBookReference>, pageViewport: Size2D, rightToLeft: Bool, textGeometry: TextGeometry) throws {
        let coordinates = EBookClipCoordinates(pageViewport: pageViewport, em: 16, rightToLeft: rightToLeft)
        if let clip = try path(for: value, in: scope, bounds: bounds, view: view, transform: .identity, visited: visited,
                               coordinates: coordinates, textGeometry: textGeometry) {
            outline = outline.intersection(clip)
        }
    }

    /**
     * @brief 判断当前页面中的元素是否采用从右向左（RTL）书写方向。
     *
     * @param element 目标 SVG 元素。
     * @param style 元素当前的计算样式字典。
     * @return 若书写方向为 RTL 返回 `true`，否则返回 `false`。
     */
    func rightToLeft(_ element: Element, style: [String: String]) -> Bool {
        Self.rightToLeft(element, style: style, in: page)
    }

    /**
     * @brief 将 CSS/HTML 方向属性值解析为是否从右向左的布尔值。
     *
     * @param value `direction` 或 `dir` 属性值。
     * @return `"rtl"` 返回 `true`，`"ltr"` 或 `"initial"` 返回 `false`，其余情况返回 `nil`。
     */
    private static func direction(_ value: String?) -> Bool? {
        switch value {
        case "rtl": return true
        case "ltr", "initial": return false
        default: return nil
        }
    }

    /**
     * @brief 沿元素及其祖先链解析书写方向是否为从右向左（RTL）。
     *
     * @param element 目标元素。
     * @param style 元素自身样式属性。
     * @param scope 元素所在的作用域。
     * @return 若解析为 RTL 返回 `true`，否则默认返回 `false`。
     */
    private static func rightToLeft(_ element: Element, style: [String: String], in scope: Scope) -> Bool {
        if let known = direction(style["direction"] ?? element.attributes["direction"] ?? element.attributes["dir"]) {
            return known
        }
        var path = element.path
        while !path.isEmpty {
            path.removeLast()
            guard let parent = scope.chapter.element(at: path) else { break }
            let own = scope.css.declarations(for: parent)["direction"] ?? parent.attributes["direction"] ?? parent.attributes["dir"]
            if let known = direction(own) { return known }
        }
        return false
    }

    /**
     * @brief 从 `clip-path` 值中提取纯 `url(...)` 引用地址。
     *
     * @param value 原始属性值。
     * @return 当整个字符串仅包含合法 `url(...)` 时返回其中的 URL；否则返回 `nil`。
     */
    private static func address(_ value: String) -> String? {
        guard let address = EBookCSS.address(in: value[...]),
              address.rest.allSatisfy(\.isWhitespace) else { return nil }
        return address.url
    }

    /**
     * @brief 解析 `clip-path` URL 引用的目标 `<clipPath>` 元素。
     *
     * @param value `clip-path` 属性值。
     * @param scope 当前解析作用域。
     * @return 命中的 `<clipPath>` 目标三元组；未命中或非 `<clipPath>` 元素时返回 `nil`。
     */
    private func definition(_ value: String?, in scope: Scope) -> Target? {
        guard let url = value.flatMap(Self.address), let target = referencedElement(url, in: scope),
              target.element.name == "clippath", target.element.namespace == EBookMarkup.svgNamespace else { return nil }
        return target
    }

    /**
     * @brief 根据 URL 片段引用定位当前文档或外部打包 SVG 资源中的目标元素。
     *
     * @param url 包含片段标识符的引用 URL。
     * @param scope 发起引用的当前作用域。
     * @return 找到的目标三元组；引用无效、跨外部文档二次跳转或未找到元素时返回 `nil`。
     */
    private func referencedElement(_ url: String, in scope: Scope) -> Target? {
        guard let reference = EBookReference(href: url, from: scope.chapter.reference.path),
              let fragment = reference.fragment else { return nil }
        let target: Scope
        if reference.path == scope.chapter.reference.path {
            target = scope
        } else {
            // Packaged resources are parsed in secure static mode and resolve their own fragments locally.
            guard scope.chapter.reference.path == page.chapter.reference.path,
                  let document = try? resources?.document(for: reference) else { return nil }
            target = document.scope
        }
        guard let element = target.chapter.element(withFragment: fragment) else { return nil }
        return (reference, target, element)
    }

    /**
     * @brief 解析 `<use>` 元素引用的直接几何元素（图形或文本根元素）。
     *
     * @param element `<use>` 元素。
     * @param scope 当前作用域。
     * @return 若 `href` 直接指向受支持的几何元素则返回目标三元组；否则返回 `nil`。
     */
    private func geometryReference(_ element: Element, in scope: Scope) -> Target? {
        guard let href = element.attributes["href"], let target = referencedElement(href, in: scope),
              Self.isGeometry(target.element) else { return nil }
        return target
    }

    /**
     * @brief 收集指定元素路径向上沿祖先链继承的关键 SVG 属性。
     *
     * @param path 起始元素在章节树中的路径。
     * @param scope 当前作用域。
     * @return 映射自 `inheritedKeys` 的非 `"inherit"` 继承属性值字典。
     */
    private func inheritedProperties(at path: [Int], in scope: Scope) -> [String: String] {
        var path = path
        var inherited: [String: String] = [:]
        while let element = scope.chapter.element(at: path) {
            let style = scope.properties(of: element)
            for key in Self.inheritedKeys where inherited[key] == nil && style[key] != "inherit" {
                inherited[key] = style[key]
            }
            if path.isEmpty { break }
            path.removeLast()
        }
        return inherited
    }

    /**
     * @brief 读取 `<clipPath>` 的 `clipPathUnits` 坐标单位设置。
     *
     * @param element `<clipPath>` 元素。
     * @return 坐标单位字符串，默认返回 `"userSpaceOnUse"`。
     */
    private func units(for element: Element) -> String {
        element.attributes["clipPathUnits"] ?? element.attributes["clippathunits"] ?? "userSpaceOnUse"
    }

    /**
     * @brief 计算元素自身的局部仿射变换矩阵。
     *
     * @param element 目标元素。
     * @param style 元素合并后的样式字典。
     * @param view 当前参考视口矩形。
     * @param scope 当前作用域。
     * @param pageViewport 顶层页面视口尺寸。
     * @param shape 可选的原始几何路径，用于计算变换原点。
     * @param referenceBox 可选的文本参考盒。
     * @return 计算得到的仿射变换；若变换无效或不可逆则返回 `nil`。
     */
    private func affine(_ element: Element, style: [String: String], view: Rect2D, in scope: Scope,
                        pageViewport: Size2D, shape: BookPath? = nil, referenceBox: Rect2D? = nil) -> Affine2D? {
        let declarations = style["transform"] == nil ? [:] : scope.css.svgDeclarations(for: element)
        let em = EBookFixedPage.length(style["font-size"], relative: 16) ?? 16
        return EBookFixedPage.svgTransform(element, style: style, view: view, em: em,
                                                cssTransform: declarations["transform"] != nil, shape: shape,
                                                referenceBox: referenceBox, pageViewport: pageViewport)
    }

    /**
     * @brief 按优先级顺序从多组样式字典中查找首个非 `"inherit"` 的属性值。
     *
     * @param property 目标属性名。
     * @param values 按优先级从高到低排列的样式字典数组。
     * @return 首个有效的属性值；若均缺失或均为 `"inherit"` 则返回 `nil`。
     */
    private static func cascaded(_ property: String, in values: [[String: String]]) -> String? {
        values.lazy.compactMap { $0[property] }.first { $0 != "inherit" }
    }

    /**
     * @brief 判断元素是否为合法的 SVG 几何元素（基本形状、路径或文本根元素）。
     *
     * @param element 待判断的元素。
     * @return 属于 SVG 命名空间且为受支持的形状或文本根元素时返回 `true`。
     */
    private static func isGeometry(_ element: Element) -> Bool {
        element.namespace == EBookMarkup.svgNamespace
            && (EBookMarkup.svgTextRoots.contains(element.name) || EBookFixedPage.svgShapeNames.contains(element.name))
    }

    /**
     * @brief 判断元素是否为可忽略的 SVG 描述性元数据元素（`title`、`desc`、`metadata`）。
     *
     * @param element 待判断的元素。
     * @return 为描述性元素时返回 `true`。
     */
    private static func descriptive(_ element: Element) -> Bool {
        ["title", "desc", "metadata"].contains(element.name)
    }

    /**
     * @brief 通过仿射变换映射给定路径。
     *
     * @param path 原始 `BookPath`。
     * @param transform 待应用的仿射变换。
     * @return 变换后的路径；当变换为单位矩阵时直接返回原路径，拷贝失败时返回空路径。
     */
    static func map(_ path: BookPath, through transform: Affine2D) -> BookPath {
        if transform.isIdentity { return path }
        var transform = transform
        return path.copy(using: &transform) ?? BookPath()
    }

    /**
     * @brief 将 CSS 基本形状函数字符串直接求值为指定视口矩形内的 `BookPath`。
     *
     * @param value CSS 基本形状函数声明（须含括号）。
     * @param view 作为填充、描边与视口基准的矩形。
     * @param coordinates 裁切坐标换算上下文。
     * @return 求值生成的路径；若字符串并非合法基本形状函数则返回 `nil`。
     */
    static func basicShape(_ value: String, in view: Rect2D, coordinates: EBookClipCoordinates) -> BookPath? {
        guard value.contains("("), let basic = EBookBasicClip(value) else { return nil }
        return basic.path(in: .svg(fill: view, stroke: view, viewport: view), margin: nil, coordinates: coordinates)
    }
}

/**
 * @brief CSS `clip-path` 基本形状与参考盒的内部解析器和求值器。
 *
 * 支持 `inset()`、`rect()`、`xywh()`、`circle()`、`ellipse()`、`polygon()`、`path()`、`shape()`
 * 以及独立的参考盒裁切（如 `border-box`、`margin-box`、`view-box` 等）。
 */
private struct EBookBasicClip {
    /// @brief CSS 长度与百分比度量值类型别名。
    private typealias Length = EBookCSSMeasurement

    /**
     * @brief 已解析的基本裁切形状抽象语法表示。
     */
    private enum Shape {
        /// @brief 直接按参考盒轮廓裁切。
        case box
        /// @brief 内缩矩形 `inset(...)`，含上/右/下/左偏移及可选圆角。
        case inset([Length], Corners?)
        /// @brief 边缘坐标矩形 `rect(...)`，含上/右/下/左坐标（`nil` 表示 `auto`）及可选圆角。
        case rect([Length?], Corners?)
        /// @brief 位置宽高矩形 `xywh(...)`，含 x、y、width、height 及可选圆角。
        case xywh([Length], Corners?)
        /// @brief 圆形或椭圆 `circle(...)` / `ellipse(...)`，纵轴半径为 `nil` 时表示圆形。
        case ellipse(Radius, Radius?, EBookMaskImage.Position)
        /// @brief 多边形 `polygon(...)`，含顶点坐标列表及填充规则。
        case polygon([(Length, Length)], FillRule)
        /// @brief 预规范化的 SVG 路径 `path(...)`。
        case path(BookPath)
        /// @brief CSS `shape(...)` 响应式路径定义。
        case shape(EBookCSSShape)
    }

    /**
     * @brief 圆形或椭圆的半径表示。
     */
    private enum Radius {
        /// @brief 到最近参考盒边的距离（`closest-side`）。
        case closest
        /// @brief 到最远参考盒边的距离（`farthest-side`）。
        case farthest
        /// @brief 显式指定的非负长度或百分比。
        case length(Length)

        /**
         * @brief 从单个 CSS 词元解析半径值。
         *
         * @param source 半径词元字符串。
         */
        init?(_ source: String) {
            switch source {
            case "closest-side": self = .closest
            case "farthest-side": self = .farthest
            default:
                guard let value = Length(source, nonnegative: true, allowsViewportUnits: true) else { return nil }
                self = .length(value)
            }
        }

        /**
         * @brief 将抽象半径求值为具体的几何像素/点长度。
         *
         * @param edges 圆心到相关参考盒各边的距离数组。
         * @param relative 百分比半径的基准长度。
         * @param coordinates 裁切坐标换算上下文。
         * @return 求值后的实际半径长度。
         */
        func resolve(edges: [Double], relative: Double, coordinates: EBookClipCoordinates) -> Double {
            switch self {
            case .closest: edges.min() ?? 0
            case .farthest: edges.max() ?? 0
            case .length(let length): coordinates.length(length, relative: relative)
            }
        }
    }

    /**
     * @brief 矩形基本形状的 `round` 四角圆角半径配置。
     */
    private struct Corners {
        /// @brief 按左上、右上、右下、左下顺序展开的水平圆角半径。
        let horizontal: [Length]
        /// @brief 按左上、右上、右下、左下顺序展开的垂直圆角半径。
        let vertical: [Length]

        /**
         * @brief 解析 `round` 关键字之后的圆角半径词元序列。
         *
         * @param tokens 位于 `round` 之后的词元切片。
         */
        init?(_ tokens: ArraySlice<Substring>) {
            let sides = EBookCSS.components(tokens.joined(separator: " ")[...], separatedBy: "/")
            guard (1...2).contains(sides.count) else { return nil }
            func radii(_ side: Substring) -> [Length]? {
                let tokens = EBookCSS.words(in: side)
                let lengths = tokens.compactMap { Length(String($0), nonnegative: true, allowsViewportUnits: true) }
                guard (1...4).contains(lengths.count), lengths.count == tokens.count else { return nil }
                return EBookBoxCorners.expand(lengths)
            }
            guard let horizontal = radii(sides[0]), let vertical = radii(sides.last!) else { return nil }
            self.horizontal = horizontal
            self.vertical = vertical
        }

        /**
         * @brief 在给定矩形内生成带圆角的闭合路径。
         *
         * @param rect 目标矩形区域。
         * @param coordinates 裁切坐标换算上下文。
         * @return 圆角矩形 `BookPath`。
         */
        func path(in rect: Rect2D, coordinates: EBookClipCoordinates) -> BookPath {
            let x = horizontal.map { coordinates.length($0, relative: rect.width) }
            let y = vertical.map { coordinates.length($0, relative: rect.height) }
            return EBookBoxCorners(horizontal: x, vertical: y, size: rect.size).path(in: rect)
        }
    }

    /// @brief 裁切所使用的参考盒类型（`margin-box` 时回退为 `.border` 并由 `usesMargin` 标记）。
    private let box: EBookMaskImage.Box
    /// @brief 是否使用外边距盒（`margin-box`）作为参考框。
    private let usesMargin: Bool
    /// @brief 解析得到的基本裁切形状。
    private let shape: Shape

    /// @brief 指示当前裁切是否依赖目标对象边界盒（非 `view-box` 时为 `true`）。
    var usesObjectBounds: Bool { box != .view }

    /**
     * @brief 解析 CSS `clip-path` 基本形状或参考盒字符串。
     *
     * @param source 原始 CSS 声明值字符串（长度上限为 16,384 UTF-8 字节）。
     */
    init?(_ source: String) {
        guard source.utf8.count <= 16_384 else { return nil }
        let tokens = EBookCSS.words(in: source[...])
        guard (1...2).contains(tokens.count) else { return nil }
        let boxIndex = tokens.firstIndex {
            let name = $0.lowercased()
            return name == "margin-box" || (name != "no-clip" && EBookMaskImage.Box(rawValue: name) != nil)
        }
        let name = boxIndex.map { tokens[$0].lowercased() }
        usesMargin = name == "margin-box"
        box = name.flatMap(EBookMaskImage.Box.init(rawValue:)) ?? .border
        if let function = tokens.enumerated().first(where: { $0.offset != boxIndex })?.element {
            guard let open = function.firstIndex(of: "("), function.last == ")" else { return nil }
            let args = function[function.index(after: open)..<function.index(before: function.endIndex)]
            guard let shape = Self.parse(function[..<open].lowercased(), args: args) else { return nil }
            self.shape = shape
        } else {
            shape = .box
        }
    }

    /**
     * @brief 按函数名与参数子串解析具体的 CSS 基本形状。
     *
     * @param name 小写后的基本形状函数名。
     * @param args 括号内的原始参数子串。
     * @return 解析成功的 `Shape`；语法非法时返回 `nil`。
     */
    private static func parse(_ name: String, args: Substring) -> Shape? {
        let tokens = EBookCSS.words(in: args.lowercased()[...])
        switch name {
        case "circle", "ellipse":
            let at = tokens.firstIndex(of: "at") ?? tokens.endIndex
            let radiusTokens = tokens[..<at]
            let radii = radiusTokens.compactMap { Radius(String($0)) }
            guard radii.count == radiusTokens.count, radii.isEmpty || radii.count == (name == "circle" ? 1 : 2),
                  let position = EBookMaskImage.Position.parse(at == tokens.endIndex ? "center" :
                    tokens[(at + 1)...].joined(separator: " "), forBasicShape: true) else { return nil }
            return .ellipse(radii.first ?? .closest, name == "ellipse" ? (radii.last ?? .closest) : nil, position)
        case "inset", "rect", "xywh":
            let round = tokens.firstIndex(of: "round") ?? tokens.endIndex
            let values = tokens[..<round].map(String.init)
            guard name == "inset" ? (1...4).contains(values.count) : values.count == 4 else { return nil }
            let corners = round == tokens.endIndex ? nil : Corners(tokens[(round + 1)...])
            guard round == tokens.endIndex || corners != nil else { return nil }
            var lengths: [Length?] = []
            for (index, value) in values.enumerated() {
                if name == "rect", value == "auto" { lengths.append(nil) }
                else {
                    guard let length = Length(value, nonnegative: name == "xywh" && index >= 2,
                                              allowsViewportUnits: true) else { return nil }
                    lengths.append(length)
                }
            }
            if name == "rect" { return .rect(lengths, corners) }
            let coordinates = lengths.compactMap { $0 }
            return name == "inset" ? .inset(EBookBoxCorners.expand(coordinates), corners) : .xywh(coordinates, corners)
        case "shape":
            return EBookCSSShape(args).map(Shape.shape)
        case "polygon", "path":
            var parts = EBookCSS.components(args, separatedBy: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let ruleName = parts.first?.lowercased()
            let rule: FillRule = ruleName == "evenodd" ? .evenOdd : .nonZero
            if ruleName == "evenodd" || ruleName == "nonzero" { parts.removeFirst() }
            if name == "path" {
                guard parts.count == 1, let quote = parts[0].first, quote == "\"" || quote == "'",
                      parts[0].count >= 2, parts[0].last == quote,
                      let outline = EBookFixedPage.path(String(parts[0].dropFirst().dropLast())) else { return nil }
                return .path(outline.normalized(using: rule))
            }
            guard (3...1024).contains(parts.count) else { return nil }
            var vertices: [(Length, Length)] = []
            for part in parts {
                let point = EBookCSS.words(in: part[...])
                guard point.count == 2, let x = Length(String(point[0]), allowsViewportUnits: true),
                      let y = Length(String(point[1]), allowsViewportUnits: true) else { return nil }
                vertices.append((x, y))
            }
            return .polygon(vertices, rule)
        default:
            return nil
        }
    }

    /**
     * @brief 在给定的盒几何和坐标上下文中生成基本形状的裁切路径。
     *
     * @param geometry 宿主元素的 CSS/SVG 盒几何集合。
     * @param margin 可选的外边距盒矩形。
     * @param coordinates 裁切坐标换算上下文。
     * @return 求值生成的非零环绕 `BookPath`；参考盒无效或形状退化时返回空路径。
     */
    func path(in geometry: EBookMaskImage.Geometry, margin: Rect2D?, coordinates: EBookClipCoordinates) -> BookPath {
        let frame = (usesMargin ? margin : nil) ?? geometry.rect(for: box)
        guard !frame.isNull, !frame.isInfinite else { return BookPath() }
        func length(_ value: Length, _ relative: Double) -> Double {
            coordinates.length(value, relative: relative)
        }
        func rectangle(_ x: Double, _ y: Double, _ width: Double, _ height: Double, _ corners: Corners?) -> BookPath {
            guard width > 0, height > 0 else { return BookPath() }
            let rect = Rect2D(x: frame.minX + x, y: frame.minY + y, width: width, height: height)
            return corners?.path(in: rect, coordinates: coordinates) ?? BookPath(rect: rect, transform: nil)
        }
        switch shape {
        case .box:
            return usesMargin ? rectangle(0, 0, frame.width, frame.height, nil) : geometry.path(for: box)
        case let .inset(values, corners):
            let left = length(values[3], frame.width)
            let top = length(values[0], frame.height)
            return rectangle(left, top, frame.width - left - length(values[1], frame.width),
                             frame.height - top - length(values[2], frame.height), corners)
        case let .rect(values, corners):
            let left = values[3].map { length($0, frame.width) } ?? 0
            let top = values[0].map { length($0, frame.height) } ?? 0
            let right = values[1].map { length($0, frame.width) } ?? frame.width
            let bottom = values[2].map { length($0, frame.height) } ?? frame.height
            return rectangle(left, top, right - left, bottom - top, corners)
        case let .xywh(values, corners):
            return rectangle(length(values[0], frame.width), length(values[1], frame.height),
                             length(values[2], frame.width), length(values[3], frame.height), corners)
        case let .ellipse(horizontal, vertical, position):
            let center = coordinates.position(position, in: frame.size)
            let x = center.x, y = center.y
            let horizontalEdges = [abs(x), abs(frame.width - x)]
            let verticalEdges = [abs(y), abs(frame.height - y)]
            let rx = vertical == nil
                ? horizontal.resolve(edges: horizontalEdges + verticalEdges, relative: hypot(frame.width, frame.height) / sqrt(2),
                                     coordinates: coordinates)
                : horizontal.resolve(edges: horizontalEdges, relative: frame.width, coordinates: coordinates)
            let ry = vertical?.resolve(edges: verticalEdges, relative: frame.height, coordinates: coordinates) ?? rx
            guard rx > 0, ry > 0 else { return BookPath() }
            return BookPath(ellipseIn: Rect2D(x: frame.minX + x - rx, y: frame.minY + y - ry, width: 2 * rx, height: 2 * ry), transform: nil)
        case let .polygon(vertices, rule):
            let points = vertices.map { Point2D(x: frame.minX + length($0.0, frame.width), y: frame.minY + length($0.1, frame.height)) }
            let path = BookPath()
            path.addLines(between: points)
            path.closeSubpath()
            return path.normalized(using: rule)
        case let .path(path):
            return EBookSVGClips.map(path, through: Affine2D(translationX: frame.minX, y: frame.minY))
        case let .shape(shape):
            return shape.path(in: frame, coordinates: coordinates)
        }
    }
}
