import CoreText
import ImageIO
import Metal
import XCTest

@testable import SwiftMMVG

final class PathTests: XCTestCase {
    func testSVGPath() throws {
        let path = try VectorPath(svgPath: "m1e1,10 30 0v30h-30Z M12 12q2 -1 3 3t3 3c1 1 1 2 3 0s2 1 1 0")
        let replay = try VectorPath(svgPath: path.svgPath)
        XCTAssertEqual(replay.svgPath, path.svgPath)
        let circle = try VectorPath(svgPath: "M10 30 a20 20 0 1 1 40 0 a20 20 0 1 1 -40 0z")
        var scene = Scene()
        scene.fill(circle, with: .solid(RGBA(1, 0, 0, 0.5)))
        let image = try VectorRenderer().render(scene, width: 64, height: 64)
        var color: UInt32 = 0
        image.getBytes(&color, bytesPerRow: 4, from: MTLRegionMake2D(30, 30, 1, 1), mipmapLevel: 0)
        XCTAssertEqual(color, 0x8000_0080)
        for bad in ["z", "10 10", "M1.0", "M0 0 z 2", "M0 0x2", "M0 1l3 4e", "M0 1A1 1 1 2 1 2 2"] {
            XCTAssertThrowsError(try VectorPath(svgPath: bad))
        }
    }

    func testSVGCoordinateOverflow() throws {
        for path in ["M3e38 0h3e38", "M0 -3e38v-3e38", "M0 0Q0 0 3e38 0T0 0"] {
            XCTAssertThrowsError(try VectorPath(svgPath: path)) { error in
                XCTAssertEqual(error as? VectorError, .invalidGeometry)
            }
        }
        // A smooth curve without a previous control starts at the current point.
        let path = try VectorPath(svgPath: "M3e38 0T0 0")
        XCTAssertFalse(path.svgPath.contains("inf"))
    }

    func testText() throws {
        let font = CTFontCreateWithName("Helvetica" as CFString, 32, nil)
        let glyphs = VectorPath.text("Metal 中文", font: font)
        XCTAssertFalse(glyphs.commands.isEmpty)
        var scene = Scene()
        scene.fill(glyphs, with: .solid(.white), transform: .translation(2, 38))
        let texture = try VectorRenderer().render(scene, width: 256, height: 48)
        let image = try VectorRenderer.snapshot(texture)
        let bytes = try XCTUnwrap(image.dataProvider?.data)
        XCTAssertTrue((bytes as Data).contains(255))
    }

    // Optional external fixture. Parse only the attributes used by tiger.svg.
    func testTigerFixture() throws {
        let env = ProcessInfo.processInfo.environment
        guard let input = env["MMVG_TIGER"] else { throw XCTSkip("Set MMVG_TIGER to the original tiger.svg") }
        let reader = Tiger()
        let parser = XMLParser(data: try Data(contentsOf: URL(fileURLWithPath: input)))
        parser.delegate = reader
        XCTAssertTrue(parser.parse())
        if let failure = reader.failure { throw failure }
        XCTAssertEqual(reader.count, 301)
        let renderer = try VectorRenderer()
        let texture = try renderer.render(reader.scene, width: 990, height: 1020)
        let image = try VectorRenderer.snapshot(texture)
        let data = try XCTUnwrap(image.dataProvider?.data) as Data
        let painted = stride(from: 3, to: data.count, by: 4).filter { data[$0] != 0 }.count
        XCTAssertGreaterThan(painted, 100_000)
        XCTAssertLessThan(painted, 990 * 1020)
        print("Tiger paths", reader.count, "nonempty pixels", painted, "arena", renderer.scratchBytes)
        func save(_ image: CGImage, suffix: String) throws {
            guard let output = env["MMVG_PNG"] else { return }
            var url = URL(fileURLWithPath: output)
            if !suffix.isEmpty {
                url = url.deletingPathExtension().appendingPathExtension(suffix).appendingPathExtension("png")
            }
            let dest = try XCTUnwrap(
                CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(dest, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
        }
        try save(image, suffix: "")
        for mode in [Antialiasing.msaa8, .msaa16] {
            let msaa = try renderer.render(reader.scene, width: 990, height: 1020, antialiasing: mode)
            let snapshot = try VectorRenderer.snapshot(msaa)
            let pixels = try XCTUnwrap(snapshot.dataProvider?.data) as Data
            let count = stride(from: 3, to: pixels.count, by: 4).filter { pixels[$0] != 0 }.count
            XCTAssertLessThan(abs(count - painted), painted / 100)
            XCTAssertNotEqual(pixels, data)
            try save(snapshot, suffix: String(describing: mode))
            print("Tiger", mode, "nonempty pixels", count)
        }
    }
}

private final class Tiger: NSObject, XMLParserDelegate {
    var count = 0
    var scene = Scene()
    var failure: Error?
    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
        qualifiedName: String?, attributes a: [String: String]
    ) {
        guard elementName == "path", let d = a["d"] else { return }
        func rgb(_ name: String) -> RGBA? {
            guard let value = a[name], value.hasPrefix("rgb(") else { return nil }
            let channels = value.dropFirst(4).dropLast().split(separator: ",").compactMap { Float($0) }
            guard channels.count == 3 else { return nil }
            return RGBA(channels[0] / 255, channels[1] / 255, channels[2] / 255)
        }
        do {
            let path = try VectorPath(svgPath: d)
            let t = Transform(2, 0, 0, -2, 0, 1020)
            if let fill = rgb("fill") {
                scene.fill(
                    path, with: .solid(fill), rule: a["fill-rule"] == "evenodd" ? .evenOdd : .nonZero,
                    transform: t)
            } else if let stroke = rgb("stroke"), let width = Float(a["stroke-width"] ?? "") {
                scene.stroke(path, with: .solid(stroke), style: Stroke(width: width), transform: t)
            } else {
                throw VectorError.invalidPaint
            }
            count += 1
        } catch {
            failure = error
            parser.abortParsing()
        }
    }
}
