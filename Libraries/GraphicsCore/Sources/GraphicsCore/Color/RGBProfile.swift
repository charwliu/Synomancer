// Only accept invertible RGB matrix / tone-curve profiles. No platform color
// service is needed to validate this subset or to retain the original bytes.
enum RGBProfile {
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
