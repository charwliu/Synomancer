import Accelerate
import CoreGraphics
import Foundation
@_spi(PDFRendering) import GraphicsCore
@_spi(PDFRendering) import PDFCore

/// Apple conversion of decoded CMYK samples. PDF applies coverage separately.
final class PDFCMYKColorConverter: @unchecked Sendable {
    private let sourceSpace: CGColorSpace
    private let destinationSpace: CGColorSpace
    private let lock = NSLock()
    private var converters: [RasterProfile.Intent: vImageConverter?] = [:]

    static func make(iccData: Data?) -> PDFColorConversion.CMYKConverter? {
        let source: CGColorSpace?
        if let iccData {
            source = CGColorSpace(iccData: iccData as CFData)
        } else {
            source = CGColorSpace(name: CGColorSpace.genericCMYK) ?? CGColorSpaceCreateDeviceCMYK()
        }
        guard let source, let converter = Self(source: source) else { return nil }
        return { try converter.rgba($0, intent: $1) }
    }

    private init?(source: CGColorSpace) {
        guard source.model == .cmyk,
              let destination = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        sourceSpace = source
        destinationSpace = destination
    }

    private func converter(for intent: RasterProfile.Intent) -> vImageConverter? {
        lock.withLock {
            if let cached = converters[intent] { return cached }
            let converter = makeConverter(intent: intent)
            converters.updateValue(converter, forKey: intent)
            return converter
        }
    }

    private func makeConverter(intent: RasterProfile.Intent) -> vImageConverter? {
        let renderingIntent: CGColorRenderingIntent = switch intent {
        case .perceptual: .perceptual
        case .relativeColorimetric: .relativeColorimetric
        case .saturation: .saturation
        case .absoluteColorimetric: .absoluteColorimetric
        }
        guard var source = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: sourceSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), renderingIntent: renderingIntent),
              var destination = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: destinationSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                  renderingIntent: renderingIntent) else { return nil }
        var error: vImage_Error = kvImageNoError
        let converter = vImageConverter_CreateWithCGImageFormat(&source, &destination, nil, vImage_Flags(kvImageNoFlags), &error)?
            .takeRetainedValue()
        return error == kvImageNoError ? converter : nil
    }

    private func rgba(_ data: Data, intent: RasterProfile.Intent) throws -> [UInt8]? {
        try Task.checkCancellation()
        guard data.count.isMultiple(of: 4), let converter = converter(for: intent) else { return nil }
        guard !data.isEmpty else { return [] }
        var pixels = [UInt8](repeating: 255, count: data.count)
        let converted = try data.withUnsafeBytes { input in
            try pixels.withUnsafeMutableBufferPointer { output in
                let batchBytes = 32768 * 4
                for start in stride(from: 0, to: input.count, by: batchBytes) {
                    try Task.checkCancellation()
                    let end = min(start + batchBytes, input.count)
                    let bytes = end - start
                    let width = vImagePixelCount(bytes / 4)
                    var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: input.baseAddress! + start),
                                               height: 1, width: width, rowBytes: bytes)
                    var destination = vImage_Buffer(data: output.baseAddress! + start,
                                                    height: 1, width: width, rowBytes: bytes)
                    let status = vImageConvert_AnyToAny(converter, &source, &destination, nil, vImage_Flags(kvImageDoNotTile))
                    guard status == kvImageNoError else { return false }
                    for index in stride(from: start + 3, to: end, by: 4) { output[index] = 255 }
                }
                return true
            }
        }
        return converted ? pixels : nil
    }
}
