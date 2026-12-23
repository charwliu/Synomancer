import Foundation
import GraphicsCore

extension CSSSyntax {
    static let fontInitial = ["font-size": "medium", "font-family": "serif", "font-style": "normal",
        "font-weight": "normal", "font-stretch": "normal", "font-variant": "normal", "line-height": "normal",
        "font-feature-settings": "normal", "font-variation-settings": "normal", "font-variant-ligatures": "normal"]
    static let widths = ["ultra-condensed": 0.5, "extra-condensed": 0.625, "condensed": 0.75,
        "semi-condensed": 0.875, "normal": 1, "semi-expanded": 1.125, "expanded": 1.25,
        "extra-expanded": 1.5, "ultra-expanded": 2]
    static let sizes: [String: Double] = ["xx-small": 9, "x-small": 10, "small": 13, "medium": 16,
        "large": 18, "x-large": 24, "xx-large": 32, "xxx-large": 48]

    static func fontDeclarations(_ value: String) -> [String: String] {
        let parts = components(value[...], separatedBy: "/")
        guard (1...2).contains(parts.count) else { return [:] }
        var result = fontInitial
        var head = words(in: parts[0])[...]
        var modifiers = 0
        while let token = head.first?.lowercased() {
            let key: String?
            if token == "italic" || token == "oblique" { key = "font-style" }
            else if token == "small-caps" { key = "font-variant" }
            else if token == "normal" { key = nil }
            else if widths[token] != nil { key = "font-stretch" }
            else if ["bold", "lighter", "bolder"].contains(token) || Double(token).map({ (1...1000).contains($0) }) == true {
                key = "font-weight"
            } else { break }
            guard modifiers < 4 else { return [:] }
            modifiers += 1
            if let key {
                guard result[key] == "normal" else { return [:] }
                result[key] = token
            }
            head = head.dropFirst()
        }
        guard let size = head.popFirst(), sizes[size.lowercased()] != nil ||
                ["larger", "smaller"].contains(size.lowercased()) ||
                CSSNumeric(String(size), nonnegative: true, allowsViewportUnits: true) != nil else { return [:] }
        result["font-size"] = String(size)
        if parts.count == 2 {
            guard head.isEmpty else { return [:] }
            head = words(in: parts[1])[...]
            guard let height = head.popFirst(), height.lowercased() == "normal" ||
                    CSSNumeric(String(height), dimension: .number, nonnegative: true) != nil ||
                    CSSNumeric(String(height), nonnegative: true, allowsViewportUnits: true) != nil else { return [:] }
            result["line-height"] = String(height)
        }
        guard !head.isEmpty else { return [:] }
        result["font-family"] = head.joined(separator: " ")
        return result
    }

    static func variations(_ value: String) throws -> [String: Double] {
        if value.lowercased() == "normal" { return [:] }
        var axes: [String: Double] = [:]
        for item in components(value[...], separatedBy: ",") {
            guard let (tag, rest) = quotedCSSString(item.drop(while: \.isWhitespace)),
                  let n = Double(rest.trimmingCharacters(in: .whitespacesAndNewlines)), n.isFinite,
                  tag.utf8.count == 4, tag.utf8.allSatisfy({ (32...126).contains($0) })
            else { throw CSSError.unsupported(value) }
            axes[tag] = n
        }
        return axes
    }
}

extension CSSComputedStyle {
    public func font(parent: FontRequest, context: CSSLengthContext) throws -> CSSFont {
        func local(_ key: String) -> String? { inheritedKeys.contains(key) ? nil : self[key]?.tokens }
        let base = parent.descriptor
        var size = parent.size, weight = base.weight, width = base.width, style = parent.style
        if let value = local("font-size")?.lowercased() {
            if let absolute = CSSSyntax.sizes[value] { size = absolute }
            else if value == "larger" { size *= 1.2 }
            else if value == "smaller" { size /= 1.2 }
            else if let length = CSSLength(value) { size = try length.resolve(in: context.relative(to: size, em: size)) }
            else { throw CSSError.unsupported(value) }
        }
        if let value = local("font-weight")?.lowercased() {
            switch value {
            case "normal": weight = 400
            case "bold": weight = 700
            case "bolder": weight = weight < 350 ? 400 : weight < 550 ? 700 : max(900, weight)
            case "lighter": weight = weight < 550 ? min(100, weight) : weight < 750 ? 400 : 700
            default: weight = Double(value) ?? .nan
            }
        }
        if let value = local("font-stretch")?.lowercased() {
            if let ratio = CSSSyntax.widths[value] { width = ratio }
            else if value.hasSuffix("%"), let percent = Double(value.dropLast()) { width = percent / 100 }
            else { throw CSSError.unsupported(value) }
        }
        if let value = local("font-style")?.lowercased() {
            switch value {
            case "normal": style = .normal
            case "italic": style = .italic
            case "oblique": style = .oblique(degrees: 14)
            default:
                let words = CSSSyntax.words(in: value[...])
                guard words.count == 2, words[0] == "oblique", let angle = CSSSyntax.gradientAngle(String(words[1])),
                      abs(angle) <= .pi / 2 else { throw CSSError.unsupported(value) }
                style = .oblique(degrees: angle * 180 / .pi)
            }
        }
        let family = local("font-family")
        let families = family.map(CSSSyntax.families) ?? base.families
        let axes = try local("font-variation-settings").map(CSSSyntax.variations) ?? base.variations
        guard !families.isEmpty, size > 0, size.isFinite, (1...1000).contains(weight), width > 0, width.isFinite
        else { throw CSSError.unsupported("font") }
        let descriptor = try FontDescriptor(families: families, face: family == nil ? base.face : nil,
            weight: weight, width: width, variations: axes)
        var features = local("font-feature-settings") == nil ? parent.features.values : [:]
        if let variant = local("font-variant")?.lowercased() {
            guard ["normal", "small-caps"].contains(variant) else { throw CSSError.unsupported(variant) }
            features["smcp"] = variant == "small-caps" ? 1 : nil
        }
        if local("font-variant-ligatures") != nil {
            // Reset inherited ligature switches before applying explicit OpenType overrides.
            for tag in CSSSyntax.ligatureTags.values.joined() { features[tag] = nil }
        }
        for property in ["font-variant-ligatures", "font-feature-settings"] {
            guard let value = self[property]?.tokens else { continue }
            guard let parsed = CSSSyntax.fontFeatures(value, property: property) else { throw CSSError.unsupported(value) }
            features.merge(parsed) { _, new in new }
        }
        let orientation: WritingOrientation
        switch local("writing-mode")?.lowercased() {
        case nil: orientation = parent.orientation
        case "horizontal-tb": orientation = .horizontal
        case "vertical-rl": orientation = .verticalRightToLeft
        case "vertical-lr": orientation = .verticalLeftToRight
        default: throw CSSError.unsupported("writing-mode")
        }
        let request = try FontRequest(descriptor: descriptor, size: size, style: style,
            language: parent.language, script: parent.script, features: FontFeatures(features), orientation: orientation)
        var height: Double?
        if let value = self["line-height"]?.tokens.lowercased(), value != "normal" {
            if let multiplier = CSSNumeric(value, dimension: .number) {
                height = try multiplier.resolve(in: context) * size
            } else if let length = CSSLength(value) {
                let basis = inheritedKeys.contains("line-height") ? parent.size : size
                height = try length.resolve(in: context.relative(to: basis, em: basis))
            } else { throw CSSError.unsupported(value) }
            guard let height, height.isFinite, height >= 0 else { throw CSSError.unsupported(value) }
        }
        return CSSFont(request: request, lineHeight: height)
    }
}
