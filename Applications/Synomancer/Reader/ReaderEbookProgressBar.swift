import SwiftUI
#if os(macOS)
import AppKit
#endif

extension EnvironmentValues {
    @Entry var readerEbookProgressOverlayVisible = false
}

struct ReaderEbookProgressBar: View {
    struct PageJump {
        let count: Int
        var labels: (() -> [String?])? = nil
        let go: (Int) -> Void
    }

    static let horizontalPadding: CGFloat = 40
    static let bottomPadding: CGFloat = 8
    static let footerHeight: CGFloat = 28
    #if os(macOS)
    static let bottomStatusHeight = ReaderRoundButtonLabel.diameter
    static let stripHeight: CGFloat = 16
    #else
    static let bottomStatusHeight: CGFloat = 32
    #endif
    private static let height: CGFloat = 47
    private static let floatingThumbWidth: CGFloat = 34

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
    var floating = false
    var hidesWhenIdle = false
    var trailingControlWidth: CGFloat = 0
    var inBottomStatusArea = false
    var registersPDFOverlay = false
    var pageJump: PageJump?
    var onInteractionChange: (Bool) -> Void = { _ in }

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.readerControls) private var controls
    @FocusState private var focused: Bool
    @GestureState private var tracking = false
    @State private var draft: Double?
    @State private var cancelled = false
    @State private var lastActivity: ContinuousClock.Instant?
    @State private var showingPageJump = false
    @State private var idleHoldID = UUID()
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
        if floating { return visible && (!hidesWhenIdle || lastActivity != nil || tracking || draft != nil || showingPageJump) }
        #if os(macOS)
        return showsThumb || expanded
        #else
        return expanded
        #endif
    }

    private var canFocus: Bool {
        if floating { return presented && acceptsInput }
        #if os(macOS)
        return acceptsInput
        #else
        return presented && acceptsInput
        #endif
    }

    var body: some View {
        progressSurface
            .overlay {
                if floating && presented {
                    GeometryReader { geometry in
                        let inset = (geometry.size.width - floatingTrackWidth(in: geometry.size.width)) / 2
                        let width = min(156, max(1, inset - trailingControlWidth - 30))
                        floatingPositionBadge(maxWidth: width)
                            #if os(macOS)
                            .background {
                                if registersPDFOverlay, pageJump != nil, canFocus, !tracking, draft == nil {
                                    ReaderPDFOverlayRegion().accessibilityHidden(true)
                                }
                            }
                            #endif
                            .padding(.trailing, 8 + trailingControlWidth)
                            .frame(maxWidth: .infinity, maxHeight: .infinity,
                                   alignment: inBottomStatusArea ? .trailing : .topTrailing)
                    }
                    .environment(\.layoutDirection, .leftToRight)
                }
            }
            .overlay {
                if floating && hidesWhenIdle && visible && acceptsInput && !presented {
                    GeometryReader { geometry in
                        Button {
                            lastActivity = .now
                        } label: {
                            Color.clear
                                .frame(width: floatingTrackWidth(in: geometry.size.width), height: geometry.size.height)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Show Reading Progress")
                        .accessibilityIdentifier("ReaderShowReadingProgress")
                        .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                    }
                }
            }
            .onChange(of: showingPageJump) { _, showing in
                controls?.setIdleHold(showing, for: idleHoldID)
                if !showing && hidesWhenIdle && visible { lastActivity = .now }
            }
            .onDisappear { controls?.setIdleHold(false, for: idleHoldID) }
    }

    private var progressSurface: some View {
        surface
            #if os(macOS)
            .opacity(!floating || presented ? 1 : 0)
            #else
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
                if hidesWhenIdle { lastActivity = visible ? .now : nil }
            }
            .onChange(of: position.label) { _, _ in
                if hidesWhenIdle && visible { lastActivity = .now }
            }
            .onChange(of: position.fraction) { _, _ in
                if hidesWhenIdle && visible { lastActivity = .now }
            }
            .onChange(of: visible) { _, shown in
                if !shown { lastActivity = nil }
            }
            .onChange(of: hidesWhenIdle) { _, _ in lastActivity = nil }
            .task(id: lastActivity) {
                guard hidesWhenIdle, let activity = lastActivity else { return }
                do { try await ContinuousClock().sleep(until: activity.advanced(by: .seconds(2))) }
                catch { return }
                guard lastActivity == activity else { return }
                withAnimation(.easeOut(duration: 0.2)) { lastActivity = nil }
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
        if floating {
            track.frame(height: inBottomStatusArea ? Self.bottomStatusHeight : Self.footerHeight)
        } else {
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
    }

    private var track: some View {
        GeometryReader { geometry in
            let width = floating ? floatingTrackWidth(in: geometry.size.width) : max(1, geometry.size.width - inset * 2)
            let trackInset = floating ? (geometry.size.width - width) / 2 : inset
            let distance = width * displayedFraction
            let thumb = rightToLeft ? width - distance : distance
            let thumbRadius = floating ? Self.floatingThumbWidth / 2 : inset
            ZStack(alignment: .leading) {
                if floating {
                    ZStack(alignment: .leading) {
                        Capsule()
                            .strokeBorder(.foreground.opacity(0.4), lineWidth: 1)
                            .frame(width: width, height: 6)
                            .allowsHitTesting(false)
                        Image(systemName: "line.3.horizontal")
                            .font(.system(size: 11, weight: .semibold))
                            .rotationEffect(.degrees(90))
                            .foregroundStyle(.white)
                            .frame(width: Self.floatingThumbWidth, height: 23)
                            .background(.black.opacity(0.8), in: Capsule())
                            .offset(x: thumb - thumbRadius)
                    }
                    .frame(maxHeight: .infinity, alignment: inBottomStatusArea ? .center : .top)
                } else {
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
            }
            .padding(.horizontal, trackInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            #if os(macOS)
            .overlay {
                if registersPDFOverlay, canFocus {
                    ReaderPDFOverlayRegion()
                        .frame(width: min(geometry.size.width, width + 2 * thumbRadius))
                        .accessibilityHidden(true)
                }
            }
            .contentShape(.interaction, Path(floating
                          ? CGRect(x: trackInset - thumbRadius, y: 0, width: width + 2 * thumbRadius,
                                   height: geometry.size.height)
                          : CGRect(origin: .zero, size: geometry.size)))
            .overlay {
                ReaderPositionDragInput(vertical: false,
                                        begin: { cancelled = false; draft = fraction(at: $0, width: width, inset: trackInset) },
                                        update: { if !cancelled { draft = fraction(at: $0, width: width, inset: trackInset) } },
                                        finish: { completeDrag(at: $0, width: width, inset: trackInset) },
                                        cancel: cancel, seek: seekFromKeyboard, step: { stepFromKeyboard($0 != rightToLeft) },
                                        click: { clickTrack(at: $0, thumb: (trackInset + thumb - thumbRadius)...(trackInset + thumb + thumbRadius)) },
                                        horizontalHitRange: registersPDFOverlay
                                            ? (trackInset - thumbRadius)...(trackInset + width + thumbRadius) : nil)
            }
            #else
            .contentShape(.interaction, floating && !tracking && draft == nil
                          ? Path(CGRect(x: trackInset + thumb - 22, y: 0, width: 44, height: geometry.size.height))
                          : Path(CGRect(origin: .zero, size: geometry.size)))
            .gesture(drag(width: width, inset: trackInset))
            #endif
            .overlay(alignment: .topLeading) {
                if !floating && draft != nil {
                    let panelWidth = min(300, max(1, geometry.size.width - trackInset * 2))
                    let left = max(trackInset, min(geometry.size.width - trackInset - panelWidth,
                                                   trackInset + thumb - panelWidth / 2))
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

    private func floatingTrackWidth(in width: CGFloat) -> CGFloat {
        max(1, width / 2)
    }

    @ViewBuilder
    private func floatingPositionBadge(maxWidth: CGFloat) -> some View {
        if let pageJump, canFocus, !tracking, draft == nil {
            Button {
                showingPageJump = true
            } label: {
                floatingPositionLabel(maxWidth: maxWidth)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Go to Page")
            .accessibilityValue(position.description)
            .accessibilityIdentifier("ReaderPageJumpBadge")
            .popover(isPresented: $showingPageJump) {
                ReaderPageJumpView(count: pageJump.count, labels: pageJump.labels?(), compact: true, onGo: pageJump.go)
                    #if os(iOS)
                    .presentationCompactAdaptation(.popover)
                    #endif
            }
        } else {
            floatingPositionLabel(maxWidth: maxWidth)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func floatingPositionLabel(maxWidth: CGFloat) -> some View {
        VStack(spacing: 0) {
            if draft != nil {
                if let title = displayedPosition.previewTitle {
                    Text(title).font(.caption.weight(.semibold)).lineLimit(1)
                }
                Text(displayedPosition.previewDetail).font(.caption2.monospacedDigit()).lineLimit(1)
            } else {
                if let page = position.authoredPage ?? position.renderedPage.map(String.init) {
                    Text(page).font(.caption.monospacedDigit()).lineLimit(1)
                }
                Text(position.description).font(.caption2.monospacedDigit()).lineLimit(1)
            }
        }
        .minimumScaleFactor(0.75)
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .frame(height: Self.footerHeight)
        .frame(maxWidth: maxWidth)
        .fixedSize(horizontal: true, vertical: false)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 8))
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

    private func drag(width: CGFloat, inset: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($tracking) { _, active, _ in active = true }
            .onChanged { event in
                guard !cancelled else { return }
                if !focused { focused = true }
                draft = fraction(at: event.location.x, width: width, inset: inset)
            }
            .onEnded { event in completeDrag(at: event.location.x, width: width, inset: inset) }
    }

    private func completeDrag(at x: CGFloat, width: CGFloat, inset: CGFloat) {
        let commits = !cancelled && draft != nil
        draft = nil
        cancelled = false
        if commits { seek(fraction(at: x, width: width, inset: inset)) }
    }

    private func fraction(at x: CGFloat, width: CGFloat, inset: CGFloat) -> Double {
        let value = Double(min(1, max(0, (x - inset) / width)))
        return rightToLeft ? 1 - value : value
    }

    private func cancel() {
        if draft != nil || tracking { cancelled = true }
        draft = nil
    }
}
