import XCTest
import GraphicsCore
@testable import EBookLayout

final class MathArtworkTests: XCTestCase {
    func testRadicalFractionAndOverlineRetainVectorInk() throws {
        let ink = try SRGBA(0.1, 0.3, 0.7, 0.8)
        let math = EBookMathLayout(.radical(.fraction(.overline(.token("x", .identifier)),
            .token("2", .text), rule: 1), index: nil), family: "Times", size: 22, ink: ink, display: true)
        var builder = EBookPageArtwork.Builder()
        try math.appendArtwork(to: &builder, baseline: .init(x: 8, y: 42), scale: 1.5)
        var rules = 0, paths = 0
        for command in builder.commands {
            switch command {
            case let .fill(color, rect):
                XCTAssertEqual(color, ink)
                XCTAssertGreaterThan(rect.size.width, 0)
                rules += 1
            case let .fillPath(color, path):
                XCTAssertEqual(color, ink)
                XCTAssertFalse(path.isEmpty)
                paths += 1
            default: break
            }
        }
        XCTAssertEqual(rules, 2)
        XCTAssertGreaterThanOrEqual(paths, 3)
    }
}
