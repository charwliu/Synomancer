import SwiftUI

/// A native drawing surface for one page of a laid-out EPUB chapter.
struct ReaderEPUBPageView: View {
    let layout: ReaderEPUBLayout
    let index: Int
    var selection: Range<Int>?
    var onTextHit: ((ReaderEPUBLayout.Hit) -> Void)?
    var onImageHit: ((ReaderPagePoint) -> Void)?

    var body: some View {
        if layout.pages.indices.contains(index) {
            let size = layout.pages[index].size
            ReaderEPUBPlatformPage(page: self)
                .frame(width: size.width, height: size.height)
        }
    }

    fileprivate func draw(in context: CGContext) {
        layout.draw(page: index, in: context, selection: selection)
    }

    fileprivate func hit(_ point: CGPoint) {
        if let hit = layout.hit(at: point, onPage: index) { onTextHit?(hit) }
        else if let point = layout.imagePoint(at: point, onPage: index) { onImageHit?(point) }
    }

    fileprivate var accessibilityText: String {
        let text = layout.visibleText(onPage: index)
        if text.isEmpty { return String(localized: "Page \(index + 1)") }
        return text
    }
}

#if os(macOS)
import AppKit

private struct ReaderEPUBPlatformPage: NSViewRepresentable {
    let page: ReaderEPUBPageView

    func makeNSView(context: Context) -> Surface {
        Surface(frame: .zero)
    }

    func updateNSView(_ view: Surface, context: Context) {
        view.page = page
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.staticText)
        view.setAccessibilityLabel(page.accessibilityText)
        view.needsDisplay = true
    }

    final class Surface: NSView {
        var page: ReaderEPUBPageView?

        override var isFlipped: Bool { true }
        override var isOpaque: Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            page?.draw(in: context)
        }

        override func mouseUp(with event: NSEvent) {
            page?.hit(convert(event.locationInWindow, from: nil))
            super.mouseUp(with: event)
        }
    }
}
#elseif os(iOS)
import UIKit

private struct ReaderEPUBPlatformPage: UIViewRepresentable {
    let page: ReaderEPUBPageView

    func makeUIView(context: Context) -> Surface {
        let view = Surface(frame: .zero)
        view.isOpaque = true
        view.isAccessibilityElement = true
        view.accessibilityTraits = .staticText
        view.addGestureRecognizer(UITapGestureRecognizer(target: view, action: #selector(Surface.didTap(_:))))
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        view.page = page
        view.accessibilityLabel = page.accessibilityText
        view.setNeedsDisplay()
    }

    final class Surface: UIView {
        var page: ReaderEPUBPageView?

        override func draw(_ rect: CGRect) {
            guard let context = UIGraphicsGetCurrentContext() else { return }
            page?.draw(in: context)
        }

        @objc func didTap(_ gesture: UITapGestureRecognizer) {
            page?.hit(gesture.location(in: self))
        }
    }
}
#endif
