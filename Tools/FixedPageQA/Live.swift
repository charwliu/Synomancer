import Metal
import QuartzCore
@_spi(Reader) import EBookRenderer
@_spi(Reader) import EBookSystemRenderer
@_spi(Reader) import EBookMVGRenderer
@_spi(EBook) import MVG

/// The preview consumer receives only the newest image. No display clock
/// throttles the producer, and no page-sized images accumulate in a queue.
struct LiveProse {
    struct Sample: Sendable {
        let metal: Bool
        let frames: Int
        let elapsed: Double
        var fps: Double { Double(frames) / elapsed }
    }

    static func run(book name: String, quantize: Bool, previewMetal: Bool,
                    preview: @escaping @MainActor @Sendable (CGImage) -> Void,
                    report: @escaping @MainActor @Sendable (Sample) -> Void) async throws {
        guard let root = Bundle.main.url(forResource: "Fixtures", withExtension: nil),
              let device = MTLCreateSystemDefaultDevice() else { throw CocoaError(.fileReadNoSuchFile) }
        let (book, chapter) = try FileLayoutBook.matched(root: root, name: name)
        func snapshot(_ backend: LayoutAppearance.TextBackend) throws -> EBookTextPageSnapshot {
            let configuration = EBookLayout.Configuration(viewport: CGSize(width: 1032, height: 1376),
                appearance: LayoutAppearance(columns: .single, textBackend: backend))
            let layout = try EBookLayout(package: book, chapter: chapter, configuration: configuration)
            guard let page = layout.pages.first, !page.columns.isEmpty,
                  page.columns.flatMap(\.lines).allSatisfy({ $0.textBackend == backend }),
                  let result = try EBookTextPageSnapshot(EBookNativePage(layout: layout, index: 0), pixelsPerPoint: 2)
            else { throw CocoaError(.fileReadCorruptFile) }
            return result
        }
        let ct = try snapshot(.coreText)
        let hb = try snapshot(.harfBuzz)
        let system = SystemPageRenderer()
        let gpu = try EBookMetalPageRenderer(renderer: MVGRenderer(device: device), quantizeHB: quantize)
        try Task.checkCancellation()
        // Warm both backends and reject unexpected vector or fallback drawing.
        let first = try system.render(ct)
        let trace = MVGFrameTrace()
        let second = try await MVGFrameTrace.$current.withValue(trace) { try await gpu.render(hb) }
        guard trace.directGlyphBatches > 0, trace.counters.submissions > 0 else { throw CocoaError(.featureUnsupported) }
        await preview(previewMetal ? second : first)

        let (images, producer) = AsyncStream<CGImage>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let consumer = Task { @MainActor in
            for await image in images {
                guard !Task.isCancelled else { return }
                preview(image)
            }
        }
        defer { producer.finish(); consumer.cancel() }
        var metal = false
        while !Task.isCancelled {
            var frames = 0
            let start = CACurrentMediaTime()
            var now = start
            var nextPreview = start
            repeat {
                try Task.checkCancellation()
                // Direct render calls bypass the page texture cache. Metal returns
                // only after GPU completion and publication of a readable CGImage.
                let image: CGImage
                if metal {
                    image = try await gpu.render(hb)
                } else {
                    image = try autoreleasepool { try system.render(ct) }
                }
                frames += 1
                now = CACurrentMediaTime()
                if metal == previewMetal, now >= nextPreview {
                    producer.yield(image)
                    nextPreview = now + 1.0 / 30
                }
            } while now - start < 1
            let sample = Sample(metal: metal, frames: frames, elapsed: now - start)
            print("LiveProse \(name) \(metal ? "HB Metal" : "CT System") frames=\(frames) seconds=\(sample.elapsed) fps=\(sample.fps)")
            await report(sample)
            metal.toggle()
        }
    }
}
