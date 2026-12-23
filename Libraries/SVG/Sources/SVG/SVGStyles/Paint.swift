import Foundation
import GraphicsCore
@_spi(Values) import CSS

extension CSSComputedStyle {
    func opacity(_ key: String) throws -> Double {
        guard let value = self[key]?.tokens else { return 1 }
        guard let alpha = CSSNumeric.numberOrPercentage(value) else { throw SVGError.unsupported(key) }
        return min(1, max(0, alpha))
    }

    func svgPaint(_ user: Size2D) throws -> Paint? {
        func brush(_ key: String) throws -> Brush? {
            let token = self[key]?.tokens ?? (key == "fill" ? "black" : "none")
            if token.lowercased() == "none" { return nil }
            let value: ColorValue
            switch color(key) {
            case .value(let c): value = c
            case .currentColor:
                guard case .value(let c) = color("color") else { throw SVGError.unsupported("color") }
                value = c
            case nil:
                guard self[key] == nil else { throw SVGError.unsupported(token) }
                value = try ColorValue(.init(0, 0, 0, 1), in: .sRGB)
            }
            var channels = value.channels
            channels.w *= try opacity(key + "-opacity")
            return try .color(ColorValue(channels, in: value.space))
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
