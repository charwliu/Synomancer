import CoreGraphics
import Foundation

/// Absolute CSS colors shared by the native ebook renderers.
enum ReaderEPUBCSSColor {
    static func isCurrent(_ source: String?) -> Bool {
        source?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "currentcolor"
    }

    static func resolve(_ source: String?) -> CGColor? {
        guard let source, source.utf8.count <= 4096 else { return nil }
        let value = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value == "transparent" { return CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0) }
        if let rgb = named[value] { return rgba((rgb << 8) | 255) }
        if value.hasPrefix("#") { return hex(value.dropFirst()) }
        guard let open = value.firstIndex(of: "("), value.last == ")" else { return nil }
        let name = value[..<open]
        let body = value[value.index(after: open)..<value.index(before: value.endIndex)]
        switch name {
        case "rgb", "rgba", "hsl", "hsla", "hwb":
            guard let parts = Arguments(body, allowsCommas: name != "hwb", count: 3) else { return nil }
            if name == "rgb" || name == "rgba" { return rgb(parts) }
            return cylindrical(parts, hwb: name == "hwb")
        case "color":
            guard let parts = Arguments(body, allowsCommas: false, count: 4),
                  let space = spaces[parts.channels[0]],
                  let r = component(parts.channels[1]), let g = component(parts.channels[2]),
                  let b = component(parts.channels[3]) else { return nil }
            return CGColor(colorSpace: space, components: [r, g, b, parts.alpha])
        case "oklab", "oklch":
            return perceptual(value)?.cgColor
        default:
            return nil
        }
    }

    private struct Arguments {
        let channels: [Substring]
        let alpha: CGFloat
        let legacy: Bool

        init?(_ body: Substring, allowsCommas: Bool, count: Int, preserveMissingAlpha: Bool = false) {
            let commaFields = ReaderEPUBCSS.components(body, separatedBy: ",")
            if commaFields.count > 1 {
                guard allowsCommas, (count...count + 1).contains(commaFields.count) else { return nil }
                let fields = commaFields.map { $0.trimmingCharacters(in: .whitespacesAndNewlines)[...] }
                guard !fields.contains("none"), !fields.contains(where: \.isEmpty),
                      let opacity = fields.count > count ? component(fields[count]) : 1 else { return nil }
                channels = Array(fields.prefix(count))
                alpha = unit(opacity)
                legacy = true
            } else {
                let slashFields = ReaderEPUBCSS.components(body, separatedBy: "/")
                guard (1...2).contains(slashFields.count) else { return nil }
                let fields = ReaderEPUBCSS.words(in: slashFields[0])
                guard fields.count == count else { return nil }
                let opacity: CGFloat
                if slashFields.count == 2 {
                    let token = slashFields[1].trimmingCharacters(in: .whitespacesAndNewlines)[...]
                    if preserveMissingAlpha, token == "none" { opacity = .nan }
                    else {
                        guard let parsed = component(token) else { return nil }
                        opacity = unit(parsed)
                    }
                } else { opacity = 1 }
                channels = fields
                alpha = opacity
                legacy = false
            }
        }
    }

    private static func rgb(_ args: Arguments) -> CGColor? {
        if args.legacy {
            let percentages = args.channels.filter { $0.contains("%") }.count
            guard percentages == 0 || percentages == args.channels.count else { return nil }
        }
        let channels = args.channels.compactMap { component($0, numberScale: 255).map(unit) }
        guard channels.count == 3 else { return nil }
        return CGColor(srgbRed: channels[0], green: channels[1], blue: channels[2], alpha: args.alpha)
    }

    private static func cylindrical(_ args: Arguments, hwb: Bool) -> CGColor? {
        let hue = args.channels[0], second = args.channels[1], third = args.channels[2]
        if args.legacy {
            guard second.contains("%"), third.contains("%") else { return nil }
        }
        guard let turns = hueTurns(hue), let first = component(second, numberScale: 100),
              let last = component(third, numberScale: 100) else { return nil }
        let a = unit(first), b = unit(last)
        if hwb, a + b >= 1 {
            let gray = a / (a + b)
            return CGColor(srgbRed: gray, green: gray, blue: gray, alpha: args.alpha)
        }
        let lightness = hwb ? 0.5 : b
        let amplitude = (hwb ? 1 : a) * min(lightness, 1 - lightness)
        func channel(_ offset: CGFloat) -> CGFloat {
            let k = (offset + turns * 12).truncatingRemainder(dividingBy: 12)
            let chromatic = lightness - amplitude * max(-1, min(k - 3, 9 - k, 1))
            return hwb ? a + chromatic * (1 - a - b) : chromatic
        }
        return CGColor(srgbRed: channel(0), green: channel(8), blue: channel(4), alpha: args.alpha)
    }

    private static func hueTurns(_ token: Substring) -> CGFloat? {
        if token == "none" { return 0 }
        let degrees: CGFloat
        if let angle = ReaderEPUBCSSMeasurement(String(token), dimension: .angle) {
            degrees = angle.resolve(relative: 0, em: 0) * 180 / .pi
        } else if let number = ReaderEPUBCSSMeasurement(String(token), dimension: .number) {
            degrees = number.resolve(relative: 0, em: 0)
        } else { return nil }
        let turns = degrees / 360
        return turns - floor(turns)
    }

    private static func component(_ token: Substring, numberScale: CGFloat = 1, percentageScale: CGFloat = 1) -> CGFloat? {
        if token == "none" { return 0 }
        if let amount = ReaderEPUBCSSMeasurement(String(token), dimension: .number) {
            return amount.resolve(relative: 1, em: 0) / numberScale
        }
        return ReaderEPUBCSSMeasurement(String(token), dimension: .percentage).map {
            $0.resolve(relative: 1, em: 0) * percentageScale
        }
    }

    struct Perceptual {
        let channels: SIMD4<Double>
        let polar: Bool

        func components(polar requested: Bool) -> SIMD4<Double> {
            if polar == requested { return channels }
            let converted: SIMD3<Double>
            if requested {
                converted = Self.lch(fromLab: Self.present(channels))
            } else {
                converted = Self.lab(fromLCH: Self.present(channels))
            }
            return SIMD4(channels.x, converted.y, converted.z, channels.w)
        }

        var cgColor: CGColor? {
            let coordinates = Self.present(channels)
            let rgb = Self.linearSRGB(fromLab: polar ? Self.lab(fromLCH: coordinates) : coordinates)
            return CGColor(colorSpace: spaces["srgb-linear"]!, components: [rgb.x, rgb.y, rgb.z,
                                                                            channels.w.isNaN ? 0 : channels.w])
        }

        private static func present(_ value: SIMD4<Double>) -> SIMD3<Double> {
            SIMD3(value.x.isNaN ? 0 : value.x, value.y.isNaN ? 0 : value.y, value.z.isNaN ? 0 : value.z)
        }

        // Oklab matrices for linear sRGB, with the D65 white point.
        static func lab(fromLinearSRGB rgb: SIMD3<Double>) -> SIMD3<Double> {
            let l = cbrt(0.4122214708 * rgb.x + 0.5363325363 * rgb.y + 0.0514459929 * rgb.z)
            let m = cbrt(0.2119034982 * rgb.x + 0.6806995451 * rgb.y + 0.1073969566 * rgb.z)
            let s = cbrt(0.0883024619 * rgb.x + 0.2817188376 * rgb.y + 0.6299787005 * rgb.z)
            return SIMD3(0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                         1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                         0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
        }

        static func linearSRGB(fromLab lab: SIMD3<Double>) -> SIMD3<Double> {
            let l = lab.x + 0.3963377774 * lab.y + 0.2158037573 * lab.z
            let m = lab.x - 0.1055613458 * lab.y - 0.0638541728 * lab.z
            let s = lab.x - 0.0894841775 * lab.y - 1.2914855480 * lab.z
            let a = l * l * l, b = m * m * m, c = s * s * s
            return SIMD3(4.0767416621 * a - 3.3077115913 * b + 0.2309699292 * c,
                         -1.2684380046 * a + 2.6097574011 * b - 0.3413193965 * c,
                         -0.0041960863 * a - 0.7034186147 * b + 1.7076147010 * c)
        }

        static func lch(fromLab lab: SIMD3<Double>) -> SIMD3<Double> {
            let chroma = hypot(lab.y, lab.z)
            let turns = atan2(lab.z, lab.y) / (2 * .pi)
            return SIMD3(lab.x, chroma, chroma <= 0.000004 ? .nan : turns - floor(turns))
        }

        static func lab(fromLCH lch: SIMD3<Double>) -> SIMD3<Double> {
            let angle = lch.z * 2 * .pi
            return SIMD3(lch.x, lch.y * cos(angle), lch.y * sin(angle))
        }
    }

    static func perceptual(_ source: String) -> Perceptual? {
        guard source.utf8.count <= 4096 else { return nil }
        let value = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let open = value.firstIndex(of: "("), value.last == ")" else { return nil }
        let name = value[..<open]
        guard name == "oklab" || name == "oklch",
              let args = Arguments(value[value.index(after: open)..<value.index(before: value.endIndex)],
                                   allowsCommas: false, count: 3, preserveMissingAlpha: true) else { return nil }
        func parsed(_ token: Substring, scale: CGFloat = 1) -> CGFloat? {
            token == "none" ? .nan : component(token, percentageScale: scale)
        }
        let polar = name == "oklch"
        guard let lightness = parsed(args.channels[0]), let second = parsed(args.channels[1], scale: 0.4),
              let third = polar ? (args.channels[2] == "none" ? .nan : hueTurns(args.channels[2]))
                  : parsed(args.channels[2], scale: 0.4) else { return nil }
        let light = lightness.isNaN ? lightness : unit(lightness)
        let axis = polar && !second.isNaN ? max(0, second) : second
        return Perceptual(channels: SIMD4(light, axis, third, args.alpha), polar: polar)
    }

    private static func unit(_ value: CGFloat) -> CGFloat { min(1, max(0, value)) }

    private static func hex(_ input: Substring) -> CGColor? {
        guard input.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        let length = input.utf8.count
        guard [3, 4, 6, 8].contains(length) else { return nil }
        let digits = length <= 4 ? input.map { "\($0)\($0)" }.joined() : String(input)
        guard let value = UInt32(digits, radix: 16) else { return nil }
        return rgba(digits.count == 6 ? (value << 8) | 255 : value)
    }

    private static func rgba(_ value: UInt32) -> CGColor {
        func channel(_ shift: Int) -> CGFloat { CGFloat((value >> shift) & 255) / 255 }
        return CGColor(srgbRed: channel(24), green: channel(16), blue: channel(8), alpha: channel(0))
    }

    private static let spaces: [Substring: CGColorSpace] = [
        "srgb": CGColorSpace(name: CGColorSpace.extendedSRGB)!,
        "srgb-linear": CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
        "display-p3": CGColorSpace(name: CGColorSpace.extendedDisplayP3)!,
        "display-p3-linear": CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    ]

    // The 148 fixed sRGB keywords from CSS Color 4, including the spelling aliases.
    private static let named: [String: UInt32] = [
        "aliceblue": 0xf0f8ff, "antiquewhite": 0xfaebd7, "aqua": 0x00ffff, "aquamarine": 0x7fffd4,
        "azure": 0xf0ffff, "beige": 0xf5f5dc, "bisque": 0xffe4c4, "black": 0x000000,
        "blanchedalmond": 0xffebcd, "blue": 0x0000ff, "blueviolet": 0x8a2be2, "brown": 0xa52a2a,
        "burlywood": 0xdeb887, "cadetblue": 0x5f9ea0, "chartreuse": 0x7fff00, "chocolate": 0xd2691e,
        "coral": 0xff7f50, "cornflowerblue": 0x6495ed, "cornsilk": 0xfff8dc, "crimson": 0xdc143c,
        "cyan": 0x00ffff, "darkblue": 0x00008b, "darkcyan": 0x008b8b, "darkgoldenrod": 0xb8860b,
        "darkgray": 0xa9a9a9, "darkgreen": 0x006400, "darkgrey": 0xa9a9a9, "darkkhaki": 0xbdb76b,
        "darkmagenta": 0x8b008b, "darkolivegreen": 0x556b2f, "darkorange": 0xff8c00, "darkorchid": 0x9932cc,
        "darkred": 0x8b0000, "darksalmon": 0xe9967a, "darkseagreen": 0x8fbc8f, "darkslateblue": 0x483d8b,
        "darkslategray": 0x2f4f4f, "darkslategrey": 0x2f4f4f, "darkturquoise": 0x00ced1, "darkviolet": 0x9400d3,
        "deeppink": 0xff1493, "deepskyblue": 0x00bfff, "dimgray": 0x696969, "dimgrey": 0x696969,
        "dodgerblue": 0x1e90ff, "firebrick": 0xb22222, "floralwhite": 0xfffaf0, "forestgreen": 0x228b22,
        "fuchsia": 0xff00ff, "gainsboro": 0xdcdcdc, "ghostwhite": 0xf8f8ff, "gold": 0xffd700,
        "goldenrod": 0xdaa520, "gray": 0x808080, "green": 0x008000, "greenyellow": 0xadff2f,
        "grey": 0x808080, "honeydew": 0xf0fff0, "hotpink": 0xff69b4, "indianred": 0xcd5c5c,
        "indigo": 0x4b0082, "ivory": 0xfffff0, "khaki": 0xf0e68c, "lavender": 0xe6e6fa,
        "lavenderblush": 0xfff0f5, "lawngreen": 0x7cfc00, "lemonchiffon": 0xfffacd, "lightblue": 0xadd8e6,
        "lightcoral": 0xf08080, "lightcyan": 0xe0ffff, "lightgoldenrodyellow": 0xfafad2, "lightgray": 0xd3d3d3,
        "lightgreen": 0x90ee90, "lightgrey": 0xd3d3d3, "lightpink": 0xffb6c1, "lightsalmon": 0xffa07a,
        "lightseagreen": 0x20b2aa, "lightskyblue": 0x87cefa, "lightslategray": 0x778899, "lightslategrey": 0x778899,
        "lightsteelblue": 0xb0c4de, "lightyellow": 0xffffe0, "lime": 0x00ff00, "limegreen": 0x32cd32,
        "linen": 0xfaf0e6, "magenta": 0xff00ff, "maroon": 0x800000, "mediumaquamarine": 0x66cdaa,
        "mediumblue": 0x0000cd, "mediumorchid": 0xba55d3, "mediumpurple": 0x9370db, "mediumseagreen": 0x3cb371,
        "mediumslateblue": 0x7b68ee, "mediumspringgreen": 0x00fa9a, "mediumturquoise": 0x48d1cc, "mediumvioletred": 0xc71585,
        "midnightblue": 0x191970, "mintcream": 0xf5fffa, "mistyrose": 0xffe4e1, "moccasin": 0xffe4b5,
        "navajowhite": 0xffdead, "navy": 0x000080, "oldlace": 0xfdf5e6, "olive": 0x808000,
        "olivedrab": 0x6b8e23, "orange": 0xffa500, "orangered": 0xff4500, "orchid": 0xda70d6,
        "palegoldenrod": 0xeee8aa, "palegreen": 0x98fb98, "paleturquoise": 0xafeeee, "palevioletred": 0xdb7093,
        "papayawhip": 0xffefd5, "peachpuff": 0xffdab9, "peru": 0xcd853f, "pink": 0xffc0cb,
        "plum": 0xdda0dd, "powderblue": 0xb0e0e6, "purple": 0x800080, "rebeccapurple": 0x663399,
        "red": 0xff0000, "rosybrown": 0xbc8f8f, "royalblue": 0x4169e1, "saddlebrown": 0x8b4513,
        "salmon": 0xfa8072, "sandybrown": 0xf4a460, "seagreen": 0x2e8b57, "seashell": 0xfff5ee,
        "sienna": 0xa0522d, "silver": 0xc0c0c0, "skyblue": 0x87ceeb, "slateblue": 0x6a5acd,
        "slategray": 0x708090, "slategrey": 0x708090, "snow": 0xfffafa, "springgreen": 0x00ff7f,
        "steelblue": 0x4682b4, "tan": 0xd2b48c, "teal": 0x008080, "thistle": 0xd8bfd8,
        "tomato": 0xff6347, "turquoise": 0x40e0d0, "violet": 0xee82ee, "wheat": 0xf5deb3,
        "white": 0xffffff, "whitesmoke": 0xf5f5f5, "yellow": 0xffff00, "yellowgreen": 0x9acd32
    ]
}
