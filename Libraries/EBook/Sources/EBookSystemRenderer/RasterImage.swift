import CoreGraphics
import Foundation
@_spi(Reader) import EBook
@_spi(Reader) import EBookRendering

@_spi(Reader) public extension EBookRasterFrame {
    func systemImage() throws -> CGImage {
        guard width > 0, height > 0, width <= 16384, height <= 16384 else {
            throw EBookFallbackReason.budget
        }
        let (data, stride) = try presentationBytes()
        let flags = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard stride >= width * 4, stride <= data.length / height,
              let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: stride, space: space, bitmapInfo: .init(rawValue: flags),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw EBookFallbackReason.gpu }
        return image
    }
}

@_spi(Reader) public extension EBookPageFrames {
    func render(_ snapshot: EBookFixedPageSnapshot) async throws -> CGImage {
        try await frame(snapshot).systemImage()
    }

    func render(_ snapshot: EBookTextPageSnapshot) async throws -> CGImage {
        try await frame(snapshot).systemImage()
    }

    func render(_ snapshot: EBookTextSpreadSnapshot) async throws -> CGImage {
        try await frame(snapshot).systemImage()
    }

    func render(_ snapshot: EBookFixedViewportSnapshot) async throws -> CGImage {
        try await frame(snapshot).systemImage()
    }

    func render(_ snapshot: EBookTextViewportSnapshot) async throws -> CGImage {
        try await frame(snapshot).systemImage()
    }
}

@_spi(Reader) public extension EBookWindowFrames {
    func display(_ frame: Frame) async throws -> CGImage {
        try await displayFrame(frame).systemImage()
    }
}
