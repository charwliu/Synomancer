import Foundation
import XCTest
@testable @_spi(PDFRendering) import PDFCore

final class JPXTests: XCTestCase {
    // 16-bit grayscale samples 32768 and 65535, encoded losslessly by OpenJPEG.
    private let gray = "AAAADGpQICANCocKAAAAFGZ0eXBqcDIgAAAAAGpwMiAAAAAtanAyaAAAABZpaGRyAAAAAQAAAAIAAQ8HAAAAAAAPY29scgEAAAAAABEAAACGanAyY/9P/1EAKQAAAAAAAgAAAAEAAAAAAAAAAAAAAAIAAAABAAAAAAAAAAAAAQ8BAf9SAAwAAAABAAAEBAAB/1wABECA/2QAJQABQ3JlYXRlZCBieSBPcGVuSlBFRyB2ZXJzaW9uIDIuNS40/5AACgAAAAAAFAAB/5PP/DAICxv/2Q=="
    private let alpha = "AAAADGpQICANCocKAAAAFGZ0eXBqcDIgAAAAAGpwMiAAAAAtanAyaAAAABZpaGRyAAAAAQAAAAIABAcHAAAAAAAPY29scgEAAAAAABAAAACeanAyY/9P/1EAMgAAAAAAAgAAAAEAAAAAAAAAAAAAAAIAAAABAAAAAAAAAAAABAcBAQcBAQcBAQcBAf9SAAwAAAABAQAEBAAB/1wABEBA/2QAJQABQ3JlYXRlZCBieSBPcGVuSlBFRyB2ZXJzaW9uIDIuNS40/5AACgAAAAAAIwAB/5PPtAwHg3/fgBAMBd+AEABXz7QICxf/2Q=="

    private func samples(_ data: Data, filter: String, fields: String = "") throws -> [UInt8] {
        let token = String(repeating: "x", count: data.count)
        let object = """
        << /Type /XObject /Subtype /Image /Width 2 /Height 1 /Filter \(filter)
           \(fields) /Length \(data.count) >>
        stream
        \(token)
        endstream
        """
        var pdf = fixture("20 0 0 12 16 22 cm /Fm Do", extraObjects: [object])
        let name = try XCTUnwrap(pdf.range(of: Data("/Fm 5 0 R /Im".utf8)))
        pdf.replaceSubrange(name, with: Data("/Fm 10 0 R/Im".utf8))
        pdf.replaceSubrange(try XCTUnwrap(pdf.range(of: Data(token.utf8))), with: data)
        let page = try program(pdf)
        return try XCTUnwrap(page.resources.images.values.first).bytes
    }

    func testJP2AndCodestreamFilterArrays() throws {
        let jp2 = try XCTUnwrap(Data(base64Encoded: gray))
        let offset = try XCTUnwrap(jp2.range(of: Data("jp2c".utf8))).upperBound
        let expected: [UInt8] = [128, 128, 128, 255, 255, 255, 255, 255]
        XCTAssertEqual(try samples(jp2, filter: "/JPXDecode"), expected)
        XCTAssertEqual(try samples(jp2, filter: "[/JPXDecode]"), expected)
        let j2k = Data(jp2[offset...])
        XCTAssertEqual(try samples(j2k, filter: "[/JPXDecode]",
                                   fields: "/ColorSpace /DeviceGray /Decode [1 0]"), expected)
        let hex = Data((jp2.map { String(format: "%02X", $0) }.joined() + ">").utf8)
        XCTAssertEqual(try samples(hex, filter: "[/ASCIIHexDecode /JPXDecode]"), expected)
    }

    func testGrayscaleJPXSoftMask() throws {
        let image = try XCTUnwrap(Data(base64Encoded: gray))
        let hex = image.map { String(format: "%02X", $0) }.joined() + ">"
        func masked(_ fields: String) throws -> [UInt8] {
            let mask = """
            << /Type /XObject /Subtype /Image /Width 2 /Height 1 /ColorSpace /DeviceGray
               /Filter [/ASCIIHexDecode /JPXDecode] /Length \(hex.utf8.count) \(fields) >>
            stream
            \(hex)
            endstream
            """
            let pdf = fixture("/Im Do", mask: "/SMask 10 0 R", rgb: true, extraObjects: [mask])
            let page = try program(pdf)
            return try XCTUnwrap(page.resources.images.values.first).bytes
        }
        // The source colors are #123456 and #ABCDEF. JPX supplies its own precision.
        XCTAssertEqual(try masked("/Decode [1 0]"), [9, 26, 43, 128, 171, 205, 239, 255])
        XCTAssertThrowsError(try masked("/SMaskInData 1"))
    }

    func testRejectInvalidJPXInputs() throws {
        let jp2 = try XCTUnwrap(Data(base64Encoded: gray))
        let rgba = try XCTUnwrap(Data(base64Encoded: alpha))
        for filter in ["/JPXDecode", "[/JPXDecode]"] {
            XCTAssertThrowsError(try samples(jp2.dropLast(8), filter: filter))
            XCTAssertThrowsError(try samples(rgba, filter: filter))
            XCTAssertThrowsError(try samples(jp2, filter: filter, fields: "/SMaskInData 1"))
            XCTAssertThrowsError(try samples(jp2, filter: filter, fields: "/ColorSpace /DeviceRGB"))
        }
    }
}
