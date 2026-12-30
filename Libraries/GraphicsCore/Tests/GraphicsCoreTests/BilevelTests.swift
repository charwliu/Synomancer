import XCTest
@_spi(PDFRendering) import GraphicsCore

final class BilevelTests: XCTestCase {
    private func bytes(_ hex: String) throws -> Data {
        var result = Data()
        var remaining = hex[...]
        while !remaining.isEmpty {
            result.append(try XCTUnwrap(UInt8(remaining.prefix(2), radix: 16)))
            remaining = remaining.dropFirst(2)
        }
        return result
    }

    func testFaxRows() throws {
        func fax(_ hex: String, k: Int, align: Bool = false, marker: Bool = false) throws -> Data {
            try ImageDecoder.faxSamples(bytes(hex), width: 8, height: 2, k: k,
                endOfLine: marker, byteAlign: align, blackIsOne: true)
        }
        XCTAssertEqual(try fax("351498", k: 0, align: true), Data([255, 0]))
        XCTAssertEqual(try fax("26a2e0", k: -1), Data([255, 255]))
        XCTAssertEqual(try fax("0001cc000140", k: 2, marker: true), Data([0, 0]))
        XCTAssertThrowsError(try fax("0001", k: -1))
        XCTAssertThrowsError(try fax("98", k: 0, marker: true))
    }

    func testArithmeticTemplates() throws {
        // Synthetic T.88 decisions. Expected packed rows independently checked with jbig2dec.
        let page = try bytes("000000013000010000001300000010000000080000000000000000000000")
        let cases = [
            ("0003fffdff02fefefe2291d8cdc310411e7ec27378a661c935187cffac", "4576d41efc79548f673bf7f24082dd1d"),
            ("0203ff07e4d5636e9bc3c400b27244b8cd3a97f11affac", "747400021998aeed298201910b0c8bb7"),
            ("0402ffe651070506a68a02f0e161af37f86cb90787ffac", "c964998e6fe204ce20b24af70f7d39c0"),
            ("0602ff38c370f07e8d3b583bad38c275f34aed056affac", "3123cbd103370fe2c9d2e4b621e18a9d")
        ]
        for (payload, reference) in cases {
            let body = try bytes("0000001000000008000000000000000000" + payload)
            let stream = try page + bytes("00000002260001000000") + Data([UInt8(body.count)]) + body
            let result = try ImageDecoder.jbig2Samples(stream, globals: Data(), width: 16, height: 8)
            XCTAssertEqual(result, try Data(bytes(reference).map { ~$0 }))
        }
    }

    func testSharedSymbolDictionary() throws {
        let globals = try bytes("000000000000000000001e000003fffdff02fefefe0000000100000001665b2376a7c877d0054fffac")
        let stream = try bytes("000000013000010000001300000008000000030000000000000000000000" +
            "0000000206200001000000230000000800000003000000000000000000001000000001a94406615646fb0b78fcffac" +
            "0000000331000100000000")
        XCTAssertEqual(try ImageDecoder.jbig2Samples(stream, globals: globals, width: 8, height: 3),
                       Data([0x3f, 0x5f, 0xdf]))
        XCTAssertThrowsError(try ImageDecoder.jbig2Samples(stream, globals: Data(), width: 8, height: 3))
        XCTAssertThrowsError(try ImageDecoder.jbig2Samples(stream, globals: globals, width: 9, height: 3))
    }
}
