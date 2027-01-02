import Foundation
import os
@_spi(PDFRendering) import GraphicsCore

/// Optional host conversion of decoded PDF color samples.
@_spi(PDFRendering) public enum PDFColorConversion {
    public typealias CMYKConverter = @Sendable (Data, RasterProfile.Intent) throws -> [UInt8]?
    public typealias CMYKFactory = @Sendable (_ iccData: Data?) -> CMYKConverter?

    private struct Driver: Sendable {
        let factory: CMYKFactory
        let deviceCMYK: CMYKConverter?
    }

    private static let driver = OSAllocatedUnfairLock<Driver?>(initialState: nil)

    /// A nil ICC profile requests the host's default DeviceCMYK space.
    public static func installCMYK(_ factory: @escaping CMYKFactory) {
        driver.withLock { if $0 == nil { $0 = Driver(factory: factory, deviceCMYK: factory(nil)) } }
    }

    static var deviceCMYK: CMYKConverter? { driver.withLock { $0?.deviceCMYK } }

    static func cmyk(iccData: Data) -> CMYKConverter? {
        let factory = driver.withLock { $0?.factory }
        return factory?(iccData)
    }
}
