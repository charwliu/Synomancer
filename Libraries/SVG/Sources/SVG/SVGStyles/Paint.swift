import Foundation
import GraphicsCore
@_spi(Parsing) @_spi(Values) import CSS

extension ColorValue {
    func scaledAlpha(_ factor: Double) throws -> ColorValue {
        var value = channels
        value.w *= factor
        return try ColorValue(value, in: space)
    }
}

extension CSSComputedStyle {
    // CSSCascade expands the overflow shorthand before SVG layout.
    var showsOverflow: Bool {
        self["overflow-x"]?.tokens.lowercased() == "visible" && self["overflow-y"]?.tokens.lowercased() == "visible"
    }

    func opacity(_ key: String) throws -> Double {
        guard let value = self[key]?.tokens else { return 1 }
        guard let alpha = CSSNumeric.numberOrPercentage(value) else { throw SVGError.unsupported(key) }
        return min(1, max(0, alpha))
    }

    func paintColor(_ token: String) throws -> ColorValue {
        switch CSSComputedStyle(values: ["fill": (token, "")]).color("fill") {
        case .value(let value): return value
        case .currentColor:
            if case .value(let value) = color("color") { return value }
            return try ColorValue(.init(0, 0, 0, 1), in: .sRGB)
        case nil: throw SVGError.unsupported(token)
        }
    }

    private func server(_ token: String, user: Size2D, bounds: Rect2D,
                        resolver: GradientResolver) throws -> Brush? {
        if token.lowercased() == "none" { return nil }
        if let address = CSSSyntax.address(token[...], quoted: false) {
            let fallback = address.rest.trimmingCharacters(in: .whitespacesAndNewlines)
            do { return try resolver.resolve(address.url, bounds: bounds, user: user) }
            catch SVGError.missingResource where !fallback.isEmpty {
                return try fallback.lowercased() == "none" ? nil : .color(paintColor(fallback))
            }
        }
        if token.lowercased().contains("gradient(") {
            let css = CSSComputedStyle(values: ["background-image": (token, "")])
            let layers = try css.background().layers
            guard layers.count == 1, case .gradient(let gradient) = layers[0].image else {
                throw SVGError.unsupported(token)
            }
            guard bounds.size.width > 0, bounds.size.height > 0 else { return nil }
            let context = try CSSLengthContext(basis: nil, em: 16, rem: 16, ex: 0, ch: 0, viewport: user)
            return try gradient.brush(in: bounds, context: context, current: paintColor("currentColor"))
        }
        return try .color(paintColor(token))
    }

    func svgPaint(_ user: Size2D, bounds: Rect2D, resolver: GradientResolver,
                  patterns: [String: Int], context: MarkerContext?, world: Affine2D) throws -> Paint? {
        func brush(_ key: String) throws -> Brush? {
            let token = self[key]?.tokens ?? (key == "fill" ? "black" : "none")
            let source: Brush?
            if patterns[key] != nil {
                // The pattern command uses this paint only for stroke geometry and fill rule.
                source = .color(try paintColor("white"))
            } else if token == "context-fill" || token == "context-stroke" {
                source = try context?.brush(fill: token == "context-fill", world: world)
            } else { source = try server(token, user: user, bounds: bounds, resolver: resolver) }
            guard let brush = source else { return nil }
            let alpha = try patterns[key] == nil ? opacity(key + "-opacity") : 1
            switch brush {
            case .color(let value): return try .color(value.scaledAlpha(alpha))
            case let .gradient(geometry, stops, space, spread, transform):
                try resolver.charge(stops.count)
                guard alpha != 1 else { return brush }
                let adjusted = try stops.map { try ColorStop(offset: $0.offset, color: $0.color.scaledAlpha(alpha)) }
                return .gradient(geometry, stops: adjusted, interpolation: space, spread: spread, toUser: transform)
            default: throw SVGError.unsupported(token)
            }
        }

        let fill = try brush("fill")
        var stroke = try brush("stroke")
        var style: StrokeStyle?
        if stroke != nil {
            func distance(_ token: String?) throws -> Double {
                try svgLength(token, basis: user.diagonal, viewport: user)
            }
            let width = try distance(self["stroke-width"]?.tokens ?? "1")
            guard width >= 0 else { throw SVGError.invalidGeometry }
            if width == 0 { stroke = nil }
            else {
                let caps: [String: LineCap] = ["butt": .butt, "round": .round, "square": .square]
                let joins: [String: LineJoin] = ["miter": .miter, "round": .round, "bevel": .bevel]
                guard let cap = caps[self["stroke-linecap"]?.tokens ?? "butt"],
                      let join = joins[self["stroke-linejoin"]?.tokens ?? "miter"],
                      let miter = Double(self["stroke-miterlimit"]?.tokens ?? "4") else { throw SVGError.unsupported("stroke") }
                var dash: [Double] = []
                if let raw = self["stroke-dasharray"]?.tokens, raw != "none" {
                    let tokens = raw.split(whereSeparator: { $0.isWhitespace || $0 == "," })
                    guard tokens.count <= 4096 else { throw SVGError.limitExceeded }
                    dash = try tokens.map { try distance(String($0)) }
                    if dash.allSatisfy({ $0 == 0 }) { dash = [] }
                }
                style = try StrokeStyle(width: width, join: join, startCap: cap, endCap: cap,
                    miterLimit: miter, dash: dash, phase: distance(self["stroke-dashoffset"]?.tokens))
            }
        }
        guard fill != nil || stroke != nil else { return nil }
        let rule = self["fill-rule"]?.tokens ?? "nonzero"
        guard rule == "evenodd" || rule == "nonzero" else { throw SVGError.unsupported(rule) }
        return try Paint(fill: fill, rule: rule == "evenodd" ? .evenOdd : .nonZero, stroke: stroke, style: style)
    }
}

extension CSSComputedStyle {
    func paintOrder() throws -> [String] {
        let standard = ["fill", "stroke", "markers"]
        guard let order = self["paint-order"]?.tokens, order != "normal" else { return standard }
        let items = order.split(whereSeparator: \.isWhitespace)
        guard !items.isEmpty, items.count <= 3, Set(items).count == items.count,
              items.allSatisfy({ ["fill", "stroke", "markers"].contains($0) }) else {
            throw SVGError.unsupported("paint-order")
        }
        return items.map(String.init) + standard.filter { !items.contains(Substring($0)) }
    }
}
