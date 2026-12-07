import CoreGraphics
import Foundation

struct ReaderEPUBCSSBackground {
    private typealias Placement = ReaderEPUBMaskImage
    private typealias Box = Placement.Box

    enum Source {
        case image(ReaderEPUBReference)
        case gradient(ReaderEPUBCSSGradient)

        var reference: ReaderEPUBReference? {
            if case .image(let reference) = self { return reference }
            return nil
        }
    }

    private enum Image {
        case none
        case url(String)
        case gradient(ReaderEPUBCSSGradient)

        init?(_ value: Substring) {
            if value.lowercased() == "none" {
                self = .none
            } else if let address = ReaderEPUBCSS.address(in: value), address.rest.isEmpty {
                self = .url(address.url)
            } else if let result = ReaderEPUBCSSGradient.function(in: value), result.rest.isEmpty {
                self = .gradient(result.gradient)
            } else { return nil }
        }
    }

    struct Layer {
        let source: Source
        let placement: ReaderEPUBMaskImage
        let fixedToPage: Bool
        let blendMode: CGBlendMode
    }

    struct Paint {
        let source: Source
        let tiles: ReaderEPUBMaskImage.Tiles
        let em: CGFloat
        let currentColor: CGColor

        func draw(in context: CGContext, limit: Int?, drawImage: (ReaderEPUBReference, CGRect, CGContext, CGFloat) -> Void) {
            let budget = min(limit ?? 2_097_152, 2_097_152)
            guard budget > 0 else { return }
            context.saveGState()
            defer { context.restoreGState() }
            context.addPath(tiles.region)
            context.clip()
            tiles.draw(in: context, limit: budget) { rect, canvas, decodeSize in
                switch source {
                case .image(let reference): drawImage(reference, rect, canvas, decodeSize)
                case .gradient(let gradient):
                    gradient.draw(in: canvas, rect: rect, em: em, currentColor: currentColor, pixelLimit: budget)
                }
            }
        }
    }

    let layers: [Layer]
    let colorClip: ReaderEPUBMaskImage.Box

    private static let initial: [String: String] = [
        "background-image": "none", "background-position": "0% 0%", "background-size": "auto",
        "background-repeat": "repeat", "background-origin": "padding-box", "background-clip": "border-box", "background-attachment": "scroll",
        "background-color": "transparent", "background-blend-mode": "normal"
    ]
    private static let global = ["initial", "inherit", "unset", "revert", "revert-layer"]

    private static func box(_ value: String) -> Box? {
        guard let box = Box(rawValue: value.lowercased()), [.border, .padding, .content].contains(box) else { return nil }
        return box
    }

    private static func components(_ source: String) -> [Substring] {
        ReaderEPUBCSS.components(source[...], separatedBy: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        }
    }

    init(style: [String: String], resolve: (String) -> ReaderEPUBReference?) {
        func list(_ property: String) -> [Substring] { Self.components(style[property] ?? Self.initial[property]!) }
        let images = list("background-image")
        let origins = list("background-origin")
        let clips = list("background-clip")
        let positions = list("background-position")
        let sizes = list("background-size")
        let repeats = list("background-repeat")
        let attachments = list("background-attachment")
        let blendModes = list("background-blend-mode")
        func clip(at index: Int) -> Box { Self.box(String(clips[index % clips.count])) ?? .border }
        colorClip = clip(at: max(0, images.count - 1))
        layers = images.prefix(32).enumerated().compactMap { index, value in
            let source: Source
            switch Image(value) {
            case .url(let address):
                guard let reference = resolve(address) else { return nil }
                source = .image(reference)
            case .gradient(let gradient): source = .gradient(gradient)
            case nil, .some(.none): return nil
            }
            let (horizontal, vertical) = Placement.Repeat.pair(String(repeats[index % repeats.count]).lowercased())
                ?? (.repeatImage, .repeatImage)
            let placement = Placement(origin: Self.box(String(origins[index % origins.count])) ?? .padding,
                clip: clip(at: index),
                position: Placement.Position.parse(String(positions[index % positions.count]), forBasicShape: true)
                    ?? .init(x: .init(edge: 0), y: .init(edge: 0)),
                size: Placement.Size.parse(String(sizes[index % sizes.count]).lowercased(), allowsViewportUnits: true)
                    ?? .dimensions(nil, nil),
                horizontal: horizontal, vertical: vertical)
            return Layer(source: source, placement: placement,
                         fixedToPage: attachments[index % attachments.count].lowercased() == "fixed",
                         blendMode: ReaderEPUBCSS.blendMode(String(blendModes[index % blendModes.count])) ?? .normal)
        }
    }

    static func supports(_ property: String, _ value: String) -> Bool {
        if global.contains(value.lowercased()) { return true }
        guard value.utf8.count <= 16_384 else { return false }
        let values = components(value)
        guard (1...32).contains(values.count) else { return false }
        return values.allSatisfy { part in
            let normalized = part.lowercased()
            switch property {
            case "background-image": return Image(part) != nil
            case "background-position": return Placement.Position.parse(normalized, forBasicShape: true) != nil
            case "background-size": return Placement.Size.parse(normalized, allowsViewportUnits: true) != nil
            case "background-repeat": return Placement.Repeat.pair(normalized) != nil
            case "background-attachment": return ["scroll", "local", "fixed"].contains(normalized)
            case "background-blend-mode": return ReaderEPUBCSS.blendMode(normalized) != nil
            case "background-origin", "background-clip": return box(normalized) != nil
            case "background-color":
                return values.count == 1 && (normalized == "currentcolor" || ReaderEPUBCSSColor.resolve(normalized) != nil)
            default: return true
            }
        }
    }

    static func declarations(_ value: String) -> [String: String] {
        let normalized = value.lowercased()
        if global.contains(normalized) || normalized.contains("var(") { return initial.mapValues { _ in value } }
        guard value.utf8.count <= 16_384 else { return [:] }
        let parts = components(value)
        guard (1...32).contains(parts.count) else { return [:] }
        var entries: [String: [String]] = [:]
        var color = initial["background-color"]!
        for (index, part) in parts.enumerated() {
            guard let layer = shorthandLayer(part) else { return [:] }
            if let declaredColor = layer["background-color"] {
                guard index == parts.count - 1 else { return [:] }
                color = declaredColor
            }
            for (key, fallback) in initial where key != "background-color" && key != "background-blend-mode" {
                entries[key, default: []].append(layer[key] ?? fallback)
            }
        }
        var result = entries.mapValues { $0.joined(separator: ", ") }
        result["background-color"] = color
        result["background-blend-mode"] = initial["background-blend-mode"]
        return result
    }

    private static func shorthandLayer(_ value: Substring) -> [String: String]? {
        let sides = ReaderEPUBCSS.components(value, separatedBy: "/")
        guard (1...2).contains(sides.count) else { return nil }
        let leading = ReaderEPUBCSS.words(in: sides[0])
        guard !leading.isEmpty else { return nil }
        var trailing = sides.count == 2 ? ReaderEPUBCSS.words(in: sides[1]) : []
        var result: [String: String] = [:]
        if sides.count == 2 {
            guard let first = trailing.first,
                  Placement.Size.parse(first.lowercased(), allowsViewportUnits: true) != nil else { return nil }
            var size = first.lowercased()
            trailing.removeFirst()
            if let second = trailing.first {
                let pair = size + " " + second.lowercased()
                if Placement.Size.parse(pair, allowsViewportUnits: true) != nil {
                    size = pair
                    trailing.removeFirst()
                }
            }
            result["background-size"] = size
        }

        var position: [String] = [], repeats: [String] = [], boxes: [String] = []
        for (index, token) in (leading + trailing).enumerated() {
            let lower = token.lowercased()
            if Image(token) != nil {
                guard result["background-image"] == nil else { return nil }
                result["background-image"] = String(token)
            } else if box(lower) != nil {
                boxes.append(lower)
            } else if Placement.Repeat.pair(lower) != nil {
                repeats.append(lower)
            } else if ["scroll", "fixed", "local"].contains(lower) {
                guard result["background-attachment"] == nil else { return nil }
                result["background-attachment"] = lower
            } else if lower == "currentcolor" || ReaderEPUBCSSColor.resolve(lower) != nil {
                guard result["background-color"] == nil else { return nil }
                result["background-color"] = String(token)
            } else {
                guard index < leading.count else { return nil }
                position.append(lower)
            }
        }
        guard boxes.count <= 2 else { return nil }
        if let first = boxes.first {
            result["background-origin"] = first
            result["background-clip"] = boxes.last
        }
        if !repeats.isEmpty {
            let value = repeats.joined(separator: " ")
            guard Placement.Repeat.pair(value) != nil else { return nil }
            result["background-repeat"] = value
        }
        if !position.isEmpty {
            let value = position.joined(separator: " ")
            guard Placement.Position.parse(value, forBasicShape: true) != nil else { return nil }
            result["background-position"] = value
        } else if sides.count == 2 { return nil }
        return result
    }
}
