import SwiftUI

struct ReaderPDFPositionRail: View {
    #if os(macOS)
    static let width: CGFloat = 28
    #else
    static let width: CGFloat = 44
    #endif
    static let topInset: CGFloat = 8
    static let bottomInset: CGFloat = 48

    let fraction: Double
    let visibleFraction: Double?
    let pageLabel: (Double?) -> Text
    let seek: (Double) -> Void
    let step: (Bool) -> Void
    let visible: Bool

    @Environment(\.scenePhase) private var scenePhase
    @GestureState private var tracking = false
    @State private var grab: CGFloat?
    @State private var draft: Double?
    @State private var cancelled = false
    @FocusState private var focused: Bool
    #if os(macOS)
    @State private var hovering = false
    @State private var lastActivity: ContinuousClock.Instant?
    #endif

    private var liveScrolling: Bool { visibleFraction != nil }
    private var presented: Bool {
        #if os(macOS)
        return visible && (hovering || lastActivity != nil || grab != nil)
        #else
        return visible || grab != nil
        #endif
    }

    var body: some View {
        GeometryReader { geometry in
            let track = ReaderPDFPositionTrack(height: geometry.size.height, visibleFraction: visibleFraction)
            let thumbTop = track.top(at: draft ?? fraction)
            ZStack(alignment: .top) {
                Capsule()
                    .fill(.regularMaterial)
                    .overlay { Capsule().fill(.secondary.opacity(0.13)) }
                    .frame(width: 13)
                Capsule()
                    .fill(.secondary)
                    .frame(width: 8, height: track.thumb)
                    .offset(y: thumbTop)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #if os(macOS)
            .opacity(presented ? 1 : 0)
            .animation(.easeOut(duration: 0.2), value: presented)
            .allowsHitTesting(false)
            .overlay {
                ReaderPositionDragInput(vertical: true,
                                        begin: { begin($0, on: track) },
                                        update: { move($0, on: track) },
                                        finish: { finish($0, on: track) },
                                        cancel: cancel, seek: seek, step: step,
                                        acceptsInput: presented, onHover: { inside in
                                            hovering = inside
                                            recordActivity()
                                        })
                    .background {
                        if presented { ReaderPDFOverlayRegion().accessibilityHidden(true) }
                    }
            }
            #else
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($tracking) { _, state, _ in state = true }
                .onChanged { event in
                    guard !cancelled else { return }
                    if grab == nil {
                        focused = true
                        begin(event.startLocation.y, on: track)
                    }
                    move(event.location.y, on: track)
                }
                .onEnded { finish($0.location.y, on: track) })
            #endif
            .overlay(alignment: .topTrailing) {
                if !liveScrolling, let draft {
                    pageLabel(draft)
                        .font(.caption.monospacedDigit())
                        .lineLimit(1)
                        .padding(.horizontal, 9)
                        .frame(height: 28)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
                        .fixedSize()
                        .offset(x: -Self.width, y: min(max(0, geometry.size.height - 28),
                                                       max(0, thumbTop + track.thumb / 2 - 14)))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .frame(width: Self.width)
        .focusable(presented)
        .focused($focused)
        .onKeyPress(keys: [.upArrow, .downArrow, .home, .end, .escape], phases: [.down]) { press in
            guard presented, press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else {
                return .ignored
            }
            switch press.key {
            case .escape:
                guard grab != nil else { return .ignored }
                cancel()
            case .home: seek(0)
            case .end: seek(1)
            default: step(press.key == .downArrow)
            }
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("PDF position")
        .accessibilityIdentifier("ReaderPDFPositionRail")
        .accessibilityValue(pageLabel(draft))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: step(true)
            case .decrement: step(false)
            @unknown default: break
            }
        }
        #if os(macOS)
        .onChange(of: fraction, initial: true) { recordActivity() }
        .onChange(of: visibleFraction) { recordActivity() }
        .onChange(of: grab != nil) { _, dragging in
            if !dragging { recordActivity() }
        }
        .task(id: lastActivity) {
            guard let activity = lastActivity else { return }
            do { try await ContinuousClock().sleep(until: activity.advanced(by: .seconds(2))) }
            catch { return }
            if lastActivity == activity { lastActivity = nil }
        }
        #else
        .opacity(presented ? 1 : 0)
        .allowsHitTesting(presented)
        #endif
        .accessibilityHidden(!presented)
        .onChange(of: tracking) { _, active in
            if !active { reset() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                cancel()
                #if os(macOS)
                hovering = false
                lastActivity = nil
                #endif
            }
        }
    }

    #if os(macOS)
    private func recordActivity() {
        if visible, scenePhase == .active { lastActivity = .now }
    }
    #endif

    private func begin(_ y: CGFloat, on track: ReaderPDFPositionTrack) {
        cancelled = false
        grab = track.grab(at: y, fraction: fraction)
        move(y, on: track)
    }

    private func move(_ y: CGFloat, on track: ReaderPDFPositionTrack) {
        guard !cancelled, let grab else { return }
        let target = track.fraction(at: y, grabOffset: grab)
        if liveScrolling && abs(target - (draft ?? fraction)) > 0.00001 { seek(target) }
        draft = target
    }

    private func finish(_ y: CGFloat, on track: ReaderPDFPositionTrack) {
        guard !cancelled, let grab else { reset(); return }
        let target = track.fraction(at: y, grabOffset: grab)
        if !liveScrolling || abs(target - (draft ?? fraction)) > 0.00001 { seek(target) }
        reset()
    }

    private func cancel() {
        if grab != nil || tracking { cancelled = true }
        grab = nil
        draft = nil
    }

    private func reset() {
        grab = nil
        draft = nil
        cancelled = false
    }
}
