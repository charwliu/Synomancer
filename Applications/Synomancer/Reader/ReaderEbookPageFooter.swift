import SwiftUI

struct ReaderEbookFooterPosition {
    struct Page: Identifiable {
        let number: Int
        let center: CGFloat
        var id: Int { number }
    }

    var pages: [Page] = []
    var count: Int? = nil
    var placeholder: String? = nil
    var previousPage: Int? = nil
    var nextPage: Int? = nil
    var pagesRemaining: Int? = nil
}

struct ReaderRoundButtonLabel: View {
    #if os(macOS)
    static let diameter: CGFloat = 40
    #else
    static let diameter: CGFloat = 44
    #endif

    let symbol: String
    var dark = false
    var ink: Color? = nil
    var showsBackground = true

    var body: some View {
        let colors: [Color] = dark ? [Color(white: 0.24), Color(white: 0.15)] : [.white, Color(white: 0.94)]
        Image(systemName: symbol)
            .font(.system(size: 19, weight: .semibold))
            .foregroundStyle(ink ?? (showsBackground ? (dark ? .white : .black) : .primary))
            .frame(width: Self.diameter, height: Self.diameter)
            .background {
                if showsBackground {
                    Circle()
                        .fill(.linearGradient(colors: colors, startPoint: .top, endPoint: .bottom))
                        .overlay {
                            Circle().strokeBorder((dark ? Color.white : .black).opacity(0.16), lineWidth: 0.5)
                        }
                        .shadow(color: .black.opacity(0.16), radius: 2, y: 1)
                }
            }
            .contentShape(.rect)
    }
}

struct ReaderEbookFooterHistoryButton: View {
    let canGoBack: Bool
    let canGoForward: Bool
    var previousPage: Int?
    var nextPage: Int?
    let goBack: () -> Void
    let goForward: () -> Void

    var body: some View {
        if canGoBack || canGoForward {
            Menu {
                historyAction(advances: true, page: nextPage, action: goForward)
                    .disabled(!canGoForward)
                historyAction(advances: false, page: previousPage, action: goBack)
                    .disabled(!canGoBack)
            } label: {
                ReaderRoundButtonLabel(symbol: canGoBack ? "arrow.uturn.backward" : "arrow.uturn.forward")
            } primaryAction: {
                if canGoBack { goBack() } else { goForward() }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Jump History")
            .accessibilityIdentifier("ReaderFooterJumpHistory")
        }
    }

    private func historyAction(advances: Bool, page: Int?,
                               action: @escaping () -> Void) -> some View {
        let direction = advances ? Text("Go Forward") : Text("Go Back")
        let title = page.map { advances ? Text("Go forward to page \($0)") : Text("Go back to page \($0)") } ?? direction
        return Button(action: action) {
            Label { title } icon: { Image(systemName: advances ? "arrow.uturn.forward" : "arrow.uturn.backward") }
        }
    }
}

struct ReaderEbookPageFooter: View {
    let position: ReaderEbookFooterPosition?
    let canGoBack: Bool
    let canGoForward: Bool
    let goBack: () -> Void
    let goForward: () -> Void
    var paperInk: Color? = nil
    var showsDetails = true
    var showsRemaining = true

    #if os(macOS)
    private enum HistoryFocus: Hashable { case back, forward }
    @Environment(\.appearsActive) private var windowAppearsActive
    @FocusState private var focusedHistory: HistoryFocus?
    #endif

    private var displaysDetails: Bool {
        #if os(macOS)
        windowAppearsActive && (showsDetails || focusedHistory != nil)
        #else
        showsDetails
        #endif
    }

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 640
            if let position, let count = position.count, !position.pages.isEmpty {
                ForEach(position.pages) { page in
                    let label = displaysDetails ? Text("\(page.number) / \(count)") : Text(page.number, format: .number)
                    label.monospacedDigit()
                        .position(x: geometry.size.width * page.center, y: geometry.size.height / 2)
                        .accessibilityLabel(displaysDetails ? Text("Page \(page.number) of \(count)") : Text("Page \(page.number)"))
                }
            } else if let placeholder = position?.placeholder {
                Text(placeholder)
                    .lineLimit(1)
                    .frame(maxWidth: compact ? 160 : 290)
                    .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
            }
            HStack {
                if canGoBack {
                    historyButton(position?.previousPage, advances: false)
                }
                Spacer(minLength: 0)
                if canGoForward {
                    historyButton(position?.nextPage, advances: true)
                } else if displaysDetails && showsRemaining, let remaining = position?.pagesRemaining {
                    let detail = remaining == 1 ? Text("1 page left in chapter") : Text("\(remaining) pages left in chapter")
                    let label = compact ? Text("\(remaining) left") : detail
                    label.monospacedDigit()
                        .accessibilityLabel(detail)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: geometry.size.height)
        }
        .font(.caption)
        .foregroundStyle(paperInk?.opacity(0.67) ?? Color.secondary)
        .frame(height: 36)
        .background {
            if paperInk == nil { Rectangle().fill(.background) }
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    private func historyButton(_ page: Int?, advances: Bool) -> some View {
        let hint = advances ? Text("Go Forward") : Text("Go Back")
        let label = page.map { advances ? Text("Go forward to page \($0)") : Text("Go back to page \($0)") } ?? hint
        let icon = Image(systemName: advances ? "arrow.uturn.forward" : "arrow.uturn.backward")
        let move = advances ? goForward : goBack
        #if os(macOS)
        let direction: HistoryFocus = advances ? .forward : .back
        #endif
        return Button(action: move) {
            HStack(spacing: 5) {
                if !advances { icon }
                if let page { Text("\(page)").monospacedDigit() }
                if advances { icon }
            }
            .frame(minWidth: 32, minHeight: 34)
            #if os(macOS)
            .background((paperInk ?? .primary).opacity(focusedHistory == direction ? 0.12 : 0), in: .capsule)
            #endif
            .contentShape(Rectangle())
            .opacity(displaysDetails ? 1 : 0)
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .focusable(windowAppearsActive)
        .focused($focusedHistory, equals: direction)
        .focusEffectDisabled()
        .onKeyPress(keys: [.space, .return], phases: [.down]) { press in
            guard focusedHistory == direction, windowAppearsActive,
                  press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return .ignored }
            move()
            return .handled
        }
        #endif
        .allowsHitTesting(displaysDetails)
        .accessibilityLabel(label)
        .accessibilityIdentifier(advances ? "ReaderEbookHistoryForward" : "ReaderEbookHistoryBack")
        .help(label)
    }
}
