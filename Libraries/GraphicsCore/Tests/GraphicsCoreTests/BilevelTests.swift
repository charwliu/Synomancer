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

extension BilevelTests {
    func testDamagedFaxRowRequiresBoundaryAndBudget() throws {
        let sample = try bytes("0013514004e00330")
        func decode(_ data: Data, _ budget: Int, _ eol: Bool = true) throws -> Data {
            try ImageDecoder.faxSamples(data, width: 8, height: 3, k: 0, endOfLine: eol,
                                        byteAlign: false, blackIsOne: true, damagedRowsBeforeError: budget)
        }
        XCTAssertEqual(try decode(sample, 1), Data([255, 255, 0]))
        XCTAssertThrowsError(try decode(sample, 0))
        XCTAssertThrowsError(try decode(sample, 1, false))
        XCTAssertThrowsError(try decode(sample.prefix(6), 1))
    }

    func testRetainedBitmapStatisticsAcrossGlobalsAndLocalDictionary() throws {
        let globals = try bytes("000000000000000000001e020003fffdff02fefefe0000000100000001665b2376a7c877d0054fffac")
        let page = "000000013000010000001300000008000000030000000000000000000000"
        let local = "00000002002000010000001e010003fffdff02fefefe0000000100000001665b5eefa7c877d0054fffac"
        let text = "0000000306200201000000230000000800000003000000000000000000001000000001a94406615646fb0b78fcffac"
        func decode(_ shared: Data, _ dictionary: String) throws -> Data {
            try ImageDecoder.jbig2Samples(bytes(page + dictionary + text + "0000000431000100000000"),
                                          globals: shared, width: 8, height: 3)
        }
        XCTAssertEqual(try decode(globals, local), Data([159, 31, 127]))
        var discarded = globals
        discarded[11] = 0
        XCTAssertThrowsError(try decode(discarded, local))
        XCTAssertThrowsError(try decode(globals, local.replacingOccurrences(of: "1e0100", with: "1e0000")))
    }

    func testConsecutiveDamagedRowsUseWhiteThenResume() throws {
        let eol = "000000000001"
        for k in [0, 2] {
            let tag = k == 0 ? "" : "1"
            let black = tag + "00110101000101"
            let bad = tag + "00111"
            let bits = [black, bad, bad, black].map { eol + $0 }.joined() + "0000000"
            let data = Data(stride(from: 0, through: bits.count - 8, by: 8).map {
                UInt8(bits.dropFirst($0).prefix(8), radix: 2)!
            })
            func decode(_ budget: Int) throws -> Data {
                try ImageDecoder.faxSamples(data, width: 8, height: 4, k: k, endOfLine: true,
                                            byteAlign: false, blackIsOne: true, damagedRowsBeforeError: budget)
            }
            XCTAssertEqual(try decode(2), Data([255, 255, 0, 255]))
            XCTAssertThrowsError(try decode(1))
        }
    }

    func testHuffmanRefinementAndHalftone() throws {
        let page = "000000013000010000001300000008000000010000000000000000000000"
        let region = "0000000800000001000000000000000000"
        func decode(_ hex: String) throws -> Data {
            try ImageDecoder.jbig2Samples(bytes(page + hex + "0000000631000100000000"),
                                          globals: Data(), width: 8, height: 1)
        }
        // Synthetic embedded streams. Reference pixels independently verified with jbig2dec.
        let dictionary = "00000002000001000000100001000000010000000175fc00a50040"
        let text = "00000003062002010000002d" + region + "00110000000000010100000000000000000000000000000000000004"
        XCTAssertEqual(try decode(dictionary + text), Data([0x5a]))
        XCTAssertThrowsError(try decode(text))
        let table = "000000023500010000000a00000000010000000280"
        let custom = "000000030020020100000010000d000000010000000175fc00a50040"
        let label = "00000004062003010000002d" + region + "00110000000000010100000000000000000000000000000000000004"
        XCTAssertEqual(try decode(table + custom + label), Data([0x5a]))
        XCTAssertThrowsError(try decode(custom + label))
        let pattern = "00000002100001000000090101010000000123a0"
        let grid = "00000003162002010000002c" + region + "01000000080000000100000000000000000100000026a280080080"
        XCTAssertEqual(try decode(pattern + grid), Data([0]))
        XCTAssertThrowsError(try decode(pattern + grid.dropLast(4)))
        let refine = "000000032a000100000021" + region + "014fe78c200e1dc7cf0111c4b26fffac"
        XCTAssertEqual(try decode(refine), Data([0xf0]))
        let generic = "00000002260001ffffffff" + region
        XCTAssertEqual(try decode(generic + "0126a280000000000001"), Data([0]))
        XCTAssertThrowsError(try decode(generic + "0126a280000000000002"))
        let arithmetic = "0602ff38c370f07e8d3b583bad38c275f34aed056affac"
        XCTAssertEqual(try decode(generic + arithmetic + "00000001"),
                       try decode("0000000226000100000028" + region + arithmetic))
    }
}
