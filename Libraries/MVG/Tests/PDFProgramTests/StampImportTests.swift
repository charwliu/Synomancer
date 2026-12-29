import CoreGraphics
import Foundation
import XCTest
import zlib
@testable @_spi(PDFRendering) import PDFCore
@testable import PDFViewer

final class StampImportTests: XCTestCase {
    private func load(_ data: Data) throws -> (CGRect, PDFStampImage) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        return try ViewerModel.importImage(url, pageSize: CGSize(width: 80, height: 60))
    }

    private func inflate(_ data: Data, count: Int) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: count)
        var length = uLong(count)
        let status = data.withUnsafeBytes {
            uncompress(&output, &length, $0.bindMemory(to: Bytef.self).baseAddress, uLong(data.count))
        }
        XCTAssertEqual(status, Z_OK)
        XCTAssertEqual(Int(length), count)
        return output
    }

    func testJPEG2000SoftMaskAndRawCodestream() throws {
        // Lossless 2 × 1 red and green, with and without an alpha channel.
        let alpha = try XCTUnwrap(Data(base64Encoded: "AAAADGpQICANCocKAAAAFGZ0eXBqcDIgAAAAAGpwMiAAAAAtanAyaAAAABZpaGRyAAAAAQAAAAIABAcHAAAAAAAPY29scgEAAAAAABAAAACeanAyY/9P/1EAMgAAAAAAAgAAAAEAAAAAAAAAAAAAAAIAAAABAAAAAAAAAAAABAcBAQcBAQcBAQcBAf9SAAwAAAABAQAEBAAB/1wABEBA/2QAJQABQ3JlYXRlZCBieSBPcGVuSlBFRyB2ZXJzaW9uIDIuNS40/5AACgAAAAAAIwAB/5PPtAwHg3/fgBAMBd+AEABXz7QICxf/2Q=="))
        let rgb = try XCTUnwrap(Data(base64Encoded: "AAAADGpQICANCocKAAAAFGZ0eXBqcDIgAAAAAGpwMiAAAAAtanAyaAAAABZpaGRyAAAAAQAAAAIAAwcHAAAAAAAPY29scgEAAAAAABAAAACWanAyY/9P/1EALwAAAAAAAgAAAAEAAAAAAAAAAAAAAAIAAAABAAAAAAAAAAAAAwcBAQcBAQcBAf9SAAwAAAABAQAEBAAB/1wABEBA/2QAJQABQ3JlYXRlZCBieSBPcGVuSlBFRyB2ZXJzaW9uIDIuNS40/5AACgAAAAAAHgAB/5PPtAwHg3/fgBAMBd+AEABX/9k="))
        let start = try XCTUnwrap(rgb.range(of: Data("jp2c".utf8))).upperBound
        for data in [alpha, rgb, Data(rgb[start...])] {
            let (box, image) = try load(data)
            XCTAssertEqual(box, CGRect(x: 24, y: 22, width: 32, height: 16))
            XCTAssertEqual(try inflate(image.rgb, count: 6), [255, 0, 0, 0, 255, 0])
            if data == alpha {
                XCTAssertEqual(try inflate(XCTUnwrap(image.mask), count: 2), [128, 255])
            } else {
                XCTAssertNil(image.mask)
            }
        }
        XCTAssertThrowsError(try load(alpha.prefix(32)))
    }

    func testOrientationAndThumbnailLimit() throws {
        // 2 × 1 JPEG with EXIF orientation 6, then an opaque 4096 × 2 PNG.
        let jpeg = try XCTUnwrap(Data(base64Encoded: "/9j/4QAiRXhpZgAASUkqAAgAAAABABIBAwABAAAABgAAAAAAAAD/4AAQSkZJRgABAQAAAQABAAD/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/2wBDAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/wAARCAABAAIDASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAn/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFQEBAQAAAAAAAAAAAAAAAAAACQr/xAAUEQEAAAAAAAAAAAAAAAAAAAAA/9oADAMBAAIRAxEAPwCL4Ap1/D//2Q=="))
        let (box, rotated) = try load(jpeg)
        XCTAssertEqual([rotated.width, rotated.height], [1, 2])
        XCTAssertEqual(box, CGRect(x: 35.5, y: 21, width: 9, height: 18))
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAEAAAAAACCAYAAADYtRnSAAAAO0lEQVR4nO3OIQEAAAACIP+f1hkWWEAKAAAAAAAAAAAAAAAAAAAA3OUdAAAAAAAAAAAAAAAAAAAAANoBQ4SHckbdK/wAAAAASUVORK5CYII="))
        let (_, scaled) = try load(png)
        XCTAssertEqual([scaled.width, scaled.height], [2048, 1])
        XCTAssertNil(scaled.mask)
        XCTAssertThrowsError(try load(Data()))
        XCTAssertThrowsError(try load(Data("%PDF-1.7".utf8)))
    }
}
