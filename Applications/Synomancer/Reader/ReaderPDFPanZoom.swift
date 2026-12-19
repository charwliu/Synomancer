#if os(macOS)
import AppKit
import PDFKit
import SwiftUI

@MainActor
final class ReaderPDFPanZoomPanel: NSObject, NSWindowDelegate {
    typealias Move = (PDFPage, CGPoint, CGFloat) -> Void
    private var panel: NSPanel?

    func show(in parent: NSWindow, for view: ReaderPDFNavigationView, bookID: String, moveTo: @escaping Move,
              zoom: @escaping (Double) -> Void, goToPage: @escaping (Int) -> Void) {
        if let panel, panel.parent === parent {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        close()
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: CGSize(width: 300, height: 440)),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.title = String(appLocalized: "Pan & Zoom")
        let content = NSHostingController(rootView: ReaderPDFPanZoomPreview(
            view: view, bookID: bookID, moveTo: moveTo, zoom: zoom, goToPage: goToPage)
            .appInterfaceLocale { [weak panel] _ in
                panel?.title = String(appLocalized: "Pan & Zoom")
            })
        panel.contentViewController = content
        panel.contentMinSize = CGSize(width: 240, height: 240)
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        let parentFrame = parent.frame
        let screen = parent.screen?.visibleFrame ?? parentFrame
        let frame = panel.frame
        panel.setFrameOrigin(CGPoint(x: max(screen.minX, min(parentFrame.maxX - frame.width - 20, screen.maxX - frame.width)),
                                     y: max(screen.minY, min(parentFrame.maxY - frame.height - 56, screen.maxY - frame.height))))
        self.panel = panel
        parent.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
    }

    func close() { panel?.close() }

    func windowWillClose(_ notification: Notification) {
        guard let panel, notification.object as? NSWindow === panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.contentViewController = nil
        self.panel = nil
    }
}

private struct ReaderPDFPanZoomPreview: View {
    let view: ReaderPDFNavigationView
    let bookID: String
    let moveTo: ReaderPDFPanZoomPanel.Move
    let zoom: (Double) -> Void
    let goToPage: (Int) -> Void

    @State private var page: PDFPage?
    @State private var displayBox: PDFDisplayBox?
    @State private var thumbnail: NSImage?
    @State private var viewport: CGRect?
    @State private var pageIndex = 0
    @State private var pageCount = 0
    @State private var percent = ""
    @FocusState private var editingZoom: Bool
    @State private var drag: ViewportDrag?

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                if let thumbnail, thumbnail.size.width > 0, thumbnail.size.height > 0 {
                    let scale = min(geometry.size.width / thumbnail.size.width, geometry.size.height / thumbnail.size.height)
                    let size = CGSize(width: thumbnail.size.width * scale, height: thumbnail.size.height * scale)
                    pagePreview(thumbnail, size: size)
                        .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                }
            }
            .background(.quaternary)
            Divider()
            controls
        }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .PDFViewDocumentChanged, object: view)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .PDFViewPageChanged, object: view)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .PDFViewScaleChanged, object: view)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .PDFViewVisiblePagesChanged, object: view)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: ReaderPDFNavigationView.readingViewportDidChange, object: view)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .readerPDFMarksChanged)) { event in
            if event.object as? String == bookID { refresh(redraw: true) }
        }
        .onChange(of: editingZoom) { _, focused in if !focused { updatePercent() } }
    }

    private var controls: some View {
        HStack(spacing: 9) {
            control("Zoom Out", icon: "minus") { zoom(Double(view.scaleFactor) * 100 / 1.2) }
                .disabled(view.scaleFactor <= view.minScaleFactor)
            TextField("Zoom Percentage", text: $percent)
                .labelsHidden()
                .multilineTextAlignment(.center)
                .monospacedDigit()
                .frame(width: 58)
                .focused($editingZoom)
                .onSubmit { submitZoom() }
            control("Zoom In", icon: "plus") { zoom(Double(view.scaleFactor) * 120) }
                .disabled(view.scaleFactor >= view.maxScaleFactor)
            Spacer(minLength: 4)
            control("First Page", icon: "arrow.up.to.line") { goToPage(0) }.disabled(pageIndex == 0)
            control("Previous Page", icon: "chevron.up") { goToPage(pageIndex - 1) }.disabled(pageIndex == 0)
            control("Next Page", icon: "chevron.down") { goToPage(pageIndex + 1) }.disabled(pageIndex >= pageCount - 1)
            control("Last Page", icon: "arrow.down.to.line") { goToPage(pageCount - 1) }.disabled(pageIndex >= pageCount - 1)
        }
        .buttonStyle(.borderless)
        .padding(8)
        .background(.bar)
    }

    private func control(_ title: LocalizedStringKey, icon: String, action: @escaping () -> Void) -> some View {
        Button(title, systemImage: icon, action: action)
            .labelStyle(.iconOnly)
            .help(title)
    }

    private func pagePreview(_ thumbnail: NSImage, size: CGSize) -> some View {
        Image(nsImage: thumbnail)
            .resizable()
            .frame(width: size.width, height: size.height)
            .overlay(alignment: .topLeading) {
                if let viewport {
                    let region = viewport.applying(CGAffineTransform(scaleX: size.width, y: size.height))
                    Canvas { context, _ in
                        context.stroke(Path(region), with: .color(.red), lineWidth: 1.5)
                        for point in Self.corners(of: region) {
                            let handle = Path(CGRect(x: point.x - 3.5, y: point.y - 3.5, width: 7, height: 7))
                            context.fill(handle, with: .color(.white))
                            context.stroke(handle, with: .color(.red), lineWidth: 1)
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in updateDrag(value, size: size) }
                .onEnded { value in
                    updateDrag(value, size: size)
                    drag = nil
                })
            .accessibilityLabel("Page Overview")
    }

    private func refresh(redraw: Bool = false) {
        guard let document = view.document, let current = view.readingFocusPage,
              current.document === document, !document.isLocked else {
            drag = nil
            page = nil
            thumbnail = nil
            viewport = nil
            pageIndex = 0
            pageCount = 0
            return
        }
        let box = view.displayBox
        if page !== current || displayBox != box || redraw {
            if page !== current || displayBox != box { drag = nil }
            page = current
            displayBox = box
            let bounds = current.bounds(for: box)
            let size = current.rotation.isMultiple(of: 180) ? bounds.size : CGSize(width: bounds.height, height: bounds.width)
            if size.width > 0, size.height > 0 {
                let scale = 850 / max(size.width, size.height)
                thumbnail = view.withVisiblePDFAnnotations {
                    current.thumbnail(of: CGSize(width: size.width * scale, height: size.height * scale), for: box)
                }
            } else {
                thumbnail = nil
            }
        }
        pageCount = document.pageCount
        pageIndex = document.index(for: current)
        let visible = view.panZoomViewport(on: current)?.intersection(Self.pageRect)
        viewport = visible.flatMap { $0.isEmpty ? nil : $0 }
        if !editingZoom { updatePercent() }
    }

    private func submitZoom() {
        let input = percent.trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "%")))
        if let value = try? Double(input, format: .number), value.isFinite, value > 0 { zoom(value) }
        updatePercent()
    }

    private func updatePercent() {
        percent = (Double(view.scaleFactor) * 100).formatted(.number.precision(.fractionLength(0))) + "%"
    }

    private static let pageRect = CGRect(x: 0, y: 0, width: 1, height: 1)

    private static func corners(of region: CGRect) -> [CGPoint] {
        [CGPoint(x: region.minX, y: region.minY), CGPoint(x: region.maxX, y: region.minY),
         CGPoint(x: region.minX, y: region.maxY), CGPoint(x: region.maxX, y: region.maxY)]
    }

    private struct ViewportDrag {
        let region: CGRect
        let scale: CGFloat
        let anchor: CGPoint
        let corner: CGPoint?
    }

    private func updateDrag(_ value: DragGesture.Value, size: CGSize) {
        guard let page, let viewport, size.width > 0, size.height > 0 else { return }
        let location = CGPoint(x: value.location.x / size.width, y: value.location.y / size.height)
        let interaction: ViewportDrag
        if let drag {
            interaction = drag
        } else {
            let start = CGPoint(x: value.startLocation.x / size.width, y: value.startLocation.y / size.height)
            let corner = Self.corners(of: viewport).first {
                hypot(($0.x - start.x) * size.width, ($0.y - start.y) * size.height) <= 9
            }
            let anchor = viewport.contains(start) || corner != nil ? start : CGPoint(x: viewport.midX, y: viewport.midY)
            interaction = ViewportDrag(region: viewport, scale: view.scaleFactor, anchor: anchor, corner: corner)
            drag = interaction
        }
        let region = interaction.region
        if let corner = interaction.corner {
            let opposite = CGPoint(x: corner.x == region.minX ? region.maxX : region.minX,
                                   y: corner.y == region.minY ? region.maxY : region.minY)
            let width = (location.x - interaction.anchor.x + corner.x - opposite.x) / (corner.x - opposite.x)
            let height = (location.y - interaction.anchor.y + corner.y - opposite.y) / (corner.y - opposite.y)
            let factor = max(0.01, abs(width - 1) >= abs(height - 1) ? width : height)
            let scale = min(view.maxScaleFactor, max(view.minScaleFactor, interaction.scale / factor))
            let actual = interaction.scale / scale
            moveTo(page, CGPoint(x: opposite.x + (corner.x - opposite.x) * actual / 2,
                                 y: opposite.y + (corner.y - opposite.y) * actual / 2), scale)
        } else {
            let center = CGPoint(x: min(1, max(0, region.midX + location.x - interaction.anchor.x)),
                                 y: min(1, max(0, region.midY + location.y - interaction.anchor.y)))
            moveTo(page, center, interaction.scale)
        }
        refresh()
    }
}
#endif
