#if os(iOS)
import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit
import WebKit

@MainActor
final class ReaderWebPageCurl: UIImageView {
    enum Sweep: String, Decodable {
        case left, right, up, down

        var angle: Float {
            switch self {
            case .left: .pi - 0.13
            case .right: 0.13
            case .up: .pi / 2 - 0.13
            case .down: -.pi / 2 + 0.13
            }
        }
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])
    private let source: CIImage
    private let originalSize: CGSize
    private let filter = CIFilter.pageCurlWithShadowTransition()
    private var displayLink: CADisplayLink?
    private var startedAt: CFTimeInterval?
    private var progress: Double = 0

    static func snapshot(of browser: WKWebView, afterUpdate: Bool) async -> UIImage? {
        guard browser.window != nil, !browser.bounds.isEmpty else { return nil }
        let options = WKSnapshotConfiguration()
        options.rect = browser.bounds
        options.snapshotWidth = NSNumber(value: min(600, Double(browser.bounds.width)))
        options.afterScreenUpdates = afterUpdate
        return try? await browser.takeSnapshot(configuration: options)
    }

    init?(image: UIImage, covering browser: WKWebView) {
        guard let pixels = image.cgImage else { return nil }
        source = CIImage(cgImage: pixels)
        originalSize = browser.bounds.size
        super.init(frame: browser.bounds)
        self.image = image
        contentMode = .scaleToFill
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        autoresizingMask = [.flexibleHeight, .flexibleWidth]
        browser.addSubview(self)
    }

    required init?(coder: NSCoder) { nil }

    func reveal(_ image: UIImage, sweep: Sweep, paper: UIColor) {
        guard superview != nil, bounds.size == originalSize, !UIAccessibility.isReduceMotionEnabled,
              let pixels = image.cgImage, pixels.width == Int(source.extent.width),
              pixels.height == Int(source.extent.height) else { finish(); return }
        filter.inputImage = source
        filter.targetImage = CIImage(cgImage: pixels)
        filter.backsideImage = CIImage(color: CIColor(color: paper)).cropped(to: source.extent)
        filter.extent = source.extent
        filter.angle = sweep.angle
        filter.radius = Float(min(source.extent.width, source.extent.height) * 0.07)
        filter.shadowSize = filter.radius * 0.55
        filter.shadowAmount = 0.55
        filter.shadowExtent = source.extent
        let link = CADisplayLink(target: self, selector: #selector(drawFrame(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 30, preferred: 30)
        displayLink = link
        link.add(to: .main, forMode: .common)
    }

    func finish() {
        displayLink?.invalidate()
        displayLink = nil
        removeFromSuperview()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    @objc private func drawFrame(_ link: CADisplayLink) {
        guard bounds.size == originalSize, !UIAccessibility.isReduceMotionEnabled else { finish(); return }
        if startedAt == nil { startedAt = link.timestamp }
        let elapsed = (link.targetTimestamp - (startedAt ?? link.timestamp)) / 0.37
        // Keep an intermediate frame visible even if the first GPU render stalls.
        progress = min(elapsed, progress + 0.20)
        guard progress < 1 else { finish(); return }
        let time = max(0, progress)
        filter.time = Float(time * time * (3 - 2 * time))
        guard let output = filter.outputImage,
              let frame = Self.context.createCGImage(output, from: source.extent) else { finish(); return }
        image = UIImage(cgImage: frame)
    }
}
#endif
