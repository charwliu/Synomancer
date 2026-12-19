// swiftc -swift-version 6 Applications/Synomancer/Reader/ReaderPDFModeToolbar.swift Tests/ReaderPDFModeToolbarTests.swift -o .build/test-pdf-dock
// .build/test-pdf-dock
import PDFKit
import SwiftUI

private final class TestWindow: NSWindow {
    var presses = 0
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown { presses += 1 }
        super.sendEvent(event)
    }
}

private struct Page: NSViewRepresentable {
    func makeNSView(context: Context) -> PDFView {
        let pdf = PDFView()
        let document = PDFDocument()
        let page = PDFPage()
        page.setBounds(CGRect(x: 0, y: 0, width: 800, height: 1200), for: .mediaBox)
        document.insert(page, at: 0)
        pdf.document = document
        return pdf
    }

    func updateNSView(_ view: PDFView, context: Context) {}
}

private struct Fixture: View {
    static let defaults = UserDefaults(suiteName: "ToolbarTests." + UUID().uuidString)!
    @AppStorage("dock", store: Fixture.defaults) private var position: ReaderPDFToolbarPosition = .top

    var body: some View {
        Page()
            .padding(position.edge, ReaderPDFToolbarPosition.thickness)
            .overlay {
                AnyView(ReaderPDFModeToolbar(position: $position) {
                    Button("Pan", systemImage: "hand.raised") {}
                        .labelStyle(.iconOnly)
                        .frame(width: 36, height: 34)
                } actions: { _ in
                    Text("Tools").frame(width: 80, height: 34)
                })
                .padding(.leading, 160)
                .padding(.trailing, 100)
            }
            .frame(width: 860, height: 400)
    }
}

@main
@MainActor
struct ReaderPDFModeToolbarTests {
    static func main() {
        _ = NSApplication.shared
        defer { Fixture.defaults.removeObject(forKey: "dock") }
        let host = NSHostingView(rootView: Fixture())
        let window = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 860, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        window.makeKey()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        host.layoutSubtreeIfNeeded()

        func region(in view: NSView) -> NSView? {
            if view is ReaderPDFOverlayRegion.Region { return view }
            for child in view.subviews {
                if let found = region(in: child) { return found }
            }
            return nil
        }

        func toolbarFrame() -> CGRect {
            host.layoutSubtreeIfNeeded()
            guard let toolbar = region(in: host) else { fatalError("Missing toolbar") }
            return toolbar.convert(toolbar.bounds, to: host)
        }

        func check(_ expected: CGRect) {
            let actual = toolbarFrame()
            precondition(actual == expected, "Expected \(expected), got \(actual)")
        }

        func send(_ type: NSEvent.EventType, at point: CGPoint) {
            let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil),
                                           modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                           clickCount: 1, pressure: 1)!
            NSApp.sendEvent(event)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            host.layoutSubtreeIfNeeded()
        }

        func drag(from: CGPoint, to: CGPoint) {
            let previous = Fixture.defaults.string(forKey: "dock")
            send(.leftMouseDown, at: from)
            for step in 1...8 {
                let fraction = CGFloat(step) / 8
                send(.leftMouseDragged, at: CGPoint(x: from.x + fraction * (to.x - from.x),
                                                   y: from.y + fraction * (to.y - from.y)))
                precondition(Fixture.defaults.string(forKey: "dock") == previous)
            }
            send(.leftMouseUp, at: to)
        }

        let top = CGRect(x: 160, y: 0, width: 600, height: 44)
        let left = CGRect(x: 160, y: 0, width: 44, height: 400)
        let right = CGRect(x: 716, y: 0, width: 44, height: 400)
        let grip = CGPoint(x: 730, y: 22)
        check(top)
        // A sibling AppKit view can win hit testing even when the grip is visible.
        let cover = NSView(frame: host.bounds)
        host.addSubview(cover)
        precondition(host.hitTest(host.convert(grip, to: host.superview)) === cover)
        drag(from: grip, to: CGPoint(x: 167, y: 180))
        check(left)
        precondition(Fixture.defaults.string(forKey: "dock") == "left")
        drag(from: CGPoint(x: 182, y: 379), to: CGPoint(x: 750, y: 140))
        check(right)
        precondition(Fixture.defaults.string(forKey: "dock") == "right")
        drag(from: CGPoint(x: 738, y: 379), to: CGPoint(x: 460, y: 12))
        check(top)
        precondition(Fixture.defaults.string(forKey: "dock") == "top")
        // Near the top-right corner even a one-point movement can be closer to the right edge.
        drag(from: CGPoint(x: 744, y: 22), to: CGPoint(x: 744, y: 23))
        check(top)
        drag(from: grip, to: CGPoint(x: 50, y: 200))
        check(top)
        precondition(window.presses == 0)

        // A drag from the pan button still belongs to the view under the mouse.
        drag(from: CGPoint(x: 190, y: 22), to: CGPoint(x: 750, y: 230))
        check(top)
        precondition(window.presses == 1)
        // The middle action group is separate from the draggable empty space.
        drag(from: CGPoint(x: 466, y: 22), to: CGPoint(x: 170, y: 230))
        check(top)
        precondition(window.presses == 2)
        cover.removeFromSuperview()

        send(.leftMouseDown, at: grip)
        send(.leftMouseDragged, at: CGPoint(x: 167, y: 180))
        let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: window.windowNumber, context: nil,
                                      characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                      isARepeat: false, keyCode: 53)!
        NSApp.sendEvent(escape)
        send(.leftMouseUp, at: CGPoint(x: 167, y: 180))
        check(top)

        drag(from: grip, to: CGPoint(x: 750, y: 180))
        check(right)
        drag(from: CGPoint(x: 738, y: 379), to: CGPoint(x: 165, y: 250))
        check(left)
        drag(from: CGPoint(x: 182, y: 379), to: CGPoint(x: 460, y: 12))
        check(top)
        // Grab empty toolbar space and cross two candidate edges before releasing.
        send(.leftMouseDown, at: CGPoint(x: 300, y: 22))
        send(.leftMouseDragged, at: CGPoint(x: 430, y: 90))
        let horizontal = toolbarFrame()
        precondition(horizontal.width > horizontal.height && abs(horizontal.midY - 90) <= 1)
        send(.leftMouseDragged, at: CGPoint(x: 250, y: 200))
        let vertical = toolbarFrame()
        precondition(vertical.height > vertical.width && abs(vertical.midX - 250) <= 1)
        send(.leftMouseDragged, at: CGPoint(x: 650, y: 200))
        precondition(abs(toolbarFrame().midX - 650) <= 1)
        precondition(Fixture.defaults.string(forKey: "dock") == "top")
        send(.leftMouseUp, at: CGPoint(x: 650, y: 200))
        check(right)
        drag(from: CGPoint(x: 738, y: 240), to: CGPoint(x: 430, y: 10))
        check(top)
        print("PASS live toolbar movement, orientation, docking, pan isolation, threshold and cancellation")
    }
}
