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
    #if os(macOS)
    static let stripHeight: CGFloat = 16
    #else
    static let footerHeight: CGFloat = 28
    static let footerWidth: CGFloat = 220
    #endif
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
    var acceptsInput = true
    var showsThumb = true
    var compactFooter = false
    var onInteractionChange: (Bool) -> Void = { _ in }

    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focused: Bool
    @GestureState private var tracking = false
    @State private var draft: Double?
    @State private var cancelled = false
    #if os(macOS)
    @State private var keyboardActivity: ContinuousClock.Instant?
    #endif

    #if os(macOS)
    private let inset: CGFloat = 12
    private var interacting: Bool {
        acceptsInput && (focused || draft != nil || keyboardActivity != nil)
    }
    #else
    private let inset: CGFloat = 10
    #endif
    private var displayedPosition: ReaderEbookPosition { draft.flatMap(preview) ?? position }
    private var displayedFraction: Double {
        min(1, max(0, draft ?? position.fraction))
    }
    private var expanded: Bool {
        #if os(macOS)
        acceptsInput && (visible || interacting)
        #else
        visible || draft != nil
        #endif
    }

    private var presented: Bool {
        #if os(macOS)
        showsThumb || expanded
        #else
        expanded
        #endif
    }

    private var canFocus: Bool {
        #if os(macOS)
        acceptsInput
        #else
        presented && acceptsInput
        #endif
    }

    var body: some View {
        surface
            #if !os(macOS)
            .opacity(presented ? 1 : 0)
            #endif
            .allowsHitTesting(canFocus)
            .focusable(canFocus)
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(keys: [.leftArrow, .rightArrow, .home, .end, .escape], phases: [.down]) { press in
                guard canFocus, press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else {
                    return .ignored
                }
                switch press.key {
                case .escape:
                    guard draft != nil else { return .ignored }
                    cancel()
                case .home: seekFromKeyboard(0)
                case .end: seekFromKeyboard(1)
                default: stepFromKeyboard((press.key == .rightArrow) != rightToLeft)
                }
                return .handled
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Reading progress")
            .accessibilityIdentifier("ReaderEbookProgress")
            .accessibilityValue(accessibilityValue)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: stepFromKeyboard(true)
                case .decrement: stepFromKeyboard(false)
                @unknown default: break
                }
            }
            .accessibilityHidden(!canFocus)
            .accessibilityRespondsToUserInteraction(acceptsInput)
            .onChange(of: tracking) { _, active in
                if !active { draft = nil; cancelled = false }
            }
            .onChange(of: draft) { _, value in prepare(value) }
            .onDisappear { prepare(nil) }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { cancel() }
            }
            #if os(macOS)
            .onChange(of: acceptsInput) { _, active in
                if !active { cancel(); keyboardActivity = nil }
            }
            .onChange(of: interacting, initial: true) { _, active in
                onInteractionChange(active)
            }
            .onDisappear { onInteractionChange(false) }
            .task(id: keyboardActivity) {
                guard let activity = keyboardActivity else { return }
                do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
                if keyboardActivity == activity { keyboardActivity = nil }
            }
            #endif
    }

    @ViewBuilder
    private var surface: some View {
        #if os(macOS)
        track.frame(height: Self.stripHeight)
        #else
        if compactFooter {
            track.frame(height: Self.footerHeight)
        } else {
            VStack(spacing: 2) {
                Text(position.description)
                    .font(.caption)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                track.frame(height: 23)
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
        }
        #endif
    }

    private var track: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width - inset * 2)
            let distance = width * displayedFraction
            let thumb = rightToLeft ? width - distance : distance
            ZStack(alignment: .leading) {
                #if os(macOS)
                Capsule().fill(.foreground.opacity(0.16))
                    .frame(width: width, height: 4)
                    .opacity(expanded ? 1 : 0)
                Capsule().fill(.foreground.opacity(0.55))
                    .frame(width: inset * 2, height: 8)
                    .offset(x: thumb - inset)
                    .opacity(presented ? 1 : 0)
                #else
                if compactFooter {
                    Capsule().fill(.foreground.opacity(0.18))
                        .overlay(alignment: rightToLeft ? .trailing : .leading) {
                            Rectangle().fill(.foreground.opacity(0.88)).frame(width: distance)
                        }
                        .clipShape(.capsule)
                        .frame(width: width, height: 5)
                } else {
                    Capsule().fill(.secondary.opacity(0.25)).frame(width: width, height: 4)
                    Capsule().fill(Color.accentColor)
                        .frame(width: distance, height: 4)
                        .offset(x: rightToLeft ? width - distance : 0)
                    Circle().fill(Color.accentColor)
                        .frame(width: 12, height: 12)
                        .offset(x: thumb - 6)
                }
                #endif
            }
            .padding(.horizontal, inset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            #if os(macOS)
            .overlay {
                ReaderPositionDragInput(vertical: false,
                                        begin: { cancelled = false; draft = fraction(at: $0, width: width) },
                                        update: { if !cancelled { draft = fraction(at: $0, width: width) } },
                                        finish: { completeDrag(at: $0, width: width) },
                                        cancel: cancel, seek: seekFromKeyboard, step: { stepFromKeyboard($0 != rightToLeft) },
                                        click: { clickTrack(at: $0, thumb: thumb...(thumb + inset * 2)) })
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
                        .offset(x: left, y: compactFooter ? geometry.size.height : -59)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    #if os(macOS)
    private func clickTrack(at x: CGFloat, thumb: ClosedRange<CGFloat>) {
        guard acceptsInput, !thumb.contains(x) else { return }
        step((x > thumb.upperBound) != rightToLeft)
    }
    #endif

    private func seekFromKeyboard(_ fraction: Double) {
        #if os(macOS)
        keyboardActivity = .now
        #endif
        seek(fraction)
    }

    private func stepFromKeyboard(_ forward: Bool) {
        #if os(macOS)
        keyboardActivity = .now
        #endif
        step(forward)
    }

    private var accessibilityValue: Text {
        guard draft != nil else { return Text(position.description) }
        if let title = displayedPosition.previewTitle {
            return Text("\(title), \(displayedPosition.previewDetail)")
        }
        return Text(displayedPosition.previewDetail)
    }

    private var previewPanel: some View {
        Group {
            if compactFooter {
                HStack(spacing: 6) {
                    if let title = displayedPosition.previewTitle { Text(title).lineLimit(1) }
                    Text(displayedPosition.previewDetail)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
                .font(.caption.monospacedDigit())
                .frame(height: 24)
            } else {
                VStack(spacing: 3) {
                    if let title = displayedPosition.previewTitle {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                    }
                    Text(displayedPosition.previewDetail)
                        .font(.caption.monospacedDigit())
                }
                .padding(.vertical, 7)
            }
        }
        .padding(.horizontal, 9)
        .frame(maxWidth: .infinity)
        .foregroundStyle(Color.primary)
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
