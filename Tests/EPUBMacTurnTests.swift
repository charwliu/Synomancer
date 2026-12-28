#if os(macOS)
import AppKit

// Standalone AppKit regression. A false command result lets EBookSession
// apply the relative turn directly, including its cross-chapter queue.
@main @MainActor
struct EPUBMacTurnTests {
    static func main() {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 400)
        let surface = ReaderSlidingPageTurn.Surface(frame: bounds)
        let scene = ReaderPageTurnScene(identity: UUID(), viewport: bounds.size, paper: bounds,
                                        paperColor: .white, background: .white) { _ in }
        surface.configure(scene, animate: true, windowTurn: false, vertical: false,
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
        }
        print("Immediate EPUB turns:", route)
        precondition(route == Array(1...12) + Array((0..<12).reversed()))
    }
}
#endif
