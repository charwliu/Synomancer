import CoreGraphics
import Foundation
@_spi(PDFRendering) @testable import PDFCore
import XCTest
import zlib

final class PageImageSourceTests: XCTestCase {
    private func compressed(_ raw: Data) throws -> Data {
        var length = compressBound(uLong(raw.count))
        var bytes = [UInt8](repeating: 0, count: Int(length))
        let status = raw.withUnsafeBytes {
            compress(&bytes, &length, $0.bindMemory(to: Bytef.self).baseAddress, uLong(raw.count))
        }
        XCTAssertEqual(status, Z_OK)
        return Data(bytes.prefix(Int(length)))
    }

    func testBoundedRowsAndChecksum() throws {
        let w = 511, h = 633
        let raw = Data((0..<(w * h * 3)).map { UInt8(truncatingIfNeeded: $0) })
        let encoded = try compressed(raw)
        func decode(_ input: Data, height: Int, output: (Int, Int)) throws -> Data {
            try PageImageSource.inflate(input, width: w, height: height, channels: 3, output: output)
        }
        XCTAssertEqual(try decode(encoded, height: h, output: (w, h)), raw)
        let small = try decode(encoded, height: h, output: (17, 29))
        var expected = Data()
        for y in 0..<29 {
            for x in 0..<17 {
                let index = ((2 * y + 1) * h / 58 * w + (2 * x + 1) * w / 34) * 3
                expected.append(raw[index..<(index + 3)])
            }
        }
        XCTAssertEqual(small, expected)
        XCTAssertThrowsError(try decode(encoded.dropLast(), height: h, output: (1, 1)))
        XCTAssertThrowsError(try decode(encoded, height: h - 1, output: (1, 1)))
        XCTAssertThrowsError(try decode(encoded, height: h + 1, output: (1, 1)))
    }

    @MainActor func testPageLocalImageSource() async throws {
        let raw = Data(repeating: 72, count: 512 * 512)
        let encoded = try compressed(raw)
        let marker = String(repeating: "x", count: encoded.count)
        let image = """
        << /Type /XObject /Subtype /Image /Width 512 /Height 512 /BitsPerComponent 8
           /ColorSpace /DeviceGray /Filter /FlateDecode /Length \(encoded.count) >>
        stream
        \(marker)
        endstream
        """
        var data = fixture("q 50 0 0 40 10 10 cm /M Do Q",
                           annotation: "/Resources << /XObject << /M 10 0 R >> >>", extraObjects: [image])
        data.replaceSubrange(try XCTUnwrap(data.range(of: Data(marker.utf8))), with: encoded)
        let document = try openReadingSource(data, password: nil)
        let source = PageImageSource(document: document, data: data)
        let page = try XCTUnwrap(document.page(at: 1))
        let resources = try XCTUnwrap(dict(try XCTUnwrap(page.dictionary), "Resources"))
        let table = try XCTUnwrap(dict(resources, "XObject"))
        let info = try XCTUnwrap(CGPDFStreamGetDictionary(try XCTUnwrap(stream(table, "M"))))
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try source.samples(page, key: "M", info: info, width: 512, height: 512,
                                       channels: 1, output: (512, 512))
                XCTFail("Expected cancellation during the first lookup")
            } catch is CancellationError {}
        }
        try await cancelled.value
        XCTAssertEqual(try source.samples(page, key: "M", info: info, width: 512, height: 512,
                                          channels: 1, output: (512, 512)), raw)
        let other = try openReadingSource(data, password: nil)
        XCTAssertNil(try source.samples(try XCTUnwrap(other.page(at: 1)), key: "M", info: info,
                                        width: 512, height: 512, channels: 1, output: (512, 512)))
    }
}
