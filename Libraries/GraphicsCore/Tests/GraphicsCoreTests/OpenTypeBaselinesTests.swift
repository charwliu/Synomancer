import Foundation
@_spi(FontTables) import GraphicsCore
import XCTest

final class OpenTypeBaselinesTests: XCTestCase {
    private func words(_ values: UInt16...) -> Data {
        Data(values.flatMap { [UInt8($0 >> 8), UInt8(truncatingIfNeeded: $0)] })
    }

    private func axis(script: String, under: Int16, roman: Int16) -> Data {
        // Axis → BaseTagList and BaseScriptList → BaseScript → BaseValues.
        // The ideographic coordinate uses format 2 and the roman one format 3.
        words(4, 14) + words(2) + Data("ideoromn".utf8) + words(1) + Data(script.utf8)
            + words(8, 6, 0, 0, 1, 2, 8, 16, 2, UInt16(bitPattern: under), 5, 2, 3, UInt16(bitPattern: roman), 0)
    }

    func testAxesSelectSignedNominalCoordinatesAndScriptDefaults() throws {
        let horizontal = axis(script: "latn", under: -120, roman: 0)
        let vertical = axis(script: "DFLT", under: 0, roman: 320)
        let table = words(1, 1, 12, UInt16(12 + horizontal.count), 0, 0) + horizontal + vertical
        let bases = try XCTUnwrap(OpenTypeBaselines(table))
        let latin = try XCTUnwrap(bases.coordinates(script: "latn", vertical: false))
        XCTAssertEqual(latin.defaultTag, .roman)
        XCTAssertEqual(latin[.ideographicUnder], -120)
        XCTAssertEqual(latin[.roman], 0)
        XCTAssertNil(latin[.hanging])
        XCTAssertNil(bases.coordinates(script: "hani", vertical: false))
        let fallback = try XCTUnwrap(bases.coordinates(script: "hani", vertical: true))
        XCTAssertEqual(fallback[.ideographicUnder], 0)
        XCTAssertEqual(fallback[.roman], 320)
    }

    func testMissingAndTruncatedTablesLeaveOtherCoordinatesAvailable() throws {
        let first = axis(script: "latn", under: -120, roman: 80)
        let valid = words(1, 0, 8, 0) + first
        let partial = try XCTUnwrap(OpenTypeBaselines(Data(valid.dropLast())))
        let row = try XCTUnwrap(partial.coordinates(script: "latn", vertical: false))
        XCTAssertEqual(row[.ideographicUnder], -120)
        XCTAssertNil(row[.roman])
        XCTAssertNil(partial.coordinates(script: "latn", vertical: true))
        XCTAssertNil(OpenTypeBaselines(words(1, 0, 0, 0)))
        XCTAssertNil(OpenTypeBaselines(words(1, 1, 8, 0) + first))
        XCTAssertNil(OpenTypeBaselines(words(2, 0, 8, 0) + first))

        let brokenVertical = words(1, 0, 8, 0xFFFF) + first
        let recovered = try XCTUnwrap(OpenTypeBaselines(brokenVertical))
        XCTAssertEqual(recovered.coordinates(script: "latn", vertical: false)?[.roman], 80)
        XCTAssertNil(recovered.coordinates(script: "latn", vertical: true))
    }
}
