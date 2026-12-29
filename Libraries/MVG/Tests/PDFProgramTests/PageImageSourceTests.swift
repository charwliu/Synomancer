import Metal
import PDFRenderer
import QuartzCore
@_spi(PDFRendering) import GraphicsCore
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

extension PageImageSourceTests {
    // A baseline grayscale JPEG. DC differences alternate +32 and -32,
    // quantizer 8, AC all zero. Each block therefore has intensity 160 or 128.
    private func stripes(_ w: Int, _ h: Int) -> Data {
        func word(_ n: Int) -> [UInt8] { [UInt8(n >> 8), UInt8(n & 255)] }
        var bytes: [UInt8] = [255, 216, 255, 219, 0, 67, 0]
        bytes += Array(repeating: 8, count: 64)
        bytes += [255, 192, 0, 11, 8] + word(h) + word(w) + [1, 1, 17, 0]
        for table in [UInt8(0), 16] {
            bytes += [255, 196, 0, 20, table, 1]
            bytes += Array(repeating: 0, count: 15)
            bytes.append(table == 0 ? 6 : 0)
        }
        bytes += [255, 218, 0, 8, 1, 1, 0, 0, 63, 0]
        for _ in 0..<(w / 16 * (h / 8)) { bytes += [64, 62] }
        return Data(bytes + [255, 217])
    }

    private func book(_ encoded: Data, filter: String, w: Int, h: Int, gray: Bool,
                      matrix: String = "80 0 0 60 8 10", extra: String = "") throws -> Data {
        let marker = String(repeating: "x", count: encoded.count)
        let image = """
        << /Type /XObject /Subtype /Image /Width \(w) /Height \(h) /BitsPerComponent 8
           /ColorSpace /\(gray ? "DeviceGray" : "DeviceRGB") /Filter \(filter) \(extra) /Length \(encoded.count) >>
        stream
        \(marker)
        endstream
        """
        var data = fixture("q \(matrix) cm /M Do Q",
            annotation: "/Resources << /XObject << /M 10 0 R >> >>", extraObjects: [image])
        data.replaceSubrange(try XCTUnwrap(data.range(of: Data(marker.utf8))), with: encoded)
        return data
    }

    private func raster(_ data: Data, pixels: CGSize?) throws -> GraphicsCore.ImageResource {
        let doc = try openReadingSource(data, password: nil)
        let page = try XCTUnwrap(doc.page(at: 1))
        let source = PageImageSource(document: doc, data: data)
        let program = try PageProgram(page: page, geometry: PageGeometry(page), cache: PageFontCache(),
                                      pixels: pixels, imageSource: source)
        return try XCTUnwrap(program.resources.images.values.first)
    }

    @MainActor func testAlignedTargetDecoding() async throws {
        for jpeg in [true, false] {
            let w = jpeg ? 4096 : 2048, h = w / 2
            let dx = jpeg ? 256 : 512, dy = dx / 2
            let size = CGSize(width: dx, height: dy)
            let filter = jpeg ? "/DCTDecode" : "/FlateDecode"
            var encoded: Data
            if jpeg {
                encoded = stripes(w, h)
            } else {
                // Both axes change at adjacent texels. Exact ties must select
                // source (4x+1, 4y+1), never the next column or row.
                var row = Data()
                for x in 0..<w { row.append(contentsOf: [UInt8(x % 251), 0, 99]) }
                var raw = Data()
                for y in 0..<h {
                    for i in stride(from: 1, to: row.count, by: 3) { row[i] = UInt8(y % 239) }
                    raw.append(row)
                }
                encoded = try compressed(raw)
            }
            var reference = [UInt32]()
            for native in [true, false] {
                let data = try book(encoded, filter: native ? "[\(filter)]" : filter, w: w, h: h, gray: jpeg)
                let t = CACurrentMediaTime()
                let image = try raster(data, pixels: size)
                let decode = (CACurrentMediaTime() - t) * 1000
                XCTAssertEqual(image.width, native ? w : dx)
                XCTAssertEqual(image.height, native ? h : dy)
                try await PDFMetalDocument.waitForPrewarm()
                let renderer = try PDFMetalDocument(data: data)
                let start = CACurrentMediaTime()
                let tile = try await renderer.render(page: 1, pixels: size)
                let cold = (CACurrentMediaTime() - start) * 1000
                let usage = await renderer.usage()
                var output = [UInt32](repeating: 0, count: dx * dy)
                tile.texture.getBytes(&output, bytesPerRow: dx * 4, from: MTLRegionMake2D(0, 0, dx, dy), mipmapLevel: 0)
                if native { reference = output } else {
                    XCTAssertNil(output.indices.first { output[$0] != reference[$0] })
                    XCTAssertLessThan(usage.peakGPUBytes, w * h * 4)
                }
                XCTAssertNil(output.indices.first { i in
                    let red = UInt32((4 * (i % dx) + 1) % 251)
                    let green = UInt32((4 * (i / dx) + 1) % 239)
                    return output[i] != (jpeg ? 0xffa0a0a0 : (0xff000063 | red << 16 | green << 8))
                })
                print("image stage4 jpeg=\(jpeg) native=\(native) rgba=\(image.bytes.count) peak=\(usage.peakGPUBytes) decode_ms=\(decode) first_ms=\(cold)")
            }
        }
    }

    func testTargetJPEGValidation() throws {
        let large = try book(stripes(6144, 3072), filter: "/DCTDecode", w: 6144, h: 3072, gray: true)
        let reduced = try raster(large, pixels: CGSize(width: 384, height: 192))
        XCTAssertEqual(reduced.bytes.count, 384 * 192 * 4)
        let data = stripes(1024, 512)
        let size = CGSize(width: 128, height: 64)
        let pdf = try book(data, filter: "/DCTDecode", w: 1024, h: 512, gray: true)
        XCTAssertEqual(try raster(pdf, pixels: nil).width, 1024)
        XCTAssertEqual(try raster(pdf, pixels: size).width, 128)
        let shifted = try book(data, filter: "/DCTDecode", w: 1024, h: 512, gray: true, matrix: "80 0 0 60 8.25 10")
        XCTAssertEqual(try raster(shifted, pixels: size).width, 1024)
        func decode(_ bytes: Data, _ width: Int) -> Data? {
            bytes.withUnsafeBytes {
                ImageDecoder.jpegSamples($0, width: 1024, height: 512, components: 1,
                                         transform: nil, target: (width, 64))?.samples
            }
        }
        XCTAssertNil(decode(data.dropLast(2), 128))
        XCTAssertNil(decode(data, 1025))
        XCTAssertNil(decode(data, 0))
        let selected = try XCTUnwrap(decode(data, 137))
        XCTAssertNil(selected.indices.first { i in
            let x = (((i % 137) * 2 + 1) * 512 - 1) / 137
            return selected[i] != (x / 8 % 2 == 0 ? 160 : 128)
        })
    }
}
