import Metal
import XCTest

@testable import SwiftMMVG

final class KernelTests: XCTestCase {
    func testComputePipelines() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        var pipelines = try Pipelines(device: device)
        for name in ["flatten", "path_tiling"] + Antialiasing.allCases.map(\.kernel) {
            let first = try pipelines.state(for: name)
            XCTAssertTrue(try pipelines.state(for: name) === first)
        }
    }
}
