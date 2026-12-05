import SwiftUI
#if os(macOS)
import AppKit
#endif

extension EnvironmentValues {
    @Entry var readerEbookProgressOverlayVisible = false
}

struct ReaderEbookProgressBar: View {
    static let horizontalPadding: CGFloat = 40
    static let bottomPadding: CGFloat = 8
    private static let height: CGFloat = 47

    static func contains(_ point: CGPoint, in viewport: CGRect) -> Bool {
        let band = CGRect(x: viewport.minX, y: viewport.maxY - bottomPadding - height,
                          width: viewport.width, height: height)
        return band.insetBy(dx: horizontalPadding, dy: 0).contains(point)
    }

    let position: ReaderEbookPosition
    let preview: (Double) -> ReaderEbookPosition?
    let prepare: (Double?) -> Void
    let seek: (Double) -> Void
    let step: (Bool) -> Void
    let rightToLeft: Bool
    let visible: Bool

    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focused: Bool
    @GestureState private var tracking = false
    @State private var draft: Double?
    @State private var cancelled = false

    private let inset: CGFloat = 10
    private var displayedPosition: ReaderEbookPosition { draft.flatMap(preview) ?? position }
    private var displayedFraction: Double {
        min(1, max(0, draft ?? position.fraction))
    }
    private var presented: Bool { visible || draft != nil }

    var body: some View {
        VStack(spacing: 2) {
            Text(position.description)
                .font(.caption)
                .lineLimit(1)
                .padding(.horizontal, 10)
            GeometryReader { geometry in
                let width = max(1, geometry.size.width - inset * 2)
                let distance = width * displayedFraction
                let thumb = rightToLeft ? width - distance : distance
                ZStack(alignment: .leading) {
                    Capsule().fill(.secondary.opacity(0.25)).frame(width: width, height: 4)
                    Capsule().fill(Color.accentColor)
                        .frame(width: distance, height: 4)
                        .offset(x: rightToLeft ? width - distance : 0)
                    Circle().fill(Color.accentColor)
                        .frame(width: 12, height: 12)
                        .offset(x: thumb - 6)
                }
                .padding(.horizontal, inset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                #if os(macOS)
                .overlay {
                    ReaderEbookProgressInput(begin: { cancelled = false; draft = fraction(at: $0, width: width) },
                                             update: { if !cancelled { draft = fraction(at: $0, width: width) } },
                                             finish: { completeDrag(at: $0, width: width) },
                                             cancel: cancel, seek: seek, step: step, rightToLeft: rightToLeft)
                }
                #else
                .gesture(drag(width: width))
                #endif
                .overlay(alignment: .topLeading) {
                    if draft != nil {
                        let panelWidth = min(300, max(1, geometry.size.width - inset * 2))
                        let left = max(inset, min(geometry.size.width - inset - panelWidth,
                                                  inset + thumb - panelWidth / 2))
                        previewPanel
                            .frame(width: panelWidth)
                            .offset(x: left, y: -59)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
            .frame(height: 23)
            .environment(\.layoutDirection, .leftToRight)
        }
        .padding(.top, 6)
        .padding(.horizontal, 8)
        .frame(height: Self.height)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(focused || draft != nil ? Color.accentColor : Color.secondary.opacity(0.2))
                .allowsHitTesting(false)
        }
        .focusable(presented)
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow, .home, .end, .escape], phases: [.down]) { press in
            guard presented, press.modifiers.isEmpty else { return .ignored }
            switch press.key {
            case .escape:
                guard draft != nil else { return .ignored }
                cancel()
            case .home: seek(0)
            case .end: seek(1)
            default: step((press.key == .rightArrow) != rightToLeft)
            }
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Reading progress")
        .accessibilityValue(accessibilityValue)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: step(true)
            case .decrement: step(false)
            @unknown default: break
            }
        }
        .opacity(presented ? 1 : 0)
        .allowsHitTesting(presented)
        .accessibilityHidden(!presented)
        .onChange(of: tracking) { _, active in
            if !active { draft = nil; cancelled = false }
        }
        .onChange(of: draft) { _, value in prepare(value) }
        .onDisappear { prepare(nil) }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { cancel() }
        }
    }

    private var accessibilityValue: Text {
        guard draft != nil else { return Text(position.description) }
        if let title = displayedPosition.previewTitle {
            return Text("\(title), \(displayedPosition.previewDetail)")
        }
        return Text(displayedPosition.previewDetail)
    }

    private var previewPanel: some View {
        VStack(spacing: 3) {
            if let title = displayedPosition.previewTitle {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
            }
            Text(displayedPosition.previewDetail)
                .font(.caption.monospacedDigit())
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.secondary.opacity(0.25)) }
    }

    private func drag(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($tracking) { _, active, _ in active = true }
            .onChanged { event in
                guard !cancelled else { return }
                if !focused { focused = true }
                draft = fraction(at: event.location.x, width: width)
            }
            .onEnded { event in completeDrag(at: event.location.x, width: width) }
    }

    private func completeDrag(at x: CGFloat, width: CGFloat) {
        let commits = !cancelled && draft != nil
        draft = nil
        cancelled = false
        if commits { seek(fraction(at: x, width: width)) }
    }

    private func fraction(at x: CGFloat, width: CGFloat) -> Double {
        let value = Double(min(1, max(0, (x - inset) / width)))
        return rightToLeft ? 1 - value : value
    }

    private func cancel() {
        if draft != nil || tracking { cancelled = true }
        draft = nil
    }
}

#if os(macOS)
private struct ReaderEbookProgressInput: NSViewRepresentable {
    let begin: (CGFloat) -> Void
    let update: (CGFloat) -> Void
    let finish: (CGFloat) -> Void
    let cancel: () -> Void
    let seek: (Double) -> Void
    let step: (Bool) -> Void
    let rightToLeft: Bool

    func makeNSView(context: Context) -> Surface { Surface() }

    func updateNSView(_ view: Surface, context: Context) {
        view.input = self
    }

    final class Surface: NSView {
        var input: ReaderEbookProgressInput?
        private var dragging = false

        override var acceptsFirstResponder: Bool { true }

        override func mouseDown(with event: NSEvent) {
            if window?.firstResponder !== self { window?.makeFirstResponder(self) }
            dragging = true
            input?.begin(convert(event.locationInWindow, from: nil).x)
        }

        override func mouseDragged(with event: NSEvent) {
            if dragging { input?.update(convert(event.locationInWindow, from: nil).x) }
        }

        override func mouseUp(with event: NSEvent) {
            guard dragging else { return }
            dragging = false
            input?.finish(convert(event.locationInWindow, from: nil).x)
        }

        override func cancelOperation(_ sender: Any?) {
            guard dragging else { return }
            dragging = false
            input?.cancel()
        }

        override func keyDown(with event: NSEvent) {
            guard let input, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
            else { super.keyDown(with: event); return }
            switch event.keyCode {
            case 53 where dragging: cancelOperation(nil)
            case 115: input.seek(0)
            case 119: input.seek(1)
            case 123, 124: input.step((event.keyCode == 124) != input.rightToLeft)
            default: super.keyDown(with: event)
            }
        }
    }
}
#endif
