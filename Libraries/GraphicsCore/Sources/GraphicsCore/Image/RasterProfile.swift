internal import CImageCodec
import Foundation

/// A reusable color transform. The lock protects Little CMS's lazy transform cache.
@_spi(PDFRendering) public final class RasterProfile: @unchecked Sendable {
    public enum Intent: Int32, Sendable {
        case perceptual, relativeColorimetric, saturation, absoluteColorimetric
    }

    public let numberOfComponents: Int
    private let handle: OpaquePointer?
    private let lock = NSLock()
    private let calibration: Calibration?

    private struct Calibration {
        let white, black, gamma, matrix: [Double]
    }

    public init?(iccData: Data, channels: Int) {
        guard [1, 3, 4].contains(channels),
              let profile = iccData.withUnsafeBytes({
                  gc_profile_open($0.bindMemory(to: UInt8.self).baseAddress, $0.count, Int32(channels))
              }) else { return nil }
        handle = profile
        numberOfComponents = channels
        calibration = nil
    }

    deinit { if let handle { gc_profile_close(handle) } }

    private init(components: Int) {
        numberOfComponents = components
        calibration = nil
        handle = nil
    }

    public static let deviceRGB = RasterProfile(components: 3)

    public static let deviceCMYK: RasterProfile = {
        #if os(macOS)
        let path = "/System/Library/ColorSync/Profiles/Generic CMYK Profile.icc"
        if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let profile = RasterProfile(iccData: data, channels: 4) { return profile }
        #endif
        return RasterProfile(components: 4)
    }()

    public init?(white: [Double], black: [Double], gamma: [Double], matrix: [Double] = []) {
        guard white.count == 3, black.count == 3, white[1] == 1,
              white.allSatisfy({ $0.isFinite && $0 > 0 }),
              black.allSatisfy({ $0.isFinite && $0 >= 0 }),
              gamma.allSatisfy({ $0.isFinite && $0 > 0 }), matrix.allSatisfy(\.isFinite),
              (gamma.count == 1 && matrix.isEmpty) || (gamma.count == 3 && matrix.count == 9)
        else { return nil }
        handle = nil
        numberOfComponents = gamma.count
        calibration = Calibration(white: white, black: black, gamma: gamma, matrix: matrix)
    }

    public func rgb(_ values: [Double], intent: Intent) throws -> [Double] {
        guard values.count == numberOfComponents, values.allSatisfy({ (0...1).contains($0) })
        else { throw GraphicsValueError.outOfRange }
        if let c = calibration {
            let linear = values.indices.map { pow(values[$0], c.gamma[$0]) }
            let xyz = (0..<3).map { i -> Double in
                let v: Double
                if linear.count == 1 { v = linear[0] }
                else {
                    let sum = c.matrix[i] * linear[0] + c.matrix[i+3] * linear[1] + c.matrix[i+6] * linear[2]
                    v = sum / c.white[i]
                }
                let floor = c.black[i] / c.white[i]
                return (floor + (1 - floor) * v) * [0.95047, 1, 1.08883][i]
            }
            let x = xyz[0], y = xyz[1], z = xyz[2]
            let rgb = [3.2404542*x - 1.5371385*y - 0.4985314*z,
                       -0.969266*x + 1.8760108*y + 0.041556*z,
                       0.0556434*x - 0.2040259*y + 1.0572252*z]
            guard rgb.allSatisfy(\.isFinite) else { throw GraphicsValueError.outOfRange }
            return rgb.map { min(1, max(0, $0 <= 0.0031308 ? 12.92 * $0 : 1.055 * pow($0, 1 / 2.4) - 0.055)) }
        }
        if handle == nil {
            if numberOfComponents == 3 { return values }
            return values.prefix(3).map { (1 - $0) * (1 - values[3]) }
        }
        return try rgba(Data(values.map { UInt8(($0 * 255).rounded()) }), intent: intent)
            .prefix(3).map { Double($0) / 255 }
    }

    public func rgba(_ data: Data, intent: Intent) throws -> [UInt8] {
        let n = numberOfComponents, count = data.count / n
        guard data.count % n == 0, count <= Int.max / 4 else { throw GraphicsValueError.outOfRange }
        try Task.checkCancellation()
        var pixels = [UInt8](repeating: 255, count: 4 * count)
        guard count > 0 else { return pixels }
        try data.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: UInt8.self)
            try pixels.withUnsafeMutableBufferPointer { dst in
                for start in stride(from: 0, to: count, by: 32768) {
                    try Task.checkCancellation()
                    let batch = min(count - start, 32768)
                    if let handle {
                        let ok = lock.withLock {
                            gc_profile_rgb(handle, intent.rawValue, src.baseAddress! + start * n,
                                           batch, dst.baseAddress! + start * 4)
                        }
                        guard ok != 0 else { throw GraphicsValueError.outOfRange }
                    } else {
                        for i in start..<(start + batch) {
                            let components = (0..<n).map { Double(src[i*n+$0]) / 255 }
                            let result = try rgb(components, intent: intent)
                            for j in 0..<3 { dst[i*4+j] = UInt8((result[j] * 255).rounded()) }
                        }
                    }
                }
            }
        }
        return pixels
    }
}
