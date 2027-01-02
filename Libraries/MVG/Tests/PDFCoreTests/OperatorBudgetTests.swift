import CoreGraphics
import PDFCore
import PDFRenderer
import XCTest

final class OperatorBudgetTests: XCTestCase {
    @MainActor func testDenseStateAndDiscardedPathsPreserveClippingAndPixels() async throws {
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        // Repeat a compact Form to exercise shared accounting without a huge input file.
        let discarded = String(repeating: "0 0 1 1 re ", count: 1000) + "n "
        let state = String(repeating: "1 w 2 w ", count: 600)
        let tail = "20 20 25 25 re W* n 1 0 0 rg 8 10 80 60 re f"
        let dense = fixture(String(repeating: "/Fm Do ", count: 180) + tail, form: state)
        let expected = try await pixels(fixture(tail))
        let actual = try await pixels(dense)
        XCTAssertEqual(actual, expected)
        let discardedPage = fixture(String(repeating: discarded, count: 401) + tail)
        let afterDiscard = try await pixels(discardedPage)
        XCTAssertEqual(afterDiscard, expected)
        let noClip = try await pixels(fixture("1 0 0 rg 8 10 80 60 re f"))
        XCTAssertNotEqual(actual, noClip)
    }

    func testSharedOperationLimitsAndOriginalOrdinal() throws {
        // Fixed-size state updates count toward the 1.2M total, even in compact Forms.
        let nested = fixture(String(repeating: "/Fm Do ", count: 1_200), form: String(repeating: "1 w ", count: 1000))
        XCTAssertThrowsError(try program(nested)) { error in
            XCTAssertTrue(String(describing: error).contains("operation budget"))
        }
        // Saves and restores also count toward the 400K command budget.
        XCTAssertThrowsError(try program(fixture(String(repeating: "q Q ", count: 200_001)))) { error in
            XCTAssertEqual(String(describing: error), "operation budget")
        }
        XCTAssertThrowsError(try program(fixture("1 w 1 2 m n 3 w Q"))) { error in
            XCTAssertTrue(String(describing: error).contains("#5 Q: unbalanced Q"))
        }
    }
}
