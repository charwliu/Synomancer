/**
 * @file CSSColorParser.swift
 * @brief 实现 CSS Color 4 绝对颜色解析与 Oklab/Oklch 感知色彩空间转换。
 */

import GraphicsCore
import Foundation

/**
 * @brief 供原生电子书渲染器共享的 CSS 绝对颜色解析器。
 *
 * 支持命名颜色、十六进制、`rgb()`/`rgba()`、`hsl()`/`hsla()`、`hwb()`、
 * `color(...)`、`lab()`/`lch()` 以及 `oklab()`/`oklch()` 函数语法。
 */
@_spi(Values) public enum CSSColorParser {
    /**
     * @brief 判断颜色声明是否为 `currentcolor` 关键字（忽略首尾空白与大小写）。
     *
     * @param source 待判断的 CSS 颜色字符串。
     * @return 为 `currentcolor` 时返回 `true`。
     */
    public static func isCurrent(_ source: String?) -> Bool {
        guard let source, source.utf8.count <= 4096 else { return false }
        return source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "currentcolor"
    }

    /**
     * @brief 将 CSS 绝对颜色声明解析为 `Channels`。
     *
     * @param source 原始 CSS 颜色字符串；超过 4096 字节或为 `nil` 时返回 `nil`。
     * @return 解析得到的 `Channels`；语法无效或不受支持时返回 `nil`。
     */
    public static func resolve(_ source: String?) -> Channels? {
        guard let source, source.utf8.count <= 4096 else { return nil }
        let value = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value == "transparent" { return Channels(srgbRed: 0, green: 0, blue: 0, alpha: 0) }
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
                  let r = component(parts.channels[1]), let g = component(parts.channels[2]),
                  let b = component(parts.channels[3]) else { return nil }
            let profile = parts.channels[0]
            if let space = spaces[profile] {
                return Channels(space, SIMD4(r, g, b, parts.alpha))
            }
            return converted(profile, SIMD3(r, g, b), alpha: parts.alpha)
        case "lab", "lch":
            guard let parts = Arguments(body, allowsCommas: false, count: 3) else { return nil }
            return cieLab(parts, polar: name == "lch")
        case "oklab", "oklch":
            return perceptual(value)?.rgb
        default:
            return nil
        }
    }

    /**
     * @brief CSS 颜色函数参数列表的解析结果，兼容传统逗号语法与现代空格加 `/` 透明度语法。
     */
    private struct Arguments {
        /**
         * @brief 按指定分隔符拆分颜色函数参数体，跳过嵌套括号（如数学表达式）内部的分隔符。
         *
         * @param body 括号内的参数子串。
         * @param separator 显式分隔字符（如 `,` 或 `/`）；为 `nil` 时按空白字符切分。
         * @return 拆分得到的参数子串数组；括号不匹配或嵌套深度超过 24 时返回空数组。
         */
        private static func fields(_ body: Substring, separatedBy separator: Character?) -> [Substring] {
            // Channel separators inside math expressions belong to the expression.
            var result = [Substring]()
            var depth = 0
            var start = body.startIndex
            for i in body.indices {
                let ch = body[i]
                if ch == "(" { depth += 1 }
                if ch == ")" { depth -= 1 }
                guard depth >= 0, depth <= 24 else { return [] }
                let split = separator.map { $0 == ch } ?? ch.isWhitespace
                if depth == 0 && split {
                    if separator != nil || start < i { result.append(body[start..<i]) }
                    start = body.index(after: i)
                }
            }
            guard depth == 0 else { return [] }
            if separator != nil || start < body.endIndex { result.append(body[start...]) }
            return result
        }

        /// @brief 通道分量记号数组。
        let channels: [Substring]
        /// @brief 解析并钳制到 `[0, 1]` 的不透明度（保留缺失通道时可为 `.nan`）。
        let alpha: Double
        /// @brief 是否采用了传统的逗号分隔语法。
        let legacy: Bool

        /**
         * @brief 解析颜色函数括号内的参数体。
         *
         * @param body 括号内的参数子串。
         * @param allowsCommas 是否允许传统逗号分隔语法。
         * @param count 期望的通道分量个数（不含透明度）。
         * @param preserveMissingAlpha 遇到 `/ none` 时是否保留 `.nan` 表示缺失透明度，默认为 `false`。
         * @return 语法不合法时返回 `nil`。
         */
        init?(_ body: Substring, allowsCommas: Bool, count: Int, preserveMissingAlpha: Bool = false) {
            let commaFields = Self.fields(body, separatedBy: ",")
            if commaFields.count > 1 {
                guard allowsCommas, (count...count + 1).contains(commaFields.count) else { return nil }
                let fields = commaFields.map { $0.trimmingCharacters(in: .whitespacesAndNewlines)[...] }
                guard !fields.contains("none"), !fields.contains(where: \.isEmpty),
                      let opacity = fields.count > count ? component(fields[count]) : 1 else { return nil }
                channels = Array(fields.prefix(count))
                alpha = unit(opacity)
                legacy = true
            } else {
                let slashFields = Self.fields(body, separatedBy: "/")
                guard (1...2).contains(slashFields.count) else { return nil }
                let fields = Self.fields(slashFields[0], separatedBy: nil)
                guard fields.count == count else { return nil }
                let opacity: Double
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

    /**
     * @brief 解析 `rgb()` / `rgba()` 函数参数并生成 sRGB `Channels`。
     *
     * @param args 已拆分的函数参数。
     * @return 解析成功的 sRGB 颜色；传统语法混用百分比与数值或通道无效时返回 `nil`。
     */
    private static func rgb(_ args: Arguments) -> Channels? {
        if args.legacy {
            let percentages = args.channels.filter { $0.contains("%") }.count
            guard percentages == 0 || percentages == args.channels.count else { return nil }
        }
        let channels = args.channels.compactMap { component($0, numberScale: 255).map(unit) }
        guard channels.count == 3 else { return nil }
        return Channels(srgbRed: channels[0], green: channels[1], blue: channels[2], alpha: args.alpha)
    }

    /**
     * @brief 解析圆柱色彩模型函数（`hsl()` / `hsla()` / `hwb()`）并转换为 sRGB `Channels`。
     *
     * @param args 已拆分的函数参数。
     * @param hwb 为 `true` 时按 HWB 模型解析，否则按 HSL 模型解析。
     * @return 转换得到的 sRGB 颜色；参数无效时返回 `nil`。
     */
    private static func cylindrical(_ args: Arguments, hwb: Bool) -> Channels? {
        let hue = args.channels[0], second = args.channels[1], third = args.channels[2]
        if args.legacy {
            guard second.contains("%"), third.contains("%") else { return nil }
        }
        guard let turns = hueTurns(hue), let first = component(second, numberScale: 100),
              let last = component(third, numberScale: 100) else { return nil }
        let a = unit(first), b = unit(last)
        if hwb, a + b >= 1 {
            let gray = a / (a + b)
            return Channels(srgbRed: gray, green: gray, blue: gray, alpha: args.alpha)
        }
        let lightness = hwb ? 0.5 : b
        let amplitude = (hwb ? 1 : a) * min(lightness, 1 - lightness)
        func channel(_ offset: Double) -> Double {
            let k = (offset + turns * 12).truncatingRemainder(dividingBy: 12)
            let chromatic = lightness - amplitude * max(-1, min(k - 3, 9 - k, 1))
            return hwb ? a + chromatic * (1 - a - b) : chromatic
        }
        return Channels(srgbRed: channel(0), green: channel(8), blue: channel(4), alpha: args.alpha)
    }

    /**
     * @brief 将色相记号（角度或无单位度数）解析并归一化到 `[0, 1)` 圈数区间。
     *
     * @param token 色相参数子串（支持 `none`）。
     * @return 归一化后的色相圈数；语法非法时返回 `nil`。
     */
    private static func hueTurns(_ token: Substring) -> Double? {
        if token == "none" { return 0 }
        let degrees: Double
        if let angle = CSSNumeric(String(token), dimension: .angle) {
            degrees = angle.resolve(relative: 0, em: 0) * 180 / .pi
        } else if let number = CSSNumeric(String(token), dimension: .number) {
            degrees = number.resolve(relative: 0, em: 0)
        } else { return nil }
        let turns = degrees / 360
        return turns - floor(turns)
    }

    /**
     * @brief 解析数值或百分比形式的单个颜色通道分量。
     *
     * @param token 分量记号子串（支持 `none`，解析为 `0`）。
     * @param numberScale 纯数值分量的归一化除数，默认为 `1`。
     * @param percentageScale 百分比分量的缩放系数，默认为 `1`。
     * @return 归一化后的分数值；无法解析时返回 `nil`。
     */
    private static func component(_ token: Substring, numberScale: Double = 1, percentageScale: Double = 1) -> Double? {
        if token == "none" { return 0 }
        if let amount = CSSNumeric(String(token), dimension: .number) {
            return amount.resolve(relative: 1, em: 0) / numberScale
        }
        return CSSNumeric(String(token), dimension: .percentage).map {
            $0.resolve(relative: 1, em: 0) * percentageScale
        }
    }

    // CSS Color 4, https://www.w3.org/TR/css-color-4/#color-conversion-code
    // Each column is a source primary in extended linear sRGB. D50 sources
    // include Bradford adaptation to D65. Never premultiply or clip here.
    private static func converted(_ profile: Substring, _ input: SIMD3<Double>, alpha: Double) -> Channels? {
        func transform(_ x: SIMD3<Double>, _ y: SIMD3<Double>, _ z: SIMD3<Double>,
                       decode: (Double) -> Double = { $0 }) -> SIMD3<Double> {
            let first = x * decode(input.x)
            let second = y * decode(input.y)
            return first + second + z * decode(input.z)
        }
        let rgb: SIMD3<Double>
        switch profile {
        case "xyz", "xyz-d65":
            rgb = transform(SIMD3(3.24096994190452, -0.96924363628088, 0.05563007969699),
                            SIMD3(-1.53738317757009, 1.87596750150772, -0.20397695888898),
                            SIMD3(-0.49861076029300, 0.04155505740718, 1.05697151424288))
        case "xyz-d50":
            rgb = transform(SIMD3(3.13413585290012, -0.97879547655578, 0.07195539255795),
                            SIMD3(-1.61738599801804, 1.91625437739599, -0.22897675981518),
                            SIMD3(-0.49066221791110, 0.03344287339037, 1.40538603511312))
        case "rec2020":
            // BT.1886 display transfer with zero black lift, not the camera OETF.
            rgb = transform(SIMD3(1.66049100210843, -0.12455047452159, -0.01815076335491),
                            SIMD3(-0.58764113878855, 1.13289989712596, -0.10057889800801),
                            SIMD3(-0.07284986331988, -0.00834942260437, 1.11872966136291)) {
                copysign(pow(abs($0), 2.4), $0)
            }
        case "a98-rgb":
            rgb = transform(SIMD3(1.39835574396078, 0, 0),
                            SIMD3(-0.39835574396078, 1, -0.04292898929447),
                            SIMD3(0, 0, 1.04292898929447)) {
                copysign(pow(abs($0), 563.0 / 256), $0)
            }
        case "prophoto-rgb":
            rgb = transform(SIMD3(2.03436754347780, -0.22882679819539, -0.00855842433666),
                            SIMD3(-0.72763447417336, 1.23175339622623, -0.15326820352831),
                            SIMD3(-0.30673306930444, -0.00292659803084, 1.16182662786497)) {
                abs($0) <= 1.0 / 32 ? $0 / 16 : copysign(pow(abs($0), 1.8), $0)
            }
        default:
            return nil
        }
        guard rgb.x.isFinite, rgb.y.isFinite, rgb.z.isFinite else { return nil }
        return Channels(.linearSRGB, SIMD4(rgb, alpha))
    }

    private static func cieLab(_ parts: Arguments, polar: Bool) -> Channels? {
        let tokens = parts.channels
        guard let lightness = component(tokens[0], percentageScale: 100),
              let second = component(tokens[1], percentageScale: polar ? 150 : 125),
              let third = polar ? hueTurns(tokens[2]) : component(tokens[2], percentageScale: 125) else {
            return nil
        }
        let a = polar ? max(0, second) * cos(third * 2 * .pi) : second
        let b = polar ? max(0, second) * sin(third * 2 * .pi) : third
        func inverse(_ t: Double) -> Double {
            t > 6.0 / 29 ? t * t * t : (116 * t - 16) * 27 / 24389
        }
        let fy = (min(100, max(0, lightness)) + 16) / 116
        let d50 = SIMD3(0.3457 / 0.3585, 1.0, 0.2958 / 0.3585)
        let xyz = d50 * SIMD3(inverse(fy + a / 500), inverse(fy), inverse(fy - b / 200))
        return converted("xyz-d50", xyz, alpha: parts.alpha)
    }

    /**
     * @brief 表示 Oklab 或 Oklch 感知色彩空间下的颜色分量，支持保留缺失分量（`NaN`）与空间互转。
     */
    public struct Perceptual: Sendable {
        /// @brief 四维通道向量（Oklab 为 `(L, a, b, alpha)`，Oklch 为 `(L, C, H_turns, alpha)`；缺失分量以 `.nan` 表示）。
        let channels: SIMD4<Double>
        /// @brief 为 `true` 表示当前采用极坐标 Oklch，为 `false` 表示直角坐标 Oklab。
        let polar: Bool

        /**
         * @brief 按请求的坐标表示返回四维分量向量，必要时执行 Oklab 与 Oklch 互转。
         *
         * @param requested 为 `true` 时输出 Oklch 分量，为 `false` 时输出 Oklab 分量。
         * @return 目标坐标表示下的四维分量向量。
         */
        public func components(polar requested: Bool) -> SIMD4<Double> {
            if polar == requested { return channels }
            let converted: SIMD3<Double>
            if requested {
                converted = Self.lch(fromLab: Self.present(channels))
            } else {
                converted = Self.lab(fromLCH: Self.present(channels))
            }
            return SIMD4(channels.x, converted.y, converted.z, channels.w)
        }

        /// @brief 转换为扩展线性 sRGB 色彩空间下的 `Channels`。
        public var rgb: Channels? {
            let coordinates = Self.present(channels)
            let rgb = Self.linearSRGB(fromLab: polar ? Self.lab(fromLCH: coordinates) : coordinates)
            return Channels(.linearSRGB, SIMD4(rgb.x, rgb.y, rgb.z, channels.w.isNaN ? 0 : channels.w))
        }

        /**
         * @brief 提取前三通道并将缺失的 `NaN` 分量替换为 `0` 以便参与矩阵或三角变换。
         *
         * @param value 四维通道向量。
         * @return 不含 `NaN` 的三维色度向量。
         */
        private static func present(_ value: SIMD4<Double>) -> SIMD3<Double> {
            SIMD3(value.x.isNaN ? 0 : value.x, value.y.isNaN ? 0 : value.y, value.z.isNaN ? 0 : value.z)
        }

        /**
         * @brief 将 D65 白点下的线性 sRGB 颜色转换为 Oklab `(L, a, b)` 坐标。
         *
         * @param rgb 线性 sRGB 三通道向量。
         * @return 对应的 Oklab 坐标向量。
         */
        public static func lab(fromLinearSRGB rgb: SIMD3<Double>) -> SIMD3<Double> {
            let l = cbrt(0.4122214708 * rgb.x + 0.5363325363 * rgb.y + 0.0514459929 * rgb.z)
            let m = cbrt(0.2119034982 * rgb.x + 0.6806995451 * rgb.y + 0.1073969566 * rgb.z)
            let s = cbrt(0.0883024619 * rgb.x + 0.2817188376 * rgb.y + 0.6299787005 * rgb.z)
            return SIMD3(0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                         1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                         0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
        }

        /**
         * @brief 将 Oklab `(L, a, b)` 坐标转换为 D65 线性 sRGB 三通道值。
         *
         * @param lab Oklab 坐标向量。
         * @return 对应的线性 sRGB 向量。
         */
        public static func linearSRGB(fromLab lab: SIMD3<Double>) -> SIMD3<Double> {
            let l = lab.x + 0.3963377774 * lab.y + 0.2158037573 * lab.z
            let m = lab.x - 0.1055613458 * lab.y - 0.0638541728 * lab.z
            let s = lab.x - 0.0894841775 * lab.y - 1.2914855480 * lab.z
            let a = l * l * l, b = m * m * m, c = s * s * s
            return SIMD3(4.0767416621 * a - 3.3077115913 * b + 0.2309699292 * c,
                         -1.2684380046 * a + 2.6097574011 * b - 0.3413193965 * c,
                         -0.0041960863 * a - 0.7034186147 * b + 1.7076147010 * c)
        }

        /**
         * @brief 将 Oklab 直角坐标转换为 Oklch 极坐标 `(L, C, H_turns)`。
         *
         * 当彩度 `C <= 0.000004`（消色差）时，将色相标记为 `.nan`（缺失分量）。
         *
         * @param lab Oklab 坐标向量。
         * @return 对应的 Oklch 坐标向量。
         */
        public static func lch(fromLab lab: SIMD3<Double>) -> SIMD3<Double> {
            let chroma = hypot(lab.y, lab.z)
            let turns = atan2(lab.z, lab.y) / (2 * .pi)
            return SIMD3(lab.x, chroma, chroma <= 0.000004 ? .nan : turns - floor(turns))
        }

        /**
         * @brief 将 Oklch 极坐标 `(L, C, H_turns)` 转换为 Oklab 直角坐标 `(L, a, b)`。
         *
         * @param lch Oklch 坐标向量（`z` 为 `[0, 1)` 圈数表示的色相）。
         * @return 对应的 Oklab 坐标向量。
         */
        public static func lab(fromLCH lch: SIMD3<Double>) -> SIMD3<Double> {
            let angle = lch.z * 2 * .pi
            return SIMD3(lch.x, lch.y * cos(angle), lch.y * sin(angle))
        }
    }

    /**
     * @brief 解析 `oklab(...)` 或 `oklch(...)` 感知颜色函数声明，保留 `none` 缺失分量以供渐变插值使用。
     *
     * @param source CSS 颜色函数字符串。
     * @return 解析成功的 `Perceptual` 实例；语法不匹配或无效时返回 `nil`。
     */
    public static func perceptual(_ source: String) -> Perceptual? {
        guard source.utf8.count <= 4096 else { return nil }
        let value = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let open = value.firstIndex(of: "("), value.last == ")" else { return nil }
        let name = value[..<open]
        guard name == "oklab" || name == "oklch",
              let args = Arguments(value[value.index(after: open)..<value.index(before: value.endIndex)],
                                   allowsCommas: false, count: 3, preserveMissingAlpha: true) else { return nil }
        func parsed(_ token: Substring, scale: Double = 1) -> Double? {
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

    /**
     * @brief 将数值钳制到单位区间 `[0, 1]`。
     *
     * @param value 输入数值。
     * @return 钳制后的结果。
     */
    private static func unit(_ value: Double) -> Double { min(1, max(0, value)) }

    /**
     * @brief 解析 3、4、6 或 8 位十六进制颜色数字串。
     *
     * @param input 去掉 `#` 前缀的十六进制小写子串。
     * @return 对应的 sRGB `Channels`；包含非法字符或位数不符时返回 `nil`。
     */
    private static func hex(_ input: Substring) -> Channels? {
        guard input.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        let length = input.utf8.count
        guard [3, 4, 6, 8].contains(length) else { return nil }
        let digits = length <= 4 ? input.map { "\($0)\($0)" }.joined() : String(input)
        guard let value = UInt32(digits, radix: 16) else { return nil }
        return rgba(digits.count == 6 ? (value << 8) | 255 : value)
    }

    /**
     * @brief 将打包的 `0xRRGGBBAA` 无符号整数转换为 sRGB `Channels`。
     *
     * @param value 按大端 RGBA 字节序打包的颜色值。
     * @return 对应的 sRGB `Channels`。
     */
    private static func rgba(_ value: UInt32) -> Channels {
        func channel(_ shift: Int) -> Double { Double((value >> shift) & 255) / 255 }
        return Channels(srgbRed: channel(24), green: channel(16), blue: channel(8), alpha: channel(0))
    }

    /// @brief `color(...)` 函数支持的预定义色彩空间映射表。
    private static let spaces: [Substring: Space] = [
        "srgb": .extendedSRGB, "srgb-linear": .linearSRGB,
        "display-p3": .displayP3, "display-p3-linear": .linearP3
    ]

    /**
     * @brief 解析结果颜色分量所属的目标色彩空间枚举。
     */
    public enum Space: Sendable {
        /// @brief 标准 sRGB 色彩空间。
        case sRGB
        /// @brief 扩展范围 sRGB 色彩空间（允许超出 `[0, 1]` 的分量值）。
        case extendedSRGB
        /// @brief 线性传输函数的 sRGB 色彩空间。
        case linearSRGB
        /// @brief Display P3 广色域色彩空间。
        case displayP3
        /// @brief 线性传输函数的 Display P3 色彩空间。
        case linearP3
    }

    /**
     * @brief 带色彩空间标识的解析后四通道颜色值。
     */
    public struct Channels: Sendable {
        /// @brief 通道分量所处的色彩空间。
        public let space: Space
        /// @brief 四维颜色分量向量 `(r, g, b, alpha)`。
        public let rgba: SIMD4<Double>

        /**
         * @brief 使用指定色彩空间与四维通道向量构造颜色分量。
         *
         * @param space 颜色分量所属色彩空间。
         * @param rgba 四维颜色分量向量 `(r, g, b, alpha)`。
         */
        fileprivate init(_ space: Space, _ rgba: SIMD4<Double>) {
            self.space = space
            self.rgba = rgba
        }

        /**
         * @brief 使用 sRGB 空间的红、绿、蓝与透明度分量构造颜色分量。
         *
         * @param srgbRed 红色通道分量。
         * @param green 绿色通道分量。
         * @param blue 蓝色通道分量。
         * @param alpha 不透明度分量。
         */
        fileprivate init(srgbRed: Double, green: Double, blue: Double, alpha: Double) {
            self.init(.sRGB, SIMD4(srgbRed, green, blue, alpha))
        }

        /// @brief 转换为可供渲染管线使用的 `CSSColor` 值（必要时将线性 P3 转换为标准 Display P3 传递曲线）。
        var color: CSSColor? {
            let target: ColorSpace
            var components = rgba
            switch space {
            case .sRGB, .extendedSRGB: target = .sRGB
            case .linearSRGB: target = .linearSRGB
            case .displayP3: target = .displayP3
            case .linearP3:
                // GraphicsCore represents Display P3 with its standard transfer curve.
                target = .displayP3
                for i in 0..<3 {
                    let c = rgba[i]
                    let magnitude = abs(c)
                    components[i] = magnitude <= 0.0031308 ? 12.92 * c :
                        copysign(1.055 * pow(magnitude, 1 / 2.4) - 0.055, c)
                }
            }
            return (try? ColorValue(components, in: target)).map(CSSColor.value)
        }
    }

    /// @brief CSS Color 4 标准命名颜色映射表（小写颜色名到 24 位 `0xRRGGBB` 值）。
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
