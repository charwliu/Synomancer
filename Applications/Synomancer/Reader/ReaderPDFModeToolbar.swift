import SwiftUI

struct ReaderPDFModeToolbarRow<Leading: View, Actions: View, Trailing: View>: View {
    var showsLeading = true
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 12) {
            if showsLeading {
                leading()
                Divider().frame(height: 22)
            }
            ScrollView(.horizontal) { actions() }
                .defaultScrollAnchor(.center, for: .alignment)
            trailing()
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .overlay(alignment: .bottom) { Divider() }
        .font(.subheadline)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .background(.bar)
    }
}

#if os(macOS)
struct ReaderPDFToolbarHighlight: ViewModifier {
    var pressed = false
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .frame(minWidth: 32, minHeight: 34)
            .background {
                if enabled && (hovered || pressed) {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.primary.opacity(pressed ? 0.20 : 0.09))
                }
            }
            .contentShape(.rect)
            .onHover { hovered = $0 }
    }
}

struct ReaderPDFSearchPreviewStyle: ButtonStyle {
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, design: .serif))
            .multilineTextAlignment(.leading)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 13)
            .background(.primary.opacity(configuration.isPressed ? 0.2 : hovered ? 0.14 : 0.08))
            .contentShape(.rect)
            .onHover { hovered = $0 }
    }
}

struct ReaderPDFToolbarButtonStyle: ButtonStyle {
    var horizontalPadding: CGFloat = 0
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, horizontalPadding)
            .opacity(enabled ? 1 : 0.32)
            .modifier(ReaderPDFToolbarHighlight(pressed: configuration.isPressed))
    }
}

struct ReaderPDFOverlayRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> Region { Region() }
    func updateNSView(_ view: Region, context: Context) {}

    final class Region: NSView {
        override func hitTest(_ point: CGPoint) -> NSView? { nil }

        static func contains(_ point: CGPoint, in view: NSView) -> Bool {
            guard !view.isHiddenOrHasHiddenAncestor else { return false }
            if view is Region { return view.bounds.contains(view.convert(point, from: nil)) }
            return view.subviews.contains { contains(point, in: $0) }
        }
    }
}

enum ReaderPDFToolbarPosition: String {
    case top, left, right

    static let thickness: CGFloat = 44

    var edge: Edge.Set {
        switch self {
        case .top: .top
        case .left: .leading
        case .right: .trailing
        }
    }

    var alignment: Alignment {
        switch self {
        case .top: .top
        case .left: .leading
        case .right: .trailing
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .top: "Top"
        case .left: "Left"
        case .right: "Right"
        }
    }

    static func target(at point: CGPoint, in size: CGSize) -> Self? {
        guard size.width > 0, size.height > 0,
              CGRect(origin: .zero, size: size).insetBy(dx: -12, dy: -12).contains(point) else { return nil }
        let right = size.width - point.x
        if point.y <= min(point.x, right) { return .top }
        return point.x < right ? .left : .right
    }
}

// Keep the event monitor on the stationary document area. The toolbar can
// move and switch between horizontal and vertical layouts during one drag.
private struct ReaderPDFDockTracker: NSViewRepresentable {
    let toolbar: CGRect
    let tools: CGRect
    let grip: CGRect
    let leading: CGRect
    @Binding var pointer: CGPoint?
    @Binding var position: ReaderPDFToolbarPosition

    func makeNSView(context: Context) -> Handle { Handle() }

    func updateNSView(_ view: Handle, context: Context) {
        view.input = self
    }

    final class Handle: NSView {
        var input: ReaderPDFDockTracker?
        private var monitor: Any?
        private var start: CGPoint?
        private var dragging = false

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            start = nil
            dragging = false
            guard window != nil else { return }
            let events: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]
            monitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
                guard let self, let window, event.window === window else { return event }
                return track(event) ? nil : event
            }
        }

        private func track(_ event: NSEvent) -> Bool {
            switch event.type {
            case .leftMouseDown:
                if start != nil { finish(at: nil) }
                let point = convert(event.locationInWindow, from: nil)
                guard let input, !isHiddenOrHasHiddenAncestor, bounds.contains(point), visibleRect.contains(point),
                      input.toolbar.contains(point), !input.leading.contains(point),
                      input.grip.contains(point) || !input.tools.contains(point) else { return false }
                start = event.locationInWindow
                dragging = false
            case .leftMouseDragged:
                guard let start else { return false }
                if dragging || moved(event, from: start) {
                    dragging = true
                    NSCursor.closedHand.set()
                    input?.pointer = convert(event.locationInWindow, from: nil)
                }
            case .leftMouseUp:
                guard let start else { return false }
                finish(at: dragging || moved(event, from: start) ? destination(event) : nil)
            case .keyDown:
                guard start != nil, event.keyCode == 53 else { return false }
                finish(at: nil)
            default:
                return false
            }
            return true
        }

        private func moved(_ event: NSEvent, from start: CGPoint) -> Bool {
            let point = event.locationInWindow
            return hypot(point.x - start.x, point.y - start.y) >= 4
        }

        private func finish(at edge: ReaderPDFToolbarPosition?) {
            start = nil
            dragging = false
            input?.pointer = nil
            if let edge { input?.position = edge }
            window?.invalidateCursorRects(for: self)
        }

        private func destination(_ event: NSEvent) -> ReaderPDFToolbarPosition? {
            .target(at: convert(event.locationInWindow, from: nil), in: bounds.size)
        }
    }
}

struct ReaderPDFModeToolbar<Leading: View, Actions: View>: View {
    @Binding var position: ReaderPDFToolbarPosition
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let actions: (_ vertical: Bool) -> Actions
    @Namespace private var dockSpace
    @State private var pointer: CGPoint?
    @State private var gripFrame = CGRect.zero
    @State private var leadingFrame = CGRect.zero
    @State private var toolsFrame = CGRect.zero
    @State private var hovering = false

    private func handle(vertical: Bool) -> some View {
        Image(systemName: "line.3.horizontal")
            .rotationEffect(.degrees(vertical ? 0 : 90))
            .foregroundStyle(hovering || pointer != nil ? Color.accentColor : .secondary)
            .frame(width: 36, height: 34)
            .contentShape(.rect)
            .onGeometryChange(for: CGRect.self) { [dockSpace] in
                $0.frame(in: .named(dockSpace))
            } action: { gripFrame = $0 }
            .onHover { hovering = $0 }
            .focusable()
            .onKeyPress(.leftArrow) { position = .left; return .handled }
            .onKeyPress(.upArrow) { position = .top; return .handled }
            .onKeyPress(.rightArrow) { position = .right; return .handled }
            .help("Drag to the top, left, or right edge of the PDF")
            .accessibilityLabel("Toolbar Position")
            .accessibilityValue(Text(position.title))
            .accessibilityAction(named: "Top") { position = .top }
            .accessibilityAction(named: "Left") { position = .left }
            .accessibilityAction(named: "Right") { position = .right }
            .accessibilityIdentifier("ReaderPDFToolbarPosition")
    }

    private func layout(in size: CGSize, edge: ReaderPDFToolbarPosition) -> CGRect {
        let vertical = edge != .top
        let thickness = ReaderPDFToolbarPosition.thickness
        let width = vertical ? thickness : size.width
        let height = vertical ? size.height : thickness
        guard let pointer else {
            return CGRect(x: edge == .right ? size.width - width : 0, y: 0, width: width, height: height)
        }
        // Keep both ends visible when crossing the document from the far grip.
        let w = vertical ? width : min(width, 720, max(160, width * 0.8))
        let h = vertical ? min(height, 640, max(120, height * 0.8)) : height
        return CGRect(x: min(max(0, pointer.x - w / 2), max(0, size.width - w)),
                      y: min(max(0, pointer.y - h / 2), max(0, size.height - h)), width: w, height: h)
    }

    var body: some View {
        GeometryReader { geometry in
            let target = pointer.flatMap { ReaderPDFToolbarPosition.target(at: $0, in: geometry.size) }
            let edge = target ?? position
            let frame = layout(in: geometry.size, edge: edge)
            // Keep the tracker attached to one view when the stack changes axis.
            ZStack { toolbar(edge: edge) }
                .frame(width: frame.width, height: frame.height)
                .shadow(color: .black.opacity(pointer == nil ? 0 : 0.25), radius: 6, y: 2)
                .position(x: frame.midX, y: frame.midY)
                .background {
                    ReaderPDFDockTracker(toolbar: frame, tools: toolsFrame, grip: gripFrame, leading: leadingFrame,
                                         pointer: $pointer, position: $position)
                }
                .overlay(alignment: target?.alignment ?? .top) {
                    if let target {
                        Rectangle()
                            .fill(Color.accentColor.opacity(0.16))
                            .overlay { Rectangle().strokeBorder(Color.accentColor, lineWidth: 2) }
                            .frame(width: target == .top ? nil : ReaderPDFToolbarPosition.thickness,
                                   height: target == .top ? ReaderPDFToolbarPosition.thickness : nil)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .coordinateSpace(name: dockSpace)
        }
    }

    private var leadingControl: some View {
        leading()
            .onGeometryChange(for: CGRect.self) { [dockSpace] in
                $0.frame(in: .named(dockSpace))
            } action: { leadingFrame = $0 }
    }

    private func tools(vertical: Bool) -> some View {
        actions(vertical)
            .onGeometryChange(for: CGRect.self) { [dockSpace] in
                $0.frame(in: .named(dockSpace))
            } action: { toolsFrame = $0 }
    }

    private func toolbar(edge: ReaderPDFToolbarPosition) -> some View {
        let thickness = ReaderPDFToolbarPosition.thickness
        return Group {
            if edge == .top {
                ReaderPDFModeToolbarRow(showsLeading: Leading.self != EmptyView.self) {
                    if Leading.self != EmptyView.self { leadingControl }
                } actions: {
                    tools(vertical: false)
                } trailing: {
                    handle(vertical: edge != .top)
                }
            } else {
                VStack(spacing: 4) {
                    if Leading.self != EmptyView.self {
                        leadingControl
                        Divider().frame(width: 22)
                    }
                    ScrollView(.vertical) {
                        tools(vertical: true)
                            .labelStyle(.iconOnly)
                            .frame(width: thickness)
                    }
                    handle(vertical: edge != .top)
                }
                .padding(.vertical, 4)
                .frame(width: thickness)
                .overlay(alignment: edge == .left ? .trailing : .leading) {
                    Color(nsColor: .separatorColor).frame(width: 1).allowsHitTesting(false)
                }
            }
        }
        .font(.subheadline)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .background(.bar)
        .background { ReaderPDFOverlayRegion().accessibilityHidden(true) }
        .accessibilityIdentifier("ReaderPDFModeTools")
    }
}
#endif
