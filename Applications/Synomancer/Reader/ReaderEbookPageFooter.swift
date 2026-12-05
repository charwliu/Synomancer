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

struct ReaderEbookPageFooter: View {
    let position: ReaderEbookFooterPosition?
    let canGoBack: Bool
    let canGoForward: Bool
    let goBack: () -> Void
    let goForward: () -> Void
    var paperInk: Color? = nil
    var showsDetails = true

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 640
            if let position, let count = position.count, !position.pages.isEmpty {
                ForEach(position.pages) { page in
                    let label = showsDetails ? Text("\(page.number) / \(count)") : Text(page.number, format: .number)
                    label.monospacedDigit()
                        .position(x: geometry.size.width * page.center, y: geometry.size.height / 2)
                        .accessibilityLabel(showsDetails ? Text("Page \(page.number) of \(count)") : Text("Page \(page.number)"))
                }
            } else if let placeholder = position?.placeholder {
                Text(placeholder)
                    .lineLimit(1)
                    .frame(maxWidth: compact ? 160 : 290)
                    .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
            }
            if showsDetails {
                HStack {
                    if canGoBack {
                        historyButton(position?.previousPage, advances: false)
                    }
                    Spacer(minLength: 0)
                    if canGoForward {
                        historyButton(position?.nextPage, advances: true)
                    } else if let remaining = position?.pagesRemaining {
                        let detail = remaining == 1 ? Text("1 page left in chapter") : Text("\(remaining) pages left in chapter")
                        let label = compact ? Text("\(remaining) left") : detail
                        label.monospacedDigit()
                            .accessibilityLabel(detail)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: geometry.size.height)
            }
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
        return Button(action: advances ? goForward : goBack) {
            HStack(spacing: 5) {
                if !advances { icon }
                if let page { Text("\(page)").monospacedDigit() }
                if advances { icon }
            }
            .frame(minWidth: 32, minHeight: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }
}
