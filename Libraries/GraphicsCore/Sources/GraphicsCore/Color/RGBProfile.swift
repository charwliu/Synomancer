/**
 * @file RGBProfile.swift
 * @brief 提供无平台依赖的 RGB 矩阵/色调曲线 ICC 配置文件结构与可逆性校验。
 */

/**
 * @brief ICC RGB 配置文件静态校验器。
 *
 * @note 仅接受可逆的 RGB 矩阵/色调响应曲线（TRC）配置文件子集，无需依赖平台色彩管理服务即可完成校验并安全保留原始字节。
 */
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
            case "para":
                let kind = u16(i + 8)
                guard let size = [0: 16, 3: 32, 4: 40][kind] else { throw ResourceError.unsupported }
                guard range.count == size, fixed(i + 12) > 0 else { throw ResourceError.invalid }
                if kind != 0 {
                    let a = fixed(i + 16), b = fixed(i + 20), c = fixed(i + 24), d = fixed(i + 28)
                    guard a > 0, c > 0, (0...1).contains(d), a * d + b >= 0 else {
                        throw ResourceError.invalid
                    }
                }
            default: throw ResourceError.unsupported
            }
        }
    }
}
