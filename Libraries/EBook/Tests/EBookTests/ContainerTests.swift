import XCTest
import BookCompression
@_spi(Reader) import EBook

final class ContainerTests: XCTestCase {
    private func fixture(_ bytes: Data) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try bytes.write(to: file)
        addTeardownBlock { try FileManager.default.removeItem(at: file) }
        return file
    }

    func testLocatorRoundTripAndRenditionValidation() throws {
        let location = EBookLocation.text(spine: 1, utf16: 42, affinity: .downstream)
        let locator = try EBookLocator(revision: "a", rendition: .mobi6, spineID: "chapter",
                                      location: location, source: .mobi6(filepos: 68))
        let encoded = try JSONEncoder().encode(locator)
        XCTAssertEqual(try JSONDecoder().decode(EBookLocator.self, from: encoded), locator)
        XCTAssertThrowsError(try EBookLocator(revision: "a", rendition: .epub, spineID: "chapter",
                                              location: location, source: .mobi6(filepos: 68)))
    }

    func testFixedLocatorCoordinatePair() throws {
        let locator = try EBookLocator(revision: "a", rendition: .epub, spineID: "chapter",
                                       location: .fixed(spine: 0, normalized: .init(x: 0.25, y: 0.75)))
        let data = try JSONEncoder().encode(locator)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["normalized"] as? [Double], [0.25, 0.75])
        XCTAssertEqual(try JSONDecoder().decode(EBookLocator.self, from: data), locator)
        for invalid in [[0.5], [0, 0, 0], [0, 1.25]] {
            json["normalized"] = invalid
            let bad = try JSONSerialization.data(withJSONObject: json)
            XCTAssertThrowsError(try JSONDecoder().decode(EBookLocator.self, from: bad))
        }
    }

    func testArchive() throws {
        // Stored mimetype and raw-deflate ch.xhtml, produced by Python zipfile.
        var bytes = try XCTUnwrap(Data(base64Encoded:
            "UEsDBBQAAAAAADm0ll1vYassFAAAABQAAAAIAAAAbWltZXR5cGVhcHBsaWNhdGlvbi9lcHViK3ppcFBLAwQUAAAACAA5tJZdA+Yn/w8AAAANAAAACAAAAGNoLnhodG1ssymwe7Jj7bNp7Tb6BXYAUEsBAhQDFAAAAAAAObSWXW9hqywUAAAAFAAAAAgAAAAAAAAAAAAAAIABAAAAAG1pbWV0eXBlUEsBAhQDFAAAAAgAObSWXQPmJ/8PAAAADQAAAAgAAAAAAAAAAAAAAIABOgAAAGNoLnhodG1sUEsFBgAAAAACAAIAbAAAAG8AAAAAAA=="))
        let archive = try Archive(file: fixture(bytes))
        XCTAssertEqual(try archive.data(for: "mimetype"), Data("application/epub+zip".utf8))
        XCTAssertEqual(try archive.data(for: "ch.xhtml"), Data("<p>中文</p>".utf8))
        XCTAssertNil(try archive.data(for: "absent"))
        XCTAssertThrowsError(try archive.data(for: "ch.xhtml", limit: 12)) {
            XCTAssertEqual($0 as? ArchiveError, .resourceLimit)
        }
        let name = Data("mimetype".utf8)
        let entry = try XCTUnwrap(bytes.range(of: name, options: .backwards))
        var unsafe = bytes
        unsafe.replaceSubrange(entry, with: "../a.txt".utf8)
        XCTAssertThrowsError(try Archive(file: fixture(unsafe))) {
            XCTAssertEqual($0 as? ArchiveError, .invalidArchive)
        }
        var encrypted = bytes
        // The flags start at byte 8 in the 46-byte central directory header.
        encrypted[entry.lowerBound - 46 + 8] |= 1
        XCTAssertThrowsError(try Archive(file: fixture(encrypted))) {
            XCTAssertEqual($0 as? ArchiveError, .protectedBook)
        }
        bytes[38] ^= 1
        let corrupted = try Archive(file: fixture(bytes))
        XCTAssertThrowsError(try corrupted.data(for: "mimetype")) {
            XCTAssertEqual($0 as? ArchiveError, .invalidArchive)
        }
        bytes.removeLast()
        XCTAssertThrowsError(try Archive(file: fixture(bytes)))
    }

    func testSharedDeflateDistinguishesPrefixAndWholeStream() throws {
        let stream = Data([0xCB, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0, 42])
        let decoded = try XCTUnwrap(BookDeflate.prefix(stream, size: 5, zlibHeader: false))
        XCTAssertEqual(decoded.data, Data("hello".utf8))
        XCTAssertEqual(decoded.consumed, 7)
        XCTAssertNil(try BookDeflate.inflate(stream, size: 5, zlibHeader: false))
        XCTAssertNil(try BookDeflate.prefix(stream, size: 4, zlibHeader: false))
    }

    // Palm database containing a MOBI6 record and optionally a KF8 part.
    private func mobi(hybrid: Bool, protected: Bool = false) -> Data {
        func put(_ value: Int, at offset: Int, width: Int = 4, in data: inout Data) {
            for i in 0..<width {
                data[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * (width - i - 1)))
            }
        }
        var data = Data(repeating: 0, count: hybrid ? 112 : 96)
        data.replaceSubrange(60..<68, with: "BOOKMOBI".utf8)
        put(hybrid ? 4 : 2, at: 76, width: 2, in: &data)
        for part in 0..<(hybrid ? 2 : 1) {
            let text = part == 0 ? Data([0x43, 0x61, 0x66, 0xE9]) : Data("中文".utf8)
            let table = 78 + part * 16
            put(data.count, at: table, in: &data)
            var header = Data(repeating: 0, count: 256)
            header.replaceSubrange(16..<20, with: "MOBI".utf8)
            put(1, at: 0, width: 2, in: &header)
            put(text.count, at: 4, in: &header)
            put(1, at: 8, width: 2, in: &header)
            put(4096, at: 10, width: 2, in: &header)
            put(protected ? 1 : 0, at: 12, width: 2, in: &header)
            put(240, at: 20, in: &header)
            put(part == 0 ? 1252 : 65001, at: 28, in: &header)
            put(part == 0 ? 6 : 8, at: 36, in: &header)
            if hybrid && part == 0 {
                put(64, at: 128, in: &header)
                header.append(contentsOf: "EXTH".utf8)
                for field in [24, 1, 121, 12, 2] {
                    header.append(contentsOf: [0, 0, 0, UInt8(field)])
                }
            }
            data.append(header)
            put(data.count, at: table + 8, in: &data)
            data.append(text)
        }
        return data
    }

    func testKindleRenditionsAndByteOffsets() throws {
        for hybrid in [false, true] {
            let file = try KindleContainer(file: fixture(mobi(hybrid: hybrid)))
            XCTAssertEqual(file.container, hybrid ? .hybridKindle : .kindle)
            XCTAssertEqual(file.usesKF8, hybrid)
            var text = Data()
            try file.readTextRecords { range, data in
                XCTAssertEqual(range, 0..<(hybrid ? 6 : 4))
                text.append(data)
            }
            XCTAssertEqual(file.encoding.decode(text), hybrid ? "中文" : "Café")
        }
    }

    func testKindleFailures() throws {
        XCTAssertThrowsError(try KindleContainer(file: fixture(mobi(hybrid: false, protected: true)))) {
            XCTAssertEqual($0 as? KindleFailure, .protectedBook)
        }
        var data = mobi(hybrid: false)
        data[89] = 0
        data[88] = 0
        XCTAssertThrowsError(try KindleContainer(file: fixture(data))) {
            XCTAssertEqual($0 as? KindleFailure, .damagedKindleBook)
        }
    }
}
