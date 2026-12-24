import XCTest
@_spi(Rendering) import GraphicsCore

final class GaussianKernelTests: XCTestCase {
    func testDirectAndSummedKernelWorkLimits() throws {
        let direct = try XCTUnwrap(GaussianKernel(sigma: 256, length: 400, pixels: 400 * 400))
        guard case .direct(let weights) = direct else { return XCTFail("expected direct convolution") }
        XCTAssertEqual(weights.count, 769)
        XCTAssertEqual(weights[0] + 2 * weights.dropFirst().reduce(0, +), 1, accuracy: 1e-6)

        for sigma in [256.0, 2500.0] {
            let kernel = try XCTUnwrap(GaussianKernel(sigma: sigma, length: 480, pixels: 480 * 480))
            guard case .summedBoxes(let boxes) = kernel else { return XCTFail("expected a bounded kernel") }
            XCTAssertLessThanOrEqual(boxes.count, 48)
            XCTAssertEqual(boxes.first?.radius, 479)
            XCTAssertTrue(boxes.allSatisfy { $0.weight.isFinite && $0.weight > 0 })
        }
        XCTAssertNil(GaussianKernel(sigma: 2500, length: 8192, pixels: 8192 * 8192))
        XCTAssertNil(GaussianKernel(sigma: .infinity, length: 480, pixels: 480 * 480))
        let extreme = try XCTUnwrap(GaussianKernel(sigma: .greatestFiniteMagnitude, length: 480, pixels: 480 * 480))
        guard case .summedBoxes(let boxes) = extreme else { return XCTFail("expected a bounded kernel") }
        XCTAssertTrue(boxes.isEmpty)
    }
}
