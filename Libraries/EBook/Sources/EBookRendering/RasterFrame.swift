import Foundation
@_spi(Reader) import EBook

/// Immutable, tightly packed premultiplied BGRA8 in sRGB. The returned
/// storage owns its bytes independently of the renderer and its cache.
@_spi(Reader) public protocol EBookRasterFrame: Sendable {
    var width: Int { get }
    var height: Int { get }
    func bgraBytes() throws -> NSData
    /// Presentation may keep native row padding to avoid repacking a texture.
    func presentationBytes() throws -> (data: NSData, stride: Int)
}

@_spi(Reader) public extension EBookRasterFrame {
    func presentationBytes() throws -> (data: NSData, stride: Int) {
        (try bgraBytes(), width * 4)
    }
}

@_spi(Reader) public protocol EBookPageFrames: Sendable {
    associatedtype Raster: EBookRasterFrame
    func frame(_ snapshot: EBookFixedPageSnapshot) async throws -> Raster
    func frame(_ snapshot: EBookTextPageSnapshot) async throws -> Raster
    func frame(_ snapshot: EBookTextSpreadSnapshot) async throws -> Raster
    func frame(_ snapshot: EBookFixedViewportSnapshot) async throws -> Raster
    func frame(_ snapshot: EBookTextViewportSnapshot) async throws -> Raster
}

@_spi(Reader) @MainActor public protocol EBookWindowFrames {
    associatedtype Frame: Sendable
    associatedtype Raster: EBookRasterFrame
    func displayFrame(_ frame: Frame) async throws -> Raster
}
