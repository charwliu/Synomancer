/**
 * @file Filters.swift
 * @brief 实现 SVG `<filter>` 元素子原语链的解析与校验。
 */

import Foundation
import GraphicsCore
@_spi(Parsing) @_spi(Values) import CSS

private let identityRGBA: [Double] = [1,0,0,0,0, 0,1,0,0,0, 0,0,1,0,0, 0,0,0,1,0]
private let transparentRGBA = [Double](repeating: 0, count: 20)
private let colorMatrixCoefficientLimit = Double(Float.greatestFiniteMagnitude) / 8
private let subregionKeys = ["x", "y", "width", "height"]
private let paintInputs: Set<String> = ["FillPaint", "StrokePaint"]
private let builtInInputs: Set<String> = ["SourceGraphic", "SourceAlpha", "BackgroundImage", "BackgroundAlpha",
                                         "FillPaint", "StrokePaint"]
private typealias FilterOperand = (index: Int, alpha: Bool)

extension SceneBuilder {
    // Compile all variants to a row-major matrix on straight RGBA.
    private func colorMatrix(_ attributes: [String: String]) throws -> [Double] {
        let rawType = attributes["type"] ?? "matrix"
        let type = ["saturate", "hueRotate", "luminanceToAlpha"].contains(rawType) ? rawType : "matrix"
        if type == "luminanceToAlpha" {
            return [0,0,0,0,0, 0,0,0,0,0, 0,0,0,0,0, 0.2125,0.7154,0.0721,0,0]
        }
        let count = type == "matrix" ? 20 : 1
        let values = try filterNumbers(attributes["values"], count: count)
        guard let value = values.first else { return identityRGBA }
        if type == "matrix" {
            guard values.count == count else { return identityRGBA }
            guard values.allSatisfy({ abs($0) <= colorMatrixCoefficientLimit }) else {
                throw SVGError.limitExceeded
            }
            return values
        }
        if type == "saturate" {
            // feColorMatrix accepts real coefficients in Filter Effects Level 1.
            // CSS saturate() has its own nonnegative argument grammar.
            guard abs(value) <= colorMatrixCoefficientLimit else { throw SVGError.limitExceeded }
            return colorRotation(scale: value, rotation: 0)
        }
        let angle = value.truncatingRemainder(dividingBy: 360) * .pi / 180
        return colorRotation(scale: cos(angle), rotation: sin(angle))
    }

    private func filterNumbers(_ raw: String?, count: Int) throws -> [Double] {
        // This limit describes the attribute's fixed arity, not the scene's
        // resource budget. A single extra number is enough to reject the list.
        do {
            let values = try svgNumbers(raw ?? "", limit: count + 1)
            return values.count <= count ? values : []
        } catch SVGError.invalidGeometry {
            return []
        } catch SVGError.limitExceeded {
            return []
        }
    }

    private func colorRotation(scale: Double, rotation: Double) -> [Double] {
        let weights = [0.213, 0.715, 0.072]
        let skew = [-0.213, -0.715, 0.928, 0.143, 0.140, -0.283, -0.787, 0.715, 0.072]
        let identity = identityRGBA
        var result = identity
        for row in 0..<3 {
            for column in 0..<3 {
                let i = row * 5 + column
                result[i] = weights[column] * (1 - scale) + identity[i] * scale + skew[row * 3 + column] * rotation
            }
        }
        return result
    }

    typealias FilterDefinition = (attributes: [String: String], children: [Int])

    enum FilterStage {
        case transparent
        case reference(Int)
        case functions(steps: [SVGFilter], padX: Double, padY: Double, options: SVGFilterOptions)
    }

    // Parse a balanced list before changing the command stream. URLs may
    // contain quoted parentheses and CSS arguments may contain nested calls.
    func filterStages(_ token: String?, user: Size2D, style: CSSComputedStyle) throws -> [FilterStage] {
        guard let token, token.lowercased() != "none" else { return [] }
        var rest = token[...].drop(while: CSSSyntax.isCSSWhitespace)
        var stages = [FilterStage]()
        var functions: [(String, String)] = []
        var count = 0
        var invalid = false
        func flushFunctions() throws {
            guard !functions.isEmpty else { return }
            defer { functions.removeAll(keepingCapacity: true) }
            var options = SVGFilterOptions()
            do {
                let chain = try cssFilters(functions, user: user, style: style, options: &options)
                options.cssFunctions = true
                options.sRGBSteps = Set(chain.steps.indices)
                stages.append(.functions(steps: chain.steps, padX: chain.padX, padY: chain.padY, options: options))
            } catch SVGError.invalidGeometry {
                invalid = true
            } catch CSSError.invalidEnvironment {
                invalid = true
            }
        }
        while !rest.isEmpty {
            guard count < 64 else { throw SVGError.limitExceeded }
            count += 1
            try gradients.charge()
            guard let open = rest.firstIndex(of: "(") else { return [] }
            let name = rest[..<open].lowercased()
            let body = rest[rest.index(after: open)...]
            guard let close = CSSSyntax.endOfFunction(body) else { return [] }
            if name == "url" {
                try flushFunctions()
                do {
                    if let id = try reference(String(rest[...close]), "filter") { stages.append(.reference(id)) }
                    else { invalid = true }
                } catch SVGError.missingResource {
                    // A dangling local IRI in SVG 1.1 is a null filter. Modern
                    // CSS filter lists still discard the entire invalid list.
                    if count == 1, document.nodes[0].svg11,
                       body[body.index(after: close)...].allSatisfy(CSSSyntax.isCSSWhitespace) {
                        return [.transparent]
                    }
                    invalid = true
                } catch SVGError.unsupported {
                    invalid = true
                }
            } else {
                functions.append((name, body[..<close].trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            rest = body[body.index(after: close)...].drop(while: CSSSyntax.isCSSWhitespace)
        }
        try flushFunctions()
        return invalid ? [] : stages
    }

    // CSS functions operate in sRGB and clamp between steps. Keep each
    // matrix separate even when two adjacent transforms are affine.
    private func cssFilters(_ functions: [(name: String, argument: String)], user: Size2D, style: CSSComputedStyle,
                    options: inout SVGFilterOptions) throws -> (steps: [SVGFilter], padX: Double, padY: Double) {
        var steps = [SVGFilter]()
        var padX = 0.0, padY = 0.0
        for (name, argument) in functions {
            if name == "blur" {
                guard !argument.contains("%"), argument.lowercased() != "auto" else { throw SVGError.invalidGeometry }
                let sigma = argument.isEmpty ? 0 : try svgLength(argument, basis: 0, viewport: user)
                guard sigma.isFinite, sigma >= 0 else { throw SVGError.invalidGeometry }
                if sigma > 0 {
                    padX += 3 * sigma
                    padY += 3 * sigma
                    steps.append(.blur(x: sigma, y: sigma))
                }
            } else if name == "drop-shadow" {
                let shadow = try dropShadow(argument, style, user)
                let sigma = shadow.sigma
                padX += 3 * sigma + abs(shadow.offset.x)
                padY += 3 * sigma + abs(shadow.offset.y)
                try appendShadow(offset: shadow.offset, sigma: Point2D(sigma, sigma), color: shadow.color,
                                 steps: &steps, options: &options)
            } else {
                steps.append(.colorMatrix(try adjustment(name, argument)))
            }
            guard steps.count <= 64 else { throw SVGError.limitExceeded }
        }
        return (steps, padX, padY)
    }

    // CSS and SVG share the same shadow operations. The caller sets the
    // interpolation space for the blur and the final source-over operation.
    private func appendShadow(offset: Point2D, sigma: Point2D, color: ColorValue,
                              steps: inout [SVGFilter], options: inout SVGFilterOptions) throws {
        guard color.space == .sRGB else { throw SVGError.unsupported("shadow color space") }
        // A leading zero offset aliases the input surface. Subsequent shadows
        // use the preceding result, including any earlier shadows.
        if steps.isEmpty { steps.append(.offset(.zero)) }
        let input = steps.count - 1
        if sigma != .zero { steps.append(.blur(x: sigma.x, y: sigma.y)) }
        if offset != .zero { steps.append(.offset(offset)) }
        // The tint is specified in sRGB. Discard input RGB and multiply only
        // its alpha, even when the surrounding operations use linearRGB.
        options.sRGBSteps.insert(steps.count)
        let c = color.channels
        steps.append(.colorMatrix([0,0,0,0,c[0], 0,0,0,0,c[1], 0,0,0,0,c[2], 0,0,0,c[3],0]))
        options.foregroundInputs.insert(steps.count)
        steps.append(.blend(input: input, mode: "normal"))
    }

    private func dropShadow(_ argument: String, _ style: CSSComputedStyle, _ user: Size2D) throws
        -> (offset: Point2D, sigma: Double, color: ColorValue) {
        var words = CSSSyntax.words(in: argument[...])[...]
        guard (2...4).contains(words.count) else { throw SVGError.invalidGeometry }
        let color: ColorValue
        if let first = try? style.paintColor(String(words[words.startIndex])) {
            color = first
            words = words.dropFirst()
        } else if let last = words.last, let value = try? style.paintColor(String(last)) {
            color = value
            words = words.dropLast()
        } else {
            color = try style.paintColor("currentColor")
        }
        guard (2...3).contains(words.count) else { throw SVGError.invalidGeometry }
        var em = 16.0
        if let size = style["font-size"]?.tokens, words.contains(where: { $0.lowercased().contains("em") }) {
            if let n = Double(size), n.isFinite, n >= 0 {
                em = n
            } else {
                let base = try FontRequest(descriptor: .init(families: ["serif"]), size: 16, style: .normal,
                                           language: nil, script: nil, features: FontFeatures([:]), orientation: .horizontal)
                let sizeStyle = CSSComputedStyle(values: ["font-size": (size, "")])
                let context = try CSSLengthContext(basis: 16, em: 16, rem: 16, ex: 8, ch: 8, viewport: user)
                em = try sizeStyle.font(parent: base, context: context).request.size
            }
        }
        let lengths = try words.map { word -> Double in
            if let n = Double(word), n.isFinite { return n }
            guard !word.contains("%"),
                  let value = CSSNumeric(String(word), allowsViewportUnits: true, allowsFontMetrics: false)
            else { throw SVGError.invalidGeometry }
            return try value.resolve(in: CSSLengthContext(basis: 0, em: em, rem: 16, ex: 0, ch: 0, viewport: user))
        }
        let sigma = lengths.count == 3 ? lengths[2] : 0
        guard sigma >= 0 else { throw SVGError.invalidGeometry }
        return (Point2D(lengths[0], lengths[1]), sigma, color)
    }

    private func adjustment(_ name: String, _ argument: String) throws -> [Double] {
        if name == "hue-rotate" {
            guard let angle = CSSSyntax.gradientAngle(argument.isEmpty ? "0" : argument) else {
                throw SVGError.invalidGeometry
            }
            return colorRotation(scale: cos(angle), rotation: sin(angle))
        }
        guard let amount = CSSNumeric.numberOrPercentage(argument.isEmpty ? "1" : argument, nonnegative: true),
              amount >= 0, Float(amount).isFinite else { throw SVGError.invalidGeometry }
        let fraction = min(1, amount)
        var matrix = identityRGBA
        switch name {
        case "saturate": return colorRotation(scale: amount, rotation: 0)
        case "opacity": matrix[18] = fraction
        case "brightness", "contrast", "invert":
            let scale = name == "invert" ? 1 - 2 * fraction : amount
            let bias = name == "brightness" ? 0 : (1 - scale) / 2
            for row in 0..<3 {
                matrix[row * 6] = scale
                matrix[row * 5 + 4] = bias
            }
        case "grayscale", "sepia":
            let target = name == "grayscale"
                ? Array(repeating: [0.2126, 0.7152, 0.0722], count: 3)
                : [[0.393, 0.769, 0.189], [0.349, 0.686, 0.168], [0.272, 0.534, 0.131]]
            for row in 0..<3 {
                for column in 0..<3 {
                    let i = 5 * row + column
                    matrix[i] += (target[row][column] - matrix[i]) * fraction
                }
            }
        default: throw SVGError.invalidGeometry
        }
        return matrix
    }

    /// Image placement and tile periods use the declared rectangle before clipping.
    private func primitiveArea(_ a: [String: String], _ space: EffectSpace,
                               _ size: Size2D, _ map: Affine2D, fallback: Rect2D) throws -> Rect2D {
        func value(_ key: String, _ basis: Double, _ scale: Double, _ offset: Double, _ fallback: Double) throws -> Double {
            guard let length = try space.optionalLength(a[key], basis: basis) else { return fallback }
            let result = length * scale + offset
            guard result.isFinite else { throw SVGError.limitExceeded }
            return result
        }
        let x = try value("x", size.width, map.a, map.tx, fallback.origin.x)
        let y = try value("y", size.height, map.d, map.ty, fallback.origin.y)
        let w = try value("width", size.width, map.a, 0, fallback.size.width)
        let h = try value("height", size.height, map.d, 0, fallback.size.height)
        if w <= 0 || h <= 0 { return .init(origin: .init(x, y), size: .init(width: 0, height: 0)) }
        guard (x + w).isFinite, (y + h).isFinite else { throw SVGError.limitExceeded }
        return .init(origin: .init(x, y), size: .init(width: w, height: h))
    }

    func intersection(_ rect: Rect2D, _ region: Rect2D) -> Rect2D {
        let x = rect.origin.x, y = rect.origin.y, w = rect.size.width, h = rect.size.height
        let left = max(x, region.origin.x), top = max(y, region.origin.y)
        let right = min(x + w, region.origin.x + region.size.width)
        let bottom = min(y + h, region.origin.y + region.size.height)
        guard right > left, bottom > top else { return .init(origin: region.origin, size: .init(width: 0, height: 0)) }
        return .init(origin: .init(left, top), size: .init(width: right - left, height: bottom - top))
    }

    private func componentTransfer(_ id: Int) throws -> [SVGChannelFunction] {
        let channels = ["feFuncR", "feFuncG", "feFuncB", "feFuncA"]
        var functions = [SVGChannelFunction](repeating: .identity, count: 4)
        var seen = Set<Int>()
        var remaining = 1000 // Combined table entries, including all four channels.
        for child in document.nodes[id].children.reversed() {
            try gradients.charge()
            let node = document.nodes[child], a = node.attributes
            guard let i = channels.firstIndex(of: node.name), seen.insert(i).inserted else { continue }
            func number(_ key: String, _ fallback: Double) throws -> Double {
                guard let token = a[key] else { return fallback }
                do {
                    let values = try svgNumbers(token, limit: 2)
                    guard values.count == 1, Float(values[0]).isFinite else { return fallback }
                    return values[0]
                } catch is SVGError { return fallback }
            }
            switch a["type"] {
            case "linear":
                functions[i] = try .linear(number("slope", 1), number("intercept", 0))
            case "gamma":
                functions[i] = try .gamma(number("amplitude", 1), number("exponent", 1), number("offset", 0))
            case "table", "discrete":
                let values: [Double]
                do {
                    values = try svgNumbers(a["tableValues"] ?? "", limit: remaining)
                } catch SVGError.invalidGeometry { continue }
                guard !values.isEmpty else { continue }
                guard values.allSatisfy({ abs($0) <= Double(Float.greatestFiniteMagnitude) / 2 }) else {
                    throw SVGError.invalidGeometry
                }
                remaining -= values.count
                functions[i] = .table(values, discrete: a["type"] == "discrete")
            default: break
            }
        }
        return functions
    }

    private func transferKeepsZeroAlpha(_ function: SVGChannelFunction) -> Bool {
        switch function {
        case .identity: return true
        case .linear(_, let intercept): return intercept <= 0
        case .table(let values, _): return (values.first ?? 0) <= 0
        case .gamma(let amplitude, let exponent, let offset):
            // Metal stores the exponent as Float. Zero and negative exponents
            // can produce opacity at a transparent pixel.
            return (amplitude == 0 || Float(exponent) > 0) && offset <= 0
        }
    }

    private func appendFilterCopy(_ input: FilterOperand, area: Rect2D?, inputCrop: Rect2D? = nil,
                                  steps: inout [SVGFilter], options: inout SVGFilterOptions) {
        if !input.alpha && area == nil {
            options.references[steps.count] = input.index
            steps.append(.offset(.zero))
        } else {
            options.composites[steps.count] = SVGComposite(source: input.index, sourceAlpha: input.alpha,
                backdropAlpha: false, area: area, operation: .arithmetic, coefficients: .init(0, 1, 0, 0),
                inputCrop: inputCrop)
            steps.append(.blend(input: input.index, mode: "arithmetic"))
        }
    }

    private func appendMerge(_ inputs: [FilterOperand], area: Rect2D?,
                             steps: inout [SVGFilter], options: inout SVGFilterOptions) {
        guard var back = inputs.first else {
            steps.append(.colorMatrix([Double](repeating: 0, count: 20)))
            return
        }
        if inputs.count == 1 {
            appendFilterCopy(back, area: area, steps: &steps, options: &options)
            return
        }
        for i in 1..<inputs.count {
            let front = inputs[i]
            options.composites[steps.count] = SVGComposite(source: front.index, sourceAlpha: front.alpha,
                backdropAlpha: back.alpha, area: i == inputs.count - 1 ? area : nil,
                operation: .over, coefficients: .zero)
            steps.append(.blend(input: back.index, mode: "over"))
            back = (steps.count - 1, false)
        }
    }

    private func compositeParameters(_ a: [String: String]) throws -> (SVGCompositeOperator, SIMD4<Double>) {
        let operation = SVGCompositeOperator(rawValue: a["operator"] ?? "") ?? .over
        var k = SIMD4<Double>.zero
        if operation == .arithmetic {
            for i in 0..<4 {
                guard let raw = a["k\(i + 1)"] else { continue }
                // Permit signed coefficients outside [0,1]. Leave room for
                // all four terms in the Metal float accumulator.
                guard let n = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                      abs(n) <= Double(Float.greatestFiniteMagnitude) / 8 else { throw SVGError.invalidGeometry }
                k[i] = n
            }
        }
        return (operation, k)
    }

    private func compositeInheritedCrop(_ operation: SVGCompositeOperator, coefficients: SIMD4<Double>,
                                        source: Rect2D?, backdrop: Rect2D?) throws -> Rect2D? {
        switch operation {
        case .in:
            return source ?? backdrop
        case .out:
            return source
        case .atop:
            return backdrop
        case .over, .xor:
            break
        case .arithmetic:
            // A constant can generate coverage outside both input crops.
            guard coefficients.w == 0 else { return nil }
            // The product term vanishes outside either input. Each linear
            // term instead needs the corresponding input's crop.
            if coefficients.y == 0, coefficients.z == 0 { return source ?? backdrop }
            if coefficients.z == 0 { return source }
            if coefficients.y == 0 { return backdrop }
        }
        guard let source, let backdrop else { return nil }
        return try source.union(backdrop)
    }

    private func primitiveOffset(_ a: [String: String], map: Affine2D, fallback: Double) throws -> Point2D {
        // dx/dy here are numbers, not CSS lengths. Invalid units leave the
        // corresponding axis at its primitive-specific initial value.
        func axis(_ key: String, _ scale: Double) throws -> Double {
            let raw = a[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let value = (Double(raw) ?? fallback) * scale
            guard value.isFinite else { throw SVGError.invalidGeometry }
            return value
        }
        return try Point2D(axis("dx", map.a), axis("dy", map.d))
    }

    private func deviation(_ raw: String?, map: Affine2D, fallback: Double) throws -> Point2D {
        let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let values = text.isEmpty ? [fallback] : try filterNumbers(text, count: 2)
        guard let x = values.first, let y = values.last, x >= 0, y >= 0 else { return .zero }
        guard (x * map.a).isFinite, (y * map.d).isFinite else { throw SVGError.limitExceeded }
        return Point2D(x * map.a, y * map.d)
    }

    /// A standalone blur of a paint input samples the paint beyond its output
    /// crop. Keep enough of that paint for the finite Gaussian kernel.
    func paintBlurSurface(_ filter: FilterDefinition, space: EffectSpace, region: Rect2D) throws -> Rect2D? {
        // SVG 1.1 clips both sides of a primitive. Route even a single
        // paint blur through the subregion-aware input below.
        guard !document.nodes[0].svg11, filter.children.count == 1,
              let child = filter.children.first else { return nil }
        let node = document.nodes[child]
        guard node.name == "feGaussianBlur", let input = node.attributes["in"], paintInputs.contains(input) else { return nil }
        let (_, map) = try space.units(filter.attributes["primitiveUnits"] == "objectBoundingBox"
                                      ? "objectBoundingBox" : "userSpaceOnUse")
        let sigma = try deviation(node.attributes["stdDeviation"], map: map, fallback: 0)
        guard sigma != .zero else { return nil }
        return try paintSamplingRegion(region, sigma: sigma)
    }

    private func paintSamplingRegion(_ region: Rect2D, sigma: Point2D) throws -> Rect2D {
        // The extra units cover the kernel's pixel rounding and edge coverage.
        let padX = sigma.x > 0 ? (3 * sigma.x).rounded(.up) + 2 : 0
        let padY = sigma.y > 0 ? (3 * sigma.y).rounded(.up) + 2 : 0
        let size = try Size2D(width: region.size.width + 2 * padX, height: region.size.height + 2 * padY).checked()
        return Rect2D(origin: region.origin - Point2D(padX, padY), size: size)
    }

    private func floodColor(_ style: CSSComputedStyle) throws -> ColorValue {
        try style.paintColor(style["flood-color"]?.tokens ?? "black")
            .scaledAlpha(style.opacity("flood-opacity"))
    }

    // Resolve template attributes independently from the primitive list. Local
    // primitives replace the inherited list as a unit.
    func filterDefinition(_ id: Int) throws -> FilterDefinition {
        var lineage: [Int] = []
        var indices: [Int: Int] = [:]
        var current = id
        while true {
            try gradients.charge()
            if let start = indices[current] {
                // The entry's outgoing link is part of the cycle. Keep the
                // entry's own definition and the noncyclic prefix.
                lineage.removeSubrange((start + 1)..<lineage.count)
                break
            }
            indices[current] = lineage.count
            lineage.append(current)
            guard let href = document.nodes[current].href else { break }
            guard href.hasPrefix("#") else { throw SVGError.forbiddenResource }
            guard let target = document.ids[String(href.dropFirst())],
                  document.nodes[target].name == "filter" else { break }
            current = target
        }

        let keys = ["x", "y", "width", "height", "filterUnits", "primitiveUnits"]
        var attributes: [String: String] = [:]
        var children: [Int] = []
        for member in lineage {
            let node = document.nodes[member]
            for key in keys where attributes[key] == nil {
                attributes[key] = node.attributes[key]
            }
            if children.isEmpty {
                for child in node.children {
                    try gradients.charge()
                    if !["title", "desc", "metadata"].contains(document.nodes[child].name) {
                        children.append(child)
                    }
                }
            }
        }
        return (attributes, children)
    }

    /**
     * @brief 解析 `<filter>` 节点下的滤镜原语序列并转换为场景 `SVGFilter` 步骤列表。
     *
     * 当前支持 `feImage`、`feGaussianBlur`、`feOffset`、`feColorMatrix`、`feFlood`、`feDropShadow`、
     * `feBlend`、`feMerge`、`feMorphology`、`feComponentTransfer`、`feConvolveMatrix` 与 `feComposite`，限制原语数量不超过 64 个，按当前段已有结果校验 `in`/`result`。
     *
     * @param filter 解析后的滤镜模板属性及原语索引。
     * @param space 用于解析 `primitiveUnits` 与几何参数的当前效果坐标空间。
     * @param region 滤镜在用户空间的裁剪区域。
     * @param surfaceRegion 在用户空间为滤镜输入分配的离屏范围。通常等于裁剪区域。
     * @param remaining 整条滤镜链剩余的原语预算。
     * @param world 当前用户空间到输出空间的变换。
     * @return 可替代源图的绘制命令与按执行顺序排列的滤镜步骤列表。
     * @throws 当存在不支持的滤镜属性/原语、非法数值或超出原语数量与预算上限时抛出错误。
     */
    func primitives(_ filter: FilterDefinition, _ space: EffectSpace,
                    region: Rect2D, surfaceRegion: Rect2D, world: Affine2D, remaining: inout Int,
                    customInput: (String, Rect2D) throws -> [SVGCommand]) throws
        -> (source: [SVGCommand]?, steps: [SVGFilter], options: SVGFilterOptions) {
        let (size, map) = try space.units(filter.attributes["primitiveUnits"] == "objectBoundingBox"
                                          ? "objectBoundingBox" : "userSpaceOnUse")
        var results: [String: Int] = [:]
        var steps: [SVGFilter] = []
        var options = SVGFilterOptions()
        var imageSource: [SVGCommand]?
        var outputCropRegions: [Int: Rect2D] = [:]
        var flood: (area: Rect2D, color: ColorValue)?
        var standard: [String: Int] = [:]
        var alphaSurfaces: [Int: Int] = [:]
        let inputless: Set<String> = ["feFlood", "feImage", "feTurbulence"]
        let multipleInputs: Set<String> = ["feBlend", "feComposite", "feDisplacementMap", "feMerge"]
        let alignsTileOffsets = filter.children.contains { document.nodes[$0].name == "feTile" }
        var areas: [Int: Rect2D] = [:]
        var croppedResults: Set<Int> = []
        var hasIsolatedPaintBlur = false
        func inputArea(_ name: String?, _ previous: Int) -> Rect2D {
            guard let name else { return areas[previous] ?? region }
            if builtInInputs.contains(name) { return region }
            return areas[results[name] ?? previous] ?? region
        }
        // Retain a source alias for operations that can read the original input.
        var previousPrimitive = false
        let keepSource = try filter.children.contains { child in
            try gradients.charge()
            let node = document.nodes[child]
            if ["title", "desc", "metadata"].contains(node.name) { return false }
            let first = !previousPrimitive
            previousPrimitive = true
            if inputless.contains(node.name) { return false }
            if node.attributes["in"] == "SourceAlpha" ||
                (!first && node.attributes["in"] == "SourceGraphic") { return true }
            if node.name == "feBlend" || node.name == "feDisplacementMap" {
                return first || ["SourceGraphic", "SourceAlpha"].contains(node.attributes["in2"] ?? "")
            }
            return node.name == "feComposite" || node.name == "feMerge"
        }
        if keepSource {
            options.retainsSourceGraphic = true
            steps.append(.offset(.zero))
            standard["SourceGraphic"] = 0
            croppedResults.insert(0)
        }
        func chargePass() throws {
            guard remaining > 0 else { throw SVGError.limitExceeded }
            remaining -= 1
        }
        func storeInput(_ commands: [SVGCommand]) -> Int {
            let slot = steps.count
            let instance = key("filter-input")
            table[instance] = commands
            options.inputDefinitions[slot] = instance
            steps.append(.offset(.zero))
            return slot
        }
        func resolve(_ name: String?, previous: Int) throws -> FilterOperand {
            guard let name else { return (previous, false) }
            let alpha = name == "SourceAlpha" || name == "BackgroundAlpha"
            let key = name == "SourceAlpha" ? "SourceGraphic" : name == "BackgroundAlpha" ? "BackgroundImage" : name
            if let slot = standard[key] { return (slot, alpha) }
            if key == "SourceGraphic" { return (-1, alpha) }
            guard builtInInputs.contains(key) else {
                // Forward and unresolved names use the primitive's implicit input.
                return (results[key] ?? previous, false)
            }
            try chargePass()
            let slot = storeInput(try customInput(key, surfaceRegion))
            standard[key] = slot
            croppedResults.insert(slot)
            return (slot, alpha)
        }
        func materialize(_ value: FilterOperand) throws -> Int {
            guard value.alpha else { return value.index }
            if let slot = alphaSurfaces[value.index] { return slot }
            guard value.index >= 0 else { throw SVGError.invalidDocument }
            try chargePass()
            let slot = steps.count
            options.composites[slot] = .init(source: value.index, sourceAlpha: true, backdropAlpha: false,
                                            area: nil, operation: .arithmetic, coefficients: .init(0, 1, 0, 0))
            steps.append(.blend(input: value.index, mode: "arithmetic"))
            alphaSurfaces[value.index] = slot
            return slot
        }
        func select(_ slot: Int) throws {
            if slot == steps.count - 1 { return }
            guard slot >= 0 else { throw SVGError.invalidDocument }
            options.references[steps.count] = slot
            steps.append(.offset(.zero))
        }
        func containsCrop(_ input: Rect2D, within region: Rect2D) -> Bool {
            let origin = input.origin, size = input.size
            return origin.x >= region.origin.x && origin.y >= region.origin.y &&
                origin.x + size.width <= region.origin.x + region.size.width &&
                origin.y + size.height <= region.origin.y + region.size.height
        }
        func inheritedOutputCrop(at index: Int, within region: Rect2D? = nil) -> Rect2D? {
            var source = index
            while source > 0, outputCropRegions[source] == nil, options.inputDefinitions[source] == nil {
                switch steps[source] {
                case .offset(.zero), .blur(0, 0):
                    source = options.references[source] ?? source - 1
                default:
                    return nil
                }
            }
            guard let input = outputCropRegions[source] else { return nil }
            if let region, !containsCrop(input, within: region) { return nil }
            return input
        }
        func filterCopyCrop(_ input: Rect2D?, within visible: Rect2D, needsClip: Bool)
            -> (area: Rect2D?, inputCrop: Rect2D?, output: Rect2D?) {
            if let input, containsCrop(input, within: visible) {
                return (nil, nil, input)
            }
            guard needsClip else { return (nil, nil, nil) }
            let area = input.map { intersection($0, visible) } ?? visible
            // The rasterizer measures this intersection against the coverage
            // already present in the copied input.
            return (area, input, area)
        }
        func saveResult(_ name: String?, area: Rect2D) throws {
            // Untouched results and standard inputs already default to the filter region.
            if area != region { areas[steps.count - 1] = area }
            if let name {
                guard !name.isEmpty, !builtInInputs.contains(name) else {
                    throw SVGError.unsupported("filter result")
                }
                results[name] = steps.count - 1
            }
        }
        for child in filter.children {
            try gradients.charge()
            let node = document.nodes[child], a = node.attributes
            if ["title", "desc", "metadata"].contains(node.name) { continue }
            // Charge before folding floods or offsets. A retained input is
            // an alias, not another SVG primitive.
            guard remaining > 0 else { throw SVGError.limitExceeded }
            remaining -= 1
            let previous = steps.count - 1
            let input = inputArea(a["in"], previous)
            let hasArea = subregionKeys.contains { a[$0] != nil }
            var defaults = region
            if !areas.isEmpty, alignsTileOffsets || hasIsolatedPaintBlur || node.name == "feGaussianBlur" || node.name == "feDisplacementMap" {
                switch node.name {
                case "feTile", "feImage", "feFlood", "feTurbulence":
                    defaults = region
                case "feBlend", "feComposite", "feDisplacementMap":
                    defaults = try input.union(inputArea(a["in2"], previous))
                case "feMerge":
                    let inputs = try document.nodes[child].children.compactMap { id -> Rect2D? in
                        try gradients.charge()
                        let mergeNode = document.nodes[id]
                        guard mergeNode.name == "feMergeNode" else { return nil }
                        return inputArea(mergeNode.attributes["in"], previous)
                    }
                    defaults = try inputs.dropFirst().reduce(inputs.first ?? region) { try $0.union($1) }
                default:
                    defaults = input
                }
            }
            let declaredArea = hasArea ? try primitiveArea(a, space, size, map, fallback: defaults) : defaults
            let visible = declaredArea == region ? region : intersection(declaredArea, region)
            let needsClip = hasArea || visible != region
            if needsClip && (visible.size.width == 0 || visible.size.height == 0) {
                steps.append(.colorMatrix(transparentRGBA))
                croppedResults.insert(steps.count - 1)
                try saveResult(a["result"], area: declaredArea)
                continue
            }
            let sigma = node.name == "feGaussianBlur" ? try deviation(a["stdDeviation"], map: map, fallback: 0) : .zero
            let isolatedPaint = surfaceRegion == region && sigma != .zero
                ? a["in"].flatMap { paintInputs.contains($0) ? $0 : nil } : nil
            if isolatedPaint == nil, !inputless.contains(node.name), !multipleInputs.contains(node.name) {
                let source = try resolve(a["in"], previous: previous)
                try select(materialize(source))
            }
            let isLighting = node.name == "feDiffuseLighting" || node.name == "feSpecularLighting"
            let start = steps.count
            var encoded = false
            var cropped = false
            var keepsZeroAlpha = false
            if isLighting || ["feColorMatrix", "feConvolveMatrix", "feTurbulence", "feMerge", "feMorphology", "feComponentTransfer", "feBlend", "feComposite", "feGaussianBlur", "feDropShadow", "feDisplacementMap"].contains(node.name) {
                let style = try gradients.style(child)
                switch style["color-interpolation-filters"]?.tokens.lowercased() ?? "linearrgb" {
                case "srgb": encoded = true
                case "linearrgb", "auto": break
                default: throw SVGError.unsupported("color-interpolation-filters")
                }
            }
            switch node.name {
            case "feImage":
                let placement = Affine2D(a: map.a, b: 0, c: 0, d: map.d, tx: declaredArea.origin.x, ty: declaredArea.origin.y)
                let image = try filterImage(child, target: declaredArea, visible: visible, user: size,
                                            mapping: placement, world: world)
                if steps.isEmpty {
                    imageSource = image.commands
                    steps.append(.offset(.zero))
                } else {
                    _ = storeInput(image.commands)
                }
                if let clip = image.clip { options.inputCropRegions[start] = clip }
                else { options.inputsWithDeferredCrop.insert(start) }
                outputCropRegions[start] = visible
            case "feDiffuseLighting", "feSpecularLighting":
                let area = needsClip ? visible : nil
                if let lighting = try lighting(child, map: map, area: area) {
                    outputCropRegions[start] = area
                    options.lighting[start] = lighting
                    steps.append(.colorMatrix(identityRGBA))
                } else {
                    steps.append(.colorMatrix(transparentRGBA))
                }
            case "feFlood":
                let color = try floodColor(gradients.style(child))
                let area = visible
                outputCropRegions[start] = area
                cropped = true
                if steps.isEmpty {
                    flood = (area, color)
                    // The replacement path already ends at the visible subregion.
                    options.inputsWithDeferredCrop.insert(start)
                    // Keep the result index available to a subsequent feBlend.
                    steps.append(.offset(.zero))
                } else {
                    // A constant matrix overwrites every pixel including transparent
                    // source pixels, while preserving earlier named results.
                    guard color.space == .sRGB else { throw SVGError.unsupported("flood color space") }
                    options.floodAreas[steps.count] = area
                    var matrix = [Double](repeating: 0, count: 20)
                    for i in 0..<4 { matrix[5 * i + 4] = color.channels[i] }
                    steps.append(.colorMatrix(matrix))
                }
            case "feMorphology":
                let radius = try deviation(a["radius"], map: map, fallback: 0)
                let dilate = a["operator"] == "dilate"
                options.morphologyDilates[start] = dilate
                steps.append(.blur(x: radius.x, y: radius.y))
                if radius == .zero {
                    keepsZeroAlpha = true
                } else if !dilate, let inputCrop = inheritedOutputCrop(at: start - 1, within: visible) {
                    // Erosion includes the center sample and cannot extend
                    // outside the input's coverage, but can change its edge.
                    outputCropRegions[start] = inputCrop
                    cropped = true
                }
            case "feGaussianBlur":
                guard (a["edgeMode"] ?? "none") == "none" else { throw SVGError.unsupported("edgeMode") }
                let blur = SVGFilter.blur(x: sigma.x, y: sigma.y)
                if let isolatedPaint {
                    let sample = try paintSamplingRegion(visible, sigma: sigma)
                    try chargePass()
                    try reserve(sample, in: world, copies: 2)
                    var paintOptions = SVGFilterOptions()
                    if encoded { paintOptions.sRGBSteps.insert(0) }
                    let layer = SVGGroup(opacity: 1, clip: nil, mask: nil, maskMode: .alpha,
                                         filterOptions: paintOptions, filters: [blur], region: sample)
                    // SVG 1.1 §15.7.3 clips the paint before convolution.
                    // Keep transparent padding and crop the result separately.
                    let commands = try customInput(isolatedPaint, document.nodes[0].svg11 ? visible : sample)
                    let slot = storeInput([.beginGroup(layer)] + commands + [.endGroup])
                    options.inputsWithDeferredCrop.insert(slot)
                    hasIsolatedPaintBlur = true
                } else {
                    steps.append(blur)
                }
                keepsZeroAlpha = sigma == .zero && hasArea
                if sigma != .zero, needsClip || surfaceRegion != region || isolatedPaint != nil,
                          let result = steps.indices.last {
                    try chargePass()
                    outputCropRegions[steps.count] = visible
                    options.composites[steps.count] = SVGComposite(source: result, sourceAlpha: false,
                        backdropAlpha: false, area: visible, operation: .arithmetic, coefficients: .init(0, 1, 0, 0))
                    steps.append(.blend(input: result, mode: "arithmetic"))
                    cropped = true
                }
            case "feOffset":
                if alignsTileOffsets { options.pixelAlignedOffsets.insert(start) }
                let offset = try primitiveOffset(a, map: map, fallback: 0)
                if offset == .zero { options.authoredZeroOffsets.insert(start) }
                steps.append(.offset(offset))
                // An implicit zero offset remains eligible for flood folding.
                keepsZeroAlpha = offset == .zero && needsClip
            case "feDropShadow":
                let offset = try primitiveOffset(a, map: map, fallback: 2)
                let sigma = try deviation(a["stdDeviation"], map: map, fallback: 2)
                let color = try floodColor(gradients.style(child))
                try appendShadow(offset: offset, sigma: sigma, color: color, steps: &steps, options: &options)
                // One primitive was already charged. Count its expanded passes
                // against the same limit as adjacent URL and CSS stages.
                let extra = steps.count - start - 1
                guard remaining >= extra else { throw SVGError.limitExceeded }
                remaining -= extra
                // A stationary, sharp shadow or a transparent tint cannot extend the input.
                keepsZeroAlpha = (offset == .zero && sigma == .zero) || color.channels[3] == 0
            case "feTile":
                if input != region || visible != region {
                    outputCropRegions[start] = visible
                    options.tiles[start] = SVGTile(input: input, output: visible)
                    steps.append(.colorMatrix(identityRGBA))
                } else {
                    steps.append(.offset(.zero))
                }
            case "feTurbulence":
                if let info = try turbulence(a, map: map, tile: declaredArea, visible: visible) {
                    outputCropRegions[start] = visible
                    options.turbulence[start] = info
                    steps.append(.colorMatrix(identityRGBA))
                } else {
                    steps.append(.colorMatrix(transparentRGBA))
                }
            case "feConvolveMatrix":
                let area = needsClip ? visible : nil
                var info = try convolution(a, map: map, area: area)
                // An invalid kernel passes through. A single unit tap or
                // preserveAlpha leaves the center pixel's alpha unchanged.
                let keepsCoverage = info.map {
                    $0.preserveAlpha || ($0.order == .init(1, 1) && $0.weights == [1] && $0.bias == 0)
                } ?? true
                if keepsCoverage, let inputCrop = inheritedOutputCrop(at: start - 1, within: visible) {
                    outputCropRegions[start] = inputCrop
                    info?.area = nil
                } else if let area {
                    outputCropRegions[start] = area
                    if info == nil {
                        info = .init(order: .init(1, 1), target: .zero, weights: [1], bias: 0,
                                     edge: .duplicate, preserveAlpha: false, unitLength: nil, area: area)
                    }
                }
                if let info {
                    options.convolutions[start] = info
                    steps.append(.colorMatrix(identityRGBA))
                } else {
                    steps.append(.offset(.zero))
                }
            case "feComponentTransfer":
                let functions = try componentTransfer(child)
                options.transfers[start] = functions
                steps.append(.colorMatrix(identityRGBA))
                keepsZeroAlpha = transferKeepsZeroAlpha(functions[3])
            case "feColorMatrix":
                let matrix = try colorMatrix(a)
                steps.append(.colorMatrix(matrix))
                // Both backends read transparent input as straight RGBA zero.
                keepsZeroAlpha = matrix[19] <= 0
            case "feDisplacementMap":
                let source = try resolve(a["in"], previous: previous)
                let value = try filterNumbers(a["scale"], count: 1).first ?? 0
                let scale = SIMD2(map.a, map.d) * value
                guard scale.x.isFinite, scale.y.isFinite else { throw SVGError.invalidGeometry }
                if scale == .zero {
                    let clip = filterCopyCrop(inheritedOutputCrop(at: source.index), within: visible, needsClip: needsClip)
                    outputCropRegions[steps.count] = clip.output
                    appendFilterCopy(source, area: clip.area, inputCrop: clip.inputCrop, steps: &steps, options: &options)
                } else {
                    let control = try resolve(a["in2"], previous: previous)
                    let channels = ["R", "G", "B", "A"]
                    let x = a["xChannelSelector"].flatMap { channels.firstIndex(of: $0) } ?? 3
                    let y = a["yChannelSelector"].flatMap { channels.firstIndex(of: $0) } ?? 3
                    let slot = steps.count
                    options.displacements[slot] = SVGDisplacement(source: source.index, sourceAlpha: source.alpha,
                        mapAlpha: control.alpha, scale: scale, channels: .init(x, y), area: visible)
                    outputCropRegions[slot] = visible
                    steps.append(.blend(input: control.index, mode: "displacement"))
                }
            case "feMerge":
                var operands: [FilterOperand] = []
                for id in node.children {
                    try gradients.charge()
                    let mergeNode = document.nodes[id]
                    if ["title", "desc", "metadata"].contains(mergeNode.name) { continue }
                    guard mergeNode.name == "feMergeNode" else { throw SVGError.unsupported("merge child") }
                    if !operands.isEmpty { try chargePass() }
                    operands.append(try resolve(mergeNode.attributes["in"], previous: previous))
                }
                if operands.count == 1, let input = operands.first, let inputCrop = inheritedOutputCrop(at: input.index) {
                    let clip = filterCopyCrop(inputCrop, within: visible, needsClip: needsClip)
                    outputCropRegions[steps.count] = clip.output
                    appendFilterCopy(input, area: clip.area, inputCrop: clip.inputCrop, steps: &steps, options: &options)
                    cropped = clip.output != nil
                    break
                }
                let inputsCropped = operands.allSatisfy { croppedResults.contains($0.index) }
                var inheritedCrop: Rect2D?
                for operand in operands {
                    guard let crop = inheritedOutputCrop(at: operand.index, within: visible) else {
                        inheritedCrop = nil
                        break
                    }
                    inheritedCrop = try inheritedCrop.map { try $0.union(crop) } ?? crop
                }
                // A merge rectangle that contains the cropped inputs adds no
                // coverage of its own. Applying it would darken a shared edge.
                let redundantCrop = inheritedCrop != nil || (hasIsolatedPaintBlur && inputsCropped
                    && intersection(defaults, visible) == intersection(defaults, region))
                let needsOutputCrop = needsClip && !redundantCrop
                let area = needsOutputCrop ? visible : nil
                appendMerge(operands, area: area, steps: &steps, options: &options)
                if !operands.isEmpty {
                    outputCropRegions[steps.count - 1] = area ?? inheritedCrop
                }
                cropped = inheritedCrop != nil || inputsCropped || needsOutputCrop
            case "feComposite":
                let source = try resolve(a["in"], previous: previous)
                let backdrop = try resolve(a["in2"], previous: previous)
                let (operation, coefficients) = try compositeParameters(a)
                let copiedInput: Int?
                switch (operation, coefficients.x, coefficients.y, coefficients.z, coefficients.w) {
                case (.arithmetic, 0, let weight, 0, 0) where weight > 0: copiedInput = source.index
                case (.arithmetic, 0, 0, let weight, 0) where weight > 0: copiedInput = backdrop.index
                default: copiedInput = nil
                }
                let clip: (area: Rect2D?, inputCrop: Rect2D?, output: Rect2D?)
                if let copiedInput {
                    clip = filterCopyCrop(inheritedOutputCrop(at: copiedInput), within: visible, needsClip: needsClip)
                } else {
                    let inheritedCrop = try compositeInheritedCrop(operation, coefficients: coefficients,
                        source: inheritedOutputCrop(at: source.index, within: visible),
                        backdrop: inheritedOutputCrop(at: backdrop.index, within: visible))
                    let area = needsClip && inheritedCrop == nil ? visible : nil
                    clip = (area, nil, area ?? inheritedCrop)
                }
                options.composites[steps.count] = SVGComposite(source: source.index, sourceAlpha: source.alpha,
                    backdropAlpha: backdrop.alpha, area: clip.area, operation: operation, coefficients: coefficients,
                    inputCrop: clip.inputCrop)
                outputCropRegions[steps.count] = clip.output
                steps.append(.blend(input: backdrop.index, mode: operation.rawValue))
                cropped = clip.area == nil && clip.output != nil
            case "feBlend":
                let mode = a["mode"] ?? "normal"
                guard ["normal", "multiply", "screen", "darken", "lighten", "color-burn", "hue"].contains(mode)
                else { throw SVGError.unsupported("blend") }
                let source = try resolve(a["in"], previous: previous)
                let sourceIndex = try materialize(source)
                let backdrop = try resolve(a["in2"], previous: previous)
                let backdropIndex = try materialize(backdrop)
                try select(sourceIndex)
                // The blend mode changes RGB. Alpha remains bounded by both inputs together.
                if let sourceCrop = inheritedOutputCrop(at: source.index, within: visible),
                   let backdropCrop = inheritedOutputCrop(at: backdrop.index, within: visible) {
                    outputCropRegions[steps.count] = try sourceCrop.union(backdropCrop)
                    cropped = true
                }
                steps.append(.blend(input: backdropIndex, mode: mode))
            default: throw SVGError.unsupported(node.name)
            }
            if encoded { options.sRGBSteps.formUnion(start..<steps.count) }
            // A pointwise operation or a stationary pass can reuse coverage
            // when transparent input stays transparent.
            let copyClip = keepsZeroAlpha
                ? filterCopyCrop(inheritedOutputCrop(at: start - 1), within: visible, needsClip: needsClip) : nil
            if let copyClip, copyClip.area == nil, let output = copyClip.output {
                outputCropRegions[steps.count - 1] = output
                cropped = true
            }
            if needsClip, !cropped,
               keepsZeroAlpha || ["feOffset", "feMorphology", "feColorMatrix", "feComponentTransfer", "feBlend", "feDropShadow"].contains(node.name),
               let result = steps.indices.last {
                try chargePass()
                let area = copyClip?.area ?? visible
                outputCropRegions[steps.count] = area
                options.composites[steps.count] = SVGComposite(source: result, sourceAlpha: false,
                    backdropAlpha: false, area: area, operation: .arithmetic, coefficients: .init(0, 1, 0, 0),
                    inputCrop: copyClip?.inputCrop)
                options.sRGBSteps.insert(steps.count)
                steps.append(.blend(input: result, mode: "arithmetic"))
                cropped = true
            }
            if cropped { croppedResults.insert(steps.count - 1) }
            try saveResult(a["result"], area: declaredArea)
        }
        if let last = steps.indices.last {
            options.outputIsCropped = inheritedOutputCrop(at: last) != nil || (hasIsolatedPaintBlur && croppedResults.contains(last))
        }
        // Pixel alignment protects tile inputs. A later offset must keep
        // its fractional translation, and passthrough tiles sample nothing.
        if let lastTile = options.tiles.keys.max() {
            options.pixelAlignedOffsets = options.pixelAlignedOffsets.filter { $0 < lastTile }
        } else {
            options.pixelAlignedOffsets.removeAll()
        }
        guard let flood else { return (imageSource, steps, options) }
        // A single translated flood followed by feTile has known rectangular
        // support. The synthetic arithmetic copy clips the translated result.
        if steps.count == 4, let tile = options.tiles[3],
           options.references.isEmpty, options.inputDefinitions.isEmpty,
           case .offset(let delta) = steps[1], options.pixelAlignedOffsets.contains(1),
           let crop = options.composites[2], crop.source == 1, crop.operation == .arithmetic,
           crop.coefficients == SIMD4(0, 1, 0, 0), let area = crop.area {
            let moved = Rect2D(origin: flood.area.origin + delta, size: flood.area.size)
            options.tiledFlood = (intersection(intersection(moved, area), tile.input), tile)
        }
        var rect = flood.area
        // Fold offsets that all inherit the flood's subregion. Intersect after
        // each translation so a later offset cannot resurrect clipped pixels.
        // An offset with its own subregion stays in the filter chain, even
        // when its crop was redundant.
        if outputCropRegions.count == 1 && options.references.isEmpty && options.inputDefinitions.isEmpty &&
            steps.allSatisfy({ if case .offset = $0 { return true }; return false }) {
            for case .offset(let delta) in steps.dropFirst() {
                let origin = rect.origin + delta
                guard origin.x.isFinite, origin.y.isFinite else { throw SVGError.invalidGeometry }
                rect = intersection(.init(origin: origin, size: rect.size), flood.area)
            }
            steps.removeAll()
            options.outputIsCropped = true
        }
        let source = SVGCommand.path(rect.outline, paint: try Paint(fill: .color(flood.color)), nonScalingStroke: false)
        return ([source], steps, options)
    }
}
