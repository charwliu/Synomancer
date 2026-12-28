// Standalone macOS observer. Never store raw frames or inspect other apps' pixels.
import ScreenCaptureKit
import CoreAudio
import AppKit
import CoreMedia
import QuartzCore

@main final class Frames: NSObject, SCStreamOutput {
    private let logEveryFrame = ProcessInfo.processInfo.environment["EBOOK_MARK_ALL_FRAMES"] == "1"
    private var last = ""
    private let samples = [
        ("yellow", 255, 219, 0), ("green", 131, 223, 118), ("blue", 141, 184, 255),
        ("pink", 255, 147, 180), ("purple", 202, 171, 255), ("underline", 255, 59, 51)
    ]

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let frame = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                           as? [[SCStreamFrameInfo: Any]])?.first,
              let status = frame[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let time = frame[.displayTime] as? UInt64, let image = sample.imageBuffer else { return }
        let stamp = Double(AudioConvertHostTimeToNanos(time)) / 1e9
        guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let bytes = CVPixelBufferGetBaseAddress(image)?.assumingMemoryBound(to: UInt8.self) else { return }
        let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
        var counts = Array(repeating: 0, count: samples.count)
        for y in (height / 10)..<(height * 9 / 10) {
            let row = bytes + y * CVPixelBufferGetBytesPerRow(image)
            for x in stride(from: width / 10, to: width * 9 / 10, by: 8) {
                let p = row + x * 4
                let r = Int(p[2]), g = Int(p[1]), b = Int(p[0])
                if abs(r - g) + abs(g - b) < 35 { continue }
                for (i, color) in samples.enumerated() {
                    if abs(r - color.1) <= 8 && abs(g - color.2) <= 8 && abs(b - color.3) <= 8 {
                        counts[i] += 1
                    }
                }
            }
        }
        guard let i = counts.indices.max(by: { counts[$0] < counts[$1] }) else { return }
        let name = counts[i] > width * height / 4000 ? samples[i].0 : "none"
        if logEveryFrame || name != last {
            print("FRAME", name, stamp, counts, "received", CACurrentMediaTime())
            last = name
        }
    }

    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard CommandLine.arguments.count == 2, let pid = Int32(CommandLine.arguments[1]),
              let window = content.windows.first(where: {
            $0.owningApplication?.processID == pid &&
            $0.owningApplication?.bundleIdentifier == "com.synomancer.ebook.latency.qa" && $0.title == "EPUB Mouse QA"
        }) else { print("Missing QA window"); exit(1) }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width * CGFloat(filter.pointPixelScale))
        config.height = Int(window.frame.height * CGFloat(filter.pointPixelScale))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        let observer = Frames()
        try stream.addStreamOutput(observer, type: .screen, sampleHandlerQueue: DispatchQueue(label: "mark.frames"))
        try await stream.startCapture()
        print("WINDOW", window.windowID, window.frame, config.width, config.height)
        while NSRunningApplication(processIdentifier: pid) != nil {
            try await Task.sleep(for: .seconds(1))
        }
        try await stream.stopCapture()
    }
}
