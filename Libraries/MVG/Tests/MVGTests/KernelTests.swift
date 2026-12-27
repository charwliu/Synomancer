import Metal
import XCTest

@testable import MVG

final class KernelTests: XCTestCase {
    func testFirstVectorPageRetainsAtlasAndAllPipelineGroups() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        var pipelines = try Pipelines(device: device, glyphOnly: true)
        let coverage = try pipelines.coverageState()
        XCTAssertFalse(pipelines.hasVectorKernels)
        let names = ["bbox_clear", "binning", "clip_leaf", "clip_reduce", "coarse", "flatten",
                     "path_count", "path_count_setup", "path_tiling", "path_tiling_setup",
                     "draw_reduce", "draw_leaf", "tile_alloc", "backdrop_dyn", "pathtag_reduce",
                     "pathtag_reduce2", "pathtag_scan", "pathtag_scan1", "pathtag_scan_small",
                     "compensated_prefix", "layer_effect", "turbulence_effect"]
        for name in names + Antialiasing.allCases.map(\.kernel) {
            let state = try pipelines.state(for: name)
            XCTAssertTrue(try pipelines.state(for: name) === state, name)
        }
        XCTAssertTrue(try pipelines.coverageState() === coverage)
        XCTAssertTrue(pipelines.hasVectorKernels)
    }

    func testPDFSharesCompiledStatesWithoutPromotingGlyphOnlyRequests() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        var first = try Pipelines.pdf(device: device, glyphOnly: false)
        var second = try Pipelines.pdf(device: device, glyphOnly: false)
        var text = try Pipelines.pdf(device: device, glyphOnly: true)
        XCTAssertTrue(try first.coverageState() === text.coverageState())
        XCTAssertTrue(try first.atlasState(format: .rgba8Unorm) === second.atlasState(format: .rgba8Unorm))
        XCTAssertTrue(try first.state(for: "fine_area") === second.state(for: "fine_area"))
        XCTAssertFalse(text.hasVectorKernels)
    }

    func testComputePipelines() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        var pipelines = try Pipelines(device: device)
        for name in ["flatten", "path_tiling"] + Antialiasing.allCases.map(\.kernel) {
            let first = try pipelines.state(for: name)
            XCTAssertTrue(try pipelines.state(for: name) === first)
        }
    }
}
