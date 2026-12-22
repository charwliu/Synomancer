// Standalone macOS experiment. No PDFKit, files, renderer or renderer clocks.
// Compile with swiftc -parse-as-library -swift-version 6 -O Tests/MetalProbe.swift.
import AppKit
import Metal
import QuartzCore

private final class ProbeWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        styleMask.contains(.titled) ? super.constrainFrameRect(frameRect, to: screen) : frameRect
    }
}

@main
@MainActor
final class MetalProbe: NSObject, NSApplicationDelegate {
    private var ticks: [Double] = []
    @objc private func tick(_ link: CADisplayLink) { ticks.append(link.targetTimestamp) }
    private var completed = 0
    private var callbacks = 0
    private var times: [Double] = []
    private var gpuEnds: [Int: Double] = [:]
    private var shown: [Int: Double] = [:]
    private var timestamps: [Double] = []
    private var skipped = 0
    private var background = 0

    static func main() {
        let app = NSApplication.shared
        let delegate = MetalProbe()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await run() }
    }

    private func run() async {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            print("Metal unavailable")
            exit(1)
        }
        let options = CommandLine.arguments
        let native = options.contains("--native")
        let full = native || options.contains("--fullscreen")
        let direct = options.contains("--direct")
        let window = ProbeWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 540),
                              styleMask: native ? [.titled, .resizable, .closable] : (full ? .borderless : [.titled]), backing: .buffered, defer: false)
        let view = window.contentView!
        let screenKey = NSDeviceDescriptionKey("NSScreenNumber")
        guard let screen = NSScreen.screens.first(where: {
            guard let id = $0.deviceDescription[screenKey] as? UInt32 else { return false }
            return CGDisplayIsBuiltin(id) != 0
        }), let display = screen.deviceDescription[screenKey] as? UInt32 else { exit(1) }
        window.setFrameOrigin(CGPoint(x: screen.visibleFrame.midX - window.frame.width / 2,
                                      y: screen.visibleFrame.midY - window.frame.height / 2))
        print(screen.localizedName, screen.maximumFramesPerSecond, screen.minimumRefreshInterval, screen.maximumRefreshInterval)
        if native {
            window.collectionBehavior = .fullScreenPrimary
        } else if full {
            NSApp.presentationOptions = [.autoHideDock, .autoHideMenuBar]
            window.hasShadow = false
            window.isOpaque = true
            window.setFrame(screen.frame, display: false)
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        if native {
            window.toggleFullScreen(nil)
            for _ in 0..<100 {
                try? await Task.sleep(for: .milliseconds(50))
                if window.styleMask.contains(.fullScreen), !window.inLiveResize,
                   window.frame.width == screen.frame.width { break }
            }
            try? await Task.sleep(for: .milliseconds(500))
            guard window.styleMask.contains(.fullScreen) else { exit(1) }
        }
        let layer = CAMetalLayer()
        layer.device = device
        layer.frame = view.bounds
        layer.contentsScale = window.backingScaleFactor
        layer.isOpaque = direct
        if direct { view.layer = layer }
        view.wantsLayer = true
        if !direct { view.layer!.addSublayer(layer) }
        layer.drawableSize = view.convertToBacking(view.bounds).size
        print("Fullscreen", full, "root Metal", direct, "drawable", layer.drawableSize)

        let transaction = options.contains("--transaction")
        let schedule = options.contains("--target")
        guard !schedule || (options.contains("--link") && !transaction) else {
            print("--target requires --link without --transaction")
            exit(1)
        }
        layer.presentsWithTransaction = transaction
        let clock = window.displayLink(target: self, selector: #selector(tick(_:)))
        if options.contains("--link") {
            clock.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
            clock.add(to: .main, forMode: .common)
        }
        let bridge = CommandLine.arguments.contains("--bridge")
        let constant = CommandLine.arguments.contains("--constant")
        let tolerance: Duration? = CommandLine.arguments.contains("--tight") ? .milliseconds(1) : nil
        let train = options.contains("--train")
        let steps = train ? 120 : (bridge ? 3 : 1)
        let cadence = CommandLine.arguments.contains("--cadence")
        let count = cadence ? 121 : 21 // Exclude the first turn only, but require every callback.
        try? await Task.sleep(for: .milliseconds(500))
        if !window.isKeyWindow {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            for _ in 0..<50 {
                if window.isKeyWindow && NSApp.isActive { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        print("Active", NSApp.isActive)
        print("Frame", window.frame, screen.frame, "key", window.isKeyWindow, "visible", window.occlusionState.contains(.visible))
        fflush(nil)
        for turn in 0..<count {
            let origin = ContinuousClock.now
            for step in 0..<steps {
                let wrongSize = native ? !window.styleMask.contains(.fullScreen) : (full && window.frame != screen.frame)
                // Switching Spaces can replace NSScreen instances on the same physical display.
                let sameDisplay = (window.screen?.deviceDescription[screenKey] as? UInt32) == display
                if wrongSize || !sameDisplay || !NSApp.isActive || !window.isKeyWindow ||
                    !window.occlusionState.contains(.visible) { background += 1 }
                autoreleasepool {
                    let start = CACurrentMediaTime()
                    guard let drawable = layer.nextDrawable(), let command = queue.makeCommandBuffer() else {
                        print("No drawable or command buffer", turn, step)
                        exit(1)
                    }
                    let pass = MTLRenderPassDescriptor()
                    let color = pass.colorAttachments[0]!
                    color.texture = drawable.texture
                    color.loadAction = .clear
                    color.storeAction = .store
                    let red = constant || turn.isMultiple(of: 2) ? 0.1 : 0.35
                    color.clearColor = MTLClearColorMake(red, 0.4, 0.6, 1)
                    guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { exit(1) }
                    encoder.endEncoding()
                    let commit = CACurrentMediaTime()
                    drawable.addPresentedHandler { d in
                        let time = d.presentedTime
                        Task { @MainActor in
                            self.callbacks += 1
                            print("SHOW", turn, step, start, commit, time)
                            guard turn > 0, step == 0 else { return }
                            if time.isFinite && time >= commit {
                                self.shown[turn] = time
                                self.timestamps.append(time)
                                self.times.append((time - start) * 1000)
                            } else {
                                self.skipped += 1
                            }
                        }
                    }
                    command.addCompletedHandler { buffer in
                        let end = buffer.gpuEndTime
                        let ok = buffer.status == .completed
                        Task { @MainActor in
                            if ok {
                                self.completed += 1
                                if step == 0 && end.isFinite && end > 0 { self.gpuEnds[turn] = end }
                            }
                            print("GPU", turn, step, end, ok)
                        }
                    }
                    if transaction {
                        command.commit()
                        command.waitUntilScheduled()
                        drawable.present()
                        CATransaction.flush()
                    } else if schedule, let target = ticks.last, target > commit {
                        command.present(drawable, atTime: target)
                        command.commit()
                    } else {
                        command.present(drawable)
                        command.commit()
                    }
                }
                if cadence { continue }
                let next = origin + .nanoseconds(1_000_000_000 * (step + 1) / steps)
                try? await Task.sleep(until: next, tolerance: train ? .zero : tolerance, clock: .continuous)
            }
        }
        // Stop submitting before draining the last in-flight frames. Only
        // drawable timestamps enter the latency measurements.
        let deadline = ContinuousClock.now + .seconds(2)
        while (callbacks < count * steps || completed < count * steps) && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        if cadence, timestamps.count > 1 {
            let ordered = timestamps.sorted()
            let intervals = zip(ordered, ordered.dropFirst()).map { ($1 - $0) * 1000 }.sorted()
            print("Displayed interval median ms", intervals[intervals.count / 2])
        }
        clock.invalidate()
        if ticks.count > 1 {
            let periods = zip(ticks, ticks.dropFirst()).map { ($1 - $0) * 1000 }.sorted()
            print("Ticks", ticks.count, "median", periods[periods.count / 2])
        }
        print("bridge", bridge, "train", train, "constant", constant, "tight", tolerance != nil, "GPU", completed, "callbacks", callbacks,
              "background", background, "shown", times.count, "skipped", skipped)
        if !times.isEmpty { print("Shown P95 ms", times.sorted()[(times.count * 95 - 1) / 100]) }
        guard completed == count * steps, callbacks == completed, background == 0,
              times.count + skipped == count - 1 else { exit(1) }
        // GPU completion and presentation can arrive in either order.
        let waits = shown.compactMap { turn, time -> Double? in
            guard let end = gpuEnds[turn], time >= end else { return nil }
            return (time - end) * 1000
        }.sorted()
        if !waits.isEmpty {
            print("GPU end to display ms", waits.count, "P50", waits[(waits.count - 1) / 2],
                  "P95", waits[(waits.count * 95 - 1) / 100])
        }
        NSApp.terminate(nil)
    }
}
