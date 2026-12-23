import Foundation
import GraphicsCore

enum BackgroundSize: Sendable {
    case cover, contain, dimensions(CSSLength?, CSSLength?)

    init?(_ value: String) {
        if value == "cover" { self = .cover; return }
        if value == "contain" { self = .contain; return }
        let words = CSSSyntax.words(in: value[...]).map(String.init)
        guard (1...2).contains(words.count), words.allSatisfy({
            $0 == "auto" || CSSNumeric($0, nonnegative: true, allowsViewportUnits: true) != nil
        }) else { return nil }
        self = .dimensions(CSSLength(words[0]), words.count == 2 ? CSSLength(words[1]) : nil)
    }
}

struct BackgroundPosition: Sendable {
    private struct Axis: Sendable {
        var anchor = 0.5
        var offset: CSSLength?

        func resolve(_ space: Double, _ context: CSSLengthContext) throws -> Double {
            let delta = try offset?.resolve(in: context.relative(to: space)) ?? 0
            return anchor * space + (anchor == 1 ? -delta : delta)
        }
    }
    private var x = Axis(), y = Axis()

    init?(_ source: String) {
        let words = CSSSyntax.words(in: source[...]).map { $0.lowercased() }
        guard (1...4).contains(words.count) else { return nil }
        var axes: [Int: Axis] = [:], i = 0, centers = 0
        while i < words.count {
            let token = words[i]
            i += 1
            if token == "center" { centers += 1; continue }
            let index: Int
            var axis = Axis()
            if ["left", "right", "top", "bottom"].contains(token) {
                index = token == "top" || token == "bottom" ? 1 : 0
                axis.anchor = token == "right" || token == "bottom" ? 1 : 0
                if words.count > 2, i < words.count, let length = CSSLength(words[i]) {
                    axis.offset = length
                    i += 1
                }
            } else if words.count <= 2, let length = CSSLength(token) {
                index = i - 1
                axis = Axis(anchor: 0, offset: length)
            } else { return nil }
            guard axes[index] == nil else { return nil }
            axes[index] = axis
        }
        guard axes.count + centers == min(words.count, 2) else { return nil }
        x = axes[0] ?? x
        y = axes[1] ?? y
    }

    func point(_ w: Double, _ h: Double, _ context: CSSLengthContext) throws -> Point2D {
        try Point2D(x: x.resolve(w, context), y: y.resolve(h, context))
    }
}

extension CSSSyntax {
    static let boxesByName: [String: CSSBox] = ["border-box": .border, "padding-box": .padding, "content-box": .content]

    static func repeatPair(_ token: String) -> (CSSRepeat, CSSRepeat)? {
        if token == "repeat-x" { return (.tile, .none) }
        if token == "repeat-y" { return (.none, .tile) }
        let modes: [String: CSSRepeat] = ["no-repeat": .none, "repeat": .tile, "round": .round, "space": .space]
        let words = words(in: token[...])
        guard (1...2).contains(words.count), let x = modes[String(words[0])],
              let y = modes[String(words[words.count - 1])] else { return nil }
        return (x, y)
    }

    static func isImage(_ token: Substring) -> Bool {
        let name = token.prefix(while: { $0 != "(" }).lowercased()
        return ["none", "url", "image-set", "image", "cross-fade", "element", "paint"].contains(name)
            || name.hasSuffix("-gradient")
    }
}

extension CSSComputedStyle {
    public func background() throws -> CSSBackground {
        var fields: [String: [String]] = [:]
        for key in CSSSyntax.backgroundInitial.keys where key != "background-color" {
            let list = CSSSyntax.components(token(key)[...], separatedBy: ",")
            guard list.count <= 32 else { throw CSSError.limitExceeded }
            fields[key] = list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        var layers: [CSSBackgroundLayer] = []
        for (i, value) in (fields["background-image"] ?? []).enumerated() {
            try Task.checkCancellation()
            func field(_ key: String) -> String {
                guard let list = fields["background-" + key], !list.isEmpty else { return "" }
                return list[i % list.count].lowercased()
            }
            if value.lowercased() == "none" { continue }
            let image: CSSImage
            if let url = CSSSyntax.address(value[...], quoted: false), url.rest.isEmpty {
                image = .url(reference: url.url, base: self["background-image"]?.source ?? "")
            } else if let start = value.firstIndex(of: "("), value.last == ")" {
                let name = value[..<start].lowercased()
                let repeating = name.hasPrefix("repeating-")
                let function = String(name.dropFirst(repeating ? 10 : 0))
                guard ["linear-gradient", "radial-gradient", "conic-gradient"].contains(function)
                else { throw CSSError.unsupported(value) }
                image = .gradient(CSSGradient(repeating: repeating, function: function,
                    body: String(value[start...].dropFirst().dropLast())))
            } else { throw CSSError.unsupported(value) }
            guard let origin = CSSSyntax.boxesByName[field("origin")], let clip = CSSSyntax.boxesByName[field("clip")],
                  let pair = CSSSyntax.repeatPair(field("repeat")), let position = BackgroundPosition(field("position")),
                  let size = BackgroundSize(field("size")), field("attachment") == "scroll"
            else { throw CSSError.unsupported("background") }
            layers.append(CSSBackgroundLayer(image: image, origin: origin, clip: clip,
                horizontal: pair.0, vertical: pair.1, position: position, size: size))
        }
        return try CSSBackground(color: requiredColor("background-color", fallback: "transparent"), layers: layers)
    }
}

extension CSSBackgroundLayer {
    public func tile(in box: Rect2D, intrinsic: Size2D?, context: CSSLengthContext) throws -> Rect2D {
        let w = box.size.width, h = box.size.height
        let natural = intrinsic ?? box.size
        guard [w, h, natural.width, natural.height].allSatisfy({ $0.isFinite && $0 > 0 })
        else { throw CSSError.invalidEnvironment }
        var width: Double, height: Double
        var autoX = false, autoY = false
        switch size {
        case .cover, .contain:
            let sx = w / natural.width, sy = h / natural.height
            let factor: Double
            if case .cover = size { factor = max(sx, sy) } else { factor = min(sx, sy) }
            width = natural.width * factor
            height = natural.height * factor
        case let .dimensions(x, y):
            autoX = x == nil
            autoY = y == nil
            width = try x?.resolve(in: context.relative(to: w)) ?? natural.width
            height = try y?.resolve(in: context.relative(to: h)) ?? natural.height
            if intrinsic != nil {
                if autoX { width = height * natural.width / natural.height }
                if autoY { height = width * natural.height / natural.width }
            }
        }
        if horizontal == .round, width > 0 {
            width = w / max(1, (w / width).rounded())
            if vertical != .round, autoY, intrinsic != nil { height = width * natural.height / natural.width }
        }
        if vertical == .round, height > 0 {
            height = h / max(1, (h / height).rounded())
            if horizontal != .round, autoX, intrinsic != nil { width = height * natural.width / natural.height }
        }
        let offset = try position.point(w - width, h - height, context)
        let x = box.origin.x + (horizontal == .space && width * 2 <= w ? 0 : offset.x)
        let y = box.origin.y + (vertical == .space && height * 2 <= h ? 0 : offset.y)
        guard [x, y, width, height].allSatisfy(\.isFinite), width >= 0, height >= 0 else { throw CSSError.invalidEnvironment }
        return Rect2D(origin: Point2D(x: x, y: y), size: Size2D(width: width, height: height))
    }
}
