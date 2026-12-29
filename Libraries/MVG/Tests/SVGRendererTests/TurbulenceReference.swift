import Foundation

/// Scalar SVG 1.1 reference for unstitched turbulence and fractal noise.
/// The caller supplies the normalized seed, independently of SVG parsing.
struct TurbulenceReference {
    private let order: [Int]
    private let gradients: [(Double, Double)]

    init(seed: Int) {
        var state = seed
        func random() -> Int {
            // Schrage's form of the Park-Miller generator.
            state = 16807 * (state % 127773) - 2836 * (state / 127773)
            if state < 0 { state += 2147483647 }
            return state
        }
        var gradients = [(Double, Double)]()
        for _ in 0..<1024 {
            let x = Double(random() % 512 - 256)
            let y = Double(random() % 512 - 256)
            let length = hypot(x, y)
            gradients.append(length == 0 ? (0, 0) : (x / length, y / length))
        }
        var order = Array(0..<256)
        for i in (1...255).reversed() { order.swapAt(i, random() % 256) }
        self.order = order
        self.gradients = gradients
    }

    func rgba(x: Double, y: Double, linear: Bool, octaves: Int = 1, fractal: Bool = false) -> [Double] {
        var values = [Double](repeating: 0, count: 4)
        for octave in 0..<octaves {
            let scale = Double(1 << octave)
            let px = x * scale, py = y * scale
            let column = Int(floor(px)), row = Int(floor(py))
            let dx = px - Double(column), dy = py - Double(row)
            let u = dx * dx * (3 - 2 * dx), v = dy * dy * (3 - 2 * dy)
            for c in 0..<4 {
                var sum = 0.0
                for i in 0...1 {
                    for j in 0...1 {
                        let index = order[(order[(column + i) & 255] + row + j) & 255]
                        let (a, b) = gradients[256 * c + index]
                        let dot = a * (dx - Double(i)) + b * (dy - Double(j))
                        sum += dot * (i == 0 ? 1 - u : u) * (j == 0 ? 1 - v : v)
                    }
                }
                values[c] += (fractal ? sum : abs(sum)) / scale
            }
        }
        for c in 0..<4 {
            values[c] = min(1, max(0, fractal ? (values[c] + 1) / 2 : values[c]))
        }
        for c in 0..<3 {
            let t = values[c]
            if linear { values[c] = t <= 0.0031308 ? 12.92 * t : 1.055 * pow(t, 1 / 2.4) - 0.055 }
            values[c] *= values[3]
        }
        return values
    }
}
