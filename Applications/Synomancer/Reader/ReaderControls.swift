import Observation
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
@Observable
final class ReaderControls {
    private(set) var hidden = false
    #if os(iOS)
    // Keep the reader controls visible on the turning sheet. Only hide system chrome.
    var activeEPUBCurl: UUID?
    #endif
    #if os(macOS)
    @ObservationIgnored private(set) var lastActivity = ContinuousClock.now
    #else
    private(set) var lastActivity = ContinuousClock.now
    #endif
    private var idleHolds: Set<UUID> = []

    var isIdleTimerPaused: Bool { !idleHolds.isEmpty }

    func toggle() {
        if hidden { show() } else { hide() }
    }

    func show() {
        recordActivity()
        hidden = false
    }

    func hide() { hidden = true }
    func recordActivity() { lastActivity = .now }

    func setIdleHold(_ held: Bool, for id: UUID) {
        if held { idleHolds.insert(id) }
        else if idleHolds.remove(id) != nil { recordActivity() }
    }
}

extension EnvironmentValues {
    @Entry var readerControls: ReaderControls? = nil
    @Entry var readerReadingPositionWriter: ReaderReadingPositionWriter? = nil
}

struct ReaderIdleImmersion: ViewModifier {
    let enabled: Bool
    var delay: Duration = .seconds(5)
    @Environment(\.readerControls) private var controls
    @Environment(\.scenePhase) private var scenePhase
    @State private var interacting = false

    private var monitoring: Bool {
        enabled && scenePhase == .active && controls?.hidden == false && controls?.isIdleTimerPaused == false
    }

    func body(content: Content) -> some View {
        content
            .background {
                if monitoring {
                    ReaderActivityObserver { active in
                        #if os(macOS)
                        // Mouse down already suspended the idle timer until release.
                        if active && interacting { return }
                        #endif
                        if interacting != active { interacting = active }
                        controls?.recordActivity()
                    }
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .onChange(of: monitoring, initial: true) { _, active in
                interacting = false
                if active { controls?.recordActivity() }
            }
            #if os(macOS)
            // Moving the pointer or scrolling only advances the deadline. Do
            // not invalidate the reader's toolbar for each AppKit event.
            .task(id: monitoring && !interacting) {
                guard monitoring, !interacting, let controls else { return }
                while !Task.isCancelled {
                    let activity = controls.lastActivity
                    do { try await ContinuousClock().sleep(until: activity.advanced(by: delay)) }
                    catch { return }
                    guard !Task.isCancelled, !controls.isIdleTimerPaused else { return }
                    if controls.lastActivity != activity { continue }
                    controls.hide()
                    return
                }
            }
            #else
            .task(id: monitoring && !interacting ? controls?.lastActivity : nil) {
                guard monitoring, !interacting, let controls else { return }
                let activity = controls.lastActivity
                do { try await ContinuousClock().sleep(until: activity.advanced(by: delay)) }
                catch { return }
                guard !Task.isCancelled, !controls.isIdleTimerPaused, controls.lastActivity == activity else { return }
                controls.hide()
            }
            #endif
    }
}

#if os(macOS)
private struct ReaderActivityObserver: NSViewRepresentable {
    let onActivity: (Bool) -> Void

    func makeNSView(context: Context) -> Attachment { Attachment() }

    func updateNSView(_ view: Attachment, context: Context) { view.onActivity = onActivity }

    static func dismantleNSView(_ view: Attachment, coordinator: ()) { view.stopMonitoring() }

    final class Attachment: NSView {
        var onActivity: ((Bool) -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [
                .mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp,
                .rightMouseDown, .rightMouseDragged, .rightMouseUp, .keyDown, .scrollWheel, .magnify
            ]) { [weak self] event in
                if let self, let window, event.window === window {
                    let pressing = switch event.type {
                    case .leftMouseDown, .rightMouseDown, .leftMouseDragged, .rightMouseDragged: true
                    default: false
                    }
                    onActivity?(pressing)
                }
                return event
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
#elseif os(iOS)
private struct ReaderActivityObserver: UIViewRepresentable {
    let onTouch: (Bool) -> Void

    func makeUIView(context: Context) -> Attachment { Attachment() }

    func updateUIView(_ view: Attachment, context: Context) {
        view.gesture.onTouch = onTouch
    }

    final class Attachment: UIView {
        let gesture = TouchObserver(target: nil, action: nil)
        private weak var observedWindow: UIWindow?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            observedWindow?.removeGestureRecognizer(gesture)
            observedWindow = window
            gesture.cancelsTouchesInView = false
            gesture.delaysTouchesBegan = false
            gesture.delaysTouchesEnded = false
            window?.addGestureRecognizer(gesture)
        }
    }

    final class TouchObserver: UIGestureRecognizer {
        var onTouch: ((Bool) -> Void)?
        private var active: Set<UITouch> = []

        override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            let wasEmpty = active.isEmpty
            active.formUnion(touches)
            if wasEmpty { onTouch?(true) }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            active.subtract(touches)
            if active.isEmpty {
                onTouch?(false)
                state = .failed
            }
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            touchesEnded(touches, with: event)
        }

        override func reset() {
            if !active.isEmpty {
                active.removeAll()
                onTouch?(false)
            }
            super.reset()
        }
    }
}
#endif

#if os(macOS)
extension EnvironmentValues {
    @Entry var readerPageArrowInk: Color? = nil
}
#endif

struct ReaderPageBookmarkHitRegions: PreferenceKey {
    static var defaultValue: [Anchor<CGRect>] { [] }

    static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) {
        value.append(contentsOf: nextValue())
    }
}

struct ReaderPageEdgeControls: View {
    private static let edgePadding: CGFloat = 4
    private static let buttonSize: CGFloat = 44

    var rightToLeft = false
    var canGoToPrevious = true
    var canGoToNext = true
    var trailingInset: CGFloat = 0
    var reportedVisibility: Binding<Bool>? = nil
    var bookmarkHitRegions: [Anchor<CGRect>] = []
    let turnRight: (Bool) -> Void

    private var usesEdgeTaps: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
    }

    #if os(iOS)
    static func containsHorizontalEdge(_ point: CGPoint, in bounds: CGRect) -> Bool {
        bounds.contains(point) && (point.x <= bounds.minX + buttonSize || point.x >= bounds.maxX - buttonSize)
    }
    #endif

    #if os(macOS)
    private enum Side: Hashable { case left, right }
    @Environment(\.readerPageArrowInk) private var arrowInk
    @Environment(\.appearsActive) private var windowAppearsActive
    @FocusState private var buttonFocus: Side?
    @State private var pointerAtEdge = false
    @State private var revealDuringDelay = false
    @State private var hoveredButton: Side?

    private var arrowsVisible: Bool {
        windowAppearsActive && (pointerAtEdge || revealDuringDelay || buttonFocus != nil)
    }
    #endif

    var body: some View {
        HStack {
            arrow(onRight: false)
            Spacer(minLength: 0)
            arrow(onRight: true)
        }
        .padding(.horizontal, usesEdgeTaps ? 0 : Self.edgePadding)
        .padding(.trailing, trailingInset)
        .frame(maxHeight: .infinity)
        .environment(\.layoutDirection, .leftToRight)
        #if os(macOS)
        .background {
            ReaderPageEdgePointerTracking(update: updatePointer)
                .accessibilityHidden(true)
        }
        .task(id: pointerAtEdge) {
            if pointerAtEdge {
                revealDuringDelay = true
            } else if revealDuringDelay {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                revealDuringDelay = false
            }
        }
        .onChange(of: arrowsVisible, initial: true) { _, visible in reportedVisibility?.wrappedValue = visible }
        .onChange(of: windowAppearsActive) { _, active in
            if !active {
                pointerAtEdge = false
                revealDuringDelay = false
                hoveredButton = nil
            }
        }
        #endif
    }

    private func arrow(onRight: Bool) -> some View {
        let advances = onRight != rightToLeft
        let enabled = advances ? canGoToNext : canGoToPrevious
        let title = advances ? LocalizedStringResource("Next Page") : LocalizedStringResource("Previous Page")
        #if os(macOS)
        let side: Side = onRight ? .right : .left
        let highlighted = (hoveredButton ?? buttonFocus) == side
        let ink = arrowInk ?? Color.primary
        return Button {
            turnRight(onRight)
        } label: {
            Image(systemName: onRight ? "chevron.right" : "chevron.left")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(ink)
                .frame(width: 30, height: 42)
                .background(highlighted ? ink.opacity(0.10) : .clear, in: .capsule)
                .frame(width: Self.buttonSize, height: Self.buttonSize)
                .contentShape(Circle())
                .opacity(arrowsVisible ? (enabled ? 1 : 0.35) : 0)
        }
        .buttonStyle(.plain)
        .focusable(enabled)
        .focused($buttonFocus, equals: side)
        .focusEffectDisabled()
        .disabled(!enabled)
        .allowsHitTesting(arrowsVisible && enabled)
        .help(Text(title))
        .accessibilityLabel(Text(title))
        #else
        return Button {
            turnRight(onRight)
        } label: {
            if usesEdgeTaps {
                GeometryReader { geometry in
                    let bounds = CGRect(origin: .zero, size: geometry.size)
                    let hitShape = Path { path in
                        path.addRect(bounds)
                        for region in bookmarkHitRegions {
                            let overlap = bounds.intersection(geometry[region])
                            if !overlap.isEmpty { path.addRect(overlap) }
                        }
                    }
                    Color.clear.contentShape(hitShape, eoFill: true)
                }
                    .frame(width: Self.buttonSize)
                    .frame(maxHeight: .infinity)
            } else {
                Image(systemName: onRight ? "chevron.right" : "chevron.left")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .background(.regularMaterial, in: Circle())
                    .overlay { Circle().strokeBorder(.primary.opacity(0.12)) }
                    .frame(width: Self.buttonSize, height: Self.buttonSize)
                    .contentShape(Circle())
            }
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.35)
        .disabled(!enabled)
        .allowsHitTesting(enabled || !usesEdgeTaps)
        .help(Text(title))
        .accessibilityLabel(Text(title))
        #endif
    }

    #if os(macOS)
    private func updatePointer(_ point: CGPoint?, in bounds: CGRect) {
        let pageBounds = CGRect(x: bounds.minX, y: bounds.minY,
                                width: max(0, bounds.width - trailingInset), height: bounds.height)
        guard let point, pageBounds.contains(point) else {
            pointerAtEdge = false
            hoveredButton = nil
            return
        }
        let edgeWidth = min(76, pageBounds.width / 3)
        pointerAtEdge = point.x <= pageBounds.minX + edgeWidth || point.x >= pageBounds.maxX - edgeWidth
        hoveredButton = Self.button(at: point, in: bounds, trailingInset: trailingInset)
    }

    private static func button(at point: CGPoint, in bounds: CGRect, trailingInset: CGFloat) -> Side? {
        let radius = buttonSize / 2
        let inset = edgePadding + radius
        let verticalDistance = point.y - bounds.midY
        if hypot(point.x - bounds.minX - inset, verticalDistance) <= radius { return .left }
        if hypot(point.x - bounds.maxX + inset + trailingInset, verticalDistance) <= radius { return .right }
        return nil
    }

    static func contains(_ point: CGPoint, in bounds: CGRect, trailingInset: CGFloat = 0) -> Bool {
        button(at: point, in: bounds, trailingInset: trailingInset) != nil
    }
    #endif
}

#if os(macOS)
private struct ReaderPageEdgePointerTracking: NSViewRepresentable {
    let update: (CGPoint?, CGRect) -> Void

    func makeNSView(context: Context) -> Surface { Surface() }

    func updateNSView(_ view: Surface, context: Context) {
        view.update = update
    }

    static func dismantleNSView(_ view: Surface, coordinator: ()) { view.stop() }

    final class Surface: NSView {
        var update: ((CGPoint?, CGRect) -> Void)?
        private var timer: Timer?
        private var previousPoint: CGPoint?
        private var previousBounds: CGRect?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(windowFocusChanged(_:)), name: name, object: window)
            }
            trackWhileFocused()
        }

        @objc private func windowFocusChanged(_ notification: Notification) { trackWhileFocused() }

        private func trackWhileFocused() {
            timer?.invalidate()
            timer = nil
            guard window?.isKeyWindow == true else {
                previousPoint = nil
                previousBounds = nil
                update?(nil, bounds)
                return
            }
            let timer = Timer(timeInterval: 1 / 30, target: self, selector: #selector(pollPointer(_:)),
                              userInfo: nil, repeats: true)
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }

        @objc private func pollPointer(_ timer: Timer) {
            guard let window, let update else { return }
            let location = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            let point = visibleRect.contains(location) ? location : nil
            guard point != previousPoint || bounds != previousBounds else { return }
            previousPoint = point
            previousBounds = bounds
            update(point, bounds)
        }

        func stop() {
            timer?.invalidate()
            timer = nil
            NotificationCenter.default.removeObserver(self)
            previousPoint = nil
            previousBounds = nil
        }
    }
}
#endif

struct ReaderPageArrowKeys: ViewModifier {
    let enabled: Bool
    var spaceTurnsRight: Bool? = nil
    var includesVerticalKeys = false
    var repeatTurn: ((Bool) -> Void)? = nil
    let turn: (Bool) -> Void
    @FocusState private var focused: Bool

    static func directions(includesVerticalKeys: Bool, spaceTurnsRight: Bool?) -> [KeyEquivalent: Bool] {
        var keys: [KeyEquivalent: Bool] = [.leftArrow: false, .rightArrow: true]
        if includesVerticalKeys {
            keys[.upArrow] = false
            keys[.downArrow] = true
            keys[.pageUp] = false
            keys[.pageDown] = true
        }
        keys[.space] = spaceTurnsRight
        return keys
    }

    func body(content: Content) -> some View {
        let keys = Self.directions(includesVerticalKeys: includesVerticalKeys, spaceTurnsRight: spaceTurnsRight)
        content
            .focusable(enabled)
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(keys: Set(keys.keys), phases: [.down, .repeat]) { press in
                guard enabled, press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty,
                      let forward = keys[press.key] else { return .ignored }
                if press.phase == .down { turn(forward) } else { repeatTurn?(forward) }
                return .handled
            }
            .onChange(of: enabled, initial: true) { _, active in focused = active }
    }
}

#if os(iOS)
class ReaderPageKeySurface: UIView {
    private var turn: ((Bool) -> Void)?
    private var moveVertically: ((Bool) -> Void)?
    private var spaceTurnsRight: Bool?
    private var copySelection: (() -> Void)?
    private var canCopySelection: (() -> Bool)?

    override init(frame: CGRect) {
        super.init(frame: frame)
    }

    convenience init(_ content: UIView) {
        self.init(frame: .zero)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override var canBecomeFirstResponder: Bool { turn != nil || copySelection != nil }

    override var keyCommands: [UIKeyCommand]? {
        guard !hasEditingField(self) else { return super.keyCommands }
        var inputs = turn == nil ? [] : [UIKeyCommand.inputLeftArrow, UIKeyCommand.inputRightArrow]
        if moveVertically != nil { inputs += [UIKeyCommand.inputUpArrow, UIKeyCommand.inputDownArrow] }
        if turn != nil, spaceTurnsRight != nil { inputs.append(" ") }
        var commands = inputs.map { input in
            let command = UIKeyCommand(input: input, modifierFlags: [], action: #selector(turnPage(_:)))
            command.wantsPriorityOverSystemBehavior = true
            command.allowsAutomaticMirroring = false
            return command
        }
        if copySelection != nil {
            let command = UIKeyCommand(input: "c", modifierFlags: .command, action: #selector(copyReaderSelection))
            command.wantsPriorityOverSystemBehavior = true
            commands.append(command)
        }
        return (super.keyCommands ?? []) + commands
    }

    func configure(_ action: ((Bool) -> Void)?, spaceTurnsRight: Bool? = nil,
                   moveVertically: ((Bool) -> Void)? = nil, refocus: Bool = false,
                   canCopy: (() -> Bool)? = nil, copy: (() -> Void)? = nil) {
        let wasFocusable = canBecomeFirstResponder
        turn = action
        self.moveVertically = moveVertically
        self.spaceTurnsRight = spaceTurnsRight
        canCopySelection = canCopy
        copySelection = copy
        if !canBecomeFirstResponder, isFirstResponder { resignFirstResponder() }
        if canBecomeFirstResponder, !wasFocusable || refocus { focusAfterLayout() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { focusAfterLayout() }
    }

    func focusReader() {
        if let window, canBecomeFirstResponder, !isFirstResponder, !hasEditingField(window) {
            becomeFirstResponder()
        }
    }

    private func focusAfterLayout() {
        Task { [weak self] in self?.focusReader() }
    }

    private func hasEditingField(_ view: UIView) -> Bool {
        if view.isFirstResponder, view is UITextField || view is UITextView { return true }
        return view.subviews.contains { hasEditingField($0) }
    }

    @objc private func turnPage(_ command: UIKeyCommand) {
        guard !hasEditingField(self) else { return }
        switch command.input {
        case " ":
            if let spaceTurnsRight { turn?(spaceTurnsRight) }
        case UIKeyCommand.inputUpArrow, UIKeyCommand.inputDownArrow:
            moveVertically?(command.input == UIKeyCommand.inputDownArrow)
        default:
            turn?(command.input == UIKeyCommand.inputRightArrow)
        }
    }

    @objc private func copyReaderSelection() {
        guard canCopySelection?() == true else { return }
        copySelection?()
    }
}

struct EBookPageKeyboard: UIViewRepresentable {
    let presentation: UUID
    let spaceTurnsRight: Bool
    let turn: ((Bool) -> Void)?
    let copy: (() -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> Surface {
        Surface(frame: .zero)
    }

    func updateUIView(_ view: Surface, context: Context) {
        let changedPage = context.coordinator.presentation != presentation
        context.coordinator.presentation = presentation
        view.arrow = turn
        view.configure(turn, spaceTurnsRight: spaceTurnsRight, refocus: changedPage,
                       canCopy: { copy != nil }, copy: copy)
    }

    static func dismantleUIView(_ view: Surface, coordinator: Coordinator) {
        view.arrow = nil
        view.configure(nil)
    }

    final class Coordinator {
        var presentation: UUID?
    }

    final class Surface: ReaderPageKeySurface {
        var arrow: ((Bool) -> Void)?

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            guard isFirstResponder, let arrow else {
                super.pressesBegan(presses, with: event)
                return
            }
            let unhandled = presses.filter { press in
                guard let key = press.key,
                      key.modifierFlags.intersection([.command, .control, .alternate, .shift]).isEmpty else { return true }
                switch key.keyCode {
                case .keyboardLeftArrow: arrow(false)
                case .keyboardRightArrow: arrow(true)
                default: return true
                }
                return false
            }
            if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
        }
    }
}
#endif

#if os(macOS)
struct ReaderTrackpadPageGesture {
    enum Action: Equatable { case pass, consume, turn(right: Bool) }
    private enum Axis { case undecided, horizontal, vertical }
    private var axis = Axis.undecided
    private var distance = CGSize.zero
    private var ended = false

    mutating func scroll(horizontal: CGFloat, vertical: CGFloat, phase: NSEvent.Phase,
                         momentum: NSEvent.Phase) -> Action {
        if !momentum.isEmpty { return axis == .horizontal ? .consume : .pass }
        if phase.isEmpty { return .pass }
        if phase.contains(.began) || phase.contains(.mayBegin) { self = .init() }
        if ended { return axis == .horizontal ? .consume : .pass }
        if phase.contains(.cancelled) {
            let captured = axis == .horizontal
            self = .init()
            return captured ? .consume : .pass
        }
        if axis != .vertical {
            distance.width += horizontal
            distance.height += vertical
        }
        if axis == .undecided, max(abs(distance.width), abs(distance.height)) >= 8 {
            if abs(distance.width) > 1.3 * abs(distance.height) { axis = .horizontal }
            else if abs(distance.height) > 1.3 * abs(distance.width) { axis = .vertical }
        }
        ended = phase.contains(.ended)
        guard axis == .horizontal else { return .pass }
        if ended, abs(distance.width) >= 36 {
            return .turn(right: distance.width < 0)
        }
        return .consume
    }
}

struct ReaderTrackpadPageInput: NSViewRepresentable {
    let enabled: Bool
    let canTurn: () -> Bool
    let turn: (Bool) -> Void

    @MainActor
    final class Coordinator {
        weak var view: NSView?
        var canTurn: (() -> Bool)?
        var turn: ((Bool) -> Void)?
        private var gesture = ReaderTrackpadPageGesture()
        private var monitor: Any?

        func start() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self else { return event }
                return receive(event)
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            gesture = .init()
        }

        private func receive(_ event: NSEvent) -> NSEvent? {
            guard let view, let window = view.window, let location = location(of: event, in: window),
                  !view.isHiddenOrHasHiddenAncestor, view.bounds.contains(view.convert(location, from: nil)),
                  event.hasPreciseScrollingDeltas,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  canTurn?() == true else {
                gesture = .init()
                return event
            }
            let horizontal = event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX
            switch gesture.scroll(horizontal: horizontal, vertical: event.scrollingDeltaY,
                                  phase: event.phase, momentum: event.momentumPhase) {
            case .pass: return event
            case .consume: return nil
            case .turn(let right):
                turn?(right)
                return nil
            }
        }

        private func location(of event: NSEvent, in window: NSWindow) -> CGPoint? {
            if event.window === window { return event.locationInWindow }
            // Events without an associated window report screen coordinates.
            guard event.windowNumber == 0, window.isKeyWindow else { return nil }
            return window.convertPoint(fromScreen: event.locationInWindow)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.view = view
        context.coordinator.canTurn = canTurn
        context.coordinator.turn = turn
        if enabled { context.coordinator.start() }
        else { context.coordinator.stop() }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.stop() }
}
#endif

#if os(macOS)
struct ReaderPositionDragInput: NSViewRepresentable {
    let vertical: Bool
    let begin: (CGFloat) -> Void
    let update: (CGFloat) -> Void
    let finish: (CGFloat) -> Void
    let cancel: () -> Void
    let seek: (Double) -> Void
    let step: (Bool) -> Void
    var click: ((CGFloat) -> Void)? = nil
    var horizontalHitRange: ClosedRange<CGFloat>? = nil
    var acceptsInput = true
    var onHover: ((Bool) -> Void)? = nil

    func makeNSView(context: Context) -> Surface { Surface() }

    func updateNSView(_ view: Surface, context: Context) {
        view.input = self
    }

    static func dismantleNSView(_ view: Surface, coordinator: ()) {
        view.stopMonitoringCancellation()
    }

    final class Surface: NSView {
        var input: ReaderPositionDragInput? {
            didSet {
                if (oldValue?.onHover != nil) != (input?.onHover != nil) { updateTrackingAreas() }
            }
        }
        private var dragging = false
        private var pendingClick: CGPoint?
        private var cancellationMonitor: Any?
        private var hoverTracking: NSTrackingArea?

        override var acceptsFirstResponder: Bool { input?.acceptsInput == true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let hoverTracking { removeTrackingArea(hoverTracking) }
            hoverTracking = nil
            guard input?.onHover != nil else { return }
            let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            hoverTracking = area
        }

        override func mouseEntered(with event: NSEvent) { input?.onHover?(true) }
        override func mouseExited(with event: NSEvent) { input?.onHover?(false) }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard input?.acceptsInput == true else { return nil }
            if let range = input?.horizontalHitRange, let superview,
               !range.contains(convert(point, from: superview).x) { return nil }
            return super.hitTest(point)
        }

        override func mouseDown(with event: NSEvent) {
            if window?.firstResponder !== self { window?.makeFirstResponder(self) }
            monitorCancellation()
            if input?.click != nil { pendingClick = event.locationInWindow }
            else { startDrag(at: event.locationInWindow) }
        }

        override func mouseDragged(with event: NSEvent) {
            beginDragIfMoved(to: event.locationInWindow)
            if dragging { input?.update(trackPosition(at: event.locationInWindow)) }
        }

        override func mouseUp(with event: NSEvent) {
            stopMonitoringCancellation()
            beginDragIfMoved(to: event.locationInWindow)
            if let origin = pendingClick {
                pendingClick = nil
                input?.click?(trackPosition(at: origin))
            } else if dragging {
                dragging = false
                input?.finish(trackPosition(at: event.locationInWindow))
            }
        }

        private func beginDragIfMoved(to point: CGPoint) {
            guard let origin = pendingClick, hypot(point.x - origin.x, point.y - origin.y) >= 4 else { return }
            pendingClick = nil
            startDrag(at: origin)
        }

        private func startDrag(at point: CGPoint) {
            dragging = true
            input?.begin(trackPosition(at: point))
        }

        private func trackPosition(at location: CGPoint) -> CGFloat {
            let point = convert(location, from: nil)
            return input?.vertical == true ? bounds.maxY - point.y : point.x
        }

        override func cancelOperation(_ sender: Any?) {
            stopMonitoringCancellation()
            pendingClick = nil
            guard dragging else { return }
            dragging = false
            input?.cancel()
        }

        private func monitorCancellation() {
            guard cancellationMonitor == nil else { return }
            // The surrounding SwiftUI view can take keyboard focus when the preview appears.
            cancellationMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, (event.window ?? NSApp.keyWindow) === window,
                      event.keyCode == 53, dragging || pendingClick != nil,
                      event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return event }
                cancelOperation(nil)
                return nil
            }
        }

        func stopMonitoringCancellation() {
            guard let cancellationMonitor else { return }
            NSEvent.removeMonitor(cancellationMonitor)
            self.cancellationMonitor = nil
        }

        override func keyDown(with event: NSEvent) {
            guard let input, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
            else { super.keyDown(with: event); return }
            switch event.keyCode {
            case 53 where dragging || pendingClick != nil: cancelOperation(nil)
            case 115: input.seek(0)
            case 119: input.seek(1)
            case 123 where !input.vertical, 124 where !input.vertical: input.step(event.keyCode == 124)
            case 125 where input.vertical, 126 where input.vertical: input.step(event.keyCode == 125)
            default: super.keyDown(with: event)
            }
        }
    }
}
#endif
