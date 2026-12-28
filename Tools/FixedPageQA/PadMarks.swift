// QA-only. Appended to FormulaReader.swift by prepare_pad_marks.py.
import Metal
import QuartzCore

private struct MarkPixels: @unchecked Sendable {
    let buffer: any MTLBuffer
}

@MainActor enum PadMarks {
    static var prepare: ((ReaderTextMark.Color) -> Void)?
    static var press: ((ReaderTextMark.Color) -> Void)?
    static var step = 0
    static var latest = 0
    static var region = CGRect.null
    static var manual = false
    static func log(_ tag: String) {
        guard step > 0 else { return }
        print("PAD", step, tag, CACurrentMediaTime())
    }

    static func tap(_ color: ReaderTextMark.Color?) {
        step += 1
        log(color?.rawValue ?? "underline")
    }

    static func capture(_ drawable: any CAMetalDrawable, _ blit: any MTLBlitCommandEncoder, _ visible: CGRect) {
        guard step > 0, !region.isNull else { return }
        let area = visible.intersection(region)
        guard !area.isEmpty else { return }
        let w = Int(area.width), h = Int(area.height)
        let stride = (4 * w + 255) & ~255
        guard let bytes = drawable.texture.device.makeBuffer(length: stride * h, options: .storageModeShared) else { return }
        let pixels = MarkPixels(buffer: bytes)
        blit.copy(from: drawable.texture, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: .init(x: Int(area.minX - visible.minX), y: Int(area.minY - visible.minY), z: 0),
                  sourceSize: .init(width: w, height: h, depth: 1), to: bytes,
                  destinationOffset: 0, destinationBytesPerRow: stride, destinationBytesPerImage: stride * h)
        let index = step
        log("submit")
        drawable.addPresentedHandler { frame in
            let time = frame.presentedTime
            let callback = CACurrentMediaTime()
            var histogram = [UInt32: Int]()
            for y in 0..<h {
                let row = pixels.buffer.contents().advanced(by: stride * y).assumingMemoryBound(to: UInt32.self)
                for x in 0..<w { histogram[row[x], default: 0] += 1 }
            }
            let top = histogram.sorted { $0.value > $1.value }.prefix(5)
                .map { String($0.key, radix: 16) + "=" + String($0.value) }.joined(separator: ",")
            print("PAD", index, "present", time, top, callback)
            Task { @MainActor in
                latest = max(latest, index)
            }
        }
    }

    static func run(_ reader: EBookSession, _ page: EBookPageView, _ range: Range<Int>, _ rect: CGRect) async throws {
        manual = CommandLine.arguments.contains("manual")
        if !CommandLine.arguments.contains("fast") { PadScreen.shared.start() }
        defer { PadScreen.shared.link?.invalidate() }
        guard let layout = reader.layout else { throw CocoaError(.fileReadCorruptFile) }
        reader.select(range, on: layout)
        reader.addTextMark(color: .yellow)
        reader.dismissSelection()
        try await Task.sleep(for: .seconds(1))
        guard let mark = reader.marks.first else { throw CocoaError(.fileReadCorruptFile) }
        for i in 0..<(manual ? 5 : 30) {
            press = nil
            guard FormulaProbe.page?.onPadHighlightTap?(.init(ids: [mark.id], rect: rect)) == true else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try await Task.sleep(for: .milliseconds(350))
            guard let press else { throw CocoaError(.fileReadCorruptFile) }
            if !manual {
                let colors: [ReaderTextMark.Color] = [.green, .blue, .pink, .purple, .yellow]
                prepare?(colors[i % colors.count])
                try await Task.sleep(for: .milliseconds(90))
                press(colors[i % colors.count])
            }
            let limit = ContinuousClock.now + .seconds(manual ? 90 : 3)
            while latest != i + 1 {
                guard ContinuousClock.now < limit else { throw CocoaError(.fileReadCorruptFile) }
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(180))
        }
        try await Task.sleep(for: .seconds(1))
        print("PAD done", step)
    }
}

@MainActor final class PadTouchClock: UIGestureRecognizer {
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {}
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        print("TOUCH", event.timestamp, CACurrentMediaTime())
        state = .failed
    }
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}

@MainActor final class PadScreen: NSObject {
    static let shared = PadScreen()
    weak var view: UIView?
    var crop = CGRect.null
    var link: CADisplayLink?
    func start() {
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = .init(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }
    @objc func tick(_ link: CADisplayLink) {
        guard let view, let window = view.window, !crop.isNull else { return }
        let now = CACurrentMediaTime()
        let r = view.convert(crop, to: window)
        let width = Int(r.width)
        guard width > 0 else { return }
        var bytes = [UInt32](repeating: 0, count: width * 48)
        bytes.withUnsafeMutableBytes { raw in
            guard let cg = CGContext(data: raw.baseAddress, width: width, height: 48, bitsPerComponent: 8,
                                     bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return }
            cg.translateBy(x: -r.minX, y: 48 + r.minY)
            cg.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(cg)
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
            UIGraphicsPopContext()
        }
        var histogram: [UInt32: Int] = [:]
        for pixel in bytes {
            switch pixel {
            case 0xff83df76, 0xff8db8ff, 0xffff93b4, 0xffcaabff, 0xffffdb00:
                histogram[pixel, default: 0] += 1
            default: break
            }
        }
        let top = histogram.sorted { $0.value > $1.value }.prefix(3)
            .map { String($0.key, radix: 16) + "=" + String($0.value) }.joined(separator: ",")
        print("SCREEN", PadMarks.step, now, link.timestamp, top.isEmpty ? "missing" : top, CACurrentMediaTime()-now)
    }
}
