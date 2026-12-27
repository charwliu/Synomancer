/**
 * @file RGBProfile.swift
 * @brief 提供无平台依赖的 RGB 矩阵/色调曲线 ICC 配置文件结构与可逆性校验。
 */

/**
 * @brief ICC RGB 配置文件静态校验器。
 *
 * @note 仅接受可逆的 RGB 矩阵/色调响应曲线（TRC）配置文件子集，无需依赖平台色彩管理服务即可完成校验并安全保留原始字节。
 */
import Foundation
import simd

enum RGBProfile {
    /**
     * @brief 校验给定的 ICC 配置文件字节序列是否符合可逆 RGB 矩阵/TRC 子集规范。
     *
     * @param bytes 原始 ICC 配置文件字节数组，最大允许 4 MiB。
     * @throws ResourceError.limitExceeded 当配置文件大小超过 4 MiB 或标签数量超过 4096 时抛出。
     * @throws ResourceError.invalid 当文件头、标签表布局、非重叠约束、白点、三基色矩阵行列式或 TRC 曲线数据非法时抛出。
     * @throws ResourceError.unsupported 当 ICC 版本、色彩空间、PCS、设备类别或 TRC 标签类型不受支持时抛出。
     */
    static func validate(_ bytes: [UInt8]) throws {
        _ = try parse(bytes)
    }

    fileprivate static func parse(_ bytes: [UInt8]) throws -> RGBTransform.Profile {
        guard bytes.count <= 4 * 1024 * 1024 else { throw ResourceError.limitExceeded }
        func u16(_ i: Int) -> Int { Int(bytes[i]) << 8 | Int(bytes[i + 1]) }
        func u32(_ i: Int) -> Int { u16(i) << 16 | u16(i + 2) }
        func fixed(_ i: Int) -> Double { Double(Int32(truncatingIfNeeded: u32(i))) / 65536 }
        func signature(_ i: Int) -> String {
            String(decoding: bytes[i..<(i + 4)], as: UTF8.self)
        }
        guard bytes.count >= 132, u32(0) == bytes.count, signature(36) == "acsp" else {
            throw ResourceError.invalid
        }
        guard [2, 4].contains(bytes[8]), signature(16) == "RGB ", signature(20) == "XYZ ",
              ["mntr", "scnr", "spac"].contains(signature(12)) else { throw ResourceError.unsupported }
        let count = u32(128)
        guard count <= 4096 else { throw ResourceError.limitExceeded }
        let end = 132 + count * 12
        guard end <= bytes.count else { throw ResourceError.invalid }
        var tags: [String: Range<Int>] = [:]
        for i in stride(from: 132, to: end, by: 12) {
            let name = signature(i), offset = u32(i + 4), size = u32(i + 8)
            guard tags[name] == nil, offset >= end, offset % 4 == 0,
                  size >= 8, offset + size <= bytes.count, u32(offset + 4) == 0 else {
                throw ResourceError.invalid
            }
            tags[name] = offset..<(offset + size)
        }
        // An exact alias (typically three identical TRCs) is legal.
        var last = end
        for range in Set(tags.values).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            guard range.lowerBound >= last else { throw ResourceError.invalid }
            last = range.upperBound
        }
        func xyz(_ name: String) throws -> SIMD3<Double> {
            guard let range = tags[name], range.count == 20,
                  signature(range.lowerBound) == "XYZ " else { throw ResourceError.invalid }
            let i = range.lowerBound + 8
            return SIMD3(fixed(i), fixed(i + 4), fixed(i + 8))
        }
        let r = try xyz("rXYZ"), g = try xyz("gXYZ"), b = try xyz("bXYZ")
        let det = r.x * (g.y * b.z - g.z * b.y) - r.y * (g.x * b.z - g.z * b.x)
            + r.z * (g.x * b.y - g.y * b.x)
        guard det != 0, try xyz("wtpt").min() > 0 else { throw ResourceError.invalid }
        var curves: [RGBTransform.Curve] = []
        for name in ["rTRC", "gTRC", "bTRC"] {
            guard let range = tags[name], range.count >= 12 else { throw ResourceError.invalid }
            let i = range.lowerBound
            switch signature(i) {
            case "curv":
                let n = u32(i + 8)
                guard range.count == 12 + 2 * n else { throw ResourceError.invalid }
                if n == 1, u16(i + 12) == 0 { throw ResourceError.invalid }
                if n > 1 {
                    guard u16(i + 12) < u16(range.upperBound - 2) else { throw ResourceError.invalid }
                    for j in 1..<n where u16(i + 12 + 2 * j) < u16(i + 10 + 2 * j) {
                        throw ResourceError.invalid
                    }
                }
                if n == 0 { curves.append(.power(1)) }
                else if n == 1 { curves.append(.power(Double(u16(i + 12)) / 256)) }
                else { curves.append(.samples((0..<n).map { Double(u16(i + 12 + 2 * $0)) / 65535 })) }
            case "para":
                let kind = u16(i + 8)
                guard let size = [0: 16, 3: 32, 4: 40][kind] else { throw ResourceError.unsupported }
                guard range.count == size, fixed(i + 12) > 0 else { throw ResourceError.invalid }
                if kind != 0 {
                    let a = fixed(i + 16), b = fixed(i + 20), c = fixed(i + 24), d = fixed(i + 28)
                    guard a > 0, c > 0, (0...1).contains(d), a * d + b >= 0 else {
                        throw ResourceError.invalid
                    }
                    curves.append(.parametric(fixed(i + 12), a, b, c, d,
                                              kind == 4 ? fixed(i + 32) : 0, kind == 4 ? fixed(i + 36) : 0))
                } else { curves.append(.power(fixed(i + 12))) }
            default: throw ResourceError.unsupported
            }
        }
        return RGBTransform.Profile(matrix: .init(columns: (r, g, b)), curves: curves)
    }
}

/// RGB matrix/TRC transform using native D65 for built-ins and the D50 connection space for ICC profiles.
@_spi(Rendering) public struct RGBTransform: Sendable {
    fileprivate enum Curve: Sendable {
        case power(Double)
        case parametric(Double, Double, Double, Double, Double, Double, Double)
        case samples([Double])

        func evaluate(_ v: Double, inverse: Bool) -> Double {
            let x = abs(v)
            let y: Double
            switch self {
            case .power(let g): y = pow(x, inverse ? 1 / g : g)
            case let .parametric(g, a, b, c, d, e, f):
                if inverse {
                    y = x < c * d + f ? (x - f) / c : (pow(max(0, x - e), 1 / g) - b) / a
                } else {
                    y = x < d ? c * x + f : pow(a * x + b, g) + e
                }
            case .samples(let table):
                let last = table.count - 1
                if inverse {
                    var lo = 0, hi = last
                    while hi - lo > 1 {
                        let mid = (lo + hi) / 2
                        if table[mid] < x { lo = mid } else { hi = mid }
                    }
                    let span = table[hi] - table[lo]
                    let t = span > 0 ? min(1, max(0, (x - table[lo]) / span)) : 0
                    y = (Double(lo) + t) / Double(last)
                } else {
                    let position = min(1, x) * Double(last)
                    let i = min(last - 1, Int(position))
                    y = table[i] + (table[i + 1] - table[i]) * (position - Double(i))
                }
            }
            return v < 0 ? -y : y
        }
    }

    fileprivate struct Profile: Sendable {
        let matrix: simd_double3x3
        let curves: [Curve]
        static func resolve(_ space: ColorSpace) throws -> Profile {
            if case .icc(let bytes) = space { return try RGBProfile.parse(bytes) }
            let srgb = simd_double3x3(columns: (.init(0.4360747, 0.2225045, 0.0139322),
                .init(0.3850649, 0.7168786, 0.0971045), .init(0.1430804, 0.0606169, 0.7141733)))
            let p3 = simd_double3x3(columns: (.init(0.515102, 0.241182, -0.001049),
                .init(0.291965, 0.692236, 0.041881), .init(0.157153, 0.066581, 0.784378)))
            let gamma = Curve.parametric(2.4, 1 / 1.055, 0.055 / 1.055, 1 / 12.92, 0.04045, 0, 0)
            return Profile(matrix: space == .displayP3 ? p3 : srgb,
                           curves: Array(repeating: space == .linearSRGB ? .power(1) : gamma, count: 3))
        }
    }

    private let from, to: [Curve]
    private let matrix: simd_double3x3

    public init(from source: ColorSpace, to destination: ColorSpace) throws {
        let input = try Profile.resolve(source), output = try Profile.resolve(destination)
        // Both built-in gamuts share D65. Independently rounded D50 profiles
        // introduce cross-talk near black, amplified by the output transfer curve.
        switch (source, destination) {
        case (.icc, _), (_, .icc):
            matrix = output.matrix.inverse * input.matrix
        default:
            matrix = Self.d65(destination).inverse * Self.d65(source)
        }
        from = input.curves
        to = output.curves
    }

    // Linear RGB → XYZ, columns derived from primary xy and D65 (0.3127, 0.3290).
    private static func d65(_ space: ColorSpace) -> simd_double3x3 {
        if space == .displayP3 {
            return .init(columns: (.init(0.4865709486482162, 0.2289745640697488, 0),
                                   .init(0.2656676931690931, 0.6917385218365064, 0.0451133818589026),
                                   .init(0.1982172852343625, 0.0792869140937450, 1.043944368900976)))
        }
        return .init(columns: (.init(0.4123907992659595, 0.2126390058715104, 0.0193308187155919),
                               .init(0.3575843393838780, 0.7151686787677560, 0.1191947797946260),
                               .init(0.1804807884018343, 0.0721923153607337, 0.9505321522496606)))
    }

    public func convert(_ value: SIMD3<Double>) throws -> SIMD3<Double> {
        var rgb = value
        for i in 0..<3 {
            guard value[i].isFinite else { throw ResourceError.invalid }
            rgb[i] = from[i].evaluate(value[i], inverse: false)
        }
        rgb = matrix * rgb
        for i in 0..<3 {
            guard rgb[i].isFinite else { throw ResourceError.invalid }
            rgb[i] = to[i].evaluate(rgb[i], inverse: true)
            guard rgb[i].isFinite else { throw ResourceError.invalid }
        }
        return rgb
    }
}
