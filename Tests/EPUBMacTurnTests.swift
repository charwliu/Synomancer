#if os(macOS)
import AppKit
import Metal

// Standalone AppKit regression. A false command result lets EBookSession
// apply the relative turn directly, including its cross-chapter queue.
@main @MainActor
struct EPUBMacTurnTests {
    static func main() {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 400)
        let surface = ReaderSlidingPageTurn.Surface(frame: bounds)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = surface
        guard let device = MTLCreateSystemDefaultDevice(),
              let texture = device.makeTexture(descriptor: .texture2DDescriptor(pixelFormat: .bgra8Unorm,
                    width: 640, height: 800, mipmapped: false)) else { preconditionFailure("Metal required") }
        let material = ReaderTurnPage(texture: texture, lease: UUID(), region: [0, 0, 1, 1], paper: [1, 1, 1, 1])
        let scene = ReaderMetalTurnScene(identity: UUID(), viewport: bounds.size, paper: bounds, page: material)
        surface.configure(scene, animate: true, vertical: false,
                          acceptsScrollAt: nil, tracksPagePaint: true, paintedPresentation: nil,
                          canTurn: { _ in true }, directTurn: { _ in preconditionFailure() },
                          destination: { _ in preconditionFailure() })
        defer { surface.stop() }
        var page = 0
        var route = [Int]()
        for step in 0..<24 {
            let right = step < 12
            if !surface.turn(right: right) {
                page += right ? 1 : -1
                route.append(page)
            }
            if step == 0 {
                precondition(surface.subviews.count == 1)
                surface.configure(nil, animate: true, vertical: false, acceptsScrollAt: nil,
                                  tracksPagePaint: true, paintedPresentation: nil, canTurn: { _ in true },
                                  directTurn: { _ in }, destination: { _ in nil })
                precondition(surface.subviews.count == 1)
            }
        }
        precondition(surface.subviews.count == 1 && surface.subviews[0].isHidden)
        surface.stop()
        precondition(surface.subviews.isEmpty)
        // Published pages should slide without allocating a drawable. A rapid
        // reversal must release the old sheet and pass through to navigation.
        var cached = material
        let pixels = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                               space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        cached.displayedPixels = pixels
        let published = ReaderMetalTurnScene(identity: UUID(), viewport: bounds.size, paper: bounds, page: cached)
        surface.configure(published, animate: true, vertical: false, acceptsScrollAt: nil,
                          tracksPagePaint: true, paintedPresentation: nil, canTurn: { _ in true },
                          directTurn: { _ in preconditionFailure() }, destination: { _ in preconditionFailure() })
        func showsPixels() -> Bool {
            surface.layer?.sublayers?.contains { sheet in
                sheet.sublayers?.contains { $0.contents as AnyObject? === pixels } == true
            } == true
        }
        precondition(!surface.turn(right: true))
        precondition(surface.subviews.isEmpty && showsPixels())
        precondition(!surface.turn(right: false))
        precondition(!showsPixels())
        print("Immediate EPUB turns:", route)
        precondition(route == Array(1...12) + Array((0..<12).reversed()))
    }
}
#endif
