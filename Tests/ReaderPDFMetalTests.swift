import Metal
import CoreGraphics
import QuartzCore
import PDFKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Pixel checks run offscreen. The optional display test uses drawable presentation timestamps.
/// Two 512 px tiles from the seam fixture have two extra samples at the join.
@MainActor
final class ReaderPDFMetalTests {
    #if !targetEnvironment(simulator)
    /// Exercise the shipping fragment shader, including channel order, transparent
    /// gutters, padded source rows, tile bleed and premultiplied annotation ink.
    static func checkCanvas() async throws {
        guard ReaderPDFSurface.metalEnabled, let device = ReaderPDFSurface.device else { return }
        let tiles = [CGRect(x: 0, y: 10, width: 256, height: 256),
                     CGRect(x: 256.5, y: 0, width: 128, height: 256)]
        var moved = tiles.map { $0.offsetBy(dx: -0.25, dy: 0.125) }
        precondition(ReaderPDFMetalCanvas.translation(from: tiles, to: moved, scale: 4) == CGPoint(x: -0.25, y: 0.125))
        moved[1].origin.x += 0.25
        precondition(ReaderPDFMetalCanvas.translation(from: tiles, to: moved, scale: 4) == nil)
        moved[1] = tiles[1].offsetBy(dx: -0.25, dy: 0.125)
        moved[0].size.width += 0.25
        precondition(ReaderPDFMetalCanvas.translation(from: tiles, to: moved, scale: 4) == nil)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let paper = ReaderPDFSurface.draw(width: 4, height: 2, stride: 64, alpha: .noneSkipLast, space: space) {
            $0.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            $0.fill(CGRect(x: 0, y: 0, width: 4, height: 2))
            $0.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
            $0.fill(CGRect(x: 1, y: 1, width: 2, height: 1))
        }!
        let ink = ReaderPDFSurface.draw(width: 1, height: 1, stride: 64, alpha: .premultipliedLast, space: space) {
            $0.setFillColor(red: 0, green: 1, blue: 0, alpha: 0.5)
            $0.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }!
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 3, height: 2, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        let texture = device.makeTexture(descriptor: descriptor)!
        let command = device.makeCommandQueue()!.makeCommandBuffer()!
        try ReaderPDFMetalCanvas.encode([
            .init(surface: paper, source: CGRect(x: 1, y: 0, width: 2, height: 2),
                  destination: CGRect(x: 12, y: 8, width: 2, height: 2), overlay: false),
            .init(surface: ink, source: CGRect(x: 0, y: 0, width: 1, height: 1),
                  destination: CGRect(x: 13, y: 9, width: 1, height: 1), overlay: true)
        ], frame: CGRect(x: 11, y: 8, width: 3, height: 2), to: texture, command: command)
        let success = await withCheckedContinuation { done in
            command.addCompletedHandler { done.resume(returning: $0.status == .completed) }
            command.commit()
        }
        precondition(success)
        var pixels = [UInt8](repeating: 0, count: 24)
        texture.getBytes(&pixels, bytesPerRow: 12, from: MTLRegionMake2D(0, 0, 3, 2), mipmapLevel: 0)
        let expected = [0,0,0,0, 255,0,0,255, 255,0,0,255, 0,0,0,0, 0,0,255,255, 0,128,127,255]
        precondition(zip(pixels, expected).allSatisfy { abs(Int($0) - $1) <= 1 }, "Canvas BGRA \(pixels)")
        print("Production Metal paper, annotation, crop and transparent gutter passed.")
    }
    #endif

    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let inputs: [MTLTexture]
    private let outputs: [MTLTexture]
    private var free: [Int]
    private var pending: UInt32?
    private var submitted: [UInt32] = []
    private var finished = Set<UInt32>()

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void compose(texture2d<float, access::read> left [[texture(0)]],
                        texture2d<float, access::read> right [[texture(1)]],
                        texture2d<float, access::write> target [[texture(2)]],
                        constant uint& frame [[buffer(0)]],
                        uint2 p [[thread_position_in_grid]]) {
        float3 rgb = p.x < 512 ? left.read(p).rgb : right.read(p - uint2(510, 0)).rgb;
        bool display = frame >= 256;
        if (p.y == (display ? 320 + frame % 64 : 380)) rgb = mix(rgb, float3(1, 0, 0), 0.5);
        target.write(float4(rgb, display ? 1.0 : float(frame) / 255.0), p);
    }
    """

    private init(device: MTLDevice, images: [CGImage], slots: Int) throws {
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        pipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "compose")!)
        queue = device.makeCommandQueue()!
        func texture(_ width: Int, _ usage: MTLTextureUsage) -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                                                                      width: width, height: 512, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = usage
            return device.makeTexture(descriptor: descriptor)!
        }
        inputs = images.map { image in
            precondition(image.width == 514 && image.height == 512)
            let input = texture(image.width, .shaderRead)
            let data = image.dataProvider!.data!
            input.replace(region: MTLRegionMake2D(0, 0, 514, 512), mipmapLevel: 0,
                          withBytes: CFDataGetBytePtr(data)!, bytesPerRow: image.bytesPerRow)
            return input
        }
        outputs = (0..<slots).map { _ in texture(1024, .shaderWrite) }
        free = Array(outputs.indices)
    }

    private func submit(_ frame: UInt32) {
        guard let slot = free.popLast() else { pending = frame; return }
        let command = queue.makeCommandBuffer()!
        encode(frame, to: outputs[slot], command: command)
        command.addCompletedHandler { [weak self] result in
            precondition(result.status == .completed)
            Task { @MainActor in self?.complete(slot, frame: frame) }
        }
        submitted.append(frame)
        command.commit()
    }

    private func complete(_ slot: Int, frame: UInt32) {
        precondition(finished.insert(frame).inserted && !free.contains(slot))
        for y in [180, 380] {
            var pixels = [UInt8](repeating: 0, count: 8)
            pixels.withUnsafeMutableBytes { bytes in
                outputs[slot].getBytes(bytes.baseAddress!, bytesPerRow: 8,
                                       from: MTLRegionMake2D(511, y, 2, 1), mipmapLevel: 0)
            }
            for i in [0, 4] {
                precondition(pixels[i + 3] == UInt8(frame))
                if y == 180 { precondition(pixels[i] < 50) }
                else { precondition(pixels[i] == 255 && (127...128).contains(pixels[i + 1])) }
            }
        }
        free.append(slot)
        if let pending { self.pending = nil; submit(pending) }
    }

    static func run(_ images: [CGImage], fixtureURL: URL) async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            print("SKIP Metal offscreen tests: no device")
            return
        }
        if CommandLine.arguments.contains("--compare-display") || CommandLine.arguments.contains("--compare-offscreen") {
            #if targetEnvironment(simulator)
            print("SKIP Metal display timing: simulator has no presentation callbacks")
            #else
            var stream: PageStream?
            if CommandLine.arguments.contains("--stream-pages") {
                let args = CommandLine.arguments
                var url = fixtureURL
                if let index = args.firstIndex(of: "--compare-pdf") {
                    guard args.indices.contains(index + 1) else { throw CocoaError(.fileReadNoSuchFile) }
                    url = URL(fileURLWithPath: args[index + 1])
                }
                stream = try PageStream(url)
            }
            defer { stream?.close() }
            if CommandLine.arguments.contains("--compare-offscreen") {
                guard let stream else { throw CocoaError(.fileReadInvalidFileName) }
                let probe = try ReaderPDFMetalTests(device: device, images: images, slots: 1)
                try await probe.verifyStream(stream)
            } else {
                let fixture = stream == nil ? try displayFixture() : nil
                try await compareDisplay(device, images: fixture ?? images, stream: stream)
            }
            #endif
        }
        for slots in [2, 3] {
            let probe = try ReaderPDFMetalTests(device: device, images: images, slots: slots)
            // Hold the main actor until all slots are leased and a newer final
            // frame has replaced two intermediate updates. No more input follows.
            for frame in 1...UInt32(slots + 3) { probe.submit(frame) }
            precondition(probe.free.isEmpty && probe.submitted.count == slots)
            let deadline = ContinuousClock.now + .seconds(5)
            while probe.finished.count < slots + 1 && ContinuousClock.now < deadline { await Task.yield() }
            let expected = Array(1...UInt32(slots)) + [UInt32(slots + 3)]
            precondition(probe.submitted == expected && probe.finished == Set(expected))
            precondition(probe.free.count == slots && probe.pending == nil)
            let sizes = (probe.inputs + probe.outputs).map { $0.allocatedSize }
            let bytes = sizes.contains(0) ? "unavailable" : String(sizes.reduce(0, +))
            print("Metal offscreen seam and final frame passed, slots", slots, "texture bytes", bytes)
        }
    }

    private func encode(_ frame: UInt32, to output: MTLTexture, command: MTLCommandBuffer, tiles: [MTLTexture]? = nil) {
        let textures = tiles ?? inputs
        let encoder = command.makeComputeCommandEncoder()!
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(textures[0], index: 0)
        encoder.setTexture(textures[1], index: 1)
        encoder.setTexture(output, index: 2)
        var value = frame
        encoder.setBytes(&value, length: MemoryLayout<UInt32>.size, index: 0)
        encoder.dispatchThreadgroups(.init(width: 64, height: 64, depth: 1),
                                     threadsPerThreadgroup: .init(width: 16, height: 8, depth: 1))
        encoder.endEncoding()
    }
}

#if !targetEnvironment(simulator)
extension ReaderPDFMetalTests {
    @MainActor private final class Timing {
        var submit: [Double] = []
        var presented: [Double] = []
        var acquire: [Double] = []
        var gpu: [Double] = []
        var ready: [Double] = []
        var submitted: [Double] = []
        var shown: [Int: Double] = [:]
        var gpuEnd: [Int: Double] = [:]
        var waits: [Double] = []
        var commits: [Double] = []
        var dropped = 0
        var returned = 0
        var completed = 0
        var failed = 0

        func report(_ label: String) {
            func summary(_ times: [Double]) -> String {
                let sorted = times.sorted()
                guard !sorted.isEmpty else { return "unobserved" }
                return [0.50, 0.95, 0.99].map { p in
                    String(format: "%.3f", sorted[Int(ceil(Double(sorted.count) * p)) - 1] * 1000)
                }.joined(separator: "/")
            }
            let delays = shown.compactMap { index, time in
                gpuEnd[index].map { time - $0 }
            }
            let fps = Double(max(0, shown.count - 1)) / max(0.001, (shown.values.max() ?? 0) - (shown.values.min() ?? 0))
            let older = commits.enumerated().map { index, commit in
                shown.filter { $0.key < index + 10 && $0.value > commit }.count
            }
            if !commits.isEmpty {
                print("PDF_QUEUE", label, "wait_ms", summary(waits), "gpu_to_display_ms", summary(delays),
                      "max_older", older.max() ?? 0, "fps", String(format: "%.2f", fps),
                      "dropped", dropped, "unobserved", commits.count - shown.count - dropped)
            }
            print("PDF_DISPLAY", label, "frames", submit.count, "submit_ms", summary(submit),
                  "acquire_ms", summary(acquire), "gpu_ms", summary(gpu), "presented", presented.count, "display_ms", summary(presented),
                  "failed", failed, "paper_ms", summary(ready), "request_to_submit_ms", summary(submitted))
        }
    }

    // Keep the same 1024 x 512 output on every screen. Request a central
    // tile from each real page through the app scheduler, including its bleed.
    @MainActor
    private final class PageStream {
        let document: PDFDocument
        let url: URL
        let owner = UUID()
        let scheduler = ReaderPDFRenderScheduler(limit: 96 << 20, concurrency: 2)
        let session: UUID

        init(_ url: URL) throws {
            guard let pdf = PDFDocument(url: url), pdf.pageCount >= 2, !pdf.isLocked else {
                throw CocoaError(.fileReadCorruptFile)
            }
            self.url = url
            document = pdf
            session = scheduler.open(pdf, owner: owner)
            print("PDF_DISPLAY streaming pages", pdf.pageCount)
        }

        func close() { scheduler.close(session, owner: owner) }

        func next(_ frame: Int) async throws -> [CGImage] {
            let first = (frame % (document.pageCount / 2)) * 2
            let keys: [ReaderPDFRaster] = try [first, first + 1].map { index in
                guard let page = document.page(at: index) else { throw CocoaError(.fileReadCorruptFile) }
                let bounds = page.bounds(for: .cropBox)
                guard !bounds.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                let rotated = !page.rotation.isMultiple(of: 180)
                let width = rotated ? bounds.height : bounds.width
                let height = rotated ? bounds.width : bounds.height
                let scale = max(514 / width, 512 / height)
                let size = CGSize(width: ceil(width * scale), height: ceil(height * scale))
                let sample = CGRect(x: floor((size.width - 514) / 2), y: floor((size.height - 512) / 2),
                                    width: 514, height: 512)
                let region = CGRect(x: sample.minX + (index == first ? 0 : 2), y: sample.minY, width: 512, height: 512)
                return .init(session: session, index: index, box: PDFDisplayBox.cropBox.rawValue,
                             bounds: bounds, rotation: page.rotation, size: size, region: region, sample: sample,
                             tileSize: 512, bleed: 2)
            }
            guard let ticket = scheduler.reserve(keys, url: url, owner: owner) else { throw CancellationError() }
            defer {
                scheduler.release(ticket)
                scheduler.retain([], session: session, owner: owner)
            }
            let ready = await withCheckedContinuation { promise in
                scheduler.whenReady(ticket) { promise.resume(returning: $0) }
            }
            let pair = keys.compactMap { scheduler.image($0) }
            guard ready && pair.count == 2 else { throw CancellationError() }
            return pair
        }
    }

    // For cross-device comparisons transfer just these opaque pixels.
    // Neither device needs to open a library database or publish a location.
    private static func displayFixture() throws -> [CGImage]? {
        let args = CommandLine.arguments
        let width = 1024, height = 512, stride = 4096
        let bytes: Data
        #if os(macOS)
        guard let index = args.firstIndex(of: "--compare-pdf") else { return nil }
        guard args.indices.contains(index + 1),
              let document = PDFDocument(url: URL(fileURLWithPath: args[index + 1])),
              let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        canvas.setFillColor(gray: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for (column, number) in [5, 19].enumerated() {
            guard let page = document.page(at: number - 1), let ref = page.pageRef else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let target = CGRect(x: 512 * column, y: 0, width: 512, height: 512)
            canvas.saveGState()
            canvas.clip(to: target)
            canvas.concatenate(ref.getDrawingTransform(.cropBox, rect: target, rotate: 0, preserveAspectRatio: true))
            page.draw(with: .cropBox, to: canvas)
            canvas.restoreGState()
        }
        bytes = Data(bytes: canvas.data!, count: stride * height)
        if let export = args.firstIndex(of: "--export-frame"), args.indices.contains(export + 1) {
            try bytes.write(to: URL(fileURLWithPath: args[export + 1]), options: .withoutOverwriting)
        }
        #else
        guard args.contains("--use-frame") else { return nil }
        let url = URL.documentsDirectory.appending(path: "PDFRenderQA.rgba")
        bytes = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        #endif
        guard bytes.count == stride * height else { throw CocoaError(.fileReadCorruptFile) }
        print("PDF_DISPLAY fixture pages 5 + 19, bytes", bytes.count)
        return try [0, 510].map { x in
            var tile = Data(count: 514 * 4 * height)
            tile.withUnsafeMutableBytes { dst in
                bytes.withUnsafeBytes { src in
                    for y in 0..<height {
                        dst.baseAddress!.advanced(by: y * 514 * 4).copyMemory(
                            from: src.baseAddress!.advanced(by: y * stride + x * 4), byteCount: 514 * 4)
                    }
                }
            }
            guard let provider = CGDataProvider(data: tile as CFData),
                  let image = CGImage(width: 514, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                      bytesPerRow: 514 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { throw CocoaError(.fileReadCorruptFile) }
            return image
        }
    }

    private static func compareDisplay(_ device: MTLDevice, images: [CGImage], stream: PageStream?) async throws {
        #if os(macOS)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 80, y: 100, width: 1024, height: 512),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "PDF Rendering QA"
        let view = window.contentView!
        view.wantsLayer = true
        window.level = .floating
        window.center()
        if let index = CommandLine.arguments.firstIndex(of: "--screen") {
            guard let value = CommandLine.arguments.dropFirst(index + 1).first, let number = Int(value),
                  NSScreen.screens.indices.contains(number) else { throw CancellationError() }
            let bounds = NSScreen.screens[number].visibleFrame
            window.setFrameOrigin(.init(x: bounds.midX - window.frame.width / 2, y: bounds.midY - window.frame.height / 2))
        }
        window.orderFrontRegardless()
        defer { window.close() }
        window.displayIfNeeded()
        CATransaction.flush()
        let expiry = ContinuousClock.now + .seconds(2)
        while !window.occlusionState.contains(.visible) && ContinuousClock.now < expiry {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard window.occlusionState.contains(.visible) else { throw CancellationError() }
        let root = view.layer!
        let scale = window.backingScaleFactor
        #else
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let window = scene.windows.first(where: { $0.isKeyWindow }) else { throw CancellationError() }
        let root = window.layer
        let scale = window.traitCollection.displayScale
        #endif
        let size = CGSize(width: 1024 / scale, height: 512 / scale)
        let frame = CGRect(x: floor(root.bounds.midX - size.width / 2), y: floor(root.bounds.midY - size.height / 2),
                           width: size.width, height: size.height)
        let args = CommandLine.arguments
        let hz = args.contains("--follow-display") ? 0 : args.contains("--low-input") ? 40 : 120
        let ticks = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let display = ReaderPDFDisplayClock()
        weak var activePresenter: ReaderPDFMetalPresenter?
        let clock = Task {
            await display.run(in: window) { time in
                guard !display.stalled else { ticks.continuation.finish(); return false }
                activePresenter?.refresh(target: time)
                ticks.continuation.yield(time)
                return true
            }
        }
        if hz != 0 { clock.cancel() }
        defer { clock.cancel(); ticks.continuation.finish() }
        var iterator = ticks.stream.makeAsyncIterator()
        func pace(_ start: Double) async throws {
            if hz == 0 {
                let now = CACurrentMediaTime()
                while let target = await iterator.next(isolation: MainActor.shared) {
                    if target > now { return }
                }
                throw CancellationError()
            }
            let remaining = 1.0 / Double(hz) - (CACurrentMediaTime() - start)
            if remaining > 0 { try await Task.sleep(for: .seconds(remaining)) }
        }
        #if os(macOS)
        print("PDF_DISPLAY screen", window.screen?.localizedName ?? "unknown", window.screen?.maximumFramesPerSecond ?? 0)
        #endif
        print("PDF_DISPLAY device", device.name, "scale", scale, "input Hz (0=display)", hz, "P50/P95/P99")
        let paper = CALayer()
        paper.frame = frame
        paper.isGeometryFlipped = !root.isGeometryFlipped
        #if os(iOS)
        paper.isGeometryFlipped = false
        #endif
        root.addSublayer(paper)
        for (i, image) in images.enumerated() {
            let tile = CALayer()
            tile.contents = image
            tile.contentsRect = CGRect(x: CGFloat(2 * i) / 514, y: 0, width: 512.0 / 514, height: 1)
            tile.frame = CGRect(x: CGFloat(512 * i) / scale, y: 0, width: 512 / scale, height: 512 / scale)
            paper.addSublayer(tile)
        }
        let mark = CALayer()
        mark.backgroundColor = CGColor(red: 1, green: 0, blue: 0, alpha: 0.5)
        paper.addSublayer(mark)
        CATransaction.flush()
        let baseline = Timing()
        for i in 0..<110 {
            let start = CACurrentMediaTime()
            let pair = try await stream?.next(i)
            let submit = CACurrentMediaTime()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if let pair {
                for (tile, image) in zip(paper.sublayers ?? [], pair) { tile.contents = image }
            }
            mark.frame = CGRect(x: 0, y: CGFloat(320 + i % 64) / scale, width: size.width, height: 1 / scale)
            CATransaction.commit()
            CATransaction.flush()
            if i >= 10 {
                let end = CACurrentMediaTime()
                baseline.submit.append(end - submit)
                baseline.submitted.append(end - start)
                if pair != nil { baseline.ready.append(submit - start) }
            }
            try await pace(start)
        }
        baseline.report("CA")
        paper.removeFromSuperlayer()
        var order = [(2, 2, 3), (3, 2, 3), (3, 3, 3), (3, 2, 2)]
        if args.contains("--three-first") { order.reverse() }
        for (count, limit, slots) in order {
            let layer = CAMetalLayer()
            layer.device = device
            layer.frame = frame
            layer.contentsScale = scale
            layer.pixelFormat = .bgra8Unorm
            layer.framebufferOnly = false
            layer.maximumDrawableCount = count
            layer.drawableSize = CGSize(width: 1024, height: 512)
            root.addSublayer(layer)
            CATransaction.flush()
            defer { layer.removeFromSuperlayer() }
            #if os(macOS)
            window.displayIfNeeded()
            print("PDF_DISPLAY visible", window.occlusionState.contains(.visible), "bounds", root.bounds.size)
            #endif
            // Render straight into the drawable, no private output copies.
            let probe = try ReaderPDFMetalTests(device: device, images: images, slots: 0)
            let presenter = ReaderPDFMetalPresenter(layer: layer, window: window, queue: probe.queue,
                                                   slots: slots, experimentalLimit: limit == 3 ? 3 : nil)
            activePresenter = presenter
            try await probe.measure(layer, stream: stream, presenter: presenter, limit: limit, slots: slots, pace: pace)
        }
    }

    private static func upload(_ images: [CGImage], device: MTLDevice) throws -> [MTLTexture] {
        try images.map { image in
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                width: image.width, height: image.height, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = .shaderRead
            guard let texture = device.makeTexture(descriptor: descriptor),
                  let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else {
                throw CancellationError()
            }
            texture.replace(region: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0,
                            withBytes: bytes, bytesPerRow: image.bytesPerRow)
            return texture
        }
    }

    // Compare every RGB pixel with the CPU tile, ignoring Quartz's skip byte.
    // This is a correctness check, not a presentation or throughput measurement.
    private func verifyStream(_ stream: PageStream) async throws {
        var pixels = [UInt8](repeating: 0, count: 1024 * 512 * 4)
        for i in 0..<100 {
            let pair = try await stream.next(i)
            let tiles = try Self.upload(pair, device: queue.device)
            guard let command = queue.makeCommandBuffer() else { throw CancellationError() }
            encode(UInt32(i + 256), to: outputs[0], command: command, tiles: tiles)
            let completed = await withCheckedContinuation { result in
                command.addCompletedHandler { result.resume(returning: $0.status == .completed) }
                command.commit()
            }
            guard completed else { throw CancellationError() }
            pixels.withUnsafeMutableBytes { bytes in
                outputs[0].getBytes(bytes.baseAddress!, bytesPerRow: 4096, from: MTLRegionMake2D(0, 0, 1024, 512), mipmapLevel: 0)
            }
            for (side, image) in pair.enumerated() {
                guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                try withExtendedLifetime(data) {
                    for y in 0..<512 {
                        let overlay = y == 320 + i % 64
                        let row = bytes + y * image.bytesPerRow + side * 8
                        for x in 0..<512 {
                            let offset = y * 4096 + side * 2048 + x * 4
                            for c in 0..<3 {
                                let source = Int(row[x * 4 + c])
                                let expected = overlay ? (source + (c == 0 ? 255 : 0)) / 2 : source
                                guard abs(Int(pixels[offset + c]) - expected) <= (overlay ? 1 : 0) else {
                                    print("Metal mismatch", i, side, x, y, c)
                                    throw CocoaError(.fileReadCorruptFile)
                                }
                            }
                        }
                    }
                }
            }
        }
        print("PDF_STREAM_PASS 100 spreads, 52428800 pixels, including seam and marker")
    }

    private func measure(_ layer: CAMetalLayer, stream: PageStream?, presenter: ReaderPDFMetalPresenter,
                         limit: Int, slots: Int, pace: (Double) async throws -> Void) async throws {
        defer { presenter.retire() }
        let timing = Timing()
        let label = "Metal-pool\(layer.maximumDrawableCount)-limit\(limit)-slots\(slots)"
        presenter.onDiscard = { id in
            timing.returned += 1
            if id > 10 { timing.dropped += 1 }
        }
        presenter.onRetire = { missing in
            if missing > 0 { print("PDF_QUEUE retired", label, "unobserved", missing, "completed", timing.completed) }
        }
        // An already cancelled release must not seal the next interaction.
        let cancelled = Task { @MainActor in
            try await presenter.submit(phase: .landing) { _, _, _ in
                preconditionFailure("Encoded a cancelled landing")
            } completed: { _, _, _ in } presented: { _ in }
        }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            preconditionFailure("Accepted a cancelled landing")
        } catch is CancellationError {}
        // Each slot owns its uploaded textures until the GPU callback.
        var resources = [[MTLTexture]?](repeating: nil, count: slots)
        for i in 0..<110 {
            let start = CACurrentMediaTime()
            let pair = try await stream?.next(i)
            let ready = CACurrentMediaTime()
            var used = -1
            let phase: ReaderPDFMetalPresenter.Phase = i == 0 ? .progress : (i == 109 ? .landing : .discrete)
            let frame = try await presenter.submit(phase: phase) { slot, texture, command in
                precondition(resources[slot] == nil)
                used = slot
                resources[slot] = try pair.map { try Self.upload($0, device: queue.device) } ?? inputs
                encode(UInt32(i + 256), to: texture, command: command, tiles: resources[slot])
            } completed: { begin, end, success in
                resources[used] = nil
                timing.completed += 1
                if !success { timing.failed += 1 }
                if i >= 10, end > begin, begin > 0 {
                    timing.gpu.append(end - begin)
                    timing.gpuEnd[i] = end
                }
            } presented: { time in
                timing.returned += 1
                if i >= 10 {
                    timing.presented.append(time - start)
                    timing.shown[i] = time
                }
            }
            precondition(frame.older < limit)
            if i >= 10 {
                timing.waits.append(frame.admitted - ready)
                timing.acquire.append(frame.acquired - frame.admitted)
                timing.submit.append(CACurrentMediaTime() - frame.acquired)
                timing.submitted.append(frame.committed - start)
                timing.commits.append(frame.committed)
                if pair != nil { timing.ready.append(ready - start) }
            }
            try await pace(start)
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while (timing.returned < 110 || timing.completed < 110) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        do {
            _ = try await presenter.submit(phase: .progress) { _, _, _ in
                preconditionFailure("Progress overwrote a final frame")
            } completed: { _, _, _ in } presented: { _ in }
            preconditionFailure("Accepted progress after release")
        } catch is CancellationError {}
        timing.report(label)
        guard timing.completed == 110, timing.returned == 110, timing.failed == 0, !timing.shown.isEmpty,
              resources.allSatisfy({ $0 == nil }) else { throw CancellationError() }
    }
}
#endif
