import Foundation
import GraphicsCore

/// SVG 1.1's seeded lattice, packed with one SIMD lane per output channel.
struct TurbulenceTable {
    let permutation: [UInt32]
    let x, y: [SIMD4<Float>]

    init(seed: Int64) throws {
        let size = 256
        var state = seed
        func next() -> Int {
            state = (state * 16807) % 2_147_483_647
            return Int(state)
        }

        var permutation = (0..<size).map(UInt32.init)
        var x = [SIMD4<Float>](repeating: .zero, count: size)
        var y = x
        for channel in 0..<4 {
            try Task.checkCancellation()
            for index in 0..<size {
                let gx = Double(next() % (2 * size) - size)
                let gy = Double(next() % (2 * size) - size)
                let length = hypot(gx, gy)
                // The zero vector must remain finite without advancing the sequence.
                if length > 0 {
                    x[index][channel] = Float(gx / length)
                    y[index][channel] = Float(gy / length)
                }
            }
        }
        for index in (1..<size).reversed() {
            permutation.swapAt(index, next() % size)
        }
        self.permutation = permutation
        self.x = x
        self.y = y
    }
}

extension SceneBuilder {
    func turbulence(_ attributes: [String: String], map: Affine2D,
                    tile: Rect2D, visible: Rect2D) throws -> SVGTurbulence? {
        guard visible.size.width > 0, visible.size.height > 0, map.a > 0, map.d > 0 else { return nil }
        let frequencies = try svgNumbers(attributes["baseFrequency"] ?? "", limit: 2)
        let x = frequencies.first ?? 0
        let y = frequencies.last ?? x
        guard x >= 0, y >= 0 else { return nil }
        let rawOctaves = attributes["numOctaves"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let octaves = rawOctaves.flatMap(Double.init) ?? 1
        guard octaves.isFinite else { throw SVGError.invalidGeometry }
        let requested = octaves.rounded(.towardZero) == octaves ? octaves : 1
        guard requested >= 0 else { return nil }
        let levels = Int(min(requested, 9))
        let fractal = attributes["type"] == "fractalNoise"
        if !fractal, (levels == 0 || (x == 0 && y == 0)) { return nil }

        let maxSeed: Int64 = 2_147_483_646
        let rawSeed = attributes["seed"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let seed = rawSeed.flatMap(Double.init) ?? 0
        guard seed.isFinite else { throw SVGError.invalidGeometry }
        let integerSeed = seed.rounded(.towardZero)
        let boundedSeed = integerSeed <= 0
            ? 1 - Int64(integerSeed.truncatingRemainder(dividingBy: Double(maxSeed)))
            : Int64(min(integerSeed, Double(maxSeed)))

        var frequency = SIMD2(x / map.a, y / map.d)
        let origin = SIMD2(map.tx, map.ty)
        var period = SIMD2<Int32>.zero
        var stitchOrigin = SIMD2<Int32>.zero
        // Bound the lattice so the GPU can index each octave without overflow
        // and preserve subpixel precision in its floating-point coordinates.
        let limit = 65_536.0 / Double(1 << max(0, levels - 1))
        let visibleStart = SIMD2(visible.origin.x, visible.origin.y) - origin
        let visibleSize = SIMD2(visible.size.width, visible.size.height)
        let tileStart = SIMD2(tile.origin.x, tile.origin.y) - origin
        let tileSize = SIMD2(tile.size.width, tile.size.height)
        for axis in 0..<2 {
            if attributes["stitchTiles"] == "stitch", frequency[axis] > 0 {
                let cycles = tileSize[axis] * frequency[axis]
                guard cycles.isFinite, cycles <= limit else { throw SVGError.limitExceeded }
                let lo = floor(cycles), hi = ceil(cycles)
                let adjusted = lo > 0 && cycles / lo < hi / cycles ? lo : hi
                frequency[axis] = adjusted / tileSize[axis]
                let start = floor(tileStart[axis] * frequency[axis])
                guard abs(start) <= limit else { throw SVGError.limitExceeded }
                period[axis] = Int32(adjusted)
                stitchOrigin[axis] = Int32(start)
            }
            let start = visibleStart[axis] * frequency[axis]
            let end = (visibleStart[axis] + visibleSize[axis]) * frequency[axis]
            guard abs(start) <= limit, abs(end) <= limit else { throw SVGError.limitExceeded }
        }
        let table: TurbulenceTable
        if let existing = turbulenceTables[boundedSeed] {
            table = existing
        } else {
            let bytes = 256 * (MemoryLayout<UInt32>.stride + 2 * MemoryLayout<SIMD4<Float>>.stride)
            guard bytes <= surfaceBytes else { throw SVGError.limitExceeded }
            surfaceBytes -= bytes
            table = try TurbulenceTable(seed: boundedSeed)
            turbulenceTables[boundedSeed] = table
        }
        return .init(table: table.permutation, gradientX: table.x, gradientY: table.y,
                     frequency: frequency, origin: origin, stitchOrigin: stitchOrigin, period: period,
                     octaves: levels, fractal: fractal, area: visible)
    }
}
