import Metal
import XCTest

@testable import SwiftMMVG

final class KernelTests: XCTestCase {
    func testComputePipelines() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let states = try Pipelines(device: device).states
        XCTAssertNotNil(states["fine_area"])
        XCTAssertNotNil(states["flatten"])
        XCTAssertNotNil(states["path_tiling"])
    }
}
