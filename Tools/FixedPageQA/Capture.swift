import ImageIO
import UniformTypeIdentifiers

private extension Bundle { static var module: Bundle { Bundle(for: LayoutTests.self) } }

@MainActor private final class ReviewCapture {
    private var review = BookReview()

    init() throws {
        try FileManager.default.createDirectory(at: review.directory, withIntermediateDirectories: true)
        var root = BookReview.root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
    }

    func save(_ id: String, _ system: CGImage, _ metal: CGImage, _ a: [UInt8], _ b: [UInt8],
              cpu: Double, elapsed: Double, trace: MVGFrameTrace, baseline: CGImage? = nil) throws {
        guard !review.frames.contains(where: { $0.id == id }) else { return }
        let width = system.width, height = system.height
        guard a.count == b.count, a.count == width * height * 4 else { throw CocoaError(.fileReadCorruptFile) }
        var pixels = [UInt8](repeating: 255, count: a.count)
        var total = 0, outliers = 0
        for i in stride(from: 0, to: a.count, by: 4) {
            var peak = 0
            for c in 0..<4 {
                let error = abs(Int(a[i+c]) - Int(b[i+c]))
                peak = max(peak, error)
                total += error
            }
            if peak > 32 { outliers += 1 }
            pixels[i] = UInt8(clamping: peak * 8)
            pixels[i+1] = peak > 32 ? 0 : pixels[i]
            pixels[i+2] = 0
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let diff = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8,
            bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        var images = [("System", system), ("Metal", metal), ("Diff", diff)]
        if let baseline { images.append(("Reference", baseline)) }
        for (mode, image) in images {
            let url = review.file(id, mode)
            let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(writer, image, nil)
            guard CGImageDestinationFinalize(writer) else { throw CocoaError(.fileWriteUnknown) }
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let restored = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(restored.width, width)
            XCTAssertEqual(restored.height, height)
        }
        let ms = trace.milliseconds, counts = trace.counters
        review.frames.append(.init(id: id, system: cpu, metal: elapsed, prepare: ms[.prepare] ?? 0,
            gpu: ms[.gpu] ?? 0, wait: ms[.wait] ?? 0, readback: ms[.readback] ?? 0,
            hits: counts.hits, misses: counts.misses, submissions: counts.submissions,
            mean: Double(total) / Double(a.count), outliers: Double(outliers) * 400 / Double(a.count)))
    }

    func publish(expected: Int = 14) throws {
        guard review.frames.count == expected else { throw CocoaError(.fileReadCorruptFile) }
        let previous = try? BookReview.load()
        try JSONEncoder().encode(review).write(to: BookReview.manifest, options: .atomic)
        XCTAssertEqual(try BookReview.load().frames.count, expected)
        if let previous, UUID(uuidString: previous.folder) != nil, previous.folder != review.folder {
            try? FileManager.default.removeItem(at: previous.directory)
        }
        print("FixedPageQA published \(review.folder) with \(review.frames.count) frames")
    }
}
