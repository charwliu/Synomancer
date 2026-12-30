
/// Sample the visible hosting window's presentation tree at display-link ticks.
/// The synthetic flag alternates red and blue. A callback alone is not a frame.
@MainActor private final class FlagProbe: NSObject {
    let window: UIWindow
    let point: CGPoint
    let pixel: CGContext
    var ticks = [Double]()
    var changes = [Double]()
    var lastBlue: Bool?
    var invalid = 0

    init(window: UIWindow, point: CGPoint) throws {
        self.window = window
        self.point = point
        pixel = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        super.init()
        pixel.translateBy(x: -point.x, y: -point.y)
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let layer = window.layer.presentation(), let data = pixel.data else { return }
        ticks.append(link.timestamp)
        pixel.clear(CGRect(origin: point, size: CGSize(width: 1, height: 1)))
        layer.render(in: pixel)
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        guard max(bytes[0], bytes[2]) > 180, min(bytes[0], bytes[2]) < 80 else {
            invalid += 1
            return
        }
        let blue = bytes[2] > bytes[0]
        if let lastBlue, lastBlue != blue { changes.append(link.timestamp) }
        lastBlue = blue
    }
}

@MainActor private final class FlagPage: ObservableObject {
    @Published var image: CGImage
    @Published var patches = [EBookMetalPatch]()
    init(_ image: CGImage) { self.image = image }
}

private struct FlagView: View {
    @ObservedObject var page: FlagPage
    var body: some View {
        EBookAnimationSurface(image: page.image, patches: page.patches, scale: 2)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .ignoresSafeArea()
    }
}

extension LayoutTests {
    @MainActor
    func testAnimatedScreenGIF() async throws { try await checkScreen("gif") }

    @MainActor
    func testAnimatedScreenWebP() async throws { try await checkScreen("webp") }

    @MainActor
    func testAnimatedScreenAPNG() async throws { try await checkScreen("png") }

    @MainActor
    private func checkScreen(_ requested: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // XCTest can start before the host finishes becoming active.
        func foreground() -> UIWindowScene? {
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while foreground() == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        let scene = try XCTUnwrap(foreground())
        let previous = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            UIApplication.shared.isIdleTimerDisabled = previous
        }
        let metal = EBookMetalSurface(renderer: try EBookMetalPageRenderer.makeDefault())
        defer { metal.releaseResources() }
        let samples = try largeAnimations().filter { $0.0 == requested }
        XCTAssertEqual(samples.count, 1)
        for (format, data) in samples {
            let input = try animationPage(format, data: data, directory: directory)
            let warm = EBookImagePlayback()
            let first = try warm.capture { try XCTUnwrap(EBookTextPageSnapshot(input, pixelsPerPoint: 2)) }
            let poster = try await metal.display(.page(first))
            let plan = try metal.animation(.page(first), player: warm)
            _ = try await warm.advance()
            let tiles = try await plan.draw()
            let tile = try XCTUnwrap(tiles.first)
            let point = CGPoint(x: (tile.x + tile.image.width / 2) / 2,
                                y: (tile.y + tile.image.height / 2) / 2)
            for backend in ["Metal", "System"] {
                // A backend change must not inherit a previous hosting
                // controller's in-flight window transition.
                let screen = UIWindow(windowScene: scene)
                screen.windowLevel = .normal + 1
                defer { screen.isHidden = true }
                let page = FlagPage(poster)
                screen.rootViewController = UIHostingController(rootView: FlagView(page: page))
                screen.makeKeyAndVisible()
                screen.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(200))
                let probe = try FlagProbe(window: screen, point: point)
                let link = CADisplayLink(target: probe, selector: #selector(FlagProbe.tick))
                link.add(to: .main, forMode: .common)
                defer { link.invalidate() }
                try await Task.sleep(for: .milliseconds(120))
                print("Screen window active=\(scene.activationState == .foregroundActive) bounds=\(screen.bounds) key=\(screen.isKeyWindow)")
                print("Screen probe \(format) \(backend) point=\(point) ticks=\(probe.ticks.count) invalid=\(probe.invalid)")
                guard probe.lastBlue == false else { return XCTFail("Red poster not visible") }
                let player = EBookImagePlayback()
                func snapshot() throws -> EBookTextPageSnapshot {
                    try player.capture { try XCTUnwrap(EBookTextPageSnapshot(input, pixelsPerPoint: 2)) }
                }
                let frame = try snapshot()
                var playback = EBookMetalPlayback(animation: try metal.animation(.page(frame), player: player),
                                                   player: player, scale: 2)
                let system = SystemPageRenderer()
                let start = CACurrentMediaTime()
                var times = [[Double]]()
                func ms(_ d: Duration) -> Double { d / .milliseconds(1) }
                for index in 1...120 {
                    if backend == "Metal" {
                        let patches = try await playback.next()
                        page.patches = try XCTUnwrap(patches)
                        let t = try XCTUnwrap(playback.timing)
                        times.append([ms(t.decode), ms(t.draw), ms(t.ready), ms(t.wake)])
                    } else {
                        let advanced = try await player.advance()
                        XCTAssertTrue(advanced)
                        page.image = try system.render(snapshot())
                    }
                    if index == 120 { try await Task.sleep(for: .milliseconds(100)) }
                }
                link.invalidate()
                func gaps(_ values: [Double]) -> [Double] {
                    zip(values, values.dropFirst()).map { ($1 - $0) * 1000 }.sorted()
                }
                let ticks = gaps(probe.ticks)
                let periods = gaps([start] + probe.changes)
                guard !periods.isEmpty, !ticks.isEmpty else { return XCTFail("No visible transitions") }
                let count = probe.changes.count
                let gapsOverBudget = zip(probe.ticks, probe.ticks.dropFirst()).filter { $1 - $0 > 0.025 }.count
                print("Screen pass \(format) \(backend) changes=\(count) invalid=\(probe.invalid) ticks=\(ticks.count) tickMedian=\(ticks[ticks.count / 2]) tickMax=\(ticks.last!) ticksOver25=\(gapsOverBudget) p95=\(periods[(count * 95 - 1) / 100]) max=\(periods.last!) seconds=\(probe.changes.last! - start)")
                if !times.isEmpty {
                    let peaks = (0..<4).map { column in times.map { $0[column] }.max()! }
                    print("Screen stages \(format) decodeMax=\(peaks[0]) drawMax=\(peaks[1]) readyMax=\(peaks[2]) wakeMax=\(peaks[3])")
                }
                XCTAssertEqual(count, 120)
                XCTAssertEqual(probe.lastBlue, false)
            }
        }
    }
}

extension LayoutTests {
    @MainActor
    func testDrawablePartition() throws {
        // Both sides should use the same uncropped buffer. Moving a slice
        // changes normalized source coordinates, including a nonzero origin.
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 512, height: 1024,
            bitsPerComponent: 8, bytesPerRow: 2048, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let poster = try XCTUnwrap(bitmap.makeImage())
        let side = CALayer()
        for rect in [CGRect(x: 12, y: 35, width: 88, height: 600),
                     CGRect(x: 180, y: 35, width: 232, height: 600),
                     CGRect(x: 12, y: 229, width: 400, height: 406)] {
            StaticBand(image: poster, rect: rect, scale: 2).configure(side)
            XCTAssertTrue(side.contents as AnyObject? === poster)
            XCTAssertEqual(side.contentsScale, 2)
            XCTAssertEqual(side.contentsRect, CGRect(x: rect.minX / 512, y: rect.minY / 1024,
                                                     width: rect.width / 512, height: rect.height / 1024))
        }

        let due = ContinuousClock.now
        let prepared = EBookMetalPlayback.Prepared(patches: [], deadline: due, player: EBookImagePlayback())
        XCTAssertFalse(prepared.imminent(at: due - .milliseconds(33)))
        XCTAssertTrue(prepared.imminent(at: due - .milliseconds(32)))
        XCTAssertTrue(prepared.imminent(at: due + .milliseconds(1)))
        let visible = CGRect(x: 12, y: 35, width: 400, height: 600)
        for (rect, count) in [(CGRect(x: 100, y: 90, width: 80, height: 500), 3),
                              (CGRect(x: 0, y: 129, width: 400, height: 100), 3),
                              (CGRect(x: 390, y: 12, width: 120, height: 600), 2),
                              (visible, 1), (CGRect.zero, 1)] {
            let parts = EBookTextureSlice.bands(visible, animated: rect)
            XCTAssertEqual(parts.count, count)
            XCTAssertEqual(parts.first?.slot, 0)
            if visible.intersects(rect) { XCTAssertTrue(parts[0].rect.contains(visible.intersection(rect))) }
            XCTAssertEqual(parts.reduce(CGFloat.zero) { $0 + $1.rect.width * $1.rect.height },
                           visible.width * visible.height)
            for (index, band) in parts.enumerated() {
                XCTAssertTrue(visible.contains(band.rect))
                for other in parts.prefix(index) {
                    XCTAssertTrue(band.rect.intersection(other.rect).isEmpty)
                }
            }
        }
    }
}

extension LayoutTests {
    // Keep the repeated-color fixture but bypass the per-plan history.
    // Each presentation must submit real GPU work even on a loop.
    @MainActor
    func testFreshAnimationTiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let window = EBookMetalSurface(renderer: try EBookMetalPageRenderer.makeDefault())
        defer { window.releaseResources() }
        for (format, data) in try largeAnimations() {
            let input = try animationPage(format, data: data, directory: directory)
            let player = EBookImagePlayback()
            let page = try player.capture { try XCTUnwrap(EBookTextPageSnapshot(input, pixelsPerPoint: 2)) }
            _ = try await window.display(.page(page))
            var last = CACurrentMediaTime()
            for index in 1...120 {
                let plan = try window.animation(.page(page), player: player)
                try await timedAdvance(player, label: "fresh " + format, index: index)
                let trace = MVGFrameTrace()
                let start = CACurrentMediaTime()
                let patches = try await MVGFrameTrace.$current.withValue(trace) { try await plan.draw() }
                let tile = try XCTUnwrap(patches.first)
                let image = try tile.image.systemImage()
                let end = CACurrentMediaTime()
                let center = CGRect(x: image.width / 2, y: image.height / 2, width: 1, height: 1)
                let pixel = try XCTUnwrap(image.cropping(to: center))
                let expected: [UInt8] = index.isMultiple(of: 2) ? [255, 0, 0, 255] : [0, 0, 255, 255]
                XCTAssertEqual(try rgba(pixel), expected)
                XCTAssertGreaterThan(trace.counters.submissions, 0)
                print("Fresh \(format) frame=\(index) draw=\((end - start) * 1000) gap=\((end - last) * 1000)")
                if end - start > 0.025 { print("Slow fresh tile \(trace.milliseconds)") }
                last = end
            }
        }
    }
}
