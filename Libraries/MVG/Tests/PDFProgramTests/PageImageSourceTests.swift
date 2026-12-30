import Metal
@_spi(PDFReplay) import MVG
@_spi(Startup) @_spi(PDFReplay) import PDFRenderer
import QuartzCore
@_spi(PDFRendering) import GraphicsCore
import CoreGraphics
import Foundation
@_spi(PDFRendering) @testable import PDFCore
import XCTest
import zlib

final class PageImageSourceTests: XCTestCase {
    @MainActor func testPresentationProbeReusesQueueButNotCommandBuffers() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let disabled = PresentationProbe(policy: .disabled)
        XCTAssertNil(disabled.queue(for: device))
        XCTAssertEqual(disabled.creations, 0)
        XCTAssertEqual(disabled.creationSeconds, 0)

        let probe = PresentationProbe()
        let first = try XCTUnwrap(probe.queue(for: device)?.makeCommandBuffer())
        first.commit()
        first.waitUntilCompleted()
        XCTAssertEqual(first.status, .completed)
        let retry = try XCTUnwrap(probe.queue(for: device)?.makeCommandBuffer())
        XCTAssertTrue(first.commandQueue === retry.commandQueue)
        XCTAssertFalse(first === retry)
        XCTAssertEqual(probe.creations, 1)
        probe.finish()
        let next = try XCTUnwrap(probe.queue(for: device))
        XCTAssertFalse(next === first.commandQueue)
        XCTAssertEqual(probe.creations, 2)

        let control = PresentationProbe(policy: .fresh)
        let a = try XCTUnwrap(control.queue(for: device))
        let b = try XCTUnwrap(control.queue(for: device))
        XCTAssertFalse(a === b)
        XCTAssertEqual(control.creations, 2)
        XCTAssertFalse(a === first.commandQueue)
    }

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

extension PageImageSourceTests {
    @MainActor func testEarlyVisibilityAndPan() async throws {
        // Page space is 80 x 60, crop origin (8,10), device scale 16.
        let encoded = stripes(2048, 1024)
        let marker = String(repeating: "x", count: encoded.count)
        let image = """
        << /Type /XObject /Subtype /Image /Width 2048 /Height 1024 /BitsPerComponent 8
        /ColorSpace /DeviceGray /Filter [/DCTDecode] /Length \(encoded.count) >>
        stream
        \(marker)
        endstream
        """
        let curves = String(repeating: "60 40 m 66 65 70 30 82 50 c f\n", count: 2048)
        let content = """
        \(curves)
        q 32 0 0 16 56 54 cm /M Do Q
        q 10 42 18 25 re W n 1 0 0 rg 8 10 80 60 re f Q
        0 0 1 RG 4 w 25 70 m 25 10 l S
        """
        var data = fixture(content, annotation: "/Resources << /XObject << /M 10 0 R >> >>", extraObjects: [image])
        data.replaceSubrange(try XCTUnwrap(data.range(of: Data(marker.utf8))), with: encoded)
        let size = CGSize(width: 1280, height: 960)
        let left = CGRect(x: 0, y: 0, width: 256, height: 256)
        let right = left.offsetBy(dx: 768, dy: 0)
        try await PDFMetalDocument.waitForPrewarm()
        let doc = try PDFMetalDocument(data: data)
        let start = CACurrentMediaTime()
        let first = try await doc.render(page: 1, pixels: size, region: left)
        let ms = (CACurrentMediaTime() - start) * 1000
        let peak = await doc.usage().peakGPUBytes
        print("visibility stats first_ms=\(ms) peak=\(peak)")
        let second = try await doc.render(page: 1, pixels: size, region: right)
        let full = try await PDFMetalDocument(data: data).render(page: 1, pixels: size)
        for (tile, rect) in [(first, left), (second, right)] {
            var bytes = [UInt32](repeating: 0, count: 256 * 256)
            var crop = bytes
            tile.texture.getBytes(&bytes, bytesPerRow: 1024, from: MTLRegionMake2D(0, 0, 256, 256), mipmapLevel: 0)
            full.texture.getBytes(&crop, bytesPerRow: 1024, from: MTLRegionMake2D(Int(rect.minX), 0, 256, 256), mipmapLevel: 0)
            XCTAssertNil(bytes.indices.first { bytes[$0] != crop[$0] })
            XCTAssertNil(bytes.indices.first { i in
                let x = i % 256, y = i / 256
                let expected: UInt32
                if rect == left {
                    expected = x >= 240 ? 0xff0000ff : (x >= 32 && y >= 48 ? 0xffff0000 : 0xffffffff)
                } else {
                    expected = x / 2 % 2 == 0 ? 0xffa0a0a0 : 0xff808080
                }
                return bytes[i] != expected
            })
        }
        let source = try openReadingSource(data, password: nil)
        let page = try XCTUnwrap(source.page(at: 1))
        func program(_ region: CGRect?) throws -> PageProgram {
            try PageProgram(page: page, geometry: PageGeometry(page), cache: PageFontCache(),
                            pixels: size, visiblePixels: region)
        }
        let local = try program(left)
        XCTAssertEqual(local.omittedImageCount, 1)
        XCTAssertEqual(local.omittedPathCount, 2048)
        XCTAssertTrue(local.resources.images.isEmpty)
        let whole = try program(nil)
        XCTAssertEqual(whole.resources.images.values.first?.bytes.count, 8 << 20)
        XCTAssertEqual(whole.commands.count - local.commands.count, 2049)
    }

    @MainActor func testOffscreenMosaicPreservesFractionalSnap() async throws {
        // The rightmost tile is not needed, but its frame completes the grid.
        let content = """
        q 26.6 0 0 60 8 10 cm /M Do Q
        q 26.6 0 0 60 34.6 10 cm /M Do Q
        q 26.8 0 0 60 61.2 10 cm /M Do Q
        """
        let image = """
        << /Type /XObject /Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8
        /ColorSpace /DeviceGray /Length 1 >>
        stream
        A
        endstream
        """
        let data = fixture(content, annotation: "/Resources << /XObject << /M 10 0 R >> >>", extraObjects: [image])
        let doc = try PDFMetalDocument(data: data)
        let size = CGSize(width: 320, height: 240)
        let region = CGRect(x: 80, y: 32, width: 64, height: 64)
        let tile = try await doc.render(page: 1, pixels: size, region: region)
        let whole = try await doc.render(page: 1, pixels: size)
        var bytes = [UInt32](repeating: 0, count: 4096)
        var crop = bytes
        tile.texture.getBytes(&bytes, bytesPerRow: 256, from: MTLRegionMake2D(0, 0, 64, 64), mipmapLevel: 0)
        whole.texture.getBytes(&crop, bytesPerRow: 256, from: MTLRegionMake2D(80, 32, 64, 64), mipmapLevel: 0)
        XCTAssertNil(bytes.indices.first { bytes[$0] != crop[$0] })
        XCTAssertTrue(bytes.allSatisfy { $0 == 0xff414141 })
    }
}

extension PageImageSourceTests {
    @MainActor func testNestedWindow() async throws {
        let size = CGSize(width: 1280, height: 960)
        let left = CGRect(x: 0, y: 0, width: 256, height: 256)
        let right = left.offsetBy(dx: 768, dy: 0)
        let raw = " EI " + String(repeating: "A", count: 1024 * 1024 - 4)
        let flate = try compressed(Data(repeating: 96, count: 1024 * 1024))
        let token = String(repeating: "Z", count: flate.count)
        let inner = """
        q 8 0 0 8 0 0 cm BI /W 1024 /H 1024 /BPC 8 /CS /G ID \(raw) EI Q
        q 8 0 0 8 8 0 cm BI /W 1024 /H 1024 /BPC 8 /CS /G /F /Fl ID \(token) EI Q
        0 1 0 rg 0 8 16 8 re f
        """
        let object = """
        << /Type /XObject /Subtype /Form /BBox [0 0 16 16] /Matrix [1 0 0 1 48 44] /Length \(inner.utf8.count) >>
        stream
        \(inner)
        endstream
        """
        // The outer Form overlaps both windows. Its nested Form is right-only.
        let outer = "q /Inner Do Q 1 0 0 rg 0 56 4 4 re f"
        let form = """
        << /Type /XObject /Subtype /Form /BBox [0 0 80 60] /Matrix [1 0 0 1 8 10]
           /Resources << /XObject << /Inner 10 0 R >> >> /Length \(outer.utf8.count) >>
        stream
        \(outer)
        endstream
        """
        let many = String(repeating: "A", count: 3000)
        let content = """
        q /Outer Do Q
        BT /F 10 Tf 44 60 Td [(A) 3600 (B)] TJ ET
        BT /F 4 Tf 80 20 Td (\(many)) Tj ET
        """
        var data = fixture(content, annotation: "/Resources << /Font << /F 6 0 R >> /XObject << /Outer 11 0 R >> >>",
                           baseFont: "Courier", extraObjects: [object, form])
        data.replaceSubrange(try XCTUnwrap(data.range(of: Data(token.utf8))), with: flate)
        // Each sample starts with a new document. Exclude driver prewarming.
        #if !DEBUG
        var times = [Double]()
        var peaks = [Int]()
        for _ in 0..<5 {
            try await PDFMetalDocument.waitForPrewarm()
            let sample = try PDFMetalDocument(data: data)
            let start = CACurrentMediaTime()
            _ = try await sample.render(page: 1, pixels: size, region: left)
            times.append((CACurrentMediaTime() - start) * 1000)
            peaks.append(await sample.usage().peakGPUBytes)
        }
        print("nested stats median_ms=\(times.sorted()[2]) peak=\(peaks.max() ?? 0) samples=\(times)")
        #endif
        let doc = try PDFMetalDocument(data: data)
        let first = try await doc.render(page: 1, pixels: size, region: left)
        let second = try await doc.render(page: 1, pixels: size, region: right)
        let full = try await PDFMetalDocument(data: data).render(page: 1, pixels: size)
        let control = fixture("1 0 0 rg 8 66 4 4 re f 0 g BT /F 10 Tf 14 60 Td (B) Tj ET", baseFont: "Courier")
        let explicit = try await PDFMetalDocument(data: control).render(page: 1, pixels: size)
        for (tile, rect) in [(first, left), (second, right)] {
            var bytes = [UInt32](repeating: 0, count: 65536)
            var crop = bytes
            tile.texture.getBytes(&bytes, bytesPerRow: 1024, from: MTLRegionMake2D(0, 0, 256, 256), mipmapLevel: 0)
            full.texture.getBytes(&crop, bytesPerRow: 1024, from: MTLRegionMake2D(Int(rect.minX), 0, 256, 256), mipmapLevel: 0)
            XCTAssertNil(bytes.indices.first { bytes[$0] != crop[$0] })
            if rect == left {
                explicit.texture.getBytes(&crop, bytesPerRow: 1024, from: MTLRegionMake2D(0, 0, 256, 256), mipmapLevel: 0)
                XCTAssertNil(bytes.indices.first { bytes[$0] != crop[$0] })
                XCTAssertTrue(bytes.contains(0xff000000))
            } else {
                XCTAssertNil(bytes.indices.first { i in
                    bytes[i] != (i / 256 < 128 ? 0xff00ff00 : (i % 256 < 128 ? 0xff414141 : 0xff606060))
                })
            }
        }
        let source = try openReadingSource(data, password: nil)
        let page = try XCTUnwrap(source.page(at: 1))
        let local = try PageProgram(page: page, geometry: PageGeometry(page), cache: PageFontCache(),
                                    pixels: size, visiblePixels: left)
        let rgba = local.resources.images.values.reduce(0) { $0 + $1.bytes.count }
        XCTAssertEqual(local.omittedFormCount, 1)
        XCTAssertEqual(local.omittedGlyphCount, 3001)
        XCTAssertEqual(local.glyphs.count, 1)
        XCTAssertEqual(rgba, 0)
        print("nested resources rgba=\(rgba) glyphs=\(local.glyphs.count)")
    }
}

extension PageImageSourceTests {
    @MainActor func testInlineWindowBoundaries() async throws {
        let size = CGSize(width: 640, height: 480)
        let left = CGRect(x: 0, y: 0, width: 128, height: 128)
        let right = left.offsetBy(dx: 384, dy: 0)
        func makePDF(_ bytes: Data, _ filter: String) throws -> Data {
            let token = String(repeating: "Z", count: bytes.count)
            let stream = """
            q 16 0 0 16 56 54 cm BI /W 512 /H 512 /BPC 8 /CS /G \(filter) ID \(token) EI Q
            1 0 0 rg 8 54 16 16 re f
            """
            var data = fixture(stream)
            data.replaceSubrange(try XCTUnwrap(data.range(of: Data(token.utf8))), with: bytes)
            return data
        }
        func interpretLeft(_ data: Data) throws -> PageProgram {
            let source = try openReadingSource(data, password: nil)
            let page = try XCTUnwrap(source.page(at: 1))
            return try PageProgram(page: page, geometry: PageGeometry(page), cache: PageFontCache(),
                                   pixels: size, visiblePixels: left)
        }
        var raw = Data(repeating: 65, count: 512 * 512)
        raw.replaceSubrange(0..<4, with: Data(" EI ".utf8))
        let flate = try compressed(raw)
        let jpeg = stripes(512, 512)
        for (bytes, filter) in [(raw, ""), (flate, "/F /Fl"), (jpeg, "/F /DCT")] {
            let data = try makePDF(bytes, filter)
            let local = try interpretLeft(data)
            XCTAssertEqual(local.omittedImageCount, 1)
            XCTAssertTrue(local.resources.images.isEmpty)
            let doc = try PDFMetalDocument(data: data)
            let full = try await PDFMetalDocument(data: data).render(page: 1, pixels: size)
            for region in [left, right] {
                let tile = try await doc.render(page: 1, pixels: size, region: region)
                var output = [UInt32](repeating: 0, count: 128 * 128)
                var reference = output
                tile.texture.getBytes(&output, bytesPerRow: 512, from: MTLRegionMake2D(0, 0, 128, 128), mipmapLevel: 0)
                full.texture.getBytes(&reference, bytesPerRow: 512, from: MTLRegionMake2D(Int(region.minX), 0, 128, 128), mipmapLevel: 0)
                XCTAssertNil(output.indices.first { output[$0] != reference[$0] })
                XCTAssertNil(output.indices.first { i in
                    if region == left { return output[i] != 0xffff0000 }
                    if filter == "/F /DCT" { return output[i] != (i / 2 % 2 == 0 ? 0xffa0a0a0 : 0xff808080) }
                    return output[i] != 0xff414141
                })
            }
        }
        for (bytes, filter) in [(raw, ""), (flate, "/F /Fl"), (jpeg, "/F /DCT")] {
            let truncated = try makePDF(bytes.dropLast(2), filter)
            XCTAssertThrowsError(try interpretLeft(truncated))
        }
    }
}

extension PageImageSourceTests {
    @MainActor func testAlternatingPageWindowsAndEviction() async throws {
        let pair = fixture("0 g 8 0 32 80 re f", second: "0 g 56 0 32 80 re f",
                           pageBoxes: "/MediaBox [0 0 96 80]")
        let doc = try PDFMetalDocument(data: pair)
        func draw(_ page: Int, _ width: Int = 96, compiled: Int) async throws {
            let trace = MVGFrameTrace()
            let result = try await MVGFrameTrace.$current.withValue(trace) {
                try await doc.render(page: page, box: .mediaBox, pixels: CGSize(width: width, height: 80))
            }
            XCTAssertEqual(trace.reuseCounters.compiled, compiled)
            var row = [UInt32](repeating: 0, count: width)
            result.texture.getBytes(&row, bytesPerRow: width * 4,
                                    from: MTLRegionMake2D(0, 17, width, 1), mipmapLevel: 0)
            let x = (page == 1 ? 8 : 56) * width / 96
            let end = x + 32 * width / 96
            XCTAssertEqual(row, (0..<width).map { (x..<end).contains($0) ? UInt32(0xff000000) : UInt32.max })
        }
        try await draw(1, compiled: 1)
        try await draw(2, compiled: 1)
        try await draw(1, compiled: 0)
        try await draw(2, compiled: 0)
        try await draw(1, 192, compiled: 1)
        try await draw(2, compiled: 0)
        try await draw(1, compiled: 1)

        // A page too large for the cache can still be displayed and
        // repeated, but it must not remain pinned behind another page.
        let tight = try PDFMetalDocument(viewerData: pair, password: nil, windowLimit: 1)
        for (page, compiled) in [(1, 1), (1, 0), (2, 1), (1, 1)] {
            let trace = MVGFrameTrace()
            _ = try await MVGFrameTrace.$current.withValue(trace) {
                try await tight.render(page: page, box: .mediaBox, pixels: CGSize(width: 96, height: 80))
            }
            XCTAssertEqual(trace.reuseCounters.compiled, compiled)
        }

        // Each window omits other shapes. Touch the oldest, then insert
        // a fifth and check that the least recently used window is gone.
        let strips = (0..<5).map { "\($0 * 16) 0 8 80 re f" }.joined(separator: "\n")
        let windows = try PDFMetalDocument(data: fixture(strips, pageBoxes: "/MediaBox [0 0 96 80]"))
        for (index, compiled) in [(0, 1), (1, 1), (2, 1), (3, 1), (0, 0), (4, 1), (0, 0), (1, 1)] {
            let trace = MVGFrameTrace()
            let tile = try await MVGFrameTrace.$current.withValue(trace) {
                try await windows.render(page: 1, box: .mediaBox, pixels: CGSize(width: 96, height: 80),
                    region: CGRect(x: 16 * index, y: 0, width: 12, height: 80))
            }
            XCTAssertEqual(trace.reuseCounters.compiled, compiled, "window \(index)")
            var row = [UInt32](repeating: 0, count: 12)
            tile.texture.getBytes(&row, bytesPerRow: 48, from: MTLRegionMake2D(0, 10, 12, 1), mipmapLevel: 0)
            XCTAssertEqual(row, (0..<12).map { $0 < 8 ? UInt32(0xff000000) : UInt32.max })
        }
    }

    @MainActor func testFittedCIDRevisitsAndScanRecovery() async throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let directory = root.appendingPathComponent(".build/pdf-cid-window")
        let url = directory.appendingPathComponent("subset.otf")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("Run python3 Tests/create-pdf-cid-window-fixture.py with fontTools")
        }
        let font = try Data(contentsOf: url)
        let codes = try Data(contentsOf: directory.appendingPathComponent("codes.txt"))
        guard codes.count == 8192 else { return XCTFail("Unexpected CID fixture size") }
        let marker = String(repeating: "Z", count: font.count)
        let face = """
        << /Type /Font /Subtype /Type0 /Encoding /Identity-H /DescendantFonts [
        << /Subtype /CIDFontType0 /DW 1000 /FontDescriptor << /FontFile3 11 0 R >> >> ] >>
        """
        let file = "<< /Subtype /OpenType /Length \(font.count) >>\nstream\n\(marker)\nendstream"
        let bodies = (0..<12).map { page in
            var body = "BT /F 28 Tf 4 Tc\n"
            for row in 0..<32 {
                let i = ((page * 7 + row) % 64) * 128
                let text = String(decoding: codes[i..<(i + 128)], as: UTF8.self)
                body += "1 0 0 1 0 \(998 - 32 * row) Tm <\(text)> Tj\n"
            }
            return body + "ET"
        }
        var data = fixture(bodies[0], annotation: "/Resources << /Font << /F 10 0 R >> >>",
                           extraObjects: [face, file], pageBoxes: "/MediaBox [0 0 1024 1024]",
                           additionalPages: Array(bodies.dropFirst()))
        data.replaceSubrange(try XCTUnwrap(data.range(of: Data(marker.utf8))), with: font)
        let doc = try PDFMetalDocument(data: data)
        let control = try PDFMetalDocument(data: data)
        let size = CGSize(width: 1024, height: 1024)
        let trace = MVGFrameTrace()
        var expanded = 0
        for (step, page) in [1, 2, 3, 4, 3, 2, 1, 2, 3, 4, 3, 2, 1, 5, 6].enumerated() {
            let viewport = try await MVGFrameTrace.$current.withValue(trace) {
                try await doc.renderViewport(page: page, box: .mediaBox, rotation: 0, pixels: size,
                                             visible: CGRect(origin: .zero, size: size))
            }
            let usage = await doc.usage()
            if step == 6 { expanded = usage.cpuBytes }
            if (6...12).contains(step) { XCTAssertEqual(trace.reuseCounters.compiled, 6) }
            if step >= 13 { XCTAssertLessThan(usage.cpuBytes, expanded) }
            let tile = try XCTUnwrap(viewport.tiles.first)
            let region = CGRect(x: 103, y: 319, width: 512, height: 384)
            let local = try await control.render(page: page, box: .mediaBox, pixels: size, region: region)
            var actual = [UInt32](repeating: 0, count: 512 * 384)
            var expected = actual
            tile.texture.getBytes(&actual, bytesPerRow: 2048, from: MTLRegionMake2D(103, 319, 512, 384), mipmapLevel: 0)
            local.texture.getBytes(&expected, bytesPerRow: 2048, from: MTLRegionMake2D(0, 0, 512, 384), mipmapLevel: 0)
            XCTAssertTrue(expected.contains { $0 != UInt32.max })
            XCTAssertNil(actual.indices.first { actual[$0] != expected[$0] })
        }
        XCTAssertEqual(trace.reuseCounters.compiled, 8)

        // A third fitted page must not displace the hard byte limit.
        let tight = try PDFMetalDocument(viewerData: data, password: nil, windowLimit: 16 << 20)
        let limited = MVGFrameTrace()
        for page in [1, 2, 3, 1, 2, 3] {
            _ = try await MVGFrameTrace.$current.withValue(limited) {
                try await tight.renderViewport(page: page, box: .mediaBox, rotation: 0, pixels: size,
                                               visible: CGRect(origin: .zero, size: size))
            }
        }
        XCTAssertEqual(limited.reuseCounters.compiled, 6)

        // Fill all four scrolling slots between fitting and revisiting a
        // spread and the first page beyond it. Never pass previous textures to the renderer.
        for limit in [32, 8] {
            let book = try PDFMetalDocument(viewerData: data, password: nil, windowLimit: limit << 20)
            let bounds = CGRect(origin: .zero, size: size)
            for page in [4, 5, 6] {
                _ = try await book.renderViewport(page: page, box: .mediaBox, rotation: 0,
                                                  pixels: size, visible: bounds)
            }
            for y in [0, 384, 0] {
                for page in [1, 2] {
                    let strip = CGRect(x: 0, y: y, width: 1024, height: 384)
                    _ = try await book.renderViewport(page: page, box: .mediaBox, rotation: 0,
                                                      pixels: size, visible: strip)
                }
            }
            for page in [6, 5, 4] {
                let revisit = MVGFrameTrace()
                let view = try await MVGFrameTrace.$current.withValue(revisit) {
                    try await book.renderViewport(page: page, box: .mediaBox, rotation: 0,
                                                  pixels: size, visible: bounds)
                }
                let hit = limit == 32 && page != 4
                XCTAssertEqual(revisit.reuseCounters.compiled, hit ? 0 : 1)
                if hit { XCTAssertEqual(revisit.computedGlyphs, 0) }
                if page == 4 {
                    revisit.mark(.wait)
                    let ms = revisit.milliseconds
                    let stages = [MVGFrameTrace.Stage.submitToGPU, .gpu, .gpuToCallback, .resume].map { ms[$0] ?? -1 }
                    print("CID third back limit=\(limit) submitToGPU,gpu,callback,resume_ms=\(stages)")
                }
                let tile = try XCTUnwrap(view.tiles.first)
                let full = try await control.render(page: page, box: .mediaBox, pixels: size)
                var a = [UInt32](repeating: 0, count: 1024 * 1024)
                var b = a
                let area = MTLRegionMake2D(0, 0, 1024, 1024)
                tile.texture.getBytes(&a, bytesPerRow: 4096, from: area, mipmapLevel: 0)
                full.texture.getBytes(&b, bytesPerRow: 4096, from: area, mipmapLevel: 0)
                XCTAssertTrue(b.contains { $0 != UInt32.max })
                XCTAssertNil(a.indices.first { a[$0] != b[$0] })
            }
        }

        let natural = Array(1...bodies.count)
        var exchanged = natural
        exchanged.swapAt(2, 7)
        exchanged.swapAt(3, 8)
        for order in [natural, exchanged] {
            try await checkCIDScan(data, order: order, size: size, control: control)
        }
    }

    // The scan can keep working while AppKit is processing the first window.
    // Timestamp main actor delivery separately, without queuing page textures.
    private static func measureCIDScan(_ scan: isolated PDFMetalDocument, order: [Int], size: CGSize) async throws {
        let bounds = CGRect(origin: .zero, size: size)
        var samples = [[Double]]()
        var deliveries = [Task<Double, Never>]()
        let epoch = CACurrentMediaTime()
        for page in order {
            let frame = MVGFrameTrace()
            let start = CACurrentMediaTime()
            _ = try await MVGFrameTrace.$current.withValue(frame) {
                try await scan.renderViewport(page: page, box: .mediaBox, rotation: 0, pixels: size, visible: bounds)
            }
            let returned = CACurrentMediaTime()
            deliveries.append(Task { @MainActor in CACurrentMediaTime() })
            let elapsed = (returned - start) * 1000
            frame.mark(.wait)
            let ms = frame.milliseconds
            let stages = [MVGFrameTrace.Stage.submitToGPU, .gpu, .gpuToCallback, .resume]
            let timing = stages.map { ms[$0] ?? -1 }
            let interval = frame.singleSubmission
            if let interval {
                XCTAssertEqual(timing[0], (interval.start - interval.commit) * 1000)
                XCTAssertEqual(timing[1], (interval.end - interval.start) * 1000)
                XCTAssertEqual(timing[2], (interval.callback - interval.end) * 1000)
            } else {
                XCTAssertNil(ms[.submitToGPU])
            }
            let commit = interval.map { ($0.commit - epoch) * 1000 } ?? -1
            var sample = [(start - epoch) * 1000, elapsed] + timing + [commit]
            if let interval {
                let stamps = try XCTUnwrap(frame.viewportReturn)
                XCTAssertLessThanOrEqual(interval.callback, stamps.ticket)
                XCTAssertLessThanOrEqual(stamps.ticket, stamps.ready)
                XCTAssertLessThanOrEqual(stamps.ready, returned)
                sample += [(stamps.ticket - interval.callback) * 1000, (stamps.ready - stamps.ticket) * 1000,
                           (returned - stamps.ready) * 1000]
            } else {
                XCTAssertNil(frame.viewportReturn)
                sample += [-1, -1, -1]
            }
            samples.append(sample)
            XCTAssertEqual(frame.reuseCounters.compiled, 1)
            XCTAssertEqual(frame.counters.submissions, 1)
        }
        for (index, delivery) in deliveries.enumerated() {
            let main = await delivery.value
            samples[index].append((main - epoch) * 1000)
        }
        print("CID forward pages=\(order) epoch_s=\(epoch) start,elapsed,submitToGPU,gpu,callback,resume,commit," +
              "callbackToTicket,ticketToReady,readyToReturn,mainSinceEpoch_ms=\(samples)")
    }

    @MainActor private func checkCIDScan(_ data: Data, order: [Int], size: CGSize,
                                         control: PDFMetalDocument) async throws {
        let bounds = CGRect(origin: .zero, size: size)
        try await Self.measureCIDScan(PDFMetalDocument(data: data), order: order, size: size)

        // Replay each order separately so the comparison does not retain full-page textures.
        let replay = try PDFMetalDocument(data: data)
        let rect = CGRect(x: 103, y: 319, width: 512, height: 384)
        for page in order {
            let view = try await replay.renderViewport(page: page, box: .mediaBox, rotation: 0,
                                                      pixels: size, visible: bounds)
            guard [3, 4, 8, 9].contains(page) else { continue }
            let tile = try XCTUnwrap(view.tiles.first)
            let local = try await control.render(page: page, box: .mediaBox, pixels: size, region: rect)
            var pixels = [UInt32](repeating: 0, count: 512 * 384)
            var expected = pixels
            tile.texture.getBytes(&pixels, bytesPerRow: 2048, from: MTLRegionMake2D(103, 319, 512, 384), mipmapLevel: 0)
            local.texture.getBytes(&expected, bytesPerRow: 2048, from: MTLRegionMake2D(0, 0, 512, 384), mipmapLevel: 0)
            XCTAssertTrue(expected.contains { $0 != UInt32.max })
            XCTAssertNil(pixels.indices.first { pixels[$0] != expected[$0] }, "Page \(page), order \(order)")
        }
    }

    @MainActor func testChineseCIDWindow() async throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let directory = root.appendingPathComponent(".build/pdf-cid-window")
        let url = directory.appendingPathComponent("subset.otf")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("Run python3 Tests/create-pdf-cid-window-fixture.py with fontTools")
        }
        let font = try Data(contentsOf: url)
        let codes = try Data(contentsOf: directory.appendingPathComponent("codes.txt"))
        XCTAssertEqual(codes.count, 8192)
        let size = CGSize(width: 2048, height: 1024)
        let windows = [CGRect(x: 197, y: 103, width: 256, height: 256),
                       CGRect(x: 1531, y: 605, width: 256, height: 256)]
        func document(_ window: CGRect?, shear: Bool = false, override: String? = nil) throws -> Data {
            let matrix = shear ? "1 0 0.25 1" : "1 0 0 1"
            var ops = "BT /F 28 Tf\n"
            for row in 0..<32 {
                let y = row * 32
                if let window {
                    for col in 0..<64 {
                        let x = col * 32, i = 4 * (row * 64 + col)
                        guard window.insetBy(dx: -32, dy: -32).intersects(CGRect(x: x, y: y, width: 32, height: 32)) else { continue }
                        ops += "\(matrix) \(x) \(998-y) Tm <\(String(decoding: codes[i..<i+4], as: UTF8.self))> Tj\n"
                    }
                } else {
                    let i = row * 256
                    ops += "\(matrix) 0 \(998-y) Tm <\(String(decoding: codes[i..<i+256], as: UTF8.self))> Tj\n"
                }
            }
            // 28 pt em + 4 pt tracking gives a 32 pt grid. The control
            // independently places each character with an absolute matrix.
            let marker = String(repeating: "Z", count: font.count)
            let face = """
            << /Type /Font /Subtype /Type0 /Encoding /Identity-H /DescendantFonts [
            << /Subtype /CIDFontType0 /DW 1000 /FontDescriptor << /FontFile3 11 0 R >> >> ] >>
            """
            let file = "<< /Subtype /OpenType /Length \(font.count) >>\nstream\n\(marker)\nendstream"
            var data = fixture(override ?? (ops.replacingOccurrences(of: "28 Tf", with: "28 Tf 4 Tc") + "ET"),
                annotation: "/Resources << /Font << /F 10 0 R >> >>", extraObjects: [face, file],
                pageBoxes: "/MediaBox [0 0 2048 1024]")
            data.replaceSubrange(try XCTUnwrap(data.range(of: Data(marker.utf8))), with: font)
            return data
        }
        let data = try document(nil)
        // Race speculative startup with the first document. Read back only
        // after timing and release the document before measuring local tiles.
        PDFMetalDocument.prewarmPipelines()
        var firstPage = [UInt32](repeating: 0, count: 2048 * 1024)
        do {
            let trace = MVGFrameTrace()
            let start = CACurrentMediaTime()
            let initial = try PDFMetalDocument(data: data)
            let output = try await MVGFrameTrace.$current.withValue(trace) {
                try await initial.render(page: 1, pixels: size)
            }
            trace.mark(.wait)
            #if !DEBUG
            let elapsed = (CACurrentMediaTime() - start) * 1000
            let usage = await initial.usage()
            print("CID initial ms=\(elapsed) gpuBytes=\(usage.peakGPUBytes) stages=\(trace.milliseconds)")
            #endif
            output.texture.getBytes(&firstPage, bytesPerRow: 8192,
                                    from: MTLRegionMake2D(0, 0, 2048, 1024), mipmapLevel: 0)
        }
        // A fitted viewport should keep its prepared glyphs without the
        // compiled outlines. An explicit region still needs the full index.
        do {
            let fitted = try PDFMetalDocument(data: data)
            let bounds = CGRect(origin: .zero, size: size)
            let trace = MVGFrameTrace()
            for _ in 0..<2 {
                let view = try await MVGFrameTrace.$current.withValue(trace) {
                    try await fitted.renderViewport(page: 1, box: .cropBox, rotation: 0,
                                                    pixels: size, visible: bounds)
                }
                XCTAssertEqual(view.tiles.count, 1)
                let tile = try XCTUnwrap(view.tiles.first)
                var pixels = [UInt32](repeating: 0, count: firstPage.count)
                tile.texture.getBytes(&pixels, bytesPerRow: 8192,
                                      from: MTLRegionMake2D(0, 0, 2048, 1024), mipmapLevel: 0)
                XCTAssertNil(pixels.indices.first { pixels[$0] != firstPage[$0] })
            }
            XCTAssertEqual(trace.reuseCounters.compiled, 1)
            let usage = await fitted.usage()
            XCTAssertLessThan(usage.cpuBytes + (1 << 20), usage.peakCPUBytes)
        }
        let source = try openReadingSource(data, password: nil)
        let page = try XCTUnwrap(source.page(at: 1))
        let geometry = try PageGeometry(page)
        let fonts = try XCTUnwrap(dict(try XCTUnwrap(dict(try XCTUnwrap(page.dictionary), "Resources")), "Font"))
        let face = try XCTUnwrap(dict(fonts, "F"))
        // Use the same embedded face for a serial reference, with no
        // outline cache. Cross a 256-glyph boundary and repeat a CID
        // from the first chunk to check deduplication and segment cost.
        for darken in [false, true] {
            let loaded = try PageFontCache().load(face, page: page)
            let batch = OutlineBatch(loaded, darken: darken)
            var expected = [GraphicsCore.GlyphID: [GraphicsCore.PathElement2D]]()
            var cost = 0
            for i in 0...513 {
                let offset = (i % 513) * 4
                let code = try XCTUnwrap(Int(String(decoding: codes[offset..<(offset + 4)], as: UTF8.self), radix: 16))
                let (glyph, path) = try loaded.glyph(code, darken: darken, batch: nil, cache: false)
                let outline = try XCTUnwrap(path)
                expected[glyph] = outline
                cost += outline.count
                let deferred = try loaded.glyph(code, darken: darken, batch: batch)
                XCTAssertEqual(deferred.0, glyph)
                XCTAssertNil(deferred.1)
            }
            XCTAssertEqual(batch.entries.count, 513)
            var paths = [GraphicsCore.GlyphID: [GraphicsCore.PathElement2D]]()
            var strikes = Set<GraphicsCore.GlyphID>()
            var segments = 0
            try batch.resolve(into: &paths, bitmaps: &strikes, segments: &segments)
            XCTAssertTrue(strikes.isEmpty)
            XCTAssertEqual(segments, cost)
            XCTAssertEqual(paths.count, expected.count)
            for (glyph, outline) in expected { XCTAssertEqual(paths[glyph], outline) }
        }
        #if !DEBUG
        var times = Array(repeating: [Double](), count: 8)
        for _ in 0..<5 {
            let cache = PageFontCache()
            let t = CACurrentMediaTime()
            let loaded = try cache.load(face, page: page)
            times[0].append((CACurrentMediaTime() - t) * 1000)
            for (i, rect) in [windows[0], windows[0], windows[1]].enumerated() {
                let start = CACurrentMediaTime()
                let local = try PageProgram(page: page, geometry: geometry, cache: cache, pixels: size, visiblePixels: rect)
                times[i+1].append((CACurrentMediaTime() - start) * 1000)
                XCTAssertGreaterThan(local.omittedGlyphCount, 1900)
                XCTAssertEqual(local.omittedGlyphCount + local.glyphs.count, 2048)
                XCTAssertGreaterThan(loaded.windowExtentRejects, 1900)
                XCTAssertLessThanOrEqual(loaded.windowExtentRejects, 2048)
                XCTAssertLessThanOrEqual(loaded.outlineBytes, 1 << 20)
            }
            let warm = CACurrentMediaTime()
            try await PDFMetalDocument.waitForPrewarm()
            times[5].append((CACurrentMediaTime() - warm) * 1000)
            let renderer = try PDFMetalDocument(data: data)
            let start = CACurrentMediaTime()
            _ = try await renderer.render(page: 1, pixels: size, region: windows[0])
            times[4].append((CACurrentMediaTime() - start) * 1000)
            let usage = await renderer.usage()
            for (index, window) in windows.enumerated() {
                let replay = CACurrentMediaTime()
                _ = try await renderer.render(page: 1, pixels: size, region: window)
                times[6 + index].append((CACurrentMediaTime() - replay) * 1000)
            }
            print("CID extent rejects=\(loaded.windowExtentRejects)")
            print("CID stats retained=\(loaded.outlineBytes) cpu=\(usage.peakCPUBytes) gpu=\(usage.peakGPUBytes)")
        }
        print("CID stats median_ms load,first,repeat,pan,render,prewarm,redraw,panRender=\(times.map { $0.sorted()[2] })")
        #endif
        // Upright CIDs use stem darkening. Shear selects the original
        // instance and projects its control box into a different window.
        for shear in [false, true] {
            let sample = shear ? try document(nil, shear: true) : data
            let startFull = CACurrentMediaTime()
            let fullDoc = try PDFMetalDocument(data: sample)
            let trace = MVGFrameTrace()
            let full = try await MVGFrameTrace.$current.withValue(trace) {
                try await fullDoc.render(page: 1, pixels: size)
            }
            trace.mark(.wait)
            XCTAssertEqual(trace.computedGlyphs, 2048)
            if shear {
                XCTAssertGreaterThan(trace.twoStripGlyphs, 1900)
            } else {
                XCTAssertEqual(trace.twoStripGlyphs, 0)
            }
            #if !DEBUG
            let elapsed = (CACurrentMediaTime() - startFull) * 1000
            let usage = await fullDoc.usage()
            let ms = trace.milliseconds
            let times = [MVGFrameTrace.Stage.submitToGPU, .gpu, .gpuToCallback, .resume, .commitCPU].map { ms[$0] ?? -1 }
            print("CID full submitToGPU,gpu,gpuToCallback,resume,commitCPU_ms=\(times) strips2=\(trace.twoStripGlyphs)")
            print("CID full shear=\(shear) ms=\(elapsed) gpu=\(usage.peakGPUBytes)")
            #endif
            let renderer = try PDFMetalDocument(data: sample)
            // Reconstruct the entire page through 32 small replays, including
            // both sides of every atlas boundary and the paper margins.
            var whole = [UInt32](repeating: 0, count: 2048 * 1024)
            full.texture.getBytes(&whole, bytesPerRow: 8192, from: MTLRegionMake2D(0, 0, 2048, 1024), mipmapLevel: 0)
            // The final sheared sheet used to fall back to transient storage
            // on iPad, recomputing 224 glyphs on every identical submission.
            for _ in 0..<3 {
                let repeatTrace = MVGFrameTrace()
                let start = CACurrentMediaTime()
                let repeated = try await MVGFrameTrace.$current.withValue(repeatTrace) {
                    try await fullDoc.render(page: 1, pixels: size)
                }
                repeatTrace.mark(.wait)
                XCTAssertEqual(repeatTrace.computedGlyphs, 0)
                #if !DEBUG
                let ms = (CACurrentMediaTime() - start) * 1000
                let repeatUsage = await fullDoc.usage()
                let stages = repeatTrace.milliseconds
                let detail = [MVGFrameTrace.Stage.allocation, .admission, .resources, .encode,
                              .submitToGPU, .gpu, .gpuToCallback, .resume].map { stages[$0] ?? -1 }
                print("CID repeat allocation,admission,resources,encode,submitToGPU,gpu,gpuToCallback,resume_ms=\(detail)")
                print("CID repeat shear=\(shear) ms=\(ms) gpu_ms=\(repeatTrace.milliseconds[.gpu] ?? -1) peak=\(repeatUsage.peakGPUBytes)")
                #endif
                var pixels = [UInt32](repeating: 0, count: whole.count)
                repeated.texture.getBytes(&pixels, bytesPerRow: 8192, from: MTLRegionMake2D(0, 0, 2048, 1024), mipmapLevel: 0)
                XCTAssertNil(pixels.indices.first { pixels[$0] != whole[$0] })
            }
            if !shear {
                XCTAssertNil(whole.indices.first { whole[$0] != firstPage[$0] })
                firstPage.removeAll(keepingCapacity: false)
            }
            var block = [UInt32](repeating: 0, count: 256 * 256)
            for y in stride(from: 0, to: 1024, by: 256) {
                for x in stride(from: 0, to: 2048, by: 256) {
                    let rect = CGRect(x: x, y: y, width: 256, height: 256)
                    let tile = try await renderer.render(page: 1, pixels: size, region: rect)
                    tile.texture.getBytes(&block, bytesPerRow: 1024, from: MTLRegionMake2D(0, 0, 256, 256), mipmapLevel: 0)
                    XCTAssertNil(block.indices.first { block[$0] != whole[(y + $0 / 256) * 2048 + x + $0 % 256] })
                }
            }
            for rect in windows {
                let tile = try await renderer.render(page: 1, pixels: size, region: rect)
                let control = try await PDFMetalDocument(data: document(rect, shear: shear)).render(page: 1, pixels: size)
                var pixels = [UInt32](repeating: 0, count: 65536)
                var crop = pixels
                tile.texture.getBytes(&pixels, bytesPerRow: 1024, from: MTLRegionMake2D(0, 0, 256, 256), mipmapLevel: 0)
                XCTAssertGreaterThan(pixels.filter { $0 != 0xffffffff }.count, 5000)
                for other in [full, control] {
                    other.texture.getBytes(&crop, bytesPerRow: 1024,
                        from: MTLRegionMake2D(Int(rect.minX), Int(rect.minY), 256, 256), mipmapLevel: 0)
                    XCTAssertNil(pixels.indices.first { pixels[$0] != crop[$0] })
                }
            }
        }
        // Cross the page-local reservation boundary with 129 distinct
        // stamps, then reuse the first one at the same fractional phase.
        // Compare the last pair against separately positioned single CIDs.
        let initialCID = String(decoding: codes.prefix(4), as: UTF8.self)
        let lastCID = String(decoding: codes[512..<516], as: UTF8.self)
        let prefixRows = [0, 256].map { start in
            "1 0 0 1 0 \(998 - start / 8) Tm <\(String(decoding: codes[start..<start + 256], as: UTF8.self))> Tj"
        }.joined(separator: "\n")
        let run = "BT /F 28 Tf 4 Tc\n\(prefixRows)\n1 0 0 1 0 934 Tm <\(lastCID)\(initialCID)> Tj ET"
        let control = "BT /F 28 Tf 1 0 0 1 0 934 Tm <\(lastCID)> Tj 1 0 0 1 32 934 Tm <\(initialCID)> Tj ET"
        let trace = MVGFrameTrace()
        let packed = try PDFMetalDocument(data: document(nil, override: run))
        let sheet = try await MVGFrameTrace.$current.withValue(trace) {
            try await packed.render(page: 1, pixels: size)
        }
        XCTAssertEqual(trace.computedGlyphs, 129)
        let pair = try PDFMetalDocument(data: document(nil, override: control))
        let crop = CGRect(x: 0, y: 64, width: 64, height: 32)
        let reference = try await pair.render(page: 1, pixels: size, region: crop)
        var row = [UInt32](repeating: 0, count: 64 * 32)
        var isolated = row
        sheet.texture.getBytes(&row, bytesPerRow: 256, from: MTLRegionMake2D(0, 64, 64, 32), mipmapLevel: 0)
        reference.texture.getBytes(&isolated, bytesPerRow: 256, from: MTLRegionMake2D(0, 0, 64, 32), mipmapLevel: 0)
        XCTAssertTrue(isolated.contains { $0 != 0xffffffff })
        XCTAssertNil(row.indices.first { row[$0] != isolated[$0] })
        // A clipped run with partially overlapping glyphs exercises the R8
        // source-over order. The full 2048 px canvas uses instanced drawing.
        let code = String(decoding: codes.prefix(4), as: UTF8.self)
        let ops = "217 714 45 64 re W n BT /F 28 Tf 1 0 0 1 213 730 Tm <" + code + "> Tj 1 0 0 1 215 730 Tm <" + code + "> Tj ET"
        let overlap = try document(nil, override: ops)
        let doc = try PDFMetalDocument(data: overlap)
        let pageTile = try await doc.render(page: 1, pixels: size)
        let small = try await doc.render(page: 1, pixels: size, region: windows[0])
        var expected = [UInt32](repeating: 0, count: 65536)
        var actual = expected
        pageTile.texture.getBytes(&expected, bytesPerRow: 1024, from: MTLRegionMake2D(197, 103, 256, 256), mipmapLevel: 0)
        small.texture.getBytes(&actual, bytesPerRow: 1024, from: MTLRegionMake2D(0, 0, 256, 256), mipmapLevel: 0)
        XCTAssertGreaterThan(expected.filter { $0 != 0xffffffff }.count, 50)
        XCTAssertNil(actual.indices.first { actual[$0] != expected[$0] })
    }
}
